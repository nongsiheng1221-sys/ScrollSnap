import Foundation

/// App Group 与录制会话共享存储配置（支持自签工具重写后的动态探测）
enum AppGroupConfig {
    /// 默认 App Group ID
    static let defaultGroupID = "group.com.personal.scrollsnap"

    /// 运行时自动探测自签工具重写后的真实 App Group ID
    static var resolvedGroupID: String {
        for candidate in candidateGroupIDs() {
            if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) != nil {
                return candidate
            }
        }
        return candidateGroupIDs().first ?? defaultGroupID
    }

    static var isContainerAvailable: Bool {
        containerURL != nil
    }

    /// 获取共享容器根目录
    static var containerURL: URL? {
        for candidate in candidateGroupIDs() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) {
                return url
            }
        }
        return nil
    }

    /// 自动读取 PlugIns 内真实签名后的 Broadcast Extension Bundle ID
    static var broadcastExtensionBundleID: String {
        if let plugInsURL = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "appex" {
                if let extBundle = Bundle(url: item),
                   let extID = extBundle.bundleIdentifier,
                   !extID.isEmpty {
                    return extID
                }
            }
        }
        if let mainID = Bundle.main.bundleIdentifier {
            if mainID.hasSuffix(".broadcast") {
                return mainID
            }
            return "\(mainID).broadcast"
        }
        return "com.personal.scrollsnap.broadcast"
    }

    private static func candidateGroupIDs() -> [String] {
        var list: [String] = []
        // 1. 从签名描述文件 embedded.mobileprovision 提取真实的 App Group
        list.append(contentsOf: extractGroupsFromMobileProvision())
        // 2. 兼容 SideStore / AltStore 写入的 ALTAppGroups
        if let altGroups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            list.append(contentsOf: altGroups)
        }
        // 3. Info.plist 配置项与默认值
        if let plistID = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
           !plistID.isEmpty {
            list.append(plistID)
        }
        if let bid = Bundle.main.bundleIdentifier {
            let base = bid.hasSuffix(".broadcast") ? String(bid.dropLast(".broadcast".count)) : bid
            list.append("group.\(base)")
        }
        list.append(defaultGroupID)

        var seen = Set<String>()
        return list.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func extractGroupsFromMobileProvision() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let startTag = "<plist".data(using: .ascii),
              let endTag = "</plist>".data(using: .ascii),
              let startRange = data.range(of: startTag),
              let endRange = data.range(of: endTag, in: startRange.lowerBound..<data.endIndex) else {
            return []
        }
        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups
    }

    /// 录制抓帧存放目录
    static var framesDirectoryURL: URL? {
        guard let root = containerURL else { return nil }
        let dir = root.appendingPathComponent("CaptureSessionFrames", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 会话状态标记文件
    static var statusFileURL: URL? {
        containerURL?.appendingPathComponent("session_status.json")
    }

    /// 清空上一次录制的临时帧
    static func clearSessionFrames() {
        guard let dir = framesDirectoryURL else { return }
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// 按文件名顺序获取所有已抓取的帧路径
    static func sortedFrameURLs() -> [URL] {
        guard let dir = framesDirectoryURL else { return [] }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return files
            .filter { $0.pathExtension.lowercased() == "jpg" || $0.pathExtension.lowercased() == "png" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 写入录制状态
    static func writeSessionStatus(_ status: CaptureSessionStatus) {
        guard let url = statusFileURL else { return }
        if let data = try? JSONEncoder().encode(status) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 读取录制状态
    static func readSessionStatus() -> CaptureSessionStatus? {
        guard let url = statusFileURL,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(CaptureSessionStatus.self, from: data)
    }
}

struct CaptureSessionStatus: Codable {
    var isRecording: Bool
    var frameCount: Int
    var updatedAt: TimeInterval
    var finished: Bool
}

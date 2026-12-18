import Foundation

/// App Group 与录制会话共享存储配置
enum AppGroupConfig {
    /// 默认 App Group ID（自签工具如 SideStore / AltStore / Sideloadly 会自动重写对应 TeamID）
    static let defaultGroupID = "group.com.personal.scrollsnap"

    /// 优先从 Info.plist 读取 AppGroupIdentifier，方便自签工具改包名/TeamID 时同步生效
    static var groupIdentifier: String {
        if let id = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
           !id.isEmpty {
            return id
        }
        return defaultGroupID
    }

    /// Broadcast Extension 的 Bundle ID
    static var broadcastExtensionBundleID: String {
        if let mainID = Bundle.main.bundleIdentifier {
            if mainID.hasSuffix(".broadcast") {
                return mainID
            }
            return "\(mainID).broadcast"
        }
        return "com.personal.scrollsnap.broadcast"
    }

    /// 获取共享容器根目录
    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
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

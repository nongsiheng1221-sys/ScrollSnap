import ReplayKit
import CoreImage
import UIKit
import UserNotifications
import AudioToolbox

/// ReplayKit 录屏扩展：极限低内存设计，防止触发 iOS 50MB Jetsam 强杀导致控制中心卡死
/// 已适配微信、QQ、Gemini、ChatGPT、Safari、小红书、知乎等高留白/细体文字/深浅色 App
final class SampleHandler: RPBroadcastSampleHandler {

    private lazy var ciContext: CIContext = {
        CIContext(options: [
            .cacheIntermediates: false,
            .priorityRequestLow: true
        ])
    }()

    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let frameLock = NSLock()

    private var lastCapturedTime: TimeInterval = 0
    private var savedFrameCount: Int = 0
    private var lastSignature: [UInt8]?
    private var isActiveSession = false

    /// 最小抓帧间隔（秒）
    private let minFrameInterval: TimeInterval = 0.14
    /// 画面变化阈值（0~255 平均像素差），适配 Gemini/ChatGPT 等大面积留白 + 细体文字场景
    private let changeThreshold: Double = 1.15
    /// 单次会话最大抓帧数
    private let maxFramesPerSession: Int = 180

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        isActiveSession = true
        savedFrameCount = 0
        lastCapturedTime = 0
        lastSignature = nil

        // 正式开始录屏时触发明确震动提示
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        AudioServicesPlaySystemSound(1520)

        AppGroupConfig.clearSessionFrames()
        AppGroupConfig.writeSessionStatus(
            CaptureSessionStatus(
                isRecording: true,
                frameCount: 0,
                updatedAt: Date().timeIntervalSince1970,
                finished: false
            )
        )
    }

    override func broadcastPaused() {
        // 无需特殊处理
    }

    override func broadcastResumed() {
        // 无需特殊处理
    }

    override func broadcastFinished() {
        isActiveSession = false
        lastSignature = nil
        ciContext.clearCaches()

        // 停止录屏时给一次轻震动反馈
        AudioServicesPlaySystemSound(1519)

        AppGroupConfig.writeSessionStatus(
            CaptureSessionStatus(
                isRecording: false,
                frameCount: savedFrameCount,
                updatedAt: Date().timeIntervalSince1970,
                finished: true
            )
        )
        sendCompletionNotification(frameCount: savedFrameCount)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard isActiveSession, sampleBufferType == .video else { return }
        guard savedFrameCount < maxFramesPerSession else { return }

        let now = CACurrentMediaTime()
        guard now - lastCapturedTime >= minFrameInterval else { return }

        // 非阻塞加锁：若上一帧尚未落盘完毕，直接丢弃当前帧，绝不阻塞 ReplayKit 视频管线
        guard frameLock.try() else { return }
        defer { frameLock.unlock() }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let orientation = extractCGImageOrientation(from: sampleBuffer)

        guard let currentSig = computeLumaSignature(from: pixelBuffer) else { return }

        if let prevSig = lastSignature {
            if !hasMeaningfulScrollChange(prevSig, currentSig) {
                return
            }
        }

        lastCapturedTime = now
        lastSignature = currentSig

        autoreleasepool {
            savePixelBufferDirectly(pixelBuffer, orientation: orientation)
        }
    }

    // MARK: - 低内存指纹计算（24x36 网格，零大内存分配，精准捕捉细体文字滚动）

    private func computeLumaSignature(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let gridCols = 24
        let gridRows = 36
        var signature = [UInt8](repeating: 0, count: gridCols * gridRows)

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard width > 0, height > 0 else { return nil }

            let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
            let startY = Int(Double(height) * 0.14)
            let endY = Int(Double(height) * 0.84)
            let spanY = max(1, endY - startY)
            let startX = Int(Double(width) * 0.03)
            let usableW = max(1, Int(Double(width) * 0.88))

            for r in 0..<gridRows {
                let y = startY + (r * spanY) / gridRows
                let rowOffset = y * bytesPerRow
                for c in 0..<gridCols {
                    let x = startX + (c * usableW) / gridCols
                    signature[r * gridCols + c] = ptr[rowOffset + x]
                }
            }
            return signature
        }

        if pixelFormat == kCVPixelFormatType_32BGRA {
            guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard width > 0, height > 0 else { return nil }

            let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
            let startY = Int(Double(height) * 0.14)
            let endY = Int(Double(height) * 0.84)
            let spanY = max(1, endY - startY)
            let startX = Int(Double(width) * 0.03)
            let usableW = max(1, Int(Double(width) * 0.88))

            for r in 0..<gridRows {
                let y = startY + (r * spanY) / gridRows
                let rowOffset = y * bytesPerRow
                for c in 0..<gridCols {
                    let x = startX + (c * usableW) / gridCols
                    let px = rowOffset + x * 4
                    let b = Int(ptr[px])
                    let g = Int(ptr[px + 1])
                    let red = Int(ptr[px + 2])
                    let luma = (red * 77 + g * 150 + b * 29) >> 8
                    signature[r * gridCols + c] = UInt8(clamping: luma)
                }
            }
            return signature
        }

        return nil
    }

    /// 双条件判定：平均亮度差达标，或者至少 3% 采样点发生明显跳变（>= 8），防止 Gemini/备忘录稀疏文本漏帧
    private func hasMeaningfulScrollChange(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return true }
        var total = 0
        var activeChangedPoints = 0
        for i in 0..<a.count {
            let d = abs(Int(a[i]) - Int(b[i]))
            total += d
            if d >= 8 {
                activeChangedPoints += 1
            }
        }
        let mad = Double(total) / Double(a.count)
        if mad >= changeThreshold {
            return true
        }
        return Double(activeChangedPoints) / Double(a.count) >= 0.03
    }

    // MARK: - 直接 JPEG 编码落盘（跳过 CGImage 与 UIImage 中间副本，峰值内存减半）

    private func savePixelBufferDirectly(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard let dir = AppGroupConfig.framesDirectoryURL else { return }

        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if orientation != .up {
            ciImage = ciImage.oriented(orientation)
        }

        let maxWidth: CGFloat = 1170.0
        if ciImage.extent.width > maxWidth {
            let scale = maxWidth / ciImage.extent.width
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        let jpegOptions: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.88
        ]

        guard let jpegData = ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: sRGBColorSpace,
            options: jpegOptions
        ) else {
            ciContext.clearCaches()
            return
        }

        // 每帧编码完立即释放 CoreImage 纹理缓存，防止持续录屏触发 50MB OOM
        ciContext.clearCaches()

        savedFrameCount += 1
        let filename = String(format: "frame_%04d.jpg", savedFrameCount)
        let fileURL = dir.appendingPathComponent(filename)

        do {
            try jpegData.write(to: fileURL, options: .atomic)
            AppGroupConfig.writeSessionStatus(
                CaptureSessionStatus(
                    isRecording: true,
                    frameCount: savedFrameCount,
                    updatedAt: Date().timeIntervalSince1970,
                    finished: false
                )
            )
        } catch {
            savedFrameCount -= 1
        }
    }

    private func extractCGImageOrientation(from sampleBuffer: CMSampleBuffer) -> CGImagePropertyOrientation {
        if let attachment = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: attachment.uint32Value) {
            return orientation
        }
        return .up
    }

    private func sendCompletionNotification(frameCount: Int) {
        let content = UNMutableNotificationContent()
        if !AppGroupConfig.isContainerAvailable {
            content.title = "滚动截屏未保存（共享容器异常）"
            content.body = "自签时未正确分配 App Group，请使用 SideStore/AltStore 或打开「长截图」查看诊断。"
        } else if frameCount < 2 {
            content.title = "滚动截屏已结束"
            content.body = "仅捕获 \(frameCount) 帧，请匀速滑动页面后再停止录屏。"
        } else {
            content.title = "滚动截屏已完成（\(frameCount) 帧）"
            content.body = "点此立即打开「长截图」自动拼接长图"
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "scrollsnap.capture.done",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.25, repeats: false)
        )

        // 缩短等待上限至 0.35 秒，避免阻塞 replayd 回收扩展进程导致下次控制中心卡死
        let semaphore = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(request) { _ in
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 0.35)
    }
}

import ReplayKit
import CoreImage
import UIKit
import UserNotifications
import AudioToolbox

/// ReplayKit 录屏扩展：在 iOS 50MB 内存红线内低开销检测滚动并落盘关键帧
final class SampleHandler: RPBroadcastSampleHandler {

    private let ciContext = CIContext(options: [
        .cacheIntermediates: false,
        .priorityRequestLow: true
    ])

    private var isProcessingFrame = false
    private var lastCapturedTime: TimeInterval = 0
    private var savedFrameCount: Int = 0
    private var lastSignature: [UInt8]?

    /// 最小抓帧间隔（秒），保证快速滑动时帧间仍有充足重叠区
    private let minFrameInterval: TimeInterval = 0.14
    /// 画面变化阈值（0~255 平均像素差），适配深色模式聊天界面
    private let changeThreshold: Double = 2.5
    /// 单次会话最大抓帧数
    private let maxFramesPerSession: Int = 120

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // 正式开始录屏时触发明确震动提示（系统标准震动 + Taptic Engine 强触感）
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        AudioServicesPlaySystemSound(1520)

        AppGroupConfig.clearSessionFrames()
        savedFrameCount = 0
        lastCapturedTime = 0
        lastSignature = nil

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
        guard sampleBufferType == .video else { return }
        guard savedFrameCount < maxFramesPerSession else { return }

        let now = CACurrentMediaTime()
        guard now - lastCapturedTime >= minFrameInterval else { return }
        guard !isProcessingFrame else { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let orientation = extractCGImageOrientation(from: sampleBuffer)

        guard let currentSig = computeLumaSignature(from: pixelBuffer) else { return }

        if let prevSig = lastSignature {
            let mad = meanAbsoluteDifference(prevSig, currentSig)
            if mad < changeThreshold {
                return
            }
        }

        isProcessingFrame = true
        lastCapturedTime = now
        lastSignature = currentSig

        autoreleasepool {
            savePixelBuffer(pixelBuffer, orientation: orientation)
        }
        isProcessingFrame = false
    }

    // MARK: - 低内存指纹计算（不分配大内存）

    private func computeLumaSignature(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let gridCols = 16
        let gridRows = 24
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
            // 采样中间 18%~80% 垂直区域，避开顶部状态栏/导航栏和底部输入栏
            let startY = Int(Double(height) * 0.18)
            let endY = Int(Double(height) * 0.80)
            let spanY = max(1, endY - startY)
            let usableW = max(1, Int(Double(width) * 0.88))

            for r in 0..<gridRows {
                let y = startY + (r * spanY) / gridRows
                let rowOffset = y * bytesPerRow
                for c in 0..<gridCols {
                    let x = (c * usableW) / gridCols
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
            let startY = Int(Double(height) * 0.18)
            let endY = Int(Double(height) * 0.80)
            let spanY = max(1, endY - startY)
            let usableW = max(1, Int(Double(width) * 0.88))

            for r in 0..<gridRows {
                let y = startY + (r * spanY) / gridRows
                let rowOffset = y * bytesPerRow
                for c in 0..<gridCols {
                    let x = (c * usableW) / gridCols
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

    private func meanAbsoluteDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var total = 0
        for i in 0..<a.count {
            total += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(total) / Double(a.count)
    }

    // MARK: - 帧保存

    private func savePixelBuffer(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard let dir = AppGroupConfig.framesDirectoryURL else { return }

        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if orientation != .up {
            ciImage = ciImage.oriented(orientation)
        }

        let maxWidth: CGFloat = 1290.0
        if ciImage.extent.width > maxWidth {
            let scale = maxWidth / ciImage.extent.width
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpegData = uiImage.jpegData(compressionQuality: 0.88) else { return }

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
            content.body = "自签时未正确分配 App Group，请使用 SideStore/AltStore 或打开 ScrollSnap 查看诊断。"
        } else if frameCount < 2 {
            content.title = "滚动截屏已结束"
            content.body = "仅捕获 \(frameCount) 帧，请匀速滑动页面后再停止录屏。"
        } else {
            content.title = "滚动截屏已完成（\(frameCount) 帧）"
            content.body = "点此立即打开 ScrollSnap 自动拼接长图"
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "scrollsnap.capture.done",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.3, repeats: false)
        )

        let semaphore = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(request) { _ in
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 1.5)
    }
}

import UIKit
import CoreGraphics

/// 长截图拼接配置
struct StitchOptions {
    /// 自动检测并隐藏滚动过程中的固定顶栏（状态栏/导航栏）和固定底栏（TabBar/指示条）
    var removeStickyBars: Bool = true
    /// 最大输出高度（像素），防止超长图触发系统内存限制或相册无法保存
    var maxOutputHeight: Int = 26000
}

/// 拼接结果信息
struct StitchResult {
    let image: UIImage
    let sourceFrameCount: Int
    let usedFrameCount: Int
    let detectedTopBarPx: Int
    let detectedBottomBarPx: Int
}

enum StitchError: LocalizedError {
    case insufficientFrames
    case failedToLoadImages
    case failedToRenderOutput

    var errorDescription: String? {
        switch self {
        case .insufficientFrames:
            return "至少需要 2 帧画面才能拼接长图（单张图可直接保存）。"
        case .failedToLoadImages:
            return "无法读取截图数据，请重新录制或重新选择图片。"
        case .failedToRenderOutput:
            return "生成最终长图失败，可能是图片过长导致内存不足。"
        }
    }
}

/// 纯 Swift + CoreGraphics 滚动长图拼接引擎（零第三方二进制依赖）
final class ImageStitcher {

    private struct GrayBuffer {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private struct FrameSlice {
        let frameIndex: Int
        /// 在原图坐标系中的裁剪起始 Y（像素）
        let sourceY: Int
        /// 裁剪高度（像素）
        let height: Int
    }

    /// 从磁盘 URL 列表拼接（推荐用于录屏抓帧，低内存）
    static func stitch(
        imageURLs: [URL],
        options: StitchOptions = StitchOptions(),
        progress: ((Double, String) -> Void)? = nil
    ) throws -> StitchResult {
        guard !imageURLs.isEmpty else { throw StitchError.insufficientFrames }

        if imageURLs.count == 1 {
            guard let img = UIImage(contentsOfFile: imageURLs[0].path) else {
                throw StitchError.failedToLoadImages
            }
            return StitchResult(image: img, sourceFrameCount: 1, usedFrameCount: 1, detectedTopBarPx: 0, detectedBottomBarPx: 0)
        }

        // 读取首帧确定基准分辨率
        guard let firstUI = UIImage(contentsOfFile: imageURLs[0].path),
              let firstCG = normalizeToUpCGImage(firstUI) else {
            throw StitchError.failedToLoadImages
        }

        let baseWidth = firstCG.width
        let baseHeight = firstCG.height

        progress?(0.05, "正在分析帧特征 (0/\(imageURLs.count))...")

        // 提取每帧的紧凑灰度特征（宽 96px，跳过最右侧 8% 避免滚动条干扰）
        let sampleW = 96
        var grayBuffers: [GrayBuffer] = []
        var validIndices: [Int] = []

        for (idx, url) in imageURLs.enumerated() {
            autoreleasepool {
                if let ui = UIImage(contentsOfFile: url.path),
                   let cg = normalizeToUpCGImage(ui) {
                    // 仅保留与首帧宽高比一致的帧
                    if abs(cg.width - baseWidth) <= 4 && abs(cg.height - baseHeight) <= 4 {
                        if let gray = makeGrayscaleStrip(from: cg, targetWidth: sampleW, cropRightRatio: 0.08) {
                            grayBuffers.append(gray)
                            validIndices.append(idx)
                        }
                    }
                }
            }
            let p = 0.05 + 0.35 * Double(idx + 1) / Double(imageURLs.count)
            progress?(p, "正在分析帧特征 (\(idx + 1)/\(imageURLs.count))...")
        }

        guard grayBuffers.count >= 2 else {
            return StitchResult(image: firstUI, sourceFrameCount: imageURLs.count, usedFrameCount: 1, detectedTopBarPx: 0, detectedBottomBarPx: 0)
        }

        // 步骤 1：自动检测固定顶栏与底栏
        var topBar = 0
        var bottomBar = 0
        if options.removeStickyBars {
            progress?(0.42, "正在识别固定状态栏与底栏...")
            let bars = detectStickyBars(grayBuffers: grayBuffers)
            topBar = bars.top
            bottomBar = bars.bottom
        }

        let contentTop = topBar
        let contentBottom = baseHeight - bottomBar
        let contentHeight = contentBottom - contentTop

        if contentHeight <= 60 {
            topBar = 0
            bottomBar = 0
        }

        let safeTop = contentHeight > 60 ? topBar : 0
        let safeBottom = contentHeight > 60 ? bottomBar : 0
        let safeContentH = baseHeight - safeTop - safeBottom

        // 步骤 2：逐帧计算垂直重叠偏移量
        var slices: [FrameSlice] = []
        // 第一帧保留顶部固定栏 + 完整可滚动区
        slices.append(FrameSlice(frameIndex: validIndices[0], sourceY: 0, height: safeTop + safeContentH))

        var lastAcceptedIdx = 0
        var usedCount = 1

        for i in 1..<grayBuffers.count {
            let p = 0.45 + 0.35 * Double(i) / Double(grayBuffers.count)
            progress?(p, "正在精确匹配重叠区域 (\(i)/\(grayBuffers.count - 1))...")

            let prevGray = grayBuffers[lastAcceptedIdx]
            let currGray = grayBuffers[i]

            if let match = findVerticalOverlap(
                prev: prevGray,
                curr: currGray,
                contentTop: safeTop,
                contentHeight: safeContentH
            ) {
                // 如果重叠率超过 96%，说明几乎没有滚动，直接跳过
                let overlapRatio = Double(match.overlap) / Double(safeContentH)
                if overlapRatio > 0.96 {
                    continue
                }

                let newContentHeight = safeContentH - match.overlap
                if newContentHeight > 4 {
                    slices.append(
                        FrameSlice(
                            frameIndex: validIndices[i],
                            sourceY: safeTop + match.overlap,
                            height: newContentHeight
                        )
                    )
                    lastAcceptedIdx = i
                    usedCount += 1
                }
            } else {
                // 未匹配到明显重叠（可能用户滑动过快），尝试直接衔接以免丢失内容
                slices.append(
                    FrameSlice(
                        frameIndex: validIndices[i],
                        sourceY: safeTop,
                        height: safeContentH
                    )
                )
                lastAcceptedIdx = i
                usedCount += 1
            }
        }

        // 最后一帧补回底部固定栏
        if safeBottom > 0 {
            slices.append(
                FrameSlice(
                    frameIndex: validIndices[lastAcceptedIdx],
                    sourceY: baseHeight - safeBottom,
                    height: safeBottom
                )
            )
        }

        // 步骤 3：合成最终高清长图
        progress?(0.85, "正在合成高清长截图...")
        let totalRawHeight = slices.reduce(0) { $0 + $1.height }
        let scaleFactor: CGFloat = totalRawHeight > options.maxOutputHeight
            ? CGFloat(options.maxOutputHeight) / CGFloat(totalRawHeight)
            : 1.0

        let outWidth = max(1, Int(round(CGFloat(baseWidth) * scaleFactor)))
        let outHeight = max(1, Int(round(CGFloat(totalRawHeight) * scaleFactor)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw StitchError.failedToRenderOutput
        }

        ctx.interpolationQuality = .high

        // CoreGraphics 坐标系原点在左下角，按从上到下依次绘制
        var currentTopY: CGFloat = 0
        var cachedIdx: Int = -1
        var cachedCG: CGImage?

        for slice in slices {
            autoreleasepool {
                if slice.frameIndex != cachedIdx {
                    if let ui = UIImage(contentsOfFile: imageURLs[slice.frameIndex].path),
                       let cg = normalizeToUpCGImage(ui) {
                        cachedCG = cg
                        cachedIdx = slice.frameIndex
                    }
                }
                guard let fullCG = cachedCG else { return }

                let cropRect = CGRect(
                    x: 0,
                    y: slice.sourceY,
                    width: fullCG.width,
                    height: min(slice.height, fullCG.height - slice.sourceY)
                )
                guard cropRect.height > 0, let cropped = fullCG.cropping(to: cropRect) else { return }

                let drawH = CGFloat(slice.height) * scaleFactor
                let drawY = CGFloat(outHeight) - currentTopY - drawH
                ctx.draw(cropped, in: CGRect(x: 0, y: drawY, width: CGFloat(outWidth), height: drawH))
                currentTopY += drawH
            }
        }

        guard let finalCG = ctx.makeImage() else {
            throw StitchError.failedToRenderOutput
        }

        progress?(1.0, "拼接完成！")
        return StitchResult(
            image: UIImage(cgImage: finalCG),
            sourceFrameCount: imageURLs.count,
            usedFrameCount: usedCount,
            detectedTopBarPx: safeTop,
            detectedBottomBarPx: safeBottom
        )
    }

    /// 从内存中的 UIImage 数组拼接（用于相册手动多选截图）
    static func stitch(
        images: [UIImage],
        options: StitchOptions = StitchOptions(),
        progress: ((Double, String) -> Void)? = nil
    ) throws -> StitchResult {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ManualStitch_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var urls: [URL] = []
        for (idx, img) in images.enumerated() {
            autoreleasepool {
                if let data = img.jpegData(compressionQuality: 0.94) {
                    let url = tempDir.appendingPathComponent(String(format: "m_%04d.jpg", idx))
                    try? data.write(to: url)
                    urls.append(url)
                }
            }
        }
        return try stitch(imageURLs: urls, options: options, progress: progress)
    }

    // MARK: - 固定顶栏/底栏检测

    private static func detectStickyBars(grayBuffers: [GrayBuffer]) -> (top: Int, bottom: Int) {
        guard grayBuffers.count >= 2 else { return (0, 0) }
        let width = grayBuffers[0].width
        let height = grayBuffers[0].height

        // 取最多 4 组间隔较大的帧做对比，识别始终静止的顶部和底部行
        let samplePairs: [(Int, Int)] = {
            let n = grayBuffers.count
            if n == 2 { return [(0, 1)] }
            if n == 3 { return [(0, 1), (1, 2)] }
            return [(0, n / 3), (n / 3, (2 * n) / 3), ((2 * n) / 3, n - 1)]
        }()

        let maxTop = Int(Double(height) * 0.24)
        let maxBottom = Int(Double(height) * 0.20)
        let rowStaticThreshold = 3.5

        func isRowStatic(_ y: Int) -> Bool {
            var totalDiff = 0.0
            var pairCount = 0
            let rowStart = y * width
            for (aIdx, bIdx) in samplePairs {
                let a = grayBuffers[aIdx].pixels
                let b = grayBuffers[bIdx].pixels
                var rowDiff = 0
                for x in 0..<width {
                    rowDiff += abs(Int(a[rowStart + x]) - Int(b[rowStart + x]))
                }
                totalDiff += Double(rowDiff) / Double(width)
                pairCount += 1
            }
            return (totalDiff / Double(max(1, pairCount))) < rowStaticThreshold
        }

        // 从顶部向下扫描（允许状态栏时间/电量局部微小波动：前 6% 强制宽容扫描）
        var topBar = 0
        let statusBarZone = Int(Double(height) * 0.06)
        var consecutiveMoving = 0
        for y in 0..<maxTop {
            if isRowStatic(y) || y < statusBarZone {
                if isRowStatic(y) {
                    topBar = y + 1
                    consecutiveMoving = 0
                }
            } else {
                consecutiveMoving += 1
                if consecutiveMoving >= 6 {
                    break
                }
            }
        }
        // 稍微向下多裁 4px 避开导航栏底部分割线/阴影
        if topBar > 12 {
            topBar = min(maxTop, topBar + 4)
        } else {
            topBar = 0
        }

        // 从底部向上扫描
        var bottomBar = 0
        consecutiveMoving = 0
        for offset in 0..<maxBottom {
            let y = height - 1 - offset
            if isRowStatic(y) {
                bottomBar = offset + 1
                consecutiveMoving = 0
            } else {
                consecutiveMoving += 1
                if consecutiveMoving >= 6 {
                    break
                }
            }
        }
        if bottomBar > 12 {
            bottomBar = min(maxBottom, bottomBar + 4)
        } else {
            bottomBar = 0
        }

        return (topBar, bottomBar)
    }

    // MARK: - 垂直重叠匹配（粗搜 + 精搜）

    private struct OverlapMatch {
        let overlap: Int
        let error: Double
    }

    private static func findVerticalOverlap(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int
    ) -> OverlapMatch? {
        let w = prev.width
        let minOverlap = max(32, Int(Double(contentHeight) * 0.06))
        let maxOverlap = Int(Double(contentHeight) * 0.98)
        guard minOverlap < maxOverlap else { return nil }

        // 1. 粗搜索（垂直步长 4px，快速定位候选重叠量）
        let coarseStep = 4
        var candidates: [(overlap: Int, score: Double)] = []

        var ov = minOverlap
        while ov <= maxOverlap {
            let err = computeOverlapError(
                prev: prev,
                curr: curr,
                contentTop: contentTop,
                contentHeight: contentHeight,
                overlap: ov,
                rowStep: 4,
                colStep: 2
            )
            if err < 22.0 {
                candidates.append((ov, err))
            }
            ov += coarseStep
        }

        guard !candidates.isEmpty else { return nil }

        // 选出误差最低的前 4 个候选区域进行像素级精搜
        let topCandidates = candidates.sorted { $0.score < $1.score }.prefix(4)

        var bestOverlap = topCandidates[0].overlap
        var bestError = Double.greatestFiniteMagnitude

        for cand in topCandidates {
            let searchMin = max(minOverlap, cand.overlap - coarseStep)
            let searchMax = min(maxOverlap, cand.overlap + coarseStep)
            for fineOv in searchMin...searchMax {
                let err = computeOverlapError(
                    prev: prev,
                    curr: curr,
                    contentTop: contentTop,
                    contentHeight: contentHeight,
                    overlap: fineOv,
                    rowStep: 2,
                    colStep: 1
                )
                if err < bestError {
                    bestError = err
                    bestOverlap = fineOv
                }
            }
        }

        guard bestError < 16.0 else { return nil }
        return OverlapMatch(overlap: bestOverlap, error: bestError)
    }

    /// 计算 prev 底部 overlap 行与 curr 顶部 overlap 行的平均像素绝对误差（带纯色防误匹配惩罚）
    private static func computeOverlapError(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int,
        overlap: Int,
        rowStep: Int,
        colStep: Int
    ) -> Double {
        let w = prev.width
        let prevStartY = contentTop + contentHeight - overlap
        let currStartY = contentTop

        var sumDiff = 0
        var sampleCount = 0
        var gradientSum = 0

        var r = 0
        while r < overlap {
            let pRow = (prevStartY + r) * w
            let cRow = (currStartY + r) * w
            var prevPixel = Int(prev.pixels[pRow])

            var x = 0
            while x < w {
                let pv = Int(prev.pixels[pRow + x])
                let cv = Int(curr.pixels[cRow + x])
                sumDiff += abs(pv - cv)
                gradientSum += abs(pv - prevPixel)
                prevPixel = pv
                sampleCount += 1
                x += colStep
            }
            r += rowStep
        }

        guard sampleCount > 0 else { return 255.0 }
        let mad = Double(sumDiff) / Double(sampleCount)
        let avgGradient = Double(gradientSum) / Double(sampleCount)

        // 如果重叠区几乎是纯白/纯黑无纹理区域，轻微惩罚，避免极短的空白边误匹配
        let flatnessPenalty = avgGradient < 1.2 ? 6.0 : 0.0
        return mad + flatnessPenalty
    }

    // MARK: - 图像辅助工具

    private static func makeGrayscaleStrip(from cgImage: CGImage, targetWidth: Int, cropRightRatio: Double) -> GrayBuffer? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        let usableSrcW = max(1, Int(Double(srcW) * (1.0 - cropRightRatio)))

        let cropped: CGImage
        if usableSrcW < srcW, let c = cgImage.cropping(to: CGRect(x: 0, y: 0, width: usableSrcW, height: srcH)) {
            cropped = c
        } else {
            cropped = cgImage
        }

        var pixels = [UInt8](repeating: 0, count: targetWidth * srcH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: targetWidth,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetWidth, height: srcH))
        return GrayBuffer(width: targetWidth, height: srcH, pixels: pixels)
    }

    private static func normalizeToUpCGImage(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cg = image.cgImage {
            return cg
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return normalized.cgImage
    }
}

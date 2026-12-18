import UIKit
import CoreGraphics

/// 长截图拼接配置
struct StitchOptions {
    /// 自动检测并隐藏滚动过程中的固定顶栏（状态栏/导航栏）和固定底栏（聊天输入框/TabBar/指示条）
    var removeStickyBars: Bool = true
    /// 最大输出高度（像素），防止超长图触发系统内存限制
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
            return "至少需要 2 帧有效滚动画面才能拼接长图。"
        case .failedToLoadImages:
            return "无法读取截图数据，请重新录制或重新选择图片。"
        case .failedToRenderOutput:
            return "生成最终长图失败，可能是图片过长导致内存不足。"
        }
    }
}

/// 纯 Swift + CoreGraphics 滚动长图拼接引擎（支持聊天气泡/深色模式/双向滚动/自动剔除切屏杂帧）
final class ImageStitcher {

    private struct GrayBuffer {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private struct FrameSlice {
        let frameIndex: Int
        let sourceY: Int
        let height: Int
    }

    private struct OverlapMatch {
        /// 垂直位移量（正值表示画面向上滚动、阅读下方新内容）
        let shift: Int
        let overlap: Int
        let error: Double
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

        // 提取每帧的紧凑灰度特征（宽 96px，裁掉最右侧 7% 避免滚动条干扰）
        let sampleW = 96
        var allGrays: [GrayBuffer] = []
        var allIndices: [Int] = []

        for (idx, url) in imageURLs.enumerated() {
            autoreleasepool {
                if let ui = UIImage(contentsOfFile: url.path),
                   let cg = normalizeToUpCGImage(ui) {
                    if abs(cg.width - baseWidth) <= 4 && abs(cg.height - baseHeight) <= 4 {
                        if let gray = makeGrayscaleStrip(from: cg, targetWidth: sampleW, cropRightRatio: 0.07) {
                            allGrays.append(gray)
                            allIndices.append(idx)
                        }
                    }
                }
            }
            let p = 0.05 + 0.30 * Double(idx + 1) / Double(imageURLs.count)
            progress?(p, "正在分析帧特征 (\(idx + 1)/\(imageURLs.count))...")
        }

        guard allGrays.count >= 2 else {
            return StitchResult(image: firstUI, sourceFrameCount: imageURLs.count, usedFrameCount: 1, detectedTopBarPx: 0, detectedBottomBarPx: 0)
        }

        // 步骤 1：基于相邻滚动帧的多数投票，精准识别目标 App 的固定顶栏与底栏（避开首尾切屏杂帧干扰）
        var topBar = 0
        var bottomBar = 0
        if options.removeStickyBars {
            progress?(0.38, "正在识别固定导航栏与输入栏...")
            let bars = detectStickyBarsByMajorityVote(grayBuffers: allGrays)
            topBar = bars.top
            bottomBar = bars.bottom
        }

        // 步骤 2：剔除首尾切屏动画、控制中心、桌面等非目标 App 杂帧，锁定最长连续目标会话
        progress?(0.42, "正在过滤切屏与控制中心杂帧...")
        let filteredPositions = filterTargetSessionFrames(
            grayBuffers: allGrays,
            topBar: topBar,
            bottomBar: bottomBar
        )

        var sessionGrays = filteredPositions.map { allGrays[$0] }
        var sessionIndices = filteredPositions.map { allIndices[$0] }

        // 过滤杂帧后再精算一次顶底栏，确保边界像素完全干净
        if options.removeStickyBars && sessionGrays.count >= 2 {
            let refined = detectStickyBarsByMajorityVote(grayBuffers: sessionGrays)
            if refined.top > 0 { topBar = refined.top }
            if refined.bottom > 0 { bottomBar = refined.bottom }
        }

        let contentHeight = baseHeight - topBar - bottomBar
        let safeTop = contentHeight > 120 ? topBar : 0
        let safeBottom = contentHeight > 120 ? bottomBar : 0
        let safeContentH = baseHeight - safeTop - safeBottom

        guard sessionGrays.count >= 2 else {
            let singleURL = imageURLs[sessionIndices.first ?? 0]
            let img = UIImage(contentsOfFile: singleURL.path) ?? firstUI
            return StitchResult(image: img, sourceFrameCount: imageURLs.count, usedFrameCount: 1, detectedTopBarPx: safeTop, detectedBottomBarPx: safeBottom)
        }

        // 步骤 3：检测滚动主方向（支持从上往下滑，也支持聊天记录从下往上翻旧消息）
        progress?(0.46, "正在检测页面滚动方向...")
        let isScrollingUpwardToOlder = detectReverseScrollDirection(
            grayBuffers: sessionGrays,
            contentTop: safeTop,
            contentHeight: safeContentH
        )
        if isScrollingUpwardToOlder {
            sessionGrays.reverse()
            sessionIndices.reverse()
        }

        // 步骤 4：逐帧严格重叠匹配（匹配失败直接跳过杂帧，绝不盲目硬塞整屏造成“乱码”重影）
        var slices: [FrameSlice] = []
        slices.append(FrameSlice(frameIndex: sessionIndices[0], sourceY: 0, height: safeTop + safeContentH))

        var lastAcceptedPos = 0
        var usedCount = 1

        for i in 1..<sessionGrays.count {
            let p = 0.48 + 0.34 * Double(i) / Double(sessionGrays.count)
            progress?(p, "正在无缝对齐聊天与页面内容 (\(i)/\(sessionGrays.count - 1))...")

            let prevGray = sessionGrays[lastAcceptedPos]
            let currGray = sessionGrays[i]

            if let match = findForwardOverlap(
                prev: prevGray,
                curr: currGray,
                contentTop: safeTop,
                contentHeight: safeContentH
            ) {
                // 位移过小（几乎静止或微抖）直接跳过
                if match.shift < 8 {
                    continue
                }
                let newContentHeight = match.shift
                slices.append(
                    FrameSlice(
                        frameIndex: sessionIndices[i],
                        sourceY: safeTop + match.overlap,
                        height: newContentHeight
                    )
                )
                lastAcceptedPos = i
                usedCount += 1
            } else {
                // 匹配失败（例如中途误触弹框、回弹、切屏过渡帧），安全跳过而非硬塞整屏
                continue
            }
        }

        // 最后一帧补回底部固定栏（聊天输入框等只保留在长图最底部一次）
        if safeBottom > 0 {
            slices.append(
                FrameSlice(
                    frameIndex: sessionIndices[lastAcceptedPos],
                    sourceY: baseHeight - safeBottom,
                    height: safeBottom
                )
            )
        }

        // 步骤 5：合成最终高清一镜到底长图
        progress?(0.86, "正在合成高清长截图...")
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

                let safeY = max(0, min(slice.sourceY, fullCG.height - 1))
                let safeH = min(slice.height, fullCG.height - safeY)
                guard safeH > 0 else { return }

                let cropRect = CGRect(x: 0, y: safeY, width: fullCG.width, height: safeH)
                guard let cropped = fullCG.cropping(to: cropRect) else { return }

                let drawH = CGFloat(safeH) * scaleFactor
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

    // MARK: - 1. 多数投票检测固定顶栏与底栏（不受切屏首尾帧影响）

    private static func detectStickyBarsByMajorityVote(grayBuffers: [GrayBuffer]) -> (top: Int, bottom: Int) {
        guard grayBuffers.count >= 2 else { return (0, 0) }
        let width = grayBuffers[0].width
        let height = grayBuffers[0].height

        // 挑出中间区域确实在滚动的相邻帧对，避免静止帧干扰
        let midStart = Int(Double(height) * 0.30)
        let midEnd = Int(Double(height) * 0.70)
        var movingPairs: [(Int, Int)] = []

        for i in 0..<(grayBuffers.count - 1) {
            let diff = regionMeanDiff(grayBuffers[i], grayBuffers[i + 1], startY: midStart, endY: midEnd, rowStep: 6)
            if diff > 2.2 {
                movingPairs.append((i, i + 1))
            }
        }
        if movingPairs.isEmpty {
            for i in 0..<(grayBuffers.count - 1) {
                movingPairs.append((i, i + 1))
            }
        }

        // 若帧对过多，均匀抽样最多 24 对以保证极速计算
        let sampledPairs: [(Int, Int)]
        if movingPairs.count > 24 {
            let strideVal = Double(movingPairs.count) / 24.0
            sampledPairs = (0..<24).map { movingPairs[min(movingPairs.count - 1, Int(Double($0) * strideVal))] }
        } else {
            sampledPairs = movingPairs
        }

        let maxTop = Int(Double(height) * 0.25)
        let maxBottom = Int(Double(height) * 0.28)
        let rowStaticThreshold = 4.2
        let majorityRatio = 0.55

        func isRowMostlyStatic(_ y: Int) -> Bool {
            var staticCount = 0
            let rowStart = y * width
            for (aIdx, bIdx) in sampledPairs {
                let a = grayBuffers[aIdx].pixels
                let b = grayBuffers[bIdx].pixels
                var rowDiff = 0
                for x in 0..<width {
                    rowDiff += abs(Int(a[rowStart + x]) - Int(b[rowStart + x]))
                }
                if Double(rowDiff) / Double(width) < rowStaticThreshold {
                    staticCount += 1
                }
            }
            return Double(staticCount) / Double(max(1, sampledPairs.count)) >= majorityRatio
        }

        // 从顶部向下扫描（前 6% 状态栏宽容时间跳动）
        var topBar = 0
        let statusBarZone = Int(Double(height) * 0.06)
        var consecutiveMoving = 0
        for y in 0..<maxTop {
            if isRowMostlyStatic(y) {
                topBar = y + 1
                consecutiveMoving = 0
            } else if y < statusBarZone {
                continue
            } else {
                consecutiveMoving += 1
                if consecutiveMoving >= 8 {
                    break
                }
            }
        }
        if topBar > 16 {
            topBar = min(maxTop, topBar + 6)
        } else {
            topBar = 0
        }

        // 从底部向上扫描（可完整覆盖微信语音/文字输入框 + 小白条）
        var bottomBar = 0
        consecutiveMoving = 0
        for offset in 0..<maxBottom {
            let y = height - 1 - offset
            if isRowMostlyStatic(y) {
                bottomBar = offset + 1
                consecutiveMoving = 0
            } else {
                consecutiveMoving += 1
                if consecutiveMoving >= 8 {
                    break
                }
            }
        }
        if bottomBar > 16 {
            bottomBar = min(maxBottom, bottomBar + 6)
        } else {
            bottomBar = 0
        }

        return (topBar, bottomBar)
    }

    // MARK: - 2. 过滤切屏动画与控制中心杂帧，锁定最长连续目标窗口

    private static func filterTargetSessionFrames(
        grayBuffers: [GrayBuffer],
        topBar: Int,
        bottomBar: Int
    ) -> [Int] {
        let n = grayBuffers.count
        guard n >= 4, (topBar >= 24 || bottomBar >= 24) else {
            return Array(0..<n)
        }

        let height = grayBuffers[0].height
        // 选取会话中段一帧作为目标 App 顶/底栏参考模板
        let refIdx = n / 2
        let ref = grayBuffers[refIdx]

        func chromeMatchesRef(_ idx: Int) -> Bool {
            let cand = grayBuffers[idx]
            var checks = 0
            var totalDiff = 0.0

            if topBar >= 24 {
                // 跳过最顶上 5% 状态栏时钟，对比导航栏主区域
                let tStart = min(topBar - 1, Int(Double(height) * 0.05))
                let tEnd = max(tStart + 1, topBar - 6)
                if tEnd > tStart + 4 {
                    totalDiff += regionMeanDiff(ref, cand, startY: tStart, endY: tEnd, rowStep: 2)
                    checks += 1
                }
            }
            if bottomBar >= 24 {
                let bStart = height - bottomBar + 6
                let bEnd = height - 4
                if bEnd > bStart + 4 {
                    totalDiff += regionMeanDiff(ref, cand, startY: bStart, endY: bEnd, rowStep: 2)
                    checks += 1
                }
            }
            guard checks > 0 else { return true }
            return (totalDiff / Double(checks)) < 16.0
        }

        // 找出匹配目标顶/底栏的最长连续帧区间
        var bestStart = 0
        var bestLen = 0
        var curStart = -1

        for i in 0..<n {
            if chromeMatchesRef(i) {
                if curStart == -1 { curStart = i }
                let len = i - curStart + 1
                if len > bestLen {
                    bestLen = len
                    bestStart = curStart
                }
            } else {
                curStart = -1
            }
        }

        if bestLen >= 2 {
            return Array(bestStart..<(bestStart + bestLen))
        }
        return Array(0..<n)
    }

    // MARK: - 3. 检测是否反向滚动（例如在聊天中从下往上翻看历史消息）

    private static func detectReverseScrollDirection(
        grayBuffers: [GrayBuffer],
        contentTop: Int,
        contentHeight: Int
    ) -> Bool {
        let n = grayBuffers.count
        guard n >= 2 else { return false }

        var forwardVotes = 0
        var reverseVotes = 0
        let sampleStep = max(1, (n - 1) / 8)

        var i = 0
        while i < n - 1 {
            let a = grayBuffers[i]
            let b = grayBuffers[i + 1]
            let fwd = findForwardOverlap(prev: a, curr: b, contentTop: contentTop, contentHeight: contentHeight)
            let rev = findForwardOverlap(prev: b, curr: a, contentTop: contentTop, contentHeight: contentHeight)

            if let f = fwd, f.shift >= 12 {
                if let r = rev, r.shift >= 12 {
                    if f.error <= r.error { forwardVotes += 1 } else { reverseVotes += 1 }
                } else {
                    forwardVotes += 1
                }
            } else if let r = rev, r.shift >= 12 {
                reverseVotes += 1
            }
            i += sampleStep
        }

        return reverseVotes > forwardVotes
    }

    // MARK: - 4. 严格垂直重叠匹配（粗搜 + 像素精搜 + 深色模式防误匹配）

    private static func findForwardOverlap(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int
    ) -> OverlapMatch? {
        // 重叠区至少占可视区的 14%（且 >= 60px），最多 99%
        let minOverlap = max(60, Int(Double(contentHeight) * 0.14))
        let maxOverlap = Int(Double(contentHeight) * 0.99)
        guard minOverlap < maxOverlap else { return nil }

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
            if err < 20.0 {
                candidates.append((ov, err))
            }
            ov += coarseStep
        }

        guard !candidates.isEmpty else { return nil }

        // 取误差最小的 5 个候选位置做 1px 精搜
        let topCandidates = candidates.sorted { $0.score < $1.score }.prefix(5)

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

        guard bestError < 13.5 else { return nil }
        let shift = contentHeight - bestOverlap
        return OverlapMatch(shift: shift, overlap: bestOverlap, error: bestError)
    }

    /// 计算 prev 底部 overlap 行与 curr 顶部 overlap 行的匹配误差（对深色/纯色空白加梯度验证）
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
        var edgeDiffSum = 0
        var edgeCount = 0

        var r = 0
        while r < overlap {
            let pRow = (prevStartY + r) * w
            let cRow = (currStartY + r) * w
            var prevLuma = Int(prev.pixels[pRow])

            var x = 0
            while x < w {
                let pv = Int(prev.pixels[pRow + x])
                let cv = Int(curr.pixels[cRow + x])
                let diff = abs(pv - cv)
                sumDiff += diff
                sampleCount += 1

                // 统计有明显水平边缘/文字气泡边界的像素误差，避免深色纯背景误匹配
                if abs(pv - prevLuma) >= 12 {
                    edgeDiffSum += diff
                    edgeCount += 1
                }
                prevLuma = pv
                x += colStep
            }
            r += rowStep
        }

        guard sampleCount > 0 else { return 255.0 }
        let mad = Double(sumDiff) / Double(sampleCount)

        // 如果重叠区有足够文字/气泡边缘，把边缘误差按权重计入；若几乎纯色，加惩罚防止误匹配
        if edgeCount >= max(12, sampleCount / 40) {
            let edgeMad = Double(edgeDiffSum) / Double(edgeCount)
            return mad * 0.55 + edgeMad * 0.45
        } else {
            return mad + 8.0
        }
    }

    private static func regionMeanDiff(_ a: GrayBuffer, _ b: GrayBuffer, startY: Int, endY: Int, rowStep: Int) -> Double {
        let w = a.width
        let sY = max(0, min(startY, a.height - 1))
        let eY = max(sY + 1, min(endY, a.height))
        var total = 0
        var count = 0
        var y = sY
        while y < eY {
            let row = y * w
            for x in 0..<w {
                total += abs(Int(a.pixels[row + x]) - Int(b.pixels[row + x]))
                count += 1
            }
            y += rowStep
        }
        return count > 0 ? Double(total) / Double(count) : 255.0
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

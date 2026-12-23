import UIKit
import CoreGraphics

/// 长截图拼接配置
struct StitchOptions {
    /// 自动检测并隐藏滚动过程中的固定顶栏（状态栏/导航栏）和固定底栏（输入框/TabBar/悬浮胶囊/指示条）
    var removeStickyBars: Bool = true
    /// 最大输出高度（像素），防止超长图触发系统内存限制
    var maxOutputHeight: Int = 30000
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

/// 纯 Swift + CoreGraphics 通用滚动长图拼接引擎
/// 适配：微信、QQ、Gemini、ChatGPT、Claude、Safari、Chrome、小红书、知乎、B站、备忘录等主流 App
/// 支持：细体纯文本/深浅色模式/悬浮半透明胶囊底栏/渐变遮罩/浮动按钮/双向滚动/自动剔除切屏杂帧
final class ImageStitcher {

    private struct GrayBuffer {
        let width: Int
        let height: Int
        let pixels: [UInt8]
        /// 每行的水平梯度能量（用于区分文字/气泡/图片行与纯色留白行）
        let rowEnergy: [Double]
        /// 每行的平均亮度（用于快速 1D 粗对齐）
        let rowMean: [Double]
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
        /// 综合匹配误差（越小越好）
        let error: Double
        /// 归一化互相关系数（-1...1，越大越好，用于抗亮度偏移/半透明渐变）
        let ncc: Double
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

        progress?(0.04, "正在分析画面特征 (0/\(imageURLs.count))...")

        // 提高采样宽度至 160px，并裁掉左侧 3%（返回手势区）与右侧 7%（滚动条），显著提升 Gemini/Safari 等细体文字识别精度
        let sampleW = 160
        var allGrays: [GrayBuffer] = []
        var allIndices: [Int] = []

        for (idx, url) in imageURLs.enumerated() {
            autoreleasepool {
                if let ui = UIImage(contentsOfFile: url.path),
                   let cg = normalizeToUpCGImage(ui) {
                    if abs(cg.width - baseWidth) <= 4 && abs(cg.height - baseHeight) <= 4 {
                        if let gray = makeGrayscaleStrip(
                            from: cg,
                            targetWidth: sampleW,
                            cropLeftRatio: 0.03,
                            cropRightRatio: 0.07
                        ) {
                            allGrays.append(gray)
                            allIndices.append(idx)
                        }
                    }
                }
            }
            let p = 0.04 + 0.28 * Double(idx + 1) / Double(imageURLs.count)
            progress?(p, "正在分析画面特征 (\(idx + 1)/\(imageURLs.count))...")
        }

        guard allGrays.count >= 2 else {
            return StitchResult(image: firstUI, sourceFrameCount: imageURLs.count, usedFrameCount: 1, detectedTopBarPx: 0, detectedBottomBarPx: 0)
        }

        // 步骤 1：自适应检测固定顶栏与底栏（兼容实心导航栏、悬浮胶囊输入框、渐变底栏）
        var topBar = 0
        var bottomBar = 0
        if options.removeStickyBars {
            progress?(0.34, "正在识别固定顶栏与底栏...")
            let bars = detectStickyBarsAdaptive(grayBuffers: allGrays)
            topBar = bars.top
            bottomBar = bars.bottom
        }

        // 步骤 2：温和过滤切屏/控制中心杂帧（容忍悬浮半透明栏随滚动产生的微小透光变化，绝不误删 Gemini 会话）
        progress?(0.38, "正在过滤切屏与控制中心杂帧...")
        let filteredPositions = filterTargetSessionFramesSafely(
            grayBuffers: allGrays,
            topBar: topBar,
            bottomBar: bottomBar
        )

        var sessionGrays = filteredPositions.map { allGrays[$0] }
        var sessionIndices = filteredPositions.map { allIndices[$0] }

        // 过滤后再精算一次顶底栏
        if options.removeStickyBars && sessionGrays.count >= 2 {
            let refined = detectStickyBarsAdaptive(grayBuffers: sessionGrays)
            if refined.top > 0 { topBar = refined.top }
            if refined.bottom > 0 { bottomBar = refined.bottom }
        }

        // 安全边界保护：绝不裁掉超过屏幕 50% 的内容区域
        let maxAllowedTop = Int(Double(baseHeight) * 0.22)
        let maxAllowedBottom = Int(Double(baseHeight) * 0.24)
        let clampedTop = min(topBar, maxAllowedTop)
        let clampedBottom = min(bottomBar, maxAllowedBottom)
        let remaining = baseHeight - clampedTop - clampedBottom

        let safeTop: Int
        let safeBottom: Int
        if remaining >= Int(Double(baseHeight) * 0.50) {
            safeTop = clampedTop
            safeBottom = clampedBottom
        } else {
            // 极端留白场景（如极简文字页）回退到保守安全区（状态栏 + 底部小白条）
            safeTop = options.removeStickyBars ? Int(Double(baseHeight) * 0.055) : 0
            safeBottom = options.removeStickyBars ? Int(Double(baseHeight) * 0.035) : 0
        }
        let safeContentH = baseHeight - safeTop - safeBottom

        guard sessionGrays.count >= 2 else {
            let singleURL = imageURLs[sessionIndices.first ?? 0]
            let img = UIImage(contentsOfFile: singleURL.path) ?? firstUI
            return StitchResult(image: img, sourceFrameCount: imageURLs.count, usedFrameCount: 1, detectedTopBarPx: safeTop, detectedBottomBarPx: safeBottom)
        }

        // 步骤 3：检测滚动主方向（支持从上往下读，也支持聊天从下往上翻旧消息）
        progress?(0.43, "正在检测页面滚动方向...")
        let isScrollingUpwardToOlder = detectReverseScrollDirection(
            grayBuffers: sessionGrays,
            contentTop: safeTop,
            contentHeight: safeContentH
        )
        if isScrollingUpwardToOlder {
            sessionGrays.reverse()
            sessionIndices.reverse()
        }

        // 步骤 4：多策略无缝重叠对齐（1D 梯度粗筛 + 2D 精搜 + NCC 抗渐变校验 + 悬浮元素内缩保护）
        var slices: [FrameSlice] = []
        slices.append(FrameSlice(frameIndex: sessionIndices[0], sourceY: 0, height: safeTop + safeContentH))

        var lastAcceptedPos = 0
        var usedCount = 1
        var consecutiveSkips = 0

        for i in 1..<sessionGrays.count {
            let p = 0.45 + 0.37 * Double(i) / Double(sessionGrays.count)
            progress?(p, "正在无缝对齐页面内容 (\(i)/\(sessionGrays.count - 1))...")

            let prevGray = sessionGrays[lastAcceptedPos]
            let currGray = sessionGrays[i]

            if let match = findForwardOverlapUniversal(
                prev: prevGray,
                curr: currGray,
                contentTop: safeTop,
                contentHeight: safeContentH
            ) {
                consecutiveSkips = 0
                if match.shift < 10 {
                    continue
                }
                slices.append(
                    FrameSlice(
                        frameIndex: sessionIndices[i],
                        sourceY: safeTop + match.overlap,
                        height: match.shift
                    )
                )
                lastAcceptedPos = i
                usedCount += 1
            } else {
                consecutiveSkips += 1
                // 若连续跳帧过多且上一帧确实与当前帧差距大，尝试使用最近一帧作为恢复锚点（防止单帧异常卡死整段长图）
                if consecutiveSkips >= 5 && i >= 2 {
                    let recentAnchor = sessionGrays[i - 1]
                    if let recover = findForwardOverlapUniversal(
                        prev: recentAnchor,
                        curr: currGray,
                        contentTop: safeTop,
                        contentHeight: safeContentH
                    ), recover.shift >= 12 {
                        slices.append(
                            FrameSlice(
                                frameIndex: sessionIndices[i],
                                sourceY: safeTop + recover.overlap,
                                height: recover.shift
                            )
                        )
                        lastAcceptedPos = i
                        usedCount += 1
                        consecutiveSkips = 0
                    }
                }
            }
        }

        // 最后一帧补回底部固定栏（只保留在长图最底部一次）
        if safeBottom > 0 {
            slices.append(
                FrameSlice(
                    frameIndex: sessionIndices[lastAcceptedPos],
                    sourceY: baseHeight - safeBottom,
                    height: safeBottom
                )
            )
        }

        // 步骤 5：合成高清长截图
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

    // MARK: - 1. 自适应固定顶栏/底栏检测（兼容实心栏与悬浮胶囊栏）

    private static func detectStickyBarsAdaptive(grayBuffers: [GrayBuffer]) -> (top: Int, bottom: Int) {
        guard grayBuffers.count >= 2 else { return (0, 0) }
        let width = grayBuffers[0].width
        let height = grayBuffers[0].height

        // 筛选出中间区域有明显滚动的相邻帧对
        let midStart = Int(Double(height) * 0.28)
        let midEnd = Int(Double(height) * 0.72)
        var movingPairs: [(Int, Int)] = []

        for i in 0..<(grayBuffers.count - 1) {
            let diff = regionMeanDiff(grayBuffers[i], grayBuffers[i + 1], startY: midStart, endY: midEnd, rowStep: 6)
            if diff > 1.2 {
                movingPairs.append((i, i + 1))
            }
        }
        if movingPairs.isEmpty {
            for i in 0..<(grayBuffers.count - 1) {
                movingPairs.append((i, i + 1))
            }
        }

        let sampledPairs: [(Int, Int)]
        if movingPairs.count > 24 {
            let strideVal = Double(movingPairs.count) / 24.0
            sampledPairs = (0..<24).map { movingPairs[min(movingPairs.count - 1, Int(Double($0) * strideVal))] }
        } else {
            sampledPairs = movingPairs
        }

        let maxTop = Int(Double(height) * 0.22)
        let maxBottom = Int(Double(height) * 0.24)
        // 放宽一点阈值以兼容 Gemini 悬浮底栏/半透明顶栏，同时只检验核心宽度 10%...90% 避开边缘圆角渐变
        let xStart = width / 10
        let xEnd = width - xStart
        let xSpan = max(1, xEnd - xStart)
        let rowStaticThreshold = 4.8
        let majorityRatio = 0.58

        func isRowMostlyStatic(_ y: Int) -> Bool {
            var staticCount = 0
            let rowStart = y * width
            for (aIdx, bIdx) in sampledPairs {
                let a = grayBuffers[aIdx].pixels
                let b = grayBuffers[bIdx].pixels
                var rowDiff = 0
                for x in xStart..<xEnd {
                    rowDiff += abs(Int(a[rowStart + x]) - Int(b[rowStart + x]))
                }
                if Double(rowDiff) / Double(xSpan) < rowStaticThreshold {
                    staticCount += 1
                }
            }
            return Double(staticCount) / Double(max(1, sampledPairs.count)) >= majorityRatio
        }

        // 从顶部向下扫描（前 6% 状态栏宽容时间/信号变化）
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
                if consecutiveMoving >= 10 {
                    break
                }
            }
        }

        // 防止极简纯白/纯黑页面把空白顶部误判成超大固定顶栏：确保顶栏中确实包含静态 UI 特征或不超过合理导航高度
        let normalMaxNavTop = Int(Double(height) * 0.14)
        if topBar > normalMaxNavTop {
            // 若超过常见导航栏高度，仅保留有明显 UI 线条/文字的最靠下位置 + 少量缓冲，否则收回到状态栏
            let ref = grayBuffers[grayBuffers.count / 2]
            var lastFeatureY = 0
            for y in statusBarZone..<min(topBar, maxTop) {
                if ref.rowEnergy[y] > 2.2 {
                    lastFeatureY = y
                }
            }
            topBar = lastFeatureY > statusBarZone ? min(maxTop, lastFeatureY + 12) : statusBarZone
        } else if topBar > 16 {
            topBar = min(maxTop, topBar + 6)
        } else {
            topBar = 0
        }

        // 从底部向上扫描（适配微信输入框 + Gemini 悬浮胶囊 + 小白条）
        var bottomBar = 0
        let homeIndicatorZone = Int(Double(height) * 0.038)
        consecutiveMoving = 0
        for offset in 0..<maxBottom {
            let y = height - 1 - offset
            if isRowMostlyStatic(y) {
                bottomBar = offset + 1
                consecutiveMoving = 0
            } else if offset < homeIndicatorZone {
                continue
            } else {
                consecutiveMoving += 1
                if consecutiveMoving >= 12 {
                    break
                }
            }
        }

        // 同样防止极简页把纯色底空白误当成巨型底栏
        let normalMaxBottom = Int(Double(height) * 0.16)
        if bottomBar > normalMaxBottom {
            let ref = grayBuffers[grayBuffers.count / 2]
            var highestFeatureOffset = 0
            for offset in homeIndicatorZone..<min(bottomBar, maxBottom) {
                let y = height - 1 - offset
                if ref.rowEnergy[y] > 2.2 {
                    highestFeatureOffset = offset
                }
            }
            bottomBar = highestFeatureOffset > homeIndicatorZone ? min(maxBottom, highestFeatureOffset + 14) : homeIndicatorZone
        } else if bottomBar > 16 {
            bottomBar = min(maxBottom, bottomBar + 6)
        } else {
            bottomBar = 0
        }

        return (topBar, bottomBar)
    }

    // MARK: - 2. 温和会话过滤（只踢掉真正的切屏/控制中心杂帧，保护半透明 App）

    private static func filterTargetSessionFramesSafely(
        grayBuffers: [GrayBuffer],
        topBar: Int,
        bottomBar: Int
    ) -> [Int] {
        let n = grayBuffers.count
        guard n >= 5, (topBar >= 40 || bottomBar >= 40) else {
            return Array(0..<n)
        }

        let height = grayBuffers[0].height
        let refIdx = n / 2
        let ref = grayBuffers[refIdx]

        // 计算每帧与参考帧在顶/底栏的差异
        func chromeDiff(_ idx: Int) -> Double {
            let cand = grayBuffers[idx]
            var checks = 0
            var totalDiff = 0.0

            if topBar >= 40 {
                let tStart = min(topBar - 1, Int(Double(height) * 0.055))
                let tEnd = max(tStart + 1, topBar - 6)
                if tEnd > tStart + 6 {
                    totalDiff += regionMeanDiff(ref, cand, startY: tStart, endY: tEnd, rowStep: 2)
                    checks += 1
                }
            }
            if bottomBar >= 40 {
                let bStart = height - bottomBar + 6
                let bEnd = height - 8
                if bEnd > bStart + 6 {
                    totalDiff += regionMeanDiff(ref, cand, startY: bStart, endY: bEnd, rowStep: 2)
                    checks += 1
                }
            }
            guard checks > 0 else { return 0.0 }
            return totalDiff / Double(checks)
        }

        // 放宽阈值至 26.0，兼容 Gemini/Safari/小红书 滚动时悬浮栏背后的背景透光与微变
        let flags = (0..<n).map { chromeDiff($0) < 26.0 }

        // 寻找最长连续区间（允许中间夹杂最多 1 帧轻微闪变不打断会话）
        var bestStart = 0
        var bestLen = 0
        var curStart = -1
        var gapCount = 0

        for i in 0..<n {
            if flags[i] {
                if curStart == -1 { curStart = i }
                gapCount = 0
                let len = i - curStart + 1
                if len > bestLen {
                    bestLen = len
                    bestStart = curStart
                }
            } else {
                gapCount += 1
                if gapCount > 1 {
                    curStart = -1
                    gapCount = 0
                }
            }
        }

        // 安全回退：如果过滤后丢掉了超过 45% 的帧，说明该 App 顶/底栏可能是动态变化的（如 Safari/Gemini 伸缩/渐变），保留全部帧交给重叠匹配器自动过滤杂帧
        if bestLen >= 2 && Double(bestLen) >= Double(n) * 0.55 {
            var result: [Int] = []
            for i in bestStart..<(bestStart + bestLen) {
                if flags[i] {
                    result.append(i)
                }
            }
            if result.count >= 2 {
                return result
            }
        }
        return Array(0..<n)
    }

    // MARK: - 3. 双向滚动方向检测

    private static func detectReverseScrollDirection(
        grayBuffers: [GrayBuffer],
        contentTop: Int,
        contentHeight: Int
    ) -> Bool {
        let n = grayBuffers.count
        guard n >= 2 else { return false }

        var forwardVotes = 0
        var reverseVotes = 0
        let sampleStep = max(1, (n - 1) / 10)

        var i = 0
        while i < n - 1 {
            let a = grayBuffers[i]
            let b = grayBuffers[i + 1]
            let fwd = findForwardOverlapUniversal(prev: a, curr: b, contentTop: contentTop, contentHeight: contentHeight)
            let rev = findForwardOverlapUniversal(prev: b, curr: a, contentTop: contentTop, contentHeight: contentHeight)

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

    // MARK: - 4. 通用重叠匹配（适配聊天气泡 + 细体纯文本 + 悬浮渐变 + 暗黑模式）

    private static func findForwardOverlapUniversal(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int
    ) -> OverlapMatch? {
        // 允许更小重叠（最小 8% 高度，且 >= 48px），兼容较快下滑操作
        let minOverlap = max(48, Int(Double(contentHeight) * 0.08))
        let maxOverlap = Int(Double(contentHeight) * 0.99)
        guard minOverlap < maxOverlap else { return nil }

        // 第一轮：完整可视内容区（带轻量内缩避开顶部渐变和底部悬浮按钮）
        let topInset = min(Int(Double(contentHeight) * 0.045), 60)
        let bottomInset = min(Int(Double(contentHeight) * 0.065), 90)
        if let m = matchOverlapWithInsets(
            prev: prev,
            curr: curr,
            contentTop: contentTop,
            contentHeight: contentHeight,
            minOverlap: minOverlap,
            maxOverlap: maxOverlap,
            topInset: topInset,
            bottomInset: bottomInset
        ) {
            return m
        }

        // 第二轮兜底：若存在大面积悬浮遮罩/“回到底部”按钮/折叠工具栏，尝试加大内缩匹配核心正文区
        let deepTopInset = min(Int(Double(contentHeight) * 0.09), 140)
        let deepBottomInset = min(Int(Double(contentHeight) * 0.12), 190)
        return matchOverlapWithInsets(
            prev: prev,
            curr: curr,
            contentTop: contentTop,
            contentHeight: contentHeight,
            minOverlap: minOverlap,
            maxOverlap: maxOverlap,
            topInset: deepTopInset,
            bottomInset: deepBottomInset
        )
    }

    private static func matchOverlapWithInsets(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int,
        minOverlap: Int,
        maxOverlap: Int,
        topInset: Int,
        bottomInset: Int
    ) -> OverlapMatch? {
        // 阶段 A：1D 行亮度 + 行梯度粗搜（极速锁定所有候选位移，不受纯色背景误导）
        let coarseStep = 4
        var coarseCandidates: [(overlap: Int, score: Double)] = []

        var ov = minOverlap
        while ov <= maxOverlap {
            let score = computeCoarse1DScore(
                prev: prev,
                curr: curr,
                contentTop: contentTop,
                contentHeight: contentHeight,
                overlap: ov,
                topInset: topInset,
                bottomInset: bottomInset
            )
            if score < 24.0 {
                coarseCandidates.append((ov, score))
            }
            ov += coarseStep
        }

        guard !coarseCandidates.isEmpty else { return nil }

        // 选取 1D 得分最好的 10 个候选位置做 2D 像素精搜
        let topCandidates = coarseCandidates.sorted { $0.score < $1.score }.prefix(10)

        var bestOverlap = topCandidates[0].overlap
        var bestError = Double.greatestFiniteMagnitude
        var bestNCC = -1.0

        for cand in topCandidates {
            let searchMin = max(minOverlap, cand.overlap - coarseStep)
            let searchMax = min(maxOverlap, cand.overlap + coarseStep)
            for fineOv in searchMin...searchMax {
                let metrics = computeFine2DMetrics(
                    prev: prev,
                    curr: curr,
                    contentTop: contentTop,
                    contentHeight: contentHeight,
                    overlap: fineOv,
                    topInset: topInset,
                    bottomInset: bottomInset,
                    rowStep: 2,
                    colStep: 2
                )
                if metrics.combinedError < bestError {
                    bestError = metrics.combinedError
                    bestOverlap = fineOv
                    bestNCC = metrics.ncc
                }
            }
        }

        // 在最优位置附近 ±2px 用全分辨率 1px 步长再确认一次
        let polishMin = max(minOverlap, bestOverlap - 2)
        let polishMax = min(maxOverlap, bestOverlap + 2)
        for ov in polishMin...polishMax {
            let metrics = computeFine2DMetrics(
                prev: prev,
                curr: curr,
                contentTop: contentTop,
                contentHeight: contentHeight,
                overlap: ov,
                topInset: topInset,
                bottomInset: bottomInset,
                rowStep: 1,
                colStep: 1
            )
            if metrics.combinedError < bestError {
                bestError = metrics.combinedError
                bestOverlap = ov
                bestNCC = metrics.ncc
            }
        }

        // 判定标准（兼顾高对比度聊天 App 与细体低对比度纯文本 App如 Gemini/ChatGPT/Safari）：
        // 1. 误差极低（< 13.0）直接通过
        // 2. 误差中等（< 19.5）且归一化互相关 NCC 极高（>= 0.80），说明内容结构高度一致（抗微弱亮度/半透明渐变偏移）
        let isConfident = (bestError < 13.0 && bestNCC >= 0.45) || (bestError < 19.5 && bestNCC >= 0.80)
        guard isConfident else { return nil }

        let shift = contentHeight - bestOverlap
        return OverlapMatch(shift: shift, overlap: bestOverlap, error: bestError, ncc: bestNCC)
    }

    /// 1D 行均值 + 行梯度能量快速粗排
    private static func computeCoarse1DScore(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int,
        overlap: Int,
        topInset: Int,
        bottomInset: Int
    ) -> Double {
        let usableTop = min(topInset, max(0, overlap / 6))
        let usableBottom = min(bottomInset, max(0, overlap / 6))
        let effLen = overlap - usableTop - usableBottom
        guard effLen >= 24 else { return 255.0 }

        let pBase = contentTop + contentHeight - overlap + usableTop
        let cBase = contentTop + usableTop

        var meanDiff = 0.0
        var energyDiff = 0.0
        var activeRows = 0
        var count = 0

        var r = 0
        while r < effLen {
            let py = pBase + r
            let cy = cBase + r
            meanDiff += abs(prev.rowMean[py] - curr.rowMean[cy])
            let eDiff = abs(prev.rowEnergy[py] - curr.rowEnergy[cy])
            energyDiff += eDiff
            if prev.rowEnergy[py] > 1.8 || curr.rowEnergy[cy] > 1.8 {
                activeRows += 1
            }
            count += 1
            r += 2
        }

        guard count > 0 else { return 255.0 }
        // 若重叠区几乎完全无文字/UI变化，轻轻加惩罚避免纯色块乱吸
        let sparsityPenalty = activeRows < max(4, count / 16) ? 6.0 : 0.0
        return (meanDiff / Double(count)) * 0.55 + (energyDiff / Double(count)) * 1.15 + sparsityPenalty
    }

    /// 2D 像素精搜：同时计算 MAD、有效边缘 MAD 和归一化互相关系数 NCC
    private static func computeFine2DMetrics(
        prev: GrayBuffer,
        curr: GrayBuffer,
        contentTop: Int,
        contentHeight: Int,
        overlap: Int,
        topInset: Int,
        bottomInset: Int,
        rowStep: Int,
        colStep: Int
    ) -> (combinedError: Double, ncc: Double) {
        let w = prev.width
        let usableTop = min(topInset, max(0, overlap / 6))
        let usableBottom = min(bottomInset, max(0, overlap / 6))
        let effLen = overlap - usableTop - usableBottom
        guard effLen >= 20 else { return (255.0, -1.0) }

        let pBase = contentTop + contentHeight - overlap + usableTop
        let cBase = contentTop + usableTop

        var sumDiff = 0.0
        var edgeDiffSum = 0.0
        var edgeCount = 0
        var sampleCount = 0

        // 用于计算 NCC（抗亮度漂移/半透明蒙层）
        var sumP = 0.0
        var sumC = 0.0
        var sumPP = 0.0
        var sumCC = 0.0
        var sumPC = 0.0

        var r = 0
        while r < effLen {
            let py = pBase + r
            let cy = cBase + r
            let pRow = py * w
            let cRow = cy * w
            var prevLuma = Int(prev.pixels[pRow])

            var x = 0
            while x < w {
                let pv = Double(prev.pixels[pRow + x])
                let cv = Double(curr.pixels[cRow + x])
                let diff = abs(pv - cv)
                sumDiff += diff
                sampleCount += 1

                sumP += pv
                sumC += cv
                sumPP += pv * pv
                sumCC += cv * cv
                sumPC += pv * cv

                // 对细体文字和气泡边缘使用更灵敏的梯度阈值（>= 8）
                let pInt = Int(pv)
                if abs(pInt - prevLuma) >= 8 {
                    edgeDiffSum += diff
                    edgeCount += 1
                }
                prevLuma = pInt
                x += colStep
            }
            r += rowStep
        }

        guard sampleCount > 0 else { return (255.0, -1.0) }
        let n = Double(sampleCount)
        let mad = sumDiff / n

        // 计算 NCC
        let num = n * sumPC - sumP * sumC
        let denP = max(0.0, n * sumPP - sumP * sumP)
        let denC = max(0.0, n * sumCC - sumC * sumC)
        let den = sqrt(denP * denC)
        let ncc = den > 1e-6 ? (num / den) : 0.0

        // 如果有足够文字/边缘细节（哪怕是 Gemini 细体正文），按合理权重融合边缘误差，不再粗暴 +8.0 惩罚
        let combined: Double
        if edgeCount >= max(10, sampleCount / 55) {
            let edgeMad = edgeDiffSum / Double(edgeCount)
            combined = mad * 0.55 + edgeMad * 0.45
        } else {
            combined = mad + 3.5
        }

        return (combined, ncc)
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

    private static func makeGrayscaleStrip(
        from cgImage: CGImage,
        targetWidth: Int,
        cropLeftRatio: Double,
        cropRightRatio: Double
    ) -> GrayBuffer? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        let leftX = max(0, Int(Double(srcW) * cropLeftRatio))
        let rightCropW = max(0, Int(Double(srcW) * cropRightRatio))
        let usableSrcW = max(1, srcW - leftX - rightCropW)

        let cropped: CGImage
        if usableSrcW < srcW,
           let c = cgImage.cropping(to: CGRect(x: leftX, y: 0, width: usableSrcW, height: srcH)) {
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

        ctx.interpolationQuality = .medium
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetWidth, height: srcH))

        var rowMean = [Double](repeating: 0, count: srcH)
        var rowEnergy = [Double](repeating: 0, count: srcH)

        let invW = 1.0 / Double(targetWidth)
        let invGradW = targetWidth > 1 ? 1.0 / Double(targetWidth - 1) : 1.0

        for y in 0..<srcH {
            let rowStart = y * targetWidth
            var sum = 0
            var grad = 0
            var prevVal = Int(pixels[rowStart])
            for x in 0..<targetWidth {
                let val = Int(pixels[rowStart + x])
                sum += val
                if x > 0 {
                    grad += abs(val - prevVal)
                    prevVal = val
                }
            }
            rowMean[y] = Double(sum) * invW
            rowEnergy[y] = Double(grad) * invGradW
        }

        return GrayBuffer(width: targetWidth, height: srcH, pixels: pixels, rowEnergy: rowEnergy, rowMean: rowMean)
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

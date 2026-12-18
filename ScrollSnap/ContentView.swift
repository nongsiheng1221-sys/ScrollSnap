import SwiftUI
import PhotosUI
import UserNotifications

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    @State private var removeStickyBars: Bool = true
    @State private var pendingFrameCount: Int = 0
    @State private var isStitching: Bool = false
    @State private var stitchProgress: Double = 0
    @State private var stitchStatusText: String = ""
    @State private var errorMessage: String?

    @State private var stitchResult: StitchResult?
    @State private var showResultSheet: Bool = false

    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // 0. 共享容器诊断提示（仅当 App Group 异常时高亮提醒）
                    if !AppGroupConfig.isContainerAvailable {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("未检测到共享容器（App Group）")
                                    .font(.subheadline.weight(.semibold))
                                Text("自签工具可能移除了 App Group 权限，录屏帧无法传回主 App。请改用 SideStore / AltStore 并选择保留扩展。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color.orange.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }

                    // 1. 核心功能卡片：滚动录屏长截图（仿 Picsew）
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Image(systemName: "record.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("滚动长截图（录屏模式）")
                                    .font(.headline)
                                Text("开启录屏 → 切到目标 App 匀速下滑 → 停止录屏点通知自动拼接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        // 叠加 RPSystemBroadcastPickerView 的大按钮
                        ZStack {
                            HStack(spacing: 8) {
                                Image(systemName: "play.circle.fill")
                                    .font(.title3)
                                Text("开始滚动截屏")
                                    .font(.headline)
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.accentColor)
                            .clipShape(RoundedRectangle(cornerRadius: 14))

                            BroadcastPickerView(preferredExtension: AppGroupConfig.broadcastExtensionBundleID)
                                .frame(maxWidth: .infinity)
                                .frame(height: 52)
                        }

                        if pendingFrameCount > 0 {
                            HStack {
                                Label("检测到上次录制了 \(pendingFrameCount) 帧", systemImage: "sparkles")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.blue)
                                Spacer()
                                Button("立即拼接") {
                                    stitchRecordedFrames()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isStitching)
                            }
                            .padding(12)
                            .background(Color.blue.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // 2. 备选功能卡片：从相册手动选图拼接
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.title2)
                                .foregroundStyle(.indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("相册多图自动拼接")
                                    .font(.headline)
                                Text("按顺序选择 2 张及以上带重叠区域的截图，自动去重拼接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        PhotosPicker(
                            selection: $selectedPhotoItems,
                            maxSelectionCount: 30,
                            matching: .images,
                            photoLibrary: .shared()
                        ) {
                            Label("从相册选择截图", systemImage: "plus.rectangle.on.rectangle")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isStitching)
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // 3. 拼接设置
                    VStack(spacing: 12) {
                        Toggle(isOn: $removeStickyBars) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动去除固定顶栏/底栏")
                                    .font(.subheadline.weight(.medium))
                                Text("智能隐藏重复的状态栏、导航栏与底部 Tab 栏")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // 4. 拼接进度或错误提示
                    if isStitching {
                        VStack(spacing: 10) {
                            ProgressView(value: stitchProgress, total: 1.0)
                                .tint(.accentColor)
                            Text(stitchStatusText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    if let err = errorMessage {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .background(Color.red.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    // 5. 使用小贴士与诊断信息
                    VStack(alignment: .leading, spacing: 6) {
                        Text("使用技巧")
                            .font(.subheadline.weight(.semibold))
                        Text("1. 也可以在 iPhone 控制中心长按「屏幕录制」图标，选择 ScrollSnap 直接开录。")
                        Text("2. 滚动页面时保持匀速慢滑（每次滑动留出约 20%~30% 重叠内容），拼接最精准。")
                        Text("3. 滑到底部后点击状态栏红点/灵动岛停止录制，点击弹出的横幅通知或切回本 App 会自动开始拼接。")
                        Divider().padding(.vertical, 4)
                        Text("共享组：\(AppGroupConfig.resolvedGroupID)（\(AppGroupConfig.isContainerAvailable ? "正常" : "不可用")）")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("ScrollSnap 长截图")
            .onAppear {
                requestNotificationPermission()
                checkPendingRecording(autoStitchIfFinished: true)
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active {
                    checkPendingRecording(autoStitchIfFinished: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .scrollSnapTriggerStitch)) { _ in
                checkPendingRecording(autoStitchIfFinished: true, forceTrigger: true)
            }
            .onChange(of: selectedPhotoItems) { newItems in
                guard !newItems.isEmpty else { return }
                loadAndStitchSelectedPhotos(items: newItems)
            }
            .sheet(isPresented: $showResultSheet) {
                if let result = stitchResult {
                    ResultPreviewView(result: result)
                }
            }
        }
    }

    // MARK: - 逻辑方法

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func checkPendingRecording(autoStitchIfFinished: Bool, forceTrigger: Bool = false) {
        let urls = AppGroupConfig.sortedFrameURLs()
        pendingFrameCount = urls.count

        guard autoStitchIfFinished, !isStitching, urls.count >= 2 else { return }

        if forceTrigger {
            stitchRecordedFrames()
            return
        }

        if let status = AppGroupConfig.readSessionStatus() {
            let stale = (Date().timeIntervalSince1970 - status.updatedAt) > 2.0
            if status.finished || !status.isRecording || stale {
                stitchRecordedFrames()
            }
        } else {
            // 状态文件缺失但已有 >= 2 帧，直接触发拼接兜底
            stitchRecordedFrames()
        }
    }

    private func stitchRecordedFrames() {
        let urls = AppGroupConfig.sortedFrameURLs()
        guard !urls.isEmpty else { return }

        isStitching = true
        errorMessage = nil
        stitchProgress = 0.02
        stitchStatusText = "准备拼接 \(urls.count) 帧画面..."

        let options = StitchOptions(removeStickyBars: removeStickyBars)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try ImageStitcher.stitch(imageURLs: urls, options: options) { progress, text in
                    DispatchQueue.main.async {
                        self.stitchProgress = progress
                        self.stitchStatusText = text
                    }
                }
                // 拼接完成后清理临时录制帧，标记会话已消费
                AppGroupConfig.clearSessionFrames()
                AppGroupConfig.writeSessionStatus(
                    CaptureSessionStatus(isRecording: false, frameCount: 0, updatedAt: Date().timeIntervalSince1970, finished: false)
                )

                DispatchQueue.main.async {
                    self.isStitching = false
                    self.pendingFrameCount = 0
                    self.stitchResult = result
                    self.showResultSheet = true
                }
            } catch {
                DispatchQueue.main.async {
                    self.isStitching = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func loadAndStitchSelectedPhotos(items: [PhotosPickerItem]) {
        isStitching = true
        errorMessage = nil
        stitchProgress = 0.05
        stitchStatusText = "正在读取相册图片..."
        let options = StitchOptions(removeStickyBars: removeStickyBars)

        Task {
            var loadedImages: [UIImage] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    loadedImages.append(img)
                }
            }

            await MainActor.run {
                selectedPhotoItems = []
            }

            guard loadedImages.count >= 2 else {
                await MainActor.run {
                    isStitching = false
                    errorMessage = "请至少选择 2 张截图进行拼接。"
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try ImageStitcher.stitch(images: loadedImages, options: options) { progress, text in
                        DispatchQueue.main.async {
                            self.stitchProgress = progress
                            self.stitchStatusText = text
                        }
                    }
                    DispatchQueue.main.async {
                        self.isStitching = false
                        self.stitchResult = result
                        self.showResultSheet = true
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.isStitching = false
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

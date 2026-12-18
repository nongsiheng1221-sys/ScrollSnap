import SwiftUI
import Photos

/// 长截图结果预览、裁剪、保存相册与分享页面
struct ResultPreviewView: View {
    let result: StitchResult
    @Environment(\.dismiss) private var dismiss

    @State private var isSaving = false
    @State private var saveMessage: String?
    @State private var showShareSheet = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 统计信息栏
                HStack(spacing: 16) {
                    Label("\(result.usedFrameCount)/\(result.sourceFrameCount) 帧", systemImage: "square.stack.3d.up")
                    Label("\(Int(result.image.size.width)) × \(Int(result.image.size.height))", systemImage: "aspectratio")
                    if result.detectedTopBarPx > 0 || result.detectedBottomBarPx > 0 {
                        Label("已去顶/底栏", systemImage: "scissors")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color(.secondarySystemBackground))

                // 可滚动长图预览区
                ScrollView([.vertical]) {
                    Image(uiImage: result.image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 16)
                }
                .background(Color(.systemGroupedBackground))

                // 底部操作栏
                VStack(spacing: 10) {
                    if let msg = saveMessage {
                        Text(msg)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.green)
                    }

                    HStack(spacing: 12) {
                        Button {
                            showShareSheet = true
                        } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            saveToPhotos()
                        } label: {
                            if isSaving {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            } else {
                                Label("保存到相册", systemImage: "photo.badge.arrow.down")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSaving)
                    }
                }
                .padding()
                .background(.ultraThinMaterial)
            }
            .navigationTitle("长截图预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showShareSheet) {
                ActivityShareSheet(items: [result.image])
            }
        }
    }

    private func saveToPhotos() {
        isSaving = true
        saveMessage = nil

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    isSaving = false
                    saveMessage = "没有相册写入权限，请在系统设置中开启。"
                }
                return
            }

            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: result.image)
            }) { success, error in
                DispatchQueue.main.async {
                    isSaving = false
                    if success {
                        saveMessage = "已成功保存到系统相册！"
                    } else {
                        saveMessage = "保存失败：\(error?.localizedDescription ?? "未知错误")"
                    }
                }
            }
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

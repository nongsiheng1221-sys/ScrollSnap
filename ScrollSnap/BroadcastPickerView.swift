import SwiftUI
import ReplayKit

/// 封装 iOS 原生录屏广播选择器，点击直接拉起 ScrollSnap 滚动长截图扩展
struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false

        // 隐藏原生粗糙小图标，由外层 SwiftUI 按钮统一样式，保留点击透传
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.setImage(nil, for: .normal)
                button.setImage(nil, for: .selected)
                button.backgroundColor = .clear
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
    }
}

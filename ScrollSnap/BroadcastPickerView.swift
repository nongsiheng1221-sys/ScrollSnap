import SwiftUI
import ReplayKit

/// 封装 iOS 原生录屏广播选择器：让点击热区铺满整个按钮，避免原生小图标热区漏点
final class FullAreaBroadcastPickerView: UIView {
    let picker = RPSystemBroadcastPickerView(frame: .zero)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        picker.showsMicrophoneButton = false
        picker.backgroundColor = .clear
        addSubview(picker)
        hidePickerDefaultImage()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        picker.frame = bounds
        for subview in picker.subviews {
            subview.frame = picker.bounds
            if let button = subview as? UIButton {
                button.setImage(nil, for: .normal)
                button.setImage(nil, for: .selected)
                button.backgroundColor = .clear
            }
        }
    }

    private func hidePickerDefaultImage() {
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.setImage(nil, for: .normal)
                button.setImage(nil, for: .selected)
                button.backgroundColor = .clear
            }
        }
    }
}

struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> FullAreaBroadcastPickerView {
        let container = FullAreaBroadcastPickerView(frame: .zero)
        container.picker.preferredExtension = preferredExtension
        return container
    }

    func updateUIView(_ uiView: FullAreaBroadcastPickerView, context: Context) {
        uiView.picker.preferredExtension = preferredExtension
    }
}

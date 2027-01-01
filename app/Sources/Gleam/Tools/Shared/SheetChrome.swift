import SwiftUI

// 表单和弹出面板的外观、Esc：全应用一个样子，只在这里写一份。

enum PanelInk {
    /// 表单和面板的底色。
    static let top = Color(hex: 0x141A2E), bottom = Color(hex: 0x0B0F1C)
    static var fill: LinearGradient { LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom) }
}

extension View {
    /// 表单：深色渐变底，Esc 等于取消。
    /// Esc 挂两份：onExitCommand 要有焦点才生效，看不见的 cancelAction 按钮在刚打开、焦点还没落下时也管用。
    func toolSheet(width: CGFloat, onCancel: @escaping () -> Void) -> some View {
        padding(22)
            .frame(width: width)
            .background(PanelInk.fill)
            .background {
                Button("", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .onExitCommand(perform: onCancel)
            .preferredColorScheme(.dark)
    }
}

extension View {
    /// 弹出面板：和表单同一个底色。底色往外多铺一截，面板的小箭头也是同一个颜色。
    func popoverPanel() -> some View {
        background { PanelInk.top.padding(-40) }.preferredColorScheme(.dark)
    }
}

/// 表单里的「取消」：默认按钮，回车只会取消。
struct SheetCancelButton: View {
    var title = "取消"
    var hint = "不移动任何东西"
    var action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.rounded(14, .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 9)
                .background(Capsule().fill(.white.opacity(0.16)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.45), lineWidth: 1.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
        .keyboardShortcut(.defaultAction)
        .accessibilityHint(hint)
    }
}

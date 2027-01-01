import SwiftUI

// 标题区最右边那两个圆按钮：重新扫描、移走记录。每个工具页都在同一个位置，由 ToolHeader 统一放上去。

/// 32 pt 的玻璃圆按钮。
struct RoundButton: View {
    var symbol: String
    var label: String
    var help: String
    var action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.dim(0.92))
                .frame(width: 32, height: 32)
                .background(Circle().fill(.white.opacity(hover ? 0.18 : 0.09)))
                .overlay(Circle().strokeBorder(.white.opacity(highContrast ? 0.7 : 0.18), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .help(help)
        .accessibilityLabel(label)
    }
}

/// 重新扫描这一页（⌘R 是同一件事，见 ScanMenuItems）+ 移走记录（⌘9）。
struct PageTools: View {
    let page: ToolPage
    /// 还没有结果的时候（空状态、正在扫）页面中间有自己的按钮，这里不再放一个。
    var rescan: Bool
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        HStack(spacing: 8) {
            if rescan {
                RoundButton(symbol: "arrow.clockwise", label: "重新扫描", help: "重新扫描（⌘R）") {
                    Sound.play(.click, volume: 0.5)
                    tools.rescan(page)
                }
                .disabled(tools.isBusy(page) || tools.trash.busy)
                .transition(.opacity)
            }
            RoundButton(symbol: "clock.arrow.circlepath", label: "移走记录", help: "移走记录：看移走过什么，放回原处（⌘9）") {
                Sound.play(.click, volume: 0.5)
                tools.showHistory = true
            }
            .disabled(tools.trash.pending != nil)
        }
    }
}

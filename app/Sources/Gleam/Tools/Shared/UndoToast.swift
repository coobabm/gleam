import SwiftUI

// 底部提示条：「已移到废纸篓 · 撤销」显示 8 秒。⌘Z 由 ToolHost 的 UndoKey 接住（菜单里那一项也能点），提示条收起以后也管用；
// 也用来显示被拒绝、放回结果之类的说明。

struct UndoToast: View {
    @Environment(ToolsModel.self) private var tools
    let toast: ToolToast
    var tint: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(Circle().fill(iconColor.opacity(0.16)))
            VStack(alignment: .leading, spacing: 1) {
                Text(toast.title).font(.rounded(13, .semibold)).foregroundStyle(.white)
                if let d = toast.detail {
                    Text(d).font(.rounded(11.5)).foregroundStyle(.onPanel)
                        .lineLimit(2).truncationMode(.middle)
                }
            }
            .frame(maxWidth: 380, alignment: .leading)
            if toast.kind == .undo {
                Button {
                    Task { await tools.undo.undo() }
                } label: {
                    Label("撤销", systemImage: "arrow.uturn.backward")
                        .font(.rounded(12.5, .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(tint.opacity(0.28)))
                        .overlay(Capsule().strokeBorder(tint.opacity(0.6), lineWidth: 1))
                        .foregroundStyle(.white)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tools.undo.restoring)
                .help("放回原处（⌘Z）")
            } else if !toast.reveal.isEmpty {
                Button("在废纸篓中显示") { tools.undo.revealInTrash(toast.reveal) }
                    .buttonStyle(GhostButtonStyle())
            }
            Button {
                tools.undo.dismissToast()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.dim(0.5))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .dockBacking(cornerRadius: 22)
        .glassPanel(cornerRadius: 22, highlight: toast.kind == .warning ? Color(hex: 0xF59E0B).opacity(0.5) : nil)
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .onHover { tools.undo.pinToast($0) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(toast.title + (toast.detail.map { "，" + $0 } ?? ""))
        .onAppear {
            // 标题和说明一起念：放不回的原因、能腾出多少都在说明里
            Speak.say([toast.title, toast.detail, toast.kind == .undo ? "按 Command Z 撤销" : nil].compactMap { $0 }.joined(separator: "，"),
                      urgent: toast.kind == .warning)
        }
    }

    private var symbol: String {
        switch toast.kind {
        case .undo: return "trash.fill"
        case .info: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch toast.kind {
        case .undo: return tint
        case .info: return Color(hex: 0x34D399)
        case .warning: return Color(hex: 0xFBBF24)
        }
    }
}

extension View {
    /// 底部浮层的深色衬底，不透明：玻璃本身很透，不垫一层的话，后面的字会透出来，和上面的字叠在一起。
    func dockBacking(cornerRadius: CGFloat) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Color(hex: 0x0C1020)))
    }

    /// 列表的下沿淡出。有提示条、移走篮浮在上面时，淡到它们的上沿为止：不然边上会露出半截字。
    /// below：列表的下沿离窗口底边多远。
    func clearOfDock(top: CGFloat = 0, below: CGFloat = 0) -> some View { modifier(ClearOfDock(top: top, below: below)) }
}

private struct ClearOfDock: ViewModifier {
    @Environment(ToolsModel.self) private var tools
    var top: CGFloat
    var below: CGFloat

    func body(content: Content) -> some View {
        let dock = max(0, ToolDock.height(tools) - below)
        content.mask {
            VStack(spacing: 0) {
                if top > 0 { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: top) }
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: dock > 0 ? 26 : below > 0 ? 0 : 60)
                Color.clear.frame(height: dock)
            }
            // 跟着浮层直接换：做成动画的话整个列表每一帧都要重新过一遍遮罩
            .transaction { $0.animation = nil }
        }
    }
}

/// ToolHost 底部的浮层：提示条在上、移走篮在下。
struct ToolDock: View {
    @Environment(ToolsModel.self) private var tools
    var tint: Color

    /// 现在从窗口底边往上占多高。
    static func height(_ tools: ToolsModel) -> CGFloat {
        let basket = !tools.basket.isEmpty, toast = tools.undo.toast != nil
        guard basket || toast else { return 0 }
        return 22 + (basket ? 52 : 0) + (toast ? 48 : 0) + (basket && toast ? 10 : 0)
    }

    var body: some View {
        VStack(spacing: 10) {
            if let t = tools.undo.toast {
                UndoToast(toast: t, tint: tint)
                    .id(t.id)
                    .transition(.shift(from: CGSize(width: 0, height: 18), to: CGSize(width: 0, height: 8), fromScale: 0.96))
            }
            if !tools.basket.isEmpty || !tools.basket.flights.isEmpty {
                MoveBasketBar(tint: tint)
                    .transition(.shift(y: 24))
            }
        }
        .animation(.hit, value: tools.basket.isEmpty)
        .padding(.bottom, 22)
    }
}

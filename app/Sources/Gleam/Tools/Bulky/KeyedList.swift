import AppKit
import Observation
import SwiftUI

// 大件旧物和下载角落共用的列表外壳：滚动、键盘操作、底部渐隐。
// ↑↓ 移动，空格快速查看，回车或 ⌘⌫ 加入、移出移走篮，⌘A 选中当前列出来的全部。

/// 键盘停在哪一行。单独放一个对象：移动时只有看得见的行重算，列表本身不重算。
@MainActor
@Observable
final class ListFocus {
    var id: String?
    /// 列表现在接不接收按键。
    var active = false

    func on(_ id: String) -> Bool { active && self.id == id }
}

struct KeyedList<Content: View>: View {
    var label: String
    /// 从上到下的路径。
    var ids: [String]
    var focus: ListFocus
    /// 变了就回到顶上（换了筛选、排序）。
    var resetTick = 0
    var toggle: (String) -> Void
    var toggleAll: () -> Void
    @ViewBuilder var content: () -> Content
    @FocusState private var focused: Bool
    /// 键盘停着的那一行在第几个：它被移走以后，停到补上来的那一行。
    @State private var row = 0

    private static var topID: String { "gleam.list.top" }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    Color.clear.frame(height: 0).id(Self.topID)
                    content()
                }
                .padding(.horizontal, 22)
            }
            // 用边距而不是 padding：方向键走到下面时，停着的那一行会避开底部渐隐的那一段
            .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
            .scrollIndicators(.hidden)
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onChange(of: focused) { _, on in focus.active = on }
            .onKeyPress(.downArrow) { move(1, proxy); return .handled }
            .onKeyPress(.upArrow) { move(-1, proxy); return .handled }
            .onKeyOnce(.space) {
                guard let i = current else { return .ignored }
                QuickLook.shared.toggle(ids, at: i)
                return .handled
            }
            .onKeyOnce(.return) {
                guard let i = current else { return .ignored }
                toggle(ids[i])
                return .handled
            }
            .onDeleteKey(.command) { if let i = current { toggle(ids[i]) } }
            .onCommandKey("a", perform: toggleAll)
            .onChange(of: resetTick) { proxy.scrollTo(Self.topID, anchor: .top) }
            .onChange(of: ids) { _, now in
                guard let id = focus.id else { return }
                if let i = now.firstIndex(of: id) { row = i } else { focus.id = now.isEmpty ? nil : now[min(row, now.count - 1)] }
            }
            .clearOfDock()
            .accessibilityLabel(label)
        }
        // 一进来就能用方向键
        .onAppear { focused = true }
        .onDisappear { focus.active = false }
    }

    private var current: Int? {
        guard let id = focus.id else { return nil }
        return ids.indices.contains(row) && ids[row] == id ? row : ids.firstIndex(of: id)
    }

    private func move(_ d: Int, _ proxy: ScrollViewProxy) {
        guard !ids.isEmpty else { return }
        let n = max(0, min(ids.count - 1, (current ?? (d > 0 ? -1 : ids.count)) + d))
        guard ids[n] != focus.id else { return }
        Sound.tick()
        row = n
        focus.id = ids[n]
        withAnimation(.hitShort) { proxy.scrollTo(ids[n]) }
    }
}

/// 记着一个按钮现在在哪里（ToolHost 的坐标），给移走篮的筹码当起点。放在引用类型里：滚动时位置一直变，但不触发重画。
final class RectBox {
    fileprivate(set) var rect: CGRect?
}

extension View {
    func chipSource(_ box: RectBox) -> some View {
        background(GeometryReader { geo in
            Color.clear.onChange(of: geo.frame(in: .named(ToolHost.space)), initial: true) { _, f in
                box.rect = CGRect(x: f.midX - 50, y: f.midY - 13, width: 100, height: 26)
            }
        })
    }
}

/// 自动演示用：按每秒两千点的速度往下滚，量列表滚动的帧率。直接滚页面里的 NSScrollView，不往系统里发事件。
@MainActor
enum ScrollProbe {
    private static func room(_ s: NSScrollView) -> CGFloat { (s.documentView?.frame.height ?? 0) - s.contentView.bounds.height }

    /// 主窗口里最能滚的那个宽列表。
    private static func list() -> NSScrollView? {
        guard TestMode.on, let root = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })?.contentView else { return nil }
        var found: [NSScrollView] = []
        func look(_ v: NSView) {
            if let s = v as? NSScrollView { found.append(s) }
            v.subviews.forEach(look)
        }
        look(root)
        return found.filter { $0.frame.width > 400 }.max { room($0) < room($1) }.flatMap { room($0) > 0 ? $0 : nil }
    }

    /// 列表现在离顶上多远；没有能滚的列表时是 nil。
    static var offset: CGFloat? { list()?.contentView.bounds.origin.y }

    static func run(seconds: Double) async {
        guard let s = list() else {
            FrameMonitor.note("scroll nothing to scroll")
            return
        }
        FrameMonitor.mark("scroll")
        let start = CACurrentMediaTime(), y0 = s.contentView.bounds.origin.y
        while CACurrentMediaTime() - start < seconds {
            // 列表的高度是边滚边估出来的：每次都按现在的高度算
            let y = min(y0 + 2000 * (CACurrentMediaTime() - start), room(s))
            s.contentView.scroll(to: CGPoint(x: 0, y: y))
            s.reflectScrolledClipView(s.contentView)
            try? await Task.sleep(for: .milliseconds(4))
        }
        FrameMonitor.mark("scroll-end y=\(Int(s.contentView.bounds.origin.y)) of \(Int(room(s)))")
    }
}

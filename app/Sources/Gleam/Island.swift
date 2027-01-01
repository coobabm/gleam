import AppKit
import SwiftUI

/// 自成一块的画面：里面每动一下，只重排它自己，不连累整个窗口。给一直在慢慢动的背景用。
///
/// 里面不能用 SwiftUI 自己的动画（withAnimation、.animation、过渡）：它们的时间由外面的窗口推着走，隔开以后就停在起点。
/// 要动的东西都得自己按时间算出来，见 Paced。
struct Island<Content: View>: NSViewRepresentable {
    @ViewBuilder var content: Content

    func makeNSView(context: Context) -> IslandBox<Content> { IslandBox(content) }

    func updateNSView(_ v: IslandBox<Content>, context: Context) {
        var plain = Transaction()
        plain.disablesAnimations = true
        withTransaction(plain) { v.slot.content = content }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IslandBox<Content>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// 外面看到的是一个空壳，内容放在可观察的格子里、只写不读。直接把 NSHostingView 交出去，或者每次换它的 rootView，
/// 里面都会在外面排版的当口被算一遍，读到的节拍就记到了外面头上：每一拍又把整个窗口叫起来。
final class IslandBox<Content: View>: NSView {
    fileprivate let slot: IslandSlot<Content>

    fileprivate init(_ content: Content) {
        slot = IslandSlot(content)
        super.init(frame: .zero)
        let host = IslandHost(rootView: IslandRoot(slot: slot))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError() }

    // 只是画面，不能挡住窗口背景拖动和上面的控件。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@Observable
private final class IslandSlot<Content: View> {
    var content: Content
    init(_ content: Content) { self.content = content }
}

private struct IslandRoot<Content: View>: View {
    let slot: IslandSlot<Content>
    var body: some View { slot.content }
}

private final class IslandHost<Content: View>: NSHostingView<Content> {
    // 大小由外面给，不参与自动布局。NSHostingView 每更新一次都会声明“约束要重算”，外面听到了就把整个窗口再排一遍。
    override var needsUpdateConstraints: Bool {
        get { false }
        set {}
    }

    override var acceptsFirstResponder: Bool { false }
    // 画面底下的空白处照样能拖动窗口。
    override var mouseDownCanMoveWindow: Bool { true }
}

import SwiftUI

// 旁白、键盘、减少动态效果：每一页都要用、只在这里写一份的几样东西。

/// 说一句话给旁白听（扫完了、放回了、没有动）。提示条和页面都走这里。
/// GLEAM_FPS_LOG=1 时记一行 `speak …`，自检按它核对有没有说、说的是什么。
@MainActor
enum Speak {
    /// 最近说过的一句（自检用）。
    private(set) static var last = ""

    /// urgent：打断正在念的（出错、没有移动）。
    static func say(_ text: String, urgent: Bool = false) {
        guard !text.isEmpty else { return }
        last = text
        FrameMonitor.note("speak \(text)")
        var s = AttributedString(text)
        s.accessibilitySpeechAnnouncementPriority = urgent ? .high : .default
        AccessibilityNotification.Announcement(s).post()
    }
}

extension Sound {
    /// 逐项移动时的「嗒」：按住方向键每秒会来三十几次，全放就成了机关枪。两声之间至少隔 60 毫秒，所有列表共用一个计时。
    @MainActor
    static func tick() {
        let now = CACurrentMediaTime()
        guard now - TickGate.last >= TickGate.gap else { return }
        TickGate.last = now
        TickGate.played.append(now)
        if TickGate.played.count > 200 { TickGate.played.removeFirst(100) }
        play(.tick)
    }
}

@MainActor
private enum TickGate {
    static let gap = 0.06
    static var last = 0.0
    /// 最近响过的时刻（自检用）。
    static var played: [Double] = []
}

extension Sound {
    /// t 之后响过的「嗒」各在什么时候（自检用）。
    @MainActor
    static func ticks(since t: Double) -> [Double] { TickGate.played.filter { $0 >= t } }
}

extension View {
    /// 一次性的按键（勾选、快速查看、展开）：按住不放只算一次。
    /// 重复的那些也要接住：没人接的按键会一路传到窗口，系统替它响一串提示音。
    func onKeyOnce(_ keys: Set<KeyEquivalent>, perform action: @escaping () -> KeyPress.Result) -> some View {
        onKeyPress(keys: keys, phases: [.down, .repeat]) { $0.phase == .repeat ? .handled : action() }
    }

    func onKeyOnce(_ key: KeyEquivalent, perform action: @escaping () -> KeyPress.Result) -> some View {
        onKeyOnce([key], perform: action)
    }
}

/// 出现、消失时淡入淡出，同时挪一小段或者弹一下。系统打开「减少动态效果」时只淡入淡出：
/// 页面不用各自判断，也就不会漏掉哪一处。
struct ShiftTransition: Transition {
    /// 从哪儿来、到哪儿去（相对它自己的位置）。nil 表示原地淡入、淡出。
    var from: CGSize?
    var to: CGSize?
    var fromScale: CGFloat = 1
    var toScale: CGFloat = 1
    var anchor = UnitPoint.center

    func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(ShiftEffect(offset: phase == .willAppear ? from ?? .zero : phase == .didDisappear ? to ?? .zero : .zero,
                                     scale: phase == .willAppear ? fromScale : phase == .didDisappear ? toScale : 1, anchor: anchor,
                                     opacity: phase.isIdentity ? 1 : 0))
    }
}

private struct ShiftEffect: ViewModifier {
    var offset: CGSize
    var scale: CGFloat
    var anchor: UnitPoint
    var opacity: Double
    @Environment(\.reduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(reduceMotion ? 1 : scale, anchor: anchor)
            .opacity(opacity)
            .offset(reduceMotion ? .zero : offset)
    }
}

extension Transition where Self == ShiftTransition {
    /// 横着来、横着走。
    static func shift(x from: CGFloat? = nil, outX to: CGFloat? = nil) -> ShiftTransition {
        ShiftTransition(from: from.map { CGSize(width: $0, height: 0) }, to: to.map { CGSize(width: $0, height: 0) })
    }

    /// 竖着来、原路回去。
    static func shift(y: CGFloat) -> ShiftTransition {
        ShiftTransition(from: CGSize(width: 0, height: y), to: CGSize(width: 0, height: y))
    }

    static func shift(from: CGSize?, to: CGSize?, fromScale: CGFloat = 1, toScale: CGFloat = 1, anchor: UnitPoint = .center) -> ShiftTransition {
        ShiftTransition(from: from, to: to, fromScale: fromScale, toScale: toScale, anchor: anchor)
    }

    /// 从小一点的样子弹到原来大小，走的时候缩回去。
    static func pop(_ scale: CGFloat, _ anchor: UnitPoint = .center) -> ShiftTransition {
        ShiftTransition(fromScale: scale, toScale: scale, anchor: anchor)
    }
}

extension View {
    /// 选中底色从上一个选项滑到这一个。打开「减少动态效果」时不滑，原地换。
    func slidingMark(_ id: String, in ns: Namespace.ID) -> some View { modifier(SlidingMark(id: id, ns: ns)) }
}

private struct SlidingMark: ViewModifier {
    var id: String
    var ns: Namespace.ID
    @Environment(\.reduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceMotion { content } else { content.matchedGeometryEffect(id: id, in: ns) }
    }
}

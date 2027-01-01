import AppKit

// 星图的旁白元素：第一、二圈的扇区，最多 200 个，位置在各自的形心。
//
// 用 NSAccessibilityElement，不用一堆看不见的 SwiftUI 视图：只有旁白（或别的辅助功能）真的来问时才建，
// 平时换一层不多花一点力气。
@MainActor
final class AtlasAccessibility {
    static let limit = 200
    private var cached: [Element] = []
    private var valid = false

    func invalidate() { valid = false }

    func elements(_ model: AtlasModel, in view: AtlasMouseView) -> [Element] {
        guard model.stage == .ready, let page = model.page else { return [] }
        if valid { return cached }
        let l = page.layout
        var out: [Element] = [Element.core(model, in: view)]
        // 先第一圈（从大到小），再第二圈
        for ring in 0..<2 {
            for s in l.byRing[ring] where out.count <= Self.limit { out.append(Element.segment(Int(s), model, page, in: view)) }
        }
        cached = out
        valid = true
        return out
    }

    func element(for seg: Int, _ model: AtlasModel, in view: AtlasMouseView) -> Element? {
        elements(model, in: view).first { $0.segment == seg }
    }

    /// 中间的核心：现在这一层，按下返回上一层。
    func core(_ model: AtlasModel, in view: AtlasMouseView) -> Element? {
        elements(model, in: view).first { $0.segment == nil }
    }

    final class Element: NSAccessibilityElement {
        let segment: Int?
        private weak var model: AtlasModel?
        private weak var view: AtlasMouseView?
        /// 在地图视图自己的坐标里（y 朝下）。
        let rect: NSRect

        private init(_ segment: Int?, _ model: AtlasModel, in view: AtlasMouseView, _ rect: NSRect) {
            self.segment = segment
            self.model = model
            self.view = view
            self.rect = rect
            super.init()
            setAccessibilityRole(.button)
            setAccessibilityParent(view)
        }

        /// 屏幕上的位置，有人问的时候按视图现在在哪儿算（窗口挪了也对）。
        /// 不用 setAccessibilityFrameInParentSpace：它从左下角量起，地图视图的 y 朝下，设进去会上下颠倒。
        override func accessibilityFrame() -> NSRect {
            MainActor.assumeIsolated {
                guard let view, let window = view.window else { return .zero }
                return window.convertToScreen(view.convert(rect, to: nil))
            }
        }

        /// 不写的话默认是「不可用」，旁白会念「变暗」。
        override func isAccessibilityEnabled() -> Bool { true }

        /// 核心：现在在哪一层，按一下返回上一层。
        @MainActor
        static func core(_ model: AtlasModel, in view: AtlasMouseView) -> Element {
            let e = Element(nil, model, in: view, view.rect(center: .zero, size: CGSize(width: 90, height: 60)))
            e.setAccessibilityLabel(model.focus.name)
            e.setAccessibilityValue((model.focus.partial ? "至少 " : "") + Bytes.format(model.focus.bytes)
                + (model.focus.partial ? "，有的文件夹读不了" : ""))
            if model.crumbs.count > 1 { e.setAccessibilityHelp("按下返回上一层") }
            return e
        }

        @MainActor
        static func segment(_ s: Int, _ model: AtlasModel, _ page: AtlasPage, in view: AtlasMouseView) -> Element {
            let l = page.layout, raw = page.slice.raw
            let ring = Int(l.ring[s])
            let mid = CGFloat(AtlasGeo.inner[ring] + AtlasGeo.outer[ring]) / 2
            let arc = CGFloat(l.end[s] - l.start[s]) * mid * AtlasGeo.radius(side: min(view.bounds.width, view.bounds.height))
            let e = Element(s, model, in: view, view.rect(center: l.centroid(s), size: CGSize(width: max(14, min(90, arc) * 0.7), height: 26)))
            let row = Int(l.row[s])
            let kind = raw.nodeKind(row), flags = raw.nodeFlags(row)
            let type = TypeClass(rawValue: raw.typeClass[row]) ?? .other
            e.setAccessibilityLabel("\(page.slice.title(row))，\(AtlasText.kind(kind, type, flags))")
            e.setAccessibilityValue(AtlasText.spokenSize(kind, flags, page.slice.bytes(row), share: page.slice.share(row), of: ""))
            e.setAccessibilityHelp(kind.isContainer ? "按下进入" : "按下选中")
            var actions: [NSAccessibilityCustomAction] = []
            func action(_ name: String, _ run: @escaping @MainActor (AtlasModel) -> Void) {
                actions.append(NSAccessibilityCustomAction(name: name) { [weak model] in
                    MainActor.assumeIsolated {
                        guard let model else { return false }
                        run(model)
                        return true
                    }
                })
            }
            if kind.isContainer { action("进入") { $0.enter(segment: s) } }
            if AtlasText.movable(flags) {
                let isIn = page.slice.path(of: row).map { model.tools.basket.contains($0) } ?? false
                action(isIn ? "从移走篮拿出来" : "加入移走篮") { $0.toggleBasket($0.target(segment: s)) }
            }
            if kind != .smallFiles { action("在访达中显示") { $0.reveal($0.target(segment: s)) } }
            e.setAccessibilityCustomActions(actions)
            return e
        }

        override func accessibilityPerformPress() -> Bool {
            MainActor.assumeIsolated {
                guard let model else { return false }
                guard let s = segment else {
                    model.goUp()
                    return true
                }
                if let page = model.page, page.slice.raw.nodeKind(Int(page.layout.row[s])) == .file { model.select(s) } else { model.enter(segment: s) }
                return true
            }
        }
    }
}

import AppKit
import SwiftUI

// 盖在画布上面的一个透明 NSView：指针、点击、右键菜单、捏合、键盘都在这里。
//
// - 命中测试在极坐标里做：先定圈，再二分查扇区；只有换了扇区才写 AtlasPointer。
// - 圆盘外面不接鼠标：那里仍然可以拖动窗口。
// - 键盘用 NSView 的第一响应者，不用 SwiftUI 的焦点：方向键在这里、Tab 照系统的顺序走。
// - 不提供拖出：拖到访达等于复制，可能一下子塞满磁盘。

struct AtlasInteractionView: NSViewRepresentable {
    let model: AtlasModel
    /// 只用来在布局变化时触发 updateNSView（旁白的元素要重建）。
    var version: Int

    func makeNSView(context: Context) -> AtlasMouseView {
        let v = AtlasMouseView()
        v.model = model
        model.mouse = v
        return v
    }

    func updateNSView(_ v: AtlasMouseView, context: Context) {
        v.model = model
        v.layoutChanged()
    }
}

final class AtlasMouseView: NSView {
    weak var model: AtlasModel?
    private var tracking: NSTrackingArea?
    private var pressed: AtlasLayout.Hit?
    private var pressPoint = NSPoint.zero
    private var pinch: CGFloat = 0
    private var pinched = false
    /// 指针最后在哪（本视图坐标）；换层之后按它重新算一次悬停，不用等鼠标再动。
    private var lastPoint: NSPoint?
    var ax = AtlasAccessibility()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: 坐标

    private var mapRadius: CGFloat { AtlasGeo.radius(side: min(bounds.width, bounds.height)) }

    /// 视图坐标 → 单位空间。
    private func unit(_ p: NSPoint) -> CGPoint {
        CGPoint(x: (p.x - bounds.midX) / mapRadius, y: (p.y - bounds.midY) / mapRadius)
    }

    private func hit(_ p: NSPoint) -> AtlasLayout.Hit? {
        guard let model, model.stage == .ready else { return nil }
        return model.page?.layout.hit(unit(p))
    }

    /// 单位空间里的矩形 → 本视图坐标（旁白用）。
    func rect(center c: CGPoint, size: CGSize) -> NSRect {
        NSRect(x: bounds.midX + c.x * mapRadius - size.width / 2, y: bounds.midY + c.y * mapRadius - size.height / 2,
               width: size.width, height: size.height)
    }

    /// 屏幕上这一点是哪个扇区（旁白、自检用）。
    func segment(atScreen point: NSPoint) -> Int? {
        guard let window, case .segment(let s) = hit(convert(window.convertPoint(fromScreen: point), from: nil)) else { return nil }
        return s
    }

    /// 圆盘外面放行。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let model, model.stage == .ready else { return nil }
        let u = unit(convert(point, from: superview))
        return hypot(u.x, u.y) <= 0.87 ? self : nil
    }

    // MARK: 指针

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        // 移走篮、提示条盖在上面时不算悬停
        if let top = window?.contentView?.hitTest(event.locationInWindow), top !== self, hitTest(superview?.convert(event.locationInWindow, from: nil) ?? p) != nil {
            lastPoint = nil
            track(nil)
            return
        }
        lastPoint = p
        track(p)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseExited(with event: NSEvent) {
        lastPoint = nil
        track(nil)
    }

    /// 指针到了 p（nil 是离开）。变形途中不算：扇区还在动，信息卡会乱跳。
    func track(_ p: NSPoint?) {
        guard let model, !model.animating else { return }
        let h = p.flatMap { hit($0) }
        let before = model.pointer.hovered
        model.pointer.hover(h, in: model.page?.layout)
        if model.pointer.hovered != before {
            model.hoverChanged()
            // 鼠标接手之后，键盘的焦点环让位
            if model.pointer.hovered != nil { model.select(nil) }
        }
        let hand: Bool
        switch h {
        case .segment(let s): hand = model.page.map { $0.slice.raw.nodeKind(Int($0.layout.row[s])).isContainer } ?? false
        case .core: hand = model.crumbs.count > 1
        default: hand = false
        }
        if p != nil { (hand ? NSCursor.pointingHand : NSCursor.arrow).set() }
    }

    /// 布局换了：重建旁白的元素；变形走完后按指针现在的位置重新悬停。
    func layoutChanged() {
        ax.invalidate()
        if let model, !model.animating, let p = lastPoint { DispatchQueue.main.async { [weak self] in self?.track(p) } }
    }

    // MARK: 点击

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressPoint = convert(event.locationInWindow, from: nil)
        pressed = hit(pressPoint)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        defer { pressed = nil }
        guard let pressed, hypot(p.x - pressPoint.x, p.y - pressPoint.y) < 6, hit(p) == pressed else { return }
        click(pressed, count: event.clickCount)
    }

    func click(_ h: AtlasLayout.Hit, count: Int) {
        guard let model, let page = model.page else { return }
        // 变形的前半段：脚下的扇区还在动，点到的不一定是想点的
        if model.animating, !model.settled { return }
        switch h {
        case .core:
            if count == 1 { model.goUp() }
        case .segment(let s):
            let kind = page.slice.raw.nodeKind(Int(page.layout.row[s]))
            if kind.isContainer {
                if count == 1 { model.enter(segment: s) }
            } else if count == 2 {
                model.quickLook(model.target(segment: s))
            } else if count == 1 {
                model.select(s)
                if kind != .file { model.enter(segment: s) }   // 锁住的、云端的：说明原因
            }
        case .dust(let d):
            guard count == 1, d < page.layout.dust.count else { return }
            // 星尘里的东西太小，画不出来：里圈的看清单，外圈的进到它所在的文件夹
            let parent = Int(page.layout.dust[d].parent)
            if parent >= 0 { model.enter(segment: parent) }
            else if !model.showsList { model.toggleList() }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard let menu = menu(at: p) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    func menu(at p: NSPoint) -> NSMenu? {
        guard let model else { return nil }
        switch hit(p) {
        case .segment(let s): return AtlasMenu.make(model, segment: s)
        case .core: return AtlasMenu.core(model)
        default: return nil
        }
    }

    /// 触控板：张开手指钻入悬停的文件夹，捏合返回。一次手势只走一层。
    override func magnify(with event: NSEvent) {
        guard let model, model.stage == .ready else { return }
        if event.phase == .began { pinch = 0; pinched = false }
        pinch += event.magnification
        guard !pinched, !model.animating else { return }
        if pinch > 0.18, let s = model.pointer.hovered {
            pinched = true
            if let page = model.page, page.slice.raw.nodeKind(Int(page.layout.row[s])).isContainer { model.enter(segment: s) }
        } else if pinch < -0.15 {
            pinched = true
            model.goUp()
        }
    }

    // MARK: 键盘

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 从别的页回来，图早就画好了
        if window != nil, model?.stage == .ready { takeFocus() }
    }

    /// 图出来了、查找关上了：没有别的东西在接键盘，就由地图来接，不用先点一下。
    /// 正在打字，或者用 Tab 走到了别的控件上（打开了「键盘导航」），都不去抢。
    /// closingSearch：查找刚关上，焦点还在那个正在淡出的输入框里，这时要接过来。
    func takeFocus(closingSearch: Bool = false) {
        // 等这一轮视图更新做完
        DispatchQueue.main.async { [weak self] in
            guard let self, let window, window.attachedSheet == nil, model?.stage == .ready, model?.search.active != true else { return }
            let now = window.firstResponder
            guard now !== self, closingSearch || !(now is NSText), closingSearch && now is NSText || now == nil || now === window || now === window.contentView || !KeyboardNavigation.isOn else { return }
            window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        // 用键盘走过来的才显示焦点圈；鼠标点进来的不用
        model?.setMapFocused(NSApp.currentEvent.map { $0.type == .keyDown } ?? false)
        return true
    }

    override func resignFirstResponder() -> Bool {
        model?.setMapFocused(false)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let model, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        // 进入、快速查看、返回：按住不放只算一次
        if event.isARepeat, [36, 76, 49, 53].contains(event.keyCode) { return }
        // 自动接过来的焦点不画圈；真的用起键盘了才画
        if (123...126).contains(event.keyCode) { model.setMapFocused(true) }
        switch event.keyCode {
        case 123: model.move(.previous)
        case 124: model.move(.next)
        case 125: model.move(.outward)
        case 126: model.move(.inward)
        case 36, 76: model.activate()
        case 49: model.quickLook()
        case 53: model.escape()
        case 48:
            if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
        default: super.keyDown(with: event)
        }
    }

    // MARK: 旁白（元素在有人问的时候才建）

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { model?.summaryText }
    override func accessibilityHelp() -> String? { "左右键换扇区，上下键往里往外，回车进入，Esc 返回上一层" }
    override func accessibilityChildren() -> [Any]? { model.map { ax.elements($0, in: self) } }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window, let model else { return self }
        if let s = segment(atScreen: point) { return ax.element(for: s, model, in: self) ?? self }
        if case .core = hit(convert(window.convertPoint(fromScreen: point), from: nil)) { return ax.core(model, in: self) ?? self }
        return self
    }
}

/// 右键菜单。
@MainActor
enum AtlasMenu {
    private final class Item: NSMenuItem {
        private let run: () -> Void
        init(_ title: String, symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = [], _ run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire), keyEquivalent: key)
            keyEquivalentModifierMask = modifiers
            target = self
            if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError() }

        @objc private func fire() { run() }
    }

    static func make(_ model: AtlasModel, segment s: Int) -> NSMenu? {
        guard let t = model.target(segment: s) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if t.kind.isContainer {
            menu.addItem(Item("进入", symbol: "arrow.down.right.and.arrow.up.left", key: "\r") { model.enter(segment: s) })
        }
        fill(menu, model, t)
        return menu
    }

    static func make(_ model: AtlasModel, row: AtlasRow) -> NSMenu? {
        guard let t = model.target(row: row) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if row.enterable { menu.addItem(Item("进入", key: "\r") { model.enter(row: row) }) }
        fill(menu, model, t)
        return menu
    }

    private static func fill(_ menu: NSMenu, _ model: AtlasModel, _ t: AtlasModel.Target) {
        if t.path != nil {
            menu.addItem(Item("快速查看", symbol: "eye", key: " ") { model.quickLook(t) })
            menu.addItem(Item("在访达中显示", symbol: "folder") { model.reveal(t) })
            menu.addItem(Item("拷贝路径", symbol: "doc.on.doc") { model.copyPath(t) })
        }
        menu.addItem(.separator())
        let inBasket = t.path.map { model.tools.basket.contains($0) } ?? false
        let add = Item(inBasket ? "从移走篮拿出来" : "加入移走篮", symbol: inBasket ? "tray.and.arrow.up" : "tray.and.arrow.down",
                       key: "\u{8}", modifiers: .command) { model.toggleBasket(t) }
        if !inBasket, let why = model.refusal(t) {
            // 不能动的也留着，灰一点：点了会说明原因
            add.attributedTitle = NSAttributedString(string: "加入移走篮", attributes: [.foregroundColor: NSColor.tertiaryLabelColor])
            add.toolTip = why
        }
        menu.addItem(add)
        if CloudEvict.offer(t.path) != nil, t.kind.isContainer || t.kind == .file {
            menu.addItem(Item("只留在云端…", symbol: "icloud") { model.askEvict(t) })
        }
        if t.flags.contains(.smartRoot) {
            menu.addItem(Item("交给智能清理", symbol: "sparkles") { model.tools.handToSmartClean() })
        }
    }

    static func core(_ model: AtlasModel) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let up = Item("返回上一层", symbol: "arrow.up.left", key: "\u{F700}", modifiers: .command) { model.goUp() }
        up.isEnabled = model.crumbs.count > 1
        menu.addItem(up)
        if let page = model.page {
            let path = page.path, node = page.node
            menu.addItem(Item("在访达中显示", symbol: "folder") {
                model.reveal(.init(id: node, name: "", path: path, kind: .dir, flags: []))
            })
        }
        menu.addItem(.separator())
        menu.addItem(Item("重新扫描", symbol: "arrow.clockwise", key: "r", modifiers: .command) { model.startScan() })
        return menu
    }
}

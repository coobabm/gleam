import AppKit
import SwiftUI

// 星河图：同一批大文件换个看法。
// 横轴是多久没动（对数：越靠右越久），每种类型一条河道，圆点越大越占地方。右边的大圆点就是最值得收拾的。
// 悬停看名字和大小，点一下放进或拿出移走篮，按住拖一个框一次放进一片。
//
// 画法：全部星星一张静态 Canvas（按类型合并成几条路径），勾选的光圈一张，悬停一张，互不牵连；没有持续的动画。

struct RiverStar: Equatable, Sendable {
    var id: String
    var kind: BulkyKind
    var center: CGPoint
    var radius: CGFloat
}

/// 排好的一张图：星星的位置、河道、时间刻度，和找「鼠标下面是哪颗」用的网格。
struct RiverLayout: Equatable, Sendable {
    struct Lane: Equatable, Sendable { var kind: BulkyKind; var midY: CGFloat; var height: CGFloat }
    struct Tick: Equatable, Sendable { var title: String; var x: CGFloat }

    var size: CGSize = .zero
    var stars: [RiverStar] = []
    var lanes: [Lane] = []
    var ticks: [Tick] = []
    private var grid: [Int: [Int]] = [:]
    private static let cell: CGFloat = 32
    static let left: CGFloat = 134, right: CGFloat = 26, top: CGFloat = 10, bottom: CGFloat = 34
    /// 左右最多错开多少。
    static let spread: CGFloat = 26

    static func == (a: RiverLayout, b: RiverLayout) -> Bool { a.size == b.size && a.stars == b.stars }

    init() {}

    init(_ rows: [BulkyItem], size: CGSize, now: Date = Date()) {
        self.size = size
        guard !rows.isEmpty, size.width > 200, size.height > 80 else { return }
        let kinds = BulkyKind.allCases.filter { k in rows.contains { $0.kind == k } }
        let h = (size.height - Self.top - Self.bottom) / CGFloat(kinds.count)
        lanes = kinds.enumerated().map { i, k in Lane(kind: k, midY: Self.top + h * (CGFloat(i) + 0.5), height: h) }
        let laneOf = Dictionary(uniqueKeysWithValues: lanes.map { ($0.kind, $0) })
        // 刻度最远画到两年，更久的跟着数据往外延
        let days = rows.map { max(0, now.timeIntervalSince($0.activity) / 86_400) }
        let far = log10(max(days.max() ?? 0, 730) + 1)
        let room = size.width - Self.left - Self.right - Self.spread
        func x(_ d: Double) -> CGFloat { Self.left + Self.spread + room * CGFloat(log10(d + 1) / far) }
        ticks = [("今天", 0.0), ("一周", 7), ("一个月", 30), ("半年", 182), ("一年", 365), ("两年", 730), ("五年", 1826), ("十年", 3652)]
            .filter { $0.1 <= max(days.max() ?? 0, 730) }.map { Tick(title: $0.0, x: x($0.1)) }
        let biggest = Double(rows.map(\.file.bytes).max() ?? 1)
        // 大的先画，小的压在上面，都看得见
        let order = rows.indices.sorted { rows[$0].file.bytes > rows[$1].file.bytes }
        stars = order.map { i in
            let it = rows[i], lane = laneOf[it.kind]!
            let r = 3 + 9 * CGFloat((Double(max(0, it.file.bytes)) / max(biggest, 1)).squareRoot())
            // 抖动由路径决定：同一个文件每次都在同一个地方
            let h = Self.hash(it.id), j = CGFloat(h % 1000) / 999 - 0.5, k = CGFloat((h >> 20) % 1000) / 999 - 0.5
            let swing = max(0, lane.height / 2 - r - 3)
            // 同一天放进来的横坐标都一样：左右也错开一点，不然挤成一列，点不中想点的那颗
            return RiverStar(id: it.id, kind: it.kind,
                             center: CGPoint(x: min(size.width - Self.right, x(days[i]) + k * 2 * Self.spread), y: lane.midY + j * 2 * swing), radius: r)
        }
        for (i, s) in stars.enumerated() { grid[Self.key(s.center), default: []].append(i) }
    }

    private static func key(_ p: CGPoint) -> Int { Int(p.y / cell) * 4096 + Int(p.x / cell) }

    private static func hash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 // FNV-1a
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h ^ (h >> 32)
    }

    /// 鼠标下面的那颗：边缘最近的，最多离边 6 pt。
    func hit(_ p: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for dy in -1...1 {
            for dx in -1...1 {
                for i in grid[Self.key(CGPoint(x: p.x + CGFloat(dx) * Self.cell, y: p.y + CGFloat(dy) * Self.cell))] ?? [] {
                    let s = stars[i]
                    let d = hypot(s.center.x - p.x, s.center.y - p.y) - s.radius
                    if d <= 6, d < best?.1 ?? .infinity { best = (i, d) }
                }
            }
        }
        return best?.0
    }

    func inside(_ r: CGRect) -> [Int] { stars.indices.filter { r.contains(stars[$0].center) } }
}

/// 悬停和框选：放在单独的对象里，只有浮层跟着重画。
@MainActor
@Observable
final class RiverPointer {
    var hover: Int?
    var box: CGRect?
}

struct StarRiver: View {
    let model: BulkyModel
    @State private var layout = RiverLayout()
    @State private var pointer = RiverPointer()
    /// 最大的 12 颗里已经亮出来几颗。
    @State private var lit = 0
    @State private var shown = false
    @Environment(\.reduceMotion) private var reduceMotion
    private static let leaders = 12

    private struct Key: Equatable { var size: CGSize; var tick: Int; var count: Int; var bytes: Int64 }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                RiverBackdrop(layout: layout)
                Canvas { ctx, _ in Self.draw(&ctx, layout.stars.dropFirst(lit < Self.leaders ? Self.leaders : 0)) }
                    .opacity(shown ? 1 : 0)
                if lit < Self.leaders {
                    // 最大的几颗依次弹出来；弹完就并进静态的那张图
                    ForEach(Array(layout.stars.prefix(Self.leaders).enumerated()), id: \.element.id) { i, s in
                        Canvas { ctx, size in
                            var c = s
                            c.center = CGPoint(x: size.width / 2, y: size.height / 2)
                            Self.draw(&ctx, [c][...])
                        }
                        .frame(width: s.radius * 5, height: s.radius * 5)
                        .scaleEffect(i < lit ? 1 : 0.01)
                        .opacity(i < lit ? 1 : 0)
                        .animation(.spring(response: 0.3, dampingFraction: 0.55), value: lit)
                        .position(s.center)
                    }
                }
                RiverMarks(model: model, layout: layout)
                RiverHover(model: model, layout: layout, pointer: pointer)
                RiverMouse(layout: layout, pointer: pointer, click: click, sweep: sweep)
            }
            .task(id: Key(size: geo.size, tick: model.resetTick, count: model.rows.count, bytes: model.shownBytes)) {
                await relayout(geo.size)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 84) // 给移走篮留地方
        .onCommandKey("a") { model.toggleAll(reduceMotion: reduceMotion) }
        .accessibilityRepresentation {
            List(model.rows.prefix(200)) { it in
                Button("\(it.row.name)，\(Bytes.format(it.file.bytes))，\(it.row.dateText)") {
                    model.toggle(it, from: nil, reduceMotion: true)
                }
                .accessibilityValue(model.tools.basket.contains(it.id) ? "已勾选" : "未勾选")
            }
            .accessibilityLabel("星河图，\(model.rows.count.formatted()) 项")
        }
    }

    private func relayout(_ size: CGSize) async {
        let rows = model.rows
        let first = layout.stars.isEmpty
        let next = await Task.detached(priority: .userInitiated) { RiverLayout(rows, size: size) }.value
        guard !Task.isCancelled else { return }
        pointer.hover = nil
        if first, !reduceMotion {
            layout = next
            withAnimation(.hit) { shown = true }
            for i in 1...Self.leaders where i <= next.stars.count {
                Sound.playThen(.found, volume: 0.4) { lit = i }
                try? await Task.sleep(for: .milliseconds(60))
                if Task.isCancelled { break }
            }
            try? await Task.sleep(for: .milliseconds(400))
        } else {
            withAnimation(.hitShort) {
                layout = next
                shown = true
            }
        }
        lit = Self.leaders
    }

    private static func draw(_ ctx: inout GraphicsContext, _ stars: ArraySlice<RiverStar>) {
        var halo: [BulkyKind: Path] = [:], body: [BulkyKind: Path] = [:], glint = Path()
        for s in stars {
            halo[s.kind, default: Path()].addEllipse(in: rect(s, 2.1))
            body[s.kind, default: Path()].addEllipse(in: rect(s, 1))
            glint.addEllipse(in: CGRect(x: s.center.x - s.radius * 0.45, y: s.center.y - s.radius * 0.6,
                                        width: s.radius * 0.6, height: s.radius * 0.45))
        }
        for k in BulkyKind.allCases {
            if let p = halo[k] { ctx.fill(p, with: .color(k.color.opacity(0.16))) }
        }
        for k in BulkyKind.allCases {
            if let p = body[k] {
                ctx.fill(p, with: .color(k.color.opacity(0.92)))
                ctx.stroke(p, with: .color(.black.opacity(0.35)), lineWidth: 0.75)
            }
        }
        ctx.fill(glint, with: .color(.white.opacity(0.4)))
    }

    static func rect(_ s: RiverStar, _ k: CGFloat) -> CGRect {
        CGRect(x: s.center.x - s.radius * k, y: s.center.y - s.radius * k, width: s.radius * k * 2, height: s.radius * k * 2)
    }

    private func item(_ i: Int) -> BulkyItem? {
        guard layout.stars.indices.contains(i) else { return nil }
        let id = layout.stars[i].id
        return model.rows.first { $0.id == id }
    }

    private func click(_ i: Int, _ at: CGPoint) {
        guard let it = item(i) else { return }
        model.toggle(it, from: CGRect(x: at.x - 50, y: at.y - 13, width: 100, height: 26), reduceMotion: reduceMotion)
    }

    private func sweep(_ r: CGRect, _ at: CGPoint) {
        let ids = Set(layout.inside(r).map { layout.stars[$0].id })
        let items = model.rows.filter { ids.contains($0.id) && !model.tools.basket.contains($0.id) }
        guard !items.isEmpty else { return }
        model.toggle(items, from: CGRect(x: at.x - 50, y: at.y - 13, width: 100, height: 26), reduceMotion: reduceMotion)
    }
}

/// 河道和时间刻度。
private struct RiverBackdrop: View {
    var layout: RiverLayout

    var body: some View {
        Canvas { ctx, size in
            for (i, l) in layout.lanes.enumerated() {
                let r = CGRect(x: 4, y: l.midY - l.height / 2, width: size.width - 8, height: l.height)
                if i % 2 == 0 {
                    ctx.fill(Path(roundedRect: r.insetBy(dx: 0, dy: 1), cornerRadius: 10), with: .color(.white.opacity(0.035)))
                }
                let label = ctx.resolve(Text(l.kind.title).font(.rounded(11.5, .semibold)).foregroundStyle(.onAurora))
                ctx.fill(Path(ellipseIn: CGRect(x: 14, y: l.midY - 4, width: 8, height: 8)), with: .color(l.kind.color))
                ctx.draw(label, at: CGPoint(x: 28, y: l.midY), anchor: .leading)
            }
            let floor = size.height - RiverLayout.bottom
            if !layout.ticks.isEmpty {
                ctx.draw(Text("上次动过").font(.rounded(11, .semibold)).foregroundStyle(.onAurora), at: CGPoint(x: 28, y: floor + 14), anchor: .leading)
            }
            for t in layout.ticks {
                var p = Path()
                p.move(to: CGPoint(x: t.x, y: RiverLayout.top))
                p.addLine(to: CGPoint(x: t.x, y: floor))
                ctx.stroke(p, with: .color(.white.opacity(0.09)), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                ctx.draw(Text(t.title).font(.rounded(11)).foregroundStyle(.onPanel), at: CGPoint(x: t.x, y: floor + 14))
            }
        }
        .accessibilityHidden(true)
    }
}

/// 已经放进移走篮的：套一圈白边，或者点一个白点。
private struct RiverMarks: View {
    let model: BulkyModel
    var layout: RiverLayout

    var body: some View {
        let basket = model.tools.basket
        let on = layout.stars.filter { basket.contains($0.id) }
        Canvas { ctx, _ in
            var ring = Path(), dot = Path()
            // 选得很多时圈会叠成一片白，改成在星星中间点一个白点
            for s in on {
                if on.count > 120 { dot.addEllipse(in: StarRiver.rect(s, 0.42)) } else { ring.addEllipse(in: StarRiver.rect(s, 1).insetBy(dx: -3, dy: -3)) }
            }
            ctx.stroke(ring, with: .color(.white), lineWidth: 2)
            ctx.fill(dot, with: .color(.white))
        }
        .allowsHitTesting(false)
    }
}

/// 悬停的那颗、它的名字，和正在拖的选框。
private struct RiverHover: View {
    let model: BulkyModel
    var layout: RiverLayout
    let pointer: RiverPointer

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let i = pointer.hover, layout.stars.indices.contains(i), let it = model.rows.first(where: { $0.id == layout.stars[i].id }) {
                let s = layout.stars[i]
                Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1.5)
                    .background(Circle().fill(s.kind.color.opacity(0.35)))
                    .frame(width: s.radius * 2 + 8, height: s.radius * 2 + 8)
                    .position(s.center)
                card(it).position(cardCenter(s))
            }
            if let b = pointer.box {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(ToolPage.bulky.tint.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(ToolPage.bulky.tint.opacity(0.8), lineWidth: 1))
                    .frame(width: b.width, height: b.height)
                    .offset(x: b.minX, y: b.minY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private static let cardWidth: CGFloat = 250

    private func cardCenter(_ s: RiverStar) -> CGPoint {
        let half = Self.cardWidth / 2
        let x = min(max(s.center.x, half + 4), layout.size.width - half - 4)
        let above = s.center.y - s.radius - 44
        return CGPoint(x: x, y: above > 34 ? above : s.center.y + s.radius + 44)
    }

    private func card(_ it: BulkyItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(it.row.name).font(.rounded(12.5, .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(Bytes.format(it.file.bytes)).font(.rounded(12.5, .bold)).monospacedDigit().fixedSize()
            }
            Text("\(it.row.folder) · \(it.row.dateText)").font(.rounded(11)).foregroundStyle(.onAurora)
                .lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: Self.cardWidth)
        .dockBacking(cornerRadius: 12)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(it.kind.color.opacity(0.7), lineWidth: 1))
    }
}

/// 鼠标：悬停、点、拖框。SwiftUI 的手势分不清「点一下」和「短短拖了一下」，直接用 NSView。
fileprivate struct RiverMouse: NSViewRepresentable {
    var layout: RiverLayout
    let pointer: RiverPointer
    /// 第几颗、点在哪里（ToolHost 的坐标）。
    var click: (Int, CGPoint) -> Void
    var sweep: (CGRect, CGPoint) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ v: Surface, context: Context) {
        v.layoutInfo = layout
        v.pointer = pointer
        v.click = click
        v.sweep = sweep
    }

    final class Surface: NSView {
        var layoutInfo = RiverLayout()
        var pointer: RiverPointer?
        var click: ((Int, CGPoint) -> Void)?
        var sweep: ((CGRect, CGPoint) -> Void)?
        private var start: CGPoint?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self))
        }

        private func at(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }
        private func set(_ i: Int?) { if pointer?.hover != i { pointer?.hover = i } }

        /// 换算到 ToolHost 的坐标：它占满侧栏右边整块内容，和这一层同处一个窗口。
        private func host(_ p: CGPoint) -> CGPoint {
            guard let content = window?.contentView else { return p }
            let w = convert(p, to: nil)
            return CGPoint(x: w.x - (content.bounds.width - hostWidth), y: content.bounds.height - w.y)
        }

        private var hostWidth: CGFloat { bounds.width + 28 } // 左右各 14 pt 的边距

        override func mouseMoved(with e: NSEvent) { set(layoutInfo.hit(at(e))) }
        override func mouseExited(with e: NSEvent) { set(nil) }
        override func mouseDown(with e: NSEvent) { start = at(e) }

        override func mouseDragged(with e: NSEvent) {
            guard let s = start else { return }
            let p = at(e)
            guard pointer?.box != nil || hypot(p.x - s.x, p.y - s.y) > 4 else { return }
            set(nil)
            pointer?.box = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
                .intersection(bounds)
        }

        override func mouseUp(with e: NSEvent) {
            let p = at(e)
            defer { start = nil; pointer?.box = nil }
            if let b = pointer?.box {
                sweep?(b, host(CGPoint(x: b.midX, y: b.midY)))
            } else if let i = layoutInfo.hit(p) {
                click?(i, host(p))
            }
        }
    }
}

/// 自动演示用：从应用里面给星河派发鼠标事件（悬停、点、拖框），不动系统的鼠标，也不需要窗口在前面。
/// 点和拖走窗口的 sendEvent，和真的点一样要经过命中测试；悬停直接交给那一层（系统只给关键窗口发移动事件）。
@MainActor
enum RiverProbe {
    /// hover:<第几颗>、click:<第几颗>、box:<左>:<上>:<右>:<下>（百分比）、leave
    static func run(_ args: [String]) async {
        guard TestMode.on, let w = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }), let root = w.contentView,
              let v = find(root) else { return FrameMonitor.note("river probe: no river") }
        func n(_ i: Int) -> CGFloat { args.count > i ? CGFloat(Double(args[i]) ?? 0) : 0 }
        func event(_ t: NSEvent.EventType, _ p: CGPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: t, location: v.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseUp ? 0 : 1)
        }
        func star(_ i: Int) -> CGPoint? { v.layoutInfo.stars.indices.contains(i) ? v.layoutInfo.stars[i].center : nil }
        switch args.first {
        case "hover":
            guard let p = star(Int(n(1))), let e = event(.mouseMoved, p) else { return }
            v.mouseMoved(with: e)
        case "leave":
            v.pointer?.hover = nil
        case "click":
            guard let p = star(Int(n(1))) else { return }
            let hit = w.contentView?.superview.flatMap { $0.hitTest($0.convert(v.convert(p, to: nil), from: nil)) }
            FrameMonitor.note("river click star=\(v.layoutInfo.hit(p) ?? -1) onTop=\(hit === v)")
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { if let e = event(t, p) { w.sendEvent(e) } }
        case "box":
            let b = v.bounds
            let from = CGPoint(x: b.width * n(1) / 100, y: b.height * n(2) / 100), to = CGPoint(x: b.width * n(3) / 100, y: b.height * n(4) / 100)
            if let e = event(.leftMouseDown, from) { w.sendEvent(e) }
            for i in 1...30 {
                let k = CGFloat(i) / 30
                if let e = event(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k)) { w.sendEvent(e) }
                try? await Task.sleep(for: .milliseconds(16))
            }
            try? await Task.sleep(for: .milliseconds(600))
            if let e = event(.leftMouseUp, to) { w.sendEvent(e) }
        default: break
        }
    }

    private static func find(_ v: NSView) -> RiverMouse.Surface? {
        if let s = v as? RiverMouse.Surface { return s }
        for c in v.subviews { if let s = find(c) { return s } }
        return nil
    }
}

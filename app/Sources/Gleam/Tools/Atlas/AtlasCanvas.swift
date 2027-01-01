import SwiftUI

// 星图的几层画布。从下往上：
//   底层：全部扇区，按颜色键分桶，一桶一次填充。静止时没有任何逐帧工作；变形和扫描时才跟着屏幕刷新率走。
//   星尘：最多 240 颗，15 Hz，只改透明度，不重建路径；自成一块，不带着整张图重排。
//   字：字形轮廓拼成的路径，静止。
//   浮层：悬停的分支、键盘焦点、移走篮里的虚线。悬停只重画这一层；底层变暗用图层透明度，不重画。

enum AtlasPainter {
    static let rimWidth: CGFloat = 0.9 / 280

    /// 把坐标系换到单位空间：圆心在原点，R = 1。
    static func unit(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let r = AtlasGeo.radius(side: min(size.width, size.height))
        ctx.translateBy(x: size.width / 2, y: size.height / 2)
        ctx.scaleBy(x: r, y: r)
    }

    /// 静止的一份布局。
    static func still(_ ctx: inout GraphicsContext, _ l: AtlasLayout) {
        for b in l.buckets {
            let k = b.key.ring
            ctx.fill(b.path, with: AtlasColors.paint(b.key).shading(r0: CGFloat(AtlasGeo.inner[k]), r1: CGFloat(AtlasGeo.outer[k])))
        }
        ctx.stroke(l.highlight, with: .color(.white.opacity(0.34)), lineWidth: rimWidth)
        ctx.fill(l.dustBand, with: .color(.white.opacity(0.035)))
        if !l.hatched.isEmpty { hatch(ctx, l.hatched) }
        if !l.dashed.isEmpty {
            ctx.stroke(l.dashed, with: .color(.white.opacity(0.5)),
                       style: StrokeStyle(lineWidth: 1.0 / 280, lineCap: .round, dash: [3.0 / 280, 3.5 / 280]))
        }
        if !l.doubled.isEmpty { ctx.stroke(l.doubled, with: .color(.white.opacity(0.45)), lineWidth: 0.8 / 280) }
    }

    /// 需要授权的扇区：斜线。
    private static func hatch(_ ctx: GraphicsContext, _ path: Path) {
        var c = ctx
        c.clip(to: path)
        var lines = Path()
        var x = -1.8
        while x < 1.0 {
            lines.move(to: CGPoint(x: x, y: 0.9))
            lines.addLine(to: CGPoint(x: x + 1.8, y: -0.9))
            x += 7.0 / 280
        }
        c.stroke(lines, with: .color(.white.opacity(0.16)), lineWidth: 1.1 / 280)
    }

    /// 整张图共用一束从左上来的光：只落在已经画出来的玻璃上，缝隙保持透明。
    static func light(_ ctx: inout GraphicsContext) {
        ctx.blendMode = .sourceAtop
        let g = Gradient(stops: [.init(color: .white.opacity(0.17), location: 0), .init(color: .white.opacity(0.03), location: 0.36),
                                 .init(color: .black.opacity(0.02), location: 0.6), .init(color: .black.opacity(0.24), location: 1)])
        ctx.fill(AtlasPath.ring(1), with: .linearGradient(g, startPoint: CGPoint(x: -0.55, y: -0.7), endPoint: CGPoint(x: 0.5, y: 0.75)))
        ctx.blendMode = .normal
    }
}

// MARK: - 底层

struct AtlasBaseCanvas: View {
    let model: AtlasModel
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let scanning = model.stage == .scanning
        let running = (model.animating || scanning) && clock.visible
        let version = model.layoutVersion
        TimelineView(.animation(minimumInterval: scanning && reduceMotion ? 0.1 : nil, paused: !running)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                _ = version
                FrameMonitor.count(.atlas)
                AtlasPainter.unit(&ctx, size)
                if scanning {
                    model.live.step(t)
                    model.live.draw(in: &ctx, t)
                } else if model.animating, let m = model.morph {
                    let e = m.elapsed(at: t)
                    if e >= m.total, let l = model.page?.layout { AtlasPainter.still(&ctx, l) } else { m.draw(in: &ctx, elapsed: e) }
                } else if let l = model.page?.layout {
                    AtlasPainter.still(&ctx, l)
                }
                AtlasPainter.light(&ctx)
            }
            .drawingGroup()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 有东西被悬停或选中时，把底下几层压暗。只改图层透明度：里面的画布不重画。
struct AtlasDim<Content: View>: View {
    let pointer: AtlasPointer
    @ViewBuilder var content: () -> Content

    var body: some View {
        let on = pointer.active != nil
        content()
            .opacity(on ? 0.66 : 1)
            .animation(.hitShort, value: on)
    }
}

// MARK: - 星尘

struct AtlasDustCanvas: View {
    let model: AtlasModel
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let shown = model.settled && model.stage == .ready
        Island { AtlasDust(model: model, shown: shown).environment(clock).environment(\.reduceMotion, reduceMotion) }
            .opacity(shown ? 1 : 0)
            .animation(shown ? .hitShort : nil, value: shown)   // 环一动，星尘立刻收掉
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct AtlasDust: View {
    let model: AtlasModel
    var shown: Bool
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let version = model.layoutVersion
        let still = !clock.visible || reduceMotion || clock.lowPower || !shown || MotionClock.frozenTime != nil
        let stars = model.page?.layout.stars ?? []
        Paced(rate: still || stars.isEmpty ? 0 : 15) { now in
            let t = clock.time(now)
            let _ = still ? () : FrameMonitor.count(.dust, now)
            Canvas { ctx, size in
                _ = version
                AtlasPainter.unit(&ctx, size)
                ctx.blendMode = .plusLighter
                for s in stars {
                    let ph = Double(s.phase) * 1.7 + Double(s.key.hue) * 0.9
                    let a = 0.38 + 0.52 * pow(0.5 + 0.5 * sin(t * 1.15 + ph), 2)
                    var c = ctx
                    // 一点点漂浮：每个相位组走自己的小圆，幅度不到 1 pt
                    c.translateBy(x: 0.0028 * sin(t * 0.5 + ph), y: 0.0028 * cos(t * 0.43 + ph))
                    let base = AtlasColors.base(s.key)
                    c.opacity = a
                    c.fill(s.path, with: .color(AtlasColors.color(base + (SIMD3<Float>(1, 1, 1) - base) * 0.5)))
                }
            }
        }
    }
}

// MARK: - 字和小图标

struct AtlasLabelCanvas: View {
    let model: AtlasModel

    var body: some View {
        let labels = model.labels
        let version = model.layoutVersion
        let shown = model.settled && model.stage == .ready
        Canvas { ctx, size in
            _ = version
            var u = ctx
            let r = AtlasGeo.radius(side: min(size.width, size.height))
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            // 字是按某个半径排的，窗口正在拉伸时先整体缩放，停下后重排
            let k = labels.radius > 0 ? r / labels.radius : 1
            ctx.scaleBy(x: k, y: k)
            var shade = ctx
            shade.addFilter(.shadow(color: .black.opacity(0.45), radius: 1.6, y: 0.6))
            shade.fill(labels.light, with: .color(.white))
            shade.fill(labels.lightSmall, with: .color(.white.opacity(0.82)))
            ctx.fill(labels.dark, with: .color(Color(hex: 0x07121C, opacity: 0.92)))
            ctx.fill(labels.darkSmall, with: .color(Color(hex: 0x07121C, opacity: 0.74)))
            AtlasPainter.unit(&u, size)
            for g in model.page?.layout.glyphs ?? [] {
                let name = g.special == .cloud ? "icloud.fill" : g.special == .mount ? "externaldrive.fill" : "lock.fill"
                let p = AtlasGeo.point(g.angle, g.r)
                var img = ctx.resolve(Image(systemName: name))
                img.shading = .color(.white.opacity(0.7))
                let s: CGFloat = 12
                let at = CGPoint(x: p.x * labels.radius, y: p.y * labels.radius)
                let ratio = img.size.height > 0 ? img.size.width / img.size.height : 1
                ctx.draw(img, in: CGRect(x: at.x - s * ratio / 2, y: at.y - s / 2, width: s * ratio, height: s))
            }
        }
        .drawingGroup()
        .opacity(shown ? 1 : 0)
        .animation(shown ? .hitShort : .easeOut(duration: 0.1), value: shown)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 浮层

/// 一段和它的全部后代，提亮之后的路径。换了悬停的扇区才重建一次。
struct AtlasBranch: Equatable {
    struct Fill { var paint: AtlasPaint; var r0: CGFloat; var r1: CGFloat; var path: Path }
    let version: Int
    let seg: Int
    var fills: [Fill] = []
    var outline = Path()
    /// 祖先扇区的白边。
    var ancestors = Path()

    static func == (a: AtlasBranch, b: AtlasBranch) -> Bool { a.version == b.version && a.seg == b.seg }

    init(_ l: AtlasLayout, _ seg: Int, version: Int) {
        self.version = version
        self.seg = seg
        var index: [AtlasKey: Int] = [:]
        var paths: [(AtlasKey, CGMutablePath)] = []
        for i in seg..<Int(l.subEnd[seg]) {
            let k = Int(l.ring[i])
            let slot: Int
            if let s = index[l.key[i]] { slot = s } else {
                slot = paths.count
                index[l.key[i]] = slot
                paths.append((l.key[i], CGMutablePath()))
            }
            AtlasPath.sector(paths[slot].1, l.start[i], l.end[i], AtlasGeo.inner[k], AtlasGeo.outer[k])
        }
        fills = paths.map { key, p in
            Fill(paint: AtlasColors.paint(key).lifted(0.16), r0: CGFloat(AtlasGeo.inner[key.ring]), r1: CGFloat(AtlasGeo.outer[key.ring]), path: Path(p))
        }
        outline = Self.edge(l, seg)
        var p = l.parent[seg]
        while p >= 0 {
            ancestors.addPath(Self.edge(l, Int(p)))
            p = l.parent[Int(p)]
        }
    }

    static func edge(_ l: AtlasLayout, _ i: Int) -> Path {
        let p = CGMutablePath(), k = Int(l.ring[i])
        AtlasPath.sector(p, l.start[i], l.end[i], AtlasGeo.inner[k], AtlasGeo.outer[k])
        return Path(p)
    }
}

struct AtlasHoverLayer: View {
    let model: AtlasModel
    @State private var shown: AtlasBranch?
    @State private var old: AtlasBranch?
    @State private var oldFrom = 0.0
    @State private var lift = 0.0
    @State private var box = LiftBox()

    /// 动画此刻的值：换扇区时，旧的那一块从这里落回去，不会先跳到最高再落。
    final class LiftBox { var value = 0.0 }

    var body: some View {
        let pointer = model.pointer
        let active = pointer.active
        let version = model.layoutVersion
        ZStack {
            HoverCanvas(shown: shown, old: old, oldFrom: oldFrom, box: box, lift: lift)
            if let f = pointer.focused, let l = model.page?.layout, f < l.count {
                // 键盘焦点：2 pt 白边
                Canvas { ctx, size in
                    AtlasPainter.unit(&ctx, size)
                    ctx.scaleBy(x: 1.02, y: 1.02)
                    let e = AtlasBranch.edge(l, f)
                    ctx.stroke(e, with: .color(.white.opacity(0.25)), lineWidth: 6.0 / 280)
                    ctx.stroke(e, with: .color(.white), lineWidth: 2.0 / 280)
                }
            }
        }
        .onChange(of: active) { _, seg in change(to: seg, version) }
        .onChange(of: version) {
            // 换了一层：下标作废，直接清掉，不做落回的动画
            shown = nil; old = nil; lift = 0; box.value = 0
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func change(to seg: Int?, _ version: Int) {
        old = shown
        oldFrom = box.value
        if let seg, let l = model.page?.layout, seg < l.count { shown = AtlasBranch(l, seg, version: version) } else { shown = nil }
        lift = 0
        box.value = 0
        withAnimation(.hitShort) { lift = 1 }
    }
}

private struct HoverCanvas: View, Animatable {
    var shown: AtlasBranch?
    var old: AtlasBranch?
    var oldFrom: Double
    var box: AtlasHoverLayer.LiftBox
    var lift: Double

    var animatableData: Double {
        get { lift }
        set { lift = newValue }
    }

    var body: some View {
        let _ = shown == nil ? () : (box.value = lift)
        Canvas { ctx, size in
            AtlasPainter.unit(&ctx, size)
            if let old, oldFrom * (1 - lift) > 0.01 { draw(ctx, old, oldFrom * (1 - lift)) }
            if let shown, lift > 0 { draw(ctx, shown, lift) }
        }
    }

    private func draw(_ base: GraphicsContext, _ b: AtlasBranch, _ k: Double) {
        base.stroke(b.ancestors, with: .color(.white.opacity(0.75 * k)), lineWidth: 1.0 / 280)
        var c = base
        let s = 1 + 0.024 * k
        c.scaleBy(x: s, y: s)
        // 光晕用几道宽而淡的描边，不用模糊
        c.stroke(b.outline, with: .color(.white.opacity(0.06 * k)), lineWidth: 16.0 / 280)
        c.stroke(b.outline, with: .color(.white.opacity(0.10 * k)), lineWidth: 8.0 / 280)
        for f in b.fills { c.fill(f.path, with: f.paint.shading(r0: f.r0, r1: f.r1, opacity: Float(min(1, 0.35 + 0.65 * k)))) }
        c.stroke(b.outline, with: .color(.white.opacity(0.9 * k)), lineWidth: 1.2 / 280)
    }
}

/// 已经放进移走篮的扇区：流动感靠虚线，本身不动。
struct AtlasBasketLayer: View {
    let model: AtlasModel

    var body: some View {
        let version = model.layoutVersion
        let items = model.tools.basket.items
        let shown = model.settled && model.stage == .ready
        Canvas { ctx, size in
            _ = version
            guard let page = model.page, !items.isEmpty else { return }
            AtlasPainter.unit(&ctx, size)
            for it in items {
                // 编号可能是上一棵树的：路径对得上才画
                guard let id = it.nodeID, let seg = page.layout.segment(ofNode: id),
                      page.slice.path(of: Int(page.layout.row[seg])) == it.path else { continue }
                let e = AtlasBranch.edge(page.layout, seg)
                ctx.fill(e, with: .color(.black.opacity(0.42)))
                ctx.stroke(e, with: .color(.white.opacity(0.95)),
                           style: StrokeStyle(lineWidth: 1.6 / 280, lineCap: .round, dash: [5.0 / 280, 4.5 / 280]))
            }
        }
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

import AppKit
import SwiftUI

// 面板里会动的东西：弧形仪表、小柱子、曲线。
//
// 它们都是 Core Animation 图层，不是 SwiftUI 动画。SwiftUI 的补间要在主线程上逐帧重算视图：面板开着时每秒动 0.32 秒，
// 十几个小动画加起来实测要占一个核心的 13%（M2 Max，120 Hz）。交给 Core Animation 以后，主线程每秒只提交一次，
// 中间的帧由系统的渲染进程按屏幕刷新率画，照样是 120 Hz，而且主线程再忙也不掉帧。
// 读数也不经过 SwiftUI：每个视图在 MonitorModel 里登记一次，新读数直接推过来，不用让整个面板重新比较一遍。

enum MonitorMotion {
    /// 和 Animation.hit、hitShort 同一条曲线：第一帧最快，随后刹住。
    static let curve = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
    static let short: CFTimeInterval = 0.32
    static let long: CFTimeInterval = 0.55

    /// 把 key 从现在屏幕上的值动到 value。上一次还没动完也从半路接着走，不会跳回去。
    static func move(_ layer: CALayer, _ key: String, to value: Any, duration: CFTimeInterval) {
        let from = layer.presentation()?.value(forKeyPath: key) ?? layer.value(forKeyPath: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(value, forKeyPath: key)
        CATransaction.commit()
        guard duration > 0 else { return layer.removeAnimation(forKey: key) }
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = value
        a.duration = duration
        a.timingFunction = curve
        layer.add(a, forKey: key)
    }
}

/// 只放图层的视图：不接收鼠标，坐标从左上角算起，屏幕缩放变了就通知子类。
class MonitorLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrange(scale: window?.backingScaleFactor ?? 2)
        CATransaction.commit()
    }

    /// 摆好子图层，不带动画。
    func arrange(scale: CGFloat) {}
}

// MARK: - 弧

/// 270° 的弧，缺口朝下。
struct ArcGaugeView: NSViewRepresentable {
    let monitor: MonitorModel
    var metric: MonitorMetric
    /// 底槽的透明度。
    var track: Double

    func makeNSView(context: Context) -> ArcView {
        let v = ArcView()
        v.metric = metric
        monitor.addSink(v)
        return v
    }

    func updateNSView(_ v: ArcView, context: Context) { v.setTrack(track) }

    final class ArcView: MonitorLayerView, MonitorTickSink {
        var metric = MonitorMetric.cpu
        private let track = CAShapeLayer(), glow = CAShapeLayer(), arc = CAGradientLayer(), arcMask = CAShapeLayer()
        private var value = -1.0
        private var tone: MonitorTone?

        override init(frame: NSRect) {
            super.init(frame: frame)
            for l in [track, glow, arcMask] {
                l.fillColor = nil
                l.lineCap = .round
            }
            track.lineWidth = 5
            glow.lineWidth = 10
            arcMask.lineWidth = 5
            arcMask.strokeColor = .white
            for l in [glow, arcMask] { l.strokeEnd = 0 }
            arc.startPoint = CGPoint(x: 0.85, y: 0.1)
            arc.endPoint = CGPoint(x: 0.15, y: 0.9)
            arc.mask = arcMask
            for l in [track, glow, arc] as [CALayer] { layer?.addSublayer(l) }
        }

        required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

        override func arrange(scale: CGFloat) {
            let r = bounds
            let path = CGMutablePath()
            path.addArc(center: CGPoint(x: r.midX, y: r.midY), radius: min(r.width, r.height) / 2 - 5,
                        startAngle: .pi * 0.75, endAngle: .pi * 2.25, clockwise: false)
            for l in [track, glow, arcMask] {
                l.frame = r
                l.path = path
                l.contentsScale = scale
            }
            arc.frame = r
        }

        func setTrack(_ alpha: Double) { track.strokeColor = NSColor.white.withAlphaComponent(alpha).cgColor }

        func monitorTick(_ m: MonitorModel) {
            update(m.sample.fraction(metric) ?? 0, tone: m.sample.tone(metric), sweep: !m.settled)
        }

        private func update(_ v: Double, tone t: MonitorTone, sweep: Bool) {
            if t != tone {
                let c = MonitorTint.layerColor(metric, t)
                // 平时、偏高、告急之间换颜色：慢慢过渡
                CATransaction.begin()
                CATransaction.setAnimationDuration(tone == nil || sweep ? 0 : 0.5)
                tone = t
                glow.strokeColor = c.withAlphaComponent(0.2).cgColor
                arc.colors = [(c.blended(withFraction: 0.35, of: .white) ?? c).cgColor, c.cgColor]
                CATransaction.commit()
            }
            // 半个百分点以内的变化看不出来，不为它动一次
            guard abs(v - value) > 0.004 || (v == 0) != (value == 0) else { return }
            let first = value < 0
            value = v
            // 圆头的线帽在 0 时还会留一个点：直接藏起来
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glow.isHidden = v <= 0
            arc.isHidden = v <= 0
            CATransaction.commit()
            let d = v <= 0 || first ? 0 : sweep ? MonitorMotion.long : MonitorMotion.short
            for l in [glow, arcMask] { MonitorMotion.move(l, "strokeEnd", to: v, duration: d) }
        }
    }
}

// MARK: - 柱子

/// 每个核心一根小柱子。
struct CoreBarsView: NSViewRepresentable {
    let monitor: MonitorModel

    func makeNSView(context: Context) -> BarsView {
        let v = BarsView()
        monitor.addSink(v)
        return v
    }

    func updateNSView(_ v: BarsView, context: Context) {}

    final class BarsView: MonitorLayerView, MonitorTickSink {
        private var slots: [CALayer] = [], bars: [CALayer] = []
        private var values: [Double] = []
        private static let cores = ProcessInfo.processInfo.activeProcessorCount

        func monitorTick(_ m: MonitorModel) {
            // 还没读到时先摆好底格
            update(m.sample.cpu?.cores ?? [Double](repeating: 0, count: Self.cores))
        }

        private func update(_ v: [Double]) {
            if v.count != bars.count {
                (slots + bars).forEach { $0.removeFromSuperlayer() }
                func make(_ c: CGColor) -> [CALayer] {
                    v.map { _ in
                        let l = CALayer()
                        l.backgroundColor = c
                        l.cornerRadius = 1.5
                        layer?.addSublayer(l)
                        return l
                    }
                }
                slots = make(NSColor.white.withAlphaComponent(0.07).cgColor)
                let c = MonitorTint.layerColor(.cpu, .normal)
                bars = make((c.blended(withFraction: 0.25, of: .white) ?? c).cgColor)
                values = v
                needsLayout = true
                return
            }
            guard v != values, bounds.height > 0 else { return }
            values = v
            for (b, x) in zip(bars, v) {
                MonitorMotion.move(b, "bounds.size.height", to: height(x), duration: MonitorMotion.short)
            }
        }

        private func height(_ x: Double) -> CGFloat { max(2, bounds.height * min(1, max(0, x))) }

        override func arrange(scale: CGFloat) {
            let n = CGFloat(bars.count)
            guard n > 0 else { return }
            let gap: CGFloat = n > 16 ? 1 : 2
            let w = min(6, (bounds.width - gap * (n - 1)) / n)
            for (i, (s, b)) in zip(slots, bars).enumerated() {
                let x = CGFloat(i) * (w + gap)
                s.frame = CGRect(x: x, y: 0, width: w, height: bounds.height)
                b.anchorPoint = CGPoint(x: 0, y: 1) // 视图是翻转的：y = 1 是底边，柱子从底往上长
                b.position = CGPoint(x: x, y: bounds.height)
                b.bounds = CGRect(x: 0, y: 0, width: w, height: height(values[i]))
            }
        }
    }
}

/// 进程那一行里的横条。
struct ShareBarView: NSViewRepresentable {
    var fraction: Double
    var tint: Color

    func makeNSView(context: Context) -> BarView { BarView() }
    func updateNSView(_ v: BarView, context: Context) { v.update(fraction, NSColor(tint)) }

    final class BarView: MonitorLayerView {
        private let bar = CALayer()
        private var fraction = -1.0

        override init(frame: NSRect) {
            super.init(frame: frame)
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            layer?.addSublayer(bar)
        }

        required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

        private var width: CGFloat { max(bounds.height, bounds.width * min(1, max(0, fraction))) }

        override func arrange(scale: CGFloat) {
            layer?.cornerRadius = bounds.height / 2
            bar.cornerRadius = bounds.height / 2
            bar.anchorPoint = .zero
            bar.position = .zero
            bar.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        }

        func update(_ f: Double, _ c: NSColor) {
            bar.backgroundColor = c.cgColor
            guard abs(f - fraction) > 0.005 else { return }
            fraction = f
            guard bounds.width > 0 else { return }
            MonitorMotion.move(bar, "bounds.size.width", to: width, duration: MonitorMotion.short)
        }
    }
}

// MARK: - 曲线

/// 最近一分钟的曲线。每来一个点重画一次，再从右往左推一格；推的那一下只移动图层，不重画。
struct SparklineView: NSViewRepresentable {
    let monitor: MonitorModel
    var metric: MonitorMetric
    /// 减少动态效果：不推，直接换。
    var still = false

    func makeNSView(context: Context) -> SparkView {
        let v = SparkView()
        v.metric = metric
        monitor.addSink(v)
        return v
    }

    func updateNSView(_ v: SparkView, context: Context) { v.still = still }

    final class SparkView: MonitorLayerView, MonitorTickSink {
        var metric = MonitorMetric.cpu
        var still = false
        private let plot = PlotLayer()
        private var tick = -1
        private var time = 0.0

        override init(frame: NSRect) {
            super.init(frame: frame)
            layer?.masksToBounds = true
            plot.needsDisplayOnBoundsChange = true
            plot.anchorPoint = .zero
            // 只有我们自己加的动画，别的变化都直接生效
            plot.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
            layer?.addSublayer(plot)
        }

        required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

        override func arrange(scale: CGFloat) {
            plot.contentsScale = scale
            plot.bounds = bounds
            plot.position = .zero
            plot.setNeedsDisplay()
        }

        func monitorTick(_ m: MonitorModel) {
            guard m.tick != tick else { return }
            let s = m.sample
            // 第一次画、刚打开面板、隔了好几秒：直接换，不从老远推过来
            let moved = tick >= 0 && m.samplesSinceOpen > 1 && !still ? min(2.5, max(0, s.time - time)) : 0
            tick = m.tick
            time = s.time
            plot.points = s.series(metric).points(now: s.time, window: 63)
            plot.range = s.range(metric)
            plot.tint = MonitorTint.layerColor(metric, s.tone(metric))
            // 上传画在中线下面
            plot.upsideDown = metric == .up
            plot.setNeedsDisplay()
            guard moved > 0, bounds.width > 0 else { return }
            let a = CABasicAnimation(keyPath: "position.x")
            a.fromValue = moved * Double(bounds.width) / 60
            a.toValue = 0
            a.duration = MonitorMotion.short
            a.timingFunction = MonitorMotion.curve
            plot.add(a, forKey: "slide")
        }
    }

    final class PlotLayer: CALayer {
        var points: [(age: Double, value: Double)] = []
        var range = SparkRange.unit
        var tint = NSColor.white
        var upsideDown = false

        override init() { super.init() }
        // Core Animation 做动画时会复制图层：只有动的那几个属性有用，数据不用带过去
        override init(layer: Any) { super.init(layer: layer) }
        required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

        override func draw(in ctx: CGContext) {
            let size = bounds.size
            guard size.width > 0, size.height > 4 else { return }
            let step = Double(size.width) / 60
            // 图层的 y 轴朝上还是朝下由父视图定，这里按「y 越大越靠下」来画
            let bottom = upsideDown ? 1.0 : Double(size.height) - 1, top = upsideDown ? Double(size.height) - 3 : 3.0
            // 底线：没有数据的那一段也看得出这里是一条时间轴
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.12).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [1.5, 3])
            ctx.move(to: CGPoint(x: 0, y: bottom))
            ctx.addLine(to: CGPoint(x: size.width, y: bottom))
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
            guard let last = points.last else { return }

            var lo = 0.0, hi = 1.0
            switch range {
            case .unit: break
            case .zeroTo(let t): hi = max(t, 1e-9)
            case .auto(let m):
                lo = points.reduce(.infinity) { min($0, $1.value) }
                hi = points.reduce(-.infinity) { max($0, $1.value) }
                if hi - lo < m { let mid = (hi + lo) / 2; lo = mid - m / 2; hi = mid + m / 2 }
            }
            func at(_ p: (age: Double, value: Double)) -> CGPoint {
                // 右边留 4 点给末端的亮点
                CGPoint(x: Double(size.width) - 4 - p.age * step, y: bottom + (top - bottom) * min(1, max(0, (p.value - lo) / (hi - lo))))
            }
            // 面板关着的那段没有数据：断开，不连直线
            var runs: [[CGPoint]] = [[]]
            for (i, p) in points.enumerated() {
                if i > 0, points[i - 1].age - p.age > 4 { runs.append([]) }
                runs[runs.count - 1].append(at(p))
            }
            let space = CGColorSpace(name: CGColorSpace.sRGB)
            func gradient(_ a: CGFloat, _ b: CGFloat) -> CGGradient? {
                CGGradient(colorsSpace: space, colors: [tint.withAlphaComponent(a).cgColor, tint.withAlphaComponent(b).cgColor] as CFArray,
                           locations: [0, 1])
            }
            for r in runs where r.count > 1 {
                let line = CGMutablePath()
                line.addLines(between: r)
                if let area = line.mutableCopy(), let g = gradient(0.34, 0.02) {
                    area.addLine(to: CGPoint(x: r[r.count - 1].x, y: bottom))
                    area.addLine(to: CGPoint(x: r[0].x, y: bottom))
                    area.closeSubpath()
                    ctx.saveGState()
                    ctx.addPath(area)
                    ctx.clip()
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom), options: [])
                    ctx.restoreGState()
                }
                if let g = gradient(0.35, 1) {
                    ctx.saveGState()
                    ctx.addPath(line)
                    ctx.setLineWidth(1.5)
                    ctx.setLineCap(.round)
                    ctx.setLineJoin(.round)
                    ctx.replacePathWithStrokedPath()
                    ctx.clip()
                    ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: 0), options: .drawsAfterEndLocation)
                    ctx.restoreGState()
                }
            }
            let e = at(last)
            ctx.setFillColor(tint.withAlphaComponent(0.3).cgColor)
            ctx.fillEllipse(in: CGRect(x: e.x - 3, y: e.y - 3, width: 6, height: 6))
            ctx.setFillColor((tint.blended(withFraction: 0.6, of: .white) ?? tint).cgColor)
            ctx.fillEllipse(in: CGRect(x: e.x - 1.6, y: e.y - 1.6, width: 3.2, height: 3.2))
        }
    }
}

// MARK: - 背景

/// 深底上三团柔光，静止不动。都是渐变图层，由系统的渲染进程画：
/// 用 MeshGradient 的话，面板每次打开、每次换颜色都要在主线程上等 Metal 画布，实测一次卡 110 毫秒。
struct BackdropView: NSViewRepresentable {
    var palette: Palette
    /// 整体再压暗多少（增强对比度时用）。
    var dim: Double
    var animated: Bool

    func makeNSView(context: Context) -> BackView { BackView() }
    func updateNSView(_ v: BackView, context: Context) { v.update(palette, dim: dim, animated: animated) }

    final class BackView: MonitorLayerView {
        private struct Glow {
            var center: CGPoint, radius: CGSize, alpha: CGFloat
        }

        // 圆心和半径都是占整个面板的比例
        private static let glows = [
            Glow(center: CGPoint(x: 0.08, y: 0.03), radius: CGSize(width: 0.95, height: 0.42), alpha: 1), // 左上：主光，在光球背后
            Glow(center: CGPoint(x: 1.02, y: 0.48), radius: CGSize(width: 0.9, height: 0.42), alpha: 0.85), // 右边中间
            Glow(center: CGPoint(x: 0.1, y: 0.78), radius: CGSize(width: 0.85, height: 0.4), alpha: 0.6), // 左下
        ]
        private let layers = glows.map { _ in CAGradientLayer() }
        private let shade = CALayer()
        private var palette: Palette?

        override init(frame: NSRect) {
            super.init(frame: frame)
            layer?.masksToBounds = true
            for l in layers {
                l.type = .radial
                l.locations = [0, 0.35, 0.7, 1]
                layer?.addSublayer(l)
            }
            shade.backgroundColor = .black
            layer?.addSublayer(shade)
        }

        required init?(coder: NSCoder) { fatalError("不从 xib 创建") }

        override func arrange(scale: CGFloat) {
            for (l, g) in zip(layers, Self.glows) {
                l.frame = bounds
                l.startPoint = g.center
                l.endPoint = CGPoint(x: g.center.x + g.radius.width, y: g.center.y + g.radius.height)
            }
            shade.frame = bounds
        }

        func update(_ p: Palette, dim: Double, animated: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shade.opacity = Float(dim)
            CATransaction.commit()
            guard p != palette else { return }
            let first = palette == nil
            palette = p
            CATransaction.begin()
            // 视图自己的图层不会隐式做动画，底色的过渡要明着加
            CATransaction.setDisableActions(first || !animated)
            CATransaction.setAnimationDuration(0.6)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            if animated, !first {
                let a = CABasicAnimation(keyPath: "backgroundColor")
                a.fromValue = layer?.presentation()?.backgroundColor ?? layer?.backgroundColor
                layer?.add(a, forKey: "tone")
            }
            layer?.backgroundColor = NSColor(p.deep).cgColor
            let colors = [p.mid.mix(with: p.glow, by: 0.2), p.side, p.deep.mix(with: p.side, by: 0.7)]
            for (i, (l, c)) in zip(layers, colors).enumerated() {
                let n = NSColor(c).usingColorSpace(.sRGB) ?? NSColor(c), k = Self.glows[i].alpha
                // 中间两档把直线衰减压成两头缓的曲线，看不出圆的边
                l.colors = [1.0, 0.62, 0.17, 0].map { n.withAlphaComponent(k * $0).cgColor }
            }
            CATransaction.commit()
        }
    }
}

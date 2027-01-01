import AppKit
import SwiftUI

// 卸载时图标散成粒子、被吸进底部。
//
// 时间轴（从 fly 的打点算起，那一刻动得最快）：
//   0–0.30 秒  图标上抬 6 pt，同时炸开：位移用 .hit 的曲线，第一帧最快；
//   约 0.14 秒起  每颗错开一点加速冲向底部（HitCurve.plunge），大多数在 impact 那一刻撞上，absorb 的打点也在那里；
//   0.68 秒    全部结束，视图移除，之后没有任何逐帧工作。
// 粒子的颜色和位置取自图标本身：缩成 18 × 18 的小图，挑不透明的格子。

struct DissolveRequest: Identifiable, Equatable {
    let id = UUID()
    var path: String
    /// 图标和终点，都在 ToolHost.space 里。
    var from: CGRect
    var to: CGPoint
    /// 等多久开始（音效的打点）。
    var delay: Double
    let start = Date()
}

struct AppDissolve: View {
    /// 大多数粒子撞到底部的时刻（从开始炸开算）。
    static let impact = 0.54
    static let duration = 0.68
    static let count = 220

    let request: DissolveRequest
    @State private var dust: [Mote] = []

    struct Mote {
        var home: CGPoint
        var push: CGVector
        var color: Color
        var size: CGFloat
        var delay: Double
        /// 落点散开一点，路线带一点弧。
        var land: CGVector
        var bend: CGFloat
    }

    var body: some View {
        // 先在 body 里读出来：画布的闭包里读 @State，拿到的是上一次的空数组
        let motes = dust
        return TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSince(request.start) - request.delay
            let _ = FrameMonitor.count(.dust, tl.date)
            Canvas { ctx, _ in
                guard t >= 0 else { return }
                for m in motes { draw(m, t, &ctx) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { dust = Self.shatter(request) }
    }

    private func draw(_ m: Mote, _ t: Double, _ ctx: inout GraphicsContext) {
        let burst = HitCurve.hit(min(1, t / 0.45))
        let fall = HitCurve.plunge(min(1, max(0, (t - m.delay) / HitCurve.plunge.duration)))
        guard fall < 1 else { return }
        let x0 = m.home.x + m.push.dx * burst, y0 = m.home.y + m.push.dy * burst - 6 * burst
        let x1 = request.to.x + m.land.dx, y1 = request.to.y + m.land.dy
        let x = x0 + (x1 - x0) * fall + m.bend * CGFloat(sin(.pi * fall))
        let y = y0 + (y1 - y0) * fall
        // 冲下去时缩小；撞上前一刻还看得见
        let s = m.size * (1 - 0.55 * fall)
        let speed = fall * (1 - fall) * 4
        let r = CGRect(x: x - s / 2, y: y - s / 2 * (1 + speed * 1.6), width: s, height: s * (1 + speed * 1.6))
        ctx.opacity = min(1, 1.15 - fall * 0.35)
        ctx.fill(Path(roundedRect: r, cornerRadius: s * 0.4), with: .color(m.color))
    }

    @MainActor
    private static func shatter(_ q: DissolveRequest) -> [Mote] {
        var rng = SystemRandomNumberGenerator()
        var cells = pixels(q.path, grid: 18).shuffled(using: &rng)
        if cells.isEmpty { cells = (0..<count).map { i in (CGPoint(x: Double(i % 12) / 12, y: Double(i / 12) / 12), Color(hex: 0xC7D2FE)) } }
        let mid = CGPoint(x: q.from.midX, y: q.from.midY)
        return cells.prefix(count).map { cell in
            let home = CGPoint(x: q.from.minX + cell.0.x * q.from.width, y: q.from.minY + cell.0.y * q.from.height)
            let away = CGVector(dx: home.x - mid.x, dy: home.y - mid.y)
            let k = CGFloat.random(in: 0.5...1.5)
            return Mote(home: home,
                        push: CGVector(dx: away.dx * k + .random(in: -14...14), dy: away.dy * k + .random(in: -20...8)),
                        color: cell.1, size: q.from.width / 18 * .random(in: 0.9...1.6),
                        delay: impact - HitCurve.plunge.duration + .random(in: -0.10...0.10),
                        land: CGVector(dx: .random(in: -46...46), dy: .random(in: -7...7)),
                        bend: .random(in: -40...40))
        }
    }

    /// 图标缩成 grid × grid，返回不透明格子的位置（0…1，左上角为原点）和颜色。
    @MainActor
    private static func pixels(_ path: String, grid n: Int) -> [(CGPoint, Color)] {
        let scale = NSApp.windows.first { $0.isVisible }?.backingScaleFactor ?? 2
        guard let img = IconCache.shared.icon(forPath: path, side: AppDetailPanel.iconSide, scale: scale),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        var buf = [UInt8](repeating: 0, count: n * n * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return [] }
        var out: [(CGPoint, Color)] = []
        for y in 0..<n {
            for x in 0..<n {
                let i = (y * n + x) * 4
                let a = Double(buf[i + 3]) / 255
                guard a > 0.4 else { continue }
                out.append((CGPoint(x: (Double(x) + 0.5) / Double(n), y: (Double(y) + 0.5) / Double(n)),
                            Color(.sRGB, red: Double(buf[i]) / 255 / a, green: Double(buf[i + 1]) / 255 / a,
                                  blue: Double(buf[i + 2]) / 255 / a)))
            }
        }
        return out
    }
}

/// 慢慢呼吸的小图形：很久没打开的应用的月牙、正在运行的绿点。
/// 用一个 CALayer 的关键动画做，渲染服务器自己插值：主线程没有任何逐帧工作，几十行一起呼吸也一样。
/// 窗口看不见（MotionClock）或减少动态效果时动画撤掉，停在最亮的样子。
struct BreathingGlyph: NSViewRepresentable {
    enum Kind: Hashable { case moon, dot }
    var kind: Kind
    var color: NSColor
    var side: CGFloat
    /// 呼吸一次多少秒。
    var period: Double
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> GlyphView {
        let v = GlyphView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        v.setAccessibilityElement(false)
        v.setUp(Self.image(kind, color, side))
        return v
    }

    func updateNSView(_ v: GlyphView, context: Context) {
        v.breathe(clock.visible && !reduceMotion && MotionClock.frozenTime == nil ? period : nil)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: GlyphView, context: Context) -> CGSize? {
        CGSize(width: side, height: side)
    }

    @MainActor private static var images: [String: CGImage] = [:]

    @MainActor
    private static func image(_ kind: Kind, _ color: NSColor, _ side: CGFloat) -> CGImage? {
        let key = "\(kind)|\(color)|\(side)"
        if let i = images[key] { return i }
        let px = Int(side * 2)
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: 2, y: 2)
        let r = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.18, dy: side * 0.18)
        ctx.setShadow(offset: .zero, blur: side * 0.3, color: color.withAlphaComponent(0.9).cgColor)
        ctx.setFillColor(color.cgColor)
        switch kind {
        case .dot:
            ctx.fillEllipse(in: r)
        case .moon:
            // 大圆减去右上方的小圆
            let cut = r.offsetBy(dx: r.width * 0.36, dy: r.height * 0.22)
            ctx.addPath(CGPath(ellipseIn: r, transform: nil).subtracting(CGPath(ellipseIn: cut, transform: nil)))
            ctx.fillPath()
        }
        let img = ctx.makeImage()
        images[key] = img
        return img
    }

    final class GlyphView: NSView {
        private var running: Double?

        func setUp(_ image: CGImage?) {
            wantsLayer = true
            layer?.contents = image
            layer?.contentsGravity = .resizeAspect
        }

        func breathe(_ period: Double?) {
            guard period != running, let layer else { return }
            running = period
            layer.removeAnimation(forKey: "breathe")
            guard let period else { return }
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1.0
            a.toValue = 0.35
            a.duration = period / 2
            a.autoreverses = true
            a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // 按墙上时间对齐：滚动时新出现的行和别的行同步
            a.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: period)
            // 很慢的明暗变化，30 帧就看不出台阶
            a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 60, preferred: 30)
            layer.add(a, forKey: "breathe")
        }

        /// 被移出窗口再放回来时，图层上的动画会丢：重新加上。
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let p = running else { return }
            running = nil
            breathe(p)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

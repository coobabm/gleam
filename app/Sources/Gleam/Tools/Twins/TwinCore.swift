import SwiftUI

// 重影文件的光球：三颗半透明的「重影」。没在比对时合在一起，比对时慢慢散开又合拢，外面一圈是按字节算的进度。
// 60 Hz 的 Canvas；没在比对、窗口看不见、减少动态效果时整个停住（MotionClock）。

struct TwinCore: View {
    var palette: Palette
    /// 正在比对（或正在读文件大小）。
    var running: Bool
    /// 0...1；nil 是还说不准，外圈转一段弧。
    var progress: Double?
    var size: CGFloat
    /// 每找到一组加 1：鼓一下。
    var pulse = 0
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            GhostOrbs(palette: palette, spread: running ? 1 : 0.28, running: running)
                .frame(width: size * 1.7, height: size * 1.7)
            if running {
                Circle().stroke(.white.opacity(0.12), lineWidth: 3).frame(width: size, height: size)
                if let progress {
                    Circle().trim(from: 0, to: max(0.004, progress))
                        .stroke(AngularGradient(colors: [palette.glow.opacity(0.5), palette.accent], center: .center),
                                style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: size, height: size)
                        .animation(.linear(duration: 0.14), value: progress)
                        // 进度一直在走，这道弧每一帧都要重画；锥形渐变的描边交给 GPU 画，不占主线程
                        .gpuText(margin: 4)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !clock.visible || reduceMotion)) { tl in
                        Circle().trim(from: 0, to: 0.22)
                            .stroke(palette.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                            .rotationEffect(.degrees(reduceMotion ? 0 : clock.time(tl.date) * 200))
                    }
                    .frame(width: size, height: size)
                }
            }
        }
        .frame(width: size * 1.1, height: size * 1.1)
        .keyframeAnimator(initialValue: 1.0, trigger: pulse) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            CubicKeyframe(1.07, duration: 0.05)
            SpringKeyframe(1.0, duration: 0.45, spring: .init(response: 0.3, dampingRatio: 0.55))
        }
        .animation(.hit, value: running)
        .accessibilityHidden(true)
    }
}

private struct GhostOrbs: View, Animatable {
    var palette: Palette
    var spread: Double
    var running: Bool
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var animatableData: Double {
        get { spread }
        set { spread = newValue }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !running || !clock.visible || reduceMotion)) { tl in
            let t = running && !reduceMotion ? clock.time(tl.date) : 0.6
            let _ = FrameMonitor.count(.orb, tl.date, t: t)
            Canvas { ctx, size in draw(&ctx, size, t) }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let r = size.width / 1.7 * 0.27
        ctx.fill(Path(ellipseIn: CGRect(origin: .zero, size: size)),
                 with: .radialGradient(Gradient(colors: [palette.glow.opacity(0.34), palette.glow.opacity(0.08), .clear]),
                                       center: c, startRadius: r * 0.4, endRadius: size.width / 2))
        ctx.blendMode = .plusLighter
        // 叠在一起时每颗淡一点，中间才不会糊成一团白
        let dim = 0.5 + 0.5 * min(1, spread)
        for i in 0..<3 {
            let k = Double(i)
            // 散开的距离一呼一吸，三颗错开；方向慢慢转
            let drift = spread * (0.72 + 0.28 * sin(t * 1.25 + k * 2.1))
            let a = t * 0.42 + k * 2 * .pi / 3
            let p = CGPoint(x: c.x + CGFloat(cos(a) * drift) * r * 0.62, y: c.y + CGFloat(sin(a) * drift) * r * 0.62)
            let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
            let ball = Path(ellipseIn: rect)
            ctx.fill(ball, with: .radialGradient(
                Gradient(stops: [.init(color: palette.accent.opacity(0.5 * dim), location: 0),
                                 .init(color: palette.glow.opacity(0.34 * dim), location: 0.55),
                                 .init(color: palette.glow.opacity(0.12), location: 1)]),
                center: CGPoint(x: p.x - r * 0.3, y: p.y - r * 0.38), startRadius: 0, endRadius: r * 1.7))
            ctx.stroke(ball, with: .color(palette.accent.opacity(0.4)), lineWidth: 1)
        }
    }
}

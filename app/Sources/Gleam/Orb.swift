import SwiftUI

/// 中间那颗玻璃光球。外圈的粒子、旋转光环和呼吸都在这里。
struct OrbView<Content: View>: View {
    var phase: Phase
    var palette: Palette
    /// 0...1，扫描和清理时外圈进度。
    var progress: Double
    var size: CGFloat
    var burst: Int
    var gulp: Int
    var charge: Int
    @ViewBuilder var content: () -> Content
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion
    /// 停稳了、可以换成 CalmOrb 画的样子，和画它的着色器。
    @State private var settled: (look: OrbLook, painter: OrbPainter)?
    /// 已经换过去的样子。
    @State private var calm: OrbLook?

    var body: some View {
        // 扫描和清理时跟随屏幕刷新率（ProMotion 上 120 Hz）；静止下来先 60 Hz，停稳了换成 CalmOrb。
        // 窗口看不见时整个停住，回来时接着转；“减少动态效果”时也停住，只剩跟着进度走的弧线。
        let look = OrbLook(phase: phase, palette: palette, size: size)
        let handed = calm == look && !reduceMotion
        Paced(rate: !clock.visible || reduceMotion || handed ? 0 : look.busy ? .infinity : 60) { now in
            // “减少动态效果”时钉在一个固定的姿态：进度变化引起的重算也不会让它动起来。
            let t = reduceMotion ? 0 : clock.time(now)
            let _ = FrameMonitor.count(.orb, now, t: t)
            ZStack {
                // 背后的大光晕（用径向渐变代替模糊，逐帧缩放也不用重新算模糊）
                Circle()
                    .fill(RadialGradient(colors: [palette.glow.opacity(phase == .scanning || phase == .cleaning ? 0.55 : 0.4),
                                                  palette.glow.opacity(0.12), .clear],
                                         center: .center, startRadius: size * 0.3, endRadius: size * 0.95))
                    .frame(width: size * 1.9, height: size * 1.9)
                    .scaleEffect(1 + 0.04 * sin(t * 1.3))

                ParticleField(time: t, mode: particleMode, color: palette.accent)
                    .frame(width: size * 2.1, height: size * 2.1)
                    .allowsHitTesting(false)

                ring(t: t)

                sphere(t: t)
            }
            .scaleEffect(look.breath(t))
            // 整颗球（光晕、粒子、光环、球体）合成一张 Metal 纹理。卡片飞过来叠在上面时，
            // 只需要合成两张纹理，不会把球和卡片塞进同一个图层逐帧重画。
            .drawingGroup()
        }
        // 换手就在一帧里换，不跟着换阶段的动画淡入淡出
        .animation(nil) { $0.opacity(handed ? 0 : 1) }
        .overlay {
            // 样子一变，这一帧就藏起来，下面的 task 再拿掉；直接拿掉的话，它会跟着换阶段的动画慢慢淡出，两颗球叠在一起
            if let settled {
                CalmOrb(look: settled.look, painter: settled.painter, live: settled.look == look, shown: handed) { calm = look }
                    .frame(width: settled.look.size * 2.1, height: settled.look.size * 2.1)
                    .accessibilityHidden(true)
            }
        }
        .task(id: look.busy || reduceMotion ? nil : look) {
            (settled, calm) = (nil, nil)
            guard !look.busy, !reduceMotion, (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
            guard let painter = await OrbPainter.prepared.value, !Task.isCancelled else { return }
            settled = (look, painter)
        }
        // 球里的文字放在逐帧刷新的 Paced 外面，不用每帧重算。
        .overlay {
            content()
                .frame(width: size * 0.8, height: size * 0.8)
        }
        .frame(width: size, height: size)
        // 开始扫描：先缩一下蓄力，在音效最高点（约 0.16 秒）猛地弹开，然后刹住。
        .keyframeAnimator(initialValue: 1.0, trigger: burst) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            CubicKeyframe(0.93, duration: 0.12)
            CubicKeyframe(1.09, duration: 0.1)
            SpringKeyframe(1.0, duration: 0.6, spring: .init(response: 0.45, dampingRatio: 0.55))
        }
        // 吞下一张卡片：像被撞了一下，第一帧就最快，弹簧把它拉回来（最大约 1.07 倍）。
        // 只给初速度，不要先用一段关键帧“鼓上去”：那样最快的一帧会晚三十毫秒，“噗”声已经过了。
        .keyframeAnimator(initialValue: 1.0, trigger: gulp) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            SpringKeyframe(1.0, duration: 0.5, spring: .init(response: 0.32, dampingRatio: 0.5), startVelocity: 2.5)
        }
        // 开始清理：跟着气流慢慢鼓起来，在气流最响的那一刻猛地收回（第一张卡片也正好撞进来），收回的第一帧最快。
        .keyframeAnimator(initialValue: 1.0, trigger: charge) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            CubicKeyframe(1.1, duration: Beat.gust, startVelocity: 0, endVelocity: 0.3)
            SpringKeyframe(1.0, duration: 0.6, spring: .init(response: 0.35, dampingRatio: 0.6), startVelocity: -2)
        }
    }

    private var particleMode: ParticleField.Mode {
        switch phase {
        case .idle, .results: return .drift
        case .scanning, .cleaning: return .inflow
        case .done: return .outflow
        }
    }

    @ViewBuilder
    private func sphere(t: Double) -> some View {
        ZStack {
            // 主体：深色玻璃，左上透光
            Circle()
                .fill(RadialGradient(stops: [.init(color: palette.accent, location: 0),
                                             .init(color: palette.glow, location: 0.22),
                                             .init(color: palette.mid, location: 0.62),
                                             .init(color: palette.deep, location: 1)],
                                     center: UnitPoint(x: 0.32, y: 0.26),
                                     startRadius: 0, endRadius: size * 0.82))
            // 内部缓慢流动的光
            Circle()
                .fill(AngularGradient(colors: [palette.accent.opacity(0.0), palette.accent.opacity(0.12),
                                               palette.accent.opacity(0.26), palette.accent.opacity(0.1),
                                               palette.glow.opacity(0.0), palette.side.opacity(0.22),
                                               palette.side.opacity(0.4), palette.side.opacity(0.18),
                                               palette.accent.opacity(0.0)],
                                      center: .center))
                // 渐变本身不变，只旋转图层：CPU 不用每帧重画锥形渐变
                .rotationEffect(.degrees(t * 25))
                .mask(RadialGradient(colors: [.clear, .black], center: .center,
                                     startRadius: size * 0.05, endRadius: size * 0.5))
                .blendMode(.plusLighter)
            // 顶部高光
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.62, height: size * 0.34)
                .offset(y: -size * 0.27)
                // 这个 2 pt 的小模糊保留：换成椭圆渐变遮罩时边缘会多出一圈亮边，对不上原来的样子
                .blur(radius: 2)
            // 底部反光：原来是实心椭圆加大半径模糊，每次重画都要在 drawingGroup 里跑一遍高斯模糊。
            // 现在用椭圆渐变直接画出模糊后的样子（离屏逐像素拟合过，和原来相差约 2/255）。
            Ellipse()
                .fill(EllipticalGradient(stops: [.init(color: palette.accent.opacity(0.277), location: 0),
                                                 .init(color: palette.accent.opacity(0.251), location: 0.25),
                                                 .init(color: palette.accent.opacity(0.151), location: 0.5),
                                                 .init(color: palette.accent.opacity(0.033), location: 0.75),
                                                 .init(color: palette.accent.opacity(0), location: 1)],
                                         center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5))
                .frame(width: size * 0.8, height: size * 0.3)
                .offset(y: size * 0.38)
            Circle()
                .strokeBorder(AngularGradient(colors: [.white.opacity(0.75), .white.opacity(0.08), .white.opacity(0.4),
                                                       .white.opacity(0.05), .white.opacity(0.75)],
                                              center: .center), lineWidth: 1.4)
                .rotationEffect(.degrees(-t * 18))
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    @ViewBuilder
    private func ring(t: Double) -> some View {
        let d = size + size * 0.16
        ZStack {
            // 细的底圈
            Circle()
                .stroke(.white.opacity(0.08), lineWidth: 3)
            switch phase {
            case .scanning:
                // 飞快旋转的彗星弧（“减少动态效果”时不画，进度弧照常）
                if !reduceMotion {
                    Circle()
                        .trim(from: 0, to: 0.3)
                        .stroke(AngularGradient(colors: [palette.accent.opacity(0), palette.accent, .white],
                                                center: .center, startAngle: .degrees(0), endAngle: .degrees(108)),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(t * 260))
                }
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(palette.glow.opacity(0.9), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.hit, value: progress)
            case .cleaning:
                // 引擎大约每 33 毫秒报一次进度，本身不带动画，弧线会一格一格地跳。给这两道弧补一个很短的线性动画，
                // 让它们按屏幕刷新率走；卡片飞进球里时的跳变自带 .hit 动画，不受影响。窗口看不见时不补。
                let follow = clock.visible
                Group {
                    // 先画一道宽而淡的描边当光晕，比 shadow 便宜得多
                    RingArc(end: max(0.02, progress))
                        .stroke(palette.glow.opacity(0.25), style: StrokeStyle(lineWidth: 14, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    RingArc(end: max(0.02, progress))
                        .stroke(AngularGradient(colors: [palette.glow, palette.accent, .white, palette.glow],
                                                center: .center),
                                style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .transaction { if $0.animation == nil && follow { $0.animation = .linear(duration: 0.05) } }
            case .done:
                Circle()
                    .stroke(palette.glow.opacity(0.22), lineWidth: 14)
                Circle()
                    .stroke(AngularGradient(colors: [palette.glow, palette.accent, palette.glow], center: .center),
                            style: StrokeStyle(lineWidth: 4))
                    .rotationEffect(.degrees(t * 30))
            default:
                // 待机：一圈慢慢转的虚线
                Circle()
                    .stroke(palette.accent.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 9]))
                    .rotationEffect(.degrees(t * 8))
            }
        }
        .frame(width: d, height: d)
    }
}

/// 清理进度弧，画出来和 Circle().trim(from: 0, to: end) 一样。
/// 单独写成形状，是为了在 GLEAM_FPS_LOG 下数一数每秒实际画出了几个不同的进度值。
private struct RingArc: Shape {
    var end: Double

    var animatableData: Double {
        get { end }
        set { end = newValue }
    }

    func path(in rect: CGRect) -> Path {
        FrameMonitor.ring(end)
        return Circle().trim(from: 0, to: end).path(in: rect)
    }
}

/// 光球周围的粒子。位置全部由时间算出来，不保存状态，开销很小。
struct ParticleField: View {
    enum Mode { case drift, inflow, outflow }
    var time: Double
    var mode: Mode
    var color: Color

    /// 每颗粒子固定不变的随机数、大小、带不带柔光：只算一次，不用每帧重算。
    private struct Seed {
        let r1, r2, r3, dot: Double
        let halo: Bool
    }

    private static let seeds: [Seed] = (0..<110).map { i in
        let r1 = rand(i, 1), r2 = rand(i, 2)
        return Seed(r1: r1, r2: r2, r3: rand(i, 3), dot: 1.2 + r2 * 2.6, halo: r1 > 0.86)
    }

    private static func rand(_ i: Int, _ k: Double) -> Double {
        let x = sin(Double(i) * 12.9898 + k * 78.233) * 43758.5453
        return x - floor(x)
    }

    static var count: Int { seeds.count }

    /// 第 i 颗在某一刻的样子，位置从球心算起；reach 是最远能到多远。CalmOrb 也用它。
    static func particle(_ i: Int, time: Double, mode: Mode, reach R: Double) -> (x: Double, y: Double, dot: Double, alpha: Double, halo: Bool) {
        let s = seeds[i], r1 = s.r1, r2 = s.r2
        var radius: Double
        var angle = s.r3 * .pi * 2
        var alpha: Double
        switch mode {
        case .drift:
            radius = R * (0.5 + 0.48 * r1) + sin(time * 0.6 + Double(i)) * 6
            angle += time * 0.06 * (r2 - 0.5)
            alpha = 0.18 + 0.4 * pow(sin(time * (0.6 + r2) + Double(i)), 2)
        case .inflow:
            // 螺旋着被吸进中心，越靠近越快
            let speed = 0.35 + r2 * 0.45
            let p = (time * speed + r1).truncatingRemainder(dividingBy: 1)
            let eased = p * p
            radius = R * (1 - eased) * 0.98 + R * 0.25 * eased
            angle += eased * 2.4
            alpha = sin(p * .pi) * 0.95
        case .outflow:
            let p = (time * (0.12 + r2 * 0.15) + r1).truncatingRemainder(dividingBy: 1)
            radius = R * (0.45 + 0.55 * p)
            angle += p * 0.6
            alpha = (1 - p) * 0.8
        }
        // 快到画布边上时淡掉：柔光和呼吸的缩放会伸到画布外面，被切出一道直边
        alpha *= max(0, min(1, (R * 0.975 - radius - s.dot * 2.1) / 10))
        return (cos(angle) * radius, sin(angle) * radius, s.dot, alpha, s.halo)
    }

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let R = min(size.width, size.height) / 2
            ctx.blendMode = .plusLighter
            // 颜色每帧只建一次，每颗粒子的透明度交给 ctx.opacity
            let shading = GraphicsContext.Shading.color(color)
            for i in 0..<Self.count {
                let s = Self.particle(i, time: time, mode: mode, reach: R)
                let dot = s.dot, alpha = s.alpha
                let p = CGPoint(x: c.x + s.x, y: c.y + s.y)
                let rect = CGRect(x: p.x - dot / 2, y: p.y - dot / 2, width: dot, height: dot)
                ctx.opacity = alpha
                ctx.fill(Path(ellipseIn: rect), with: shading)
                if s.halo {
                    // 少数粒子带一圈柔光
                    let halo = rect.insetBy(dx: -dot * 1.6, dy: -dot * 1.6)
                    ctx.opacity = alpha * 0.18
                    ctx.fill(Path(ellipseIn: halo), with: shading)
                }
            }
        }
    }
}

/// 清理完成时从中心炸开的彩纸：初速度最大，随后被空气阻力刹住、慢慢落下。
struct ConfettiBurst: View {
    var trigger: Int
    /// 炸开的中心点（在本视图坐标里）；为空时用视图中上部。
    var origin: (() -> CGPoint)? = nil
    var colors: [Color]
    @State private var start: Date?
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: start == nil || !clock.visible)) { tl in
            let _ = FrameMonitor.count(.confetti, tl.date)
            Canvas { ctx, size in
                guard let start else { return }
                let t = tl.date.timeIntervalSince(start)
                guard t < 3.2 else { return }
                let c = origin?() ?? CGPoint(x: size.width / 2, y: size.height * 0.42)
                let k = 3.2 // 阻力
                let g = 140.0 // 重力
                for i in 0..<160 {
                    let r1 = rand(i, 1), r2 = rand(i, 2), r3 = rand(i, 3), r4 = rand(i, 4)
                    let angle = r1 * .pi * 2
                    let v0 = 520 + r2 * 720
                    let travel = (1 - exp(-k * t)) / k
                    let x = c.x + cos(angle) * v0 * travel
                    let y = c.y + sin(angle) * v0 * travel * 0.8 + 0.5 * g * t * t * (0.6 + r3)
                    let fade = max(0, min(1, (3.2 - t) / 0.9))
                    let w = 5 + r4 * 6, h = 3 + r3 * 4
                    var path = Path(roundedRect: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), cornerRadius: 1)
                    let spin = t * (4 + r2 * 8) + r1 * 6
                    path = path.applying(CGAffineTransform(rotationAngle: spin)
                        .concatenating(CGAffineTransform(scaleX: 1, y: abs(cos(t * 5 + r3 * 6)) * 0.8 + 0.2))
                        .concatenating(CGAffineTransform(translationX: x, y: y)))
                    ctx.fill(path, with: .color(colors[i % colors.count].opacity(fade)))
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) {
            // “减少动态效果”时不放彩纸（完成的音效照常）
            guard !reduceMotion else { return }
            start = .now
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3.3))
                start = nil
            }
        }
    }

    private func rand(_ i: Int, _ k: Double) -> Double {
        let x = sin(Double(i) * 91.345 + k * 47.853) * 24634.6345
        return x - floor(x)
    }
}

/// 一笔画出来的对勾。
struct DrawnCheckmark: View {
    var progress: Double
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w * 0.2, y: h * 0.53))
                p.addLine(to: CGPoint(x: w * 0.42, y: h * 0.74))
                p.addLine(to: CGPoint(x: w * 0.8, y: h * 0.3))
            }
            .trim(from: 0, to: progress)
            .stroke(.white, style: StrokeStyle(lineWidth: w * 0.09, lineCap: .round, lineJoin: .round))
            .shadow(color: .white.opacity(0.6), radius: 6)
        }
    }
}

/// 背景：缓慢流动的极光网格渐变，换阶段时整体淡入新配色。
///
/// 换配色跟着极光自己的 30 Hz 走，不另开一条 120 Hz 的动画：整窗大小的网格渐变逐帧重画时，
/// 屏幕合成跟不上，换页以后整整 1.1 秒只有 60–80 帧，主线程其实是闲着的。30 Hz 的渐变在这么慢的过渡里看不出来。
/// 平时只流动，10 Hz 就够：流得最快的时候，一步之间几乎每个像素的变化都不超过 1/255。
struct AuroraBackground: View {
    var palette: Palette
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Island { AuroraFlow(palette: palette).environment(clock).environment(\.reduceMotion, reduceMotion) }
                .accessibilityHidden(true)
            // 四角压暗
            RadialGradient(colors: [.clear, .black.opacity(0.45)], center: .center, startRadius: 200, endRadius: 900)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}

private struct AuroraFlow: View {
    var palette: Palette
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var blend = PaletteBlend()
    /// 每换一次配色加 1。
    @State private var turn = 0
    /// 正在过渡：打开了“减少动态效果”时网格不动，配色照样过渡。
    @State private var blending = false

    var body: some View {
        // 窗口看不见时停住；换阶段时逐帧混合两套配色，而不是叠两层做淡入淡出：
        // 叠层的做法在阶段连续切换时偶尔会留下一层旧背景不消失。
        Paced(rate: !clock.visible || reduceMotion && !blending ? 0 : blending ? 30 : 10) { now in
            let _ = FrameMonitor.count(.aurora, now)
            AuroraMesh(palette: blend.palette(at: turn > 0 ? .now : now), t: reduceMotion ? 0 : clock.time(now) * 0.18)
        }
        .onChange(of: palette, initial: true) { _, new in
            blend.go(to: new, at: .now)
            turn += 1
            blending = true
        }
        .task(id: turn) {
            try? await Task.sleep(for: .seconds(PaletteBlend.duration + 0.05))
            if !Task.isCancelled { blending = false }
        }
    }
}

/// 从一套配色慢慢过渡到另一套。不参与 SwiftUI 观察：逐帧读它不会引起重算（同 GeometryBox）。
final class PaletteBlend {
    static let duration = 1.1
    private var from = Palette.idle
    private var to = Palette.idle
    private var since = Date.distantPast

    /// 从屏幕上这一刻的颜色接着走：上一次过渡走到一半时换阶段（比如刚开始扫描就按停止），背景不会跳到上一套配色的终点。
    func go(to new: Palette, at now: Date) {
        from = palette(at: now)
        to = new
        since = now
    }

    func palette(at now: Date) -> Palette {
        let x = now.timeIntervalSince(since) / Self.duration
        return x >= 1 ? to : Palette.mix(from, to, UnitCurve.easeInOut.value(at: max(0, x)))
    }
}

extension Palette {
    static func mix(_ a: Palette, _ b: Palette, _ t: Double) -> Palette {
        if t <= 0 { return a }
        if t >= 1 { return b }
        return Palette(deep: a.deep.mix(with: b.deep, by: t), mid: a.mid.mix(with: b.mid, by: t),
                       side: a.side.mix(with: b.side, by: t), glow: a.glow.mix(with: b.glow, by: t),
                       accent: a.accent.mix(with: b.accent, by: t))
    }
}

private struct AuroraMesh: View {
    var palette: Palette
    var t: Double

    var body: some View {
        let center = palette.mid.mix(with: palette.glow, by: 0.38)
        MeshGradient(
            width: 3, height: 3,
            points: [
                [0, 0], [Float(0.5 + 0.12 * sin(t)), 0], [1, 0],
                [0, Float(0.5 + 0.14 * sin(t * 0.8))],
                [Float(0.5 + 0.18 * sin(t * 1.3)), Float(0.45 + 0.15 * cos(t * 0.9))],
                [1, Float(0.5 + 0.12 * cos(t * 1.1))],
                [0, 1], [Float(0.5 + 0.12 * cos(t * 0.7)), 1], [1, 1],
            ],
            colors: [
                palette.deep, palette.side, palette.deep,
                palette.mid, center, palette.side,
                palette.deep, palette.mid, palette.deep,
            ],
            smoothsColors: true
        )
    }
}

import AppKit
import Metal
import QuartzCore
import SwiftUI

/// 光球的一个样子。换了任何一样，就要重新停稳。
struct OrbLook: Hashable {
    var phase: Phase
    var palette: Palette
    var size: CGFloat

    var busy: Bool { phase == .scanning || phase == .cleaning }

    /// 一呼一吸，整颗球一起缩放。
    func breath(_ t: Double) -> CGFloat {
        switch phase {
        case .idle: return 1 + 0.018 * sin(t * 1.7)
        case .scanning: return 1 + 0.008 * sin(t * 7)
        default: return 1 + 0.01 * sin(t * 1.4)
        }
    }
}

/// 停稳以后的光球：和 OrbView 一模一样，但由一小段 Metal 着色器在后台队列里画，主线程几乎不动。
///
/// SwiftUI 画一帧光球要重算几十个视图、排版，再把渐变和模糊交给 GPU；待机时一直这么画，一个核要占掉一成多。
/// 换阶段、变大变小、扫描和清理还是 SwiftUI 画，停稳一秒多才换过来，一变就在同一帧换回去。
/// 改 OrbView 的样子时这里要一起改，SpeedTests 会把两边画出来的比一比。
struct CalmOrb: NSViewRepresentable {
    let look: OrbLook
    let painter: OrbPainter
    /// 样子还没变，照常画。
    var live: Bool
    /// 轮到它了；之前先藏着，等画好一帧（onReady）再换。
    var shown: Bool
    var onReady: () -> Void
    @Environment(MotionClock.self) private var clock

    func makeNSView(context: Context) -> CalmOrbView {
        CalmOrbView(look: look, painter: painter, clock: clock, onReady: onReady)
    }

    func updateNSView(_ v: CalmOrbView, context: Context) {
        v.show(shown)
        v.run(live && clock.visible)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CalmOrbView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

final class CalmOrbView: NSView {
    /// 一秒画几次。这时动得最快的是虚线圈和清理完成后往外飘的粒子，一步也只走一个点上下。
    /// 60 次的话 CPU 正好翻倍：贵的是每一帧交给 GPU 的那一套，不是画。
    private static let rate = 30.0

    private let scene: OrbPainter.Scene
    private let painter: OrbPainter
    private let clock: MotionClock
    private var onReady: (() -> Void)?
    private let metal = CAMetalLayer()
    private var beat: Metronome.Beat?

    fileprivate init(look: OrbLook, painter: OrbPainter, clock: MotionClock, onReady: @escaping () -> Void) {
        scene = OrbPainter.Scene(look)
        self.painter = painter
        self.clock = clock
        self.onReady = onReady
        super.init(frame: .zero)
        metal.device = painter.device
        metal.pixelFormat = OrbPainter.format
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.maximumDrawableCount = 2
        metal.isOpaque = false
        metal.opacity = 0
        metal.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        layer = metal
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    // 只是画面，点按归上面的按钮。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { run(false) }
    }

    func show(_ on: Bool) { metal.opacity = on ? 1 : 0 }

    func run(_ on: Bool) {
        if on, beat == nil {
            beat = Metronome.shared.start(Self.rate) { [weak self] now in self?.draw(now) }
        } else if !on, let beat {
            Metronome.shared.stop(beat)
            self.beat = nil
        }
    }

    private func draw(_ now: Date) {
        guard let scale = window?.backingScaleFactor, bounds.width > 0 else { return }
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if metal.drawableSize != pixels {
            metal.contentsScale = scale
            metal.drawableSize = pixels
        }
        let t = clock.time(now)
        FrameMonitor.count(.orb, now, t: t)
        var done: (@Sendable () -> Void)?
        if onReady != nil {
            done = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.ready() } } }
        }
        painter.present(scene, t, scale: scale, on: metal, done: done)
    }

    private func ready() {
        onReady?()
        onReady = nil
    }
}

/// 画光球的着色器。取不到 Metal 设备或者编译不过时是 nil，光球就一直由 SwiftUI 画。
final class OrbPainter: @unchecked Sendable {
    static let format = MTLPixelFormat.bgra8Unorm

    /// 第一次用到时在后台编译一次，几十毫秒。
    static let prepared = Task.detached(priority: .utility) { () -> OrbPainter? in
        let start = CACurrentMediaTime()
        let painter = OrbPainter()
        FrameMonitor.note(String(format: "orb_shader ok=%@ ms=%.1f", "\(painter != nil)", (CACurrentMediaTime() - start) * 1000))
        return painter
    }

    /// 一个样子里不随时间变的东西。
    struct Scene: Sendable {
        fileprivate let look: OrbLook
        fileprivate let glow, accent, mid, deep, side: SIMD4<Float>

        init(_ look: OrbLook) {
            func rgb(_ c: Color) -> SIMD4<Float> {
                let r = c.resolve(in: EnvironmentValues())
                return [r.red, r.green, r.blue, 1]
            }
            self.look = look
            let p = look.palette
            (glow, accent, mid, deep, side) = (rgb(p.glow), rgb(p.accent), rgb(p.mid), rgb(p.deep), rgb(p.side))
        }
    }

    let device: MTLDevice
    private let commands: MTLCommandQueue
    private let over, plus: MTLRenderPipelineState
    private let work = DispatchQueue(label: "gleam.orb", qos: .userInteractive)
    private let idle = DispatchSemaphore(value: 1)

    init?() {
        // 有两块显卡的 Intel 笔记本用省电的那块：为一颗停着的球叫醒独立显卡不值得
        guard let device = MTLCopyAllDevices().first(where: \.isLowPower) ?? MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        func pipeline(_ vertex: String, _ fragment: String, under: MTLBlendFactor) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            let c = d.colorAttachments[0]!
            c.pixelFormat = Self.format
            c.isBlendingEnabled = true
            (c.sourceRGBBlendFactor, c.sourceAlphaBlendFactor) = (.one, .one)
            (c.destinationRGBBlendFactor, c.destinationAlphaBlendFactor) = (under, under)
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let over = pipeline("whole", "orb", under: .oneMinusSourceAlpha), let plus = pipeline("bead", "spark", under: .one) else { return nil }
        (self.device, self.commands, self.over, self.plus) = (device, commands, over, plus)
    }

    /// 在后台队列里画一帧。上一帧还没画完就跳过这一帧：窗口被挡住时系统会迟迟不还图，不能等它。
    /// 真的画出来了才叫 done（在别的线程上）。
    func present(_ scene: Scene, _ t: Double, scale: CGFloat, on layer: CAMetalLayer, done: (@Sendable () -> Void)? = nil) {
        guard idle.wait(timeout: .now()) == .success else { return }
        work.async { [self] in
            guard let drawable = layer.nextDrawable(), let buffer = encode(scene, t, scale: scale, into: drawable.texture) else {
                idle.signal()
                return
            }
            buffer.present(drawable)
            buffer.addCompletedHandler { [idle] _ in
                idle.signal()
                done?()
            }
            buffer.commit()
        }
    }

    /// 和着色器里的 Orb、Bead 一项对一项。
    private struct Uniforms {
        var glow, accent, mid, deep, side: SIMD4<Float>
        var reach: SIMD2<Float>
        var scale, size, breath, halo, light, rim, ring: Float
        var done, front: Int32
    }

    private struct Bead {
        var at: SIMD2<Float>
        var radius, alpha: Float
    }

    func encode(_ s: Scene, _ t: Double, scale: CGFloat, into texture: MTLTexture) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let buffer = commands.makeCommandBuffer(), let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        let size = Double(s.look.size), breath = Double(s.look.breath(t)), done = s.look.phase == .done
        func turn(_ degrees: Double) -> Float { Float((degrees / 360).truncatingRemainder(dividingBy: 1) * 2 * .pi) }
        var u = Uniforms(glow: s.glow, accent: s.accent, mid: s.mid, deep: s.deep, side: s.side,
                         reach: SIMD2(Float(texture.width), Float(texture.height)) / Float(scale * 2),
                         scale: Float(scale), size: Float(size), breath: Float(breath), halo: Float(1 + 0.04 * sin(t * 1.3)),
                         light: turn(t * 25), rim: turn(-t * 18), ring: turn(t * (done ? 30 : 8)), done: done ? 1 : 0, front: 0)
        var beads: [Bead] = []
        beads.reserveCapacity(ParticleField.count + 32)
        for i in 0..<ParticleField.count {
            let p = ParticleField.particle(i, time: t, mode: done ? .outflow : .drift, reach: size * 1.05)
            let at = SIMD2(Float(p.x * breath), Float(p.y * breath)), r = p.dot / 2 * breath
            beads.append(Bead(at: at, radius: Float(r), alpha: Float(p.alpha)))
            if p.halo { beads.append(Bead(at: at, radius: Float(r * 4.2), alpha: Float(p.alpha * 0.18))) }
        }
        // 先是背后的光晕，再是粒子（叠加变亮），最上面是外圈和球
        let length = MemoryLayout<Uniforms>.stride
        e.setRenderPipelineState(over)
        e.setVertexBytes(&u, length: length, index: 0)
        e.setFragmentBytes(&u, length: length, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.setRenderPipelineState(plus)
        e.setVertexBytes(beads, length: MemoryLayout<Bead>.stride * beads.count, index: 1)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: beads.count)
        u.front = 1
        e.setRenderPipelineState(over)
        e.setFragmentBytes(&u, length: length, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.endEncoding()
        return buffer
    }

    /// 坐标的单位是点，原点在球心，y 向下。颜色和 SwiftUI 一样，直接用 sRGB 的数值叠加。
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Orb {
        float4 glow, accent, mid, deep, side;
        float2 reach;
        float scale, size, breath, halo, light, rim, ring;
        int done, front;
    };
    struct Bead { float2 at; float radius, alpha; };
    struct Point { float4 position [[position]]; float2 p; float radius [[flat]]; float4 color [[flat]]; };

    vertex Point whole(uint i [[vertex_id]], constant Orb &o [[buffer(0)]]) {
        float2 c = float2(i & 1, i >> 1) * 2 - 1;
        return { float4(c.x, -c.y, 0, 1), c * o.reach, 0, float4(0) };
    }

    vertex Point bead(uint i [[vertex_id]], uint n [[instance_id]], constant Orb &o [[buffer(0)]], constant Bead *beads [[buffer(1)]]) {
        Bead b = beads[n];
        float2 c = (float2(i & 1, i >> 1) * 2 - 1) * (b.radius + 1 / o.scale), at = (b.at + c) / o.reach;
        return { float4(at.x, -at.y, 0, 1), c, b.radius, float4(o.accent.rgb, 1) * b.alpha };
    }

    fragment float4 spark(Point v [[stage_in]], constant Orb &o [[buffer(0)]]) {
        return v.color * saturate((v.radius - length(v.p)) * o.scale + 0.5);
    }

    float4 ink(float4 c, float alpha) { return float4(c.rgb * alpha, alpha); }
    float4 over(float4 top, float4 under) { return top + under * (1 - top.a); }
    // d 是到边缘的距离，里面为正：边缘那一个像素按盖住多少算
    float edge(float d, constant Orb &o) { return saturate(d * o.breath * o.scale + 0.5); }
    // 绕着圆心走了几分之几圈，从右边开始顺时针
    float around(float2 p, float turn) { return fract((atan2(p.y, p.x) - turn) / (2 * M_PI_F)); }

    // SwiftUI 的渐变在 OKLab 里过渡；直接混 sRGB 的数值，中间那一段会亮出 5/255
    float3 cone(float3 c) {
        c = select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);
        return pow(float3(dot(c, float3(0.4122215, 0.5363325, 0.0514460)), dot(c, float3(0.2119035, 0.6806995, 0.1073970)),
                          dot(c, float3(0.0883025, 0.2817188, 0.6299787))), 1.0 / 3);
    }
    float4 between(float4 a, float4 b, float x) {
        float3 l = mix(cone(a.rgb), cone(b.rgb), x);
        l = l * l * l;
        float3 c = max(float3(dot(l, float3(4.0767417, -3.3077116, 0.2309699)), dot(l, float3(-1.2684380, 2.6097574, -0.3413194)),
                              dot(l, float3(-0.0041961, -0.7034186, 1.7076147))), 0.0);
        return float4(select(1.055 * pow(c, 1 / 2.4) - 0.055, c * 12.92, c <= 0.0031308), 1);
    }

    // 糊开过的边：x 是到边缘的距离除以模糊半径
    float soft(float x) {
        x /= 1.4142136;
        float t = 1 / (1 + 0.47047 * abs(x));
        return 0.5 + 0.5 * sign(x) * (1 - t * (0.3480242 + t * (-0.0958798 + t * 0.7478556)) * exp(-x * x));
    }

    fragment float4 orb(Point v [[stage_in]], constant Orb &o [[buffer(0)]]) {
        float2 p = v.p / o.breath;
        float r = length(p), s = o.size;
        if (!o.front) {
            float x = saturate((r / o.halo - s * 0.3) / (s * 0.65)) * 2;
            return ink(o.glow, x < 1 ? mix(0.4, 0.12, x) : mix(0.12, 0.0, x - 1));
        }
        float4 c = float4(0);
        if (r > s * 0.45) {
            float far = s * 0.58, off = abs(r - far);
            c = ink(float4(1), 0.08 * edge(1.5 - off, o));
            if (o.done) {
                c = over(ink(o.glow, 0.22 * edge(7 - off, o)), c);
                c = over(ink(mix(o.glow, o.accent, 1 - abs(around(p, o.ring) * 2 - 1)), edge(2 - off, o)), c);
            } else {
                // 虚线：长 2 隔 9，两头是圆的
                float whole = 2 * M_PI_F * far, along = around(p, o.ring) * whole, x = fmod(along, 11.0);
                float gap = min(min(max(abs(x - 1) - 1, 0.0), 11 - x), whole - along);
                c = over(ink(o.accent, 0.45 * edge(0.75 - length(float2(gap, off)), o)), c);
            }
        }
        float inside = edge(s / 2 - r, o);
        if (inside <= 0) return c;
        // 主体
        float x = saturate(length(p - float2(-0.18, -0.24) * s) / (s * 0.82));
        float4 b = x < 0.22 ? between(o.accent, o.glow, x / 0.22)
            : x < 0.62 ? between(o.glow, o.mid, (x - 0.22) / 0.4) : between(o.mid, o.deep, (x - 0.62) / 0.38);
        // 内部缓慢流动的光
        float4 light[9] = { float4(0), ink(o.accent, 0.12), ink(o.accent, 0.26), ink(o.accent, 0.1), float4(0),
                            ink(o.side, 0.22), ink(o.side, 0.4), ink(o.side, 0.18), float4(0) };
        x = around(p, o.light) * 8;
        int i = min(int(x), 7);
        b.rgb = saturate(b.rgb + mix(light[i], light[i + 1], x - i).rgb * saturate((r - s * 0.05) / (s * 0.45)));
        // 顶部高光，边上糊开 2 点
        float2 h = float2(0.31, 0.17) * s, q = p - float2(0, -0.27) * s;
        float k = length(q / h);
        b = over(ink(float4(1), 0.42 * saturate(0.5 - q.y / (2 * h.y)) * soft((1 - k) * k / max(length(q / (h * h)), 1e-4) / 2)), b);
        // 底部反光
        float faint[5] = { 0.277, 0.251, 0.151, 0.033, 0 };
        x = saturate(length((p - float2(0, 0.38) * s) / (float2(0.4, 0.15) * s))) * 4;
        i = min(int(x), 3);
        b = over(ink(o.accent, mix(faint[i], faint[i + 1], x - i)), b);
        // 边上一圈亮线
        float line[5] = { 0.75, 0.08, 0.4, 0.05, 0.75 };
        x = around(p, o.rim) * 4;
        i = min(int(x), 3);
        b = over(ink(float4(1), mix(line[i], line[i + 1], x - i) * edge(0.7 - abs(r - s / 2 + 0.7), o)), b);
        return over(b * inside, c);
    }
    """
}

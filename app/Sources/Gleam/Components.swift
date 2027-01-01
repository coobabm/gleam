import SwiftUI

/// 会“滚动”的字节数：数值变化时逐帧插值，而不是直接跳。
struct BytesText: View, Animatable {
    var bytes: Double
    var size: CGFloat = 48
    var unitScale: CGFloat = 0.42

    var animatableData: Double {
        get { bytes }
        set { bytes = newValue }
    }

    var body: some View {
        let parts = Bytes.split(bytes)
        HStack(alignment: .firstTextBaseline, spacing: size * 0.08) {
            Text(parts.number)
                .font(.rounded(size, .bold))
                .monospacedDigit()
            Text(parts.unit)
                .font(.rounded(size * unitScale, .semibold))
                .opacity(0.72)
        }
        .lineLimit(1)
        .fixedSize()
        // 旁白把数字和单位当成一段读。直接用上面拆好的两段：和看到的一致，滚动时也不用每帧再格式化一次
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(parts.number) \(parts.unit)")
        .accessibilityAddTraits(.isStaticText)
    }
}

extension View {
    /// 不是 Button 的点按区域（卡片、列表行）：鼠标点按、旁白的默认操作、键盘三样一起给。
    /// 系统打开“键盘导航”后可以用 Tab 选中它，按空格等于点一下；平时鼠标点它不会抢焦点，也不会出现焦点框。
    /// 关掉（enabled = false）时三样一起没有，旁白也不会把它念成一个按了没反应的按钮。
    func activatable(_ enabled: Bool = true, cornerRadius: CGFloat, action: @escaping () -> Void) -> some View {
        // 两边类型一样，所以开关切换时视图身份不变，正在飞的卡片不会被重建
        let spoken = enabled ? accessibilityAction { action() } : accessibilityRespondsToUserInteraction(false)
        return spoken
            .gesture(TapGesture().onEnded { action() }, including: enabled ? .all : .subviews)
            .modifier(SpaceToActivate(enabled: enabled, cornerRadius: cornerRadius, action: action))
    }

    /// 和 `focused(_:equals:)` 一样，但没打开“键盘导航”时什么也不挂。
    @ViewBuilder
    func keyboardFocus<ID: Hashable>(_ focus: FocusState<ID?>.Binding, equals id: ID) -> some View {
        if KeyboardNavigation.isOn { focused(focus, equals: id) } else { self }
    }

    /// 让逐帧变化的文字（数字滚动、numericText 过渡、字重渐变）交给 Metal 画。
    ///
    /// macOS 上 SwiftUI 的每段文字默认是一个 CPU 位图图层：动画期间每一帧都要在主线程重新栅格化，
    /// 还得先等渲染服务器交还上一帧还在用的缓冲区。明细页勾选时“清理全部已选”的数字一滚，
    /// 主线程一半时间耗在这里，帧率掉到 70 左右；放进 drawingGroup 后同样的动画只要 GPU 逐帧画，帧率回到 100 以上。
    /// 四周多留一点边：数字滚动时字形会滑出文字本身的范围，不留边会被裁掉。
    func gpuText(margin: CGFloat = 6) -> some View {
        padding(margin).drawingGroup().padding(-margin)
    }
}

/// 轮到了才放进来的内容，轮到之前只占着位置（外面要给定大小，或者用 height 说明轮到之前占多高）。
///
/// 一排东西依次出场时用：每一个在自己该动的那一刻才建出来，而不是切换那一帧全部建好、再各自等延迟。
/// 后一种做法会让那一帧特别长：量过，明细页一屏十三行，光排版就要十几毫秒。
///
/// 里面的闭包要等轮到了才执行，不要在里面读外面视图的 @State、@FocusState：拿到的是之前的旧值，以后变了也不会更新。
/// 先在外面读成一个常量再用（LookTests 会查）。
struct Staged<Content: View>: View {
    /// 多久之后轮到它；nil 表示不用出场，直接就在。
    var delay: Double?
    /// 轮到之前占多高；放进来以后按内容自己的高度。
    var height: CGFloat?
    @ViewBuilder var content: () -> Content
    @State private var mounted: Bool

    init(delay: Double?, height: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.delay = delay
        self.height = height
        self.content = content
        // 只看第一次：之后重算时 delay 变了也不会打断出场
        _mounted = State(initialValue: (delay ?? 0) <= 0)
    }

    var body: some View {
        ZStack {
            Color.clear
            if mounted { content() }
        }
        .frame(minHeight: mounted ? nil : height)
        .task {
            guard !mounted, let delay else { return }
            try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(1))
            mounted = true
        }
    }
}

/// 列表刚出来的那一小会儿。第一屏的行这时依次进场；之后滚回来才重建的行直接就在，不再演一遍。
/// 放在引用类型里：时间到了不用改状态，不会让整个列表跟着重算。
final class Entrance {
    private let end: Double
    init(lasts seconds: Double = 1) { end = CACurrentMediaTime() + seconds }

    /// 第 order 行等多久进场；nil 是不用进场。
    func delay(_ order: Int, limit: Int, step: Double) -> Double? {
        order < limit && CACurrentMediaTime() < end ? 0.02 + Double(order) * step : nil
    }
}

/// 晚一帧再建的内容。一个页面、一份结果出来时，上面的标题、按钮和下面的列表挤在同一帧里要四五十毫秒，换页会顿一下；
/// 分在相邻的两帧里各做一半。外面正从全透明开始淡入，看不出先后。
struct NextFrame<Content: View>: View {
    private let content: Content
    /// 内容的值现在就算好（只是一个结构，不花时间），晚一帧的是把它建出来、排好版。
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View { Staged(delay: 0.004) { content } }
}

/// 从列表第一次出现时开始计时。
struct WithEntrance<Content: View>: View {
    @ViewBuilder var content: (Entrance) -> Content
    @State private var entrance = Entrance()

    var body: some View { content(entrance) }
}

/// 过一小会儿还在才显示。数据多半几十毫秒就到：进度先不露面，不然刚建好就要拆，还会闪一下。
struct Late<Content: View>: View {
    var after = 0.25
    @ViewBuilder var content: () -> Content
    @State private var show = false

    var body: some View {
        ZStack {
            Color.clear
            if show { content().transition(.opacity) }
        }
        .task {
            try? await Task.sleep(for: .seconds(after))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.15)) { show = true } }
        }
    }
}

/// 出现时从侧面滑进来，第一帧最快。animated 为 false 时直接就在。
struct SlideIn: ViewModifier {
    var animated: Bool
    /// 从左右偏多少的地方滑过来。
    var from: CGFloat
    @State private var entered: Bool
    @Environment(\.reduceMotion) private var reduceMotion

    init(animated: Bool, from: CGFloat = 18) {
        self.animated = animated
        self.from = from
        _entered = State(initialValue: !animated)
    }

    func body(content: Content) -> some View {
        content
            // 位置只算到这一层：不加的话，滑动的每一帧都要把里面每个文字、图标的位置重算一遍
            .geometryGroup()
            // 先把内容合成一层再淡入：不合成的话透明度会落到里面每段文字上，
            // 淡入的每一帧都要把它们逐个在主线程重画一遍（长列表打开时帧率从 110 掉到 70）
            .compositingGroup()
            .opacity(entered ? 1 : 0)
            // “减少动态效果”时只淡入，不从侧面滑进来
            .offset(x: entered || reduceMotion ? 0 : from)
            .onAppear {
                guard !entered else { return }
                withAnimation(.hit) { entered = true }
            }
    }
}

/// 图标弹一下，和系统的 .symbolEffect(.bounce) 同样的幅度和节奏（逐帧量出来的：0.26 秒时最大，0.5 秒时略小于原样）。
///
/// 不用系统的那个：它把图标交给 RenderBox 逐帧重画，每一帧都要停下来等屏幕交还上一帧用过的图面，
/// 换页后的整整一秒里，光为侧栏那个 16 pt 的图标，主线程就要空等六十到三百毫秒。这里只缩放已经画好的图层。
struct Bounce<T: Equatable>: ViewModifier {
    var trigger: T
    @Environment(\.reduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: 1.0, trigger: trigger) { [reduceMotion] view, s in
            view.scaleEffect(reduceMotion ? 1 : s)
        } keyframes: { _ in
            CubicKeyframe(1.22, duration: 0.26)
            CubicKeyframe(0.95, duration: 0.24)
            CubicKeyframe(1.0, duration: 0.15)
        }
    }
}

/// 出现时从小变大、从下面浮上来，第一帧最快：结果页的卡片用。
struct PopIn: ViewModifier {
    @State private var entered: Bool
    @Environment(\.reduceMotion) private var reduceMotion

    init(animated: Bool) { _entered = State(initialValue: !animated) }

    func body(content: Content) -> some View {
        content
            .geometryGroup()
            .opacity(entered ? 1 : 0)
            // “减少动态效果”时只淡入
            .scaleEffect(entered || reduceMotion ? 1 : 0.82)
            .offset(y: entered || reduceMotion ? 0 : 24)
            .onAppear {
                guard !entered else { return }
                withAnimation(.hit) { entered = true }
            }
    }
}

/// 有颜色的按钮，底色和字怎么配才看得清：全应用只在这里算。
///
/// 亮的颜色（青、紫、粉、橙、琥珀、草绿……）保留原色，字用同一个色相的近黑；本来就深的颜色（玫红、品红）
/// 底色压暗一点，字用白。渐变的两头都保证和字差 4.5:1 以上，打开“增强对比度”后 7:1 以上。
/// 光晕和描边始终用原来的颜色，所以按钮看上去还是那么亮。
struct TintInk: Equatable {
    var top: LinearRGB
    var bottom: LinearRGB
    var text: LinearRGB
    /// 亮底配深字。
    var darkText: Bool

    /// 目标比标准（4.5 和 7）高一点：悬停提亮、字的边缘抗锯齿都会吃掉一些。
    static func of(_ tint: Color, high: Bool = false) -> TintInk {
        let c = LinearRGB(tint)
        let ratio = high ? 7.5 : 5
        if c.luminance >= 0.22 {
            let ink = c.scaled(to: high ? 0.003 : 0.007)
            let floor = ratio * (ink.luminance + 0.05) - 0.05
            let bottom = c.scaled(to: c.luminance * 0.8).lightened(to: floor)
            return TintInk(top: c.lightened(to: max(floor, min(0.9, c.luminance * 1.18))), bottom: bottom, text: ink, darkText: true)
        }
        let ceiling = 1.05 / ratio - 0.05
        return TintInk(top: c.scaled(to: min(ceiling, c.luminance)), bottom: c.scaled(to: min(ceiling, c.luminance) * 0.66),
                       text: LinearRGB(r: 1, g: 1, b: 1), darkText: false)
    }

    var fill: LinearGradient { LinearGradient(colors: [top.color, bottom.color], startPoint: .top, endPoint: .bottom) }
}

/// 线性光的颜色：亮度和对比度按 WCAG 的公式算。
struct LinearRGB: Equatable {
    var r, g, b: Double

    init(r: Double, g: Double, b: Double) { (self.r, self.g, self.b) = (r, g, b) }

    init(_ c: Color) {
        let v = c.resolve(in: EnvironmentValues())
        self.init(r: Double(v.linearRed), g: Double(v.linearGreen), b: Double(v.linearBlue))
    }

    var color: Color { Color(.sRGBLinear, red: r, green: g, blue: b) }
    var luminance: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    /// 色相和饱和度不变，亮度换成这么多。
    func scaled(to l: Double) -> LinearRGB {
        let k = l / max(luminance, 1e-6)
        return LinearRGB(r: min(1, r * k), g: min(1, g * k), b: min(1, b * k))
    }

    /// 不够亮时掺白，直到亮度有这么多。
    func lightened(to l: Double) -> LinearRGB {
        guard luminance < l else { return self }
        let k = (l - luminance) / (1 - luminance)
        return LinearRGB(r: r + (1 - r) * k, g: g + (1 - g) * k, b: b + (1 - b) * k)
    }

    func contrast(_ o: LinearRGB) -> Double {
        let (x, y) = (luminance + 0.05, o.luminance + 0.05)
        return max(x, y) / min(x, y)
    }
}

extension Color {
    /// 移到废纸篓、清理这类动手的按钮。
    static let destructive = Color(hex: 0xE11D48)
}

/// 主按钮：渐变胶囊，悬停发亮，每隔几秒有一道光扫过。字和底色的搭配见 TintInk。
struct GlowButtonStyle: ButtonStyle {
    var tint: Color
    var large = true
    /// 确认表单里的按钮不扫光：那里要的是看清楚再按。
    var shine = true

    func makeBody(configuration: Configuration) -> some View {
        GlowButtonBody(configuration: configuration, tint: tint, large: large, shine: shine)
    }

    private struct GlowButtonBody: View {
        let configuration: Configuration
        let tint: Color
        let large: Bool
        let shine: Bool
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.highContrast) private var highContrast

        var body: some View {
            let ink = TintInk.of(tint, high: highContrast)
            configuration.label
                .font(.rounded(large ? 17 : 14, .semibold))
                // 不能按的时候：底色淡下去，字换成半透明的白。深色的字跟着一起变淡就只剩一团了
                .foregroundStyle(enabled ? ink.text.color : .white.opacity(0.6))
                // 不管多窄都写在一行里，写不下就由外面换排法，不把字折成两行
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, large ? 34 : 20)
                .padding(.vertical, large ? 14 : 9)
                .background {
                    // 光从字的后面扫过去：压在字上面的话，扫过的那一下字就看不清了。白字的底色不能提亮太多
                    if shine, enabled {
                        ShineSweep(strength: ink.darkText ? 0.5 : highContrast ? 0 : 0.16)
                            .clipShape(Capsule()).allowsHitTesting(false)
                    }
                }
                .background {
                    // 阴影只挂在静态的底色上；扫光在上层逐帧变化，不会连带重算阴影。
                    Capsule().fill(ink.fill).opacity(enabled ? 1 : 0.28)
                        .shadow(color: tint.opacity(enabled ? (hover ? 0.75 : 0.45) : 0), radius: hover ? 26 : 14, y: 6)
                }
                .overlay {
                    Capsule().strokeBorder(LinearGradient(colors: [.white.opacity(0.62), tint.opacity(0.9)], startPoint: .top, endPoint: .bottom),
                                           lineWidth: 1)
                        .opacity(enabled ? 1 : 0.4)
                }
                // 旁白的光标框和键盘焦点框照着胶囊画：扫光平时停在按钮外面，不指定的话框会比按钮宽一大截
                .contentShape([.accessibility, .focusEffect], Capsule())
                .scaleEffect(configuration.isPressed ? 0.94 : (hover ? 1.04 : 1))
                .brightness(hover && ink.darkText ? 0.06 : 0)
                .animation(.snappySpring, value: configuration.isPressed)
                .animation(.snappySpring, value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// 一道斜着扫过去的高光：每 3.4 秒扫一次，每次 0.8 秒，起步最快、随后刹住。
/// 窗口看不见、不在前台、打开了“减少动态效果”或低电量模式时不扫。
struct ShineSweep: View {
    /// 光带最亮的地方有多白。
    var strength = 0.42
    @Environment(MotionClock.self) private var clock
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.reduceMotion) private var reduceMotion
    /// 按钮出现、页面稳定下来以后才放光带，不占换页那一帧。
    @State private var ready = false

    var body: some View {
        // GLEAM_FREEZE_T（调试截图）时也不扫，画面才完全不动
        let running = clock.visible && appearsActive && !reduceMotion && !clock.lowPower
            && MotionClock.frozenTime == nil && strength > 0
        ZStack {
            Color.clear
            if running, ready { ShineBand(strength: strength) }
        }
        .task(id: running) {
            ready = false
            guard running, (try? await Task.sleep(for: .seconds(1.2))) != nil else { return }
            ready = true
        }
    }
}

/// 光带是一个渐变图层，扫的时候由渲染服务器自己插值：按钮停在那里等人按的时候，主线程什么也不用做。
private struct ShineBand: NSViewRepresentable {
    var strength: Double

    func makeNSView(context: Context) -> ShineView { ShineView() }
    func updateNSView(_ v: ShineView, context: Context) { v.strength = strength }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShineView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

private final class ShineView: NSView {
    private let band = CAGradientLayer()
    private var sweeping: Task<Void, Never>?

    var strength = 0.0 {
        didSet {
            guard strength != oldValue else { return }
            band.colors = [0, strength, 0].map { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: $0) }
        }
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        (band.startPoint, band.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        band.opacity = 0
        band.actions = ["opacity": NSNull(), "bounds": NSNull(), "position": NSNull(), "transform": NSNull(), "colors": NSNull()]
        layer?.addSublayer(band)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        sweeping?.cancel()
        sweeping = window == nil ? nil : Task { [weak self] in
            var wait = 0.05 // 等它排好版，知道自己多宽
            while (try? await Task.sleep(for: .seconds(wait))) != nil {
                self?.sweep()
                wait = 3.4
            }
        }
    }

    override func layout() {
        super.layout()
        band.setAffineTransform(.identity)
        band.frame = CGRect(x: 0, y: 0, width: bounds.width * 0.35, height: bounds.height)
        band.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 10))
    }

    private func sweep() {
        FrameMonitor.count(.shine)
        let w = bounds.width
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = w * (-0.5 + 0.175)
        move.toValue = w * (1.1 + 0.175)
        // 控制点 (1/3, 1)、(2/3, 1) 的贝塞尔正好是三次缓出 1 - (1 - s)³
        move.timingFunction = CAMediaTimingFunction(controlPoints: 1 / 3, 1, 2 / 3, 1)
        let lit = CABasicAnimation(keyPath: "opacity")
        (lit.fromValue, lit.toValue) = (1, 1)
        let both = CAAnimationGroup()
        both.animations = [move, lit]
        both.duration = 0.8
        band.add(both, forKey: "sweep")
    }
}

/// 次要按钮：半透明胶囊。
struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        GhostBody(configuration: configuration)
    }

    private struct GhostBody: View {
        let configuration: Configuration
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.highContrast) private var highContrast
        var body: some View {
            configuration.label
                .font(.rounded(14, .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Capsule().fill(.white.opacity(hover ? 0.16 : 0.09)))
                .overlay(Capsule().strokeBorder(.white.opacity(highContrast ? 0.7 : 0.18), lineWidth: 1))
                .contentShape(.focusEffect, Capsule())
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                // 自定义样式禁用时不会自己变暗（按了停止、正在等引擎停下来时）
                .opacity(enabled ? 1 : 0.45)
                .animation(.snappySpring, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// 勾选圆点：打勾时“啪”一下弹出来。
struct CheckCircle: View {
    var state: CategoryState.Check
    var tint: Color
    var size: CGFloat = 20
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        ZStack {
            Circle()
                .fill(state == .off ? Color.clear : tint)
                .overlay(Circle().strokeBorder(.white.opacity(state == .off ? (highContrast ? 0.92 : 0.38) : 0.0), lineWidth: 1.5))
            Image(systemName: state == .mixed ? "minus" : "checkmark")
                .font(.system(size: size * 0.5, weight: .heavy))
                .foregroundStyle(TintInk.of(tint, high: highContrast).text.color)
                .scaleEffect(state == .off ? 0.2 : 1)
                .opacity(state == .off ? 0 : 1)
        }
        .frame(width: size, height: size)
        .shadow(color: state == .off ? .clear : tint.opacity(0.6), radius: 6)
        .animation(.pop, value: state)
        // 勾没勾由外面的按钮、卡片、列表行来说；不藏的话对勾符号会让“全部不选”按钮念成“已选择”
        .accessibilityHidden(true)
    }
}

/// 彩色圆角方块里的 SF Symbol。
struct IconBadge: View {
    var symbol: String
    var tint: Color
    var size: CGFloat = 38

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: [tint, tint.opacity(0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .strokeBorder(.white.opacity(0.3), lineWidth: 1)
            )
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            )
            .frame(width: size, height: size)
            .shadow(color: tint.opacity(0.45), radius: size * 0.25, y: size * 0.08)
            // 纯装饰，旁边就是名字。不藏起来的话，旁白会念出“Hdr”“删除”这类符号自带的名字
            .accessibilityHidden(true)
    }
}

/// 系统设置里的“键盘 › 键盘导航”（默认关闭）。
enum KeyboardNavigation {
    @MainActor static var isOn: Bool {
        NSApp.isFullKeyboardAccessEnabled || UserDefaults.standard.integer(forKey: "AppleKeyboardUIMode") & 2 != 0
    }
}

/// 可以用 Tab 选中，按空格触发。只在打开了“键盘导航”时才挂上：没打开时这些修饰本来就不起作用，
/// 但每行都挂的话，开一次明细页要多花十几毫秒。应用开着时才去打开这个设置，换一页就会生效。
private struct SpaceToActivate: ViewModifier {
    var enabled: Bool
    var cornerRadius: CGFloat
    var action: () -> Void

    func body(content: Content) -> some View {
        if KeyboardNavigation.isOn {
            content
                .contentShape(.focusEffect, RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .focusable(enabled, interactions: .activate)
                .onKeyOnce(.space) {
                    action()
                    return .handled
                }
        } else {
            content
        }
    }
}

/// 半透明的玻璃面板。打开“增强对比度”或“降低透明度”时底色加深、描边加亮（都是静态填充，不费性能）。
struct GlassPanel: ViewModifier {
    var cornerRadius: CGFloat = 18
    var highlight: Color? = nil
    @Environment(\.solidSurfaces) private var solid

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        // 不用系统材质：背景一直在流动，材质每帧都要重新模糊，代价很大。
        content
            .background(shape.fill(LinearGradient(colors: [.white.opacity(0.1), .white.opacity(0.05)],
                                                  startPoint: .top, endPoint: .bottom)))
            .background(shape.fill(.black.opacity(solid ? 0.5 : 0.18)))
            .overlay(shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(solid ? 0.45 : 0.28), .white.opacity(solid ? 0.45 : 0.06)],
                               startPoint: .top, endPoint: .bottom), lineWidth: 1))
            .overlay(shape.strokeBorder((highlight ?? .clear).opacity(0.7), lineWidth: 1.5))
            .clipShape(shape)
    }
}

extension View {
    func glassPanel(cornerRadius: CGFloat = 18, highlight: Color? = nil) -> some View {
        modifier(GlassPanel(cornerRadius: cornerRadius, highlight: highlight))
    }
}

/// 磁盘占用条。
struct DiskBar: View {
    var disk: DiskInfo
    var tint: Color
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            HStack {
                Text(compact ? (disk.name.isEmpty ? "磁盘" : disk.name) : "磁盘空间")
                    .font(.rounded(compact ? 11 : 13, .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Text("可用 \(Bytes.format(disk.available))")
                    .font(.rounded(compact ? 11 : 13, .medium))
                    .foregroundStyle(.onPanel)
                    .contentTransition(.numericText())
                    // 扫完、清理完换数字时正赶上换页动画：数字滚动交给 GPU（见 gpuText）
                    .gpuText(margin: 4)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.1))
                    Capsule()
                        .fill(LinearGradient(colors: [tint.opacity(0.7), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, geo.size.width * disk.usedFraction))
                        .shadow(color: tint.opacity(0.6), radius: 6)
                }
            }
            .frame(height: compact ? 5 : 7)
            if !compact {
                Text("已用 \(Bytes.format(disk.total - disk.available)) / 共 \(Bytes.format(disk.total))")
                    .font(.rounded(11))
                    .foregroundStyle(.onPanel)
                    .gpuText(margin: 4)
            }
        }
        .animation(.hit, value: disk)
        .accessibilityElement(children: .combine)
    }
}

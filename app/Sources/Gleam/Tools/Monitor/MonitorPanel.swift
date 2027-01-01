import AppKit
import SwiftUI

// 点开菜单栏光球看到的面板：一颗小光球、四个弧形仪表（各带一分钟的曲线）、
// 网速、最占 CPU 的三个应用、三个按钮。只显示，不提供「加速」「释放内存」。
//
// 面板里没有任何持续动画：每来一份读数（每秒一次），仪表和曲线用 .hitShort 的曲线动 0.32 秒就停；面板关上后什么都不动。
// 会动的部分都是 Core Animation 图层，见 MonitorLayers.swift。
// 没有音效，只有按钮响 click。

struct MonitorPanel: View {
    static let width: CGFloat = 336
    let monitor: MonitorModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 10) {
            MonitorHeader(monitor: monitor)
            if monitor.hasBattery {
                HStack(spacing: 10) { CPUCard(monitor: monitor); MemoryCard(monitor: monitor) }
                HStack(spacing: 10) { DiskCard(monitor: monitor); BatteryCard(monitor: monitor) }
            } else {
                // 没有电池的 Mac：磁盘那张占满一行
                HStack(spacing: 10) { CPUCard(monitor: monitor); MemoryCard(monitor: monitor) }
                DiskCard(monitor: monitor)
            }
            NetCard(monitor: monitor)
            TopCard(monitor: monitor)
            HStack(spacing: 8) {
                Button { monitor.openGleam(nil, openWindow); dismiss() } label: { Label("打开 Gleam", systemImage: "sparkles") }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(MonitorButtonStyle(prominent: true))
                Button { monitor.openGleam(.atlas, openWindow); dismiss() } label: { Label("空间星图", systemImage: ToolPage.atlas.symbol) }
                    .keyboardShortcut(ToolPage.atlas.shortcut)
                Button { monitor.openActivityMonitor(); dismiss() } label: { Label("活动监视器", systemImage: "waveform.path.ecg") }
            }
            .buttonStyle(MonitorButtonStyle())
        }
        .padding(14)
        .frame(width: Self.width)
        .background { MonitorBackdrop(monitor: monitor) }
        .background(MonitorWindowProbe(monitor: monitor))
        // Esc 关掉面板。不用 onExitCommand：它要求焦点在面板里的某个控件上，刚打开时没有焦点
        .background {
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .modifier(MonitorLegibility())
        .modifier(ReduceMotionPolicy())
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - 颜色

enum MonitorTint {
    static let cpu = Color(hex: 0x22D3EE)
    static let memory = Color(hex: 0xA78BFA)
    static let disk = Color(hex: 0x7DD3FC)
    static let battery = Color(hex: 0x34D399)
    static let down = Color(hex: 0x60A5FA)
    static let up = Color(hex: 0xF0ABFC)
    static let amber = Color(hex: 0xFBBF24)
    static let rose = Color(hex: 0xFB7185)

    /// 平时用自己的颜色，偏高变琥珀，告急变玫红。
    static func tone(_ t: MonitorTone, _ calm: Color) -> Color {
        t == .critical ? rose : t == .warning ? amber : calm
    }

    static func color(_ m: MonitorMetric) -> Color {
        switch m {
        case .cpu: return cpu
        case .memory: return memory
        case .disk: return disk
        case .battery: return battery
        case .down: return down
        case .up: return up
        }
    }

    /// 给图层用的颜色：换成 sRGB，混色才不会出错。
    static func layerColor(_ m: MonitorMetric, _ t: MonitorTone) -> NSColor {
        let c = NSColor(tone(t, color(m)))
        return c.usingColorSpace(.sRGB) ?? c
    }

    static func palette(_ t: MonitorTone) -> Palette {
        switch t {
        case .normal: return .idle
        case .warning: return Palette(deep: Color(hex: 0x120C14), mid: Color(hex: 0x5A2D12), side: Color(hex: 0x2A1746),
                                      glow: amber, accent: Color(hex: 0xFDE68A))
        case .critical: return Palette(deep: Color(hex: 0x16080F), mid: Color(hex: 0x6B1530), side: Color(hex: 0x2A1040),
                                       glow: rose, accent: Color(hex: 0xFECDD3))
        }
    }
}

// MARK: - 可读性

private struct MonitorContrastKey: EnvironmentKey {
    static let defaultValue = false
}

private struct MonitorSolidKey: EnvironmentKey {
    static let defaultValue = false
}

// 面板是单独的窗口，主窗口根视图上的 LegibilityPolicy 管不到这里，自己读系统设置。规则和主窗口一样：
// 「增强对比度」把次要文字和描边都加亮；「降低透明度」只把面板底色加深、描边略亮，不动文字。
private extension EnvironmentValues {
    var monitorContrast: Bool {
        get { self[MonitorContrastKey.self] }
        set { self[MonitorContrastKey.self] = newValue }
    }

    var monitorSolid: Bool {
        get { self[MonitorSolidKey.self] }
        set { self[MonitorSolidKey.self] = newValue }
    }
}

private struct MonitorLegibility: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// 调试变量，和主窗口用的是同一组：GLEAM_INCREASE_CONTRAST、GLEAM_REDUCE_TRANSPARENCY（1 / 0）。
    private static func forced(_ name: String) -> Bool? { ProcessInfo.processInfo.environment[name].map { $0 != "0" } }
    private static let forcedContrast = forced("GLEAM_INCREASE_CONTRAST")
    private static let forcedSolid = forced("GLEAM_REDUCE_TRANSPARENCY")

    func body(content: Content) -> some View {
        let high = Self.forcedContrast ?? (contrast == .increased)
        content
            .environment(\.monitorContrast, high)
            .environment(\.monitorSolid, high || (Self.forcedSolid ?? reduceTransparency))
    }
}

/// 次要文字：平时是给定的透明度，打开「增强对比度」后接近纯白。
private struct MonitorDim: ShapeStyle {
    var opacity: Double
    func resolve(in e: EnvironmentValues) -> Color { .white.opacity(e.monitorContrast ? max(opacity, 0.92) : opacity) }
}

private extension ShapeStyle where Self == MonitorDim {
    static var dim: MonitorDim { MonitorDim(opacity: 0.7) }
    static var faint: MonitorDim { MonitorDim(opacity: 0.55) }
}

// MARK: - 背景

/// 不流动的极光：状态变了才慢慢换一次颜色。画法见 BackdropView。
private struct MonitorBackdrop: View {
    let monitor: MonitorModel
    @Environment(\.monitorContrast) private var contrast

    var body: some View {
        BackdropView(palette: MonitorTint.palette(monitor.headline.tone), dim: contrast ? 0.45 : 0,
                     animated: monitor.settled)
            .accessibilityHidden(true)
    }
}

private struct MonitorCard: ViewModifier {
    @Environment(\.monitorSolid) private var solid
    @Environment(\.monitorContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background(shape.fill(LinearGradient(colors: [.white.opacity(0.085), .white.opacity(0.035)],
                                                  startPoint: .top, endPoint: .bottom)))
            .background(shape.fill(.black.opacity(solid ? 0.5 : 0.2)))
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(contrast ? 0.6 : solid ? 0.3 : 0.2),
                                                                .white.opacity(contrast ? 0.4 : solid ? 0.14 : 0.05)],
                                                       startPoint: .top, endPoint: .bottom), lineWidth: 1))
    }
}

private extension View {
    func monitorCard() -> some View { modifier(MonitorCard()) }
}

// MARK: - 标题

private struct MonitorHeader: View {
    let monitor: MonitorModel

    var body: some View {
        let h = monitor.headline
        HStack(spacing: 12) {
            MiniOrb(tone: h.tone, openTick: monitor.openTick, animated: monitor.settled)
            VStack(alignment: .leading, spacing: 2) {
                Text(h.title)
                    .font(.rounded(16, .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.opacity)
                Text(h.detail)
                    .font(.rounded(11.5))
                    .foregroundStyle(.dim)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
            // 只在换了一句话时淡入淡出。说明里的数字（还剩多少）每秒都在变，跟着做动画的话主线程要逐帧重画文字
            .animation(monitor.settled ? .easeOut(duration: 0.25) : nil, value: h.title)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            MonitorMenu(monitor: monitor)
        }
        .padding(.leading, 4)
        .frame(height: 50)
    }
}

private struct MonitorMenu: View {
    let monitor: MonitorModel
    @State private var hover = false

    var body: some View {
        Menu {
            Picker("菜单栏上显示", selection: Binding(get: { monitor.style }, set: { monitor.setStyle($0) })) {
                ForEach(MonitorLabelStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("从菜单栏移除") { monitor.setInserted(false) }
            Button("退出 Gleam") { monitor.quit() }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 26, height: 26)
                .background(Circle().fill(.white.opacity(hover ? 0.18 : 0.09)))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hover = $0 }
        .help("菜单栏显示什么、退出")
        .accessibilityLabel("仪表选项")
    }
}

/// 小光球：和首页那颗同一套画法，但不转、不呼吸。打开面板时弹一下，外面推开一圈光。
private struct MiniOrb: View {
    var tone: MonitorTone
    var openTick: Int
    /// 刚打开时直接是现在的颜色，不从上一次的颜色变过来。
    var animated: Bool
    var size: CGFloat = 44
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let p = MonitorTint.palette(tone), s = size
        ZStack {
            // 推开的光环：平时看不见
            Circle()
                .stroke(p.accent, lineWidth: 1.5)
                .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : openTick) { v, k in
                    v.scaleEffect(0.9 + 0.85 * k).opacity(0.8 * (1 - k))
                } keyframes: { _ in
                    MoveKeyframe(0)
                    LinearKeyframe(1, duration: 0.5, timingCurve: .hitStop)
                }
            ZStack {
                Circle()
                    .fill(RadialGradient(stops: [.init(color: p.accent, location: 0), .init(color: p.glow, location: 0.24),
                                                 .init(color: p.mid, location: 0.66), .init(color: p.deep, location: 1)],
                                         center: UnitPoint(x: 0.32, y: 0.26), startRadius: 0, endRadius: s * 0.82))
                Ellipse()
                    .fill(LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                    .frame(width: s * 0.6, height: s * 0.32)
                    .offset(y: -s * 0.27)
                Ellipse()
                    .fill(EllipticalGradient(colors: [p.accent.opacity(0.32), p.accent.opacity(0)], center: .center))
                    .frame(width: s * 0.8, height: s * 0.32)
                    .offset(y: s * 0.36)
                Circle()
                    .strokeBorder(AngularGradient(colors: [.white.opacity(0.75), .white.opacity(0.1), .white.opacity(0.42),
                                                           .white.opacity(0.06), .white.opacity(0.75)], center: .center),
                                  lineWidth: 1)
            }
            .clipShape(Circle())
            .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : openTick) { v, k in
                v.scaleEffect(k)
            } keyframes: { _ in
                MoveKeyframe(0.72)
                LinearKeyframe(1, duration: 0.32, timingCurve: .hitStop)
            }
        }
        .frame(width: s, height: s)
        // 光晕比球大一圈：垫在后面，不参与排版
        .background {
            Circle()
                .fill(RadialGradient(colors: [p.glow.opacity(0.45), p.glow.opacity(0.1), .clear],
                                     center: .center, startRadius: s * 0.3, endRadius: s * 0.92))
                .frame(width: s * 1.84, height: s * 1.84)
        }
        .animation(animated ? .easeInOut(duration: 0.6) : nil, value: tone)
        .accessibilityHidden(true)
    }
}

private extension UnitCurve {
    /// 和 Animation.hit、hitShort 同一条曲线：第一帧最快，随后刹住。
    static let hitStop = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.16, y: 1), endControlPoint: UnitPoint(x: 0.3, y: 1))
}

// MARK: - 仪表

private struct ArcGauge: View {
    let monitor: MonitorModel
    var metric: MonitorMetric
    /// nil 表示还没读到。
    var percent: Int?
    @Environment(\.monitorContrast) private var contrast

    var body: some View {
        ArcGaugeView(monitor: monitor, metric: metric, track: contrast ? 0.3 : 0.1)
            .overlay {
                HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                    Text(percent.map(String.init) ?? "–")
                        // 三位数（100%）收小一点，不碰到弧
                        .font(.rounded(percent == 100 ? 14 : 16, .bold))
                        .monospacedDigit()
                    if percent != nil { Text("%").font(.rounded(8.5, .semibold)).opacity(0.7) }
                }
                .foregroundStyle(.white)
            }
            .frame(width: 54, height: 54)
    }
}

/// 仪表卡片的骨架：左边弧，右边标题和说明，下面一分钟的曲线。大小写死：文字变了不用重新量整个面板。
private struct GaugeCard<Info: View>: View {
    let monitor: MonitorModel
    var metric: MonitorMetric
    var title: String
    var display: GaugeDisplay
    @ViewBuilder var info: () -> Info
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                ArcGauge(monitor: monitor, metric: metric, percent: display.percent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.rounded(11, .medium))
                        .foregroundStyle(.dim)
                    info()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            SparklineView(monitor: monitor, metric: metric, still: reduceMotion)
                .frame(height: 22)
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .frame(height: 98)
        .monitorCard()
        .help(display.help)
        .monitorElement(metric == .cpu ? "CPU 占用" : title, display.spoken)
    }
}

/// 说明的两行字。
private struct InfoLines: View {
    var display: GaugeDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(display.first)
                .font(.rounded(13, .semibold))
                .foregroundStyle(MonitorTint.tone(display.tone, .white))
            Text(display.second)
                .font(.rounded(10))
                .foregroundStyle(.faint)
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

private struct CPUCard: View {
    let monitor: MonitorModel

    var body: some View {
        GaugeCard(monitor: monitor, metric: .cpu, title: "CPU", display: monitor.cpuCard) {
            CoreBarsView(monitor: monitor).frame(height: 24)
        }
    }
}

private struct MemoryCard: View {
    let monitor: MonitorModel

    var body: some View {
        let d = monitor.memoryCard
        GaugeCard(monitor: monitor, metric: .memory, title: "内存", display: d) { InfoLines(display: d) }
    }
}

private struct DiskCard: View {
    let monitor: MonitorModel

    var body: some View {
        let d = monitor.diskCard
        GaugeCard(monitor: monitor, metric: .disk, title: "磁盘可用", display: d) { InfoLines(display: d) }
    }
}

private struct BatteryCard: View {
    let monitor: MonitorModel

    var body: some View {
        let d = monitor.batteryCard
        GaugeCard(monitor: monitor, metric: .battery, title: "电池", display: d) { InfoLines(display: d) }
    }
}

// MARK: - 网络

private struct NetCard: View {
    let monitor: MonitorModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let n = monitor.netCard
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                rate("arrow.down", n.down, n.downUnit, MonitorTint.down)
                rate("arrow.up", n.up, n.upUnit, MonitorTint.up)
            }
            .frame(width: 104, alignment: .leading)
            VStack(spacing: 0) {
                SparklineView(monitor: monitor, metric: .down, still: reduceMotion)
                SparklineView(monitor: monitor, metric: .up, still: reduceMotion)
            }
            .frame(height: 38)
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
        .monitorCard()
        .help("现在上网用的那张网卡的速度；走 VPN 时只算一次")
        .monitorElement("网络", n.downUnit.isEmpty ? "正在读取" : "下载 \(n.down) \(n.downUnit)，上传 \(n.up) \(n.upUnit)")
    }

    private func rate(_ symbol: String, _ number: String, _ unit: String, _ tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(tint)
                .frame(width: 10)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(number)
                    .font(.rounded(14, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text(unit)
                    .font(.rounded(10, .medium))
                    .foregroundStyle(.dim)
            }
        }
        .lineLimit(1)
    }
}

// MARK: - 进程

private struct TopCard: View {
    let monitor: MonitorModel

    var body: some View {
        let top = monitor.top
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text("最占 CPU 的应用")
                Image(systemName: "info.circle").font(.system(size: 9)).opacity(0.7)
            }
            .font(.rounded(11, .medium))
            .foregroundStyle(.dim)
            // 只挂在标题上：挂在整张卡片上的话，旁白念每一行都要把这段话重复一遍
            .help("同一个应用的进程合在一起；百分比按整台 Mac 算（活动监视器按单个核心算，会大很多）。只统计你自己的进程，只看不操作。")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("最占 CPU 的应用")
            .accessibilityAddTraits(.isHeader)
            ZStack(alignment: .topLeading) {
                if let top, !top.isEmpty {
                    VStack(spacing: 4) {
                        // 按名次排位，不按应用：名次变了直接换字，横条从旧长度滑到新长度。
                        // 用 SwiftUI 动画让整行换位的话，每换一次主线程要逐帧重排 0.32 秒，整个面板一半的开销都在这里
                        ForEach(top.indices, id: \.self) { i in
                            TopRow(process: top[i], scale: max(top[0].share, 0.02))
                        }
                    }
                } else {
                    Text(top == nil ? "正在看…" : "现在没有应用在忙")
                        .font(.rounded(12))
                        .foregroundStyle(.faint)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // 行数变化时面板高度不变，窗口不跟着跳
            .frame(height: 3 * 20 + 2 * 4, alignment: .topLeading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .monitorCard()
    }
}

private struct TopRow: View {
    var process: MonitorProcess
    var scale: Double

    var body: some View {
        HStack(spacing: 8) {
            if let path = process.iconPath {
                AppIconImage(path: path, side: 18)
            } else {
                Image(systemName: process.id.hasSuffix(".app") ? "app.fill" : "terminal.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(.white.opacity(0.12)))
            }
            Text(process.name)
                .font(.rounded(12.5))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            ShareBarView(fraction: process.share / scale, tint: MonitorTint.cpu.opacity(0.85))
                .frame(width: 64, height: 4)
            Text(process.shareText)
                .font(.rounded(12, .medium))
                .monospacedDigit()
                .foregroundStyle(.dim)
                .frame(width: 42, alignment: .trailing)
        }
        .frame(height: 20)
        .monitorElement(process.name, "占 CPU \(process.shareText)")
    }
}

// MARK: - 按钮

private struct MonitorButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, prominent: prominent)
    }

    private struct Face: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var hover = false
        @Environment(\.monitorContrast) private var contrast

        var body: some View {
            // 和主窗口的主按钮同一套颜色：亮底深字
            let ink = TintInk.of(Palette.idle.glow, high: contrast)
            configuration.label
                .labelStyle(CompactLabel())
                .font(.rounded(12, .semibold))
                .foregroundStyle(prominent ? ink.text.color : .white)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background {
                    Capsule().fill(prominent ? AnyShapeStyle(ink.fill) : AnyShapeStyle(.white.opacity(hover ? 0.18 : 0.09)))
                        .brightness(prominent && hover ? 0.06 : 0)
                }
                .overlay(Capsule().strokeBorder(.white.opacity(contrast ? 0.6 : prominent ? 0.34 : 0.16), lineWidth: 1))
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .animation(.snappySpring, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hover)
                .onHover { hover = $0 }
        }
    }

    private struct CompactLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 5) {
                configuration.icon.font(.system(size: 10.5, weight: .semibold)).opacity(0.9)
                configuration.title
            }
        }
    }
}

private extension View {
    /// 一张卡片对旁白来说是一句话：名字加当前的数字。当成文字而不是没有角色的元素，旁白才一定念得到。
    func monitorElement(_ label: String, _ value: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label + "，" + value)
            .accessibilityAddTraits([.isStaticText, .updatesFrequently])
    }
}

// MARK: - 面板开着没有

/// MenuBarExtra 没有公开的「面板打开了吗」。这里垫一个空 NSView，看它所在的窗口：出现、消失、被挡住都会来通知。
/// 万一哪个系统版本漏了通知，每来一份读数还会再核对一次，绝不会关着面板一直采样。
private struct MonitorWindowProbe: NSViewRepresentable {
    let monitor: MonitorModel

    func makeNSView(context: Context) -> ReaderView {
        let v = ReaderView()
        v.monitor = monitor
        monitor.addSink(v)
        return v
    }

    func updateNSView(_ v: ReaderView, context: Context) {}

    static func dismantleNSView(_ v: ReaderView, coordinator: ()) { v.gone() }

    final class ReaderView: NSView, MonitorTickSink {
        weak var monitor: MonitorModel?

        func monitorTick(_ m: MonitorModel) { check() }

        override func viewWillMove(toWindow w: NSWindow?) {
            super.viewWillMove(toWindow: w)
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return report(false) }
            TestMode.sendToBack(window)
            for n in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                      NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: n, object: window)
            }
            check()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func changed(_ n: Notification) {
            if n.name == NSWindow.willCloseNotification { return report(false) }
            check()
        }

        func check() {
            guard let window else { return report(false) }
            // 刚打开时遮挡状态可能还没更新，成为键盘焦点窗口也算；测试时窗口垫在最底下，本来就被挡着
            report(window.isVisible && (window.occlusionState.contains(.visible) || window.isKeyWindow || TestMode.on))
        }

        func gone() {
            NotificationCenter.default.removeObserver(self)
            report(false)
        }

        private func report(_ open: Bool) {
            // 不在视图更新的过程里改状态
            DispatchQueue.main.async { [weak monitor] in
                MainActor.assumeIsolated { monitor?.setPanelOpen(open) }
            }
        }
    }
}

import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// 每个阶段一套配色：背景的三块极光色、光晕色、强调色。
struct Palette: Hashable {
    let deep: Color
    let mid: Color
    let side: Color
    let glow: Color
    let accent: Color

    static let idle = Palette(deep: Color(hex: 0x06111C), mid: Color(hex: 0x0C3442), side: Color(hex: 0x14214A),
                              glow: Color(hex: 0x2DD4BF), accent: Color(hex: 0x5EEAD4))
    static let scanning = Palette(deep: Color(hex: 0x070A1E), mid: Color(hex: 0x172A78), side: Color(hex: 0x2C1A62),
                                  glow: Color(hex: 0x60A5FA), accent: Color(hex: 0x93C5FD))
    static let results = Palette(deep: Color(hex: 0x140A1A), mid: Color(hex: 0x7A3410), side: Color(hex: 0x3B1460),
                                 glow: Color(hex: 0xFBBF24), accent: Color(hex: 0xFDE68A))
    static let cleaning = Palette(deep: Color(hex: 0x13091A), mid: Color(hex: 0x8A2A16), side: Color(hex: 0x4A1450),
                                  glow: Color(hex: 0xFB923C), accent: Color(hex: 0xFED7AA))
    static let done = Palette(deep: Color(hex: 0x03130F), mid: Color(hex: 0x075544), side: Color(hex: 0x0B3446),
                              glow: Color(hex: 0x34D399), accent: Color(hex: 0x6EE7B7))

    static func `for`(_ phase: Phase) -> Palette {
        switch phase {
        case .idle: return .idle
        case .scanning: return .scanning
        case .results: return .results
        case .cleaning: return .cleaning
        case .done: return .done
        }
    }
}

extension Animation {
    /// 起步最快、随后刹住：配合音效的打点帧用。
    static let hit = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.55)
    static let hitShort = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.32)
    /// 和 hitShort 一样第一帧最快，但会冲过头约一成再收回来：勾选圆点“啪”地弹出来用。
    /// 不用弹簧：弹簧从静止起步，五十多毫秒后才最快，那时“嗒”的一声已经没了。
    static let pop = Animation.timingCurve(0.16, 1.6, 0.4, 1, duration: 0.32)
    /// 反过来，一路加速，撞上去那一帧最快：卡片飞进光球用。落点就是“噗”的那一下。
    static let plunge = Animation.timingCurve(0.7, 0, 0.84, 0, duration: Beat.flight)
    /// 按下、悬停的手感。它们不跟音效对点。
    static let snappySpring = Animation.spring(response: 0.32, dampingFraction: 0.72)
}

/// 声音和动画对点用的时间表（秒）。两边都从同一个时刻、同一个时钟（CACurrentMediaTime）算起，不各自计时。
/// 带“第几毫秒”的数字是从 WAV 里量出来的，换音效文件时要重新量。
enum Beat {
    /// 改了状态到第一帧动静真的上屏平均要多久（120 Hz 时逐帧量过，约两帧）。声音要对准的是看到的那一刻。
    static let display = 0.018
    /// 提前这么久把声音交给引擎，就能分毫不差地排在指定时刻（引擎自己要约 26 毫秒，见 Sound）。
    static let cue = 0.03

    /// 卡片飞进光球用的时间。
    static let flight = 0.2
    /// fly.wav 的“嗖”在第 42 毫秒最响、80 毫秒就没了。提前这么多开始放，让它一路涌到撞击前，正好接上“噗”。
    static let whoosh = 0.05
    /// 两张卡片起飞至少隔多久。
    static let cardGap = 0.38

    /// clean_start.wav 的气流在第 789 毫秒最响。光球跟着它鼓起来，用同样长的时间：
    /// 换阶段那一帧比平时重，光球开始动和听到气流都在按下之后约 30 毫秒，正好一起开始、一起到顶。
    static let gust = 0.789
    /// 第一张卡片赶不上那一下时，至少等光球收回来这么久再撞：同时吞一口的话，一缩一鼓会互相抵消。
    static let settle = 0.2

    /// 听到开场的“呼”声之后多久亮出第一个分类：等呼声和光球弹开都过去。
    static let firstReveal = 0.45
    /// 两个分类至少隔多久。
    static let revealGap = 0.34
}

enum Bytes {
    /// 所有地方（光球、卡片、标题、按钮、侧栏、磁盘条、确认框）共用 split 的取整规则：
    /// 以前这里用 ByteCountFormatter，同一屏上光球写 19.6 GB、按钮写 19.62 GB。
    static func format(_ bytes: Int64) -> String {
        let p = split(Double(max(bytes, 0)))
        return "\(p.number) \(p.unit)"
    }

    /// 把数字和单位拆开，方便大字号排版。按 1000 进位（和访达一致）：不到 100 留一位小数，100 以上取整。
    static func split(_ bytes: Double) -> (number: String, unit: String) {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = max(bytes, 0)
        var i = 0
        // 按取整以后的数选单位和小数：999.5 MB 写 1.0 GB，不写 1000 MB；99.96 写 100，不写 100.0
        while v >= (i == 0 ? 1000 : 999.5), i < units.count - 1 { v /= 1000; i += 1 }
        let number: String
        if i == 0 { number = String(Int(v)) }
        else if v >= 99.95 { number = String(format: "%.0f", v) }
        else { number = String(format: "%.1f", v) }
        return (number, units[i])
    }
}

private struct HighContrastKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SolidSurfacesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 系统打开了“增强对比度”：次要文字接近纯白，勾选圈等描边加亮，背景整体压暗。由根视图上的 LegibilityPolicy 决定。
    var highContrast: Bool {
        get { self[HighContrastKey.self] }
        set { self[HighContrastKey.self] = newValue }
    }

    /// 系统打开了“增强对比度”或“降低透明度”：面板底色加深、描边加亮，后面流动的颜色不再明显透上来。
    var solidSurfaces: Bool {
        get { self[SolidSurfacesKey.self] }
        set { self[SolidSurfacesKey.self] = newValue }
    }
}

/// 读系统“辅助功能 › 显示”里的“增强对比度”和“降低透明度”，变成上面两个开关。
/// 面板和背景都是自己画的（不是系统材质），系统不会替我们改，只能自己跟着变。
/// 调试变量 GLEAM_INCREASE_CONTRAST、GLEAM_REDUCE_TRANSPARENCY（1 / 0）优先。
struct LegibilityPolicy: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static func forced(_ name: String) -> Bool? {
        ProcessInfo.processInfo.environment[name].map { $0 != "0" }
    }
    private static let forcedContrast = forced("GLEAM_INCREASE_CONTRAST")
    private static let forcedTransparency = forced("GLEAM_REDUCE_TRANSPARENCY")

    func body(content: Content) -> some View {
        let high = Self.forcedContrast ?? (contrast == .increased)
        let solid = Self.forcedTransparency ?? reduceTransparency
        content
            .environment(\.highContrast, high)
            .environment(\.solidSurfaces, high || solid)
    }
}

/// 次要文字的白色：平时是给定的透明度，打开“增强对比度”后至少 0.92。
/// 小字不要再直接写 `.white.opacity(0.4)`：结果页的橙色底很亮，实测 0.42 只有 2.3:1，看不清。
struct DimWhite: ShapeStyle {
    var opacity: Double

    func resolve(in environment: EnvironmentValues) -> Color {
        .white.opacity(environment.highContrast ? max(opacity, 0.92) : opacity)
    }
}

extension ShapeStyle where Self == DimWhite {
    /// 直接写在流动背景上的次要文字：五套配色里最亮的地方也有 3:1。
    static var onAurora: DimWhite { DimWhite(opacity: 0.72) }
    /// 写在玻璃面板里的次要文字（面板底色已经压暗了一层）。
    static var onPanel: DimWhite { DimWhite(opacity: 0.68) }
    static func dim(_ opacity: Double) -> DimWhite { DimWhite(opacity: opacity) }
}

extension Font {
    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

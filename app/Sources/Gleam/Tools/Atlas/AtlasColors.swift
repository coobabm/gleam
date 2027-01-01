import SwiftUI

// 空间星图的颜色。
//
// 每一段的颜色压成一个 16 位的键：色相格、第几圈、是不是文件、相邻的深浅交替、着色方式、特殊扇区。
// 键相同的扇区拼成一条路径一起填，几百个扇区只要几十次填充。颜色运算都用 SIMD，变形时每帧混色也很便宜。

/// 着色方式：位置（按第一圈祖先的方位取极光色轮）、类型、新旧。
enum AtlasColorMode: UInt8, CaseIterable, Sendable, Hashable {
    case place = 0, kind, age

    var title: String {
        switch self {
        case .place: return "位置"
        case .kind: return "类型"
        case .age: return "新旧"
        }
    }

    var help: String {
        switch self {
        case .place: return "同一个文件夹里的东西颜色相近"
        case .kind: return "按里面最多的那一类文件着色"
        case .age: return "越久没改动，颜色越暗越暖"
        }
    }
}

/// 不能进入、或画法不同的扇区。
enum AtlasSpecial: UInt16, Sendable {
    case none = 0
    /// 没有权限、需要授权
    case locked
    /// 云端占位
    case cloud
    /// 另一个磁盘的挂载点
    case mount
    /// 「N 个小文件」汇总
    case small
}

/// 位置着色里，每个文件夹是哪一格色相：第一次出现时定下来，之后就跟着这个文件夹。
/// 扫描中、扫完、移走了几样、再扫一次，同一个文件夹都是同一个颜色。跨线程用（布局在后台算）。
final class AtlasHues: @unchecked Sendable {
    static let shared = AtlasHues()
    private let lock = NSLock()
    /// 文件夹 → 里面的名字 → 色相。零散的小文件名字是空的。
    private var known: [String: [String: Int]] = [:]

    func hues(in folder: String) -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return known[folder] ?? [:]
    }

    func remember(in folder: String, _ hues: [String: Int]) {
        lock.lock()
        defer { lock.unlock() }
        if known.count > 2_000 { known = [:] }
        known[folder, default: [:]].merge(hues) { a, _ in a }
    }

    /// 有的已经定了、有的还没有：没有的在两边的邻居之间匀开，绕一圈看过去颜色还是顺着色轮走的。一个都没定时返回 nil。
    static func fill(_ hues: [Int?]) -> [Int]? {
        guard hues.contains(where: { $0 != nil }) else { return nil }
        var out = hues.map { $0 ?? 0 }
        var i = 0
        while i < hues.count {
            guard hues[i] == nil else { i += 1; continue }
            let end = hues[i...].firstIndex { $0 != nil } ?? hues.count
            let left = i > 0 ? out[i - 1] : 0
            let right = max(left, end < hues.count ? out[end] : AtlasColors.hueCount - 1)
            for k in i..<end { out[k] = left + (right - left) * (k - i + 1) / (end - i + 1) }
            i = end
        }
        return out
    }
}

/// 颜色键。低 4 位色相格，然后是圈（0–3）、文件、深浅、着色方式、特殊。
struct AtlasKey: Hashable, Sendable {
    var raw: UInt16

    init(raw: UInt16) { self.raw = raw }

    init(hue: Int, ring: Int, file: Bool = false, dim: Bool = false, mode: AtlasColorMode = .place, special: AtlasSpecial = .none) {
        raw = UInt16(hue & 15) | UInt16((ring - 1) & 3) << 4 | (file ? 1 << 6 : 0) | (dim ? 1 << 7 : 0)
            | UInt16(mode.rawValue) << 8 | special.rawValue << 10
    }

    var hue: Int { Int(raw & 15) }
    /// 第几圈，1–4。
    var ring: Int { Int((raw >> 4) & 3) + 1 }
    var isFile: Bool { raw & (1 << 6) != 0 }
    var isDim: Bool { raw & (1 << 7) != 0 }
    var mode: AtlasColorMode { AtlasColorMode(rawValue: UInt8((raw >> 8) & 3)) ?? .place }
    var special: AtlasSpecial { AtlasSpecial(rawValue: (raw >> 10) & 7) ?? .none }
}

/// 一段玻璃沿半径方向的四个颜色（内沿 → 外沿），RGBA，未预乘。
struct AtlasPaint: Sendable {
    var rim: SIMD4<Float>
    var face: SIMD4<Float>
    var body: SIMD4<Float>
    var edge: SIMD4<Float>

    func mixed(with o: AtlasPaint, _ t: Float) -> AtlasPaint {
        AtlasPaint(rim: rim + (o.rim - rim) * t, face: face + (o.face - face) * t,
                   body: body + (o.body - body) * t, edge: edge + (o.edge - edge) * t)
    }

    /// 提亮（悬停的分支）。
    func lifted(_ k: Float) -> AtlasPaint {
        func up(_ c: SIMD4<Float>) -> SIMD4<Float> {
            var r = c + (SIMD4<Float>(1, 1, 1, 1) - c) * k
            r.w = min(1, c.w + (1 - c.w) * 0.6)
            return r
        }
        return AtlasPaint(rim: up(rim), face: up(face), body: up(body), edge: up(edge))
    }

    /// 沿半径的渐变填充，圆心在原点。
    func shading(r0: CGFloat, r1: CGFloat, opacity: Float = 1) -> GraphicsContext.Shading {
        let g = Gradient(stops: [.init(color: AtlasColors.color(rim, opacity), location: 0),
                                 .init(color: AtlasColors.color(face, opacity), location: 0.13),
                                 .init(color: AtlasColors.color(body, opacity), location: 0.82),
                                 .init(color: AtlasColors.color(edge, opacity), location: 1)])
        return .radialGradient(g, center: .zero, startRadius: r0, endRadius: max(r1, r0 + 0.001))
    }
}

enum AtlasColors {
    static let hueCount = 16

    /// 极光色轮：按方位取色，首尾相接。
    private static let wheel: [SIMD3<Float>] = [0x2DD4BF, 0x38BDF8, 0x818CF8, 0xC084FC, 0xF472B6, 0xFB923C, 0xFACC15, 0x34D399].map(rgb)
    /// 类型着色，下标是 TypeClass 的 rawValue。
    private static let kinds: [SIMD3<Float>] = [0x56637A, 0xF472B6, 0xFACC15, 0xFB923C, 0x60A5FA, 0xA78BFA, 0x34D399, 0x2DD4BF, 0xCBB89D, 0xC084FC].map(rgb)
    /// 新旧着色：一周内 → 一个月 → 一年 → 更早。
    static let ages: [SIMD3<Float>] = [0xE0F2FE, 0x7DE3F7, 0x22D3EE, 0x3F9CF0, 0x6366F1, 0x6D4BC4, 0x8A3B6B, 0x7C2D12].map(rgb)
    private static let night = rgb(0x050A18)
    private static let white = SIMD3<Float>(1, 1, 1)
    private static let ringAlpha: [Float] = [0.95, 0.85, 0.75, 0.65]

    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255, Float(hex & 0xFF) / 255)
    }

    static func color(_ c: SIMD4<Float>, _ opacity: Float = 1) -> Color {
        Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: Double(c.w * opacity))
    }

    static func color(_ c: SIMD3<Float>, _ opacity: Double = 1) -> Color {
        Color(.sRGB, red: Double(c.x), green: Double(c.y), blue: Double(c.z), opacity: opacity)
    }

    /// 方位（弧度，12 点钟为 0，顺时针）落在哪一格色相。
    static func hue(at angle: Float) -> Int {
        let t = angle / (2 * .pi)
        return Int((t * Float(hueCount)).rounded(.down)) & 15
    }

    /// 最近改动的热度分级，0 最新、7 最旧。
    static func ageBucket(mtime: UInt32, now: UInt32) -> Int {
        guard mtime > 0 else { return 7 }
        let days = Double(now &- min(now, mtime)) / 86_400
        switch days {
        case ..<7: return 0
        case ..<30: return 1
        case ..<90: return 2
        case ..<180: return 3
        case ..<365: return 4
        case ..<730: return 5
        case ..<1095: return 6
        default: return 7
        }
    }

    /// 这个键的基色（不带圈的明暗）。清单行的图标和占比条也用它，和环上对得上。
    static func base(_ key: AtlasKey) -> SIMD3<Float> {
        switch key.mode {
        case .place:
            let p = Float(key.hue) / Float(hueCount) * Float(wheel.count)
            let i = Int(p)
            return wheel[i % wheel.count] + (wheel[(i + 1) % wheel.count] - wheel[i % wheel.count]) * (p - Float(i))
        case .kind:
            return kinds[min(key.hue, kinds.count - 1)]
        case .age:
            return ages[min(key.hue, ages.count - 1)]
        }
    }

    static func base(kind: TypeClass) -> SIMD3<Float> { kinds[min(Int(kind.rawValue), kinds.count - 1)] }

    static func swatch(_ key: AtlasKey) -> Color { color(base(key)) }

    static func paint(_ key: AtlasKey) -> AtlasPaint {
        if key.special == .locked || key.special == .mount {
            let a: Float = key.special == .locked ? 0.12 : 0.08
            let w = SIMD4<Float>(1, 1, 1, a)
            return AtlasPaint(rim: SIMD4(1, 1, 1, a * 1.8), face: w, body: w, edge: SIMD4(1, 1, 1, a * 0.7))
        }
        let ring = key.ring
        // 越往外越亮一点、越透一点；相邻两段深浅交替，窄扇区之间也分得开
        var c = base(key)
        c += (white - c) * 0.07 * Float(ring - 1)
        if key.isDim { c += (night - c) * 0.14 }
        var a = ringAlpha[ring - 1]
        if key.isFile { a *= 0.8 }
        if key.special == .small { a *= 0.62 }
        if key.special == .cloud { a *= 0.16 }
        func v(_ rgb: SIMD3<Float>, _ alpha: Float) -> SIMD4<Float> { SIMD4(rgb, alpha) }
        // 内沿迎光，往外渐暗，最外沿又透回一点光：像一条弯起来的玻璃
        return AtlasPaint(rim: v(c + (white - c) * 0.46, a),
                          face: v(c + (white - c) * 0.08, a),
                          body: v(c + (night - c) * 0.36, a * 0.97),
                          edge: v(c + (night - c) * 0.20, a * 0.95))
    }
}

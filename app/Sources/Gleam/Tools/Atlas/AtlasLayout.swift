import CoreGraphics
import Foundation
import SwiftUI

// 空间星图的几何：纯函数，在后台由切片算出，1500 段约 1 ms。
//
// 单位空间：圆心在原点，R = 1，角度从 12 点钟方向开始、顺时针（弧度，Float）。窗口改变大小只缩放，不重算。
// 段按切片的先序排：一段的全部后代紧跟在它后面（i + 1 ..< subEnd[i]），悬停提亮整条分支时直接取这一截。

enum AtlasGeo {
    static let core: Float = 0.30
    /// 每圈的内、外半径。下标 0 是核心。
    static let inner: [Float] = [0, 0.33, 0.492, 0.634, 0.756]
    static let outer: [Float] = [0.30, 0.48, 0.622, 0.744, 0.846]
    static let maxRing = 4
    /// 最外圈的外沿。
    static let rim: Float = 0.846
    /// 小于这个角宽就画不出来，并进星尘。
    static let minAngle: Float = 0.0035
    /// 兄弟之间的缝：单位空间里的半宽（R = 280 pt 时合 0.5 pt）。
    static let halfGap: Float = 0.5 / 280
    static let corner: Float = 3.2 / 280
    static let tau: Float = 2 * .pi

    /// 地图边长对应的 R：外圈之外留一点边，给悬停外抬用。
    static func radius(side: CGFloat) -> CGFloat { side / 2 * 1.14 }

    @inline(__always)
    static func point(_ a: Float, _ r: Float) -> CGPoint { CGPoint(x: CGFloat(sinf(a) * r), y: CGFloat(-cosf(a) * r)) }

    /// 单位空间里的一点 → (角度 0…2π, 半径)。
    static func polar(_ p: CGPoint) -> (angle: Float, r: Float) {
        let x = Float(p.x), y = Float(p.y)
        var a = atan2f(x, -y)
        if a < 0 { a += tau }
        return (a, sqrtf(x * x + y * y))
    }

    /// 半径落在第几圈：0 是核心，1–4 是环，缝隙和外面是 nil。
    static func ring(at r: Float) -> Int? {
        if r <= 0.315 { return 0 }
        for k in 1...maxRing where r >= inner[k] - 0.006 && r <= outer[k] + 0.006 { return k }
        return nil
    }
}

/// 往 CGMutablePath 里加环形扇区。变形时每帧要加上千段，所以自己算贝塞尔，不走 addArc。
enum AtlasPath {
    /// 从角 a 到角 b（可以倒着走）的圆弧，路径已经停在起点上。
    @inline(__always)
    private static func arc(_ p: CGMutablePath, _ a: Float, _ b: Float, _ r: Float) {
        let span = b - a
        let n = max(1, Int((abs(span) / 1.05).rounded(.up)))
        let d = span / Float(n)
        let k = 4.0 / 3.0 * tanf(d / 4) * r
        var x = a
        var s0 = sinf(x), c0 = cosf(x)
        for _ in 0..<n {
            x += d
            let s1 = sinf(x), c1 = cosf(x)
            p.addCurve(to: CGPoint(x: CGFloat(s1 * r), y: CGFloat(-c1 * r)),
                       control1: CGPoint(x: CGFloat(s0 * r + k * c0), y: CGFloat(-c0 * r + k * s0)),
                       control2: CGPoint(x: CGFloat(s1 * r - k * c1), y: CGFloat(-c1 * r - k * s1)))
            s0 = s1; c0 = c1
        }
    }

    /// 一个环形扇区。两侧各让出 gap（线宽处处相等，不是等角），够宽时四角磨圆。
    static func sector(_ p: CGMutablePath, _ s: Float, _ e: Float, _ r0: Float, _ r1: Float,
                       gap: Float = AtlasGeo.halfGap, corner: Float = AtlasGeo.corner) {
        let span = e - s
        guard span > 0.0002, r1 - r0 > 0.0005 else { return }
        let inr = max(r0, 0.0001)
        if span >= AtlasGeo.tau - 0.0008 {
            // 整圈：外圈顺时针、内圈逆时针，中间是空的
            p.move(to: AtlasGeo.point(0, r1)); arc(p, 0, AtlasGeo.tau, r1); p.closeSubpath()
            p.move(to: AtlasGeo.point(0, inr)); arc(p, 0, -AtlasGeo.tau, inr); p.closeSubpath()
            return
        }
        // 很窄的段缝也跟着变窄，免得整段被缝吃掉
        let g1 = min(gap / r1, span * 0.22), g0 = min(gap / inr, span * 0.22)
        let os = s + g1, oe = e - g1, is0 = s + g0, ie = e - g0
        let c = min(corner, (r1 - r0) * 0.3, span * r0 * 0.3)
        if c < 0.0025 {
            p.move(to: AtlasGeo.point(os, r1))
            arc(p, os, oe, r1)
            p.addLine(to: AtlasGeo.point(ie, inr))
            arc(p, ie, is0, inr)
            p.closeSubpath()
            return
        }
        let c1 = c / r1, c0 = c / inr
        p.move(to: AtlasGeo.point(os + c1, r1))
        arc(p, os + c1, oe - c1, r1)
        p.addQuadCurve(to: AtlasGeo.point(oe, r1 - c), control: AtlasGeo.point(oe, r1))
        p.addLine(to: AtlasGeo.point(ie, inr + c))
        p.addQuadCurve(to: AtlasGeo.point(ie - c0, inr), control: AtlasGeo.point(ie, inr))
        arc(p, ie - c0, is0 + c0, inr)
        p.addQuadCurve(to: AtlasGeo.point(is0, inr + c), control: AtlasGeo.point(is0, inr))
        p.addLine(to: AtlasGeo.point(os, r1 - c))
        p.addQuadCurve(to: AtlasGeo.point(os + c1, r1), control: AtlasGeo.point(os, r1))
        p.closeSubpath()
    }

    /// 内沿高光：一条开口的弧。
    static func rim(_ p: CGMutablePath, _ s: Float, _ e: Float, _ r: Float) {
        let g = (AtlasGeo.halfGap + AtlasGeo.corner) / r
        guard e - s > g * 2.5 else { return }
        p.move(to: AtlasGeo.point(s + g, r))
        arc(p, s + g, e - g, r)
    }

    /// 一颗小圆点。不用 addEllipse：只含一个椭圆的 CGPath 会被 SwiftUI 当成特殊形状，在单位空间里画成方块。
    static func dot(_ p: CGMutablePath, _ c: CGPoint, _ r: CGFloat) {
        let k = r * 0.5523
        p.move(to: CGPoint(x: c.x, y: c.y - r))
        p.addCurve(to: CGPoint(x: c.x + r, y: c.y), control1: CGPoint(x: c.x + k, y: c.y - r), control2: CGPoint(x: c.x + r, y: c.y - k))
        p.addCurve(to: CGPoint(x: c.x, y: c.y + r), control1: CGPoint(x: c.x + r, y: c.y + k), control2: CGPoint(x: c.x + k, y: c.y + r))
        p.addCurve(to: CGPoint(x: c.x - r, y: c.y), control1: CGPoint(x: c.x - k, y: c.y + r), control2: CGPoint(x: c.x - r, y: c.y + k))
        p.addCurve(to: CGPoint(x: c.x, y: c.y - r), control1: CGPoint(x: c.x - r, y: c.y - k), control2: CGPoint(x: c.x - k, y: c.y - r))
        p.closeSubpath()
    }

    static func ring(_ r: Float) -> Path {
        Path(ellipseIn: CGRect(x: CGFloat(-r), y: CGFloat(-r), width: CGFloat(2 * r), height: CGFloat(2 * r)))
    }
}

/// 颜色键相同的扇区拼成的一条路径。
struct AtlasBucket: Sendable {
    var key: AtlasKey
    var path: Path
}

struct AtlasLayout: Sendable {
    // 每段（先序）
    /// 切片里的行号。
    var row: [Int32] = []
    var id: [UInt32] = []
    var start: [Float] = []
    var end: [Float] = []
    var ring: [UInt8] = []
    var key: [AtlasKey] = []
    /// 父段的下标，第一圈是 -1。
    var parent: [Int32] = []
    /// 后代的末尾（不含）。
    var subEnd: [Int32] = []

    /// 每圈的段，按起始角排好（第一圈在下标 0）。命中测试用二分查找。
    var byRing: [[Int32]] = Array(repeating: [], count: AtlasGeo.maxRing)
    /// 切片的行 → 段；没画出来的是 -1。
    var segOfRow: [Int32] = []
    /// 星尘段：一个父扇区里画不出来的那些子项合起来占的角度。
    var dust: [Dust] = []

    // 画图用（单位空间）
    var buckets: [AtlasBucket] = []
    var highlight = Path()
    var dustBand = Path()
    var stars: [AtlasStars] = []
    /// 没有权限、需要授权的扇区（画斜线）和云端占位（虚线）、挂载点（双线）。
    var hatched = Path()
    var dashed = Path()
    var doubled = Path()
    /// 锁形、云朵小图标的位置。
    var glyphs: [Glyph] = []

    struct Dust: Sendable {
        var start: Float, end: Float
        var ring: UInt8
        var key: AtlasKey
        /// 合并进来的第一行，和一共几行（含「其余」行合并的个数）。
        var row: Int32
        var items: Int
        var parent: Int32
    }

    struct Glyph: Sendable {
        var angle: Float, r: Float
        var special: AtlasSpecial
    }

    var count: Int { row.count }
    var isEmpty: Bool { row.isEmpty && dust.isEmpty }

    /// 由切片算出布局。颜色跟着 mode 走，几何和 mode 无关。
    /// hues：第一圈各个文件夹已经定下来的颜色；不给就只看方位。
    static func make(_ slice: AtlasSlice, mode: AtlasColorMode, hues: AtlasHues? = nil,
                     now: UInt32 = UInt32(Date().timeIntervalSince1970)) -> AtlasLayout {
        let raw = slice.raw
        let n = raw.count
        var out = AtlasLayout()
        out.segOfRow = Array(repeating: -1, count: n)
        guard n > 1, raw.bytes[0] > 0 else { return out }
        out.reserve(n)

        // 行 → 角度。看不见的父项用 start = NaN 标记，它的子项全部跳过。
        var a0 = [Double](repeating: .nan, count: n)
        var a1 = [Double](repeating: .nan, count: n)
        var cursor = [Double](repeating: 0, count: n)
        var hue = [Int](repeating: 0, count: n)
        var siblings = [Int32](repeating: 0, count: n)
        var dustOf = [Int32](repeating: -1, count: n)
        a0[0] = 0; a1[0] = 2 * .pi
        if mode == .place { Self.tint(raw, slice.path, hues, &hue) }

        for i in 1..<n {
            let p = Int(raw.parent[i])
            guard p < i, !a0[p].isNaN, raw.bytes[p] > 0 else { continue }
            let depth = Int(raw.depth[i])
            guard depth >= 1, depth <= AtlasGeo.maxRing else { continue }
            let s = a0[p] + cursor[p]
            let w = (a1[p] - a0[p]) * Double(raw.bytes[i]) / Double(raw.bytes[p])
            cursor[p] += w
            let e = min(s + w, a1[p])
            let kind = raw.nodeKind(i)
            let parentSeg = p == 0 ? Int32(-1) : out.segOfRow[p]
            if kind == .rest || Float(e - s) < AtlasGeo.minAngle {
                guard e - s > 1e-6 else { continue }
                let more = max(1, Int(raw.rest[i]))
                if dustOf[p] >= 0 {
                    out.dust[Int(dustOf[p])].end = Float(e)
                    out.dust[Int(dustOf[p])].items += more
                } else {
                    dustOf[p] = Int32(out.dust.count)
                    let h = mode == .place ? hue[p == 0 ? i : p] : Self.modeHue(raw, i, mode, now)
                    out.dust.append(Dust(start: Float(s), end: Float(e), ring: UInt8(depth),
                                         key: AtlasKey(hue: h, ring: depth, mode: mode), row: Int32(i), items: more, parent: parentSeg))
                }
                continue
            }
            a0[i] = s; a1[i] = e
            if p != 0 { hue[i] = hue[p] }
            let h = mode == .place ? hue[i] : Self.modeHue(raw, i, mode, now)
            siblings[p] += 1
            let special: AtlasSpecial
            switch kind {
            case .denied, .locked: special = .locked
            case .cloud: special = .cloud
            case .mount: special = .mount
            case .smallFiles: special = .small
            default: special = .none
            }
            let key = AtlasKey(hue: h, ring: depth, file: kind == .file || kind == .symlink,
                               dim: siblings[p] % 2 == 0, mode: mode, special: special)
            let seg = Int32(out.row.count)
            out.segOfRow[i] = seg
            out.row.append(Int32(i))
            out.id.append(raw.ids[i])
            out.start.append(Float(s))
            out.end.append(Float(e))
            out.ring.append(UInt8(depth))
            out.key.append(key)
            out.parent.append(parentSeg)
            out.subEnd.append(seg + 1)
            out.byRing[depth - 1].append(seg)
            // 先序：每加一段，就把祖先的末尾往后推
            var q = parentSeg
            while q >= 0 {
                out.subEnd[Int(q)] = seg + 1
                q = out.parent[Int(q)]
            }
        }
        out.buildPaths()
        return out
    }

    /// 第一圈各是哪一格色相：头一回看到时按方位铺满色轮，之后跟着文件夹走。
    private static func tint(_ raw: IndexSlice, _ path: String, _ hues: AtlasHues?, _ hue: inout [Int]) {
        let top = (1..<raw.count).filter { raw.parent[$0] == 0 }
        var at = 0.0
        for i in top {
            let w = Double(raw.bytes[i]) / Double(raw.bytes[0])
            hue[i] = AtlasColors.hue(at: Float(min(0.999, at + w / 2)) * AtlasGeo.tau)
            at += w
        }
        guard let hues else { return }
        let known = hues.hues(in: path)
        // 「其余」一段每次合并进来的都不一样：不记它
        func name(_ i: Int) -> String? {
            let k = raw.nodeKind(i)
            return k == .rest ? nil : k == .smallFiles ? "" : raw.name(i)
        }
        if let full = AtlasHues.fill(top.map { name($0).flatMap { known[$0] } }) {
            for (i, h) in zip(top, full) { hue[i] = h }
        }
        hues.remember(in: path, Dictionary(top.compactMap { i in name(i).map { ($0, hue[i]) } }, uniquingKeysWith: { a, _ in a }))
    }

    private static func modeHue(_ raw: IndexSlice, _ i: Int, _ mode: AtlasColorMode, _ now: UInt32) -> Int {
        switch mode {
        case .place: return 0
        case .kind:
            let k = raw.nodeKind(i)
            return Int(k == .file ? raw.typeClass[i] : k == .package && raw.typeClass[i] != 0 ? raw.typeClass[i] : raw.domType[i])
        case .age: return AtlasColors.ageBucket(mtime: raw.mtime[i], now: now)
        }
    }

    private mutating func reserve(_ n: Int) {
        row.reserveCapacity(n); id.reserveCapacity(n); start.reserveCapacity(n); end.reserveCapacity(n)
        ring.reserveCapacity(n); key.reserveCapacity(n); parent.reserveCapacity(n); subEnd.reserveCapacity(n)
    }

    /// 静止时画的全部路径：每个颜色键一条，外加内沿高光、星尘带、星点。
    private mutating func buildPaths() {
        var index: [AtlasKey: Int] = [:]
        var paths: [(AtlasKey, CGMutablePath)] = []
        let rims = CGMutablePath(), hatch = CGMutablePath(), dash = CGMutablePath(), dbl = CGMutablePath()
        for i in 0..<count {
            let k = Int(ring[i])
            let r0 = AtlasGeo.inner[k], r1 = AtlasGeo.outer[k]
            let slot: Int
            if let s = index[key[i]] { slot = s } else {
                slot = paths.count
                index[key[i]] = slot
                paths.append((key[i], CGMutablePath()))
            }
            AtlasPath.sector(paths[slot].1, start[i], end[i], r0, r1)
            AtlasPath.rim(rims, start[i], end[i], r0 + 0.0016)
            let special = key[i].special
            guard special != .none else { continue }
            switch special {
            case .locked: AtlasPath.sector(hatch, start[i], end[i], r0, r1)
            case .cloud: AtlasPath.sector(dash, start[i], end[i], r0, r1)
            case .mount:
                AtlasPath.sector(dbl, start[i], end[i], r0, r1)
                AtlasPath.sector(dbl, start[i] + 0.012, end[i] - 0.012, r0 + 0.012, r1 - 0.012)
            default: break
            }
            if special != .small, (end[i] - start[i]) * (r0 + r1) / 2 > 0.07 {
                glyphs.append(Glyph(angle: (start[i] + end[i]) / 2, r: (r0 + r1) / 2, special: special))
            }
        }
        // 外圈先画、内圈后画：内圈的亮边压在外圈的暗边上
        buckets = paths.sorted { $0.0.ring > $1.0.ring }.map { AtlasBucket(key: $0.0, path: Path($0.1)) }
        highlight = Path(rims)
        hatched = Path(hatch); dashed = Path(dash); doubled = Path(dbl)
        let band = CGMutablePath()
        for d in dust {
            let k = Int(d.ring)
            AtlasPath.sector(band, d.start, d.end, AtlasGeo.inner[k] + 0.012, AtlasGeo.outer[k] - 0.012)
        }
        dustBand = Path(band)
        stars = AtlasStars.make(dust)
    }

    // MARK: 命中测试

    enum Hit: Equatable { case core, segment(Int), dust(Int) }

    /// 单位空间里的一点落在哪一段上。先定圈，再在这一圈里二分，O(log n)。
    func hit(_ p: CGPoint) -> Hit? {
        let (a, r) = AtlasGeo.polar(p)
        guard let k = AtlasGeo.ring(at: r) else { return nil }
        if k == 0 { return .core }
        let list = byRing[k - 1]
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if start[Int(list[mid])] <= a { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0 {
            let s = Int(list[lo - 1])
            if a < end[s] { return .segment(s) }
        }
        if let d = dust.firstIndex(where: { Int($0.ring) == k && a >= $0.start && a < $0.end }) { return .dust(d) }
        return nil
    }

    /// 一段的中心（单位空间）。
    func centroid(_ seg: Int) -> CGPoint {
        let k = Int(ring[seg])
        return AtlasGeo.point((start[seg] + end[seg]) / 2, (AtlasGeo.inner[k] + AtlasGeo.outer[k]) / 2)
    }

    /// 这一段在第一圈的祖先。
    func top(_ seg: Int) -> Int {
        var s = seg
        while parent[s] >= 0 { s = Int(parent[s]) }
        return s
    }

    func segment(ofNode node: UInt32) -> Int? {
        id.firstIndex(of: node)
    }
}

// MARK: - 星尘

/// 同一种颜色、同一个闪烁相位的星点，拼成一条路径：每帧只改透明度和一点点位移，不重建路径。
struct AtlasStars: Sendable {
    var key: AtlasKey
    var phase: Int
    var path: Path
    static let phases = 5
    static let limit = 240

    /// 种子固定的伪随机数：同一份布局每次撒出来都一样。
    static func noise(_ i: Int, _ k: Float) -> Float {
        let x = sinf(Float(i) * 12.9898 + k * 78.233) * 43758.5453
        return x - x.rounded(.down)
    }

    /// 按弧长把最多 240 颗星点分给各段星尘。
    static func make(_ dust: [AtlasLayout.Dust]) -> [AtlasStars] {
        let lengths = dust.map { d -> Float in
            let k = Int(d.ring)
            return (d.end - d.start) * (AtlasGeo.inner[k] + AtlasGeo.outer[k]) / 2 * (AtlasGeo.outer[k] - AtlasGeo.inner[k])
        }
        let total = lengths.reduce(0, +)
        guard total > 0 else { return [] }
        // 太空时每单位面积约 1100 颗，总数封顶
        let density = min(1100, Float(limit) / total)
        var groups: [Int: (AtlasKey, Int, CGMutablePath)] = [:]
        var seed = 0
        for (i, d) in dust.enumerated() {
            let k = Int(d.ring)
            let n = min(limit - seed, Int((lengths[i] * density).rounded()))
            guard n > 0 else { continue }
            for _ in 0..<n {
                let a = d.start + (d.end - d.start) * (0.03 + 0.94 * noise(seed, 1))
                let r = AtlasGeo.inner[k] + (AtlasGeo.outer[k] - AtlasGeo.inner[k]) * (0.12 + 0.76 * noise(seed, 2))
                let size = (0.55 + 1.15 * noise(seed, 3) * noise(seed, 4)) / 280
                let ph = Int(noise(seed, 5) * Float(phases)) % phases
                let g = d.key.hue * phases + ph
                let c = AtlasGeo.point(a, r)
                if groups[g] == nil { groups[g] = (d.key, ph, CGMutablePath()) }
                AtlasPath.dot(groups[g]!.2, c, CGFloat(size))
                seed += 1
            }
        }
        return groups.values.map { AtlasStars(key: $0.0, phase: $0.1, path: Path($0.2)) }
            .sorted { ($0.key.hue, $0.phase) < ($1.key.hue, $1.phase) }
    }
}

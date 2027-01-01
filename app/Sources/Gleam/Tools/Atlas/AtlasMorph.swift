import CoreGraphics
import Foundation
import SwiftUI

// 两份布局之间的变形过渡。
//
// 按节点 id 配对：两边都有的段插值角度和半径；只有一边有的段，在另一边补一个「它本来会在哪里」的位置：
// - 钻入：被钻入的扇区张开成整圈并融进核心，它里面的东西跟着同一个仿射映射铺开，两侧的兄弟被挤向 12 点钟方向淡出；
// - 返回：正好倒过来；
// - 同一层（移走、撤销、换着色）：消失的段收拢成一条线，兄弟跟着滑拢；
// - 扫描完成：第一圈从「按名字排」滑到「按大小排」，外面几圈顺时针、一圈接一圈地长出来。
// 缓动是 HitCurve，和 SwiftUI 的 .hit 同一条曲线，所以面包屑和数字与环同步移动。
// 配对和分组在后台做好；每帧只插值、拼路径、按组填充。

/// 某一刻画面上的全部段（静止的布局、变形到一半的画面、扫描中的实时扇区都能变成它）。
struct AtlasFigure: Sendable {
    var focus: UInt32
    var id: [UInt32] = []
    var start: [Float] = []
    var end: [Float] = []
    var inner: [Float] = []
    var outer: [Float] = []
    var ring: [UInt8] = []
    var key: [AtlasKey] = []
    var parent: [Int32] = []

    var count: Int { id.count }

    init(focus: UInt32) { self.focus = focus }

    init(_ l: AtlasLayout, focus: UInt32) {
        self.focus = focus
        id = l.id; start = l.start; end = l.end; ring = l.ring; key = l.key; parent = l.parent
        inner = l.ring.map { AtlasGeo.inner[Int($0)] }
        outer = l.ring.map { AtlasGeo.outer[Int($0)] }
    }

    mutating func add(id: UInt32, _ s: Float, _ e: Float, _ r0: Float, _ r1: Float, ring: Int, key: AtlasKey, parent: Int32) {
        self.id.append(id); start.append(s); end.append(e); inner.append(r0); outer.append(r1)
        self.ring.append(UInt8(ring)); self.key.append(key); self.parent.append(parent)
    }
}

/// HitCurve 查表：每帧要对上千段求值，不能每次都解贝塞尔。
enum AtlasEase {
    private static let table: [Float] = (0...1024).map { Float(HitCurve.hit(Double($0) / 1024)) }

    @inline(__always)
    static func hit(_ x: Float) -> Float {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        let f = x * 1024
        let i = Int(f)
        return table[i] + (table[i + 1] - table[i]) * (f - Float(i))
    }

    @inline(__always)
    static func ramp(_ x: Float, _ a: Float, _ b: Float) -> Float { max(0, min(1, (x - a) / (b - a))) }
}

final class AtlasMorph: @unchecked Sendable {
    enum Kind: Equatable, Sendable {
        case dive, up
        /// 同一个焦点：移走、撤销、换着色、刷新
        case same
        /// 扫描完成，或者第一次显示一棵已经扫好的树
        case reveal
        /// 两个焦点隔得太远，画面上没有共同的段
        case jump
        /// 减少动态效果：原地淡入淡出
        case fade
    }

    enum Role: UInt8 { case out = 0, stay, grow, enter, focus }

    struct Group {
        var range: Range<Int>
        var keyA: AtlasKey
        var keyB: AtlasKey
        var role: Role
        /// 渐变用的半径，和组里的段一起插值。
        var a: SIMD2<Float>
        var b: SIMD2<Float>
        /// 新长出来的圈晚一点起步。
        var delay: Float
    }

    /// 被移走的扇区化成的星尘。
    struct Burst { var start, end, inner, outer: Float; var key: AtlasKey }

    static let maxSegments = 2400

    let kind: Kind
    let duration: Double
    /// 最后一段结束的时刻（时长加最长的延迟）。
    private(set) var total: Double = 0
    private(set) var groups: [Group] = []
    private(set) var bursts: [Burst] = []
    private(set) var count = 0
    private var g0: [SIMD4<Float>] = []   // start, end, inner, outer
    private var g1: [SIMD4<Float>] = []
    private var delay: [Float] = []
    private var segB: [Int32] = []
    private let target: AtlasFigure
    private var hasDelay = false

    /// 第一帧画出来的时刻（TimelineView 的日期）。从真正画出第一帧开始计时，主线程晚一帧也不会吃掉最快的那一段。
    var startedAt: Double?
    /// 调试：钉在这个进度上（GLEAM_TOOLS_AUTOPILOT 的 atlas:pin，截图用）。
    var pinned: Double?

    private init(kind: Kind, target: AtlasFigure, duration: Double) {
        self.kind = kind
        self.target = target
        self.duration = duration
    }

    // MARK: 建

    private struct Item {
        var a: SIMD4<Float>, b: SIMD4<Float>
        var keyA: AtlasKey, keyB: AtlasKey
        var role: Role
        var ra: UInt8, rb: UInt8
        var delay: Float = 0
        var seg: Int32 = -1
        var size: Float { max(a.y - a.x, b.y - b.x) }
    }

    /// 从画面 a 变到布局 b。reduce 为 true 时只做淡入淡出。
    static func make(from a: AtlasFigure, to layout: AtlasLayout, focus: UInt32, reveal: Bool = false, reduce: Bool = false) -> AtlasMorph {
        let b = AtlasFigure(layout, focus: focus)
        let inA = index(a), inB = index(b)
        if reduce { return fade(a, b) }
        if reveal { return self.reveal(a, b, inA) }
        if a.focus == focus { return same(a, b, inA, inB) }
        if let x = inA[focus] { return dive(a, b, x: x, inA, inB) }
        if let y = inB[a.focus] { return up(a, b, y: y, inA, inB) }
        return jump(a, b)
    }

    private static func index(_ f: AtlasFigure) -> [UInt32: Int] {
        var d = [UInt32: Int](minimumCapacity: f.count)
        for i in 0..<f.count where f.id[i] != IndexSlice.restID { d[f.id[i]] = i }
        return d
    }

    private static func geo(_ f: AtlasFigure, _ i: Int) -> SIMD4<Float> { SIMD4(f.start[i], f.end[i], f.inner[i], f.outer[i]) }

    private static func stay(_ a: AtlasFigure, _ i: Int, _ b: AtlasFigure, _ j: Int) -> Item {
        Item(a: geo(a, i), b: geo(b, j), keyA: a.key[i], keyB: b.key[j], role: .stay, ra: a.ring[i], rb: b.ring[j], seg: Int32(j))
    }

    private static let coreBand = SIMD2<Float>(0.05, AtlasGeo.core)

    private static func dive(_ a: AtlasFigure, _ b: AtlasFigure, x: Int, _ inA: [UInt32: Int], _ inB: [UInt32: Int]) -> AtlasMorph {
        let m = AtlasMorph(kind: .dive, target: b, duration: HitCurve.drillIn.duration)
        let a0 = a.start[x], a1 = a.end[x], w = max(a1 - a0, 1e-4), k = Int(a.ring[x])
        func fwd(_ t: Float) -> Float { max(0, min(AtlasGeo.tau, (t - a0) / w * AtlasGeo.tau)) }
        func inv(_ t: Float) -> Float { a0 + t / AtlasGeo.tau * w }
        var items: [Item] = []
        items.reserveCapacity(a.count + b.count)
        for i in 0..<a.count {
            if i == x {
                items.append(Item(a: geo(a, i), b: SIMD4(0, AtlasGeo.tau, coreBand.x, coreBand.y), keyA: a.key[i], keyB: a.key[i],
                                  role: .focus, ra: a.ring[i], rb: 0))
                continue
            }
            if let j = inB[a.id[i]] { items.append(stay(a, i, b, j)); continue }
            var to = SIMD4(fwd(a.start[i]), fwd(a.end[i]), a.inner[i] + 0.05, a.outer[i] + 0.05)
            if a.start[i] <= a0 + 1e-5, a.end[i] >= a1 - 1e-5, a.ring[i] < k {
                // 祖先：和被钻入的扇区一起融进核心
                to = SIMD4(0, AtlasGeo.tau, coreBand.x, coreBand.y)
            }
            items.append(Item(a: geo(a, i), b: to, keyA: a.key[i], keyB: a.key[i], role: .out, ra: a.ring[i], rb: a.ring[i]))
        }
        for j in 0..<b.count where inA[b.id[j]] == nil {
            items.append(entering(b, j, s: inv(b.start[j]), e: inv(b.end[j]), oldRing: Int(b.ring[j]) + k))
        }
        m.finish(items)
        return m
    }

    /// 旧画面里没有的段：旧画面只到第 4 圈，更外面的从最外沿长出来。
    private static func entering(_ b: AtlasFigure, _ j: Int, s: Float, e: Float, oldRing: Int) -> Item {
        let r = oldRing <= AtlasGeo.maxRing ? SIMD2(AtlasGeo.inner[oldRing], AtlasGeo.outer[oldRing]) : SIMD2(AtlasGeo.rim, AtlasGeo.rim)
        return Item(a: SIMD4(s, e, r.x, r.y), b: geo(b, j), keyA: b.key[j], keyB: b.key[j], role: .enter,
                    ra: b.ring[j], rb: b.ring[j], seg: Int32(j))
    }

    private static func up(_ a: AtlasFigure, _ b: AtlasFigure, y: Int, _ inA: [UInt32: Int], _ inB: [UInt32: Int]) -> AtlasMorph {
        let m = AtlasMorph(kind: .up, target: b, duration: HitCurve.drillOut.duration)
        let b0 = b.start[y], b1 = b.end[y], w = max(b1 - b0, 1e-4), k = Int(b.ring[y])
        func fwd(_ t: Float) -> Float { b0 + t / AtlasGeo.tau * w }
        func inv(_ t: Float) -> Float { max(0, min(AtlasGeo.tau, (t - b0) / w * AtlasGeo.tau)) }
        var items: [Item] = []
        items.reserveCapacity(a.count + b.count)
        for i in 0..<a.count {
            if let j = inB[a.id[i]] { items.append(stay(a, i, b, j)); continue }
            let ring = Int(a.ring[i]) + k
            let r = ring <= AtlasGeo.maxRing ? SIMD2(AtlasGeo.inner[ring], AtlasGeo.outer[ring]) : SIMD2(AtlasGeo.rim, AtlasGeo.rim)
            items.append(Item(a: geo(a, i), b: SIMD4(fwd(a.start[i]), fwd(a.end[i]), r.x, r.y), keyA: a.key[i], keyB: a.key[i],
                              role: .out, ra: a.ring[i], rb: a.ring[i]))
        }
        for j in 0..<b.count where inA[b.id[j]] == nil {
            var from = SIMD4(inv(b.start[j]), inv(b.end[j]), b.inner[j] + 0.05, b.outer[j] + 0.05)
            var role = Role.enter
            if j == y {
                from = SIMD4(0, AtlasGeo.tau, coreBand.x, coreBand.y)
                role = .focus
            } else if b.start[j] <= b0 + 1e-5, b.end[j] >= b1 - 1e-5, b.ring[j] < k {
                from = SIMD4(0, AtlasGeo.tau, coreBand.x, coreBand.y)
            }
            items.append(Item(a: from, b: geo(b, j), keyA: b.key[j], keyB: b.key[j], role: role, ra: b.ring[j], rb: b.ring[j], seg: Int32(j)))
        }
        m.finish(items)
        return m
    }

    /// 同一层：先序走一遍，消失的段收拢到「前一个还在的兄弟的末尾」，新出现的从对应的位置张开。
    private static func same(_ a: AtlasFigure, _ b: AtlasFigure, _ inA: [UInt32: Int], _ inB: [UInt32: Int]) -> AtlasMorph {
        let m = AtlasMorph(kind: .same, target: b, duration: HitCurve.hit.duration)
        /// f 里的每一段在 g 里对应的位置；没有的给出收拢点。
        func seats(_ f: AtlasFigure, _ g: AtlasFigure, _ inG: [UInt32: Int]) -> [Float] {
            var at = [Float](repeating: 0, count: f.count)      // 收拢点；还在的段放它在 g 里的起点
            var cursor = [Float](repeating: .nan, count: f.count)
            var root: Float = 0
            for i in 0..<f.count {
                let p = Int(f.parent[i])
                let here = p < 0 ? root : cursor[p].isNaN ? at[p] : cursor[p]
                if let j = inG[f.id[i]] {
                    at[i] = g.start[j]
                    if p < 0 { root = g.end[j] } else { cursor[p] = g.end[j] }
                } else {
                    at[i] = here
                }
            }
            return at
        }
        let toB = seats(a, b, inB), toA = seats(b, a, inA)
        var items: [Item] = []
        items.reserveCapacity(a.count + 16)
        for i in 0..<a.count {
            if let j = inB[a.id[i]] { items.append(stay(a, i, b, j)); continue }
            items.append(Item(a: geo(a, i), b: SIMD4(toB[i], toB[i], a.inner[i], a.outer[i]), keyA: a.key[i], keyB: a.key[i],
                              role: .out, ra: a.ring[i], rb: a.ring[i]))
            let p = Int(a.parent[i])
            if p < 0 || inB[a.id[p]] != nil, m.bursts.count < 24 {
                m.bursts.append(Burst(start: a.start[i], end: a.end[i], inner: a.inner[i], outer: a.outer[i], key: a.key[i]))
            }
        }
        for j in 0..<b.count where inA[b.id[j]] == nil {
            items.append(Item(a: SIMD4(toA[j], toA[j], b.inner[j], b.outer[j]), b: geo(b, j), keyA: b.key[j], keyB: b.key[j],
                              role: .grow, ra: b.ring[j], rb: b.ring[j], seg: Int32(j)))
        }
        m.finish(items)
        return m
    }

    private static func reveal(_ a: AtlasFigure, _ b: AtlasFigure, _ inA: [UInt32: Int]) -> AtlasMorph {
        let m = AtlasMorph(kind: .reveal, target: b, duration: HitCurve.hit.duration)
        var items: [Item] = []
        items.reserveCapacity(a.count + b.count)
        var used = Set<UInt32>()
        for j in 0..<b.count {
            if let i = inA[b.id[j]] {
                items.append(stay(a, i, b, j))
                used.insert(b.id[j])
            } else {
                // 从内沿往外长；每圈晚 40 ms，同一圈里从 12 点钟方向顺时针依次起步
                var from = geo(b, j)
                from.w = from.z
                let wait = Float(b.ring[j] - 1) * 0.04 + b.start[j] / AtlasGeo.tau * 0.16
                items.append(Item(a: from, b: geo(b, j), keyA: b.key[j], keyB: b.key[j], role: .grow, ra: b.ring[j], rb: b.ring[j],
                                  delay: wait, seg: Int32(j)))
            }
        }
        for i in 0..<a.count where !used.contains(a.id[i]) {
            items.append(Item(a: geo(a, i), b: geo(a, i), keyA: a.key[i], keyB: a.key[i], role: .out, ra: a.ring[i], rb: a.ring[i]))
        }
        m.finish(items)
        return m
    }

    private static func jump(_ a: AtlasFigure, _ b: AtlasFigure) -> AtlasMorph {
        let m = AtlasMorph(kind: .jump, target: b, duration: 0.45)
        var items: [Item] = []
        for i in 0..<a.count {
            let g = geo(a, i)
            items.append(Item(a: g, b: SIMD4(g.x, g.y, g.z * 0.9, g.w * 0.9), keyA: a.key[i], keyB: a.key[i], role: .out,
                              ra: a.ring[i], rb: a.ring[i]))
        }
        for j in 0..<b.count {
            var from = geo(b, j)
            from.w = from.z
            items.append(Item(a: from, b: geo(b, j), keyA: b.key[j], keyB: b.key[j], role: .grow, ra: b.ring[j], rb: b.ring[j],
                              delay: Float(b.ring[j] - 1) * 0.03, seg: Int32(j)))
        }
        m.finish(items)
        return m
    }

    private static func fade(_ a: AtlasFigure, _ b: AtlasFigure) -> AtlasMorph {
        let m = AtlasMorph(kind: .fade, target: b, duration: 0.2)
        var items: [Item] = []
        for i in 0..<a.count {
            items.append(Item(a: geo(a, i), b: geo(a, i), keyA: a.key[i], keyB: a.key[i], role: .out, ra: a.ring[i], rb: a.ring[i]))
        }
        for j in 0..<b.count {
            items.append(Item(a: geo(b, j), b: geo(b, j), keyA: b.key[j], keyB: b.key[j], role: .enter, ra: b.ring[j], rb: b.ring[j], seg: Int32(j)))
        }
        m.finish(items)
        return m
    }

    /// 按（颜色对、角色、圈）分组排好，每组一次填充。超过上限时先丢最窄的。
    private func finish(_ all: [Item]) {
        var items = all
        if items.count > Self.maxSegments {
            let cut = items.map(\.size).sorted(by: >)[Self.maxSegments - 1]
            items = items.filter { $0.size >= cut }
        }
        func code(_ i: Item) -> UInt64 {
            let head = UInt64(i.role.rawValue) << 44 | UInt64(7 - min(i.rb, 7)) << 40 | UInt64(i.ra) << 36
            return head | UInt64(i.keyA.raw) << 16 | UInt64(i.keyB.raw)
        }
        let coded = items.map { ($0, code($0)) }.sorted { $0.1 < $1.1 }
        count = coded.count
        g0.reserveCapacity(count); g1.reserveCapacity(count); delay.reserveCapacity(count); segB.reserveCapacity(count)
        var i = 0
        var longest: Float = 0
        while i < coded.count {
            let c = coded[i].1, first = coded[i].0
            let lo = i
            var wait: Float = .greatestFiniteMagnitude
            while i < coded.count, coded[i].1 == c {
                let it = coded[i].0
                g0.append(it.a); g1.append(it.b); delay.append(it.delay); segB.append(it.seg)
                wait = min(wait, it.delay)
                longest = max(longest, it.delay)
                i += 1
            }
            groups.append(Group(range: lo..<i, keyA: first.keyA, keyB: first.keyB, role: first.role,
                                a: SIMD2(first.a.z, first.a.w), b: SIMD2(first.b.z, first.b.w), delay: wait))
        }
        hasDelay = longest > 0
        total = duration + Double(longest) + (bursts.isEmpty ? 0 : 0.15)
    }

    // MARK: 求值

    /// 从第一帧算起过了多少秒。
    func elapsed(at t: Double) -> Double {
        if let pinned { return pinned * duration }
        if startedAt == nil { startedAt = t - 1.0 / 120 }
        return max(0, t - startedAt!)
    }

    /// 现在的画面（变形被下一次操作打断时，从这里接着走，不会跳回去）。
    func snapshot(at t: Double) -> AtlasFigure {
        var f = target
        guard startedAt != nil else {
            // 还没画出第一帧：直接从起点算
            return pose(f, elapsed: 0)
        }
        f = pose(f, elapsed: elapsed(at: t))
        return f
    }

    private func pose(_ base: AtlasFigure, elapsed: Double) -> AtlasFigure {
        var f = base
        let x = Float(elapsed / duration)
        for i in 0..<count where segB[i] >= 0 {
            let p = AtlasEase.hit(x - delay[i] / Float(duration))
            let g = g0[i] + (g1[i] - g0[i]) * p
            let j = Int(segB[i])
            f.start[j] = g.x; f.end[j] = g.y; f.inner[j] = g.z; f.outer[j] = g.w
        }
        return f
    }

    /// 第 i 段在缓动值 p 时的（起点、终点、内径、外径）。
    @inline(__always)
    func pose(_ i: Int, _ p: Float) -> SIMD4<Float> { g0[i] + (g1[i] - g0[i]) * p }

    func draw(in ctx: inout GraphicsContext, elapsed: Double) {
        let x = Float(min(1.6, elapsed / duration))
        let p = AtlasEase.hit(x)
        let inv = 1 / Float(duration)
        let rims = CGMutablePath()
        let still = kind == .fade
        for g in groups {
            let gp = hasDelay ? AtlasEase.hit(x - g.delay * inv) : p
            let alpha: Float
            switch (g.role, kind) {
            case (.out, .fade): alpha = 1 - AtlasEase.ramp(x, 0, 1)
            case (.enter, .fade): alpha = AtlasEase.ramp(x, 0, 1)
            case (.out, .same): alpha = 1 - AtlasEase.ramp(x, 0.1, 0.75)
            case (.out, .reveal): alpha = 1 - AtlasEase.ramp(x, 0, 0.3)
            case (.out, _): alpha = 1 - AtlasEase.ramp(x, 0, 0.45)
            case (.enter, .dive): alpha = AtlasEase.ramp(x, 0.08, 0.5)
            case (.enter, _): alpha = AtlasEase.ramp(x, 0, 0.4)
            case (.focus, .dive): alpha = 1 - AtlasEase.ramp(p, 0.45, 0.95)
            case (.focus, _): alpha = AtlasEase.ramp(p, 0.15, 0.7)
            default: alpha = 1
            }
            guard alpha > 0.004 else { continue }
            let path = CGMutablePath()
            // 被钻入的那一段走得更快：六成进度时已经张开成整圈
            let q = g.role == .focus ? (kind == .dive ? min(1, p / 0.8) : p) : p
            for i in g.range {
                let t = hasDelay ? AtlasEase.hit(x - delay[i] * inv) : q
                let v = g0[i] + (g1[i] - g0[i]) * t
                // 动的时候窄段看不清细节：角不磨圆，省一半路径
                AtlasPath.sector(path, v.x, v.y, v.z, v.w, corner: v.y - v.x > 0.09 ? AtlasGeo.corner : 0)
                if !still, g.role == .stay, v.y - v.x > 0.03 { AtlasPath.rim(rims, v.x, v.y, v.z + 0.0016) }
            }
            guard !path.isEmpty else { continue }
            let paint = g.keyA == g.keyB ? AtlasColors.paint(g.keyA)
                : AtlasColors.paint(g.keyA).mixed(with: AtlasColors.paint(g.keyB), AtlasEase.ramp(x, 0, 0.6))
            let r = g.a + (g.b - g.a) * (g.role == .focus ? q : gp)
            ctx.fill(Path(path), with: paint.shading(r0: CGFloat(r.x), r1: CGFloat(r.y), opacity: alpha))
        }
        if !rims.isEmpty { ctx.stroke(Path(rims), with: .color(.white.opacity(0.34)), lineWidth: AtlasPainter.rimWidth) }
        if !bursts.isEmpty { drawBursts(&ctx, elapsed: elapsed) }
    }

    /// 移走的扇区化成星尘：从原来的位置往外飘散，起步最快，慢慢停下、淡掉。
    private func drawBursts(_ ctx: inout GraphicsContext, elapsed: Double) {
        let life = Float(total)
        let x = Float(elapsed) / life
        guard x < 1 else { return }
        let p = AtlasEase.hit(x)
        let fade = 1 - x * x
        let each = max(6, 150 / bursts.count)
        var seed = 1000
        ctx.drawLayer { c in
            c.blendMode = .plusLighter
            for b in bursts {
                let path = CGMutablePath()
                for _ in 0..<each {
                    let a = b.start + (b.end - b.start) * AtlasStars.noise(seed, 1)
                    let r = b.inner + (b.outer - b.inner) * AtlasStars.noise(seed, 2)
                    let far = 0.05 + 0.17 * AtlasStars.noise(seed, 3)
                    let q = AtlasGeo.point(a + (AtlasStars.noise(seed, 4) - 0.5) * 0.22 * p, r + far * p)
                    let s = CGFloat((0.9 + 1.7 * AtlasStars.noise(seed, 5)) / 280 * (1 - 0.6 * x))
                    AtlasPath.dot(path, q, s)
                    seed += 1
                }
                let col = AtlasColors.base(b.key)
                c.fill(Path(path), with: .color(AtlasColors.color(col + (SIMD3<Float>(1, 1, 1) - col) * 0.45, Double(fade) * 0.9)))
            }
        }
    }
}

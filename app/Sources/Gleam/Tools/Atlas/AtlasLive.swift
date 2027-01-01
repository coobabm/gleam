import CoreGraphics
import Foundation
import SwiftUI

// 扫描中的第一圈（和第二圈）：跟着扫描实时长出来。
//
// 引擎约 30 Hz 报一次各个一级文件夹现在的大小，到主线程是 15 Hz。直接照着画会一格一格地跳，
// 所以这里每一帧把角宽往最新的目标推一点（指数趋近），画面按屏幕刷新率连续地长。
// 扇区按名字的固定顺序排，不会跟着大小换位置；没扫完的是虚线轮廓，扫完那一刻填成玻璃，同时弹一下。

final class AtlasLive {
    struct Kid {
        var name: String
        var bytes: Double
        var width: Double
    }

    struct Sector {
        var name: String
        var kind: String
        var bytes: Double
        /// 现在画出来的份额（没有归一化）。
        var width: Double = 0
        var hue: Int = 0
        /// 填成玻璃的时刻（动画时间），nil 是还没扫完。
        var doneAt: Double?
        var kids: [Kid] = []
        var special: Bool { name.isEmpty }
    }

    private(set) var sectors: [Sector] = []
    private var last: Double?
    private let root: String
    /// 已经定下来的颜色。上次扫过的，一上来就是那时的颜色。
    private var fixed: [String: Int]
    private var began: Double?

    init(root: String = "/") {
        self.root = root
        fixed = AtlasHues.shared.hues(in: root)
    }

    var isEmpty: Bool { sectors.isEmpty }

    /// 新的一条进度。
    func update(_ top: [IndexProgressEvent.Top]) {
        var known: [String: Int] = [:]
        for (i, s) in sectors.enumerated() { known[s.kind + "/" + s.name] = i }
        var added = false
        for t in top where t.bytes > 0 {
            let kind = t.kind ?? "dir"
            if let i = known[kind + "/" + t.name] {
                sectors[i].bytes = Double(t.bytes)
                merge(t.kids, into: i)
            } else {
                sectors.append(Sector(name: t.name, kind: kind, bytes: Double(t.bytes)))
                merge(t.kids, into: sectors.count - 1)
                added = true
            }
        }
        if added {
            sectors.sort { a, b in
                if a.special != b.special { return b.special }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        tint()
    }

    /// 一开始大小还没有谱：先按现在的方位上色。扫了一小会儿、或者有一个扫完了，够大的就把颜色定下来，不再变；
    /// 还很小的跟着两边的邻居，长大了再定。
    private func tint() {
        let sum = sectors.reduce(0) { $0 + $1.bytes }
        guard sum > 0 else { return }
        let start = began ?? CACurrentMediaTime()
        began = start
        let past = CACurrentMediaTime() - start
        let settling = past > 0.8 || past > 0.25 && sectors.contains { $0.doneAt != nil } || !fixed.isEmpty
        func key(_ s: Sector) -> String? { s.kind == "rest" ? nil : s.name }
        if fixed.isEmpty {
            var at = 0.0
            for i in sectors.indices {
                sectors[i].hue = AtlasColors.hue(at: Float(min(0.999, (at + sectors[i].bytes / 2) / sum)) * AtlasGeo.tau)
                at += sectors[i].bytes
            }
        } else if let full = AtlasHues.fill(sectors.map { key($0).flatMap { fixed[$0] } }) {
            for (i, h) in full.enumerated() { sectors[i].hue = h }
        }
        guard settling else { return }
        for s in sectors where s.bytes >= sum * 0.03 || s.doneAt != nil {
            if let k = key(s), fixed[k] == nil { fixed[k] = s.hue }
        }
    }

    private func merge(_ kids: [IndexProgressEvent.Kid], into i: Int) {
        for k in kids {
            if let j = sectors[i].kids.firstIndex(where: { $0.name == k.name }) {
                sectors[i].kids[j].bytes = Double(k.bytes)
            } else {
                sectors[i].kids.append(Kid(name: k.name, bytes: Double(k.bytes), width: 0))
                sectors[i].kids.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
    }

    /// 这个一级子项扫完了：从时刻 at 开始填成玻璃。
    func markDone(_ name: String, at t: Double) {
        guard let i = sectors.firstIndex(where: { $0.name == name && $0.doneAt == nil }) else { return }
        sectors[i].doneAt = t
    }

    /// 推进一帧。
    func step(_ t: Double) {
        let dt = min(0.05, max(0, t - (last ?? t - 1.0 / 60)))
        last = t
        let k = 1 - exp(-dt / 0.13)
        for i in sectors.indices {
            sectors[i].width += (sectors[i].bytes - sectors[i].width) * k
            for j in sectors[i].kids.indices {
                sectors[i].kids[j].width += (sectors[i].kids[j].bytes - sectors[i].kids[j].width) * k
            }
        }
    }

    /// 依次给出每个扇区现在的角度。
    private func each(_ body: (Sector, Float, Float) -> Void) {
        let sum = sectors.reduce(0) { $0 + $1.width }
        guard sum > 0 else { return }
        var a: Float = 0
        for s in sectors {
            let w = Float(s.width / sum) * AtlasGeo.tau
            if w > 0.0008 { body(s, a, min(AtlasGeo.tau, a + w)) }
            a += w
        }
    }

    private func eachKid(_ s: Sector, _ a: Float, _ e: Float, _ body: (Kid, Float, Float) -> Void) {
        guard s.width > 0, !s.kids.isEmpty else { return }
        var x = a
        for k in s.kids {
            let w = Float(min(1, k.width / s.width)) * (e - a)
            if w > 0.004 { body(k, x, min(e, x + w)) }
            x += w
        }
    }

    func draw(in ctx: inout GraphicsContext, _ t: Double) {
        let i1 = AtlasGeo.inner[1], o1 = AtlasGeo.outer[1], i2 = AtlasGeo.inner[2], o2 = AtlasGeo.outer[2]
        let waiting = CGMutablePath(), waitingKids = CGMutablePath(), rims = CGMutablePath()
        each { s, a, e in
            let since = s.doneAt.map { Float(t - $0) } ?? -1
            // 填色 0 → 1；同时从 1.06 弹回 1，最快的一帧就在打点上
            let fill = since < 0 ? 0 : AtlasEase.hit(since / 0.32)
            let pop: Float = since < 0 ? 0 : 0.055 * (1 - AtlasEase.hit(since / 0.42))
            let paint = AtlasColors.paint(AtlasKey(hue: s.hue, ring: 1))
            let path = CGMutablePath()
            AtlasPath.sector(path, a, e, i1 + pop * i1, o1 + pop * o1)
            ctx.fill(Path(path), with: paint.shading(r0: CGFloat(i1), r1: CGFloat(o1), opacity: 0.20 + 0.80 * fill))
            if fill < 0.4 { AtlasPath.sector(waiting, a, e, i1 + pop * i1, o1 + pop * o1) }
            if fill > 0 { AtlasPath.rim(rims, a, e, i1 + pop * i1 + 0.0016) }
            let kidPaint = AtlasColors.paint(AtlasKey(hue: s.hue, ring: 2))
            let kids = CGMutablePath()
            eachKid(s, a, e) { _, ka, ke in
                AtlasPath.sector(kids, ka, ke, i2 + pop * i2, o2 + pop * o2)
                if fill < 0.4 { AtlasPath.sector(waitingKids, ka, ke, i2 + pop * i2, o2 + pop * o2) }
            }
            if !kids.isEmpty { ctx.fill(Path(kids), with: kidPaint.shading(r0: CGFloat(i2), r1: CGFloat(o2), opacity: 0.12 + 0.6 * fill)) }
        }
        // 没扫完的轮廓是慢慢流动的虚线
        let dash = StrokeStyle(lineWidth: 1.0 / 280, lineCap: .round, dash: [3.0 / 280, 4.5 / 280], dashPhase: CGFloat(-t * 14 / 280))
        ctx.stroke(Path(waiting), with: .color(.white.opacity(0.42)), style: dash)
        ctx.stroke(Path(waitingKids), with: .color(.white.opacity(0.20)), style: dash)
        ctx.stroke(Path(rims), with: .color(.white.opacity(0.34)), lineWidth: AtlasPainter.rimWidth)
    }

    /// 扫描结束时的画面：按名字把实时扇区对到树上的节点，好让它们从现在的位置滑到最终的位置。
    func figure(_ slice: AtlasSlice) -> AtlasFigure {
        var ids: [String: UInt32] = [:]
        var kidIDs: [String: UInt32] = [:]
        var topRow: [Int: String] = [:]
        for i in 1..<max(1, slice.count) {
            if slice.raw.depth[i] == 1, slice.raw.ids[i] != IndexSlice.restID {
                let n = slice.raw.nodeKind(i) == .smallFiles ? "" : slice.raw.name(i)
                ids[n] = slice.raw.ids[i]
                topRow[i] = n
            } else if slice.raw.depth[i] == 2, let p = topRow[Int(slice.raw.parent[i])], slice.raw.ids[i] != IndexSlice.restID {
                kidIDs[p + "/" + slice.raw.name(i)] = slice.raw.ids[i]
            }
        }
        var f = AtlasFigure(focus: slice.node)
        each { s, a, e in
            guard let id = ids[s.name] else { return }
            let me = Int32(f.count)
            f.add(id: id, a, e, AtlasGeo.inner[1], AtlasGeo.outer[1], ring: 1, key: AtlasKey(hue: s.hue, ring: 1), parent: -1)
            eachKid(s, a, e) { k, ka, ke in
                guard let kid = kidIDs[s.name + "/" + k.name] else { return }
                f.add(id: kid, ka, ke, AtlasGeo.inner[2], AtlasGeo.outer[2], ring: 2, key: AtlasKey(hue: s.hue, ring: 2), parent: me)
            }
        }
        return f
    }

    /// 画出来的颜色记下来，扫完以后的图接着用。
    func keepHues() {
        AtlasHues.shared.remember(in: root, Dictionary(sectors.filter { $0.kind != "rest" && $0.bytes > 0 }.map { ($0.name, $0.hue) },
                                                       uniquingKeysWith: { a, _ in a }))
    }

    /// 现在最大的几个（扫描中的清单用）。
    func ranking(_ n: Int) -> [Sector] { Array(sectors.sorted { $0.bytes > $1.bytes }.prefix(n)) }
}

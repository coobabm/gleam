import SwiftUI

// 三次贝塞尔缓动求值，参数和 Theme.swift 里的 Animation.hit / hitShort 完全一致，
// 给 Canvas、TimelineView 里逐帧插值用：环、面包屑和 BytesText 用同一条曲线，才会同步移动。

struct HitCurve: Sendable, Equatable {
    let x1: Double, y1: Double, x2: Double, y2: Double
    /// 和 Animation 那边配对的时长（秒）。
    let duration: Double

    init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, duration: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
        self.duration = duration
    }

    /// `.hit`：起步最快、随后刹住（0.55 s）。
    static let hit = HitCurve(0.16, 1, 0.3, 1, duration: 0.55)
    /// `.hitShort`（0.32 s）。
    static let hitShort = HitCurve(0.16, 1, 0.3, 1, duration: 0.32)
    /// 加速冲进去，撞上那一刻最快（0.34 s）。
    static let plunge = HitCurve(0.7, 0, 0.84, 0, duration: 0.34)
    /// 空间星图钻入、返回。
    static let drillIn = HitCurve(0.16, 1, 0.3, 1, duration: 0.55)
    static let drillOut = HitCurve(0.16, 1, 0.3, 1, duration: 0.45)

    /// 进度 x ∈ [0,1] 对应的缓动值。
    func callAsFunction(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        return sampleY(solveT(x))
    }

    /// 同一条曲线的 SwiftUI 动画。
    var animation: Animation { .timingCurve(x1, y1, x2, y2, duration: duration) }

    /// 从开始算过了 elapsed 秒时的缓动值。
    func value(elapsed: Double) -> Double { self(elapsed / duration) }

    /// 在 from 和 to 之间插值。
    func interpolate(_ from: Double, _ to: Double, elapsed: Double) -> Double {
        from + (to - from) * value(elapsed: elapsed)
    }

    // 贝塞尔：B(t) = 3(1-t)²t·P1 + 3(1-t)t²·P2 + t³（P0 = 0，P3 = 1）
    private func sampleX(_ t: Double) -> Double { ((1 - 3 * x2 + 3 * x1) * t + (3 * x2 - 6 * x1)) * t * t + 3 * x1 * t }
    private func sampleY(_ t: Double) -> Double { ((1 - 3 * y2 + 3 * y1) * t + (3 * y2 - 6 * y1)) * t * t + 3 * y1 * t }
    private func sampleDX(_ t: Double) -> Double { 3 * (1 - 3 * x2 + 3 * x1) * t * t + 2 * (3 * x2 - 6 * x1) * t + 3 * x1 }

    /// 由 x 反解参数 t：先牛顿迭代，不收敛再二分。
    private func solveT(_ x: Double) -> Double {
        var t = x
        for _ in 0..<8 {
            let err = sampleX(t) - x
            if abs(err) < 1e-7 { return t }
            let d = sampleDX(t)
            if abs(d) < 1e-6 { break }
            t -= err / d
        }
        var lo = 0.0, hi = 1.0
        t = x
        for _ in 0..<40 {
            let v = sampleX(t)
            if abs(v - x) < 1e-7 { return t }
            if v < x { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return t
    }
}

import AppKit
import QuartzCore
import SwiftUI

/// 慢动画共用的节拍器：谁一秒要几下就给几下，都落在同一帧里；屏幕只按最快的那个来叫，谁都不要就停住。
///
/// 不用 TimelineView：窗口里只要有一条在走，不管写的是一秒 60 下还是 30 下，SwiftUI 都按屏幕刷新率把整个窗口从头排一遍，
/// 一秒 120 遍。待机的页面什么也没发生，一个核就占掉两到四成，九成花在这上面（macOS 27 上量的，换成 .periodic 也一样）。
@MainActor
final class Metronome: NSObject {
    static let shared = Metronome()

    final class Beat {
        let rate: Double
        fileprivate let tick: (Date) -> Void
        fileprivate var due: CFTimeInterval = 0

        fileprivate init(_ rate: Double, _ tick: @escaping (Date) -> Void) {
            self.rate = rate
            self.tick = tick
        }
    }

    private var link: CADisplayLink?
    private(set) var beats: [Beat] = []

    /// 挂在主窗口里的视图上，窗口换了屏幕也跟着走。
    func attach(to view: NSView) {
        link?.invalidate()
        let l = view.displayLink(target: self, selector: #selector(tick(_:)))
        link = l
        retune()
        l.add(to: .main, forMode: .common)
    }

    /// 每秒 rate 下；.infinity 是屏幕刷新一次就来一下。
    func start(_ rate: Double, _ tick: @escaping (Date) -> Void) -> Beat {
        let b = Beat(rate, tick)
        beats.append(b)
        retune()
        return b
    }

    func stop(_ b: Beat) {
        beats.removeAll { $0 === b }
        retune()
    }

    private func retune() {
        guard let link else { return }
        guard let top = beats.map(\.rate).max() else { return link.isPaused = true }
        link.isPaused = false
        link.preferredFrameRateRange = top.isInfinite ? .default
            : CAFrameRateRange(minimum: Float(top), maximum: Float(top), preferred: Float(top))
    }

    @objc private func tick(_ l: CADisplayLink) { frame(at: l.targetTimestamp, lasting: l.duration) }

    /// 屏幕走到了这一帧（now 是上屏的时刻，lasting 是一帧多长）：到点的都给一下。
    func frame(at now: CFTimeInterval, lasting d: CFTimeInterval) {
        let date = Date(timeIntervalSinceNow: now - CACurrentMediaTime())
        // 差半帧以内都算到点：不然一秒 10 下的会时而隔两拍、时而隔四拍
        for b in beats where now >= b.due - d / 2 {
            b.due = (b.due < now - d ? now : b.due) + 1 / b.rate // 第一下，或者晚了一帧以上：从现在重新数
            b.tick(date)
        }
    }
}

/// 照着节拍器重算的视图，用法和 TimelineView 一样。rate 是一秒几下：0 停住，.infinity 跟着屏幕。
struct Paced<Content: View>: View {
    var rate: Double
    @ViewBuilder var content: (Date) -> Content
    @State private var pulse = Pulse()

    var body: some View {
        content(pulse.now)
            .onAppear { pulse.run(rate) }
            .onChange(of: rate) { pulse.run(rate) }
            .onDisappear { pulse.run(0) }
    }
}

@MainActor @Observable
private final class Pulse {
    private var date = Date.now
    @ObservationIgnored private var beat: Metronome.Beat?

    /// 停着的时候被重算，要的是现在，不是停下来的那一刻。
    var now: Date { beat == nil ? max(date, .now) : date }

    func run(_ rate: Double) {
        if let beat { Metronome.shared.stop(beat) }
        beat = rate > 0 ? Metronome.shared.start(rate) { [weak self] now in self?.date = now } : nil
    }
}

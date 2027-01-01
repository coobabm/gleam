import SwiftUI

// 把 OrbView 包一层的小光球：
// running 时是扫描中的光球（粒子往里吸、彗星弧），有确定进度时外圈带进度弧；静止时是待机的光球。
// 窗口看不见、减少动态效果时，OrbView 自己会停下（MotionClock）。

struct OrbProgress<Content: View>: View {
    var palette: Palette
    /// 0...1；nil 表示不确定进度。
    var progress: Double?
    var running: Bool
    var size: CGFloat = 120
    /// 每加 1 弹一下（开始扫描时，峰值对 scan_start 的打点）。
    var burst = 0
    /// 每加 1 吞一下（找到一组、吸进一项）。
    var gulp = 0
    @ViewBuilder var content: () -> Content

    init(palette: Palette, progress: Double?, running: Bool, size: CGFloat = 120, burst: Int = 0, gulp: Int = 0,
         @ViewBuilder content: @escaping () -> Content) {
        self.palette = palette
        self.progress = progress
        self.running = running
        self.size = size
        self.burst = burst
        self.gulp = gulp
        self.content = content
    }

    var body: some View {
        OrbView(phase: running ? .scanning : .idle, palette: palette, progress: progress ?? 0, size: size,
                burst: burst, gulp: gulp, charge: 0, content: content)
            .frame(width: size * 1.35, height: size * 1.35)
            .accessibilityElement(children: .combine)
    }
}

extension OrbProgress where Content == EmptyView {
    init(palette: Palette, progress: Double?, running: Bool, size: CGFloat = 120, burst: Int = 0, gulp: Int = 0) {
        self.init(palette: palette, progress: progress, running: running, size: size, burst: burst, gulp: gulp) {
            EmptyView()
        }
    }
}

import AppKit
import QuartzCore
import SwiftUI

/// 所有持续动画（光球、背景极光、彩纸）共用的时钟和开关。
///
/// 窗口看不见时（应用被隐藏、窗口最小化或被完全挡住、屏幕睡眠或锁屏），`visible` 变成 false，
/// 各个 Paced、TimelineView 随之暂停，时间也停在那一刻；窗口再出现时从停下的地方接着走，画面不会跳一下。
@MainActor
@Observable
final class MotionClock {
    /// 窗口现在能不能被看到。
    private(set) var visible = true
    /// 低电量模式，或者机器已经很热：只关掉纯装饰的扫光，其他动画的帧率不变。
    private(set) var lowPower = false

    /// 窗口看不见的时间加起来有多久（动画时间 = 墙上时间 - 它）。
    @ObservationIgnored private var pausedTotal: TimeInterval = 0
    /// 动画时间停在哪一刻（墙上时间）。窗口重新出现后，等第一帧真正画出来时才接上。
    @ObservationIgnored private var pausedAt: TimeInterval?
    /// 最近一帧用到的墙上时间。
    @ObservationIgnored private var lastFrame: TimeInterval = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    // 调试用的环境变量，正常使用时都不设：
    /// GLEAM_FREEZE_T=<秒>：动画时间钉在这一刻、扫光不扫，方便截图逐像素对比。
    nonisolated static let frozenTime = ProcessInfo.processInfo.environment["GLEAM_FREEZE_T"].flatMap(Double.init)
    /// GLEAM_REDUCE_MOTION=1 / 0：不管设置和系统，强制减少动态效果 / 强制完整动效。
    nonisolated static let forcedReduceMotion = ProcessInfo.processInfo.environment["GLEAM_REDUCE_MOTION"].map { $0 != "0" }
    /// GLEAM_LOW_POWER=1：当作打开了低电量模式。
    nonisolated static let forceLowPower = ProcessInfo.processInfo.environment["GLEAM_LOW_POWER"] != nil

    init() {
        refreshPower()
        let nc = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            // 这两个通知可能从任意线程发出，统一放到主线程处理。
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPower() }
            })
        }
    }

    /// 动画用的时间（秒）：扣掉窗口看不见的那些时间。
    /// 看不见时停在最后画出来的那一帧（暂停中的时间轴仍可能因为输入变化被重算，这时也不能往前走）；
    /// 重新出现后的第一帧正好接着这一帧，之后照常走，画面不会跳。
    func time(_ date: Date) -> Double {
        if let t = Self.frozenTime { return t }
        let d = date.timeIntervalSinceReferenceDate
        if let pausedAt {
            guard visible else { return pausedAt - pausedTotal }
            pausedTotal += max(0, d - pausedAt)
            self.pausedAt = nil
        }
        lastFrame = max(lastFrame, d)
        return d - pausedTotal
    }

    func setVisible(_ v: Bool) {
        guard v != visible else { return }
        if !v, pausedAt == nil {
            // 停在最后画出来的那一帧；还没画过就停在现在
            pausedAt = lastFrame > 0 ? lastFrame : Date.timeIntervalSinceReferenceDate
        }
        visible = v
        FrameMonitor.visibilityChanged(v, t: (pausedAt ?? lastFrame) - pausedTotal)
    }

    private func refreshPower() {
        let p = ProcessInfo.processInfo
        let on = Self.forceLowPower || p.isLowPowerModeEnabled
            || p.thermalState == .serious || p.thermalState == .critical
        if on != lowPower { lowPower = on }
    }
}

private struct ReduceMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 减少动态效果：装饰性的动画（光球、极光、扫光、彩纸、彗星弧）停下来，换页和卡片只做淡入淡出；
    /// 进度弧和音效照常。由根视图上的 ReduceMotionPolicy 决定。
    var reduceMotion: Bool {
        get { self[ReduceMotionKey.self] }
        set { self[ReduceMotionKey.self] = newValue }
    }
}

/// 决定要不要减少动态效果：在设置里打开“跟随系统”后，才看系统的“减少动态效果”（默认不跟随，保持完整动效）。
/// 调试变量 GLEAM_REDUCE_MOTION 优先。
struct ReduceMotionPolicy: ViewModifier {
    static let followSystemKey = "followSystemReduceMotion"
    @Environment(\.accessibilityReduceMotion) private var system
    @AppStorage(followSystemKey) private var followSystem = false

    func body(content: Content) -> some View {
        content.environment(\.reduceMotion, MotionClock.forcedReduceMotion ?? (followSystem && system))
    }
}

/// 垫在窗口内容后面的一个空 NSView：监听窗口能不能被看到，结果写进 MotionClock。
/// 不用 scenePhase：它在 macOS 上对隐藏、被挡住的窗口怎么变，没有确定的说法。
struct WindowVisibilityReader: NSViewRepresentable {
    let clock: MotionClock

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.clock = clock
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        weak var clock: MotionClock?
        private var screensAsleep = false
        private var sessionActive = true
        private var subscribed = false
        /// 系统报告过“窗口看得见”。在锁屏时启动（或一启动就被挡住）的话，visible 位一直不置，也不会有遮挡通知，
        /// 这时如果把“没有 visible 位”当成看不见，界面会一直冻着。所以要先见过一次 visible，之后才按遮挡判断；
        /// 在那之前只看隐藏、最小化、屏幕睡眠这些信号。
        private var occlusionReported = false
        /// 窗口显示过。显示过又不在屏幕上，就是被关掉了。
        private var shown = false

        fileprivate static weak var current: ReaderView?
        private var release: DispatchWorkItem?
        private var clicks: Any?
        private var showing: NSKeyValueObservation?

        fileprivate func holdStill(_ seconds: Double) {
            // 扫描自己结束时，用户可能正拖着窗口：手还按着就不动它
            guard let window, NSEvent.pressedMouseButtons == 0 else { return }
            guard !WindowCalm.aims(NSEvent.mouseLocation, at: window.frame) else { return letGo() }
            release?.cancel()
            if window.isMovable { window.isMovable = false }
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.letGo() } }
            release = w
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
        }

        /// 窗口又能拖了。
        fileprivate func letGo() {
            release?.cancel()
            release = nil
            if let window, !window.isMovable { window.isMovable = true }
        }

        private static let windowNotes: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            // 下面两个只是保险：万一漏了哪个通知，窗口一被点到前台就重新算一遍。
            NSWindow.didBecomeKeyNotification,
            // 有了菜单栏仪表，关掉窗口应用还在；SwiftUI 会留着关掉的窗口和里面的视图，不停下来光球会一直转
            NSWindow.willCloseNotification,
        ]
        private static let appNotes: [Notification.Name] = [
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSApplication.didBecomeActiveNotification,
        ]
        // 屏幕睡眠、切换用户时窗口的遮挡状态不一定会变，单独听一下。
        private static let workspaceNotes: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]

        override func viewWillMove(toWindow new: NSWindow?) {
            super.viewWillMove(toWindow: new)
            guard new !== window else { return }
            // 离开的那个窗口不能停在拖不动的样子
            letGo()
            if let clicks { NSEvent.removeMonitor(clicks) }
            clicks = nil
            showing = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let nc = NotificationCenter.default
            for name in Self.windowNotes { nc.removeObserver(self, name: name, object: nil) }
            if let window {
                TestMode.sendToBack(window)
                Self.current = self
                for name in Self.windowNotes {
                    nc.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
                }
                // 关掉以后再打开，窗口不一定成为当前窗口，遮挡通知也不一定来（锁着屏的时候就没有），光球会一直冻着：
                // 所以在不在屏幕上另外直接看着
                showing = window.observe(\.isVisible) { [weak self] _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } }
                }
                // 按下鼠标要先放开窗口，再把这一下交给窗口：从空白处拖动时，窗口看的是这一刻能不能动
                if clicks == nil {
                    clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                        MainActor.assumeIsolated { if e.window === self?.window { self?.letGo() } }
                        return e
                    }
                }
                if !subscribed {
                    subscribed = true
                    for name in Self.appNotes {
                        nc.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
                    }
                    nc.addObserver(self, selector: #selector(scrolled(_:)), name: NSScrollView.didLiveScrollNotification, object: nil)
                    let ws = NSWorkspace.shared.notificationCenter
                    for name in Self.workspaceNotes {
                        ws.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
                    }
                }
                Metronome.shared.attach(to: self)
                FrameMonitor.shared.attach(to: self)
            }
            update()
        }

        // 只用来监听，不接收任何鼠标事件（不能挡住窗口背景拖动和下面的控件）。
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func scrolled(_ note: Notification) {
            if let v = note.object as? NSView, v.window != nil, v.window === window { holdStill(0.3) }
        }

        @objc private func changed(_ note: Notification) {
            switch note.name {
            case NSWorkspace.screensDidSleepNotification: screensAsleep = true
            case NSWorkspace.screensDidWakeNotification: screensAsleep = false
            case NSWorkspace.sessionDidResignActiveNotification: sessionActive = false
            case NSWorkspace.sessionDidBecomeActiveNotification: sessionActive = true
            case NSWindow.willCloseNotification:
                letGo()
                // 这时窗口还算开着，等它真的关掉再算
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.update() } }
                return
            default: break
            }
            update()
        }

        /// 每次都从头算，不依赖通知的先后顺序。拿不到窗口时当作看得见：宁可多画几帧，也不能把界面冻住。
        private func update() {
            guard let window else {
                clock?.setVisible(true)
                return
            }
            if window.isVisible { shown = true }
            let closed = shown && !window.isVisible && !window.isMiniaturized
            let state = window.occlusionState
            if state.contains(.visible) { occlusionReported = true }
            // 后台测试时窗口本来就被挡着，照常画，才量得到帧率；隐藏和最小化仍然会停。
            let covered = occlusionReported && !state.contains(.visible) && !TestMode.on
            let visible = !covered && !closed && !window.isMiniaturized && !NSApp.isHidden && !screensAsleep && sessionActive
            clock?.setVisible(visible)
        }
    }
}

/// 版面大动的这一小会儿（换页、打开一个工程、卡片一张张出来、列表在滚），主窗口先不能拖。
/// 能拖的窗口，AppKit 每次布局都要把整页（包括滚动区里看不见的）每个形状的轮廓收集一遍，算出标题栏那一条哪里能拖，
/// 占主线程两到四成；停下来再算一次就够了。
///
/// 重影文件比对时会一直续，所以不能让人觉得窗口粘住了：指针移到标题栏那一条上，或者按下了鼠标，就马上放开。
/// 滚动不用各页自己来说：窗口里哪个滚动区在滚，ReaderView 都会听到。
enum WindowCalm {
    @MainActor
    static func hold(_ seconds: Double = 0.7) { WindowVisibilityReader.ReaderView.current?.holdStill(seconds) }

    /// 马上放开。
    @MainActor
    static func release() { WindowVisibilityReader.ReaderView.current?.letGo() }

    /// 标题栏那一条有多高：红绿灯按钮和页面标题上方的空白。
    static let strip: CGFloat = 46

    /// 指针（屏幕坐标）是不是在窗口的标题栏那一条上：多半是正要拖窗口。
    static func aims(_ pointer: CGPoint, at window: CGRect) -> Bool {
        window.contains(pointer) && pointer.y > window.maxY - strip
    }
}

/// macOS 27 的 SwiftUI 里，窗口上只要有一个 ScrollView，它就会在每一帧的末尾要一段空闲时间，提前建快滚到的行。
/// 要空闲时间会让 AppKit 在同一帧里再提交一次，整个窗口跟着再排一遍版：动画在播的时候，每一帧的活都干了两遍，
/// 光球里滚动的数字这类图层一帧画两次，第二次还要停下来等屏幕把上一次用完。
/// 量过（同一个程序轮流开关，各三轮）：换页后 0.6 秒里主线程的活少一到三成，掉帧的时间少一半左右；
/// 快速滚动三千行、五千张卡片，关掉以后没有变慢。
///
/// 这是 SwiftUI 自己的一个开关，没有写在文档里。只登记在这个进程的默认值里，不写进磁盘，也不影响别的应用；
/// 以后的系统不认它了，就和没登记一样。selftest:frames 会数每一帧排了几遍。
enum ScrollPrefetch {
    static let key = "EnableScrollPrefetch"
    /// 要赶在第一个 ScrollView 之前。
    static func turnOff() { UserDefaults.standard.register(defaults: [key: false]) }
}

/// 调试用：设置环境变量 GLEAM_FPS_LOG 后，在标准错误里打印：
/// - 每秒一行 `fps 120  max_gap 8.3 ms  hitches 0 | orb 30 aurora 10 shine 0 confetti 0 ring 0 atlas 0 dust 0`。
///   竖线前是主线程跟不跟得上屏幕刷新（显示链接挂在窗口上，跟着窗口所在的屏幕走）；
///   竖线后是这一秒里各个动画实际更新了几次（shine 是按钮扫光开始了几次，ring 是清理进度弧画出了几个不同的值，
///   atlas 是空间星图的变形过渡画了几帧，dust 是星尘粒子）。
/// - 界面阶段或页面一变就打印一行 `mark phase=results`；
///   每次掉帧（单帧间隔超过 1.6 倍刷新周期）立刻打印一行 `hitch 41.7 ms  +0.018 s after phase=results`，
///   时间是这一帧离上一个 mark 多久。
/// - 每次切换之后打印一行 `cost 21.3 ms / 0.1 s  140 ms / 0.6 s  after …`：切换后这段时间里主线程真正在算的毫秒数。
///   不受别的程序抢 CPU 影响，机器忙的时候拿它比较改动前后，比看掉帧可靠。
/// - 窗口可见性变化时打印 `visible false`，恢复后第一帧打印光球时间跳了多少。
/// - 光球里的数字每变一次打印一行 `live freed 40593`（found 已找到、selected 待清理、freed 已释放）。
///   一次扫描里的 found、一次清理里的 freed 只增不减。
/// - 第一帧上屏时打印 `first_frame ms=…`（离进程启动多久）；启动时的预热打印 `prewarm ms=…`。
/// - 每次查磁盘空间打印 `disk_query main=false ms=3.1`；查应用名和图标打印 `lookup … main=false`。
/// - 设了 GLEAM_SFX_LOG 时（不需要 GLEAM_FPS_LOG）打印画面的打点，见 `hit(_:due:)`。
/// 只看每秒那一行时用 `grep '^fps'`。量 CPU 时不要设这个变量：显示链接自己也要每秒醒来上百次。
final class FrameMonitor: NSObject {
    static let enabled = ProcessInfo.processInfo.environment["GLEAM_FPS_LOG"] != nil
    static let shared = FrameMonitor()

    enum Driver: Int, CaseIterable {
        case orb, aurora, shine, confetti, ring
        /// 空间星图：变形过渡实际画了几帧；星尘粒子。
        case atlas, dust
    }

    // 计数可能来自渲染线程（形状的 path(in:)），用锁保护。
    private static let lock = NSLock()
    private static var counts = [Int](repeating: 0, count: Driver.allCases.count)
    private static var lastDates = [Date?](repeating: nil, count: Driver.allCases.count)
    private static var lastRing = -1.0
    private static var lastOrbT = 0.0
    private static var resumePending = false

    private var link: CADisplayLink?
    private var timer: Timer?
    private var last: CFTimeInterval = 0
    /// 上一帧时主线程一共用了多少 CPU 时间（毫秒）。
    private var lastCPU = 0.0
    /// 上一个 mark 之前最后一帧时的 lastCPU；这次切换花了多少还没打印时才有值。
    private var markCPU: Double?
    private var switchCPU: Double?
    private var frames = 0
    private var maxGap: CFTimeInterval = 0
    private var hitches = 0
    private var markLabel = "launch"
    private var markTime = CACurrentMediaTime()
    /// 状态已经改了、正在等下一帧的打点：名字、计划时刻、改状态的时刻。
    private var pendingHits: [(name: String, due: Double, changed: Double)] = []

    /// 时间轴出了一帧就记一次；父视图重算导致的重复求值（日期没变）不算。没有日期的（关键帧动画）每次都算。
    static func count(_ driver: Driver, _ date: Date? = nil, t: Double? = nil) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        if let date {
            if lastDates[driver.rawValue] == date { return }
            lastDates[driver.rawValue] = date
        }
        counts[driver.rawValue] += 1
        if driver == .orb, let t {
            if resumePending {
                resumePending = false
                write(String(format: "resume  orb t jump %+.1f ms\n", (t - lastOrbT) * 1000))
            }
            lastOrbT = t
        }
    }

    /// 清理进度弧这一帧画到哪里：只数不同的值。
    static func ring(_ end: Double) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        if end != lastRing {
            lastRing = end
            counts[Driver.ring.rawValue] += 1
        }
    }

    @MainActor
    static func mark(_ label: @autoclosure () -> String) {
        guard enabled else { return }
        let label = label()
        shared.markLabel = label
        shared.markTime = CACurrentMediaTime()
        (shared.markCPU, shared.switchCPU) = (shared.lastCPU, nil)
        write("mark \(label)\n")
    }

    /// 其他调试行，比如磁盘查询、应用名和图标查询花了多久、是不是在主线程上做的。任何线程都能调。
    static func note(_ line: @autoclosure () -> String) {
        guard enabled else { return }
        write(line() + "\n")
    }

    /// GLEAM_SFX_LOG：在改动画状态的同一轮里调用，打印一行 `hit gulp t=… changed=… due_ms=…`。
    /// t 是改动之后开始的第一个显示帧的上屏时刻（显示链接给的 targetTimestamp），不是改状态的时刻，和音效日志同一个时钟；
    /// due_ms 是改状态的时刻比计划晚了多少（没有计划就是 0）。
    @MainActor
    static func hit(_ name: String, due: Double? = nil) {
        guard Sound.logging else { return }
        let now = CACurrentMediaTime()
        shared.pendingHits.append((name, due ?? now, now))
    }

    @MainActor
    static func visibilityChanged(_ visible: Bool, t: Double) {
        guard enabled else { return }
        write(String(format: "visible %@  t %.3f\n", visible ? "true" : "false", t))
        if visible {
            // 显示链接停过一阵：别把这段空白当成卡顿。
            shared.last = 0
            lock.lock()
            resumePending = true
            lock.unlock()
        }
    }

    /// 显示链接挂在窗口里的视图上（而不是 NSScreen.main）：窗口换了屏幕也跟着走。
    @MainActor
    func attach(to view: NSView) {
        guard Self.enabled || Sound.logging else { return }
        link?.invalidate()
        let l = view.displayLink(target: self, selector: #selector(frame(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        last = 0
        if Self.enabled, timer == nil {
            // 每秒的汇总用定时器打印：显示链接停了（窗口看不见）也照样有一行。
            let t = Timer(timeInterval: 1, target: self, selector: #selector(report), userInfo: nil, repeats: true)
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    @objc private func frame(_ l: CADisplayLink) {
        // 只认改动之后才开始的那一帧：主线程忙时，这个回调可能是补发的、属于改动之前就开始的一帧
        pendingHits.removeAll { h in
            guard l.timestamp >= h.changed else { return false }
            Self.write(String(format: "hit %@ t=%.6f changed=%.6f due_ms=%.2f\n",
                              h.name, l.targetTimestamp, h.changed, (h.changed - h.due) * 1000))
            return true
        }
        guard Self.enabled else { return }
        if frames == 0, last == 0, markLabel == "launch", let ms = Self.sinceProcessStart() {
            Self.write(String(format: "first_frame ms=%.0f\n", ms))
        }
        let t = l.timestamp
        let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6
        defer { lastCPU = cpu }
        if let base = markCPU {
            let since = CACurrentMediaTime() - markTime
            if since > 0.1, switchCPU == nil { switchCPU = cpu - base }
            if since > 0.6, let first = switchCPU {
                Self.write(String(format: "cost %.1f ms / 0.1 s  %.0f ms / 0.6 s  after %@\n", first, cpu - base, markLabel))
                markCPU = nil
            }
        }
        if last > 0 {
            let gap = t - last
            maxGap = max(maxGap, gap)
            // 掉了至少一帧（间隔超过 1.6 倍刷新周期，120 Hz 时是 13.3 毫秒）就算一次卡顿，立刻打印出来
            if gap > l.duration * 1.6 {
                hitches += 1
                Self.write(String(format: "hitch %5.1f ms  +%.3f s after %@\n", gap * 1000, t - markTime, markLabel))
            }
        }
        last = t
        frames += 1
    }

    @objc private func report() {
        Self.lock.lock()
        let c = Self.counts
        Self.counts = [Int](repeating: 0, count: Driver.allCases.count)
        Self.lock.unlock()
        Self.write(String(format: "fps %3d  max_gap %5.1f ms  hitches %d | orb %d aurora %d shine %d confetti %d ring %d atlas %d dust %d\n",
                          frames, maxGap * 1000, hitches, c[0], c[1], c[2], c[3], c[4], c[5], c[6]))
        frames = 0; maxGap = 0; hitches = 0
    }

    /// 进程启动到现在多少毫秒。
    private static func sinceProcessStart() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return (Date().timeIntervalSince1970 - Double(start.tv_sec) - Double(start.tv_usec) / 1e6) * 1000
    }

    private static func write(_ s: String) {
        FileHandle.standardError.write(Data(s.utf8))
    }
}

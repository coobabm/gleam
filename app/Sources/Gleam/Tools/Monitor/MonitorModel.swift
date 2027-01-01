import AppKit
import IOKit.ps
import Observation
import SwiftUI

// 菜单栏仪表的主线程这一半：开关、菜单栏上的图、面板的读数，以及采样器该快、该慢还是该停。

/// 每份读数来时直接被叫到的东西：图层视图、检查面板还在不在的探头。
@MainActor
protocol MonitorTickSink: AnyObject {
    func monitorTick(_ m: MonitorModel)
}

@MainActor
@Observable
final class MonitorModel {
    // MARK: 菜单栏

    /// 要不要出现在菜单栏里（设置里的开关）。测试模式下永远是 false：不能在别人的菜单栏上冒出来。
    private(set) var inserted = false
    private(set) var style = MonitorLabelStyle.icon
    private(set) var label = LabelSnapshot()
    private(set) var labelImage: NSImage

    // MARK: 面板

    // 拆开放，每张卡片只读自己那一份文字；文字没变就不通知，那张卡片这一秒什么都不用做。
    // 会动的弧、柱子、曲线不走 SwiftUI：它们登记在 sinks 里，每份读数直接推给图层（见 MonitorLayers.swift）。

    private(set) var panelOpen = false
    /// 每打开一次加 1：光球弹一下。
    private(set) var openTick = 0
    private(set) var cpuCard = GaugeDisplay()
    private(set) var memoryCard = GaugeDisplay()
    private(set) var diskCard = GaugeDisplay()
    private(set) var batteryCard = GaugeDisplay()
    private(set) var netCard = NetDisplay()
    /// nil 表示还没算出来。
    private(set) var top: [MonitorProcess]?
    private(set) var headline = MonitorHeadline(title: "看一眼这台 Mac", detail: "正在读取", tone: .normal)
    /// 最近一份完整的读数，给图层用；界面不观察它。
    @ObservationIgnored private(set) var sample = MonitorSample()
    /// 第几份读数，和这次打开面板后的第几份（头两份从零扫上来：内存马上有，CPU 要等 0.35 秒）。
    @ObservationIgnored private(set) var tick = 0
    @ObservationIgnored private(set) var samplesSinceOpen = 0
    /// 头几份读数已经到齐：这之后颜色和那句话再变才做过渡，之前直接换，不闪上一次的样子。
    var settled: Bool { samplesSinceOpen > 3 }
    @ObservationIgnored private let sinks = NSHashTable<AnyObject>.weakObjects()
    /// 这台 Mac 有没有电池：没有就不留那张卡片的位置。只有截图用的假读数会改它。
    var hasBattery: Bool

    // MARK: 内部

    @ObservationIgnored private weak var cleaner: CleanerModel?
    @ObservationIgnored private weak var tools: ToolsModel?
    @ObservationIgnored private var sampler: SystemSampler!
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var pressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var powerSource: CFRunLoopSource?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var mode = SystemSampler.Mode.off
    @ObservationIgnored private var asleep: Set<String> = []
    /// 自检和截图时当作开着（测试模式下 inserted 永远是 false）。
    @ObservationIgnored var testing = false { didSet { refreshMode() } }
    /// 截图用的假读数：设了就不听采样器的。
    @ObservationIgnored var fixture = false
    /// 测试时数一数：收到几份读数、画了几次菜单栏图。
    @ObservationIgnored private(set) var samples = 0
    @ObservationIgnored private(set) var labelDraws = 0
    @ObservationIgnored private let shade = MenuBarShade()
    /// 手上这张图是照多深的菜单栏画的（平时是模板图，不用管）。
    @ObservationIgnored private var labelDark: Bool?

    init() {
        labelImage = MonitorLabelImage.image(LabelSnapshot())
        hasBattery = SystemSampler.readBattery() != nil
        sampler = SystemSampler(onSample: { [weak self] in self?.receive($0) },
                                onLabel: { [weak self] in self?.setLabel($0) })
        // 告急的时候换了壁纸，菜单栏的深浅变了：照新的重画
        shade.onChange = { [weak self] in self.map { $0.setLabel($0.label) } }
        observeSettings()
        observeSleep()
        readSettings()
    }

    /// GleamApp 在窗口出现时调用一次：给面板里的按钮找到要去的地方。
    func attach(model: CleanerModel, tools: ToolsModel) {
        cleaner = model
        self.tools = tools
        MonitorLifecycle.isBusy = { [weak model, weak tools] in model?.phase == .cleaning || tools?.trash.busy == true }
        MonitorLifecycle.start()
        MonitorHarness.start(self)
    }

    // MARK: 开关

    /// 设置里的开关、按住 ⌘ 把光球拖出菜单栏、面板菜单里的「从菜单栏移除」，都走这里。
    func setInserted(_ on: Bool) {
        guard !TestMode.on else { return }
        // 系统在场景更新时也会用原来的值写回来，不变就不写
        if UserDefaults.standard.bool(forKey: MonitorLifecycle.key) != on {
            UserDefaults.standard.set(on, forKey: MonitorLifecycle.key)
        }
        apply(on: on, style: style)
    }

    func setStyle(_ s: MonitorLabelStyle) {
        if !TestMode.on { UserDefaults.standard.set(s.rawValue, forKey: MonitorLabelStyle.key) }
        apply(on: inserted, style: s)
    }

    private func observeSettings() {
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.readSettings() }
        })
    }

    private func readSettings() {
        guard !TestMode.on else { return }
        apply(on: UserDefaults.standard.bool(forKey: MonitorLifecycle.key), style: .saved)
    }

    private func apply(on: Bool, style s: MonitorLabelStyle) {
        let removed = inserted && !on
        if inserted != on { inserted = on }
        if style != s {
            style = s
            // 换了样式先画一张空的，采样器马上会送来真的数字
            setLabel(LabelSnapshot.make(s, MonitorSample()))
        }
        refreshMode()
        if removed { MonitorLifecycle.menuBarRemoved() }
    }

    // MARK: 采样的快慢

    /// 面板真的出现或消失（MonitorWindowReader 报告的，不是猜的）。
    func setPanelOpen(_ open: Bool) {
        guard open != panelOpen else { return }
        panelOpen = open
        if open {
            openTick += 1
            samplesSinceOpen = 0
            // 上次看到的数字已经过时：仪表归零，等第一份读数一到就扫上去。那一分钟的曲线留着
            // 顶上那句话和背景颜色不动，不然每次打开都会先闪一下「一切正常」
            if !fixture { show(MonitorSample(time: sample.time, history: sample.history), headline: headline) }
        }
        refreshMode()
        FrameMonitor.note("monitor panel=\(open)")
    }

    private func refreshMode() {
        let on = inserted || testing
        let m: SystemSampler.Mode = !on || fixture ? .off : panelOpen ? .panel(style) : style == .icon ? .off : .label(style)
        watchPressure(on && !fixture)
        guard m != mode else { return }
        mode = m
        watchBattery(panelOpen && m != .off)
        // 没有窗口的应用会被系统打瞌睡（App Nap），定时器一拖就是十几秒，菜单栏的数字会停住
        if m != .off, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "菜单栏仪表正在显示数字")
        } else if m == .off, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        let s = sampler!
        Task { await s.setMode(m) }
    }

    /// 只显示光球时不采样，内存告急由系统来通知，光球照样会变色。
    private func watchPressure(_ on: Bool) {
        if on, pressure == nil {
            let p = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
            p.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.style == .icon else { return }
                    self.setLabel(LabelSnapshot.make(.icon, MonitorSample(memory: SystemSampler.readMemory())))
                }
            }
            p.resume()
            pressure = p
        } else if !on, let p = pressure {
            p.cancel()
            pressure = nil
        }
    }

    /// 电池：插拔电源、电量变了，系统会来通知，不轮询。
    private func watchBattery(_ on: Bool) {
        if on, hasBattery, powerSource == nil {
            let me = Unmanaged.passUnretained(self).toOpaque()
            guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                let m = Unmanaged<MonitorModel>.fromOpaque(ctx).takeUnretainedValue()
                MainActor.assumeIsolated {
                    let s = m.sampler!
                    Task { await s.batteryChanged() }
                }
            }, me)?.takeRetainedValue() else { return }
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            powerSource = src
        } else if !on, let src = powerSource {
            CFRunLoopSourceInvalidate(src)
            powerSource = nil
        }
    }

    /// 睡眠、屏幕关掉、切到别的用户：没人在看，停下。
    private func observeSleep() {
        let nc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ why: String, _ down: Bool) {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if down { self.asleep.insert(why) } else { self.asleep.remove(why) }
                    let p = !self.asleep.isEmpty, s = self.sampler!
                    Task { await s.setPaused(p) }
                }
            })
        }
        on(NSWorkspace.willSleepNotification, "sleep", true)
        on(NSWorkspace.didWakeNotification, "sleep", false)
        on(NSWorkspace.screensDidSleepNotification, "screen", true)
        on(NSWorkspace.screensDidWakeNotification, "screen", false)
        on(NSWorkspace.sessionDidResignActiveNotification, "session", true)
        on(NSWorkspace.sessionDidBecomeActiveNotification, "session", false)
    }

    // MARK: 读数

    func receive(_ s: MonitorSample, uptime: Double = SystemSampler.uptime()) {
        // 面板刚关上，路上还有一份：不要了
        guard panelOpen else { return }
        samples += 1
        samplesSinceOpen += 1
        tick += 1
        // 磁盘要问系统几毫秒，第一次打开时会晚一点到：到之前不急着说「一切正常」
        show(s, headline: s.disk == nil && !settled ? headline : .make(s, uptime: uptime))
    }

    private func show(_ s: MonitorSample, headline h: MonitorHeadline) {
        sample = s
        // 没变的不赋值：赋一次就会让那张卡片重算一次
        func set<T: Equatable>(_ k: ReferenceWritableKeyPath<MonitorModel, T>, _ v: T) {
            if self[keyPath: k] != v { self[keyPath: k] = v }
        }
        set(\.cpuCard, .make(.cpu, s))
        set(\.memoryCard, .make(.memory, s))
        set(\.diskCard, .make(.disk, s))
        set(\.batteryCard, .make(.battery, s))
        set(\.netCard, .make(s.net))
        set(\.top, s.top)
        set(\.headline, h)
        for case let v as MonitorTickSink in sinks.allObjects { v.monitorTick(self) }
    }

    /// 图层视图登记自己，马上拿到现在的读数，之后每份都会推过来。
    func addSink(_ v: MonitorTickSink) {
        sinks.add(v)
        v.monitorTick(self)
    }

    func setLabel(_ l: LabelSnapshot) {
        let dark = l.tone == .normal ? nil : shade.isDark
        guard l != label || dark != labelDark else { return }
        label = l
        labelDark = dark
        labelImage = MonitorLabelImage.image(l, dark: dark)
        labelDraws += 1
    }

    // MARK: 按钮

    /// 「打开 Gleam」和「空间星图」：把主窗口找回来，顺便换到那一页。
    func openGleam(_ page: ToolPage? = nil, _ openWindow: OpenWindowAction) {
        Sound.play(.click, volume: 0.7)
        // 「移到废纸篓？」表单开着时不换页：表单挂在当前页上
        if let page, let cleaner, tools?.trash.pending == nil, cleaner.selection != .tool(page) {
            withAnimation(.hit) { cleaner.selection = .tool(page) }
        }
        guard !TestMode.skips("打开主窗口 \(page?.rawValue ?? "")") else { return }
        MonitorLifecycle.showInDock()
        openWindow(id: "main")
        NSApp.activate()
    }

    func openActivityMonitor() {
        Sound.play(.click, volume: 0.7)
        guard !TestMode.skips("打开活动监视器"),
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    func quit() {
        guard !TestMode.skips("退出") else { return }
        NSApp.terminate(nil)
    }
}

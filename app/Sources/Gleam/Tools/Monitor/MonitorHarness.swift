import AppKit
import SwiftUI

// 菜单栏仪表的自动演示和自检。只在测试模式（TestMode.on）下起作用：
// 不往菜单栏放任何东西，面板画在一个普通的后台窗口里（垫在所有窗口后面，不接收鼠标，不抢焦点）。
//
// 环境变量 GLEAM_MONITOR_AUTOPILOT，步骤用逗号分隔，每步开始时在标准错误打印 `monitor <步骤>`：
// - `panel` / `close`：打开、关掉面板窗口；`labels`：把五种菜单栏样式各画一遍，深色浅色底各一行，方便截图；
// - `label:<icon|cpu|memory|network|disk>`：换菜单栏样式，并当作菜单栏仪表开着；
// - `fixture:<calm|busy|warning|critical|nobattery>`：面板显示假读数（配合截图）；`live`：回到真读数；
// - `key:<return|esc|cmd+2>`：往面板窗口送一次按键；
// - `closemain`：关掉主窗口（要先有别的窗口开着，不然应用会退出）；
// - `selftest`：换算、环形缓冲、网卡选择、文案的自检；`bench`：量每种读数要几微秒；
// - `report`：打印收到几份读数、画了几次菜单栏图、现在的读数；`wait:<秒>`。

@MainActor
final class MonitorHarness {
    private let monitor: MonitorModel
    private var panel: NSWindow?
    private var labels: NSWindow?
    private weak var main: NSWindow?

    init(_ m: MonitorModel) { monitor = m }

    /// 正在跑的演示；窗口和它一起留着，直到外面的脚本结束这个进程。
    private static var running: MonitorHarness?

    static func start(_ monitor: MonitorModel) {
        guard TestMode.on, running == nil, let plan = ProcessInfo.processInfo.environment["GLEAM_MONITOR_AUTOPILOT"] else { return }
        let h = MonitorHarness(monitor)
        running = h
        // 单独的任务：主窗口关掉（closemain）时，挂在它上面的 .task 会被取消，演示不能跟着停
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            for step in plan.split(separator: ",").map(String.init) {
                log("monitor \(step)")
                let parts = step.split(separator: ":").map(String.init)
                await h.perform(parts[0], parts.count > 1 ? parts[1] : nil)
            }
            log("monitor done")
        }
    }

    nonisolated static func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    private func perform(_ step: String, _ arg: String?) async {
        switch step {
        case "wait":
            try? await Task.sleep(for: .seconds(arg.flatMap(Double.init) ?? 1))
        case "panel":
            monitor.testing = true
            if panel == nil { panel = Self.window(MonitorPanel(monitor: monitor), at: NSPoint(x: 80, y: 120)) }
            panel?.orderBack(nil)
            Self.log("monitor window panel \(panel?.windowNumber ?? 0)")
        case "close":
            panel?.orderOut(nil)
            panel = nil
        case "label":
            monitor.testing = true
            monitor.setStyle(arg.flatMap(MonitorLabelStyle.init) ?? .icon)
        case "labels":
            labels = Self.window(LabelGallery(), at: NSPoint(x: 460, y: 120))
            labels?.orderBack(nil)
            Self.log("monitor window labels \(labels?.windowNumber ?? 0)")
        case "livelabel":
            // 真的那张菜单栏图，放在普通窗口里跟着读数重画：量「只有菜单栏数字在动」时的 CPU
            labels = Self.window(MonitorLabel(monitor: monitor).padding(8).background(.white), at: NSPoint(x: 460, y: 120))
            labels?.orderBack(nil)
        case "fixture":
            monitor.fixture = true
            monitor.testing = true
            let s = Self.fixture(arg ?? "calm")
            monitor.hasBattery = s.battery != nil
            monitor.receive(s, uptime: 39 * 86400)
        case "live":
            monitor.fixture = false
            monitor.testing = true
        case "key":
            // 直接送进面板窗口，不经过系统，也不需要它在前台
            let keys: [String: (String, UInt16, NSEvent.ModifierFlags)] = ["return": ("\r", 36, []), "esc": ("\u{1b}", 53, []),
                                                                           "cmd+2": ("2", 19, .command)]
            guard let panel, let k = keys[arg ?? ""],
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: k.2, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil, characters: k.0,
                                           charactersIgnoringModifiers: k.0, isARepeat: false, keyCode: k.1) else { break }
            let used = panel.performKeyEquivalent(with: e)
            if !used { panel.sendEvent(e) }
            Self.log("monitor key \(arg ?? "") used=\(used)")
        case "closemain":
            for w in NSApp.windows where w !== panel && w !== labels && w.styleMask.contains(.titled) {
                main = w
                w.close()
            }
        case "selftest":
            await Task.detached(priority: .utility) { MonitorSelfTest.run() }.value
        case "bench":
            await Task.detached(priority: .utility) { MonitorSelfTest.bench() }.value
        case "report":
            Self.log("monitor samples=\(monitor.samples) label_draws=\(monitor.labelDraws) label=\(monitor.label.lines) open=\(monitor.panelOpen)")
            if let main {
                Self.log("monitor main window visible=\(main.isVisible) occlusion_visible=\(main.occlusionState.contains(.visible)) has_content=\(main.contentView?.subviews.isEmpty == false)")
            }
            let m = monitor.sample
            Self.log("monitor cpu=\(m.cpu.map { "\($0.total) cores \($0.cores.count)" } ?? "nil") mem=\(m.memory.map { "\($0.fraction) \($0.pressure) used \($0.used >> 20) MiB" } ?? "nil")")
            Self.log("monitor disk=\(m.disk.map { "\($0.free)/\($0.total)" } ?? "nil") bat=\(m.battery.map { "\($0.level) \($0.state)" } ?? "nil") net=\(m.net.map { "\(Int($0.down))/\(Int($0.up))" } ?? "nil")")
            Self.log("monitor top=\((m.top ?? []).map { "\($0.name) \($0.shareText) x\($0.count)" }) headline=\(monitor.headline.title)｜\(monitor.headline.detail)")
        default:
            Self.log("monitor 不认识的步骤 \(step)")
        }
    }

    private static func window<V: View>(_ v: V, at p: NSPoint) -> NSWindow {
        let host = NSHostingView(rootView: v)
        host.setFrameSize(host.fittingSize)
        let w = NSWindow(contentRect: NSRect(origin: p, size: host.fittingSize), styleMask: [.borderless],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.contentView = host
        TestMode.sendToBack(w)
        return w
    }

    // MARK: 假读数

    nonisolated static func fixture(_ kind: String) -> MonitorSample {
        let t = 10_000.0
        var s = MonitorSample(time: t)
        func wave(_ i: Double, _ k: Double) -> Double { 0.5 + 0.28 * sin(i / 5 * k) + 0.16 * sin(i / 2.1 * k + 1) }
        let hot = kind == "critical" || kind == "busy"
        for i in 0..<60 {
            let at = t - Double(59 - i), x = Double(i)
            s.history.cpu.append(min(1, (hot ? 0.45 : 0.1) + (hot ? 0.6 : 0.24) * wave(x, 1)), at: at)
            s.history.memory.append((kind == "critical" ? 0.86 : kind == "warning" ? 0.74 : 0.55) + 0.03 * wave(x, 0.5), at: at)
            s.history.disk.append((kind == "critical" ? 9.4e9 : 212e9) - x * (kind == "calm" ? 1e6 : 14e6), at: at)
            s.history.battery.append(kind == "critical" ? 0.08 : kind == "warning" ? 0.18 : 0.86, at: at)
            s.history.down.append(4.2e6 * pow(wave(x, 1.3), 2), at: at)
            s.history.up.append(9e5 * pow(wave(x + 9, 1.7), 2), at: at)
        }
        let c = s.history.cpu.last ?? 0
        s.cpu = CPUReading(total: c, user: c * 0.8, system: c * 0.2, cores: (0..<12).map { min(1, c * (0.4 + 1.2 * wave(Double($0) * 3, 1))) })
        let gib: UInt64 = 1 << 30
        let used = UInt64((s.history.memory.last ?? 0) * 64 * Double(gib))
        s.memory = MemoryReading(used: used, total: 64 * gib, app: used / 2, wired: used / 6, compressed: used / 3, swapUsed: gib / 2,
                                 pressure: kind == "critical" ? .critical : kind == "warning" ? .warning : .normal)
        s.disk = DiskReading(free: Int64(s.history.disk.last ?? 0), total: 994_662_584_320)
        if kind != "nobattery" {
            s.battery = BatteryReading(level: s.history.battery.last ?? 0, state: kind == "calm" ? .charging : .battery,
                                       minutes: kind == "calm" ? 38 : kind == "critical" ? 14 : 222)
        }
        s.net = NetReading(down: s.history.down.last ?? 0, up: s.history.up.last ?? 0)
        s.top = [MonitorProcess(id: "/System/Applications/Music.app", name: "音乐", share: c * 0.42, count: 3, iconPath: "/System/Applications/Music.app"),
                 MonitorProcess(id: "/usr/bin/swift-frontend", name: "swift-frontend", share: c * 0.21, count: 6, iconPath: nil),
                 MonitorProcess(id: "/System/Applications/Notes.app", name: "备忘录", share: c * 0.05, count: 1, iconPath: "/System/Applications/Notes.app")]
        return s
    }
}

/// 五种菜单栏样式并排画在深色、浅色的底上（只给测试截图用）。
private struct LabelGallery: View {
    var body: some View {
        VStack(spacing: 0) {
            // 每种深浅四排：平时、偏高、紧张，最后一排是「紧张，但不知道菜单栏的深浅」
            ForEach([ColorScheme.dark, .light], id: \.self) { scheme in
                ForEach(0..<4) { i in
                    HStack(spacing: 18) {
                        ForEach(MonitorLabelStyle.allCases, id: \.self) { style in
                            Image(nsImage: MonitorLabelImage.image(snapshot(style, [.normal, .warning, .critical, .critical][i]), dark: i == 3 ? nil : scheme == .dark))
                        }
                    }
                    .foregroundStyle(scheme == .dark ? .white : .black)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.92))
                    .environment(\.colorScheme, scheme)
                }
            }
        }
        .fixedSize()
    }

    private func snapshot(_ style: MonitorLabelStyle, _ tone: MonitorTone) -> LabelSnapshot {
        var s = MonitorHarness.fixture("calm")
        s.disk = DiskReading(free: 212_400_000_000, total: 994_662_584_320)
        var l = LabelSnapshot.make(style, s)
        l.tone = tone
        return l
    }
}

// MARK: - 自检

enum MonitorSelfTest {
    static func run() {
        var ok = 0, bad = 0
        func check(_ name: String, _ pass: Bool) {
            if pass { ok += 1 } else { bad += 1; MonitorHarness.log("monitor FAIL \(name)") }
        }
        func near(_ a: Double?, _ b: Double, _ e: Double = 1e-6) -> Bool { a.map { abs($0 - b) < e } ?? false }

        // CPU：差值换算成百分比，含 32 位回绕
        let a = [CoreTicks(user: 100, system: 50, idle: 850), CoreTicks(user: .max - 9, system: 0, idle: 0)]
        let b = [CoreTicks(user: 120, system: 60, idle: 920), CoreTicks(user: 40, system: 0, idle: 50)]
        let c = MonitorMath.cpu(from: a, to: b)
        check("cpu cores", near(c?.cores.first, 0.3) && near(c?.cores.last, 0.5))
        check("cpu total", near(c?.total, 0.4) && near(c?.user, 0.35) && near(c?.system, 0.05))
        check("cpu no time", MonitorMath.cpu(from: a, to: a) == nil)
        check("cpu core count changed", MonitorMath.cpu(from: a, to: [b[0]]) == nil)
        check("cpu nice counts as use", near(MonitorMath.cpu(from: [CoreTicks()], to: [CoreTicks(idle: 50, nice: 50)])?.total, 0.5))

        // 网速：64 位计数，超过 4 GB 不回绕
        let big: UInt64 = 5 << 32
        check("rate 64-bit", near(MonitorMath.rate(from: big, to: big + 2_000_000, seconds: 2), 1_000_000))
        check("rate across 4 GB", near(MonitorMath.rate(from: UInt64(UInt32.max) - 10, to: UInt64(UInt32.max) + 990, seconds: 1), 1000))
        check("rate backwards", MonitorMath.rate(from: 100, to: 50, seconds: 1) == nil)
        check("rate impossible", MonitorMath.rate(from: 0, to: 1 << 50, seconds: 1) == nil)
        check("rate zero time", MonitorMath.rate(from: 0, to: 10, seconds: 0) == nil)
        check("vpn uses physical", !NetWatcher.isPhysical("utun4") && !NetWatcher.isPhysical("awdl0")
              && !NetWatcher.isPhysical("bridge0") && !NetWatcher.isPhysical("lo0") && NetWatcher.isPhysical("en0"))

        // 磁盘：上次的答案加上剩余块数的变化
        check("disk follow", MonitorMath.freeSpace(asked: 100, blocksThen: 80, blocksNow: 65, total: 1000) == 85)
        check("disk clamp", MonitorMath.freeSpace(asked: 10, blocksThen: 80, blocksNow: 0, total: 1000) == 0
              && MonitorMath.freeSpace(asked: 990, blocksThen: 0, blocksNow: 80, total: 1000) == 1000)
        check("disk level", DiskReading(free: 9_000_000_000, total: 994_000_000_000).level == .critical
              && DiskReading(free: 40_000_000_000, total: 994_000_000_000).level == .warning
              && DiskReading(free: 90_000_000_000, total: 2_000_000_000_000).level == .normal
              && DiskReading(free: 100_000_000_000, total: 250_000_000_000).level == .normal)
        check("disk level sticks", DiskReading(free: 31_000_000_000, total: 994_000_000_000, was: .critical).level == .critical
              && DiskReading(free: 31_000_000_000, total: 994_000_000_000).level == .warning
              && DiskReading(free: 34_000_000_000, total: 994_000_000_000, was: .critical).level == .warning)

        // 环形缓冲
        var s = MonitorSeries()
        check("series empty", s.points(now: 0).isEmpty && s.last == nil)
        for i in 0..<300 { s.append(Double(i), at: Double(i)) }
        let p = s.points(now: 299)
        check("series wraps", s.count == MonitorSeries.capacity && s.last == 299)
        check("series window", p.count == 61 && p.first?.age == 60 && p.first?.value == 239 && p.last?.age == 0)
        check("series order", zip(p, p.dropFirst()).allSatisfy { $0.age > $1.age && $0.value < $1.value })
        check("series later", s.points(now: 1000).isEmpty)

        // 进程归属
        func owner(_ x: String) -> String { MonitorMath.owner(ofExecutable: x).id }
        check("helper to app", owner("/Applications/Google Chrome.app/Contents/Frameworks/G.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/x")
              == "/Applications/Google Chrome.app")
        check("xcode tool is not Xcode", owner("/Applications/Xcode.app/Contents/Developer/Toolchains/X.xctoolchain/usr/bin/swift-frontend").hasSuffix("/swift-frontend"))
        check("simulator inside xcode", owner("/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator")
              == "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app")
        check("xcode itself", owner("/Applications/Xcode.app/Contents/MacOS/Xcode") == "/Applications/Xcode.app")
        check("tool name", MonitorMath.toolName("/opt/homebrew/bin/node") == "node")
        check("versioned tool", MonitorMath.toolName("/Users/x/.local/share/claude/versions/2.1.0") == "claude")
        check("version dir + tool", MonitorMath.toolName("/opt/homebrew/Cellar/uv/0.9.1/bin/uv") == "uv")

        func guarded(_ x: String) -> Bool { MonitorMath.isGuarded(x, home: "/Users/x") }
        check("guarded folders", guarded("/Users/x/Downloads/A.app") && guarded("/Users/x/Documents/b/A.app")
              && guarded("/Volumes/Disk/A.app") && guarded("/Users/x/Library/Mobile Documents/A.app"))
        check("open folders", !guarded("/Applications/A.app") && !guarded("/Users/x/Applications/A.app")
              && !guarded("/Users/x/DownloadsOld/A.app") && !guarded("/Users/xy/Downloads/A.app"))

        // 文案
        check("memory binary", MonitorFormat.memory(64 << 30) == "64 GB" && MonitorFormat.memory(3 << 29) == "1.5 GB"
              && MonitorFormat.memory(512 << 20) == "512 MB")
        check("rate text", MonitorFormat.rateText(300) == "0 KB/s" && MonitorFormat.rateText(34_400) == "34 KB/s"
              && MonitorFormat.rateText(999_600) == "1.0 MB/s" && MonitorFormat.rateText(1_240_000) == "1.2 MB/s"
              && MonitorFormat.rateText(9_960_000) == "10 MB/s" && MonitorFormat.rateText(112_000_000) == "112 MB/s")
        check("duration", MonitorFormat.duration(minutes: 80) == "1 小时 20 分" && MonitorFormat.duration(minutes: 120) == "2 小时"
              && MonitorFormat.duration(minutes: 9) == "9 分钟")

        // 顶上那句话：最要紧的先说
        check("headline calm", MonitorHeadline.make(MonitorHarness.fixture("calm"), uptime: 39 * 86400)
              == MonitorHeadline(title: "一切正常", detail: "已经开机 39 天", tone: .normal))
        check("headline busy says why", MonitorHeadline.make(MonitorHarness.fixture("busy"), uptime: 39 * 86400).detail.hasPrefix("CPU 用了 ")
            && MonitorHeadline.make(MonitorHarness.fixture("busy"), uptime: 39 * 86400).detail.hasSuffix("音乐 占得最多"))
        check("headline critical first", MonitorHeadline.make(MonitorHarness.fixture("critical"), uptime: 0).title == "内存很紧张")
        check("headline warning", MonitorHeadline.make(MonitorHarness.fixture("warning"), uptime: 0).tone == .warning)

        // 菜单栏文字
        var m = MonitorSample()
        m.cpu = CPUReading(total: 0.1249, user: 0.1, system: 0.0249, cores: [])
        check("label cpu", LabelSnapshot.make(.cpu, m).lines == ["CPU 12%"])
        let before = LabelSnapshot.make(.cpu, m)
        m.cpu?.total = 0.1201
        check("label same when rounded same", LabelSnapshot.make(.cpu, m) == before)
        check("label icon empty", LabelSnapshot.make(.icon, m).lines.isEmpty)
        m.net = NetReading(down: 1_240_000, up: 34_400)
        check("label net", LabelSnapshot.make(.network, m).lines == ["↑ 34 KB/s", "↓ 1.2 MB/s"])
        m.disk = DiskReading(free: 25_900_000_000, total: 994_000_000_000)
        check("label disk", LabelSnapshot.make(.disk, m).lines == ["可用 25 GB"] && LabelSnapshot.make(.disk, m).tone == .critical)
        let widths = ["CPU 1%", "CPU 47%", "CPU 100%"].map { t -> CGFloat in
            MonitorLabelImage.image(LabelSnapshot(lines: [t], widest: ["CPU 100%"])).size.width
        }
        check("label width fixed", Set(widths).count == 1)

        // 真机读数：范围合理
        var meter = CPUMeter()
        check("live cpu primes", meter.read(SystemSampler.now()) == nil)
        Thread.sleep(forTimeInterval: 0.3)
        let live = meter.read(SystemSampler.now())
        check("live cpu", (0...1).contains(live?.total ?? -1) && live?.cores.count == ProcessInfo.processInfo.processorCount)
        let mem = SystemSampler.readMemory()
        check("live memory", mem.map { $0.used > $0.total / 20 && $0.used <= $0.total } ?? false)
        let ask = DiskMeter.ask()
        check("live disk", ask.map { $0.total > 0 && $0.available <= $0.total && $0.blocks <= $0.total } ?? false)
        // 没联网的机器上也读得到计数（网卡在，只是不动）
        check("live net counters", NetMeter.counters(NetWatcher.pick(primary: nil)) != nil)
        check("settings key", MonitorLifecycle.key == "menuBarMonitor" && !MonitorLifecycle.keepsAppAlive)
        var pm = ProcMeter()
        check("live procs prime", pm.sample(now: SystemSampler.now()) == nil)
        MonitorHarness.log("monitor selftest ok=\(ok) fail=\(bad)")
    }

    static func bench() {
        func med(_ name: String, _ n: Int = 200, _ f: () -> Void) {
            var a: [Double] = []
            for _ in 0..<n {
                let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                f()
                a.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1000)
            }
            a.sort()
            MonitorHarness.log(String(format: "monitor bench %@ median=%.1f us p95=%.1f us", name, a[n / 2], a[n * 95 / 100]))
        }
        med("cpu") { _ = CPUMeter.ticks() }
        med("memory+swap+pressure") { _ = SystemSampler.readMemory() }
        let ifs = NetWatcher.pick(primary: "en0")
        med("net one interface") { _ = NetMeter.counters(ifs) }
        med("battery") { _ = SystemSampler.readBattery() }
        med("statfs") { _ = DiskMeter.blocks() }
        med("disk ask", 20) { _ = DiskMeter.ask() }
        var p = ProcMeter()
        var t = SystemSampler.now()
        _ = p.sample(now: t)
        // 要留一点间隔才有差值可算；睡觉的时间不计入
        var a: [Double] = []
        for _ in 0..<30 {
            Thread.sleep(forTimeInterval: 0.02)
            t += 1
            let from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            _ = p.sample(now: t)
            a.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - from) / 1000)
        }
        a.sort()
        MonitorHarness.log(String(format: "monitor bench processes median=%.1f us p95=%.1f us", a[15], a[28]))
        med("label image", 100) {
            let img = MonitorLabelImage.image(LabelSnapshot(lines: ["CPU 12%"], widest: ["CPU 100%"]))
            _ = img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }
}

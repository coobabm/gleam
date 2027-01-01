import Darwin
import Foundation
import IOKit.ps
import SystemConfiguration

// 菜单栏仪表的采样器。只读系统，不改任何东西，数据不离开本机。
//
// 省电的办法：
// - 只有一个定时器，跑在 utility 队列上，留 15% 的余量让系统合并唤醒；
// - 面板打开时每秒一次；面板关着、菜单栏要显示数字时每 2 秒一次，而且只读那一个数字；只显示图标时定时器根本不存在；
// - 面板关着时，只有显示出来的数字真的变了才打扰主线程；
// - 电池和换网络靠系统通知，不轮询；「系统能腾出多少空间」要几毫秒，一分钟才问一次。
//
// 实测（M2 Max，macOS 27，见 MonitorHarness 的 bench）：CPU、内存、网速、磁盘加起来约 10 微秒，进程排行约 2 毫秒（每 2 秒一次）。

actor SystemSampler {
    enum Mode: Equatable, Sendable {
        /// 什么也不做。
        case off
        /// 面板关着，菜单栏显示一个数字。
        case label(MonitorLabelStyle)
        /// 面板开着（同时照顾菜单栏的数字）。
        case panel(MonitorLabelStyle)
    }

    nonisolated private let queue = DispatchSerialQueue(label: "dev.gleam.monitor", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// 面板的一份读数，主线程上调用。
    private let onSample: @MainActor @Sendable (MonitorSample) -> Void
    /// 菜单栏的数字变了，主线程上调用。
    private let onLabel: @MainActor @Sendable (LabelSnapshot) -> Void

    private var mode: Mode = .off
    private var timer: DispatchSourceTimer?
    private var paused = false
    private var ticks = 0

    private var cpu = CPUMeter()
    private var net = NetMeter()
    private var disk = DiskMeter()
    private var procs = ProcMeter()
    private var battery: BatteryReading?
    private var sample = MonitorSample()
    private var lastLabel: LabelSnapshot?
    private var lastProcs = 0.0
    private var asking = false

    init(onSample: @escaping @MainActor @Sendable (MonitorSample) -> Void,
         onLabel: @escaping @MainActor @Sendable (LabelSnapshot) -> Void) {
        self.onSample = onSample
        self.onLabel = onLabel
    }

    // MARK: 开关

    func setMode(_ m: Mode) {
        guard m != mode else { return }
        let was = mode
        mode = m
        if case .label(let s) = m, s == .icon { mode = .off }
        lastLabel = nil
        if case .panel = was {} else if isPanel {
            // 重新打开：上次看到的 CPU、网速、排行都过时了，先空着，不当成现在的
            procs = ProcMeter()
            lastProcs = 0
            sample.top = nil
            sample.net = nil
            if !cpu.primed(Self.now()) { sample.cpu = nil }
        }
        restart()
    }

    /// 睡眠、锁屏、屏幕关掉时停下；醒来后第一次只记基准，不拿睡前的计数去减。
    func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if !p { cpu = CPUMeter(); net.reset(); procs = ProcMeter() }
        restart()
    }

    /// 电源插拔、电量变化（系统通知）。
    func batteryChanged() {
        guard mode != .off, !paused else { return }
        battery = Self.readBattery()
    }

    private func restart() {
        timer?.cancel()
        timer = nil
        guard mode != .off, !paused else {
            net.stopWatching()
            return
        }
        net.watch(on: queue)
        ticks = 0
        let open = isPanel
        let period = open ? 1.0 : 2.0
        // 从没采过样时，先记一次基准，0.35 秒后就能算出第一份 CPU 和网速，不让人等满一秒
        let fresh = !cpu.primed(Self.now())
        tick()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + (fresh ? 0.35 : period), repeating: period,
                   leeway: .milliseconds(Int(period * 150)))
        t.setEventHandler { [weak self] in
            self?.assumeIsolated { $0.tick() }
        }
        t.resume()
        timer = t
    }

    private var isPanel: Bool { if case .panel = mode { return true } else { return false } }

    // MARK: 采样

    private func tick() {
        let now = Self.now()
        ticks += 1
        switch mode {
        case .off:
            return
        case .label(let style):
            sampleLabelOnly(style, now)
            sendLabel(style)
        case .panel(let style):
            sampleAll(now)
            sendLabel(style)
            let s = sample
            let f = onSample
            DispatchQueue.main.async { MainActor.assumeIsolated { f(s) } }
        }
    }

    /// 只读菜单栏要的那一项（外加内存压力：它决定图标的颜色，读一次约 1 微秒）。
    private func sampleLabelOnly(_ style: MonitorLabelStyle, _ now: Double) {
        sample.time = now
        sample.memory = Self.readMemory()
        switch style {
        case .icon: break
        case .cpu: readCPU(now)
        case .memory: if let m = sample.memory { sample.history.memory.append(m.fraction, at: now) }
        case .network: readNet(now)
        case .disk: readDisk(now)
        }
    }

    private func sampleAll(_ now: Double) {
        sample.time = now
        readCPU(now)
        readNet(now)
        readDisk(now)
        sample.memory = Self.readMemory()
        if let m = sample.memory { sample.history.memory.append(m.fraction, at: now) }
        if battery == nil || ticks == 1 { battery = Self.readBattery() }
        sample.battery = battery
        if let b = battery { sample.history.battery.append(b.level, at: now) }
        // 进程排行要看遍所有自己的进程（约 0.6 毫秒），每 2 秒一次；排名也不会每秒跳来跳去
        if lastProcs == 0 || sample.top == nil || now - lastProcs > 1.7 {
            if let t = procs.sample(now: now) { sample.top = t }
            lastProcs = now
        }
    }

    private func readCPU(_ now: Double) {
        guard let c = cpu.read(now) else { return }
        sample.cpu = c
        sample.history.cpu.append(c.total, at: now)
    }

    private func readNet(_ now: Double) {
        guard let n = net.read(now) else { return }
        sample.net = n
        sample.history.down.append(n.down, at: now)
        sample.history.up.append(n.up, at: now)
    }

    private func readDisk(_ now: Double) {
        if let d = disk.read(was: sample.disk?.level ?? .normal) {
            sample.disk = d
            sample.history.disk.append(Double(d.free), at: now)
        }
        guard !asking, disk.asked == nil || now - disk.askedAt > 60 else { return }
        // 「系统能腾出多少」要问另一个进程，忙的时候会等：放到别的线程问，问到了再接上
        asking = true
        Task.detached(priority: .utility) { [weak self] in
            let a = DiskMeter.ask()
            await self?.diskAnswered(a)
        }
    }

    private func diskAnswered(_ a: DiskMeter.Answer?) {
        asking = false
        let first = disk.asked == nil
        disk.askedAt = Self.now()
        if let a { disk.asked = a }
        // 第一次问到时马上显示，不等下一拍
        guard first, a != nil, mode != .off, !paused, let d = disk.read(was: sample.disk?.level ?? .normal) else { return }
        sample.disk = d
        switch mode {
        case .panel(let style):
            sendLabel(style)
            let s = sample
            let f = onSample
            DispatchQueue.main.async { MainActor.assumeIsolated { f(s) } }
        case .label(let style): sendLabel(style)
        case .off: break
        }
    }

    private func sendLabel(_ style: MonitorLabelStyle) {
        let l = LabelSnapshot.make(style, sample)
        guard l != lastLabel else { return }
        lastLabel = l
        let f = onLabel
        DispatchQueue.main.async { MainActor.assumeIsolated { f(l) } }
    }

    // MARK: 读系统

    /// 秒，睡眠时也走。
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    // mach_host_self() 每调用一次都会多占一个端口引用，只取一次
    fileprivate static let host = mach_host_self()
    private static let physicalMemory = ProcessInfo.processInfo.physicalMemory

    static func readMemory() -> MemoryReading? {
        var s = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(host, HOST_VM_INFO64, $0, &n) }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_kernel_page_size)
        // 口径和活动监视器一致：应用内存 = 匿名页 - 可清除页；已用 = 应用 + 联动 + 压缩后占的
        let internalPages = UInt64(s.internal_page_count), purgeable = UInt64(s.purgeable_count)
        let app = (internalPages > purgeable ? internalPages - purgeable : 0) * page
        let wired = UInt64(s.wire_count) * page
        let compressed = UInt64(s.compressor_page_count) * page
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return MemoryReading(used: min(app + wired + compressed, physicalMemory), total: physicalMemory, app: app,
                             wired: wired, compressed: compressed, swapUsed: swap.xsu_used, pressure: readPressure())
    }

    static func readPressure() -> MemoryPressure {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        return MemoryPressure(rawValue: Int(level)) ?? .normal
    }

    static func readBattery() -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let onAC = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let charged = d[kIOPSIsChargedKey] as? Bool ?? false
            let key = charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
            let minutes = (d[key] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let state: BatteryReading.State = !onAC ? .battery : charging ? .charging : charged ? .full : .plugged
            return BatteryReading(level: Double(now) / Double(max), state: state,
                                  minutes: state == .battery || state == .charging ? minutes : nil)
        }
        return nil
    }

    /// 开机多久（秒，算上睡眠）。
    static func uptime() -> Double {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else {
            return ProcessInfo.processInfo.systemUptime
        }
        return max(0, Date().timeIntervalSince1970 - Double(boot.tv_sec))
    }
}

// MARK: - CPU

struct CPUMeter {
    /// 隔得太久的基准不能用：减出来是这么长时间的平均，不是现在的占用。
    static let maxAge = 5.0
    private var last: (ticks: [CoreTicks], at: Double)?

    /// 手里有没有还能用的基准。
    func primed(_ now: Double) -> Bool { last.map { now - $0.at <= Self.maxAge } ?? false }

    /// 和上一次比；第一次只记基准，返回 nil。
    mutating func read(_ now: Double) -> CPUReading? {
        guard let t = Self.ticks() else { return nil }
        defer { last = (t, now) }
        guard primed(now), let l = last else { return nil }
        return MonitorMath.cpu(from: l.ticks, to: t)
    }

    static func ticks() -> [CoreTicks]? {
        var cores: natural_t = 0
        var info: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        guard host_processor_info(SystemSampler.host, PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count) == KERN_SUCCESS,
              let info else { return nil }
        // 这块内存是内核替我们申请的，每次都要还回去
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(count) * MemoryLayout<integer_t>.stride))
        }
        let states = Int(CPU_STATE_MAX)
        guard Int(count) >= Int(cores) * states else { return nil }
        return (0..<Int(cores)).map { c in
            func v(_ s: Int32) -> UInt32 { UInt32(bitPattern: info[c * states + Int(s)]) }
            return CoreTicks(user: v(CPU_STATE_USER), system: v(CPU_STATE_SYSTEM), idle: v(CPU_STATE_IDLE),
                             nice: v(CPU_STATE_NICE))
        }
    }
}

// MARK: - 网络

/// 每张网卡的累计字节数从 sysctl net.link.generic（IFMIB_IFDATA）读，和 netstat -ib 一字节不差。
/// 不用 NET_RT_IFLIST2：它的字段虽然是 64 位，macOS 27 上给普通应用的值却截到了 32 位（实测同一刻 netstat 是 616 GB，
/// 它是 1.97 GB），下载到 4 GB 就回绕，和 getifaddrs 一样；而且一次 24 微秒，这里不到 1 微秒。
/// 只数真正在走流量的物理网卡：把所有接口加起来的话，走 VPN 的流量会在隧道和网卡上各算一次。
struct NetMeter {
    private var last: (rx: UInt64, tx: UInt64, at: Double, ifs: Set<UInt32>)?
    private var watcher: NetWatcher?

    mutating func reset() { last = nil }

    mutating func watch(on queue: DispatchQueue) {
        if watcher == nil { watcher = NetWatcher(queue: queue) }
    }

    mutating func stopWatching() {
        watcher = nil
        last = nil
    }

    mutating func read(_ now: Double) -> NetReading? {
        let ifs = watcher?.interfaces ?? NetWatcher.pick(primary: nil)
        guard !ifs.isEmpty, let c = Self.counters(ifs) else {
            last = nil
            return NetReading(down: 0, up: 0) // 没有联网
        }
        defer { last = (c.rx, c.tx, now, ifs) }
        // 换了网卡，两边的计数不是一回事，这次只记基准
        guard let l = last, l.ifs == ifs, now - l.at <= CPUMeter.maxAge,
              let d = MonitorMath.rate(from: l.rx, to: c.rx, seconds: now - l.at),
              let u = MonitorMath.rate(from: l.tx, to: c.tx, seconds: now - l.at) else { return nil }
        return NetReading(down: d, up: u)
    }

    static func counters(_ ifs: Set<UInt32>) -> (rx: UInt64, tx: UInt64)? {
        var rx: UInt64 = 0, tx: UInt64 = 0, found = false
        for i in ifs {
            var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(i), IFDATA_GENERAL]
            var d = ifmibdata()
            var size = MemoryLayout<ifmibdata>.size
            guard sysctl(&mib, 6, &d, &size, nil, 0) == 0 else { continue }
            rx &+= d.ifmd_data.ifi_ibytes
            tx &+= d.ifmd_data.ifi_obytes
            found = true
        }
        return found ? (rx, tx) : nil
    }
}

/// 盯着「现在走哪张网卡」：系统换网络时来通知，不轮询。
final class NetWatcher: @unchecked Sendable {
    // 只在采样器的队列上读写（通知也投递到同一条队列）
    private(set) var interfaces: Set<UInt32> = []
    private var store: SCDynamicStore?

    init(queue: DispatchQueue) {
        var ctx = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil,
                                        release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "dev.gleam.monitor" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<NetWatcher>.fromOpaque(info).takeUnretainedValue().refresh()
        }, &ctx)
        if let store {
            SCDynamicStoreSetNotificationKeys(store, Self.globalKeys as CFArray,
                                              ["State:/Network/Interface/(en|pdp_ip)[0-9]+/Link"] as CFArray)
            SCDynamicStoreSetDispatchQueue(store, queue)
        }
        refresh()
    }

    deinit { if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }

    private static let globalKeys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]

    private func refresh() {
        var primary: String?
        for k in Self.globalKeys where primary == nil {
            let v = store.flatMap { SCDynamicStoreCopyValue($0, k as CFString) } as? [String: Any]
            primary = v?["PrimaryInterface"] as? String
        }
        interfaces = Self.pick(primary: primary)
    }

    /// 主网卡是实体的就只数它；是隧道（VPN、代理的 TUN）就数底下所有接通的实体网卡。
    static func pick(primary: String?) -> Set<UInt32> {
        if let p = primary, isPhysical(p) {
            let i = if_nametoindex(p)
            return i > 0 ? [i] : []
        }
        var out: Set<UInt32> = []
        guard let list = if_nameindex() else { return out }
        defer { if_freenameindex(list) }
        var i = 0
        while list[i].if_index != 0, let n = list[i].if_name {
            if isPhysical(String(cString: n)) { out.insert(list[i].if_index) }
            i += 1
        }
        return out
    }

    static func isPhysical(_ name: String) -> Bool { name.hasPrefix("en") || name.hasPrefix("pdp_ip") }
}

// MARK: - 磁盘

struct DiskMeter {
    struct Answer: Sendable {
        /// 访达口径的可用空间（含可清除的部分）。
        var available: Int64
        var total: Int64
        /// 问的那一刻，文件系统自己报的剩余空间。
        var blocks: Int64
    }

    var asked: Answer?
    var askedAt = 0.0

    /// 约 1 微秒：上次的答案 + 那以后剩余块数的变化。
    func read(was: MonitorTone) -> DiskReading? {
        guard let a = asked, let now = Self.blocks() else { return nil }
        let free = MonitorMath.freeSpace(asked: a.available, blocksThen: a.blocks, blocksNow: now, total: a.total)
        return DiskReading(free: free, total: a.total, was: was)
    }

    static func blocks() -> Int64? {
        var s = statfs()
        guard statfs(NSHomeDirectory(), &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }

    /// 几毫秒，不要在主线程和采样队列上调用。
    static func ask() -> Answer? {
        let d = DiskInfo.current()
        guard d.total > 0, let b = blocks() else { return nil }
        return Answer(available: d.available, total: d.total, blocks: b)
    }
}

// MARK: - 进程

/// 自己的进程里谁最占 CPU：proc_pid_rusage 两次之间的差值，同一个应用的进程合在一起。只看，不操作。
struct ProcMeter {
    private struct Entry { var start: UInt64; var cpu: UInt64; var owner: Int32 }

    private var last: [pid_t: Entry] = [:]
    private var lastAt: Double?
    // 路径 → 归属只算一次；进程号会被重用，所以按路径记，不按进程号记
    private var owners: [(id: String, isApp: Bool)] = []
    private var ownerIndex: [String: Int32] = [:]
    private var names: [String: String] = [:]
    /// 每个归属最近几秒的平均占用，只用来决定谁上榜。
    private var recent: [Int32: Double] = [:]

    private static let nsPerTick: Double = {
        var t = mach_timebase_info()
        mach_timebase_info(&t)
        return t.denom > 0 ? Double(t.numer) / Double(t.denom) : 1
    }()
    private static let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
    private static let home = NSHomeDirectory()

    /// 第一次只记基准，返回 nil。
    mutating func sample(now: Double, limit: Int = 3) -> [MonitorProcess]? {
        var next: [pid_t: Entry] = [:]
        next.reserveCapacity(last.count + 64)
        var sums: [Int32: (cpu: UInt64, count: Int)] = [:]
        for pid in Self.pids() {
            guard let r = Self.usage(pid) else { continue }
            let old = last[pid].flatMap { $0.start == r.start ? $0 : nil }
            var e = Entry(start: r.start, cpu: r.cpu, owner: old?.owner ?? -1)
            // 新冒出来的进程没有上一次可比，下一次再算
            if let old, r.cpu > old.cpu {
                // 只有真的用了 CPU 的进程才去查路径
                if e.owner < 0 { e.owner = owner(of: pid) }
                if e.owner >= 0 {
                    let s = sums[e.owner] ?? (0, 0)
                    sums[e.owner] = (s.cpu + (r.cpu - old.cpu), s.count + 1)
                }
            }
            next[pid] = e
        }
        defer { last = next; lastAt = now }
        guard let lastAt, now - lastAt > 0.2 else { return nil }
        let whole = (now - lastAt) * 1e9 * Self.cores
        // 上榜看最近几秒的平均（recent），不然几个差不多忙的应用会一直互相挤下去；
        // 显示的是这 2 秒真正的占用，不然刚忙完的应用会比整机的 CPU 还高
        var all: [(owner: Int32, mean: Double, share: Double, count: Int)] = []
        let first = recent.isEmpty
        var means: [Int32: Double] = [:]
        for o in Set(sums.keys).union(recent.keys) {
            let share = Double(sums[o]?.cpu ?? 0) * Self.nsPerTick / whole
            let mean = first ? share : (recent[o] ?? 0) * 0.6 + share * 0.4
            // 不到整机 0.1% 的不列
            guard mean >= 0.001 else { continue }
            means[o] = mean
            // 刚才很忙、现在停了的，不留在榜上显示 0.0%
            guard share >= 0.0005 else { continue }
            all.append((o, mean, share, sums[o]?.count ?? 1))
        }
        recent = means
        all.sort { a, b in a.mean != b.mean ? a.mean > b.mean : a.owner < b.owner }
        all = all.prefix(limit).sorted { a, b in a.share != b.share ? a.share > b.share : a.mean > b.mean }
        return all.map { t in
            let o = owners[Int(t.owner)]
            return MonitorProcess(id: o.id, name: name(o), share: min(1, t.share), count: t.count,
                                  iconPath: o.isApp && !MonitorMath.isGuarded(o.id, home: Self.home) ? o.id : nil)
        }
    }

    private mutating func owner(of pid: pid_t) -> Int32 {
        var b = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &b, UInt32(b.count)) > 0 else { return -1 }
        let o = MonitorMath.owner(ofExecutable: String(cString: b))
        if let i = ownerIndex[o.id] { return i }
        let i = Int32(owners.count)
        owners.append(o)
        ownerIndex[o.id] = i
        return i
    }

    private mutating func name(_ o: (id: String, isApp: Bool)) -> String {
        if let n = names[o.id] { return n }
        var n = !o.isApp ? MonitorMath.toolName(o.id)
            : MonitorMath.isGuarded(o.id, home: Self.home) ? (o.id as NSString).lastPathComponent
            : FileManager.default.displayName(atPath: o.id)
        if n.hasSuffix(".app") { n = String(n.dropLast(4)) }
        names[o.id] = n
        return n
    }

    private static func pids() -> [pid_t] {
        let type = UInt32(PROC_UID_ONLY), uid = getuid()
        let bytes = proc_listpids(type, uid, nil, 0)
        guard bytes > 0 else { return [] }
        var a = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 32)
        let got = a.withUnsafeMutableBytes { proc_listpids(type, uid, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return a.prefix(Int(got) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// cpu 的单位是 mach 时钟（Apple 芯片上不是纳秒，用时要换算）。
    private static func usage(_ pid: pid_t) -> (start: UInt64, cpu: UInt64)? {
        var r = rusage_info_v2()
        let k = withUnsafeMutablePointer(to: &r) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return k == 0 ? (r.ri_proc_start_abstime, r.ri_user_time &+ r.ri_system_time) : nil
    }
}

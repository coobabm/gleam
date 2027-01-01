import Foundation

// 菜单栏仪表用到的读数类型、换算和环形缓冲。
// 全是纯值和纯函数，不读系统：读系统的在 SystemSampler.swift，这里的算法可以单独自检（MonitorHarness.swift）。

// MARK: - CPU

/// 一个核心的四种时钟计数（每秒约 100 格，32 位，会回绕）。
struct CoreTicks: Equatable, Sendable {
    var user: UInt32 = 0, system: UInt32 = 0, idle: UInt32 = 0, nice: UInt32 = 0
}

struct CPUReading: Equatable, Sendable {
    /// 整机占用，0…1（所有核心平均）。
    var total: Double
    var user: Double
    var system: Double
    /// 每个核心的占用，0…1。
    var cores: [Double]
}

// MARK: - 内存、磁盘、电池、网络

enum MemoryPressure: Int, Sendable {
    // 数值就是 kern.memorystatus_vm_pressure_level 的取值
    case normal = 1, warning = 2, critical = 4

    var title: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "紧张"
        }
    }
}

struct MemoryReading: Equatable, Sendable {
    var used: UInt64
    var total: UInt64
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64
    var swapUsed: UInt64
    var pressure: MemoryPressure

    /// 用掉的占多少，不是压力：压力看 pressure。
    var fraction: Double { total > 0 ? min(1, Double(used) / Double(total)) : 0 }
}

struct DiskReading: Equatable, Sendable {
    /// 可用空间（含系统需要时会自动腾出来的部分，和访达、总览页一致）。
    var free: Int64
    var total: Int64

    /// 够不够用。由 level(free:total:was:) 算好放进来。
    var level: MonitorTone

    init(free: Int64, total: Int64, was: MonitorTone = .normal) {
        self.free = free
        self.total = total
        level = Self.level(free: free, total: total, was: was)
    }

    var freeFraction: Double { total > 0 ? min(1, max(0, Double(free) / Double(total))) : 0 }

    /// 百分比和绝对值都看：1 TB 的盘剩 4% 还有 40 GB，不算告急。
    /// 正在下载、编译时可用空间一秒几百 MB 地来回跳，刚好在线上的话整块面板会忽红忽黄：
    /// 所以变差马上算，变好要多出一成才算。
    static func level(free: Int64, total: Int64, was: MonitorTone = .normal) -> MonitorTone {
        let f = Double(free), share = total > 0 ? f / Double(total) : 0
        func below(_ t: MonitorTone, _ s: Double, _ many: Double, _ few: Double) -> Bool {
            let k = was >= t ? 1.1 : 1.0
            return share < s * k && f < many * k || f < few * k
        }
        if below(.critical, 0.05, 30e9, 5e9) { return .critical }
        if below(.warning, 0.10, 60e9, 15e9) { return .warning }
        return .normal
    }
}

struct BatteryReading: Equatable, Sendable {
    enum State: Sendable { case charging, full, plugged, battery }
    /// 0…1
    var level: Double
    var state: State
    /// 充满或用完还要多少分钟；系统还没算出来时是 nil。
    var minutes: Int?

    var tone: MonitorTone {
        guard state == .battery else { return .normal }
        return level <= 0.1 ? .critical : level <= 0.2 ? .warning : .normal
    }
}

struct NetReading: Equatable, Sendable {
    /// 字节每秒
    var down: Double
    var up: Double
}

/// 占用 CPU 的一个应用（同一个 .app 里的所有进程合在一起）或一个命令行程序。
struct MonitorProcess: Identifiable, Equatable, Sendable {
    /// 应用包或可执行文件的路径。
    var id: String
    var name: String
    /// 占整机的比例，0…1，和 CPU 仪表是同一个口径。
    var share: Double
    var count: Int
    /// 可以去取图标的应用包路径；命令行程序，和放在受保护文件夹里的应用，是 nil。
    var iconPath: String?

    /// 显示用：不到 10% 留一位小数。
    var shareText: String { String(format: share < 0.0995 ? "%.1f%%" : "%.0f%%", share * 100) }
}

/// 轻松、偏高、告急：决定颜色。
enum MonitorTone: Int, Comparable, Sendable {
    case normal, warning, critical
    static func < (a: MonitorTone, b: MonitorTone) -> Bool { a.rawValue < b.rawValue }

    init(_ p: MemoryPressure) {
        switch p {
        case .normal: self = .normal
        case .warning: self = .warning
        case .critical: self = .critical
        }
    }
}

// MARK: - 换算

enum MonitorMath {
    /// 两次计数之间的 CPU 占用。核心数变了、或者时间没走，就返回 nil。
    static func cpu(from a: [CoreTicks], to b: [CoreTicks]) -> CPUReading? {
        guard !b.isEmpty, a.count == b.count else { return nil }
        var user = 0.0, system = 0.0, all = 0.0
        var cores: [Double] = []
        cores.reserveCapacity(b.count)
        for (p, c) in zip(a, b) {
            // 32 位计数会回绕：用回绕减法，差值仍然是对的
            let u = Double(c.user &- p.user) + Double(c.nice &- p.nice)
            let s = Double(c.system &- p.system)
            let t = u + s + Double(c.idle &- p.idle)
            user += u; system += s; all += t
            cores.append(t > 0 ? min(1, (u + s) / t) : 0)
        }
        guard all > 0 else { return nil }
        return CPUReading(total: min(1, (user + system) / all), user: user / all, system: system / all, cores: cores)
    }

    /// 超过 100 Gb/s 的速率不可能是真的（多半是换了网络，计数从头来过），丢掉这一次。
    static let maxRate = 12.5e9

    /// 两次累计字节数之间的速率。计数倒退、时间太短、快得不可能时返回 nil。
    static func rate(from a: UInt64, to b: UInt64, seconds: Double) -> Double? {
        guard b >= a, seconds > 0.05 else { return nil }
        let r = Double(b - a) / seconds
        return r <= maxRate ? r : nil
    }

    /// 可用空间 = 上次问系统时的答案 + 那以后磁盘剩余块数的变化。
    /// 「系统能腾出多少」每次要问几毫秒，一分钟才问一次；中间靠 statfs 的差值跟着走。
    static func freeSpace(asked: Int64, blocksThen: Int64, blocksNow: Int64, total: Int64) -> Int64 {
        min(max(0, asked + (blocksNow - blocksThen)), max(total, 0))
    }

    /// 进程路径归到哪个应用：取最外层的 .app，Chrome 的几十个 Helper 合成一行。
    /// Xcode 里带的命令行工具（clang、swift-frontend…）不算 Xcode，按程序名单独列。
    static func owner(ofExecutable path: String) -> (id: String, isApp: Bool) {
        var from = path.startIndex
        if let dev = path.range(of: ".app/Contents/Developer/") { from = dev.upperBound }
        if let r = path.range(of: ".app/", range: from..<path.endIndex) {
            return (String(path[..<path.index(before: r.upperBound)]), true)
        }
        return (path, false)
    }

    /// 这个位置受系统隐私保护：去读里面应用的名字和图标，系统会弹出「想访问下载文件夹」。
    /// 看一眼仪表不该弹这种框，所以不读，只用路径里的名字和一个通用图标。
    static func isGuarded(_ path: String, home: String) -> Bool {
        if path.hasPrefix("/Volumes/") || path.hasPrefix("/Network/") { return true }
        guard path.hasPrefix(home + "/") else { return false }
        let rest = path.dropFirst(home.count + 1)
        return ["Desktop/", "Documents/", "Downloads/", "Library/Mobile Documents/", "Library/CloudStorage/",
                "Library/Containers/", "Library/Group Containers/"].contains { rest.hasPrefix($0) }
    }

    /// 命令行程序显示的名字：一般就是文件名；文件名是版本号（…/claude/versions/2.1.0）时往上找一个像名字的目录。
    static func toolName(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard let last = parts.last else { return path }
        let skip: Set<String> = ["versions", "bin", "libexec", "current", "releases", "dist"]
        func isVersion(_ s: String) -> Bool { (s.first == "v" ? s.dropFirst().first : s.first)?.isNumber ?? true }
        if !isVersion(last) { return last }
        return parts.dropLast().last { !isVersion($0) && !skip.contains($0) } ?? last
    }
}

// MARK: - 最近一分钟的曲线

/// 环形缓冲：最多 120 个点，每个点带时间。面板关着的时候没有采样，中间就留空，不拿直线假装连续。
struct MonitorSeries: Equatable, Sendable {
    static let capacity = 120
    private var times = [Double](repeating: 0, count: capacity)
    private var values = [Float](repeating: 0, count: capacity)
    private var head = 0
    private(set) var count = 0

    var last: Double? { count > 0 ? Double(values[(head + Self.capacity - 1) % Self.capacity]) : nil }

    mutating func append(_ v: Double, at t: Double) {
        times[head] = t
        values[head] = Float(v)
        head = (head + 1) % Self.capacity
        count = min(count + 1, Self.capacity)
    }

    /// 从旧到新，只要 now 之前 window 秒以内的点；x 是离现在几秒（≥0）。
    func points(now: Double, window: Double = 60) -> [(age: Double, value: Double)] {
        var out: [(Double, Double)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let k = (head - count + i + Self.capacity * 2) % Self.capacity
            let age = now - times[k]
            if age >= 0, age <= window { out.append((age, Double(values[k]))) }
        }
        return out
    }
}

struct MonitorHistory: Equatable, Sendable {
    var cpu = MonitorSeries()
    var memory = MonitorSeries()
    var disk = MonitorSeries()
    var battery = MonitorSeries()
    var down = MonitorSeries()
    var up = MonitorSeries()
}

/// 面板打开时每秒交给界面的一整份读数。
struct MonitorSample: Equatable, Sendable {
    /// 采样时刻（秒，睡眠时也走）。
    var time: Double = 0
    var cpu: CPUReading?
    var memory: MemoryReading?
    var disk: DiskReading?
    /// 没有电池的 Mac 是 nil。
    var battery: BatteryReading?
    var net: NetReading?
    /// nil 表示还没算出来（要两次采样才有差值）。
    var top: [MonitorProcess]?
    var history = MonitorHistory()
}

/// 面板里每一条曲线、每一个仪表对应的读数。
enum MonitorMetric: Sendable { case cpu, memory, disk, battery, down, up }

/// 曲线的纵轴。
enum SparkRange: Equatable, Sendable {
    /// 0…1
    case unit
    /// 按这一分钟里的最大最小值放大，但至少覆盖 minimum 那么宽：几 KB 的抖动不该画成过山车。
    case auto(minimum: Double)
    /// 从 0 起，顶到这个值。
    case zeroTo(Double)
}

extension MonitorSample {
    /// 仪表的弧要扫到哪里；还没读到（或不是仪表）时是 nil。
    func fraction(_ m: MonitorMetric) -> Double? {
        switch m {
        case .cpu: return cpu?.total
        case .memory: return memory?.fraction
        case .disk: return disk?.freeFraction
        case .battery: return battery?.level
        case .down, .up: return nil
        }
    }

    func tone(_ m: MonitorMetric) -> MonitorTone {
        switch m {
        case .cpu, .down, .up: return .normal
        case .memory: return memory.map { MonitorTone($0.pressure) } ?? .normal
        case .disk: return disk?.level ?? .normal
        case .battery: return battery?.tone ?? .normal
        }
    }

    func series(_ m: MonitorMetric) -> MonitorSeries {
        switch m {
        case .cpu: return history.cpu
        case .memory: return history.memory
        case .disk: return history.disk
        case .battery: return history.battery
        case .down: return history.down
        case .up: return history.up
        }
    }

    func range(_ m: MonitorMetric) -> SparkRange {
        switch m {
        case .cpu, .memory, .battery: return .unit
        case .disk: return .auto(minimum: 200_000_000)
        case .down, .up:
            // 上下行用同一个刻度，高低才能比；至少 100 KB/s，安静时不把几个字节放大成波浪
            let all = history.down.points(now: time) + history.up.points(now: time)
            return .zeroTo(all.reduce(100_000) { max($0, $1.value) })
        }
    }

    /// 这一分钟里磁盘变了多少：正在下载、编译、清倒废纸篓时一眼看得到。变化不到 50 MB 就不说。
    var diskChange: String? {
        let p = history.disk.points(now: time)
        guard let a = p.first, let b = p.last, a.age > 5, abs(b.value - a.value) >= 50_000_000 else { return nil }
        let t = Bytes.format(Int64(abs(b.value - a.value)))
        return b.value < a.value ? "刚用掉 \(t)" : "刚腾出 \(t)"
    }
}

// MARK: - 文案

/// 一张仪表卡片上的文字。和上一次相等，那张卡片就完全不用重算。
struct GaugeDisplay: Equatable, Sendable {
    var percent: Int?
    var first = "–"
    var second = ""
    var tone = MonitorTone.normal
    var help = ""
    var spoken = "正在读取"

    static func make(_ m: MonitorMetric, _ s: MonitorSample) -> GaugeDisplay {
        var d = GaugeDisplay(percent: s.fraction(m).map(MonitorFormat.percent), tone: s.tone(m))
        switch m {
        case .cpu:
            guard let c = s.cpu else { break }
            let split = "应用 \(MonitorFormat.percent(c.user))%，系统 \(MonitorFormat.percent(c.system))%"
            d.help = split + "；小柱子是每个核心"
            d.spoken = "\(MonitorFormat.percent(c.total))%，" + split
        case .memory:
            guard let r = s.memory else { break }
            let f = MonitorFormat.memory
            d.first = "压力\(r.pressure.title)" // 百分数是用了多少，不是压力，要写明白
            d.second = "已用 " + f(r.used)
            d.help = "应用 \(f(r.app))，联动 \(f(r.wired))，压缩 \(f(r.compressed))，交换 \(f(r.swapUsed))；共 \(f(r.total))"
            d.spoken = "已用 \(f(r.used))，共 \(f(r.total))，压力\(r.pressure.title)"
        case .disk:
            guard let r = s.disk else { break }
            d.first = Bytes.format(r.free)
            d.second = s.diskChange ?? "共 " + Bytes.format(r.total)
            d.help = "可用 \(d.first)，含系统需要时会自动腾出的部分；共 \(Bytes.format(r.total))"
            d.spoken = "可用 \(d.first)，共 \(Bytes.format(r.total))"
        case .battery:
            guard let r = s.battery else { break }
            (d.first, d.second) = MonitorFormat.batteryDetail(r)
            d.spoken = "\(MonitorFormat.percent(r.level))%，\(d.first)，\(d.second)"
        case .down, .up: break
        }
        return d
    }
}

struct NetDisplay: Equatable, Sendable {
    var down = "–", downUnit = ""
    var up = "–", upUnit = ""

    static func make(_ n: NetReading?) -> NetDisplay {
        guard let n else { return NetDisplay() }
        let d = MonitorFormat.rate(n.down), u = MonitorFormat.rate(n.up)
        return NetDisplay(down: d.number, downUnit: d.unit, up: u.number, upUnit: u.unit)
    }
}

enum MonitorFormat {
    static func percent(_ f: Double) -> Int { Int((min(max(f, 0), 1) * 100).rounded()) }

    /// 内存按 1024 进位，和活动监视器一致（64 GB 的机器不能写成 68.7 GB）。
    static func memory(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 100 || gb == gb.rounded() { return String(format: "%.0f GB", gb) }
        return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", gb * 1024)
    }

    /// 网速：两位有效数字左右，按 1000 进位。不到 1 KB/s 当作 0。
    static func rate(_ r: Double) -> (number: String, unit: String) {
        if r < 1000 { return ("0", "KB/s") }
        if r < 999_500 { return (String(format: "%.0f", r / 1e3), "KB/s") }
        if r < 9_950_000 { return (String(format: "%.1f", r / 1e6), "MB/s") }
        if r < 999_500_000 { return (String(format: "%.0f", r / 1e6), "MB/s") }
        return (String(format: "%.1f", r / 1e9), "GB/s")
    }

    static func rateText(_ r: Double) -> String {
        let p = rate(r)
        return "\(p.number) \(p.unit)"
    }

    static func duration(minutes m: Int) -> String {
        let h = m / 60, r = m % 60
        if h == 0 { return "\(r) 分钟" }
        return r == 0 ? "\(h) 小时" : "\(h) 小时 \(r) 分"
    }

    static func uptime(seconds: Double) -> String {
        let m = Int(seconds / 60)
        if m >= 48 * 60 { return "已经开机 \(m / 1440) 天" }
        return "已经开机 " + duration(minutes: max(1, m))
    }

    static func batteryDetail(_ b: BatteryReading) -> (title: String, detail: String) {
        switch b.state {
        case .charging: return ("充电中", b.minutes.map { "\(duration(minutes: $0))后充满" } ?? "正在估算")
        case .full: return ("已充满", "接着电源")
        case .plugged: return ("接着电源", "没有在充电")
        case .battery: return (b.minutes.map { duration(minutes: $0) } ?? "用电池", b.minutes == nil ? "正在估算" : "还能用")
        }
    }
}

/// 面板顶上那句话：先说最要紧的一件。
struct MonitorHeadline: Equatable, Sendable {
    var title: String
    var detail: String
    var tone: MonitorTone

    /// 忙的原因：用了多少、谁占得最多。不写开机多久，那不是原因。
    private static func busy(_ c: CPUReading, _ top: [MonitorProcess]?) -> String {
        let used = "CPU 用了 \(MonitorFormat.percent(c.total))%"
        return top?.first.map { "\(used)，\($0.name) 占得最多" } ?? used
    }

    static func make(_ s: MonitorSample, uptime: Double) -> MonitorHeadline {
        let calm = MonitorFormat.uptime(seconds: uptime)
        if let m = s.memory, m.pressure == .critical {
            return .init(title: "内存很紧张", detail: "关掉暂时不用的应用会快一些", tone: .critical)
        }
        if let d = s.disk, d.level == .critical {
            return .init(title: "磁盘快满了", detail: "只剩 \(Bytes.format(d.free))，可以清一清", tone: .critical)
        }
        if let b = s.battery, b.tone == .critical {
            return .init(title: "电量不多了", detail: "还剩 \(MonitorFormat.percent(b.level))%，记得接上电源", tone: .critical)
        }
        if let m = s.memory, m.pressure == .warning {
            return .init(title: "内存有点紧", detail: "已用 \(MonitorFormat.memory(m.used))，系统正在压缩内存", tone: .warning)
        }
        if let d = s.disk, d.level == .warning {
            return .init(title: "磁盘空间不多了", detail: "还剩 \(Bytes.format(d.free))", tone: .warning)
        }
        if let c = s.cpu, c.total >= 0.8 {
            return .init(title: "CPU 正忙", detail: busy(c, s.top), tone: .normal)
        }
        if let c = s.cpu, c.total >= 0.4 { return .init(title: "有点忙", detail: busy(c, s.top), tone: .normal) }
        return .init(title: "一切正常", detail: calm, tone: .normal)
    }
}

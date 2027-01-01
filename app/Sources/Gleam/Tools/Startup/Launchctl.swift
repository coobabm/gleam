import Darwin
import Foundation

// 调用 /bin/launchctl。
//
// - 只用参数数组，不经过 shell，每次最多等 5 秒；全部放在一条串行队列上，停用和启用不会交错。
// - 只动当前用户的 gui/<uid> 域。com.apple.*、dev.gleam.* 和系统后台服务一律不碰；label 和 plist 位置先核对再调用。
// - 做完再查一次状态，以查到的为准，不靠退出码猜。输出格式认不出时返回 nil，页面整页转为只读。
// - 假家目录模式，或者设了 GLEAM_LAUNCHCTL_DRYRUN：换成 DryRunLaunchctl，只记录、不执行。

struct LaunchctlOutput: Sendable {
    var status: Int32
    var out: String
    var err: String
    var timedOut = false
}

/// 真正执行（或者假装执行）一次 launchctl。阻塞，只在 Launchctl 的串行队列上调。
protocol LaunchctlRunning: Sendable {
    var isDryRun: Bool { get }
    func run(_ args: [String]) -> LaunchctlOutput
}

/// 当前用户的 gui 域里现在是什么样。
struct LaunchdStatus: Sendable, Equatable {
    /// launchd 记着的覆盖项：label → 是否停用。没有记录的 label 不在里面。
    var overrides: [String: Bool] = [:]
    /// 已加载的 label → 进程号（没有在运行是 0）。
    var loaded: [String: Int] = [:]
}

enum LaunchctlResult: Sendable, Equatable {
    case ok
    /// 不该碰（label 或 plist 不合规），什么都没执行
    case refused(String)
    /// 执行了，但结果不对
    case failed(String)

    var isOK: Bool { self == .ok }
    var message: String? {
        switch self {
        case .ok: return nil
        case .refused(let m), .failed(let m): return m
        }
    }
}

final class Launchctl: @unchecked Sendable {
    static let shared = Launchctl(runner: defaultRunner())

    let runner: LaunchctlRunning
    let uid: uid_t
    private let queue = DispatchQueue(label: "dev.gleam.tools.launchctl", qos: .userInitiated)
    private var domain: String { "gui/\(uid)" }

    init(runner: LaunchctlRunning, uid: uid_t = getuid()) {
        self.runner = runner
        self.uid = uid
    }

    var isDryRun: Bool { runner.isDryRun }

    private static func defaultRunner() -> LaunchctlRunning {
        let env = ProcessInfo.processInfo.environment
        // GLEAM_HOME 指到了真实家目录里面（只看不动）时也不执行
        if ToolEnv.isFakeHome || ToolEnv.viewOnlyHome != nil || env["GLEAM_LAUNCHCTL_DRYRUN"] != nil { return DryRunLaunchctl() }
        return SystemLaunchctl()
    }

    // MARK: 核对

    static func isValidLabel(_ label: String) -> Bool {
        label.range(of: "^[A-Za-z0-9._-]{1,255}$", options: .regularExpression) != nil
    }

    static func isOurs(_ label: String) -> Bool {
        let l = label.lowercased()
        return l.hasPrefix("com.apple.") || l.hasPrefix("dev.gleam.")
    }

    /// 能不能改这个 label。能就返回 nil。
    static func refusal(label: String, plist: String) -> String? {
        if label.isEmpty { return "这个文件里没有写名字，launchd 不会加载它" }
        if !isValidLabel(label) { return "名字里有特殊字符，Gleam 不处理" }
        if isOurs(label) { return "系统或 Gleam 自己的项目" }
        let dir = (plist as NSString).deletingLastPathComponent
        let allowed = [LaunchItem.Scope.user, .everyone].compactMap(LaunchAgentReader.directory)
        guard plist.hasSuffix(".plist"), allowed.contains(where: { $0 == dir }) else { return "不在启动项文件夹里" }
        var st = stat()
        guard lstat(plist, &st) == 0 else { return "启动项文件已经不在了" }
        let type = st.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else { return "启动项文件不是普通文件" }
        return nil
    }

    // MARK: 操作（在串行队列上做完整套，再返回）

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable (Launchctl) -> T) async -> T {
        await withCheckedContinuation { cont in queue.async { cont.resume(returning: body(self)) } }
    }

    /// 查状态。认不出输出格式时返回 nil。
    func status() async -> LaunchdStatus? { await onQueue { $0.statusNow() } }

    /// 停用：先 disable，再 bootout（没有加载也没关系）。
    func disable(label: String, plist: String) async -> LaunchctlResult {
        await onQueue { me in
            if let why = Self.refusal(label: label, plist: plist) { return .refused(why) }
            let d = me.runner.run(["disable", "\(me.domain)/\(label)"])
            guard d.status == 0, !d.timedOut else { return .failed(Self.explain(d)) }
            _ = me.runner.run(["bootout", "\(me.domain)/\(label)"])
            return me.verify { $0.overrides[label] == true && $0.loaded[label] == nil } ?? .failed("它还在运行，注销后才会停下")
        }
    }

    /// 启用：先 enable；load 为真（原来加载着，或者 RunAtLoad）再 bootstrap（已经加载也没关系）。
    func enable(label: String, plist: String, load: Bool) async -> LaunchctlResult {
        await onQueue { me in
            if let why = Self.refusal(label: label, plist: plist) { return .refused(why) }
            let e = me.runner.run(["enable", "\(me.domain)/\(label)"])
            guard e.status == 0, !e.timedOut else { return .failed(Self.explain(e)) }
            var boot: LaunchctlOutput?
            if load { boot = me.runner.run(["bootstrap", me.domain, plist]) }
            guard let s = me.statusNow() else { return .failed("看不懂 launchctl 的输出") }
            guard s.overrides[label] != true else { return .failed("系统没有记下这次更改") }
            if load, s.loaded[label] == nil {
                return .failed("已经打开，但系统没让它现在启动。它可能在“系统设置 › 登录项”里被关掉了"
                    + (boot.map { $0.err.isEmpty ? "" : "（\($0.status)）" } ?? ""))
            }
            return .ok
        }
    }

    /// 只停掉、不记停用（卸载应用、移走失效项之前）。返回它原来是不是加载着。
    func bootout(label: String, plist: String) async -> (result: LaunchctlResult, wasLoaded: Bool) {
        await onQueue { me in
            if let why = Self.refusal(label: label, plist: plist) { return (.refused(why), false) }
            guard let before = me.statusNow() else { return (.failed("看不懂 launchctl 的输出"), false) }
            guard before.loaded[label] != nil else { return (.ok, false) }
            guard me.isLoaded(label, from: plist) else { return (.ok, false) }
            let b = me.runner.run(["bootout", "\(me.domain)/\(label)"])
            let done = me.verify { $0.loaded[label] == nil }
            return (done ?? .failed("没能停下它：\(Self.explain(b))"), true)
        }
    }

    /// 重新加载（撤销卸载、撤销移走之后，plist 已经放回原处）。
    func bootstrap(label: String, plist: String) async -> LaunchctlResult {
        await onQueue { me in
            if let why = Self.refusal(label: label, plist: plist) { return .refused(why) }
            let b = me.runner.run(["bootstrap", me.domain, plist])
            return me.verify { $0.loaded[label] != nil } ?? .failed(Self.explain(b))
        }
    }

    /// 交给 UndoCenter.agentRestorer：plist 放回之后重新加载。
    static let restorer: @Sendable (String, String) async -> Bool = { label, plist in
        await Launchctl.shared.bootstrap(label: label, plist: plist).isOK
    }

    // MARK: 内部（都在串行队列上）

    /// 正加载着的这个名字是不是来自这个文件。两个文件可以写同一个名字，launchd 只认其中一个；bootout 只认名字，
    /// 不看清楚的话，移走失效的那个文件会把另一个好好的后台项停掉。
    /// 问不出来的时候：没有同名的就是它；有同名的宁可不停。
    private func isLoaded(_ label: String, from plist: String) -> Bool {
        let o = runner.run(["print", "\(domain)/\(label)"])
        if o.status == 0, let from = Self.parsePath(o.out) { return ToolEnv.canonical(from) == ToolEnv.canonical(plist) }
        return LaunchAgentReader.sharing(label, except: plist).isEmpty
    }

    /// `print <服务>` 里的 `path = /…/x.plist`。
    static func parsePath(_ text: String) -> String? {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("path = /") { return String(line.dropFirst("path = ".count)) }
        }
        return nil
    }

    private func statusNow() -> LaunchdStatus? {
        let d = runner.run(["print-disabled", domain])
        let l = runner.run(["list"])
        guard d.status == 0, l.status == 0, !d.timedOut, !l.timedOut,
              let overrides = Self.parseDisabled(d.out), let loaded = Self.parseList(l.out) else { return nil }
        return LaunchdStatus(overrides: overrides, loaded: loaded)
    }

    /// bootout 是异步的（可能回「正在进行」）：最多查 2 秒。符合返回 .ok，一直不符合返回 nil。
    private func verify(_ good: (LaunchdStatus) -> Bool) -> LaunchctlResult? {
        for i in 0..<8 {
            if i > 0 { usleep(250_000) }
            guard let s = statusNow() else { return .failed("看不懂 launchctl 的输出") }
            if good(s) { return .ok }
        }
        return nil
    }

    private static func explain(_ o: LaunchctlOutput) -> String {
        if o.timedOut { return "launchctl 没有回应" }
        let line = o.err.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "launchctl 返回 \(o.status)" : line
    }

    /// `print-disabled` 的输出：
    /// ```
    /// disabled services = {
    ///     "com.foo.helper" => disabled
    ///     "com.bar.agent" => enabled
    /// }
    /// ```
    /// 旧系统写 `=> true`（停用）/ `=> false`。块里只要有一行认不出，就整个当作认不出。
    static func parseDisabled(_ text: String) -> [String: Bool]? {
        var out: [String: Bool] = [:]
        var inside = false
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if !inside {
                if line.hasPrefix("disabled services"), line.hasSuffix("{") { inside = true }
                continue
            }
            if line == "}" { return out }
            guard line.hasPrefix("\""), let mid = line.range(of: "\" => ") else { return nil }
            let label = String(line[line.index(after: line.startIndex)..<mid.lowerBound])
            switch line[mid.upperBound...] {
            case "disabled", "true": out[label] = true
            case "enabled", "false": out[label] = false
            default: return nil
            }
        }
        // 没有这一块，或者没有收尾：认不出
        return nil
    }

    /// `list` 的输出：第一行 `PID\tStatus\tLabel`，之后每行三列，没有在运行的 PID 是 `-`。
    static func parseList(_ text: String) -> [String: Int]? {
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
        guard let head = lines.first?.split(separator: "\t").map({ $0.trimmingCharacters(in: .whitespaces) }),
              head == ["PID", "Status", "Label"] else { return nil }
        var out: [String: Int] = [:]
        for line in lines.dropFirst() {
            let cols = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard cols.count == 3, !cols[2].isEmpty else { return nil }
            if cols[0] == "-" {
                out[String(cols[2])] = 0
            } else if let pid = Int(cols[0]) {
                out[String(cols[2])] = pid
            } else {
                return nil
            }
        }
        return out
    }
}

// MARK: - 真的执行

struct SystemLaunchctl: LaunchctlRunning {
    var isDryRun: Bool { false }

    func run(_ args: [String]) -> LaunchctlOutput {
        ShortCommand.run("/bin/launchctl", args, timeout: 5)
    }
}

/// 跑一个很快就会结束的系统命令：参数数组、不经过 shell、超时就结束它。阻塞，只在后台调。
enum ShortCommand {
    static func run(_ tool: String, _ args: [String], timeout: TimeInterval) -> LaunchctlOutput {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch {
            return LaunchctlOutput(status: -1, out: "", err: error.localizedDescription)
        }
        // 边跑边读：输出超过管道缓冲区时，不读它就永远结束不了
        let box = OutputBox()
        let group = DispatchGroup()
        for (pipe, isOut) in [(out, true), (err, false)] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                box.set(pipe.fileHandleForReading.readDataToEndOfFile(), isOut: isOut)
                group.leave()
            }
        }
        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if done.wait(timeout: .now() + 1) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        }
        _ = group.wait(timeout: .now() + 1)
        let (o, e) = box.get()
        return LaunchctlOutput(status: timedOut ? -1 : p.terminationStatus, out: String(decoding: o, as: UTF8.self),
                               err: String(decoding: e, as: UTF8.self), timedOut: timedOut)
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        func set(_ d: Data, isOut: Bool) { lock.lock(); if isOut { out = d } else { err = d }; lock.unlock() }
        func get() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
    }
}

// MARK: - 只记录、不执行

/// 演示和测试用的假 launchd：每条命令写到标准错误（`launchctl(dry) disable gui/501/…`），在内存里模拟加载和停用，
/// 查询时按真的格式吐出文字，所以解析器也一起走到。从不启动任何进程。
///
/// 一开始的状态从假家目录的 plist 推出来：RunAtLoad、KeepAlive 或定时的当作已加载，KeepAlive 的有一个假进程号。
/// `$GLEAM_HOME/launchctl-dry.json` 可以指定例外：`{"disabled":[…], "fail":[…]}`，fail 里的 label 停用、启用都会失败。
final class DryRunLaunchctl: LaunchctlRunning, @unchecked Sendable {
    var isDryRun: Bool { true }
    private struct Seed: Decodable { var disabled: [String]?; var fail: [String]? }

    private let lock = NSLock()
    private var seeded = false
    private var overrides: [String: Bool] = [:]
    private var loaded: [String: Int] = [:]
    /// 加载着的是哪个文件。
    private var files: [String: String] = [:]
    private var fail: Set<String> = []
    private var nextPID = 4101
    private var history: [[String]] = []

    /// 执行过的更改（不含查询），自检用。
    var commands: [[String]] { lock.lock(); defer { lock.unlock() }; return history }

    /// 自检用：直接给定初始状态，不读目录。
    init(seed: LaunchdStatus? = nil) {
        if let seed {
            overrides = seed.overrides
            loaded = seed.loaded
            seeded = true
        }
    }

    private func seedIfNeeded() {
        guard !seeded else { return }
        seeded = true
        if let home = ToolEnv.fakeHome, let data = FileManager.default.contents(atPath: home + "/launchctl-dry.json"),
           let s = try? JSONDecoder().decode(Seed.self, from: data) {
            for l in s.disabled ?? [] { overrides[l] = true }
            fail = Set(s.fail ?? [])
        }
        for item in LaunchAgentReader.readAgents() where !item.label.isEmpty && overrides[item.label] != true {
            load(item)
        }
    }

    private func load(_ item: LaunchItem) {
        guard item.runAtLoad || item.keepAlive || item.interval != nil || item.scheduled || item.watches else { return }
        // 同名的只有先来的那一个算数
        guard loaded[item.label] == nil else { return }
        loaded[item.label] = item.keepAlive && item.target == .exists ? nextPID : 0
        files[item.label] = item.plist
        nextPID += 7
    }

    func run(_ args: [String]) -> LaunchctlOutput {
        lock.lock()
        defer { lock.unlock() }
        seedIfNeeded()
        let ok = LaunchctlOutput(status: 0, out: "", err: "")
        switch args.first {
        case "print-disabled":
            let rows = overrides.sorted { $0.key < $1.key }.map { "\t\t\"\($0.key)\" => \($0.value ? "disabled" : "enabled")" }
            return LaunchctlOutput(status: 0, out: (["\tdisabled services = {"] + rows + ["\t}"]).joined(separator: "\n"), err: "")
        case "list":
            let rows = loaded.sorted { $0.key < $1.key }.map { "\($0.value == 0 ? "-" : String($0.value))\t0\t\($0.key)" }
            return LaunchctlOutput(status: 0, out: (["PID\tStatus\tLabel"] + rows).joined(separator: "\n"), err: "")
        case "print":
            let label = ((args.last ?? "") as NSString).lastPathComponent
            guard loaded[label] != nil, let file = files[label] else { return LaunchctlOutput(status: 113, out: "", err: "Could not find service") }
            return LaunchctlOutput(status: 0, out: "gui/501/\(label) = {\n\tactive count = 1\n\tpath = \(file)\n\ttype = LaunchAgent\n}", err: "")
        default:
            break
        }
        history.append(args)
        FileHandle.standardError.write(Data("launchctl(dry) \(args.joined(separator: " "))\n".utf8))
        let label = args.count > 1 ? (args[1] as NSString).lastPathComponent : ""
        switch args.first {
        case "disable" where fail.contains(label), "enable" where fail.contains(label):
            return LaunchctlOutput(status: 125, out: "", err: "Could not write domain: 125: Domain does not support specified action")
        case "disable":
            overrides[label] = true
            return ok
        case "enable":
            overrides[label] = false
            return ok
        case "bootout":
            guard loaded.removeValue(forKey: label) != nil else {
                return LaunchctlOutput(status: 3, out: "", err: "Boot-out failed: 3: No such process")
            }
            return ok
        case "bootstrap" where args.count == 3:
            guard let item = LaunchAgentReader.read(args[2], scope: .user), !item.label.isEmpty,
                  overrides[item.label] != true, loaded[item.label] == nil else {
                return LaunchctlOutput(status: 5, out: "", err: "Bootstrap failed: 5: Input/output error")
            }
            loaded[item.label] = item.keepAlive && item.target == .exists ? nextPID : 0
            files[item.label] = args[2]
            nextPID += 7
            return ok
        default:
            return LaunchctlOutput(status: 64, out: "", err: "Unrecognized subcommand")
        }
    }
}

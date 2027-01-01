import AppKit
import Darwin
import Foundation
import Observation

// 移到废纸篓的闸门，每一页都走这一条，由 TrashService 调用，页面绕不过去：
//
//   定格（freeze）   请求一来就把清单定下来，记住每一项现在的样子。之后只会少，绝不会多。
//   核对（check）    引擎的 trash_check，过不了的不列进清单，写明原因。
//   确认             用户看清单。看的时候东西可能在变。
//   再核对（recheck）确认之后、动手之前重来一遍：引擎重新看一次（谁在运行、谁开着它、留下的那份还在不在），
//                    文件的身份、大小、修改时间要和定格时一样，文件夹里面有改动的再问一次。
//   后面的每一段     卸载这样分几段的，每段动手之前再核对这一段。
//   动手             每一项都要有这里发的通行证（MovePass），和动手那一刻的 lstat 对得上才移。
//
// 引擎出错、少答了一条、核对完隔太久，都算没有通过。视频工程的项在这之上还要过 VideoGate（gleam_video_check）。

/// 一项现在的样子。
struct FileStamp: Hashable, Sendable {
    var id: FileIdentity
    /// S_IFMT 那几位。
    var kind: mode_t
    var len: Int64
    /// unix 纳秒。
    var mtime: Int64

    init(_ st: stat) {
        id = FileIdentity(dev: Int64(st.st_dev), ino: UInt64(st.st_ino))
        kind = st.st_mode & S_IFMT
        len = Int64(st.st_size)
        mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    static func read(_ path: String) -> FileStamp? {
        var st = stat()
        return lstat(path, &st) == 0 ? FileStamp(st) : nil
    }

    /// 修改时间的整秒（引擎比的是它）。
    var seconds: Int64 { mtime >= 0 ? mtime / 1_000_000_000 : -((-mtime + 999_999_999) / 1_000_000_000) }

    var isDir: Bool { kind == S_IFDIR }
    var isFile: Bool { kind == S_IFREG }

    /// 还是同一个东西：身份、类型一样，文件还要大小和修改时间一样。文件夹里面有没有变，靠 gleam_measure 看。
    func same(as other: FileStamp) -> Bool {
        id == other.id && kind == other.kind && (!isFile || (len == other.len && mtime == other.mtime))
    }
}

/// 刚核对过、可以移走的一项。只有 MoveGate 发得出来。
struct MovePass: Sendable {
    let path: String
    let stamp: FileStamp
    let issued: UInt64
    /// 核对完多久之内可以动手。一段里东西很多、过了这么久才轮到的，那一段剩下的再核对一遍。
    static let lifetime: UInt64 = 60 * NSEC_PER_SEC

    fileprivate init(path: String, stamp: FileStamp, issued: UInt64) {
        self.path = path
        self.stamp = stamp
        self.issued = issued
    }

    func expired(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Bool { now &- issued > Self.lifetime }

    /// 动手那一刻再看一眼。通过返回 nil，否则返回原因。
    func problem(path p: String, _ st: stat, now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> (code: String, reason: String)? {
        if expired(now: now) { return ("expired", "核对过了一会儿才轮到它，先没有动，再移一次就好") }
        if p != path || stamp.id.ino == 0 || !stamp.same(as: FileStamp(st)) { return Self.changed }
        return nil
    }

    static let changed = (code: "changed", reason: "你确认的时候它又变了，没有动它")
    /// 没有通行证时的说法。
    static let missing = (code: "unchecked", reason: "没有核对过，不能移")
}

/// 页面自己的那道核对（例如：无主残留的主人是不是又装回来了）。返回不能移的路径和原因。确认之后、每一段动手之前各问一次。
typealias MoveRevalidate = @MainActor @Sendable ([RemovalCandidate]) async -> [String: String]

@MainActor
@Observable
final class MoveGate {
    /// 核对超过 0.4 秒才亮出来的进度，表单上显示。
    struct Checking: Equatable { var count: Int; var since: Date }
    private(set) var checking: Checking?

    /// 一次请求从头到尾用的东西。
    struct Plan: Sendable {
        var stages: [MoveStage]
        var purpose: TrashPurpose
        var keepGroups: [[KeepMember]]
        var revalidate: MoveRevalidate?
        /// 前面几段里已经停掉的程序：它们可能还没退干净，不算「应用正在运行」。
        var stopped: [String] = []
        func purpose(of s: MoveStage) -> TrashPurpose { s.purpose ?? purpose }
        var items: [RemovalCandidate] { stages.flatMap(\.items) }
    }

    struct Verdict: Sendable {
        var ok: [String: TrashCheckResult.OK] = [:]
        var refused: [TrashCheckResult.Refused] = []
        var covered: [TrashCheckResult.Covered] = []
        var passes: [String: MovePass] = [:]
        /// 定格之后里面有改动的文件夹，和它们现在的大小。已经问过一次的不在里面。
        var touched: [String: Measured] = [:]
        /// 看过的每个文件夹现在多大：提示条、移走记录、空间树都用它，不用扫描时的旧数。
        var sizes: [String: Measured] = [:]
    }

    enum Outcome: Sendable { case done(Verdict), cancelled, failed(String) }

    typealias Checker = @Sendable (TrashCheckRequest) async throws -> TrashCheckResult
    /// 这些文件夹从某一刻（unix 纳秒）起有没有改动。被停下、没量完返回 nil。
    typealias Toucher = @Sendable (_ dirs: [String], _ since: Int64, _ job: UInt64) async throws -> [Measured]?

    @ObservationIgnored private let checker: Checker
    @ObservationIgnored private let toucher: Toucher
    /// 定格时的样子，和那一刻的时间。
    @ObservationIgnored private var frozen: [String: FileStamp] = [:]
    @ObservationIgnored private var frozenAt: Int64 = 0
    /// 已经告诉过用户「里面又有改动」的：一直在写的文件夹只问一次，不会没完没了。
    @ObservationIgnored private var told: Set<String> = []
    /// 表单上已经标出「列出来之后又有改动」的：之后只看定格以后的。
    @ObservationIgnored private var mentioned: Set<String> = []
    /// 我们自己移走、放回东西时改到的文件夹，和改完那一刻它的修改时间：不算「里面又有改动」。
    @ObservationIgnored private var ours: [String: Int64] = [:]
    @ObservationIgnored private var cancelled = false
    var isCancelled: Bool { cancelled }
    @ObservationIgnored private var job: UInt64?
    /// 最近几次再核对花了多久（毫秒），自检和量速度用。
    @ObservationIgnored private(set) var lastMs: Double = 0

    init(checker: @escaping Checker = { try await ToolEngine.trashCheck($0) },
         toucher: @escaping Toucher = { dirs, since, job in
             let r = try await ToolEngine.measure(paths: dirs, job: job, since: since)
             return r.cancelled ? nil : r.items
         }) {
        self.checker = checker
        self.toucher = toucher
    }

    // MARK: 定格

    /// 清单定下来：记住每一项现在的样子。
    func freeze(_ items: [RemovalCandidate]) async {
        cancelled = false
        told = []
        mentioned = []
        let paths = items.map(\.path)
        (frozenAt, frozen) = await Task.detached(priority: .userInitiated) {
            // 时间在前，读在后：这中间的改动宁可多问一次
            let at = Self.nowNs()
            var out: [String: FileStamp] = Dictionary(minimumCapacity: paths.count)
            for p in paths { out[p] = FileStamp.read(p) }
            return (at, out)
        }.value
    }

    /// 调试用：GLEAM_SLOW_RECHECK=<秒>，假装再核对要这么久，好看见那时的表单。只在假家目录里有用。
    private static let testDelay = ToolEnv.isFakeHome ? ProcessInfo.processInfo.environment["GLEAM_SLOW_RECHECK"].flatMap(Double.init) : nil

    /// 用户看过「里面又有改动」、还是要移：从现在起重新算。
    func refreeze(_ items: [RemovalCandidate], told paths: Set<String>) async {
        let before = told.union(paths), said = mentioned
        await freeze(items)
        told = before
        mentioned = said
    }

    nonisolated static func nowNs() -> Int64 {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        return Int64(ts.tv_sec) * 1_000_000_000 + Int64(ts.tv_nsec)
    }

    /// 表单上按了取消。
    func cancel() {
        cancelled = true
        if let job { Job.cancel(job) }
    }

    // MARK: 核对

    /// 弹表单之前的那一遍。
    func check(_ plan: Plan) async throws -> Verdict {
        var v = try await ask(plan, allowed: nil)
        Self.withhold(&v, await Self.lostCopies(plan.items))
        return v
    }

    /// 改成不能移，写明原因。
    private static func withhold(_ v: inout Verdict, _ why: [TrashCheckResult.Refused]) {
        for r in why where v.ok.removeValue(forKey: r.path) != nil {
            v.passes[r.path] = nil
            v.refused.append(r)
        }
    }

    /// 说好「已经解压到旁边」的压缩包，现在再对一遍：文件夹没了、里面缺了改了，压缩包就是唯一的一份。
    /// 文件夹自己也在清单上的不看：两份都移走是用户自己选的，表单上写着。
    private static func lostCopies(_ items: [RemovalCandidate]) async -> [TrashCheckResult.Refused] {
        let zips = items.filter { $0.unpackedTo != nil }
        guard !zips.isEmpty else { return [] }
        let all = Covering(Set(items.map(\.path)))
        return await Task.detached(priority: .userInitiated) {
            zips.compactMap { c in
                guard let to = c.unpackedTo, !all.covers(to), !ZipPeek.unpacked(c.path, into: to) else { return nil }
                return .init(path: c.path, code: "copy_gone", reason: "解压出来的文件夹已经不在了，或者和它对不上了，压缩包没有动")
            }
        }.value
    }

    /// 确认之后（stages 给全部）或者某一段动手之前（只给那一段）再来一遍。allowed：用户看过的那些，别的一概不看。
    /// contents：连文件夹里面有没有改动也看。后面几段不看：应用刚退出，数据文件夹里动一下很平常，身份没变就行。
    func recheck(_ plan: Plan, allowed: Set<String>, contents: Bool) async -> Outcome {
        guard !cancelled else { return .cancelled }
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let count = plan.items.filter { allowed.contains($0.path) }.count
        // 正常几毫秒就完了，不闪一下；真慢了才说在做什么
        let reveal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.checking = Checking(count: count, since: Date())
        }
        defer {
            reveal.cancel()
            checking = nil
            job = nil
            lastMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
            FrameMonitor.note(String(format: "tools recheck n=%d contents=%@ ms=%.1f", count, contents ? "yes" : "no", lastMs))
        }
        if let s = Self.testDelay { try? await Task.sleep(for: .seconds(s)) }
        // 页面的理由优先：它说得更具体（「它又装回来了」，而不是「正在运行」）
        let mine = plan.items.filter { allowed.contains($0.path) }
        let no = await plan.revalidate?(mine) ?? [:]
        guard !cancelled else { return .cancelled }
        async let looked = contents ? look(plan, allowed: allowed) : [:]
        var v: Verdict
        do { v = try await ask(plan, allowed: allowed.subtracting(no.keys)) } catch {
            // 不用再等量完
            if let job { Job.cancel(job) }
            _ = try? await looked
            return cancelled ? .cancelled : .failed(error.localizedDescription)
        }
        do {
            guard let sizes = try await looked else { return cancelled ? .cancelled : .failed("没能看完文件夹里有没有改动") }
            v.sizes = sizes
            // 引擎核对时文件夹太多没翻完的，这时候整个走了一遍：里面有照片图库这类资料库的不移
            Self.withhold(&v, sizes.values.compactMap { m in
                m.library.map { .init(path: m.path, code: "managed_library", reason: "里面有“\(($0 as NSString).lastPathComponent)”，资料库要在它自己的 App 里处理") }
            }.sorted { $0.path < $1.path })
            Self.withhold(&v, await Self.lostCopies(mine))
            v.touched = sizes.filter { v.ok[$0.key] != nil && $0.value.touched > 0 && !told.contains($0.key) }
        } catch {
            return cancelled ? .cancelled : .failed(error.localizedDescription)
        }
        guard !cancelled else { return .cancelled }
        v.refused += no.map { .init(path: $0.key, code: "revalidate", reason: $0.value) }.sorted { $0.path < $1.path }
        return .done(v)
    }

    private func ask(_ plan: Plan, allowed: Set<String>?) async throws -> Verdict {
        var out = Verdict()
        var order: [TrashPurpose] = []
        var byPurpose: [TrashPurpose: [RemovalCandidate]] = [:]
        for s in plan.stages {
            let p = plan.purpose(of: s)
            let items = s.items.filter { allowed?.contains($0.path) ?? true }
            guard !items.isEmpty else { continue }
            if byPurpose[p] == nil { order.append(p) }
            byPurpose[p, default: []] += items
        }
        let before = plan.stages.flatMap(\.before)
        let running = await Self.running()
        func request(_ p: TrashPurpose) -> TrashCheckRequest {
            let stopping = plan.stopped + before.filter { p == .agents || out.ok[$0.path] != nil }.compactMap(\.stops)
            return TrashCheckRequest(
                home: ToolEnv.home, purpose: p,
                items: (byPurpose[p] ?? []).map { c in
                    // 文件：大小和修改时间也交给引擎比（定格时的样子）
                    let f = frozen[c.path].flatMap { $0.isFile ? $0 : nil }
                    return .init(path: c.path, dev: c.dev, ino: c.ino, bytes: c.bytes, files: c.files, bundleId: c.bundleID,
                                 len: f?.len, mtime: f?.seconds)
                },
                keepGroups: plan.keepGroups.isEmpty ? nil : plan.keepGroups,
                runningBundlePaths: running.paths, runningBundleIds: running.ids,
                selfBundle: ToolEnv.canonical(Bundle.main.bundlePath),
                appRoots: ToolEnv.isFakeHome ? ToolEnv.appRoots : nil,
                stoppingPrograms: stopping.isEmpty ? nil : stopping)
        }
        func accept(_ p: TrashPurpose, _ r: TrashCheckResult, issued: UInt64) {
            let items = byPurpose[p] ?? []
            let asked = Dictionary(items.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            var answered = Set<String>()
            for o in r.ok {
                // 没问过的不要：清单只会少，不会多
                guard let c = asked[o.path] else { continue }
                answered.insert(o.path)
                guard let f = frozen[o.path], f.id.ino != 0, c.ino == 0 || f.id == FileIdentity(dev: c.dev, ino: c.ino),
                      o.ino == 0 || f.id == FileIdentity(dev: o.dev, ino: o.ino) else {
                    out.refused.append(.init(path: o.path, code: MovePass.changed.code, reason: "扫描之后有变化，请重新扫描"))
                    continue
                }
                // 列出来之后改过的文件：用户看到的不是现在的内容。时间写在将来的说明不了什么，不算
                if let at = c.asOf, f.isFile, f.mtime > at, f.mtime < Self.nowNs() + 60_000_000_000 {
                    out.refused.append(.init(path: o.path, code: MovePass.changed.code, reason: "列出来之后又改过，没有动它；重新扫描后再挑"))
                    continue
                }
                out.ok[o.path] = o
                out.passes[o.path] = MovePass(path: o.path, stamp: f, issued: issued)
            }
            for x in r.refused where asked[x.path] != nil {
                answered.insert(x.path)
                // 视频页被拦下之后会自己把那个工程重新看一遍，不叫用户去重新扫描
                let own = x.code == MovePass.changed.code && asked[x.path]?.page == .video
                out.refused.append(own ? .init(path: x.path, code: x.code, reason: VideoGate.changed) : x)
            }
            for x in r.covered where asked[x.path] != nil {
                answered.insert(x.path)
                out.covered.append(x)
            }
            for c in items where !answered.contains(c.path) {
                out.refused.append(.init(path: c.path, code: "unanswered", reason: "引擎没有说它能不能移，先不动"))
            }
        }
        // 启动项先看：核对过了、确实会停掉的，它的程序正开着才不算「应用正在运行」
        if byPurpose[.agents] != nil {
            order.removeAll { $0 == .agents }
            let r = try await checker(request(.agents))
            accept(.agents, r, issued: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        }
        // 其余的几种互不相干，一起问（每一问都要把正在运行的程序看一遍，约 0.08 秒）
        let checker = checker
        let answers = try await withThrowingTaskGroup(of: (TrashPurpose, TrashCheckResult, UInt64).self) { group in
            for p in order {
                let req = request(p)
                group.addTask { (p, try await checker(req), clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
            }
            var got: [TrashPurpose: (TrashCheckResult, UInt64)] = [:]
            for try await (p, r, at) in group { got[p] = (r, at) }
            return got
        }
        for p in order { if let (r, at) = answers[p] { accept(p, r, issued: at) } }
        return out
    }

    /// 每个文件夹现在多大，用户看到它之后里面有没有改动。视频工程的不看：几万张图片走一遍要好几秒，VideoGate 自己比过文件数和时间。
    private func look(_ plan: Plan, allowed: Set<String>) async throws -> [String: Measured]? {
        let j = Job.begin()
        job = j
        let dirs = plan.items.filter { allowed.contains($0.path) && $0.page != .video && frozen[$0.path]?.isDir == true }
        return try await look(Dictionary(dirs.map { c in
            (c.path, told.contains(c.path) || mentioned.contains(c.path) ? frozenAt : min(c.asOf ?? frozenAt, frozenAt))
        }, uniquingKeysWith: { a, _ in a }), job: j)
    }

    /// since：每个文件夹从什么时候看起。同一页来的都一样，一起量。
    private func look(_ since: [String: Int64], job: UInt64) async throws -> [String: Measured]? {
        var out: [String: Measured] = [:]
        for (at, dirs) in Dictionary(grouping: since.keys, by: { since[$0]! }) {
            guard let items = try await toucher(dirs, at, job), items.count == dirs.count else { return nil }
            for var m in items where !m.missing {
                if m.touched > 0 { m.touched = max(0, m.touched - ownTouches(in: m.path, since: at)) }
                out[m.path] = m
            }
        }
        return out
    }

    /// 定格之前就有改动的文件夹：从列出来的那一刻看起。没看完、出错都当没有，动手之前还会看一遍。
    func edited(_ plan: Plan, allowed: Set<String>, job: UInt64) async -> Set<String> {
        let dirs = plan.items.filter { allowed.contains($0.path) && $0.page != .video && $0.asOf != nil && frozen[$0.path]?.isDir == true }
        guard !dirs.isEmpty else { return [] }
        let seen = try? await look(Dictionary(dirs.map { ($0.path, $0.asOf!) }, uniquingKeysWith: { a, _ in a }), job: job)
        return Set((seen ?? [:]).values.lazy.filter { $0.touched > 0 }.map(\.path))
    }

    /// 这些已经在表单上标出来了。
    func mention(_ paths: Set<String>) { mentioned.formUnion(paths) }

    /// 我们刚从这些文件夹里移走、往里放回了东西。
    func weTouched(_ folders: Set<String>) {
        for f in folders { ours[f] = FileStamp.read(f)?.mtime }
    }

    /// `folder` 里面（连它自己）只有我们动过、之后再没变过的文件夹有几个。
    private func ownTouches(in folder: String, since: Int64) -> Int64 {
        guard !ours.isEmpty else { return 0 }
        let inside = Covering([folder])
        return Int64(ours.filter { $0.value > since && inside.covers($0.key) && FileStamp.read($0.key)?.mtime == $0.value }.count)
    }

    /// 正在运行的应用（假家目录模式下是那份假的清单），在后台取。
    private static func running() async -> (paths: [String], ids: [String]) {
        let apps = await RunningApps.current()
        return (apps.map(\.path), apps.compactMap(\.bundleID))
    }
}

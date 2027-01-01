import Foundation
import Observation
import SwiftUI

// 家目录（或整个磁盘、某个文件夹）的空间树：星图、大件旧物、重影文件共用一棵。
//
// - 建树时事件在后台线程合并，最多 15 Hz 送到主线程（progress），一级子项扫完的事件逐个送（topDone）。
// - 东西移走、放回、清理掉、清倒之后，只有 apply 和 sweepTrash 改这棵树（由 ToolsModel.changed 调用）；说不准的标成「可能过期」。
// - 收到内存压力警告、并且没有用到树的页面在显示，或者离开用到树的页面已经 10 分钟：释放树，只留统计数字。

/// Rust 那边一棵树的句柄。最后一个引用消失时自动 gleam_index_free。
final class SpaceIndex: @unchecked Sendable {
    let handle: UInt64
    let root: String
    let summary: IndexBuildResult
    /// 从什么时候开始读的（unix 纳秒）。那之后改过的，树上写的就不是现在的样子。
    let readAt: Int64

    init(handle: UInt64, root: String, summary: IndexBuildResult, readAt: Int64) {
        self.handle = handle
        self.root = root
        self.summary = summary
        self.readAt = readAt
    }

    deinit { ToolEngine.indexFree(handle) }
}

/// 扫哪里。
enum IndexScope: Hashable, Sendable {
    /// 家目录（默认）
    case home
    /// 整个磁盘（/System/Volumes/Data，只能查看）
    case disk
    /// 用户选的文件夹
    case folder(String)

    var root: String {
        switch self {
        case .home: return ToolEnv.home
        case .disk: return "/System/Volumes/Data"
        case .folder(let p): return p
        }
    }

    var mode: String {
        switch self {
        case .home: return "home"
        case .disk: return "disk"
        case .folder: return "folder"
        }
    }

    var title: String {
        switch self {
        case .home: return "个人文件夹"
        case .disk: return "整个磁盘"
        case .folder(let p): return (p as NSString).lastPathComponent
        }
    }
}

@MainActor
@Observable
final class IndexStore {
    enum Status: Equatable {
        case none
        /// 依次预检受保护的文件夹，让系统授权框一个一个出现
        case preflight
        case building
        case ready
        /// 用户停下了，而且什么都没留下（在授权阶段就停，或引擎不支持保留扫到的部分）。
        /// 扫到一半停下、留住了一部分时是 ready，同时 partial 为 true。
        case cancelled
        case failed(String)
        /// 为了省内存释放了，只留统计数字（summary）
        case released
    }

    private(set) var status: Status = .none
    private(set) var scope: IndexScope = .home
    private(set) var index: SpaceIndex?
    /// 最近一次扫完的统计（释放树之后也留着）。
    private(set) var summary: IndexBuildResult?
    /// 扫描中的进度，最多 15 Hz。
    private(set) var progress: IndexProgressEvent?
    /// 一级子项扫完的事件，按到达顺序。每来一批 topDoneTick 加 1（星图据此响 found、把扇区填成玻璃）。
    private(set) var topDone: [IndexTopDoneEvent] = []
    private(set) var topDoneTick = 0
    /// 当前这棵树的版本：新树是 1，每改一次加 1（和 Rust 的 generation 一致，用来认出过期的 slice）。
    private(set) var generation: UInt32 = 0
    /// 树的内容每变一次就加 1（新扫的树、移走、放回…），只增不减。页面用 `.task(id: index.revision)` 重新取数据；
    /// 不要用 generation：重新扫描后它又回到 1，和旧树撞上就不会刷新。
    private(set) var revision = 0
    /// 根目录现在的大小。移到家目录的废纸篓里还占着地方，它不变；清理掉、清倒了才变小。星图核心、图例、侧栏的数字都用它。
    private(set) var rootBytes: Int64 = 0
    /// 其中在废纸篓里的：清倒了就腾得出来。只扫了别的文件夹时是 0。
    private(set) var trashBytes: Int64 = 0
    private(set) var scannedAt: Date?
    /// 有的东西没能对上（删到一半停下、别处改过）：数字可能已经不对了。
    private(set) var maybeStale = false
    /// 没扫完就停下的树（页面标「未扫完」）。数字只包括扫到的部分。
    var partial: Bool { index?.summary.partial ?? false }
    /// 开始扫描的时刻（显示用时）。
    private(set) var startedAt: Date?

    var isBuilding: Bool { status == .preflight || status == .building }

    @ObservationIgnored weak var permissions: PermissionGate?
    /// 正在进行的这一次扫描。换范围重新扫时，旧的那次再返回什么都不理。
    @ObservationIgnored private var job: UInt64?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var buildScope: IndexScope = .home
    @ObservationIgnored private var buildTask: Task<SpaceIndex?, Never>?
    /// 改树的活一件接一件：移走之后马上撤销，不能反过来做。
    @ObservationIgnored private var changes: Task<Void, Never>?
    /// 扫描途中换了地方的：这次扫描可能是在那之前读的，扫完再说一遍（已经对上的不会算两次）。
    @ObservationIgnored private var during: [TreeMove] = []
    @ObservationIgnored private var visiblePages: Set<ToolPage> = []
    @ObservationIgnored private var idleRelease: Task<Void, Never>?
    @ObservationIgnored private var pressure: DispatchSourceMemoryPressure?

    init() {
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.visiblePages.isEmpty, self.index != nil else { return }
                self.release(reason: "memory_pressure")
            }
        }
        src.resume()
        pressure = src
    }

    // MARK: 建树

    /// 扫描（或重新扫描）。已经在扫同一个范围时等它扫完。返回新树；取消或失败时返回 nil。
    @discardableResult
    func build(_ scope: IndexScope) async -> SpaceIndex? {
        if let t = buildTask, buildScope == scope, !stopRequested { return await t.value }
        stop()
        // 编号在这里就取好：授权阶段按停止也有效
        let job = Job.begin()
        self.job = job
        stopRequested = false
        buildScope = scope
        during = []
        let task = Task { await runBuild(scope, job: job) }
        buildTask = task
        let out = await task.value
        if buildTask == task { buildTask = nil }
        return out
    }

    /// 大件旧物、重影文件要用家目录的树时调用：有完整的就直接给，没有就扫一遍。
    /// allowPartial 为 true 时，没扫完的树也收下（页面要标「未扫完」）。
    func ensureHome(allowPartial: Bool = false) async -> SpaceIndex? {
        if let index, scope == .home, status == .ready, allowPartial || !partial { return index }
        return await build(.home)
    }

    /// 停止正在进行的扫描（⌘. / Esc）。已经扫到的部分留着，标「未扫完」；
    /// 重新扫描途中停下、而之前有一棵完整的树时，留着之前那棵。
    func stop() {
        guard let job else { return }
        stopRequested = true
        Job.cancel(job)
    }

    private func runBuild(_ scope: IndexScope, job: UInt64) async -> SpaceIndex? {
        /// 这一次还是不是最新的：换了范围重新扫之后，旧的这次不再改任何状态。
        func current() -> Bool { self.job == job }
        guard current() else { return nil }
        let previousScope = self.scope
        self.scope = scope
        withAnimation(.hit) {
            status = .preflight
            progress = nil
            topDone = []
        }
        startedAt = Date()
        defer { if current() { self.job = nil } }
        if scope != .disk { await permissions?.preflight(cancelled: { [weak self] in self?.job != job || self?.stopRequested == true }) }
        guard current() else { return nil }
        if stopRequested {
            endWithoutTree(scope: previousScope, status: .cancelled)
            return nil
        }
        let locked = await permissions?.currentLockedRoots() ?? []
        guard current() else { return nil }
        status = .building
        let req = IndexBuildRequest(root: scope.root, home: ToolEnv.home, mode: scope.mode, job: job, lockedRoots: locked,
                                    skipCloud: UserDefaults.standard.bool(forKey: ToolSettingsSection.skipCloudKey))
        // 每次扫描用自己的收件箱：上一次还没停稳时发来的事件不会混进来
        let inbox = ProgressInbox()
        let pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(66))
                guard let self, self.job == job else { return }
                self.drain(inbox)
            }
        }
        defer { pump.cancel() }
        let readAt = MoveGate.nowNs()
        do {
            let r = try await ToolEngine.indexBuild(req) { ev in inbox.push(ev) }
            // 先包起来：下面不论从哪条路退出，句柄都会随它释放
            let made = r.handle.map { SpaceIndex(handle: $0, root: r.root.isEmpty ? scope.root : r.root, summary: r, readAt: readAt) }
            guard current() else { return nil }
            drain(inbox)
            guard let idx = made, !(r.cancelled && hasCompleteTree) else {
                endWithoutTree(scope: previousScope, status: .cancelled)
                return nil
            }
            withAnimation(.hit) {
                index = idx
                summary = r
                rootBytes = r.bytes
                trashBytes = 0
                generation = 1
                revision += 1
                scannedAt = Date()
                maybeStale = false
                status = .ready
            }
            let late = during
            during = []
            if late.isEmpty { changes = Task { await readTrash(idx) } } else {
                // 小文件没有自己的节点，说不准这次扫描算没算过它
                if late.contains(where: { ($0.bytes ?? 0) < Int64(r.floor) }) { maybeStale = true }
                apply(late, partly: false)
            }
            FrameMonitor.note("tools index nodes=\(r.nodes) files=\(r.files) ms=\(r.elapsedMs) mem=\(r.memoryBytes)")
            return idx
        } catch {
            guard current() else { return nil }
            drain(inbox)
            endWithoutTree(scope: previousScope, status: .failed(error.localizedDescription))
            return nil
        }
    }

    private var hasCompleteTree: Bool { index != nil && !partial }

    /// 这一次没有得到新的树。停下时如果之前有一棵完整的，就回到它（标「可能过期」）；失败时照实显示失败。
    private func endWithoutTree(scope previous: IndexScope, status s: Status) {
        withAnimation(.hit) {
            if s == .cancelled, hasCompleteTree {
                scope = previous
                maybeStale = true
                status = .ready
            } else {
                // 旧树不属于新范围，也不该在失败的页面后面留着占内存
                index = nil
                status = s
            }
        }
    }

    /// 把后台攒下的进度交到主线程：只取最新的一条进度，扫完的子项逐个追加。
    private func drain(_ inbox: ProgressInbox) {
        let (latest, done) = inbox.take()
        if let latest, latest != progress { progress = latest }
        if !done.isEmpty {
            topDone.append(contentsOf: done)
            topDoneTick += 1
        }
    }

    // MARK: 改树

    /// 东西换了地方：树跟着改。partly：有的没删干净，数字只能当大概。
    func apply(_ moves: [TreeMove], partly: Bool) {
        if isBuilding { during += moves }
        if partly { markMaybeStale() }
        guard let index, !moves.isEmpty else {
            if !moves.isEmpty { markMaybeStale() } // 树释放了，只剩统计数字
            return
        }
        let before = changes
        changes = Task {
            await before?.value
            guard self.index === index else { return }
            guard let r = try? await ToolEngine.indexQuery(.relocate(index.handle, moves), as: TreeChange.self) else { return markMaybeStale() }
            guard self.index === index else { return }
            take(r)
            if r.unsure { maybeStale = true }
        }
    }

    /// 前面交代的都改完了。
    func settled() async { await changes?.value }

    /// 废纸篓在访达里清倒过吗：没了的从树上去掉。返回少了哪些（它们在废纸篓里的路径）。
    func sweepTrash() async -> [String] {
        await changes?.value
        guard let index, trashBytes > 0,
              let r = try? await ToolEngine.indexQuery(.trashSweep(index.handle), as: TreeChange.self), self.index === index else { return [] }
        if r.generation != generation { take(r) }
        return r.gone
    }

    private func take(_ r: TreeChange) {
        withAnimation(.hit) {
            generation = r.generation
            rootBytes = r.rootBytes
            trashBytes = r.trashBytes
            revision += 1
        }
    }

    private func readTrash(_ idx: SpaceIndex) async {
        guard let s = try? await ToolEngine.stats(idx.handle), index === idx, generation == s.generation, trashBytes != s.trashBytes else { return }
        withAnimation(.hit) { trashBytes = s.trashBytes }
    }

    /// 「只留在云端」之后：本机的大小减掉，节点还在。
    func evicted(_ ids: [UInt32]) async {
        await changes?.value
        guard let index, !ids.isEmpty,
              let r = try? await ToolEngine.indexQuery(.evicted(index.handle, ids), as: TreeChange.self), self.index === index else { return }
        withAnimation(.hit) {
            generation = r.generation
            rootBytes = r.rootBytes
            revision += 1
        }
    }

    func markMaybeStale() {
        if index != nil || summary != nil { maybeStale = true }
    }

    // MARK: 释放

    func pageAppeared(_ p: ToolPage) {
        guard p.usesIndex else { return }
        visiblePages.insert(p)
        idleRelease?.cancel()
        idleRelease = nil
    }

    func pageDisappeared(_ p: ToolPage) {
        guard p.usesIndex else { return }
        visiblePages.remove(p)
        guard visiblePages.isEmpty, index != nil else { return }
        idleRelease?.cancel()
        idleRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled, let self, self.visiblePages.isEmpty else { return }
            self.release(reason: "idle")
        }
    }

    /// 释放树，只留统计数字。下次要用时重新扫描。
    func release(reason: String) {
        guard index != nil, !isBuilding else { return }
        FrameMonitor.note("tools index released reason=\(reason)")
        index = nil
        status = .released
    }
}

/// 建树事件的收件箱：回调线程只往里放，主线程定时来取。
private final class ProgressInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: IndexProgressEvent?
    private var done: [IndexTopDoneEvent] = []

    /// 在引擎的回调线程上调用：解码也在这里做。
    func push(_ ev: ToolEvent) {
        switch ev.type {
        case "index_progress":
            guard let p = try? ev.decode(IndexProgressEvent.self) else { return }
            lock.lock(); latest = p; lock.unlock()
        case "index_top_done":
            guard let d = try? ev.decode(IndexTopDoneEvent.self) else { return }
            lock.lock(); done.append(d); lock.unlock()
        default:
            break
        }
    }

    func take() -> (IndexProgressEvent?, [IndexTopDoneEvent]) {
        lock.lock(); defer { lock.unlock() }
        let out = (latest, done)
        latest = nil
        done = []
        return out
    }
}

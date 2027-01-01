import AppKit
import Observation
import SwiftUI

// 「应用与残留」的状态。
//
// 打开页面时一步步填，列表不等最慢的那一步：
//   清点（约 0.1 秒，先用 Spotlight 记的大小顶着）→ 量应用本体 + 读签名（同时进行）→ 量全部应用的残留。
// 点开一个应用时，它的残留还没量到就单独先量它一个。所有大小都来自引擎；Spotlight 的数字从不参与删除判断。
//
// 每个应用一个 ListedApp（@Observable）：某个应用的大小到了，只重画它那一行。

/// 残留查询。比 LeftoversRequest 多带三样引擎认得、但那边没有的：包里助手的 id、权限状态、演示用的假 /Library。
struct AppLeftoversQuery: Encodable, Sendable {
    struct App: Encodable, Sendable {
        var bundleId: String
        var names: [String]
        var path: String?
        var teamId: String?
        var groups: [String]?
        var embeddedIds: [String]?
    }
    var home: String
    var job: UInt64
    var apps: [App]
    var installed: [App]
    var agents: [AgentRef]
    var fda: Bool?
    var systemLibrary: String?
}

struct AppLeftoversReport: Decodable, Sendable {
    @Lenient var apps: [AppLeftovers]
    var fda: Bool?
    @Lenient var cancelled: Bool
}

/// `app_leftovers` 事件：每个应用量完发一次。
struct AppLeftoversEvent: Decodable, Sendable {
    var index: Int
    var app: AppLeftovers
}

/// 为什么现在不能卸载（引擎核对的结果）。
struct UninstallBlocker: Equatable, Sendable {
    var code: String
    var reason: String
}

/// 明细里的横幅。
enum AppBanner: Equatable {
    /// 需要管理员权限：交给访达
    case needsAdmin(watching: Bool)
    /// 系统的「App 管理」权限挡住了移动
    case appManagement(watching: Bool)
    /// 应用在访达里被移走了，问要不要清理数据
    case gone
    /// 应用自己没开，但它的后台程序开着（引擎给的说明）
    case helperRunning(String)
    /// 退出失败：还有东西在运行
    case stillRunning(String)
    /// 重置之后设置还在系统缓存里
    case cachedPrefs
    /// 其他原因不能卸载
    case blocked(String)
}

@MainActor
@Observable
final class ListedApp: Identifiable {
    nonisolated let id: String
    var app: InstalledApp
    /// 引擎量的应用本体大小。
    var bundleBytes: Int64?
    var data: AppLeftovers?
    @ObservationIgnored var dataLoading = false
    /// 残留是什么时候看的。
    @ObservationIgnored var dataAt = Date.distantPast
    /// 同一个应用在别处的副本（路径）。它们也在用这份数据。
    @ObservationIgnored var copies: Set<String> = []
    /// 本体还没量，或者更新过要重量（旧数字先留着显示）。
    @ObservationIgnored var needsMeasure = true
    var signing: SigningInfo?
    var running = false
    var quitting = false
    /// 卸载时一起移走的残留。
    var checked: Set<String> = []
    /// 只重置数据时要移走的。
    var resetChecked: Set<String> = []
    /// 用户自己勾上的，和勾的时候那一行写着的提醒。默认勾上的不在里面。
    @ObservationIgnored private var byHand: [String: String] = [:]
    @ObservationIgnored private var resetByHand: [String: String] = [:]
    /// 在别处移走、清理掉的残留：放回来时知道该重新看哪个应用。
    @ObservationIgnored private(set) var taken: Set<String> = []
    /// 重新量到之后多了新的提醒（里面有了文稿、又有别的应用在用…）、勾选被收回的，还没告诉过用户。
    @ObservationIgnored private var withdrawn: [String: Leftover] = [:]
    var blocker: UninstallBlocker?
    var banner: AppBanner?
    /// 应用已经在访达里被移走，只剩数据：列表刷新时先留着这一行。
    var gone = false
    /// 图标已经散掉（卸载动画）。
    var iconGone = false
    /// 「退出」时替它停掉的启动项（label）。卸载后撤销时要重新加载它们。
    @ObservationIgnored var stoppedAgents: Set<String> = []

    init(_ app: InstalledApp) {
        id = app.path
        self.app = app
    }

    var dataBytes: Int64 { data?.items.reduce(0) { $0 + $1.bytes } ?? 0 }
    /// 应用本体。没量好之前用 Spotlight 记的顶着。
    var bodyBytes: Int64? { gone ? 0 : bundleBytes ?? app.spotlightBytes }
    /// 列表里的大小：本体加残留。本体还没有数字时不显示。
    var totalBytes: Int64? { bodyBytes.map { $0 + dataBytes } }
    /// 没有完全磁盘访问权限、看不到大小的残留有几项。有的话，合计都只是「至少」。
    var hidden: Int { data?.items.reduce(0) { $0 + ($1.sizeHidden ? 1 : 0) } ?? 0 }
    /// 合计写成一句：「2.1 GB」「至少 2.1 GB」。
    var totalText: String? { totalBytes.map { (hidden > 0 ? "至少 " : "") + Bytes.format($0) } }

    /// 引擎不建议勾它的理由；建议勾就是空的。
    private static func caution(_ it: Leftover) -> String { it.preselect ? "" : it.note ?? it.match }

    /// 用户点了一下某一行。
    func toggle(_ path: String, reset: Bool) {
        let seen = data?.items.first { $0.path == path }.map(Self.caution) ?? ""
        if reset {
            resetChecked.formSymmetricDifference([path])
            resetByHand[path] = resetChecked.contains(path) ? seen : nil
        } else {
            checked.formSymmetricDifference([path])
            byHand[path] = checked.contains(path) ? seen : nil
        }
    }

    /// 刚被收回勾选的（只给一次）。
    func takeWithdrawn() -> [Leftover] {
        defer { withdrawn = [:] }
        return withdrawn.values.sorted { $0.path < $1.path }
    }

    /// 残留到了（或者重新量过了）：新出现的按默认规则勾；已经在列表里的只会收回，不会替用户勾上。
    /// 引擎不再建议勾（里面有了文稿、又有别的应用在用）的收回来，除非用户就是看着这条提醒勾上的。
    func apply(_ found: AppLeftovers) {
        var d = found
        // 不在「资源库」里的（/Library/LaunchAgents 之类）属于系统管理员：只列出来，不给勾
        let mine = ToolEnv.home + "/Library/"
        let foreign = d.items.filter { !$0.path.hasPrefix(mine) }
        if !foreign.isEmpty {
            d.items.removeAll { !$0.path.hasPrefix(mine) }
            d.readonly += foreign.filter { f in !d.readonly.contains { $0.path == f.path } }.map { .init(path: $0.path, reason: "needs_admin") }
        }
        let first = data == nil
        let old = Set(data?.items.map(\.path) ?? [])
        let now = Set(d.items.map(\.path))
        data = d
        dataAt = Date()
        for it in d.items {
            let c = LeftoverCategory(kind: it.kind)
            if first || !old.contains(it.path) {
                if it.preselect { checked.insert(it.path) }
                if c.resetByDefault, it.preselect { resetChecked.insert(it.path) }
            } else if !it.preselect {
                let why = Self.caution(it)
                if checked.contains(it.path), byHand[it.path] != why { checked.remove(it.path); withdrawn[it.path] = it }
                if resetChecked.contains(it.path), resetByHand[it.path] != why { resetChecked.remove(it.path); withdrawn[it.path] = it }
            }
        }
        checked.formIntersection(now)
        resetChecked.formIntersection(now)
        taken.subtract(now)
    }

    /// 残留里的东西在别处被移走、清理、放回了：行和大小跟着变。返回有没有变。
    func follow(_ change: SpaceChange) -> Bool {
        var hit = false
        let inside = change.delta(inside: id)
        if inside != 0, let n = bundleBytes {
            bundleBytes = max(0, n + inside)
            hit = true
        }
        guard var d = data else { return hit }
        if change.left {
            let out = Set(d.items.lazy.map(\.path).filter(change.covering.covers))
            if !out.isEmpty {
                d.items.removeAll { out.contains($0.path) }
                checked.subtract(out)
                resetChecked.subtract(out)
                taken.formUnion(out)
                hit = true
            }
        }
        for i in d.items.indices {
            let n = change.delta(inside: d.items[i].path)
            guard n != 0 else { continue }
            d.items[i].bytes = max(0, d.items[i].bytes + n)
            hit = true
        }
        if d != data { data = d }
        return hit
    }
}

/// 列表里的一节。
struct AppSection: Identifiable {
    var id: String
    var title: String
    var entries: [ListedApp]
}

@MainActor
@Observable
final class AppsModel: ToolPageModel {
    enum Tab: String, CaseIterable { case installed, orphans }
    enum Sort: String, CaseIterable {
        case size, name, used
        var title: String {
            switch self {
            case .size: return "大小"
            case .name: return "名称"
            case .used: return "上次打开"
            }
        }
    }
    enum Load { case idle, loading, ready }

    @ObservationIgnored unowned let tools: ToolsModel
    @ObservationIgnored let inventory = AppInventory()
    let uninstall = UninstallFlow()
    @ObservationIgnored private(set) lazy var orphans = OrphansModel(apps: self)

    var tab = Tab.installed
    private(set) var load = Load.idle
    /// 后台还在量应用或残留。
    private(set) var measuring = false
    private(set) var entries: [ListedApp] = []
    private(set) var sections: [AppSection] = []
    /// 列表里从上到下的顺序（键盘上下键用）。
    var visible: [ListedApp] { sections.flatMap(\.entries) }
    private(set) var selected: ListedApp?
    /// 列表上打了勾、要一起卸载的（路径）。
    private(set) var ticked: Set<String> = []
    /// 明细正在挑「只重置数据」。
    var resetting = false
    /// 刚卸载完的一句话（没有选中应用时显示在右边）。
    private(set) var farewell: String?
    private(set) var farewellKept = false
    var search = "" { didSet { if search != oldValue { arrange(animated: true, short: true) } } }
    var sort = Sort.size { didSet { if sort != oldValue { arrange(animated: true) } } }

    /// 清点的结果，无主残留也要用。
    @ObservationIgnored private(set) var snapshot = AppInventorySnapshot()
    @ObservationIgnored private(set) var agents: [LaunchItem] = []
    @ObservationIgnored private var embedded: [String: [String]] = [:]
    @ObservationIgnored private var scannedAt = Date.distantPast
    /// 最近一次清点的签名和助手 id 都读完了。
    @ObservationIgnored private var settled = false
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var jobs: Set<UInt64> = []
    @ObservationIgnored private var signingTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var runningRefresh: Task<Void, Never>?
    @ObservationIgnored private var watches: [String: Task<Void, Never>] = [:]

    init(tools: ToolsModel) {
        self.tools = tools
        uninstall.apps = self
        tools.undo.agentRestorer = Launchctl.restorer
    }

    /// 页面第一次出现时调用：注册 ⌘R、侧栏数字、自动演示，开始监听应用的启动和退出。
    func activate() {
        guard observers.isEmpty else { return }
        tools.register(self, for: .apps)
        tools.registerAutopilot(.apps) { [weak self] args in await self?.autopilot(args) }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.runningChanged() }
            })
        }
    }

    /// 每次进到这一页。第一次完整地读；之后只重新清点（约 0.1 秒），新出现的应用再单独量。
    func appear() {
        activate()
        if load == .idle {
            reload(remeasure: false)
        } else if !measuring, Date().timeIntervalSince(scannedAt) > 20 {
            reload(remeasure: false)
        } else {
            runningChanged()
        }
        for e in entries where e.gone {
            Task { if await !cameBack(e) { watchReturn(e) } }
        }
    }

    // MARK: ToolPageModel

    func rescan() {
        if tab == .orphans { orphans.scan() } else { reload(remeasure: true) }
    }

    func stop() {
        orphans.stop()
        gen += 1
        cancelJobs()
        measuring = false
        if load == .loading { load = entries.isEmpty ? .idle : .ready }
        arrange(animated: true)
    }

    var isBusy: Bool { measuring || load == .loading || orphans.isScanning }

    var badge: String? { load == .ready ? "\(entries.count)" : nil }

    // MARK: 读取

    func reload(remeasure: Bool) {
        gen += 1
        let g = gen
        cancelJobs()
        if entries.isEmpty { load = .loading }
        measuring = true
        settled = false
        Task {
            async let snapTask = inventory.scan()
            async let agentTask = Task.detached(priority: .userInitiated) { LaunchAgentReader.readAll() }.value
            let (snap, agents) = await (snapTask, agentTask)
            guard g == gen else { return }
            self.agents = agents
            accept(snap, remeasure: remeasure)
            scannedAt = Date()
            runningChanged()
            // 签名和本体大小互不等待；残留要等签名（共享容器写在授权里）
            let signing = Task { await self.readSigning(g) }
            signingTask = signing
            async let bodies: Void = measureBodies(g)
            await signing.value
            guard g == gen else { return }
            settled = true
            await bodies
            guard g == gen else { return }
            arrange(animated: true)
            await findCopies(g)
            await measureLeftovers(g)
            guard g == gen else { return }
            measuring = false
            arrange(animated: true)
            tools.badgeChanged()
        }
    }

    private func cancelJobs() {
        jobs.forEach(Job.cancel)
        jobs = []
    }

    /// 换上新的清点结果。身份没变的应用沿用原来的 ListedApp：大小、勾选都还在。
    private func accept(_ snap: AppInventorySnapshot, remeasure: Bool) {
        snapshot = snap
        let old = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var next: [ListedApp] = snap.apps.map { a in
            if let e = old[a.path], e.app.ino == a.ino, !e.gone {
                if remeasure || e.app.modified != a.modified { e.needsMeasure = true }
                e.app = a
                return e
            }
            return ListedApp(a)
        }
        // 只剩数据、还在等用户回答的：留着。它挪到别处、又出现在清单里了就不用了
        next += entries.filter { e in e.gone && !snap.apps.contains { $0.id == e.id || $0.bundleID.caseInsensitiveCompare(e.app.bundleID) == .orderedSame } }
        entries = next
        remeasureAll = remeasure
        if let s = selected {
            if let e = next.first(where: { $0.id == s.id }) {
                if e !== s { selected = e; prepare(e) }
            } else {
                withAnimation(.hit) { selected = nil }
            }
        }
        load = .ready
        arrange(animated: !old.isEmpty)
        tools.badgeChanged()
    }

    @ObservationIgnored private var remeasureAll = false

    private func readSigning(_ g: Int) async {
        let signed = await inventory.signing(for: entries.map(\.app))
        let bundles = snapshot.bundles
        let embedded = await Task.detached(priority: .userInitiated) { AppInventory.embeddedIDs(in: bundles) }.value
        guard g == gen else { return }
        self.embedded = embedded
        var hidden = Set<String>()
        for e in entries {
            guard let s = signed[e.id] else { continue }
            if e.signing != s { e.signing = s }
            if s.isApple { hidden.insert(e.id) }
        }
        if !hidden.isEmpty {
            entries.removeAll { hidden.contains($0.id) }
            if let s = selected, hidden.contains(s.id) { selected = nil }
            arrange(animated: true)
            tools.badgeChanged()
        }
    }

    /// 无主残留要用：清点、签名、包里助手的 id 都到齐，而且是 10 秒之内刚读的（中途装上的应用不能算没有主人）。
    /// wanted 变成 false 时放弃，返回 false。maxAge：动手之前再看一次时给 0，一定重新清点（约 0.2 秒）。
    func inventoryReady(maxAge: TimeInterval = 10, while wanted: () -> Bool) async -> Bool {
        if load != .ready || Date().timeIntervalSince(scannedAt) >= maxAge || (!settled && !measuring) { reload(remeasure: false) }
        while !settled {
            guard wanted() else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return wanted()
    }

    /// 量应用本体：引擎多线程量，量完一个报一个。
    private func measureBodies(_ g: Int) async {
        let todo = entries.filter { $0.needsMeasure && !$0.gone }
        guard !todo.isEmpty else { return }
        let byPath = Dictionary(uniqueKeysWithValues: todo.map { ($0.id, $0) })
        let job = Job.begin()
        jobs.insert(job)
        let (stream, sink) = AsyncStream<MeasuredEvent>.makeStream()
        let call = Task { () -> MeasureResult? in
            defer { sink.finish() }
            return try? await ToolEngine.measure(paths: todo.map(\.id), job: job) { ev in
                if ev.type == "measured", let m = try? ev.decode(MeasuredEvent.self) { sink.yield(m) }
            }
        }
        func store(_ path: String, _ bytes: Int64) {
            guard let e = byPath[path] else { return }
            e.needsMeasure = false
            if e.bundleBytes != bytes { e.bundleBytes = bytes }
        }
        for await m in stream where g == gen { store(m.path, m.bytes) }
        let r = await call.value
        jobs.remove(job)
        guard g == gen, let r, !r.cancelled else { return }
        for m in r.items where !m.missing { store(m.path, m.bytes) }
    }

    private func query(for wanted: [ListedApp], job: UInt64) -> AppLeftoversQuery {
        let groups = Dictionary(entries.map { ($0.app.bundleID.lowercased(), $0.signing?.groups ?? []) },
                                uniquingKeysWith: { $0 + $1 })
        func app(_ e: ListedApp) -> AppLeftoversQuery.App {
            .init(bundleId: e.app.bundleID, names: e.app.matchNames, path: e.id, teamId: e.signing?.teamID,
                  groups: e.signing?.groups, embeddedIds: embedded[e.id])
        }
        // 装着的全部应用（含不显示的）：用来排除别的应用的东西。只剩数据的那个应用已经不在 snapshot 里。
        var installed = snapshot.installed.map {
            AppLeftoversQuery.App(bundleId: $0.bundleId, names: $0.names, path: $0.path, groups: groups[$0.bundleId.lowercased()])
        }
        // 同一个应用放在别处的副本（下载文件夹、外接盘…）：清点只看应用文件夹，看不到它们
        let known = Set(snapshot.installed.compactMap(\.path))
        for e in wanted {
            installed += e.copies.subtracting(known).sorted().map { .init(bundleId: e.app.bundleID, names: [], path: $0) }
        }
        let access = tools.permissions.fullDiskAccess
        return AppLeftoversQuery(home: ToolEnv.home, job: job, apps: wanted.map(app), installed: installed,
                                 agents: agents.map(\.ref), fda: access == .unknown ? nil : access == .granted,
                                 systemLibrary: ToolEnv.fakeHome.map { $0 + "/SystemLibrary" })
    }

    private func runQuery(_ wanted: [ListedApp], each: @escaping @MainActor (Int, AppLeftovers) -> Void) async -> Bool {
        guard !wanted.isEmpty else { return true }
        let job = Job.begin()
        jobs.insert(job)
        let q = query(for: wanted, job: job)
        let (stream, sink) = AsyncStream<AppLeftoversEvent>.makeStream()
        let call = Task { () -> AppLeftoversReport? in
            defer { sink.finish() }
            do {
                return try await ToolEngine.run(.leftovers, q, as: AppLeftoversReport.self) { ev in
                    if ev.type == "app_leftovers", let e = try? ev.decode(AppLeftoversEvent.self) { sink.yield(e) }
                }
            } catch {
                FrameMonitor.note("apps leftovers failed \(error.localizedDescription)")
                return nil
            }
        }
        var seen = Set<Int>()
        for await e in stream where wanted.indices.contains(e.index) {
            seen.insert(e.index)
            each(e.index, e.app)
        }
        let r = await call.value
        jobs.remove(job)
        guard let r, !r.cancelled else { return false }
        for (i, a) in r.apps.enumerated() where wanted.indices.contains(i) && !seen.contains(i) { each(i, a) }
        return true
    }

    /// 全部应用的残留。查一个和查全部的匹配代价几乎一样，时间都在量大小上。
    private func measureLeftovers(_ g: Int) async {
        let again = remeasureAll
        remeasureAll = false
        let todo = entries.filter { (again || $0.data == nil || ($0 === selected && isOld($0))) && !$0.gone }
        _ = await runQuery(todo) { [weak self] i, a in
            guard let self, g == self.gen else { return }
            todo[i].apply(a)
        }
    }

    /// 看过一阵子了：里面可能多了文稿，也可能又装了一份。
    private func isOld(_ e: ListedApp) -> Bool { Date().timeIntervalSince(e.dataAt) > 60 }

    /// 每个应用在别处还有没有副本：一次问完，在后台。
    private func findCopies(_ g: Int) async {
        let list = entries
        let ids = list.map(\.app.bundleID)
        let found = await Task.detached(priority: .userInitiated) { AppCopies.find(ids) }.value
        guard g == gen else { return }
        for e in list { e.copies = Set(found[e.app.bundleID.lowercased()] ?? []).subtracting([e.id]) }
    }

    /// 单独查一个应用（点开它时、重置之后、撤销之后，卸载和重置动手之前）。返回有没有查成。
    /// fresh：正在查的那一次不算，等它完了再重新查，启动项和别处的副本也重新看。
    @discardableResult
    func refreshLeftovers(_ e: ListedApp, fresh: Bool = false) async -> Bool {
        while e.dataLoading {
            guard fresh else { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        e.dataLoading = true
        defer { e.dataLoading = false }
        await signingTask?.value
        async let places = AppCopies.places(e.app.bundleID)
        if fresh { agents = await Task.detached(priority: .userInitiated) { LaunchAgentReader.readAll() }.value }
        e.copies = await places.subtracting([e.id])
        return await runQuery([e]) { _, a in withAnimation(.hit) { e.apply(a) } }
    }

    // MARK: 排序和分组

    func arrange(animated: Bool, short: Bool = false) {
        let text = search.trimmingCharacters(in: .whitespaces)
        let hits = text.isEmpty ? entries : entries.filter {
            $0.app.name.localizedCaseInsensitiveContains(text) || $0.app.bundleID.localizedCaseInsensitiveContains(text)
                || $0.app.matchNames.contains { $0.localizedCaseInsensitiveContains(text) }
        }
        func byName(_ a: ListedApp, _ b: ListedApp) -> Bool {
            let r = a.app.name.localizedStandardCompare(b.app.name)
            return r == .orderedSame ? a.id < b.id : r == .orderedAscending
        }
        let sorted: [ListedApp]
        switch sort {
        case .name: sorted = hits.sorted(by: byName)
        case .size: sorted = hits.sorted { a, b in
            let (x, y) = (a.totalBytes ?? -1, b.totalBytes ?? -1)
            return x == y ? byName(a, b) : x > y
        }
        // 最久没打开的在前；没有记录的放最后
        case .used: sorted = hits.sorted { a, b in
            let (x, y) = (a.app.lastUsed ?? .distantFuture, b.app.lastUsed ?? .distantFuture)
            return x == y ? byName(a, b) : x < y
        }
        }
        var next: [AppSection] = []
        if text.isEmpty {
            let now = Date()
            let stale = sorted.filter { $0.app.isStale(now: now) }
            let rest = sorted.filter { !$0.app.isStale(now: now) }
            if !stale.isEmpty { next.append(AppSection(id: "stale", title: "很久没打开", entries: stale)) }
            if !rest.isEmpty { next.append(AppSection(id: "rest", title: stale.isEmpty ? "全部" : "其他应用", entries: rest)) }
        } else if !sorted.isEmpty {
            next = [AppSection(id: "hits", title: "搜索结果", entries: sorted)]
        }
        guard next.map(\.id) != sections.map(\.id) || next.map({ $0.entries.map(\.id) }) != sections.map({ $0.entries.map(\.id) })
            || zip(next, sections).contains(where: { zip($0.entries, $1.entries).contains { $0 !== $1 } }) else { return }
        withAnimation(animated ? (short ? .hitShort : .hit) : nil) { sections = next }
    }

    // MARK: 在列表上打勾，一次卸载几个

    /// 能不能勾：正在运行的先退出，要管理员权限的在这里卸载不了，已经移走的只剩数据。
    func canTick(_ e: ListedApp) -> Bool { !e.running && !e.gone && e.app.movable }
    func isTicked(_ e: ListedApp) -> Bool { ticked.contains(e.id) && canTick(e) }
    /// 勾着的，不管搜索现在列没列出来。
    var tickedApps: [ListedApp] { entries.filter(isTicked) }
    var tickCheck: CategoryState.Check { .init(visible.lazy.filter { self.canTick($0) }.map { self.isTicked($0) }) }

    func tick(_ e: ListedApp) {
        guard !uninstall.busy else { return }
        guard canTick(e) else {
            Sound.play(.deny)
            return tools.undo.notice("\(e.app.name) 现在不能勾", detail: e.gone ? "它已经移走了，只剩数据，点开它单独清理" : e.running ? "它正在运行，先退出它" : "需要管理员权限，点开它看怎么移走", warning: true)
        }
        Sound.play(.click, volume: 0.5)
        ticked.formSymmetricDifference([e.id])
    }

    /// 勾上列出来的全部（搜索时只管搜到的），已经全勾着就全去掉。
    func tickAll() {
        guard !uninstall.busy else { return }
        let list = visible.filter(canTick).map(\.id)
        guard !list.isEmpty else { return Sound.play(.deny) }
        Sound.play(.click, volume: 0.5)
        if tickCheck == .on { ticked.subtract(list) } else { ticked.formUnion(list) }
    }

    func untick(_ ids: Set<String>) { ticked.subtract(ids) }

    /// 几个一起卸载完：右边换成一句话。
    func say(farewell note: String) {
        withAnimation(.hit) {
            if let s = selected, !entries.contains(where: { $0 === s }) { selected = nil }
            if selected == nil { farewell = note; farewellKept = false }
        }
        if selected != nil { tools.undo.notice(note) }
    }

    // MARK: 选择

    func select(_ e: ListedApp?, sound: Bool = true) {
        guard e !== selected else { return }
        guard !uninstall.busy else { return }
        if sound { Sound.play(.click, volume: 0.5) }
        withAnimation(.hit) {
            selected = e
            resetting = false
            farewell = nil
        }
        if let e { prepare(e) }
    }

    func moveSelection(_ d: Int) -> ListedApp? {
        let list = visible
        guard !list.isEmpty else { return nil }
        let i = selected.flatMap { s in list.firstIndex { $0 === s } }
        let n = max(0, min(list.count - 1, (i ?? (d > 0 ? -1 : list.count)) + d))
        if n != i {
            Sound.tick()
            select(list[n], sound: false)
        }
        return list[n]
    }

    /// 点开一个应用：残留还没有就先量它，再问引擎现在能不能卸载。
    private func prepare(_ e: ListedApp) {
        Task {
            if e.gone, await cameBack(e) { return }
            if e.data == nil || isOld(e) { await refreshLeftovers(e) }
            if selected === e { await vet(e) }
        }
    }

    /// 问引擎：现在能不能移走它。只读。结果写进 blocker。
    @discardableResult
    func vet(_ e: ListedApp) async -> UninstallBlocker? {
        guard !e.gone else { return nil }
        let running = await RunningApps.current()
        e.running = running.contains { RunningApps.inside($0.path, e.id) }
        var found: UninstallBlocker?
        if e.running {
            found = UninstallBlocker(code: "running", reason: "\(e.app.name) 正在运行，先退出它")
        } else {
            let req = TrashCheckRequest(
                home: ToolEnv.home, purpose: .uninstall,
                items: [.init(path: e.id, dev: e.app.dev, ino: e.app.ino, bundleId: e.app.bundleID)],
                runningBundlePaths: running.map(\.path), runningBundleIds: running.compactMap(\.bundleID),
                selfBundle: ToolEnv.canonical(Bundle.main.bundlePath), appRoots: ToolEnv.isFakeHome ? ToolEnv.appRoots : nil,
                // 它自己的启动项一直开着是常态，卸载时会先停掉
                stoppingPrograms: ownAgents(e).compactMap(\.arguments.first))
            if let r = try? await ToolEngine.trashCheck(req) {
                found = r.refused.first.map { x in
                    // 应用没开、是它的后台程序开着：说清楚是哪一个
                    let helper = x.code == "running" ? x.by.map { ($0 as NSString).lastPathComponent } : nil
                    return UninstallBlocker(code: x.code, reason: helper.map { "它的后台程序“\($0)”还在运行，先退出它才能卸载" } ?? x.reason)
                }
            } else if !e.app.movable {
                found = UninstallBlocker(code: "needs_admin", reason: "需要管理员权限")
            }
        }
        withAnimation(.hit) {
            if e.blocker != found { e.blocker = found }
            switch (found?.code, e.banner) {
            // 正在等访达那边、或者正显示结果的横幅不去动它
            case (_, .gone), (_, .needsAdmin(watching: true)), (_, .appManagement(watching: true)): break
            case ("needs_admin", _), ("not_owner", _): e.banner = .needsAdmin(watching: false)
            case ("running", .stillRunning): break
            case ("running", _): e.banner = e.running ? nil : .helperRunning(found?.reason ?? "")
            case (nil, .cachedPrefs), (nil, .appManagement): break
            case (nil, _): e.banner = nil
            case (_, _): e.banner = .blocked(found?.reason ?? "")
            }
        }
        return found
    }

    // MARK: 正在运行

    private func runningChanged() {
        runningRefresh?.cancel()
        runningRefresh = Task {
            // 一个应用启动时会接连来好几个通知
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let now = await RunningApps.current()
            guard !Task.isCancelled else { return }
            for e in entries {
                let on = now.contains { RunningApps.inside($0.path, e.id) }
                guard e.running != on else { continue }
                withAnimation(.hit) { e.running = on }
                if on { uninstall.appLaunched(e) }
                if e === selected { await vet(e) }
            }
        }
    }

    /// 礼貌地请它退出，最多等 5 秒，绝不强制结束。包里的后台助手如果是启动项拉起来的，停掉那个启动项。
    func quit(_ e: ListedApp) {
        guard !e.quitting else { return }
        Sound.play(.click, volume: 0.6)
        withAnimation(.hitShort) { e.quitting = true; e.banner = nil }
        Task {
            RunningApps.askToQuit(under: e.id)
            for _ in 0..<25 {
                if await !RunningApps.current().contains(where: { RunningApps.inside($0.path, e.id) }) { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            var left = (try? await ToolEngine.procs(under: [e.id])) ?? []
            if !left.isEmpty {
                for a in ownAgents(e) {
                    let r = await Launchctl.shared.bootout(label: a.label, plist: a.plist)
                    if r.wasLoaded, r.result.isOK { e.stoppedAgents.insert(a.label) }
                }
                left = (try? await ToolEngine.procs(under: [e.id])) ?? []
            }
            let blocked = await vet(e)
            withAnimation(.hit) {
                e.quitting = false
                if e.running || blocked?.code == "running" {
                    let name = left.first.map { $0.name.isEmpty ? ($0.path as NSString).lastPathComponent : $0.name }
                    e.banner = .stillRunning(name ?? e.app.name)
                }
            }
            Sound.play(e.running || blocked?.code == "running" ? .deny : .click, volume: 0.7)
        }
    }

    /// 程序在这个应用包里的、当前用户自己的启动项。
    private func ownAgents(_ e: ListedApp) -> [LaunchItem] {
        agents.filter { $0.scope == .user && !$0.label.isEmpty && ($0.arguments.first.map { RunningApps.inside($0, e.id) } ?? false) }
    }

    // MARK: 在访达里移走

    /// 在访达里选中应用，然后每 2 秒看一次它还在不在，最多 2 分钟；连续三次都不在（更新时会空一下），
    /// 也没有挪到别处，才问要不要清理数据。问的时候继续看着：它又回来了就把问题收回去。
    func removeInFinder(_ e: ListedApp) {
        Sound.play(.click, volume: 0.6)
        reveal(e.id)
        withAnimation(.hitShort) {
            if case .appManagement = e.banner { e.banner = .appManagement(watching: true) } else { e.banner = .needsAdmin(watching: true) }
        }
        watches[e.id]?.cancel()
        watches[e.id] = Task { [weak self, weak e] in
            var misses = 0
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(misses > 0 ? 1 : 2))
                guard !Task.isCancelled, let self, let e else { return }
                var st = stat()
                guard lstat(e.id, &st) != 0, errno == ENOENT else { misses = 0; continue }
                misses += 1
                guard misses >= 3 else { continue }
                let places = await AppCopies.places(e.app.bundleID)
                guard !Task.isCancelled else { return }
                self.watches[e.id] = nil
                if let to = places.sorted().first { return self.movedAway(e, to: to) }
                // 量残留时它不能再算「装着的」，不然它自己的东西会被当成别人也在用
                self.snapshot.installed.removeAll { $0.path == e.id }
                Sound.play(.found)
                withAnimation(.hit) {
                    e.gone = true
                    e.blocker = nil
                    e.banner = .gone
                }
                self.select(e, sound: false)
                self.watchReturn(e)
                return
            }
            guard let self, let e else { return }
            self.watches[e.id] = nil
            withAnimation(.hitShort) {
                if case .appManagement = e.banner { e.banner = .appManagement(watching: false) } else { e.banner = .needsAdmin(watching: false) }
            }
        }
    }

    /// 没有移走，只是换了个地方：数据它还要用。
    private func movedAway(_ e: ListedApp, to path: String) {
        withAnimation(.hit) { e.gone = false; e.banner = nil }
        tools.undo.notice("\(e.app.name) 挪了地方", detail: "现在在 \(ToolEnv.folder(of: path))，它的数据没有动")
        reload(remeasure: false)
    }

    /// 「已经移走了」还显示着的时候，看着它有没有回来。离开这一页就不看了，回来时再看。
    private func watchReturn(_ e: ListedApp) {
        watches[e.id]?.cancel()
        watches[e.id] = Task { [weak self, weak e] in
            while true {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, let e, e.gone, self.tools.current == .apps, self.entries.contains(where: { $0 === e }) else { return }
                if !self.uninstall.busy, AppCopies.exists(e.id), await self.cameBack(e) { return }
            }
        }
    }

    /// 以为已经移走的应用是不是又回来了（放回来了、更新完了、挪到了别处）。回来了就收回「已经移走」，说一声，数据不动。
    func cameBack(_ e: ListedApp) async -> Bool {
        guard e.gone else { return false }
        let places = await AppCopies.places(e.app.bundleID)
        guard places.contains(e.id) || AppCopies.exists(e.id) else {
            guard let to = places.sorted().first else { return false }
            movedAway(e, to: to)
            return true
        }
        withAnimation(.hit) { e.gone = false; e.banner = nil }
        tools.undo.notice("\(e.app.name) 又回来了", detail: "它的数据没有动")
        reload(remeasure: false)
        return true
    }

    /// 只剩数据的应用：用户说先留着。
    func keepData(_ e: ListedApp) {
        Sound.play(.click, volume: 0.5)
        drop(e, note: "\(e.app.name) 的数据先留着", kept: true)
    }

    func reveal(_ path: String) {
        if TestMode.skips("reveal \(path)") { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openAppManagementSettings() {
        if TestMode.skips("open app management settings") { return }
        tools.permissions.openAppManagementSettings()
    }

    func openFullDiskAccessSettings() {
        if TestMode.skips("open full disk access settings") { return }
        tools.openFullDiskAccessSettings()
    }

    // MARK: 卸载之后

    /// 卸载完（在 sink 的打点调用）：这一行的高度用 .hit 收起，右边换成一句话。
    /// kept：只是从列表里拿掉，什么都没移走。
    func drop(_ e: ListedApp, note: String?, kept: Bool = false) {
        entries.removeAll { $0 === e }
        ticked.remove(e.id)
        snapshot.apps.removeAll { $0.path == e.id }
        withAnimation(.hit) {
            if selected === e { selected = nil }
            resetting = false
            farewell = note
            farewellKept = kept
        }
        arrange(animated: true)
        tools.badgeChanged()
    }

    // MARK: 别处移走、放回、清理掉了（SpaceChange）

    /// 残留行、大小、应用本身都跟着变，不管是在哪一页做的，也不管这一页开没开着。
    func follow(_ change: SpaceChange) {
        guard change.left || change.back else { return }
        orphans.follow(change)
        guard load != .idle else { return }
        // 正在卸载、重置的那一个由 UninstallFlow 收尾（动画和说法都在那里）
        let busy = uninstall.target
        let moved = withAnimation(.hit) { entries.filter { $0 !== busy && $0.follow(change) } }
        if change.left {
            let lost = entries.filter { $0 !== busy && !$0.gone && change.covering.covers($0.id) }
            for e in lost {
                snapshot.installed.removeAll { $0.path == e.id }
                drop(e, note: nil)
            }
            if !lost.isEmpty { scannedAt = .distantPast }
        } else {
            farewell = nil
            let mine = change.items.filter { $0.path.hasPrefix(ToolEnv.home + "/Library/") }
            let ids = Set(mine.flatMap { Self.dotPrefixes(($0.path as NSString).lastPathComponent.lowercased()) })
            // 放回来的残留属于还在列表里的应用（重置后撤销，在星图里移走又撤销）：重新看它
            for e in entries where e !== busy && e.data != nil {
                if e === selected || ids.contains(e.app.bundleID.lowercased()) || e.taken.contains(where: change.covering.covers) {
                    Task { await refreshLeftovers(e) }
                }
            }
            // 放回来的是应用或启动项：重新清点
            let roots = ToolEnv.appRoots.map { $0 + "/" } + [LaunchItem.Scope.user, .everyone].compactMap(LaunchAgentReader.directory).map { $0 + "/" }
            if change.items.contains(where: { i in i.page == .apps || i.page == .startup || roots.contains { i.path.hasPrefix($0) } }) {
                reload(remeasure: false)
            }
        }
        if !moved.isEmpty { arrange(animated: true) }
    }

    /// `com.foo.app.plist` 前面的每一段：`com`、`com.foo`、`com.foo.app`…，用来认它可能是哪个 id 的。
    nonisolated private static func dotPrefixes(_ name: String) -> [String] {
        var out = [name]
        for i in name.indices where name[i] == "." { out.append(String(name[..<i])) }
        return out
    }

    /// 「和 X 共用」里的 X：装着的应用显示名字。
    func displayName(ofBundleID id: String) -> String? {
        entries.first { $0.app.bundleID.caseInsensitiveCompare(id) == .orderedSame }?.app.name
            ?? snapshot.installed.first { $0.bundleId.caseInsensitiveCompare(id) == .orderedSame }?.names.first
    }

    /// 明细里的行，按类别排好。重置时不列启动项和共用的 id。
    func rows(_ e: ListedApp, resetting: Bool, focus: String? = nil) -> [(LeftoverCategory, [LeftoverRowModel])] {
        let picked = resetting ? e.resetChecked : e.checked
        var out: [LeftoverCategory: [LeftoverRowModel]] = [:]
        for it in e.data?.items ?? [] {
            let c = LeftoverCategory(kind: it.kind)
            if resetting, c == .agent { continue }
            var why = LeftoverRowModel.reason(it, appID: e.app.bundleID, copy: copyPlace(e), name: displayName(ofBundleID:))
            if resetting, why == nil { why = c.resetCaution }
            out[c, default: []].append(LeftoverRowModel(item: it, category: c, reason: why, checked: picked.contains(it.path),
                                                        focused: it.path == focus))
        }
        // 每一类里：确定相关的在前，再按大小
        return LeftoverCategory.allCases.compactMap { c in
            out[c].map { (c, $0.sorted { a, b in a.sure == b.sure ? a.item.bytes > b.item.bytes : a.sure }) }
        }
    }

    func toggle(_ path: String, in e: ListedApp) {
        guard !uninstall.busy else { return }
        Sound.play(.click, volume: 0.5)
        e.toggle(path, reset: resetting)
    }

    /// 另一份副本放在哪个文件夹。
    func copyPlace(_ e: ListedApp) -> String? {
        e.copies.sorted().first.map { ToolEnv.folder(of: $0) }
    }

    /// 无主残留要用的「装着的 id」，加上包里自带的助手。
    var installedIDs: Set<String> {
        var out = Set(snapshot.installed.map(\.bundleId))
        embedded.values.forEach { out.formUnion($0) }
        return out
    }
}

// MARK: - 正在运行的应用

/// 正在运行的应用包。假家目录模式下看 `$GLEAM_HOME/running-apps.json`（一个路径数组，相对假家目录），
/// 从不去看、更不去退出真实的应用。
enum RunningApps {
    struct App: Sendable, Hashable { var path: String; var bundleID: String? }

    static func inside(_ path: String, _ bundle: String) -> Bool { path == bundle || path.hasPrefix(bundle + "/") }

    private static var fakeFile: String? { ToolEnv.fakeHome.map { $0 + "/running-apps.json" } }

    static func current() async -> [App] {
        await Task.detached(priority: .userInitiated) { now() }.value
    }

    static func now() -> [App] {
        if let f = fakeFile {
            let list = FileManager.default.contents(atPath: f).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            return list.map { p in
                let path = ToolEnv.canonical(p.hasPrefix("/") ? p : ToolEnv.home + "/" + p)
                return App(path: path, bundleID: AppInventory.infoDictionary(path)?["CFBundleIdentifier"] as? String)
            }
        }
        return NSWorkspace.shared.runningApplications.compactMap { r in
            r.bundleURL.map { App(path: ToolEnv.canonical($0.path), bundleID: r.bundleIdentifier) }
        }
    }

    /// 请包在 bundle 里的应用退出（terminate，不强制）。
    @MainActor
    static func askToQuit(under bundle: String) {
        if let f = fakeFile {
            let left = now().filter { !inside($0.path, bundle) }.map(\.path)
            try? JSONEncoder().encode(left).write(to: URL(fileURLWithPath: f))
            return
        }
        guard !TestMode.skips("quit \(bundle)") else { return }
        for r in NSWorkspace.shared.runningApplications {
            if let p = r.bundleURL.map({ ToolEnv.canonical($0.path) }), inside(p, bundle) { r.terminate() }
        }
    }
}

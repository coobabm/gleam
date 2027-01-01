import AppKit
import Foundation
import Observation
import SwiftUI

// 重影文件。
//
// 比对全在引擎里做；这里按 110 ms 一拍收事件：先列出「核对中」的，核对完一组就换成实的。
// 前 6 组一张一张弹出来（配 found），之后的成批放进来。
//
// 「每组至少留一份」集中在 toggle(_:in:) 一个函数里保证：保留的那份从不在移走篮里；
// 勾到只剩最后一份没勾时拒绝。移动之前引擎会按 keep_groups 再核对一遍。

/// 比对的进度。
struct TwinProgress: Equatable {
    enum Stage: String { case size, head, full }
    var stage: Stage = .size
    var fraction = 0.0
    var doneBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var path: String?

    var title: String {
        switch stage {
        case .size: return "按大小分组…"
        case .head: return "比对开头和结尾…"
        case .full: return "逐字节核对…"
        }
    }

    init() {}

    init(_ e: Event) {
        stage = Stage(rawValue: e.stage) ?? .full
        doneBytes = e.doneBytes
        totalBytes = e.totalBytes
        path = e.path
        let f = e.totalBytes > 0 ? min(1, Double(e.doneBytes) / Double(e.totalBytes)) : 0
        // 真正花时间的是最后一段，前两段一共只占一成
        switch stage {
        case .size: fraction = 0.02 * f
        case .head: fraction = 0.02 + 0.08 * f
        case .full: fraction = 0.1 + 0.9 * f
        }
    }

    struct Event: Decodable, Sendable {
        @Lenient var stage: String
        @Lenient var doneBytes: Int64
        @Lenient var totalBytes: Int64
        var path: String?
    }
}

/// 键盘停在哪一组、哪一份（nil 是整组）。
@MainActor
@Observable
final class TwinFocus {
    var group: String?
    var member: String?
    var active = false
}

@MainActor
@Observable
final class TwinsModel: ToolPageModel {
    enum Phase: Equatable { case idle, indexing, comparing, ready, failed(String) }

    static let sizes: [Int64] = [1_000_000, 10_000_000, 100_000_000]
    /// 展开时先列这么多份，更多的点「显示全部」。
    static let preview = 8
    private static let popCount = 6
    /// 比对时最多多久重排一次列表（秒）。
    private static let liftEvery = 1.5
    private static let pendingShown = 40

    private(set) var phase: Phase = .idle
    private(set) var scope: TwinScope = .home
    private(set) var minBytes: Int64 = TwinsModel.sizes[0]
    private(set) var includeLibrary = false
    private(set) var rule: KeepRule = .smart
    private(set) var progress = TwinProgress()
    /// 列表里现在有的：核对完的组，比对途中还有「核对中」的。按能省多少从大到小。
    private(set) var entries: [TwinEntry] = []
    /// 核对完、列出来的组数和它们一共能省多少。
    private(set) var groupCount = 0
    private(set) var reclaimable: Int64 = 0
    private(set) var expanded: Set<String> = []
    /// 展开了全部成员的组（成员多于 preview 时）。
    private(set) var full: Set<String> = []
    /// 每弹出一组加 1：光球跟着鼓一下。
    private(set) var foundTick = 0
    /// 选的那个文件夹没什么可比的（没有够大的文件、不在了、读不了）。不是「没找完」，也不是「没有重影」。
    private(set) var bare: Bare?

    enum Bare: Equatable {
        case small, missing, unreadable

        var title: String {
            switch self {
            case .small: return "这里没有够大的文件"
            case .missing: return "找不到这个文件夹"
            case .unreadable: return "读不了这个文件夹"
            }
        }

        func detail(_ name: String, _ min: Int64) -> String {
            switch self {
            case .small: return "“\(name)”里没有 \(min / 1_000_000) MB 以上的文件，没什么可比的。换个地方找找。"
            case .missing: return "“\(name)”已经不在原处了。换个地方找找。"
            case .unreadable: return "没有权限看“\(name)”里面，没法比。换个地方找找。"
            }
        }

        static func of(_ path: String) -> Bare {
            var st = stat()
            if lstat(path, &st) != 0 { return errno == ENOENT ? .missing : .unreadable }
            return FileManager.default.isReadableFile(atPath: path) && FileManager.default.isExecutableFile(atPath: path) ? .small : .unreadable
        }
    }

    /// 中途停下的：只核对了一部分。
    private(set) var stopped = false
    /// 引擎只给了能省最多的那些组。
    private(set) var limited = false
    /// 没有比到的。
    private(set) var gaps = TwinGaps()
    /// 上次查找之后又放回了一些没比对过的。
    private(set) var behind = false
    /// 换了条件，列表回到顶上。
    private(set) var resetTick = 0
    /// 「智能选择」每按一次加 1：各组的勾依次弹出来。
    private(set) var staggerTick = 0
    let focus = TwinFocus()

    @ObservationIgnored let tools: ToolsModel
    /// 核对完的全部组（没套用大小筛选，也没去掉移走的）。
    @ObservationIgnored private var all: [TwinGroup] = []
    @ObservationIgnored private var pending: [PendingTwin] = []
    /// 一张一张弹出来的有几组了，以及其中还没出现过的（卡片第一次出现时弹一下，滚回来时不再弹）。
    @ObservationIgnored private var popped = 0
    @ObservationIgnored private var lastPop: CFTimeInterval = 0
    /// 上次挪动上面几张卡片是什么时候；有没有攒着还没挪的。
    @ObservationIgnored private var lifted: CFTimeInterval = 0
    @ObservationIgnored private var lagging = false
    @ObservationIgnored private var fresh: Set<String> = []
    @ObservationIgnored private var hiddenPending = 0
    @ObservationIgnored private var gone: Set<String> = []
    /// 移走篮里来自这一页的项 → 它所在的组。重新查找之后旧的组不在列表里了，移动前照样要核对「每组留一份」。
    @ObservationIgnored private var guarded: [String: TwinGroup] = [:]
    @ObservationIgnored private var position: [String: Int] = [:]
    @ObservationIgnored private var ranMin: Int64 = TwinsModel.sizes[0]
    @ObservationIgnored private var handle: UInt64?
    @ObservationIgnored private var job: UInt64?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var slot = 0
    @ObservationIgnored private var staggerUntil = Date.distantPast

    init(tools: ToolsModel) {
        self.tools = tools
        tools.keepGroupsProvider = { [weak self] in self?.keepGroups(for: $0) ?? [] }
        tools.register(self, for: .twins)
        tools.registerAutopilot(.twins) { [weak self] in await self?.autopilot($0) }
    }

    // MARK: ToolPageModel

    var isBusy: Bool { phase == .indexing || phase == .comparing }
    var badge: String? { phase == .ready && reclaimable > 0 ? Bytes.format(reclaimable) : nil }

    /// ⌘R：树太旧了就连树一起重新扫。
    func rescan() {
        let old = tools.index.maybeStale || bare != nil || Date().timeIntervalSince(tools.index.scannedAt ?? .distantPast) > 600
        Task { await search(freshIndex: old) }
    }

    func stop() {
        if let job { Job.cancel(job) }
    }

    // MARK: 条件

    func set(scope s: TwinScope) {
        guard s != scope, !isBusy else { return }
        scope = s
        if phase != .idle { start() }
    }

    func set(includeLibrary on: Bool) {
        guard on != includeLibrary, !isBusy else { return }
        includeLibrary = on
        if phase == .ready { start() }
    }

    /// 门槛调高时用手上的结果筛一遍就行；调得比上次查找还低才要重新查找。
    func set(minBytes b: Int64) {
        guard b != minBytes, !isBusy else { return }
        minBytes = b
        guard phase == .ready else { return }
        if b < ranMin { start() } else {
            resetTick += 1
            withAnimation(.hit) { rebuild() }
        }
    }

    func start() { Task { await search() } }

    /// 给别的页面用（例如空间星图的「在这里找重影」）：只比对这个文件夹。
    func search(in folder: String) {
        guard !isBusy else { return }
        scope = folder == ToolEnv.home ? .home : .folder(folder)
        start()
    }

    /// 让用户选一个文件夹。
    func chooseFolder() {
        if TestMode.skips("open-panel") { return }
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.prompt = "在这里找"
        p.message = "选个人文件夹里的一个文件夹"
        p.directoryURL = URL(fileURLWithPath: ToolEnv.home)
        p.begin { [weak self] r in
            guard r == .OK, let url = p.url else { return }
            MainActor.assumeIsolated { self?.choose(ToolEnv.canonical(url.path)) }
        }
    }

    private func choose(_ path: String) {
        guard path == ToolEnv.home || path.hasPrefix(ToolEnv.home + "/") else {
            Sound.play(.deny)
            tools.undo.notice("只能比对个人文件夹里的东西", detail: (path as NSString).lastPathComponent, warning: true)
            return
        }
        set(scope: path == ToolEnv.home ? .home : .folder(path))
    }

    // MARK: 查找

    private func search(freshIndex: Bool = false) async {
        guard !isBusy else { return }
        run += 1
        let mine = run
        Sound.play(.scanStart, volume: 0.6)
        withAnimation(.hit) {
            phase = .indexing
            progress = TwinProgress()
            all = []
            pending = []
            gone = []
            popped = 0
            lagging = false
            fresh = []
            expanded = []
            full = []
            stopped = false
            bare = nil
            limited = false
            gaps = TwinGaps()
            behind = false
            foundTick = 0
            rebuild()
        }
        tools.badgeChanged()
        FrameMonitor.mark("twins:start")
        let began = Date()
        let idx = freshIndex ? await tools.index.build(.home) : await tools.index.ensureHome()
        guard mine == run else { return }
        guard let idx else {
            var next = Phase.idle
            if case .failed(let m) = tools.index.status { next = .failed(m); Speak.say("没能找完。" + m, urgent: true) }
            withAnimation(.hit) { phase = next }
            return
        }
        // 编号先取好：找文件夹节点的时候按停止也有效
        let job = Job.begin()
        self.job = job
        defer { if mine == run { self.job = nil } }
        withAnimation(.hit) { phase = .comparing }
        var under: [UInt32]?
        if case .folder(let p) = scope {
            guard let id = await node(of: p, in: idx) else {
                let why = await Task.detached { Bare.of(p) }.value
                guard mine == run else { return }
                ranMin = minBytes
                Sound.playThen(why == .small ? .scanDone : .deny, volume: 0.7) { [self] in
                    withAnimation(.hit) { bare = why; phase = .ready }
                }
                Speak.say(why.title + "。" + why.detail(scope.title, minBytes))
                return
            }
            under = [id]
        }
        var req = DupesRequest(handle: idx.handle, job: job, minBytes: minBytes, under: under)
        req.includeLibrary = includeLibrary || under != nil && scopeInLibrary
        ranMin = minBytes
        handle = idx.handle

        let inbox = TwinInbox()
        var waiting: [TwinGroup] = []
        let request = req
        let call = Task {
            defer { inbox.finish() }
            return try await ToolEngine.run(.dupes, request, as: TwinWire.self) { inbox.push($0) }
        }
        // 收件：110 ms 一拍，前几组一拍弹一张
        while !inbox.finished {
            try? await Task.sleep(for: .milliseconds(110))
            guard mine == run else { return }
            await take(inbox, &waiting, mine)
            guard mine == run else { return }
        }
        do {
            let r = try await call.value
            guard mine == run else { return }
            await take(inbox, &waiting, mine)
            guard mine == run else { return }
            while popped < Self.popCount, !waiting.isEmpty {
                try? await Task.sleep(for: .milliseconds(110))
                guard mine == run else { return }
                await take(inbox, &waiting, mine)
                guard mine == run else { return }
            }
            // 文件很少时一闪就完，看不清发生了什么：至少让光球转上一小会儿
            let left = 0.9 - Date().timeIntervalSince(began)
            if left > 0, !r.cancelled { try? await Task.sleep(for: .seconds(left)) }
            guard mine == run else { return }
            let now = Date()
            let groups = await Task.detached(priority: .userInitiated) { r.groups.compactMap { TwinGroup($0, now: now) } }.value
            let shut = await Unreadable.find(idx.handle, under: request.under?.first, includeLibrary: request.includeLibrary, fullDisk: tools.permissions.fullDiskAccess)
            guard mine == run else { return }
            finish(r, groups, shut)
        } catch {
            guard mine == run else { return }
            Sound.play(.deny)
            withAnimation(.hit) { phase = .failed(error.localizedDescription) }
            Speak.say("没能找完。" + error.localizedDescription, urgent: true)
        }
    }

    private var scopeInLibrary: Bool {
        if case .folder(let p) = scope { return p == ToolEnv.home + "/Library" || p.hasPrefix(ToolEnv.home + "/Library/") }
        return false
    }

    /// 文件夹在树里的节点编号。引擎没有「按路径找」，按名字搜再比对路径。
    private func node(of path: String, in idx: SpaceIndex) async -> UInt32? {
        let hits = try? await ToolEngine.find(idx.handle, (path as NSString).lastPathComponent, limit: 5000)
        return hits?.first { $0.path == path }?.id
    }

    /// 取走这一拍收到的事件。
    private func take(_ inbox: TwinInbox, _ waiting: inout [TwinGroup], _ mine: Int) async {
        let got = inbox.take()
        if let p = got.progress, p != progress { progress = p }
        waiting += got.groups
        var dirty = false
        if let l = got.likely {
            pending = Array(l.prefix(Self.pendingShown))
            hiddenPending = max(0, l.count - pending.count)
            dirty = true
        }
        if !got.settled.isEmpty {
            let before = pending.count
            pending.removeAll { got.settled.contains($0.likely) }
            dirty = dirty || pending.count != before
        }
        if popped < Self.popCount, !waiting.isEmpty {
            // 比得快时，最后一拍和收尾挨在一起：离上一张不到一拍就留到下一拍再弹，两声 found 才分得开
            if CACurrentMediaTime() - lastPop >= 0.1 {
                lastPop = CACurrentMediaTime()
                let g = waiting.removeFirst()
                await Sound.playToHit(.found, volume: 0.5)
                guard mine == run else { return }
                popped += 1
                fresh.insert(g.id)
                foundTick += 1
                insert([g])
                dirty = true
            }
        } else if !waiting.isEmpty {
            insert(waiting)
            waiting = []
            dirty = true
        }
        guard dirty || lagging else { return }
        // 组大致按从大到小核对完，但八条线程一起算，先后会错开。上面几张没变就直接换，不起动画；
        // 变了也最多一秒半挪一次：每收到一批就重排，列表会一直在动，看不清也跑不满帧
        let next = compose()
        let now = CACurrentMediaTime()
        if next.entries.prefix(8).map(\.id) == entries.prefix(8).map(\.id) {
            apply(next)
            lagging = false
        } else if popped < Self.popCount || now - lifted > Self.liftEvery {
            withAnimation(.hit) { apply(next) }
            lagging = false
            lifted = now
        } else {
            // 列表先不动，数字照样往上走
            if groupCount != next.count { groupCount = next.count }
            if reclaimable != next.sum { reclaimable = next.sum }
            lagging = true
        }
    }

    private func insert(_ gs: [TwinGroup]) {
        all += gs
        all.sort { ($0.reclaimable, $1.id) > ($1.reclaimable, $0.id) }
    }

    private func finish(_ r: TwinWire, _ groups: [TwinGroup], _ shut: Unreadable?) {
        // 比对途中用户可能已经改过保留哪一份：留着
        let mine = Dictionary(all.map { ($0.id, $0.keeper) }, uniquingKeysWith: { a, _ in a })
        all = groups.map { g in
            var g = g
            if let k = mine[g.id], k != g.keeper { g.keep(k) }
            return g
        }
        pending = []
        hiddenPending = 0
        limited = r.limited
        stopped = r.cancelled
        gaps = TwinGaps(r, folders: shut)
        if r.cancelled, all.isEmpty {
            withAnimation(.hit) { phase = .idle; rebuild() }
            return
        }
        Sound.playThen(.scanDone, volume: 0.7, paint: 0.03) { [self] in
            withAnimation(.hit) {
                phase = .ready
                rebuild()
            }
            tools.badgeChanged()
            FrameMonitor.mark("twins:done")
            openFirst()
        }
        FrameMonitor.note("twins groups=\(all.count) reclaimable=\(all.reduce(0) { $0 + $1.reclaimable }) hashed=\(r.hashedBytes) ms=\(r.elapsedMs) cancelled=\(r.cancelled)")
        Speak.say((all.isEmpty ? gaps.nothing : "找到 \(all.count.formatted()) 组重影文件") + (gaps.note.map { "。" + $0 } ?? ""))
    }

    private struct Listing { var entries: [TwinEntry]; var count: Int; var sum: Int64 }

    /// 找完以后展开前 3 组。一张一张来：一次全展开要一口气建十几行，会顿一下。用户自己动过就不管了。
    private func openFirst() {
        guard expanded.isEmpty else { return }
        let first = entries.prefix(3).map(\.id), mine = run
        Task {
            for (i, id) in first.enumerated() {
                try? await Task.sleep(for: .milliseconds(120))
                guard mine == run, phase == .ready, expanded.count == i else { return }
                withAnimation(.hit) { _ = expanded.insert(id) }
            }
        }
    }

    /// 由 all、pending、gone、minBytes 重新拼出列表。
    private func rebuild() { apply(compose()) }

    private func compose() -> Listing {
        var out: [TwinEntry] = []
        out.reserveCapacity(all.count + pending.count)
        var sum: Int64 = 0, n = 0
        var wait = pending[...]
        for g in all where g.len >= minBytes {
            guard let g = gone.isEmpty ? g : g.without(gone) else { continue }
            while let p = wait.first, p.gain >= g.reclaimable { out.append(.pending(p)); wait.removeFirst() }
            out.append(.group(g))
            sum += g.reclaimable
            n += 1
        }
        out += wait.map { .pending($0) }
        return Listing(entries: out, count: n, sum: sum)
    }

    private func apply(_ l: Listing) {
        WindowCalm.hold()
        position = Dictionary(l.entries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        if l.entries != entries { entries = l.entries }
        if groupCount != l.count { groupCount = l.count }
        if reclaimable != l.sum { reclaimable = l.sum }
    }

    func group(_ id: String) -> TwinGroup? {
        guard let i = position[id], entries.indices.contains(i), case .group(let g) = entries[i] else { return nil }
        return g
    }

    // MARK: 勾选和保留

    private func candidate(_ m: TwinMember) -> RemovalCandidate {
        RemovalCandidate(path: m.path, dev: m.dev, ino: m.ino, bytes: m.bytes, page: .twins,
                         nodeID: handle == tools.index.index?.handle ? m.node : nil)
    }

    func selected(_ g: TwinGroup) -> Set<String> { Set(g.members.lazy.map(\.path).filter { self.tools.basket.contains($0) }) }

    /// 勾上或去掉一份。一组里最后一份没勾的，拒绝勾上。
    func toggle(_ m: TwinMember, in g: TwinGroup, from rect: CGRect? = nil, reduceMotion: Bool = false) {
        let basket = tools.basket
        if basket.contains(m.path) {
            basket.toggle(candidate(m), reduceMotion: reduceMotion)
            return
        }
        let left = g.members.filter { $0.path != m.path && !basket.contains($0.path) }
        guard let heir = left.first else { return refuseLast() }
        // 勾的正是保留的那份：把「保留」让给剩下的里面最合适的一份
        if m.path == g.keeper { change(g.id) { $0.keep(heir.path) } }
        guarded[m.path] = g
        basket.add(candidate(m), from: rect, reduceMotion: reduceMotion)
    }

    private func refuseLast() {
        Sound.play(.deny)
        tools.undo.notice("每组至少留一份", detail: "这是这组里最后一份没勾的", warning: true)
    }

    /// 卡片右边的圈：把值得移走的那几份全勾上，已经全勾上了就全去掉。
    func toggle(group g: TwinGroup, from rect: CGRect? = nil, reduceMotion: Bool = false) {
        let spare = g.spare
        guard !spare.isEmpty else {
            Sound.play(.deny)
            tools.undo.notice("移走也省不了空间", detail: "这几份共用同一块磁盘空间。想移走的话，展开后单独勾。", warning: true)
            return
        }
        if spare.allSatisfy({ tools.basket.contains($0.path) }) {
            Sound.play(.click, volume: 0.5)
            tools.basket.remove(paths: selected(g))
        } else {
            tools.basket.remove(paths: [g.keeper])
            for m in spare { guarded[m.path] = g }
            tools.basket.add(spare.map(candidate), from: rect, reduceMotion: reduceMotion)
        }
    }

    /// 换一份保留。原来勾着它的话，两份对调。
    func keep(_ m: TwinMember, in g: TwinGroup) {
        guard m.path != g.keeper, let old = g.members.first(where: { $0.path == g.keeper }) else { return }
        Sound.play(.click)
        let swap = tools.basket.contains(m.path)
        withAnimation(.snappySpring) { change(g.id) { $0.keep(m.path) } }
        guard swap else { return }
        tools.basket.remove(paths: [m.path])
        if old.links <= 1, old.family != m.family {
            guarded[old.path] = g
            tools.basket.add(candidate(old), from: nil, reduceMotion: true)
        }
    }

    private func change(_ id: String, _ f: (inout TwinGroup) -> Void) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        f(&all[i])
        if all[i].keeper != group(id)?.keeper || all[i].reclaimable != group(id)?.reclaimable { rebuild() }
    }

    /// 「智能选择」：按规则给每组定下保留的那份，其余值得移走的都放进移走篮。只动列出来的组。
    func select(by r: KeepRule, from rect: CGRect? = nil, reduceMotion: Bool = false) {
        guard phase == .ready, !entries.isEmpty else { return }
        let began = CACurrentMediaTime()
        rule = r
        var picks: [RemovalCandidate] = []
        var drop = Set<String>()
        let shown = Set(entries.map(\.id))
        guarded.reserveCapacity(guarded.count + shown.count * 2)
        var changed = false
        for i in all.indices where shown.contains(all[i].id) {
            guard let live = all[i].without(gone) else { continue }
            let k = live.members[r.keeper(live.members)].path
            if k != live.keeper { all[i].keep(k); changed = true }
            let g = k == live.keeper ? live : all[i].without(gone) ?? live
            for m in g.spare {
                picks.append(candidate(m))
                guarded[m.path] = g
            }
            for m in g.members where tools.basket.contains(m.path) { drop.insert(m.path) }
        }
        slot = 0
        staggerUntil = Date().addingTimeInterval(0.25)
        staggerTick += 1
        if changed { withAnimation(.snappySpring) { rebuild() } }
        tools.basket.remove(paths: drop)
        FrameMonitor.note(String(format: "twins select groups=%d picks=%d ms=%.1f", shown.count, picks.count, (CACurrentMediaTime() - began) * 1000))
        guard !picks.isEmpty else {
            Sound.play(.deny)
            tools.undo.notice("没有值得移走的", detail: "这几组都共用同一块磁盘空间，移走也省不了多少。", warning: true)
            return
        }
        Sound.play(.click, volume: 0.4)
        let room = MoveBasket.capacity - tools.basket.items.count
        let a = tools.basket.anchor
        tools.basket.add(picks, from: rect ?? CGRect(x: a.midX - 60, y: max(120, a.minY - 260), width: 120, height: 26),
                         reduceMotion: reduceMotion)
        FrameMonitor.note(String(format: "twins select done ms=%.1f", (CACurrentMediaTime() - began) * 1000))
        if picks.count > room {
            tools.undo.notice("移走篮一次最多放 \(MoveBasket.capacity.formatted()) 项", detail: "先把这一批移到废纸篓，再选剩下的 \((picks.count - room).formatted()) 项。", warning: true)
        }
    }

    /// 这一页勾了几份。
    var pickedCount: Int { tools.basket.items.reduce(0) { $0 + ($1.page == .twins ? 1 : 0) } }

    func clearPicks() {
        Sound.play(.click, volume: 0.5)
        tools.basket.remove(paths: tools.basket.items.filter { $0.page == .twins }.map(\.path))
    }

    /// 刚找到的前几组：第一次出现时弹一下。
    func takePop(_ id: String) -> Bool { fresh.remove(id) != nil }

    /// 「智能选择」之后，看得见的卡片从上到下依次打勾：每张晚 25 ms。平时是 0。
    func staggerDelay() -> Double {
        guard Date() < staggerUntil else { return 0 }
        defer { slot += 1 }
        return Double(min(slot, 20)) * 0.025
    }

    // MARK: 展开

    func toggleExpanded(_ id: String) { setExpanded(id, !expanded.contains(id)) }

    func setExpanded(_ id: String, _ on: Bool) {
        guard on != expanded.contains(id) else { return }
        Sound.play(.click, volume: 0.4)
        withAnimation(.hitShort) { if on { expanded.insert(id) } else { expanded.remove(id) } }
    }

    func showAll(_ id: String, _ on: Bool) {
        Sound.play(.click, volume: 0.4)
        withAnimation(.hitShort) { if on { full.insert(id) } else { full.remove(id) } }
    }

    func shownMembers(_ g: TwinGroup) -> ArraySlice<TwinMember> {
        full.contains(g.id) || g.members.count <= Self.preview + 1 ? g.members[...] : g.members.prefix(Self.preview)
    }

    // MARK: 键盘

    /// ↑↓：在组和展开的成员之间走。返回滚动要露出来的那一项。
    func move(_ d: Int) -> String? {
        let groups = entries.compactMap { if case .group(let g) = $0 { return g } else { return nil } }
        guard !groups.isEmpty else { return nil }
        func rows(_ g: TwinGroup) -> [String?] { [nil] + (expanded.contains(g.id) ? shownMembers(g).map { Optional($0.path) } : []) }
        guard let id = focus.group, let i = groups.firstIndex(where: { $0.id == id }) else {
            focus.group = d > 0 ? groups[0].id : groups[groups.count - 1].id
            focus.member = nil
            Sound.tick()
            return focus.group
        }
        let r = rows(groups[i])
        let at = (r.firstIndex(of: focus.member) ?? 0) + d
        if r.indices.contains(at) {
            focus.member = r[at]
        } else {
            guard groups.indices.contains(i + d) else { return nil }
            focus.group = groups[i + d].id
            focus.member = d > 0 ? nil : rows(groups[i + d]).last ?? nil
        }
        Sound.tick()
        return focus.member ?? focus.group
    }

    var focused: (group: TwinGroup, member: TwinMember?)? {
        guard let id = focus.group, let g = group(id) else { return nil }
        return (g, g.members.first { $0.path == focus.member })
    }

    // MARK: 移走、放回

    /// 移动之前交给引擎核对的「每组全部成员」。只管从这一页勾的：在大件旧物里两份都勾上，是用户自己决定都不要。
    private func keepGroups(for items: [RemovalCandidate]) -> [[KeepMember]] {
        guarded = guarded.filter { tools.basket.contains($0.key) }
        var seen = Set<String>()
        var out: [[KeepMember]] = []
        for it in items where it.page == .twins {
            guard let g = guarded[it.path], seen.insert(g.id).inserted else { continue }
            out.append(g.members.map { KeepMember(path: $0.path, dev: $0.dev, ino: $0.ino, len: g.len, mtime: $0.mtime) })
        }
        return out
    }

    func follow(_ change: SpaceChange) {
        guard phase != .idle else { return }
        if change.left {
            let hit = all.lazy.flatMap(\.members).map(\.path).filter(change.covering.covers)
            guard !hit.isEmpty else { return }
            gone.formUnion(hit)
        } else if change.back {
            let back = gone.filter(change.covering.covers)
            gone.subtract(back)
            // 放回来的里面，有这次查找时就不在的：它没有比对过
            if change.items.contains(where: { i in !back.contains { $0 == i.path || $0.hasPrefix(i.path + "/") } }) { behind = true }
            guard !back.isEmpty else { return }
        } else {
            return
        }
        withAnimation(.hit) { rebuild() }
        tools.badgeChanged()
    }

    // MARK: 自动演示

    /// `twins:<步骤>`：start（等它找完）、begin（不等）、stop、smart、oldest、newest、clear、min:<MB>、
    /// scope:<相对家目录的路径|home>、library、expand:<第几组>、collapse:<第几组>、all:<第几组>（勾整组）、
    /// pick:<组>:<份>、keep:<组>:<份>、down:<次>、up:<次>、check（自检「每组至少留一份」）、scroll:<秒>。
    private func autopilot(_ args: [String]) async {
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func n(_ i: Int) -> Int { args.count > i ? Int(args[i]) ?? 0 : 0 }
        func at(_ i: Int) -> TwinGroup? {
            guard entries.indices.contains(i), case .group(let g) = entries[i] else { return nil }
            return g
        }
        switch args.first {
        case "start":
            start()
            await pause(0.2)
            while isBusy { await pause(0.05) }
        case "begin": start()
        case "stop": tools.stop(.twins)
        case "smart": select(by: .smart)
        case "oldest": select(by: .oldest)
        case "newest": select(by: .newest)
        case "clear": clearPicks()
        case "min": set(minBytes: Int64(max(1, n(1))) * 1_000_000); while isBusy { await pause(0.05) }
        case "scope":
            let p = args.dropFirst().joined(separator: ":")
            set(scope: p.isEmpty || p == "home" ? .home : .folder(ToolEnv.home + "/" + p))
        case "library": set(includeLibrary: !includeLibrary)
        case "expand": if let g = at(n(1)) { setExpanded(g.id, true) }
        case "collapse": if let g = at(n(1)) { setExpanded(g.id, false) }
        case "all": if let g = at(n(1)) { toggle(group: g, from: CGRect(x: 640, y: 320, width: 100, height: 26)) }
        case "pick":
            if let g = at(n(1)), g.members.indices.contains(n(2)) {
                toggle(g.members[n(2)], in: g, from: CGRect(x: 260, y: 360, width: 100, height: 26))
            }
        case "keep": if let g = at(n(1)), g.members.indices.contains(n(2)) { keep(g.members[n(2)], in: g) }
        case "down": for _ in 0..<max(1, n(1)) { _ = move(1); await pause(0.08) }
        case "up": for _ in 0..<max(1, n(1)) { _ = move(-1); await pause(0.08) }
        case "check": TwinsSelfTest.run(self)
        case "scroll": await ScrollProbe.run(seconds: Double(n(1)))
        default: break
        }
        await pause(0.9)
    }
}

/// 引擎事件的收件箱：回调线程只管放（解码也在那边做），主线程定时来取。
private final class TwinInbox: @unchecked Sendable {
    private struct GroupEvent: Decodable { var group: TwinWire.Group }
    private struct LikelyEvent: Decodable { var groups: [TwinWire.Likely] }
    private struct DissolvedEvent: Decodable { var likely: String }

    struct Batch {
        var progress: TwinProgress?
        var likely: [PendingTwin]?
        var groups: [TwinGroup] = []
        /// 核对完的「核对中」编号：成了组，或者其实并不相同。
        var settled: Set<String> = []
    }

    private let lock = NSLock()
    private var batch = Batch()
    private var done = false

    /// 引擎返回了，之后不会再有事件。
    func finish() { lock.withLock { done = true } }
    var finished: Bool { lock.withLock { done } }

    func push(_ ev: ToolEvent) {
        switch ev.type {
        case "dupe_progress":
            guard let e = try? ev.decode(TwinProgress.Event.self) else { return }
            let p = TwinProgress(e)
            lock.withLock { batch.progress = p }
        case "dupe_likely":
            guard let e = try? ev.decode(LikelyEvent.self) else { return }
            let l = e.groups.map(PendingTwin.init)
            lock.withLock { batch.likely = l }
        case "dupe_group":
            guard let e = try? ev.decode(GroupEvent.self) else { return }
            let g = TwinGroup(e.group, now: Date())
            lock.withLock {
                if let g { batch.groups.append(g) }
                if let l = e.group.likely { batch.settled.insert(l) }
            }
        case "dupe_dissolved":
            guard let e = try? ev.decode(DissolvedEvent.self) else { return }
            _ = lock.withLock { batch.settled.insert(e.likely) }
        default: break
        }
    }

    func take() -> Batch {
        lock.withLock {
            defer { batch = Batch() }
            return batch
        }
    }
}

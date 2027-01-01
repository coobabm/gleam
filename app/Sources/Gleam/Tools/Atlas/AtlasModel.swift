import AppKit
import Observation
import SwiftUI

// 空间星图的状态。离开页面后它还在：回来时焦点、布局、清单都不用重算。
//
// 树归 IndexStore 管（大件旧物、重影文件也用它），这里只跟着它的状态走：
//   在扫 → 实时扇区；扫完 → 第一层从实时扇区滑过来；forget / unforget → 重新取当前这一层，收拢或张开。
// 大数组（切片、布局、变形）不被观察，另有一个 layoutVersion 触发底层重画。

@MainActor
@Observable
final class AtlasModel: ToolPageModel {
    enum Stage: Equatable {
        case empty
        case scanning
        case ready
        case failed(String)
    }

    /// 核心上显示的焦点。
    struct Focus: Equatable {
        var node: UInt32 = 0
        var name = ""
        var bytes: Int64 = 0
        var files: Int64 = 0
        /// 里面有读不了的文件夹：实际会更大。
        var partial = false
    }

    /// 点了进不去的扇区时的说明。
    struct Notice: Equatable {
        var title: String
        var detail: String
        var needsAccess = false
        /// 好消息（不是拒绝）。
        var good = false
    }

    private(set) var stage: Stage = .empty
    /// 下一次扫哪里（范围菜单）。
    var scope: IndexScope = .home
    private(set) var crumbs: [AtlasCrumb] = []
    private(set) var focus = Focus()
    /// 这一层里读不了的文件夹，和左上角的牌子点开了没有。
    private(set) var unreadable: Unreadable?
    var showsUnreadable = false
    /// 清单里的行，已经按 sort 排好。
    private(set) var rows: [AtlasRow] = []
    /// 行从哪儿滑过来（移走、撤销、换排序时）。
    private(set) var shift = AtlasSlide()
    var sort: AtlasSort = .size {
        didSet {
            guard sort != oldValue else { return }
            AtlasFence.change(nil) { seat(AtlasRow.seated(sort.apply(page?.rows ?? []), after: rows, sameLevel: true), slide: true) }
        }
    }
    private(set) var mode: AtlasColorMode = .place
    private(set) var notice: Notice?
    /// 底层要重画。
    private(set) var layoutVersion = 0
    /// 正在变形：TimelineView 只在这段时间里走。
    private(set) var animating = false
    /// 字和星尘什么时候在：变形时先淡出，快停下时再淡回来。
    private(set) var settled = false
    private(set) var labels = AtlasLabels()
    private(set) var burst = 0
    private(set) var gulp = 0
    private(set) var shake = 0
    /// 上一次是停下来的（空状态里换一句话）。
    private(set) var stopped = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// 扫描中的清单。
    private(set) var liveRows: [LiveRow] = []
    private(set) var showsList = true
    /// 正在请用户确认的「只留在云端」。
    private(set) var eviction: CloudEvictRequest?
    /// 键盘走到了地图上（显示一圈焦点光）。
    private(set) var mapFocused = false
    let search = AtlasSearch()
    let pointer = AtlasPointer()

    struct LiveRow: Identifiable, Equatable {
        var id: String { name }
        var name: String
        var bytes: Int64
        var share: Double
        var hue: Int
        var done: Bool
    }

    @ObservationIgnored private(set) var page: AtlasPage?
    @ObservationIgnored private(set) var morph: AtlasMorph?
    @ObservationIgnored private(set) var live = AtlasLive()
    @ObservationIgnored let tools: ToolsModel
    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored weak var mouse: AtlasMouseView?
    /// 清单有键盘焦点时光标所在的行：⌘⌫ 对它动手。
    @ObservationIgnored var listCursor: UInt32?
    /// 地图在 ToolHost.space 里的位置，和它的 R（pt）。
    @ObservationIgnored var mapFrame = CGRect.zero
    @ObservationIgnored private var radius: CGFloat = 0
    /// 正在显示的树，以及它的版本。
    @ObservationIgnored private var tree: SpaceIndex?
    @ObservationIgnored private var revision = -1
    @ObservationIgnored private let cache = AtlasPageCache()
    @ObservationIgnored private var history: [[AtlasCrumb]] = []
    @ObservationIgnored private var future: [[AtlasCrumb]] = []
    @ObservationIgnored private var trip = 0
    @ObservationIgnored private var doneSeen = 0
    @ObservationIgnored private var foundPlayed = 0
    @ObservationIgnored private var lastFound = 0.0
    @ObservationIgnored private var lastRanking = 0.0
    @ObservationIgnored private var ranking: Task<Void, Never>?
    @ObservationIgnored private var scanStarted = 0.0
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var labelTask: Task<Void, Never>?
    /// 调试：下一次变形钉在这个进度上，截图用。
    @ObservationIgnored var pinNext: Double?
    /// 等这棵树显示出来就走到这个节点（从大件旧物过来时）。
    @ObservationIgnored private var locating: (node: UInt32, tree: UInt64)?

    /// 扫得再快也让开场动作做完：scan_start 的打点在 0.166 s。
    static let shortestScan = 0.75

    init(tools: ToolsModel) {
        self.tools = tools
        scope = tools.index.scope
        search.model = self
    }

    static var now: Double { Date.timeIntervalSinceReferenceDate }

    // MARK: ToolPageModel

    func rescan() { startScan() }
    func stop() { tools.index.stop() }
    var isBusy: Bool { stage == .scanning }
    /// 地图只画空间树：树在 ToolsModel.changed 里已经改过了，revision 一变 sync() 就重画，这里不用再做什么。
    func follow(_ change: SpaceChange) {}
    /// 侧栏数字用默认的（家目录大小）。
    var badge: String? { nil }

    // MARK: 扫描

    func startScan() {
        guard stage != .scanning, !tools.index.isBuilding else { return }
        // burst 的关键帧在 0.17 s 左右弹到最大，正好是 scan_start 的打点
        Sound.play(.scanStart)
        AtlasFence.change(nil) { stopped = false }
        beginScanning()
        AtlasFence.change(nil) { burst += 1 }
        let scope = scope
        Task { await tools.index.build(scope) }
    }

    private func beginScanning() {
        guard stage != .scanning else { return }
        trip += 1
        live = AtlasLive(root: tools.index.scope.root)
        doneSeen = tools.index.topDone.count
        foundPlayed = 0
        scanStarted = Self.now
        search.close()
        AtlasFence.change(reduceMotion ? .easeOut(duration: 0.2) : .hit) {
            liveRows = []
            pointer.reset()
            notice = nil
            stage = .scanning
            settled = false
            crumbs = []
        }
        WindowCalm.hold()
        FrameMonitor.mark("atlas=scanning")
    }

    /// IndexStore 的状态或版本变了，或者页面刚出现。
    func sync() {
        let store = tools.index
        switch store.status {
        case .preflight, .building:
            beginScanning()
        case .ready:
            guard let idx = store.index else { return }
            if idx !== tree || stage != .ready {
                Task { await present(idx, revision: store.revision) }
            } else if store.revision != revision {
                Task { await refresh(store.revision) }
            }
        case .none, .released:
            leaveMap(.empty)
        case .cancelled:
            leaveMap(.empty, stopped: true)
        case .failed(let m):
            leaveMap(.failed(m))
        }
    }

    private func leaveMap(_ s: Stage, stopped: Bool = false) {
        trip += 1
        tree = nil
        page = nil
        morph = nil
        cache.clear()
        history = []; future = []
        AtlasFence.change(reduceMotion ? .easeOut(duration: 0.2) : .hit) {
            if stopped { self.stopped = true }
            updateHistoryFlags()
            pointer.reset()
            notice = nil
            if stage != s { stage = s }
            animating = false
            settled = false
            rows = []
            crumbs = []
        }
    }

    /// 新的一条进度到了（最多 15 Hz）。
    func progressed() {
        guard stage == .scanning, let p = tools.index.progress else { return }
        live.update(p.top)
        rankSoon()
    }

    /// 清单每秒换两三次就够：再快就看不清排名在怎么变。挨得太近的几次并成一次，最后那次不会漏掉。
    private func rankSoon() {
        let wait = 0.4 - (Self.now - lastRanking)
        guard wait > 0 else { return rank() }
        guard ranking == nil else { return }
        ranking = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            ranking = nil
            if stage == .scanning { rank() }
        }
    }

    private func rank() {
        lastRanking = Self.now
        let total = Double(max(1, tools.index.progress?.bytes ?? 0))
        let root = tools.index.scope.root
        let next = live.ranking(12).map {
            LiveRow(name: $0.name.isEmpty ? ($0.kind == "small" ? "零散文件" : "其余") : AtlasNames.title($0.name, in: root), bytes: Int64($0.bytes),
                    share: $0.bytes / total, hue: $0.hue, done: $0.doneAt != nil)
        }
        if next != liveRows { AtlasFence.change(.hitShort) { liveRows = next } }
    }

    /// 有一级文件夹扫完了：响 found，在打点那一刻把扇区填成玻璃。
    func topsDone() {
        guard stage == .scanning else { return }
        let all = tools.index.topDone
        guard doneSeen < all.count else { doneSeen = min(doneSeen, all.count); return }
        let t = Self.now
        for (i, ev) in all[doneSeen...].enumerated() {
            var at = t + Double(min(i, 12)) * 0.03
            if foundPlayed < 10, t - lastFound >= 0.15 {
                Sound.play(.found, volume: 0.5)
                lastFound = t
                foundPlayed += 1
                at = t + Sfx.found.hitOffset
            }
            live.markDone(ev.name, at: at)
        }
        doneSeen = all.count
        rankSoon()
    }

    /// 显示一棵新扫好的树（或者别的页面已经扫好的那棵）。
    private func present(_ idx: SpaceIndex, revision rev: Int) async {
        trip += 1
        let me = trip
        let wasScanning = stage == .scanning
        cache.clear()
        let root = AtlasCrumb(id: 0, name: tools.index.scope.title)
        if wasScanning { live.keepHues() }
        guard let p = try? await cache.page(0, handle: idx.handle, mode: mode), me == trip else { return }
        if wasScanning {
            // 开场的弹跳没做完之前不收场
            let left = Self.shortestScan - (Self.now - scanStarted)
            if left > 0 { try? await Task.sleep(for: .seconds(left)) }
            guard me == trip else { return }
            let ok = !(tools.index.partial)
            Sound.play(ok ? .scanDone : .click)
            if ok { Haptics.tap(.levelChange) }
            try? await Task.sleep(for: .seconds(ok ? Sfx.scanDone.hitOffset : 0))
            guard me == trip else { return }
        }
        tree = idx
        revision = rev
        AtlasFence.change(nil) { scope = tools.index.scope }
        history = []; future = []
        let from = wasScanning ? live.figure(p.slice) : AtlasFigure(focus: 0)
        commit(p, crumbs: [root], from: from, reveal: true)
        FrameMonitor.mark("atlas=ready")
        // 编号只在原来那棵树里有效；等的时候又重新扫了一遍，就不去了
        if let l = locating, l.tree == tree?.handle { locate(l.node) }
        announce("扫描完成，\(root.name)\(focus.partial ? "至少" : "共") \(Bytes.format(p.bytes))" + (focus.partial ? "，有的文件夹读不了" : ""))
    }

    /// 同一棵树变了（移走、撤销）：重新取当前这一层，收拢或张开。
    private func refresh(_ rev: Int) async {
        guard let tree else { return }
        trip += 1
        let me = trip
        cache.clear()
        var trail = crumbs
        while let c = trail.last {
            if let p = try? await cache.page(c.id, handle: tree.handle, mode: mode) {
                guard me == trip else { return }
                revision = rev
                commit(p, crumbs: trail, from: figure(), reveal: false)
                return
            }
            guard me == trip else { return }
            // 当前这一层自己也没了：退到还在的那一层
            trail.removeLast()
        }
    }

    // MARK: 提交一层

    /// 画面此刻的样子：下一次变形从这里接着走。
    private func figure() -> AtlasFigure {
        guard let page else { return AtlasFigure(focus: 0) }
        if animating, let morph { return morph.snapshot(at: Self.now) }
        return AtlasFigure(page.layout, focus: page.node)
    }

    /// 换上新的一列行。行一次就位，再由 AtlasList 用同一个进度把每行从旧位置滑过来：
    /// 只有平移，不排版、不重新栅格化，和环的变形叠在一起也不掉帧。
    private func seat(_ next: [AtlasRow], slide: Bool) {
        var s = AtlasSlide(tick: shift.tick)
        if slide {
            var was: [Int: Int] = [:]
            for (i, r) in rows.enumerated() { was[r.slot] = i }
            for (i, r) in next.enumerated() {
                if let o = was[r.slot] { if o != i { s.moved[r.slot] = o - i } } else { s.born.insert(r.slot) }
            }
            s.tick += 1
            s.at = Self.now
        }
        rows = next
        shift = s
    }

    private func commit(_ p: AtlasPage, crumbs trail: [AtlasCrumb], from: AtlasFigure, reveal: Bool, prepared: AtlasMorph? = nil) {
        let m = prepared ?? AtlasMorph.make(from: from, to: p.layout, focus: p.node, reveal: reveal, reduce: reduceMotion)
        m.pinned = pinNext
        pinNext = nil
        page = p
        morph = m
        WindowCalm.hold()
        let anim: Animation = m.kind == .up ? HitCurve.drillOut.animation : m.kind == .fade ? .easeOut(duration: 0.2) : .hit
        let next = AtlasRow.seated(sort.apply(p.rows), after: rows, sameLevel: m.kind == .same)
        AtlasFence.change(anim) {
            pointer.reset()
            if reveal { stage = .ready }
            animating = true
            settled = false
            layoutVersion += 1
            updateHistoryFlags()
            crumbs = trail
            focus = Focus(node: p.node, name: trail.last?.name ?? "", bytes: p.bytes, files: p.files,
                          partial: p.slice.raw.nodeFlags(0).contains(.hasDenied) || (p.node == 0 && tools.index.summary?.locked.isEmpty == false))
            seat(next, slide: m.kind == .same)
            if m.kind == .dive || m.kind == .up { gulp += 1 }
            if unreadable != nil, m.kind != .same || !focus.partial { unreadable = nil }
        }
        findUnreadable()
        // 图出来了，方向键马上能用
        if reveal { mouse?.takeFocus() }
        FrameMonitor.note(String(format: "atlas commit %@ node=%u segs=%d morph=%d groups=%d load=%.1fms", "\(m.kind)", p.node,
                                 p.layout.count, m.count, m.groups.count, p.loadMs))
        relabel()
        if m.pinned == nil { finish(m) }
    }

    /// 变形走完之后收尾。字在环差不多停住的时候就开始淡入，不等最后那一点尾巴。
    private func finish(_ m: AtlasMorph) {
        Task {
            try? await Task.sleep(for: .seconds(m.total * (m.kind == .fade ? 0.4 : 0.62)))
            guard morph === m else { return }
            AtlasFence.change(.hitShort) { settled = true }
            try? await Task.sleep(for: .seconds(m.total * 0.45 + 0.03))
            guard morph === m else { return }
            morph = nil
            AtlasFence.change(nil) {
                animating = false
                layoutVersion += 1
            }
        }
    }

    /// 调试：放开钉住的变形。
    func unpin() {
        guard let m = morph, m.pinned != nil else { return }
        m.pinned = nil
        m.startedAt = nil
        AtlasFence.change(nil) { layoutVersion += 1 }
        finish(m)
    }

    func setRadius(_ r: CGFloat) {
        guard abs(r - radius) > max(1, radius * 0.012) else { return }
        radius = r
        relabel()
    }

    /// 环上的字和实际半径有关，单独在后台排。
    private func relabel() {
        guard let page, radius > 60 else { return }
        let r = radius
        labelTask?.cancel()
        labelTask = Task {
            let l = await Task.detached(priority: .userInitiated) { AtlasLabels.make(page.layout, page.slice, radius: r) }.value
            guard !Task.isCancelled, self.page === page else { return }
            AtlasFence.change(nil) { labels = l }
        }
    }

    func setMode(_ m: AtlasColorMode) {
        guard m != mode else { return }
        AtlasFence.change(.hitShort) { mode = m }
        Sound.play(.click, volume: 0.6)
        cache.clear()
        guard let page, stage == .ready else { return }
        trip += 1
        let me = trip
        Task {
            let p = await Task.detached(priority: .userInitiated) { page.recolored(m) }.value
            guard me == trip, self.page === page else { return }
            cache.put(p)
            commit(p, crumbs: crumbs, from: figure(), reveal: false)
        }
    }

    // MARK: 走动

    /// 钻进地图上的第 seg 段。
    func enter(segment seg: Int) {
        guard let page, seg < page.layout.count else { return }
        let row = Int(page.layout.row[seg])
        let kind = page.slice.raw.nodeKind(row)
        guard kind.isContainer else {
            explain(kind, name: page.slice.title(row))
            return
        }
        let chain = page.slice.chain(row).map { AtlasCrumb(id: page.slice.raw.ids[$0], name: page.slice.title($0)) }
        go(crumbs + chain, .glideIn)
    }

    /// 钻进清单里的一行。
    func enter(row: AtlasRow) {
        guard row.enterable else {
            explain(row.kind, name: row.title)
            return
        }
        go(crumbs + [AtlasCrumb(id: row.id, name: row.title)], .glideIn)
    }

    func goUp() {
        guard stage == .ready, crumbs.count > 1 else { return }
        go(Array(crumbs.dropLast()), .glideOut)
    }

    func jump(toCrumb i: Int) {
        guard i < crumbs.count - 1 else { return }
        go(Array(crumbs.prefix(i + 1)), .glideOut)
    }

    func goBack() {
        guard stage == .ready, let last = history.popLast() else { return }
        future.append(crumbs)
        go(last, last.count >= crumbs.count ? .glideIn : .glideOut, record: false)
    }

    func goForward() {
        guard stage == .ready, let next = future.popLast() else { return }
        history.append(crumbs)
        go(next, next.count >= crumbs.count ? .glideIn : .glideOut, record: false)
    }

    func setEviction(_ r: CloudEvictRequest?) { AtlasFence.change(nil) { eviction = r } }

    /// 只留云端之后：树上减掉它的大小，这一层收拢。
    /// 树的版本会加 1，页面看到之后自己重新取这一层（见 sync）。
    func markEvicted(_ id: UInt32) async { await tools.index.evicted([id]) }

    /// 走到这个节点所在的那一层并选中它（文件夹直接进去）。页面还没显示这棵树时先记着，显示出来再走。
    func locate(_ node: UInt32) {
        guard stage == .ready, let tree, tree === tools.index.index, let root = crumbs.first else {
            locating = tools.index.index.map { (node, $0.handle) }
            return
        }
        locating = nil
        Task {
            guard let (trail, kind) = await AtlasTrail.resolve(node, handle: tree.handle, root: root) else {
                tell(.init(title: "没找到它", detail: "它可能已经被移走了。"))
                return
            }
            // 文件夹直接进去；文件停在它所在的那一层，并选中它
            if kind.isContainer { go(trail, .glideIn) } else { go(Array(trail.dropLast()), .glideIn, select: node) }
        }
    }

    /// 正看着的这一层里读不了的文件夹（要先问树，晚一点才来）。
    private func findUnreadable() {
        let node = focus.node, path = page?.path ?? ""
        guard focus.partial, let tree else { return }
        Task {
            let access = tools.permissions.fullDiskAccess
            var found = await Unreadable.find(tree.handle, under: node == 0 ? nil : node, includeLibrary: true, fullDisk: access)
            // 需要授权的没有打开过，树上不算「读不了」：接在后面
            let locked = (tools.index.summary?.locked ?? []).filter { path.isEmpty || path == "/" || $0.path.hasPrefix(path + "/") }
            if !locked.isEmpty {
                let more = locked.prefix(20).map { Unreadable.Folder(path: $0.path) }
                found = Unreadable(count: (found?.count ?? 0) + locked.count, folders: (found?.folders ?? []) + more, fullDisk: .denied)
            }
            guard focus.node == node, self.tree === tree else { return }
            AtlasFence.change(.hitShort) { unreadable = found }
        }
    }

    func toggleList() { AtlasFence.change(.hit) { showsList.toggle() } }

    func setMapFocused(_ on: Bool) {
        if on != mapFocused { AtlasFence.change(.hitShort) { mapFocused = on } }
    }

    /// 只在 AtlasFence.change 里调用。
    private func updateHistoryFlags() {
        if canGoBack != !history.isEmpty { canGoBack = !history.isEmpty }
        if canGoForward != !future.isEmpty { canGoForward = !future.isEmpty }
    }

    /// 去另一层：先出声，环在声音的打点那一刻开始动（最快的一帧就在打点上），然后刹住。
    func go(_ trail: [AtlasCrumb], _ sfx: Sfx, record: Bool = true, select: UInt32? = nil) {
        guard stage == .ready, let tree, let target = trail.last else { return }
        if target.id == focus.node {
            if let select { self.select(node: select) }
            return
        }
        trip += 1
        let me = trip
        if record {
            history.append(crumbs)
            if history.count > 64 { history.removeFirst() }
            future = []
        }
        dismissNotice()
        Sound.play(sfx)
        let hit = Self.now + sfx.hitOffset
        // 正在变形时要从打点那一刻的画面接着走，不能提前配对
        let from = animating ? nil : figure()
        let reduce = reduceMotion
        Task {
            guard let p = try? await cache.page(target.id, handle: tree.handle, mode: mode) else {
                if me == trip {
                    Sound.play(.deny)
                    AtlasFence.change(nil) { shake += 1 }
                }
                return
            }
            var prepared: AtlasMorph?
            if let from {
                prepared = await Task.detached(priority: .userInitiated) {
                    AtlasMorph.make(from: from, to: p.layout, focus: p.node, reduce: reduce)
                }.value
            }
            let wait = hit - Self.now
            if wait > 0.001 { try? await Task.sleep(for: .seconds(wait)) }
            guard me == trip else { return }
            Haptics.tap(.alignment)
            FrameMonitor.mark("atlas=\(sfx == .glideIn ? "dive" : "up")")
            FrameMonitor.note(String(format: "atlas late %.1fms", max(0, (Self.now - hit) * 1000)))
            commit(p, crumbs: trail, from: from ?? figure(), reveal: false, prepared: prepared)
            if let select { self.select(node: select) }
            announce("\(target.name)，\(Bytes.format(p.bytes))")
        }
    }

    // MARK: 选中和悬停

    func select(_ seg: Int?) { pointer.focus(seg) }

    private func select(node: UInt32) {
        pointer.focus(page?.layout.segment(ofNode: node))
    }

    /// 悬停停住 120 ms 后预取下一层。
    func hoverChanged() {
        hoverTask?.cancel()
        guard let seg = pointer.hovered, let page, let tree else { return }
        let row = Int(page.layout.row[seg])
        guard page.slice.raw.nodeKind(row).isContainer else { return }
        prefetch(page.slice.raw.ids[row], tree)
    }

    func hoverRow(_ r: AtlasRow?) {
        guard !animating else { return }
        pointer.hoverRow(r.flatMap { $0.isRest ? nil : $0.id }, in: page?.layout)
        hoverTask?.cancel()
        if let r, r.enterable, let tree { prefetch(r.id, tree) }
    }

    private func prefetch(_ node: UInt32, _ tree: SpaceIndex) {
        guard cache.peek(node) == nil else { return }
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, self.tree === tree else { return }
            _ = try? await cache.page(node, handle: tree.handle, mode: mode)
        }
    }

    /// 键盘在环上走一步。
    enum Step { case next, previous, inward, outward }

    func move(_ step: Step) {
        guard stage == .ready, let l = page?.layout, l.count > 0 else { return }
        guard let cur = pointer.focused ?? pointer.hovered else {
            pointer.focus(l.byRing[0].first.map(Int.init))
            Sound.tick()
            return
        }
        var to: Int?
        switch step {
        case .next, .previous:
            let list = l.byRing[Int(l.ring[cur]) - 1]
            if let i = list.firstIndex(of: Int32(cur)) {
                to = Int(list[(i + (step == .next ? 1 : list.count - 1)) % list.count])
            }
        case .inward: to = l.parent[cur] >= 0 ? Int(l.parent[cur]) : nil
        case .outward: to = l.subEnd[cur] > Int32(cur) + 1 ? cur + 1 : nil
        }
        guard let to, to != cur else { return }
        if pointer.hovered != nil { pointer.hover(nil, in: l) }
        pointer.focus(to)
        Sound.tick()
        announceSegment(to)
    }

    /// 回车：钻进键盘焦点所在的文件夹；文件就快速查看。
    func activate() {
        guard let seg = pointer.active, let page else { return }
        if page.slice.raw.nodeKind(Int(page.layout.row[seg])).isContainer { enter(segment: seg) } else { quickLook() }
    }

    /// Esc：依次关掉查找、说明、停止扫描、返回上一层。
    func escape() {
        if search.active { search.close(); return }
        if stage == .scanning { stop(); return }
        if notice != nil { dismissNotice(); return }
        goUp()
    }

    // MARK: 动手

    /// 一段或清单一行要动手时用到的东西。
    struct Target {
        var id: UInt32
        var name: String
        var path: String?
        var kind: NodeKind
        var flags: NodeFlags
        /// 飞向移走篮的起点（ToolHost.space）。
        var rect: CGRect?
    }

    func target(segment seg: Int) -> Target? {
        guard let page, seg < page.layout.count else { return nil }
        let row = Int(page.layout.row[seg])
        let c = page.layout.centroid(seg)
        let p = CGPoint(x: mapFrame.midX + c.x * radius, y: mapFrame.midY + c.y * radius)
        return Target(id: page.slice.raw.ids[row], name: page.slice.title(row), path: page.slice.path(of: row),
                      kind: page.slice.raw.nodeKind(row), flags: page.slice.raw.nodeFlags(row),
                      rect: CGRect(x: p.x - 50, y: p.y - 13, width: 100, height: 26))
    }

    func target(row: AtlasRow, rect: CGRect? = nil) -> Target? {
        guard let page, !row.isRest else { return nil }
        let base = page.path == "/" ? "" : page.path
        return Target(id: row.id, name: row.title, path: row.kind == .smallFiles ? nil : base + "/" + row.name, kind: row.kind,
                      flags: row.flags, rect: rect ?? page.layout.segment(ofNode: row.id).flatMap { target(segment: $0)?.rect })
    }

    /// 快捷键对谁动手：清单的光标优先，其次是悬停或选中的扇区。
    var activeTarget: Target? {
        if let id = listCursor, let r = rows.first(where: { $0.id == id }) { return target(row: r) }
        return pointer.active.flatMap { target(segment: $0) }
    }

    func refusal(_ t: Target) -> String? {
        AtlasText.refusal(kind: t.kind, flags: t.flags, path: t.path, scope: tools.index.scope)
    }

    /// 加入或移出移走篮（⌘⌫、右键菜单、清单行的圆圈）。
    func toggleBasket(_ t: Target?) {
        guard let t, let tree else { return }
        if let p = t.path, tools.basket.contains(p) {
            tools.basket.remove(paths: [p])
            Sound.play(.click, volume: 0.5)
            return
        }
        if let why = refusal(t) {
            deny(t.name, why)
            return
        }
        Task {
            // 点的时候才去取 (dev, ino)：核对和移动都要靠它认准是同一个东西
            guard let i = try? await ToolEngine.info(tree.handle, [t.id]).first, self.tree === tree else { return }
            let c = RemovalCandidate(path: i.path, dev: i.dev, ino: i.ino, bytes: i.bytes, files: i.files, page: .atlas, nodeID: t.id,
                                     asOf: tree.readAt)
            tools.basket.add(c, from: t.rect, reduceMotion: reduceMotion)
        }
    }

    /// 被拒绝：响一声，横着晃一下，说明原因。
    func deny(_ name: String, _ why: String) {
        Sound.play(.deny)
        AtlasFence.change(nil) { shake += 1 }
        tell(Notice(title: "“\(name)” 不能移动", detail: why))
    }

    private func explain(_ kind: NodeKind, name: String) {
        switch kind {
        case .locked:
            tell(Notice(title: "“\(name)” 需要授权", detail: "这是其他应用的数据。开启完全磁盘访问权限后重新扫描，就能看到里面。", needsAccess: true))
        case .denied:
            tell(Notice(title: "“\(name)” 读不了", detail: "没有权限进入这个文件夹，所以不知道它有多大。",
                        needsAccess: tools.permissions.fullDiskAccess == .denied))
        case .mount: tell(Notice(title: "“\(name)” 是另一个磁盘", detail: "它不占这个磁盘的空间，所以没有进去量。"))
        case .cloud: tell(Notice(title: "“\(name)” 在云端", detail: "内容没有下载到这台 Mac，不占本地空间。"))
        default: break
        }
    }

    func tell(_ n: Notice) {
        AtlasFence.change(.hitShort) { notice = n }
        announce(n.title + "。" + n.detail)
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(n.needsAccess ? 12 : 5))
            guard !Task.isCancelled else { return }
            dismissNotice()
        }
    }

    func dismissNotice() {
        noticeTask?.cancel()
        if notice != nil { AtlasFence.change(.hitShort) { notice = nil } }
    }

    func quickLook(_ t: Target? = nil) {
        guard let p = (t ?? activeTarget)?.path else { return }
        QuickLook.shared.toggle([p])
    }

    func reveal(_ t: Target?) { reveal(path: t?.path) }

    func reveal(path: String?) {
        guard let p = path, !TestMode.skips("reveal") else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }

    func copyPath(_ t: Target?) {
        guard let p = t?.path, !TestMode.skips("copy path") else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }

    func openAccessSettings() {
        guard !TestMode.skips("open settings") else { return }
        tools.openFullDiskAccessSettings()
    }

    /// 选一个文件夹来扫。
    func chooseFolder() {
        guard !TestMode.skips("open panel") else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        panel.message = "选一个文件夹，看看里面什么最占空间"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scope = .folder(ToolEnv.canonical(url.path))
        startScan()
    }

    // MARK: 旁白

    func announce(_ text: String) {
        Speak.say(text)
    }

    private func announceSegment(_ seg: Int) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let page else { return }
        let r = Int(page.layout.row[seg])
        announce("\(page.slice.title(r))，\(Bytes.format(page.slice.bytes(r)))，占 \(AtlasText.percent(page.slice.share(r)))")
    }

    /// 摘要：「空间星图：文稿，共 120 GB，最大的是 影片 45 GB」。
    var summaryText: String {
        guard stage == .ready, let page else { return "空间星图" }
        var s = "空间星图：\(focus.name)，\(focus.partial ? "至少" : "共") \(Bytes.format(focus.bytes))"
        if let r = page.rows.first(where: { !$0.isRest }) { s += "，最大的是 \(r.title) \(Bytes.format(r.bytes))" }
        return s
    }
}

// MARK: - 查找

/// ⌘F：按名字找，回车跳过去。
@MainActor
@Observable
final class AtlasSearch {
    private(set) var active = false
    var text = "" { didSet { if text != oldValue { run() } } }
    private(set) var hits: [FindHit] = []
    private(set) var busy = false
    var picked = 0

    @ObservationIgnored weak var model: AtlasModel?
    @ObservationIgnored private var task: Task<Void, Never>?

    func open() {
        guard model?.stage == .ready else { return }
        AtlasFence.change(.hitShort) { active = true }
    }

    func close() {
        guard active else { return }
        task?.cancel()
        AtlasFence.change(.hitShort) {
            active = false
            hits = []
            busy = false
            if !text.isEmpty { text = "" }
        }
        // 焦点原来在搜索框里：还给地图，方向键马上能用
        model?.mouse?.takeFocus(closingSearch: true)
    }

    private func run() {
        task?.cancel()
        picked = 0
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let handle = model?.tools.index.index?.handle else {
            hits = []
            busy = false
            return
        }
        busy = true
        task = Task {
            // 连着打字时只查最后一次
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let r = await Self.find(q, handle)
            guard !Task.isCancelled else { return }
            AtlasFence.change(nil) {
                hits = r
                busy = false
            }
            Speak.say(r.isEmpty ? "没有叫这个名字的大东西" : "找到 \(r.count) 个")
        }
    }

    /// 按名字找。图上写的是访达里的中文名（影片、下载），树上存的是原名：两种都认，中文名对上的那几个排在最前。
    static func find(_ q: String, _ handle: UInt64, limit: Int = 60) async -> [FindHit] {
        let plain = (try? await ToolEngine.find(handle, q, limit: limit)) ?? []
        var named: [FindHit] = []
        for path in AtlasNames.paths(matching: q) {
            // 同名的文件夹可能有很多，只要这一个位置上的
            let raw = (path as NSString).lastPathComponent
            if let h = try? await ToolEngine.find(handle, raw, limit: 400).first(where: { $0.path == path }) { named.append(h) }
        }
        named.sort { $0.bytes > $1.bytes }
        let seen = Set(named.map(\.id))
        return named + plain.filter { !seen.contains($0.id) }
    }

    func step(_ d: Int) {
        guard !hits.isEmpty else { return }
        picked = max(0, min(hits.count - 1, picked + d))
    }

    func go(_ hit: FindHit? = nil) {
        guard let model, let h = hit ?? (hits.indices.contains(picked) ? hits[picked] : nil),
              model.tools.index.index != nil else { return }
        close()
        model.locate(h.id)
    }
}

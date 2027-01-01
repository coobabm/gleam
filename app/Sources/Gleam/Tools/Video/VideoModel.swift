import AppKit
import Foundation
import Observation
import SwiftUI

// 视频工程（接口见 core/include/gleam_video.h）。
//
// - 扫描在后台，头一次要十几秒（引擎会给视频取画面来比）：一路收事件，找到的名字和看完的数目马上显示，随时能停。
// - 勾选：默认就是引擎说的那些；用户自己改过的记在 mine 里，只重扫一两个工程时不丢。
//   「多余的视频」从不默认勾，「按建议选中」只勾引擎说可移走的；同一支片子至少留一个，这里拦一次，引擎核对时再拦一次。
// - 移走和放回之后，只重扫涉及的工程。结果只放在内存里，不写磁盘。

@MainActor
@Observable
final class VideoModel: ToolPageModel {
    enum Phase: Equatable { case idle, scanning, ready, failed(String) }

    enum Tab: Hashable, Sendable {
        case episodes, group(VideoGroup)
        var title: String {
            switch self {
            case .episodes: return "各期"
            case .group(let g): return g.title
            }
        }
        var id: String { if case .group(let g) = self { return g.rawValue } else { return "episodes" } }
    }

    struct ScanProgress: Equatable {
        var total = 0
        var done = 0
        var current: String?
        var bytes: Int64 = 0
        /// 还没看完的（只剩两三个时才写出来：剩下的多半是最大的那个，要多等几秒）。
        var left: [String] = []
        /// 正在取画面的那支片子。
        var film: String?
        var fraction: Double? { total > 0 ? Double(done) / Double(total) : nil }
        /// 都看完了，正在各个工程之间互相核对。
        var matching: Bool { total > 0 && done >= total }
    }

    /// 某个范围里勾了多少。
    struct Tally: Equatable {
        /// 要交出去的项数（套在别的已勾文件夹里面的不另算）。
        var count = 0
        var freed: Int64 = 0
        var occupied: Int64 = 0
        /// 引擎建议默认勾的有几项，其中勾着几项。
        var suggested = 0
        var suggestedOn = 0
        /// 「全选」会带上的有几项，其中勾着（或跟着外层走）的有几项。
        var able = 0
        var ableOn = 0
        var check: CategoryState.Check {
            if count == 0 { return .off }
            if able > 0, ableOn == able { return .on }
            return suggestedOn == suggested && count == suggested ? .on : .mixed
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var library = VideoLibrary()
    private(set) var progress = ScanProgress()
    /// 上一次是中途停下的（手上可能还有更早的结果）。
    private(set) var stopped = false
    private(set) var scope: VideoScope?
    private(set) var tab: Tab = .group(.frames)
    /// 总览里只看哪一组。
    private(set) var filter: VideoGroup?
    private(set) var picked: Set<String> = []
    /// 键：工程的路径，或者「工程\0期」。空串是全部。
    private(set) var tallies: [String: Tally] = [:]
    /// 移走以后还在废纸篓里的。清倒之前磁盘空间不会变，页面上要一直说清楚；清倒了、在访达里放回了就不再说。
    private(set) var trash = VideoTrash()
    /// 正在后台重新看的工程。
    private(set) var refreshing: Set<String> = []
    /// 列表回到顶上。
    private(set) var resetTick = 0
    /// 每移走一批、每看完一个工程加 1：光球吞一下。
    private(set) var gulp = 0
    private(set) var burst = 0
    let focus = VideoFocus()
    /// 刚扫完那一下，各行依次滑进来；从明细退回来时不再来一遍。
    @ObservationIgnored private(set) var entrance = false
    /// 胶片：扫描时推进，移走时烧掉几格。
    let reel = FilmReelModel()

    @ObservationIgnored let tools: ToolsModel
    /// 用户自己改过的勾。
    @ObservationIgnored private var mine: [String: Bool] = [:]
    @ObservationIgnored private var job: UInt64?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var items: [String: VideoItem] = [:]
    /// 扫描途中移走或放回过的路径：这次扫描可能是在那之前读的，扫完要把它们所在的工程再看一眼。
    @ObservationIgnored private var touched: Set<String> = []
    /// 每个工程重新看过几次：晚回来的旧结果不能盖掉新的。
    @ObservationIgnored private var visits: [String: Int] = [:]
    /// 整个移走了的工程：放回来时还认得。
    @ObservationIgnored private var lost: Set<String> = []
    @ObservationIgnored private var trashCounts = 0

    init(tools: ToolsModel) {
        self.tools = tools
        // 点胶片上的一格：去看它所在的工程（在工程里时去看它所在的那一期）
        reel.onOpen = { [weak self] c in
            guard let self, phase == .ready else { return }
            open(VideoScope(project: c.project, episode: scope == nil ? nil : c.episode), tab: .group(c.group))
        }
        tools.register(self, for: .video)
        tools.registerAutopilot(.video) { [weak self] in await self?.autopilot($0) }
    }

    // MARK: ToolPageModel

    var isBusy: Bool { phase == .scanning }
    var badge: String? {
        let free = library.shares.reduce(0) { $0 + $1.bytes }
        return phase == .ready && free > 0 ? Bytes.format(free) : nil
    }

    func rescan() { scan() }

    func stop() {
        guard let job else { return }
        VideoEngine.cancel(job)
    }

    // MARK: 扫描

    func scan() {
        guard !isBusy else { return }
        run += 1
        let mineRun = run
        let job = VideoEngine.beginJob()
        self.job = job
        Sound.play(.scanStart, volume: 0.7)
        withAnimation(.hit) {
            phase = .scanning
            progress = ScanProgress()
            stopped = false
            burst += 1
        }
        reel.beginScan()
        FrameMonitor.mark("video:scan")
        Task { await scan(run: mineRun, job: job) }
    }

    private func scan(run mineRun: Int, job: UInt64) async {
        // 桌面、文稿这些受保护的文件夹先一个一个问过系统，不在扫描途中接连弹窗
        await tools.permissions.preflight(cancelled: { [weak self] in self?.run != mineRun || self?.job == nil })
        let inbox = VideoInbox()
        let home = ToolEnv.home
        let call = Task {
            defer { inbox.finish() }
            return try await VideoEngine.scan(home: home, job: job) { inbox.push($0) }
        }
        var revealed = 0
        while !inbox.finished || revealed < inbox.count {
            try? await Task.sleep(for: .milliseconds(90))
            guard mineRun == run else { return }
            // 一拍最多亮一个：八条线程一起收尾时，一下子来好几个也看得清
            if inbox.finished, progress.total > 14 { // 扫完了就别让人等着看动画
                revealed = inbox.count
                note(inbox, done: revealed, name: inbox.name(revealed - 1), sound: false)
                break
            }
            if revealed < inbox.count {
                revealed += 1
                note(inbox, done: revealed, name: inbox.name(revealed - 1), sound: true)
            } else if progress.total != inbox.total || progress.left != inbox.left || progress.film != inbox.film {
                note(inbox, done: revealed, name: nil, sound: false)
            }
        }
        do {
            let wire = try await call.value
            guard mineRun == run else { return }
            self.job = nil
            if wire.cancelled {
                stopped = true
                Sound.play(.click)
                withAnimation(.hit) { phase = library.projects.isEmpty ? .idle : .ready }
                syncReel(animated: false)
                let late = Self.owners(touched, in: library)
                touched = []
                if phase == .ready { refresh(late) }
                return
            }
            let lib = await Task.detached(priority: .userInitiated) { VideoLibrary(wire) }.value
            guard mineRun == run else { return }
            // 工程很少时一闪就完，看不清发生了什么
            finish(lib)
        } catch {
            guard mineRun == run else { return }
            self.job = nil
            Sound.play(.deny)
            withAnimation(.hit) { phase = .failed(error.localizedDescription) }
        }
    }

    private func note(_ inbox: VideoInbox, done: Int, name: String?, sound: Bool) {
        let new = ScanProgress(total: inbox.total, done: done, current: name ?? progress.current, bytes: inbox.bytes, left: inbox.left, film: inbox.film)
        if new != progress { progress = new }
        guard let name else { return }
        gulp += 1
        reel.expose(name, left: max(0, inbox.total - done), next: done >= inbox.total - 3 ? inbox.left.first : nil)
        if sound { Sound.play(done <= 6 ? .found : .tick, volume: done <= 6 ? 0.4 : 0.8) }
    }

    private func finish(_ lib: VideoLibrary) {
        mine = [:]
        entrance = true
        Task { try? await Task.sleep(for: .seconds(1.2)); entrance = false }
        Sound.playThen(.scanDone, volume: 0.7, paint: 0.018) { [self] in
            var lib = lib
            // 扫描途中移走的，这次扫描可能还看见它们：先拿掉已经不在的，再把那几个工程重新看一遍
            let late = Self.owners(touched, in: lib)
            touched = []
            for i in lib.projects.indices where late.contains(lib.projects[i].path) { lib.projects[i].drop { !Self.exists($0) } }
            if !late.isEmpty { lib.projects.removeAll { late.contains($0.path) && !Self.exists($0.path) } }
            WindowCalm.hold()
            withAnimation(.hit) {
                library = lib
                if let s = scope, lib.projects.first(where: { $0.id == s.project })?.episode(s.episode) == nil, s.episode != nil { scope = nil }
                if let s = scope, !lib.projects.contains(where: { $0.id == s.project }) { scope = nil }
                if let f = filter, lib.shares.first(where: { $0.group == f })?.count == 0 { filter = nil }
                rebuild()
                phase = .ready
            }
            syncReel(animated: false)
            tools.badgeChanged()
            FrameMonitor.mark("video:ready")
            FrameMonitor.note("video projects=\(lib.projects.count) items=\(items.count) picked=\(picked.count) freed=\(total.freed) ms=\(lib.elapsedMs)")
            Speak.say(lib.projects.isEmpty ? "没有找到视频工程"
                : "找到 \(lib.projects.count) 个视频工程，已勾选的能腾出 \(Bytes.format(total.freed))")
            refresh(late)
            recountTrash()
        }
    }

    private nonisolated static func exists(_ path: String) -> Bool { var st = stat(); return lstat(path, &st) == 0 }

    // MARK: 看哪里

    var project: VideoProject? { scope.flatMap { s in library.projects.first { $0.id == s.project } } }
    var episode: VideoEpisode? { project?.episode(scope?.episode) }

    func open(_ s: VideoScope, tab want: Tab? = nil) {
        guard s != scope, let p = library.projects.first(where: { $0.id == s.project }) else { return }
        Sound.play(.glideIn, volume: 0.7)
        WindowCalm.hold()
        withAnimation(.hit) {
            scope = s
            tab = want.flatMap { tabs(p, s.episode).contains($0) ? $0 : nil } ?? firstTab(p, s.episode)
        }
        focus.id = nil
        syncReel(animated: true)
        FrameMonitor.mark("video:open")
    }

    func back() {
        guard let s = scope else { return }
        Sound.play(.glideOut, volume: 0.7)
        WindowCalm.hold()
        withAnimation(.hit) {
            scope = s.episode == nil ? nil : VideoScope(project: s.project)
            if s.episode != nil { tab = .episodes }
        }
        // 回到刚才那一行上
        focus.id = s.episode ?? s.project
        syncReel(animated: true)
        FrameMonitor.mark("video:back")
    }

    func tabs(_ p: VideoProject, _ episode: String?) -> [Tab] {
        let shares = episode == nil ? p.shares : p.episode(episode)?.shares ?? []
        var out: [Tab] = []
        if episode == nil, p.episodes.count > 1 { out.append(.episodes) }
        out += shares.map { .group($0.group) }
        if episode == nil ? p.whole != nil : p.episode(episode)?.whole != nil { out.append(.group(.whole)) }
        return out
    }

    private func firstTab(_ p: VideoProject, _ episode: String?) -> Tab {
        let all = tabs(p, episode)
        if let f = filter, all.contains(.group(f)) { return .group(f) }
        if all.contains(.episodes) { return .episodes }
        let shares = episode == nil ? p.shares : p.episode(episode)?.shares ?? []
        return shares.max { $0.bytes < $1.bytes }.map { .group($0.group) } ?? .group(.whole)
    }

    func show(_ t: Tab) {
        guard t != tab else { return }
        Sound.play(.click, volume: 0.6)
        focus.id = nil
        withAnimation(.hitShort) { tab = t }
        FrameMonitor.mark("video:tab")
    }

    func show(filter f: VideoGroup?) {
        guard f != filter else { return }
        Sound.play(.click, volume: 0.6)
        focus.id = nil
        withAnimation(.hit) { filter = f; recount() }
        resetTick += 1
        FrameMonitor.mark("video:filter")
    }

    /// 总览里列出来的工程：筛了某一组时，按这一组的大小排。
    var shown: [VideoProject] {
        guard let f = filter else { return library.projects }
        func size(_ p: VideoProject) -> Int64 { p.shares.first { $0.group == f }?.bytes ?? 0 }
        return library.projects.filter { p in p.shares.contains { $0.group == f } }.sorted { bigger(size($0), size($1), $0.path, $1.path) }
    }

    var place: VideoPlace? { project.map { VideoPlace(project: $0, episode: episode, tab: tab) } }

    // MARK: 勾选

    /// `group`：只数这一组（总览里筛了某一组时用）。
    static func key(_ project: String, _ episode: String? = nil, group: VideoGroup? = nil) -> String {
        (episode.map { project + "\u{0}" + $0 } ?? project) + (group.map { "\u{1}" + $0.rawValue } ?? "")
    }

    var total: Tally { tallies[""] ?? Tally() }
    /// 现在看的这个范围。
    var current: Tally { scope.map { tallies[Self.key($0.project, $0.episode)] ?? Tally() } ?? total }

    /// 总览里筛了某一组时，另外几组里还勾着几项：按钮上的数是全部的，要说清楚。
    var elsewhere: Int {
        guard scope == nil, let f = filter else { return 0 }
        return total.count - (tallies[Self.key("", group: f)]?.count ?? 0)
    }

    func isOn(_ path: String) -> Bool { picked.contains(path) }

    /// 套在另一个勾着的文件夹里面（node_modules/.cache 在 node_modules 里）：会跟着外层一起移走。
    func carrier(of it: VideoItem) -> VideoItem? {
        var next = it.inside
        while let p = next, let c = items[p] {
            if picked.contains(p) { return c }
            next = c.inside
        }
        return nil
    }

    func toggle(_ it: VideoItem) {
        if let c = carrier(of: it) {
            Sound.play(.deny)
            tools.undo.notice("它会跟着外层一起移走", detail: "它在“\(c.title)”里面。想单独留着它，先把外层去掉。", warning: true)
            return
        }
        let on = !picked.contains(it.path)
        if on, it.group == .versions, isLastVersion(it) {
            Sound.play(.deny)
            tools.undo.notice("同一支片子至少留一个版本", detail: "这是“\(setName(of: it))”里最后一个没勾的。", warning: true)
            return
        }
        Sound.play(.click)
        set([it.path: on])
    }

    /// 勾上它以后，这一组就一个都不剩了。
    func isLastVersion(_ it: VideoItem) -> Bool {
        guard let s = set(of: it) else { return false }
        return s.items.allSatisfy { $0.path == it.path || picked.contains($0.path) }
    }

    private func set(of it: VideoItem) -> VideoSet? {
        library.projects.first { $0.id == it.project }?.sets.first { $0.id == it.set }
    }

    private func setName(of it: VideoItem) -> String { set(of: it)?.name ?? it.name }

    private func set(_ changes: [String: Bool]) {
        for (p, on) in changes { mine[p] = on }
        withAnimation(.snappySpring) {
            for (p, on) in changes { if on { picked.insert(p) } else { picked.remove(p) } }
            recount()
        }
        reel.light(picked)
    }

    /// 点这一项所在那一行的圈时，会不会勾上它。平时是引擎默认勾的那些；只看某一组时：
    /// 多余的视频是建议移走的（和「按建议选中」一样），依赖没有「建议」，用户专门筛出来点它，就是要勾它。
    private static func offered(_ it: VideoItem, in g: VideoGroup?) -> Bool {
        switch g {
        case .versions: return it.group == .versions && it.suggest == .move
        case .deps: return it.group == .deps
        case let g?: return it.group == g && it.suggested
        case nil: return it.suggested
        }
    }

    /// 不能一把勾上、要点进去自己看过的原因：可能是素材、写过要留、别处用着、正在用。
    private static let spared: Set<String> = ["keep_note", "odd_name", "used_elsewhere", "refs_unread", "in_use", "project_in_use"]

    /// 「全选」带不带上它：能重新生成的都带上，最近动过、还没有成品的也算；视频只带建议移走的，「你来定」的不带。
    static func sweepable(_ it: VideoItem) -> Bool {
        switch it.group {
        case .whole: return false
        case .versions: return it.suggest == .move
        // 别处有链接指着的依赖，移走了那边就打不开
        case .deps where !it.linkedBy.isEmpty: return false
        default: return it.suggested || spared.isDisjoint(with: it.holds)
        }
    }

    /// 「全选」：现在这个范围里能一起勾的全勾上。总览里筛了某一组时只勾这一组。
    func pickAll() {
        let g = scope == nil ? filter : nil
        let list = scopeItems.filter { g == nil || $0.group == g }
        var changes: [String: Bool] = [:]
        for it in list where it.group != .versions && Self.sweepable(it) && !picked.contains(it.path) { changes[it.path] = true }
        let inside = Set(list.lazy.filter { $0.group == .versions }.map(\.path))
        let sets = (project.map { [$0] } ?? library.projects).flatMap(\.sets)
        for (p, on) in advice(sets) where on && inside.contains(p) && !picked.contains(p) { changes[p] = true }
        if changes.isEmpty { Sound.play(.deny) } else { Sound.play(.click); set(changes) }
        // 建议留下的版本本来就不算能清理的，不用提
        let left = list.filter { $0.counted && !picked.contains($0.path) && carrier(of: $0) == nil }.count
        if left > 0 {
            tools.undo.notice(changes.isEmpty ? "能一起勾的都已经勾上了" : "已全选，有 \(left.formatted()) 项没跟着勾",
                              detail: "是要你看过再定的视频、可能是素材的、写过要留的，或者正在用的。点进去可以单独勾。")
        }
    }

    /// 工程、期那一行的圈：勾上建议的那些，一项建议都没有就勾上能一起勾的；已经勾着就全部去掉。
    /// 从不带上「你来定」和整个工程。
    /// `g`：总览里只看某一组时，勾和去掉都只动这一组。
    func toggleSuggested(_ s: VideoScope, in g: VideoGroup? = nil) {
        guard let p = library.projects.first(where: { $0.id == s.project }) else { return }
        let list = p.items(in: s.episode).filter { g == nil || $0.group == g }
        let t = tallies[Self.key(s.project, s.episode, group: g)] ?? Tally()
        var changes: [String: Bool] = [:]
        if t.count > 0 {
            for it in list where picked.contains(it.path) { changes[it.path] = false }
        } else {
            if g == .versions { changes = advice(p.sets.filter { set in set.items.contains { s.episode == nil || $0.episode == s.episode } }).filter(\.value) }
            else {
                for it in list where Self.offered(it, in: g) { changes[it.path] = true }
                if changes.isEmpty {
                    for it in list where it.group != .versions && Self.sweepable(it) { changes[it.path] = true }
                    let films = Set(list.lazy.filter { $0.group == .versions }.map(\.path))
                    for (path, on) in advice(p.sets) where on && films.contains(path) { changes[path] = true }
                }
            }
            guard !changes.isEmpty else {
                Sound.play(.deny)
                tools.undo.notice(g == .versions ? "这里没有建议移走的版本" : "这里的都要你看过再勾", detail: "点进去看看每一项写的原因，可以单独勾。", warning: true)
                return
            }
        }
        Sound.play(.click)
        set(changes)
    }

    /// 几组版本里，引擎说可移走的勾上，其余的去掉。
    private func advice(_ sets: [VideoSet]) -> [String: Bool] {
        var changes: [String: Bool] = [:]
        for s in sets {
            // 引擎总会建议留一个；万一没有，就把最新的那个留下。只看某一期时，留下的那个可能在别的期里
            let all = s.elsewhere == 0 ? s.items : s.items.first.flatMap(set(of:))?.items ?? s.items
            let keep = all.first { $0.suggest == .keep } ?? all.first { $0.suggest == .review } ?? all.max { $0.mtime < $1.mtime }
            for it in s.items { changes[it.path] = it.suggest == .move && it.path != keep?.path }
        }
        return changes
    }

    /// 多余的视频「按建议选中」：正好是引擎说可移走的那些，「你来定」的一个都不带。
    func takeAdvice(in sets: [VideoSet]) {
        let changes = advice(sets)
        guard changes.values.contains(true) else {
            Sound.play(.deny)
            tools.undo.notice("没有建议移走的", detail: "剩下的都要你自己看过再决定。", warning: true)
            return
        }
        Sound.play(.click)
        set(changes)
    }

    /// 其他几组：恢复成引擎默认勾的那些。
    func resetPicks(_ list: [VideoItem]) {
        Sound.play(.click)
        set(Dictionary(list.map { ($0.path, $0.suggested) }, uniquingKeysWith: { a, _ in a }))
        for it in list { mine[it.path] = nil }
    }

    func clearPicks(_ list: [VideoItem]) {
        Sound.play(.click, volume: 0.7)
        set(Dictionary(list.map { ($0.path, false) }, uniquingKeysWith: { a, _ in a }))
    }

    private func rebuild() {
        items = Dictionary(library.projects.flatMap(\.items).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        picked = Set(items.values.lazy.filter { self.mine[$0.path] ?? $0.suggested }.map(\.path))
        // 重扫以后没勾的那个可能已经不在了：同一支片子还是要留一个，留引擎建议的
        for s in library.projects.lazy.flatMap(\.sets) where s.items.allSatisfy({ picked.contains($0.path) }) {
            if let keep = s.items.first { picked.remove(keep.path); mine[keep.path] = nil }
        }
        recount()
    }

    /// 一件要交出去的东西：它自己，和勾没勾都会跟着它一起走的（node_modules 里的 .cache）。
    /// 单子上、按钮上、提示条和移走记录里写的都是加在一起的数。
    struct Parcel {
        var item: VideoItem
        var along: [VideoItem] = []
        var freed: Int64 { along.reduce(item.reclaimable) { $0 + $1.reclaimable } }
        var occupied: Int64 { along.reduce(item.bytes) { $0 + $1.bytes } }
    }

    /// 套在别的已勾文件夹里面的不单独交，算在外层那一件里。
    func parcels(_ list: [VideoItem]) -> [Parcel] {
        var out: [Parcel] = [], at: [String: Int] = [:], along: [String: [VideoItem]] = [:]
        for it in list {
            if let c = outermost(of: it) { along[c.path, default: []].append(it) } else if picked.contains(it.path) {
                at[it.path] = out.count
                out.append(Parcel(item: it))
            }
        }
        for (path, items) in along { if let i = at[path] { out[i].along = items } }
        return out
    }

    /// 会带着它一起走的那一件：一层层往外找，最外面的勾着的那个。
    private func outermost(of it: VideoItem) -> VideoItem? {
        var found = carrier(of: it)
        while let c = found, let next = carrier(of: c) { found = next }
        return found
    }

    private func recount() {
        var out: [String: Tally] = [:]
        func add(_ key: String, _ it: VideoItem, _ suggested: Bool, sent: Bool, on: Bool) {
            var t = out[key] ?? Tally()
            if suggested { t.suggested += 1; if on { t.suggestedOn += 1 } }
            if sent { t.count += 1 }
            if Self.sweepable(it) { t.able += 1; if on { t.ableOn += 1 } }
            if on { t.freed += it.reclaimable; t.occupied += it.bytes }
            out[key] = t
        }
        let f = filter
        for p in library.projects {
            for it in p.items {
                let on = picked.contains(it.path)
                let carried = carrier(of: it) != nil
                for key in ["", p.id] + (it.episode.map { [Self.key(p.id, $0)] } ?? []) { add(key, it, it.suggested, sent: on && !carried, on: on || carried) }
                if let f, it.group == f {
                    for key in ["", p.id] { add(Self.key(key, group: f), it, Self.offered(it, in: f), sent: on && !carried, on: on || carried) }
                }
            }
        }
        if out != tallies { tallies = out }
    }

    // MARK: 移到废纸篓

    private func candidate(_ p: Parcel) -> RemovalCandidate {
        let it = p.item
        let where_ = it.episode ?? (it.project as NSString).lastPathComponent
        let brief = it.group == .whole ? it.title : "\(where_) · \(it.title)"
        var title = brief
        // 里面还有单独列出来的：名字后面写清楚，免得单子上看着小、移走的却大得多
        if !p.along.isEmpty {
            let names = p.along.map { ($0.path as NSString).lastPathComponent }
            title += "（连同里面的 \(names.prefix(2).joined(separator: "、"))\(names.count > 2 ? " 等 \(names.count.formatted()) 项" : "") \(Bytes.format(p.along.reduce(0) { $0 + $1.reclaimable }))）"
        }
        return RemovalCandidate(path: it.path, dev: it.dev, ino: it.ino, bytes: p.freed, files: it.files, page: .video, title: title,
                                video: VideoTicket(home: ToolEnv.home, project: it.project, group: it.group, files: it.files, mtime: it.mtime,
                                                   occupied: p.occupied, upTo: it.estimate, brief: brief))
    }

    /// 现在这个范围里勾着的。
    var scopeParcels: [Parcel] { parcels(scopeItems) }

    /// 现在这个范围里勾着的，全部拿去问「移到废纸篓？」。
    @discardableResult
    func movePicked() async -> MoveOutcome? {
        let send = scopeParcels
        guard !send.isEmpty else { return nil }
        let freed = send.reduce(0) { $0 + $1.freed }, occupied = send.reduce(0) { $0 + $1.occupied }
        let extra = VideoText.occupied(occupied, freed: freed).map { "（\($0)）" } ?? ""
        let note = "共 \(send.count.formatted()) 项\(extra)。移走以后可以撤销，也可以在废纸篓里找回。"
        let out = await tools.trash.requestMove(send.map(candidate), purpose: .files, note: note)
        lookAgain(tools.trash.lastRefused)
        return out
    }

    /// 整个工程或整一期：一次只能一个，由 VideoGate 自己问。
    @discardableResult
    func moveWhole(_ it: VideoItem) async -> MoveOutcome? {
        guard it.group == .whole else { return nil }
        let out = await tools.trash.requestMove([candidate(Parcel(item: it))], purpose: .files)
        lookAgain(tools.trash.lastRefused)
        return out
    }

    /// 被拦下的：列表上的还是扫描时的样子，再点多少次都是同一个答案。重新看它们所在的工程，勾选回到引擎现在的建议。
    private func lookAgain(_ refused: Set<String>) {
        guard !refused.isEmpty else { return }
        for p in refused { mine[p] = nil }
        refresh(owners(Array(refused)))
    }

    // MARK: 移走、放回

    private func owners(_ paths: [String]) -> Set<String> {
        Set(paths.compactMap { p in library.projects.first { p == $0.path || p.hasPrefix($0.path + "/") }?.path })
    }

    /// 这些路径所在的工程。列表里没有的（整个移走过，或者移走这一项以后它看着就不像视频工程了）：
    /// 把上面每一层都算上，拿去问引擎，它认得出哪一层是工程，其余的没有结果。
    private static func owners(_ paths: Set<String>, in lib: VideoLibrary) -> Set<String> {
        var out: Set<String> = []
        for p in paths {
            if let own = lib.projects.first(where: { p == $0.path || p.hasPrefix($0.path + "/") }) { out.insert(own.path) } else { out.formUnion(above(p)) }
        }
        return out
    }

    /// 别的页移走、清理掉的也算：只看碰没碰到这里列着的工程（连同把工程整个包在里面的文件夹）。
    func follow(_ change: SpaceChange) {
        if change.kind == .emptied || change.items.contains(where: { $0.page == .video }) { recountTrash() }
        if change.left { left(change) } else if change.back { cameBack(change) }
    }

    /// 和这一页有关的那些：来自这一页的，在列着的某个工程里的，包着某个工程的。
    /// 工程已经不在列表里时（整个移走过），从 page 也认得出来。
    private func ours(_ items: [SpaceChange.Item]) -> [String] {
        let homes = library.projects.map { $0.path + "/" } + lost.map { $0 + "/" }
        return items.lazy.filter { i in
            let p = i.path + "/"
            return i.page == .video || homes.contains { p.hasPrefix($0) || $0.hasPrefix(p) }
        }.map(\.path)
    }

    private func left(_ change: SpaceChange) {
        // 说到这里之前已经撤销了的、只删掉了里面一部分的：东西还在，重新看一眼就好
        let all = ours(change.items)
        let paths = all.filter { var st = stat(); return lstat($0, &st) != 0 }
        // 扫描途中列表还不全：都记下来，扫完再对
        if phase == .scanning { touched.formUnion(change.kind == .cleaned ? all : change.items.map(\.path)) }
        guard !all.isEmpty else { return }
        let gone = Covering(Set(paths)), covered = gone.covers
        let hit = Set(library.projects.map(\.path).filter { p in covered(p) || all.contains { $0.hasPrefix(p + "/") } })
        guard !hit.isEmpty else { return }
        for p in paths { mine[p] = nil }
        lost.formUnion(hit.filter(covered))
        reel.burn { covered($0) }
        let before = scope
        withAnimation(.hit) {
            gulp += 1
            for i in library.projects.indices where hit.contains(library.projects[i].path) { library.projects[i].drop(covered) }
            library.projects.removeAll { covered($0.path) }
            library.sort()
            if let s = scope {
                if !library.projects.contains(where: { $0.id == s.project }) { scope = nil } else if s.episode != nil, episode == nil { scope = VideoScope(project: s.project); tab = .episodes }
            }
            if let p = project, !tabs(p, scope?.episode).contains(tab) { tab = firstTab(p, scope?.episode) }
            rebuild()
        }
        // 整个工程（或整一期）移走后退回了外面一层：胶片也换成那一层的画面，不然烧完就空着
        if scope != before { syncReel(animated: true) } else { reel.light(picked) }
        tools.badgeChanged()
        FrameMonitor.mark("video:moved")
        if phase != .scanning { refresh(hit.filter { !covered($0) }) }
    }

    private func cameBack(_ change: SpaceChange) {
        // 别的页放回的，不在这一页任何一个工程里的不用管
        let back = Set(ours(change.items))
        guard !back.isEmpty else { return }
        // 包着整个工程的文件夹放回来了：工程自己在里面，要单独点名
        let whole = lost.filter(change.covering.covers)
        lost.subtract(whole)
        if phase == .scanning { touched.formUnion(back) } else if phase == .ready { refresh(Self.owners(back, in: library).union(whole)) }
    }

    /// 这条路径自己，和家目录以下它的每一层上级。
    nonisolated static func above(_ path: String, home: String = ToolEnv.home) -> Set<String> {
        var out: Set<String> = [], p = path
        while p.hasPrefix(home + "/") {
            out.insert(p)
            p = (p as NSString).deletingLastPathComponent
        }
        return out
    }

    /// 数一遍移走记录里这一页移走的，还有多少在废纸篓里。移走、放回、扫描、清倒之后，回到这一页、回到窗口时都数。
    func recountTrash() {
        trashCounts += 1
        let turn = trashCounts
        let entries = tools.journal.entries.filter { $0.page == ToolPage.video.rawValue && !tools.journal.isRestored($0) }
        Task {
            let now = await Task.detached(priority: .userInitiated) { VideoTrash(entries) }.value
            guard turn == trashCounts, now != trash else { return }
            withAnimation(.hit) { trash = now }
        }
    }

    /// 只重扫这几个工程，换进列表里。用户自己改过的勾留着。
    private func refresh(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        refreshing.formUnion(paths)
        let mineRun = run, asked = paths.sorted()
        var turn: [String: Int] = [:]
        for p in asked { visits[p, default: 0] += 1; turn[p] = visits[p] }
        let job = VideoEngine.beginJob()
        Task {
            // 同一个工程后来又开始看了一次：转圈留给后来的那次收
            defer { refreshing.subtract(asked.filter { visits[$0] == turn[$0] }) }
            guard let wire = try? await VideoEngine.scan(home: ToolEnv.home, projects: asked, job: job, onEvent: { _ in }), !wire.cancelled else { return }
            let fresh = await Task.detached(priority: .userInitiated) { wire.projects.map(VideoProject.init) }.value
            // 期间又全部重扫过、或者同一个工程又动过：用后来的
            guard mineRun == run, phase == .ready else { return }
            let live = asked.filter { visits[$0] == turn[$0] }
            guard !live.isEmpty else { return }
            var next = library
            next.replace(live, with: fresh.filter { live.contains($0.path) })
            defer {
                FrameMonitor.mark("video:refreshed")
                FrameMonitor.note("video refreshed \(live.count) ms=\(wire.elapsedMs) picked=\(picked.count) freed=\(total.freed)")
            }
            // 移走之后多半和已经改过的列表一样：什么都不用动。只是数字变了、行没有多也没有少的，直接换，不做动画
            guard next.projects != library.projects else { return }
            let same = next.projects.map { $0.items.map(\.path) } == library.projects.map { $0.items.map(\.path) }
            withAnimation(same ? nil : .hit) {
                library = next
                if let s = scope {
                    if project == nil { scope = nil } else if s.episode != nil, episode == nil { scope = VideoScope(project: s.project) }
                }
                if let p = project, !tabs(p, scope?.episode).contains(tab) { tab = firstTab(p, scope?.episode) }
                if let f = filter, library.shares.first(where: { $0.group == f })?.count == 0 { filter = nil }
                rebuild()
            }
            if !same { syncReel(animated: true) }
            tools.badgeChanged()
        }
    }

    /// 去智能清理的废纸篓那一行。先重新扫一遍：手上的结果里没有刚移进去的东西。
    func goEmptyTrash() {
        guard let cleaner = tools.cleaner else { return }
        cleaner.startScan()
        Task {
            for _ in 0..<600 {
                try? await Task.sleep(for: .milliseconds(100))
                // 途中用户自己去了别处就不拉他回来
                guard cleaner.selection == .overview else { return }
                if cleaner.phase == .results { break }
                if cleaner.phase != .scanning { return }
            }
            guard cleaner.phase == .results, cleaner.category("trash") != nil else { return }
            withAnimation(.hit) { cleaner.selection = .category("trash") }
        }
    }

    // MARK: 胶片

    /// 胶片上放哪些画面：按各组能腾出多少分格子，每组至少一格，最多 18 格。
    private func syncReel(animated: Bool) {
        let list: [VideoItem]
        if let p = project { list = p.items(in: scope?.episode) } else { list = library.projects.flatMap(\.items) }
        reel.show(ReelCell.cells(for: list), lit: picked, animated: animated)
    }
}

extension VideoProject {
    /// 移走之后马上从列表里拿掉，不等重扫。
    mutating func drop(_ gone: (String) -> Bool) {
        let left = items.filter { !gone($0.path) }
        guard left.count != items.count || episodes.contains(where: { $0.path.map(gone) ?? false }) else { return }
        bytes = max(0, bytes - items.reduce(0) { $0 + (gone($1.path) ? $1.bytes : 0) })
        items = left
        sets = sets.compactMap { s in
            var s = s
            s.items.removeAll { gone($0.path) }
            return s.items.count > 1 ? s : nil
        }
        shares = Self.shares(left)
        episodes = episodes.compactMap { e in
            if let p = e.path, gone(p) { return nil }
            var e = e
            e.shares = Self.shares(left.filter { $0.episode == e.id })
            return e
        }
        if let c = cover, gone(c) { cover = nil }
    }
}

/// 明细页要画的东西，按值交给它：退场的那一页拿着自己的一份，不会因为范围已经换了就先变空、再逐帧淡掉每一行。
struct VideoPlace {
    var project: VideoProject
    var episode: VideoEpisode?
    var tab: VideoModel.Tab

    var shares: [VideoShare] { episode?.shares ?? project.shares }
    var bytes: Int64 { episode?.bytes ?? project.bytes }
    /// 现在这个标签下面一共列了多少项。
    var length: Int {
        switch tab {
        case .episodes: return project.episodes.count
        case .group(.whole): return 1
        case .group(.versions): return sets.reduce(0) { $0 + $1.items.count }
        case .group(let g): return list(g).count
        }
    }
    /// 有的一组版本分在几期里：看某一期时只列这一期的，另外几个在别的期里写在标题上。
    var sets: [VideoSet] { episode.map { e in project.sets.compactMap { $0.only(e.id) } } ?? project.sets }

    /// 某一组的项，大的在前。
    func list(_ g: VideoGroup) -> [VideoItem] {
        project.items(in: episode?.id).filter { $0.group == g }.sorted { bigger($0.reclaimable, $1.reclaimable, $0.path, $1.path) }
    }
}

/// 扫描事件的收件箱：回调线程只管放，主线程一拍一拍地取。
final class VideoInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    /// 找到了、还没看完的，按名字记（可能有重名）。
    private var waiting: [String] = []
    private var looking: (name: String, film: String)?
    private var totalCount = 0
    private var sum: Int64 = 0
    private var done = false

    func finish() { lock.withLock { done = true } }
    var finished: Bool { lock.withLock { done } }
    var count: Int { lock.withLock { names.count } }
    var total: Int { lock.withLock { totalCount } }
    var bytes: Int64 { lock.withLock { sum } }
    /// 只剩三个以内时，是哪几个。
    var left: [String] { lock.withLock { waiting.count <= 3 ? waiting : [] } }
    /// 只剩三个以内时，正在看的那支片子。
    var film: String? { lock.withLock { looking.flatMap { l in waiting.count <= 3 && waiting.contains(l.name) ? l.film : nil } } }
    func name(_ i: Int) -> String? { lock.withLock { names.indices.contains(i) ? names[i] : nil } }

    func push(_ ev: ToolEvent) {
        switch ev.type {
        case "found":
            guard let e = try? ev.decode(VideoWire.Found.self) else { return }
            lock.withLock { totalCount = e.count; waiting = e.names }
        case "looking":
            guard let e = try? ev.decode(VideoWire.Looking.self), !e.film.isEmpty else { return }
            lock.withLock { looking = (e.name, e.film) }
        case "progress":
            guard let e = try? ev.decode(VideoWire.Progress.self) else { return }
            lock.withLock {
                names.append(e.name ?? "")
                if let i = waiting.firstIndex(of: e.name ?? "") { waiting.remove(at: i) }
                totalCount = max(totalCount, e.total)
                sum += e.bytes ?? 0
            }
        default: break // project 事件都在最后才来，内容和结果里的一样，不用再解一遍
        }
    }
}

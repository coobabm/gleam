import AppKit
import CoreServices
import Observation
import SwiftUI

// 无主残留：应用已经不在了、数据还留着。
//
// 误判的代价很高，所以处处往「不列」那边靠：
// - 只要有一处认得这个 id（应用目录、包里的助手、Spotlight、LaunchServices、正在运行的、启动项），就不显示；
// - 应用清单没读全（有应用没权限读、Spotlight 没回应或没开）时，一条都不列，说明原因；
// - 从不预先勾选；只移到废纸篓，用 orphans 这个用途核对（只认几个固定位置、长得像 bundle id 的名字）。
//
// 不走共用的移走篮：篮子里的东西按「个人文件」核对，管不住这里更严的规则，也没法先停启动项。

struct OrphansQuery: Encodable, Sendable {
    var home: String
    var job: UInt64
    var installedIds: [String]
    var runningIds: [String]
    var agents: [AgentRef]
    var fda: Bool?
    var complete: Bool
    var keepSmall = false
}

struct OrphansReport: Decodable, Sendable {
    @Lenient var orphans: [OrphanGroup]
    /// 老版本引擎没有这个字段，当作完整。
    var complete: Bool?
    var reason: String?
    var fda: Bool?
    @Lenient var cancelled: Bool
}

@MainActor
@Observable
final class OrphansModel {
    enum State: Equatable { case idle, scanning, ready, incomplete(String), failed(String) }

    @ObservationIgnored private unowned let apps: AppsModel
    private(set) var state = State.idle
    /// 从大到小。最近还动过的在 recent 里。
    private(set) var groups: [OrphanGroup] = []
    private(set) var recent: [OrphanGroup] = []
    /// 勾着的路径。
    private(set) var checked: Set<String> = []
    var expanded: Set<String> = []
    var showRecent = false
    private(set) var fda = true
    private(set) var moving = false
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var job: UInt64?
    /// 上次对照是什么时候；正在安静地重新对照。
    @ObservationIgnored private var surveyedAt = Date.distantPast
    /// 最近一次、手上这份清单各自是什么时候开始读的（见 RemovalCandidate.asOf）。
    @ObservationIgnored private var askedAt: Int64 = 0
    @ObservationIgnored private var listedAt: Int64 = 0
    @ObservationIgnored private var refreshing = false
    /// 应该列的可能变多了，还没重新扫过。
    @ObservationIgnored private var stale = false
    /// 移走、清理掉的，连同它原来那一组：撤销时放回去。
    @ObservationIgnored private var taken: [String: (group: OrphanGroup, item: OrphanItem)] = [:]

    init(apps: AppsModel) { self.apps = apps }

    var isScanning: Bool { state == .scanning }
    var all: [OrphanGroup] { groups + recent }
    var picked: [OrphanItem] { all.flatMap(\.items).filter { checked.contains($0.path) } }
    var pickedBytes: Int64 { picked.reduce(0) { $0 + $1.bytes } }
    var totalBytes: Int64 { groups.reduce(0) { $0 + $1.bytes } }

    func openAccessSettings() { apps.openFullDiskAccessSettings() }

    func scanIfNeeded() { if state == .idle { scan() } else if stale { scan(quiet: true) } else { refresh() } }
    /// 又多了应该列的（装着的应用没有了、放回了没见过的残留）：悄悄重新扫一遍，手上的先留着。没在看这一栏就等下次来看时。
    private func markStale() {
        guard state != .idle, state != .scanning else { return }
        stale = true
        if apps.tools.current == .apps, apps.tab == .orphans { scan(quiet: true) }
    }

    /// 别处移走、放回、清理掉了：行和大小跟着变。放回来的行不替用户勾上。
    func follow(_ change: SpaceChange) {
        guard state != .idle else { return }
        // 装着的应用动过：谁有主人要重新算
        let app = change.items.contains { i in i.path.hasSuffix(".app") }
        if change.left {
            let all = all
            for g in all { for i in g.items where change.covering.covers(i.path) { taken[i.path] = (g, i) } }
            drop(Set(all.flatMap(\.items).lazy.map(\.path).filter(change.covering.covers)))
            if app { markStale() }
        } else {
            let back = taken.filter { change.covering.covers($0.key) }
            for k in back.keys { taken[k] = nil }
            withAnimation(.hit) { for (g, i) in back.values { putBack(i, in: g) } }
            if app { surveyedAt = .distantPast }
            let known = Set(back.keys)
            if change.items.contains(where: { i in i.purpose == .orphans && !known.contains(i.path) }) { markStale() }
        }
        guard all.contains(where: { $0.items.contains { change.delta(inside: $0.path) != 0 } }) else { return }
        func resized(_ g: OrphanGroup) -> OrphanGroup {
            var g = g
            for i in g.items.indices { g.items[i].bytes = max(0, g.items[i].bytes + change.delta(inside: g.items[i].path)) }
            g.bytes = g.items.reduce(0) { $0 + $1.bytes }
            return g
        }
        withAnimation(.hit) { groups = groups.map(resized); recent = recent.map(resized) }
    }

    /// 一项回到它原来的组里；整组都走掉过的，组也回来。
    private func putBack(_ i: OrphanItem, in old: OrphanGroup) {
        func add(_ list: inout [OrphanGroup]) {
            if let n = list.firstIndex(where: { $0.id == old.id }) {
                guard !list[n].items.contains(where: { $0.path == i.path }) else { return }
                list[n].items.append(i)
                list[n].items.sort { $0.bytes > $1.bytes }
                list[n].bytes += i.bytes
            } else {
                var g = old
                g.items = [i]
                g.bytes = i.bytes
                list.append(g)
            }
            list.sort { $0.bytes > $1.bytes }
        }
        if old.recent { add(&recent) } else { add(&groups) }
    }

    func stop() {
        guard isScanning else { return }
        gen += 1
        if let job { Job.cancel(job) }
        job = nil
        state = all.isEmpty ? .idle : .ready
    }

    /// quiet：不是用户要扫的（撤销、卸载之后跟着变）：不出声，旧的行留到新的来了再换。
    func scan(quiet: Bool = false) {
        guard !isScanning, !moving else { return }
        gen += 1
        let g = gen
        if quiet { return quietly(g) }
        stale = false
        Sound.play(.scanStart, volume: 0.6)
        withAnimation(.hit) {
            state = .scanning
            groups = []
            recent = []
            checked = []
            expanded = []
        }
        taken = [:]
        Task {
            switch await survey(while: { g == self.gen }) {
            case .found(let list, let access):
                fda = access
                surveyedAt = Date()
                listedAt = askedAt
                await show(list, g)
            case .incomplete(let why): end(g, .incomplete(why))
            case .failed(let why): end(g, .failed(why))
            case .stopped: break
            }
        }
    }

    private func quietly(_ g: Int) {
        Task {
            // 查不清楚时手上的不动；下次来看这一栏时再试
            let r = await survey(while: { g == self.gen })
            guard g == gen else { return }
            job = nil
            guard case .found(let list, let access) = r, !moving else { return }
            stale = false
            fda = access
            surveyedAt = Date()
            listedAt = askedAt
            let old = list.filter { !$0.recent }, fresh = list.filter(\.recent)
            let still = Set(list.flatMap(\.items).map(\.path))
            withAnimation(.hit) {
                if state != .ready { state = .ready }
                if groups != old { groups = old }
                if recent != fresh { recent = fresh }
                checked.formIntersection(still)
            }
            FrameMonitor.note("orphans quiet old=\(old.count) recent=\(fresh.count)")
        }
    }

    // MARK: 现在有哪些没有主人

    private enum Survey { case found([OrphanGroup], fda: Bool), incomplete(String), failed(String), stopped }

    /// 从头到尾查一遍：清点应用、Spotlight、正在运行的、启动项，再让引擎对照，最后 LaunchServices 和 Spotlight 再认一次。
    /// 扫描、移走之前、确认之后都走这一条，判断的规则只有一份。
    /// - again: 动手之前重新看：清点、启动项都现读，不用刚才的；很小的组也要（移走几样之后剩下的一组可能变得很小）。
    private func survey(again: Bool = false, while wanted: @escaping () -> Bool) async -> Survey {
        guard await apps.inventoryReady(maxAge: again ? 0 : 10, while: wanted) else { return .stopped }
        if let bad = apps.snapshot.unreadable.first {
            return .incomplete("没有权限看“\(((bad as NSString).lastPathComponent as NSString).deletingPathExtension)”是谁的，没法确定哪些数据真的没有主人。")
        }
        async let spot = AppInventory.spotlightAppIDs()
        async let running = RunningApps.current()
        let (spotlight, live) = await (spot, running)
        guard wanted() else { return .stopped }
        let silent = "Spotlight 没有回应，没法确认这些应用是不是真的不在了。"
        guard let spotlight, ToolEnv.isFakeHome || !spotlight.isEmpty else { return .incomplete(silent) }
        let j = Job.begin()
        job = j
        defer { if job == j { job = nil } }
        let access = apps.tools.permissions.fullDiskAccess
        if !again { askedAt = MoveGate.nowNs() }
        let q = OrphansQuery(home: ToolEnv.home, job: j,
                             installedIds: apps.installedIDs.union(spotlight).sorted(),
                             runningIds: live.compactMap(\.bundleID),
                             agents: apps.agents.map(\.ref), fda: access == .unknown ? nil : access == .granted,
                             complete: true, keepSmall: again)
        do {
            let r = try await ToolEngine.run(.orphans, q, as: OrphansReport.self)
            guard wanted(), !r.cancelled else { return .stopped }
            guard r.complete ?? true else { return .incomplete(r.reason ?? "没有拿到完整的应用列表。") }
            let ids = r.orphans.map(\.bundleId)
            let owned = await Task.detached(priority: .userInitiated) { Self.stillInstalled(ids) }.value
            guard wanted() else { return .stopped }
            guard let owned else { return .incomplete(silent) }
            return .found(Self.tidy(r.orphans.filter { !owned.contains($0.bundleId) }, agents: apps.agents), fda: r.fda ?? true)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// 又有主人了的说法（查清楚了才用它；没查清楚的写的是没查清楚的原因）。
    private static let ownedAgain = "它的应用又在用了，数据没有动"

    /// 已经不在原处了的说法。
    private static let goneAlready = "它已经不在原处了"

    /// 这些里面，现在已经不能算「没有主人」的（路径 → 原因）。查不清楚就一项都不放行，certain 是 false。
    private func reclaimed(_ paths: [String]) async -> (refused: [String: String], certain: Bool) {
        func all(_ why: String) -> [String: String] { Dictionary(paths.map { ($0, why) }, uniquingKeysWith: { a, _ in a }) }
        switch await survey(again: true, while: { true }) {
        case .found(let now, _):
            let free = Set(now.flatMap(\.items).map(\.path))
            // 不在结果里的有两种：又有主人了，或者东西自己已经没有了
            let refused = paths.filter { !free.contains($0) }.map { p in
                var st = stat()
                return (p, lstat(p, &st) != 0 && errno == ENOENT ? Self.goneAlready : Self.ownedAgain)
            }
            return (Dictionary(refused, uniquingKeysWith: { a, _ in a }), true)
        case .incomplete(let why), .failed(let why): return (all(why), false)
        case .stopped: return (all("核对没有做完"), false)
        }
    }

    /// 离开一阵子再回来，或者切回 Gleam：中间可能又装了应用。安静地重新对照一遍，有主人了的收走，不加新的，勾选不变。
    func refresh() {
        guard state == .ready, !moving, !refreshing, !all.isEmpty, Date().timeIntervalSince(surveyedAt) > 60 else { return }
        refreshing = true
        let g = gen
        Task {
            defer { refreshing = false }
            let back = await reclaimed(all.flatMap(\.items).map(\.path))
            // 没查清楚的先留着：移走之前还会再查
            guard back.certain, g == gen, state == .ready, !moving else { return }
            surveyedAt = Date()
            drop(Set(back.refused.keys))
            tellMissing(back.refused)
        }
    }

    /// 其中已经不在原处的，空间树和别的页也该知道。
    private func tellMissing(_ refused: [String: String]) {
        let gone = refused.filter { $0.value == Self.goneAlready }.map { SpaceChange.Item(path: $0.key) }
        if !gone.isEmpty { apps.tools.changed(SpaceChange(.missing, gone)) }
    }

    private func drop(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        withAnimation(.hit) {
            groups = groups.compactMap { Self.without(paths, $0) }
            recent = recent.compactMap { Self.without(paths, $0) }
            checked.subtract(paths)
        }
    }

    private func end(_ g: Int, _ s: State) {
        guard g == gen else { return }
        job = nil
        Sound.play(.deny, volume: 0.7)
        withAnimation(.hit) { state = s }
        switch s {
        case .incomplete(let why): Speak.say("这次没法确认。" + why)
        case .failed(let why): Speak.say("没能扫描。" + why)
        default: break
        }
    }

    /// 一组一组亮出来：前 7 组各隔 70 ms 响一声 found，其余一起出现。
    private func show(_ found: [OrphanGroup], _ g: Int) async {
        job = nil
        let old = found.filter { !$0.recent }, fresh = found.filter(\.recent)
        withAnimation(.hit) { state = .ready }
        for (i, group) in old.prefix(7).enumerated() {
            if i > 0 { try? await Task.sleep(for: .milliseconds(70)) }
            guard g == gen else { return }
            Sound.play(.found, volume: 0.55)
            withAnimation(.hit) { groups.append(group) }
        }
        guard g == gen else { return }
        withAnimation(.hit) {
            groups += old.dropFirst(7)
            recent = fresh
            showRecent = old.isEmpty
        }
        if old.isEmpty { Sound.play(.scanDone, volume: 0.6) }
        FrameMonitor.note("orphans old=\(old.count) recent=\(fresh.count)")
        Speak.say(!old.isEmpty ? "找到 \(old.count) 个应用留下的数据，\(Bytes.format(totalBytes))"
            : fresh.isEmpty ? "没有无主残留" : "没有能确定的。有 \(fresh.count) 个最近还在用，先留着")
    }

    /// - 启动项只有程序确实不在了才算没有主人：自己写的脚本、单独安装的命令行工具也会放在 LaunchAgents 里；
    /// - com.foo.app.updater 并进 com.foo.app，同一个应用只出现一次。
    nonisolated static func tidy(_ found: [OrphanGroup], agents: [LaunchItem]) -> [OrphanGroup] {
        let missing = Set(agents.filter { $0.target == .missing }.map(\.plist))
        var kept: [OrphanGroup] = []
        for var g in found.sorted(by: { $0.bundleId.count < $1.bundleId.count }) {
            g.items.removeAll { $0.kind == "launch_agent" && !missing.contains($0.path) }
            guard !g.items.isEmpty else { continue }
            let id = g.bundleId.lowercased()
            if let i = kept.firstIndex(where: { id.hasPrefix($0.bundleId.lowercased() + ".") && $0.bundleId.split(separator: ".").count >= 3 }) {
                kept[i].items += g.items
                kept[i].mtime = max(kept[i].mtime, g.mtime)
                kept[i].recent = kept[i].recent || g.recent
            } else {
                kept.append(g)
            }
        }
        for i in kept.indices {
            kept[i].items.sort { $0.bytes > $1.bytes }
            kept[i].bytes = kept[i].items.reduce(0) { $0 + $1.bytes }
        }
        return kept.sorted { $0.bytes > $1.bytes }
    }

    // MARK: 勾选

    func check(_ g: OrphanGroup) -> CategoryState.Check {
        let n = g.items.filter { checked.contains($0.path) }.count
        return n == 0 ? .off : n == g.items.count ? .on : .mixed
    }

    func toggle(_ g: OrphanGroup) {
        guard !moving else { return }
        Sound.play(.click, volume: 0.6)
        let paths = g.items.map(\.path)
        if check(g) == .on { checked.subtract(paths) } else { checked.formUnion(paths) }
    }

    /// 「全选」：只管列在上面的，30 天内动过的那些不带。
    var checkAll: CategoryState.Check { .init(groups.lazy.flatMap(\.items).map { self.checked.contains($0.path) }) }
    func toggleAll() {
        guard !moving, !groups.isEmpty else { return }
        Sound.play(.click, volume: 0.6)
        let paths = groups.flatMap(\.items).map(\.path)
        if checkAll == .on { checked.subtract(paths) } else { checked.formUnion(paths) }
    }

    func toggle(_ path: String) {
        guard !moving else { return }
        Sound.play(.click, volume: 0.5)
        checked.formSymmetricDifference([path])
    }

    func expand(_ g: OrphanGroup) {
        withAnimation(.hit) { expanded.formSymmetricDifference([g.id]) }
    }

    // MARK: 移走

    func trash() {
        let items = picked
        guard !items.isEmpty, !moving, !apps.tools.trash.busy else { return Sound.play(.deny) }
        moving = true
        Task {
            defer { moving = false }
            // 扫描可能是很久以前的事：先按现在的情况再对照一遍，又有主人了的不进清单
            let (back, certain) = await reclaimed(items.map(\.path))
            if !back.isEmpty {
                Sound.play(.deny)
                guard certain else {
                    return apps.tools.undo.notice("没有移动任何东西", detail: back.values.first, warning: true)
                }
                // 清单和刚才看到的不一样了：停下来，让用户看过剩下的再决定
                let owned = Set(back.filter { $0.value != Self.goneAlready }.keys), gone = back.count - owned.count
                let ids = all.filter { g in g.items.contains { owned.contains($0.path) } }.map(\.bundleId)
                let who = ids.count == 1 ? "\(Self.readableName(ids[0]) ?? ids[0]) " : "有 \(ids.count) 个"
                drop(Set(back.keys))
                tellMissing(back)
                guard !ids.isEmpty else {
                    return apps.tools.undo.notice("有 \(gone.formatted()) 项已经不在原处了", detail: "已经从清单里去掉，别的没有动", warning: true)
                }
                return apps.tools.undo.notice("\(who)又有主人了", detail: "已经从清单里去掉，数据没有动" + (gone > 0 ? "。另有 \(gone.formatted()) 项已经不在原处" : ""), warning: true)
            }
            let owner = Dictionary(all.flatMap { g in g.items.map { ($0.path, g.bundleId) } }, uniquingKeysWith: { a, _ in a })
            let listedAt = listedAt
            func candidate(_ i: OrphanItem) -> RemovalCandidate {
                RemovalCandidate(path: i.path, dev: i.dev, ino: i.ino, bytes: i.bytes, bundleID: owner[i.path], page: .apps, asOf: listedAt)
            }
            let plists = items.filter { $0.kind == "launch_agent" }
            let rest = items.filter { $0.kind != "launch_agent" }
            let plan = [
                MoveStage(label: "启动项", items: plists.map(candidate),
                          before: AgentStop.actions(for: plists.map(\.path)), purpose: .agents),
                MoveStage(label: "无主残留", items: rest.map(candidate), purpose: .orphans),
            ].filter { !$0.items.isEmpty }
            let outcome = await apps.tools.trash.requestStagedMove(plan, purpose: .orphans, title: "移走 \(Set(items.compactMap { owner[$0.path] }).count.formatted()) 个应用留下的数据？", revalidate: { items in
                await self.reclaimed(items.map(\.path)).refused
            })
            guard let outcome else { return }
            drop(outcome.movedPaths.union(outcome.failed.filter { $0.reason == Self.ownedAgain }.map(\.candidate.path)))
        }
    }

    private static func without(_ gone: Set<String>, _ g: OrphanGroup) -> OrphanGroup? {
        var g = g
        g.items.removeAll { gone.contains($0.path) }
        g.bytes = g.items.reduce(0) { $0 + $1.bytes }
        return g.items.isEmpty ? nil : g
    }

    // MARK: 第二道核对

    /// 这些 id 里，LaunchServices 或 Spotlight 还认得的。Spotlight 2 秒没回应返回 nil。阻塞，只在后台调。
    nonisolated static func stillInstalled(_ ids: [String]) -> Set<String>? {
        guard !ids.isEmpty else { return [] }
        var owned = Set<String>()
        // id 本身和它每个至少三段的点号前缀：com.foo.app.helper 的主人可能是 com.foo.app
        func prefixes(_ id: String) -> [String] {
            let parts = id.split(separator: ".")
            guard parts.count >= 3 else { return [id] }
            return (3...parts.count).map { parts.prefix($0).joined(separator: ".") }
        }
        for id in ids where prefixes(id).contains(where: { !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0).isEmpty }) {
            owned.insert(id)
        }
        guard !ToolEnv.isFakeHome else { return owned }
        // 任何一种包（不只是应用：音频插件、输入法、偏好面板也有自己的数据）。一次查完全部 id。
        let clause = ids.map { "kMDItemCFBundleIdentifier == \"\($0)\"c" }.joined(separator: " || ")
        guard ids.allSatisfy({ $0.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil }),
              let q = MDQueryCreate(nil, clause as CFString, nil, nil) else { return owned }
        MDQuerySetSearchScope(q, [kMDQueryScopeComputer] as CFArray, 0)
        final class Box: @unchecked Sendable { let q: MDQuery; init(_ q: MDQuery) { self.q = q } }
        let box = Box(q)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            _ = MDQueryExecute(box.q, CFOptionFlags(kMDQuerySynchronous.rawValue))
            done.signal()
        }
        guard done.wait(timeout: .now() + 2) == .success else {
            MDQueryStop(q)
            return nil
        }
        let trash = ToolEnv.realHome + "/.Trash/"
        let lower = Dictionary(ids.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        for i in 0..<MDQueryGetResultCount(q) {
            guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String, path.hasPrefix(trash) { continue }
            if let id = MDItemCopyAttribute(item, "kMDItemCFBundleIdentifier" as CFString) as? String,
               let mine = lower[id.lowercased()] { owned.insert(mine) }
        }
        return owned
    }

    /// 从 id 推一个好读的名字：最后一段；最后一段说明不了什么（app、mac…）就用前一段。推不出返回 nil。
    nonisolated static func readableName(_ id: String) -> String? {
        let vague: Set<String> = ["app", "mac", "macos", "osx", "desktop", "client", "helper", "application", "main", "beta",
                                  "release", "prod", "electron", "ios", "launcher", "agent", "updater"]
        let parts = id.split(separator: ".").map(String.init)
        guard parts.count >= 2, let raw = parts.dropFirst().last(where: { !vague.contains($0.lowercased()) }), raw.count >= 2,
              raw.contains(where: \.isLetter) else { return nil }
        // com-foo-Bar、fooBar：连字符换成空格；全小写的首字母大写
        let words = raw.replacingOccurrences(of: "-", with: " ")
        return words == words.lowercased() ? words.prefix(1).uppercased() + words.dropFirst() : words
    }
}

// MARK: - 界面

struct OrphansView: View {
    let model: OrphansModel
    @State private var focus: String?
    @FocusState private var listFocused: Bool
    private let tint = Palette.orphans.glow

    var body: some View {
        Group {
            switch model.state {
            case .idle, .scanning:
                ToolProgressState(palette: .orphans, progress: nil, title: "正在对照装着的应用…",
                                  detail: "应用文件夹、Spotlight、系统登记过的应用，三处都不认得的才会列出来", onStop: { model.stop() })
            case .incomplete(let why):
                ToolEmptyState(palette: .orphans, title: "这次没法确认", detail: why, actionTitle: "重新扫描", action: { model.scan() },
                               symbol: "questionmark.folder.fill")
            case .failed(let why):
                ToolEmptyState(palette: .orphans, title: "没能扫描", detail: why, actionTitle: "重新扫描", action: { model.scan() },
                               symbol: "exclamationmark.triangle.fill")
            case .ready where model.all.isEmpty:
                ToolEmptyState(palette: .orphans, title: "没有无主残留", detail: "留下的数据都能对上现在装着的应用。",
                               actionTitle: "重新扫描", action: { model.scan() }, symbol: "checkmark.seal.fill")
            case .ready:
                results
            }
        }
        .background(alignment: .top) {
            // 琥珀色的底光：和「已安装」区分开
            RadialGradient(colors: [tint.opacity(0.16), .clear], center: .center, startRadius: 0, endRadius: 330)
                .frame(width: 900, height: 660)
                .scaleEffect(x: 1.36)
                .allowsHitTesting(false)
        }
        .transition(.opacity)
        .onAppear { model.scanIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .onChange(of: model.state) { _, s in if s == .idle { model.scanIfNeeded() } }
    }

    private var results: some View {
        VStack(spacing: 12) {
            notice.padding(.horizontal, 30)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.groups) { card($0) }
                        if !model.recent.isEmpty { recentSection }
                    }
                    .padding(.horizontal, 30)
                    .padding(.top, 2)
                }
                .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
                .scrollIndicators(.never)
                .focusable()
                .focusEffectDisabled()
                .focused($listFocused)
                .onKeyPress(.downArrow) { move(1, proxy); return .handled }
                .onKeyPress(.upArrow) { move(-1, proxy); return .handled }
                .onKeyOnce(.space) { act { model.toggle($0) } }
                .onCommandKey("a") { model.toggleAll() }
                .onKeyPress(.rightArrow) { act { if !model.expanded.contains($0.id) { model.expand($0) } } }
                .onKeyPress(.leftArrow) { act { if model.expanded.contains($0.id) { model.expand($0) } } }
                .onKeyOnce(.return) { act { model.expand($0) } }
                .clearOfDock()
                .accessibilityLabel("无主残留")
            }
        }
        .onDeleteKey(.command) { model.trash() }
        .onAppear { listFocused = true }
    }

    private var notice: some View {
        HStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 20, weight: .semibold)).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.checked.isEmpty ? "这些数据属于已经找不到的应用" : "已勾选 \(model.checked.count.formatted()) 项，共 \(Bytes.format(model.pickedBytes))")
                    .font(.rounded(13, .semibold)).foregroundStyle(.white).monospacedDigit().lineLimit(1)
                Text("装在外接盘上、现在没插上的应用，它的数据看起来也会像这样。确认不再需要再勾选。"
                     + (model.fda ? "" : "没有完全磁盘访问权限，沙盒容器没有列出来。"))
                    .font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if !model.fda { SmallButton(title: "允许访问…") { model.openAccessSettings() } }
            if !model.groups.isEmpty {
                SelectAllButton(check: model.checkAll, tint: tint, help: "勾上全部无主残留（⌘A），30 天内动过的不带") { model.toggleAll() }
                    .disabled(model.moving)
            }
            Button { model.trash() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "trash.fill")
                    // 不写大小：按钮一变宽，左边的说明就要多折一行，正在点的那一行会跳开
                    Text("移到废纸篓…")
                }
            }
            .buttonStyle(GlowButtonStyle(tint: Color(hex: 0xD97706), large: false))
            .disabled(model.checked.isEmpty || model.moving)
            .help("先列出全部项给你确认（⌘⌫）")
            .accessibilityHint("先列出全部项给你确认")
        }
        .padding(14)
        .glassPanel(cornerRadius: 16)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Sound.play(.click, volume: 0.5)
                withAnimation(.hit) { model.showRecent.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(model.showRecent ? 90 : 0))
                    Text("最近还在用，先留着").font(.rounded(12.5, .semibold))
                    Text("\(model.recent.count) 个 · 30 天内动过").font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
                    Spacer()
                }
                .foregroundStyle(.dim(0.85))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(model.showRecent ? "收起" : "展开")
            if model.showRecent { ForEach(model.recent) { card($0) } }
        }
        .padding(.top, 10)
    }

    private func card(_ g: OrphanGroup) -> some View {
        OrphanCard(group: g, check: model.check(g), checked: model.checked.intersection(g.items.map(\.path)),
                   expanded: model.expanded.contains(g.id), focused: listFocused && focus == g.id, tint: tint,
                   toggle: { focus = g.id; model.toggle(g) }, toggleItem: { model.toggle($0) }, expand: { model.expand(g) })
            .equatable()
            .id(g.id)
            .transition(.shift(from: CGSize(width: 0, height: 14), to: CGSize(width: 16, height: 0), fromScale: 0.98))
    }

    private var order: [OrphanGroup] { model.groups + (model.showRecent ? model.recent : []) }

    private func move(_ d: Int, _ proxy: ScrollViewProxy) {
        let list = order
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == focus } ?? (d > 0 ? -1 : list.count)
        let n = max(0, min(list.count - 1, i + d))
        if n != i { Sound.tick() }
        focus = list[n].id
        withAnimation(.hitShort) { proxy.scrollTo(list[n].id) }
    }

    private func act(_ f: (OrphanGroup) -> Void) -> KeyPress.Result {
        guard let g = order.first(where: { $0.id == focus }) else { return .ignored }
        f(g)
        return .handled
    }
}

private struct OrphanCard: View, Equatable {
    var group: OrphanGroup
    var check: CategoryState.Check
    var checked: Set<String>
    var expanded: Bool
    var focused: Bool
    var tint: Color
    var toggle: () -> Void
    var toggleItem: (String) -> Void
    var expand: () -> Void
    @State private var hover = false

    nonisolated static func == (a: OrphanCard, b: OrphanCard) -> Bool {
        a.group == b.group && a.check == b.check && a.checked == b.checked && a.expanded == b.expanded && a.focused == b.focused
    }

    private var name: String? { OrphansModel.readableName(group.bundleId) }
    private var facts: String {
        let when = RelativeDate.text(Date(timeIntervalSince1970: Double(group.mtime)), kind: .modified)
        return "\(group.items.count) 个位置" + (when.isEmpty ? "" : " · " + when)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                CheckCircle(state: check, tint: tint, size: 20)
                Image(systemName: "app.dashed")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.dim(0.42))
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name ?? group.bundleId).font(.rounded(13.5, .semibold)).foregroundStyle(.dim(check == .off ? 0.85 : 1))
                        .lineLimit(1).truncationMode(.middle)
                    Text(name == nil ? facts : "\(group.bundleId) · \(facts)")
                        .font(.rounded(11)).foregroundStyle(ToolInk.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Text(Bytes.format(group.bytes)).font(.rounded(13, .semibold)).monospacedDigit()
                    .foregroundStyle(.dim(check == .off ? 0.75 : 0.95))
                Button(action: { Sound.play(.click, volume: 0.4); expand() }) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ToolInk.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "收起路径" : "展开路径")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(name ?? group.bundleId)，\(Bytes.format(group.bytes))，\(facts)")
            .accessibilityValue(check == .on ? "已勾选" : check == .mixed ? "勾选了一部分" : "未勾选")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, toggle)
            .accessibilityAction(named: expanded ? "收起路径" : "展开路径", expand)
            if expanded {
                VStack(spacing: 1) {
                    ForEach(group.items) { it in
                        let c = LeftoverCategory(kind: it.kind)
                        let on = checked.contains(it.path)
                        HStack(spacing: 9) {
                            CheckCircle(state: on ? .on : .off, tint: tint, size: 15)
                            Image(systemName: c.symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint.opacity(0.9)).frame(width: 15)
                            Text(ToolEnv.abbreviate(it.path)).font(.rounded(11.5)).foregroundStyle(.dim(0.82))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 6)
                            Text(Bytes.format(it.bytes)).font(.rounded(11.5, .medium)).monospacedDigit().foregroundStyle(ToolInk.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .tappableRow()
                        .onTapGesture { toggleItem(it.path) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(c.title)，\(Bytes.format(it.bytes))，\(ToolEnv.abbreviate(it.path))")
                        .accessibilityValue(on ? "已勾选" : "未勾选")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { toggleItem(it.path) }
                    }
                }
                .padding(.leading, 38).padding(.trailing, 40).padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(hover ? 0.1 : check == .off ? 0.05 : 0.09))
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black.opacity(0.18))
            }
            .allowsHitTesting(false)
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(focused ? .white.opacity(0.85) : check == .off ? .white.opacity(0.08) : tint.opacity(0.5), lineWidth: focused ? 2 : 1)
            .allowsHitTesting(false))
        .geometryGroup()
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

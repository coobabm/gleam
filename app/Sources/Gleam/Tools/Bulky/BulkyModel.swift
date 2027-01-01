import Foundation
import Observation
import SwiftUI

// 大件旧物。
//
// 数据就是星图那棵树：向引擎要一次「≥50 MB 的全部文件和包」（真实家目录里约 1200 项），之后的筛选、排序、
// 各类型合计都在后台线程上用这份数据算，换一个筛选不用再问引擎。只有「包括资源库 / 云盘」会重新查询。
// 「勾选」就是放进移走篮，和其他页面同一个篮子；从不预先勾选任何东西。

/// 多久没动。
enum BulkyAge: Int, CaseIterable, Sendable {
    case any = 0, halfYear = 182, year = 365, twoYears = 730

    var title: String {
        switch self {
        case .any: return "不限"
        case .halfYear: return "半年"
        case .year: return "一年"
        case .twoYears: return "两年"
        }
    }
}

enum BulkySort: String, CaseIterable, Sendable {
    case size, idle, name

    var title: String {
        switch self {
        case .size: return "最大的"
        case .idle: return "最久没动的"
        case .name: return "按名字"
        }
    }
}

struct BulkyFilter: Equatable, Sendable {
    /// 和界面上的写法一致，按 1000 进位。
    static let sizes: [Int64] = [50_000_000, 100_000_000, 500_000_000, 1_000_000_000]

    var minBytes: Int64 = BulkyFilter.sizes[0]
    var age: BulkyAge = .any
    var kind: BulkyKind?
    var includeLibrary = false
    var includeCloud = false
    var sort: BulkySort = .size

    /// 除了排序以外有没有收窄过。
    var narrowed: Bool { minBytes != Self.sizes[0] || age != .any || kind != nil }

    /// 没有看的地方。
    private var skipped: String {
        [includeLibrary ? nil : "资源库", includeCloud ? nil : "云盘"].compactMap { $0 }.joined(separator: "和")
    }

    /// 一项也没有时下面的一句：没看过的、读不了的地方要说出来，不能说成整个家目录都没有。
    func emptyText(unreadable: Bool = false) -> String {
        if narrowed { return "放宽一点条件再看看。" }
        let rest = unreadable ? "能读到的地方没有超过 50 MB 的文件。" : "没有超过 50 MB 的文件。"
        return skipped.isEmpty ? (unreadable ? rest : "个人文件夹里" + rest) : "除\(skipped)外，" + rest
    }

    /// 连没看过的地方一起看的按钮。
    var wideAction: String? { skipped.isEmpty ? nil : "连\(skipped)一起看" }

    struct Output: Sendable {
        var rows: [BulkyItem]
        var totals: [KindTotal]
        var bytes: Int64
    }

    /// 套用大小、时间、类型，再排序。各类型合计不受类型筛选影响（横条要一直显示全部类型）。
    func apply(to all: [BulkyItem], now: Date = Date()) -> Output {
        let cutoff = age == .any ? Date.distantFuture : now.addingTimeInterval(-Double(age.rawValue) * 86_400)
        var totals = Dictionary(uniqueKeysWithValues: BulkyKind.allCases.map { ($0, KindTotal(kind: $0)) })
        var rows: [BulkyItem] = []
        var bytes: Int64 = 0
        for it in all where it.file.bytes >= minBytes && it.activity < cutoff {
            totals[it.kind]?.count += 1
            totals[it.kind]?.bytes += it.file.bytes
            if let kind, kind != it.kind { continue }
            rows.append(it)
            bytes += it.file.bytes
        }
        switch sort {
        case .size: rows.sort { ($0.file.bytes, $1.row.path) > ($1.file.bytes, $0.row.path) }
        case .idle: rows.sort { ($0.activity, $1.file.bytes) < ($1.activity, $0.file.bytes) }
        case .name: rows.sort { $0.row.name.localizedStandardCompare($1.row.name) == .orderedAscending }
        }
        return Output(rows: rows, totals: BulkyKind.allCases.compactMap { totals[$0] }, bytes: bytes)
    }
}

/// 列表里的一项。显示用的字在后台拼好，滚动时不再算。
struct BulkyItem: Identifiable, Equatable, Sendable {
    var file: BigFile
    var kind: BulkyKind
    var activity: Date
    var row: FileRowModel
    var id: String { file.path }

    init(_ f: BigFile, now: Date) {
        file = f
        kind = BulkyKind(engine: f.kind)
        let last = f.lastActivity
        activity = last.date
        var badges: [FileBadge] = []
        if f.flags.contains(.cloud) { badges.append(.cloud) }
        if f.flags.contains(.multiLink) { badges.append(.hardlink) }
        if f.flags.contains(.package) { badges.append(.package) }
        row = FileRowModel(path: f.path, name: (f.path as NSString).lastPathComponent, bytes: f.bytes,
                           dateText: RelativeDate.text(last.date, kind: last.kind, now: now), symbol: kind.symbol,
                           badges: badges,
                           disabledReason: f.actionable == false ? ToolEngine.refusal(f.path) ?? "Gleam 不能移动它" : nil)
    }

    static func == (a: BulkyItem, b: BulkyItem) -> Bool { a.file == b.file && a.row == b.row }
}

extension Unreadable {
    var bulky: String { who + "读不了，里面的大文件不在这里。" }
}

@MainActor
@Observable
final class BulkyModel: ToolPageModel {
    enum Tab: String, CaseIterable { case big, downloads }
    enum Style: String, CaseIterable { case list, river }

    private(set) var tab: Tab = .big
    private(set) var style: Style = .list
    private(set) var filter = BulkyFilter()
    /// 筛选、排序之后的行。
    private(set) var rows: [BulkyItem] = []
    private(set) var totals: [KindTotal] = BulkyKind.allCases.map { KindTotal(kind: $0) }
    private(set) var shownBytes: Int64 = 0
    /// 这棵树的数据已经取回来了（区分「还在取」和「一项都没有」）。
    private(set) var loaded = false
    /// 树不全（没扫完，或节点太多）：可能漏掉了东西。
    private(set) var incomplete = false
    private(set) var loadError: String?
    /// 没有权限进去的文件夹：里面可能有大文件，要说出来。
    private(set) var unreadable: Unreadable?
    /// 正被哪个程序打开着：路径 → 程序名。
    private(set) var inUse: [String: String] = [:]
    /// 换了筛选、排序：列表回到顶上。
    private(set) var resetTick = 0
    /// 换了条件，等新的一批排好再回到顶上：先滚的话，SwiftUI 会守着原来的第一行，新的顶上反而在外面。
    @ObservationIgnored private var toTop = false

    let downloads: DownloadsModel
    @ObservationIgnored let tools: ToolsModel
    /// 「在空间星图中定位」：星图页接好之后由它设置（路径、节点编号）。没设时右键菜单里不出现这一项。
    @ObservationIgnored static var locateInAtlas: (@MainActor (_ path: String, _ node: UInt32) -> Void)?

    @ObservationIgnored private var all: [BulkyItem] = []
    /// 刚移走的，撤销时原样放回列表。
    @ObservationIgnored private var gone: [String: BulkyItem] = [:]
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var loadedKey: LoadKey?
    /// 手上的数据来自哪棵树：换过树之后节点编号就对不上了。
    @ObservationIgnored private var loadedHandle: UInt64?
    /// 手上的清单来自什么时候读的树。
    @ObservationIgnored private var loadedAsOf: Int64?
    @ObservationIgnored private var probe: Task<Void, Never>?
    /// 这一次筛完要不要说给旁白听。
    @ObservationIgnored private var tellFound = false

    struct LoadKey: Hashable {
        var revision: Int
        var handle: UInt64?
        var library: Bool
        var cloud: Bool
    }

    /// 只认家目录的树：星图扫了别的文件夹或整个磁盘时，handle 是 nil，手上原来的列表留着不动。
    var loadKey: LoadKey {
        LoadKey(revision: tools.index.revision, handle: tools.index.scope == .home ? tools.index.index?.handle : nil,
                library: filter.includeLibrary, cloud: filter.includeCloud)
    }

    init(tools: ToolsModel) {
        self.tools = tools
        downloads = DownloadsModel(tools: tools)
        tools.register(self, for: .bulky)
        tools.registerAutopilot(.bulky) { [weak self] in await self?.autopilot($0) }
    }

    // MARK: ToolPageModel

    func rescan() {
        if tab == .downloads { downloads.scan() } else { Task { await tools.index.build(.home) } }
    }
    func stop() { downloads.stop() }
    var isBusy: Bool { downloads.isBusy }
    var badge: String? { loaded && !all.isEmpty ? Bytes.format(all.reduce(0) { $0 + $1.file.bytes }) : nil }

    // MARK: 界面操作

    func show(_ t: Tab) {
        guard t != tab else { return }
        withAnimation(.hit) { tab = t }
    }

    func show(_ s: Style) {
        guard s != style else { return }
        withAnimation(.hit) { style = s }
    }

    func update(_ change: (inout BulkyFilter) -> Void) {
        var f = filter
        change(&f)
        guard f != filter else { return }
        let requery = f.includeLibrary != filter.includeLibrary || f.includeCloud != filter.includeCloud
        filter = f
        toTop = true
        // 资源库、云盘的开关换了 loadKey，页面会重新查询；其余的用手上的数据就够
        if !requery { refilter() }
    }

    func resetFilter() {
        update {
            $0.minBytes = BulkyFilter.sizes[0]
            $0.age = .any
            $0.kind = nil
        }
    }

    /// 一项也没有的时候：连资源库、云盘一起看。
    func widen() { update { $0.includeLibrary = true; $0.includeCloud = true } }

    func candidate(_ it: BulkyItem) -> RemovalCandidate {
        RemovalCandidate(path: it.file.path, dev: it.file.dev, ino: it.file.ino, bytes: it.file.bytes, page: .bulky,
                         nodeID: loadedHandle == tools.index.index?.handle ? it.file.id : nil, asOf: loadedAsOf)
    }

    func toggle(_ it: BulkyItem, from rect: CGRect?, reduceMotion: Bool) {
        if let why = it.row.disabledReason, !tools.basket.contains(it.id) {
            Sound.play(.deny)
            tools.undo.notice("这一项不能移动", detail: why, warning: true)
            return
        }
        tools.basket.toggle(candidate(it), from: rect, reduceMotion: reduceMotion)
    }

    /// ⌘A：把当前筛选出来的行全部放进移走篮；已经全在里面时全部拿出来。
    func toggleAll(reduceMotion: Bool) {
        toggle(rows, reduceMotion: reduceMotion)
    }

    /// 列出来的里面，能移走的有几项：「全选」只会勾上这些。
    var movableCount: Int { rows.lazy.filter { $0.row.disabledReason == nil }.count }

    /// 列出来的里面，能移走的勾了多少。
    var check: CategoryState.Check { .init(rows.lazy.filter { $0.row.disabledReason == nil }.map { self.tools.basket.contains($0.id) }) }

    func toggle(_ items: [BulkyItem], from rect: CGRect? = nil, reduceMotion: Bool) {
        let movable = items.filter { $0.row.disabledReason == nil }
        guard !movable.isEmpty else { return }
        if movable.allSatisfy({ tools.basket.contains($0.id) }) {
            Sound.play(.click, volume: 0.5)
            tools.basket.remove(paths: movable.map(\.id))
        } else {
            let over = movable.lazy.filter { !self.tools.basket.contains($0.id) }.count - (MoveBasket.capacity - tools.basket.items.count)
            if over > 0 {
                tools.undo.notice("移走篮一次最多放 \(MoveBasket.capacity.formatted()) 项", detail: "先把这一批移到废纸篓，再勾剩下的 \(over.formatted()) 项。", warning: true)
            }
            let a = tools.basket.anchor
            tools.basket.add(movable.map(candidate), from: rect ?? CGRect(x: a.midX - 60, y: max(120, a.minY - 260), width: 120, height: 26),
                             reduceMotion: reduceMotion)
        }
    }

    // MARK: 取数据

    /// 树换了、开关换了时重新查询。同一份数据不重复取（从别的页回来时）。
    func load() async {
        let key = loadKey
        guard key != loadedKey, key.handle != nil, let idx = tools.index.index else { return }
        do {
            // 界面上最小就是 50 MB，更大的筛选在本地算。上限 20000 项，真实家目录里用不到十分之一
            let r = try await ToolEngine.files(.files(idx.handle, minBytes: BulkyFilter.sizes[0], includeLibrary: key.library,
                                                      includeCloud: key.cloud, limit: 20_000))
            let items = await Task.detached(priority: .userInitiated) { () -> [BulkyItem] in
                var files = r.items
                LastUsedLoader.fill(&files)
                let now = Date()
                return files.map { BulkyItem($0, now: now) }
            }.value
            guard key == loadKey else { return }
            let fresh = loadedHandle != idx.handle
            loadedKey = key
            loadedHandle = idx.handle
            loadedAsOf = idx.readAt
            all = items
            incomplete = r.truncated || r.limited || tools.index.partial
            unreadable = Unreadable(r, fullDisk: tools.permissions.fullDiskAccess)
            // 换了一棵树才是「扫完了」；只是改了开关、移走了东西的不用说
            tellFound = fresh
            loadError = nil
            refilter()
            tools.badgeChanged()
            probeInUse()
        } catch {
            guard key == loadKey else { return }
            loadError = error.localizedDescription
        }
    }

    /// 换成新的一批时不用给列表做动画：最上面一屏没变（变的在看不见的地方），
    /// 或者大半都换掉了（新的行自己会依次滑进来，再让旧的行一起退场，两套动画叠着又乱又重）。
    private static func plain(_ old: [BulkyItem], _ new: [BulkyItem]) -> Bool {
        let a = old.prefix(12).map(\.id), b = new.prefix(12).map(\.id)
        if a == b { return true }
        let top = Set(a)
        return b.filter(top.contains).count * 2 < min(12, max(a.count, b.count))
    }

    private func refilter() {
        seq += 1
        let mine = seq
        let items = all, f = filter
        Task {
            let start = DispatchTime.now().uptimeNanoseconds
            let out = await Task.detached(priority: .userInitiated) { f.apply(to: items) }.value
            guard mine == seq else { return }
            FrameMonitor.note(String(format: "bulky filter rows=%d of=%d ms=%.1f", out.rows.count, items.count,
                                     Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
            if out.totals != totals { totals = out.totals }
            if out.rows != rows {
                WindowCalm.hold()
                if loaded, Self.plain(rows, out.rows) { rows = out.rows } else { withAnimation(.hit) { rows = out.rows } }
            }
            withAnimation(.hit) {
                if out.bytes != shownBytes { shownBytes = out.bytes }
                loaded = true
            }
            if tellFound, tools.current == .bulky, tab == .big {
                Speak.say((rows.isEmpty ? "没有找到大文件" : "找到 \(rows.count.formatted()) 项，\(Bytes.format(shownBytes))") + (unreadable.map { "。" + $0.bulky } ?? ""))
            }
            tellFound = false
            guard toTop else { return }
            // 隔一两帧单独做：和上面的动画挤在一起，要么右上角的大数字停在旧的上面，要么列表滚不回去
            try? await Task.sleep(for: .milliseconds(16))
            guard mine == seq else { return }
            toTop = false
            resetTick += 1
        }
    }

    /// 大的那些有没有程序正开着（虚拟机磁盘、正在剪的视频）。只是提前标出来，移走之前引擎还会再核对。
    private func probeInUse() {
        probe?.cancel()
        let paths = all.filter { $0.file.bytes >= 64 << 20 }.prefix(400).map(\.file.path)
        guard !paths.isEmpty else { return }
        probe = Task {
            struct Hit: Decodable { var match: String?; var name: String?; var display: String? }
            struct Hits: Decodable { var procs: [Hit]? }
            guard let r = try? await ToolEngine.run(.procs, ["open": Array(paths)], as: Hits.self), !Task.isCancelled else { return }
            var out: [String: String] = [:]
            for h in r.procs ?? [] { if let m = h.match, out[m] == nil { out[m] = h.display ?? h.name ?? "" } }
            if out != inUse { withAnimation(.hitShort) { inUse = out } }
        }
    }

    // MARK: 移走、放回

    func follow(_ change: SpaceChange) {
        downloads.follow(change)
        if change.left {
            var hit = false
            for it in all where change.covering.covers(it.id) {
                gone[it.id] = it
                hit = true
            }
            guard hit else { return }
            all.removeAll { gone[$0.id] != nil }
            // 立刻从现有的行里去掉；合计稍后跟上
            withAnimation(.hit) {
                rows.removeAll { gone[$0.id] != nil }
                shownBytes = rows.reduce(0) { $0 + $1.file.bytes }
            }
            refilter()
        } else if change.back {
            let back = gone.values.filter { change.covering.covers($0.id) }
            guard !back.isEmpty else { return }
            for it in back { gone[it.id] = nil }
            let known = Set(all.map(\.id))
            all += back.filter { !known.contains($0.id) }
            refilter()
        }
    }

    // MARK: 自动演示

    /// `bulky:<步骤>`：kind:<类型>|all、size:<MB>、age:<天>、sort:<size|idle|name>、library、cloud、
    /// add:<n>（前 n 行放进篮子）、all（⌘A）、list、river、scroll:<秒>（匀速滚动，量帧率）；`downloads`、`downloads:<步骤>` 见 DownloadsModel。
    private func autopilot(_ args: [String]) async {
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        if args.first == "downloads" {
            show(.downloads)
            await downloads.autopilot(Array(args.dropFirst()))
            return
        }
        show(.big)
        let v = args.count > 1 ? args[1] : ""
        switch args.first {
        case "kind": update { $0.kind = BulkyKind(rawValue: v) }
        case "size": update { $0.minBytes = (Int64(v) ?? 50) * 1_000_000 }
        case "age": update { $0.age = BulkyAge(rawValue: Int(v) ?? 0) ?? .any }
        case "sort": update { $0.sort = BulkySort(rawValue: v) ?? .size }
        case "library": update { $0.includeLibrary.toggle() }
        case "cloud": update { $0.includeCloud.toggle() }
        case "add":
            for (i, it) in rows.prefix(Int(v) ?? 2).enumerated() where !tools.basket.contains(it.id) {
                toggle(it, from: CGRect(x: 260, y: 300 + CGFloat(i) * 56, width: 100, height: 26), reduceMotion: false)
                await pause(0.28)
            }
        case "all": toggleAll(reduceMotion: false)
        case "locate": if let it = rows.dropFirst(Int(v) ?? 0).first { Self.locateInAtlas?(it.file.path, it.file.id) }
        case "list": show(.list)
        case "river": show(.river)
        case "star": await RiverProbe.run(Array(args.dropFirst()))
        case "scroll": await ScrollProbe.run(seconds: Double(v) ?? 2)
        default: break
        }
        await pause(1)
    }
}

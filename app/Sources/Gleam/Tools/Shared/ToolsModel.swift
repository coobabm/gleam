import AppKit
import Observation
import SwiftUI

// 工具页共享的状态：页面目录、空间树、移走篮、撤销、确认、权限，
// 以及各页面 model 的注册表、⌘R / ⌘. 跟着页面走、侧栏行尾的数字、自动演示 GLEAM_TOOLS_AUTOPILOT。

/// 侧栏「空间」「应用」两组里的工具页。
enum ToolPage: String, CaseIterable, Sendable {
    case atlas, bulky, twins, video, apps, startup

    var title: String {
        switch self {
        case .atlas: return "空间星图"
        case .bulky: return "大件旧物"
        case .twins: return "重影文件"
        case .video: return "视频工程"
        case .apps: return "应用与残留"
        case .startup: return "开机自启"
        }
    }

    /// 标题下面的一句话。
    var subtitle: String {
        switch self {
        case .atlas: return "看看空间都去哪儿了"
        case .bulky: return "占地方的大文件"
        case .twins: return "内容一模一样的副本"
        case .video: return "渲染剩下的画面、缓存和旧版本"
        case .apps: return "卸载应用，连同它留下的数据"
        case .startup: return "登录时自己启动的后台程序"
        }
    }

    var symbol: String {
        switch self {
        case .atlas: return "circle.circle.fill"
        case .bulky: return "shippingbox.fill"
        case .twins: return "square.on.square.fill"
        case .video: return "film.stack.fill"
        case .apps: return "app.badge.checkmark.fill"
        case .startup: return "power.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .atlas: return Color(hex: 0x22D3EE)
        case .bulky: return Color(hex: 0xA78BFA)
        case .twins: return Color(hex: 0xF472B6)
        case .video: return Color(hex: 0xFF8A5C)
        case .apps: return Color(hex: 0x818CF8)
        case .startup: return Color(hex: 0xA3E635)
        }
    }

    var palette: Palette { ToolPalettes.palette(for: self) }

    /// 「前往」菜单的快捷键 ⌘2…⌘7。
    var shortcut: KeyEquivalent {
        switch self {
        case .atlas: return "2"
        case .bulky: return "3"
        case .twins: return "4"
        case .apps: return "5"
        case .startup: return "6"
        case .video: return "7"
        }
    }

    /// 侧栏分组。
    var group: String { self == .apps || self == .startup ? "应用" : "空间" }

    /// 要用家目录的空间树。
    var usesIndex: Bool { self == .atlas || self == .bulky || self == .twins }
}

/// 各工具页的 model 实现它，⌘R、⌘.、侧栏数字就能跟着页面走。
@MainActor
protocol ToolPageModel: AnyObject {
    /// ⌘R：重新扫描（或开始扫描）。
    func rescan()
    /// ⌘.：停止正在做的事。
    func stop()
    /// 正在扫描或计算（⌘. 可用）。
    var isBusy: Bool { get }
    /// 侧栏行尾的数字（扫完之后才有）。
    var badge: String? { get }
    /// 有东西被移走、放回、清理掉了，不管是在哪一页做的：把手上的列表和数字改对（见 SpaceChange）。
    /// 移到废纸篓的，在 sink 的打点那一刻叫：这时开始收起，最快的那一帧正好落在声音上。
    /// 没有默认实现：新加的页面要自己想清楚跟不跟、怎么跟。
    func follow(_ change: SpaceChange)
}

/// 工具页共享的状态。由 GleamApp 持有，`.environment(tools)` 注入。
@MainActor
@Observable
final class ToolsModel {
    /// 当前挂载着的工具页（ToolHost 出现、消失时设置）。
    private(set) var current: ToolPage?
    /// 最近看过的工具页（回到智能清理之后也记着）：⌘9 从总览打开「移走记录」时切到它。
    @ObservationIgnored private(set) var lastPage: ToolPage = .atlas
    let index = IndexStore()
    let basket = MoveBasket()
    let trash = TrashService()
    let undo: UndoCenter
    let permissions = PermissionGate()
    let journal = TrashJournal.shared
    /// 「移走记录」面板。
    var showHistory = false
    /// 让「移走记录」展开这几批。
    var historyOpens: Set<String> = []

    var isFakeHome: Bool { ToolEnv.isFakeHome }
    var home: String { ToolEnv.home }

    @ObservationIgnored private(set) weak var cleaner: CleanerModel?
    @ObservationIgnored private var pageModels: [ToolPage: ToolPageModel] = [:]
    @ObservationIgnored private var storage: [ObjectIdentifier: AnyObject] = [:]
    @ObservationIgnored private var autopilotHandlers: [ToolPage: @MainActor ([String]) async -> Void] = [:]
    /// 重影文件把移走篮里的项交出去时，要连同每组的全部成员一起核对（keep_groups）。
    @ObservationIgnored var keepGroupsProvider: (@MainActor ([RemovalCandidate]) -> [[KeepMember]])?
    /// 等着在打点那一刻告诉页面的。
    @ObservationIgnored private var waiting: [SpaceChange] = []
    /// 移走记录里已经知道不在废纸篓里的（记录的 id）。
    @ObservationIgnored private var emptied: Set<String> = []
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// 侧栏数字变化的触发器（页面 model 不一定是 @Observable）。
    private(set) var badgeTick = 0

    init() {
        undo = UndoCenter(mover: trash.mover)
        // 从「移走记录」放回启动项时，应用页、自启页可能都还没打开过，所以在这里就接上
        undo.agentRestorer = Launchctl.restorer
        BulkyModel.locateInAtlas = { [weak self] _, node in self?.showInAtlas(node) }
        index.permissions = permissions
        trash.onBegin = { [weak self] batch, items in await self?.journal.begin(batch, items) ?? false }
        trash.onEntries = { [weak self] entries in await self?.journal.append(entries) ?? false }
        trash.onMoved = { [weak self] outcome, entries in self?.didMove(outcome, entries) }
        trash.onMissing = { [weak self] items in self?.changed(SpaceChange(.missing, items)) }
        trash.alreadyTrashed = { [weak self] in self?.inTrash ?? [] }
        trash.onNotice = { [weak self] title, detail in
            self?.undo.notice(title, detail: detail, warning: true)
        }
        undo.onRestored = { [weak self] outcome in self?.didRestore(outcome) }
    }

    /// 由 GleamApp 在窗口出现时调用一次。
    func attach(_ model: CleanerModel) {
        cleaner = model
        model.onCleaned = { [weak self] change in self?.changed(change) }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lookInTrash() }
        }
        journal.load()
        permissions.start()
        if ProcessInfo.processInfo.environment["GLEAM_TOOLS_SELFTEST"] != nil {
            Task.detached(priority: .utility) { ToolFixtures.selfTest() }
        }
        FrameMonitor.note("tools engine=\(ToolEngine.isFake ? "fake" : "rust") fake_home=\(ToolEnv.isFakeHome) view_only=\(ToolEnv.viewOnlyHome ?? "no") journal=\(TrashJournal.fileURL.path)")
    }

    // MARK: 页面 model

    /// 取（或第一次创建）某个类型的页面 model。离开页面后它还在：回来时扫描结果、布局、列表都不用重算。
    func model<M: AnyObject>(_ type: M.Type, make: () -> M) -> M {
        let key = ObjectIdentifier(type)
        if let m = storage[key] as? M { return m }
        let m = make()
        storage[key] = m
        return m
    }

    /// 页面 model 注册到某一页：⌘R、⌘.、侧栏数字就交给它。
    func register(_ m: ToolPageModel, for page: ToolPage) {
        pageModels[page] = m
        badgeTick += 1
    }

    /// 页面 model 的侧栏数字变了时调用。
    func badgeChanged() { badgeTick += 1 }

    /// 自动演示里 `<page>:<参数…>` 这样的步骤交给页面自己处理（例如 `atlas:dive:3`）。
    func registerAutopilot(_ page: ToolPage, _ handler: @escaping @MainActor ([String]) async -> Void) {
        autopilotHandlers[page] = handler
    }

    // MARK: ToolHost 调用

    func pageAppeared(_ p: ToolPage) {
        current = p
        lastPage = p
        index.pageAppeared(p)
        lookInTrash()
    }

    func pageDisappeared(_ p: ToolPage) {
        if current == p {
            current = nil
            // 确认表单挂在工具页上：离开全部工具页时当作取消，不然它再也没有机会被回答，「移到废纸篓…」会一直不可用
            trash.cancel()
        }
        index.pageDisappeared(p)
    }

    // MARK: 跟着页面走的命令

    func rescan(_ p: ToolPage) {
        if let m = pageModels[p] {
            m.rescan()
        } else if p.usesIndex {
            Task { await index.build(.home) }
        }
    }

    func stop(_ p: ToolPage) {
        if let m = pageModels[p] { m.stop() }
        if p.usesIndex { index.stop() }
    }

    func isBusy(_ p: ToolPage) -> Bool {
        (pageModels[p]?.isBusy ?? false) || (p.usesIndex && index.isBuilding)
    }

    /// 侧栏行尾的数字：星图显示家目录大小，大件显示大文件一共多大，重影显示可省空间，应用显示应用个数，自启显示开着的项数。
    func badge(for p: ToolPage) -> String? {
        _ = badgeTick
        if let b = pageModels[p]?.badge { return b }
        if p == .atlas, let s = index.summary, !s.partial, index.scope == .home { return Bytes.format(index.rootBytes) }
        return nil
    }

    // MARK: 移走

    /// 移走篮里的全部项：打开「移到废纸篓？」确认。
    @discardableResult
    func trashBasket() async -> MoveOutcome? {
        let items = basket.items
        guard !items.isEmpty else { return nil }
        let groups = keepGroupsProvider?(items) ?? []
        return await trash.requestMove(items, purpose: .files, keepGroups: groups)
    }

    /// 把一个智能清理规则的根目录交给智能清理：切到总览并开始扫描。
    func handToSmartClean() {
        guard let cleaner else { return }
        cleaner.startScan()
    }

    func openFullDiskAccessSettings() { permissions.openFullDiskAccessSettings() }

    private func didMove(_ outcome: MoveOutcome, _ entries: [JournalEntry]) {
        journal.finished(outcome.batch)
        basket.remove(paths: outcome.movedPaths)
        // 智能清理的结果还开着：刚移进来的不能被它跟着清掉
        cleaner?.untickFreshlyTrashed()
        if !entries.isEmpty {
            // 没有移动的只有一种原因时直接说出来
            let left = outcome.failed.count + outcome.untouched.count
            let reasons = Set(outcome.failed.map(\.reason))
            undo.offer(entries, page: outcome.moved.first?.page, name: outcome.moved.first.map { $0.video?.brief ?? $0.name }, failed: left,
                       note: outcome.notes.first ?? (reasons.count == 1 ? reasons.first : nil))
            changed(SpaceChange(.trashed, entries: entries))
        } else if let f = outcome.failed.first {
            undo.notice("没有移动任何东西", detail: f.reason, warning: true)
        }
        FrameMonitor.note("tools moved \(outcome.moved.count) failed \(outcome.failed.count) untouched \(outcome.untouched.count)")
    }

    private func didRestore(_ outcome: RestoreOutcome) {
        journal.markRestored(outcome.restored)
        if !outcome.restored.isEmpty { changed(SpaceChange(.restored, entries: outcome.restored)) }
        // 放不回来，因为废纸篓里已经没有它了
        let gone = outcome.failed.filter { $0.1 == .gone }.map(\.0)
        if !gone.isEmpty { noteEmptied(gone) }
    }

    // MARK: 各页跟着走

    /// 磁盘上的东西换了地方：空间树和每一页都从这里知道，别处不要自己去改。
    func changed(_ change: SpaceChange) {
        guard !change.items.isEmpty || change.partly else { return }
        if change.kind == .trashed || change.kind == .restored {
            trash.gate.weTouched(Set(change.items.map { ($0.path as NSString).deletingLastPathComponent }))
        }
        index.apply(change.moves, partly: change.partly)
        if change.left { basket.remove(inside: change.covering) }
        waiting.append(change)
        if change.kind == .trashed {
            DispatchQueue.main.asyncAfter(deadline: .now() + Sfx.sink.hitOffset) { [weak self] in
                MainActor.assumeIsolated { self?.tell() }
            }
        } else {
            tell() // 打点之前就撤销了：先说移走，再说放回，次序不能乱
        }
    }

    private func tell() {
        let all = waiting
        waiting = []
        for c in all { for m in pageModels.values { m.follow(c) } }
        if !all.isEmpty { badgeChanged() }
    }

    /// 移走以后还在废纸篓里的（最近知道的）。
    var inTrash: [JournalEntry] { journal.entries.filter { !journal.isRestored($0) && !emptied.contains($0.id) } }

    /// 回到这个应用、换到一个工具页：废纸篓可能在访达里清倒过，看一眼。
    func lookInTrash() {
        guard !watching else { return }
        watching = true
        Task {
            defer { watching = false }
            _ = await index.sweepTrash() // 树上连不是 Gleam 移走的也算
            let known = inTrash
            guard !known.isEmpty else { return }
            let gone = await Task.detached(priority: .utility) { TrashWatch.gone(known) }.value
            if !gone.isEmpty { noteEmptied(gone.filter { !journal.isRestored($0) }) }
        }
    }

    private func noteEmptied(_ gone: [JournalEntry]) {
        let new = gone.filter { emptied.insert($0.id).inserted }
        undo.forget(Set(new.map(\.trashed)))
        if !new.isEmpty { changed(SpaceChange(.emptied, entries: new)) }
    }

    /// 「在空间星图中定位」：换到星图，走到它所在的那一层并选中它。
    private func showInAtlas(_ node: UInt32) {
        guard let cleaner, trash.pending == nil else { return }
        let atlas = model(AtlasModel.self) { AtlasModel(tools: self) }
        atlas.locate(node)
        Sound.play(.click, volume: 0.7)
        withAnimation(.hit) { cleaner.selection = .tool(.atlas) }
    }

    /// 现在按 ⌘Z 会放回东西：有能放回的，也没有开着表单。
    var canUndoNow: Bool { undo.canUndo && trash.pending == nil && !trash.busy && !showHistory }

    // MARK: 自动演示

    /// 环境变量 GLEAM_TOOLS_AUTOPILOT，步骤用逗号分隔：
    /// - 页面名 `atlas`、`bulky`、`twins`、`video`、`apps`、`startup`：切过去停 1 秒；`<页面>:<参数…>` 先切过去，再交给页面注册的处理函数；
    /// - `downloads`、`orphans`、`reset:<bundle id>`：分别交给 `bulky`、`apps` 页的处理函数，参数就是整个步骤（`["downloads"]` 等）；
    /// - `scan`：扫一遍家目录的空间树，等它扫完；`scan:<秒>`：开始扫，过这么久就按停止；
    /// - `basket:add:<n>`：把树里最大的 n 个可以移动的文件放进移走篮（带飞行动画）；`basket:clear`；`basket:open`：展开、收起明细；
    /// - `basket:trash`：打开「移到废纸篓？」确认（只在假家目录时执行）；`confirm` / `cancel`：替用户点确认表单（只在假家目录时）；
    /// - `key:<键>`：往当前窗口（有表单时是表单）送一次按键：`return`、`esc`、`cmd+delete`、`cmd+z` 等，`hold+space` 是按住不放（只在假家目录时，用来验证快捷键）；
    /// - `undo`：撤销最近一批（只在假家目录时）；`history`：打开「移走记录」；`toast`：显示一条示例提示；
    /// - `demo:staged`：弹出卸载式的分阶段确认（只在假家目录时）；
    /// - `selftest:numbers`：同一样东西在各页上的数字对不对得上，移走、撤销、卸载、清理之后各页有没有跟上（只在假家目录时，见 NumbersSelfTest.swift）；
    /// - `selftest:look`：旁白的位置和说的话、键盘、Esc、⌘Z、放不回的原因、读不了的文件夹（只在假家目录时，见 LookSelfTest.swift）；
    /// - `selftest:frames`：每一帧排几遍版、版面大动时窗口停不停、几千项的记录打开要多久（只在假家目录时，见 FrameSelfTest.swift）；
    /// - `selftest:trash|journal|wiring|reclaim|engine|rust|index`：自检（只在假家目录时，见 ToolFixtures.swift）；
    /// - `selftest:safety`：表单开着时情况变了、应用又装回来了，会不会移走不该移的（只在假家目录时，见 SafetySelfTest.swift）；
    /// - `wait:<秒>`：干等。
    /// 每一步开始时在标准错误打印 `autopilot <步骤>`，方便外部脚本对时间截图。
    func runAutopilot() async {
        guard let plan = ProcessInfo.processInfo.environment["GLEAM_TOOLS_AUTOPILOT"], let cleaner else { return }
        try? await Task.sleep(for: .seconds(1.5))
        for step in plan.split(separator: ",").map(String.init) {
            FileHandle.standardError.write(Data("autopilot \(step)\n".utf8))
            let parts = step.split(separator: ":").map(String.init)
            guard let head = parts.first else { continue }
            let args = Array(parts.dropFirst())
            switch head {
            case "wait":
                try? await Task.sleep(for: .seconds(args.first.flatMap(Double.init) ?? 1))
            case "scan":
                if let s = args.first.flatMap(Double.init) {
                    let build = Task { await index.build(.home) }
                    try? await Task.sleep(for: .seconds(s))
                    index.stop()
                    _ = await build.value
                } else {
                    await index.build(.home)
                }
            case "basket":
                await autopilotBasket(args)
            case "confirm" where isFakeHome:
                trash.confirm()
                try? await Task.sleep(for: .seconds(1.2))
            case "cancel":
                trash.cancel()
                try? await Task.sleep(for: .seconds(0.6))
            case "undo" where isFakeHome:
                await undo.undo()
                try? await Task.sleep(for: .seconds(1))
            case "key" where isFakeHome:
                let k = args.joined(separator: ":")
                if k.hasPrefix("hold+") { await AutopilotKeys.hold(String(k.dropFirst(5))) } else { AutopilotKeys.press(k) }
                try? await Task.sleep(for: .seconds(0.8))
            case "history":
                showHistory.toggle()
                try? await Task.sleep(for: .seconds(1))
            case "selftest" where isFakeHome && args.first == "trash":
                await TrashSelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "safety":
                await SafetySelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "numbers":
                await NumbersSelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "frames":
                await FrameSelfTest.run(self, cleaner)
            case "selftest" where isFakeHome && args.first == "look":
                await LookSelfTest.run(self, cleaner)
            case "selftest" where isFakeHome && args.first == "journal":
                await JournalSelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "index":
                await IndexSelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "wiring":
                await WiringSelfTest.run(self)
            case "selftest" where isFakeHome && args.first == "engine":
                await EngineSelfTest.run()
            case "selftest" where isFakeHome && args.first == "rust":
                await Task.detached(priority: .utility) { EngineSelfTest.runRust() }.value
            case "selftest" where isFakeHome && args.first == "fixture" && args.count > 1:
                let name = args[1]
                await Task.detached(priority: .utility) { EngineSelfTest.probe(name) }.value
            case "selftest" where isFakeHome && args.first == "reclaim":
                await Task.detached(priority: .utility) { ReclaimSelfTest.run() }.value
            case "demo" where isFakeHome && args.first == "staged":
                // 卸载式的分阶段确认（只弹表单；要移动还得再走一步 confirm）
                guard let h = ToolEnv.fakeHome else { break }
                func cand(_ p: String, title: String? = nil) async -> RemovalCandidate? {
                    let b = await Task.detached { ReclaimEstimator.estimate(paths: [p], budget: 1).allocated }.value
                    return RemovalCandidate.current(path: p, bytes: b, page: .apps, title: title)
                }
                var app: [RemovalCandidate] = [], rest: [RemovalCandidate] = []
                if let c = await cand(h + "/Applications/Demo.app", title: "Demo") { app.append(c) }
                for p in [h + "/Library/Caches/com.example.Demo", h + "/Library/Application Support/com.example.Demo",
                          h + "/Library/Preferences/com.example.Demo.plist", h + "/Library/Keychains"] {
                    if let c = await cand(p) { rest.append(c) }
                }
                let stop = PreAction(title: "先停止后台项 com.example.Demo.helper", path: h + "/Library/Caches/com.example.Demo",
                                     run: { PreActionResult(ok: true) })
                let stages = [MoveStage(label: "应用本体", items: app, abortOnFailure: true, purpose: .uninstall),
                              MoveStage(label: "残留", items: rest, before: [stop], purpose: .leftovers)]
                Task { _ = await trash.requestStagedMove(stages, purpose: .uninstall) }
                try? await Task.sleep(for: .seconds(1.5))
            case "toast":
                undo.notice("这一项不能移动", detail: "系统或账户需要它，Gleam 不会动", warning: true)
                Sound.play(.deny)
                try? await Task.sleep(for: .seconds(1))
            default:
                // 有几个步骤的名字不是页面名：交给它们所在的页面，参数带上步骤名
                let alias: [String: ToolPage] = ["downloads": .bulky, "orphans": .apps, "reset": .apps]
                guard let page = ToolPage(rawValue: head) ?? alias[head] else { continue }
                let args = alias[head] == nil ? args : parts
                if cleaner.selection != .tool(page) {
                    Sound.play(.click, volume: 0.7)
                    withAnimation(.hit) { cleaner.selection = .tool(page) }
                    try? await Task.sleep(for: .seconds(1))
                }
                if !args.isEmpty, let handler = autopilotHandlers[page] { await handler(args) }
            }
        }
        FileHandle.standardError.write(Data("autopilot done\n".utf8))
    }

    private func autopilotBasket(_ args: [String]) async {
        switch args.first {
        case "add":
            let n = args.count > 1 ? Int(args[1]) ?? 3 : 3
            guard let idx = await index.ensureHome(),
                  let files = try? await ToolEngine.files(.files(idx.handle, minBytes: 1 << 20, limit: 50)) else { return }
            let picks = files.items.filter { $0.flags.isDisjoint(with: [.insidePackage, .inTrash]) }
                .filter { !basket.contains($0.path) }.prefix(n)
            // 从窗口中间飞进篮子
            let from = CGRect(x: basket.anchor.midX - 60, y: max(80, basket.anchor.minY - 320), width: 120, height: 30)
            for (i, f) in picks.enumerated() {
                let c = RemovalCandidate(path: f.path, dev: f.dev, ino: f.ino, bytes: f.bytes, page: current ?? .atlas,
                                         nodeID: f.id, asOf: idx.readAt)
                basket.add(c, from: from.offsetBy(dx: CGFloat(i - 1) * 140, dy: 0))
                try? await Task.sleep(for: .milliseconds(260))
            }
            try? await Task.sleep(for: .seconds(0.8))
        case "clear":
            basket.clear()
        case "open":
            basket.expanded.toggle()
            try? await Task.sleep(for: .seconds(0.6))
        // 只看不动的模式下也能走到这里：TrashService 会当场拒绝，用来核对它真的不动
        case "trash" where isFakeHome || ToolEnv.viewOnlyHome != nil:
            Task { await trashBasket() }
            try? await Task.sleep(for: .seconds(1.5))
        default:
            break
        }
    }
}

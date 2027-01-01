import AppKit
import Observation
import SwiftUI

// 「开机自启」的状态。
//
// 只改当前用户的 gui 域，只用 launchctl disable / enable 这种 launchd 自己记录的覆盖项，不改也不删任何 plist。
// 唯一的例外：程序已经不存在的项，用户明确选了「移走失效项」，才把 plist 移到废纸篓。
// 每次都先确认，改之前先写日志，做完再查一次真实状态；launchctl 的输出认不出时整页只能看。

@MainActor
@Observable
final class StartupEntry: Identifiable {
    nonisolated let id: String
    var item: LaunchItem
    /// 开关：没有被停用。
    var on: Bool
    var loaded: Bool
    var pid: Int
    /// 所属应用（路径）和名字；推不出来时用齿轮图标和 label。
    var ownerPath: String?
    var ownerName: String?
    var signing: SigningInfo?
    /// 不能改的原因。nil 就是能改。
    var readOnly: String?
    var working = false
    /// 刚才没改成的原因，显示在这一行下面。
    var problem: String?

    init(_ item: LaunchItem) {
        id = item.plist
        self.item = item
        on = !item.disabledInPlist
        loaded = false
        pid = 0
    }

    var title: String { ownerName ?? (item.label.isEmpty ? item.fileName : item.label) }
    var missing: Bool { item.target == .missing }
    /// 能「移走失效项」：自己的启动项，程序确实不在了。
    var removable: Bool { missing && item.scope == .user && !Launchctl.isOurs(item.label) }
}

struct StartupSection: Identifiable {
    var scope: LaunchItem.Scope
    var entries: [StartupEntry]
    var id: String { scope.rawValue }

    var title: String {
        switch scope {
        case .user: return "你的启动项"
        case .everyone: return "所有用户的启动项"
        case .embedded: return "应用自带的登录项"
        case .daemon: return "系统后台服务"
        }
    }

    var detail: String {
        switch scope {
        case .user: return "只属于你的账户"
        case .everyone: return "开关只对你生效，不影响别人，也不改动文件"
        case .embedded: return "在系统设置里管理"
        case .daemon: return "需要管理员权限，只能看"
        }
    }
}

@MainActor
@Observable
final class StartupModel: ToolPageModel {
    enum Load { case idle, loading, ready }
    /// 等用户点头的一次拨动。
    struct Ask: Equatable { var id: String; var turnOn: Bool }

    @ObservationIgnored unowned let tools: ToolsModel
    private(set) var load = Load.idle
    private(set) var sections: [StartupSection] = []
    /// launchctl 的输出认不出来：整页只能看。
    private(set) var unreadable = false
    /// Gleam 停用过、现在还停用着的。
    private(set) var disabledByUs: [StartupEntry] = []
    var ask: Ask?
    private(set) var restoringAll = false
    @ObservationIgnored private var gen = 0
    @ObservationIgnored private var loadedAt = Date.distantPast
    @ObservationIgnored private var active = false

    init(tools: ToolsModel) {
        self.tools = tools
        tools.undo.agentRestorer = Launchctl.restorer
    }

    func appear() {
        if !active {
            active = true
            tools.register(self, for: .startup)
            tools.registerAutopilot(.startup) { [weak self] args in await self?.autopilot(args) }
        }
        if load == .idle || Date().timeIntervalSince(loadedAt) > 10 { reload() }
    }

    // MARK: ToolPageModel

    func rescan() { reload() }
    func stop() {}
    var isBusy: Bool { load == .loading }
    /// 开着的项数（能改的两组）。
    var badge: String? {
        guard load == .ready, !unreadable else { return nil }
        let n = sections.filter { $0.scope == .user || $0.scope == .everyone }.flatMap(\.entries).filter { $0.on && !$0.item.label.isEmpty }.count
        return n > 0 ? "\(n)" : nil
    }

    var entries: [StartupEntry] { sections.flatMap(\.entries) }
    func entry(_ id: String) -> StartupEntry? { entries.first { $0.id == id } }

    // MARK: 读取

    private struct Raw: Sendable {
        var items: [LaunchItem]
        var owners: [String: (path: String, name: String)]
    }

    func reload() {
        gen += 1
        let g = gen
        if sections.isEmpty { load = .loading }
        Task {
            async let rawTask = Task.detached(priority: .userInitiated) { Self.readAll() }.value
            async let statusTask = Launchctl.shared.status()
            async let recordsTask = StartupJournal.shared.records()
            let (raw, status, records) = await (rawTask, statusTask, recordsTask)
            guard g == gen else { return }
            accept(raw, status, records)
            loadedAt = Date()
            await sign(g)
        }
    }

    nonisolated private static func readAll() -> Raw {
        let start = DispatchTime.now().uptimeNanoseconds
        let snap = AppInventory.scanNow()
        var items = LaunchAgentReader.readAll() + LaunchAgentReader.readEmbedded(in: snap.bundles)
        // 系统自己的不列：com.apple.* 归系统设置管
        items.removeAll { $0.label.lowercased().hasPrefix("com.apple.") }
        // 归属：程序在哪个 .app 里；不在就看 label 是不是某个应用 id 的点号扩展（取最长的）
        var names: [String: String] = [:]
        for a in snap.apps { names[a.path] = a.name }
        let ids = snap.apps.map { ($0.bundleID.lowercased(), $0.path) }.sorted { $0.0.count > $1.0.count }
        var owners: [String: (path: String, name: String)] = [:]
        for it in items {
            if let app = it.enclosingApp, Darwin.access(app, F_OK) == 0 {
                let path = ToolEnv.canonical(app)
                let name = names[path] ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                owners[it.plist] = (path, name)
            } else {
                let l = it.label.lowercased()
                if let hit = ids.first(where: { l == $0.0 || l.hasPrefix($0.0 + ".") }), let n = names[hit.1] { owners[it.plist] = (hit.1, n) }
            }
        }
        FrameMonitor.note(String(format: "startup read n=%d main=%@ ms=%.1f", items.count, Thread.isMainThread ? "true" : "false",
                                 Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
        return Raw(items: items, owners: owners)
    }

    private func accept(_ raw: Raw, _ status: LaunchdStatus?, _ records: [StartupRecord]) {
        let old = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        unreadable = status == nil
        var bySection: [LaunchItem.Scope: [StartupEntry]] = [:]
        for it in raw.items {
            let e = old[it.plist] ?? StartupEntry(it)
            if e.item != it { e.item = it }
            e.ownerPath = raw.owners[it.plist]?.path
            e.ownerName = raw.owners[it.plist]?.name
            apply(status, to: e)
            e.readOnly = readOnlyReason(it, e)
            bySection[it.scope, default: []].append(e)
        }
        let next = [LaunchItem.Scope.user, .everyone, .embedded, .daemon].compactMap { s in
            bySection[s].map { list in
                StartupSection(scope: s, entries: list.sorted {
                    // 失效的在前，然后开着的，再按名字
                    ($0.missing ? 0 : 1, $0.on ? 0 : 1) != ($1.missing ? 0 : 1, $1.on ? 0 : 1)
                        ? ($0.missing ? 0 : 1, $0.on ? 0 : 1) < ($1.missing ? 0 : 1, $1.on ? 0 : 1)
                        : $0.title.localizedStandardCompare($1.title) == .orderedAscending
                })
            }
        }
        let ours = Set(records.map(\.plist))
        withAnimation(old.isEmpty ? nil : .hit) {
            // 已经在页面上的行保持原来的先后：拨一下开关不该让整行跳到别处
            sections = next.map { s in
                guard let was = sections.first(where: { $0.scope == s.scope }) else { return s }
                let place = Dictionary(uniqueKeysWithValues: was.entries.enumerated().map { ($1.id, $0) })
                var s = s
                s.entries = s.entries.enumerated().sorted {
                    (place[$0.element.id] ?? Int.max, $0.offset) < (place[$1.element.id] ?? Int.max, $1.offset)
                }.map(\.element)
                return s
            }
            disabledByUs = entries.filter { ours.contains($0.id) && !$0.on }
            load = .ready
        }
        if let a = ask, entry(a.id) == nil { ask = nil }
        tools.badgeChanged()
        // 已经被别处重新打开的（系统设置、应用自己）：记录没用了
        let stale = records.filter { r in entry(r.plist).map(\.on) ?? false }
        if !stale.isEmpty, status != nil {
            Task { for r in stale { await StartupJournal.shared.remove(plist: r.plist, label: r.label) } }
        }
    }

    private func apply(_ status: LaunchdStatus?, to e: StartupEntry) {
        guard let status, !e.item.label.isEmpty else { return }
        e.on = !(status.overrides[e.item.label] ?? e.item.disabledInPlist)
        // 系统后台服务在另一个域里，这里查不到它有没有在运行
        e.loaded = e.item.scope != .daemon && status.loaded[e.item.label] != nil
        e.pid = e.item.scope == .daemon ? 0 : status.loaded[e.item.label] ?? 0
    }

    private func readOnlyReason(_ it: LaunchItem, _ e: StartupEntry) -> String? {
        if it.scope == .daemon { return "需要管理员权限" }
        if it.scope == .embedded { return "在系统设置里管理" }
        if unreadable { return "认不出系统的启动记录" }
        if let r = Launchctl.refusal(label: it.label, plist: it.plist) { return r }
        // 上次没改成的「所有用户」那一类：保持只读
        return e.readOnly == Self.needsSettings ? Self.needsSettings : nil
    }

    static let needsSettings = "需要在系统设置里管理"

    /// 程序的签名：在后台读，读好了填上。
    private func sign(_ g: Int) async {
        let todo = entries.filter { $0.signing == nil && !$0.missing && $0.item.program != nil }
        guard !todo.isEmpty else { return }
        // 在应用包里的看整个应用的签名，否则看程序文件本身
        let paths = todo.map { $0.ownerPath ?? ($0.item.isScript ? "" : $0.item.program ?? "") }
        let read = await Task.detached(priority: .utility) {
            parallelMap(paths) { $0.isEmpty ? SigningInfo.unreadable : CodeSigning.read($0) }
        }.value
        guard g == gen else { return }
        for (e, s) in zip(todo, read) { e.signing = s }
    }

    // MARK: 拨开关

    /// 先问一声（行里展开的确认气泡）。
    func request(_ e: StartupEntry) {
        guard e.readOnly == nil, !e.working, !restoringAll else {
            Sound.play(.deny)
            return
        }
        Sound.play(.click, volume: 0.4)
        withAnimation(.hitShort) {
            e.problem = nil
            ask = ask?.id == e.id ? nil : Ask(id: e.id, turnOn: !e.on)
        }
    }

    func cancelAsk() {
        guard ask != nil else { return }
        withAnimation(.hitShort) { ask = nil }
    }

    /// 用户点了「停用」或「打开」。
    func confirmAsk() {
        guard let a = ask, let e = entry(a.id), !e.working else { return }
        let before = e.on
        // 滑块在 click 的打点上起步：先按想要的状态滑过去，没改成再滑回来
        Sound.playThen(.click, volume: 0.6) {
            Haptics.tap(.alignment)
            withAnimation(.hitShort) {
                self.ask = nil
                e.on = a.turnOn
                e.working = true
            }
        }
        Task {
            let r = a.turnOn ? await turnOn(e) : await turnOff(e)
            await settle(e, r, before: before)
        }
    }

    private func turnOff(_ e: StartupEntry) async -> LaunchctlResult {
        let it = e.item
        do {
            try await StartupJournal.shared.add(StartupRecord(label: it.label, plist: it.plist, scope: it.scope, wasLoaded: e.loaded,
                                                              wasDisabled: false, at: Date().timeIntervalSince1970))
        } catch {
            return .refused("没能写下恢复用的记录，所以没有改动")
        }
        return await Launchctl.shared.disable(label: it.label, plist: it.plist)
    }

    private func turnOn(_ e: StartupEntry) async -> LaunchctlResult {
        let it = e.item
        let record = await StartupJournal.shared.record(plist: it.plist, label: it.label)
        return await Launchctl.shared.enable(label: it.label, plist: it.plist, load: record?.wasLoaded ?? it.runAtLoad)
    }

    /// 以查到的真实状态为准。
    private func settle(_ e: StartupEntry, _ r: LaunchctlResult, before: Bool) async {
        let status = await Launchctl.shared.status()
        withAnimation(.hitShort) {
            if let status { apply(status, to: e) } else { e.on = before }
            e.working = false
            if let m = r.message {
                // launchctl 的原话是英文加错误号：日志里留原文，界面上说人话
                FrameMonitor.note("startup \(e.item.label) \(m)")
                e.problem = m.unicodeScalars.contains { $0.value > 0x2E80 } ? m : "系统没有接受这次改动。可以到系统设置的“登录项”里管理。"
                if e.item.scope == .everyone, e.on == before { e.readOnly = Self.needsSettings }
            }
        }
        if !r.isOK { Sound.play(.deny) }
        // 开着的就不用再记着；停用了的留着，以后恢复
        if e.on { await StartupJournal.shared.remove(plist: e.item.plist, label: e.item.label) }
        let ours = Set(await StartupJournal.shared.records().map(\.plist))
        withAnimation(.hit) { disabledByUs = entries.filter { ours.contains($0.id) && !$0.on } }
        tools.badgeChanged()
    }

    /// 「Gleam 停用过的」全部恢复。
    func restoreAll() {
        guard !restoringAll, !disabledByUs.isEmpty else { return }
        withAnimation(.hitShort) { ask = nil; restoringAll = true }
        Task {
            for e in disabledByUs {
                Sound.play(.click, volume: 0.6)
                withAnimation(.hitShort) { e.on = true; e.working = true; e.problem = nil }
                await settle(e, await turnOn(e), before: false)
            }
            withAnimation(.hitShort) { restoringAll = false }
        }
    }

    // MARK: 移走失效项

    /// 程序已经不在了的启动项：先停掉，再把 plist 移到废纸篓（同一套确认、撤销）。
    /// 页面可能是很久以前读的，应用这中间可能又装了回来：动手之前、确认之后都现读一遍，程序确实还不在才继续。
    func remove(_ e: StartupEntry) {
        guard e.removable, !tools.trash.busy else { return Sound.play(.deny) }
        withAnimation(.hitShort) { ask = nil }
        let (plist, label) = (e.id, e.item.label)
        Task {
            let (why, item, bytes) = await Task.detached { () -> (String?, LaunchItem?, Int64) in
                var st = stat()
                let bytes = lstat(plist, &st) == 0 ? Int64(st.st_blocks) * 512 : 0
                return (Self.stillUseful(plist, label), LaunchAgentReader.read(plist, scope: .user), bytes)
            }.value
            guard why == nil, let item else {
                Sound.play(.deny)
                tools.undo.notice("这个启动项没有动", detail: why, warning: true)
                return reload()
            }
            let c = RemovalCandidate(path: plist, dev: item.dev, ino: item.ino, bytes: bytes, page: .startup)
            let outcome = await tools.trash.requestMove(
                [c], purpose: .agents, before: AgentStop.actions(for: [plist]), title: "移走启动项 \(label)？",
                note: "它要运行的程序已经不在了：\(item.program.map(ToolEnv.abbreviate) ?? "未知")。只移走这个启动项文件，可以在废纸篓里找回。",
                revalidate: { _ in
                    let why = await Task.detached { Self.stillUseful(plist, label) }.value
                    return why.map { [plist: $0] } ?? [:]
                })
            guard let outcome, outcome.movedPaths.contains(plist) else {
                // 没有移成：多半是它变了，按现在的样子重新读
                if tools.trash.lastRefused.contains(plist) { reload() }
                return
            }
            // 那一行由 follow 去掉
            await StartupJournal.shared.remove(plist: plist, label: label)
        }
    }

    /// 启动项文件、它们要运行的程序在别处被移走、放回、清理掉了。
    func follow(_ change: SpaceChange) {
        guard load != .idle, change.left || change.back else { return }
        if change.left {
            let gone = Set(entries.map(\.id).filter(change.covering.covers))
            if !gone.isEmpty {
                withAnimation(.hit) {
                    sections = sections.compactMap { s in
                        var s = s
                        s.entries.removeAll { gone.contains($0.id) }
                        return s.entries.isEmpty ? nil : s
                    }
                    disabledByUs.removeAll { gone.contains($0.id) }
                }
                if let a = ask, gone.contains(a.id) { ask = nil }
                tools.badgeChanged()
            }
            // 程序被移走了：那一项变成失效的，重新读一遍
            guard entries.contains(where: { [$0.item.program, $0.ownerPath].compactMap { $0 }.contains(where: change.covering.covers) }) else { return }
        } else {
            let folders = [LaunchItem.Scope.user, .everyone].compactMap(LaunchAgentReader.directory).map { $0 + "/" }
            guard change.items.contains(where: { i in i.path.hasSuffix(".app") || folders.contains { i.path.hasPrefix($0) } })
                || entries.contains(where: { $0.missing && $0.item.program.map(change.covering.covers) ?? false }) else { return }
        }
        reload()
    }

    /// 现在还能不能当失效项移走。能就返回 nil，否则返回原因。
    nonisolated private static func stillUseful(_ plist: String, _ label: String) -> String? {
        guard let now = LaunchAgentReader.read(plist, scope: .user) else { return "这个启动项文件已经不在了" }
        guard now.label == label else { return "这个启动项文件换过内容了，重新看一眼再决定" }
        switch now.target {
        case .missing: return nil
        case .exists: return "它要运行的程序又在了，启动项没有动"
        case .unknown: return "看不清它要运行的程序还在不在，先不动"
        }
    }

    func reveal(_ path: String) {
        if TestMode.skips("reveal \(path)") { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openLoginItemsSettings() {
        Sound.play(.click, volume: 0.6)
        if TestMode.skips("open login items settings") { return }
        tools.permissions.openLoginItemsSettings()
    }

    // MARK: 自动演示

    /// `startup:toggle:<label>`（问一声，1 秒后替用户点确认）、`startup:ask:<label>`（只问）、`startup:cancel`、
    /// `startup:remove:<label>`（打开确认表单）、`startup:restoreall`、`startup:reload`、`startup:dump`、`startup:selftest`、
    /// `startup:key:<键>`。改动只在假家目录里做（那时 launchctl 只记录、不执行）。
    private func autopilot(_ args: [String]) async {
        while load != .ready { try? await Task.sleep(for: .milliseconds(50)) }
        let target = args.count > 1 ? entries.first { $0.item.label == args[1] } : nil
        let safe = ToolEnv.isFakeHome && Launchctl.shared.isDryRun
        switch args.first {
        case "ask": if let e = target { request(e) }
        case "cancel": cancelAsk()
        case "toggle" where safe:
            guard let e = target else { return }
            request(e)
            try? await Task.sleep(for: .seconds(1))
            confirmAsk()
            try? await Task.sleep(for: .seconds(0.8))
        case "remove" where safe:
            if let e = target { remove(e) }
            try? await Task.sleep(for: .seconds(1))
        case "restoreall" where safe:
            restoreAll()
            try? await Task.sleep(for: .seconds(1))
        case "reload":
            reload()
            try? await Task.sleep(for: .seconds(0.6))
        case "selftest" where ToolEnv.isFakeHome: await StartupSelfTest.run()
        case "click" where ToolEnv.isFakeHome: ExtraKeys.click(args)
        case "key" where ToolEnv.isFakeHome: ExtraKeys.press(args.dropFirst().joined(separator: ":"))
        case "dump":
            func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
            say("startup unreadable=\(unreadable) badge=\(badge ?? "-") ours=\(disabledByUs.map(\.item.label))")
            for s in sections {
                for e in s.entries {
                    say("  \(s.scope) \(e.on ? "on " : "off") \(e.item.label.isEmpty ? "(empty)" : e.item.label) owner=\(e.ownerName ?? "-") loaded=\(e.loaded) pid=\(e.pid) target=\(e.item.target) tags=\(StartupRow.tags(e.item)) ro=\(e.readOnly ?? "-") sign=\(e.signing.map { "\($0.state)" } ?? "-") problem=\(e.problem ?? "-")")
                }
            }
        default: break
        }
    }
}

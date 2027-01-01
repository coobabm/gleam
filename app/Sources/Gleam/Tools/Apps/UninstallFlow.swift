import AppKit
import Observation
import SwiftUI

// 卸载、清理残留、只重置数据。
//
// 全程只弹一次确认，由 TrashService 分阶段执行：
//   1. 应用本体（purpose uninstall，abortOnFailure）：移不动就全部中止，残留一项都不碰；
//   2. 启动项（purpose agents）：先 bootout，再移走 plist；原来加载着的记进日志，撤销时重新加载；
//   3. 其余残留（purpose leftovers）。
// 本体移走之后才放消散动画：第二阶段开头的 StageCue 里放，所以动画从不提前宣布成功。
//
// 残留的事实会变：里面可能刚存了文稿，应用可能又装回来、又多了一份。所以打开确认之前总是重新查一遍，
// 确认之后、每一段动手之前再问一次「它回来了没有」（leftoversStillFree），任何一次说不准就不动。
// 从不强制结束进程，从不执行 defaults delete。

@MainActor
@Observable
final class UninstallFlow {
    enum Stage: Equatable {
        /// confirming 包括确认之后移动应用本体的那一下；本体移走才进入 stoppingAgents
        case idle, checking, confirming, stoppingAgents, movingLeftovers
    }

    @ObservationIgnored unowned var apps: AppsModel!
    private(set) var stage = Stage.idle
    /// 正在处理的应用。
    private(set) var target: ListedApp?
    /// 一次卸载几个时，正在处理的这几个。
    private(set) var batch: [ListedApp] = []
    /// 已经滑走的残留行。
    private(set) var folded: Set<String> = []
    /// 正在播的消散动画。
    private(set) var dissolve: DissolveRequest?
    /// 每加 1，重置时图标转一圈。
    private(set) var spin = 0
    /// 每加 1，主按钮左右晃一下（被拒绝）。
    private(set) var shake = 0

    /// 明细里大图标在 ToolHost.space 里的位置：消散动画从这里开始。由 AppDetailPanel 写入，不触发重画。
    @ObservationIgnored var iconFrame = CGRect.zero
    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored private var foldTask: Task<Void, Never>?

    var busy: Bool { stage != .idle }

    // MARK: 卸载

    func start(_ e: ListedApp) {
        guard !busy, !apps.tools.trash.busy else { return }
        stage = .checking
        target = e
        folded = []
        // 按下去那一刻看到的是哪一种：「卸载」还是「清理留下的数据」。中途变成了另一种就停下，不能按着清理却弹出卸载
        let gone = e.gone
        Task {
            defer { reset() }
            // 以为已经移走的，先看它是不是又回来了。也可能刚刚别处已经发现它回来了
            if gone, await apps.cameBack(e) || !e.gone { return refuse() }
            // 残留总是重新查：确认表单里要列全，勾着的理由也要还成立
            guard await lookAgain(e) else { return refuse() }
            if !gone, await apps.vet(e) != nil { return refuse() }
            guard e.gone == gone else { return refuse() }
            let picked = (e.data?.items ?? []).filter { e.checked.contains($0.path) }
            let (agentStage, restStage) = stages(picked, of: e)
            var plan: [MoveStage] = []
            if !gone {
                let body = RemovalCandidate(path: e.id, dev: e.app.dev, ino: e.app.ino, bytes: e.bodyBytes ?? 0,
                                            bundleID: e.app.bundleID, page: .apps, title: e.app.name)
                plan.append(MoveStage(label: "应用本体", items: [body], abortOnFailure: true, purpose: .uninstall))
            }
            plan += [agentStage, restStage].filter { !$0.items.isEmpty }
            guard !plan.isEmpty else { return refuse() }
            // 本体移走之后、动残留之前：放消散动画。它在表单里也是一句有用的说明。
            if !gone, plan.count > 1 {
                plan[1].cue = StageCue(title: "应用移走之后，才会动下面这些") {
                    await self.bundleMoved(e, folding: picked.map(\.path))
                }
            }
            stage = .confirming
            let outcome = await apps.tools.trash.requestStagedMove(plan, purpose: gone ? .leftovers : .uninstall,
                                                                   title: gone ? "清理 \(e.app.name) 留下的数据？" : "卸载 \(e.app.name)？",
                                                                   revalidate: leftoversStillFree(e))
            guard let outcome else {
                // 中途停下的原因可能就是它回来了：把「已经移走」收回去
                if gone { _ = await apps.cameBack(e) }
                return
            }
            if gone, outcome.moved.isEmpty {
                // 只剩数据的，一项都没有移：它还在列表里，原因提示条已经说了
                _ = await apps.cameBack(e)
                return
            }
            finish(e, outcome, wasGone: gone, hadLeftovers: plan.count > 1)
        }
    }

    // MARK: 一次卸载几个

    /// 列表上勾着的几个，只确认一次，一个一个来：先移应用本体，再动它自己的残留。
    /// 每个都和单独卸载时一样先看一遍；有一个说不准就停下来点开它，什么都不动。中途有一个本体移不动，后面的也都不动。
    func start(_ list: [ListedApp]) {
        guard !busy, !apps.tools.trash.busy, !list.isEmpty else { return }
        if list.count == 1 { apps.select(list[0], sound: false); return start(list[0]) }
        stage = .checking
        batch = list
        folded = []
        Task {
            defer { batch = []; reset() }
            var plan: [MoveStage] = []
            var checks: [(path: String, ask: MoveRevalidate)] = []
            var owner: [String: String] = [:]
            for e in list {
                let blocked = e.gone ? UninstallBlocker(code: "gone", reason: "它已经不在原处了") : await apps.vet(e)
                if let blocked {
                    apps.untick([e.id])
                    apps.tools.undo.notice("\(e.app.name) 现在不能卸载，已经去掉勾", detail: "\(blocked.reason)。什么都没有移动", warning: true)
                    return stop(at: e)
                }
                guard await lookAgain(e) else { return stop(at: e) }
                let body = RemovalCandidate(path: e.id, dev: e.app.dev, ino: e.app.ino, bytes: e.bodyBytes ?? 0,
                                            bundleID: e.app.bundleID, page: .apps, title: e.app.name)
                plan.append(MoveStage(label: "\(e.app.name) · 应用本体", items: [body], abortOnFailure: true, purpose: .uninstall))
                let (agents, rest) = stages((e.data?.items ?? []).filter { e.checked.contains($0.path) }, of: e)
                var more = [agents, rest].filter { !$0.items.isEmpty }
                for i in more.indices { more[i].label = "\(e.app.name) · \(more[i].label)" }
                if !more.isEmpty {
                    more[0].cue = StageCue(title: "应用移走之后，才会动下面这些") { await self.bodyMoved() }
                }
                for c in [body] + more.flatMap(\.items) where owner[c.path] == nil { owner[c.path] = e.id }
                checks.append((e.id, leftoversStillFree(e)))
                plan += more
            }
            stage = .confirming
            let (asks, whose) = (checks, owner)
            // 每个应用只核对它自己的那些
            let outcome = await apps.tools.trash.requestStagedMove(plan, purpose: .uninstall, title: "卸载 \(list.count.formatted()) 个应用？", revalidate: { items in
                var no: [String: String] = [:]
                for c in asks {
                    let mine = items.filter { whose[$0.path] == c.path }
                    if !mine.isEmpty { no.merge(await c.ask(mine)) { a, _ in a } }
                }
                return no
            })
            guard let outcome else { return }
            let moved = outcome.movedPaths
            let done = list.filter { moved.contains($0.id) }
            for e in done where apps.entries.contains(where: { $0 === e }) { apps.drop(e, note: nil) }
            for f in outcome.failed { if let e = list.first(where: { $0.id == f.candidate.path }) { explain(f, e); shake += 1 } }
            guard !done.isEmpty else { return }
            var note = "\(done.count.formatted()) 个应用卸载好了，移走 \(Bytes.format(outcome.movedBytes))。"
            if done.count < list.count { note += "还有 \((list.count - done.count).formatted()) 个没有动。" }
            let left = outcome.failed.filter { f in !list.contains { $0.id == f.candidate.path } }.count + outcome.refused.count
            if left > 0 { note += "有 \(left.formatted()) 项残留没有移动，还在原处。" }
            apps.say(farewell: note)
            if outcome.failed.contains(where: { $0.code == "revalidate" }) { apps.reload(remeasure: false) }
        }
    }

    private func bodyMoved() {
        stage = .movingLeftovers
        Sound.play(.absorb, volume: 0.6)
    }

    /// 停在这一个上：点开它，原因在提示条和横幅里。
    private func stop(at e: ListedApp) {
        stage = .idle
        apps.select(e, sound: false)
        refuse()
    }

    /// 应用本体没移动：原因写在它的横幅里。
    private func explain(_ f: MoveFailure, _ e: ListedApp) {
        withAnimation(.hit) {
            switch f.code {
            case "tcc_app_management": e.banner = .appManagement(watching: false)
            case "denied": e.banner = .needsAdmin(watching: false)
            default: e.banner = .blocked(f.reason)
            }
        }
    }

    /// 重新查一遍残留。有勾选被收回（里面有了文稿、别的应用也在用…）就停下来说清楚，让用户看一眼再决定。
    private func lookAgain(_ e: ListedApp) async -> Bool {
        guard await apps.refreshLeftovers(e, fresh: true) else {
            apps.tools.undo.notice("没能看清 \(e.app.name) 留下了什么", detail: "什么都没有移动，再试一次", warning: true)
            return false
        }
        let back = e.takeWithdrawn()
        guard let one = back.first else { return true }
        let why = LeftoverRowModel.reason(one, appID: e.app.bundleID, copy: apps.copyPlace(e), name: apps.displayName(ofBundleID:)) ?? "拿不准能不能移"
        apps.tools.undo.notice(back.count == 1 ? "有一项刚取消了勾选" : "有 \(back.count.formatted()) 项刚取消了勾选",
                               detail: "\((one.path as NSString).lastPathComponent)：\(why)。看一眼清单再继续", warning: true)
        return false
    }

    /// 确认之后、每一段动手之前各问一次：这些数据现在还是没有人用的吗。
    /// 应用本体移走之后原处又有了它（更新器放回来的、用户放回来的），或者别处新出现了一份：数据都不动。
    private func leftoversStillFree(_ e: ListedApp) -> MoveRevalidate {
        let path = e.id, id = e.app.bundleID, name = e.app.name, known = e.copies.union([e.id])
        return { items in
            let data = items.filter { $0.path != path }
            guard !data.isEmpty else { return [:] }
            let places = await AppCopies.places(id)
            func all(_ why: String) -> [String: String] { Dictionary(data.map { ($0.path, why) }, uniquingKeysWith: { a, _ in a }) }
            // 本体还没移的那一遍，它在原处是应该的
            if data.count == items.count, AppCopies.exists(path) { return all("\(name) 又回来了，它的数据没有动") }
            if let new = places.subtracting(known).sorted().first {
                return all("\(ToolEnv.folder(of: new)) 里还有一份 \(name)，它的数据没有动")
            }
            return [:]
        }
    }

    /// 核对没过：响 deny、按钮晃一下。原因已经写在横幅里。
    private func refuse() {
        Sound.play(.deny)
        shake += 1
    }

    private func reset() {
        let e = target
        stage = .idle
        target = nil
        foldTask?.cancel()
        foldTask = nil
        guard !folded.isEmpty else { return }
        if let e, apps.entries.contains(where: { $0 === e }) {
            withAnimation(.hit) { folded = [] }
        } else {
            // 应用已经离开列表，明细正在淡出：等它淡完再清，免得滑走的行又弹回来
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                MainActor.assumeIsolated { if self?.busy == false { self?.folded = [] } }
            }
        }
    }

    /// 残留分成两段：启动项（先停掉再移），其余。
    private func stages(_ picked: [Leftover], of e: ListedApp) -> (MoveStage, MoveStage) {
        func candidate(_ it: Leftover) -> RemovalCandidate {
            RemovalCandidate(path: it.path, dev: it.dev, ino: it.ino, bytes: it.bytes, files: it.files,
                             bundleID: e.app.bundleID, page: .apps, title: (it.path as NSString).lastPathComponent)
        }
        let plists = picked.filter { $0.kind == "launch_agent" }
        let rest = picked.filter { $0.kind != "launch_agent" }
        let before = AgentStop.actions(for: plists.map(\.path), alreadyStopped: e.stoppedAgents)
        return (MoveStage(label: "启动项", items: plists.map(candidate), before: before, purpose: .agents),
                MoveStage(label: "残留", items: rest.map(candidate), purpose: .leftovers))
    }

    /// 应用本体已经在废纸篓里了：图标散掉，勾着的残留行一行行滑走。等粒子撞进底部再往下走，sink 才不会抢在前面响。
    private func bundleMoved(_ e: ListedApp, folding paths: [String]) async {
        stage = .stoppingAgents
        let wait = playDissolve(e)
        fold(paths, after: reduceMotion ? 0 : 0.12)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        stage = .movingLeftovers
    }

    /// 返回这段动画多久之后撞到底部。
    @discardableResult
    private func playDissolve(_ e: ListedApp) -> Double {
        guard !reduceMotion, iconFrame.width > 0 else {
            Sound.play(.absorb, volume: 0.7)
            withAnimation(.easeOut(duration: 0.25)) { e.iconGone = true }
            return 0
        }
        let anchor = apps.tools.basket.anchor
        let start = Sfx.fly.hitOffset
        Sound.play(.fly)
        Sound.play(.absorb, hittingIn: start + AppDissolve.impact)
        dissolve = DissolveRequest(path: e.id, from: iconFrame, to: CGPoint(x: anchor.midX, y: anchor.midY), delay: start)
        DispatchQueue.main.asyncAfter(deadline: .now() + start) {
            MainActor.assumeIsolated { e.iconGone = true }
        }
        let id = dissolve?.id
        DispatchQueue.main.asyncAfter(deadline: .now() + start + AppDissolve.duration) { [weak self] in
            MainActor.assumeIsolated { if self?.dissolve?.id == id { self?.dissolve = nil } }
        }
        return start + AppDissolve.impact
    }

    /// 每隔 40 ms 滑走一行，最多排 12 行，之后的一起走。
    private func fold(_ paths: [String], after delay: Double = 0) {
        foldTask?.cancel()
        foldTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            for (i, p) in paths.enumerated() {
                guard !Task.isCancelled else { return }
                withAnimation(.hit) { _ = folded.insert(p) }
                if i < 12, !reduceMotion { try? await Task.sleep(for: .milliseconds(40)) }
            }
        }
    }

    /// 表单已确认、移动结束，正好在 sink 的打点上。
    private func finish(_ e: ListedApp, _ outcome: MoveOutcome, wasGone: Bool, hadLeftovers: Bool) {
        if !wasGone, let f = outcome.failed.first(where: { $0.candidate.path == e.id }) {
            // 本体没移动：残留原封不动（TrashService 保证，deny 也是它响的），说明原因
            shake += 1
            explain(f, e)
            return
        }
        guard !outcome.moved.isEmpty else { return }
        if !hadLeftovers, !wasGone { playDissolve(e) }
        let left = outcome.failed.count + outcome.refused.count
        var note = wasGone ? "\(e.app.name) 留下的数据清掉了，共 \(Bytes.format(outcome.movedBytes))。"
            : "\(e.app.name) 卸载好了，移走 \(Bytes.format(outcome.movedBytes))。"
        if left > 0 { note += "有 \(left.formatted()) 项没有移动，还在原处。" }
        apps.drop(e, note: note)
        // 移到一半它又装回来了：重新清点，让它回到列表里
        if outcome.failed.contains(where: { $0.code == "revalidate" }) { apps.reload(remeasure: false) }
    }

    // MARK: 只重置数据

    /// 应用本体、启动项都不碰。
    func startReset(_ e: ListedApp) {
        guard !busy, !apps.tools.trash.busy else { return }
        stage = .checking
        target = e
        Task {
            defer { reset() }
            guard await lookAgain(e) else { return refuse() }
            guard await !Self.isRunning(e.id) else {
                await apps.vet(e)
                return refuse()
            }
            let picked = (e.data?.items ?? []).filter { e.resetChecked.contains($0.path) && $0.kind != "launch_agent" }
            guard !picked.isEmpty else { return refuse() }
            let items = picked.map {
                RemovalCandidate(path: $0.path, dev: $0.dev, ino: $0.ino, bytes: $0.bytes, files: $0.files,
                                 bundleID: e.app.bundleID, page: .apps)
            }
            let paths = picked.map(\.path)
            let turn = StageCue(title: "应用本身和它的启动项保留不动") { await self.spinIcon(folding: paths) }
            stage = .confirming
            let (path, name) = (e.id, e.app.name)
            let outcome = await apps.tools.trash.requestMove(
                items, purpose: .reset, cue: turn, title: "重置 \(name) 的数据？",
                note: "会移走 \(name) 的设置和数据，应用本身保留，下次打开就像刚安装一样。可以在废纸篓里找回。",
                revalidate: { items in
                    guard await Self.isRunning(path) else { return [:] }
                    return Dictionary(items.map { ($0.path, "\(name) 刚刚打开了，先退出它") }, uniquingKeysWith: { a, _ in a })
                })
            guard let outcome, !outcome.moved.isEmpty else { return }
            let gone = outcome.movedPaths
            withAnimation(.hit) {
                e.data?.items.removeAll { gone.contains($0.path) }
                e.checked.subtract(gone)
                e.resetChecked.subtract(gone)
                apps.resetting = false
            }
            apps.arrange(animated: true)
            // 刚移走的数据可能一眨眼又被系统重新建出来（空容器），按实际情况刷新
            await apps.refreshLeftovers(e)
            if await Self.prefsStillCached(e.app.bundleID) { withAnimation(.hit) { e.banner = .cachedPrefs } }
        }
    }

    nonisolated private static func isRunning(_ bundle: String) async -> Bool {
        await RunningApps.current().contains { RunningApps.inside($0.path, bundle) }
    }

    /// 图标原地转一圈（0.45 秒，起步最快），同时响 glide_out：回到出厂状态。
    private func spinIcon(folding paths: [String]) async {
        stage = .movingLeftovers
        Sound.play(.glideOut)
        try? await Task.sleep(for: .seconds(Sfx.glideOut.hitOffset))
        spin += 1
        fold(paths)
        if !reduceMotion { try? await Task.sleep(for: .seconds(0.3)) }
    }

    /// 设置文件已经移走，但系统的偏好设置服务还记着：只读地问一句。假家目录模式下不问。从不执行 defaults delete。
    nonisolated static func prefsStillCached(_ id: String) async -> Bool {
        guard !ToolEnv.isFakeHome, ToolEnv.viewOnlyHome == nil,
              id.range(of: "^[A-Za-z0-9.-]{3,255}$", options: .regularExpression) != nil else { return false }
        return await Task.detached(priority: .utility) {
            let r = ShortCommand.run("/usr/bin/defaults", ["read", id], timeout: 5)
            return r.status == 0 && r.out.contains("=")
        }.value
    }

    // MARK: 确认时应用又打开了

    /// 表单还开着的时候，它（或它的助手）启动了：替用户取消，说明原因。
    func appLaunched(_ e: ListedApp) {
        guard stage == .confirming, target === e || batch.contains(where: { $0 === e }), apps.tools.trash.pending != nil else { return }
        apps.tools.trash.cancel()
        Sound.play(.deny)
        apps.tools.undo.notice("\(e.app.name) 刚刚打开了", detail: "先退出它再继续，什么都没有移动", warning: true)
    }
}

/// 移走启动项 plist 之前先把它停掉（卸载、无主残留、移走失效项共用）。
enum AgentStop {
    /// 每个 plist 一个动作，名字、程序都现读。没有名字或名字不合规的 launchd 根本不会加载，不用停。
    /// 没能移走 plist 时再把它加载回来。alreadyStopped：刚才点「退出」时已经停掉的，撤销时同样要重新加载。
    @MainActor
    static func actions(for plists: [String], alreadyStopped: Set<String> = []) -> [PreAction] {
        plists.compactMap { plist in
            guard let item = LaunchAgentReader.read(plist, scope: .user),
                  Launchctl.refusal(label: item.label, plist: plist) == nil else { return nil }
            let label = item.label
            let stopped = alreadyStopped.contains(label)
            let shared = !LaunchAgentReader.sharing(label, except: plist).isEmpty
            return PreAction(title: shared ? "后台项 \(label) 还有一份同名的，开着的是这一份才停止" : "先停止后台项 \(label)", path: plist, stops: item.arguments.first, run: {
                let r = await Launchctl.shared.bootout(label: label, plist: plist)
                return PreActionResult(
                    ok: r.result.isOK,
                    agent: .init(agentLabel: label, plist: plist, wasLoaded: r.wasLoaded || stopped),
                    message: r.result.isOK ? nil : "没能停止 \(label)，注销后它才会停")
            }, revert: { await Launchctl.shared.bootstrap(label: label, plist: plist).isOK })
        }
    }
}

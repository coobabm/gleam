import AppKit
import Foundation

// 自动演示步骤 `selftest:safety`：用真的引擎，把「表单开着的时候情况变了」一样样走一遍，看有没有东西被不该移地移走。
// 只动自己在假家目录里新建的文件、应用和启动项（launchctl 只记录、不执行），最后收拾干净。
// 不用引擎的那一半（清单只会少、过期、分阶段、记录写不进去…）在 app/Tests/GleamTests/SafetyTests.swift。

@MainActor
enum SafetySelfTest {
    private static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("safety-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    nonisolated private static var fm: FileManager { .default }
    private static func exists(_ p: String) -> Bool { AppCopies.exists(p) }
    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    nonisolated private static func write(_ p: String, _ data: Data) {
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: p, contents: data)
    }

    private static func app(_ path: String, _ id: String, _ name: String) {
        let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"]
        write(path + "/Contents/Info.plist", (try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)) ?? Data())
        write(path + "/Contents/MacOS/" + name, Data("#!/bin/sh\nexit 0\n".utf8))
        chmod(path + "/Contents/MacOS/" + name, 0o755)
    }

    private static func agent(_ path: String, _ label: String, _ program: String) {
        let d: [String: Any] = ["Label": label, "ProgramArguments": [program], "RunAtLoad": true]
        write(path, (try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)) ?? Data())
    }

    /// 等表单出现，做点什么，再点确认；要是又问了一次，照 again 回答。
    private static func answer(_ tools: ToolsModel, again: Bool = false, while change: @escaping @MainActor () async -> Void = {}) async -> Bool {
        for _ in 0..<200 where tools.trash.pending == nil { await pause(0.02) }
        guard tools.trash.pending != nil else { return false }
        await pause(0.1)
        await change()
        tools.trash.confirm()
        var asked = false
        for _ in 0..<300 where tools.trash.pending != nil && !asked {
            await pause(0.02)
            asked = tools.trash.pending?.touched.isEmpty == false
        }
        guard asked else { return false }
        if again { tools.trash.confirm() } else { tools.trash.cancel() }
        return true
    }

    private static func toast(_ tools: ToolsModel) -> String { "\(tools.undo.toast?.title ?? "-")：\(tools.undo.toast?.detail ?? "-")" }

    static func run(_ tools: ToolsModel) async {
        guard let home = ToolEnv.fakeHome, Launchctl.shared.isDryRun else { return log(false, "not a fake home") }
        let tag = "\(Int(Date().timeIntervalSince1970))"
        let t = home + "/Safety-" + tag
        defer { try? fm.removeItem(atPath: t) }
        await files(tools, t)
        await smartClean(tools, t)
        await apps(tools, home, tag)
        await orphans(tools, home, tag)
        await startup(tools, home, tag)
        await speed(tools, t)
        log(true, "done")
    }

    private static func cand(_ p: String) -> RemovalCandidate? { RemovalCandidate.current(path: p, bytes: 4096, page: .bulky) }

    // MARK: 文件

    private static func files(_ tools: ToolsModel, _ t: String) async {
        // 重影：留下的那一份在表单开着时没了，最后一份不能移
        let same = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let kept = t + "/keep.bin", copy = t + "/copy.bin"
        write(kept, same)
        write(copy, same)
        if let k = cand(kept), let c = cand(copy) {
            let members = [k, c].compactMap { m in
                FileStamp.read(m.path).map { KeepMember(path: m.path, dev: m.dev, ino: m.ino, len: $0.len, mtime: $0.seconds) }
            }
            async let a = answer(tools) { try? fm.removeItem(atPath: kept) }
            let o = await tools.trash.requestMove([c], purpose: .files, keepGroups: [members])
            _ = await a
            log(exists(copy) && o?.failed.first?.code == "keep_one", "kept copy vanished: last copy stays (\(o?.failed.first?.code ?? "nil"))")
        }
        // 表单开着时有程序打开了它（引擎查 64 MB 以上的；稀疏文件，不占地方）
        let open = t + "/open.mov"
        write(open, same)
        truncate(open, 70 << 20)
        let reader = Process()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        reader.arguments = ["-f", open]
        reader.standardOutput = FileHandle.nullDevice
        if let c = cand(open) {
            async let a = answer(tools) { try? reader.run(); await pause(0.3) }
            let o = await tools.trash.requestMove([c], purpose: .files)
            _ = await a
            if reader.isRunning { reader.terminate() }
            log(exists(open) && o?.failed.first?.code == "in_use", "file opened meanwhile: \(o?.failed.first?.reason ?? "moved")")
        }
        // 文件夹里刚存进东西：再问一次，取消就原封不动；还是要移就移，只问一次
        for yes in [false, true] {
            let d = t + "/folder"
            write(d + "/a.txt", same)
            guard let c = cand(d) else { continue }
            async let a = answer(tools, again: yes) { write(d + "/new.txt", Data("new".utf8)) }
            let o = await tools.trash.requestMove([c], purpose: .files)
            let asked = await a
            log(asked && (yes ? o?.moved.count == 1 && !exists(d) : o == nil && exists(d + "/new.txt")), "folder changed meanwhile: asked again, answer \(yes ? "yes" : "no")")
        }
    }

    // MARK: 智能清理不碰刚移进去的

    private static func smartClean(_ tools: ToolsModel, _ t: String) async {
        let p = t + "/again.dmg"
        write(p, Data(count: 8192))
        func move() async -> JournalEntry? {
            guard let c = cand(p) else { return nil }
            async let a = answer(tools)
            _ = await tools.trash.requestMove([c], purpose: .files)
            _ = await a
            return tools.journal.entries.last { $0.original == p }
        }
        guard let one = await move() else { return log(false, "could not move \(p)") }
        func scanned() async -> ScanItem? {
            let (events, sink) = AsyncStream.makeStream(of: EngineEvent.self)
            _ = try? await Engine.scan(op: Engine.begin(), runningBundleIDs: [], home: ToolEnv.home) { sink.yield($0) }
            sink.finish()
            for await case let .categoryDone(c) in events where c.id == "trash" {
                return c.items.first { ($0.path as NSString).lastPathComponent == (one.trashed as NSString).lastPathComponent }
            }
            return nil
        }
        guard let item = await scanned() else { return log(false, "smart scan does not list the trash item") }
        log(item.seen?.isEmpty == false, "scanned item carries its identity")
        // 放回原处，又移走一次：还是那个文件、还是那个名字，但它是刚移进来的
        _ = await tools.undo.restore([one])
        await pause(0.05)
        let since = Date().timeIntervalSince1970 - 0.02
        guard let two = await move() else { return log(false, "could not move it again") }
        log(two.trashed == one.trashed && tools.journal.unselect([item], movedSince: since).first?.selected == false, "moved again after the scan: unticked in the open result")
        let done = try? await Engine.clean(op: Engine.begin(), targets: [(two.trashed, item.seen)], runningBundleIDs: [], home: ToolEnv.home) { _ in }
        log(exists(two.trashed) && done?.removed.isEmpty == true, "engine refuses it as well: \(done?.failed.first?.reason ?? "-")")
        _ = await tools.undo.restore([two])
    }

    // MARK: 应用

    private static func apps(_ tools: ToolsModel, _ home: String, _ tag: String) async {
        let id = "com.example.Safety\(tag)", name = "Safety\(tag)"
        let bundle = home + "/Applications/\(name).app", lib = home + "/Library"
        let data = lib + "/Application Support/" + id, box = lib + "/Containers/" + id, plist = lib + "/LaunchAgents/\(id).helper.plist"
        let second = home + "/Downloads/\(name).app"
        defer { for p in [bundle, second, data, box, plist] { try? fm.removeItem(atPath: p) } }
        app(bundle, id, name)
        write(data + "/db", Data(count: 8192))
        write(box + "/Data/x", Data(count: 8192))
        agent(plist, id + ".helper", bundle + "/Contents/MacOS/" + name)
        let model = AppsModel(tools: tools)
        func entry() async -> ListedApp? {
            model.reload(remeasure: false)
            for _ in 0..<300 where model.load != .ready || model.measuring { await pause(0.02) }
            return model.entries.first { $0.id == bundle }
        }
        func settle() async { for _ in 0..<500 where model.uninstall.busy { await pause(0.02) } }
        guard let e = await entry() else { return log(false, "app not listed") }
        let all = e.checked
        log(all.count == 3 && e.data?.items.count == 3, "app with 3 leftovers, all ticked: \(all.count)")

        // 看过之后，容器里存进了文稿：勾选收回，不弹表单
        let doc = box + "/Data/Documents/论文.docx"
        write(doc, Data(count: 5000))
        model.uninstall.start(e)
        await settle()
        log(tools.trash.pending == nil && !e.checked.contains(box) && e.checked.contains(data), "document saved after the look: tick withdrawn · \(toast(tools))")
        // 别处又有一份：数据都收回
        app(second, id, name)
        model.uninstall.start(e)
        await settle()
        // 启动项指着要卸载的这一份，另一份用不到它：照样勾着
        log(tools.trash.pending == nil && e.checked == [plist] && model.copyPlace(e) != nil, "second copy found: its data is not ticked · \(toast(tools))")
        try? fm.removeItem(atPath: second)

        // 以为移走了，其实又回来了：动手之前、表单开着时
        await model.refreshLeftovers(e, fresh: true)
        for it in e.data?.items ?? [] where !e.checked.contains(it.path) { e.toggle(it.path, reset: false) }
        let away = home + "/away-\(tag).app"
        try? fm.moveItem(atPath: bundle, toPath: away)
        e.gone = true
        let boots = commands("bootout", id)
        async let a = answer(tools) { try? fm.moveItem(atPath: away, toPath: bundle) }
        model.uninstall.start(e)
        _ = await a
        await settle()
        log(exists(data + "/db") && exists(doc) && exists(plist) && commands("bootout", id) == boots, "app came back while the sheet was open: data and agent stay · \(toast(tools))")
        e.gone = true
        model.uninstall.start(e)
        await settle()
        log(tools.trash.pending == nil && !e.gone && exists(data + "/db"), "app came back before: no sheet · \(toast(tools)) · busy=\(model.uninstall.busy) gone=\(e.gone)")

        // 按下「清理留下的数据」的同时，别处正好发现它回来了：不能变成卸载它的表单
        e.gone = true
        model.uninstall.start(e)
        e.gone = false
        await settle()
        log(tools.trash.pending == nil && exists(bundle) && exists(data + "/db"), "app came back right after the click: no uninstall sheet")

        // 启动项被锁住：移不走的就不停它
        lchflags(plist, UInt32(UF_IMMUTABLE))
        if let e = await entry() {
            async let a = answer(tools)
            model.uninstall.start(e)
            _ = await a
            await settle()
            log(!exists(bundle) && exists(plist) && commands("bootout", id) == boots, "locked agent file stays and keeps running")
            lchflags(plist, 0)
            await tools.undo.undo()
            log(exists(bundle) && exists(data + "/db"), "undo brings the app back · \(toast(tools))")
        }
    }

    private static func commands(_ verb: String, _ id: String) -> Int {
        (Launchctl.shared.runner as? DryRunLaunchctl)?.commands.filter { $0.first == verb && $0.last?.contains(id) == true }.count ?? -1
    }

    // MARK: 无主残留

    private static func orphans(_ tools: ToolsModel, _ home: String, _ tag: String) async {
        let id = "com.safety\(tag).Gone", data = home + "/Library/Application Support/" + id, bundle = home + "/Applications/Gone\(tag).app"
        defer { for p in [data, bundle] { try? fm.removeItem(atPath: p) } }
        // 有的假家目录里一个应用都没有，那样什么都不会列
        let other = home + "/Applications/Other\(tag).app"
        app(other, "com.other\(tag).Tool", "Other")
        defer { try? fm.removeItem(atPath: other) }
        write(data + "/db", Data(count: 2 << 20))
        for open in [false, true] {
            try? fm.removeItem(atPath: bundle)
            // 清点的结果 10 秒之内会接着用：换一个新的
            let apps = AppsModel(tools: tools)
            let m = OrphansModel(apps: apps)
            m.scan()
            for _ in 0..<400 where m.isScanning { await pause(0.02) }
            await pause(0.6)
            guard let g = m.all.first(where: { $0.bundleId == id }) else { return log(false, "orphan not listed: \(m.state)") }
            m.toggle(g)
            if open {
                async let a = answer(tools) { app(bundle, id, "Gone") }
                m.trash()
                _ = await a
            } else {
                app(bundle, id, "Gone")
                m.trash()
            }
            for _ in 0..<300 where m.moving { await pause(0.02) }
            log(exists(data + "/db") && tools.trash.pending == nil && !m.all.contains { $0.bundleId == id },
                "app installed again \(open ? "while the sheet was open" : "after the scan"): data stays, dropped from the list · \(toast(tools))")
        }
    }

    // MARK: 开机自启

    private static func startup(_ tools: ToolsModel, _ home: String, _ tag: String) async {
        await twoAgentsOneName(tools, home, tag)
        let label = "com.example.missing\(tag)", plist = home + "/Library/LaunchAgents/\(label).plist"
        let program = home + "/Applications/Missing\(tag).app/Contents/MacOS/Missing", bundle = home + "/Applications/Missing\(tag).app"
        defer { for p in [plist, bundle] { try? fm.removeItem(atPath: p) } }
        for open in [false, true] {
            try? fm.removeItem(atPath: bundle)
            agent(plist, label, program)
            let m = StartupModel(tools: tools)
            m.reload()
            for _ in 0..<200 where m.load != .ready { await pause(0.02) }
            guard let e = m.entry(plist), e.removable else { return log(false, "missing agent not listed") }
            let boots = commands("bootout", label)
            if open {
                async let a = answer(tools) { app(bundle, label, "Missing") }
                m.remove(e)
                _ = await a
            } else {
                app(bundle, label, "Missing")
                m.remove(e)
            }
            await pause(0.5)
            for _ in 0..<200 where tools.trash.busy { await pause(0.02) }
            log(exists(plist) && commands("bootout", label) == boots && tools.trash.pending == nil,
                "program is back \(open ? "while the sheet was open" : "after the page was read"): agent stays · \(toast(tools))")
        }
    }

    /// 两个文件写着同一个名字，launchd 加载的是好的那个：移走失效的那个文件，不能把好的停掉。
    private static func twoAgentsOneName(_ tools: ToolsModel, _ home: String, _ tag: String) async {
        let label = "com.example.twice\(tag)", dir = home + "/Library/LaunchAgents/"
        let good = dir + "a-\(label).plist", bad = dir + "b-\(label).plist"
        defer { for p in [good, bad] { try? fm.removeItem(atPath: p) } }
        agent(good, label, "/bin/sleep")
        agent(bad, label, home + "/Applications/Nowhere.app/Contents/MacOS/x")
        _ = await Launchctl.shared.bootstrap(label: label, plist: good)
        let m = StartupModel(tools: tools)
        m.reload()
        for _ in 0..<200 where m.load != .ready { await pause(0.02) }
        guard let e = m.entry(bad), e.removable else { return log(false, "missing twin agent not listed") }
        let boots = commands("bootout", label)
        async let a = answer(tools)
        m.remove(e)
        _ = await a
        for _ in 0..<200 where tools.trash.busy { await pause(0.02) }
        await pause(0.2)
        log(!exists(bad) && exists(good) && commands("bootout", label) == boots, "two agents with one name: the broken file goes, the good one keeps running")
        _ = await Launchctl.shared.bootout(label: label, plist: good)
        log(commands("bootout", label) == boots + 1, "the loaded one is still stopped by its own file")
    }

    // MARK: 再核对要多久

    /// 确认之后的那一遍：1 项、300 项、5000 项（一半是有 20 个文件的文件夹）。平常的清单不能让人等。
    private static func speed(_ tools: ToolsModel, _ t: String) async {
        for (n, limit) in [(1, 150.0), (300, 400.0), (5000, 3000.0)] {
            let dir = t + "/speed-\(n)"
            await Task.detached {
                for i in 0..<n {
                    if i % 2 == 1 {
                        for k in 0..<20 { write(dir + "/d\(i)/\(k)", Data()) }
                    } else { write(dir + "/f\(i)", Data(count: 1)) }
                }
            }.value
            let items = (0..<n).compactMap { cand(dir + ($0 % 2 == 1 ? "/d\($0)" : "/f\($0)")) }
            let gate = MoveGate()
            let plan = MoveGate.Plan(stages: [MoveStage(label: "", items: items)], purpose: .files, keepGroups: [])
            await gate.freeze(items)
            guard let v = try? await gate.check(plan) else { log(false, "check failed"); continue }
            var best = Double.infinity
            for _ in 0..<3 {
                if case .done(let r) = await gate.recheck(plan, allowed: Set(v.ok.keys), contents: true), r.passes.count == n { best = min(best, gate.lastMs) }
            }
            // 快慢要看电脑忙不忙：平时只打印
            log(best < limit || ProcessInfo.processInfo.environment["GLEAM_SPEED"] != "1", String(format: "recheck of %d items: %.1f ms (limit %.0f)", n, best, limit))
            try? fm.removeItem(atPath: dir)
        }
    }
}

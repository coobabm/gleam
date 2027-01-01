import Darwin
import XCTest
@testable import Gleam

/// 移到废纸篓这条路上的保护：清单只会少、动手之前再核对、记录写不进去就停、勾选会收回。
/// 引擎的回答和废纸篓都是假的，只动临时目录里自己建的文件；真引擎的那一遍在应用里自检（selftest:safety）。
@MainActor
final class SafetyTests: XCTestCase {
    /// 移动、确认会放音效：按后台测试模式跑，不出声。
    override class func setUp() { setenv("GLEAM_BACKGROUND", "1", 1) }

    private var dir = ""

    override func setUp() async throws {
        dir = ToolEnv.canonical(NSTemporaryDirectory()) + "/gleam-safety-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/bin", withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: dir) }

    // MARK: 假的引擎、废纸篓

    private struct Mover: TrashMoving {
        var bin: String
        var broken = false
        func trash(_ url: URL) throws -> URL {
            if broken { throw CocoaError(.fileWriteUnknown) }
            let to = URL(fileURLWithPath: bin).appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        func restore(_ trashed: String, to original: String) throws { try PutBack.move(trashed, to: original) }
    }

    /// 每问一次记一笔；refuse：第几次起拒绝哪些。
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [TrashCheckRequest] = []
        var refuse: (Int, String) -> String? = { _, _ in nil }
        var fail: (Int) -> Bool = { _ in false }
        var requests: [TrashCheckRequest] { lock.lock(); defer { lock.unlock() }; return asked }

        func check(_ r: TrashCheckRequest) throws -> TrashCheckResult {
            lock.lock()
            asked.append(r)
            let n = asked.count
            lock.unlock()
            if fail(n) { throw CocoaError(.fileReadUnknown) }
            var ok: [TrashCheckResult.OK] = [], no: [TrashCheckResult.Refused] = []
            for i in r.items {
                if let code = refuse(n, i.path) { no.append(.init(path: i.path, code: code, reason: "说明 \(code)")); continue }
                var st = stat()
                guard lstat(i.path, &st) == 0 else { no.append(.init(path: i.path, code: "missing", reason: "不在了")); continue }
                // 真的引擎对普通文件也比大小和修改时间
                if let len = i.len, let m = i.mtime, len != Int64(st.st_size) || m != Int64(st.st_mtimespec.tv_sec) {
                    no.append(.init(path: i.path, code: "changed", reason: "内容变了")); continue
                }
                ok.append(.init(path: i.path, dev: Int64(st.st_dev), ino: UInt64(st.st_ino), isDir: st.st_mode & S_IFMT == S_IFDIR, warn: []))
            }
            return TrashCheckResult(ok: ok, refused: no, covered: [])
        }
    }

    private let engine = Engine()

    private func service(broken: Bool = false, touched: @escaping @Sendable ([String]) async -> Set<String> = { _ in [] }) -> TrashService {
        let e = engine
        let gate = MoveGate(checker: { try e.check($0) }, toucher: { dirs, _, _ in
            let hit = await touched(dirs)
            return dirs.map { d in
                Measured(path: d, bytes: 10, files: 1, denied: 0, missing: false, newestMtime: 0, touched: hit.contains(d) ? 1 : 0, partial: false)
            }
        })
        return TrashService(mover: Mover(bin: dir + "/bin", broken: broken), gate: gate)
    }

    private func file(_ name: String, _ text: String = "x") -> RemovalCandidate {
        let p = dir + "/" + name
        try? FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: p, contents: Data(text.utf8))
        return RemovalCandidate.current(path: p, bytes: 1, page: .bulky)!
    }

    private func folder(_ name: String) -> RemovalCandidate {
        _ = file(name + "/in.txt")
        return RemovalCandidate.current(path: dir + "/" + name, bytes: 1, page: .bulky)!
    }

    private func exists(_ c: RemovalCandidate) -> Bool { FileManager.default.fileExists(atPath: c.path) }

    /// 等表单出现（touched：等再问一次的那一张），做点什么，再点确认。
    private func confirm(_ s: TrashService, again: Bool = false, before: () -> Void = {}) async {
        for _ in 0..<400 where s.pending == nil || (again && s.pending?.touched.isEmpty != false) { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(s.pending, "表单没有出现")
        before()
        s.confirm()
    }

    // MARK: 清单只会少

    func testGateNeverAddsAndNeedsAnAnswerForEveryItem() async throws {
        let a = file("a"), b = file("b"), other = file("other")
        let gate = MoveGate(checker: { r in
            // 引擎多说了一个没问过的，少答了 b
            var st = stat()
            lstat(other.path, &st)
            return TrashCheckResult(ok: [.init(path: r.items[0].path, dev: a.dev, ino: a.ino, isDir: false, warn: []),
                                         .init(path: other.path, dev: Int64(st.st_dev), ino: UInt64(st.st_ino), isDir: false, warn: [])],
                                    refused: [], covered: [])
        }, toucher: { _, _, _ in [] })
        await gate.freeze([a, b])
        let v = try await gate.check(.init(stages: [MoveStage(label: "", items: [a, b])], purpose: .files, keepGroups: []))
        XCTAssertEqual(Set(v.passes.keys), [a.path])
        XCTAssertEqual(v.refused.map(\.code), ["unanswered"])
        XCTAssertEqual(v.refused.map(\.path), [b.path])
    }

    func testNothingMovesWithoutAPass() {
        let a = file("a")
        guard case .failure(let f) = TrashService.moveOne(a, pass: nil, mover: Mover(bin: dir + "/bin"), purpose: .files) else {
            return XCTFail("没有核对过也移走了")
        }
        XCTAssertEqual(f.code, "unchecked")
        XCTAssertTrue(exists(a))
    }

    func testPassExpiresAndSeesChanges() async throws {
        let a = file("a")
        let gate = MoveGate(checker: { [engine] in try engine.check($0) }, toucher: { _, _, _ in [] })
        await gate.freeze([a])
        let pass = try await gate.check(.init(stages: [MoveStage(label: "", items: [a])], purpose: .files, keepGroups: [])).passes[a.path]!
        var st = stat()
        lstat(a.path, &st)
        XCTAssertNil(pass.problem(path: a.path, st))
        XCTAssertEqual(pass.problem(path: a.path, st, now: pass.issued + MovePass.lifetime + 1)?.code, "expired")
        XCTAssertEqual(pass.problem(path: a.path + "2", st)?.code, "changed")
        FileManager.default.createFile(atPath: a.path, contents: Data("longer".utf8))
        lstat(a.path, &st)
        XCTAssertEqual(pass.problem(path: a.path, st)?.code, "changed")
    }

    // MARK: 确认之后再核对

    func testEngineIsAskedAgainAfterConfirm() async {
        let s = service(), a = file("a"), b = file("b")
        engine.refuse = { n, p in n >= 2 && p == b.path ? "running" : nil }
        async let r = s.requestMove([a, b], purpose: .files)
        await confirm(s)
        let o = await r
        XCTAssertEqual(o?.moved.map(\.path), [a.path])
        XCTAssertEqual(o?.failed.map(\.code), ["running"], "确认之后才开起来的，要说明原因")
        XCTAssertTrue(exists(b))
        XCTAssertGreaterThanOrEqual(engine.requests.count, 2)
    }

    func testFileEditedInPlaceWhileTheSheetIsOpen() async {
        let s = service(), a = file("a")
        async let r = s.requestMove([a], purpose: .files)
        await confirm(s) { FileHandle(forWritingAtPath: a.path)!.seekToEndOfFile(); try? "xy".write(toFile: a.path, atomically: false, encoding: .utf8) }
        let o = await r
        XCTAssertEqual(o?.failed.map(\.code), ["changed"])
        XCTAssertTrue(exists(a))
    }

    func testChangedFolderIsAskedOnceMoreAndOnlyOnce() async {
        let d = folder("d"), a = file("a"), b = file("b")
        let s = service(touched: { _ in [d.path] })
        // b 在第一次确认之后被拦下：再问的那张表单里没有它，后来核对又通过了也不能混进来
        engine.refuse = { n, p in n == 2 && p == b.path ? "in_use" : nil }
        async let r = s.requestMove([a, b, d], purpose: .files)
        await confirm(s)
        await confirm(s, again: true) {
            XCTAssertEqual(s.pending?.touched, [d.path])
            XCTAssertEqual(s.pending?.items.map(\.id), [d.path, a.path], "有改动的排在前面，被拦下的不再列")
            XCTAssertEqual(s.pending?.items.first?.warn, [TrashWarning.touched])
        }
        let o = await r
        XCTAssertEqual(Set(o?.moved.map(\.path) ?? []), [a.path, d.path], "说过一次、用户还是要移的就移，不会没完没了地问")
        XCTAssertTrue(exists(b))
    }

    func testCancelAtTheSecondQuestionMovesNothing() async {
        let d = folder("d")
        let s = service(touched: { _ in [d.path] })
        async let r = s.requestMove([d], purpose: .files)
        await confirm(s)
        for _ in 0..<400 where s.pending?.touched.isEmpty != false { try? await Task.sleep(for: .milliseconds(5)) }
        s.cancel()
        let o = await r
        XCTAssertNil(o)
        XCTAssertTrue(exists(d))
    }

    func testEngineErrorAfterConfirmMovesNothing() async {
        let s = service(), a = file("a")
        engine.fail = { $0 >= 2 }
        async let r = s.requestMove([a], purpose: .files)
        await confirm(s)
        let o = await r
        XCTAssertNil(o)
        XCTAssertTrue(exists(a))
    }

    func testSlowCheckShowsAndCanBeStopped() async {
        let d = folder("d")
        let s = service(touched: { _ in try? await Task.sleep(for: .seconds(1.2)); return [] })
        async let r = s.requestMove([d], purpose: .files)
        await confirm(s)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(s.gate.checking, "不到 0.4 秒不闪出来")
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(s.gate.checking?.count, 1)
        s.cancel()
        let o = await r
        XCTAssertNil(o)
        XCTAssertNil(s.gate.checking)
        XCTAssertTrue(exists(d))
    }

    // MARK: 分阶段

    func testLaterStagesAreCheckedAgainAndPagesHaveTheirSay() async {
        let s = service(), body = file("app"), data = file("data"), more = file("more")
        // 1 打开时，2 确认之后，3 第二段动手前：这时 data 有程序在用了
        engine.refuse = { n, p in n == 3 && p == data.path ? "in_use" : nil }
        var asked: [[String]] = []
        async let r = s.requestStagedMove([MoveStage(label: "本体", items: [body], abortOnFailure: true), MoveStage(label: "残留", items: [data, more])],
                                          purpose: .files, revalidate: { items in
            asked.append(items.map(\.path))
            return asked.count == 2 ? [more.path: "它又装回来了"] : [:]
        })
        await confirm(s)
        let o = await r
        XCTAssertEqual(o?.moved.map(\.path), [body.path])
        XCTAssertEqual(asked, [[body.path, data.path, more.path], [data.path, more.path]], "确认之后问全部，后面的每一段再问那一段")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: (o?.failed ?? []).map { ($0.candidate.path, $0.code) }), [data.path: "in_use", more.path: "revalidate"])
        XCTAssertTrue(exists(data) && exists(more))
    }

    func testAbortStageStopsEverything() async {
        let s = service(), body = file("app"), data = file("data")
        engine.refuse = { n, p in n >= 2 && p == body.path ? "running" : nil }
        async let r = s.requestStagedMove([MoveStage(label: "本体", items: [body], abortOnFailure: true), MoveStage(label: "残留", items: [data])], purpose: .files)
        await confirm(s)
        let o = await r
        XCTAssertNil(o)
        XCTAssertTrue(exists(body) && exists(data))
    }

    /// 核对都过了，移的那一刻应用本体没移成（系统权限挡住了）：残留一项都不碰。
    func testAbortStageThatFailsToMoveLeavesTheRest() async {
        let s = service(broken: true), body = file("app"), data = file("data")
        async let r = s.requestStagedMove([MoveStage(label: "本体", items: [body], abortOnFailure: true), MoveStage(label: "残留", items: [data])], purpose: .files)
        await confirm(s)
        let o = await r
        XCTAssertEqual(o?.failed.map(\.candidate.path), [body.path])
        XCTAssertEqual(o?.untouched.map(\.path), [data.path])
        XCTAssertEqual(o?.moved.count, 0)
    }

    private actor Counter { var run = 0, revert = 0; func ran() { run += 1 }; func reverted() { revert += 1 } }

    /// 启动项只有在它的 plist 马上就要移的时候才停；没移成就重新加载。
    func testAgentsAreStoppedOnlyForItemsThatMove() async {
        for (broken, refused, ran, reverted) in [(false, true, 0, 0), (true, false, 1, 1), (false, false, 1, 0)] {
            let s = service(broken: broken), p = file("agent.plist"), other = file("other"), n = Counter()
            engine.refuse = { _, path in refused && path == p.path ? "locked" : nil }
            let stop = PreAction(title: "停", path: p.path, run: {
                await n.ran()
                return PreActionResult(ok: true, agent: .init(agentLabel: "a.b.c", plist: p.path, wasLoaded: true))
            }, revert: { await n.reverted(); return true })
            async let r = s.requestStagedMove([MoveStage(label: "启动项", items: [p, other], before: [stop])], purpose: .files)
            await confirm(s) { XCTAssertEqual(s.pending?.sections.first?.before, refused ? [] : ["停"], "不会停的不写在表单上") }
            _ = await r
            let (a, b) = await (n.run, n.revert)
            XCTAssertEqual([a, b], [ran, reverted], "broken=\(broken) refused=\(refused)")
            try? FileManager.default.removeItem(atPath: dir + "/bin")
            try? FileManager.default.createDirectory(atPath: dir + "/bin", withIntermediateDirectories: true)
        }
    }

    // MARK: 移走记录

    func testNothingMovesWhenTheJournalCannotBeWritten() async {
        let s = service(), a = file("a"), b = file("b"), c = file("c")
        s.onBegin = { _, _ in false }
        async let r = s.requestMove([a], purpose: .files)
        await confirm(s)
        let o = await r
        XCTAssertNil(o)
        XCTAssertTrue(exists(a))
        // 移到一半写不进去了：已经移走的照样交出来（这次运行里还能撤销），剩下的一项都不碰
        s.onBegin = { _, items in items.count == 3 }
        s.onEntries = { _ in false }
        async let r2 = s.requestMove([a, b, c], purpose: .files)
        await confirm(s)
        let o2 = await r2
        XCTAssertEqual(o2?.moved.count, 1)
        XCTAssertEqual(o2?.untouched.count, 2)
        XCTAssertTrue(exists(b) && exists(c))
    }

    private func entry(_ i: Int, at: Double, batch: String = "b") -> JournalEntry {
        JournalEntry(batch: batch, original: "/h/\(i)", trashed: dir + "/bin/\(i)", bytes: 1, at: at, purpose: .files, page: "bulky", parentDev: 1, parentIno: 2, dev: 1, ino: UInt64(i + 10))
    }

    func testJournalNeverDropsWhatIsStillInTheTrash() {
        let now = Date().timeIntervalSince1970
        let all = (0..<5060).map { entry($0, at: now) }
        XCTAssertEqual(TrashJournal.trimmed(all, max: 5000) { _ in false }.count, 5060, "还能放回的再多也留着")
        let some = TrashJournal.trimmed(all, max: 5000) { $0.ino! < 100 }
        XCTAssertEqual(some.count, 5000)
        XCTAssertEqual(some.first?.ino, 70, "可以丢的里面，先丢最早的")
    }

    func testJournalSurvivesHalfALineAndSaysSo() throws {
        let now = Date().timeIntervalSince1970
        let url = URL(fileURLWithPath: dir + "/journal.jsonl")
        for i in 0..<3 { FileManager.default.createFile(atPath: dir + "/bin/\(i)", contents: nil) }
        XCTAssertNil(TrashJournal.read(url).distrust, "从来没移过东西，不用怀疑")
        let lines = try [0, 1].map { try ToolJSON.encoder.encode(entry($0, at: now)) }
        XCTAssertTrue(JournalFile.add(lines, to: url))
        XCTAssertNil(TrashJournal.read(url).distrust)
        // 断电：最后一行只写了一半，下一条不能被它搭进去
        var half = try Data(contentsOf: url)
        half.append(Data(#"{"batch":"b","orig"#.utf8))
        try half.write(to: url)
        XCTAssertTrue(JournalFile.add([try ToolJSON.encoder.encode(entry(2, at: now))], to: url))
        let f = TrashJournal.read(url)
        XCTAssertEqual(f.entries.map(\.ino), [10, 11, 12])
        XCTAssertNotNil(f.distrust, "中间少了一条，说不清是哪一个：智能清理先不预先勾")
        XCTAssertTrue(f.rewrite)
        TrashJournal.rewrite(url, f)
        XCTAssertNotNil(TrashJournal.read(url).distrust, "重写之后还记得坏过")
        XCTAssertEqual(TrashJournal.read(url).entries.count, 3)
        // 读得到、写不进去；读都读不到
        chmod(url.path, 0o444)
        XCTAssertFalse(JournalFile.add(lines, to: url))
        XCTAssertNotNil(TrashJournal.read(url).distrust)
        chmod(url.path, 0)
        XCTAssertNotNil(TrashJournal.read(url).distrust)
    }

    /// 动手之前写的那一行：崩溃之后，说得清是哪几个文件，就不用整类都不勾。
    func testJournalRemembersAnUnfinishedBatch() throws {
        let url = URL(fileURLWithPath: dir + "/journal.jsonl")
        let begin = JournalBegin(begin: "b", at: Date().timeIntervalSince1970, items: [.init(path: "/h/0", dev: 1, ino: 10), .init(path: "/h/1", dev: 1, ino: 11)])
        XCTAssertTrue(JournalFile.add([try ToolJSON.encoder.encode(begin), try ToolJSON.encoder.encode(entry(0, at: begin.at))], to: url, sync: true))
        var data = try Data(contentsOf: url)
        data.append(Data(#"{"batch":"b","#.utf8))
        try data.write(to: url)
        let f = TrashJournal.read(url)
        XCTAssertEqual(f.begun.map(\.begin), ["b"])
        XCTAssertNil(f.distrust, "半行就是没记完的那一批，begin 里有它")
    }

    // MARK: 放回

    func testUndoNeedsTheIdentityAndReportsAgents() async throws {
        let undo = UndoCenter(mover: Mover(bin: dir + "/bin"))
        let a = file("a")
        var parent = stat()
        lstat(dir, &parent)
        func moved(ino: UInt64?) -> JournalEntry {
            JournalEntry(batch: "b", original: a.path, trashed: dir + "/bin/a", bytes: 1, at: 0, purpose: .agents, page: "apps",
                         parentDev: Int64(parent.st_dev), parentIno: UInt64(parent.st_ino), dev: a.dev, ino: ino,
                         extra: .init(agentLabel: "com.example.x", plist: a.path, wasLoaded: true))
        }
        try FileManager.default.moveItem(atPath: a.path, toPath: dir + "/bin/a")
        for bad in [nil, 0, a.ino + 1] as [UInt64?] {
            let r = await undo.restore([moved(ino: bad)])
            XCTAssertEqual(r.failed.first?.1, bad == a.ino + 1 ? .changed : .unknown, "认不准是不是当时那一个，不能放回")
            XCTAssertFalse(exists(a))
        }
        undo.agentRestorer = { _, _ in false }
        let r = await undo.restore([moved(ino: a.ino)])
        XCTAssertTrue(r.failed.isEmpty && exists(a))
        XCTAssertEqual(r.agentsDown, ["com.example.x"])
        undo.report(r)
        XCTAssertEqual(undo.toast?.kind, .warning)
        XCTAssertTrue(undo.toast?.detail?.contains("com.example.x") == true, "后台项没起来要说出来")
    }

    // MARK: 应用的残留

    private func leftover(_ name: String, kind: String = "container", preselect: Bool = true, note: String? = nil) -> Leftover {
        Leftover(path: ToolEnv.home + "/Library/" + name, kind: kind, match: "exact", confidence: "high", preselect: preselect, bytes: 1, files: 1,
                 mtime: 0, dev: 1, ino: 1, note: note)
    }

    func testTicksAreWithdrawnWhenTheReasonIsGone() {
        let app = InstalledApp(path: "/x/Demo.app", bundleID: "com.example.Demo", name: "Demo", matchNames: [], version: "", dev: 1, ino: 1,
                               modified: Date(), movable: true)
        let e = ListedApp(app)
        let c = leftover("Containers/a"), p = leftover("Preferences/a.plist", kind: "prefs"), s = leftover("Caches/a", kind: "cache", preselect: false, note: "shared_with:com.other")
        e.apply(AppLeftovers(bundleId: app.bundleID, items: [c, p, s], readonly: []))
        XCTAssertEqual(e.checked, [c.path, p.path])
        XCTAssertEqual(e.resetChecked, [p.path])
        // 用户看着「和别的应用共用」的提醒自己勾上，又去掉了偏好设置
        e.toggle(s.path, reset: false)
        e.toggle(p.path, reset: false)
        // 容器里存进了文稿
        let docs = leftover("Containers/a", preselect: false, note: "has_documents")
        e.apply(AppLeftovers(bundleId: app.bundleID, items: [docs, p, s], readonly: []))
        XCTAssertEqual(e.checked, [s.path], "容器收回来，用户看着提醒勾的还在，用户去掉的不会又勾上")
        XCTAssertEqual(e.takeWithdrawn().map(\.note), ["has_documents"])
        XCTAssertTrue(e.takeWithdrawn().isEmpty, "只说一次")
        // 看过提醒再勾上：算数。提醒又变了：再收回
        e.toggle(docs.path, reset: false)
        e.apply(AppLeftovers(bundleId: app.bundleID, items: [docs, p, s], readonly: []))
        XCTAssertTrue(e.checked.contains(docs.path))
        e.apply(AppLeftovers(bundleId: app.bundleID, items: [leftover("Containers/a", preselect: false, note: "has_secrets"), p, s], readonly: []))
        XCTAssertFalse(e.checked.contains(docs.path))
        // 文稿没了、引擎又建议勾：已经在列表里的不替用户勾上
        e.apply(AppLeftovers(bundleId: app.bundleID, items: [c, p, s], readonly: []))
        XCTAssertEqual(e.checked, [s.path])
    }

    // MARK: 从列出来到打开表单之间变了的

    /// 列出来之后改过的文件：用户看到的不是现在的内容，不移。
    func testFileEditedAfterItWasListedStays() async {
        let s = service()
        let first = file("a"), second = file("b")
        try? await Task.sleep(for: .milliseconds(10))
        let at = MoveGate.nowNs(), a = listed(first, at), b = listed(second, at)
        try? await Task.sleep(for: .milliseconds(10))
        FileManager.default.createFile(atPath: a.path, contents: Data("新的一段".utf8))
        async let o = s.requestMove([a, b], purpose: .files)
        await confirm(s) { XCTAssertEqual(s.pending?.refused.map(\.path), [a.path]) }
        let out = await o
        XCTAssertEqual(out?.moved.map(\.path), [b.path])
        XCTAssertTrue(exists(a))
    }

    /// 列出来之后里面又有改动的文件夹：表单上就标出来；点得快、还没看完的，动手之前也会再问一次。
    func testFolderEditedAfterItWasListedIsMarked() async {
        let d = listed(folder("d"), 5)
        let since = Since()
        let e = engine
        let gate = MoveGate(checker: { try e.check($0) }, toucher: { dirs, at, _ in
            since.add(at)
            // 改动发生在列出来之后、定格之前
            return dirs.map { Measured(path: $0, bytes: 10, files: 1, denied: 0, missing: false, newestMtime: 0, touched: at == 5 ? 1 : 0, partial: false) }
        })
        let s = TrashService(mover: Mover(bin: dir + "/bin"), gate: gate)
        async let o = s.requestMove([d], purpose: .files)
        for _ in 0..<400 where s.pending?.items.first?.warn.contains(TrashWarning.edited) != true { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(s.pending?.remarks.map(\.symbol), [TrashWarning.symbol(TrashWarning.edited)])
        s.confirm()
        let out = await o
        XCTAssertEqual(out?.moved.count, 1, "已经写在表单上了，不再问第二遍")
        XCTAssertEqual(since.all.first, 5)
        XCTAssertTrue(since.all.last! > 5, "动手之前看的是定格以后")

        let f = listed(folder("f"), 5)
        async let o2 = s.requestMove([f], purpose: .files)
        for _ in 0..<400 where s.pending == nil { await Task.yield() }
        s.confirm() // 不等它看完
        await confirm(s, again: s.pending?.items.first?.warn.contains(TrashWarning.edited) != true)
        _ = await o2
        XCTAssertFalse(exists(f))
    }

    private func listed(_ c: RemovalCandidate, _ at: Int64) -> RemovalCandidate {
        var c = c
        c.asOf = at
        return c
    }

    private final class Since: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int64] = []
        func add(_ x: Int64) { lock.lock(); list.append(x); lock.unlock() }
        var all: [Int64] { lock.lock(); defer { lock.unlock() }; return list }
    }

    /// 我们自己刚从里面移走了一样：不算「里面又有改动」。别人后来又动过的照算。
    func testOurOwnMovesAreNotChanges() async {
        let d = listed(folder("d"), 5)
        let plan = MoveGate.Plan(stages: [MoveStage(label: "", items: [d])], purpose: .files, keepGroups: [])
        let e = engine, path = d.path
        let gate = MoveGate(checker: { try e.check($0) }, toucher: { dirs, _, _ in
            dirs.map { Measured(path: $0, bytes: 10, files: 1, denied: 0, missing: false, newestMtime: 0, touched: 1, partial: false) }
        })
        await gate.freeze([d])
        gate.weTouched([path])
        let quiet = await gate.edited(plan, allowed: [path], job: 0)
        XCTAssertEqual(quiet, [])
        try? await Task.sleep(for: .milliseconds(10))
        _ = file("d/new.txt")
        let loud = await gate.edited(plan, allowed: [path], job: 0)
        XCTAssertEqual(loud, [path])
    }

    /// 埋得很深的照片图库：引擎核对时没翻到，动手之前整个走一遍时发现了，不移。
    func testLibraryFoundWhileMeasuringStopsTheFolder() async {
        let d = folder("d"), other = folder("other"), path = d.path, e = engine
        let gate = MoveGate(checker: { try e.check($0) }, toucher: { dirs, _, _ in
            dirs.map {
                Measured(path: $0, bytes: 10, files: 1, denied: 0, missing: false, newestMtime: 0, touched: 0,
                         library: $0 == path ? path + "/a/b/家庭.photoslibrary" : nil, partial: false)
            }
        })
        let s = TrashService(mover: Mover(bin: dir + "/bin"), gate: gate)
        async let o = s.requestMove([d, other], purpose: .files)
        await confirm(s)
        let out = await o
        XCTAssertEqual(out?.moved.map(\.path), [other.path])
        XCTAssertTrue(out?.failed.first?.reason.contains("家庭.photoslibrary") == true)
        XCTAssertTrue(exists(d))
    }

    /// 建议移走压缩包是因为已经解压过：移之前解压出来的文件夹没了，压缩包就是唯一的一份。
    func testArchiveStaysWhenItsFolderIsGone() async throws {
        let zip = try pack("合同", ["a.pdf": "甲方", "附件/b.txt": "乙方"])
        let s = service()
        async let o = s.requestMove([zip], purpose: .files)
        await confirm(s) { try? FileManager.default.removeItem(atPath: self.dir + "/合同") }
        let out = await o
        XCTAssertEqual(out?.moved.count, 0)
        XCTAssertTrue(exists(zip))
        // 打开表单之前就没了：连表单都不弹
        let again = await s.requestMove([zip], purpose: .files)
        XCTAssertNil(again)
        XCTAssertNil(s.pending)
    }

    /// 两份都在清单上是用户自己选的：照移，但表单上写出来。
    func testArchiveAndFolderTogetherIsSpelledOut() async throws {
        let zip = try pack("合同", ["a.pdf": "甲方"])
        let d = RemovalCandidate.current(path: dir + "/合同", bytes: 1, page: .bulky)!
        let s = service()
        async let o = s.requestMove([zip, d], purpose: .files)
        await confirm(s) { XCTAssertTrue(s.pending?.remarks.first?.text.contains("两份会一起移走") == true) }
        let out = await o
        XCTAssertEqual(out?.moved.count, 2)
    }

    /// 建 `name/` 和它的压缩包 `name.zip`，返回压缩包。
    private func pack(_ name: String, _ files: [String: String], tool: [String] = ["/usr/bin/ditto", "-c", "-k", "--keepParent"]) throws -> RemovalCandidate {
        for (n, text) in files { _ = file(name + "/" + n, text) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool[0])
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        p.arguments = Array(tool.dropFirst()) + (tool[0].hasSuffix("zip") ? [name + ".zip", name] : [name, name + ".zip"])
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        var c = RemovalCandidate.current(path: dir + "/" + name + ".zip", bytes: 1, page: .bulky)!
        c.unpackedTo = dir + "/" + name
        return c
    }

    func testZipIsComparedFileByFile() throws {
        let zip = try pack("照片", ["1.jpg": "一一一", "子/2.jpg": "二二", "空.txt": ""])
        let folder = dir + "/照片"
        XCTAssertEqual(ZipPeek.entries(zip.path)?.map(\.size).sorted(), [0, 6, 9])
        XCTAssertTrue(ZipPeek.unpacked(zip.path, into: folder))
        FileManager.default.createFile(atPath: folder + "/多出来的.txt", contents: Data("x".utf8))
        XCTAssertTrue(ZipPeek.unpacked(zip.path, into: folder), "文件夹里多了别的没关系")
        FileManager.default.createFile(atPath: folder + "/子/2.jpg", contents: Data("改过了的".utf8))
        XCTAssertFalse(ZipPeek.unpacked(zip.path, into: folder), "大小不一样")
        _ = file("照片/子/2.jpg", "二二")
        XCTAssertTrue(ZipPeek.unpacked(zip.path, into: folder))
        try FileManager.default.removeItem(atPath: folder + "/1.jpg")
        XCTAssertFalse(ZipPeek.unpacked(zip.path, into: folder), "少了一个")
        // 解压时直接散在文件夹里的（压缩包里没有最外层那个文件夹）；强制写成 ZIP64 的
        let big = try pack("大", ["x/1.txt": "1", "2.txt": "22"], tool: ["/usr/bin/zip", "-q", "-r", "-fz"])
        XCTAssertTrue(ZipPeek.unpacked(big.path, into: dir + "/大"))
        XCTAssertFalse(ZipPeek.unpacked(big.path, into: dir + "/bin"))
        // 读不懂的、不是压缩包的，都说不准
        let junk = file("坏.zip", String(repeating: "坏", count: 5000))
        XCTAssertNil(ZipPeek.entries(junk.path))
        XCTAssertFalse(ZipPeek.unpacked(junk.path, into: folder))
        let data = try Data(contentsOf: URL(fileURLWithPath: zip.path))
        FileManager.default.createFile(atPath: junk.path, contents: data.prefix(data.count / 2))
        XCTAssertNil(ZipPeek.entries(junk.path), "没下完的压缩包")
    }

    // MARK: 放回原处

    /// 放回去以后名字的每个字节都和原来一样（FileManager 会把合成的字拆开写），原处有了同名的不覆盖。
    func testPutBackKeepsTheExactName() throws {
        let name = "가나다 が é.txt".precomposedStringWithCanonicalMapping
        let a = dir + "/회의록.txt".precomposedStringWithCanonicalMapping, sub = dir + "/" + name
        for (from, to) in [(file("bin1").path, a), (file("bin2").path, sub)] {
            try PutBack.move(from, to: to)
            let names = try rawNames(dir)
            XCTAssertTrue(names.contains(Array((to as NSString).lastPathComponent.utf8)), to)
        }
        let taken = file("占着", "别的"), moved = file("bin3", "原来的")
        XCTAssertThrowsError(try PutBack.move(moved.path, to: taken.path))
        XCTAssertEqual(try String(contentsOfFile: taken.path, encoding: .utf8), "别的")
        XCTAssertTrue(exists(moved))
    }

    private func rawNames(_ dir: String) throws -> [[UInt8]] {
        let d = try XCTUnwrap(opendir(dir))
        defer { closedir(d) }
        var out: [[UInt8]] = []
        while let e = readdir(d) {
            let n = Int(e.pointee.d_namlen)
            out.append(withUnsafeBytes(of: e.pointee.d_name) { Array($0.prefix(n)) })
        }
        return out
    }

    // MARK: 同名的启动项

    func testParsesWhichFileAServiceCameFrom() {
        XCTAssertEqual(Launchctl.parsePath("gui/501/com.x = {\n\tactive count = 1\n\tpath = /Library/LaunchAgents/com.x.plist\n\ttype = LaunchAgent\n}"),
                       "/Library/LaunchAgents/com.x.plist")
        XCTAssertNil(Launchctl.parsePath("gui/501/com.x = {\n\tpath = (submitted by x.1)\n}"))
    }

    // MARK: 下载角落

    func testAppsInDownloadsAreNotInstallers() {
        let day: Int64 = 86_400, now: Int64 = 1_800_000_000
        func item(_ name: String, added: Int64, used: Int64? = nil, installed: Bool = false, dir: Bool = true) -> DownloadItem {
            var i = DownloadItem(path: "/d/" + name, name: name, isDir: dir, bytes: 1, measured: true, added: now - added * day, mtime: now - added * day,
                                 lastUsed: used.map { now - $0 * day } ?? 0, links: 1, dev: 1, ino: 1)
            i.installedElsewhere = installed
            i.source = "example.com"
            i.classify(dirs: [:], installed: InstalledNames(names: ["Figma"]), now: now)
            return i
        }
        let portable = item("VPN.app", added: 60, used: 0)
        XCTAssertNil(portable.group, "天天从下载文件夹里打开的应用不是安装包")
        XCTAssertFalse(portable.suggested)
        let forgotten = item("VPN.app", added: 400, used: 200)
        XCTAssertEqual(forgotten.group, .stale)
        XCTAssertFalse(forgotten.suggested, "用过的应用不替用户勾")
        XCTAssertTrue(item("VPN.app", added: 200).suggested, "放了半年从没打开过")
        XCTAssertFalse(item("VPN.app", added: 100).suggested)
        let copy = item("VPN.app", added: 60, installed: true)
        XCTAssertEqual(copy.group, .installer)
        XCTAssertTrue(copy.suggested && copy.hint != nil)
        XCTAssertNil(item("VPN.app", added: 60, used: 3, installed: true).group, "两份都有、但最近用的就是这一份")
        // 真正的安装包：看多久没动过，不只看哪天放进来
        XCTAssertTrue(item("Tool.dmg", added: 40, dir: false).suggested)
        XCTAssertFalse(item("Tool.dmg", added: 40, used: 2, dir: false).suggested, "前天刚打开过")
        XCTAssertFalse(item("Figma-2.dmg", added: 0, dir: false).suggested, "刚下好的新版本还没装")
        XCTAssertTrue(item("Figma-2.dmg", added: 2, dir: false).suggested)
    }
}

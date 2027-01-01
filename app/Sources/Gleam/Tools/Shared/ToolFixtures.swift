import AppKit
import Foundation

// gleam_tools.h 各调用的 JSON 样例：既是 Swift 解码结构体（ToolModels.swift）的契约，
// 也可以复制成文件给假引擎用（GLEAM_TOOLS_FIXTURES=<目录>，文件名 `<调用名>.json`，见 FakeToolEngine.swift）。
// 设 GLEAM_TOOLS_SELFTEST=1 启动时，会在后台把每个样例解码一遍，结果打印到标准错误（`selftest ok index_build` 等）。
// 字段名和形状照 core/include/gleam_tools.h；Rust 的输出应能被同样的结构体解码。

enum ToolFixtures {
    static let indexBuild = #"""
    {"handle": 1125899906842625, "root": "/Users/demo", "bytes": 412000000000, "files": 2013311, "dirs": 210554,
     "nodes": 812004, "denied": 12, "locked": [{"path": "/Users/demo/Library/Containers/com.example.Mail", "reason": "tcc"}],
     "dataless": 31, "mounts": 1, "truncated": false, "memory_bytes": 61234567, "elapsed_ms": 5230, "cancelled": false,
     "partial": false, "floor": 1048576, "volume_total": 994662584320, "volume_free": 36000000000}
    """#

    static let indexProgress = #"""
    {"type": "index_progress", "files": 120034, "dirs": 9102, "bytes": 81234567890, "denied": 2,
     "path": "/Users/demo/Library/Developer/Xcode/DerivedData",
     "stage": "walk",
     "top": [{"name": "Library", "bytes": 61234567890, "files": 90000, "kind": "dir", "done": false,
              "kids": [{"name": "Developer", "bytes": 41234567890, "files": 80000, "done": false}]},
             {"name": "Movies", "bytes": 20000000000, "files": 412, "kind": "dir", "done": true}]}
    """#

    static let indexTopDone = #"""
    {"type": "index_top_done", "name": "Movies", "bytes": 20000000000, "files": 412}
    """#

    static let queryInfo = #"""
    {"items": [{"id": 7, "path": "/Users/demo/Movies/trip.mov", "bytes": 4294967296, "files": 1, "kind": 1, "flags": 0,
                "mtime": 1700000000, "dev": 16777232, "ino": 1234567, "len": 4294000000, "added": 1700000100},
               {"id": 3, "path": "/Users/demo/Library", "bytes": 61234567890, "files": 1801233, "kind": 0, "flags": 1056,
                "mtime": 1766000000, "dev": 16777232, "ino": 2345}]}
    """#

    static let queryPaths = #"{"paths": ["/Users/demo/Movies/trip.mov", "/Users/demo/Library"]}"#

    static let queryFind = #"""
    [{"id": 7, "path": "/Users/demo/Movies/trip.mov", "bytes": 4294967296, "kind": 1}]
    """#

    static let queryFiles = #"""
    {"generation": 3, "matched": 2, "matched_bytes": 6442450944, "truncated": false,
     "by_kind": {"video": [1, 4294967296], "installer": [1, 2147483648]},
     "items": [{"id": 7, "path": "/Users/demo/Movies/trip.mov", "bytes": 4294967296, "len": 4294000000, "mtime": 1700000000,
                "added": 1700000100, "last_used": 1712000000, "activity": 1712000000, "actionable": true, "kind": "video",
                "flags": 0, "dev": 16777232, "ino": 1234567},
               {"id": 9, "path": "/Users/demo/Downloads/Xcode.xip", "bytes": 2147483648, "len": 2147000000, "mtime": 1690000000,
                "added": 1690000000, "last_used": null, "activity": 1690000000, "kind": "installer", "flags": 0, "dev": 16777232, "ino": 7654321}]}
    """#

    static let queryRelocate = #"{"root_bytes": 412000000000, "trash_bytes": 4294967296, "generation": 4, "unsure": false}"#
    static let queryStats = #"{"nodes": 812004, "memory_bytes": 61234567, "generation": 4, "truncated": false}"#

    static let measure = #"""
    {"items": [{"path": "/Users/demo/Downloads/foo", "bytes": 12345678, "files": 120, "dirs": 9, "denied": 0, "missing": false,
                "dataless": 0, "newest_mtime": 1700000000, "logical": 12000000}],
     "bytes": 12345678, "files": 120, "reclaim": {"freed_at_least": 8000000, "allocated": 12345678, "shared": 4345678, "estimated": false},
     "elapsed_ms": 3, "cancelled": false}
    """#

    static let trashCheck = #"""
    {"ok": [{"path": "/Users/demo/Movies/trip.mov", "dev": 16777232, "ino": 1234567, "is_dir": false, "warn": []},
            {"path": "/Users/demo/Library/Containers/com.example.Foo", "dev": 16777232, "ino": 555, "is_dir": true,
             "warn": ["app_data", "large_tree"]}],
     "refused": [{"path": "/Users/demo/Library/Keychains", "code": "protected", "reason": "系统或账户需要它，Gleam 不会动"}]}
    """#

    static let procs = #"""
    {"procs": [{"pid": 4242, "path": "/Applications/Foo.app/Contents/MacOS/Foo", "name": "Foo"}]}
    """#

    static let dupeProgress = #"""
    {"type": "dupe_progress", "stage": "full", "done_files": 120, "total_files": 300, "done_bytes": 1200000000,
     "total_bytes": 4000000000}
    """#

    static let dupes = #"""
    {"groups": [{"len": 1288490188, "hash": "9f2c4be01a7d33e8", "reclaimable": 2576980376,
                 "files": [{"id": 11, "path": "/Users/demo/Movies/talk.mp4", "bytes": 1288491008, "mtime": 1690000000,
                            "private_bytes": 1288491008, "clone": false, "clone_unknown": false, "keep": true,
                            "dev": 16777232, "ino": 11},
                           {"id": 12, "path": "/Users/demo/Downloads/talk.mp4", "bytes": 1288491008, "mtime": 1700000000,
                            "private_bytes": 1288491008, "clone": false, "clone_unknown": false, "keep": false,
                            "dev": 16777232, "ino": 12},
                           {"id": 13, "path": "/Users/demo/Desktop/talk copy.mp4", "bytes": 1288491008, "mtime": 1700000500,
                            "private_bytes": 0, "clone": true, "clone_unknown": false, "keep": false,
                            "dev": 16777232, "ino": 13}]}],
     "candidates": 3120, "hashed_bytes": 5000000000, "changed_during_scan": 0, "skipped_dataless": 4,
     "elapsed_ms": 4120, "cancelled": false}
    """#

    static let leftovers = #"""
    {"apps": [{"bundle_id": "com.example.Demo",
               "items": [{"path": "/Users/demo/Library/Caches/com.example.Demo", "kind": "cache", "match": "exact",
                          "confidence": "high", "preselect": true, "bytes": 52428800, "files": 30, "mtime": 1760000000,
                          "dev": 16777232, "ino": 99},
                         {"path": "/Users/demo/Library/Application Support/Demo", "kind": "support", "match": "name",
                          "confidence": "medium", "preselect": false, "bytes": 1048576, "files": 3, "mtime": 1760000000,
                          "dev": 16777232, "ino": 98},
                         {"path": "/Users/demo/Library/Group Containers/TEAM.com.example.shared", "kind": "group_container",
                          "match": "group", "confidence": "medium", "preselect": false, "bytes": 4096, "files": 1,
                          "mtime": 1760000000, "dev": 16777232, "ino": 97, "note": "shared_with:com.example.Other"}],
               "readonly": [{"path": "/Library/LaunchDaemons/com.example.Demo.helper.plist", "reason": "admin"}]}]}
    """#

    static let orphans = #"""
    {"orphans": [{"bundle_id": "com.example.Gone", "bytes": 73400320, "mtime": 1700000000, "recent": false,
                  "items": [{"path": "/Users/demo/Library/Containers/com.example.Gone", "bytes": 73400320,
                             "kind": "container", "dev": 16777232, "ino": 123}]}]}
    """#

    /// 把每个样例按对应的结构体解码一遍，并核对几个关键字段的值（@Lenient 会把拼错的键悄悄变成 0 / "" / []，
    /// 只看「能解码」是不够的）。由 ToolsModel.attach 在设了 GLEAM_TOOLS_SELFTEST 时调用。
    static func selfTest() {
        func check<T: Decodable>(_ name: String, _ json: String, _ t: T.Type, _ ok: (T) -> Bool) {
            do {
                let v = try ToolJSON.decoder.decode(T.self, from: Data(json.utf8))
                FileHandle.standardError.write(Data("selftest \(ok(v) ? "ok" : "FAIL(values)") \(name)\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("selftest FAIL \(name): \(error)\n".utf8))
            }
        }
        check("index_build", indexBuild, IndexBuildResult.self) {
            $0.handle == 1125899906842625 && $0.memoryBytes == 61234567 && $0.elapsedMs == 5230 && $0.locked.first?.reason == "tcc"
                && !$0.partial && $0.floor == 1 << 20 && $0.volumeFree == 36000000000
        }
        check("index_progress", indexProgress, IndexProgressEvent.self) {
            $0.top.count == 2 && $0.top[1].done && $0.bytes == 81234567890 && $0.top[0].kids.first?.name == "Developer" && $0.top[1].kids.isEmpty
        }
        check("index_top_done", indexTopDone, IndexTopDoneEvent.self) { $0.name == "Movies" && $0.files == 412 }
        check("query_info", queryInfo, InfoResult.self) { $0.items.count == 2 && $0.items[0].ino == 1234567 && $0.items[1].flags.rawValue == 1056 }
        check("query_paths", queryPaths, PathsResult.self) { $0.paths.count == 2 }
        check("query_find", queryFind, [FindHit].self) { $0.first?.bytes == 4294967296 }
        check("query_files", queryFiles, FilesResult.self) {
            $0.matchedBytes == 6442450944 && $0.byKind["video"] == [1, 4294967296] && $0.items[1].kind == "installer" && $0.items[0].added == 1700000100
                && $0.items[0].shownDate.kind == .opened && $0.items[1].shownDate.kind == .modified
        }
        check("query_relocate", queryRelocate, TreeChange.self) { $0.trashBytes == 4294967296 && $0.rootBytes == 412000000000 && $0.generation == 4 && !$0.unsure }
        check("query_stats", queryStats, StatsResult.self) { $0.nodes == 812004 && $0.memoryBytes == 61234567 }
        check("measure", measure, MeasureResult.self) { $0.items.first?.files == 120 && $0.reclaim?.freedAtLeast == 8000000 && $0.items.first?.newestMtime == 1700000000 }
        check("trash_check", trashCheck, TrashCheckResult.self) {
            $0.ok.count == 2 && $0.ok[1].isDir && $0.ok[1].warn == ["app_data", "large_tree"] && $0.refused.first?.code == "protected"
        }
        check("procs", procs, ProcsResult.self) { $0.procs.first?.pid == 4242 }
        check("dupe_progress", dupeProgress, DupeProgressEvent.self) { $0.stage == "full" && $0.totalBytes == 4000000000 }
        check("dupes", dupes, DupesResult.self) {
            $0.groups.first?.files.count == 3 && $0.groups.first?.files[2].clone == true && $0.groups.first?.files[0].keep == true
                && $0.groups.first?.files[2].privateBytes == 0 && $0.skippedDataless == 4 && $0.groups.first?.reclaimable == 2576980376
        }
        check("app_leftovers", leftovers, LeftoversResult.self) {
            $0.apps.first?.bundleId == "com.example.Demo" && $0.apps.first?.items.count == 3 && $0.apps.first?.items[0].preselect == true
                && $0.apps.first?.items[2].note == "shared_with:com.example.Other" && $0.apps.first?.readonly.first?.reason == "admin"
        }
        check("orphans", orphans, OrphansResult.self) { $0.orphans.first?.bundleId == "com.example.Gone" && $0.orphans.first?.items.first?.kind == "container" }
        // 取消时 handle 是 null
        check("index_cancelled", #"{"handle":null,"cancelled":true,"bytes":5,"truncated":true}"#, IndexBuildResult.self) { $0.handle == nil && $0.cancelled }
        // files 的 under 必须是单个数字（引擎不收数组），没填的字段不能出现
        let q = String(decoding: (try? ToolJSON.encoder.encode(IndexQuery.files(7, minBytes: 1, under: 3))) ?? Data(), as: UTF8.self)
        FileHandle.standardError.write(Data("selftest \(q.contains(#""under":3"#) && !q.contains("ids") && q.contains(#""min_bytes":1"#) ? "ok" : "FAIL") files_request \(q)\n".utf8))
        // 引擎错误的识别
        let err = CoreCall.errorMessage(Data(#"{"error":"测试"}"#.utf8))
        FileHandle.standardError.write(Data("selftest \(err == "测试" ? "ok" : "FAIL") error_json\n".utf8))
        // HitCurve：两端、单调、和 .hit 一样起步最快
        let c = HitCurve.hit
        let mono = stride(from: 0.0, through: 1.0, by: 0.01).map { c($0) }
        let ok = c(0) == 0 && c(1) == 1 && zip(mono, mono.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 } && c(0.1) > 0.4
        FileHandle.standardError.write(Data("selftest \(ok ? "ok" : "FAIL") hit_curve c(0.1)=\(String(format: "%.3f", c(0.1)))\n".utf8))
    }
}

// MARK: - 移动、撤销的自检（只在假家目录里）

/// 自动演示步骤 `selftest:trash`：在假家目录里新建一个 S1Test-<时间> 文件夹，用里面自己造的文件把
/// 移动、重名、目录、撤销、name_taken、parent_changed、分阶段中止、拒绝几条路径各走一遍，结果打印到标准错误。
/// 不删除任何东西（造出来的文件留在假家目录里，随假家目录一起清理）。
@MainActor
enum TrashSelfTest {
    static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("trash-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    /// 等确认表单出现，然后替用户点确认（或取消）。
    static func answer(_ tools: ToolsModel, confirm: Bool, before: (() -> Void)? = nil) async {
        for _ in 0..<100 where tools.trash.pending == nil { try? await Task.sleep(for: .milliseconds(30)) }
        log(tools.trash.pending != nil, "sheet shown")
        before?()
        try? await Task.sleep(for: .milliseconds(300))
        if confirm { tools.trash.confirm() } else { tools.trash.cancel() }
    }

    static func cand(_ path: String) -> RemovalCandidate? {
        RemovalCandidate.current(path: path, bytes: 4096, page: .bulky)
    }

    static func run(_ tools: ToolsModel) async {
        guard let home = ToolEnv.fakeHome else { log(false, "not a fake home"); return }
        let fm = FileManager.default
        let t = home + "/S1Test-\(Int(Date().timeIntervalSince1970))"
        try? fm.createDirectory(atPath: t + "/dir", withIntermediateDirectories: true)
        fm.createFile(atPath: t + "/a.txt", contents: Data("a".utf8))
        fm.createFile(atPath: t + "/dir/b.txt", contents: Data("b".utf8))
        fm.createFile(atPath: t + "/dup.dmg", contents: Data("new".utf8))
        try? fm.createDirectory(atPath: home + "/.Trash", withIntermediateDirectories: true)
        if !fm.fileExists(atPath: home + "/.Trash/dup.dmg") {
            fm.createFile(atPath: home + "/.Trash/dup.dmg", contents: Data("old".utf8))
        }
        func ino(_ p: String) -> UInt64 {
            var st = stat()
            return lstat(p, &st) == 0 ? UInt64(st.st_ino) : 0
        }
        let inoA = ino(t + "/a.txt"), inoDir = ino(t + "/dir")

        // 1. 文件 + 目录 + 重名
        let items = [t + "/a.txt", t + "/dir", t + "/dup.dmg"].compactMap(cand)
        async let answer1: Void = answer(tools, confirm: true)
        let o1 = await tools.trash.requestMove(items, purpose: .files)
        _ = await answer1
        log(o1?.moved.count == 3, "moved 3 (file, dir, name clash): \(o1?.moved.count ?? -1)")
        let clash = tools.journal.entries.last { $0.original == t + "/dup.dmg" }?.trashed ?? ""
        log(clash.hasSuffix("/.Trash/dup 2.dmg"), "name clash got suffix: \((clash as NSString).lastPathComponent)")
        log(!fm.fileExists(atPath: t + "/a.txt") && !fm.fileExists(atPath: t + "/dir"), "originals gone")

        // 2. 撤销：全部放回，inode 不变
        await tools.undo.undo()
        log(ino(t + "/a.txt") == inoA && ino(t + "/dir") == inoDir && fm.fileExists(atPath: t + "/dir/b.txt"),
            "undo restored file and dir with same inode")

        // 3. name_taken：移走后原处又出现同名文件
        async let answer3: Void = answer(tools, confirm: true)
        _ = await tools.trash.requestMove([t + "/a.txt"].compactMap(cand), purpose: .files)
        _ = await answer3
        fm.createFile(atPath: t + "/a.txt", contents: Data("someone else".utf8))
        let batch3 = tools.journal.entries.filter { $0.original == t + "/a.txt" }.suffix(1)
        let r3 = await tools.undo.restore(Array(batch3))
        log(r3.failed.first?.1 == .nameTaken, "name_taken refused: \(r3.failed.first?.1.rawValue ?? "none")")

        // 4. parent_changed：移走后父目录被换掉
        async let answer4: Void = answer(tools, confirm: true)
        _ = await tools.trash.requestMove([t + "/dir/b.txt"].compactMap(cand), purpose: .files)
        _ = await answer4
        try? fm.moveItem(atPath: t + "/dir", toPath: t + "/dir-old")
        try? fm.createDirectory(atPath: t + "/dir", withIntermediateDirectories: true)
        let batch4 = tools.journal.entries.filter { $0.original == t + "/dir/b.txt" }.suffix(1)
        let r4 = await tools.undo.restore(Array(batch4))
        log(r4.failed.first?.1 == .parentChanged, "parent_changed refused: \(r4.failed.first?.1.rawValue ?? "none")")

        // 5. 分阶段：必须整段能移的第一阶段，表单开着时没了 → 确认之后的核对就停下，一项都不碰
        fm.createFile(atPath: t + "/stage1.bin", contents: Data("1".utf8))
        fm.createFile(atPath: t + "/stage2.bin", contents: Data("2".utf8))
        let s1 = MoveStage(label: "应用本体", items: [t + "/stage1.bin"].compactMap(cand), abortOnFailure: true)
        let s2 = MoveStage(label: "残留", items: [t + "/stage2.bin"].compactMap(cand),
                           before: [PreAction(title: "先停止后台项 com.example.selftest", path: t + "/stage2.bin", run: { PreActionResult(ok: true) })])
        async let answer5: Void = answer(tools, confirm: true) {
            try? FileManager.default.moveItem(atPath: t + "/stage1.bin", toPath: t + "/stage1-moved.bin")
        }
        let o5 = await tools.trash.requestStagedMove([s1, s2], purpose: .files)
        _ = await answer5
        log(o5 == nil && fm.fileExists(atPath: t + "/stage2.bin") && !tools.journal.entries.contains { $0.original.hasPrefix(t + "/stage") },
            "staged abort moved nothing: \(tools.undo.toast?.detail ?? "-")")

        // 6. 拒绝：受保护的、凭据、家目录里的标准文件夹不会出现在可移的项里
        try? fm.createDirectory(atPath: home + "/Library/Keychains", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        let mixed = [home + "/Library/Keychains", home + "/.ssh", home + "/Documents", t + "/stage2.bin"].compactMap(cand)
        async let answer6: Void = answer(tools, confirm: false)
        let o6 = await tools.trash.requestMove(mixed, purpose: .files)
        _ = await answer6
        log(o6 == nil && fm.fileExists(atPath: t + "/stage2.bin"), "cancel moved nothing")

        // 7. 全部被拒：不弹表单
        let o7 = await tools.trash.requestMove([home + "/Library/Keychains"].compactMap(cand), purpose: .files)
        log(o7 == nil && tools.trash.pending == nil, "all refused: no sheet")
        log(true, "done in \(t)")
    }
}

/// 自动演示步骤 `selftest:wiring`：几处跨模块的接线。跟着文件夹一起走的项、放回之后的「添加日期」、
/// 旧编号不会动到别的节点、「只留在云端」之后大小跟着减。只动自己在假家目录里新建的文件。
@MainActor
enum WiringSelfTest {
    static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("wiring-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    static func run(_ tools: ToolsModel) async {
        guard let home = ToolEnv.fakeHome else { log(false, "not a fake home"); return }
        let fm = FileManager.default
        let box = home + "/Wiring-\(Int(Date().timeIntervalSince1970))", inner = box + "/in.txt"
        try? fm.createDirectory(atPath: box, withIntermediateDirectories: true)
        fm.createFile(atPath: inner, contents: Data("x".utf8))
        let old = 1_577_836_800.0 // 2020-01-01
        log(AddedDate.write(box, old) && AddedDate.read(box) == old, "added date can be set and read")

        // 1. 文件夹和它里面的文件都在篮子里：只列文件夹，移走后两个都离开篮子
        let both = [box, inner].compactMap(TrashSelfTest.cand)
        tools.basket.add(both)
        let sheet = Task { @MainActor () -> (covered: Int, listed: Int) in
            for _ in 0..<100 where tools.trash.pending == nil { try? await Task.sleep(for: .milliseconds(30)) }
            let seen = (tools.trash.pending?.covered ?? -1, tools.trash.pending?.count ?? -1)
            tools.trash.confirm()
            return seen
        }
        let out = await tools.trash.requestMove(both, purpose: .files)
        let (covered, listed) = await sheet.value
        log(covered == 1 && listed == 1, "sheet lists the folder once: listed=\(listed) covered=\(covered)")
        log(out?.moved.count == 1 && out?.along.count == 1 && out?.failed.isEmpty == true, "file went along with its folder")
        log(!tools.basket.contains(box) && !tools.basket.contains(inner), "both left the basket")

        // 2. 放回之后「添加日期」还是原来的
        await tools.undo.undo()
        log(fm.fileExists(atPath: inner) && AddedDate.read(box) == old, "undo kept the added date: \(AddedDate.read(box) ?? -1)")

        // 3. 移进废纸篓的还在家目录的合计里；放回之后和原来一样（换过、长大过的见 core/tests/relocate.rs）
        struct Paths: Decodable { struct Item: Decodable { var id: UInt32; var path: String }; var items: [Item] }
        guard let tree = await tools.index.ensureHome(),
              let r = try? await ToolEngine.indexQuery(.info(tree.handle, Array(1...8)), as: Paths.self),
              // 废纸篓自己不能挑（它往自己里面移不算数），「小文件」汇总也不能（它的路径是文件夹加一道斜线）
              let a = r.items.first(where: { $0.path.hasPrefix(home + "/") && !$0.path.hasSuffix("/") && !($0.path + "/").hasPrefix(home + "/.Trash/") }) else {
            return log(false, "no tree")
        }
        // 废纸篓有多大是建好树之后另外读的，等它到了再记下开头的数
        await tools.index.settled()
        let start = tools.index.rootBytes, trash = tools.index.trashBytes
        let there = home + "/.Trash/wiring-\(a.id)"
        let ino = (try? await ToolEngine.info(tree.handle, [a.id]))?.first?.ino ?? 0
        tools.index.apply([TreeMove(ino: ino).going(from: a.path, to: there)], partly: false)
        await tools.index.settled()
        log(tools.index.rootBytes == start && tools.index.trashBytes > trash, "in the Trash and still in the home: \((a.path as NSString).lastPathComponent) root=\(tools.index.rootBytes) trash=\(tools.index.trashBytes)")
        tools.index.apply([TreeMove(ino: ino).going(from: there, to: a.path)], partly: false)
        await tools.index.settled()
        log(tools.index.rootBytes == start && tools.index.trashBytes == trash, "back where it was")

        // 4. 只留在云端：总大小减掉它，版本加一
        let before = (tools.index.rootBytes, tools.index.revision)
        await tools.index.evicted([a.id])
        log(tools.index.rootBytes < before.0 && tools.index.revision == before.1 + 1,
            "evicted: \(before.0) -> \(tools.index.rootBytes)")
        log(true, "done")
    }
}

/// `selftest:engine` 和 `selftest:reclaim` 自己造的一个小家目录，放在假家目录里面，用完就删：
/// 三份一样的视频（一份是克隆）、一个硬链接、一个带残留和启动项的应用、一个没主人的数据文件夹。约 90 MB。
struct EngineTestHome {
    let path: String

    init?(in home: String) {
        path = home + "/Engine-\(Int(Date().timeIntervalSince1970) % 1_000_000)"
        blob("Movies/2025 冰岛旅行.mov", mb: 24)
        blob("Downloads/安装包.dmg", mb: 6)
        blob("Documents/talk.mp4", mb: 8)
        blob("Desktop/other-8mb.bin", mb: 8)
        blob("Music/live-session.flac", mb: 5)
        for i in 0..<40 { write("Projects/web/node_modules/m\(i).js", Data("module \(i)".utf8)) }
        blob(".Trash/旧的.bin", mb: 1)
        guard copyfile(path + "/Documents/talk.mp4", path + "/Downloads/talk.mp4", nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
              clonefile(path + "/Documents/talk.mp4", path + "/Desktop/talk copy.mp4", 0) == 0,
              link(path + "/Music/live-session.flac", path + "/Music/live-session (link).flac") == 0 else { remove(); return nil }
        plist("Applications/Demo.app/Contents/Info.plist", ["CFBundleIdentifier": "com.example.Demo", "CFBundleName": "Demo", "CFBundlePackageType": "APPL"])
        blob("Applications/Demo.app/Contents/MacOS/Demo", mb: 1)
        blob("Library/Caches/com.example.Demo/cache.db", mb: 3)
        blob("Library/Application Support/com.example.Demo/data.sqlite", mb: 2)
        plist("Library/Preferences/com.example.Demo.plist", ["a": 1])
        plist("Library/LaunchAgents/com.example.Demo.helper.plist", ["Label": "com.example.Demo.helper"])
        blob("Library/Containers/com.example.Gone/Data/Library/blob", mb: 2)
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }

    private func write(_ rel: String, _ data: Data) {
        let p = path + "/" + rel
        try? FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: p, contents: data)
    }

    private func blob(_ rel: String, mb: Int) {
        var d = Data(count: mb << 20)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        write(rel, d)
    }

    private func plist(_ rel: String, _ d: [String: Any]) {
        write(rel, (try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)) ?? Data())
    }
}

/// 自动演示步骤 `selftest:reclaim`：拿自己造的克隆和硬链接，打印「实际可释放」的估算。
enum ReclaimSelfTest {
    static func run() {
        guard let fake = ToolEnv.fakeHome, let made = EngineTestHome(in: fake) else { return }
        defer { made.remove() }
        let h = made.path
        let mib = 1024.0 * 1024
        let cases: [(String, [String])] = [
            ("copy alone", [h + "/Downloads/talk.mp4"]),
            ("clone alone", [h + "/Desktop/talk copy.mp4"]),
            ("clone family", [h + "/Documents/talk.mp4", h + "/Desktop/talk copy.mp4"]),
            ("one hardlink", [h + "/Music/live-session.flac"]),
            ("both hardlinks", [h + "/Music/live-session.flac", h + "/Music/live-session (link).flac"]),
            ("folder", [h + "/Downloads"]),
        ]
        for (name, paths) in cases {
            let e = ReclaimEstimator.estimate(paths: paths, budget: 3)
            let info = paths.compactMap(CloneInfo.read).map {
                "clone_id=\($0.cloneID) refcnt=\($0.cloneRefcnt.map(String.init) ?? "-") private=\($0.privateSize.map(String.init) ?? "-") share=\($0.mayShareBlocks)"
            }
            let line = String(format: "reclaim-selftest %@ freed=%.1fMiB alloc=%.1fMiB complete=%@ ", name,
                              Double(e.freedAtLeast) / mib, Double(e.allocated) / mib, e.complete ? "yes" : "no")
            FileHandle.standardError.write(Data((line + info.joined(separator: " | ") + "\n").utf8))
        }
    }
}

// MARK: - 引擎自检（只在假家目录里）

/// 自动演示步骤 `selftest:engine`（走当前的引擎，真假都行）
/// 和 `selftest:rust`（直接调 Rust 那 13 个 C 函数）。
/// 除了造、删 EngineTestHome，都只读：建索引、核对、量大小、找重复、找残留，不移动任何东西。结果打印到标准错误（`engine-selftest ok …`）。
enum EngineSelfTest {
    static func log(_ tag: String, _ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("\(tag) \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    /// 一段检查：抛出错误就算失败。
    private static func part(_ name: String, _ body: () async throws -> Void) async {
        let t = "engine-selftest"
        do { try await body() }
        catch { log(t, false, "\(name) threw \(error)") }
    }

    /// 走 ToolEngine，对着自己造的小家目录核对数值。
    static func run() async {
        let t = "engine-selftest"
        guard let fake = ToolEnv.fakeHome else { log(t, false, "needs a fake home"); return }
        guard let made = EngineTestHome(in: fake) else { log(t, false, "cannot make the test files"); return }
        defer { made.remove() }
        let h = made.path
        FileHandle.standardError.write(Data("\(t) engine=\(ToolEngine.isFake ? "fake" : "rust")\n".utf8))
        var built: IndexBuildResult?
        await part("index_build") {
            // 建索引 + 进度事件（每条都要能解码）
            let counter = EventCounter(), tops = EventCounter(), bad = EventCounter()
            let b = try await ToolEngine.indexBuild(IndexBuildRequest(root: h, home: h, mode: "home", job: Job.begin())) { ev in
                counter.add()
                switch ev.type {
                case "index_progress": if (try? ev.decode(IndexProgressEvent.self)) == nil { bad.add() }
                case "index_top_done": if (try? ev.decode(IndexTopDoneEvent.self))?.name.isEmpty ?? true { bad.add() } else { tops.add() }
                default: bad.add()
                }
            }
            built = b
            log(t, b.handle != nil && b.bytes > 60 << 20 && b.files > 50 && tops.value > 3 && bad.value == 0,
                "index_build bytes=\(b.bytes) files=\(b.files) nodes=\(b.nodes) events=\(counter.value) top_done=\(tops.value) undecodable=\(bad.value)")
        }
        if let b = built, let handle = b.handle {
            await part("slice") {
                let s = try await ToolEngine.indexSlice(SliceRequest(handle: handle, node: 0))
                log(t, s.count > 1 && Int64(s.bytes[0]) == b.bytes && s.parent[0] == IndexSlice.noParent && !s.name(1).isEmpty,
                    "slice rows=\(s.count) root=\(s.bytes[0]) first-child=\(s.count > 1 ? s.name(1) : "-")")
            }
            await part("files") {
                let f = try await ToolEngine.files(.files(handle, minBytes: 1 << 20, limit: 50))
                log(t, f.items.first.map { $0.path.hasSuffix("冰岛旅行.mov") && $0.kind == "video" && $0.ino != 0 } ?? false,
                    "files top=\((f.items.first?.path as NSString?)?.lastPathComponent ?? "-") kind=\(f.items.first?.kind ?? "-") matched=\(f.matched)")
                // 只看某个文件夹下面
                let movies = try await ToolEngine.find(handle, "Movies").first { $0.path == h + "/Movies" }
                if let movies {
                    let u = try await ToolEngine.files(.files(handle, minBytes: 1 << 20, under: movies.id))
                    log(t, !u.items.isEmpty && u.items.allSatisfy { $0.path.hasPrefix(h + "/Movies/") }, "files under Movies=\(u.matched)")
                } else {
                    log(t, false, "find Movies")
                }
                if let top = f.items.first {
                    let info = try await ToolEngine.info(handle, [top.id])
                    log(t, info.first?.path == top.path && info.first?.ino == top.ino, "info \(info.first?.kind == .file ? "file" : "?") matches files row")
                    let there = h + "/.Trash/" + (top.path as NSString).lastPathComponent
                    let m = TreeMove(ino: top.ino, bytes: top.bytes, files: 1)
                    let r1 = try await ToolEngine.indexQuery(.relocate(handle, [m.going(from: top.path, to: there)]), as: TreeChange.self)
                    log(t, r1.rootBytes == b.bytes && r1.trashBytes >= top.bytes, "to the Trash: root \(b.bytes) -> \(r1.rootBytes) trash=\(r1.trashBytes)")
                    let r2 = try await ToolEngine.indexQuery(.relocate(handle, [m.going(from: there, to: top.path)]), as: TreeChange.self)
                    log(t, r2.rootBytes == b.bytes && r2.trashBytes == r1.trashBytes - top.bytes, "back: root=\(r2.rootBytes) trash=\(r2.trashBytes)")
                }
            }
            await part("peek") {
                let pk = try await ToolEngine.peek(handle, 0)
                let movies = pk.items.first { $0.name == "Movies" }
                log(t, pk.path == h && pk.total == Int64(pk.items.count) && (movies?.node ?? 0) != 0 && movies?.actionable == false
                    && pk.items.allSatisfy { $0.ino != 0 }, "peek home items=\(pk.total) Movies.node=\(movies?.node ?? 0) bytes=\(movies?.bytes ?? -1)")
            }
            await part("paths") {
                let ps = try await ToolEngine.paths(handle, [0])
                log(t, ps.first == h, "paths root=\(ps.first ?? "-")")
            }
        }
        await part("measure") {
            // 和 du 对一下（du -k 是 1024 字节块）
            let m = try await ToolEngine.measure(paths: [h + "/Downloads"], job: Job.begin())
            let du = duBytes(h + "/Downloads")
            log(t, m.items.first.map { abs($0.bytes - du) <= 64 << 10 } ?? false, "measure Downloads=\(m.items.first?.bytes ?? -1) du=\(du)")
            if !ToolEngine.isFake {
                // 引擎的「实际可释放」和 Swift 版对一下
                for (name, paths) in [("clone alone", [h + "/Desktop/talk copy.mp4"]),
                                      ("clone family", [h + "/Documents/talk.mp4", h + "/Desktop/talk copy.mp4"]),
                                      ("one hardlink", [h + "/Music/live-session.flac"]),
                                      ("both hardlinks", [h + "/Music/live-session.flac", h + "/Music/live-session (link).flac"]),
                                      ("folder", [h + "/Downloads"])] {
                    let r = try await ToolEngine.measure(paths: paths, job: Job.begin(), reclaim: true).reclaim
                    let s = await Task.detached { ReclaimEstimator.estimate(paths: paths, budget: 3) }.value
                    log(t, r.map { abs($0.freedAtLeast - s.freedAtLeast) <= 1 << 20 } ?? false,
                        "reclaim \(name): rust=\(r?.freedAtLeast ?? -1) swift=\(s.freedAtLeast)")
                }
            }
        }
        if let handle = built?.handle {
            await part("dupes") {
                // 三份 talk.mp4 一组，克隆被标出来，other-8mb.bin 不在组里
                let d = try await ToolEngine.dupes(DupesRequest(handle: handle, job: Job.begin(), includeLibrary: true), onEvent: nil)
                let talk = d.groups.first { $0.files.contains { $0.path.hasSuffix("/talk.mp4") } }
                let names = talk?.files.map { ($0.path as NSString).lastPathComponent }.sorted() ?? []
                let clones = talk?.files.filter(\.clone).count ?? 0
                let other = d.groups.contains { $0.files.contains { $0.path.hasSuffix("other-8mb.bin") } }
                let keeps = talk?.files.filter(\.keep).count ?? 0
                log(t, names.count == 3 && clones >= 1 && !other && keeps == 1,
                    "dupes groups=\(d.groups.count) talk=\(names) clones=\(clones) keep=\(keeps) other-grouped=\(other) reclaimable=\(talk?.reclaimable ?? 0)")
            }
        }
        let agents = [AgentRef(label: "com.example.Demo.helper", plist: h + "/Library/LaunchAgents/com.example.Demo.helper.plist", program: nil)]
        await part("app_leftovers") {
            let lreq = LeftoversRequest(home: h, job: Job.begin(),
                                        apps: [.init(bundleId: "com.example.Demo", names: ["Demo"], path: h + "/Applications/Demo.app")],
                                        installed: [.init(bundleId: "com.example.Demo", names: ["Demo"])], agents: agents)
            let l = try await ToolEngine.leftovers(lreq)
            let kinds = Set(l.apps.first?.items.map(\.kind) ?? [])
            log(t, kinds.isSuperset(of: ["cache", "support", "prefs"]) && (l.apps.first?.items.contains { $0.path.hasSuffix("helper.plist") } ?? false),
                "leftovers kinds=\(kinds.sorted()) items=\(l.apps.first?.items.count ?? 0)")
        }
        await part("orphans") {
            let o = try await ToolEngine.orphans(OrphansRequest(home: h, job: Job.begin(), installedIds: ["com.example.Demo"],
                                                                runningIds: [], agents: agents))
            log(t, o.orphans.contains { $0.bundleId == "com.example.Gone" } && !o.orphans.contains { $0.bundleId == "com.example.Demo" },
                "orphans=\(o.orphans.map(\.bundleId))")
        }
        await part("procs") {
            let pr = try await ToolEngine.procs(under: [h + "/Applications/Demo.app"])
            log(t, pr.isEmpty, "procs under Demo.app=\(pr.count)")
        }
        if let handle = built?.handle {
            await part("stats") {
                let st = try await ToolEngine.stats(handle)
                log(t, st.nodes > 0, "stats nodes=\(st.nodes) mem=\(st.memoryBytes)")
                ToolEngine.indexFree(handle)
                try? await Task.sleep(for: .milliseconds(100))
                do {
                    _ = try await ToolEngine.stats(handle)
                    log(t, false, "freed handle still answers")
                } catch {
                    log(t, true, "freed handle refused: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 直接调 Rust（不管 GLEAM_TOOLS_ENGINE），确认 C 接口、回调盒子、字符串释放和 slice 拷贝都走得通。
    /// 1 不是有效的空间树句柄：用到它的几个调用应当返回一句错误，而不是崩掉。
    static func runRust() {
        let t = "rust-selftest"
        guard let h = ToolEnv.fakeHome else { log(t, false, "needs a fake home"); return }
        let rust = RustToolBackend()
        let j1 = rust.jobBegin(), j2 = rust.jobBegin()
        log(t, j2 > j1, "job ids \(j1) < \(j2)")
        rust.jobCancel(j1)
        let inputs: [(ToolCall, String)] = [
            (.indexBuild, #"{"root":"\#(h)","home":"\#(h)","mode":"home","job":\#(j2)}"#),
            (.indexQuery, #"{"handle":1,"q":"stats"}"#),
            (.measure, #"{"paths":["\#(h)/Downloads"],"job":\#(j2)}"#),
            (.trashCheck, #"{"home":"\#(h)","purpose":"files","items":[{"path":"\#(h)/Movies","dev":0,"ino":0}]}"#),
            (.procs, #"{"under":["\#(h)/Applications/Demo.app"]}"#),
            (.dupes, #"{"handle":1,"job":\#(j2)}"#),
            (.leftovers, #"{"home":"\#(h)","job":\#(j2),"apps":[],"installed":[],"agents":[]}"#),
            (.orphans, #"{"home":"\#(h)","job":\#(j2),"installed_ids":[],"running_ids":[],"agents":[]}"#),
        ]
        for (fn, json) in inputs {
            let counter = EventCounter()
            let out = rust.call(fn, Data(json.utf8)) { _ in counter.add() }
            let events = counter.value
            let text = out.map { String(decoding: $0.prefix(80), as: UTF8.self) } ?? "nil"
            let err = out.flatMap(CoreCall.errorMessage)
            log(t, out != nil, "\(fn.rawValue) -> \(err.map { "error \($0)" } ?? text) events=\(events)")
        }
        switch rust.slice(Data(#"{"handle":1,"node":0}"#.utf8)) {
        case .success(let s): log(t, true, "slice rows=\(s.count)")
        case .failure(let e): log(t, true, "slice -> \(e.localizedDescription)")
        }
        rust.free(1)
        log(t, true, "free(1) returned")
    }

    /// `selftest:fixture:<调用名>`：调一次引擎（不带参数），打印返回的前 100 个字节和收到的事件数。
    /// 配合 GLEAM_TOOLS_FIXTURES 用，确认夹具覆盖和事件重放生效。
    static func probe(_ name: String) {
        guard let fn = ToolCall(rawValue: name) else { log("fixture-probe", false, "unknown call \(name)"); return }
        let counter = EventCounter()
        let out = ToolEngine.backend.call(fn, Data("{}".utf8)) { _ in counter.add() }
        let text = out.map { String(decoding: $0.prefix(100), as: UTF8.self) } ?? "nil"
        log("fixture-probe", out != nil, "\(name) events=\(counter.value) -> \(text)")
    }

    /// 回调可能在别的线程上来：用锁计数。
    final class EventCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    static func duBytes(_ path: String) -> Int64 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-sk", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        let s = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (Int64(s.split(separator: "\t").first ?? "") ?? -1) * 1024
    }
}

// MARK: - 移走记录的自检（只在假家目录里）

/// 自动演示步骤 `selftest:journal`：同一个文件移走 → 撤销 → 再移走，两次在废纸篓里是同一个路径。
/// 第二次移走之后它必须仍算「在废纸篓里、可以放回」，并且在智能清理的保护名单里；重新从文件读一遍也一样。
@MainActor
enum JournalSelfTest {
    static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("journal-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    static func run(_ tools: ToolsModel) async {
        guard let home = ToolEnv.fakeHome else { log(false, "not a fake home"); return }
        let path = home + "/S1Journal-\(Int(Date().timeIntervalSince1970)).txt"
        FileManager.default.createFile(atPath: path, contents: Data("j".utf8))
        func move() async -> JournalEntry? {
            async let a: Void = TrashSelfTest.answer(tools, confirm: true)
            _ = await tools.trash.requestMove([TrashSelfTest.cand(path)].compactMap { $0 }, purpose: .files)
            _ = await a
            return tools.journal.entries.last { $0.original == path }
        }
        guard let first = await move() else { log(false, "first move left no entry"); return }
        log(tools.journal.recentTrashedPaths().contains(first.trashed), "first move is protected")
        await tools.undo.undo()
        log(tools.journal.isRestored(first) && !tools.journal.recentTrashedPaths().contains(first.trashed), "undone: no longer protected")
        guard let second = await move() else { log(false, "second move left no entry"); return }
        log(second.trashed == first.trashed && second.id != first.id, "second move reuses the same trash path")
        log(!tools.journal.isRestored(second) && tools.journal.recentTrashedPaths().contains(second.trashed), "second move is protected again")
        // 智能清理的废纸篓分类：Gleam 移进去的默认不勾，别的照旧；路径写成 /tmp/… 也认得
        func item(_ p: String) -> ScanItem {
            ScanItem(path: p, name: (p as NSString).lastPathComponent, group: "trash", bytes: 1, files: 1, selected: true, note: nil, modified: nil)
        }
        let alias = second.trashed.hasPrefix("/private/tmp/") ? String(second.trashed.dropFirst("/private".count)) : second.trashed
        let mine = [item(second.trashed), item(alias), item(home + "/.Trash/someone-else.zip")]
        let trashCat = tools.journal.unselectRecent(ScanCategory(id: "trash", items: mine, denied: false, reclaimable: nil))
        let logsCat = tools.journal.unselectRecent(ScanCategory(id: "logs", items: mine, denied: false, reclaimable: nil))
        log(trashCat.map(\.selected) == [false, false, true] && logsCat.allSatisfy(\.selected), "smart clean leaves Gleam's own trash unchecked: \(trashCat.map(\.selected))")
        // 写到文件里的也要能读回同样的结论
        try? await Task.sleep(for: .milliseconds(400))
        let disk = await Task.detached { TrashJournal.read(TrashJournal.fileURL) }.value
        log(disk.entries.contains { $0.id == second.id } && disk.restored.contains(first.id) && !disk.restored.contains(second.id), "reloaded from disk: same answer")
        // 只写了一半的最后一行不影响前面的
        let tmp = URL(fileURLWithPath: home).appendingPathComponent("S1Journal-truncated.jsonl")
        if var data = try? Data(contentsOf: TrashJournal.fileURL) {
            data.append(Data(#"{"batch":"x","original":"/a"#.utf8))
            try? data.write(to: tmp)
            let half = await Task.detached { TrashJournal.read(tmp) }.value
            log(half.entries.count == disk.entries.count && half.rewrite, "half-written last line skipped, file marked for rewrite")
        }
        let r = await tools.undo.restore([second])
        log(r.failed.isEmpty, "restored again")
    }
}

// MARK: - 空间树生命周期的自检（只在假家目录里）

/// 自动演示步骤 `selftest:index`：停止、保留扫到的部分、换范围、重新扫描途中停下、授权前就停。
@MainActor
enum IndexSelfTest {
    static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("index-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    static func run(_ tools: ToolsModel) async {
        let s = tools.index
        guard let home = ToolEnv.fakeHome else { log(false, "not a fake home"); return }
        // 1. 一开始就停：不会一直转圈。之前没有树时不留东西，有的话留着之前那棵
        let had = s.index != nil
        let t1 = Task { await s.build(.home) }
        for _ in 0..<50 where !s.isBuilding { await Task.yield() }
        s.stop()
        _ = await t1.value
        log(!s.isBuilding && (had ? s.status == .ready : s.status == .cancelled || s.partial), "stopped at once: status=\(s.status) partial=\(s.partial)")
        // 2. 扫完
        let full = await s.build(.home)
        log(full != nil && s.status == .ready && !s.partial, "full build ready root=\(s.rootBytes)")
        let rev = s.revision, bytes = s.rootBytes
        // 3. 重新扫描途中停下：回到之前那棵完整的树
        let t3 = Task { await s.build(.home) }
        try? await Task.sleep(for: .milliseconds(1))
        s.stop()
        _ = await t3.value
        log(s.status == .ready && !s.partial && s.rootBytes == bytes, "rescan stopped: kept the complete tree, stale=\(s.maybeStale)")
        // 4. 同时开始两个不同范围：后一个赢，前一个不再改状态
        let a = Task { await s.build(.home) }
        await Task.yield()
        let b = await s.build(.folder(home + "/Library"))
        _ = await a.value
        log(b != nil && s.index === b && s.scope == .folder(home + "/Library") && s.status == .ready && s.rootBytes < bytes,
            "scope switch: \(s.scope.title) root=\(s.rootBytes)")
        // 5. 同一范围同时要两次：只扫一次
        async let x = s.build(.home)
        async let y = s.build(.home)
        let (ix, iy) = await (x, y)
        log(ix != nil && ix === iy, "concurrent ensureHome shares one build")
        log(s.revision > rev, "revision grew \(rev) -> \(s.revision)")
        // 6. 扫描一个不存在的文件夹：报错，不留旧树
        let gone = await s.build(.folder(home + "/no-such-folder"))
        if case .failed(let m) = s.status { log(gone == nil && s.index == nil, "missing folder fails: \(m)") }
        else { log(ToolEngine.isFake, "missing folder: status=\(s.status)") }
        _ = await s.build(.home)
    }
}

// MARK: - 快捷键验证

/// 自动演示步骤 `key:<键>`：在进程内造一个按键事件，按系统的顺序送出去——先问窗口里的快捷键，再问菜单，最后才是普通按键。
/// 有表单时送给表单。只用来核对「回车不会移动、⌘⌫ 才会、Esc 取消、⌘Z 撤销」这类约定。
/// `key:hold+<键>`：按住不放：先一次按下，再每 33 ms 一次系统的自动重复，一共 0.7 秒左右，和真按住一样。
@MainActor
enum AutopilotKeys {
    /// 返回是谁接住的：window（窗口里的快捷键）、menu、keyDown（没有快捷键，当普通按键送了出去）。
    @discardableResult
    static func press(_ combo: String, repeating: Bool = false) -> String? {
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.last else { return nil }
        var mods: NSEvent.ModifierFlags = []
        if parts.contains("cmd") { mods.insert(.command) }
        if parts.contains("shift") { mods.insert(.shift) }
        let codes: [String: CGKeyCode] = ["return": 36, "esc": 53, "delete": 51, "space": 49, "z": 6, "r": 15, "f": 3, ".": 47,
                                          "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "9": 25, "up": 126, "down": 125, "left": 123, "right": 124, "a": 0, "k": 40, "7": 26, "[": 33]
        guard let code = codes[key], let main = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return nil }
        let window = main.attachedSheet ?? main
        // 用 CGEvent 造（只造、不发到系统里）：字符由当前键盘布局给出，和真按键一样
        guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { return nil }
        cg.flags = CGEventFlags(rawValue: UInt64(mods.rawValue))
        guard let ev = NSEvent(cgEvent: cg) else { return nil }
        let how: String
        if window.performKeyEquivalent(with: ev) { how = "window" }
        else if NSApp.mainMenu?.performKeyEquivalent(with: ev) ?? false { how = "menu" }
        else {
            // SwiftUI 的 onKeyPress 只认从窗口派发、带窗口编号的事件
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: ev.modifierFlags,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: ev.characters ?? "",
                                     charactersIgnoringModifiers: ev.charactersIgnoringModifiers ?? "", isARepeat: repeating, keyCode: ev.keyCode)
            window.sendEvent(e ?? ev)
            how = "keyDown"
        }
        if !repeating {
            FileHandle.standardError.write(Data("key \(combo) handled=\(how) in=\(window === main ? "main" : "sheet")\n".utf8))
        }
        return how
    }

    static func hold(_ combo: String, repeats: Int = 20) async {
        press(combo)
        for _ in 0..<repeats {
            try? await Task.sleep(for: .milliseconds(33))
            press(combo, repeating: true)
        }
    }
}

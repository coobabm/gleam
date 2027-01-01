import AppKit
import Foundation

// 自动演示步骤 `selftest:numbers`：同一样东西在各页上的数字对不对得上。用真的引擎、真的各页 model，
// 移走、撤销、卸载、智能清理、清倒废纸篓各来一遍，每一步之后都把「空间树上的家目录」和现场量的比一比，
// 再看别的页面有没有跟上。只动自己在假家目录里新建的东西，最后收拾干净。

@MainActor
enum NumbersSelfTest {
    private static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("numbers-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    nonisolated private static var fm: FileManager { .default }
    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    private static func exists(_ p: String) -> Bool { AppCopies.exists(p) }

    /// 不是全零：APFS 会给全零的块另作处理。
    nonisolated private static func write(_ p: String, mb: Double, seed: UInt8 = 7) {
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let n = Int(mb * 1_000_000)
        var d = Data(count: n)
        d.withUnsafeMutableBytes { raw in
            var x = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
            for i in stride(from: 0, to: n - 7, by: 8) {
                x ^= x << 13; x ^= x >> 7; x ^= x << 17
                raw.storeBytes(of: x, toByteOffset: i, as: UInt64.self)
            }
        }
        fm.createFile(atPath: p, contents: d)
    }

    private static func app(_ path: String, _ id: String, _ name: String) {
        let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundleExecutable": name, "CFBundlePackageType": "APPL"]
        try? fm.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
        fm.createFile(atPath: path + "/Contents/Info.plist",
                      contents: try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0))
        fm.createFile(atPath: path + "/Contents/MacOS/" + name, contents: Data("#!/bin/sh\nexit 0\n".utf8))
        chmod(path + "/Contents/MacOS/" + name, 0o755)
        write(path + "/Contents/Resources/assets.car", mb: 6, seed: 3)
    }

    private static var tools: ToolsModel!
    private static var home = ""

    /// 等确认表单出来，再点确认。
    private static func confirm(then: @escaping @MainActor (ConfirmRequest?) async -> Void = { _ in }) async {
        for _ in 0..<300 where tools.trash.pending == nil { await pause(0.02) }
        await then(tools.trash.pending)
        tools.trash.confirm()
        for _ in 0..<500 where tools.trash.busy { await pause(0.02) }
        await pause(0.35)
    }

    private static func move(_ cs: [RemovalCandidate], then: @escaping @MainActor (ConfirmRequest?) async -> Void = { _ in }) async -> MoveOutcome? {
        async let a: Void = confirm(then: then)
        let o = await tools.trash.requestMove(cs, purpose: .files)
        _ = await a
        return o
    }

    private static func cand(_ p: String, page: ToolPage = .atlas, bytes: Int64? = nil) async -> RemovalCandidate? {
        let node = await node(p)
        return RemovalCandidate.current(path: p, bytes: bytes ?? node?.bytes ?? 0, page: page, nodeID: node?.id)
    }

    /// 树上还在的那个节点。
    private static func node(_ p: String) async -> FindHit? {
        guard let h = tools.index.index?.handle else { return nil }
        return try? await ToolEngine.find(h, (p as NSString).lastPathComponent, limit: 1000).first { $0.path == p }
    }

    private static func measured(_ p: String) async -> Int64 {
        (try? await ToolEngine.measure(paths: [p], job: Job.begin()))?.items.first?.bytes ?? -1
    }

    /// 树上的家目录和现场量的（du 的口径）一样。应用自己的文件夹不算：移走记录一直在写，系统一次给它多留 1 MB。
    /// linked：移走的还有别的硬链接在原处，清倒了也腾不出它的大小，树上的废纸篓不算它。
    private static func agrees(_ what: String, stale: Bool = false, linked: Int64 = 0) async {
        await tools.index.settled()
        let own = home + "/Library/Application Support/dev.gleam.Gleam"
        let real = await measured(home) - max(0, measured(own)), root = tools.index.rootBytes - (await node(own)?.bytes ?? 0), trash = await measured(home + "/.Trash") - linked
        let onTree = await node(home + "/.Trash")?.bytes ?? 0
        let ok = abs(real - root) < 400_000 && abs(trash - onTree) < 200_000 && tools.index.maybeStale == stale
        log(ok, "\(what): home on the tree \(root), measured \(real) (off by \(root - real)); Trash \(onTree) of \(trash); stale=\(tools.index.maybeStale)")
    }

    private static func settle(_ apps: AppsModel) async {
        await pause(0.1)
        for _ in 0..<500 where apps.measuring || apps.load != .ready || apps.uninstall.busy { await pause(0.02) }
    }

    static func run(_ t: ToolsModel) async {
        tools = t
        guard let h = ToolEnv.fakeHome, Launchctl.shared.isDryRun else { return log(false, "not a fake home") }
        home = h
        let tag = "\(Int(Date().timeIntervalSince1970) % 1_000_000)"
        let dir = home + "/Numbers-" + tag
        defer { try? fm.removeItem(atPath: dir) }
        let only = ProcessInfo.processInfo.environment["GLEAM_NUMBERS"]
        func want(_ s: String) -> Bool { only?.contains(s) ?? true }
        if want("tree") { await tree(dir) }
        if want("links") { await links(dir) }
        if want("apps") { await apps(tag, dir) }
        if want("clean") { await smartClean(tag) }
        if want("downloads") { await downloads(tag) }
        if want("twins") { await twins(dir) }
        if want("sheet") { await sheet(dir) }
        log(true, "done")
    }

    // MARK: 空间树

    private static func tree(_ dir: String) async {
        write(dir + "/影片/原片.mov", mb: 61)
        write(dir + "/影片/备份.mov", mb: 12, seed: 9)
        for i in 0..<6 { write(dir + "/零碎/\(i).txt", mb: 0.2, seed: UInt8(i + 20)) }
        await tools.index.build(.home)
        await agrees("fresh scan")
        let root = tools.index.rootBytes
        // 移走一个文件夹：还在家目录的废纸篓里，家目录没有变小
        if let c = await cand(dir + "/影片") {
            _ = await move([c])
            await agrees("folder moved to the Trash")
            let inside = await node(home + "/.Trash/影片/原片.mov")
            log(inside != nil, "what was inside is visible inside the Trash on the tree")
            await tools.undo.undo()
            await pause(0.3)
            await agrees("undone")
            log(tools.index.rootBytes == root, "undo gives the same number back: \(root) \(tools.index.rootBytes)")
        }
        // 没有自己节点的小文件
        var small: [RemovalCandidate] = []
        for i in 0..<3 { if let c = await cand(dir + "/零碎/\(i).txt", page: .bulky, bytes: 200_704) { small.append(c) } }
        _ = await move(small)
        await agrees("three small files moved")
        await tools.undo.undo()
        await pause(0.3)
        await agrees("three small files undone")
        // 移走之后又扫了一遍，再放回
        if let c = await cand(dir + "/影片/备份.mov") {
            _ = await move([c])
            await tools.index.build(.home)
            await agrees("scanned while it is in the Trash")
            await tools.undo.undo()
            await pause(0.3)
            await agrees("undone after the new scan")
            log(await node(dir + "/影片/备份.mov") != nil, "it is back on the tree")
        }
        // 扫描之后才出现的
        await pause(1.1)
        write(dir + "/影片/新的.mov", mb: 8, seed: 33)
        if let c = await cand(dir + "/影片/新的.mov", page: .bulky, bytes: 8_003_584) {
            _ = await move([c])
            await agrees("a file newer than the scan moved")
            await tools.undo.undo()
            await pause(0.3)
        }
        // 在访达里清倒
        if let c = await cand(dir + "/影片/备份.mov") {
            let o = await move([c])
            for m in o?.moved ?? [] { try? fm.removeItem(atPath: home + "/.Trash/" + m.name) }
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            await pause(0.8)
            await agrees("Trash emptied elsewhere, back in the app")
        }
    }

    // MARK: 硬链接

    private static func links(_ dir: String) async {
        let a = dir + "/A音乐/现场.flac", b = dir + "/B链接/现场.flac"
        write(a, mb: 30, seed: 44)
        try? fm.createDirectory(atPath: dir + "/B链接", withIntermediateDirectories: true)
        try? fm.linkItem(atPath: a, toPath: b)
        await tools.index.build(.home)
        guard let c = await cand(a) else { return log(false, "hard link not on the tree") }
        _ = await move([c])
        let left = await node(dir + "/B链接")?.bytes ?? 0, real = await measured(dir + "/B链接")
        log(left == real, "the other hard link carries the size now: \(left) of \(real)")
        await agrees("hard link moved", linked: real)
        await tools.undo.undo()
        await pause(0.3)
        await agrees("hard link undone")
    }

    // MARK: 应用、无主残留

    private static func appsModel() -> AppsModel {
        let m = tools.model(AppsModel.self) { AppsModel(tools: tools) }
        m.activate()
        return m
    }

    private static func apps(_ tag: String, _ dir: String) async {
        let id = "com.example.Num\(tag)", lib = home + "/Library", gone = "com.gone\(tag).Widget"
        let bundle = home + "/Applications/Num\(tag).app"
        let data = lib + "/Application Support/" + id, cache = lib + "/Caches/" + id, orphan = lib + "/Application Support/" + gone
        defer { for p in [bundle, data, cache, orphan, lib + "/Preferences/\(id).plist"] { try? fm.removeItem(atPath: p) } }
        app(bundle, id, "Num" + tag)
        write(data + "/db", mb: 9)
        write(cache + "/c", mb: 5)
        write(orphan + "/d", mb: 4, seed: 5)
        fm.createFile(atPath: lib + "/Preferences/\(id).plist", contents: Data(count: 300))
        await tools.index.build(.home)
        let model = appsModel()
        model.reload(remeasure: true)
        await settle(model)
        model.orphans.scan()
        for _ in 0..<400 where model.orphans.isScanning { await pause(0.02) }
        await pause(0.8)
        guard let e = model.entries.first(where: { $0.id == bundle }), model.orphans.all.contains(where: { $0.bundleId == gone })
        else { return log(false, "app or orphan not listed: \(model.entries.map(\.app.name)) \(model.orphans.all.map(\.bundleId))") }
        let before = e.dataBytes, orphans = model.orphans.totalBytes

        // 在星图上移走它们的数据
        if let a = await cand(data), let b = await cand(orphan) {
            _ = await move([a, b])
            log(!(e.data?.items.contains { $0.path == data } ?? true) && !e.checked.contains(data), "apps page follows a move made on the atlas: \(before) → \(e.dataBytes)")
            log(!model.orphans.all.contains { $0.bundleId == gone }, "orphans follow a move made on the atlas: \(orphans) → \(model.orphans.totalBytes)")
            await tools.undo.undo()
            await pause(1.2)
            await settle(model)
            log(e.dataBytes == before && e.checked.contains(data), "apps page follows the undo: \(e.dataBytes)")
            log(model.orphans.all.contains { $0.bundleId == gone } || model.orphans.state == .idle, "orphans follow the undo")
        }
        // 在别处被删掉了：这一页的动作发现它不在，行就该没了
        if !model.orphans.all.contains(where: { $0.bundleId == gone }) {
            model.orphans.scan()
            for _ in 0..<400 where model.orphans.isScanning { await pause(0.02) }
            await pause(0.8)
        }
        if let g = model.orphans.all.first(where: { $0.bundleId == gone }) {
            try? fm.removeItem(atPath: orphan)
            if model.orphans.check(g) != .on { model.orphans.toggle(g) }
            model.orphans.trash()
            await pause(0.3)
            for _ in 0..<300 where model.orphans.moving { await pause(0.02) }
            log(!model.orphans.all.contains { $0.bundleId == gone }, "an orphan that is not there any more leaves the list · \(tools.undo.toast?.title ?? "-")：\(tools.undo.toast?.detail ?? "-")")
        }
        // 卸载：星图、侧栏数字都跟着
        await tools.index.build(.home)
        guard let e = model.entries.first(where: { $0.id == bundle }) else { return log(false, "app left the list") }
        async let a: Void = confirm()
        model.uninstall.start(e)
        _ = await a
        await settle(model)
        log(!exists(bundle) && !exists(data), "uninstalled · \(tools.undo.toast?.detail ?? "-")")
        let (stillApp, stillData) = (await node(bundle), await node(data))
        log(stillApp == nil && stillData == nil, "uninstalled app and its data left their place on the tree")
        await agrees("app uninstalled")
        await tools.undo.undo()
        await pause(0.8)
        await agrees("uninstall undone")
        await settle(model)
        log(model.entries.contains { $0.id == bundle }, "app is back in the list")
    }

    // MARK: 智能清理

    private static func smartClean(_ tag: String) async {
        guard let cleaner = tools.cleaner else { return }
        let id = "com.example.Num\(tag)", bundle = home + "/Applications/Num\(tag).app", cache = home + "/Library/Caches/" + id
        defer { for p in [bundle, cache] { try? fm.removeItem(atPath: p) } }
        app(bundle, id, "Num" + tag)
        write(cache + "/c", mb: 5)
        await tools.index.build(.home)
        let model = appsModel()
        model.reload(remeasure: true)
        await settle(model)
        guard let e = model.entries.first(where: { $0.id == bundle }), e.data?.items.contains(where: { $0.path == cache }) == true
        else { return log(false, "app with a cache not listed") }
        let root = tools.index.rootBytes
        cleaner.startScan()
        for _ in 0..<1500 where cleaner.phase != .results { await pause(0.02) }
        cleaner.requestClean()
        for _ in 0..<500 where !cleaner.confirmingClean { await pause(0.02) }
        await pause(0.6)
        cleaner.confirmingClean = false // 和点表单里的「清理」一样
        cleaner.performClean()
        for _ in 0..<1500 where cleaner.phase != .done && cleaner.phase != .results { await pause(0.02) }
        for _ in 0..<200 where NSApp.windows.contains(where: { $0.attachedSheet != nil }) { await pause(0.02) }
        await pause(0.4)
        log(!NSApp.windows.contains { $0.attachedSheet != nil }, "the clean sheet is closed")
        log(cleaner.phase == .done && !exists(cache), "smart clean done, removed \(cleaner.removedBytes)")
        log(tools.index.rootBytes <= root - cleaner.removedBytes + 400_000, "home got smaller on the tree: \(root) → \(tools.index.rootBytes)")
        await agrees("after a smart clean")
        log(e.data?.items.contains { $0.path == cache } == false, "apps page does not list the cleaned cache any more")
        cleaner.finish()
    }

    // MARK: 下载角落

    private static func age(_ p: String, days: Double) {
        let d = Date().addingTimeInterval(-days * 86_400)
        try? fm.setAttributes([.modificationDate: d], ofItemAtPath: p)
        AddedDate.write(p, d.timeIntervalSince1970)
    }

    private static func downloads(_ tag: String) async {
        let box = home + "/Downloads"
        let project = box + "/我的项目\(tag)", old = box + "/旧资料\(tag)", zip = box + "/报告\(tag).zip", empty = box + "/报告\(tag)"
        let good = box + "/素材\(tag).zip", unpacked = box + "/素材\(tag)", many = box + "/数据包\(tag)"
        defer { for p in [project, old, zip, empty, good, unpacked, many] { try? fm.removeItem(atPath: p) } }
        write(project + "/src/main.c", mb: 3)
        write(old + "/a.bin", mb: 3)
        age(old + "/a.bin", days: 400)
        for p in [project + "/src", project, old] { age(p, days: 400) }
        write(zip, mb: 4)
        try? fm.createDirectory(atPath: empty, withIntermediateDirectories: true)
        // 要一个真的压缩包：里面的文件会和文件夹一个个对
        write(unpacked + "/1.png", mb: 5)
        let zipper = Process()
        zipper.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zipper.arguments = ["-c", "-k", "--keepParent", unpacked, good]
        try? zipper.run()
        await Task.detached { zipper.waitUntilExit() }.value
        let bulky = tools.model(BulkyModel.self) { BulkyModel(tools: tools) }
        let d = bulky.downloads
        func scan() async {
            d.scan()
            await pause(0.1)
            for _ in 0..<800 where d.isBusy { await pause(0.02) }
            await pause(0.2)
        }
        func item(_ p: String) -> DownloadItem? { d.groups.values.joined().first { $0.path == p } }
        await scan()
        log(item(project)?.group != .stale && item(project)?.suggested != true, "a folder somebody works in is not 放了很久的")
        log(item(old)?.group == .stale && item(old)?.suggested == true, "a folder nobody touched for 400 days still is")
        log(item(zip)?.suggested != true && item(zip)?.hint?.contains("已解压") != true, "an empty folder of the same name does not mean unpacked: \(item(zip)?.hint ?? "-")")
        log(item(good)?.group == .extracted && item(good)?.suggested == true, "really unpacked: \(item(good)?.hint ?? "-")")
        // 量到一半停下
        await Task.detached { for i in 0..<30_000 { write(many + "/\(i % 300)/\(i)", mb: 0.001) } }.value
        age(many, days: 400)
        d.scan()
        for _ in 0..<800 where d.status != .ready && !d.measuring { await pause(0.002) }
        d.stop()
        for _ in 0..<800 where d.isBusy { await pause(0.01) }
        await pause(0.2)
        let half = item(many)
        log(half == nil || (half?.measured == false && half?.suggested == false), "stopped while measuring: \(half.map { "\($0.bytes) measured=\($0.measured) suggested=\($0.suggested)" } ?? "not listed")")
    }

    // MARK: 重影文件

    private static func twins(_ dir: String) async {
        write(dir + "/甲/合同.pdf", mb: 1.02, seed: 61)
        write(dir + "/乙/合同.pdf", mb: 1.02, seed: 61)
        await tools.index.build(.home)
        let m = tools.model(TwinsModel.self) { TwinsModel(tools: tools) }
        m.start()
        await pause(0.2)
        for _ in 0..<1500 where m.isBusy { await pause(0.02) }
        await pause(0.4)
        let found = m.entries.contains { if case .group(let g) = $0 { g.members.contains { $0.path == dir + "/甲/合同.pdf" } } else { false } }
        log(found, "two equal files of 1,020,000 bytes are found by ≥ 1 MB")
    }

    // MARK: 确认表单

    private static func sheet(_ dir: String) async {
        // 三份克隆，前两份已经在废纸篓里
        let one = dir + "/克隆/1.bin"
        write(one, mb: 40, seed: 71)
        for i in 2...3 { clonefile(one, dir + "/克隆/\(i).bin", 0) }
        await tools.index.build(.home)
        for i in 1...2 { if let c = await cand(dir + "/克隆/\(i).bin") { _ = await move([c]) } }
        if let c = await cand(dir + "/克隆/3.bin") {
            var freed: Int64 = -1
            _ = await move([c]) { _ in
                for _ in 0..<200 where tools.trash.pending?.reclaim?.complete != true { await pause(0.02) }
                await pause(0.3)
                freed = tools.trash.pending?.reclaim?.freedAtLeast ?? -1
            }
            log(freed > 39_000_000, "third clone, the other two are in the Trash: frees \(freed)")
        }
        // 扫描之后长大了的
        let vm = dir + "/虚拟机/disk.img"
        write(vm, mb: 10, seed: 81)
        await tools.index.build(.home)
        if let c = await cand(vm) {
            if let h = FileHandle(forWritingAtPath: vm) { h.seekToEndOfFile(); h.write(Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })); try? h.close() }
            var shown: Int64 = 0
            let o = await move([c]) { _ in
                for _ in 0..<200 where tools.trash.pending?.reclaim?.complete != true { await pause(0.02) }
                await pause(0.1)
                shown = tools.trash.pending?.bytes ?? 0
            }
            let entry = tools.journal.entries.last { $0.original == vm }
            log(shown > 29_000_000 && (o?.movedBytes ?? 0) > 29_000_000 && (entry?.bytes ?? 0) > 29_000_000,
                "file grown since the scan: sheet \(shown), outcome \(o?.movedBytes ?? 0), history \(entry?.bytes ?? 0) · \(tools.undo.toast?.detail ?? "-")")
        }
        // 篮子里既有文件夹又有它里面的文件
        write(dir + "/存档/原片.mov", mb: 5)
        let b = tools.basket
        b.clear()
        if let f = await cand(dir + "/存档/原片.mov", bytes: 5_001_216), let d = await cand(dir + "/存档", bytes: 5_001_216) {
            b.add(f)
            b.add(d)
            await pause(0.8)
            log(b.shownCount == 1 && b.shownBytes == 5_001_216 && b.count == 1, "basket counts a file inside a listed folder once: \(b.shownCount) \(b.shownBytes)")
        }
        b.clear()
    }
}

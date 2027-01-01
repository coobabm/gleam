import AppKit
import Foundation

// 自动演示步骤 `selftest:look`：看不见图也用得了、只用键盘也用得了吗。
// 旁白元素的位置对不对、扫完了和放回了有没有说话、键盘焦点在不在该在的地方、按住不放算几次、Esc 关不关得掉表单、
// 提示条收起以后 ⌘Z 还管不管用、放不回去有没有写原因、读不了的文件夹是不是当成了 0 B。
// 按键在进程内造，不发到系统里。只动自己在假家目录里新建的东西，最后收拾干净。

@MainActor
enum LookSelfTest {
    private static func log(_ ok: Bool, _ what: String) {
        FileHandle.standardError.write(Data("look-selftest \(ok ? "ok" : "FAIL") \(what)\n".utf8))
    }

    nonisolated private static var fm: FileManager { .default }
    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    private static func until(_ s: Double = 6, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(s)
        while !done(), Date() < end { await pause(0.02) }
    }

    private static var tools: ToolsModel!
    private static var cleaner: CleanerModel!
    private static var home = ""

    private static func write(_ p: String, mb: Double, seed: UInt64 = 7) {
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var d = Data(count: Int(mb * 1_000_000))
        d.withUnsafeMutableBytes { raw in
            var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
            for i in stride(from: 0, to: raw.count - 7, by: 8) {
                x ^= x << 13; x ^= x >> 7; x ^= x << 17
                raw.storeBytes(of: x, toByteOffset: i, as: UInt64.self)
            }
        }
        fm.createFile(atPath: p, contents: d)
    }

    private static func go(_ p: ToolPage) async {
        cleaner.selection = .tool(p)
        await pause(1.1)
    }

    private static var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }

    private static func cand(_ p: String, _ page: ToolPage = .atlas) -> RemovalCandidate? {
        var st = stat()
        guard lstat(p, &st) == 0 else { return nil }
        return RemovalCandidate.current(path: p, bytes: Int64(st.st_blocks) * 512, page: page)
    }

    /// 移走这几项，点确认，等它做完。
    private static func move(_ cs: [RemovalCandidate]) async {
        async let done = tools.trash.requestMove(cs, purpose: .files)
        await until { tools.trash.pending != nil }
        tools.trash.confirm()
        _ = await done
        await until { !tools.trash.busy }
        await pause(0.4)
    }

    static func run(_ t: ToolsModel, _ c: CleanerModel) async {
        tools = t
        cleaner = c
        guard let h = ToolEnv.fakeHome, let w = await TestMode.showWindow() else { return log(false, "not a fake home, or no window") }
        home = h
        // 前面的步骤留下的表单还没收起来时，星图不接键盘
        await until { w.attachedSheet == nil }
        let dir = home + "/Look-\(Int(Date().timeIntervalSince1970) % 1_000_000)"
        let secret = dir + "/读不了的"
        defer {
            chmod(secret, 0o755)
            try? fm.removeItem(atPath: dir)
        }
        write(dir + "/影片/大片.mov", mb: 61)
        // 大件那一页要有几行才试得了按住不放。克隆不另占地方，各改一个字节，免得算成重影
        for i in 1...3 {
            let p = dir + "/影片/大片 \(i).mov"
            clonefile(dir + "/影片/大片.mov", p, 0)
            if let h = FileHandle(forWritingAtPath: p) { h.write(Data([UInt8(i)])); try? h.close() }
        }
        write(dir + "/小东西/a.txt", mb: 0.01)
        write(secret + "/看不见.mov", mb: 70, seed: 3)
        chmod(secret, 0)
        await atlas(dir, secret)
        await undo(dir)
        await sheets(dir)
        await heldKeys(dir, secret)
        await twins(dir)
        log(true, "done")
    }

    // MARK: 星图：旁白、键盘、查找、读不了

    private static func atlas(_ dir: String, _ secret: String) async {
        let m = tools.model(AtlasModel.self) { AtlasModel(tools: tools) }
        await go(.atlas)
        window?.makeFirstResponder(nil)
        m.startScan()
        await until { m.stage != .ready }
        await until(30) { m.stage == .ready }
        await pause(1.2)
        guard let v = m.mouse, let w = v.window, m.stage == .ready else { return log(false, "the map did not appear") }
        log(Speak.last.hasPrefix("扫描完成，") && Speak.last.contains("至少"), "the end of a scan is announced: \(Speak.last)")
        // 旁白的光标落在哪儿，那儿就得是它念的那个扇区
        let kids = (v.accessibilityChildren() as? [AtlasAccessibility.Element]) ?? []
        let segs = kids.filter { $0.segment != nil }
        let off = segs.filter { e in
            let f = e.accessibilityFrame()
            return v.segment(atScreen: NSPoint(x: f.midX, y: f.midY)) != e.segment
        }
        let screen = w.convertToScreen(v.convert(v.bounds, to: nil))
        log(segs.count > 8 && off.isEmpty, "VoiceOver frames sit on their own segment: \(segs.count - off.count) of \(segs.count)\(off.first.map { " · first wrong: \($0.accessibilityLabel() ?? "-")" } ?? "")")
        log(kids.allSatisfy { screen.contains($0.accessibilityFrame()) }, "all frames are inside the map")
        log(kids.allSatisfy { $0.isAccessibilityEnabled() }, "no element is announced as dimmed")
        // 不用先点一下
        log(w.firstResponder === v, "arrow keys work right after the scan: focus is on \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        AutopilotKeys.press("down")
        await pause(0.3)
        log(m.pointer.active != nil, "an arrow key picks a segment")
        // 按中文名查找
        m.search.open()
        m.search.text = "影片"
        await until { !m.search.hits.isEmpty && !m.search.busy }
        await pause(0.3)
        log(m.search.hits.first?.path == home + "/Movies", "searching 影片 finds ~/Movies first: \(m.search.hits.prefix(2).map { ToolEnv.abbreviate($0.path) })")
        log(m.search.hits.contains { $0.path == dir + "/影片" }, "and the folder that is really called 影片")
        AutopilotKeys.press("esc")
        await until(1) { !m.search.active }
        await pause(0.4)
        log(!m.search.active && w.firstResponder === v, "Esc closes the search and gives the keys back to the map: \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")")
        // 读不了的不是 0 B
        if let hit = await AtlasSearch.find("读不了的", tools.index.index?.handle ?? 0).first {
            log(AtlasText.size(hit.kind, [], hit.bytes) == "读不了", "a locked folder says 读不了, not \(Bytes.format(hit.bytes))")
        } else {
            log(false, "the locked folder is not in the tree")
        }
        log(m.focus.partial, "the home says that some folders cannot be read")
    }

    // MARK: ⌘Z、移走记录、放不回去

    private static func undo(_ dir: String) async {
        await go(.atlas)
        let p = dir + "/影片/大片.mov"
        guard let c = cand(p) else { return log(false, "no file to move") }
        await move([c])
        log(!fm.fileExists(atPath: p), "moved: \(Speak.last)")
        tools.undo.dismissToast()
        await pause(0.4)
        let how = AutopilotKeys.press("cmd+z")
        await until { !tools.undo.restoring && fm.fileExists(atPath: p) }
        log(how == "window" && fm.fileExists(atPath: p), "⌘Z still works when the toast is gone (\(how ?? "-"))")
        await until(2) { Speak.last.hasPrefix("已放回") }
        log(Speak.last.hasPrefix("已放回"), "putting back is announced: \(Speak.last)")
        // 原处有了同名的：说清楚为什么，还能再试
        guard let c2 = cand(p) else { return }
        await move([c2])
        fm.createFile(atPath: p, contents: Data("占位".utf8))
        await tools.undo.undo()
        await pause(0.3)
        let e = tools.journal.entries.last { $0.original == p }
        log(e.flatMap { tools.undo.failures[$0.trashed] } == .nameTaken && tools.undo.canUndo, "not put back: the reason is kept and it can be tried again")
        log(Speak.last.contains("同名"), "and it is announced: \(Speak.last)")
        tools.showHistory = true
        await pause(1)
        log(window?.attachedSheet != nil, "the history opens")
        AutopilotKeys.press("esc")
        await until(2) { window?.attachedSheet == nil }
        log(!tools.showHistory && window?.attachedSheet == nil, "Esc closes the history")
        try? fm.removeItem(atPath: p)
        AutopilotKeys.press("cmd+z")
        await until { !tools.undo.restoring && fm.fileExists(atPath: p) }
        await pause(0.4)
        let size = (try? fm.attributesOfItem(atPath: p))?[.size] as? Int ?? 0
        log(size > 60_000_000 && e.map { tools.undo.failures[$0.trashed] == nil } ?? false,
            "free the name, ⌘Z again: it is back and the reason is gone")
    }

    // MARK: 表单

    private static func sheets(_ dir: String) async {
        guard let c = cand(dir + "/影片/大片.mov") else { return }
        for (key, name) in [("esc", "Esc"), ("return", "Return")] {
            async let o = tools.trash.requestMove([c], purpose: .files)
            await until { tools.trash.pending != nil && window?.attachedSheet != nil }
            await pause(0.5)
            AutopilotKeys.press(key)
            await until(2) { tools.trash.pending == nil }
            let closed = tools.trash.pending == nil
            if !closed { tools.trash.cancel() }
            _ = await o
            await until(2) { window?.attachedSheet == nil }
            log(closed && fm.fileExists(atPath: c.path), "\(name) cancels the confirm sheet, nothing moved")
        }
    }

    // MARK: 按住不放、读不了的文件夹

    private static func heldKeys(_ dir: String, _ secret: String) async {
        let m = tools.model(BulkyModel.self) { BulkyModel(tools: tools) }
        tools.basket.clear()
        // 换排序那一项用的四百个压缩包（克隆，不另占地方）：要多到排一遍比一帧久，新的一批才会比“回到顶上”晚来；
        // 按名字和按大小，第一屏大半不一样，原来的第一行却只往下挪一两行，SwiftUI 就在这种时候守着它不放
        try? fm.createDirectory(atPath: dir + "/长列表", withIntermediateDirectories: true)
        for (rank, n) in ([1003, 1001] + (1004...1400).reversed() + [1002]).enumerated() {
            let p = dir + "/长列表/\(n).zip"
            clonefile(dir + "/影片/大片.mov", p, 0)
            guard let h = FileHandle(forWritingAtPath: p) else { continue }
            h.write(Data([UInt8(n % 251), UInt8(n / 251)]))
            try? h.truncate(atOffset: UInt64(60_000_000 - rank * 20_000))
            try? h.close()
        }
        await go(.bulky)
        m.show(.big)
        await tools.index.build(.home)
        await until(5) { m.loaded && m.unreadable != nil }
        await pause(0.6)
        log(m.unreadable?.bulky.contains("读不了") == true, "large files say what could not be read: \(m.unreadable?.bulky ?? "nothing")")
        log(Speak.last.contains("找到") && Speak.last.contains("读不了"), "the end of the scan is announced: \(Speak.last)")
        guard m.rows.count > 3 else { return log(false, "not enough rows") }
        let t = CACurrentMediaTime()
        await AutopilotKeys.hold("down", repeats: 24)
        let ticks = Sound.ticks(since: t), gaps = zip(ticks.dropFirst(), ticks).map { $0 - $1 }
        log(ticks.count > 2 && (gaps.min() ?? 1) >= 0.05,
            "a held arrow key ticks calmly: \(ticks.count) ticks, closest \(Int((gaps.min() ?? 0) * 1000)) ms")
        let before = tools.basket.count
        await AutopilotKeys.hold("return", repeats: 21)
        await pause(0.8)
        log(tools.basket.count == before + 1, "a held Return counts once: basket \(before) → \(tools.basket.count)")
        await AutopilotKeys.hold("return", repeats: 21)
        await pause(0.8)
        log(tools.basket.count == before, "and once more takes it out")
        tools.basket.clear()
        await sorting(m)
    }

    /// 换了排序就回到顶上。守着原来的第一行不动的话，“最大的”开头看到的就不是最大的。
    private static func sorting(_ m: BulkyModel) async {
        var moved = 0, far: CGFloat = 0
        m.update { $0.kind = .archive }
        await pause(0.9)
        for s in [BulkySort.name, .size, .name, .size] {
            let first = m.rows.first?.id
            m.update { $0.sort = s }
            await pause(0.9)
            if m.rows.first?.id != first { moved += 1 }
            far = max(far, ScrollProbe.offset ?? 0)
        }
        log(moved > 1 && ScrollProbe.offset != nil && far < 20, "a new order starts at the top: first row changed \(moved) times, at most \(Int(far)) pt away")
        m.resetFilter()
    }

    // MARK: 重影：选的文件夹里没什么可比的

    private static func twins(_ dir: String) async {
        let m = tools.model(TwinsModel.self) { TwinsModel(tools: tools) }
        await go(.twins)
        m.search(in: dir + "/小东西")
        await pause(0.2)
        await until(20) { !m.isBusy }
        await pause(0.5)
        log(m.bare == .small && m.phase == .ready, "a folder without large files is not an error: \(m.bare?.title ?? "-")")
        log(Speak.last.hasPrefix(TwinsModel.Bare.small.title), "and it is announced: \(Speak.last)")
        m.set(scope: .home)
        await pause(0.2)
        await until(60) { !m.isBusy }
        await pause(0.4)
        log(m.bare == nil && m.phase == .ready && m.groupCount > 0, "changing the place searches again: \(m.groupCount) groups")
    }
}

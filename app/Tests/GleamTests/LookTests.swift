import SwiftUI
import XCTest
@testable import Gleam

/// 看得清、说得对：按钮上的字和底色差多少，名字、大小、说明怎么写，撤销留多久。
/// 旁白的位置、键盘、表单要有窗口才查得了，在应用里自检（selftest:look）。
@MainActor
final class LookTests: XCTestCase {
    override class func setUp() { setenv("GLEAM_BACKGROUND", "1", 1) }

    // MARK: 主按钮

    /// 用到的每一种颜色：平时至少 4.5:1，增强对比度时至少 7:1。渐变的两头都算，鼠标停在上面（提亮）也算。
    func testMainButtonsAreReadable() {
        let palettes: [Palette] = [.idle, .scanning, .results, .cleaning, .done, .atlas, .bulky, .twins, .video, .apps, .orphans, .startup]
        var tints = palettes.flatMap { [$0.glow, $0.accent] } + ToolPage.allCases.flatMap { [$0.tint, $0.palette.glow] }
        tints += [.destructive, Color(hex: 0xF59E0B), Color(hex: 0x10B981), Color(hex: 0xC026D3), Color(hex: 0xD97706)]
        tints += [.white, .black, .red, .blue, .yellow] // 以后换成别的颜色也不会看不清
        for t in tints {
            for (high, least) in [(false, 4.5), (true, 7.0)] {
                let i = TintInk.of(t, high: high)
                for end in [i.top, i.bottom] {
                    XCTAssertGreaterThanOrEqual(i.text.contrast(end), least, "\(t) high=\(high)")
                    if i.darkText { XCTAssertGreaterThanOrEqual(i.text.contrast(end.lightened(to: min(1, end.luminance * 1.1))), least, "\(t) hover") }
                }
            }
        }
        // 颜色还是那个颜色：青色的按钮没有变成灰的
        let cyan = TintInk.of(Palette.atlas.glow)
        XCTAssertGreaterThan(cyan.bottom.b, cyan.bottom.r * 2)
    }

    /// 每行一个勾，滚动时会一直算：一次不能超过 50 微秒。
    func testInkIsCheap() {
        let t = Date()
        for _ in 0..<2000 { _ = TintInk.of(Palette.atlas.glow) }
        checkSpeed(Date().timeIntervalSince(t) / 2, under: 0.05)
    }

    /// 胶片增减一格时，整条不能交叉淡化：以前扫描时每张卡片都画两遍，名字叠在一起。
    func testFilmStripDoesNotFadeAsAWhole() {
        let v = FilmReelView(frame: NSRect(x: 0, y: 0, width: 600, height: 120))
        let strips = (v.layer?.sublayers ?? []).filter { $0.actions?["sublayers"] is NSNull }
        XCTAssertEqual(strips.count, 1)
    }

    // MARK: 说法

    func testSizesThatAreNotKnownAreNotZero() {
        XCTAssertEqual(AtlasText.size(.denied, [], 0), "读不了")
        XCTAssertEqual(AtlasText.size(.locked, [], 0), "需要授权")
        XCTAssertEqual(AtlasText.size(.mount, [], 0), "另一个磁盘")
        XCTAssertEqual(AtlasText.size(.file, .dataless, 0), "在云端")
        XCTAssertEqual(AtlasText.size(.file, [], 0), Bytes.format(0))
        XCTAssertEqual(AtlasText.size(.denied, [], 2_000_000), Bytes.format(2_000_000), "读到了一部分的照实写")
        XCTAssertTrue(AtlasText.spokenSize(.denied, [], 0, share: 0, of: "").contains("不知道有多大"))
        XCTAssertFalse(AtlasText.spokenSize(.dir, [], 5_000_000, share: 0.5, of: "这一层").contains("不知道"))
    }

    /// 读不了的文件夹：说是哪一个、有几个；桌面、文稿、下载去「文件和文件夹」里打开，别的去完全磁盘访问。
    func testUnreadableFoldersAreNamed() {
        let dl = ToolEnv.home + "/Downloads"
        func shut(_ n: Int, _ paths: [String], _ access: PermissionGate.Access) -> Unreadable? {
            Unreadable(count: n, folders: paths.map { .init(path: $0) }, fullDisk: access)
        }
        XCTAssertNil(shut(0, [], .denied))
        let one = shut(1, [dl], .granted)
        XCTAssertEqual(one?.bulky, "“\(AtlasNames.title(path: dl))”读不了，里面的大文件不在这里。")
        XCTAssertEqual(one?.settings, .filesAndFolders)
        let many = shut(3, ["/x/a", "/x/b"], .denied)
        XCTAssertEqual(many?.bulky, "“a”等 3 个文件夹读不了，里面的大文件不在这里。")
        XCTAssertEqual(many?.settings, .fullDisk)
        XCTAssertNil(shut(1, ["/x/a"], .granted)?.settings, "权限已经有了，去系统设置也没用")
        XCTAssertEqual(BulkyFilter().emptyText(unreadable: true).contains("能读到的地方"), true)
        // 重影文件：有文件夹没看到，就不能说「没找到」
        var g = TwinGaps()
        XCTAssertEqual(g.nothing, "没找到重影文件")
        g.folders = one
        XCTAssertEqual(g.nothing, "看得到的地方没有重影文件")
        XCTAssertEqual(g.note, "“\(AtlasNames.title(path: dl))”读不了，没有比")
    }

    func testEngineAnswerCarriesUnreadableFolders() throws {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase // 和 ToolEngine 一样
        let r = try d.decode(FilesResult.self, from: Data(#"{"items":[],"unreadable_count":7,"unreadable":["/h/a"],"unreadable_ids":[9]}"#.utf8))
        XCTAssertEqual(r.unreadableCount, 7)
        XCTAssertEqual(Unreadable(r, fullDisk: .granted)?.folders, [.init(path: "/h/a", node: 9)])
        let old = try d.decode(FilesResult.self, from: Data(#"{"items":[]}"#.utf8))
        XCTAssertEqual(old.unreadableCount, 0, "老的结果里没有这一项")
    }

    /// 忙的时候说为什么忙，不说开机多久。
    func testBusyHeadlineSaysWhy() {
        let h = MonitorHeadline.make(MonitorHarness.fixture("busy"), uptime: 39 * 86400)
        XCTAssertTrue(h.detail.hasPrefix("CPU 用了 "), h.detail)
        XCTAssertFalse(h.detail.contains("开机"), h.detail)
    }

    /// 菜单栏上告急的那块：字和菜单栏差 7:1 以上，光球差 3:1 以上；不知道菜单栏深浅时交给系统上色。
    func testAlarmLabelIsReadableOnBothBars() throws {
        XCTAssertTrue(MonitorLabelImage.image(LabelSnapshot(tone: .critical)).isTemplate)
        XCTAssertTrue(MonitorLabelImage.image(LabelSnapshot(), dark: false).isTemplate)
        for (n, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true), (.vibrantLight, false), (.vibrantDark, true)] {
            XCTAssertEqual(MenuBarShade.isDark(try XCTUnwrap(NSAppearance(named: n))), dark, n.rawValue)
        }
        for tone in [MonitorTone.warning, .critical] {
            for (dark, white) in [(true, 0.16), (false, 0.92)] {
                let img = MonitorLabelImage.image(LabelSnapshot(lines: ["MMMM"], widest: ["MMMM"], tone: tone), dark: dark)
                XCTAssertFalse(img.isTemplate)
                let w = Int(img.size.width) * 4, h = Int(img.size.height) * 4
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                // 画的时候的外观故意反着给：颜色不能跟着它走
                NSAppearance(named: dark ? .aqua : .darkAqua)?.performAsCurrentDrawingAppearance {
                    NSColor(srgbRed: white, green: white, blue: white, alpha: 1).setFill()
                    NSRect(x: 0, y: 0, width: w, height: h).fill()
                    img.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
                }
                NSGraphicsContext.restoreGraphicsState()
                func best(_ xs: Range<Int>) -> Double {
                    let bar = LinearRGB(Color(.sRGB, white: white))
                    var c = xs.flatMap { x in (0..<h).compactMap { rep.colorAt(x: x, y: $0) } }
                        .map { LinearRGB(Color(.sRGB, red: $0.redComponent, green: $0.greenComponent, blue: $0.blueComponent)).contrast(bar) }
                    c.sort()
                    return c[c.count * 97 / 100]
                }
                XCTAssertGreaterThan(best(0..<14 * 4), 3, "orb \(tone) dark=\(dark)")
                XCTAssertGreaterThan(best(20 * 4..<w), 7, "text \(tone) dark=\(dark)")
            }
        }
    }

    // MARK: 撤销

    private struct Mover: TrashMoving {
        func trash(_ url: URL) throws -> URL { url }
        func restore(_ trashed: String, to original: String) throws { try PutBack.move(trashed, to: original) }
    }

    /// 提示条收起以后还能撤销；放不回去的留着原因和再试的机会；废纸篓清倒了就不再提。
    func testUndoOutlivesTheToast() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gleam-look-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appendingPathComponent("t"), home = dir.appendingPathComponent("h")
        for d in [trash, home] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        func entry(_ n: String) throws -> JournalEntry {
            let from = trash.appendingPathComponent(n)
            try Data("x".utf8).write(to: from)
            var st = stat(), pst = stat()
            lstat(from.path, &st)
            lstat(home.path, &pst)
            return JournalEntry(batch: "b", original: home.appendingPathComponent(n).path, trashed: from.path, bytes: 1, at: 0, purpose: .files,
                                page: "atlas", parentDev: Int64(pst.st_dev), parentIno: UInt64(pst.st_ino), dev: Int64(st.st_dev), ino: UInt64(st.st_ino))
        }
        let undo = UndoCenter(mover: Mover())
        let a = try entry("a"), b = try entry("b")
        undo.offer([a, b], page: .atlas)
        undo.dismissToast()
        XCTAssertTrue(undo.canUndo)
        try Data("占位".utf8).write(to: URL(fileURLWithPath: b.original))
        await undo.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.original))
        XCTAssertEqual(undo.failures, [b.trashed: .nameTaken])
        XCTAssertEqual(undo.last?.entries.map(\.trashed), [b.trashed], "没放回去的那一项还能再试")
        try FileManager.default.removeItem(atPath: b.original)
        await undo.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.original))
        XCTAssertTrue(undo.failures.isEmpty)
        XCTAssertFalse(undo.canUndo)
        let c = try entry("c")
        undo.offer([c], page: .atlas)
        undo.forget([c.trashed])
        XCTAssertFalse(undo.canUndo, "已经清倒了")
        XCTAssertNil(undo.toast, "提示条上也不再写着「撤销」")
    }

    // MARK: 每一页都走同一份

    /// 看源码：有些毛病一页一页地犯，修好一页，新加的一页又会带进来。只看应用自己的代码，不看自检和假引擎。
    private static let sources: [(String, String)] = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Gleam")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.filter { u in u.pathExtension == "swift" && !["SelfTest", "Fake", "Fixtures", "Harness", "Autopilot"].contains { u.lastPathComponent.contains($0) } }
            .compactMap { u in (try? String(contentsOf: u, encoding: .utf8)).map { (u.lastPathComponent, $0) } }
    }()

    private func forbid(_ pattern: String, except files: Set<String> = [], unless ok: String? = nil, _ why: String) throws {
        let re = try NSRegularExpression(pattern: pattern)
        for (f, text) in Self.sources where !files.contains(f) {
            let s = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: s.length)) {
                let line = s.substring(with: s.lineRange(for: m.range)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.hasPrefix("//"), ok.map({ !line.contains($0) }) ?? true { XCTFail("\(f) \(why): \(line)") }
            }
        }
    }

    func testPagesUseTheSharedPieces() throws {
        XCTAssertGreaterThan(Self.sources.count, 80)
        // 减少动态效果：滑动和缩放的出场要么用 .shift、.pop（自己会看设置），要么同一行里判断过
        try forbid(#"combined\(with: \.(offset|scale|move)|transition\(\.(scale|move|slide|push|offset)"#, unless: "reduceMotion ?", "moves even with reduce motion")
        try forbid(#"matchedGeometryEffect\("#, except: ["Access.swift"], "use slidingMark")
        // 按住不放：勾选、快速查看只算一次；嗒声有间隔
        try forbid(#"onKeyPress\((\.space|\.return|KeyEquivalent)"#, "use onKeyOnce")
        try forbid(#"Sound\.play\(\.tick\)"#, except: ["Access.swift"], "use Sound.tick()")
        // 旁白：说了什么要记得下来，自检才查得到
        try forbid(#"AccessibilityNotification\.Announcement"#, except: ["Access.swift", "Model.swift"], "use Speak.say")
        // 表单：底色和 Esc 只写一份
        try forbid(#"0x0B0F1C"#, except: ["SheetChrome.swift"], "use toolSheet")
        // 图标弹一下用 Bounce：系统的 bounce 逐帧重画，每一帧主线程都要停下来等屏幕
        try forbid(#"symbolEffect\(\.bounce"#, "use Bounce")
        // 一直在动的用 Paced：窗口里只要有一条时间轴在走，SwiftUI 每一帧都把整个窗口排一遍，页面停着也占两到四成 CPU。
        // 例外的这几处只在动作的那一会儿走，或者一秒才走一下
        try forbid(#"TimelineView\(\.(animation|periodic)"#, except: ["Orb.swift", "AtlasCanvas.swift", "TwinCore.swift", "AppDissolve.swift",
                                                                      "TrashConfirmSheet.swift", "VideoSheets.swift"], "use Paced")
        // 数字：上千的要有分隔号，每一页都一样（136,500，不是 136500）
        try forbid(#"\\\([A-Za-z_$][\w.$]*(?<!limit)\) (项|组|个文件|个小文件|个空项目)"#, unless: "formatted", "group the digits")
    }

    /// Staged 的闭包轮到了才执行，那时读到的 @State、@FocusState 是建它时的旧值，以后变了也不更新：
    /// 键盘停在哪一行就不会亮。要先在外面读成常量。
    func testLateContentReadsNoState() throws {
        let state = try NSRegularExpression(pattern: #"@(?:State|FocusState)(?: private)? var (\w+)"#)
        var blocks = 0
        for (f, text) in Self.sources where !f.hasSuffix("Components.swift") {
            let s = text as NSString, all = NSRange(location: 0, length: s.length)
            let names = Set(state.matches(in: text, range: all).map { s.substring(with: $0.range(at: 1)) })
            var from = text.startIndex
            while let call = text.range(of: "Staged(", range: from..<text.endIndex) {
                from = call.upperBound
                guard let open = text[from...].firstIndex(of: "{") else { break }
                var depth = 0, end = open
                for i in text[open...].indices {
                    if text[i] == "{" { depth += 1 } else if text[i] == "}" { depth -= 1 }
                    if depth == 0 { end = i; break }
                }
                blocks += 1
                let body = String(text[open...end])
                for n in names {
                    // 赋值（focus = e.id）和绑定（$focus）不算读
                    let read = try NSRegularExpression(pattern: #"(?<![\w.$])"# + n + #"\b(?!\s*(=[^=]|:))"#)
                    XCTAssertNil(read.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)), "\(f): \(n) is read inside Staged")
                }
            }
        }
        XCTAssertGreaterThan(blocks, 5)
    }

    func testFolderNames() {
        XCTAssertEqual(ToolEnv.folder(of: ToolEnv.home + "/a.mov"), "个人文件夹")
        XCTAssertEqual(ToolEnv.folder(of: ToolEnv.home + "/Movies/a.mov"), "~/Movies")
        XCTAssertEqual(ToolEnv.folder(of: "/Library/x"), "/Library")
    }

    /// 窄窗口里话可以少说，数字不能少。
    func testShortTextsKeepTheNumber() {
        var t = VideoTrash()
        XCTAssertEqual(t.text(short: true), "没有权限看废纸篓")
        t.bytes = 153_000_000
        t.atLeast = true
        for short in [true, false] { XCTAssertTrue(t.text(short: short).hasSuffix("至少 " + Bytes.format(t.bytes)), t.text(short: short)) }
        XCTAssertLessThan(t.text(short: true).count, t.text().count)
    }
}

import XCTest
@testable import Gleam

/// 快慢要看电脑忙不忙：平时只打印，设了 GLEAM_SPEED=1 才当成错误。
func checkSpeed(_ ms: Double, under limit: Double, file: StaticString = #filePath, line: UInt = #line) {
    print(String(format: "speed %.3f ms (limit %.3f)", ms, limit))
    if ProcessInfo.processInfo.environment["GLEAM_SPEED"] == "1" { XCTAssertLessThan(ms, limit, file: file, line: line) }
}

/// 各页的数字和说法对得上：东西走了、回来了每一页都知道；没查过的、不知道大小的不说成确定的。
/// 用真引擎、真页面的那一遍在应用里自检（selftest:numbers）。
@MainActor
final class NumbersTests: XCTestCase {
    override class func setUp() { setenv("GLEAM_BACKGROUND", "1", 1) }

    // MARK: 跟着走

    private final class Page: ToolPageModel {
        var heard: [SpaceChange] = []
        func rescan() {}
        func stop() {}
        var isBusy: Bool { false }
        var badge: String? { nil }
        func follow(_ change: SpaceChange) { heard.append(change) }
    }

    /// 每一种变化都告诉每一个登记过的页面，不管是哪一页做的、那一页开没开着。
    func testEveryPageHearsEveryChange() async {
        let tools = ToolsModel()
        let pages = ToolPage.allCases.map { p in (p, Page()) }
        for (p, m) in pages { tools.register(m, for: p) }
        let item = SpaceChange.Item(path: "/h/a", trashed: "/h/.Trash/a", ino: 7, bytes: 10, page: .twins)
        tools.changed(SpaceChange(.trashed, [item]))
        XCTAssertTrue(pages.allSatisfy { $0.1.heard.isEmpty }, "等到 sink 的打点才收起")
        // 打点之前就撤销了：先说移走，再说放回
        tools.changed(SpaceChange(.restored, [item]))
        for (p, m) in pages { XCTAssertEqual(m.heard.map(\.kind), [.trashed, .restored], p.rawValue) }
        for k in [SpaceChange.Kind.cleaned, .missing, .emptied] { tools.changed(SpaceChange(k, [item])) }
        for (p, m) in pages { XCTAssertEqual(m.heard.map(\.kind), [.trashed, .restored, .cleaned, .missing, .emptied], p.rawValue) }
        tools.changed(SpaceChange(.cleaned, []))
        XCTAssertEqual(pages[0].1.heard.count, 5, "什么都没变就不用说")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(pages[0].1.heard.count, 5, "同一件事不说两遍")
    }

    func testTheBasketLetsGoOfWhatLeft() {
        let tools = ToolsModel()
        tools.basket.add([cand("/h/a/b/c", 5), cand("/h/ab", 6)])
        tools.changed(SpaceChange(.cleaned, [.init(path: "/h/a")]))
        XCTAssertEqual(tools.basket.items.map(\.path), ["/h/ab"])
    }

    func testChangeKnowsWhatIsInside() {
        let c = SpaceChange(.trashed, [.init(path: "/h/x/1", bytes: 10), .init(path: "/h/x/y/2", bytes: 20), .init(path: "/h/xy", bytes: 40)])
        XCTAssertEqual(c.delta(inside: "/h/x"), -30)
        XCTAssertEqual(c.delta(inside: "/h/x/y"), -20)
        XCTAssertEqual(c.delta(inside: "/h"), -70)
        XCTAssertEqual(c.delta(inside: "/h/xy"), 0, "它自己走了，不是里面少了")
        XCTAssertTrue(c.covering.covers("/h/xy/deep/file") && c.covering.covers("/h/x/1") && !c.covering.covers("/h/x"))
        XCTAssertFalse(c.covering.covers("/h/xyz"))
        XCTAssertEqual(SpaceChange(.restored, c.items).delta(inside: "/h/x"), 30)
        // 移到废纸篓只是换地方，清倒、清理才是没有了
        let i = SpaceChange.Item(path: "/h/a", trashed: "/h/.Trash/a", ino: 7, bytes: 10)
        func move(_ k: SpaceChange.Kind) -> [String?] { SpaceChange(k, [i]).moves.flatMap { [$0.from, $0.to] } }
        XCTAssertEqual(move(.trashed), ["/h/a", "/h/.Trash/a"])
        XCTAssertEqual(move(.restored), ["/h/.Trash/a", "/h/a"])
        XCTAssertEqual(move(.emptied), ["/h/.Trash/a", nil])
        XCTAssertEqual(move(.cleaned), ["/h/a", nil])
    }

    /// 先取整再选单位：不出现「1000 MB」「100.0 MB」。
    func testSizesAreRoundedBeforeTheUnitIsChosen() {
        for (n, s) in [(0, "0 B"), (999, "999 B"), (1000, "1.0 KB"), (999_499, "999 KB"), (999_500, "1.0 MB"), (99_940_000, "99.9 MB"),
                       (99_960_000, "100 MB"), (999_400_000, "999 MB"), (999_500_000, "1.0 GB"), (12_345_000_000, "12.3 GB")] as [(Int64, String)] {
            XCTAssertEqual(Bytes.format(n), s)
        }
    }

    func testFiveThousandItemsAreCheap() {
        let items = (0..<5000).map { SpaceChange.Item(path: "/Users/demo/Library/Caches/com.example.\($0 % 40)/deep/folder/\($0).bin", bytes: 1) }
        let rows = (0..<10_000).map { "/Users/demo/Library/Application Support/com.example.\($0)/data" }
        let start = DispatchTime.now().uptimeNanoseconds
        let c = SpaceChange(.cleaned, items)
        XCTAssertFalse(rows.contains { c.covering.covers($0) || c.delta(inside: $0) != 0 })
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        checkSpeed(ms, under: 250) // 调试版；正式版约 10 ms
    }

    private func cand(_ p: String, _ bytes: Int64, page: ToolPage = .atlas) -> RemovalCandidate {
        RemovalCandidate(path: p, dev: 1, ino: 1, bytes: bytes, page: page)
    }

    func testBasketCountsWhatIsInsideAnotherItemOnce() {
        let b = MoveBasket()
        b.add([cand("/h/a/film.mov", 5), cand("/h/other", 1)])
        XCTAssertEqual([b.count, Int(b.bytes)], [2, 6])
        b.add([cand("/h/a", 7)])
        XCTAssertEqual([b.count, Int(b.bytes)], [2, 8])
        XCTAssertEqual(b.nested, ["/h/a/film.mov"])
        b.remove(paths: ["/h/a"])
        XCTAssertEqual([b.count, Int(b.bytes)], [2, 6], "文件夹拿出来以后，里面的又单独算")
    }

    // MARK: 下载角落

    private let day: Int64 = 86_400
    private let now: Int64 = 1_800_000_000

    private func download(_ name: String, dir: Bool = false, days: Int64, bytes: Int64 = 1_000_000, measured: Bool = true, inner: Int64 = 0,
                          unpacked: Bool = false, source: String? = nil, beside: [DownloadItem.Neighbor] = []) -> DownloadItem {
        var i = DownloadItem(path: "/d/" + name, name: name, isDir: dir, bytes: bytes, measured: measured, inner: inner, added: now - days * day,
                             mtime: now - days * day, lastUsed: 0, links: 1, dev: 1, ino: 1)
        (i.unpacked, i.source) = (unpacked, source)
        i.classify(dirs: Dictionary(uniqueKeysWithValues: beside.map { ($0.name.lowercased(), $0) }), installed: InstalledNames(names: []), now: now)
        return i
    }

    func testAFolderInUseIsNotOld() {
        let idle = download("项目", dir: true, days: 400)
        XCTAssertTrue(idle.group == .stale && idle.suggested)
        XCTAssertNil(download("项目", dir: true, days: 400, inner: now - 3600).group, "里面刚改过")
        // 没量完就不知道里面的情况：不下结论
        let half = download("项目", dir: true, days: 400, bytes: 0, measured: false)
        XCTAssertTrue(half.group == nil && !half.suggested)
        XCTAssertTrue(half.rowModel(now: Date(), measuring: false).dateText.contains("没量完"))
        XCTAssertTrue(half.rowModel(now: Date(), measuring: true).dateText.contains("正在算大小"))
    }

    /// 逐个文件对得上才算解压过；压缩包和解压出来的文件夹只建议移走一个。
    func testOnlyOneOfTheTwoIsSuggested() {
        let folder = DownloadItem.Neighbor(name: "报告")
        let zip = download("报告.zip", days: 200, unpacked: true, beside: [folder])
        XCTAssertTrue(zip.group == .extracted && zip.suggested && zip.hint == "已解压到“报告”")
        let out = download("报告", dir: true, days: 200, beside: [.init(name: "报告", from: "报告.zip")])
        XCTAssertTrue(out.group == .stale && !out.suggested && out.hint == "从“报告.zip”解压出来的", "\(out)")
        XCTAssertTrue(download("报告", dir: true, days: 200, beside: [folder]).suggested, "压缩包不在了，它就是一个普通的旧文件夹")
        // 旁边有同名的文件夹、里面对不上：不说解压过，也不替用户勾
        let unsure = download("报告.zip", days: 200, beside: [folder])
        XCTAssertTrue(unsure.group == .stale && !unsure.suggested && unsure.hint == "旁边有同名文件夹")
        XCTAssertNil(download("报告.zip", days: 20, unpacked: true).group, "文件夹移走了，就不再是解压过的")
    }

    /// 自己做的磁盘映像（备份、保险箱）没有下载来源，也对不上装着的应用：不当安装包建议移走。
    func testOwnDiskImagesAreNotInstallers() {
        let mine = download("2019 照片备份.dmg", days: 100)
        XCTAssertTrue(mine.group == .installer && !mine.suggested && mine.hint == "说不准是不是安装包")
        XCTAssertFalse(download("家庭录像.iso", days: 400).suggested)
        XCTAssertTrue(download("Tool-1.2.dmg", days: 100, source: "example.com").suggested)
        XCTAssertTrue(download("Tool-1.2.pkg", days: 100).suggested, "这些格式只会是安装包")
    }

    // MARK: 说法

    func testDatesFollowTheCalendar() {
        let zone = TimeZone(identifier: "Asia/Seoul")!
        func at(_ s: String) -> Date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = "yyyy-MM-dd HH:mm"
            return f.date(from: s)!
        }
        let now = at("2026-12-22 17:40")
        func ago(_ s: String) -> String { RelativeDate.ago(at(s), now: now, zone: zone) }
        XCTAssertEqual(ago("2026-12-22 00:01"), "今天")
        XCTAssertEqual(ago("2026-12-21 22:28"), "昨天")
        XCTAssertEqual(ago("2026-12-20 23:59"), "2 天前")
        XCTAssertEqual(ago("2026-12-22 21:00"), "今天", "今天晚些时候")
        XCTAssertTrue(ago("2027-01-31 10:00").contains("2027") && !ago("2027-01-31 10:00").contains("前"))
        XCTAssertEqual(ago("2026-11-01 10:00"), "1 个月前")
        XCTAssertEqual(ago("2024-12-01 10:00"), "2 年前")
    }

    func testNothingFoundSaysWhatWasNotLookedAt() {
        var f = BulkyFilter()
        f.includeLibrary = false
        f.includeCloud = false
        XCTAssertEqual(f.emptyText(), "除资源库和云盘外，没有超过 50 MB 的文件。")
        XCTAssertNotNil(f.wideAction)
        f.includeLibrary = true
        XCTAssertEqual(f.emptyText(), "除云盘外，没有超过 50 MB 的文件。")
        f.includeCloud = true
        XCTAssertEqual(f.emptyText(), "个人文件夹里没有超过 50 MB 的文件。")
        XCTAssertNil(f.wideAction)

        var g = TwinGaps()
        XCTAssertNil(g.note)
        XCTAssertTrue(TwinGaps.skipped(library: true).contains("资源库") && TwinGaps.skipped(library: false).contains("隐藏文件夹") && TwinGaps.skipped(library: false).contains("只在云端"))
        g.unreadable = 3
        XCTAssertEqual(g.note, "有 3 个文件读不了，没有比")
        XCTAssertEqual(g.nothing, "看得到的地方没有重影文件")
        g.truncated = true
        XCTAssertEqual(g.note, "文件太多，只比了一部分")
        XCTAssertLessThanOrEqual(IndexBuildRequest(root: "/h", home: "/h", mode: "home", job: 1, lockedRoots: []).keepFileMin, TwinsModel.sizes[0],
                                 "树里留下的文件不能比页面上能选的最小尺寸大")
    }

    private func app(_ items: [(String, Int64, String?)]) -> ListedApp {
        let e = ListedApp(InstalledApp(path: "/Applications/Demo.app", bundleID: "com.example.Demo", name: "Demo", matchNames: [], version: "", dev: 1, ino: 2,
                                       modified: Date(), movable: true))
        e.bundleBytes = 1_000_000
        e.apply(AppLeftovers(bundleId: "com.example.Demo", items: items.map { i in
            Leftover(path: ToolEnv.home + "/Library/" + i.0, kind: "container", match: "exact", confidence: "high", preselect: i.2 == nil, bytes: i.1,
                     files: 1, mtime: 0, dev: 1, ino: 1, note: i.2)
        }, readonly: []))
        return e
    }

    func testUnknownSizesAreSaidOutLoud() {
        XCTAssertEqual(app([("Containers/a", 500_000, nil)]).totalText, Bytes.format(1_500_000))
        let e = app([("Containers/a", 500_000, nil), ("Containers/b", 0, "needs_fda")])
        XCTAssertEqual(e.hidden, 1)
        XCTAssertEqual(e.totalText, "至少 " + Bytes.format(1_500_000))
    }

    func testAppFollowsMovesMadeElsewhere() {
        let e = app([("Containers/a", 500_000, nil), ("Caches/a", 300_000, nil)]), lib = ToolEnv.home + "/Library/"
        XCTAssertFalse(e.follow(SpaceChange(.trashed, [.init(path: lib + "Containers/ab", bytes: 9)])))
        // 里面的一个文件走了：大小变小；整个走了：行没了、勾也没了；放回来大小回来
        XCTAssertTrue(e.follow(SpaceChange(.trashed, [.init(path: lib + "Containers/a/x", bytes: 100_000)])))
        XCTAssertEqual(e.dataBytes, 700_000)
        XCTAssertTrue(e.follow(SpaceChange(.cleaned, [.init(path: lib + "Caches")])))
        XCTAssertEqual(e.dataBytes, 400_000)
        XCTAssertEqual(e.checked, [lib + "Containers/a"])
        XCTAssertTrue(e.taken.contains(lib + "Caches/a"))
        XCTAssertTrue(e.follow(SpaceChange(.restored, [.init(path: lib + "Containers/a/x", bytes: 100_000)])))
        XCTAssertEqual(e.dataBytes, 500_000)
    }

    func testMemoryGaugeDoesNotCallUseAPressure() {
        var s = MonitorSample()
        s.memory = MemoryReading(used: 72, total: 100, app: 50, wired: 10, compressed: 12, swapUsed: 0, pressure: .normal)
        let d = GaugeDisplay.make(.memory, s)
        XCTAssertEqual(d.percent, 72)
        XCTAssertEqual(d.first, "压力正常")
        XCTAssertTrue(d.spoken.hasPrefix("已用"))
    }

    // MARK: 视频工程

    /// 一句话里写了总数、下面只列几个例子时，不能再写「还有几处」：数对不上。
    func testExamplesDoNotContradictTheCount() throws {
        let five = (1...5).map { "/h/\($0)" }
        XCTAssertTrue(VideoGate.question("refs_cloud", refs: five, clouds: 12_500).examples)
        XCTAssertFalse(VideoGate.question("refs_cloud", refs: five, clouds: 5).examples)
        func git(_ n: Int) throws -> VideoGit {
            VideoGit(try ToolJSON.decoder.decode(VideoWire.Git.self, from: Data(#"{"path":"/h","ignored":\#(n),"ignored_some":["/h/1","/h/2","/h/3","/h/4","/h/5"]}"#.utf8)))
        }
        let many = try VideoGate.question("git_ignored", git: [git(9)]), few = try VideoGate.question("git_ignored", git: [git(5)])
        XCTAssertTrue(many.examples && many.text.contains("9 样") && many.refs.count == 5)
        XCTAssertFalse(few.examples)
        XCTAssertEqual(VideoGate.button(0, whole: false, freed: 0, upTo: false), "移到废纸篓")
        XCTAssertEqual(VideoGate.button(1, whole: true, freed: 0, upTo: false), "移到废纸篓", "不写「移走 0 B」")
        XCTAssertEqual(VideoGate.button(1, whole: true, freed: 5_000_000, upTo: true), "移走 最多 5.0 MB")
        XCTAssertEqual(VideoGate.button(3, whole: false, freed: 0, upTo: false), "移走 3 项")
        XCTAssertEqual(VideoGate.button(3, whole: false, freed: 5_000_000, upTo: false), "移走 3 项 · 5.0 MB")
    }

    func testVideoWording() {
        XCTAssertTrue(bigger(5, 5, "v2", "v10") && !bigger(5, 5, "v10", "v2") && bigger(6, 5, "z", "a"))
        var t = VideoTrash()
        XCTAssertEqual(t.about, "")
        t.atLeast = true
        XCTAssertEqual(t.about, "至少 ")
        t.upTo = true
        XCTAssertEqual(t.about, "大约 ")
        t.atLeast = false
        XCTAssertEqual(t.about, "最多 ")
    }
}

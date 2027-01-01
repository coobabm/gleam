import XCTest
@testable import Gleam

/// 智能清理里不用开窗口就能测的部分：引擎 JSON 的解码、合计、每一行的字、确认框的字。
@MainActor
final class CleanerTests: XCTestCase {
    /// 勾选会放音效：按后台测试模式跑，不出声。
    override class func setUp() { setenv("GLEAM_BACKGROUND", "1", 1) }

    private func item(_ name: String, _ group: String = "app_cache", bytes: Int64 = 100, reclaimable: Int64? = nil,
                      shared: Int64 = 0, selected: Bool = true, note: String? = nil, reason: String? = nil,
                      viewOnly: Bool = false, hasModels: Bool = false, modified: Int64? = nil, path: String? = nil) -> ScanItem {
        ScanItem(path: path ?? "/h/\(name)", name: name, group: group, bytes: bytes, reclaimable: reclaimable, sharedBytes: shared,
                 selected: selected, note: note, reason: reason, viewOnly: viewOnly, hasModels: hasModels, modified: modified)
    }

    /// 停在结果页的模型。不碰磁盘，不调引擎。
    private func results(_ categories: [CategoryState]) -> CleanerModel {
        let m = CleanerModel(disk: DiskInfo(total: 1, available: 1))
        m.categories = categories
        m.phase = .results
        return m
    }

    private let mb: Int64 = 1_000_000

    private func decode(_ json: String) throws -> ScanItem {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(ScanItem.self, from: Data(json.utf8))
    }

    // MARK: 解码

    /// 从工具页移来的默认不勾；用户自己勾上了，确认框要点出来。
    func testConfirmationNamesWhatCameFromTheToolPages() {
        let old = item("old.dmg", "trash"), mine = item("mine.dmg", "trash", reason: TrashJournal.recentText)
        let text = CleanConfirm([CategoryState(id: "trash", items: [old, mine], denied: false)]).text
        XCTAssertTrue(text.contains("废纸篓：2 项") && text.contains("其中 1 项是最近从工具页移来的"), text)
        XCTAssertFalse(CleanConfirm([CategoryState(id: "trash", items: [old], denied: false)]).text.contains("工具页"))
    }

    func testOldEngineJSONStillDecodes() throws {
        let i = try decode(#"{"path":"/a","name":"a","group":"logs","bytes":10,"files":1,"selected":true}"#)
        XCTAssertEqual(i.reclaimable, 10, "没有 reclaimable 时当作全都腾得出来")
        XCTAssertTrue(i.selected)
        XCTAssertFalse(i.viewOnly || i.sharesSpace || i.inUse || i.isRunning)
    }

    func testNewFieldsAndUnknownNotes() throws {
        let i = try decode(#"{"path":"/a","name":"a","group":"future","bytes":100,"reclaimable":40,"shared_bytes":7,"files":1,"selected":true,"view_only":true,"note":"brand_new","reason":"说明","extra":[1]}"#)
        XCTAssertEqual([i.reclaimable, i.sharedBytes], [40, 7])
        XCTAssertFalse(i.selected, "只能看的永远勾不上，引擎说勾也不勾")
        XCTAssertEqual(Catalog.title(for: i), "a")
        XCTAssertTrue(Catalog.subtitle(for: i).hasPrefix("说明 · "))
        XCTAssertFalse(Catalog.symbol(for: i).isEmpty)
    }

    func testReclaimableNeverExceedsBytes() throws {
        XCTAssertEqual(try decode(#"{"path":"/a","name":"a","group":"g","bytes":10,"reclaimable":99}"#).reclaimable, 10)
    }

    // MARK: 合计

    func testTotalsUseReclaimableAndSkipViewOnly() {
        var c = CategoryState(id: "user_caches", items: [
            item("a", bytes: 100), item("b", bytes: 100, reclaimable: 0), item("c", bytes: 50, selected: false),
            item("d", bytes: 1000, viewOnly: true),
        ], denied: false)
        XCTAssertEqual(c.totalBytes, 1250)
        XCTAssertEqual([c.reclaimable, c.selectedBytes, c.selectedReclaimable], [150, 200, 100])
        XCTAssertEqual(c.check, .mixed)
        c.items[2].selected = true
        XCTAssertEqual(c.check, .on, "只能看的那项不影响“全选”")
        XCTAssertEqual(c.selectedReclaimable, 150)
    }

    func testViewOnlyRowsAreNotMistakenForSharedSpace() {
        let c = CategoryState(id: Catalog.models, items: [
            item("a", "huggingface", bytes: 100, selected: false), item("b", "ollama", bytes: 900, viewOnly: true),
        ], denied: false)
        XCTAssertFalse(c.sharesSpace)
    }

    func testModelsStayOutOfFoundTotal() {
        let m = results([
            CategoryState(id: "logs", items: [item("a", "logs", bytes: 10)], denied: false),
            CategoryState(id: Catalog.models, items: [item("m", "huggingface", bytes: 5000, selected: false)], denied: false),
        ])
        XCTAssertEqual(m.totalFound, 10)
        XCTAssertEqual(m.selectedReclaimable, 10)
        m.toggleAll(in: Catalog.models)
        XCTAssertEqual(m.selectedReclaimable, 5010, "卡片上的圈能勾上全部模型")
        XCTAssertEqual(m.totalFound, 10, "勾了也不算垃圾")
        m.toggleAll(in: Catalog.models)
        XCTAssertEqual(m.selectedReclaimable, 10, "再点一下全放掉")
    }

    /// 首页的“全选”：垃圾全勾上；AI 模型、混着模型的缓存、只能看的都不带。
    func testSelectAllJunkLeavesModelsAlone() {
        let m = results([
            CategoryState(id: "user_caches", items: [item("a"), item("b", selected: false), item("chat", selected: false, hasModels: true)], denied: false),
            CategoryState(id: "logs", items: [item("l", "logs", selected: false), item("v", "logs", selected: false, viewOnly: true)], denied: false),
            CategoryState(id: Catalog.models, items: [item("m", "huggingface", selected: false)], denied: false),
        ])
        XCTAssertEqual(m.junkCheck, .mixed)
        m.toggleJunk()
        XCTAssertEqual(m.categories.map { $0.items.map(\.selected) }, [[true, true, false], [true, false], [false]])
        XCTAssertEqual(m.junkCheck, .on)
        m.toggleAll(in: Catalog.models)
        m.toggleJunk()
        XCTAssertEqual(m.junkCheck, .off)
        XCTAssertEqual(m.categories.map(\.selectedCount), [0, 0, 1], "去掉的也只是垃圾")
        m.toggleJunk()
        m.confirmingClean = true
        m.toggleJunk()
        XCTAssertEqual(m.junkCheck, .on, "确认框开着时不能改")
    }

    // MARK: 每一行的字

    func testFreedTextOnlyWhenClearlySmaller() {
        XCTAssertNil(item("a", bytes: 1_000_000, reclaimable: 950_000).freedText)
        XCTAssertEqual(item("a", bytes: 1_000_000, reclaimable: 0).freedText, "几乎腾不出空间")
        XCTAssertTrue(item("a", bytes: 9_000_000, reclaimable: 2_000_000).freedText?.hasPrefix("实际约腾出 2") ?? false)
    }

    func testTempCacheAndDragCopyNames() {
        let shader = item("com.apple.metal", "temp_cache", note: "shader_cache", reason: "删后要重新编译")
        XCTAssertEqual(Catalog.title(for: shader), "着色器缓存")
        XCTAssertEqual(Catalog.subtitle(for: shader), "删后要重新编译", "引擎给了说明就用引擎的")
        XCTAssertNil(Catalog.bundleID(for: shader), "系统的几类不当成应用去查")
        XCTAssertEqual(Catalog.bundleID(for: item("com.x.app.helper", "temp_cache")), "com.x.app.helper")
        let drag = item("com.apple.SwiftUI.Drag-1", "drag_copy", modified: Int64(Date().timeIntervalSince1970) - 3 * 86400)
        XCTAssertEqual(Catalog.title(for: drag), "拖放时留下的副本")
        XCTAssertTrue(Catalog.subtitle(for: drag).hasPrefix("3 天前"))
    }

    func testModelRowExplainsSharedAndLocked() {
        // 几个都勾上时这句话也要成立，所以不能说“留给它们用”
        XCTAssertTrue(Catalog.subtitle(for: item("a", "huggingface", shared: 5_000_000)).hasSuffix("和别的模型共用，都删了才会腾出"))
        XCTAssertEqual(Catalog.subtitle(for: item("m", "ollama", reason: "用 ollama rm m 删除", viewOnly: true)),
                       "Ollama · 用 ollama rm m 删除")
    }

    func testHelperIDsLeadToTheirApp() {
        XCTAssertEqual(AppLookup.candidates(for: "com.microsoft.VSCode.helper.GPU").first, "com.microsoft.VSCode")
        XCTAssertTrue(AppLookup.candidates(for: "com.x.app.FinderSyncExt").contains("com.x.app"))
        XCTAssertFalse(AppLookup.candidates(for: "com.google.Chrome").contains("com.google"), "两段的是公司，不是应用")
        let inner = URL(fileURLWithPath: "/Applications/A.app/Contents/Frameworks/A Helper.app")
        XCTAssertEqual(AppLookup.outermostApp(inner).path, "/Applications/A.app")
    }

    /// 好几个应用都带着的运行环境，不能写成其中某一个应用的名字。
    func testSharedRuntimesAreNotNamedAfterAnUnrelatedApp() {
        let ids = ["/Applications/Orange.app": "si.biolab.orange", "/Applications/Next.app": "com.lizzie.next",
                   "/Applications/IDE.app": "com.jetbrains.ide", "/Applications/Google Chrome.app": "com.google.Chrome",
                   "/Applications/Ego.app": "com.x.ego.lite", "/Applications/Desk.app": "com.github.GitHubClient"]
        func owner(_ id: String, _ paths: String...) -> String? {
            AppLookup.owner(of: id, among: paths.map { URL(fileURLWithPath: $0, isDirectory: true) }) { ids[$0.path] }?.path
        }
        let nested = "/Applications/Orange.app/Contents/Frameworks/Python.framework/Versions/3.11/Resources/Python.app"
        let python = "/opt/Python.framework/Versions/3.14/Resources/Python.app"
        XCTAssertEqual(owner("org.python.python", nested, python), python, "有独立的 Python 就用它")
        XCTAssertNil(owner("org.python.python", nested), "只在 Orange 里有一份，也不能说是 Orange 的")
        let next = "/Applications/Next.app/Contents/Frameworks/jcef Helper (GPU).app"
        XCTAssertNil(owner("org.jcef.jcef.helper.gpu", next, "/Applications/IDE.app/Contents/Frameworks/jcef Helper (GPU).app"))
        XCTAssertNil(owner("org.jcef.jcef.helper.gpu", next))
        XCTAssertNil(owner("com.github.Electron.helper", "/Applications/Desk.app/Contents/Frameworks/Electron Helper.app"))
        // 应用自己的辅助进程照旧换成应用
        XCTAssertEqual(owner("com.google.Chrome.helper", "/Applications/Google Chrome.app/Contents/Frameworks/H.app"), "/Applications/Google Chrome.app")
        XCTAssertEqual(owner("com.x.ego.helper", "/Applications/Ego.app/Contents/Frameworks/H.app"), "/Applications/Ego.app")
        // 别家的工具装在某个应用里：用它自己的名字；几家都有就说不清
        let tool = "/Applications/Orange.app/Contents/Tools/Sync.app"
        XCTAssertEqual(owner("com.vendor.sync", tool), tool)
        XCTAssertNil(owner("com.vendor.sync", tool, "/Applications/IDE.app/Contents/Tools/Sync.app"))
        XCTAssertNil(owner("com.vendor.sync"))
    }

    // MARK: 确认框

    func testConfirmationNamesEveryModelSeparately() {
        let junk = CategoryState(id: "user_caches", items: [item("a", bytes: 9_000_000, reclaimable: 1_000_000)], denied: false)
        let models = CategoryState(id: Catalog.models, items: [
            item("org/one", "huggingface", bytes: 5_000_000), item("org/two", "torch", bytes: 5_000_000, note: "in_use"),
            item("org/three", "torch", bytes: 5_000_000, selected: false),
        ], denied: false)

        let both = CleanConfirm([junk, models])
        XCTAssertEqual(both.title, "永久删除 3 项？")
        XCTAssertTrue(both.lead.contains("实际约腾出 1.0 MB") && both.lead.contains("2 个 AI 模型，约腾出 10.0 MB"), both.lead)
        XCTAssertEqual(both.rows.map(\.id), ["user_caches"])
        XCTAssertEqual(both.models.map(\.name), ["org/one", "org/two"], "每个模型单独一行，没勾的不在里面")
        XCTAssertTrue(both.text.contains("· org/one（Hugging Face，5.0 MB）") && both.text.contains("· org/two（PyTorch，5.0 MB，正在使用）"), both.text)
        XCTAssertTrue(both.text.contains("其中 1 个模型正在使用"))

        XCTAssertEqual(CleanConfirm([models]).title, "永久删除 2 个 AI 模型？")
        XCTAssertFalse(CleanConfirm([junk]).text.contains("模型"))
    }

    /// 同名的模型、数据集、LM Studio 里的一份：确认框和旁白都要分得清，数据集不叫模型。
    func testSameNameItemsAreToldApart() {
        let hub = "/h/.cache/huggingface/hub/"
        let all = [
            item("Qwen/Qwen3-8B", "huggingface", bytes: 60 * mb, path: hub + "models--Qwen--Qwen3-8B"),
            item("Qwen/Qwen3-8B", "huggingface", bytes: 5 * mb, path: hub + "datasets--Qwen--Qwen3-8B"),
            item("Qwen/Qwen3-8B", "lmstudio", bytes: 7 * mb, path: "/h/.lmstudio/models/Qwen/Qwen3-8B"),
            item("Qwen/Qwen3-8B", "huggingface", bytes: 60 * mb, path: "/h/Library/Caches/huggingface/hub/models--Qwen--Qwen3-8B"),
        ]
        let text = CleanConfirm([CategoryState(id: Catalog.models, items: all, denied: false)]).text
        let lines = text.split(separator: "\n").filter { $0.hasPrefix("·") }
        XCTAssertEqual(Set(lines).count, all.count, text)
        XCTAssertTrue(lines.contains("· Qwen/Qwen3-8B（Hugging Face 数据集，5.0 MB）"), text)
        XCTAssertTrue(text.hasPrefix("4 个 AI 模型和数据集，"), text)
        XCTAssertEqual(CleanConfirm([CategoryState(id: Catalog.models, items: [all[1]], denied: false)]).title, "永久删除 1 个数据集？")
    }

    // MARK: 清理之前再看一遍

    /// 打开确认表单之前再看一遍：大小换成现在的，没了的去掉；变了的取消勾选、说明变了什么，不跟着删。
    func testWhatChangedSinceTheScanIsUntickedAndNamed() {
        let m = results([
            CategoryState(id: "user_caches", items: [item("grown", bytes: 10), item("gone", bytes: 9), item("models", bytes: 8), item("mine", bytes: 7, selected: false)], denied: false),
            CategoryState(id: "trash", items: [item("旧文件夹", "trash", bytes: 5), item("空了", "trash", bytes: 4), item("放回过", "trash", bytes: 3, reason: TrashJournal.recentText)], denied: false),
        ])
        func fresh(_ name: String, _ group: String = "app_cache", bytes: Int64, models: Bool = false, changed: String? = nil) -> ScanItem {
            ScanItem(path: "/h/" + name, name: name, group: group, bytes: bytes, selected: false, hasModels: models, seen: "new", changed: changed)
        }
        let asked: Set = ["/h/grown", "/h/gone", "/h/models", "/h/旧文件夹", "/h/空了", "/h/放回过"]
        let skipped = m.refresh([
            fresh("grown", bytes: 90), fresh("models", bytes: 80, models: true, changed: "扫描之后里面多了 AI 模型"),
            fresh("旧文件夹", "trash", bytes: 50, changed: "扫描之后里面又有改动"), fresh("放回过", "trash", bytes: 3),
        ], asked: asked, gone: ["/h/gone"])
        XCTAssertEqual(m.categories[0].items.map(\.name), ["grown", "models", "mine"], "没了的去掉，按现在的大小排")
        XCTAssertEqual(m.categories[0].items.map(\.bytes), [90, 80, 7])
        XCTAssertEqual(m.categories.flatMap(\.items).filter(\.selected).map(\.name), ["grown", "放回过"], "用户勾的没变就照样勾着")
        XCTAssertEqual(m.categories[1].items.first { $0.name == "放回过" }?.reason, TrashJournal.recentText)
        XCTAssertEqual(skipped.map(\.name), ["models", "旧文件夹", "空了"])
        XCTAssertEqual(skipped.map(\.why), ["扫描之后里面多了 AI 模型", "扫描之后里面又有改动", "现在没有可以清理的内容了"])
        m.openConfirm(skipped)
        XCTAssertEqual(m.plan?.targets.map(\.path), ["/h/grown", "/h/放回过"])
        XCTAssertEqual(m.plan?.targets.map(\.seen), ["new", "new"], "删的时候核对的是刚才看到的样子")
        XCTAssertTrue(m.confirm.text.contains("扫描之后有变化的 3 项，已经取消勾选\n· models：扫描之后里面多了 AI 模型"), m.confirm.text)
    }

    /// 勾着的全变了：表单只说明原因，没有可以删的。
    func testNothingLeftToCleanStillExplainsWhy() {
        let m = results([CategoryState(id: "trash", items: [item("a", "trash")], denied: false)])
        m.openConfirm(m.refresh([], asked: ["/h/a"], gone: []))
        XCTAssertTrue(m.confirmingClean && m.confirm.isEmpty)
        XCTAssertEqual(m.confirm.title, "先不清理")
        m.performClean()
        XCTAssertEqual(m.phase, .results)
    }

    func testLookRequestKeepsPathsAsKeys() throws {
        let i = try decode(#"{"path":"/a","name":"a","group":"g","bytes":10,"seen":"1.2d~m","changed":"变了"}"#)
        XCTAssertEqual([i.seen, i.changed], ["1.2d~m", "变了"])
    }

    /// 没删完的那一项，再点“清理”时核对的是剩下的样子。
    func testPartlyDeletedItemTakesTheNewMark() {
        let m = results([CategoryState(id: "trash", items: [item("d", "trash", bytes: 10)], denied: false)])
        m.settle(removed: [], failed: [CleanFailure(path: "/h/d", error: CleanerModel.cancelledError, freed: 4, reclaimed: 4, seen: "2.3d@ff")])
        XCTAssertEqual(m.categories[0].items.map(\.seen), ["2.3d@ff"])
        XCTAssertEqual(m.categories[0].cleaned.bytes, 4)
    }

    /// 按了停止，其实要删的都轮到了（删掉了、删不掉、已经不在了）：算做完了，不回到“0 B 待清理”的结果页。
    func testStoppingAfterTheLastItemCountsAsDone() {
        func report(_ removed: [String], _ failed: [(String, String)]) -> CleanReport {
            CleanReport(freedBytes: 1, reclaimedBytes: 1, removed: removed,
                        failed: failed.map { CleanFailure(path: $0.0, error: $0.1, freed: 0, reclaimed: 0) }, cancelled: true)
        }
        let all = ["/a", "/b", "/c"]
        XCTAssertFalse(CleanerModel.leftUndone(report(["/a"], [("/b", "没有权限")]), of: all, gone: ["/c"]))
        XCTAssertTrue(CleanerModel.leftUndone(report(["/a"], [("/b", CleanerModel.cancelledError)]), of: all, gone: ["/c"]))
        XCTAssertTrue(CleanerModel.leftUndone(report(["/a", "/b"], []), of: all, gone: []))
    }

    /// 混在应用缓存里的模型：不跟着“全部选中”勾上，自己勾了的话确认框里点名。
    func testCachesWithModelsNeedTheirOwnClick() {
        let m = results([CategoryState(id: "user_caches", items: [
            item("a"), item("b", selected: false), item("chat", selected: false, hasModels: true),
        ], denied: false)])
        func state() -> CategoryState { m.categories[0] }
        m.toggleAll(in: "user_caches")
        XCTAssertEqual(state().items.map(\.selected), [true, true, false])
        XCTAssertTrue(state().clearsAll, "能一起勾的都勾了，再点就是全部不选")
        XCTAssertEqual(state().check, .mixed)
        XCTAssertFalse(CleanConfirm(m.categories).text.contains("AI 模型"))
        m.toggle(item: state().items[2], in: "user_caches")
        XCTAssertTrue(CleanConfirm(m.categories).text.contains("“chat”里有下载来的 AI 模型"))
        m.toggleAll(in: "user_caches")
        XCTAssertEqual(m.selectedCount, 0)
        let only = CategoryState(id: "user_caches", items: [item("chat", selected: false, hasModels: true)], denied: false)
        XCTAssertFalse(only.canToggleAll, "只有它们时没有“全部选中”可点")
    }

    // MARK: 确认框写的就是要删的

    func testTicksAreFrozenWhileTheDialogIsOpen() {
        let m = results([
            CategoryState(id: "logs", items: [item("a", "logs", bytes: 10), item("b", "logs", bytes: 5, selected: false)], denied: false),
            CategoryState(id: Catalog.models, items: [item("m", "huggingface", bytes: 5000, selected: false)], denied: false),
        ])
        m.openConfirm()
        XCTAssertTrue(m.confirmingClean)
        XCTAssertFalse(m.canToggle, "行、卡片、全选都按它决定点了有没有反应")
        // 旁白可以越过确认框去按后面的行
        m.toggle(item: m.categories[1].items[0], in: Catalog.models)
        m.toggleAll(in: "logs")
        XCTAssertEqual(m.selectedCount, 1)
        // 就算勾选真的变了，删的也还是确认框里写的那几项
        m.categories[1].items[0].selected = true
        XCTAssertEqual(m.plan?.targets.map(\.path), ["/h/a"])
        XCTAssertEqual(m.plan?.reclaimable, 10)
        m.confirmingClean = false
        m.toggle(item: m.categories[0].items[1], in: "logs")
        XCTAssertEqual(m.selectedCount, 3, "关掉之后照常能勾")
    }

    // MARK: 几项互相共用空间

    func testClonesCountOnceBothAreTicked() {
        let pair = SharedSet(paths: ["/h/one", "/h/two"], reclaimable: 40 * mb)
        var c = CategoryState(id: "user_caches", items: [
            item("one", bytes: 40 * mb, reclaimable: 0), item("two", bytes: 40 * mb, reclaimable: 0),
        ], denied: false, together: [pair])
        XCTAssertEqual([c.reclaimable, c.selectedReclaimable], [40 * mb, 40 * mb])
        XCTAssertEqual(c.items[0].freedText, "单独删腾不出空间", "都勾上时合计是 40 MB，这一行不能说腾不出")
        XCTAssertTrue(CleanConfirm([c]).lead.hasPrefix("2 项垃圾，占用 80.0 MB，实际约腾出 40.0 MB"))
        c.items[1].selected = false
        XCTAssertEqual([c.reclaimable, c.selectedReclaimable], [40 * mb, 0])
        XCTAssertTrue(CleanConfirm([c]).text.contains("只删这些几乎腾不出地方"))
    }

    /// 互相共用的几项删得只剩一项：共用的那份归它了，再说“和别的共用”就不对。
    func testLastOneInheritsTheSharedSpace() {
        let blob = SharedSet(paths: ["/h/flux", "/h/sd"], reclaimable: 18 * mb, bytes: 18 * mb)
        let trio = SharedSet(paths: ["/h/one", "/h/two", "/h/three"], reclaimable: 40 * mb)
        let m = results([
            CategoryState(id: "user_caches", items: ["one", "two", "three"].map { item($0, bytes: 40 * mb, reclaimable: 0) },
                          denied: false, together: [trio]),
            CategoryState(id: Catalog.models, items: [
                item("flux", "huggingface", bytes: 42 * mb, shared: 18 * mb), item("sd", "huggingface", bytes: 36 * mb, shared: 18 * mb),
            ], denied: false, together: [blob]),
        ])
        m.settle(removed: ["/h/one", "/h/flux"], failed: [])
        let sd = m.categories[1].items[0]
        XCTAssertEqual([sd.bytes, sd.reclaimable, sd.sharedBytes], [54 * mb, 54 * mb, 0])
        XCTAssertTrue(m.categories[1].together.isEmpty)
        XCTAssertEqual(m.categories[0].items.map(\.reclaimable), [0, 0], "还剩两份，单删哪个都腾不出")
        XCTAssertEqual(m.categories[0].selectedReclaimable, 40 * mb)
        XCTAssertEqual(m.categories[0].items.map(\.tied), [true, true])
        m.settle(removed: ["/h/two"], failed: [])
        XCTAssertNil(m.categories[0].items[0].freedText)
        XCTAssertEqual(m.categories[0].items.map(\.reclaimable), [40 * mb])
        XCTAssertEqual(m.categories[0].selectedReclaimable, 40 * mb)
    }

    func testSharedSetsDecodeWithAndWithoutBytes() throws {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let json = #"{"categories":[],"total_bytes":0,"total_files":0,"elapsed_ms":1,"cancelled":false,"together":[{"paths":["/b","/a"],"reclaimable":7},{"paths":["/a","/c"],"reclaimable":3,"bytes":3}]}"#
        let r = try d.decode(ScanReport.self, from: Data(json.utf8))
        XCTAssertEqual(r.together, [SharedSet(paths: ["/a", "/b"], reclaimable: 7), SharedSet(paths: ["/a", "/c"], reclaimable: 3, bytes: 3)])
        XCTAssertNil(try d.decode(ScanReport.self, from: Data(#"{"categories":[],"total_bytes":0,"total_files":0,"elapsed_ms":1,"cancelled":false}"#.utf8)).together)
    }

    /// 两个模型共用一份内容：只勾一个时说明那份会留下，都勾上就算进来。
    func testModelsSharingContent() {
        let shared = SharedSet(paths: ["/h/flux", "/h/sd"], reclaimable: 18 * mb, bytes: 18 * mb)
        var c = CategoryState(id: Catalog.models, items: [
            item("flux", "huggingface", bytes: 42 * mb, shared: 18 * mb), item("sd", "huggingface", bytes: 36 * mb, shared: 18 * mb, selected: false),
        ], denied: false, together: [shared])
        XCTAssertEqual(c.occupiedText, "2 个，占用 96.0 MB")
        XCTAssertTrue(c.keepsShared)
        let one = CleanConfirm([c]).text
        XCTAssertTrue(one.contains("约腾出 42.0 MB") && one.contains("和别的模型共用的部分没算在内"), one)
        c.items[1].selected = true
        XCTAssertFalse(c.keepsShared)
        let two = CleanConfirm([c]).text
        XCTAssertTrue(two.contains("约腾出 96.0 MB") && !two.contains("留给它们用"), two)
        XCTAssertTrue(two.contains("这些模型共用的 18.0 MB 也会一起删掉，已经算在内"), "42 + 36 不到 96，要说明差在哪里：\(two)")
        XCTAssertFalse(one.contains("一起删掉"), one)
    }

    // MARK: 标题下面那句

    /// 挑的模型比垃圾大得多时，也不能出现“找到 3 MB”下面写着“约腾出 110 MB”。
    func testPickedModelsAreCountedApartFromJunk() {
        let junk = CategoryState(id: "logs", items: [item("a", "logs", bytes: 3 * mb)], denied: false)
        let models = CategoryState(id: Catalog.models, items: [
            item("x", "huggingface", bytes: 60 * mb), item("y", "torch", bytes: 47 * mb), item("z", "torch", bytes: 9 * mb, selected: false),
        ], denied: false)
        let m = results([junk, models])
        XCTAssertEqual(m.foundText, "3.0 MB")
        XCTAssertEqual(m.resultsSubtitle, "已勾选 1 项垃圾，约腾出 3.0 MB；另外挑了 2 个 AI 模型，约腾出 107 MB。")
        XCTAssertEqual(m.selectedText, "110 MB", "光球和按钮还是总数")
        m.scanStopped = true
        XCTAssertTrue(m.resultsSubtitle.hasPrefix("只检查了 1/5 类，找到 3.0 MB。已勾选 1 项垃圾"), "模型那张卡不算一类：\(m.resultsSubtitle)")
        m.scanStopped = false
        m.cleanStopped = true
        XCTAssertEqual(m.resultsSubtitle, "还有 1 项垃圾没删，约腾出 3.0 MB；还有挑好的 2 个 AI 模型，约腾出 107 MB。可以再点“清理”接着删。")
        m.cleanStopped = false
        m.toggleAll(in: "logs")
        XCTAssertEqual(m.resultsSubtitle, "没有勾选垃圾，挑了 2 个 AI 模型，约腾出 107 MB。")
        m.categories = [models]
        XCTAssertEqual(m.resultsSubtitle, "没有找到可清理的内容。另外挑了 2 个 AI 模型，约腾出 107 MB。")
        m.categories = [junk]
        XCTAssertEqual(m.resultsSubtitle, "已勾选 1 项，约腾出 3.0 MB。点卡片查看明细，调整要清理的内容。")
    }

    /// 有共用空间的说明时，不再重复“有几项没能删除”：下面的列表已经写了，多一句会折成两行。
    func testDoneSubtitleStaysOnOneLine() throws {
        let m = results([])
        m.phase = .done
        m.failures = [try JSONDecoder().decode(CleanFailure.self, from: Data(#"{"path":"/a","error":"e","freed":0}"#.utf8))]
        (m.freedBytes, m.removedBytes) = (300 * mb, 439 * mb)
        XCTAssertFalse(m.doneSubtitle.contains("没能删除"))
        XCTAssertLessThan(m.doneSubtitle.count, 42)
        m.removedBytes = m.freedBytes
        XCTAssertFalse(m.doneSubtitle.contains("没能删除"), "没能删除的几项就列在下面，不数两遍")
    }

    // MARK: 个数和大小说的是同一批

    func testViewOnlyModelsAreCountedHonestly() {
        let ollama = [item("llama3", "ollama", bytes: 31 * mb, viewOnly: true), item("qwen3", "ollama", bytes: 32 * mb, viewOnly: true)]
        let locked = CategoryState(id: Catalog.models, items: ollama, denied: false)
        XCTAssertTrue(locked.allLocked)
        XCTAssertEqual(locked.occupiedText, "2 个，占用 63.0 MB")
        XCTAssertEqual(locked.tallyText, "2 个 · 按占用空间排序")
        XCTAssertEqual(locked.pickHint, "这些模型由 Ollama 管理，只能查看")
        XCTAssertEqual(locked.spokenSummary, "2 个，占用 63.0 MB，只能查看")
        var mixed = CategoryState(id: Catalog.models, items: ollama + [item("x", "torch", bytes: 7 * mb, selected: false)], denied: false)
        XCTAssertEqual(mixed.occupiedText, "3 个，占用 70.0 MB")
        XCTAssertEqual(mixed.tallyText, "能删的 1 个，占 7.0 MB · 只能看的 2 个，占 63.0 MB · 按占用空间排序")
        XCTAssertTrue(mixed.canToggleAll)
        XCTAssertFalse(locked.canToggleAll)
        mixed.items[2].selected = true
        XCTAssertEqual(mixed.countText, "已选 1 / 1 个")
        let junk = CategoryState(id: "user_caches", items: [item("a", bytes: mb), item("b", bytes: mb, viewOnly: true)], denied: false)
        XCTAssertEqual(junk.countText, "共 1.0 MB · 1 项")
    }
}

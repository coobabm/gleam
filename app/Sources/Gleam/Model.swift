import AppKit
import Observation
import SwiftUI

enum Phase: Equatable {
    case idle, scanning, results, cleaning, done
}

enum SidebarItem: Hashable {
    case overview
    case category(String)
    /// 工具页（空间星图、大件旧物等），见 Tools/Shared/ToolsModel.swift。
    case tool(ToolPage)
}

struct CategoryState: Identifiable {
    let id: String
    /// 一次要改好几项时，先改一份拷贝再整个赋值：每次赋值都会重新合计一遍。
    var items: [ScanItem] { didSet { sums = Sums(items, together) } }
    /// 这一类里有几项互相共用的内容，全勾上才腾得出来。几类之间共用的在 CleanerModel.crossShared 里。
    var together: [SharedSet] { didSet { sums = Sums(items, together) } }
    var denied: Bool
    /// 清理时已经“飞进”光球。
    var absorbed = false
    /// 扫描之后从这一类里清掉了几项、腾出多少。
    var cleaned: (count: Int, bytes: Int64) = (0, 0)
    /// 各种合计。列表一变就算好存着：卡片、侧栏、标题、按钮、进度每次重算都要读好几个，不能每读一次就把几百项加一遍。
    private(set) var sums: Sums

    init(id: String, items: [ScanItem], denied: Bool, together: [SharedSet] = []) {
        self.id = id
        self.items = Self.tied(items, by: together)
        self.denied = denied
        self.together = together
        sums = Sums(items, together)
    }

    /// 标出哪几项互相共用着内容。
    static func tied(_ items: [ScanItem], by sets: [SharedSet]) -> [ScanItem] {
        let paths = sets.reduce(into: Set<String>()) { $0.formUnion($1.paths) }
        guard !paths.isEmpty || items.contains(where: \.tied) else { return items }
        return items.map { item in
            var item = item
            item.tied = paths.contains(item.path)
            return item
        }
    }

    /// 引擎刚扫出来的一类。工具页最近 7 天移进废纸篓的东西默认不勾：清理是永久删除，不能抵消那边“可以放回”的承诺。
    @MainActor
    init(_ c: ScanCategory, together: [SharedSet] = []) {
        self.init(id: c.id, items: TrashJournal.shared.unselectRecent(c), denied: c.denied, together: together)
    }

    struct Sums: Equatable {
        /// 占用，列表里每一项的数字加起来（几个模型共用、哪一项都没算的那份也在内）。
        var bytes: Int64 = 0
        /// 其中能删的占多少（只能看的不算）。
        var selectableBytes: Int64 = 0
        /// 实际能腾出的。总数、按钮、确认框、进度都用它：点之前说的数和清完之后的数才对得上。
        var reclaimable: Int64 = 0
        var selectedBytes: Int64 = 0
        var selectedReclaimable: Int64 = 0
        var selectedCount = 0
        /// 能勾选的有几项（只能看的不算）。
        var selectable = 0
        /// “全部选中”会勾上几项，其中已经勾了几项。混着 AI 模型的不在里面：它们要自己一个个点。
        var bulk = 0
        var bulkSelected = 0

        init(_ items: [ScanItem], _ together: [SharedSet]) {
            for i in items {
                bytes += i.bytes
                guard !i.viewOnly else { continue }
                selectable += 1
                selectableBytes += i.bytes
                reclaimable += i.reclaimable
                if !i.hasModels {
                    bulk += 1
                    if i.selected { bulkSelected += 1 }
                }
                guard i.selected else { continue }
                selectedCount += 1
                selectedBytes += i.bytes
                selectedReclaimable += i.reclaimable
            }
            guard !together.isEmpty else { return }
            let picked = Set(items.lazy.filter(\.selected).map(\.path))
            for t in together {
                bytes += t.bytes
                selectableBytes += t.bytes
                reclaimable += t.reclaimable
                guard t.paths.isSubset(of: picked) else { continue }
                selectedBytes += t.bytes
                selectedReclaimable += t.reclaimable
            }
        }
    }

    /// AI 模型不是垃圾：单独一类，不算进“找到多少”，默认不勾；首页的“全选”不带上它，要在它自己那张卡片上勾。
    var isModels: Bool { id == Catalog.models }
    var totalBytes: Int64 { sums.bytes }
    var reclaimable: Int64 { sums.reclaimable }
    var selectedBytes: Int64 { sums.selectedBytes }
    var selectedReclaimable: Int64 { sums.selectedReclaimable }
    var selectedCount: Int { sums.selectedCount }
    /// 有的内容和别的文件共用空间，实际能腾出的比占用少一成以上：合计旁边要解释一句。
    var sharesSpace: Bool { sums.reclaimable < sums.selectableBytes - sums.selectableBytes / 10 }

    enum Check { case on, off, mixed }
    var check: Check {
        if sums.selectedCount == 0 { return .off }
        return sums.selectedCount == sums.selectable ? .on : .mixed
    }
    /// “全部选中”那个按钮现在该是“全部不选”：能一起勾的都勾了。模型只要挑了一个就先是“全部不选”，免得误点把其余的也勾上。
    var clearsAll: Bool { sums.selectedCount > 0 && (isModels || sums.bulkSelected == sums.bulk) }
    /// 那个按钮按下去有没有反应。
    var canToggleAll: Bool { sums.selectedCount > 0 || (isModels ? sums.selectable : sums.bulk) > 0 }
}

struct DiskInfo: Equatable {
    var total: Int64
    var available: Int64
    /// 卷的名字（访达里显示的那个），查不到时为空。
    var name = ""

    /// 查一次磁盘空间。“重要用途可用空间”要问系统的可清除空间服务，一次几毫秒到十几毫秒，
    /// 所以除了启动那一次，都放在后台线程查（GLEAM_FPS_LOG 会打印花了多久、在不在主线程）。
    /// GLEAM_DISK=512,180：假装磁盘共 512 GB、可用 180 GB，截图要公开时用。只在假家目录下有效。
    static func current() -> DiskInfo {
        let said = (ProcessInfo.processInfo.environment["GLEAM_DISK"] ?? "").split(separator: ",").compactMap { Int64($0) }
        if ToolEnv.isFakeHome, said.count == 2, said[0] > 0, (0...said[0]).contains(said[1]) {
            return DiskInfo(total: said[0] * 1_000_000_000, available: said[1] * 1_000_000_000, name: "Macintosh HD")
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeLocalizedNameKey]
        let v = try? url.resourceValues(forKeys: keys)
        FrameMonitor.note(String(format: "disk_query main=%@ ms=%.1f", Thread.isMainThread ? "true" : "false",
                                 Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
        return DiskInfo(total: Int64(v?.volumeTotalCapacity ?? 0),
                        available: v?.volumeAvailableCapacityForImportantUsage ?? 0,
                        name: v?.volumeLocalizedName ?? "")
    }

    var usedFraction: Double {
        total > 0 ? Double(total - available) / Double(total) : 0
    }
}

/// 一次清理的结局，决定完成页的标题和要不要放彩纸。
enum CleanOutcome: Equatable {
    /// 删掉了至少一项（可能还有几项没删掉）。
    case cleaned
    /// 没有一项删干净（里面可能删掉了一部分，见 doneTitle）。
    case nothingRemoved
    /// 选中的内容在清理之前就被别的程序删掉了，没有什么可删的。
    case alreadyGone
    /// 引擎出错，没有返回结果。
    case failed
}

@MainActor
@Observable
final class CleanerModel {
    /// 设置里“包括其他磁盘上的废纸篓”的开关（默认关）。
    static let volumeTrashKey = "includeVolumeTrash"
    /// 引擎给“停止时正删到一半”的那一项报的错误文字（见 core/src/clean.rs）。
    nonisolated static let cancelledError = "已取消"

    var phase: Phase = .idle
    var categories: [CategoryState] = []
    var selection: SidebarItem = .overview
    /// 启动时在主线程查一次（第一帧就要显示）；之后都在扫描、清理的后台任务里查好再交过来。
    var disk: DiskInfo
    /// 按了停止、正在等引擎停下来。这期间阶段不变，停止按钮和 ⌘. 不再响应。
    var stopping = false
    /// 结果页是扫描中途停下来的：只有一部分分类检查过。
    var scanStopped = false
    /// 结果页是清理中途停下来的：已经删掉的已从列表里去掉，剩下的还可以接着清理。
    var cleanStopped = false
    /// 扫完了，一项垃圾也没找到（废纸篓读不了时也算，那一类另外说明）。
    private(set) var spotless = false
    /// 总览该是哪个阶段的颜色和样子：什么都没找到的结果页和完成页一样是绿的、打着勾，不是“0 B 待清理”。
    var mood: Phase { phase == .results && spotless ? .done : phase }

    // 扫描
    var currentPath = ""
    private var engineBytes: Int64 = 0
    private var engineDoneBytes: Int64 = 0
    /// 扫描中显示过的最大数字。引擎扫完一个分类到它亮出来之间，那部分字节不在下面的算式里，没有它数字会倒退。
    private var scanFloor: Int64 = 0
    // 下面这些只是流程里的记账，界面不读，不用被观察。
    @ObservationIgnored private var pendingReveal: [ScanCategory] = []
    @ObservationIgnored private var engineFinished = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// 上一次引擎调用（扫描或清理）。新调用先等它返回再开始，两次调用不会同时在跑。
    @ObservationIgnored private var lastEngine: Task<Void, Never>?
    /// 每次开始扫描、清理都换一个编号；旧调用迟到的事件按编号丢掉。
    @ObservationIgnored private var runID = 0
    /// 这次扫描开始的时刻（unix 秒）。之后才移进废纸篓的不能跟着清掉，见 untickFreshlyTrashed。
    @ObservationIgnored private var scanStarted = Date.distantPast.timeIntervalSince1970
    /// 这次扫描有没有带上其他磁盘的废纸篓。清理时必须和扫描时一致，否则引擎会拒绝那些路径。
    @ObservationIgnored private var scanVolumeTrash = false
    /// 模型还在列（见 startScan）。在这期间开始清理的话先叫停它，清理不用等。
    private(set) var listingModels = false
    /// 模型列好了，但界面还在一个个亮出垃圾分类：先放着，等到结果页和卡片一起出来。
    @ObservationIgnored private var pendingModels: CategoryState?
    /// 模型还没列完就被叫停了（按了停止，或者开始清理）。
    private(set) var modelsCut = false
    /// 不在同一类里的几项互相共用的内容，全勾上才腾得出来。
    private(set) var crossShared: [SharedSet] = []

    // 清理
    /// 实际腾出了多少（和 reclaimable 同一种口径）。
    var freedBytes: Int64 = 0
    /// 删掉的东西一共占多大。和别的文件共用空间时比 freedBytes 大，完成页要解释一句。
    var removedBytes: Int64 = 0
    var cleanTargetBytes: Int64 = 0
    var failures: [CleanFailure] = []
    var confirmingClean = false
    /// 打开确认表单那一刻勾着的东西。点了“永久删除”只删这些，见 performClean。
    @ObservationIgnored private(set) var plan: CleanPlan?
    /// 确认表单里写的。打开那一刻算好，表单只照着它画：表单开着时勾选改不了（见 canToggle），写的就是要删的。
    private(set) var confirm = CleanConfirm()
    /// 按了“清理”，正在把勾着的再看一遍（见 lookAgain）。这期间不能改勾选，也不能重新扫描。
    private(set) var looking = false
    /// 看得久了，按钮上才写出来：平时几十毫秒就看完，字换来换去反而晃眼。
    private(set) var lookingLong = false
    @ObservationIgnored private var cleanRemaining: [String: Int] = [:]
    private var cleanFinished: Set<String> = []
    private var cleanEngineDone = false
    /// 每个分类删完那一刻，引擎一共释放了多少。
    @ObservationIgnored private var freedAt: [String: Int64] = [:]
    /// 清理中显示过的最大数字（见 displayFreed）。
    private var freedFloor: Int64 = 0
    /// 引擎调用出错（没有报告）：剩下的卡片不再飞。
    @ObservationIgnored private var cleanEngineFailed = false
    /// 已经飞进光球的分类实际释放了多少。
    private var absorbedBytes: Int64 = 0
    private var waitingBytes: Int64 = 0
    private var waitingID: String?
    var cleanOutcome: CleanOutcome = .cleaned
    /// 正在清理时标题下面那句话。开始清理时定下来。
    var cleaningNote = ""

    /// 完成页的标题。旁白播报用的也是这一句，保证看到的和听到的一样。
    var doneTitle: String {
        switch cleanOutcome {
        case .cleaned: return freedBytes > 0 ? "清理完成，腾出了 \(Bytes.format(freedBytes))" : "清理完成"
        case .nothingRemoved:
            return freedBytes > 0 ? "只删掉了一部分，腾出了 \(Bytes.format(freedBytes))" : "没能删除所选内容"
        case .alreadyGone: return "所选内容已经不在了"
        case .failed: return "清理没有完成"
        }
    }
    /// 清理中途停下来时，结果页的标题（播报也用它）。
    var stoppedCleanTitle: String {
        freedBytes > 0 ? "已停止清理，腾出了 \(Bytes.format(freedBytes))" : "已停止清理"
    }
    /// 腾出来的比删掉的少一成以上时说明原因；差不多时是 nil。
    var sharedSpaceNote: String? {
        guard removedBytes > 0, freedBytes < removedBytes - removedBytes / 10 else { return nil }
        return freedBytes > 0
            ? "删掉的内容占 \(Bytes.format(removedBytes))，有一部分和别的文件共用空间，腾出的会少一些。"
            : "删掉的内容和别的文件共用空间，所以没有腾出地方。"
    }

    /// 引擎出错时给用户看的话，RootView 用一个提示框显示它。
    var errorMessage: String?
    var showingError: Bool {
        get { errorMessage != nil }
        set { if !newValue { errorMessage = nil } }
    }

    /// 结果卡片是什么时候送到结果页的。
    @ObservationIgnored private var cardsArrivedAt = 0.0
    /// 卡片刚送到（刚扫完，或者模型刚列好）：这时候出现的卡片要弹出来。从明细页回来时不用再弹一遍。
    var cardsArriving: Bool { CACurrentMediaTime() - cardsArrivedAt < 0.3 }

    // 动画触发器
    var orbGulp = 0
    var orbBurst = 0
    var orbCharge = 0
    var confetti = 0

    /// 删掉了东西（做完、停下、出错都算）：空间树和工具页的列表跟着改，不管它们在不在屏幕上。由 ToolsModel 接上。
    @ObservationIgnored var onCleaned: ((SpaceChange) -> Void)?

    init(disk: DiskInfo = .current()) { self.disk = disk }

    /// 测试用：把引擎指向假家目录（环境变量 GLEAM_HOME）。指向别的目录时程序一启动就退出了（见 FakeHome），
    /// 所以这里要么是 nil（用当前用户的家目录），要么确实是假家目录。
    let homeOverride = FakeHome.path

    /// GLEAM_HOME 确实指向一个假家目录。
    /// 自动清理只认这个，防止两个环境变量就绕过确认框去删真实文件，所以每次都重新核对。
    var isFakeHome: Bool { homeOverride.map(FakeHome.isFake) ?? false }

    /// 垃圾分类，不含 AI 模型。
    var junk: [CategoryState] { categories.filter { !$0.isModels } }
    /// AI 模型。没列出来（还没扫、或者一个模型也没有）时是 nil。
    var models: CategoryState? { categories.first(where: \.isModels) }

    /// 找到的垃圾一共能腾出多少。AI 模型不是垃圾，不算在里面。
    var totalFound: Int64 {
        categories.reduce(crossShared.reduce(0) { $0 + $1.reclaimable }) { $0 + ($1.isModels ? 0 : $1.reclaimable) }
    }
    /// 找到的垃圾有几项（有的项实际腾不出空间，不能只看 totalFound 是不是 0）。
    var foundCount: Int { categories.reduce(0) { $0 + ($1.isModels ? 0 : $1.items.count) } }
    /// 勾上的一共占多大、实际能腾出多少、有几项。用户自己勾上的 AI 模型也算：点“清理”时会一起删。
    var selectedBytes: Int64 { categories.reduce(0) { $0 + $1.selectedBytes } }
    var selectedReclaimable: Int64 { categories.reduce(crossSelected) { $0 + $1.selectedReclaimable } }
    /// 几类之间互相共用、已经全勾上的部分。几乎总是没有。
    var crossSelected: Int64 {
        guard !crossShared.isEmpty else { return 0 }
        let picked = Set(categories.flatMap { $0.items.lazy.filter(\.selected).map(\.path) })
        return crossShared.reduce(0) { $0 + ($1.paths.isSubset(of: picked) ? $1.reclaimable : 0) }
    }
    var selectedCount: Int { categories.reduce(0) { $0 + $1.selectedCount } }
    /// “找到 …”后面写什么。找到的全是和别的文件共用空间的内容时，写有几项。
    var foundText: String { totalFound > 0 ? Bytes.format(totalFound) : "\(foundCount.formatted()) 项" }
    /// 勾上的一共能腾出多少，写在按钮上。全是和别的文件共用空间的内容时腾不出空间，写有几项。
    var selectedText: String {
        selectedReclaimable > 0 || selectedCount == 0 ? Bytes.format(selectedReclaimable) : "\(selectedCount.formatted()) 项"
    }
    /// 分类表 Catalog.order 和引擎的 CATEGORY_ORDER 要一致；万一引擎多发了分类，进度也不超过 1。
    var scanProgress: Double { min(1, Double(categories.count) / Double(Catalog.order.count)) }

    /// 界面上“正在扫描”的分类：第一个还没亮出来的。引擎往往比动画快，所以不能直接用引擎的进度。
    var activeScanCategory: String? {
        guard phase == .scanning else { return nil }
        return Catalog.order.first { category($0) == nil }
    }
    /// 废纸篓读不了（没有“完全磁盘访问权限”）。
    var trashDenied: Bool { category("trash")?.denied ?? false }
    /// 现在能不能改勾选：扫描中和结果页可以；清理中（要删的路径已经交给引擎）和完成页不行。
    /// 确认表单开着、正要打开时也不行：鼠标点不到后面的窗口，旁白却可以，那样删掉的就和表单里写的不一样了。
    var canToggle: Bool { (phase == .scanning || phase == .results) && !confirming }
    /// 确认表单开着，或者正要打开。
    var confirming: Bool { confirmingClean || looking }

    /// 扫描中显示的数字：已经亮出来的分类，加上引擎正在扫的分类目前的进度。只增不减。
    var scanDisplayBytes: Int64 {
        max(scanFloor, totalFound + max(0, engineBytes - engineDoneBytes))
    }

    /// 清理中显示的已释放字节：跟着卡片一张张飞进光球往上跳；引擎比动画慢时显示引擎的实时进度。
    /// 只增不减，也不会超过引擎真正释放了的。
    var displayFreed: Int64 {
        guard phase == .cleaning else { return freedBytes }
        // 两个数都来自引擎报过的已释放字节，不用再和 freedBytes 比。也不要在这里读 freedBytes：
        // 它每秒变三十次，数字停着等卡片时，光球会跟着白白重算
        return max(freedFloor, liveFreed)
    }

    private var liveFreed: Int64 {
        // 引擎已经删完下一张卡片对应的分类时，数字停住，等卡片飞进球里再跳；
        // 引擎还在删（大目录）时，显示它的实时进度。
        if let w = waitingID, cleanFinished.contains(w) || cleanEngineDone { return absorbedBytes }
        return min(freedBytes, absorbedBytes + waitingBytes)
    }

    /// 处理引擎的进度之前先记下现在显示的数字：一个分类刚删完、卡片还没飞进来时，liveFreed 会退回上一张卡片的数。
    private func holdFreed() {
        let shown = displayFreed
        if shown > freedFloor { freedFloor = shown }
    }

    /// 目标是开始清理时说好能腾出的那个数。选中的内容都腾不出空间时没有目标，删完直接画满。
    var cleanProgress: Double {
        cleanTargetBytes > 0 ? min(1, Double(displayFreed) / Double(cleanTargetBytes)) : (cleanEngineDone ? 1 : 0)
    }

    func category(_ id: String) -> CategoryState? { categories.first { $0.id == id } }

    // MARK: 扫描

    func startScan() {
        // 确认框开着时也不行：重新扫描会换掉勾选，确认框里写的就不是真正要删的内容了
        guard phase != .scanning, phase != .cleaning, !confirming else { return }
        let start = CACurrentMediaTime()
        Sound.play(.scanStart, at: start + Beat.cue)
        Haptics.tap()
        // 换阶段时要改的状态全放进同一个动画事务里（原因见 finishClean）
        withAnimation(.hit) {
            orbBurst += 1
            FrameMonitor.hit("burst")
            currentPath = ""
            engineBytes = 0
            engineDoneBytes = 0
            scanFloor = 0
            failures = []
            scanStopped = false
            cleanStopped = false
            spotless = false
            phase = .scanning
            categories = []
            crossShared = []
            selection = .overview
        }
        announce("正在扫描")
        pendingReveal = []
        pendingModels = nil
        modelsCut = false
        plan = nil
        engineFinished = false
        scanStarted = Date().timeIntervalSince1970
        runID += 1
        let run = runID

        // 操作编号在主线程上当场取：之后按停止，哪怕引擎调用还没开始也会被取消。
        let op = Engine.begin(), modelsOp = Engine.begin()
        let home = homeOverride
        // 指向假家目录时不碰真实的其他磁盘
        let volumeTrash = homeOverride == nil && UserDefaults.standard.bool(forKey: Self.volumeTrashKey)
        scanVolumeTrash = volumeTrash
        let (events, sink) = AsyncStream.makeStream(of: EngineEvent.self)
        let started = Date()

        // 正在运行的应用列表和扫完后的磁盘空间都在后台线程取，主线程在换阶段那一帧只管动画。
        let previous = lastEngine
        let engine = Task.detached(priority: .userInitiated) { () -> (disk: DiskInfo, together: [SharedSet], error: String?) in
            // 上一次调用（比如刚按了停止的扫描）还没返回时先等它
            await previous?.value
            // 移走记录刚启动时在后台读：要先知道废纸篓里哪些是工具页刚移进去的，才能决定勾哪些
            await TrashJournal.shared.ready()
            let running = Self.runningIDs()
            var failure: String?
            var together: [SharedSet] = []
            do {
                together = try await Engine.scan(op: op, runningBundleIDs: running, home: home,
                                                 includeVolumeTrash: volumeTrash) { sink.yield($0) }.together ?? []
            } catch {
                failure = error.localizedDescription
            }
            // 出错信息要在 finish 之前记好：finish 之后流程马上会去收尾
            sink.finish()
            return (DiskInfo.current(), together, failure)
        }
        // 本地 AI 模型在垃圾扫完之后接着列，是另一次调用：扫描的节奏、数字和什么时候到结果页都不等它。
        listingModels = true
        let models = Task.detached(priority: .userInitiated) { () -> CategoryState? in
            guard await engine.value.error == nil else { return nil }
            return await Engine.scanModels(op: modelsOp, home: home)
        }
        Task { [weak self] in
            let found = await models.value
            self?.modelsListed(found, run: run)
        }
        lastEngine = Task.detached { _ = await models.value }

        work = Task { [weak self] in
            let consumer = Task { @MainActor [weak self] in
                for await ev in events { self?.handleScan(ev, run: run) }
                if self?.runID == run { self?.engineFinished = true }
            }
            // 逐个亮出分类：排在从扫描开始算起的固定时间格上，和“啵”的一声对上，不受磁盘快慢影响。
            // 引擎比格子慢时晚一点亮，之后的也跟着顺延，两个之间始终不少于 revealGap。
            // 按停止时 work 会被取消，正在睡的等待立刻醒来。
            var due = start + Beat.cue + Beat.firstReveal - Beat.display
            while let self, !Task.isCancelled {
                // 早醒一点点，先把声音排好，再睡到这一格亮出来
                await Self.sleep(until: due - Beat.cue)
                if Task.isCancelled { break }
                if !self.pendingReveal.isEmpty {
                    let next = self.pendingReveal.removeFirst()
                    // 醒得准就照格子走，间隔不会一次次往后漂；刚才在等引擎的话就从现在算
                    let early = CACurrentMediaTime() + Beat.cue
                    if early - due > 0.004 { due = early }
                    Sound.play(.found, volume: next.items.isEmpty ? 0.5 : 1, at: due + Beat.display)
                    await Self.sleep(until: due)
                    // 刚好在这一小段里按了停止：声音已经排上了，照样亮出来
                    self.reveal(next, due: due)
                    due += Beat.revealGap
                } else if self.engineFinished {
                    break
                } else {
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
            consumer.cancel()
            guard let self else { return }
            if !self.stopping {
                // 扫得太快时，让光球至少转上一小会儿。
                let elapsed = Date().timeIntervalSince(started)
                if elapsed < 1.9 { try? await Task.sleep(for: .seconds(1.9 - elapsed)) }
            }
            // 分类是一张张隔 0.34 秒亮出来的，这时候磁盘空间早就查好了，这里不会真的等。
            // 按了停止时也在这里等引擎真正返回，再离开扫描阶段。
            let result = await engine.value
            if self.stopping {
                self.finishStoppedScan(together: result.together, error: result.error)
            } else if !Task.isCancelled {
                self.finishScan(disk: result.disk, together: result.together, error: result.error)
            }
        }
    }

    private func handleScan(_ ev: EngineEvent, run: Int) {
        // 旧扫描迟到的事件、按了停止之后才到的事件、已经离开扫描阶段后才到的事件，一律不要：
        // 停止后引擎正在扫的那个分类会被截断，它的大小是不全的。
        guard run == runID, !stopping, phase == .scanning else { return }
        switch ev {
        case let .progress(cat, reclaimable, path):
            engineBytes = reclaimable
            // 只显示界面上“正在扫描”的那个分类里的路径；引擎跑在前面时由 reveal 负责换路径。
            if cat == activeScanCategory, !path.isEmpty { currentPath = path }
        case let .categoryDone(c):
            // 要在下面这行之前记：加上之后，这个分类的字节要等它亮出来才重新算进去
            scanFloor = scanDisplayBytes
            engineDoneBytes += c.reclaimable ?? c.items.reduce(0) { $0 + $1.reclaimable }
            pendingReveal.append(c)
        default:
            break
        }
    }

    /// 亮出一个分类。声音已经提前排好了（见 startScan）。
    private func reveal(_ c: ScanCategory, due: Double) {
        withAnimation(.hit) {
            categories.append(CategoryState(c))
        }
        FrameMonitor.hit("reveal", due: due)
        AppLookup.shared.prefetch(c.items)
        if let next = pendingReveal.first, let item = next.items.randomElement() {
            currentPath = item.path
        }
    }

    /// 模型列好了（或者没列成）。界面还在亮垃圾分类时先放着，到了结果页就直接加上。
    private func modelsListed(_ state: CategoryState?, run: Int) {
        guard run == runID else { return }
        listingModels = false
        guard let state else { return }
        // 按停止时刚好列完了：照样留着
        modelsCut = false
        switch phase {
        case .scanning: pendingModels = state
        case .results where !scanStopped:
            cardsArrivedAt = CACurrentMediaTime()
            withAnimation(.hit) { categories.append(state) }
        default: break
        }
    }

    /// 扫到的几项之间互相共用的内容：都在一类里的记到那一类，跨类的单独放。有一项没列出来的不要，它们凑不齐。
    private func assign(_ sets: [SharedSet]) {
        guard !sets.isEmpty else { return }
        let home = Dictionary(categories.enumerated().flatMap { i, c in c.items.map { ($0.path, i) } },
                              uniquingKeysWith: { a, _ in a })
        var within: [Int: [SharedSet]] = [:]
        for t in sets {
            let owners = t.paths.map { home[$0] }
            guard !owners.contains(nil) else { continue }
            if let c = owners.first ?? nil, owners.allSatisfy({ $0 == c }) {
                within[c, default: []].append(t)
            } else {
                crossShared.append(t)
            }
        }
        for (c, sets) in within { categories[c].together = sets }
        for c in categories.indices { retie(c) }
    }

    private func retie(_ c: Int) {
        let items = CategoryState.tied(categories[c].items, by: categories[c].together + crossShared)
        if items != categories[c].items { categories[c].items = items }
    }

    private func finishScan(disk newDisk: DiskInfo, together: [SharedSet], error: String?) {
        if let error {
            // 引擎出错：不能把“什么也没扫到”当成“非常干净”。已经亮出来的分类照常留着。
            Haptics.tap(.generic)
            cardsArrivedAt = CACurrentMediaTime()
            withAnimation(.hit) {
                disk = newDisk
                errorMessage = "扫描没有完成：\(error)"
                scanStopped = !categories.isEmpty && categories.count < Catalog.order.count
                phase = categories.isEmpty ? .idle : .results
            }
            return
        }
        Sound.play(.scanDone)
        Haptics.tap(.generic)
        cardsArrivedAt = CACurrentMediaTime()
        // 同一个动画事务（原因见 finishClean）；磁盘条本来就用 .hit 过渡到新数字
        withAnimation(.hit) {
            disk = newDisk
            assign(together)
            if let pendingModels { categories.append(pendingModels) }
            spotless = foundCount == 0
            phase = .results
        }
        pendingModels = nil
        announceScanResult()
    }

    /// 扫描停下来之后：按停止之前就已经扫完、还没来得及亮出来的分类一次全部亮出来（它们是完整的），
    /// 正在扫的那个分类不要（被截断了）。
    /// 模型那时候也已经列好的话一起放出来：它列得完，说明垃圾也都查完了，只是界面还没亮完。
    private func finishStoppedScan(together: [SharedSet], error: String?) {
        let rest = pendingReveal
        pendingReveal = []
        cardsArrivedAt = CACurrentMediaTime()
        withAnimation(.hit) {
            for c in rest { categories.append(CategoryState(c)) }
            scanStopped = categories.count < Catalog.order.count
            assign(together)
            if let pendingModels { categories.append(pendingModels) }
            stopping = false
            if let error { errorMessage = "扫描没有完成：\(error)" }
            spotless = error == nil && !scanStopped && foundCount == 0
            phase = categories.isEmpty ? .idle : .results
        }
        pendingModels = nil
        if error == nil {
            if !scanStopped {
                announceScanResult()
            } else if categories.isEmpty {
                announce("扫描已停止")
            } else {
                announce("扫描已停止，只检查了 \(junk.count)/\(Catalog.order.count) 类，找到 \(foundText)")
            }
        }
        for c in rest { AppLookup.shared.prefetch(c.items) }
    }

    /// 停止扫描或清理。都要等引擎真正返回才离开当前阶段：
    /// 清理时引擎返回的报告里写着哪些已经删掉了，列表、卡片、磁盘空间要照着它更新。
    func stop() {
        guard phase == .scanning || phase == .cleaning, !stopping else { return }
        if listingModels { modelsCut = true }
        Engine.cancel()
        // 先排好“嗒”，再取消飞到一半的卡片已经排好的“嗖”和“噗”（取消要十几毫秒，先做的话“嗒”会晚）
        Sound.cancelPending(thenPlay: .click)
        withAnimation(.hit) { stopping = true }
        announce("正在停止")
        // 只是叫醒流程里正在睡的等待（亮卡片、飞卡片的间隔），好让它马上收尾；收尾照常走完。
        work?.cancel()
    }

    // MARK: 勾选

    func toggle(item: ScanItem, in categoryID: String) {
        // 清理中要删的路径已经交给引擎，完成页也没有下一步操作：这两个阶段不让改勾选
        guard canToggle, !item.viewOnly,
              let c = categories.firstIndex(where: { $0.id == categoryID }),
              let i = categories[c].items.firstIndex(where: { $0.id == item.id }) else { return }
        Sound.play(.click)
        // “嗒”一开头就最响：用第一帧最快的曲线，不用从静止起步的弹簧
        withAnimation(.hitShort) { categories[c].items[i].selected.toggle() }
    }

    func toggleAll(in categoryID: String) {
        guard canToggle, let c = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        let items = Self.ticked(categories[c], !categories[c].clearsAll)
        guard items != categories[c].items else { return }
        Sound.play(.click)
        withAnimation(.hitShort) { categories[c].items = items }
    }

    /// 整类勾上或去掉以后的样子。混在缓存里的模型不跟着勾上，要自己点。
    private static func ticked(_ c: CategoryState, _ on: Bool) -> [ScanItem] {
        var items = c.items
        for i in items.indices where !items[i].viewOnly && !(on && items[i].hasModels && !c.isModels) { items[i].selected = on }
        return items
    }

    /// 首页的“全选”现在是什么样：只看垃圾那几类。
    var junkCheck: CategoryState.Check {
        let c = junk.filter(\.canToggleAll)
        if c.allSatisfy({ $0.selectedCount == 0 }) { return .off }
        return c.allSatisfy(\.clearsAll) ? .on : .mixed
    }

    /// 首页的“全选 / 全部不选”：一次勾上或去掉全部垃圾。AI 模型不是垃圾，不跟着动。
    func toggleJunk() {
        guard canToggle else { return }
        let on = junkCheck != .on
        var next = categories
        for i in next.indices where !next[i].isModels {
            let items = Self.ticked(next[i], on)
            if items != next[i].items { next[i].items = items }
        }
        Sound.play(.click)
        withAnimation(.hitShort) { categories = next }
    }

    // MARK: 清理

    func requestClean() {
        guard phase == .results, selectedCount > 0, !confirming else { return }
        Sound.play(.click)
        looking = true
        Task {
            let slow = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { lookingLong = true }
            }
            let skipped = await lookAgain()
            slow.cancel()
            looking = false
            lookingLong = false
            openConfirm(skipped)
        }
    }

    /// 打开确认表单。skipped：刚才再看一遍时取消了勾选的。
    func openConfirm(_ skipped: [CleanConfirm.Skipped] = []) {
        guard phase == .results, !confirming else { return }
        planClean(skipped)
        // 刚才还勾着的、现在一项都不剩也没什么可说的（比如刚从工具页移来，已经取消勾选了）
        guard plan?.targets.isEmpty == false || !skipped.isEmpty else { plan = nil; return Sound.play(.deny) }
        confirmingClean = true
    }

    /// 扫描完放了多久都有可能：打开确认表单之前把勾着的再看一遍，表单里写的才是现在的样子。
    /// 换了东西的、废纸篓的文件夹里又放进了东西的、多了 AI 模型的、应用刚打开的，取消勾选并说明，由用户再决定。
    /// （引擎删之前还会照同样的几条核对一遍。AI 模型不在这里看，只靠那一遍。）
    private func lookAgain() async -> [CleanConfirm.Skipped] {
        let ticked = categories.filter { !$0.isModels && $0.selectedCount > 0 }
        let asked = Dictionary(ticked.flatMap { $0.items.filter(\.selected).map { ($0.path, $0.seen ?? "") } }, uniquingKeysWith: { a, _ in a })
        guard !asked.isEmpty else { return [] }
        let op = Engine.begin()
        let home = homeOverride, volumeTrash = scanVolumeTrash, ids = ticked.map(\.id)
        let seen = await Task.detached(priority: .userInitiated) { () -> (fresh: [ScanItem], gone: Set<String>)? in
            guard let fresh = try? await Engine.look(op: op, at: asked, categories: ids, runningBundleIDs: Self.runningIDs(),
                                                     home: home, includeVolumeTrash: volumeTrash) else { return nil }
            return (fresh, Set(asked.keys.filter(Self.isGone)))
        }.value
        // 没看成就照原来的列表问：引擎删之前还会逐项核对，对不上的不删
        guard let seen, phase == .results else { return [] }
        return refresh(seen.fresh, asked: Set(asked.keys), gone: seen.gone)
    }

    /// 照再看一遍的结果更新列表：大小换成现在的，已经没了的去掉，变了的取消勾选。返回取消了勾选的那些。
    func refresh(_ fresh: [ScanItem], asked: Set<String>, gone: Set<String>) -> [CleanConfirm.Skipped] {
        let now = Dictionary(fresh.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var skipped: [CleanConfirm.Skipped] = []
        for c in categories.indices where !categories[c].isModels {
            var items = categories[c].items.filter { !gone.contains($0.path) }
            for i in items.indices where asked.contains(items[i].path) {
                let was = items[i]
                if var item = now[was.path] {
                    item.partial = was.partial
                    item.tied = was.tied
                    item.selected = item.changed == nil && !item.viewOnly
                    if let why = item.changed {
                        item.reason = why
                    } else if item.reason == nil, was.reason == TrashJournal.recentText || was.reason == TrashJournal.distrustText {
                        // 这两句是移走记录加上的，引擎不知道
                        item.reason = was.reason
                    }
                    items[i] = item
                } else {
                    items[i].selected = false
                }
                if !items[i].selected {
                    let why = items[i].changed ?? "现在没有可以清理的内容了"
                    skipped.append(.init(path: was.path, name: Catalog.title(for: was, app: AppLookup.shared.entry(for: was)), why: why))
                }
            }
            guard items != categories[c].items else { continue }
            items.sort { $0.bytes > $1.bytes }
            withAnimation(.hitShort) { categories[c].items = items }
        }
        return skipped
    }

    /// 正在运行的应用。runningApplications 和它的属性按文档可以在后台线程读。
    nonisolated private static func runningIDs() -> [String] {
        NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
    }

    /// 结果页开着的时候，工具页又往废纸篓里移了东西：扫描之后才进来的和列表里某一项同名，或者就是它放回去又移走了一次，
    /// 都不能再勾着，不然一清倒，那边“可以放回”就落空了。移完一批调用一次，打开确认框之前再看一次。
    /// （引擎删之前还会按 seen 核对，这里是让列表先说实话。）
    func untickFreshlyTrashed() {
        guard phase == .results, !confirmingClean, let c = categories.firstIndex(where: { $0.id == "trash" }) else { return }
        let items = TrashJournal.shared.unselect(categories[c].items, movedSince: scanStarted)
        guard items != categories[c].items else { return }
        withAnimation(.hitShort) { categories[c].items = items }
    }

    /// 记下现在勾着哪些、确认表单里怎么说。这两样必须是同一刻的。
    private func planClean(_ skipped: [CleanConfirm.Skipped] = []) {
        untickFreshlyTrashed()
        plan = CleanPlan(targets: categories.flatMap { c in c.items.filter(\.selected).map { ($0.path, c.id, $0.seen) } },
                         reclaimable: selectedReclaimable)
        confirm = CleanConfirm(categories, cross: crossSelected, skipped: skipped)
    }

    struct CleanPlan {
        /// seen：扫描时记下的标记，删之前引擎拿它核对还是不是那个东西。
        var targets: [(path: String, category: String, seen: String?)]
        var reclaimable: Int64
    }

    /// 删掉打开确认框那一刻勾着的东西（plan），不看现在勾着什么。
    func performClean() {
        guard phase == .results, !looking, let plan, !plan.targets.isEmpty else { return }
        self.plan = nil
        let targets = plan.targets.map { ($0.path, $0.category) }
        let owner = Dictionary(targets, uniquingKeysWith: { a, _ in a })
        cleanRemaining = [:]
        for (_, cat) in targets { cleanRemaining[cat, default: 0] += 1 }
        let order = categories.map(\.id).filter { cleanRemaining[$0] != nil }
        let target = plan.reclaimable
        let firstBytes = order.first.flatMap { category($0)?.selectedReclaimable } ?? 0
        let note = if !Set(order).isDisjoint(with: ["user_caches", "xcode", "dev_caches"]) {
            "删除的缓存会在应用需要时自动重建。"
        } else if order == [Catalog.models] {
            "删掉的模型要用时得重新下载。"
        } else {
            "删除的内容无法恢复。"
        }
        freedAt = [:]

        // 气流最响、光球收回、第一张卡片撞进来，都落在 gust 这一刻（听到、看到的时刻）
        let start = CACurrentMediaTime()
        let gust = start + Beat.cue + Beat.gust
        Sound.play(.cleanStart, at: start + Beat.cue)
        Haptics.tap()
        // 同一个动画事务（原因见 finishClean）。这些数字只给清理阶段新出现的视图用，跟着动画走也看不出区别。
        withAnimation(.hit) {
            cleanFinished = []
            cleanEngineDone = false
            cleanTargetBytes = target
            cleaningNote = note
            freedBytes = 0
            removedBytes = 0
            freedFloor = 0
            absorbedBytes = 0
            waitingBytes = firstBytes
            waitingID = order.first
            failures = []
            scanStopped = false
            cleanStopped = false
            spotless = false
            orbCharge += 1
            FrameMonitor.hit("charge")
            phase = .cleaning
            selection = .overview
            for i in categories.indices { categories[i].absorbed = false }
        }
        announce("正在清理")
        runID += 1
        cleanEngineFailed = false

        let marked = plan.targets.map { (path: $0.path, seen: $0.seen) }
        // 模型还没列完就开始清理：不等它，这次就不列了。叫停要在预留编号之前，不然连清理一起取消
        if listingModels {
            modelsCut = true
            Engine.cancel()
        }
        // 操作编号在主线程上当场取（见 startScan）
        let op = Engine.begin()
        let home = homeOverride
        let volumeTrash = scanVolumeTrash
        let (events, sink) = AsyncStream.makeStream(of: EngineEvent.self)
        // 清理后的磁盘空间在后台查（一次要几毫秒到二十几毫秒，放在主线程会正好卡在换阶段那一帧）。
        let previous = lastEngine
        let engine = Task.detached(priority: .userInitiated) { () -> (report: CleanReport?, gone: Set<String>, models: CategoryState?, error: String?, after: DiskInfo) in
            await previous?.value
            var report: CleanReport?
            var failure: String?
            do {
                report = try await Engine.clean(op: op, targets: marked, runningBundleIDs: Self.runningIDs(), home: home,
                                                includeVolumeTrash: volumeTrash) { sink.yield($0) }
            } catch {
                failure = error.localizedDescription
                sink.yield(.failed)
            }
            sink.finish()
            // 没删掉的项里，哪些其实是已经不在了（扫描之后被应用自己或系统删掉了）：不算失败
            let gone = Set((report?.failed ?? []).map(\.path).filter(Self.isGone))
            // 中途停下、又动过模型：剩下的模型谁和谁共用、哪个能删都可能变了，趁还没回到结果页重新列一遍
            var models: CategoryState?
            if let report, report.cancelled,
               (report.removed + report.failed.map(\.path)).contains(where: { owner[$0] == Catalog.models }) {
                models = await Engine.scanModels(op: Engine.begin(), home: home)
            }
            return (report, gone, models, failure, DiskInfo.current())
        }
        lastEngine = Task.detached { _ = await engine.value }

        work = Task { [weak self] in
            let consumer = Task { @MainActor [weak self] in
                for await ev in events {
                    guard let self else { return }
                    // 按了停止之后不再改任何被观察的状态：收尾时 finishStoppedClean 按引擎的报告一次改完。
                    // 收尾前一刻还有零散的不带动画的改动，会让读 phase 的视图漏掉这次换阶段（见 finishClean）。
                    if self.stopping { continue }
                    switch ev {
                    // 两种事件来自两个线程，数字可能稍微前后颠倒，所以取大的
                    case let .cleanTick(freed):
                        self.holdFreed()
                        self.freedBytes = max(self.freedBytes, freed)
                    case let .cleanProgress(path, _, freed):
                        self.holdFreed()
                        self.freedBytes = max(self.freedBytes, freed)
                        if let cat = owner[path] {
                            self.cleanRemaining[cat, default: 1] -= 1
                            if self.cleanRemaining[cat] == 0 {
                                self.freedAt[cat] = freed
                                self.cleanFinished.insert(cat)
                            }
                        }
                    case .failed:
                        self.cleanEngineFailed = true
                    default: break
                    }
                }
                if let self, !self.stopping {
                    self.holdFreed()
                    self.cleanEngineDone = true
                }
            }
            // 第一张卡片正好在气流最响的那一刻撞进光球，之后每隔 cardGap 起飞一张；引擎还没删完的等它。
            // 按停止时 work 会被取消：这里和 absorb 里的等待立刻醒来，不再飞新的卡片。
            var due = gust - Beat.display - Beat.flight
            var absorbed = 0
            while let self, absorbed < order.count, !self.cleanEngineFailed {
                await Self.sleep(until: due)
                if Task.isCancelled { break }
                let id = order[absorbed]
                let now = CACurrentMediaTime()
                if self.cleanFinished.contains(id) || self.cleanEngineDone {
                    let next = absorbed + 1 < order.count ? order[absorbed + 1] : nil
                    // 醒得准就照计划的时刻算，间隔不会一次次往后漂；晚了（刚才在等引擎，或主线程卡了一下）就从现在算
                    let launch = now - due < 0.004 ? due : now
                    // 赶上气流最响那一下的只能是第一张：这时光球正在收回，那就是它的反应，不再另外吞一口
                    let onGust = absorbed == 0 && launch + Beat.flight + Beat.display < gust + 0.02
                    await self.absorb(id, next: next, launch: launch, gulp: !onGust)
                    absorbed += 1
                    due = launch + Beat.cardGap
                } else if absorbed == 0 {
                    // 第一张没赶上：等光球收回来再撞
                    due = max(now + 0.03, gust - Beat.display + Beat.settle - Beat.flight)
                } else {
                    due = now + 0.03
                }
            }
            // 最后一张撞进去之后，让光球弹完再收尾
            if absorbed == order.count { await Self.sleep(until: due) }
            // 按了停止也一样等引擎返回：它的报告里写着哪些已经删掉了。
            let result = await engine.value
            _ = await consumer.value
            guard let self else { return }
            if !self.stopping { try? await Task.sleep(for: .milliseconds(200)) }
            // 按停止时其实已经轮完了，没有剩下可以接着清的：照常到完成页
            if self.stopping, let report = result.report, Self.leftUndone(report, of: owner.keys, gone: result.gone) {
                self.finishStoppedClean(report, gone: result.gone, models: result.models, after: result.after)
            } else {
                await self.finishClean(result.report, gone: result.gone, error: result.error, after: result.after)
            }
        }
    }

    /// 让一张卡片飞进光球，等到撞上为止。launch 是起飞的时刻；声音、光球、数字都从它算起。
    private func absorb(_ id: String, next: String?, launch: Double, gulp: Bool) async {
        guard let i = categories.firstIndex(where: { $0.id == id }) else { return }
        let nextBytes = next.flatMap { category($0)?.selectedReclaimable } ?? 0
        // 两声都现在就排好，主线程中途卡一下也不会让它们跑偏。途中按了停止，stop() 会把它们取消。
        let hit = launch + Beat.flight + Beat.display
        Sound.play(.fly, at: hit - Beat.whoosh)
        Sound.play(.absorb, at: hit)
        withAnimation(.plunge) { categories[i].absorbed = true }
        await Self.sleep(until: launch + Beat.flight)
        // 卡片撞进光球中心那一下：“噗”一声，光球吞一口，数字跳上去。途中按了停止就都不发生。
        guard phase == .cleaning, !stopping else { return }
        if gulp { orbGulp += 1 }
        withAnimation(.hit) {
            // 按引擎实际腾出的算，不按卡片上的大小：删不掉的、和别的文件共用空间的都没有真正腾出来
            absorbedBytes = max(absorbedBytes, freedAt[id] ?? freedBytes)
            waitingBytes = nextBytes
            waitingID = next
        }
        FrameMonitor.hit(gulp ? "gulp" : "impact", due: launch + Beat.flight)
        Haptics.tap(.alignment)
    }

    /// 睡到 CACurrentMediaTime 的某一刻，误差约 1 毫秒；已经过了就马上返回，任务被取消时立刻醒来。
    /// 每次都从固定的时刻算，不是“再睡多久”，所以一连串的间隔不会越漂越远。
    private static func sleep(until moment: Double) async {
        let wait = moment - CACurrentMediaTime()
        if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(1)) }
    }

    /// 换阶段时要改的状态全放进同一个 withAnimation 里，不要先改一串、再单独在动画里改 phase。
    /// 原因：同一轮里先有不带动画的改动、再进 withAnimation 改 phase 时，SwiftUI 会在 phase 的 willSet 里
    /// 先同步把那些改动画出来；读 phase 的视图如果正好在这次同步刷新里重算，读到的还是旧值，
    /// 之后就收不到这次 phase 的变化，停在上一个阶段（实测清理完成时约 1/8 的概率背景停在橙色、没进完成页的配色）。
    /// 这次删掉了哪些，说给工具页听。要在列表改掉之前算：大小从列表里来。
    private func cleaned(_ report: CleanReport?, gone: Set<String>) -> SpaceChange {
        guard let report else { return SpaceChange(.cleaned, [], partly: true) } // 引擎出错：说不清删了多少
        let out = gone.union(report.removed)
        let items = categories.flatMap(\.items).filter { out.contains($0.path) }.map {
            SpaceChange.Item(path: $0.path, ino: $0.identity?.ino ?? 0, bytes: $0.bytes, files: $0.files)
        }
        // 模型的大文件可能放在别的文件夹里，几个模型还会共用：树上对不准
        let models = Set(self.models?.items.map(\.path) ?? [])
        return SpaceChange(.cleaned, items, partly: report.failed.contains { $0.freed > 0 } || !models.isDisjoint(with: out))
    }

    /// 要删的里面还有没有停下来时没轮到、没删完的。
    nonisolated static func leftUndone(_ report: CleanReport, of targets: some Sequence<String>, gone: Set<String>) -> Bool {
        let settled = gone.union(report.removed).union(report.failed.filter { $0.error != cancelledError }.map(\.path))
        return targets.contains { !settled.contains($0) }
    }

    private func finishClean(_ report: CleanReport?, gone: Set<String>, error: String?, after: DiskInfo) async {
        let failed = report?.failed.filter { !gone.contains($0.path) } ?? []
        let change = cleaned(report, gone: gone)
        let outcome: CleanOutcome
        if let report {
            if !report.removed.isEmpty {
                outcome = .cleaned
            } else if !failed.isEmpty {
                outcome = .nothingRemoved
            } else {
                outcome = report.freedBytes > 0 ? .cleaned : .alreadyGone
            }
        } else {
            outcome = .failed
        }
        // 只有真删掉了东西才庆祝；全部失败、本来就不在了或引擎出错时不放完成音效和彩纸。
        // 对勾、彩纸都等到那一声最响的时候再出来。
        if outcome == .cleaned {
            Sound.play(.sparkle, after: 0.05)
            await Sound.playToHit(.cleanDone, paint: 0.02)
        }
        Haptics.tap(.generic)
        withAnimation(.hit) {
            if let report {
                freedBytes = report.reclaimed
                removedBytes = report.freedBytes
                failures = failed
                settle(removed: gone.union(report.removed), failed: failed)
            } else {
                errorMessage = "清理没有完成：\(error ?? "引擎没有返回结果")"
            }
            for c in categories.indices { categories[c].absorbed = false }
            disk = after
            cleanOutcome = outcome
            stopping = false
            if outcome == .cleaned {
                confetti += 1
                FrameMonitor.hit("confetti")
            }
            phase = .done
        }
        onCleaned?(change)
        // 引擎出错时会弹提示框，旁白自己会读它，不用再播报一遍
        if outcome != .failed {
            announce(doneTitle + (failures.isEmpty ? "" : "，有 \(failures.count.formatted()) 项没能删除"))
        }
    }

    /// 清理中途停下来：照引擎的报告把已经删掉的从列表里去掉，卡片全部回到原位，回到结果页。
    /// 剩下勾着的还可以再点“清理”接着删。不放完成音效、不撒彩纸。
    private func finishStoppedClean(_ report: CleanReport, gone: Set<String>, models: CategoryState?, after: DiskInfo) {
        let failed = report.failed.filter { !gone.contains($0.path) }
        let change = cleaned(report, gone: gone)
        Haptics.tap(.generic)
        withAnimation(.hit) {
            freedBytes = report.reclaimed
            removedBytes = report.freedBytes
            // 停止时正删到一半的那一项，引擎报“已取消”。它不算失败：留在列表里、照样勾着，标成“未删完”。
            failures = failed.filter { $0.error != Self.cancelledError }
            settle(removed: gone.union(report.removed), failed: failed)
            if let models { relist(models) }
            // 真的删不掉的取消勾选：再点“清理”多半还是删不掉，不能算进“还有几项没删”。想再试可以自己勾上。
            let stuck = Set(failures.map(\.path))
            for c in categories.indices {
                var items = categories[c].items
                for i in items.indices where stuck.contains(items[i].path) { items[i].selected = false }
                categories[c].items = items
                categories[c].absorbed = false
            }
            disk = after
            cleanStopped = true
            stopping = false
            phase = .results
        }
        onCleaned?(change)
        announce(stoppedCleanTitle + (failures.isEmpty ? "" : "，有 \(failures.count.formatted()) 项没能删除"))
    }

    /// 照引擎的报告更新列表：删掉的去掉；没删干净的减去已经删掉的部分、标成“未删完”，再按大小排好。
    func settle(removed: Set<String>, failed: [CleanFailure]) {
        let left = Dictionary(failed.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // 互相共用的几项删得只剩一项了：共用的那份从此归它，再删它就腾得出来
        var gained: [String: [SharedSet]] = [:]
        func shrink(_ sets: [SharedSet]) -> [SharedSet] {
            sets.compactMap { t in
                var t = t
                t.paths.subtract(removed)
                if t.paths.count == 1, let last = t.paths.first { gained[last, default: []].append(t) }
                return t.paths.count > 1 ? t : nil
            }
        }
        crossShared = shrink(crossShared)
        for c in categories.indices where !categories[c].together.isEmpty { categories[c].together = shrink(categories[c].together) }
        for c in categories.indices {
            var items = categories[c].items.filter { !removed.contains($0.path) }
            var changed = false
            for i in items.indices {
                for t in gained[items[i].path] ?? [] {
                    items[i].bytes += t.bytes
                    items[i].sharedBytes = max(0, items[i].sharedBytes - t.bytes)
                    items[i].reclaimable = min(items[i].bytes, items[i].reclaimable + t.reclaimable)
                    changed = true
                }
                guard let f = left[items[i].path], f.freed > 0 || f.error == Self.cancelledError else { continue }
                // 有硬链接时，空间算在最后删掉的那一项头上，可能比扫描时量的多，所以不低于 0
                items[i].bytes = max(0, items[i].bytes - f.freed)
                items[i].reclaimable = min(items[i].bytes, max(0, items[i].reclaimable - (f.reclaimed ?? f.freed)))
                items[i].partial = true
                items[i].seen = f.seen ?? items[i].seen
                changed = true
            }
            if changed { items.sort { $0.bytes > $1.bytes } }
            let before = categories[c]
            categories[c].items = items
            retie(c)
            categories[c].cleaned.count += before.items.count - items.count
            categories[c].cleaned.bytes += max(0, before.reclaimable - categories[c].reclaimable)
        }
    }

    /// 换上重新列出来的模型。勾选和“未删完”按路径接着用原来的。
    private func relist(_ fresh: CategoryState) {
        guard let c = categories.firstIndex(where: \.isModels) else { return }
        let old = Dictionary(categories[c].items.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var new = fresh
        new.cleaned = categories[c].cleaned
        new.items = fresh.items.map { item in
            guard let was = old[item.path] else { return item }
            var item = item
            item.selected = was.selected && !item.viewOnly
            item.partial = was.partial
            return item
        }
        categories[c] = new
    }

    /// 这个路径确实不存在了。用 lstat：不跟随符号链接，指向别处的链接断了不算；没有权限看也不算。
    nonisolated private static func isGone(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) != 0 && errno == ENOENT
    }

    func finish() {
        Sound.play(.click)
        withAnimation(.hit) {
            phase = .idle
            categories = []
            crossShared = []
            failures = []
            scanStopped = false
            cleanStopped = false
            selection = .overview
        }
    }

    // MARK: 自动演示（调试用）

    /// 环境变量 GLEAM_AUTOPILOT 驱动界面，方便录屏和截图，例如 "scan"、"scan,detail"、"scan,clean"。
    /// 自动清理只在 GLEAM_HOME 指向假家目录时生效（见 FakeHome），绝不会动真实文件。
    /// 量换页卡顿用的步骤：
    /// - `detail` / `detail:<id>`：进明细停 3 秒，再回总览停 1 秒；
    /// - `detail:<id>:stay` 只进不回（停 3 秒）；`:scroll` 滚到底再滚回顶；`:toggle` 每 0.5 秒勾一下第一项，共 8 次；
    /// - `flip:<id>:<n>`：总览和明细来回切 n 次，各停 1 秒；`overview` 回总览；`wait:<秒>` 干等。
    /// 测停止和流程用的步骤：
    /// - `stopscan:<毫秒>`：开始扫描，过这么久按停止；`stopclean:<毫秒>`：开始清理，过这么久按停止（只认假家目录）；
    /// - `startscan` / `startclean`：开始扫描 / 清理但不等它结束（清理只认假家目录），`stop` 按停止，
    ///   `settle` 等到扫描、清理都结束；
    /// - `toggleall:<id>`：点一下某个分类的“全部选中/全部不选”；`togglejunk`：首页的“全选”；`pick:<id>:<n>`：点一下第 n 项（从 0 数）；
    ///   `confirm`：打开清理确认框（不点按钮），`cancelconfirm`：关掉它；确认框开着时再走 `clean` 之类的步骤，等于点它的“清理”；
    /// - `mouse`：给自己发一个鼠标移动事件（只进本应用的事件队列），看声音引擎会不会被提前叫醒，配合 GLEAM_SFX_LOG；
    /// - `dump`：把当前列表（勾选、标记、路径）和没删掉的项打印到标准错误；`failures`：展开“没能删除”列表。
    func runAutopilot() async {
        guard let plan = ProcessInfo.processInfo.environment["GLEAM_AUTOPILOT"] else { return }
        let steps = plan.split(separator: ",").map(String.init)
        try? await Task.sleep(for: .seconds(1.5))
        for step in steps {
            let parts = step.split(separator: ":").map(String.init)
            let arg = parts.count > 1 ? parts[1] : ""
            switch step {
            case "scan":
                startScan()
                while phase == .scanning { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(2.5))
            case let s where s.hasPrefix("detail"):
                let id = parts.count > 1 ? parts[1] : "user_caches"
                let mode = parts.count > 2 ? parts[2] : ""
                withAnimation(.hit) { selection = .category(id) }
                switch mode {
                case "scroll":
                    try? await Task.sleep(for: .seconds(1))
                    for edge in [Edge.bottom, .top] {
                        NotificationCenter.default.post(name: .autopilotScroll, object: edge)
                        try? await Task.sleep(for: .seconds(2))
                    }
                case "toggle":
                    try? await Task.sleep(for: .seconds(1))
                    for _ in 0..<8 {
                        if let item = category(id)?.items.first { toggle(item: item, in: id) }
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                default:
                    try? await Task.sleep(for: .seconds(3))
                }
                if mode != "stay" {
                    withAnimation(.hit) { selection = .overview }
                    try? await Task.sleep(for: .seconds(1))
                }
            case let s where s.hasPrefix("flip"):
                let id = parts.count > 1 ? parts[1] : "user_caches"
                let n = parts.count > 2 ? Int(parts[2]) ?? 3 : 3
                for _ in 0..<n {
                    withAnimation(.hit) { selection = .category(id) }
                    try? await Task.sleep(for: .seconds(1))
                    withAnimation(.hit) { selection = .overview }
                    try? await Task.sleep(for: .seconds(1))
                }
            case "overview":
                withAnimation(.hit) { selection = .overview }
                try? await Task.sleep(for: .seconds(1))
            case let s where s.hasPrefix("wait"):
                let secs = parts.count > 1 ? Double(parts[1]) ?? 1 : 1
                try? await Task.sleep(for: .seconds(secs))
            case "clean" where isFakeHome:
                autopilotClean()
                while phase == .cleaning { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(3))
            case "startscan":
                startScan()
            case "startclean" where isFakeHome:
                autopilotClean()
            case let s where s.hasPrefix("stopclean:") && isFakeHome:
                autopilotClean()
                try? await Task.sleep(for: .milliseconds(Int(arg) ?? 900))
                stop()
                while phase == .cleaning { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .seconds(3))
            case let s where s.hasPrefix("stopscan:"):
                startScan()
                try? await Task.sleep(for: .milliseconds(Int(arg) ?? 800))
                stop()
                while phase == .scanning { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .seconds(2.5))
            case "stop":
                stop()
            case "settle":
                while phase == .scanning || phase == .cleaning { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .seconds(1))
            case let s where s.hasPrefix("toggleall:"):
                toggleAll(in: arg)
            case "togglejunk":
                toggleJunk()
            case let s where s.hasPrefix("pick:"):
                // pick:<id>:<第几项，从 0 数>：点一下那一行
                if let c = category(arg), let n = parts.count > 2 ? Int(parts[2]) : 0, c.items.indices.contains(n) {
                    toggle(item: c.items[n], in: arg)
                }
            case "confirm":
                requestClean()
                while looking { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .seconds(2))
            case "cancelconfirm":
                confirmingClean = false
                try? await Task.sleep(for: .seconds(1))
            case "mouse":
                if let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: NSApp.windows.first?.windowNumber ?? 0, context: nil,
                                                  eventNumber: 0, clickCount: 0, pressure: 0) {
                    NSApp.postEvent(event, atStart: false)
                }
                try? await Task.sleep(for: .milliseconds(300))
            case "dump":
                dumpState()
            case "failures":
                NotificationCenter.default.post(name: .autopilotExpandFailures, object: nil)
                try? await Task.sleep(for: .seconds(1))
            default:
                break
            }
        }
    }

    /// 自动演示的清理。确认框开着就当点了它的“清理”，否则跳过确认框直接清理现在勾着的。
    private func autopilotClean() {
        if confirmingClean { confirmingClean = false } else if !looking { planClean() }
        performClean()
    }

    /// 自动演示的 `dump` 步骤：每行一项，`item <是否勾选> <标记> <磁盘上还在不在> <字节数> <路径>`；
    /// 没删掉的项是 `failure <路径> — <原因>`。
    private func dumpState() {
        var out = "dump phase=\(phase) freed=\(freedBytes) removed=\(removedBytes) target=\(cleanTargetBytes)"
            + " selected=\(selectedCount) failures=\(failures.count)"
            + " scanned=\(scanDisplayBytes) found=\(totalFound) path=\(currentPath)\n"
        if models == nil { out += "models \(uncheckedText(Catalog.models))\n" }
        if phase == .results || phase == .done { out += "subtitle \(phase == .done ? doneSubtitle : resultsSubtitle)\n" }
        for t in crossShared { out += "cross reclaimable=\(t.reclaimable) \(t.paths.sorted())\n" }
        if confirmingClean { out += "confirm \(confirm.title) | \(confirm.text.replacingOccurrences(of: "\n", with: "⏎"))\n" }
        for f in failures { out += "failure \(f.path) — \(f.error) => \(f.reason)\n" }
        for c in categories {
            out += "category \(c.id) bytes=\(c.totalBytes) reclaimable=\(c.reclaimable) selected=\(c.selectedCount)"
                + " selected_reclaimable=\(c.selectedReclaimable) check=\(c.check) together=\(c.together.count)\n"
            for i in c.items {
                let exists = FileManager.default.fileExists(atPath: i.path) ? "exists" : "MISSING"
                let marks = [i.note, i.partial ? "partial" : nil, i.viewOnly ? "view_only" : nil,
                             i.hasModels ? "has_models" : nil, i.sharedBytes > 0 ? "shared=\(i.sharedBytes)" : nil,
                             i.sharesSpace ? "reclaimable=\(i.reclaimable)" : nil].compactMap { $0 }.joined(separator: "+")
                out += "item \(i.selected ? 1 : 0) \(marks.isEmpty ? "-" : marks) \(exists) \(i.bytes) \(i.path)\n"
            }
        }
        FileHandle.standardError.write(Data(out.utf8))
    }

    // MARK: 旁白播报

    /// 让旁白念一句话，不移动它的光标。没开旁白时什么也不会发生。
    /// 只在换阶段时调用，不能放进每秒几十次的进度更新里。
    /// 优先级用 .high：换阶段时按钮和文字会换掉，旁白光标跟着挪动，普通优先级的播报会被那一声打断。
    private func announce(_ text: String) {
        FrameMonitor.note("announce \(text)")
        var s = AttributedString(text)
        s.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(s).post()
    }

    private func announceScanResult() {
        if foundCount > 0 {
            announce("扫描完成，找到 \(foundText)")
        } else if trashDenied {
            announce("扫描完成，其他位置都很干净，废纸篓需要“完全磁盘访问权限”才能检查")
        } else {
            announce("扫描完成，没有找到可清理的内容")
        }
    }

    // MARK: 其他

    func openFullDiskAccessSettings() {
        let url = PermissionGate.fullDiskAccessURL
        if TestMode.skips("open \(url)") { return }
        NSWorkspace.shared.open(url)
    }

    func reveal(path: String) {
        if TestMode.skips("reveal \(path)") { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

extension Notification.Name {
    /// 自动演示让明细列表滚到某一头（object 是 Edge.top / .bottom），只给 GLEAM_AUTOPILOT 用。
    static let autopilotScroll = Notification.Name("GleamAutopilotScroll")
    /// 自动演示展开“没能删除”列表，只给 GLEAM_AUTOPILOT 用。
    static let autopilotExpandFailures = Notification.Name("GleamAutopilotExpandFailures")
}

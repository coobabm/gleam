import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI

// 工具页唯一的「移到废纸篓」通道。
//
// 流程（核对的细节见 MoveGate.swift 开头）：清单定格 → gleam_trash_check 核对 → 有可移的项才弹确认表单 →
// 确认后全部再核对一遍（里面刚有改动的文件夹再问一次）→ 先在移走记录里写下这一批要移哪些 → 逐段、逐项移：
// 后面的每一段动手前再核对那一段，每一项都和通行证比对身份、大小、时间，再交给 mover，移走一项记一项 →
// 交给撤销中心 → 告诉空间树和各页（ToolsModel.changed）→ 播 sink，在 sink 的打点那一刻把结果交还给页面。
//
// 从不调用 gleam_clean、removeItem、unlink：移动失败就跳过并报告，绝不退回到删除。
// 不用 NSWorkspace.recycle（可能弹管理员密码框），也不在 Rust 里 rename 进 ~/.Trash。

// MARK: - 移动器

/// 把一项移进废纸篓、从废纸篓移回来。
protocol TrashMoving: Sendable {
    /// 返回移进废纸篓之后的位置。
    func trash(_ url: URL) throws -> URL
    /// 用文字的路径，不用 URL：URL 会把名字里合在一起的字拆开写。
    func restore(_ trashed: String, to original: String) throws
}

/// 真实的废纸篓：`FileManager.trashItem`。注意它不认 HOME 环境变量，所以假家目录模式下绝不能用它。
struct SystemTrash: TrashMoving {
    func trash(_ url: URL) throws -> URL {
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        guard let out = out as URL? else { throw CocoaError(.fileWriteUnknown) }
        // 只解析父目录里的符号链接：被移走的这一项本身可能就是个链接，不能顺着它走
        let parent = ToolEnv.canonical(out.deletingLastPathComponent().path)
        return URL(fileURLWithPath: parent).appendingPathComponent(out.lastPathComponent)
    }

    func restore(_ trashed: String, to original: String) throws { try PutBack.move(trashed, to: original) }
}

/// 移回原处，名字和原来一个字节都不差。
/// FileManager 会把「가」「が」「é」这样合在一起的字拆开来写（NFD）：放回去看着一样，别的程序按原来的名字却对不上了。
enum PutBack {
    static func move(_ from: String, to original: String) throws {
        // 原处要是又有了同名的，不覆盖
        if renameatx_np(AT_FDCWD, from, AT_FDCWD, original, UInt32(RENAME_EXCL)) == 0 { return }
        let e = errno
        // 不在同一个卷上，或者这种卷不支持：只好让 FileManager 来
        guard e == EXDEV || e == ENOTSUP || e == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO) }
        try FileManager.default.moveItem(atPath: from, toPath: original)
    }
}

/// 假家目录模式：移进 `$GLEAM_HOME/.Trash`，重名时加「 2」「 3」。任何不在假家目录里的路径一律拒绝。
struct FakeTrash: TrashMoving {
    let home: String
    var trashDir: String { home + "/.Trash" }

    private func inside(_ path: String) -> Bool { path.hasPrefix(home + "/") }

    func trash(_ url: URL) throws -> URL {
        let src = url.path
        guard inside(src), !src.hasPrefix(trashDir + "/") else { throw CocoaError(.fileWriteNoPermission) }
        let fm = FileManager.default
        try fm.createDirectory(atPath: trashDir, withIntermediateDirectories: true)
        let name = url.lastPathComponent
        var dest = URL(fileURLWithPath: trashDir).appendingPathComponent(name)
        var n = 2
        var probe = stat()
        // 文件和包（.app 等）把编号插在扩展名前；普通文件夹（例如 com.example.Demo）加在最后，和访达一样
        var isDir: ObjCBool = false
        let plainDir = fm.fileExists(atPath: src, isDirectory: &isDir) && isDir.boolValue
            && !NSWorkspace.shared.isFilePackage(atPath: src)
        while lstat(dest.path, &probe) == 0 {
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            let candidate = plainDir || ext.isEmpty || stem.isEmpty ? "\(name) \(n)" : "\(stem) \(n).\(ext)"
            dest = URL(fileURLWithPath: trashDir).appendingPathComponent(candidate)
            n += 1
        }
        try fm.moveItem(at: url, to: dest)
        return dest
    }

    func restore(_ trashed: String, to original: String) throws {
        guard trashed.hasPrefix(trashDir + "/"), inside(original) else { throw CocoaError(.fileWriteNoPermission) }
        try PutBack.move(trashed, to: original)
    }
}

/// GLEAM_HOME 指向真实家目录里面（ToolEnv.viewOnlyHome）时用：什么都不移。
struct LockedTrash: TrashMoving {
    func trash(_ url: URL) throws -> URL { throw CocoaError(.fileWriteNoPermission) }
    func restore(_ trashed: String, to original: String) throws { throw CocoaError(.fileWriteNoPermission) }
}

// MARK: - 请求与结果

/// 想移到废纸篓的一项，来自哪一页。
struct RemovalCandidate: Hashable, Sendable, Identifiable {
    var path: String
    var dev: Int64
    var ino: UInt64
    /// 按已分配块计的大小（和界面上显示的一致）。
    var bytes: Int64
    var files: Int64?
    /// 只在卸载时必填。
    var bundleID: String?
    var page: ToolPage
    /// 放进来时它在树上的节点，星图上标记用。换了一棵树就不作数：要认东西只看路径和 (dev, ino)。
    var nodeID: UInt32?
    /// 显示用的名字；不给就用路径最后一段。
    var title: String?
    /// 视频工程的项必填：扫描时看到的样子。没有它，VideoGate 不发通行证，移不走。
    var video: VideoTicket?
    /// 列着它的那一页是什么时候开始读的（unix 纳秒）。那之后改过的文件不移；文件夹里面又有改动的，在表单上标出来。
    var asOf: Int64?
    /// 建议移走它，是因为已经解压到这个文件夹了：移之前再对一遍，文件夹没了、对不上了就不移。
    var unpackedTo: String?

    var id: String { path }
    var name: String { title ?? (path as NSString).lastPathComponent }

    init(path: String, dev: Int64, ino: UInt64, bytes: Int64, files: Int64? = nil, bundleID: String? = nil,
         page: ToolPage, nodeID: UInt32? = nil, title: String? = nil, video: VideoTicket? = nil, asOf: Int64? = nil,
         unpackedTo: String? = nil) {
        self.path = path
        self.dev = dev
        self.ino = ino
        self.bytes = bytes
        self.files = files
        self.bundleID = bundleID
        self.page = page
        self.nodeID = nodeID
        self.title = title
        self.video = video
        self.asOf = asOf
        self.unpackedTo = unpackedTo
    }

    /// 现在 lstat 一下取 (dev, ino)。路径不存在时返回 nil。
    static func current(path: String, bytes: Int64, page: ToolPage, nodeID: UInt32? = nil,
                        title: String? = nil) -> RemovalCandidate? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return RemovalCandidate(path: path, dev: Int64(st.st_dev), ino: UInt64(st.st_ino), bytes: bytes,
                                page: page, nodeID: nodeID, title: title)
    }
}

/// 移走某一项之前要先做的事，例如移走启动项的 plist 之前先 bootout 它。
/// 跟着那一项走：那一项核对过了、马上就要移的时候才做；它被拦下、换过了，就不做。做完了却没移成，再恢复原样。
struct PreAction: Sendable {
    /// 确认表单里显示，例如「先停止后台项 com.foo.helper」。
    var title: String
    /// 跟着哪一项（RemovalCandidate.path）。
    var path: String
    /// 它会停掉的程序（可执行文件的路径）。核对时告诉引擎，这个程序正开着就不算「应用正在运行」。
    var stops: String?
    var run: @Sendable () async -> PreActionResult
    /// 那一项最后没移成：把刚才停掉的重新加载。返回有没有成功。不给就是没什么可恢复的。
    var revert: (@Sendable () async -> Bool)?

    init(title: String, path: String, stops: String? = nil, run: @escaping @Sendable () async -> PreActionResult,
         revert: (@Sendable () async -> Bool)? = nil) {
        self.title = title
        self.path = path
        self.stops = stops
        self.run = run
        self.revert = revert
    }
}

struct PreActionResult: Sendable {
    var ok: Bool
    /// 停掉的启动项：写进对应 plist 那一条记录的 extra，撤销时据此重新 bootstrap。
    var agent: JournalEntry.Extra?
    var message: String?

    init(ok: Bool, agent: JournalEntry.Extra? = nil, message: String? = nil) {
        self.ok = ok
        self.agent = agent
        self.message = message
    }
}

/// 走到某一阶段时放的动画（例如应用本体已经移走，图标散开）。只是动画：不碰任何文件，这一段一项都不剩时也照放。
struct StageCue: Sendable {
    /// 确认表单里也显示，例如「应用移走之后，才会动下面这些」。
    var title: String
    var run: @Sendable () async -> Void
}

/// 分阶段移动的一段（卸载：[应用本体（abortOnFailure）, 启动项（before: bootout）, 残留]）。
struct MoveStage: Sendable {
    var label: String
    var items: [RemovalCandidate]
    var before: [PreAction] = []
    var cue: StageCue?
    var abortOnFailure = false
    /// 这一阶段核对时用的 purpose；nil 就用整次请求的。卸载时应用本体是 uninstall，残留是 leftovers，启动项 plist 是 agents。
    var purpose: TrashPurpose?

    init(label: String, items: [RemovalCandidate], before: [PreAction] = [], cue: StageCue? = nil, abortOnFailure: Bool = false,
         purpose: TrashPurpose? = nil) {
        self.label = label
        self.items = items
        self.before = before
        self.cue = cue
        self.abortOnFailure = abortOnFailure
        self.purpose = purpose
    }
}

struct MoveFailure: Error, Sendable, Hashable {
    var candidate: RemovalCandidate
    /// changed | missing | tcc_app_management | denied | failed | unchecked | expired | video_unchecked | video_expired，
    /// 或者确认之后引擎、页面拦下它时给的代码（keep_one、running、in_use、revalidate…）
    var code: String
    var reason: String
}

/// 一次移动的结果。在 sink 音效打点的那一刻交还给页面：页面这时开始收起动画，最快的那一帧正好落在声音上。
struct MoveOutcome: Sendable {
    var batch: String
    var moved: [RemovalCandidate]
    /// 清单里列着、却没有移的：移动失败，或者确认之后核对没有再通过。
    var failed: [MoveFailure]
    /// 清单里就写着「这些不会移动」的。
    var refused: [TrashCheckResult.Refused]
    /// abortOnFailure 的阶段失败、移走记录写不进去之后，剩下的一项都没碰。
    var untouched: [RemovalCandidate]
    /// 自己也被选中、但就在另一个移走了的文件夹里面的：跟着一起走了，没有单独的记录。
    var along: [RemovalCandidate] = []
    /// 没做成的 before 动作（例如「没能停止 com.foo.helper」）。它们不挡移动，但要告诉用户。
    var notes: [String] = []
    /// 正要动它才发现早就不在原处的。
    var missing: [RemovalCandidate] { failed.filter { $0.code == "missing" }.map(\.candidate) }
    var movedBytes: Int64 { moved.reduce(0) { $0 + $1.bytes } }
    var movedPaths: Set<String> { Set(moved.map(\.path) + along.map(\.path)) }
}

/// 确认表单要显示的东西。reclaim 在表单弹出后在后台算好再填上。
struct ConfirmRequest: Identifiable {
    struct Item: Identifiable, Hashable {
        var candidate: RemovalCandidate
        var isDir: Bool
        var warn: [String]
        var id: String { candidate.path }
    }
    struct Section: Identifiable {
        var id: String { label }
        var label: String
        var items: [Item]
        var before: [String]
    }
    let id = UUID()
    var purpose: TrashPurpose
    var sections: [Section]
    var refused: [TrashCheckResult.Refused]
    /// 就在列出来的文件夹里面、不再单独列出的有几项。
    var covered = 0
    var reclaim: ReclaimEstimate?
    /// 标题：要做的是哪件事、对谁做。不给就是「移到废纸篓？」。
    var title: String?
    /// 自定义的一句说明（例如重置应用）。不给就用默认的副标题。
    var note: String?
    /// 点了确认之后才发现，看清单的时候里面又有改动的文件夹：标出来，再问一次。
    var touched: Set<String> = []

    /// 标题下面要写出来的几句：不能只放在图标的提示里。
    var remarks: [Remark] {
        let items = items
        var out: [Remark] = []
        let cloud = items.filter { $0.warn.contains(TrashWarning.icloud) }
        if !cloud.isEmpty {
            let who = cloud.count == items.count ? (cloud.count == 1 ? "它" : "这些都") : "其中 \(cloud.count.formatted()) 项"
            let other = cloud.contains { $0.candidate.page == .atlas } ? "。只想腾出这台 Mac 的空间，用右键菜单里的“只留在云端”" : ""
            out.append(Remark(symbol: TrashWarning.symbol(TrashWarning.icloud), text: who + "在 iCloud 云盘里：移走以后，你的其他设备上也没有了" + other))
        }
        let edited = items.filter { $0.warn.contains(TrashWarning.edited) }.count
        if edited > 0 {
            out.append(Remark(symbol: TrashWarning.symbol(TrashWarning.edited),
                              text: "\(edited.formatted()) 个文件夹在列出来之后又有改动，里面可能有新东西，标了铅笔"))
        }
        let all = Covering(Set(items.map(\.id)))
        let both = items.filter { $0.candidate.unpackedTo.map(all.covers) == true }
        if let first = both.first {
            out.append(Remark(symbol: "doc.on.doc.fill", text: "“\(first.candidate.name)”\(both.count > 1 ? "等 \(both.count.formatted()) 个压缩包" : "")"
                              + "和从它解压出来的文件夹都在里面，两份会一起移走"))
        }
        return out
    }
    struct Remark: Hashable { var symbol: String; var text: String }

    var items: [Item] { sections.flatMap(\.items) }
    var count: Int { items.count }
    var bytes: Int64 { items.reduce(0) { $0 + $1.candidate.bytes } }
}

/// 移动中的进度（约 30 Hz 更新，给动画用）。
struct MoveProgress: Equatable {
    var done: Int
    var total: Int
    var current: String
    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

// MARK: - 服务

@MainActor
@Observable
final class TrashService {
    /// 正在等用户确认的请求（ToolHost 用它弹 TrashConfirmSheet）。
    var pending: ConfirmRequest?
    /// 正在移动时的进度。
    private(set) var progress: MoveProgress?
    private(set) var busy = false
    /// 定格、核对、确认之后再核对，每一项动手前的通行证都由它发（见 MoveGate.swift 开头的说明）。
    let gate: MoveGate
    /// 视频工程另外的一道闸：page 是 .video 的项，没有它发的通行证也移不走（见 moveOne）。
    let video = VideoGate()

    /// 最近一次请求里被拦下、没有移的路径。用户取消了也留着：页面据此重新看它们现在的样子。
    @ObservationIgnored private(set) var lastRefused: Set<String> = []

    @ObservationIgnored let mover: TrashMoving
    @ObservationIgnored private var decision: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private let queue = DispatchQueue(label: "dev.gleam.tools.trash", qos: .userInitiated)
    /// 动手之前先记下这一批打算移哪些。记不下来就一样都不移：没有记录就谈不上「可以放回」。
    @ObservationIgnored var onBegin: (@MainActor (_ batch: String, _ items: [JournalBegin.Item]) async -> Bool)?
    /// 刚移走的项（移动途中约 30 Hz 交一批）：马上写进移走记录。中途退出或崩溃时，已经移走的也找得回来。
    /// 返回 false 是没写进去：剩下的不再移。
    @ObservationIgnored var onEntries: (@MainActor ([JournalEntry]) async -> Bool)?
    /// 核对时发现已经不在原处的：列着它的页面要去掉。由 ToolsModel 接上。
    @ObservationIgnored var onMissing: (([SpaceChange.Item]) -> Void)?
    /// 移走以后还在废纸篓里的，由 ToolsModel 接上：算「清倒后能腾出多少」时，它们会一起被清倒。
    @ObservationIgnored var alreadyTrashed: () -> [JournalEntry] = { [] }
    /// 移完之后要做的事（交给撤销、告诉各页、移出篮子），由 ToolsModel 接上。
    @ObservationIgnored var onMoved: ((MoveOutcome, [JournalEntry]) -> Void)?
    /// 出错或全部被拒时的提示，由 ToolsModel 接到撤销中心的提示条上。
    @ObservationIgnored var onNotice: ((String, String?) -> Void)?

    init(mover: TrashMoving? = nil, gate: MoveGate? = nil) {
        self.mover = mover ?? Self.defaultMover()
        self.gate = gate ?? MoveGate()
    }

    private static func defaultMover() -> TrashMoving {
        if let fake = ToolEnv.fakeHome { return FakeTrash(home: fake) }
        return ToolEnv.viewOnlyHome == nil ? SystemTrash() : LockedTrash()
    }

    /// 移到废纸篓：核对 → 确认 → 再核对 → 移动。用户取消、全部被拒、出错时返回 nil。
    /// - Parameters:
    ///   - keepGroups: 只有重影文件用：每组的全部成员（包括不移的），policy 会核对每组至少留一份。
    ///   - note: 确认表单里代替默认副标题的一句话。
    ///   - revalidate: 页面自己的核对，见 MoveRevalidate。
    func requestMove(_ items: [RemovalCandidate], purpose: TrashPurpose, keepGroups: [[KeepMember]] = [],
                     before: [PreAction] = [], cue: StageCue? = nil, title: String? = nil, note: String? = nil,
                     revalidate: MoveRevalidate? = nil) async -> MoveOutcome? {
        await requestStagedMove([MoveStage(label: "", items: items, before: before, cue: cue)], purpose: purpose,
                                keepGroups: keepGroups, title: title, note: note, revalidate: revalidate)
    }

    /// 分阶段移动：只弹一次确认，按阶段分节列出；确认后逐个阶段执行（每一段动手之前再核对那一段）。
    /// abortOnFailure 的阶段只要有一项不能移，后面的阶段一项都不碰。
    func requestStagedMove(_ stages: [MoveStage], purpose: TrashPurpose, keepGroups: [[KeepMember]] = [],
                           title: String? = nil, note: String? = nil, revalidate: MoveRevalidate? = nil) async -> MoveOutcome? {
        guard !busy, pending == nil else { return nil }
        guard ToolEnv.viewOnlyHome == nil else {
            Sound.play(.deny)
            onNotice?("演示目录在你的家目录里面，这里只能看", "把 GLEAM_HOME 换成家目录以外的文件夹，才能试移动")
            return nil
        }
        var seen = Set<String>()
        let stages = stages.map { s -> MoveStage in
            var s = s
            s.items = s.items.filter { seen.insert($0.path).inserted }
            let mine = Set(s.items.map(\.path))
            s.before = s.before.filter { mine.contains($0.path) }
            return s
        }.filter { !$0.items.isEmpty }
        guard !stages.isEmpty else { return nil }
        busy = true
        lastRefused = []
        defer { busy = false }

        // 1. 清单定格，核对一遍
        var plan = MoveGate.Plan(stages: stages, purpose: purpose, keepGroups: keepGroups, revalidate: revalidate)
        let all = plan.items
        await gate.freeze(all)
        let check: MoveGate.Verdict
        do { check = try await gate.check(plan) } catch {
            Sound.play(.deny)
            onNotice?("没有移动任何东西", error.localizedDescription)
            return nil
        }
        lastRefused.formUnion(check.refused.map(\.path))
        noteMissing(check.refused, among: all)
        let sections = Self.sections(plan, check)

        // 2. 一项都不能移：不弹表单，响一下 deny，说明第一条原因
        guard !sections.isEmpty else {
            Sound.play(.deny)
            onNotice?(all.count == 1 ? "这一项不能移动" : "这些都不能移动", check.refused.first?.reason)
            return nil
        }
        // 必须中止的阶段里有被拒的项：整次都不做（例如应用本体不能移，就不能先清残留）
        if let bad = Self.blocker(plan, check) {
            Sound.play(.deny)
            onNotice?("\(bad.name) 不能移动，其余的也没有动", check.refused.first { $0.path == bad.path }?.reason ?? "核对没有通过")
            return nil
        }

        // 3. 确认。视频工程的整个工程没有「先列清单」这一步：一打开就核对，由 VideoGate 自己问。
        Sound.play(.click, volume: 0.6)
        /// 用户看过的清单。之后每一步只从这里面拿：只会少，绝不会多。
        var listed = Set(sections.flatMap { $0.items.map(\.id) })
        /// 清单上写着「这些不会移动」的。
        var shown = check.refused
        let films = all.filter { $0.page == .video && listed.contains($0.path) }
        let filmOnly = films.count == listed.count
        let wholeFilm = filmOnly && VideoGate.isWhole(films)
        if wholeFilm { video.prepare(films) }
        // 能腾出多少，视频工程扫描时已经逐个文件算过；几万张图片再走一遍要好几秒
        let known = filmOnly ? ReclaimEstimate(freedAtLeast: films.reduce(0) { $0 + $1.bytes },
                                               allocated: films.reduce(0) { $0 + ($1.video?.occupied ?? $1.bytes) }, complete: true) : nil
        pending = ConfirmRequest(purpose: purpose, sections: sections, refused: check.refused, covered: check.covered.count,
                                 reclaim: known, title: title, note: note)
        defer { pending = nil }
        var cleared: VideoGate.Clearance?
        var verdict: MoveGate.Verdict
        while true {
            if !wholeFilm {
                var jobs = known == nil ? [estimate(all.map(\.path).filter(listed.contains))] : []
                if pending?.touched.isEmpty == true, let j = markEdited(plan, listed) { jobs.append(j) }
                let yes = await withCheckedContinuation { decision = $0 }
                // 还没算完就不算了，把磁盘让给移动
                jobs.forEach(Job.cancel)
                guard yes else { return nil }
            }
            // 4a. 视频工程的项由引擎再核对一遍，有拦下的、有提醒的再问。表单留着，直到问完。
            let films = films.filter { listed.contains($0.path) }
            if !films.isEmpty {
                let answer = await video.clear(films)
                lastRefused.formUnion(video.refused)
                switch answer {
                case .cleared(let c): cleared = c
                case .cancelled: return nil
                case .failed(let why): return stopped("核对没有做完：\(why)")
                }
            }
            // 4b. 动手之前全部再核对一遍。看清单、回答问题的时候，东西可能已经变了。
            let held = Set(films.map(\.path)).subtracting(cleared.map { Array($0.passes.keys) } ?? [])
            switch await gate.recheck(plan, allowed: listed.subtracting(held), contents: true) {
            case .cancelled: return nil
            case .failed(let why): return stopped("核对没有做完：\(why)")
            case .done(let v): verdict = v
            }
            // 表单在这中间被关掉了，就当没有点过确认
            guard pending != nil else { return nil }
            lastRefused.formUnion(verdict.refused.map(\.path))
            noteMissing(verdict.refused, among: all)
            if let bad = Self.blocker(plan, verdict, among: listed) {
                let why = verdict.refused.first { $0.path == bad.path }?.reason ?? "核对没有通过"
                return stopped("\(bad.name)：\(why)")
            }
            // 4c. 看清单的时候里面又有改动的文件夹：说清楚，再问一次。同一个文件夹只问一次。
            guard !verdict.touched.isEmpty else { break }
            Sound.play(.deny, volume: 0.6)
            plan = Self.resized(plan, verdict.touched)
            let touched = Set(verdict.touched.keys)
            await gate.refreeze(all, told: touched)
            guard pending != nil, !gate.isCancelled else { return nil }
            let again = Self.sections(plan, verdict, touched: touched)
            // 这一遍已经拦下的不再问，也不会因为重新定格又混进来
            listed = Set(again.flatMap { $0.items.map(\.id) })
            shown += verdict.refused + (cleared?.refused ?? [])
            pending?.touched = touched
            pending?.sections = again
            pending?.refused = shown
            pending?.reclaim = known
        }
        plan = Self.resized(plan, verdict.sizes)
        pending = nil

        // 5. 逐个阶段移动。只移清单上的；没有再通过的写进结果，说明原因
        let late = Dictionary((verdict.refused + (cleared?.refused ?? [])).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let lateFailures = all.filter { listed.contains($0.path) }.compactMap { c in
            late[c.path].map { MoveFailure(candidate: c, code: $0.code, reason: $0.reason) }
        }
        plan.stages = plan.stages.map { s in
            var s = s
            s.items = s.items.filter { listed.contains($0.path) && verdict.passes[$0.path] != nil && ($0.page != .video || cleared?.passes[$0.path] != nil) }
            // 整个工程、整一期：扫描给的大小只是上限，核对时逐个文件算出来了就换成实数，提示条和记录里写的都是它
            if wholeFilm, let n = cleared?.freed {
                s.items = s.items.map { c in
                    var c = c
                    c.bytes = n
                    c.video?.upTo = false
                    return c
                }
            }
            return s
        }
        guard let (done, entries) = await perform(plan, passes: verdict.passes, films: cleared?.passes ?? [:]) else {
            return stopped("移走记录写不进去，移走的东西以后就没法放回原处")
        }
        var outcome = done
        outcome.refused = shown
        outcome.failed = lateFailures + outcome.failed
        if outcome.moved.contains(where: { $0.page == .video }) {
            outcome.notes.append(outcome.moved.contains { $0.video?.upTo == true } ? "清倒废纸篓后才会真正腾出，最多这么多" : "清倒废纸篓后才会真正腾出")
        }
        lastRefused.formUnion(outcome.failed.map(\.candidate.path))
        noteMissing(outcome.missing.map { .init(path: $0.path, code: "missing", reason: "") }, among: all)
        let gone = outcome.movedPaths
        let along = Set(check.covered.filter { gone.contains($0.by) }.map(\.path))
        outcome.along = all.filter { along.contains($0.path) }

        // 6. 记账、撤销、告诉各页；播 sink，等到它的打点再把结果交给页面
        onMoved?(outcome, entries)
        if !outcome.moved.isEmpty {
            Sound.play(.sink)
            Haptics.tap(.alignment)
            try? await Task.sleep(for: .seconds(Sfx.sink.hitOffset))
        } else {
            Sound.play(.deny)
        }
        return outcome
    }

    /// 表单的「移到废纸篓」。
    func confirm() {
        decision?.resume(returning: true)
        decision = nil
    }

    /// 表单的「取消」（或 Esc、回车）。已经开始移动之后再来的（表单收起时 SwiftUI 也会调一次）不起作用。
    func cancel() {
        decision?.resume(returning: false)
        decision = nil
        video.cancel()
        if pending != nil { gate.cancel() }
    }

    // MARK: 内部

    /// 确认之后没有做成：说明原因，什么都没有动。
    private func stopped(_ why: String) -> MoveOutcome? {
        Sound.play(.deny)
        onNotice?("没有移动任何东西", why)
        return nil
    }

    /// 核对时说「已经不在了」的，自己再看一眼，确实不在才告诉各页。
    private func noteMissing(_ refused: [TrashCheckResult.Refused], among all: [RemovalCandidate]) {
        let gone = Set(refused.lazy.filter { $0.code == "missing" }.map(\.path)).filter {
            var st = stat()
            return lstat($0, &st) != 0 && (errno == ENOENT || errno == ENOTDIR)
        }
        guard !gone.isEmpty else { return }
        onMissing?(all.filter { gone.contains($0.path) }.map { SpaceChange.Item(path: $0.path, ino: $0.ino, bytes: $0.bytes, files: $0.files ?? 0, page: $0.page) })
    }

    /// 后台看清单上的文件夹从列出来到现在里面有没有改动，有的在表单上标出来。返回可以叫停它的编号。
    /// 没等它看完就点了确认也没关系：动手之前的核对会看同一件事，那时再问。
    private func markEdited(_ plan: MoveGate.Plan, _ listed: Set<String>) -> UInt64? {
        let job = Job.begin(), id = pending?.id
        Task { [weak self] in
            guard let edited = await self?.gate.edited(plan, allowed: listed, job: job), !edited.isEmpty,
                  let self, self.pending?.id == id, self.pending?.touched.isEmpty == true, let sections = self.pending?.sections else { return }
            self.gate.mention(edited)
            withAnimation(.hitShort) {
                self.pending?.sections = sections.map { s in
                    var s = s
                    s.items = Self.ordered(s.items.map { i in
                        var i = i
                        if edited.contains(i.id) { i.warn.insert(TrashWarning.edited, at: 0) }
                        return i
                    })
                    return s
                }
            }
        }
        return job
    }

    /// 要用户多看一眼的排在前面：刚有改动的、在 iCloud 里的。
    private static func ordered(_ items: [ConfirmRequest.Item]) -> [ConfirmRequest.Item] {
        func rank(_ i: ConfirmRequest.Item) -> Int {
            i.warn.contains(TrashWarning.touched) || i.warn.contains(TrashWarning.edited) ? 0 : i.warn.contains(TrashWarning.icloud) ? 1 : 2
        }
        return (0...2).flatMap { r in items.filter { rank($0) == r } }
    }

    /// 后台算「清倒后至少腾出多少」，算好填进表单；清单上的大小也换成现在量的。返回可以叫停它的编号。
    private func estimate(_ paths: [String]) -> UInt64 {
        let job = Job.begin()
        let id = pending?.id
        let already = alreadyTrashed().suffix(500).map(\.trashed)
        Task { [weak self] in
            let est = await ReclaimEstimator.estimate(paths: paths, job: job, trashed: already)
            guard let self, self.pending?.id == id, self.pending?.reclaim == nil else { return }
            self.pending?.reclaim = est
            guard est.complete, !est.sizes.isEmpty, let sections = self.pending?.sections else { return }
            let now = sections.map { s in
                var s = s
                // 视频工程的大小是「能腾出多少」，另有算法
                s.items = s.items.map { i in
                    guard i.candidate.page != .video, let n = est.sizes[i.id] else { return i }
                    var i = i
                    i.candidate.bytes = n
                    return i
                }
                return s
            }
            if now.map({ $0.items.map(\.candidate.bytes) }) != sections.map({ $0.items.map(\.candidate.bytes) }) { self.pending?.sections = now }
        }
        return job
    }

    /// 表单上的几节：只列核对通过的。里面刚有改动的排到前面，加上标记。
    private static func sections(_ plan: MoveGate.Plan, _ v: MoveGate.Verdict, touched: Set<String> = []) -> [ConfirmRequest.Section] {
        plan.stages.map { s in
            let items = s.items.compactMap { c in
                v.ok[c.path].map { ConfirmRequest.Item(candidate: c, isDir: $0.isDir,
                                                       warn: (touched.contains(c.path) ? [TrashWarning.touched] : []) + $0.warn) }
            }
            return ConfirmRequest.Section(label: s.label,
                                          items: ordered(items),
                                          before: (s.cue.map { [$0.title] } ?? []) + s.before.filter { v.ok[$0.path] != nil }.map(\.title))
        }.filter { !$0.items.isEmpty }
    }

    /// 必须整段都能移的阶段里，第一个没有通过的。
    private static func blocker(_ plan: MoveGate.Plan, _ v: MoveGate.Verdict, among listed: Set<String>? = nil) -> RemovalCandidate? {
        let inside = Set(v.covered.map(\.path))
        return plan.stages.lazy.filter(\.abortOnFailure).flatMap(\.items)
            .first { v.ok[$0.path] == nil && !inside.contains($0.path) && listed?.contains($0.path) ?? true }
    }

    /// 大小换成刚量的。
    private static func resized(_ plan: MoveGate.Plan, _ now: [String: Measured]) -> MoveGate.Plan {
        var plan = plan
        for i in plan.stages.indices {
            for j in plan.stages[i].items.indices {
                guard let m = now[plan.stages[i].items[j].path] else { continue }
                plan.stages[i].items[j].bytes = m.bytes
                plan.stages[i].items[j].files = m.files
            }
        }
        return plan
    }

    /// 逐段移动。返回 nil：移走记录写不进去，一样都没有动。
    private func perform(_ plan: MoveGate.Plan, passes: [String: MovePass], films: [String: VideoPass]) async -> (MoveOutcome, [JournalEntry])? {
        let batch = UUID().uuidString
        let total = plan.items.count
        var out = MoveOutcome(batch: batch, moved: [], failed: [], refused: [], untouched: [])
        var entries: [JournalEntry] = []
        guard total > 0 else { return (out, entries) }
        let intent = plan.items.map { JournalBegin.Item(path: $0.path, dev: $0.dev, ino: $0.ino) }
        if let onBegin { guard await onBegin(batch, intent) else { return nil } }

        var passes = passes
        progress = MoveProgress(done: 0, total: total, current: "")
        defer { progress = nil }
        var written = 0
        func flush() async -> Bool {
            guard written < entries.count else { return true }
            let new = Array(entries[written...])
            written = entries.count
            return await onEntries?(new) ?? true
        }
        var done = 0
        var lastTick = Date.distantPast
        var halted = false
        var stoppedPrograms: [String] = []

        /// 重新核对这一段还没移的，没再通过的写进结果。返回还能移的。
        func again(_ stage: MoveStage, _ items: [RemovalCandidate]) async -> [RemovalCandidate] {
            var p = plan
            p.stages = [stage]
            p.stages[0].items = items
            p.stopped = stoppedPrograms
            let result = await gate.recheck(p, allowed: Set(items.map(\.path)), contents: false)
            var why: [String: TrashCheckResult.Refused] = [:]
            var left: [RemovalCandidate] = []
            switch result {
            case .done(let v):
                for (k, pass) in v.passes { passes[k] = pass }
                why = Dictionary(v.refused.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                left = items.filter { v.passes[$0.path] != nil }
            case .cancelled: break
            case .failed(let e): why = Dictionary(items.map { ($0.path, .init(path: $0.path, code: "failed", reason: "核对没有做完：\(e)")) },
                                                  uniquingKeysWith: { a, _ in a })
            }
            let ok = Set(left.map(\.path))
            for c in items where !ok.contains(c.path) {
                let r = why[c.path]
                out.failed.append(MoveFailure(candidate: c, code: r?.code ?? MovePass.missing.code, reason: r?.reason ?? MovePass.missing.reason))
                done += 1
            }
            return left
        }

        for (n, stage) in plan.stages.enumerated() {
            if halted { out.untouched += stage.items; continue }
            await stage.cue?.run()
            // 前面几段、动画都花了时间：后面的每一段动手之前再核对一遍
            var rest = n == 0 ? stage.items : await again(stage, stage.items)
            let purpose = plan.purpose(of: stage)
            while !rest.isEmpty {
                let c = rest.removeFirst()
                if passes[c.path]?.expired() == true {
                    // 东西太多，核对过了很久才轮到：剩下的（连同它）再核对一遍
                    rest = await again(stage, [c] + rest)
                    if rest.isEmpty { break }
                    if rest[0].path != c.path { continue }
                    rest.removeFirst()
                }
                let (r, agent) = await move(c, stage, pass: passes[c.path], film: films[c.path], purpose: purpose, notes: &out.notes)
                switch r {
                case .success(let m):
                    var c = c
                    // 普通文件按动手那一刻占的块算；文件夹在确认之后量过了。视频工程写的是能腾出多少，占多大另记
                    if c.page != .video, let n = m.fileBytes { c.bytes = n }
                    out.moved.append(c)
                    if let p = stage.before.first(where: { $0.path == c.path })?.stops { stoppedPrograms.append(p) }
                    entries.append(JournalEntry(batch: batch, original: c.path, trashed: m.trashed, bytes: c.bytes,
                                                at: Date().timeIntervalSince1970, purpose: purpose, page: c.page.rawValue,
                                                parentDev: m.parentDev, parentIno: m.parentIno, dev: m.id.dev, ino: m.id.ino,
                                                addedAt: m.addedAt,
                                                extra: agent ?? (c.video?.upTo == true ? .init(upTo: true) : nil),
                                                occupied: m.fileBytes ?? (c.page == .video ? c.video?.occupied : c.bytes), files: c.files, isDir: m.isDir))
                case .failure(let f):
                    out.failed.append(f)
                }
                done += 1
                if Date().timeIntervalSince(lastTick) > 1.0 / 30 || done == total {
                    lastTick = Date()
                    // 先记下来，再让界面知道
                    let kept = await flush()
                    progress = MoveProgress(done: done, total: total, current: c.name)
                    if !kept {
                        out.untouched += rest
                        rest = []
                        halted = true
                        out.notes.insert("移走记录写不进去了，剩下的没有移动", at: 0)
                    }
                }
            }
            if stage.abortOnFailure, out.failed.contains(where: { f in stage.items.contains { $0.path == f.candidate.path } }) {
                halted = true
            }
        }
        if await !flush() { out.notes.insert("移走记录没能写完整", at: 0) }
        return (out, entries)
    }

    /// 移一项：先做跟着它的动作（停掉启动项），再移；没移成就恢复原样。
    private func move(_ c: RemovalCandidate, _ stage: MoveStage, pass: MovePass?, film: VideoPass?, purpose: TrashPurpose,
                      notes: inout [String]) async -> (Result<Moved, MoveFailure>, JournalEntry.Extra?) {
        var agent: JournalEntry.Extra?
        let pre = stage.before.first { $0.path == c.path }
        if let pre {
            // 换过了的就连停都不停
            if let bad = Self.refusal(c, pass: pass, film: film) { return (.failure(bad), nil) }
            let r = await pre.run()
            agent = r.agent
            if !r.ok { notes.append(r.message ?? "没做成：\(pre.title)") }
        }
        let mover = mover
        let r: Result<Moved, MoveFailure> = await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: Self.moveOne(c, pass: pass, film: film, mover: mover, purpose: purpose)) }
        }
        if case .failure = r, let pre, agent?.wasLoaded == true, let revert = pre.revert, await !revert() {
            notes.append("\(agent?.agentLabel ?? c.name) 停掉了却没能重新启动，注销再登录后生效")
        }
        return (r, agent)
    }

    /// 移走的一项：在废纸篓里的位置、它的身份、原来父目录的身份、原来的「添加日期」（放回时恢复）。
    struct Moved {
        var trashed: String
        var id: FileIdentity
        var parentDev: Int64
        var parentIno: UInt64
        var addedAt: Double?
        var isDir = false
        /// 普通文件占的块；文件夹是 nil。
        var fileBytes: Int64?
    }

    /// 现在 lstat 一下，和通行证对一遍。能移返回 nil。
    nonisolated private static func refusal(_ c: RemovalCandidate, pass: MovePass?, film: VideoPass?) -> MoveFailure? {
        var st = stat()
        guard lstat(c.path, &st) == 0 else {
            return MoveFailure(candidate: c, code: "missing", reason: "已经不在了")
        }
        let bad: (code: String, reason: String)?
        if let pass { bad = pass.problem(path: c.path, st) } else { bad = MovePass.missing }
        if let bad { return MoveFailure(candidate: c, code: bad.code, reason: bad.reason) }
        if c.page == .video {
            let bad: (code: String, reason: String)?
            if let film { bad = film.problem(path: c.path, st) } else { bad = VideoPass.missing }
            if let bad { return MoveFailure(candidate: c, code: bad.code, reason: bad.reason) }
        }
        return nil
    }

    /// 在后台串行队列上移一项：先 lstat，和 MoveGate 发的通行证比对，记下父目录的身份，再交给 mover。
    /// 没有通行证、对不上，一律不动；视频工程的项还要有 VideoGate 发的那一张。
    nonisolated static func moveOne(_ c: RemovalCandidate, pass: MovePass?, film: VideoPass? = nil, mover: TrashMoving,
                                    purpose: TrashPurpose) -> Result<Moved, MoveFailure> {
        if let bad = refusal(c, pass: pass, film: film) { return .failure(bad) }
        guard let pass else { return .failure(MoveFailure(candidate: c, code: MovePass.missing.code, reason: MovePass.missing.reason)) }
        var st = stat(), pst = stat()
        let sized = lstat(c.path, &st) == 0 && !pass.stamp.isDir
        let parent = (c.path as NSString).deletingLastPathComponent
        guard lstat(parent, &pst) == 0 else {
            return .failure(MoveFailure(candidate: c, code: "missing", reason: "所在的文件夹已经不在了"))
        }
        let added = AddedDate.read(c.path)
        do {
            let trashed = try mover.trash(URL(fileURLWithPath: c.path))
            // 移动之前就认下的身份：同一个卷上移动 inode 不变。没有完全磁盘访问权限时看不了废纸篓，不能等移完再去读
            // （读得到就以读到的为准：放回时比的是废纸篓里的那一个）
            var id = pass.stamp.id
            var now = stat()
            if lstat(trashed.path, &now) == 0 { id = FileIdentity(dev: Int64(now.st_dev), ino: UInt64(now.st_ino)) }
            return .success(Moved(trashed: trashed.path, id: id, parentDev: Int64(pst.st_dev), parentIno: UInt64(pst.st_ino), addedAt: added,
                                  isDir: pass.stamp.isDir, fileBytes: sized ? Int64(st.st_blocks) * 512 : nil))
        } catch {
            let ns = error as NSError
            let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            let denied = ns.code == NSFileWriteNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES)
            if purpose == .uninstall, c.path.lowercased().hasSuffix(".app"), denied {
                return .failure(MoveFailure(candidate: c, code: "tcc_app_management",
                                            reason: "系统的“App 管理”权限挡住了移动。可以在系统设置里允许 Gleam，或在访达里手动拖进废纸篓"))
            }
            return .failure(MoveFailure(candidate: c, code: denied ? "denied" : "failed",
                                        reason: denied ? "没有权限移动它" : ns.localizedDescription))
        }
    }
}

// MARK: - 添加日期

/// 访达里的「添加日期」（ATTR_CMN_ADDEDTIME）。每移动一次，系统就把它改成现在：放回原处之后不改回来，
/// 一个放了两年的安装包会显示「今天放入」，也不再算「很久没动过」。改自己的文件不需要额外权限。
enum AddedDate {
    private static let options: UInt32 = 0x1 // FSOPT_NOFOLLOW

    private static func request() -> attrlist {
        var al = attrlist()
        al.bitmapcount = 5 // ATTR_BIT_MAP_COUNT
        al.commonattr = 0x1000_0000 // ATTR_CMN_ADDEDTIME
        return al
    }

    /// unix 秒；读不到时是 nil。
    static func read(_ path: String) -> Double? {
        var al = request()
        var buf = [UInt8](repeating: 0, count: 4 + MemoryLayout<timespec>.size)
        let rc = buf.withUnsafeMutableBytes { getattrlist(path, &al, $0.baseAddress!, $0.count, options) }
        guard rc == 0 else { return nil }
        let ts = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: timespec.self) }
        guard ts.tv_sec > 0 else { return nil }
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    @discardableResult
    static func write(_ path: String, _ at: Double) -> Bool {
        var al = request()
        var ts = timespec(tv_sec: Int(at), tv_nsec: Int((at - at.rounded(.down)) * 1e9))
        return setattrlist(path, &al, &ts, MemoryLayout<timespec>.size, options) == 0
    }
}

// MARK: - 实际可释放

/// 清倒废纸篓后实际能腾出多少（考虑 APFS 克隆和硬链接）。克隆多的文件夹，
/// 按已分配块算会把收益夸大到两倍左右，所以确认表单里另给一个「至少」的数。
struct ReclaimEstimate: Sendable, Equatable {
    /// 至少能腾出的字节数。
    var freedAtLeast: Int64
    /// 按已分配块算的总数（和 du 一致）。
    var allocated: Int64
    /// 预算内没算完时为 false：freedAtLeast 只包括算过的部分。
    var complete: Bool
    /// 每一项现在多大（已分配）。只有引擎算的才有。
    var sizes: [String: Int64] = [:]
}

/// getattrlist 读到的克隆信息（ATTR_CMNEXT_*）。
struct CloneInfo: Sendable {
    var privateSize: Int64?
    var cloneID: UInt64
    var extFlags: UInt64
    var cloneRefcnt: UInt32?
    var compressed: Bool

    /// EF_MAY_SHARE_BLOCKS
    var mayShareBlocks: Bool { extFlags & 0x1 != 0 }

    /// 只属于这个文件的字节数。PRIVATESIZE 对 UF_COMPRESSED 的文件总是 0，这时用已分配大小。
    func privateBytes(alloc: Int64) -> Int64 {
        if compressed && !mayShareBlocks { return alloc }
        return privateSize ?? alloc
    }

    /// 读一个普通文件的克隆信息；不支持的卷（返回 EINVAL 等）返回 nil。
    static func read(_ path: String) -> CloneInfo? {
        var al = attrlist()
        al.bitmapcount = 5 // ATTR_BIT_MAP_COUNT
        al.commonattr = 0x8000_0000 | 0x0004_0000 // ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_FLAGS
        // ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT
        al.forkattr = 0x8 | 0x100 | 0x200 | 0x1000
        var buf = [UInt8](repeating: 0, count: 128)
        // FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED
        let rc = buf.withUnsafeMutableBytes { getattrlist(path, &al, $0.baseAddress, $0.count, 0x1 | 0x20) }
        guard rc == 0 else { return nil }
        return buf.withUnsafeBytes { raw -> CloneInfo? in
            let len = Int(raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard len >= 24, len <= raw.count else { return nil }
            var off = 4
            let common = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self)
            let fork = raw.loadUnaligned(fromByteOffset: off + 16, as: UInt32.self)
            off += 20
            func take<T>(_ t: T.Type) -> T? {
                let size = MemoryLayout<T>.size
                guard off + size <= len else { return nil }
                defer { off += size }
                return raw.loadUnaligned(fromByteOffset: off, as: T.self)
            }
            var flags: UInt32 = 0
            if common & 0x0004_0000 != 0 { flags = take(UInt32.self) ?? 0 }
            let priv = fork & 0x8 != 0 ? take(Int64.self) : nil
            let cloneID = fork & 0x100 != 0 ? take(UInt64.self) ?? 0 : 0
            let ext = fork & 0x200 != 0 ? take(UInt64.self) ?? 0 : 0
            let refcnt = fork & 0x1000 != 0 ? take(UInt32.self) : nil
            return CloneInfo(privateSize: priv, cloneID: cloneID, extFlags: ext, cloneRefcnt: refcnt,
                             compressed: flags & 0x20 != 0) // UF_COMPRESSED
        }
    }
}

enum ReclaimEstimator {
    /// 引擎能算（gleam_measure 带 reclaim）就用引擎：多线程，不限时，表单关上时靠 job 取消。
    /// 引擎还不支持时用下面的 Swift 版，最多算 3 秒。
    /// trashed：已经在废纸篓里的。几份克隆分几次移走时，最后一份移走，共用的那份也就腾得出来了。
    static func estimate(paths: [String], job: UInt64, trashed: [String] = []) async -> ReclaimEstimate {
        if !ToolEngine.isFake, let m = try? await ToolEngine.measure(paths: paths, job: job, reclaim: true, trashed: trashed), let r = m.reclaim {
            return ReclaimEstimate(freedAtLeast: r.freedAtLeast, allocated: r.allocated, complete: !m.cancelled,
                                   sizes: Dictionary(m.items.filter { !$0.missing }.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a }))
        }
        return await Task.detached(priority: .utility) { estimate(paths: paths, budget: 3) }.value
    }

    /// 遍历这些路径（目录整棵），在 budget 秒内算出「至少能腾出」多少。只读元数据，不跟随符号链接。
    /// freed = Σ 只属于自己的字节
    ///       + 整组克隆都被选中时，这组的数据算一次
    ///       + 一个 inode 的全部硬链接都被选中时，它的大小算一次
    static func estimate(paths: [String], budget: TimeInterval) -> ReclaimEstimate {
        let deadline = Date().addingTimeInterval(budget)
        var freed: Int64 = 0
        var allocated: Int64 = 0
        var complete = true
        struct Group { var seen: UInt32; var total: UInt32; var alloc: Int64 }
        var links: [String: Group] = [:]
        var clones: [String: Group] = [:]
        var visited = 0
        outer: for p in paths {
            var stop = false
            FakeFTS.walk(p) { e in
                visited += 1
                if visited % 256 == 0, Date() > deadline { stop = true; return .stop }
                guard let st = e.stat else { return .next }
                let alloc = Int64(st.st_blocks) * 512
                switch e.info {
                case FTS_F:
                    if st.st_nlink > 1 {
                        // 同一个 inode 的数据只算一次（和 du 一样）
                        let key = "\(st.st_dev):\(st.st_ino)"
                        var g = links[key] ?? Group(seen: 0, total: UInt32(st.st_nlink), alloc: alloc)
                        if g.seen == 0 { allocated += alloc }
                        g.seen += 1
                        links[key] = g
                        return .next
                    }
                    allocated += alloc
                    guard let info = CloneInfo.read(e.path) else { freed += alloc; return .next }
                    if info.mayShareBlocks, let rc = info.cloneRefcnt, rc > 1 {
                        // 克隆家族：自己改过的部分算自己的；整个家族都被选中时，共用的数据再算一次
                        freed += info.privateSize ?? 0
                        let key = "\(st.st_dev):\(info.cloneID)"
                        // 共用部分 = 已分配 - 自己独有的；取每个成员里最小的，保证是「至少」
                        let shared = max(0, alloc - (info.privateSize ?? 0))
                        var g = clones[key] ?? Group(seen: 0, total: rc, alloc: shared)
                        g.alloc = min(g.alloc, shared)
                        g.seen += 1
                        clones[key] = g
                    } else {
                        freed += info.privateBytes(alloc: alloc)
                    }
                case FTS_D, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                    allocated += alloc
                    freed += alloc
                default:
                    break
                }
                return .next
            }
            if stop { complete = false; break outer }
        }
        for g in links.values where g.seen >= g.total { freed += g.alloc }
        for g in clones.values where g.seen >= g.total { freed += g.alloc }
        return ReclaimEstimate(freedAtLeast: min(freed, allocated), allocated: allocated, complete: complete)
    }
}

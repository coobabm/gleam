import Darwin
import Foundation
import Observation

// 视频工程移到废纸篓之前的最后一道闸，由 TrashService 自己调用，页面绕不过去。
//
// 只认一种通行证：gleam_video_check 刚刚用同一个家目录、同一组扫描根目录、带着扫描时的样子（expect）核对过，
// 并且把这条路径放进了 ok。除此之外一律不移：没有扫描记录、引擎出错、回答里少了这一条、分组对不上、
// 核对完超过 60 秒、动手那一刻 (dev, ino) 变了，都算不能移。
//
// 流程：核对 → 有拦下的或有提醒的就问（没有就直接放行）→ 用户改了主意或点了头，再核对一遍 → 和刚才问过的一样才放行。
// 所以动手之前一定刚核对过，用户点头之后冒出来的新情况也会再问。

/// 扫描时看到的样子，跟着每一项走到废纸篓那一步。
struct VideoTicket: Hashable, Sendable {
    var home: String
    var project: String
    var group: VideoGroup
    var files: Int64
    var mtime: Int64
    /// 占用（RemovalCandidate.bytes 里放的是能腾出的）。连跟着它一起走的也算在内。
    var occupied: Int64
    /// bytes 只是上限：整个工程、整一期，还没有逐个文件算过哪些和别处共用磁盘空间。
    var upTo = false
    /// 提示条上的名字：带上是哪一期、哪个工程的，不只是「frames」。
    var brief: String?
}

/// 引擎刚核对过、可以移走的一项。只有 VideoGate 发得出来。
struct VideoPass: Sendable {
    let path: String
    let dev: Int64
    let ino: UInt64
    let isDir: Bool
    let issued: UInt64
    static let lifetime: UInt64 = 60 * NSEC_PER_SEC

    fileprivate init(_ ok: VideoWire.OK, issued: UInt64) {
        path = ok.path
        dev = ok.dev
        ino = ok.ino
        isDir = ok.isDir
        self.issued = issued
    }

    /// 动手那一刻再看一眼。通过返回 nil，否则返回原因。
    func problem(path p: String, _ st: stat, now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> (code: String, reason: String)? {
        if now &- issued > Self.lifetime { return ("video_expired", "核对过了一会儿才轮到它，先没有动，再移一次就好") }
        if p != path || ino == 0 || UInt64(st.st_ino) != ino || Int64(st.st_dev) != dev || ((st.st_mode & S_IFMT) == S_IFDIR) != isDir {
            return ("changed", "核对之后又变了，没有动它")
        }
        return nil
    }

    /// 没有通行证时的说法。
    static let missing = (code: "video_unchecked", reason: "没有核对过，不能移")
}

/// 一个提醒，和要问用户的那句话。
struct VideoQuestion: Hashable, Sendable, Identifiable {
    var code: String
    var text: String
    var symbol: String
    /// 用户自己在说明里写过的原话。
    var quotes: [String] = []
    /// 出处：哪些文件、哪个仓库。
    var refs: [String] = []
    /// 出处只是几个例子，总数在上面那句话里：下面就不再写「还有几处」，那个数对不上。
    var examples: Bool { text.hasSuffix("例如：") }
    var id: String { code }

    /// 说的是「别处有没有用到它」的那几个代码。
    static let usage: Set<String> = ["used_elsewhere", "mentioned", "linked", "refs_cloud", "refs_unread"]
}

/// 核对之后的一项。
struct VideoVerdict: Identifiable, Sendable {
    var candidate: RemovalCandidate
    var questions: [VideoQuestion]
    var git: [VideoGit]
    /// 引擎对这一项的说明（扫描不会默认勾它时才有）；已经写进某一句提醒里的不重复。
    var reason: String?
    var id: String { candidate.path }
}

struct VideoRefusal: Identifiable, Sendable {
    var candidate: RemovalCandidate
    var code: String
    var reason: String
    var refs: [String]
    var id: String { candidate.path }
}

@MainActor
@Observable
final class VideoGate {
    struct Checking: Equatable {
        var count: Int
        var projects: [String]
        var since: Date
        /// 用户点过头之后的那一遍。
        var again: Bool
        /// 点了「停下」，引擎还没答话。
        var stopping = false
    }

    struct Ask {
        var whole: Bool
        /// 没有提醒的。
        var clean: [VideoVerdict]
        /// 每一项都要用户自己点头。
        var doubtful: [VideoVerdict]
        var refused: [VideoRefusal]
        /// 点头之后又冒出来的新情况。
        var changed: Bool
        var nothingLeft: Bool { clean.isEmpty && doubtful.isEmpty }
    }

    enum Stage {
        case idle, checking(Checking), asking(Ask)
        var isIdle: Bool { if case .idle = self { return true } else { return false } }
    }

    struct Clearance {
        var passes: [String: VideoPass]
        /// 整个工程、整一期：逐个文件算过的能腾出多少。没来得及算完的是 nil。
        var freed: Int64?
        var refused: [TrashCheckResult.Refused]
        /// 在另一项里面，跟着外层走的。
        var nested: Set<String>
    }

    enum Outcome { case cleared(Clearance), cancelled, failed(String) }

    typealias Checker = @Sendable ([VideoExpect], _ home: String, _ job: UInt64) async throws -> VideoWire.Check
    /// 清倒后能腾出多少，逐个文件算；没算完、被停下的是 nil。
    typealias Measurer = @Sendable (_ path: String, _ job: UInt64) async -> Int64?

    private(set) var stage: Stage = .idle { didSet { stageTick += 1 } }
    /// 每换一步加 1（Stage 不好比较）。
    private(set) var stageTick = 0
    /// 问的时候，用户点了「仍然移走」的那些。默认一个都没有。
    private(set) var accepted: Set<String> = []
    /// 整个工程、整一期能腾出多少：扫描给的只是上限，核对时顺便算出实数，算好了表单里的数字就换成它。
    private(set) var freed: Int64?
    /// 最近一次拦下的路径：页面据此重新看它们所在的工程，免得列表还说能移、再点又被拦。
    @ObservationIgnored private(set) var refused: Set<String> = []

    @ObservationIgnored private let checker: Checker
    @ObservationIgnored private let measurer: Measurer
    @ObservationIgnored private var sizing: UInt64?
    @ObservationIgnored private let home: String
    @ObservationIgnored private var job: UInt64?
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?

    init(home: String = ToolEnv.home, checker: @escaping Checker = { try await VideoEngine.check($0, home: $1, job: $2) },
         measurer: @escaping Measurer = { path, job in
             let r = await ReclaimEstimator.estimate(paths: [path], job: job)
             return r.complete ? r.freedAtLeast : nil
         }) {
        self.home = home
        self.checker = checker
        self.measurer = measurer
    }

    // MARK: 界面

    func toggle(_ path: String) {
        if accepted.remove(path) == nil { accepted.insert(path) }
    }

    func acceptAll(_ on: Bool) {
        guard case .asking(let a) = stage else { return }
        accepted = on ? Set(a.doubtful.map(\.id)) : []
    }

    /// 现在点「移走」会移几项。
    var willMove: [RemovalCandidate] {
        guard case .asking(let a) = stage else { return [] }
        return a.clean.map(\.candidate) + a.doubtful.map(\.candidate).filter { accepted.contains($0.path) }
    }

    func proceed() {
        guard !willMove.isEmpty else { return }
        resume(true)
    }

    /// 任何时候都能停：正在核对就叫引擎停下，正在问就当作取消。
    func cancel() {
        guard !stage.isIdle else { return }
        cancelled = true
        if case .checking(var c) = stage, !c.stopping {
            c.stopping = true
            stage = .checking(c)
        }
        if let job { VideoEngine.cancel(job) }
        resume(false)
    }

    private func resume(_ yes: Bool) {
        answer?.resume(returning: yes)
        answer = nil
    }

    // MARK: 闸门

    /// 这一页被拦下之后会自己把那个工程重新看一遍，不用叫用户重新扫描。
    static let changed = "扫描之后它变了，没有动它"

    static func isWhole(_ items: [RemovalCandidate]) -> Bool { items.count == 1 && items[0].video?.group == .whole }

    /// 表单弹出来之前先占住：整个工程没有「先列清单」那一步，一开始就在核对。
    func prepare(_ items: [RemovalCandidate]) {
        cancelled = false
        accepted = []
        refused = []
        freed = nil
        stage = .checking(checking(items, again: false))
    }

    /// 和核对同时开始；表单关上就停。
    private func measure(_ path: String) {
        let job = Job.begin(), measurer = measurer
        sizing = job
        Task { [weak self] in
            let n = await measurer(path, job)
            guard let self, sizing == job else { return }
            freed = n
        }
    }

    /// 表单里写的大小：算好了用实数，没算好用扫描给的上限。
    func size(_ c: RemovalCandidate) -> (bytes: Int64, upTo: Bool) {
        if c.video?.upTo == true, let freed { return (freed, false) }
        return (c.bytes, c.video?.upTo == true)
    }

    func clear(_ items: [RemovalCandidate]) async -> Outcome {
        if stage.isIdle { prepare(items) }
        defer {
            stage = .idle
            job = nil
            if let sizing { Job.cancel(sizing) }
            sizing = nil
        }
        let whole = Self.isWhole(items)
        if whole, items[0].video?.upTo == true { measure(items[0].path) }
        var refusals: [String: VideoRefusal] = [:]
        func refuse(_ c: RemovalCandidate, _ code: String, _ reason: String, _ refs: [String] = []) {
            refusals[c.path] = VideoRefusal(candidate: c, code: code, reason: reason, refs: refs)
            refused.insert(c.path)
        }
        var wanted: [RemovalCandidate] = []
        for c in items {
            if let t = c.video, t.home == home, c.ino != 0 {
                if t.group == .whole, !whole { refuse(c, "whole_alone", "整个工程要在它自己的明细里单独移") } else { wanted.append(c) }
            } else {
                refuse(c, VideoPass.missing.code, VideoPass.missing.reason)
            }
        }
        /// 已经给用户看过的：拦下的路径、点过头的「路径 + 提醒」。
        var told = Set<String>()
        var agreed = Set<String>()
        var asked = false

        while !wanted.isEmpty || !refusals.keys.allSatisfy(told.contains) {
            var verdicts: [VideoVerdict] = []
            var passes: [String: VideoPass] = [:]
            var nested = Set<String>()
            if !wanted.isEmpty {
                stage = .checking(checking(wanted, again: asked))
                let job = VideoEngine.beginJob()
                self.job = job
                let expect = wanted.compactMap { c in
                    c.video.map { VideoExpect(path: c.path, dev: c.dev, ino: c.ino, files: $0.files, mtime: $0.mtime) }
                }
                let report: VideoWire.Check
                do { report = try await checker(expect, home, job) } catch {
                    self.job = nil
                    return cancelled ? .cancelled : .failed(error.localizedDescription)
                }
                self.job = nil
                if cancelled || report.refused.contains(where: { $0.code == "cancelled" }) { return .cancelled }
                let issued = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let ok = Dictionary(report.ok.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                let no = Dictionary(report.refused.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                let inside = Set(report.nested)
                var next: [RemovalCandidate] = []
                for c in wanted {
                    let isWhole = c.video?.group == .whole
                    if let r = no[c.path] {
                        refuse(c, r.code, r.reason.isEmpty ? "引擎没有放行（\(r.code)）" : r.reason, r.refs)
                    } else if let o = ok[c.path] {
                        if o.ino == 0 || o.ino != c.ino || o.dev != c.dev { refuse(c, "changed", Self.changed); continue }
                        if (o.group == VideoGroup.whole.rawValue) != isWhole { refuse(c, "whole_alone", "现在它是一整个工程或一整期，要在明细里单独移"); continue }
                        next.append(c)
                        passes[c.path] = VideoPass(o, issued: issued)
                        verdicts.append(Self.verdict(c, o))
                    } else if inside.contains(c.path), wanted.contains(where: { $0.path != c.path && c.path.hasPrefix($0.path + "/") }) {
                        next.append(c)
                        nested.insert(c.path)
                    } else {
                        refuse(c, "unanswered", "引擎没有说它能不能移，先不动")
                    }
                }
                // 外层没有放行的，跟着它走的也不能算
                for p in nested where !passes.keys.contains(where: { p.hasPrefix($0 + "/") }) {
                    if let c = next.first(where: { $0.path == p }) { refuse(c, "unanswered", "它所在的文件夹没有放行") }
                    nested.remove(p)
                    next.removeAll { $0.path == p }
                }
                wanted = next
            }
            if cancelled { return .cancelled }
            func open(_ v: VideoVerdict) -> Bool { v.questions.contains { !agreed.contains(v.id + "\u{0}" + $0.code) } }
            let doubtful = verdicts.filter(open)
            let newlyRefused = refusals.values.filter { !told.contains($0.id) }
            if doubtful.isEmpty, newlyRefused.isEmpty, asked || !whole {
                return .cleared(Clearance(passes: passes, freed: freed, refused: refusals.values.map { .init(path: $0.id, code: $0.code, reason: $0.reason) },
                                          nested: nested))
            }
            // 有新情况：把话说清楚，再问一次
            accepted = []
            stage = .asking(Ask(whole: whole, clean: verdicts.filter { !open($0) }, doubtful: doubtful,
                                refused: newlyRefused.sorted { $0.id < $1.id }, changed: asked))
            let yes = await withCheckedContinuation { answer = $0 }
            guard yes, !cancelled else { return .cancelled }
            asked = true
            told.formUnion(refusals.keys)
            for v in doubtful where accepted.contains(v.id) { agreed.formUnion(v.questions.map { v.id + "\u{0}" + $0.code }) }
            let out = Set(doubtful.map(\.id)).subtracting(accepted)
            wanted.removeAll { c in out.contains(c.path) || out.contains { c.path.hasPrefix($0 + "/") } }
        }
        return .cancelled // 一项都没剩下
    }

    private func checking(_ items: [RemovalCandidate], again: Bool) -> Checking {
        var seen = Set<String>()
        let names = items.compactMap { $0.video?.project }.filter { seen.insert($0).inserted }.map { ($0 as NSString).lastPathComponent }
        return Checking(count: items.count, projects: names, since: Date(), again: again)
    }

    // MARK: 提醒的话

    /// 引擎说空的 warn 才可以不问：每个代码都要用户点头，不认识的代码用引擎的原因。
    nonisolated static func verdict(_ c: RemovalCandidate, _ o: VideoWire.OK) -> VideoVerdict {
        let whole = o.group == VideoGroup.whole.rawValue
        let git = o.git.map(VideoGit.init)
        var codes: [String] = []
        for w in o.warn where !codes.contains(w) { codes.append(w) }
        // 仓库里有没查出来的地方，引擎却没提醒：也当作没查出来
        if whole, git.contains(where: { !$0.known }), !codes.contains("git_unknown") { codes.append("git_unknown") }
        let project = c.video?.project ?? o.project
        var questions = codes.map { code -> VideoQuestion in
            let refs = o.refsBy?[code] ?? []
            return question(code, reason: o.reason, git: git, whole: whole, refs: refs, notes: o.notes, clouds: o.cloudCount, project: project, path: c.path)
        }
        // 没有分开写的出处（或者漏了代码的），放在最后一条下面，不能丢掉
        let told = Set(questions.flatMap(\.refs)).union(o.refsBy?.values.flatMap { $0 } ?? [])
        let rest = o.refs.filter { !told.contains($0) }
        if !rest.isEmpty, !questions.isEmpty { questions[questions.count - 1].refs += rest }
        let reason = o.reason.flatMap { r in r.isEmpty || questions.contains { $0.text == r || !$0.quotes.isEmpty } ? nil : r }
        return VideoVerdict(candidate: c, questions: questions, git: git, reason: reason)
    }

    nonisolated static func question(_ code: String, reason: String? = nil, git: [VideoGit] = [], whole: Bool = false, refs: [String] = [],
                                     notes: [VideoWire.Note] = [], clouds: Int? = nil, project: String = "", path: String = "") -> VideoQuestion {
        let why = reason.flatMap { $0.isEmpty ? nil : $0 }
        func q(_ text: String, _ symbol: String, _ from: [String]? = nil) -> VideoQuestion { VideoQuestion(code: code, text: text, symbol: symbol, refs: from ?? refs) }
        switch code {
        case "active": return q("最近 7 天动过，是不是还在做？", "clock.fill")
        case "project_in_use": return q("它所在的工程正被别的程序用着，现在移走可能打断渲染。不等它做完？", "bolt.fill")
        case "in_use": return q("它自己正被别的程序打开。不先关掉那个程序？", "bolt.fill")
        case "keep_note":
            guard whole, !notes.isEmpty else { return q("你写过要留着它。真的不要了？", "bookmark.fill") }
            var files: [String] = []
            for n in notes { let f = (n.file as NSString).lastPathComponent; if !files.contains(f) { files.append(f) } }
            var out = q("你在 \(files.joined(separator: "、")) 里写过要留着它，或者要留着里面的东西：", "bookmark.fill", [])
            out.quotes = notes.map(\.line)
            return out
        case "no_finished": return q("没有成品可以替它：移走以后，这些画面可能就没有了。", "film")
        case "finished_older": return q("成品比它旧，可能还没渲完。确定不接着渲了？", "hourglass")
        case "finished_unclear": return q("分不清哪个成品是它的，可能不是同一支片子。", "questionmark.circle.fill")
        case "different_cut": return q("长短或画面和留下的那个对不上，它可能是唯一一份这样的剪辑。", "timeline.selection")
        case "picture_unknown": return q("读不出它的时长或画面，没法确认留下的那个和它一样。先打开看一眼？", "eye.slash.fill")
        case "source_changed": return q("源码后来改过，这一版不一定渲得回来。", "chevron.left.forwardslash.chevron.right")
        case "odd_name": return q("是编号图片，但名字不像逐帧画面，说不定是素材。", "photo.on.rectangle")
        case "newest": return q("它是这一组里最新渲染的一版，移走就没有这一版了。", "sparkle")
        case "last_copy": return q("内容一样的几份这次全要移走，一份都不剩。", "square.on.square")
        case "suggested_keep": return q("它就是建议留下的那一个。", "crown.fill")
        case "used_elsewhere":
            return q(whole ? "别的片子用到了里面的东西，移走后那边可能会缺文件。" : "别的期或别的工程提到了它，移走后那边可能会缺文件。", "link")
        case "refs_unread": return q("有脚本读不了，没法确认别处有没有用到它。", "lock.fill")
        case "linked": return q("有链接指着它，移走以后那些链接就断了。", "link")
        case "mentioned":
            // 自己工程的说明提到自己，不能说成别的工程
            let away = !refs.isEmpty && refs.allSatisfy { !$0.hasPrefix(project + "/") }
            return q(away ? "别的工程的说明里提到了它。" : "有说明文件提到了它。", "text.quote")
        case "refs_cloud":
            let n = max(clouds ?? 0, refs.count)
            return q(n > refs.count ? "有 \(n.formatted()) 个脚本和说明只存在 iCloud 上，没有下载下来查，不知道里面有没有用到它。例如："
                : "这些脚本和说明只存在 iCloud 上，没有下载下来查，不知道里面有没有用到它：", "icloud.fill")
        case "git_dirty":
            let n = git.compactMap(\.dirty).reduce(0, +)
            return q(n > 0 ? "有 \(n) 处改动还没提交，别处没有这些改动。" : "有改动还没提交，别处没有这些改动。", "arrow.triangle.branch")
        case "git_unpushed":
            let n = git.compactMap(\.unpushed).reduce(0, +)
            let local = git.contains { $0.remote == false }
            return q(local ? "它的仓库没有远端，提交记录只在这台电脑上。" : n > 0 ? "有 \(n) 个提交还没推送，只在这台电脑上。" : "有提交还没推送，只在这台电脑上。", "arrow.up.circle")
        case "git_ignored":
            // 忽略的就是这个文件夹自己：整个都不在仓库里
            let all = !path.isEmpty && git.contains { $0.ignoredSome.contains(path) }
            let n = git.compactMap(\.ignored).reduce(0, +)
            let some = git.flatMap(\.ignoredSome)
            return all ? q("这个文件夹不在 git 里（被 .gitignore 忽略了）。没有别的备份的话，就只有这一份。", "eye.slash.fill", [])
                : q("里面有 \(max(n, 1)) 样东西被 .gitignore 忽略，git 里没有它们，可能只有这一份" + (some.count < n ? "。例如：" : "："), "eye.slash.fill", some)
        case "git_stash":
            let n = git.compactMap(\.stashes).reduce(0, +)
            return q("仓库里有 \(max(n, 1)) 份 stash（临时收起来、没提交的改动），会跟着一起移走。", "tray.full.fill")
        case "git_unknown": return q("没查清楚它的仓库里有没有没提交、没推送、被忽略的东西。", "questionmark.folder.fill")
        case "editor_files": return q("里面有剪辑软件的工程文件（Premiere、达芬奇、Blender 这类），那是手工做的，渲不回来。", "slider.horizontal.below.rectangle")
        default:
            return q(why ?? "引擎有一个提醒（\(code)），这个版本的 Gleam 还不认识它。没弄清楚之前，最好先别移。", "exclamationmark.triangle.fill")
        }
    }

    /// 列表里用的短标签。
    nonisolated static func label(_ hold: String) -> String {
        switch hold {
        case "active": return "最近动过"
        case "project_in_use", "in_use": return "正在使用"
        case "keep_note": return "你写过要留"
        case "no_finished": return "没有成品"
        case "finished_older": return "成品比它旧"
        case "finished_unclear": return "分不清成品"
        case "different_cut": return "剪辑不同"
        case "picture_unknown": return "读不出画面"
        case "source_changed": return "源码改过"
        case "odd_name": return "可能是素材"
        case "newest": return "最新的一版"
        case "used_elsewhere": return "别处用到"
        case "refs_unread": return "没法确认"
        default: return "有别的原因"
        }
    }
}

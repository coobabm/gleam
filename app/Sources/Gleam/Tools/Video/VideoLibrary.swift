import Foundation
import SwiftUI

// 扫描结果整理成界面要用的样子（在后台线程里做一次，之后都是现成的值）：
// 每个工程和每一期各组多大、名字重复时带上哪一层文件夹、版本组怎么排、胶片上放哪些画面。

enum VideoGroup: String, CaseIterable, Sendable, Hashable, Identifiable {
    case frames, cache = "render_cache", intermediate, versions = "old_versions", deps, whole
    var id: String { rawValue }

    /// 能在列表里勾选的五组（整个工程单独操作）。
    static let pickable: [VideoGroup] = [.frames, .cache, .intermediate, .versions, .deps]

    var title: String {
        switch self {
        case .frames: return "逐帧画面"
        case .cache: return "渲染缓存"
        case .intermediate: return "中间文件"
        case .versions: return "多余的视频"
        case .deps: return "依赖"
        case .whole: return "整个工程"
        }
    }

    var hint: String {
        switch self {
        case .frames: return "渲染时一张张存下来的图片，有对应成品的才建议移走"
        case .cache: return "打包缓存和打包副本，下次渲染会自动重新生成"
        case .intermediate: return "无声母版、草稿、分段和混音，能不能重新做出来看每一行的说明"
        case .versions: return "同一支片子的旧版本、小样和重复的拷贝"
        case .deps: return "要用时重新安装，需要联网"
        case .whole: return "源码、素材和成片都在里面，只能一个一个单独移"
        }
    }

    var symbol: String {
        switch self {
        case .frames: return "photo.stack.fill"
        case .cache: return "arrow.triangle.2.circlepath"
        case .intermediate: return "scissors"
        case .versions: return "film.fill"
        case .deps: return "shippingbox.fill"
        case .whole: return "folder.fill"
        }
    }

    /// 横条里相邻的颜色对色觉障碍也分得开（用 dataviz 的校验脚本量过，深色底，最差一对 ΔE 19）；
    /// 旁边总有名字和大小，不只靠颜色。
    var color: Color { Color(hex: hex) }
    var hex: UInt32 {
        switch self {
        case .frames: return 0xE8683A
        case .cache: return 0x2E9BD6
        case .intermediate: return 0xCA910F
        case .versions: return 0x9B6BE0
        case .deps: return 0x2BA36B
        case .whole: return 0x8A93A3
        }
    }
}

/// 版本组里引擎的建议。不认识的建议按「自己决定」处理：绝不会被「按建议选中」带上。
enum VideoSuggest: String, Sendable, Hashable {
    case keep, move, review

    var title: String {
        switch self {
        case .keep: return "建议留"
        case .move: return "可移走"
        case .review: return "你来定"
        }
    }

    var symbol: String {
        switch self {
        case .keep: return "crown.fill"
        case .move: return "arrow.down.circle.fill"
        case .review: return "questionmark.circle.fill"
        }
    }
}

struct VideoItem: Identifiable, Sendable, Hashable {
    var path: String
    var group: VideoGroup
    var project: String
    /// 文件（夹）自己的名字。
    var name: String
    /// 显示用：名字在这个工程里重复、或者太笼统时，带上上层文件夹（frames/S01）。
    var title: String
    var episode: String?
    var bytes: Int64
    var reclaimable: Int64
    var files: Int64
    var mtime: Int64
    var isDir: Bool
    var dev: Int64
    var ino: UInt64
    /// 引擎默认勾不勾。
    var suggested: Bool
    var reason: String
    var holds: [String]
    var kind: String?

    // 逐帧画面
    var count: Int?
    var first: String?
    var last: String?
    // 版本
    var suggest: VideoSuggest?
    var set: String?
    var newest = false
    var differs: String?
    var seconds: Double?
    var width: Int?
    var height: Int?
    // 依赖
    var install: String?
    var contains: [String] = []
    var linkedBy: [String] = []
    var usedIn: [String] = []
    /// 套着它的那一项（node_modules/.cache 在 node_modules 里）。
    var inside: String?
    /// reclaimable 只是上限（整个工程、整一期）。
    var estimate = false

    var id: String { path }
    var date: Date { Date(timeIntervalSince1970: Double(mtime)) }
    /// 是一段视频，能取出画面来（声音、数据文件不是）。
    var isFilm: Bool { !isDir && ["mp4", "mov", "m4v", "webm", "mkv", "avi", "gif"].contains((path as NSString).pathExtension.lowercased()) }
    /// 这一组算大小时算不算它：建议留下的版本不算「能腾出来的」。
    var counted: Bool { suggest != .keep }

    /// 逐帧画面里挑几张：均匀取，文件名按编号推出来。
    func framePaths(_ n: Int) -> [String] {
        guard let first, let last, first != last, n > 1, let a = Self.number(first), let b = Self.number(last), b.value > a.value else {
            return first.map { [path + "/" + $0] } ?? []
        }
        return (0..<n).map { i in
            // 避开最前面和最后面几张：片头片尾常常是黑的
            let t = 0.12 + 0.76 * Double(i) / Double(n - 1)
            let v = a.value + Int((Double(b.value - a.value) * t).rounded())
            var digits = String(v)
            if digits.count < a.width { digits = String(repeating: "0", count: a.width - digits.count) + digits }
            return path + "/" + a.head + digits + a.tail
        }
    }

    /// 文件名里最后一段数字。
    private static func number(_ s: String) -> (head: String, value: Int, width: Int, tail: String)? {
        let stem = (s as NSString).deletingPathExtension
        let digits = stem.reversed().prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count < 18, let v = Int(String(digits.reversed())) else { return nil }
        return (String(stem.dropLast(digits.count)), v, digits.count, String(s.dropFirst(stem.count)))
    }
}

/// 同一支片子的几个版本。
struct VideoSet: Identifiable, Sendable, Hashable {
    var id: String
    var name: String
    var episode: String?
    /// 建议留的在前，可移走的其次，自己决定的在后；各自按时间从新到旧。
    var items: [VideoItem]
    /// 只列了其中一期的时候，另外还有几个在别的期里。
    var elsewhere = 0

    /// 分在几期里。大多数只有一期；几期拷来拷去的时候，不写清楚就分不出哪个文件是哪一期的。
    var spans: Int { Set(items.map { $0.episode ?? "" }).count }

    func only(_ e: String) -> VideoSet? {
        var s = self
        s.items = items.filter { $0.episode == e }
        s.elsewhere = items.count - s.items.count
        return s.items.isEmpty ? nil : s
    }

    var movable: [VideoItem] { items.filter { $0.suggest == .move } }
    var movableBytes: Int64 { movable.reduce(0) { $0 + $1.reclaimable } }
}

/// 一组在某个工程或某一期里的合计。
struct VideoShare: Sendable, Hashable {
    var group: VideoGroup
    var bytes: Int64
    var count: Int
}

struct VideoEpisode: Identifiable, Sendable, Hashable {
    var id: String
    var name: String
    var path: String?
    var bytes: Int64
    var lastActive: Date?
    var active: Bool
    var inUse: Bool
    var finished: String?
    var shares: [VideoShare]
    var whole: VideoItem?
    var cover: String?
}

/// 大的在前；一样大的按名字，v2 在 v10 前面。
func bigger(_ a: Int64, _ b: Int64, _ x: String, _ y: String) -> Bool {
    if a != b { return a > b }
    let r = x.localizedStandardCompare(y)
    return r == .orderedSame ? x < y : r == .orderedAscending
}

struct VideoGit: Sendable, Hashable {
    var path: String?
    var dirty: Int?
    var unpushed: Int?
    var remote: Bool?
    // 下面的只有移走之前核对时才查
    var tracked: Bool?
    var ignored: Int?
    var ignoredSome: [String] = []
    var stashes: Int?

    init(_ g: VideoWire.Git) {
        path = g.path; dirty = g.dirty; unpushed = g.unpushed; remote = g.remote
        tracked = g.tracked; ignored = g.ignored; ignoredSome = g.ignoredSome; stashes = g.stashes
    }

    /// 每一样都查出来了（只对核对的结果有意义）。
    var known: Bool { dirty != nil && unpushed != nil && remote != nil && tracked != nil && ignored != nil && stashes != nil }
    /// 真的什么都没落下，才能说「都提交并推送了」。git status 说干净、都推送了还不够：被忽略的、只在 stash 里的它不提。
    var settled: Bool { dirty == 0 && unpushed == 0 && remote == true && tracked == true && ignored == 0 && stashes == 0 }

    /// git 知道的部分里不放心的地方；没有就是 nil（这时也只能说「已提交的都推送了」，见 settled）。
    var concern: String? {
        var parts: [String] = []
        if let d = dirty { if d > 0 { parts.append("\(d) 处没提交") } } else { parts.append("没查出有没有未提交的") }
        if remote == false { parts.append("没有远端") } else if let u = unpushed { if u > 0 { parts.append("\(u) 个提交没推送") } } else { parts.append("没查出有没有未推送的") }
        return parts.isEmpty ? nil : parts.joined(separator: "，")
    }
}

struct VideoProject: Identifiable, Sendable, Hashable {
    var path: String
    var name: String
    var kind: String
    var bytes: Int64
    var files: Int64
    var lastActive: Date?
    var active: Bool
    var inUse: Bool
    var usedBy: [String]
    var git: VideoGit?
    var editorFiles: Int
    var denied: Int
    var episodes: [VideoEpisode]
    /// 五组里的全部项（不含整个工程）。
    var items: [VideoItem]
    var sets: [VideoSet]
    var whole: VideoItem?
    var shares: [VideoShare]
    var cover: String?

    var id: String { path }

    var kindTitle: String {
        switch kind {
        case "remotion": return "Remotion"
        case "hyperframes": return "HyperFrames"
        case "motion-canvas": return "Motion Canvas"
        case "manim": return "Manim"
        case "ai-video": return "AI 视频"
        case "frames": return "逐帧渲染"
        case "workflow": return "视频工程"
        default: return kind.isEmpty ? "视频工程" : kind
        }
    }

    func episode(_ id: String?) -> VideoEpisode? { id.flatMap { want in episodes.first { $0.id == want } } }
    func items(in episode: String?) -> [VideoItem] { episode == nil ? items : items.filter { $0.episode == episode } }
}

/// 看的是整个工程，还是其中一期。
struct VideoScope: Hashable, Sendable {
    var project: String
    var episode: String?
}

struct VideoLibrary: Sendable {
    var projects: [VideoProject] = []
    var roots: [VideoWire.Root] = []
    var elapsedMs: Int64 = 0

    var bytes: Int64 { projects.reduce(0) { $0 + $1.bytes } }
    var denied: [VideoWire.Root] { roots.filter { $0.state == "denied" } }

    init() {}

    init(_ w: VideoWire.Scan) {
        projects = w.projects.map(VideoProject.init)
        roots = w.roots
        elapsedMs = w.elapsedMs
        sort()
    }

    mutating func sort() { projects.sort { bigger($0.bytes, $1.bytes, $0.path, $1.path) } }

    /// 只重扫了几个工程：换上新的，已经不在的拿掉。
    mutating func replace(_ asked: [String], with fresh: [VideoProject]) {
        let gone = Set(asked).union(fresh.map(\.path))
        projects.removeAll { gone.contains($0.path) }
        projects += fresh
        sort()
    }

    /// 各组在全部工程里的合计。
    var shares: [VideoShare] {
        VideoGroup.pickable.map { g in
            projects.reduce(into: VideoShare(group: g, bytes: 0, count: 0)) { sum, p in
                if let s = p.shares.first(where: { $0.group == g }) { sum.bytes += s.bytes; sum.count += s.count }
            }
        }
    }
}

// MARK: - 整理

extension VideoProject {
    init(_ w: VideoWire.Project) {
        path = w.path
        name = w.name.isEmpty ? (w.path as NSString).lastPathComponent : w.name
        kind = w.kind
        bytes = w.bytes
        files = w.files
        lastActive = w.lastActive > 0 ? Date(timeIntervalSince1970: Double(w.lastActive)) : nil
        active = w.active
        inUse = w.inUse
        usedBy = w.usedBy
        git = w.git.map(VideoGit.init)
        editorFiles = Int(w.editorFiles)
        denied = Int(w.denied)

        // 期的 id 和名字都可能被条目引用：统一成 id
        var episodeID: [String: String] = [:]
        for e in w.episodes {
            let id = e.id.isEmpty ? e.name : e.id
            episodeID[e.name] = id
            episodeID[id] = id
        }
        var all: [VideoItem] = []
        var wholes: [VideoItem] = []
        for g in w.groups {
            guard let group = VideoGroup(rawValue: g.id) else { continue } // 不认识的组不列
            for i in g.items {
                let m = i.meta
                var it = VideoItem(path: i.path, group: group, project: w.path,
                                   name: i.name.isEmpty ? (i.path as NSString).lastPathComponent : i.name, title: "",
                                   episode: i.episode.map { episodeID[$0] ?? $0 }, bytes: i.bytes,
                                   reclaimable: min(i.reclaimable ?? i.bytes, i.bytes), files: i.files, mtime: i.mtime, isDir: i.isDir,
                                   dev: i.dev, ino: i.ino, suggested: i.selected, reason: i.reason, holds: m?.holds ?? [], kind: m?.kind)
                it.count = m?.count
                it.first = m?.first
                it.last = m?.last
                it.seconds = m?.seconds
                it.width = m?.width
                it.height = m?.height
                it.install = m?.install
                it.contains = m?.contains ?? []
                it.linkedBy = m?.linkedBy ?? []
                it.usedIn = m?.usedIn ?? []
                it.estimate = m?.estimate ?? (group == .whole)
                if group == .versions {
                    it.suggest = m?.suggest.flatMap(VideoSuggest.init) ?? .review
                    it.set = m?.set ?? i.path
                    it.newest = m?.newest ?? false
                    it.differs = m?.differs
                }
                // 引擎说明过：这三组以外从不默认勾；万一给了，也不认
                if group == .versions || group == .deps || group == .whole { it.suggested = false }
                if group == .whole { it.title = it.name; wholes.append(it) } else { all.append(it) }
            }
        }
        Self.nameApart(&all, root: w.path)
        let known = Set(all.map(\.path))
        for i in all.indices {
            var p = (all[i].path as NSString).deletingLastPathComponent
            while p.count > w.path.count {
                if known.contains(p) { all[i].inside = p; break }
                p = (p as NSString).deletingLastPathComponent
            }
        }
        items = all
        whole = wholes.first { $0.path == w.path }
        shares = Self.shares(all)

        // 版本组
        var order: [String] = []
        var bySet: [String: [VideoItem]] = [:]
        var setNames: [String: String] = [:]
        for g in w.groups where g.id == VideoGroup.versions.rawValue {
            for i in g.items { if let s = i.meta?.set, let n = i.meta?.setName { setNames[s] = n } }
        }
        for it in all where it.group == .versions {
            let s = it.set ?? it.path
            if bySet[s] == nil { order.append(s) }
            bySet[s, default: []].append(it)
        }
        let rank: (VideoItem) -> Int = { $0.suggest == .keep ? 0 : $0.suggest == .move ? 1 : 2 }
        sets = order.map { s in
            var list = (bySet[s] ?? []).sorted { (rank($0), $1.mtime, $0.path) < (rank($1), $0.mtime, $1.path) }
            // 上面只保证同一期里名字分得开；一组分在几期里时，这一组自己再分一遍
            if Set(list.map(\.title)).count < list.count { Self.nameApart(&list, root: w.path, acrossEpisodes: true) }
            return VideoSet(id: s, name: setNames[s] ?? list.first.map { ($0.name as NSString).deletingPathExtension } ?? s,
                            episode: list.first?.episode, items: list)
        }.sorted { bigger($0.movableBytes, $1.movableBytes, $0.id, $1.id) }

        let byEpisode = Dictionary(grouping: all.filter { $0.episode != nil }) { $0.episode ?? "" }
        episodes = w.episodes.map { e in
            let id = e.id.isEmpty ? e.name : e.id
            let mine = byEpisode[id] ?? []
            return VideoEpisode(id: id, name: e.name, path: e.path, bytes: e.bytes,
                                lastActive: e.lastActive > 0 ? Date(timeIntervalSince1970: Double(e.lastActive)) : nil,
                                active: e.active, inUse: e.inUse, finished: e.finished, shares: Self.shares(mine),
                                whole: e.path.flatMap { p in wholes.first { $0.path == p } },
                                cover: e.finished ?? Self.cover(mine))
        }.sorted { bigger($0.bytes, $1.bytes, $0.name, $1.name) }
        cover = episodes.first { $0.finished != nil }?.finished ?? Self.cover(all)
    }

    static func shares(_ items: [VideoItem]) -> [VideoShare] {
        VideoGroup.pickable.compactMap { g in
            let mine = items.filter { $0.group == g }
            return mine.isEmpty ? nil : VideoShare(group: g, bytes: mine.reduce(0) { $0 + ($1.counted ? $1.reclaimable : 0) }, count: mine.count)
        }
    }

    /// 列表里代表这个工程的一张画面：留下的成片优先，其次是逐帧画面里的一张。
    private static func cover(_ items: [VideoItem]) -> String? {
        items.first { $0.suggest == .keep }?.path ?? items.first { $0.group == .frames }?.framePaths(3).dropFirst().first
            ?? items.first { $0.group == .intermediate && $0.isFilm }?.path
    }

    /// 每一项显示时要带几层文件夹：同一期里（没有分期时同一个工程里）名字不重复为止。
    /// S01、frames、raw.mp4 这些本来就说不清是谁的，至少带一层。
    static func nameApart(_ items: inout [VideoItem], root: String, acrossEpisodes: Bool = false) {
        let parts = items.map { it -> [String] in
            it.path.hasPrefix(root + "/") ? it.path.dropFirst(root.count + 1).split(separator: "/").map(String.init) : [it.name]
        }
        var depth = items.indices.map { i in isVague(items[i].name) ? min(2, parts[i].count) : 1 }
        for _ in 0..<6 {
            var seen: [String: [Int]] = [:]
            for i in items.indices { seen[(acrossEpisodes ? "" : items[i].episode ?? "") + "\u{0}" + parts[i].suffix(depth[i]).joined(separator: "/"), default: []].append(i) }
            var changed = false
            for (_, same) in seen where same.count > 1 {
                for i in same where depth[i] < parts[i].count { depth[i] += 1; changed = true }
            }
            if !changed { break }
        }
        for i in items.indices { items[i].title = parts[i].suffix(depth[i]).joined(separator: "/") }
    }

    /// 单看名字说不清是什么的。
    static func isVague(_ name: String) -> Bool {
        let stem = ((name as NSString).deletingPathExtension).lowercased()
        let bare = stem.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789-_ .kKpP"))
        return bare.count <= 1 || ["frames", "frame", "raw", "mix", "draft", "bundle", "parts", "stems", "stem", "out", "output", "build", "render", "renders",
                                   "cache", "node_modules", "venv", "remotion", "nomusic", "silent", "master", "preview", "小样", "草稿", "混音"].contains(bare)
    }
}

// MARK: - 文字

enum VideoText {
    static func length(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func ago(_ d: Date?) -> String? { d.map { RelativeDate.ago($0) } }

    /// 占用和能腾出的差出一成以上时，补一句占用多少。
    static func occupied(_ bytes: Int64, freed: Int64) -> String? {
        bytes > 0 && Double(freed) < Double(bytes) * 0.9 ? "占用 \(Bytes.format(bytes))" : nil
    }
}

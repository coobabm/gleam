import Foundation

// 重影文件的数据：引擎的一组（dupes.rs 的 DupeGroup）变成界面上的一张卡片。都是值类型，在后台拼好。

/// gleam_dupes 的输出。字段比共享的 DupeFile 多：数据编号、硬链接，算「选了这些能腾出多少」要用。
/// 假引擎不给 family、family_bytes、likely，按没有处理。
struct TwinWire: Decodable, Sendable {
    struct File: Codable, Hashable, Sendable {
        var id: UInt32
        var path: String
        @Lenient var bytes: Int64
        @Lenient var mtime: Int64
        @Lenient var privateBytes: Int64
        @Lenient var clone: Bool
        @Lenient var cloneUnknown: Bool
        @Lenient var keep: Bool
        @Lenient var dev: Int64
        @Lenient var ino: UInt64
        var links: Int?
        var family: Int?
        @Lenient var linkPaths: [String]
    }
    struct Group: Codable, Hashable, Sendable {
        @Lenient var len: Int64
        @Lenient var hash: String
        @Lenient var reclaimable: Int64
        @Lenient var cloneOnly: Bool
        @Lenient var familyBytes: [Int64]
        var likely: String?
        @Lenient var files: [File]
    }
    struct Likely: Decodable, Sendable {
        struct File: Decodable, Sendable { var path: String }
        var likely: String
        @Lenient var len: Int64
        @Lenient var count: Int
        @Lenient var reclaimableMax: Int64
        var files: [File]
    }

    @Lenient var groups: [Group]
    var totalGroups: Int64?
    @Lenient var limited: Bool
    @Lenient var hashedBytes: Int64
    @Lenient var changedDuringScan: Int64
    @Lenient var skippedDataless: Int64
    @Lenient var unreadable: Int64
    @Lenient var truncated: Bool
    @Lenient var elapsedMs: Int64
    @Lenient var cancelled: Bool
}

/// 这次查找没有比到的。「没找到」不等于「都不一样」，没比的要说出来。
struct TwinGaps: Equatable, Sendable {
    /// 树不全（节点到了上限、没扫完）：有的文件根本没拿来比。
    var truncated = false
    /// 读不了的文件。
    var unreadable: Int64 = 0
    /// 进不去的文件夹：里面的一个也没比。
    var folders: Unreadable?

    init() {}
    init(_ r: TwinWire, folders: Unreadable? = nil) { (truncated, unreadable, self.folders) = (r.truncated, r.unreadable, folders) }

    /// 比过的里面有没比成的。
    var note: String? {
        if let folders { return folders.who + "读不了，没有比" }
        if truncated { return "文件太多，只比了一部分" }
        return unreadable > 0 ? "有 \(unreadable.formatted()) 个文件读不了，没有比" : nil
    }

    /// 一组也没找到时的标题：有地方没看，就只能说看得到的地方没有。
    var nothing: String { note == nil ? "没找到重影文件" : "看得到的地方没有重影文件" }

    /// 一组也没找到时，下面那一句。
    static func skipped(library: Bool) -> String {
        "没有查：\(library ? "资源库、" : "")隐藏文件夹、node_modules 等开发目录、只在云端的文件"
    }
}

/// 一组里的一份。
struct TwinMember: Identifiable, Equatable, Sendable {
    var path: String
    var name: String
    /// `~` 缩写的所在文件夹。
    var folder: String
    var dateText: String
    var mtime: Int64
    var bytes: Int64
    /// 单独移走它能腾出多少（克隆、硬链接几乎是 0）。
    var privateBytes: Int64
    /// 数据编号：相同的共用同一份磁盘数据。
    var family: Int
    var links: Int
    var linkPaths: [String]
    var node: UInt32
    var dev: Int64
    var ino: UInt64
    var id: String { path }
}

struct TwinGroup: Identifiable, Equatable, Sendable {
    /// 内容指纹（16 位十六进制）。
    var id: String
    var len: Int64
    /// 越该留越靠前。
    var members: [TwinMember]
    /// 某一份数据的成员全部移走时，除了各自的 privateBytes 还能多腾出多少。下标是 family。
    var familyBytes: [Int64]
    /// 保留的那份（路径）。
    var keeper: String
    /// 只留 keeper（和它的克隆）时能腾出多少。
    private(set) var reclaimable: Int64 = 0

    init?(_ g: TwinWire.Group, now: Date) {
        guard g.files.count >= 2 else { return nil }
        id = g.hash
        len = g.len
        familyBytes = g.familyBytes
        members = g.files.enumerated().map { i, f in
            let ns = f.path as NSString
            return TwinMember(path: f.path, name: ns.lastPathComponent, folder: ToolEnv.abbreviate(ns.deletingLastPathComponent),
                              dateText: RelativeDate.text(Date(timeIntervalSince1970: TimeInterval(f.mtime)), kind: .modified, now: now),
                              mtime: f.mtime, bytes: f.bytes, privateBytes: f.privateBytes,
                              family: f.family ?? (f.clone || f.keep ? 0 : i + 1),
                              links: f.links ?? 1, linkPaths: f.linkPaths, node: f.id, dev: f.dev, ino: f.ino)
        }
        // 保留的那份放第一（真实引擎本来就是这样，假引擎不是）
        if let k = g.files.firstIndex(where: \.keep), k > 0 { members.insert(members.remove(at: k), at: 0) }
        keeper = members[0].path
        recount()
    }

    var name: String { members.first { $0.path == keeper }?.name ?? members[0].name }

    /// 小标签上的文件夹名。太长的只留头尾；这样几个看起来一样的话，改写它们不同的那一段（`…/v34/…`），不然分不出谁是谁。
    static func placeNames(_ folders: [String]) -> [String] {
        func short(_ s: String, _ head: Int = 8, _ tail: Int = 15) -> String { s.count <= head + tail + 1 ? s : s.prefix(head) + "…" + s.suffix(tail) }
        var out = folders.map { short($0) }
        for (_, same) in Dictionary(grouping: out.indices, by: { out[$0] }) where same.count > 1 {
            let parts = same.map { folders[$0].split(separator: "/").map(String.init) }
            guard let at = (0..<(parts.map(\.count).min() ?? 0)).first(where: { i in parts.contains { $0[i] != parts[0][i] } }) else { continue }
            for (k, i) in same.enumerated() {
                out[i] = (at > 0 ? "…/" : "") + short(parts[k][at], 8, 10) + (at < parts[k].count - 1 ? "/…" : "")
            }
        }
        return out
    }

    /// 这么宽放得下几个小标签（至少一个）。11 pt 的字，按偏宽的算，宁可少放一个。
    static func fitting(_ names: [String], in room: CGFloat) -> Int {
        var x: CGFloat = 16 // 第一个前面的皇冠
        var n = 0
        for s in names {
            x += s.unicodeScalars.reduce(19) { $0 + ($1.value < 0x2E80 ? 6.6 : 11.5) }
            if x + 28 > room { break } // 给「+N」留的
            n += 1
        }
        return max(1, n)
    }

    /// 全是互相共用空间的克隆：移走哪一份都省不了空间。
    var cloneOnly: Bool { reclaimable <= 0 }

    /// 和保留的那份共用磁盘空间。
    func isClone(_ m: TwinMember) -> Bool {
        m.path != keeper && members.first { $0.path == keeper }?.family == m.family
    }

    /// 除了保留的那份，哪些值得勾：不是它的克隆，也不是硬链接。
    var spare: [TwinMember] {
        let own = members.first { $0.path == keeper }?.family
        return members.filter { $0.path != keeper && $0.links <= 1 && $0.family != own }
    }

    /// 移走这些至少能腾出多少。和引擎的 DupeGroup::freed_by 同一条公式。
    func freed(by gone: Set<String>) -> Int64 {
        var sum: Int64 = 0
        var whole = Set(members.map(\.family))
        for m in members {
            if gone.contains(m.path) { sum += m.privateBytes } else { whole.remove(m.family) }
        }
        for f in whole where familyBytes.indices.contains(f) { sum += familyBytes[f] }
        return sum
    }

    mutating func keep(_ path: String) {
        guard members.contains(where: { $0.path == path }) else { return }
        keeper = path
        recount()
    }

    /// 去掉已经移走的。剩下不到两份就不算重影了。
    func without(_ gone: Set<String>) -> TwinGroup? {
        guard !gone.isEmpty else { return self }
        guard members.contains(where: { gone.contains($0.path) }) else { return self }
        var g = self
        g.members.removeAll { gone.contains($0.path) }
        guard g.members.count >= 2 else { return nil }
        if gone.contains(keeper) { g.keeper = g.members[0].path }
        g.recount()
        return g
    }

    /// 等于 freed(by: 除了 keeper 和它的克隆以外的全部)。五千组一起换留法时要跑几千次，所以不走集合。
    private mutating func recount() {
        guard let own = members.first(where: { $0.path == keeper })?.family else { reclaimable = 0; return }
        var sum: Int64 = 0
        var seen = Set<Int>()
        for m in members where m.family != own {
            sum += m.privateBytes
            if familyBytes.indices.contains(m.family), seen.insert(m.family).inserted { sum += familyBytes[m.family] }
        }
        reclaimable = sum
    }
}

/// 大小和头尾都一样、还没逐字节核对完的一组。只给看，不能勾。
struct PendingTwin: Identifiable, Equatable, Sendable {
    var id: String
    var likely: String
    var name: String
    var count: Int
    var len: Int64
    var gain: Int64

    init(_ l: TwinWire.Likely) {
        id = "?" + l.likely
        likely = l.likely
        name = l.files.first.map { ($0.path as NSString).lastPathComponent } ?? ""
        count = l.count
        len = l.len
        gain = l.reclaimableMax
    }
}

enum TwinEntry: Identifiable, Equatable, Sendable {
    case group(TwinGroup)
    case pending(PendingTwin)

    var id: String {
        switch self {
        case .group(let g): return g.id
        case .pending(let p): return p.id
        }
    }

    var gain: Int64 {
        switch self {
        case .group(let g): return g.reclaimable
        case .pending(let p): return p.gain
        }
    }
}

import AppKit
import Foundation

// 磁盘上的东西换了地方，全程序只有一个地方说这件事：ToolsModel.changed(_:)。
//
// 移到废纸篓、撤销和放回、卸载、智能清理删掉、在访达里清倒、动手时才发现早就不在了，都变成一条 SpaceChange，
// 从那里先告诉空间树（IndexStore），再告诉每一个注册了的页面 model（ToolPageModel.follow）。
// 页面不自己看撤销中心，也不自己改树，所以不会有哪一页漏掉；follow 没有默认实现，新加的页面不写就编译不过。
//
// 东西按路径和身份（dev、ino）认，不按树上的节点编号：在别的页面移走的、重新扫描之前勾的，都算得对。
// 移到家目录的废纸篓里还占着地方：家目录的大小不变，清倒了才变小（见 core/src/index/relocate.rs）。

struct SpaceChange: Sendable {
    enum Kind: Sendable, Equatable {
        /// 移到了废纸篓。
        case trashed
        /// 放回了原处（撤销、「移走记录」）。
        case restored
        /// 智能清理删掉了，不在废纸篓里。
        case cleaned
        /// 废纸篓里的它没有了：在访达里清倒、删掉了。原处早就没有它。
        case emptied
        /// 正要动它，才发现已经不在原处：在别处被移走或删掉了。
        case missing
    }

    struct Item: Sendable, Hashable {
        /// 平时在哪里。
        var path: String
        /// 在废纸篓里的位置。
        var trashed: String?
        /// 0 = 不知道。
        var ino: UInt64 = 0
        /// 占多大（已分配）。不知道时树上用扫描时的数。
        var bytes: Int64?
        var files: Int64 = 0
        var isDir = false
        /// 从哪一页、按哪种用途移走的。
        var page: ToolPage?
        var purpose: TrashPurpose?
    }

    var kind: Kind
    var items: [Item]
    /// 有的没删干净、或者说不清删了多少：树上的数字只能当大概。
    var partly = false
    /// 这些项的原处，以及它们里面。
    let covering: Covering
    /// 它们上面的每一层文件夹，里面一共走掉（或回来）了多少。不知道大小的按 0 算，但那一层也在里面。
    private let within: [String: Int64]

    init(_ kind: Kind, _ items: [Item], partly: Bool = false) {
        self.kind = kind
        self.items = items
        self.partly = partly
        covering = Covering(Set(items.map(\.path)))
        // 几千项多半在同几个文件夹里：先按所在的文件夹合起来，再一层层往上加
        var sums: [String: Int64] = [:]
        for i in items { sums[(i.path as NSString).deletingLastPathComponent, default: 0] += i.bytes ?? 0 }
        var all: [String: Int64] = [:]
        for (folder, n) in sums {
            var p = folder
            while p.count > 1 {
                all[p, default: 0] += n
                p = (p as NSString).deletingLastPathComponent
            }
        }
        within = all
    }

    init(_ kind: Kind, entries: [JournalEntry]) {
        self.init(kind, entries.map { e in
            Item(path: e.original, trashed: e.trashed, ino: e.ino ?? 0, bytes: e.space, files: e.files ?? 0, isDir: e.isDir ?? false,
                 page: ToolPage(rawValue: e.page), purpose: e.purpose)
        })
    }

    /// 原处没有它了：列着它的页面要去掉。
    var left: Bool { kind == .trashed || kind == .cleaned || kind == .missing }
    /// 它回到了原处。
    var back: Bool { kind == .restored }

    /// 树上要怎么改。
    var moves: [TreeMove] {
        items.map { i in
            let m = TreeMove(ino: i.ino, bytes: i.bytes, files: i.files, dir: i.isDir)
            switch kind {
            case .trashed: return m.going(from: i.path, to: i.trashed)
            case .restored: return m.going(from: i.trashed, to: i.path)
            case .cleaned, .missing: return m.going(from: i.path, to: nil)
            case .emptied: return m.going(from: i.trashed, to: nil)
            }
        }
    }

    /// `folder` 里面（不含它自己）走掉或回来了多少。走掉是负的；不知道大小的不算。
    func delta(inside folder: String) -> Int64 {
        guard left || back else { return 0 }
        let sum = within[folder] ?? 0
        return left ? -sum : sum
    }
}

/// 一条路径是不是这些东西中的一个，或者就在其中一个文件夹里面。
/// 每条路径只在「有这么长的」位置上切开比：一万条路径对五千项，约 1 毫秒。
struct Covering: Sendable {
    let paths: Set<String>
    private let lengths: [Int]

    init(_ paths: Set<String>) {
        self.paths = paths
        lengths = Set(paths.lazy.map(\.utf8.count)).sorted()
    }

    func covers(_ path: String) -> Bool { paths.contains(path) || encloses(path) }

    /// 在其中某一项的里面；自己就是其中一项的不算。
    func encloses(_ path: String) -> Bool {
        let u = path.utf8, n = u.count
        for l in lengths {
            guard l < n else { return false }
            let i = u.index(u.startIndex, offsetBy: l)
            if u[i] == UInt8(ascii: "/"), paths.contains(String(path[..<i])) { return true }
        }
        return false
    }
}

// MARK: - 废纸篓在别处被清倒

/// 移走的东西在访达里被清倒、删掉时没有人通知。回到这个应用、换到一个工具页时看一眼：
/// 树上的废纸篓少了什么（引擎读一次废纸篓的目录），移走记录里的哪些不在了（每条一次 lstat）。
enum TrashWatch {
    /// 废纸篓里确实没有了的（读不了废纸篓时说不准，不算）。
    nonisolated static func gone(_ entries: [JournalEntry]) -> [JournalEntry] {
        entries.filter { e in
            var st = stat()
            return lstat(e.trashed, &st) != 0 && (errno == ENOENT || errno == ENOTDIR)
        }
    }
}

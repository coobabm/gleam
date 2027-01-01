import Darwin
import Foundation
import Observation

// 「移走记录」：工具页每移一样东西进废纸篓，就记一行。
//
// 文件：`<家目录>/Library/Application Support/dev.gleam.Gleam/trash-journal.jsonl`，每行一个 JSON 对象
// （假家目录模式下，家目录是 GLEAM_HOME）。三种行：
//   {"begin": <批次>, "at", "items": [{"path","dev","ino"}]}   动手之前先写、落盘；写不进去就一样都不移
//   一条 JournalEntry                                          移走一项之后马上写
//   {"restored": <trashed>, "batch", "at"}                     放回原处，不改旧行
// 按行追加：最后一行只写了一半时，前面的记录照样能读，后面再写的会另起一行。
//
// 「放回原处」和「智能清理默认不勾」都靠它，所以：
// - 30 天内、还没放回、还在废纸篓里的，不管有多少条都留着；5000 条的上限只用来丢放回了的和清倒了的；
// - 记录读不出来、写不进去、中间坏了一段时，说不清废纸篓里哪些是 Gleam 移的：智能清理就一项都不预先勾（见 distrust）。

/// 一条记录：一项被移进了废纸篓。
struct JournalEntry: Codable, Sendable, Hashable, Identifiable {
    struct Extra: Codable, Sendable, Hashable {
        /// 启动项：移走 plist 之前 bootout 过的 label。撤销时 plist 放回后要重新 bootstrap。
        var agentLabel: String?
        var plist: String?
        var wasLoaded: Bool?
        /// 视频工程：bytes 只是能腾出的上限。
        var upTo: Bool?
    }
    var batch: String
    var original: String
    /// 移进废纸篓之后的路径（解析过符号链接、没有末尾斜杠）。
    var trashed: String
    var bytes: Int64
    /// unix 秒
    var at: Double
    var purpose: TrashPurpose
    var page: String
    /// 原来所在的父目录的身份：放回时父目录必须还是它。
    var parentDev: Int64
    var parentIno: UInt64
    /// 被移走的项本身的身份。
    var dev: Int64?
    var ino: UInt64?
    /// 移走之前的「添加日期」（unix 秒），放回时恢复。
    var addedAt: Double?
    var extra: Extra?
    /// 移走时在磁盘上占多大（已分配）。bytes 是给人看的大小，视频工程的是能腾出多少，两个数可以不同。
    var occupied: Int64?
    var files: Int64?
    var isDir: Bool?

    /// 占多大；老记录里没有写时，除了视频工程都和 bytes 一样。
    var space: Int64? { occupied ?? (page == ToolPage.video.rawValue ? nil : bytes) }

    var id: String { Self.makeID(batch: batch, trashed: trashed) }
    static func makeID(batch: String, trashed: String) -> String { batch + "\u{0}" + trashed }
    var name: String { (original as NSString).lastPathComponent }
    var date: Date { Date(timeIntervalSince1970: at) }
}

/// 同一次确认移走的一批。
struct JournalBatch: Identifiable, Sendable, Hashable {
    var id: String
    var at: Date
    var page: String
    var purpose: TrashPurpose
    var entries: [JournalEntry]
    var bytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
}

/// 动手之前写的那一行：这一批打算移哪些。还没来得及记下结果就断了电、崩溃了，靠它知道废纸篓里哪些可能是 Gleam 移的。
struct JournalBegin: Codable, Sendable, Hashable {
    struct Item: Codable, Sendable, Hashable { var path: String; var dev: Int64; var ino: UInt64 }
    var begin: String
    var at: Double
    var items: [Item]
}

private struct RestoredLine: Codable { var restored: String; var batch: String; var at: Double }
/// 记录中间坏过一段：从这时起 7 天里，智能清理不预先勾废纸篓。
private struct DamagedLine: Codable { var damaged: Double }

/// 往移走记录里加几行。阻塞，只在 TrashJournal 的队列上用（自检也直接用它）。
enum JournalFile {
    /// 写不进去返回 false。前一行只写了一半的话先另起一行，不把新的一条也搭进去。
    static func add(_ lines: [Data], to url: URL, sync: Bool = false) -> Bool {
        guard !lines.isEmpty else { return true }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var blob = Data()
        let end = lseek(fd, 0, SEEK_END)
        if end > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, end - 1) == 1 else { return false }
            if last != 0x0A { blob.append(0x0A) }
        }
        for l in lines { blob.append(l); blob.append(0x0A) }
        let ok = blob.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
        return ok && (!sync || fsync(fd) == 0)
    }
}

@MainActor
@Observable
final class TrashJournal {
    static let shared = TrashJournal()

    /// 日志文件位置。由 ToolEnv.home 决定，进程启动后不变：假家目录模式下绝不会碰真实家目录里的日志。
    nonisolated static let fileURL: URL = URL(fileURLWithPath: ToolEnv.home)
        .appendingPathComponent("Library/Application Support/dev.gleam.Gleam/trash-journal.jsonl")
    nonisolated static let keepDays: Double = 30
    /// 超过这么多条就开始丢：只丢已经放回的、废纸篓里已经没有了的，最早的先丢。
    nonisolated static let maxEntries = 5000

    /// 按时间先后（最新的在最后）。
    private(set) var entries: [JournalEntry] = []
    /// 已经放回原处的（JournalEntry.id，也就是批次 + 废纸篓路径）。
    /// 不能只按路径记：放回之后又移走一次，落在废纸篓里的往往还是同一个路径。
    private(set) var restored: Set<String> = []
    private(set) var loaded = false

    @ObservationIgnored private let io = DispatchQueue(label: "dev.gleam.tools.journal", qos: .userInitiated)
    /// 开始过、还不能确定每一项都有结果的那几批。
    @ObservationIgnored private var begun: [JournalBegin] = []
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    /// 给智能清理同步读的缓存（任何线程）。
    nonisolated private let recentCache = RecentCache()

    private init() {}

    /// 在后台读日志、去掉过期的、超出上限的，必要时把文件重写一遍。只做一次。
    func load() {
        guard !loaded, !recentCache.isLoading else { return }
        recentCache.setLoading()
        let url = Self.fileURL
        io.async { [weak self] in
            let file = Self.read(url)
            if file.rewrite { Self.rewrite(url, file) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 读的时候可能已经追加了新记录：合并，不覆盖
                let known = Set(file.entries.map(\.id))
                self.entries = file.entries + self.entries.filter { !known.contains($0.id) }
                self.restored.formUnion(file.restored)
                self.begun = file.begun + self.begun
                self.loaded = true
                self.recentCache.setLoaded(distrust: file.distrust)
                self.refreshCache()
                FrameMonitor.note("tools journal entries=\(self.entries.count) distrust=\(file.distrust ?? "-")")
                for w in self.waiting { w.resume() }
                self.waiting = []
            }
        }
    }

    /// 等记录读完。智能清理扫描之前等一下：没读完就不知道废纸篓里哪些是刚移进去的。没有开始读（测试）就不等。
    func ready() async {
        guard !loaded, recentCache.isLoading else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// 动手之前先写下这一批打算移哪些，落了盘才返回 true。
    func begin(_ batch: String, _ items: [JournalBegin.Item]) async -> Bool {
        let line = JournalBegin(begin: batch, at: Date().timeIntervalSince1970, items: items)
        guard let data = try? ToolJSON.encoder.encode(line), await write([data], sync: true) else { return false }
        begun.append(line)
        refreshCache()
        return true
    }

    /// 追加一批记录（先更新内存，再写文件）。写不进去再试一次，还是不行返回 false：内存里仍然有，这次运行里照样能撤销。
    @discardableResult
    func append(_ new: [JournalEntry]) async -> Bool {
        guard !new.isEmpty else { return true }
        entries.append(contentsOf: new)
        if entries.count > Self.maxEntries {
            entries = Self.trimmed(entries, max: Self.maxEntries) { restored.contains($0.id) }
        }
        // 移动途中一秒三十次：只加新的，不整个重算
        recentCache.add(new.map { ($0.trashed, $0.at) }, new.compactMap { e in e.identity.map { ($0.ino, e.at) } })
        let lines = new.compactMap { try? ToolJSON.encoder.encode($0) }
        guard lines.count == new.count else { return false }
        if await write(lines, sync: false) { return true }
        return await write(lines, sync: false)
    }

    /// 记下这些已经放回原处。
    func markRestored(_ done: [JournalEntry]) {
        guard !done.isEmpty else { return }
        restored.formUnion(done.map(\.id))
        refreshCache()
        let now = Date().timeIntervalSince1970
        let lines = done.compactMap { try? ToolJSON.encoder.encode(RestoredLine(restored: $0.trashed, batch: $0.batch, at: now)) }
        Task { if !(await write(lines, sync: false)) { _ = await write(lines, sync: false) } }
    }

    func isRestored(_ e: JournalEntry) -> Bool { restored.contains(e.id) }

    /// 按批次组成的时间线，最新的在前。
    var batches: [JournalBatch] {
        var order: [String] = []
        var byID: [String: [JournalEntry]] = [:]
        for e in entries {
            if byID[e.batch] == nil { order.append(e.batch) }
            byID[e.batch, default: []].append(e)
        }
        return order.reversed().compactMap { id in
            guard let es = byID[id], let first = es.first else { return nil }
            return JournalBatch(id: id, at: first.date, page: first.page, purpose: first.purpose, entries: es)
        }
    }

    // MARK: 智能清理用

    /// 最近 days 天里由 Gleam 移进废纸篓、还没放回的项（移进之后的路径）。同步返回缓存，任何线程都能调。
    /// 给智能清理用：废纸篓分类里这些项默认不勾，免得「可以找回」在下一次清理时失效。
    nonisolated func recentTrashedPaths(days: Int = 7) -> Set<String> {
        recentCache.moved(since: Date().timeIntervalSince1970 - Double(days) * 86_400).paths
    }

    /// 智能清理的废纸篓分类：把最近 7 天由 Gleam 移进去的项改成默认不勾（用户仍然可以自己勾上）。其他分类原样返回。
    /// 记录读不出来、还没读完时说不清哪些是 Gleam 移的，整类都不勾，写明原因。
    /// CleanerModel 每次把 ScanCategory 变成 CategoryState 时都要经过它。
    nonisolated func unselectRecent(_ c: ScanCategory) -> [ScanItem] {
        guard c.id == "trash" else { return c.items }
        if let why = recentCache.distrust {
            return c.items.map { item in
                guard item.selected else { return item }
                var item = item
                item.selected = false
                if item.reason == nil { item.reason = why }
                return item
            }
        }
        return Self.unselect(c.items, recentCache.moved(since: Date().timeIntervalSince1970 - 7 * 86_400))
    }

    /// 从 moment（unix 秒）起移进废纸篓的那些，在 items 里取消勾选。路径一样或者就是那个文件（inode）的都算：
    /// 扫描之后才移进来的可能和扫到的某一项同名，也可能就是它放回去又移走了一次。
    nonisolated func unselect(_ items: [ScanItem], movedSince moment: Double) -> [ScanItem] {
        Self.unselect(items, recentCache.moved(since: moment))
    }

    nonisolated private static func unselect(_ items: [ScanItem], _ moved: RecentCache.Moved) -> [ScanItem] {
        guard !moved.isEmpty else { return items }
        // 日志里的路径解析过父目录里的符号链接（/tmp → /private/tmp），扫描结果里的不一定：两种写法都比一下
        var parents: [String: String] = [:]
        return items.map { item in
            guard item.selected else { return item }
            let ns = item.path as NSString
            let parent = ns.deletingLastPathComponent
            let real = parents[parent] ?? ToolEnv.canonical(parent)
            parents[parent] = real
            guard moved.paths.contains(item.path) || moved.paths.contains(real + "/" + ns.lastPathComponent)
                    || item.identity.map({ moved.inodes.contains($0.ino) }) == true else { return item }
            var item = item
            item.selected = false
            if item.reason == nil { item.reason = recentText }
            return item
        }
    }

    private func refreshCache() {
        let live = entries.filter { !restored.contains($0.id) }
        // 开始过的一批里没有结果的：可能移走了却没来得及记下
        var pending: [(UInt64, Double)] = []
        if !begun.isEmpty {
            let done = Dictionary(grouping: entries, by: \.batch).mapValues { Set($0.map(\.original)) }
            begun.removeAll { b in b.items.allSatisfy { done[b.begin]?.contains($0.path) == true } }
            for b in begun {
                for i in b.items where done[b.begin]?.contains(i.path) != true {
                    pending.append((i.ino, b.at))
                }
            }
        }
        recentCache.set(live.map { ($0.trashed, $0.at) },
                        live.compactMap { e in e.identity.map { ($0.ino, e.at) } } + pending)
    }

    /// 一批移完了：没移成的那些不用再当成「可能移走了」。
    func finished(_ batch: String) {
        begun.removeAll { $0.begin == batch }
        refreshCache()
    }

    private func write(_ lines: [Data], sync: Bool) async -> Bool {
        let url = Self.fileURL
        return await withCheckedContinuation { cont in
            io.async { cont.resume(returning: JournalFile.add(lines, to: url, sync: sync)) }
        }
    }

    // MARK: 读写文件（后台）

    struct File: Sendable {
        var entries: [JournalEntry] = []
        var restored: Set<String> = []
        var begun: [JournalBegin] = []
        /// 中间坏过一段的时刻（unix 秒）。
        var damaged: Double?
        /// 读完之后要不要重写一遍。
        var rewrite = false
        /// 说不清废纸篓里哪些是 Gleam 移的：原因。
        var distrust: String?
    }

    nonisolated static func read(_ url: URL) -> File {
        var out = File()
        let now = Date().timeIntervalSince1970
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            var st = stat()
            // 没有这个文件：从来没移过东西
            if lstat(url.path, &st) != 0, errno == ENOENT { return out }
            out.distrust = distrustText
            return out
        }
        var bad = 0, lastBad = false
        let lines = data.split(separator: 0x0A).filter { !$0.isEmpty }
        for line in lines {
            lastBad = false
            let line = Data(line)
            if let e = try? ToolJSON.decoder.decode(JournalEntry.self, from: line) {
                out.entries.append(e)
            } else if let r = try? ToolJSON.decoder.decode(RestoredLine.self, from: line) {
                out.restored.insert(JournalEntry.makeID(batch: r.batch, trashed: r.restored))
            } else if let b = try? ToolJSON.decoder.decode(JournalBegin.self, from: line) {
                out.begun.append(b)
            } else if let d = try? ToolJSON.decoder.decode(DamagedLine.self, from: line) {
                out.damaged = max(out.damaged ?? 0, d.damaged)
            } else {
                // 只写了一半的行：丢掉。它要是最后一行，是写到一半断了，那一批的 begin 里有它
                bad += 1
                lastBad = true
            }
        }
        if bad > (lastBad && !out.begun.isEmpty ? 1 : 0) { out.damaged = now }
        let all = out.entries
        let allRestored = out.restored
        let fresh = all.filter { $0.at >= now - keepDays * 86_400 }
        out.entries = trimmed(fresh, max: maxEntries) { e in
            if allRestored.contains(e.id) { return true }
            var st = stat()
            return lstat(e.trashed, &st) != 0 && errno == ENOENT
        }
        let kept = Set(out.entries.map(\.id))
        out.restored = allRestored.intersection(kept)
        // 早就结束了的、一周以前的 begin 不用再留
        let done = Dictionary(grouping: all, by: \.batch).mapValues { Set($0.map(\.original)) }
        let begunCount = out.begun.count
        out.begun.removeAll { b in b.at < now - 7 * 86_400 || b.items.allSatisfy { done[b.begin]?.contains($0.path) == true } }
        if let d = out.damaged, d < now - 7 * 86_400 { out.damaged = nil; out.rewrite = true }
        // 写不进去：上一次运行里可能就有没记上的
        if out.damaged != nil || Darwin.access(url.path, W_OK) != 0 { out.distrust = distrustText }
        out.rewrite = out.rewrite || bad > 0 || out.entries.count != all.count || out.restored.count != allRestored.count
            || begunCount - out.begun.count > 50
        return out
    }

    /// 写在智能清理的那一行上。确认框也靠它数用户又勾上了几项。
    nonisolated static let recentText = "从工具页移来的，还能放回原处"
    nonisolated static let distrustText = "移走记录不完整，分不清哪些是刚从工具页移来的，先不勾"

    /// 超过上限时丢掉最早的、可以丢的（droppable），直到不超过上限。不能丢的再多也留着。
    nonisolated static func trimmed(_ entries: [JournalEntry], max: Int, droppable: (JournalEntry) -> Bool) -> [JournalEntry] {
        var extra = entries.count - max
        guard extra > 0 else { return entries }
        return entries.filter { e in
            guard extra > 0, droppable(e) else { return true }
            extra -= 1
            return false
        }
    }

    nonisolated static func rewrite(_ url: URL, _ file: File) {
        var blob = Data()
        func put(_ v: some Encodable) {
            guard let d = try? ToolJSON.encoder.encode(v) else { return }
            blob.append(d); blob.append(0x0A)
        }
        if let d = file.damaged { put(DamagedLine(damaged: d)) }
        for b in file.begun { put(b) }
        for e in file.entries {
            put(e)
            if file.restored.contains(e.id) { put(RestoredLine(restored: e.trashed, batch: e.batch, at: e.at)) }
        }
        try? blob.write(to: url, options: .atomic)
    }
}

/// 文件的身份：设备号和 inode。同一个卷上移动、改名都不变。
struct FileIdentity: Hashable, Sendable {
    var dev: Int64
    var ino: UInt64
}

extension JournalEntry {
    /// 没记下来（0）的是 nil。
    var identity: FileIdentity? {
        guard let dev, let ino, ino != 0 else { return nil }
        return FileIdentity(dev: dev, ino: ino)
    }
}

/// recentTrashedPaths 的线程安全缓存。
private final class RecentCache: @unchecked Sendable {
    struct Moved {
        var paths: Set<String>
        /// 只比 inode：设备号重启之后可能换。碰巧相同也只是多一项不预先勾。
        var inodes: Set<UInt64>
        var isEmpty: Bool { paths.isEmpty && inodes.isEmpty }
    }
    private enum State { case idle, loading, loaded(distrust: String?) }

    private let lock = NSLock()
    private var state = State.idle
    private var paths: [(String, Double)] = []
    private var inodes: [(UInt64, Double)] = []

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var isLoading: Bool { locked { if case .loading = state { true } else { false } } }
    func setLoading() { locked { state = .loading } }
    func setLoaded(distrust: String?) { locked { state = .loaded(distrust: distrust) } }

    /// 现在能不能相信这份记录。不能时是原因。
    var distrust: String? {
        locked {
            switch state {
            case .idle: return nil
            case .loading: return "移走记录还没读完，先不勾"
            case .loaded(let why): return why
            }
        }
    }

    func add(_ p: [(String, Double)], _ i: [(UInt64, Double)]) { locked { paths += p; inodes += i } }
    func set(_ p: [(String, Double)], _ i: [(UInt64, Double)]) { locked { paths = p; inodes = i } }

    func moved(since moment: Double) -> Moved {
        locked {
            Moved(paths: Set(paths.lazy.filter { $0.1 >= moment }.map(\.0)), inodes: Set(inodes.lazy.filter { $0.1 >= moment }.map(\.0)))
        }
    }
}

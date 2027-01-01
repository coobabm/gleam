import AppKit
import CryptoKit
import Darwin
import Foundation

// 开发用的假引擎：不靠 Rust 也能在假家目录里跑通界面。
//
// 只在 GLEAM_TOOLS_ENGINE=fake 并且 GLEAM_HOME 指向假家目录时启用（见 ToolEnv.usesFakeEngine）。
// - 每个调用先找 `$GLEAM_TOOLS_FIXTURES/<调用名>.json`（例如 index_query.json、trash_check.json），
//   找到就原样返回；同名的 `<调用名>.events.json`（事件对象的数组）会先按 40 ms 间隔逐条发出。
// - 找不到夹具时，直接看假家目录：用 fts 真的走一遍，建一棵和 Rust 同口径的小树（目录、≥1 MiB 的文件、
//   每个目录一个小文件汇总），slice、info、files、find、relocate 都在这棵树上算；trash_check 是简化版的
//   policy（只认假家目录里面的路径）；dupes 真的比对内容（SHA-256）；leftovers、orphans 按固定的几个位置找。
// - GLEAM_TOOLS_FAKE_PACE_MS：每扫完根目录的一个子项停多久（默认 120 ms），让「边扫边长」看得见。
// 数字和行为只求形状一致，不求和 Rust 完全相同。
final class FakeToolEngine: ToolBackend, @unchecked Sendable {
    static let shared = FakeToolEngine()

    private let lock = NSLock()
    private var indexes: [UInt64: FakeIndex] = [:]
    private var nextHandle: UInt64 = 1 << 50
    private var nextJob: UInt64 = (1 << 40) + (1 << 30)
    private var cancelled: Set<UInt64> = []
    private let fixtures = ProcessInfo.processInfo.environment["GLEAM_TOOLS_FIXTURES"]
    private let paceMs = Double(ProcessInfo.processInfo.environment["GLEAM_TOOLS_FAKE_PACE_MS"] ?? "") ?? 120

    // MARK: ToolBackend

    func call(_ fn: ToolCall, _ input: Data, _ onEvent: ToolEventHandler?) -> Data? {
        if let fixed = fixture(fn, onEvent) { return fixed }
        let req = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        let out: Any
        switch fn {
        case .indexBuild: out = build(req, onEvent)
        case .indexQuery: out = query(req)
        case .measure: out = measure(req)
        case .trashCheck: out = FakePolicy.check(req)
        case .procs: out = procs(req)
        case .dupes: out = dupes(req, onEvent)
        case .leftovers: out = FakeApps.leftovers(req, measure: measurePath)
        case .orphans: out = FakeApps.orphans(req, measure: measurePath)
        }
        return try? JSONSerialization.data(withJSONObject: out)
    }

    func slice(_ input: Data) -> Result<IndexSlice, ToolEngineError> {
        guard let req = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { return .failure(.slice(-1)) }
        guard let idx = index(Self.u64(req["handle"])) else { return .failure(.slice(-2)) }
        return idx.withLock { idx.slice(req) }
    }

    func free(_ handle: UInt64) {
        lock.lock(); defer { lock.unlock() }
        indexes[handle] = nil
    }

    func jobBegin() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        nextJob += 1
        return nextJob
    }

    func jobCancel(_ job: UInt64) {
        lock.lock(); defer { lock.unlock() }
        cancelled.insert(job)
    }

    func isCancelled(_ job: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled.contains(job)
    }

    private func index(_ h: UInt64) -> FakeIndex? {
        lock.lock(); defer { lock.unlock() }
        return indexes[h]
    }

    // MARK: 夹具

    private func fixture(_ fn: ToolCall, _ onEvent: ToolEventHandler?) -> Data? {
        guard let dir = fixtures else { return nil }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("\(fn.rawValue).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let evURL = URL(fileURLWithPath: dir).appendingPathComponent("\(fn.rawValue).events.json")
        if let onEvent, let evData = try? Data(contentsOf: evURL),
           let events = (try? JSONSerialization.jsonObject(with: evData)) as? [Any] {
            for ev in events {
                if let d = try? JSONSerialization.data(withJSONObject: ev) { onEvent(ToolEvent.make(d)) }
                usleep(40_000)
            }
        }
        return data
    }

    // MARK: 建树

    private func build(_ req: [String: Any], _ onEvent: ToolEventHandler?) -> [String: Any] {
        let root = ToolEnv.canonical(req["root"] as? String ?? ToolEnv.home)
        let job = Self.u64(req["job"])
        let keep = Int64(Self.u64(req["keep_file_min"] ?? 1 << 20))
        let locked = Set((req["locked_roots"] as? [String] ?? []).map(ToolEnv.canonical))
        let skipCloud = req["skip_cloud"] as? Bool ?? false
        let keepPartial = req["keep_partial"] as? Bool ?? false
        let start = Date()
        let built = FakeIndex.build(root: root, keepFileMin: keep, locked: locked, skipCloud: skipCloud, keepPartial: keepPartial,
                                    cancelled: { [unowned self] in self.isCancelled(job) },
                                    paceMs: paceMs, emit: { obj in
                                        guard let onEvent, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
                                        onEvent(ToolEvent.make(d))
                                    })
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        guard let idx = built.index else {
            return ["root": root, "cancelled": true, "elapsed_ms": elapsed,
                    "files": built.files, "dirs": built.dirs, "bytes": built.bytes]
        }
        if let home = req["home"] as? String { idx.home = ToolEnv.canonical(home) }
        lock.lock()
        nextHandle += 1
        let h = nextHandle
        indexes[h] = idx
        // 和 Rust 一样最多留 2 棵
        if indexes.count > 2, let oldest = indexes.keys.min() { indexes[oldest] = nil }
        lock.unlock()
        let stopped = isCancelled(job)
        return ["handle": h, "root": root, "bytes": idx.nodes[0].bytes, "files": built.files, "dirs": built.dirs,
                "nodes": idx.nodes.count, "denied": built.denied,
                "locked": built.lockedHit.map { ["path": $0, "reason": "tcc"] },
                "dataless": built.dataless, "mounts": built.mounts, "truncated": stopped,
                "memory_bytes": idx.nodes.count * 160, "elapsed_ms": elapsed, "cancelled": stopped, "partial": stopped]
    }

    // MARK: 查询

    private func query(_ req: [String: Any]) -> Any {
        let q = req["q"] as? String ?? ""
        guard let idx = index(Self.u64(req["handle"])) else { return ["error": "句柄不存在"] }
        let ids = (req["ids"] as? [Any] ?? []).map { Int32(truncatingIfNeeded: Self.u64($0)) }
        return idx.withLock { () -> Any in
            switch q {
            case "info": return ["items": ids.compactMap { idx.info($0) }]
            case "paths": return ["paths": ids.compactMap { idx.valid($0) ? idx.nodes[Int($0)].path : nil }]
            case "find": return idx.find(req["query"] as? String ?? "", limit: Int(Self.u64(req["limit"] ?? 50)))
            case "files": return idx.files(req)
            case "peek": return ids.first.flatMap { idx.peek($0, limit: Int(Self.u64(req["limit"] ?? 500)), measure: self.measurePath) }
                ?? ["error": "节点不存在"]
            case "relocate": return idx.relocate(req["items"] as? [[String: Any]] ?? [])
            case "trash_sweep": return idx.state(["gone": [String](), "readable": true])
            case "evicted": return idx.evict(ids)
            case "stats": return ["nodes": idx.nodes.count, "memory_bytes": idx.nodes.count * 160,
                                  "trash_bytes": idx.trash.map { idx.nodes[Int($0)].bytes } ?? 0,
                                  "generation": idx.generation, "truncated": false]
            default: return ["error": "未知查询 \(q)"]
            }
        }
    }

    // MARK: 量大小

    private func measure(_ req: [String: Any]) -> [String: Any] {
        let job = Self.u64(req["job"])
        var items: [[String: Any]] = []
        for p in req["paths"] as? [String] ?? [] {
            if isCancelled(job) { return ["items": items, "cancelled": true] }
            let m = measurePath(p)
            items.append(["path": p, "bytes": m.bytes, "files": m.files, "denied": m.denied,
                          "touched": (req["since"] as? NSNumber).map { touched(p, since: $0.int64Value) } ?? 0])
        }
        return ["items": items, "cancelled": false]
    }

    /// 这一刻（unix 纳秒）之后改过的条目数。
    private func touched(_ path: String, since: Int64) -> Int64 {
        var n: Int64 = 0
        FakeFTS.walk(path) { e in
            if e.info != FTS_DP, let st = e.stat, FileStamp(st).mtime > since, !e.path.hasSuffix("/.DS_Store") { n += 1 }
            return .next
        }
        return n
    }

    /// 按已分配块算一个路径的大小（硬链接在这一次里只算一次），不跟随符号链接。
    func measurePath(_ path: String) -> (bytes: Int64, files: Int64, denied: Int64) {
        var bytes: Int64 = 0, files: Int64 = 0, denied: Int64 = 0
        var seen = Set<UInt64>()
        FakeFTS.walk(path) { e in
            switch e.info {
            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                guard let st = e.stat else { return .next }
                if st.st_nlink > 1, !seen.insert(st.st_ino).inserted { return .next }
                bytes += Int64(st.st_blocks) * 512
                files += 1
            case FTS_D:
                if let st = e.stat { bytes += Int64(st.st_blocks) * 512 }
            case FTS_DNR, FTS_ERR, FTS_NS:
                denied += 1
            default: break
            }
            return .next
        }
        return (bytes, files, denied)
    }

    // MARK: 进程

    private func procs(_ req: [String: Any]) -> [String: Any] {
        let under = req["under"] as? [String] ?? []
        guard !under.isEmpty else { return ["procs": []] }
        var out: [[String: Any]] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let exe = app.executableURL?.path else { continue }
            if under.contains(where: { exe.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) {
                out.append(["pid": Int(app.processIdentifier), "path": exe, "name": app.localizedName ?? ""])
            }
        }
        return ["procs": out]
    }

    // MARK: 重影文件

    private func dupes(_ req: [String: Any], _ onEvent: ToolEventHandler?) -> [String: Any] {
        let start = Date()
        let job = Self.u64(req["job"])
        guard let idx = index(Self.u64(req["handle"])) else { return ["error": "句柄不存在"] }
        let minBytes = Int64(Self.u64(req["min_bytes"] ?? 1 << 20))
        let includeLibrary = req["include_library"] as? Bool ?? false
        let excluded = Set(req["exclude_dir_names"] as? [String] ?? [])
        let under = (req["under"] as? [Any])?.map { Int32(truncatingIfNeeded: Self.u64($0)) }
        func emit(_ obj: [String: Any]) {
            guard let onEvent, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
            onEvent(ToolEvent.make(d))
        }
        // 1. 候选：按 len 分组
        let candidates: [FakeIndex.Node] = idx.withLock {
            idx.nodes.enumerated().compactMap { i, n in
                guard n.kind == .file, n.len >= minBytes,
                      n.flags.isDisjoint(with: [.hardlinkDup, .multiLink, .insidePackage, .inTrash, .removed]),
                      !(n.flags.contains(.cloud) && n.flags.contains(.dataless)) else { return nil }
                if !includeLibrary, n.path.hasPrefix(idx.root + "/Library/") { return nil }
                if n.path.split(separator: "/").contains(where: { excluded.contains(String($0)) }) { return nil }
                if let under, !under.contains(where: { idx.isUnder(Int32(i), $0) }) { return nil }
                return n
            }
        }
        let bySize = Dictionary(grouping: candidates, by: \.len).filter { $0.value.count > 1 }
        let total = bySize.values.reduce(0) { $0 + $1.count }
        let totalBytes = bySize.reduce(Int64(0)) { $0 + $1.key * Int64($1.value.count) }
        emit(["type": "dupe_progress", "stage": "size", "done_files": 0, "total_files": total,
              "done_bytes": 0, "total_bytes": totalBytes])
        var groups: [[String: Any]] = []
        var doneFiles = 0
        var doneBytes: Int64 = 0
        var hashed: Int64 = 0
        var lastEmit = Date.distantPast
        for (len, members) in bySize.sorted(by: { $0.key > $1.key }) {
            if isCancelled(job) { break }
            // 2–4. 头尾指纹，再全文哈希（假引擎直接算全文：演示文件都不大；超过 256 MB 只算头尾各 1 MiB）
            var byHash: [String: [FakeIndex.Node]] = [:]
            for m in members {
                if isCancelled(job) { break }
                if let h = FakeIndex.hash(m.path, len: len) { byHash[h, default: []].append(m) }
                doneFiles += 1
                doneBytes += len
                hashed += min(len, 512 << 20)
                if Date().timeIntervalSince(lastEmit) > 1.0 / 15 {
                    lastEmit = Date()
                    emit(["type": "dupe_progress", "stage": "full", "done_files": doneFiles, "total_files": total,
                          "done_bytes": doneBytes, "total_bytes": totalBytes])
                }
            }
            for (hash, same) in byHash where same.count > 1 {
                let keeper = FakeIndex.pickKeeper(same, home: idx.root)
                let keeperClone = CloneInfo.read(keeper.path)
                var reclaim: Int64 = 0
                let files: [[String: Any]] = same.map { m in
                    let info = CloneInfo.read(m.path)
                    let isKeep = m.path == keeper.path
                    let clone = !isKeep && info != nil && keeperClone != nil && info?.cloneID == keeperClone?.cloneID
                        && (info?.mayShareBlocks ?? false)
                    let priv = info?.privateBytes(alloc: m.bytes) ?? m.bytes
                    if !isKeep && !clone { reclaim += priv }
                    return ["id": m.id, "path": m.path, "bytes": m.bytes, "mtime": m.mtime, "private_bytes": priv,
                            "clone": clone, "clone_unknown": info == nil, "keep": isKeep, "dev": m.dev, "ino": m.ino]
                }
                let g: [String: Any] = ["len": len, "hash": String(hash.prefix(16)), "reclaimable": reclaim, "files": files]
                groups.append(g)
                emit(["type": "dupe_group", "group": g])
            }
        }
        emit(["type": "dupe_progress", "stage": "full", "done_files": doneFiles, "total_files": total,
              "done_bytes": doneBytes, "total_bytes": totalBytes])
        groups.sort { ($0["reclaimable"] as? Int64 ?? 0) > ($1["reclaimable"] as? Int64 ?? 0) }
        return ["groups": groups, "candidates": candidates.count, "hashed_bytes": hashed, "changed_during_scan": 0,
                "skipped_dataless": 0, "elapsed_ms": Int(Date().timeIntervalSince(start) * 1000),
                "cancelled": isCancelled(job)]
    }

    static func u64(_ v: Any?) -> UInt64 {
        if let n = v as? NSNumber { return n.uint64Value }
        if let s = v as? String { return UInt64(s) ?? 0 }
        return 0
    }
}

// MARK: - fts

/// fts 的一个很薄的包装：物理遍历、不跟随符号链接、不跨设备。
enum FakeFTS {
    struct Entry {
        let info: Int32
        let level: Int
        let path: String
        let stat: stat?
    }
    enum Step { case next, skip, stop }

    static func walk(_ root: String, _ visit: (Entry) -> Step) {
        guard let cpath = strdup(root) else { return }
        defer { free(cpath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cpath, nil]
        // 只在云端的目录（dataless）一打开就会触发下载：遍历期间对这个线程关掉，走完恢复。
        // IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES 3，IOPOL_SCOPE_THREAD 1，IOPOL_MATERIALIZE_DATALESS_FILES_OFF 1
        let oldPolicy = getiopolicy_np(3, 1)
        _ = setiopolicy_np(3, 1, 1)
        defer { if oldPolicy >= 0 { _ = setiopolicy_np(3, 1, oldPolicy) } }
        guard let fts = argv.withUnsafeMutableBufferPointer({ fts_open($0.baseAddress, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) })
        else { return }
        defer { fts_close(fts) }
        while let ent = fts_read(fts) {
            let e = ent.pointee
            let entry = Entry(info: Int32(e.fts_info), level: Int(e.fts_level),
                              path: String(cString: e.fts_path), stat: e.fts_statp?.pointee)
            switch visit(entry) {
            case .next: break
            case .skip: fts_set(fts, ent, FTS_SKIP)
            case .stop: return
            }
        }
    }
}

// MARK: - 假空间树

final class FakeIndex: @unchecked Sendable {
    /// 按哪个家目录判断能不能移、废纸篓在哪儿。
    var home = ToolEnv.home

    struct Node {
        var id: Int32 = 0
        var name: String
        var path: String
        var parent: Int32 = -1
        var children: [Int32] = []
        var bytes: Int64 = 0
        var files: Int64 = 0
        var mtime: Int64 = 0
        var kind: NodeKind
        var flags: NodeFlags = []
        var typeClass: UInt8 = 0
        var domType: UInt8 = 0
        var dev: Int64 = 0
        var ino: UInt64 = 0
        var len: Int64 = 0
        var added: Int64 = 0
    }

    let root: String
    private(set) var nodes: [Node]
    private(set) var generation: UInt32 = 1
    private let mutex = NSLock()

    init(root: String, nodes: [Node]) {
        self.root = root
        self.nodes = nodes
    }

    func withLock<T>(_ body: () -> T) -> T {
        mutex.lock(); defer { mutex.unlock() }
        return body()
    }

    func valid(_ id: Int32) -> Bool { id >= 0 && Int(id) < nodes.count }

    func isUnder(_ id: Int32, _ ancestor: Int32) -> Bool {
        var cur = id
        while cur >= 0 {
            if cur == ancestor { return true }
            cur = nodes[Int(cur)].parent
        }
        return false
    }

    // 建树

    struct BuildResult {
        var index: FakeIndex?
        var files: Int64 = 0
        var dirs: Int64 = 0
        var bytes: Int64 = 0
        var denied: Int64 = 0
        var dataless: Int64 = 0
        var mounts: Int64 = 0
        var lockedHit: [String] = []
    }

    // swiftlint:disable:next function_body_length
    static func build(root: String, keepFileMin: Int64, locked: Set<String>, skipCloud: Bool, keepPartial: Bool,
                      cancelled: () -> Bool, paceMs: Double, emit: ([String: Any]) -> Void) -> BuildResult {
        var r = BuildResult()
        var nodes: [Node] = []
        struct Frame { var node: Int32; var smallCount: Int64 = 0; var smallBytes: Int64 = 0; var smallMtime: Int64 = 0
                       var typeBytes: [UInt8: Int64] = [:] }
        var stack: [Frame] = []
        var seenLinks = Set<UInt64>()
        var top: [(name: String, bytes: Int64, done: Bool)] = []
        var curTop = -1
        var lastEmit = Date.distantPast
        var rootDev: Int64 = 0
        let lib = root + "/Library"

        func addNode(_ n: Node) -> Int32 {
            var n = n
            n.id = Int32(nodes.count)
            nodes.append(n)
            return n.id
        }
        func attach(_ child: Int32) {
            guard let p = stack.last?.node else { return }
            nodes[Int(child)].parent = p
            nodes[Int(p)].children.append(child)
        }
        func progress(_ path: String, force: Bool = false) {
            guard force || Date().timeIntervalSince(lastEmit) > 1.0 / 30 else { return }
            lastEmit = Date()
            emit(["type": "index_progress", "files": r.files, "dirs": r.dirs, "bytes": r.bytes, "denied": r.denied,
                  "path": path, "top": top.prefix(64).map { ["name": $0.name, "bytes": $0.bytes, "done": $0.done] }])
        }
        func inheritedFlags(_ path: String, isDir: Bool, name: String) -> NodeFlags {
            var f: NodeFlags = []
            if let p = stack.last.map({ nodes[Int($0.node)] }) {
                if p.flags.contains(.package) || p.flags.contains(.insidePackage) { f.insert(.insidePackage) }
                if p.flags.contains(.managedLibrary) || p.flags.contains(.insideManaged) { f.insert(.insideManaged) }
                if p.flags.contains(.cloud) { f.insert(.cloud) }
                if p.flags.contains(.inTrash) || p.path == root + "/.Trash" { f.insert(.inTrash) }
            }
            if path == lib + "/Mobile Documents" || path == lib + "/CloudStorage" { f.insert(.cloud) }
            if isDir, FakeKinds.isPackage(name) { f.insert(.package) }
            if isDir, FakeKinds.isManagedLibrary(name) { f.insert(.managedLibrary) }
            if FakeKinds.smartRoots(root).contains(path) { f.insert(.smartRoot) }
            return f
        }
        // 退出一个目录：把小文件汇总成一个节点，再把大小往上加。返回这个目录的节点 id。
        @discardableResult
        func pop() -> Int32? {
            guard let f = stack.popLast() else { return nil }
            if f.smallCount > 0 {
                var agg = Node(name: "\(f.smallCount) 个小文件", path: nodes[Int(f.node)].path + "/", kind: .smallFiles)
                agg.bytes = f.smallBytes
                agg.files = f.smallCount
                agg.mtime = f.smallMtime
                agg.parent = f.node
                agg.flags = nodes[Int(f.node)].flags.intersection([.insidePackage, .cloud, .inTrash, .insideManaged])
                let id = addNode(agg)
                nodes[Int(f.node)].children.append(id)
            }
            var n = nodes[Int(f.node)]
            var typeBytes = f.typeBytes
            for c in n.children {
                let ch = nodes[Int(c)]
                n.bytes += ch.bytes
                n.files += ch.files
                n.mtime = max(n.mtime, ch.mtime)
                if ch.flags.contains(.hasDenied) || ch.kind == .denied { n.flags.insert(.hasDenied) }
                switch ch.kind {
                case .dir, .package: typeBytes[ch.domType, default: 0] += ch.bytes
                case .file: typeBytes[ch.typeClass, default: 0] += ch.bytes
                default: break
                }
            }
            n.domType = typeBytes.max { $0.value < $1.value }?.key ?? 0
            nodes[Int(f.node)] = n
            return f.node
        }

        FakeFTS.walk(root) { e in
            if cancelled() { return .stop }
            let name = (e.path as NSString).lastPathComponent
            let st = e.stat
            let mtime = Int64(st?.st_mtimespec.tv_sec ?? 0)
            let alloc = Int64(st?.st_blocks ?? 0) * 512
            switch e.info {
            case FTS_D:
                r.dirs += 1
                if e.level == 0 { rootDev = Int64(st?.st_dev ?? 0) }
                var n = Node(name: e.level == 0 ? (root as NSString).lastPathComponent : name, path: e.path,
                             kind: .dir)
                n.flags = inheritedFlags(e.path, isDir: true, name: name)
                if n.flags.contains(.package) { n.kind = .package }
                n.dev = Int64(st?.st_dev ?? 0)
                n.ino = st?.st_ino ?? 0
                n.mtime = mtime
                n.bytes = alloc
                n.typeClass = FakeKinds.typeClass(name, isDir: true)
                if (st?.st_flags ?? 0) & 0x4000_0000 != 0 { n.flags.insert(.dataless); r.dataless += 1 }
                var skip = false
                if locked.contains(e.path) { n.kind = .locked; skip = true; r.lockedHit.append(e.path) }
                else if skipCloud && (e.path == lib + "/Mobile Documents" || e.path == lib + "/CloudStorage") {
                    n.kind = .cloud; skip = true
                } else if n.flags.contains(.dataless) { n.kind = .cloud; skip = true }
                else if e.level > 0, n.dev != rootDev { n.kind = .mount; skip = true; r.mounts += 1 }
                let id = addNode(n)
                attach(id)
                stack.append(Frame(node: id))
                if e.level == 1 {
                    top.append((name, alloc, false))
                    curTop = top.count - 1
                }
                return skip ? .skip : .next
            case FTS_DP:
                let id = pop()
                if e.level == 1, curTop >= 0, curTop < top.count, let id {
                    top[curTop].done = true
                    let n = nodes[Int(id)]
                    top[curTop].bytes = n.bytes
                    emit(["type": "index_top_done", "name": name, "bytes": n.bytes, "files": n.files])
                    progress(e.path, force: true)
                    if paceMs > 0 { usleep(useconds_t(paceMs * 1000)) }
                }
            case FTS_DNR:
                r.denied += 1
                if let f = stack.last, nodes[Int(f.node)].path == e.path {
                    nodes[Int(f.node)].kind = .denied
                    pop()
                    if e.level == 1, curTop >= 0, curTop < top.count { top[curTop].done = true }
                }
            case FTS_ERR, FTS_NS:
                r.denied += 1
                var n = Node(name: name, path: e.path, kind: .denied)
                n.flags = inheritedFlags(e.path, isDir: false, name: name)
                attach(addNode(n))
            case FTS_F:
                r.files += 1
                guard let st else { break }
                let tc = FakeKinds.typeClass(name, isDir: false)
                var counted = alloc
                var flags = inheritedFlags(e.path, isDir: false, name: name)
                if st.st_nlink > 1 {
                    flags.insert(.multiLink)
                    if !seenLinks.insert(st.st_ino).inserted { flags.insert(.hardlinkDup); counted = 0 }
                }
                if st.st_flags & 0x4000_0000 != 0 { flags.insert(.dataless); r.dataless += 1 }
                r.bytes += counted
                if e.level >= 1, curTop >= 0, curTop < top.count, e.level > 1 { top[curTop].bytes += counted }
                if alloc >= keepFileMin || Int64(st.st_size) >= keepFileMin {
                    var n = Node(name: name, path: e.path, kind: .file)
                    n.bytes = counted
                    n.files = 1
                    n.mtime = mtime
                    n.flags = flags
                    n.typeClass = tc
                    n.domType = tc
                    n.dev = Int64(st.st_dev)
                    n.ino = st.st_ino
                    n.len = Int64(st.st_size)
                    let added = (try? URL(fileURLWithPath: e.path).resourceValues(forKeys: [.addedToDirectoryDateKey]))?
                        .addedToDirectoryDate
                    n.added = Int64(added?.timeIntervalSince1970 ?? 0)
                    attach(addNode(n))
                    if e.level == 1 {
                        top.append((name, counted, true))
                        emit(["type": "index_top_done", "name": name, "bytes": counted, "files": 1])
                    }
                } else if var f = stack.popLast() {
                    f.smallCount += 1
                    f.smallBytes += counted
                    f.smallMtime = max(f.smallMtime, mtime)
                    f.typeBytes[tc, default: 0] += counted
                    stack.append(f)
                }
            case FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                r.files += 1
                r.bytes += alloc
                if var f = stack.popLast() {
                    f.smallCount += 1
                    f.smallBytes += alloc
                    f.smallMtime = max(f.smallMtime, mtime)
                    stack.append(f)
                }
            default:
                break
            }
            progress(e.path)
            return .next
        }
        if cancelled(), !keepPartial { return r }
        while !stack.isEmpty { pop() }
        guard !nodes.isEmpty else { return r }
        progress(root, force: true)
        r.index = FakeIndex(root: root, nodes: renumber(nodes))
        return r
    }

    /// 按名字排序做 BFS 重新编号（父节点 id 小于子节点），子节点再按大小从大到小排。
    private static func renumber(_ old: [Node]) -> [Node] {
        var order: [Int32] = [0]
        var map = [Int32](repeating: -1, count: old.count)
        map[0] = 0
        var i = 0
        while i < order.count {
            let n = old[Int(order[i])]
            for c in n.children.sorted(by: { old[Int($0)].name < old[Int($1)].name }) {
                map[Int(c)] = Int32(order.count)
                order.append(c)
            }
            i += 1
        }
        var out: [Node] = order.map { old[Int($0)] }
        for j in out.indices {
            out[j].id = Int32(j)
            out[j].parent = out[j].parent >= 0 ? map[Int(out[j].parent)] : -1
            out[j].children = out[j].children.map { map[Int($0)] }
        }
        let bytes = out.map(\.bytes)
        for j in out.indices {
            out[j].children.sort { bytes[Int($0)] > bytes[Int($1)] }
        }
        return out
    }

    // 查询

    func info(_ id: Int32) -> [String: Any]? {
        guard valid(id) else { return nil }
        let n = nodes[Int(id)]
        var d: [String: Any] = ["id": n.id, "path": n.path, "bytes": n.bytes, "files": n.files,
                                "kind": n.kind.rawValue, "flags": n.flags.rawValue & 0x3FFF, "mtime": n.mtime,
                                "dev": n.dev, "ino": n.ino]
        if n.kind == .file { d["len"] = n.len; d["added"] = n.added }
        if id > 0 { d["parent"] = n.parent }
        return d
    }

    func find(_ text: String, limit: Int) -> [[String: Any]] {
        let t = text.lowercased()
        guard !t.isEmpty else { return [] }
        return nodes.filter { !$0.flags.contains(.removed) && $0.kind != .smallFiles && $0.name.lowercased().contains(t) }
            .sorted { $0.bytes > $1.bytes }
            .prefix(limit)
            .map { ["id": $0.id, "path": $0.path, "bytes": $0.bytes, "kind": $0.kind.rawValue] }
    }

    /// 现场读一个文件夹的第一层；点的是汇总节点时，只列没有单独成节点的。
    func peek(_ id: Int32, limit: Int, measure: (String) -> (bytes: Int64, files: Int64, denied: Int64)) -> [String: Any]? {
        guard valid(id) else { return nil }
        let n = nodes[Int(id)]
        let onlySmall = n.kind == .smallFiles
        guard onlySmall || n.kind.isContainer else { return nil }
        let dir = onlySmall ? nodes[Int(n.parent)] : n
        let known = Dictionary(dir.children.map { nodes[Int($0)] }.filter { $0.kind != .smallFiles }.map { ($0.name, $0.id) },
                               uniquingKeysWith: { a, _ in a })
        var items: [[String: Any]] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] {
            if onlySmall, known[name] != nil { continue }
            let path = dir.path + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            let m = isDir ? measure(path) : (Int64(st.st_blocks) * 512, 1, 0)
            let pkg = isDir && FakeKinds.isPackage(name)
            let kind: NodeKind = pkg ? .package : isDir ? .dir : (st.st_mode & S_IFMT) == S_IFLNK ? .symlink : .file
            let refused = FakePolicy.pathRefusal(path, home: home, purpose: "files", appRoots: []) != nil
            var d: [String: Any] = ["path": path, "name": name, "bytes": m.0, "files": m.1, "kind": kind.rawValue,
                                    "flags": pkg ? 1 : 0, "mtime": Int64(st.st_mtimespec.tv_sec), "added": 0,
                                    "dev": Int64(st.st_dev), "ino": UInt64(st.st_ino),
                                    "type_class": FakeKinds.typeClass(name, isDir: isDir), "actionable": !refused]
            if let k = known[name] { d["id"] = k }
            items.append(d)
        }
        items.sort { ($0["bytes"] as? Int64 ?? 0) > ($1["bytes"] as? Int64 ?? 0) }
        return ["path": dir.path, "items": Array(items.prefix(limit)), "total": items.count,
                "total_bytes": items.reduce(Int64(0)) { $0 + ($1["bytes"] as? Int64 ?? 0) },
                "limited": items.count > limit, "generation": generation]
    }

    func files(_ req: [String: Any]) -> [String: Any] {
        let minBytes = Int64(FakeToolEngine.u64(req["min_bytes"] ?? 50 << 20))
        let includeLibrary = req["include_library"] as? Bool ?? false
        let includeCloud = req["include_cloud"] as? Bool ?? false
        let touched = (req["touched_before"] as? NSNumber)?.int64Value
        let kinds = (req["kinds"] as? [String]).map(Set.init)
        let limit = Int(FakeToolEngine.u64(req["limit"] ?? 2000))
        let under = (req["under"] as? NSNumber).map { [Int32(truncatingIfNeeded: $0.uint64Value)] }
        var matched: [Node] = []
        var byKind: [String: [Int64]] = [:]
        for (i, n) in nodes.enumerated() {
            guard n.kind == .file || n.kind == .package, n.bytes >= minBytes,
                  n.flags.isDisjoint(with: [.hardlinkDup, .insidePackage, .inTrash, .managedLibrary, .insideManaged, .removed])
            else { continue }
            if !includeLibrary, n.path.hasPrefix(root + "/Library/") { continue }
            if !includeCloud, n.flags.contains(.cloud) { continue }
            if let touched, n.mtime >= touched { continue }
            if let under, !under.contains(where: { isUnder(Int32(i), $0) }) { continue }
            let k = n.kind == .package ? "package" : FakeKinds.bulkyKind(n.name)
            if let kinds, !kinds.contains(k) { continue }
            matched.append(n)
            var acc = byKind[k] ?? [0, 0]
            acc[0] += 1
            acc[1] += n.bytes
            byKind[k] = acc
        }
        matched.sort { $0.bytes > $1.bytes }
        let items: [[String: Any]] = matched.prefix(limit).map { n in
            ["id": n.id, "path": n.path, "bytes": n.bytes, "len": n.kind == .file ? n.len : n.bytes, "mtime": n.mtime,
             "added": n.added, "kind": n.kind == .package ? "package" : FakeKinds.bulkyKind(n.name),
             "flags": n.flags.rawValue & 0x3FFF, "dev": n.dev, "ino": n.ino]
        }
        return ["generation": generation, "items": items, "matched": matched.count,
                "matched_bytes": matched.reduce(Int64(0)) { $0 + $1.bytes }, "by_kind": byKind,
                "truncated": matched.count > limit]
    }

    /// 家目录废纸篓的节点。
    var trash: Int32? { nodes.first { $0.path == home + "/.Trash" }?.id }

    func state(_ more: [String: Any] = [:]) -> [String: Any] {
        more.merging(["root_bytes": nodes[0].bytes, "trash_bytes": trash.map { nodes[Int($0)].bytes } ?? 0, "generation": generation]) { a, _ in a }
    }

    private func bump(_ id: Int32, _ bytes: Int64, _ files: Int64) {
        var p = id
        while p >= 0 {
            nodes[Int(p)].bytes += bytes
            nodes[Int(p)].files += files
            p = nodes[Int(p)].parent
        }
    }

    /// 真的引擎会把子树抄到废纸篓下面；这里只把大小记过去，够界面用。
    func relocate(_ items: [[String: Any]]) -> [String: Any] {
        let under = home + "/.Trash/"
        for m in items {
            let from = m["from"] as? String, to = m["to"] as? String
            let given = (m["bytes"] as? NSNumber)?.int64Value ?? 0
            if let from, !from.hasPrefix(under), let n = nodes.first(where: { $0.path == from && !$0.flags.contains(.removed) }) {
                nodes[Int(n.id)].flags.insert(.removed)
                bump(n.parent, -n.bytes, -n.files)
                if to?.hasPrefix(under) == true, let t = trash { bump(t, n.bytes, n.files) }
            } else if let from, from.hasPrefix(under) {
                let n = to.flatMap { to in nodes.first { $0.path == to && $0.flags.contains(.removed) } }
                if let t = trash { bump(t, -min(nodes[Int(t)].bytes, n?.bytes ?? given), -(n?.files ?? 1)) }
                if let n {
                    nodes[Int(n.id)].flags.remove(.removed)
                    bump(n.parent, n.bytes, n.files)
                }
            }
        }
        generation += 1
        return state()
    }

    func evict(_ ids: [Int32]) -> [String: Any] {
        var removed: Int64 = 0
        for id in ids where valid(id) && !nodes[Int(id)].flags.contains(.dataless) {
            let b = nodes[Int(id)].bytes
            nodes[Int(id)].flags.insert(.dataless)
            nodes[Int(id)].bytes = 0
            var p = nodes[Int(id)].parent
            while p >= 0 {
                nodes[Int(p)].bytes -= b
                p = nodes[Int(p)].parent
            }
            removed += b
        }
        generation += 1
        return state(["evicted_bytes": removed])
    }

    // slice：和 index/slice.rs 同一个算法——按层选（浅层优先占行数），先序输出，兄弟从大到小

    func slice(_ req: [String: Any]) -> Result<IndexSlice, ToolEngineError> {
        let focus = Int32(truncatingIfNeeded: FakeToolEngine.u64(req["node"] ?? 0))
        guard valid(focus), !nodes[Int(focus)].flags.contains(.removed) else { return .failure(.slice(-3)) }
        let maxDepth = Int(FakeToolEngine.u64(req["depth"] ?? 4))
        let minFraction = (req["min_fraction"] as? NSNumber)?.doubleValue ?? 0.0012
        let maxChildren = Int(FakeToolEngine.u64(req["max_children"] ?? 300))
        let maxRows = Int(FakeToolEngine.u64(req["max_rows"] ?? 4000))
        let focusBytes = nodes[Int(focus)].bytes
        let threshold = Int64(Double(focusBytes) * minFraction)

        // 每个被展开的节点：保留的子项，以及合并掉的（个数、字节）
        var kept: [Int32: [Int32]] = [:]
        var restOf: [Int32: (count: Int, bytes: Int64)] = [:]
        var rows = 1
        var frontier: [Int32] = [focus]
        var level = 0
        while !frontier.isEmpty, level < maxDepth, rows < maxRows {
            var next: [Int32] = []
            for id in frontier {
                let n = nodes[Int(id)]
                guard n.kind.isContainer else { continue }
                let live = n.children.filter { !nodes[Int($0)].flags.contains(.removed) }
                var keep: [Int32] = []
                var restCount = 0
                var restBytes: Int64 = 0
                for c in live {
                    let cb = nodes[Int(c)].bytes
                    if keep.count < maxChildren, cb >= threshold, cb > 0, rows < maxRows {
                        keep.append(c)
                        rows += 1
                    } else {
                        restCount += 1
                        restBytes += cb
                    }
                }
                if restCount > 0, rows < maxRows {
                    restOf[id] = (restCount, restBytes)
                    rows += 1
                }
                kept[id] = keep
                next += keep
            }
            frontier = next
            level += 1
        }

        var out = IndexSlice()
        out.reserve(rows)
        var names = Data()
        func emitRow(id: Int32, parentRow: UInt32, depth: Int) {
            let n = nodes[Int(id)]
            let rowIndex = UInt32(out.count)
            let nameBytes = Data(n.name.utf8)
            out.ids.append(UInt32(id))
            out.parent.append(parentRow)
            out.bytes.append(UInt64(max(0, n.bytes)))
            out.files.append(UInt32(clamping: n.files))
            out.mtime.append(UInt32(clamping: n.mtime))
            out.nameOff.append(UInt32(names.count))
            out.nameLen.append(UInt16(clamping: nameBytes.count))
            out.rest.append(0)
            var f = UInt16(n.flags.rawValue & 0x3FFF)
            if FakePolicy.staticVerdict(n, home: home) { f |= 0x4000 }
            if depth == maxDepth, n.kind.isContainer, !n.children.isEmpty { f |= 0x8000 }
            out.flags.append(f)
            out.depth.append(UInt8(depth))
            out.kind.append(n.kind.rawValue)
            out.typeClass.append(n.typeClass)
            out.domType.append(n.domType)
            names.append(nameBytes)
            for c in kept[id] ?? [] { emitRow(id: c, parentRow: rowIndex, depth: depth + 1) }
            if let r = restOf[id] {
                let label = Data("其余 \(r.count) 项".utf8)
                out.ids.append(IndexSlice.restID)
                out.parent.append(rowIndex)
                out.bytes.append(UInt64(max(0, r.bytes)))
                out.files.append(0)
                out.mtime.append(0)
                out.nameOff.append(UInt32(names.count))
                out.nameLen.append(UInt16(clamping: label.count))
                out.rest.append(UInt32(r.count))
                out.flags.append(0)
                out.depth.append(UInt8(depth + 1))
                out.kind.append(NodeKind.rest.rawValue)
                out.typeClass.append(0)
                out.domType.append(0)
                names.append(label)
            }
        }
        emitRow(id: focus, parentRow: IndexSlice.noParent, depth: 0)
        out.names = names
        out.generation = generation
        out.focusBytes = UInt64(max(0, focusBytes))
        return .success(out)
    }

    // 重影文件的辅助

    /// 内容哈希（SHA-256 十六进制）。超过 256 MB 的文件只算头尾各 1 MiB 加长度（假引擎够用了）。
    static func hash(_ path: String, len: Int64) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var h = SHA256()
        h.update(data: withUnsafeBytes(of: len) { Data($0) })
        if len > 256 << 20 {
            if let head = try? fh.read(upToCount: 1 << 20) { h.update(data: head) }
            try? fh.seek(toOffset: UInt64(len - (1 << 20)))
            if let tail = try? fh.read(upToCount: 1 << 20) { h.update(data: tail) }
        } else {
            while let chunk = try? fh.read(upToCount: 1 << 20), !chunk.isEmpty { h.update(data: chunk) }
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 和 dupes.rs 的 pick_keeper 一样：下载、桌面、废纸篓、tmp 扣分；文稿、图片、音乐、影片加分；像副本的名字扣分；
    /// 路径浅的优先；修改时间早的优先；最后按路径字节序。
    static func pickKeeper(_ members: [Node], home: String) -> Node {
        func score(_ n: Node) -> Int {
            var s = 0
            let rel = n.path.hasPrefix(home + "/") ? String(n.path.dropFirst(home.count + 1)) : n.path
            let first = rel.split(separator: "/").first.map(String.init) ?? ""
            if ["Downloads", "Desktop", ".Trash", "tmp"].contains(first) || n.path.hasPrefix("/tmp/") { s -= 2 }
            if ["Documents", "Pictures", "Music", "Movies"].contains(first) { s += 2 }
            let stem = (n.name as NSString).deletingPathExtension
            if stem.hasSuffix(" copy") || stem.contains("副本") || stem.hasSuffix(" (1)") || stem.hasSuffix(" 2") { s -= 1 }
            return s
        }
        return members.min { a, b in
            let sa = score(a), sb = score(b)
            if sa != sb { return sa > sb }
            let da = a.path.split(separator: "/").count, db = b.path.split(separator: "/").count
            if da != db { return da < db }
            if a.mtime != b.mtime { return a.mtime < b.mtime }
            return Array(a.path.utf8).lexicographicallyPrecedes(Array(b.path.utf8))
        } ?? members[0]
    }
}

extension NodeFlags {
    /// 假引擎内部用：在受管资料库包里面（Rust 那边对应 MANAGED_LIBRARY 的整棵子树）。不会出现在引擎输出里。
    static let insideManaged = NodeFlags(rawValue: 1 << 20)
}

// MARK: - 类型表（kinds.rs 的 Swift 版，只给假引擎用）

enum FakeKinds {
    static let packageExts: Set<String> = [
        "app", "appex", "bundle", "framework", "plugin", "kext", "xpc", "photoslibrary", "photolibrary", "aplibrary",
        "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "rtfd", "pages", "numbers", "key",
        "sparsebundle", "xcarchive", "xcodeproj", "xcworkspace", "playground", "utm", "pvm", "vmwarevm", "lrlibrary",
        "lrdata", "cocatalog", "dsym", "prefpane", "qlgenerator", "mdimporter", "saver", "component", "vst", "vst3",
        "scptd",
    ]
    static let managedExts: Set<String> = ["photoslibrary", "photolibrary", "musiclibrary", "tvlibrary", "imovielibrary"]

    static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
    static func isPackage(_ name: String) -> Bool { packageExts.contains(ext(name)) }
    static func isManagedLibrary(_ name: String) -> Bool { managedExts.contains(ext(name)) }

    static func typeClass(_ name: String, isDir: Bool) -> UInt8 {
        let e = ext(name)
        if isDir {
            if ["node_modules", ".git", "target", "build", "DerivedData", ".venv", "venv", "Pods", ".gradle"].contains(name) {
                return TypeClass.dev.rawValue
            }
            if name == "Caches" || name == "Logs" { return TypeClass.cacheLog.rawValue }
            if e == "app" { return TypeClass.app.rawValue }
            if ["utm", "pvm", "vmwarevm"].contains(e) { return TypeClass.vm.rawValue }
            return TypeClass.other.rawValue
        }
        switch e {
        case "mp4", "mov", "m4v", "mkv", "avi", "webm", "mts", "braw", "r3d": return TypeClass.video.rawValue
        case "jpg", "jpeg", "heic", "png", "gif", "tif", "tiff", "webp", "cr2", "cr3", "nef", "arw", "raf", "dng", "orf", "rw2":
            return TypeClass.image.rawValue
        case "mp3", "m4a", "wav", "aif", "aiff", "flac": return TypeClass.audio.rawValue
        case "pdf", "doc", "docx", "pages", "key", "numbers", "xls", "xlsx", "ppt", "pptx", "txt", "md":
            return TypeClass.document.rawValue
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "dmg", "iso", "img", "xip", "pkg", "mpkg":
            return TypeClass.archive.rawValue
        case "vmdk", "vdi", "qcow2", "vhd", "vhdx", "hdd": return TypeClass.vm.rawValue
        default: return name == "Docker.raw" ? TypeClass.vm.rawValue : TypeClass.other.rawValue
        }
    }

    static func bulkyKind(_ name: String) -> String {
        let e = ext(name)
        switch e {
        case "mp4", "mov", "m4v", "mkv", "avi", "webm", "mts", "braw", "r3d": return "video"
        case "dmg", "pkg", "mpkg", "xip", "iso": return "installer"
        case "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst": return "archive"
        case "vmdk", "vdi", "qcow2", "vhd", "vhdx", "hdd", "img": return "vm"
        case "cr2", "cr3", "nef", "arw", "raf", "dng", "orf", "rw2": return "raw"
        case "mp3", "m4a", "wav", "aif", "aiff", "flac": return "audio"
        default: return name == "Docker.raw" ? "vm" : "other"
        }
    }

    /// 智能清理规则的根目录（打 SMART_ROOT）。
    static func smartRoots(_ home: String) -> Set<String> {
        [home + "/Library/Caches", home + "/Library/Logs", home + "/Library/Developer/Xcode/DerivedData", home + "/.Trash"]
    }
}

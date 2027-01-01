import CGleamCore
import Foundation

// MARK: - 引擎返回的数据

struct ScanItem: Decodable, Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    let group: String
    /// 占多大。清理时没删干净的话，会减去已经删掉的部分。
    var bytes: Int64
    /// 删掉它实际约能腾出多少，不大于 bytes：和别的文件共用空间（APFS 克隆、硬链接）的部分不算。
    var reclaimable: Int64
    /// 它还用着、但别的模型也在用的内容，不算在 bytes 里，删它时会留着。
    var sharedBytes: Int64
    let files: Int64
    var selected: Bool
    /// "running"：应用正在运行；"in_use"：模型正被某个程序使用。别的取值不认识就当没有，说明在 reason 里。
    let note: String?
    /// 引擎给的一句话：为什么不勾、为什么不能删、删了会怎样。
    var reason: String?
    /// 只能看，引擎一定会拒绝删除：不给勾选框，也永远勾不上。
    let viewOnly: Bool
    /// 应用缓存里混着下载来的 AI 模型：默认不勾，“全部选中”也不带上它，要自己点。
    let hasModels: Bool
    let modified: Int64?
    /// 扫描时看到的是哪一个东西。清理时原样带回去，引擎对不上就不删（见 core/src/seen.rs）；没有它也删不了。
    var seen: String?
    /// 只有清理之前再看一遍（Engine.look）时才有：和上次扫描时比，变了什么。
    let changed: String?
    /// 上次清理没有删完这一项（中途停止，或者里面有删不掉的）。界面自己标的，引擎的 JSON 里没有。
    var partial = false
    /// 和列表里别的几项互相共用着内容，一起删才腾得出来（见 SharedSet）。也是界面自己标的，只影响这一行怎么说。
    var tied = false
    var id: String { path }
    var isRunning: Bool { note == "running" }
    var inUse: Bool { note == "in_use" }

    /// 标记开头的设备号和 inode（`<设备>.<inode><类型>…`，十六进制）。
    var identity: FileIdentity? {
        guard let parts = seen?.split(separator: ".", maxSplits: 2), parts.count >= 2,
              let dev = UInt64(parts[0], radix: 16), let ino = UInt64(parts[1].dropLast(), radix: 16) else { return nil }
        return FileIdentity(dev: Int64(bitPattern: dev), ino: ino)
    }

    /// 实际能腾出的比占用少一成以上才值得单独写出来，差一点点的写了反而添乱。
    var sharesSpace: Bool { reclaimable < bytes - bytes / 10 }

    private enum CodingKeys: String, CodingKey {
        case path, name, group, bytes, reclaimable, sharedBytes, files, selected, note, reason, viewOnly, hasModels,
             modified, seen, changed
    }

    /// 界面自己造的样品（预热、测试），不是扫描结果。
    init(path: String, name: String, group: String, bytes: Int64, reclaimable: Int64? = nil, sharedBytes: Int64 = 0,
         files: Int64 = 1, selected: Bool = true, note: String? = nil, reason: String? = nil, viewOnly: Bool = false,
         hasModels: Bool = false, modified: Int64? = nil, seen: String? = nil, changed: String? = nil) {
        self.path = path
        self.name = name
        self.group = group
        self.bytes = bytes
        self.reclaimable = min(bytes, reclaimable ?? bytes)
        self.sharedBytes = sharedBytes
        self.files = files
        self.selected = selected && !viewOnly
        self.note = note
        self.reason = reason
        self.viewOnly = viewOnly
        self.hasModels = hasModels
        self.modified = modified
        self.seen = seen
        self.changed = changed
    }

    /// 后来才加的字段都可以没有。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        name = try c.decode(String.self, forKey: .name)
        group = try c.decode(String.self, forKey: .group)
        bytes = try c.decode(Int64.self, forKey: .bytes)
        reclaimable = min(bytes, try c.decodeIfPresent(Int64.self, forKey: .reclaimable) ?? bytes)
        sharedBytes = try c.decodeIfPresent(Int64.self, forKey: .sharedBytes) ?? 0
        files = try c.decodeIfPresent(Int64.self, forKey: .files) ?? 0
        viewOnly = try c.decodeIfPresent(Bool.self, forKey: .viewOnly) ?? false
        hasModels = try c.decodeIfPresent(Bool.self, forKey: .hasModels) ?? false
        selected = try c.decodeIfPresent(Bool.self, forKey: .selected) ?? false && !viewOnly
        note = try c.decodeIfPresent(String.self, forKey: .note)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        modified = try c.decodeIfPresent(Int64.self, forKey: .modified)
        seen = try c.decodeIfPresent(String.self, forKey: .seen)
        changed = try c.decodeIfPresent(String.self, forKey: .changed)
    }
}

/// 几项互相共用的内容（克隆、硬链接、几个模型共用的一份）：单删哪一项都腾不出，paths 全删掉才腾得出来。
struct SharedSet: Decodable, Equatable, Sendable {
    var paths: Set<String>
    /// 在各项的 reclaimable 之外还能多腾出多少。
    var reclaimable: Int64
    /// 其中没算进任何一项 bytes 的占用（几个模型共用的那份）。
    var bytes: Int64 = 0

    init(paths: Set<String>, reclaimable: Int64, bytes: Int64 = 0) {
        self.paths = paths
        self.reclaimable = reclaimable
        self.bytes = bytes
    }

    private enum CodingKeys: String, CodingKey { case paths, reclaimable, bytes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paths = try c.decode(Set<String>.self, forKey: .paths)
        reclaimable = try c.decode(Int64.self, forKey: .reclaimable)
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
    }
}

struct ScanCategory: Decodable, Sendable {
    let id: String
    let items: [ScanItem]
    let denied: Bool
    /// 各项实际能腾出的加起来（引擎算的，不含只能看的）。老引擎没有这个字段时是 nil。
    let reclaimable: Int64?
}

struct ScanReport: Decodable, Sendable {
    let categories: [ScanCategory]
    let totalBytes: Int64
    let totalFiles: Int64
    let elapsedMs: Int64
    let cancelled: Bool
    /// 这次扫到的项之间互相共用的内容。没有时引擎不发。
    let together: [SharedSet]?
}

struct CleanFailure: Decodable, Hashable, Sendable {
    let path: String
    let error: String
    /// 这一项里已经删掉了多少（占用），以及其中实际腾出了多少。
    let freed: Int64
    let reclaimed: Int64?
    /// 删掉了一部分的，剩下的现在的标记：接着清理时用它代替扫描时的。
    var seen: String?
}

struct CleanReport: Decodable, Sendable {
    /// 删掉的东西一共占多大。
    let freedBytes: Int64
    /// 实际腾出了多少，和扫描的 reclaimable 同一种口径。界面上的“腾出”都用它。
    let reclaimedBytes: Int64?
    let removed: [String]
    let failed: [CleanFailure]
    let cancelled: Bool

    var reclaimed: Int64 { reclaimedBytes ?? freedBytes }
}

enum EngineEvent: Sendable {
    /// reclaimable：到现在为止已经确定腾得出来的，和扫完的总数同一种口径。
    case progress(category: String, reclaimable: Int64, path: String)
    case categoryStarted(String)
    case categoryDone(ScanCategory)
    /// reclaimed：到现在为止实际腾出了多少。
    case cleanTick(reclaimed: Int64)
    case cleanProgress(path: String, ok: Bool, reclaimed: Int64)
    /// 不是引擎发的：调用出错时界面自己往事件流里放一个，让清理动画别再把卡片往光球里飞。
    case failed
    case other
}

enum EngineError: LocalizedError {
    case engine(String)
    var errorDescription: String? {
        switch self { case .engine(let m): return m }
    }
}

// MARK: - 调用 Rust

private let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}()

private let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.keyEncodingStrategy = .convertToSnakeCase
    return e
}()

/// 引擎的进度事件。按 "type" 分派，整条 JSON 只解析一遍。
/// 注意 "category" 在 progress 里是分类 id（字符串），在 category_done 里是整个分类（对象）。
private struct WireEvent: Decodable {
    let event: EngineEvent

    private enum Key: String, CodingKey {
        case type, category, bytes, reclaimable, path, id, freed, reclaimed, ok
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        func int(_ k: Key) throws -> Int64 { try c.decodeIfPresent(Int64.self, forKey: k) ?? 0 }
        func str(_ k: Key) throws -> String { try c.decodeIfPresent(String.self, forKey: k) ?? "" }
        func reclaimed() throws -> Int64 { try c.decodeIfPresent(Int64.self, forKey: .reclaimed) ?? int(.freed) }
        switch try c.decode(String.self, forKey: .type) {
        case "progress":
            event = .progress(category: try str(.category),
                              reclaimable: try c.decodeIfPresent(Int64.self, forKey: .reclaimable) ?? int(.bytes),
                              path: try str(.path))
        case "category_started":
            event = .categoryStarted(try str(.id))
        case "category_done":
            event = .categoryDone(try c.decode(ScanCategory.self, forKey: .category))
        case "clean_tick":
            event = .cleanTick(reclaimed: try reclaimed())
        case "clean_progress":
            event = .cleanProgress(path: try str(.path), ok: try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false,
                                   reclaimed: try reclaimed())
        default:
            event = .other
        }
    }
}

/// 在后台线程里调用一个阻塞的引擎函数，事件通过 onEvent 回传（任意线程）。
private func call<R: Decodable>(_ fn: @escaping CoreCall.WithEvents, input: Data, as: R.Type,
                                onEvent: @escaping @Sendable (EngineEvent) -> Void) async throws -> R {
    try await withCheckedThrowingContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            let out = CoreCall.run(input, fn) { json in
                onEvent((try? decoder.decode(WireEvent.self, from: json))?.event ?? .other)
            }
            cont.resume(with: Result {
                guard let out else { throw EngineError.engine("引擎没有返回结果") }
                if let error = CoreCall.errorMessage(out) { throw EngineError.engine(error) }
                return try decoder.decode(R.self, from: out)
            })
        }
    }
}

/// 发给引擎的请求。键名按蛇形命名编码（runningBundleIds → running_bundle_ids），为 nil 的字段不发。
private struct ScanRequest: Encodable {
    let op: UInt64
    let home: String?
    let runningBundleIds: [String]
    /// 分类的子项已经随 category_done 事件发过来了，最后的报告里不用再带一遍。
    var summaryOnly = true
    let includeVolumeTrash: Bool
    /// 只扫这些分类；nil 时扫全部垃圾分类。
    let categories: [String]?
    let includeAiModels: Bool
    /// 只重新看这几项：路径 → 上次给的标记。
    var only: [String: String]?
}

private struct CleanRequest: Encodable {
    let op: UInt64
    let home: String?
    let paths: [String]
    /// 和 paths 一一对应：扫描给的标记。
    let seen: [String?]
    let includeVolumeTrash: Bool
    /// 现在正在运行的应用。扫描之后才打开的，引擎不删它的缓存。
    let runningBundleIds: [String]
}

enum Engine {
    static var version: String { String(cString: gleam_version()) }

    /// 调试用：GLEAM_ENGINE_FAIL=scan / clean 时对应的调用直接报错，根本不进引擎（所以也不会删任何东西）。
    private static let failHook = ProcessInfo.processInfo.environment["GLEAM_ENGINE_FAIL"]

    /// 预留一个操作编号，传给下一次 scan / clean。要在主线程上、发起调用的那一刻同步取：
    /// 这样即使调用还没真正开始（比如还在等上一次调用返回）就按了停止，引擎也会让它一开始就是“已取消”。
    static func begin() -> UInt64 { gleam_begin() }

    static func scan(op: UInt64, runningBundleIDs: [String], home: String? = nil, includeVolumeTrash: Bool = false,
                     onEvent: @escaping @Sendable (EngineEvent) -> Void) async throws -> ScanReport {
        if failHook == "scan" { throw EngineError.engine("test：GLEAM_ENGINE_FAIL=scan") }
        let data = try encoder.encode(ScanRequest(op: op, home: home, runningBundleIds: runningBundleIDs,
                                                  includeVolumeTrash: includeVolumeTrash, categories: nil,
                                                  includeAiModels: false))
        return try await call(gleam_scan, input: data, as: ScanReport.self) { onEvent(DemoExtras.add(to: $0)) }
    }

    /// 只列本地 AI 模型，以及它们之间共用的内容。和扫垃圾分成两次调用：模型不是垃圾，扫垃圾不用等它。
    /// 出错或中途停下时返回 nil。
    static func scanModels(op: UInt64, home: String? = nil) async -> CategoryState? {
        guard failHook != "models", let data = try? encoder.encode(
            ScanRequest(op: op, home: home, runningBundleIds: [], includeVolumeTrash: false,
                        categories: [Catalog.models], includeAiModels: true)) else { return nil }
        let (events, sink) = AsyncStream.makeStream(of: EngineEvent.self)
        let report = try? await call(gleam_scan, input: data, as: ScanReport.self) { ev in
            if case .categoryDone = ev { sink.yield(DemoExtras.add(to: ev)) }
        }
        sink.finish()
        guard let report, !report.cancelled else { return nil }
        for await case let .categoryDone(c) in events where c.id == Catalog.models {
            // 不用 init(_ c:)：那个要在主线程查废纸篓的移动记录，模型和废纸篓无关
            return CategoryState(id: c.id, items: c.items, denied: c.denied, together: report.together ?? [])
        }
        return nil
    }

    /// 把列表里的这几项（路径 → 标记）再看一遍：现在多大、和上次说的比变了什么（ScanItem.changed）。
    /// 不在结果里的：没了、空了，或者不再属于能清理的。
    static func look(op: UInt64, at items: [String: String], categories: [String], runningBundleIDs: [String], home: String? = nil,
                     includeVolumeTrash: Bool = false) async throws -> [ScanItem] {
        if failHook == "look" { throw EngineError.engine("test：GLEAM_ENGINE_FAIL=look") }
        let data = try encoder.encode(ScanRequest(op: op, home: home, runningBundleIds: runningBundleIDs, summaryOnly: false,
                                                  includeVolumeTrash: includeVolumeTrash, categories: categories,
                                                  includeAiModels: false, only: items))
        let report = try await call(gleam_scan, input: data, as: ScanReport.self) { _ in }
        if report.cancelled { throw EngineError.engine("已停止") }
        return report.categories.flatMap(\.items) + DemoExtras.all.filter { items[$0.path] != nil }
    }

    /// targets：路径，和扫描给它的标记（ScanItem.seen）。标记对不上、没有标记的，引擎一律不删。
    static func clean(op: UInt64, targets: [(path: String, seen: String?)], runningBundleIDs: [String],
                      home: String? = nil, includeVolumeTrash: Bool = false,
                      onEvent: @escaping @Sendable (EngineEvent) -> Void) async throws -> CleanReport {
        if failHook == "clean" { throw EngineError.engine("test：GLEAM_ENGINE_FAIL=clean") }
        let data = try encoder.encode(CleanRequest(op: op, home: home, paths: targets.map(\.path), seen: targets.map(\.seen),
                                                   includeVolumeTrash: includeVolumeTrash, runningBundleIds: runningBundleIDs))
        return try await call(gleam_clean, input: data, as: CleanReport.self, onEvent: onEvent)
    }

    /// 停止所有正在进行的调用，以及已经用 begin() 预留了编号、还没开始的调用。之后新发起的调用不受影响。
    static func cancel() { gleam_cancel() }
}

/// 假家目录里的附加清单（make-demo-home.sh --temp-cache 写的 .gleam-demo-items.json），只给测试和截图用。
///
/// 临时缓存只在真实的家目录里扫，拖放副本要放够一天，假家目录里都造不出真的；这份清单把它们的样子加进扫描结果。
/// 只认假家目录里的文件。加进来的只是界面上的一行：真去清理时，引擎照样逐条核对路径，这些都会被拒绝。
enum DemoExtras {
    static let file = ".gleam-demo-items.json"

    private static let items: [String: [ScanItem]] = {
        guard let home = FakeHome.path, FakeHome.isFake(home),
              let data = FileManager.default.contents(atPath: home + "/" + file) else { return [:] }
        return (try? decoder.decode([String: [ScanItem]].self, from: data)) ?? [:]
    }()

    static var all: [ScanItem] { items.values.flatMap { $0 } }

    static func add(to event: EngineEvent) -> EngineEvent {
        guard case let .categoryDone(c) = event, let extra = items[c.id] else { return event }
        let all = (c.items + extra).sorted { $0.bytes > $1.bytes }
        return .categoryDone(ScanCategory(id: c.id, items: all, denied: c.denied,
                                          reclaimable: all.reduce(0) { $0 + ($1.viewOnly ? 0 : $1.reclaimable) }))
    }
}

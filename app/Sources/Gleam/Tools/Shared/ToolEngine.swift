import CGleamCore
import Darwin
import Foundation

// 工具模块调用 Rust（gleam_tools.h）的唯一入口，以及开发用的假引擎开关。

// MARK: - 运行环境

/// 工具页的运行环境。进程启动后就定下来，不会变。
enum ToolEnv {
    /// GLEAM_HOME 指向一个假家目录时，它的规范路径（realpath）；否则 nil。
    /// 比 CleanerModel.isFakeHome 更严：不是根目录、不是真实家目录、不是它的上级目录，也不能在真实家目录里面
    /// （否则 GLEAM_HOME=~/Documents 会让假废纸篓、假核对和自动演示去动真实的文稿）。
    static let fakeHome: String? = {
        guard let raw = ProcessInfo.processInfo.environment["GLEAM_HOME"], !raw.isEmpty else { return nil }
        let fake = canonical(raw)
        let real = realHome
        func inside(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") }
        guard fake != "/", !inside(real, fake), !inside(fake, real) else { return nil }
        return fake
    }()

    static var isFakeHome: Bool { fakeHome != nil }

    /// 设了 GLEAM_HOME，却不能当假家目录用（在真实家目录里面，或是它的上级）时，这个目录的规范路径。
    /// 这时工具页只看它、什么都不移：既不能把真实文件当演示数据挪动，也不能悄悄换成真实家目录去扫。
    static let viewOnlyHome: String? = {
        guard fakeHome == nil, let raw = ProcessInfo.processInfo.environment["GLEAM_HOME"], !raw.isEmpty else { return nil }
        let p = canonical(raw)
        return p == realHome ? nil : p
    }()

    /// 当前用户真实的家目录（规范路径），不受 HOME 环境变量影响。
    static let realHome: String = {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return canonical(String(cString: dir)) }
        return canonical(NSHomeDirectory())
    }()

    /// 工具页操作的家目录：设了 GLEAM_HOME 就是它（假家目录，或者只看不动），否则是真实家目录。
    static var home: String { fakeHome ?? viewOnlyHome ?? realHome }

    /// 用假引擎：只有同时设了 GLEAM_TOOLS_ENGINE=fake 并且 GLEAM_HOME 是假家目录时才用。
    /// 假引擎会核对并移动文件（核对规则是简化版），绝不能对着真实家目录跑。
    static let usesFakeEngine: Bool = {
        ProcessInfo.processInfo.environment["GLEAM_TOOLS_ENGINE"] == "fake" && fakeHome != nil
    }()

    /// 应用列表的目录。GLEAM_APPS_DIR 只在假家目录模式下生效，默认 `$GLEAM_HOME/Applications`。
    static var appRoots: [String] {
        if let fake = fakeHome {
            if let dir = ProcessInfo.processInfo.environment["GLEAM_APPS_DIR"], !dir.isEmpty { return [canonical(dir)] }
            return [fake + "/Applications"]
        }
        return ["/Applications", realHome + "/Applications"]
    }

    /// realpath；路径不存在时退回到标准化后的写法。注意 `resolvingSymlinksInPath` 会把 /private/tmp 写成 /tmp，这里不用它。
    static func canonical(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(r) }
        return String(cString: r)
    }

    /// 用 `~` 缩写家目录（假家目录模式下缩写的是假家目录）。
    static func abbreviate(_ path: String) -> String {
        let h = home
        if path == h { return "~" }
        if path.hasPrefix(h + "/") { return "~" + path.dropFirst(h.count) }
        let real = realHome
        if path.hasPrefix(real + "/") { return "~" + path.dropFirst(real.count) }
        return path
    }

    /// 这一项在哪个文件夹里。直接放在家目录里的写「个人文件夹」：单独一个 ~ 看着像一道横线，旁白也念不出来。
    static func folder(of path: String) -> String {
        let up = abbreviate((path as NSString).deletingLastPathComponent)
        return up == "~" ? "个人文件夹" : up
    }
}

// MARK: - JSON

enum ToolJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()
}

/// 引擎发来的一条事件：`type` 字段和整条原始 JSON。各模块按 type 自己解码（在后台线程里）。
struct ToolEvent: Sendable {
    let type: String
    let data: Data

    func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try ToolJSON.decoder.decode(T.self, from: data)
    }

    /// 只读 type 字段：不完整解码整条 JSON。
    static func make(_ data: Data) -> ToolEvent {
        struct TypeOnly: Decodable { var type: String }
        let type = (try? ToolJSON.decoder.decode(TypeOnly.self, from: data))?.type ?? ""
        return ToolEvent(type: type, data: data)
    }
}

typealias ToolEventHandler = @Sendable (ToolEvent) -> Void

enum ToolEngineError: LocalizedError, Equatable {
    /// 引擎返回 {"error": …}
    case engine(String)
    /// gleam_index_slice 的返回码：-1 JSON 错，-2 句柄不存在，-3 节点不存在，-4 内部错误
    case slice(Int32)
    case noResult

    var errorDescription: String? {
        switch self {
        case .engine(let m): return m
        case .slice(let c):
            switch c {
            case -2: return "空间数据已经释放，请重新扫描"
            case -3: return "这个文件夹已经不在了"
            default: return "读取空间数据失败（\(c)）"
            }
        case .noResult: return "引擎没有返回结果"
        }
    }
}

// MARK: - 后端

/// 一次阻塞的 C 调用（不含 slice）。
enum ToolCall: String, Sendable, CaseIterable {
    case indexBuild = "index_build"
    case indexQuery = "index_query"
    case measure
    case trashCheck = "trash_check"
    case procs
    case dupes
    case leftovers = "app_leftovers"
    case orphans
}

/// 引擎后端：真的 Rust 引擎，或者开发用的 FakeToolEngine。所有方法都是阻塞的，只在后台线程调用。
protocol ToolBackend: Sendable {
    /// 返回引擎输出的 JSON（可能是 {"error": …}）。
    func call(_ fn: ToolCall, _ input: Data, _ onEvent: ToolEventHandler?) -> Data?
    func slice(_ input: Data) -> Result<IndexSlice, ToolEngineError>
    func free(_ handle: UInt64)
    func jobBegin() -> UInt64
    func jobCancel(_ job: UInt64)
}

/// 真的 Rust 引擎。
struct RustToolBackend: ToolBackend {
    func call(_ fn: ToolCall, _ input: Data, _ onEvent: ToolEventHandler?) -> Data? {
        let emit: CoreCall.OnEvent? = onEvent.map { handler in { @Sendable json in handler(ToolEvent.make(json)) } }
        switch fn {
        case .indexQuery: return CoreCall.run(input, gleam_index_query)
        case .trashCheck: return CoreCall.run(input, gleam_trash_check)
        case .procs: return CoreCall.run(input, gleam_procs)
        case .indexBuild: return CoreCall.run(input, gleam_index_build, onEvent: emit)
        case .measure: return CoreCall.run(input, gleam_measure, onEvent: emit)
        case .dupes: return CoreCall.run(input, gleam_dupes, onEvent: emit)
        case .leftovers: return CoreCall.run(input, gleam_app_leftovers, onEvent: emit)
        case .orphans: return CoreCall.run(input, gleam_orphans, onEvent: emit)
        }
    }

    func slice(_ input: Data) -> Result<IndexSlice, ToolEngineError> {
        var s = gleam_slice()
        let json = String(decoding: input, as: UTF8.self)
        let rc = json.withCString { gleam_index_slice($0, &s) }
        guard rc == 0 else { return .failure(.slice(rc)) }
        defer { gleam_slice_free(&s) }
        var out = IndexSlice()
        let n = Int(s.count)
        out.reserve(n)
        if let rows = s.rows, n > 0 {
            for r in UnsafeBufferPointer(start: rows, count: n) {
                out.ids.append(r.id)
                out.parent.append(r.parent)
                out.bytes.append(r.bytes)
                out.files.append(r.files)
                out.mtime.append(r.mtime)
                out.nameOff.append(r.name_off)
                out.rest.append(r.rest)
                out.nameLen.append(r.name_len)
                out.flags.append(r.flags)
                out.depth.append(r.depth)
                out.kind.append(r.kind)
                out.typeClass.append(r.type_class)
                out.domType.append(r.dom_type)
            }
        }
        if let names = s.names, s.names_len > 0 { out.names = Data(bytes: names, count: Int(s.names_len)) }
        out.generation = s.generation
        out.focusBytes = s.focus_bytes
        return .success(out)
    }

    func free(_ handle: UInt64) { gleam_index_free(handle) }
    func jobBegin() -> UInt64 { gleam_job_begin() }
    func jobCancel(_ job: UInt64) { gleam_job_cancel(job) }
}

// MARK: - 取消

/// 工具模块的取消编号（与智能清理的 gleam_begin / gleam_cancel 完全独立）。
enum Job {
    /// 预留一个编号，放进请求的 "job" 字段。必须在发起调用的线程上同步调用：这样调用真正开始之前按下的停止也会生效。
    static func begin() -> UInt64 { ToolEngine.backend.jobBegin() }
    /// 取消这一个编号；在调用开始之前调用也有效。
    static func cancel(_ id: UInt64) { ToolEngine.backend.jobCancel(id) }
}

// MARK: - 入口

/// 所有方法都在后台线程上调用引擎、在后台线程上解码，主线程只等结果。
enum ToolEngine {
    static let backend: ToolBackend = ToolEnv.usesFakeEngine ? FakeToolEngine.shared : RustToolBackend()
    static var isFake: Bool { ToolEnv.usesFakeEngine }

    private static let queue = DispatchQueue(label: "dev.gleam.tools.engine", qos: .userInitiated, attributes: .concurrent)

    /// 通用调用：编码请求、调引擎、检查 {"error"}、解码结果。
    static func run<Req: Encodable, Res: Decodable>(_ fn: ToolCall, _ req: Req, as: Res.Type = Res.self,
                                                    onEvent: ToolEventHandler? = nil) async throws -> Res {
        let input = try ToolJSON.encoder.encode(req)
        let backend = backend
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                let start = DispatchTime.now().uptimeNanoseconds
                guard let out = backend.call(fn, input, onEvent) else {
                    cont.resume(throwing: ToolEngineError.noResult)
                    return
                }
                FrameMonitor.note(String(format: "tools %@ main=%@ ms=%.1f bytes=%d", fn.rawValue,
                                         Thread.isMainThread ? "true" : "false",
                                         Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, out.count))
                cont.resume(with: Result { try Self.decode(out) })
            }
        }
    }

    /// 引擎的输出：是 {"error": …} 就抛出来，否则解码。
    static func decode<Res: Decodable>(_ out: Data) throws -> Res {
        if let err = CoreCall.errorMessage(out) { throw ToolEngineError.engine(err) }
        return try ToolJSON.decoder.decode(Res.self, from: out)
    }

    // 空间树

    static func indexBuild(_ req: IndexBuildRequest, onEvent: ToolEventHandler?) async throws -> IndexBuildResult {
        try await run(.indexBuild, req, onEvent: onEvent)
    }

    static func indexQuery<T: Decodable>(_ q: IndexQuery, as: T.Type = T.self) async throws -> T {
        try await run(.indexQuery, q)
    }

    static func info(_ handle: UInt64, _ ids: [UInt32]) async throws -> [NodeInfo] {
        try await indexQuery(.info(handle, ids), as: InfoResult.self).items
    }

    static func paths(_ handle: UInt64, _ ids: [UInt32]) async throws -> [String] {
        try await indexQuery(.paths(handle, ids), as: PathsResult.self).paths
    }

    static func find(_ handle: UInt64, _ text: String, limit: Int = 50) async throws -> [FindHit] {
        try await indexQuery(.find(handle, text, limit: limit), as: [FindHit].self)
    }

    static func peek(_ handle: UInt64, _ id: UInt32, limit: Int = 500) async throws -> PeekResult {
        try await indexQuery(.peek(handle, id, limit: limit), as: PeekResult.self)
    }

    static func files(_ q: IndexQuery) async throws -> FilesResult {
        try await indexQuery(q, as: FilesResult.self)
    }

    static func stats(_ handle: UInt64) async throws -> StatsResult {
        try await indexQuery(.stats(handle), as: StatsResult.self)
    }

    /// 同步取 slice 并立刻拷成 SoA、释放 Rust 那份。整个过程在后台线程。
    static func indexSlice(_ req: SliceRequest) async throws -> IndexSlice {
        let input = try ToolJSON.encoder.encode(req)
        let backend = backend
        return try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: backend.slice(input)) }
        }
    }

    /// 只在后台线程上调；SpaceIndex 的 deinit 会自动调它。
    static func indexFree(_ handle: UInt64) {
        let backend = backend
        queue.async { backend.free(handle) }
    }

    // 其他

    /// reclaim 为 true 时，结果里另带「移走并清倒后实际能腾出多少」（考虑克隆和硬链接）。
    /// 给了 since（unix 纳秒）时，每一项带上那之后改过的条目数。
    /// trashed：已经在废纸篓里、会一起被清倒的，和它们共用的数据也算腾得出来。
    static func measure(paths: [String], job: UInt64, reclaim: Bool = false, since: Int64? = nil, trashed: [String] = [],
                        onEvent: ToolEventHandler? = nil) async throws -> MeasureResult {
        try await run(.measure, MeasureRequest(paths: paths, job: job, reclaim: reclaim ? true : nil, since: since,
                                                trashed: trashed.isEmpty ? nil : trashed), onEvent: onEvent)
    }

    static func trashCheck(_ req: TrashCheckRequest) async throws -> TrashCheckResult {
        try await run(.trashCheck, req)
    }

    /// 可执行文件在这些包里的进程（包括后台助手）。
    /// 为什么不能加入移走篮：只按路径判断，不碰文件系统，主线程上也能调用。能移、或者问不出来时是 nil。
    static func refusal(_ path: String) -> String? {
        if ToolEnv.usesFakeEngine {
            return FakePolicy.pathRefusal(path, home: ToolEnv.home, purpose: "files", appRoots: []).map { FakePolicy.reasons[$0] ?? $0 }
        }
        struct Reply: Decodable { var reason: String? }
        guard let input = try? ToolJSON.encoder.encode(["home": ToolEnv.home, "path": path]),
              let out = CoreCall.run(input, gleam_refusal) else { return nil }
        return (try? ToolJSON.decoder.decode(Reply.self, from: out))?.reason
    }

    static func procs(under bundles: [String]) async throws -> [ProcInfo] {
        try await run(.procs, ["under": bundles], as: ProcsResult.self).procs
    }

    /// 打开着这些文件的进程。
    static func procs(open files: [String]) async throws -> [ProcInfo] {
        try await run(.procs, ["open": files], as: ProcsResult.self).procs
    }

    static func dupes(_ req: DupesRequest, onEvent: ToolEventHandler?) async throws -> DupesResult {
        try await run(.dupes, req, onEvent: onEvent)
    }

    static func leftovers(_ req: LeftoversRequest, onEvent: ToolEventHandler? = nil) async throws -> LeftoversResult {
        try await run(.leftovers, req, onEvent: onEvent)
    }

    static func orphans(_ req: OrphansRequest, onEvent: ToolEventHandler? = nil) async throws -> OrphansResult {
        try await run(.orphans, req, onEvent: onEvent)
    }
}

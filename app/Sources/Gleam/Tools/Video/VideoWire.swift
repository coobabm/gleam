import CGleamCore
import Foundation

// 视频工程调用 Rust（gleam_video.h）的入口和 JSON 结构。
//
// 扫描结果解得很宽松：少了字段、多了字段、不认识的代码、个别坏掉的条目，都不影响其余的。
// 核对结果相反：路径、身份、分组、提醒缺了哪一个，这一条就当没有回答，闸门会按「不能移」处理（见 VideoGate）。
//
// 这几个函数不经过 ToolBackend：假引擎里没有视频工程，界面和测试用的始终是真的引擎。

/// 缺了、是 null、类型不对，都取默认值。
@propertyWrapper
struct Soft<T: Decodable & LenientDefault & Sendable>: Decodable, Sendable {
    var wrappedValue: T
    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        wrappedValue = (try? decoder.singleValueContainer().decode(T.self)) ?? T.lenientDefault
    }
}

/// 可有可无的字段：类型不对也当没有。
@propertyWrapper
struct Maybe<T: Decodable & Sendable>: Decodable, Sendable {
    var wrappedValue: T?
    init(wrappedValue: T?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try? decoder.singleValueContainer().decode(T.self) }
}

/// 数组里解不出来的条目跳过，其余照收。
@propertyWrapper
struct SoftList<T: Decodable & Sendable>: Decodable, Sendable {
    var wrappedValue: [T]
    init(wrappedValue: [T]) { self.wrappedValue = wrappedValue }

    private struct Slot: Decodable {
        var value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let slots = try? decoder.singleValueContainer().decode([Slot].self)
        wrappedValue = (slots ?? []).compactMap(\.value)
    }
}

extension KeyedDecodingContainer {
    func decode<T>(_ type: Soft<T>.Type, forKey key: Key) throws -> Soft<T> {
        (try? decodeIfPresent(type, forKey: key)) ?? Soft(wrappedValue: T.lenientDefault)
    }

    func decode<T>(_ type: Maybe<T>.Type, forKey key: Key) throws -> Maybe<T> {
        (try? decodeIfPresent(type, forKey: key)) ?? Maybe(wrappedValue: nil)
    }

    func decode<T>(_ type: SoftList<T>.Type, forKey key: Key) throws -> SoftList<T> {
        (try? decodeIfPresent(type, forKey: key)) ?? SoftList(wrappedValue: [])
    }
}

extension Double: LenientDefault { static var lenientDefault: Double { 0 } }

enum VideoWire {
    // MARK: 扫描

    struct Scan: Decodable, Sendable {
        @SoftList var projects: [Project]
        @SoftList var roots: [Root]
        @Soft var bytes: Int64
        @Soft var selectedBytes: Int64
        @Soft var selectedReclaimable: Int64
        @Soft var elapsedMs: Int64
        @Soft var cancelled: Bool
    }

    struct Root: Decodable, Sendable, Hashable {
        var path: String
        /// ok / missing / denied / refused
        @Soft var state: String

        static func == (a: Root, b: Root) -> Bool { a.path == b.path && a.state == b.state }
        func hash(into h: inout Hasher) { h.combine(path); h.combine(state) }
    }

    struct Project: Decodable, Sendable {
        var path: String
        @Soft var name: String
        @Soft var kind: String
        @Soft var bytes: Int64
        @Soft var files: Int64
        @Soft var lastActive: Int64
        @Soft var active: Bool
        @Soft var inUse: Bool
        @Soft var usedBy: [String]
        @Maybe var git: Git?
        @Soft var editorFiles: Int64
        @Soft var denied: Int64
        @SoftList var episodes: [Episode]
        @SoftList var groups: [Group]
    }

    struct Git: Decodable, Sendable {
        @Maybe var path: String?
        /// nil：没查出来。
        @Maybe var dirty: Int?
        @Maybe var unpushed: Int?
        @Maybe var remote: Bool?
        @Soft var nested: [String]
        // 下面四个只有核对整个文件夹时才有；nil 都是没查出来
        /// 要移的文件夹里有没有东西在这个仓库里。
        @Maybe var tracked: Bool?
        /// 里面有几样被忽略、仓库里没有的。
        @Maybe var ignored: Int?
        @Soft var ignoredSome: [String]
        /// 会跟着一起移走的 stash。
        @Maybe var stashes: Int?
    }

    struct Episode: Decodable, Sendable {
        var name: String
        @Soft var id: String
        @Maybe var path: String?
        @Soft var bytes: Int64
        @Soft var lastActive: Int64
        @Soft var active: Bool
        @Soft var inUse: Bool
        @Maybe var finished: String?
    }

    struct Group: Decodable, Sendable {
        var id: String
        @SoftList var items: [Item]
    }

    struct Item: Decodable, Sendable {
        var path: String
        @Soft var name: String
        @Maybe var episode: String?
        @Soft var bytes: Int64
        /// 没给就当作和占用一样。
        @Maybe var reclaimable: Int64?
        @Soft var files: Int64
        @Soft var mtime: Int64
        @Soft var selected: Bool
        @Soft var reason: String
        @Soft var isDir: Bool
        @Soft var dev: Int64
        @Soft var ino: UInt64
        @Maybe var meta: Meta?
    }

    struct Meta: Decodable, Sendable {
        @Maybe var kind: String?
        @Maybe var count: Int?
        @Maybe var first: String?
        @Maybe var last: String?
        @Maybe var finished: String?
        @Maybe var set: String?
        @Maybe var setName: String?
        @Maybe var suggest: String?
        @Maybe var sameAs: String?
        @Maybe var seconds: Double?
        @Maybe var width: Int?
        @Maybe var height: Int?
        @Soft var newest: Bool
        @Maybe var differs: String?
        @Soft var holds: [String]
        @Maybe var install: String?
        @Maybe var lock: String?
        @Soft var linkedBy: [String]
        @Soft var contains: [String]
        @Soft var usedIn: [String]
        @Soft var estimate: Bool
    }

    // MARK: 核对

    struct Check: Decodable, Sendable {
        @SoftList var ok: [OK]
        @SoftList var refused: [Refused]
        @Soft var nested: [String]
        @Soft var elapsedMs: Int64
    }

    /// 前六个字段一个都不能少：少了就解不出来，这条路径等于没有回答。
    struct OK: Decodable, Sendable {
        var path: String
        var group: String
        var isDir: Bool
        var dev: Int64
        var ino: UInt64
        var warn: [String]
        @Soft var project: String
        @Soft var bytes: Int64
        @Soft var reclaimable: Int64
        @Soft var refs: [String]
        /// refs 按提醒的代码分开。
        @Maybe var refsBy: [String: [String]]?
        /// 只在 iCloud 上、没查的脚本和说明一共几个（refs 里只举几个）。
        @Maybe var cloudCount: Int?
        /// 说明里要留着它、或者要留着里面某样东西的原话。
        @SoftList var notes: [Note]
        @Maybe var reason: String?
        @SoftList var git: [Git]
    }

    struct Note: Decodable, Sendable, Hashable {
        var file: String
        var line: String
    }

    struct Refused: Decodable, Sendable {
        var path: String
        @Soft var code: String
        @Soft var reason: String
        @Soft var refs: [String]
    }

    // MARK: 事件

    struct Found: Decodable, Sendable {
        @Soft var count: Int
        @SoftList var names: [String]
    }

    /// 正在给哪个工程的哪支片子取画面。
    struct Looking: Decodable, Sendable {
        @Soft var name: String
        @Soft var film: String
    }

    struct Progress: Decodable, Sendable {
        @Soft var done: Int
        @Soft var total: Int
        @Maybe var name: String?
        /// 引擎以后要是在进度里带上这个工程的大小，扫描时就能边扫边加（现在没有）。
        @Maybe var bytes: Int64?
    }
}

/// 要核对的一项：扫描时看到的样子一起交给引擎，对不上就拒绝。
struct VideoExpect: Sendable, Hashable {
    var path: String
    var dev: Int64
    var ino: UInt64
    var files: Int64
    var mtime: Int64
}

enum VideoEngine {
    private static let queue = DispatchQueue(label: "dev.gleam.tools.video", qos: .userInitiated, attributes: .concurrent)

    /// 取消编号。直接问真引擎要：假引擎模式下 Job.begin() 给的是假编号。
    static func beginJob() -> UInt64 { gleam_job_begin() }
    static func cancel(_ job: UInt64) { gleam_job_cancel(job) }

    /// 扫描。projects 不为空时只重扫这几个工程。
    static func scan(home: String, projects: [String]? = nil, job: UInt64,
                     onEvent: @escaping ToolEventHandler) async throws -> VideoWire.Scan {
        var opts: [String: Any] = ["home": home, "job": job]
        if let projects { opts["projects"] = projects }
        let input = try JSONSerialization.data(withJSONObject: opts)
        return try await call("video_scan") {
            CoreCall.run(input, gleam_video_scan) { onEvent(ToolEvent.make($0)) }
        }
    }

    /// 移走之前的核对。用 JSONSerialization 拼请求：expect 的键是路径，不能被改成 snake_case。
    static func check(_ items: [VideoExpect], home: String, job: UInt64) async throws -> VideoWire.Check {
        var expect: [String: Any] = [:]
        for i in items { expect[i.path] = ["dev": i.dev, "ino": i.ino, "files": i.files, "mtime": i.mtime] as [String: Any] }
        let req: [String: Any] = ["home": home, "job": job, "paths": items.map(\.path), "expect": expect]
        let input = try JSONSerialization.data(withJSONObject: req)
        return try await call("video_check") { CoreCall.run(input, gleam_video_check) }
    }

    private static func call<R: Decodable & Sendable>(_ name: String, _ run: @escaping @Sendable () -> Data?) async throws -> R {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                let start = DispatchTime.now().uptimeNanoseconds
                guard let out = run() else {
                    cont.resume(throwing: ToolEngineError.noResult)
                    return
                }
                FrameMonitor.note(String(format: "tools %@ main=%@ ms=%.1f bytes=%d", name, Thread.isMainThread ? "true" : "false",
                                         Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, out.count))
                cont.resume(with: Result { try ToolEngine.decode(out) })
            }
        }
    }
}


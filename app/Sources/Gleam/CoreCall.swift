import CGleamCore
import Foundation

/// 调用 Rust 引擎的 C 函数。清理、工具页、视频工程都走这里：字符串怎么交过去、结果怎么收回来释放、
/// 事件回调怎么接，只写这一份。两个函数都是阻塞的，只在后台线程上调用。
enum CoreCall {
    /// 给一段 JSON，返回一段 JSON 的函数。
    typealias Plain = (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    /// 同上，另外边跑边发事件。
    typealias WithEvents = (UnsafePointer<CChar>?, gleam_event_cb?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    /// 收到一条事件：原始 JSON，在哪个线程上不一定。
    typealias OnEvent = @Sendable (Data) -> Void

    static func run(_ input: Data, _ fn: Plain) -> Data? {
        take(String(decoding: input, as: UTF8.self).withCString { fn($0) })
    }

    /// 引擎保证调用返回之后不会再有回调（见 gleam_core.h），所以返回后马上释放回调盒子是安全的。
    static func run(_ input: Data, _ fn: WithEvents, onEvent: OnEvent?) -> Data? {
        guard let onEvent else { return run(input) { fn($0, nil, nil) } }
        let box = Unmanaged.passRetained(Box(onEvent))
        defer { box.release() }
        return run(input) { ptr in
            fn(ptr, { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().handler(Data(bytes: json, count: strlen(json)))
            }, box.toOpaque())
        }
    }

    /// 输出是不是 {"error": "..."}。先看开头 64 个字节里有没有 "error" 键，免得为了查错把大结果多解析一遍。
    static func errorMessage(_ out: Data) -> String? {
        struct Err: Decodable { var error: String }
        guard out.first == UInt8(ascii: "{"), out.prefix(64).range(of: Data("\"error\"".utf8)) != nil else { return nil }
        return (try? JSONDecoder().decode(Err.self, from: out))?.error
    }

    /// 把引擎给的字符串拷出来，原来那份还给它释放。
    private static func take(_ raw: UnsafeMutablePointer<CChar>?) -> Data? {
        guard let raw else { return nil }
        defer { gleam_string_free(raw) }
        return Data(bytes: raw, count: strlen(raw))
    }

    private final class Box: @unchecked Sendable {
        let handler: OnEvent
        init(_ handler: @escaping OnEvent) { self.handler = handler }
    }
}

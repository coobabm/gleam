import Darwin
import Foundation

// Gleam 停用过哪些启动项。它就是撤销的依据：
// 改动之前先写进去，写不进去就不改；重新启用之后删掉对应的一条。
//
// 文件：`<家目录>/Library/Application Support/dev.gleam.Gleam/startup-journal.json`（假家目录模式下，家目录是 GLEAM_HOME）。
// 每次整份重写（写到临时文件再换上），最多几十条。

struct StartupRecord: Codable, Sendable, Hashable, Identifiable {
    var label: String
    var plist: String
    var scope: LaunchItem.Scope
    /// 停用之前它是不是加载着：恢复时要不要马上重新加载。
    var wasLoaded: Bool
    /// 停用之前 launchd 里是不是已经有「停用」的覆盖项。
    var wasDisabled: Bool
    /// unix 秒
    var at: Double

    var id: String { plist }
}

actor StartupJournal {
    static let shared = StartupJournal(url: URL(fileURLWithPath: ToolEnv.home)
        .appendingPathComponent("Library/Application Support/dev.gleam.Gleam/startup-journal.json"))

    let url: URL
    private var cache: [StartupRecord]?

    init(url: URL) { self.url = url }

    /// 全部记录，旧的在前。文件坏了就当作没有，原文件改名留着，不覆盖。
    func records() -> [StartupRecord] {
        if let cache { return cache }
        var out: [StartupRecord] = []
        if let data = try? Data(contentsOf: url) {
            if let r = try? ToolJSON.decoder.decode([StartupRecord].self, from: data) {
                out = r
            } else {
                let aside = url.deletingPathExtension().appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.moveItem(at: url, to: aside)
            }
        }
        cache = out
        return out
    }

    /// 停用之前调用。抛错就不要改动。同一个 plist 已经有记录时保留最早的那一条：那才是最初的状态。
    func add(_ r: StartupRecord) throws {
        var all = records()
        guard !all.contains(where: { $0.plist == r.plist && $0.label == r.label }) else { return }
        all.append(r)
        try save(all)
    }

    /// 重新启用之后（或者停用没成功）调用。
    func remove(plist: String, label: String) {
        let all = records()
        let left = all.filter { !($0.plist == plist && $0.label == label) }
        if left.count != all.count { try? save(left) }
    }

    func record(plist: String, label: String) -> StartupRecord? {
        records().first { $0.plist == plist && $0.label == label }
    }

    private func save(_ all: [StartupRecord]) throws {
        guard ToolEnv.viewOnlyHome == nil else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ToolJSON.encoder.encode(all).write(to: url, options: .atomic)
        cache = all
    }
}

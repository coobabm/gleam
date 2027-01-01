import AppKit
import Darwin
import Foundation

// 同一个应用（按 bundle id）现在还在哪些地方：卸载前看「数据还有没有别的副本在用」、访达里移走之后看「它是不是又回来了」、
// 下载角落看「应用程序里是不是已经装了一份」，都问这里。只读；可以在后台线程调用。
//
// 真实家目录靠 LaunchServices 的登记（一次约 0.1 毫秒，外接盘、下载文件夹里打开过的都在里面），不去翻个人文件夹，
// 免得系统弹「想访问下载文件夹」。假家目录里的应用 LaunchServices 不认得，就直接看几个假目录。

enum AppCopies {
    /// 每个 id（小写）现在存在的位置。废纸篓、备份、打开着的磁盘映像里的不算。
    static func find(_ ids: [String]) -> [String: [String]] {
        let ids = Array(Set(ids.filter { !$0.isEmpty }.map { $0.lowercased() }))
        guard !ids.isEmpty else { return [:] }
        if ToolEnv.isFakeHome {
            let wanted = Set(ids)
            return Dictionary(grouping: fakePlaces().filter { wanted.contains($0.id) }, by: \.id).mapValues { $0.map(\.path) }
        }
        let found = parallelMap(ids) { id in
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).map { ToolEnv.canonical($0.path) }.filter(counts)
        }
        return Dictionary(uniqueKeysWithValues: zip(ids, found).filter { !$0.1.isEmpty })
    }

    static func find(_ id: String) -> Set<String> { Set(find([id])[id.lowercased()] ?? []) }

    /// 不占主线程。
    static func places(_ id: String) async -> Set<String> {
        await Task.detached(priority: .userInitiated) { find(id) }.value
    }

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// 这份算不算「装着」：确实在，不在废纸篓、备份里，也不是只读磁盘映像里的安装包。
    private static func counts(_ path: String) -> Bool {
        let lower = path.lowercased()
        guard !lower.contains("/.trash/"), !lower.contains("/.trashes/"), !lower.contains("/apptranslocation/"),
              !lower.contains("/.timemachine/"), !lower.contains(".backupdb/"), exists(path) else { return false }
        guard path.hasPrefix("/Volumes/") else { return true }
        var fs = statfs()
        return statfs(path, &fs) != 0 || fs.f_flags & UInt32(MNT_RDONLY) == 0
    }

    private static func fakePlaces() -> [(id: String, path: String)] {
        var out: [(String, String)] = []
        func look(_ dir: String, _ depth: Int) {
            for n in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() where !n.hasPrefix(".") {
                let p = dir + "/" + n
                var st = stat()
                guard lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { continue }
                if n.lowercased().hasSuffix(".app") {
                    if let id = AppInventory.infoDictionary(p)?["CFBundleIdentifier"] as? String { out.append((id.lowercased(), p)) }
                } else if depth > 0 {
                    look(p, depth - 1)
                }
            }
        }
        ToolEnv.appRoots.forEach { look($0, 2) }
        look(ToolEnv.home + "/Downloads", 0)
        look(ToolEnv.home + "/Desktop", 0)
        return out
    }
}

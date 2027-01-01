import Darwin
import Foundation

// 读启动项 plist（卸载和开机自启共用）。只读，不认得的字段一律忽略。
// XML 和二进制 plist 都支持。没有 Label 的记成「空的」，绝不把空 label 交给 launchctl
// （`launchctl print gui/501/` 会当成整个域，看上去像「已加载」）。

/// 一个启动项。
struct LaunchItem: Identifiable, Hashable, Sendable {
    enum Scope: String, Codable, Hashable, Sendable, CaseIterable {
        /// ~/Library/LaunchAgents
        case user
        /// /Library/LaunchAgents
        case everyone
        /// /Library/LaunchDaemons
        case daemon
        /// 应用包里自带的（SMAppService、SMLoginItemSetEnabled）
        case embedded
    }

    /// 它要运行的东西还在不在。
    enum Target: Hashable, Sendable {
        case exists
        /// 程序（或解释器要跑的脚本）已经不在了
        case missing
        /// 判断不了：相对路径、没有权限看、在没接上的磁盘里
        case unknown
    }

    var scope: Scope
    var plist: String
    /// 空串表示 plist 里没有 Label。
    var label: String
    /// 完整的命令行（Program 或 ProgramArguments）。
    var arguments: [String]
    /// 真正要看的程序：解释器后面跟着脚本时是脚本，否则就是程序本身。
    var program: String?
    /// 通过解释器运行的脚本。
    var isScript = false
    var runAtLoad = false
    var keepAlive = false
    /// 每隔多少秒运行一次。
    var interval: Int?
    var scheduled = false
    var watches = false
    /// plist 里写着 Disabled = true（launchd 的覆盖记录优先于它）。
    var disabledInPlist = false
    var target: Target = .unknown
    var isSymlink = false
    var ownedByUser = false
    var dev: Int64 = 0
    var ino: UInt64 = 0

    var id: String { plist }
    var fileName: String { (plist as NSString).lastPathComponent }

    /// 程序在哪个 .app 里（取最外层的那个）。
    var enclosingApp: String? {
        for p in [program, arguments.first].compactMap({ $0 }) + (scope == .embedded ? [plist] : []) {
            if let r = p.range(of: ".app/") { return String(p[..<r.lowerBound]) + ".app" }
        }
        return nil
    }

    var ref: AgentRef { AgentRef(label: label, plist: plist, program: program) }
}

enum LaunchAgentReader {
    /// 三个目录。假家目录模式下，系统的两个换成 `$GLEAM_HOME/SystemLibrary/…`，不去读真实系统的。
    static func directory(_ scope: LaunchItem.Scope) -> String? {
        let system = ToolEnv.fakeHome.map { $0 + "/SystemLibrary" } ?? "/Library"
        switch scope {
        case .user: return ToolEnv.home + "/Library/LaunchAgents"
        case .everyone: return system + "/LaunchAgents"
        case .daemon: return system + "/LaunchDaemons"
        case .embedded: return nil
        }
    }

    /// 读一个目录里的全部 plist，按文件名排序。
    static func read(_ scope: LaunchItem.Scope) -> [LaunchItem] {
        guard let dir = directory(scope) else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasSuffix(".plist") && !$0.hasPrefix(".") }.sorted()
            .compactMap { read(dir + "/" + $0, scope: scope) }
    }

    /// 能装进当前用户 gui 域的：自己的，加上所有用户的。
    static func readAgents() -> [LaunchItem] { read(.user) + read(.everyone) }

    /// 除了 `plist`，还有哪些文件写着同一个名字。launchd 按名字认，同名的只会加载一个。
    static func sharing(_ label: String, except plist: String) -> [String] {
        readAgents().filter { $0.label == label && $0.plist != plist }.map(\.plist)
    }

    /// 卸载和无主残留要用的：再加上系统后台服务。引擎只会把 ~/Library/LaunchAgents 里的列成可以移的，其余只读。
    static func readAll() -> [LaunchItem] { readAgents() + read(.daemon) }

    /// 应用包里自带的登录项（只看，不改）。
    static func readEmbedded(in apps: [String]) -> [LaunchItem] {
        let fm = FileManager.default
        var out: [LaunchItem] = []
        for app in apps {
            let agents = app + "/Contents/Library/LaunchAgents"
            for n in ((try? fm.contentsOfDirectory(atPath: agents)) ?? []).sorted() where n.hasSuffix(".plist") {
                if let i = read(agents + "/" + n, scope: .embedded, bundle: app) { out.append(i) }
            }
            let logins = app + "/Contents/Library/LoginItems"
            for n in ((try? fm.contentsOfDirectory(atPath: logins)) ?? []).sorted() where n.hasSuffix(".app") {
                let path = logins + "/" + n
                let id = AppInventory.infoDictionary(path)?["CFBundleIdentifier"] as? String
                var item = LaunchItem(scope: .embedded, plist: path, label: id ?? n, arguments: [path], program: path,
                                      runAtLoad: true)
                item.target = .exists
                out.append(item)
            }
        }
        return out
    }

    /// 读一个 plist。不是普通文件也不是符号链接时返回 nil；读得到但内容不对时返回一个空 label 的项。
    static func read(_ path: String, scope: LaunchItem.Scope, bundle: String? = nil) -> LaunchItem? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let type = st.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else { return nil }
        let dict = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        } ?? [:]
        var item = parse(dict, plist: path, scope: scope, bundle: bundle)
        item.isSymlink = type == S_IFLNK
        item.ownedByUser = st.st_uid == getuid()
        item.dev = Int64(st.st_dev)
        item.ino = UInt64(st.st_ino)
        return item
    }

    /// 纯解析，方便自检。
    static func parse(_ d: [String: Any], plist: String, scope: LaunchItem.Scope, bundle: String? = nil,
                      exists: (String) -> LaunchItem.Target = Self.probe) -> LaunchItem {
        var args = d["ProgramArguments"] as? [String] ?? []
        if let p = d["Program"] as? String {
            // Program 优先：launchd 运行它，ProgramArguments 只当 argv
            if args.isEmpty { args = [p] } else { args[0] = p }
        } else if let rel = d["BundleProgram"] as? String, let bundle {
            args = [bundle + "/" + rel] + args.dropFirst()
        }
        var item = LaunchItem(scope: scope, plist: plist, label: d["Label"] as? String ?? "", arguments: args,
                              program: args.first)
        if let script = script(args) {
            item.program = script
            item.isScript = true
        }
        item.runAtLoad = d["RunAtLoad"] as? Bool ?? false
        switch d["KeepAlive"] {
        case let b as Bool: item.keepAlive = b
        case let c as [String: Any]: item.keepAlive = !c.isEmpty
        default: break
        }
        // KeepAlive 为真时 launchd 一加载就会启动它
        if item.keepAlive { item.runAtLoad = true }
        item.interval = (d["StartInterval"] as? NSNumber)?.intValue
        item.scheduled = d["StartCalendarInterval"] != nil
        item.watches = d["WatchPaths"] != nil || d["QueueDirectories"] != nil
        item.disabledInPlist = d["Disabled"] as? Bool ?? false
        if let first = args.first {
            let t = exists(first)
            item.target = t == .exists && item.isScript ? exists(item.program ?? first) : t
        }
        return item
    }

    /// 解释器运行脚本时，取出脚本的绝对路径：`/bin/zsh -l /path/x.sh`、`/usr/bin/env python3 /path/x.py`。
    /// `sh -c "…"` 里的是一段命令，不当作路径。
    static func script(_ args: [String]) -> String? {
        let interpreters: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "env", "python", "python3", "ruby",
                                         "perl", "node", "bun", "deno", "osascript"]
        guard let first = args.first, interpreters.contains((first as NSString).lastPathComponent) else { return nil }
        for a in args.dropFirst() {
            if a == "-c" || a == "-e" { return nil }
            if a.hasPrefix("/") { return a }
        }
        return nil
    }

    /// 程序在不在。判断不了的一律算 unknown，不说「已不存在」。
    static func probe(_ path: String) -> LaunchItem.Target {
        // launchd 会到 PATH 里找没有斜杠的名字，这里不猜
        guard path.hasPrefix("/") else { return .unknown }
        var st = stat()
        if stat(path, &st) == 0 { return .exists }
        guard errno == ENOENT || errno == ENOTDIR else { return .unknown }
        // 外接盘没插上：程序多半还在
        let parts = path.split(separator: "/")
        if parts.count >= 2, parts[0] == "Volumes" {
            var vol = stat()
            if stat("/Volumes/" + parts[1], &vol) != 0 { return .unknown }
        }
        return .missing
    }
}

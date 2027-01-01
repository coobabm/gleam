import Darwin
import Foundation

// 假引擎的 trash_check、leftovers、orphans（见 FakeToolEngine.swift 开头的说明）。
// 规则照 core/src/policy.rs、apps.rs 做了一个简化版：只为了让界面在假家目录里跑通，
// 真正的判断以 Rust 的 policy.rs / apps.rs 为准。任何路径只要不在假家目录（或假应用目录）里面，一律拒绝。

enum FakePolicy {
    static let standardFolders: Set<String> = ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music",
                                               "Pictures", "Public", "Applications", "Sites", ".Trash"]
    static let protectedLibrary: Set<String> = ["Keychains", "Accounts", "Mail", "Messages", "Calendars", "Safari",
                                                "Cookies", "IdentityServices", "Photos", "Biome", "Suggestions",
                                                "Metadata", "Sharing", "Shortcuts", "HomeKit",
                                                "PersonalizationPortrait", "CloudStorage"]
    /// 资源库第一层：系统自带的架子（点进去能移里面的），和第三方工具建的文件夹（可以整个移）。
    static let libraryShelves: Set<String> = ["Application Support", "Caches", "Containers", "Developer", "Fonts", "Group Containers", "LaunchAgents",
                                              "Logs", "Mobile Documents", "Preferences"]
    static let libraryGuests: Set<String> = ["pnpm", "Python", "Unity"]
    static let credentials = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".config/gcloud", ".netrc", ".password-store"]

    /// 拒绝代码 → 给用户看的原因。
    static let reasons: [String: String] = [
        "not_absolute": "路径不完整", "missing": "已经不在了", "changed": "扫描之后有变化，请重新扫描",
        "symlink_in_path": "路径经过符号链接，Gleam 不跟随", "outside_scope": "这个功能不处理这个位置",
        "system": "系统文件，不能移动", "standard_folder": "这是系统自带的文件夹，只能移动里面的东西",
        "protected": "系统或账户需要它，Gleam 不会动", "credentials": "里面是密钥和登录凭据",
        "managed_library": "请在“照片”“音乐”等 App 里管理这个资料库", "in_package": "在应用或资料库包里面，请整体处理",
        "mount": "这是另一个磁盘", "in_trash": "已经在废纸篓里了", "running": "应用正在运行，请先退出",
        "self": "这是 Gleam 自己", "apple_app": "macOS 自带的应用不能卸载", "needs_admin": "需要管理员权限，Gleam 不申请",
        "not_owner": "不属于你的账户", "locked": "已上锁，请先在访达里解锁", "in_use": "正在被其他程序使用，请先退出它",
        "keep_one": "每组至少要留一份", "lossy_name": "文件名里有无法识别的字符，请在访达里处理",
        "cloud_only": "内容只在云端，本机没有占用空间", "denied": "没有权限读取或移动它",
        "no_bundle_id": "认不出这是哪个应用，请在访达里处理", "vendor_uninstaller": "它装了系统级组件，请用厂商提供的卸载工具",
        "projects_folder": "这是放工程的总文件夹，只能移动里面的东西", "repo_data": "这是代码仓库的历史记录，不能单独移走",
    ]

    static func under(_ path: String, _ root: String) -> Bool { path.hasPrefix(root.hasSuffix("/") ? root : root + "/") }

    /// 只看路径的规则，不做任何 I/O。返回拒绝代码，能移就是 nil。
    static func pathRefusal(_ path: String, home: String, purpose: String, appRoots: [String]) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains("..") else { return "not_absolute" }
        let lib = home + "/Library"
        switch purpose {
        case "files":
            guard under(path, home) else { return "outside_scope" }
        case "uninstall":
            guard path.lowercased().hasSuffix(".app"), let r = appRoots.first(where: { under(path, $0) }),
                  path.dropFirst(r.count).split(separator: "/").count <= 3 else { return "outside_scope" }
        case "leftovers", "reset", "orphans":
            guard under(path, lib) else { return "outside_scope" }
        case "agents":
            guard (path as NSString).deletingLastPathComponent == lib + "/LaunchAgents", path.hasSuffix(".plist")
            else { return "outside_scope" }
        default:
            return "outside_scope"
        }
        // 假家目录（以及假应用目录）以外的一切：假引擎一律不放行
        guard under(path, home) || appRoots.contains(where: { under(path, $0) && under($0, home) }) else { return "system" }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        if path == home || (parent == home && standardFolders.contains(name)) { return "standard_folder" }
        if parent == lib { return purpose == "files" && libraryGuests.contains(name) ? nil : libraryShelves.contains(name) ? "standard_folder" : "protected" }
        if purpose == "files", parent == lib + "/Application Support/com.apple.replayd", name.lowercased().hasSuffix(".mp4") { return nil }
        if under(path, lib) {
            let rel = path.dropFirst(lib.count + 1).split(separator: "/").map(String.init)
            let first = rel.first ?? ""
            let cookieOK = first == "Cookies" && rel.count == 2 && name.hasSuffix(".binarycookies")
                && ["leftovers", "reset", "orphans"].contains(purpose)
            if protectedLibrary.contains(first), !cookieOK { return "protected" }
            if first == "Mobile Documents", rel.count <= 2 { return "protected" }
            if rel.count >= 2 {
                let second = rel[1].lowercased()
                if (first == "Containers" && second.hasPrefix("com.apple."))
                    || (first == "Group Containers" && second.hasPrefix("group.com.apple."))
                    || (first == "Application Support" && second.hasPrefix("com.apple."))
                    || (first == "Preferences" && second.hasPrefix("com.apple."))
                    || (first == "Application Support" && rel[1] == "dev.gleam.Gleam") { return "protected" }
            }
        }
        for c in credentials where path == home + "/" + c || under(path, home + "/" + c) { return "credentials" }
        if under(path, home + "/.Trash") { return "in_trash" }
        // 包：受管资料库本身和里面 → managed_library；其他包的内部 → in_package
        let relHome = under(path, home) ? path.dropFirst(home.count + 1).split(separator: "/").map(String.init) : []
        for (i, comp) in relHome.enumerated() {
            if FakeKinds.isManagedLibrary(comp) { return "managed_library" }
            if i < relHome.count - 1, FakeKinds.isPackage(comp), purpose != "uninstall" { return "in_package" }
        }
        return nil
    }

    /// slice 的 actionable 位：只看路径和节点 flags。
    static func staticVerdict(_ n: FakeIndex.Node, home: String) -> Bool {
        guard n.kind != .smallFiles, n.kind != .rest, n.kind != .locked, n.kind != .mount,
              n.flags.isDisjoint(with: [.insidePackage, .managedLibrary, .insideManaged, .inTrash, .lossyName, .removed])
        else { return false }
        return pathRefusal(n.path, home: home, purpose: "files", appRoots: []) == nil
    }

    /// gleam_trash_check 的假实现。
    static func check(_ req: [String: Any]) -> [String: Any] {
        let home = ToolEnv.canonical(req["home"] as? String ?? ToolEnv.home)
        let purpose = req["purpose"] as? String ?? "files"
        let appRoots = (req["app_roots"] as? [String] ?? ToolEnv.appRoots).map(ToolEnv.canonical)
        let runningPaths = req["running_bundle_paths"] as? [String] ?? []
        let runningIDs = Set((req["running_bundle_ids"] as? [String] ?? []).map { $0.lowercased() })
        let selfBundle = req["self_bundle"] as? String ?? ""
        let items = req["items"] as? [[String: Any]] ?? []
        var ok: [[String: Any]] = []
        var refused: [[String: Any]] = []
        var covered: [[String: Any]] = []
        func refuse(_ path: String, _ code: String) {
            refused.append(["path": path, "code": code, "reason": reasons[code] ?? code])
        }

        // 第 18 条：每组至少留一份
        let requested = Set(items.compactMap { $0["path"] as? String })
        var keepRefused = Set<String>()
        for group in req["keep_groups"] as? [[[String: Any]]] ?? [] {
            let survivor = group.contains { m in
                guard let p = m["path"] as? String, !requested.contains(p) else { return false }
                var st = stat()
                guard lstat(p, &st) == 0 else { return false }
                return UInt64(st.st_ino) == FakeToolEngine.u64(m["ino"])
                    && Int64(st.st_size) == Int64(FakeToolEngine.u64(m["len"]))
            }
            if !survivor { group.compactMap { $0["path"] as? String }.filter(requested.contains).forEach { keepRefused.insert($0) } }
        }

        var accepted: [String] = []
        for item in items {
            guard let path = item["path"] as? String else { continue }
            if keepRefused.contains(path) { refuse(path, "keep_one"); continue }
            if let code = pathRefusal(path, home: home, purpose: purpose, appRoots: appRoots) { refuse(path, code); continue }
            let parent = (path as NSString).deletingLastPathComponent
            if ToolEnv.canonical(parent) != parent { refuse(path, "symlink_in_path"); continue }
            var st = stat()
            guard lstat(path, &st) == 0 else { refuse(path, "missing"); continue }
            let ino = FakeToolEngine.u64(item["ino"])
            if ino != 0, UInt64(st.st_ino) != ino { refuse(path, "changed"); continue }
            if (st.st_mode & S_IFMT) == S_IFREG {
                if let len = item["len"] as? NSNumber, len.int64Value != Int64(st.st_size) { refuse(path, "changed"); continue }
                if let t = item["mtime"] as? NSNumber, t.intValue != st.st_mtimespec.tv_sec { refuse(path, "changed"); continue }
            }
            if st.st_uid != getuid() { refuse(path, "not_owner"); continue }
            if st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { refuse(path, "locked"); continue }
            if st.st_flags & UInt32(SF_IMMUTABLE | SF_APPEND | 0x0008_0000 | 0x0010_0000) != 0 { refuse(path, "protected"); continue }
            if runningPaths.contains(where: { path == $0 || under(path, $0) }) { refuse(path, "running"); continue }
            if under(path, home + "/Library/Containers"),
               runningIDs.contains(path.dropFirst((home + "/Library/Containers/").count).split(separator: "/").first.map { $0.lowercased() } ?? "") {
                refuse(path, "running"); continue
            }
            if !selfBundle.isEmpty, path == selfBundle || under(path, selfBundle) { refuse(path, "self"); continue }
            if purpose == "uninstall" {
                if (item["bundle_id"] as? String ?? "").lowercased().hasPrefix("com.apple.") { refuse(path, "apple_app"); continue }
                if access(path, W_OK) != 0 || access(parent, W_OK) != 0 { refuse(path, "needs_admin"); continue }
            }
            // 第 19 条：选中的目录里面的子路径自动去掉
            if let outer = accepted.first(where: { under(path, $0) }) { covered.append(["path": path, "by": outer]); continue }
            accepted.append(path)
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            var warn: [String] = []
            if under(path, home + "/Library/Mobile Documents") { warn.append("icloud") }
            if under(path, home + "/Library/Containers") { warn.append("app_data") }
            if FakeToolEngine.u64(item["files"]) > 10_000 || FakeToolEngine.u64(item["bytes"]) > 50_000_000_000 {
                warn.append("large_tree")
            }
            if !isDir, st.st_nlink > 1 { warn.append("hardlinked") }
            ok.append(["path": path, "dev": Int64(st.st_dev), "ino": UInt64(st.st_ino), "is_dir": isDir, "warn": warn])
        }
        // 先接受了子路径、后来又接受了它的上级目录时，把子路径去掉
        ok.removeAll { o in
            let p = o["path"] as? String ?? ""
            guard let outer = accepted.first(where: { $0 != p && under(p, $0) }) else { return false }
            covered.append(["path": p, "by": outer])
            return true
        }
        return ["ok": ok, "refused": refused, "covered": covered]
    }
}

// MARK: - 应用残留、无主残留

enum FakeApps {
    typealias Measure = (String) -> (bytes: Int64, files: Int64, denied: Int64)

    static let generic: Set<String> = ["google", "microsoft", "adobe", "apple", "mozilla", "jetbrains", "electron",
                                       "python", "java", "oracle", "code", "crashreporter", "steam", "unity"]

    /// (位置, kind, 要去掉的后缀)
    static let locations: [(String, String, String)] = [
        ("Application Support", "support", ""), ("Caches", "cache", ""), ("Logs", "logs", ""),
        ("Preferences", "prefs", ".plist"), ("Preferences/ByHost", "byhost_prefs", ".plist"),
        ("Containers", "container", ""), ("Application Scripts", "scripts", ""),
        ("HTTPStorages", "http_storage", ""), ("HTTPStorages", "http_storage", ".binarycookies"),
        ("WebKit", "webkit", ""), ("Cookies", "cookies", ".binarycookies"),
        ("Saved Application State", "saved_state", ".savedState"),
    ]

    static func listDir(_ path: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] }

    /// 去掉后缀和 ByHost 的 UUID。
    static func stem(_ name: String, suffix: String, byHost: Bool) -> String? {
        guard suffix.isEmpty || name.hasSuffix(suffix) else { return nil }
        var s = suffix.isEmpty ? name : String(name.dropLast(suffix.count))
        if byHost, let dot = s.lastIndex(of: "."), s[s.index(after: dot)...].count >= 12 { s = String(s[..<dot]) }
        return s
    }

    static func idMatch(_ candidate: String, _ id: String) -> String? {
        let c = candidate.lowercased(), i = id.lowercased()
        if c == i { return "exact" }
        if c.hasPrefix(i + ".") { return "prefix" }
        return nil
    }

    static func item(_ path: String, kind: String, match: String, confidence: String, preselect: Bool,
                     note: String?, measure: Measure) -> [String: Any] {
        var st = stat()
        _ = lstat(path, &st)
        let m = measure(path)
        var d: [String: Any] = ["path": path, "kind": kind, "match": match, "confidence": confidence,
                                "preselect": preselect, "bytes": m.bytes, "files": m.files,
                                "mtime": Int64(st.st_mtimespec.tv_sec), "dev": Int64(st.st_dev), "ino": UInt64(st.st_ino)]
        if let note { d["note"] = note }
        return d
    }

    static func agents(_ req: [String: Any]) -> [(label: String, plist: String, program: String)] {
        (req["agents"] as? [[String: Any]] ?? []).map {
            ($0["label"] as? String ?? "", $0["plist"] as? String ?? "", $0["program"] as? String ?? "")
        }
    }

    static func leftovers(_ req: [String: Any], measure: Measure) -> [String: Any] {
        let home = ToolEnv.canonical(req["home"] as? String ?? ToolEnv.home)
        let lib = home + "/Library"
        let installed = (req["installed"] as? [[String: Any]] ?? []).compactMap { $0["bundle_id"] as? String }
        let installedGroups = (req["installed"] as? [[String: Any]] ?? []).flatMap { i in
            (i["groups"] as? [String] ?? []).map { ($0, i["bundle_id"] as? String ?? "") }
        }
        var out: [[String: Any]] = []
        for app in req["apps"] as? [[String: Any]] ?? [] {
            guard let id = app["bundle_id"] as? String, !id.lowercased().hasPrefix("com.apple.") else { continue }
            let names = (app["names"] as? [String] ?? []).filter { $0.count >= 4 && !generic.contains($0.lowercased()) }
            let longer = installed.filter { $0.lowercased().hasPrefix(id.lowercased() + ".") }
            var items: [[String: Any]] = []
            var seen = Set<String>()
            for (loc, kind, suffix) in locations {
                let dir = lib + "/" + loc
                for name in listDir(dir) {
                    let path = dir + "/" + name
                    guard !seen.contains(path), let s = stem(name, suffix: suffix, byHost: kind == "byhost_prefs") else { continue }
                    if let m = idMatch(s, id), !longer.contains(where: { idMatch(s, $0) != nil }) {
                        var note: String?
                        var pre = true
                        if kind == "container",
                           !listDir(path + "/Data/Documents").filter({ !$0.hasPrefix(".") }).isEmpty {
                            note = "has_documents"
                            pre = false
                        }
                        seen.insert(path)
                        items.append(item(path, kind: kind, match: m, confidence: "high", preselect: pre, note: note,
                                          measure: measure))
                    } else if (kind == "support" || kind == "logs"), suffix.isEmpty,
                              names.contains(where: { $0.caseInsensitiveCompare(s) == .orderedSame }),
                              !installed.contains(where: { $0 != id && $0.caseInsensitiveCompare(s) == .orderedSame }) {
                        seen.insert(path)
                        items.append(item(path, kind: kind, match: "name", confidence: "medium", preselect: false,
                                          note: nil, measure: measure))
                    }
                }
            }
            for g in app["groups"] as? [String] ?? [] {
                let path = lib + "/Group Containers/" + g
                guard FileManager.default.fileExists(atPath: path) else { continue }
                let other = installedGroups.first { $0.0 == g && $0.1 != id }?.1
                items.append(item(path, kind: "group_container", match: "group", confidence: "medium", preselect: false,
                                  note: other.map { "shared_with:\($0)" }, measure: measure))
            }
            let bundle = app["path"] as? String ?? "\u{0}"
            for a in agents(req) where idMatch(a.label, id) != nil || a.program.hasPrefix(bundle + "/") {
                items.append(item(a.plist, kind: "launch_agent", match: "agent", confidence: "high", preselect: true,
                                  note: nil, measure: measure))
            }
            out.append(["bundle_id": id, "items": items, "readonly": []])
        }
        return ["apps": out]
    }

    static let orphanDenylist = ["org.sparkle-project.", "com.crashlytics", "io.sentry", "com.microsoft.autoupdate",
                                 "com.google.keystone", "com.google.googleupdater", "com.adobe."]

    static func looksLikeBundleID(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return false }
        return parts.allSatisfy { p in !p.isEmpty && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
    }

    static func orphans(_ req: [String: Any], measure: Measure) -> [String: Any] {
        let home = ToolEnv.canonical(req["home"] as? String ?? ToolEnv.home)
        let lib = home + "/Library"
        let known = ((req["installed_ids"] as? [String] ?? []) + (req["running_ids"] as? [String] ?? [])).map { $0.lowercased() }
        func isKnown(_ id: String) -> Bool {
            let l = id.lowercased()
            return known.contains { k in l == k || l.hasPrefix(k + ".") || k.hasPrefix(l + ".") }
        }
        func excluded(_ id: String) -> Bool {
            let l = id.lowercased()
            if l.hasPrefix("com.apple.") || l.hasPrefix("group.com.apple.") || l.hasPrefix("systemgroup.")
                || l.hasPrefix("dev.gleam.") { return true }
            return orphanDenylist.contains { l.hasPrefix($0) }
        }
        let locs: [(String, String, String)] = [
            ("Application Support", "support", ""), ("Containers", "container", ""), ("Application Scripts", "scripts", ""),
            ("HTTPStorages", "http_storage", ""), ("WebKit", "webkit", ""),
            ("Saved Application State", "saved_state", ".savedState"), ("Preferences", "prefs", ".plist"),
            ("Preferences/ByHost", "byhost_prefs", ".plist"), ("Cookies", "cookies", ".binarycookies"),
        ]
        var groups: [String: [[String: Any]]] = [:]
        var display: [String: String] = [:]
        func add(_ id: String, _ path: String, _ kind: String) {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_uid == getuid() else { return }
            let m = measure(path)
            let key = id.lowercased()
            display[key] = display[key] ?? id
            groups[key, default: []].append(["path": path, "bytes": m.bytes, "kind": kind, "dev": Int64(st.st_dev),
                                             "ino": UInt64(st.st_ino), "mtime": Int64(st.st_mtimespec.tv_sec)])
        }
        for (loc, kind, suffix) in locs {
            let dir = lib + "/" + loc
            for name in listDir(dir) {
                guard let s = stem(name, suffix: suffix, byHost: kind == "byhost_prefs"), looksLikeBundleID(s),
                      !excluded(s), !isKnown(s) else { continue }
                add(s, dir + "/" + name, kind)
            }
        }
        for a in agents(req) where (a.plist as NSString).deletingLastPathComponent == lib + "/LaunchAgents" {
            guard looksLikeBundleID(a.label), !excluded(a.label), !isKnown(a.label) else { continue }
            add(a.label, a.plist, "launch_agent")
        }
        let monthAgo = Int64(Date().timeIntervalSince1970) - 30 * 86_400
        var out: [[String: Any]] = []
        for (key, items) in groups {
            let bytes = items.reduce(Int64(0)) { $0 + ($1["bytes"] as? Int64 ?? 0) }
            let mtime = items.map { $0["mtime"] as? Int64 ?? 0 }.max() ?? 0
            let small = items.allSatisfy { !["prefs", "byhost_prefs", "launch_agent"].contains($0["kind"] as? String ?? "") }
            if bytes < 1 << 20, small { continue }
            out.append(["bundle_id": display[key] ?? key, "bytes": bytes, "mtime": mtime, "recent": mtime > monthAgo,
                        "items": items.map { $0.filter { $0.key != "mtime" } }])
        }
        out.sort { ($0["bytes"] as? Int64 ?? 0) > ($1["bytes"] as? Int64 ?? 0) }
        return ["orphans": out]
    }
}

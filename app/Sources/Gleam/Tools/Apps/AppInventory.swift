import AppKit
import CoreServices
import Darwin
import Foundation
import Security

// 装着哪些应用。全程只读。
//
// 分三步出结果，列表不等最慢的那一步：
// 1. scan()：列目录、读 Info.plist、lstat、Spotlight 的「上次打开」和占用大小（多核并行，一百多个应用约 0.1 秒）；
// 2. signing(for:)：进程内读签名（团队、应用组授权、是不是 Apple 签的），不验资源，按 (路径, inode, 修改时间) 缓存；
// 3. 真正的占用大小交给引擎量（AppsModel），Spotlight 的数字只在量好之前先顶着显示，从不用来做删除判断。

/// 一个装着的应用。大小、签名、残留另放在 AppsModel 里，这里只有身份和显示用的东西。
struct InstalledApp: Identifiable, Hashable, Sendable {
    enum Source: String, Hashable, Sendable {
        case appStore, homebrew, setapp
        var title: String {
            switch self {
            case .appStore: return "App Store"
            case .homebrew: return "Homebrew"
            case .setapp: return "Setapp"
            }
        }
    }

    var path: String
    var bundleID: String
    /// 显示名（本地化过的，例如「微信」）。
    var name: String
    /// 按名字找残留时用：CFBundleName、CFBundleDisplayName、文件名。
    var matchNames: [String]
    var version: String
    var dev: Int64
    var ino: UInt64
    var modified: Date
    var lastUsed: Date?
    var source: Source?
    /// 应用包属于当前用户，而且它和所在的文件夹都能写。不满足就要管理员权限才能移动。
    var movable: Bool
    /// Spotlight 记的占用大小：可能过时，只在引擎量好之前先显示。
    var spotlightBytes: Int64?

    var id: String { path }

    /// 90 天以上没打开。没有「上次打开」记录的不算（Spotlight 关着时谁都没有记录）。
    func isStale(now: Date = Date()) -> Bool {
        guard let lastUsed else { return false }
        return now.timeIntervalSince(lastUsed) > 90 * 86_400
    }
}

/// 一次清点的结果。
struct AppInventorySnapshot: Sendable {
    /// 能在列表里显示的应用（不含 Apple 的、Gleam 自己、没有 bundle id 的）。
    var apps: [InstalledApp] = []
    /// 所有认得出的 id（含不显示的、符号链接指向的），判断残留归谁时用。
    var installed: [LeftoversRequest.Installed] = []
    /// 每个应用包的路径（含不显示的），找包里自带的助手 id 用。
    var bundles: [String] = []
    /// 没有权限读、所以不知道是谁的 .app。它们的数据可能被误当成无主残留，这时不列无主残留。
    /// 压根没有 Info.plist 或没有 id 的不算：没有 id 的应用不会留下按 id 命名的数据。
    var unreadable: [String] = []
}

/// 签名信息（没有验证资源，只用来显示、缩小范围）。
struct SigningInfo: Hashable, Sendable {
    enum State: Hashable, Sendable { case signed, adhoc, unsigned, unreadable }
    var state: State
    var teamID: String?
    /// 签名者：「Foo Inc.」。App Store 应用由 Apple 重新签过，这里是「Mac App Store」。
    var signer: String?
    /// com.apple.security.application-groups 授权。
    var groups: [String] = []
    /// macOS 自带的（平台标识，或满足 anchor apple）。
    var isApple = false

    static let unreadable = SigningInfo(state: .unreadable)
}

enum CodeSigning {
    /// 进程内读一个包或可执行文件的签名。每个约 5 毫秒，只在后台线程调。
    static func read(_ path: String) -> SigningInfo {
        var ref: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &ref) == errSecSuccess, let code = ref
        else { return .unreadable }
        var dict: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        let rc = SecCodeCopySigningInformation(code, flags, &dict)
        guard rc == errSecSuccess, let info = dict as? [String: Any] else {
            return rc == errSecCSUnsigned ? SigningInfo(state: .unsigned) : .unreadable
        }
        // 没签名时也可能返回成功，只是没有标识
        guard info[kSecCodeInfoIdentifier as String] != nil else { return SigningInfo(state: .unsigned) }
        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        var out = SigningInfo(state: codeFlags & 0x2 != 0 || certs.isEmpty ? .adhoc : .signed) // kSecCodeSignatureAdhoc
        out.teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let ent = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
           let groups = ent["com.apple.security.application-groups"] as? [String] { out.groups = groups }
        if let leaf = certs.first, let name = SecCertificateCopySubjectSummary(leaf) as String? { out.signer = shortSigner(name) }
        let platform = (info[kSecCodeInfoPlatformIdentifier as String] as? NSNumber)?.intValue ?? 0
        if platform != 0 {
            out.isApple = true
        } else if out.teamID == nil, out.state == .signed {
            // 只核对签名者，不验可执行文件和资源（整包验证 Xcode 要十几秒）
            var req: SecRequirement?
            if SecRequirementCreateWithString("anchor apple" as CFString, [], &req) == errSecSuccess, let req {
                let basic = SecCSFlags(rawValue: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)
                out.isApple = SecStaticCodeCheckValidity(code, basic, req) == errSecSuccess
            }
        }
        return out
    }

    /// 「Developer ID Application: Foo Inc. (ABCDE12345)」→「Foo Inc.」
    static func shortSigner(_ summary: String) -> String {
        if summary == "Apple Mac OS Application Signing" { return "Mac App Store" }
        var s = summary
        if let r = s.range(of: ": ") { s = String(s[r.upperBound...]) }
        if s.hasSuffix(")"), let open = s.range(of: " (", options: .backwards) { s = String(s[..<open.lowerBound]) }
        return s
    }
}

actor AppInventory {
    private var signingCache: [String: SigningInfo] = [:]

    /// 要找应用的目录和往下几层。假家目录模式下只看假的应用目录。
    nonisolated static var roots: [(path: String, depth: Int)] {
        if ToolEnv.isFakeHome { return ToolEnv.appRoots.map { ($0, 2) } }
        return [("/Applications", 1), (ToolEnv.realHome + "/Applications", 2)]
    }

    func scan() async -> AppInventorySnapshot {
        await Task.detached(priority: .userInitiated) { Self.scanNow() }.value
    }

    /// 一次读完这些应用的签名（路径 → 签名），多核并行。用过缓存的直接给。
    func signing(for apps: [InstalledApp]) async -> [String: SigningInfo] {
        var out: [String: SigningInfo] = [:]
        var todo: [InstalledApp] = []
        for a in apps {
            if let s = signingCache[Self.key(a)] { out[a.path] = s } else { todo.append(a) }
        }
        guard !todo.isEmpty else { return out }
        let list = todo
        let fresh = await Task.detached(priority: .userInitiated) {
            let start = DispatchTime.now().uptimeNanoseconds
            let r = parallelMap(list.map(\.path)) { CodeSigning.read($0) }
            FrameMonitor.note(String(format: "apps signing n=%d ms=%.1f", list.count,
                                     Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
            return r
        }.value
        for (a, s) in zip(todo, fresh) {
            signingCache[Self.key(a)] = s
            out[a.path] = s
        }
        return out
    }

    /// 应用更新后 inode 或修改时间会变，缓存自然失效。
    private static func key(_ a: InstalledApp) -> String { "\(a.path)|\(a.ino)|\(a.modified.timeIntervalSince1970)" }

    // MARK: 清点

    nonisolated static func scanNow() -> AppInventorySnapshot {
        let start = DispatchTime.now().uptimeNanoseconds
        var bundles: [String] = []
        var links: [String] = []
        for r in roots { collect(r.path, depth: r.depth, bundles: &bundles, links: &links) }
        let casks = homebrewApps()
        // 每个应用要读几个文件、查一次 LaunchServices 和 Spotlight：大半时间在等，并行读
        let slots = parallelMap(bundles) { read($0, casks: casks) }
        var snap = AppInventorySnapshot()
        snap.bundles = bundles
        for s in slots {
            if let i = s.installed { snap.installed.append(i) }
            if let a = s.app { snap.apps.append(a) }
            if let u = s.unreadable { snap.unreadable.append(u) }
        }
        // 符号链接指向的应用不列出（卸载时要移动真身），但它的 id 算装着
        // （指向列表里已有的应用时跳过，不然会被当成装了两份）
        let known = Set(bundles)
        for l in links {
            let real = ToolEnv.canonical(l)
            if !known.contains(real), let info = infoDictionary(real), let id = info["CFBundleIdentifier"] as? String {
                snap.installed.append(.init(bundleId: id, names: names(info, file: l), path: real))
            }
        }
        FrameMonitor.note(String(format: "apps inventory n=%d shown=%d main=%@ ms=%.1f", bundles.count, snap.apps.count,
                                 Thread.isMainThread ? "true" : "false",
                                 Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
        return snap
    }

    private struct Slot: Sendable {
        var app: InstalledApp?
        var installed: LeftoversRequest.Installed?
        var unreadable: String?
    }

    /// 找 .app：不进 .app 里面，不跟随符号链接。
    nonisolated private static func collect(_ dir: String, depth: Int, bundles: inout [String], links: inout [String]) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for name in names.sorted() where !name.hasPrefix(".") {
            let path = dir + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            let isApp = name.lowercased().hasSuffix(".app")
            switch st.st_mode & S_IFMT {
            case S_IFDIR where isApp: bundles.append(path)
            case S_IFDIR where depth > 0: collect(path, depth: depth - 1, bundles: &bundles, links: &links)
            case S_IFLNK where isApp: links.append(path)
            default: break
            }
        }
    }

    /// CFBundle 读得了前后补了 NUL 的 plist（Steam 的快捷方式就是），也不进 Bundle 的全局缓存。
    nonisolated static func infoDictionary(_ path: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: path) as CFURL
        if let d = CFBundleCopyInfoDictionaryInDirectory(url) as? [String: Any], d["CFBundleIdentifier"] != nil { return d }
        // iPhone / iPad 应用：外壳里只有 Wrapper/Foo.app
        let wrapper = path + "/Wrapper"
        guard let inner = (try? FileManager.default.contentsOfDirectory(atPath: wrapper))?.first(where: { $0.hasSuffix(".app") })
        else { return nil }
        return CFBundleCopyInfoDictionaryInDirectory(URL(fileURLWithPath: wrapper + "/" + inner) as CFURL) as? [String: Any]
    }

    nonisolated private static func names(_ info: [String: Any], file: String) -> [String] {
        var out: [String] = []
        let stem = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        for n in [info["CFBundleName"] as? String, info["CFBundleDisplayName"] as? String, stem] {
            if let n, !n.isEmpty, !out.contains(n) { out.append(n) }
        }
        return out
    }

    nonisolated private static func read(_ path: String, casks: Set<String>) -> Slot {
        var st = stat()
        guard lstat(path, &st) == 0 else { return Slot() }
        guard let info = infoDictionary(path), let id = info["CFBundleIdentifier"] as? String, !id.isEmpty else {
            let plist = path + "/Contents/Info.plist"
            let blocked = access(path, R_OK | X_OK) != 0 && errno != ENOENT
                || access(plist, R_OK) != 0 && errno != ENOENT && errno != ENOTDIR
            return Slot(unreadable: blocked ? path : nil)
        }
        let names = names(info, file: path)
        var slot = Slot(installed: .init(bundleId: id, names: names, path: path))
        // Apple 的应用、受系统保护的、Gleam 自己：不列出
        let lower = id.lowercased()
        let restricted = st.st_flags & 0x0008_0000 != 0 // SF_RESTRICTED
        if lower.hasPrefix("com.apple.") || restricted || lower == "dev.gleam.gleam"
            || path == ToolEnv.canonical(Bundle.main.bundlePath) { return slot }

        let fm = FileManager.default
        var source: InstalledApp.Source?
        if fm.fileExists(atPath: path + "/Contents/_MASReceipt") || fm.fileExists(atPath: path + "/Wrapper/iTunesMetadata.plist") {
            source = .appStore
        } else if path.contains("/Setapp/") {
            source = .setapp
        } else if casks.contains((path as NSString).lastPathComponent) {
            source = .homebrew
        }
        let parent = (path as NSString).deletingLastPathComponent
        let spot = spotlight(path)
        slot.app = InstalledApp(
            path: path, bundleID: id, name: displayName(path, fallback: names.first ?? id), matchNames: names,
            version: info["CFBundleShortVersionString"] as? String ?? info["CFBundleVersion"] as? String ?? "",
            dev: Int64(st.st_dev), ino: UInt64(st.st_ino),
            modified: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)),
            lastUsed: [spot.lastUsed, lastUsedXattr(path)].compactMap { $0 }.max(), source: source,
            movable: st.st_uid == getuid() && access(path, W_OK) == 0 && access(parent, W_OK) == 0,
            spotlightBytes: spot.bytes)
        return slot
    }

    /// 上次打开：Spotlight 和扩展属性里较晚的那个。都没有记录时返回 nil。
    nonisolated static func lastUsed(_ path: String) -> Date? {
        [spotlight(path).lastUsed, lastUsedXattr(path)].compactMap { $0 }.max()
    }

    nonisolated private static func displayName(_ path: String, fallback: String) -> String {
        let n = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.localizedNameKey]))?.localizedName ?? fallback
        return n.lowercased().hasSuffix(".app") ? String(n.dropLast(4)) : n
    }

    nonisolated private static func spotlight(_ path: String) -> (lastUsed: Date?, bytes: Int64?) {
        guard let item = MDItemCreateWithURL(nil, URL(fileURLWithPath: path) as CFURL) else { return (nil, nil) }
        let used = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        let bytes = MDItemCopyAttribute(item, "kMDItemPhysicalSize" as CFString) as? NSNumber
        return (used, bytes?.int64Value)
    }

    /// 系统把上次打开的时间也写在扩展属性里（两个 Int64：秒、纳秒），Spotlight 关着时还能用它。
    nonisolated private static func lastUsedXattr(_ path: String) -> Date? {
        var ts: (Int64, Int64) = (0, 0)
        let n = withUnsafeMutableBytes(of: &ts) {
            getxattr(path, "com.apple.lastuseddate#PS", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard n == 16, ts.0 > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ts.0))
    }

    /// Homebrew 的 Caskroom/<名字>/<版本>/ 里留着指向 /Applications 的 .app 链接。
    nonisolated private static func homebrewApps() -> Set<String> {
        let rooms = ToolEnv.fakeHome.map { [$0 + "/homebrew/Caskroom"] } ?? ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]
        let fm = FileManager.default
        var out = Set<String>()
        for room in rooms {
            for cask in (try? fm.contentsOfDirectory(atPath: room)) ?? [] where !cask.hasPrefix(".") {
                for ver in (try? fm.contentsOfDirectory(atPath: room + "/" + cask)) ?? [] where !ver.hasPrefix(".") {
                    let files = (try? fm.contentsOfDirectory(atPath: room + "/" + cask + "/" + ver)) ?? []
                    out.formUnion(files.filter { $0.hasSuffix(".app") })
                }
            }
        }
        return out
    }

    // MARK: 无主残留要用的「装着的 id」

    /// 包里自带的助手、扩展、XPC 服务的 id（包路径 → id）。它们不一定以主应用的 id 开头，
    /// 漏掉就会把它们的数据误当成无主。不含各家共用的更新框架，那些 id 说明不了是谁的。
    nonisolated static func embeddedIDs(in bundles: [String]) -> [String: [String]] {
        let places = ["Library/LoginItems", "PlugIns", "Extensions", "XPCServices", "Helpers", "Frameworks", "MacOS",
                      "Library/SystemExtensions", "Library/QuickLook", "Library/Spotlight"]
        let exts: Set<String> = ["app", "appex", "xpc", "systemextension", "qlgenerator", "mdimporter", "bundle"]
        let found = parallelMap(bundles) { bundle -> [String] in
            var ids = Set<String>()
            var budget = 128
            for place in places {
                let dir = bundle + "/Contents/" + place
                for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                    guard budget > 0, exts.contains((name as NSString).pathExtension.lowercased()) else { continue }
                    budget -= 1
                    if let info = CFBundleCopyInfoDictionaryInDirectory(URL(fileURLWithPath: dir + "/" + name) as CFURL) as? [String: Any],
                       let id = info["CFBundleIdentifier"] as? String, !isSharedFramework(id) { ids.insert(id) }
                }
            }
            return ids.sorted()
        }
        return Dictionary(zip(bundles, found).filter { !$0.1.isEmpty }, uniquingKeysWith: { a, _ in a })
    }

    /// 很多应用都会带着的更新器、崩溃上报：同一个 id 出现在几十个应用里。
    nonisolated static func isSharedFramework(_ id: String) -> Bool {
        let l = id.lowercased()
        return ["org.sparkle-project.", "com.google.keystone", "com.google.googleupdater", "com.microsoft.autoupdate",
                "com.crashlytics", "io.sentry", "com.github.squirrel", "com.plausiblelabs.", "org.chromium.", "com.apple."]
            .contains { l.hasPrefix($0) }
    }

    /// Spotlight 里所有本地卷上的应用包 id。seconds 秒内没查完返回 nil。
    @MainActor
    static func spotlightAppIDs(timeout seconds: Double = 4) async -> Set<String>? {
        guard !ToolEnv.isFakeHome else { return [] }
        let q = NSMetadataQuery()
        q.predicate = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, "com.apple.application-bundle")
        q.searchScopes = [NSMetadataQueryLocalComputerScope]
        guard q.start() else { return nil }
        defer { q.stop() }
        let deadline = Date().addingTimeInterval(seconds)
        while q.isGathering {
            if Date() > deadline { return nil }
            try? await Task.sleep(for: .milliseconds(40))
        }
        q.disableUpdates()
        var out = Set<String>()
        for case let item as NSMetadataItem in q.results {
            if let id = item.value(forAttribute: "kMDItemCFBundleIdentifier") as? String { out.insert(id) }
        }
        return out
    }
}

/// 按下标并行地算，结果顺序和输入一致。只给「大半时间在等磁盘」的小活用，不在主线程上调。
func parallelMap<T: Sendable, R: Sendable>(_ items: [T], _ body: @escaping @Sendable (T) -> R) -> [R] {
    var out = [R?](repeating: nil, count: items.count)
    out.withUnsafeMutableBufferPointer { buf in
        let slots = ParallelSlots(base: buf.baseAddress)
        DispatchQueue.concurrentPerform(iterations: items.count) { i in slots.base?[i] = body(items[i]) }
    }
    return out.compactMap { $0 }
}

/// parallelMap 的输出位置：每个下标只由一个线程写一次。
private struct ParallelSlots<R>: @unchecked Sendable { var base: UnsafeMutablePointer<R?>? }

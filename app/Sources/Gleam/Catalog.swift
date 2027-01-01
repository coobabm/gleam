import AppKit
import SwiftUI

/// 每个分类在界面上的名字、说明、图标和颜色。
struct CategoryInfo {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let tint: Color
}

@MainActor
enum Catalog {
    /// 要和引擎的 CATEGORY_ORDER（core/src/rules.rs）一致：侧栏、扫描标签和扫描进度都按它来。
    /// 只有垃圾分类，不含 AI 模型：那一类不是垃圾，在界面上另放。
    static let order = ["user_caches", "logs", "xcode", "dev_caches", "trash"]
    nonisolated static let models = "ai_models"

    static func info(_ id: String) -> CategoryInfo {
        switch id {
        case "user_caches":
            return .init(id: id, title: "应用缓存", detail: "应用留下的临时数据和着色器缓存，删掉后会按需重建",
                         symbol: "square.stack.3d.up.fill", tint: Color(hex: 0x60A5FA))
        case "logs":
            return .init(id: id, title: "日志文件", detail: "应用和后台服务写下的运行记录",
                         symbol: "doc.text.magnifyingglass", tint: Color(hex: 0xA78BFA))
        case "xcode":
            return .init(id: id, title: "Xcode 垃圾", detail: "DerivedData、模拟器缓存和旧的设备支持文件",
                         symbol: "hammer.fill", tint: Color(hex: 0x38BDF8))
        case "dev_caches":
            return .init(id: id, title: "开发缓存", detail: "npm、Homebrew、uv、Cargo、Go 等工具的下载和构建缓存",
                         symbol: "shippingbox.fill", tint: Color(hex: 0x34D399))
        case "trash":
            return .init(id: id, title: "废纸篓", detail: "废纸篓里的文件，清倒后就找不回了",
                         symbol: "trash.fill", tint: Color(hex: 0xFB7185))
        case models:
            return .init(id: id, title: "AI 模型", detail: "不是垃圾，挑出不再用的就好。删掉后要用时得重新下载",
                         symbol: "brain", tint: Color(hex: 0xF0ABFC))
        default:
            return .init(id: id, title: id, detail: "", symbol: "questionmark.folder.fill", tint: .gray)
        }
    }

    private static let toolNames: [String: String] = [
        "Yarn": "Yarn 缓存", "pip": "pip 缓存", "Homebrew": "Homebrew 下载", "go-build": "Go 构建缓存",
        "CocoaPods": "CocoaPods 缓存", "node-gyp": "node-gyp 头文件", "org.swift.swiftpm": "SwiftPM 缓存",
        "pnpm": "pnpm 缓存", "deno": "Deno 缓存", "typescript": "TypeScript 缓存", "electron": "Electron 下载",
        "electron-builder": "electron-builder 缓存", "ms-playwright": "Playwright 浏览器",
        "JetBrains": "JetBrains 缓存", "Mozilla.sccache": "sccache 编译缓存",
        "uv": "uv 缓存", "pre-commit": "pre-commit 环境",
        "ccache": "ccache 编译缓存", "Cypress": "Cypress 测试浏览器",
    ]

    /// 子项在列表里显示的名字。不认识的分组直接用引擎给的名字。
    /// app：这一项属于哪个应用（见 AppLookup.entry），查到了就用应用的名字。
    static func title(for item: ScanItem, app: AppEntry? = nil) -> String {
        switch item.group {
        case "app_cache":
            return app?.name ?? item.name
        case "temp_cache":
            return systemCaches[item.name]?.title ?? app?.name ?? item.name
        case "drag_copy":
            return "拖放时留下的副本"
        case "derived_data":
            // Foo-abcdefghijklmnop → Foo
            if let dash = item.name.lastIndex(of: "-") { return String(item.name[..<dash]) }
            return item.name
        case "device_support":
            // 写明是目录：不写的话 Foundation 每次都要去磁盘上看一眼它是不是目录
            let platform = URL(fileURLWithPath: item.path, isDirectory: true).deletingLastPathComponent().lastPathComponent
                .replacingOccurrences(of: " DeviceSupport", with: "")
            return "\(platform) \(item.name)"
        case "simulator_cache": return "模拟器 · \(item.name)"
        case "xcode_cache": return "Xcode 缓存"
        case "npm": return "npm 缓存"
        case "cargo": return "Cargo 下载缓存"
        case "gradle": return "Gradle 缓存"
        case "bun": return "Bun 缓存"
        case "tool_cache", "dot_cache": return toolNames[item.name] ?? item.name
        case "poetry":
            switch item.name {
            case "cache": return "Poetry 缓存"
            case "artifacts": return "Poetry 安装包缓存"
            default: return "Poetry · \(item.name)"
            }
        default: return item.name
        }
    }

    /// 名字下面那行小字：是什么、在哪里、有什么要注意的。
    /// 查不到是哪个应用时标题就是 id，小字不再写一遍，改写它在哪里。
    static func subtitle(for item: ScanItem, app: AppEntry? = nil) -> String {
        switch item.group {
        case "derived_data": return "DerivedData"
        case "device_support": return "设备支持文件 · 再连设备时 Xcode 会重新拷贝"
        case "app_cache":
            return join(app?.name == nil ? PathText.abbreviate(item.path) : item.name, notice(for: item))
        case "volume_trash": return join("“\(volumeName(of: item.path))”上的废纸篓", notice(for: item))
        case "temp_cache":
            if let known = systemCaches[item.name] { return notice(for: item) ?? known.note }
            return join("临时缓存", app?.name == nil ? nil : item.name, notice(for: item))
        case "drag_copy":
            return join(age(of: item).map { "\($0)拖放文件时留下的" } ?? "拖放文件时留下的", notice(for: item) ?? "原文件不受影响")
        case _ where isModel(item):
            // 这句话不管别的模型勾没勾都要成立
            let shared = item.sharedBytes > 0 ? "另有 \(Bytes.format(item.sharedBytes)) 和别的模型共用，都删了才会腾出" : nil
            return join(modelSource(item), notice(for: item) ?? age(of: item).map { "\($0)有过变动" }, shared)
        default:
            // 不认识的分组：路径总是有的，引擎给了说明就放在前面
            return join(notice(for: item), PathText.abbreviate(item.path))
        }
    }

    /// 引擎给的说明里值得写在这一行上的。
    /// “正在运行”“正在使用”“有 AI 模型”已经有标签，说明放进标签的提示里；整个分类都一样的那句写在页面标题下面，不每行重复。
    static func notice(for item: ScanItem) -> String? {
        guard let reason = item.reason, !reason.isEmpty, !item.isRunning, !item.hasModels, reason != redownload else { return nil }
        return reason
    }

    /// 和引擎的 REDOWNLOAD（core/src/ai_models.rs）一致。对不上也没关系，只是每行都会写一遍。
    private static let redownload = "删了要用时得重新下载"

    private static func join(_ parts: String?...) -> String {
        parts.compactMap { $0 }.joined(separator: " · ")
    }

    /// 临时缓存里不属于哪个应用的几类。
    private static let systemCaches: [String: (title: String, note: String, symbol: String)] = [
        "clang": ("编译器模块缓存", "下次编译时会重新生成", "hammer.fill"),
        "com.apple.metal": ("着色器缓存", "应用第一次打开时会重新编译着色器，短暂变慢", "paintbrush.fill"),
        "com.apple.metalfe": ("着色器编译缓存", "应用第一次打开时会重新编译着色器，短暂变慢", "paintbrush.fill"),
    ]

    /// 模型的分组 → 是哪个软件下载的。和 gleam_core.h 里写的一致；多出来的分组按不认识的处理。
    private static let modelTools: [String: String] = [
        "huggingface": "Hugging Face", "lmstudio": "LM Studio", "torch": "PyTorch", "llamacpp": "llama.cpp",
        "whisper": "Whisper", "datalab": "Datalab", "ollama": "Ollama",
    ]

    static func isModel(_ item: ScanItem) -> Bool { modelTools[item.group] != nil }

    /// 哪来的：“Hugging Face 数据集”“LM Studio”。名字一样时靠它分辨。
    static func modelSource(_ item: ScanItem) -> String {
        guard let tool = modelTools[item.group] else { return PathText.abbreviate(item.path) }
        // Hugging Face 和 PyTorch 的缓存平常在 ~/.cache，改过设置的会另有一份在 ~/Library/Caches
        let place = ["huggingface", "torch"].contains(item.group) && item.path.contains("/Library/Caches/") ? " · ~/Library/Caches" : ""
        switch kind(of: item) {
        case .model: return tool + place
        case .dataset: return "\(tool) 数据集\(place)"
        case .space: return "\(tool) Space\(place)"
        }
    }

    private enum ModelKind { case model, dataset, space }

    /// “AI 模型”那一类里也有数据集和 Space（Hugging Face 都放在一个缓存里），不能都叫模型。
    private static func kind(of item: ScanItem) -> ModelKind {
        guard item.group == "huggingface", let folder = item.path.split(separator: "/").last else { return .model }
        return folder.hasPrefix("datasets--") ? .dataset : folder.hasPrefix("spaces--") ? .space : .model
    }

    /// 这几项合起来叫什么：“AI 模型”“数据集”“AI 模型和数据集”。
    static func noun(for items: [ScanItem]) -> String {
        let kinds = Set(items.map(kind(of:)))
        let names = [(ModelKind.model, "AI 模型"), (.dataset, "数据集"), (.space, "Space")].filter { kinds.contains($0.0) }.map(\.1)
        return names.count > 2 ? "AI 模型、数据集和 Space" : names.isEmpty ? "AI 模型" : names.joined(separator: "和")
    }

    /// 接在汉字后面的名词：英文开头的前面空一格。
    static func spaced(_ noun: String) -> String { noun.first?.isASCII == true ? " " + noun : noun }

    /// 上次变动离现在多久：“3 天前”“2 个月前”。引擎没给时间时是 nil。
    static func age(of item: ScanItem, now: Date = Date()) -> String? {
        guard let modified = item.modified else { return nil }
        let days = Int((now.timeIntervalSince1970 - Double(modified)) / 86400)
        switch days {
        case ..<1: return "今天"
        case ..<30: return "\(days) 天前"
        case ..<365: return "\(days / 30) 个月前"
        default: return "\(days / 365) 年前"
        }
    }

    /// 没有应用图标的行用哪个符号。
    static func symbol(for item: ScanItem) -> String {
        switch item.group {
        case "temp_cache": return systemCaches[item.name]?.symbol ?? "folder.fill"
        case "drag_copy": return "doc.on.doc.fill"
        case "derived_data": return "hammer.fill"
        case "device_support": return "iphone.gen3"
        case "simulator_cache": return "ipad.and.iphone"
        case "logs": return "doc.plaintext.fill"
        case "trash": return "doc.fill"
        case "npm", "tool_cache", "cargo", "gradle", "dot_cache", "bun", "poetry": return "shippingbox.fill"
        case "volume_trash": return "externaldrive.fill"
        case _ where isModel(item):
            return kind(of: item) == .dataset ? "tablecells.fill" : "brain"
        default: return "folder.fill"
        }
    }

    /// 这一项的图标和名字按哪个应用查；不属于哪个应用时是 nil。
    static func bundleID(for item: ScanItem) -> String? {
        guard item.group == "app_cache" || item.group == "temp_cache",
              systemCaches[item.name] == nil, item.name.contains(".") else { return nil }
        return item.name
    }

    /// /Volumes/<名字>/.Trashes/<uid>/… → <名字>。
    private static func volumeName(of path: String) -> String {
        let parts = URL(fileURLWithPath: path).pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : "其他磁盘"
    }
}

/// 显示用的路径：家目录换成 ~。设了 GLEAM_HOME（假家目录）时也按它换，演示时看起来和真的一样。
enum PathText {
    private static let homes: [String] = {
        var list: [String] = []
        if let fake = ProcessInfo.processInfo.environment["GLEAM_HOME"], fake.count > 1 {
            list.append(fake.hasSuffix("/") ? String(fake.dropLast()) : fake)
        }
        list.append(NSHomeDirectory())
        return list
    }()

    static func abbreviate(_ path: String) -> String {
        for h in homes where path == h || path.hasPrefix(h + "/") {
            return "~" + path.dropFirst(h.count)
        }
        return path
    }
}

/// 一个 bundle id 对应的应用名和图标。每个 id 一个对象，列表里每一行只观察自己那一个：
/// 后台一批批查完时只有查到的那几行刷新，不会每批都让整个列表重算。
@MainActor
@Observable
final class AppEntry {
    fileprivate(set) var name: String?
    fileprivate(set) var icon: CGImage?
}

/// 把 bundle id 换成应用名和图标，查过的记下来。
///
/// 查询（LaunchServices、读 Info.plist）和把图标画成位图都在后台线程做，主线程只读缓存：
/// 还没查到的先显示 bundle id 和文件夹图标，查到后那一行自己刷新。
/// 图标按列表里的实际像素大小（30 pt × 屏幕倍率）预先画好，进明细页时不用在主线程里解码、缩放系统图标。
@MainActor
final class AppLookup {
    static let shared = AppLookup()
    /// 图标在列表里的边长（pt），和 ItemRow 里的 frame 一致。
    nonisolated static let iconSide: CGFloat = 30

    /// 图标画成位图时用的屏幕倍率。
    private(set) var iconScale: CGFloat = 2
    private var entries: [String: AppEntry] = [:]
    /// 已经交给后台查过（或正在查）的 id，避免重复查。
    private var requested: Set<String> = []

    func entry(forBundleID id: String) -> AppEntry {
        if let e = entries[id] { return e }
        let e = AppEntry()
        entries[id] = e
        return e
    }

    func entry(for item: ScanItem) -> AppEntry? { Catalog.bundleID(for: item).map(entry(forBundleID:)) }

    /// 扫到应用缓存时就在后台把名字和图标查好（按列表的顺序，最上面的先查）；每查完一批交回主线程一次。
    func prefetch(_ items: [ScanItem]) {
        let todo = items.compactMap(Catalog.bundleID(for:)).filter { requested.insert($0).inserted }
        guard !todo.isEmpty else { return }
        // 按最清晰的那块屏幕来画；窗口换到 1 倍屏上时缩小一半，照样清楚。
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        Task.detached(priority: .utility) {
            var batch: [(id: String, name: String?, icon: CGImage?)] = []
            for (n, id) in todo.enumerated() {
                batch.append(Self.lookUp(id, scale: scale))
                if batch.count == 20 || n == todo.count - 1 {
                    let done = batch
                    batch = []
                    await MainActor.run { AppLookup.shared.store(done, scale: scale) }
                }
            }
        }
    }

    private func store(_ results: [(id: String, name: String?, icon: CGImage?)], scale: CGFloat) {
        iconScale = scale
        for r in results {
            let e = entry(forBundleID: r.id)
            if let name = r.name { e.name = name }
            if let icon = r.icon { e.icon = icon }
        }
    }

    /// 依次按哪些 id 去找应用。
    /// 临时缓存的目录名常常是辅助进程或扩展的 id：`com.x.app.helper.GPU`、`com.x.app.FinderSyncExt`，要找的是它们的主应用。
    nonisolated static func candidates(for id: String) -> [String] {
        var parts = id.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var list = [id]
        if let at = parts.firstIndex(where: { $0.lowercased() == "helper" || $0.lowercased().hasSuffix("-helper") }), at >= 2 {
            list.insert(parts[..<at].joined(separator: "."), at: 0)
        }
        // 再一层层往上找，至少留三段：两段的（com.google）是公司，不是应用
        while parts.count > 3 {
            parts.removeLast()
            let up = parts.joined(separator: ".")
            if !list.contains(up) { list.append(up) }
        }
        return list
    }

    /// 装在别的应用里面的（辅助进程、登录项）换成最外层那个应用。
    nonisolated static func outermostApp(_ url: URL) -> URL {
        let parts = url.pathComponents
        guard let i = parts.firstIndex(where: { $0.hasSuffix(".app") }), i < parts.count - 1 else { return url }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(parts[...i])), isDirectory: true)
    }

    /// 很多应用里都带着一份的运行环境。光凭它们的 id 说不出是哪个应用的。
    nonisolated private static let runtimes = ["org.jcef.jcef", "org.python.python", "com.github.electron", "org.chromium.chromium",
                                               "org.cef", "org.qt-project", "io.nwjs"]

    nonisolated private static func isRuntime(_ id: String) -> Bool {
        let id = id.lowercased()
        return runtimes.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// `id` 是不是 `app` 自己的东西：以它开头（com.google.Chrome.helper），或者同一家的（com.x.ego.lite 和 com.x.ego.helper）。
    /// com.github、io.github 下面各是各的，要多对上一段才算。
    nonisolated static func owns(_ app: String, _ id: String) -> Bool {
        let a = app.lowercased().split(separator: "."), b = id.lowercased().split(separator: ".")
        let same = zip(a, b).prefix { $0 == $1 }.count
        guard same >= 2 else { return false }
        return same == a.count || same >= (["com.github", "io.github"].contains(a[..<2].joined(separator: ".")) ? 3 : 2)
    }

    /// 这个 id 该算哪个应用的。`urls` 是系统里所有用这个 id 的应用，包括装在别的应用里面的。说不清时是 nil：
    /// 宁可只写 id，也不能告诉用户要删的是另一个应用的缓存。
    ///
    /// 以前一律换成最外层那个：Orange 里带着一份 Python.app，结果 Python 的缓存写成了 Orange 的。
    nonisolated static func owner(of id: String, among urls: [URL], bundleID: (URL) -> String?) -> URL? {
        // 自己就是一个独立的应用
        if let own = urls.first(where: { outermostApp($0).path == $0.path }) { return own }
        guard !urls.isEmpty, !isRuntime(id) else { return nil }
        let outer = Dictionary(urls.map { (outermostApp($0).path, outermostApp($0)) }, uniquingKeysWith: { a, _ in a })
        let owners = outer.values.compactMap { url in bundleID(url).flatMap { owns($0, id) ? (id: $0, url: url) : nil } }
        // 同一个应用装了两份没关系；是两个不同的应用就说不清
        if let first = owners.first { return owners.allSatisfy { $0.id == first.id } ? first.url : nil }
        // 装在别家的应用里：只有一家时用它自己的名字，好几家都有就说不清
        return outer.count == 1 ? urls.first : nil
    }

    /// 在后台线程查一个应用的名字，并把图标画成 (30 × scale) 像素见方的位图。
    nonisolated private static func lookUp(_ id: String, scale: CGFloat) -> (id: String, name: String?, icon: CGImage?) {
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            FrameMonitor.note(String(format: "lookup app main=%@ ms=%.1f", Thread.isMainThread ? "true" : "false",
                                     Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6))
        }
        guard let url = candidates(for: id).lazy.compactMap({ id in
            owner(of: id, among: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)) { Bundle(url: $0)?.bundleIdentifier }
        }).first else { return (id, nil, nil) }
        let bundle = Bundle(url: url)
        let name = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        // 每次都是新的 NSImage 实例，只在这个线程里用，不和别的线程共享
        let icon = render(NSWorkspace.shared.icon(forFile: url.path), side: Int((iconSide * scale).rounded()))
        return (id, name, icon)
    }

    /// 把系统图标画进一张正好这么大的位图（高质量插值，从最接近的那一档缩下来）。
    nonisolated private static func render(_ image: NSImage, side: Int) -> CGImage? {
        guard side > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        ns.imageInterpolation = .high
        NSGraphicsContext.current = ns
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}

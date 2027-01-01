import Darwin
import Foundation
import Observation
import SwiftUI

// 下载角落：直接看 ~/Downloads 的第一层，不用空间树，也就没有「多大才列」的门槛。
//
// 分五组，每项只进一组：没下完的 → 已解压过的压缩包 → 安装包 → 放了很久的 → 其他大文件。
// 时间按「放进来的日期」（ADDEDTIME）和「最近一次动过」算，不只看修改时间：实测 41% 的下载项，修改时间比放进来早一天以上。
// 文件夹自己的修改时间只说明第一层变没变：要连里面一起量完，才知道是不是真的很久没动，量完之前不下结论、不建议移走。
// 旁边有同名的文件夹不等于解压过：压缩包里的每个文件在文件夹里都有、大小一样（见 ZipPeek），才这么说。
// 解压过的，压缩包和文件夹只建议移走一个：建议压缩包，文件夹就不建议。
// 自己做的磁盘映像不是安装包：看不出是下载来的、也对不上装着的应用时，不建议移走。
// 「勾选建议项」和「勾选这一组」都要用户自己点；什么都不预先勾选。
// 放在这里的 .app 可能就是从这里打开用的：应用程序文件夹里已经有同一个应用、这一份又很久没开过，才当安装包看。

enum DownloadGroup: String, CaseIterable, Identifiable, Sendable {
    case installer, extracted, incomplete, stale, large
    var id: String { rawValue }

    var title: String {
        switch self {
        case .installer: return "安装包"
        case .extracted: return "已解压过的压缩包"
        case .incomplete: return "没下完的"
        case .stale: return "放了很久的"
        case .large: return "其他大文件"
        }
    }

    var detail: String {
        switch self {
        case .installer: return "装好之后就用不上了"
        case .extracted: return "旁边已经有解压好的文件夹"
        case .incomplete: return "下到一半停了，一天以上没有动静"
        case .stale: return "三个月以上没打开、没改过"
        case .large: return "最近放进来的，100 MB 以上"
        }
    }

    var symbol: String {
        switch self {
        case .installer: return "opticaldisc.fill"
        case .extracted: return "archivebox.fill"
        case .incomplete: return "arrow.down.circle.dotted"
        case .stale: return "hourglass"
        case .large: return "shippingbox.fill"
        }
    }

    var tint: Color {
        switch self {
        case .installer: return Color(hex: 0xD95926)
        case .extracted: return Color(hex: 0x199E70)
        case .incomplete: return Color(hex: 0xD55181)
        case .stale: return Color(hex: 0xC98500)
        case .large: return Color(hex: 0x3987E5)
        }
    }
}

struct DownloadItem: Identifiable, Equatable, Sendable {
    var path: String
    var name: String
    var isDir: Bool
    /// 按已分配块计。文件夹在量好之前是 0。
    var bytes: Int64
    var measured: Bool
    /// 文件夹里面最近一次改动（量过才有）。
    var inner: Int64 = 0
    var added: Int64
    var mtime: Int64
    var lastUsed: Int64
    var links: Int
    var dev: Int64
    var ino: UInt64
    /// 来源网站，或者放它进来的 App。自己做的、拷贝来的没有。
    var source: String?
    /// ZIP 里的文件在旁边同名的文件夹里都有、大小一样。
    var unpacked = false
    var hint: String?
    var group: DownloadGroup?
    /// 是一个应用，而且应用程序文件夹里已经装着同一个（按 bundle id 认）。
    var installedElsewhere = false
    /// 「勾选建议项」会不会勾它。
    var suggested = false

    var id: String { path }
    var activity: Int64 { max(added, mtime, lastUsed, inner) }

    /// 旁边的一个文件夹。
    struct Neighbor: Sendable {
        var name: String
        /// 是从旁边这个压缩包解压出来的。
        var from: String?
    }

    /// 判断进哪一组。文件夹量完之前不知道里面的情况：先不算「放了很久的」，量完再判断一次。
    /// - dirs: 第一层的文件夹，按小写的名字。
    mutating func classify(dirs: [String: Neighbor], installed: InstalledNames, now: Int64) {
        let day: Int64 = 86_400
        let ext = (name as NSString).pathExtension.lowercased()
        let sinceAdded = now - max(added, 0)
        // 多久没动过：放进来、改过、打开过，取最近的一次
        let idle = now - activity
        group = nil
        hint = nil
        suggested = false
        if Self.incompleteExts.contains(ext) {
            guard now - mtime > day else { return } // 可能还在下
            group = .incomplete
            suggested = sinceAdded >= 7 * day
        } else if unpacked, !isDir, let twin = Self.twin(name, dirs: dirs) {
            group = .extracted
            hint = "已解压到“\(twin.name)”"
            suggested = true
        } else if Self.installerExts.contains(ext) {
            group = .installer
            if let app = installed.match(name) { hint = app.count > 20 ? "可能已经装过" : "可能已经装过 \(app)" }
            // 名字对得上也等一天：刚下好的可能是新版本，还没来得及装
            suggested = idle >= (hint != nil ? 1 : 30) * day
            if hint == nil, source == nil, Self.imageExts.contains(ext) {
                hint = "说不准是不是安装包"
                suggested = false
            }
        } else if isApp, installedElsewhere, lastUsed == 0 || idle >= 30 * day {
            group = .installer
            hint = "应用程序里已经装着一份"
            suggested = true
        } else if idle > 90 * day {
            guard measured else { return }
            group = .stale
            // 从这里打开用过的应用不替用户勾；旁边有同名文件夹、又说不准是不是解压出来的，也不替用户勾
            let beside = Self.archiveExts.contains(ext) && !isDir ? Self.twin(name, dirs: dirs) : nil
            if beside != nil { hint = "旁边有同名文件夹" }
            suggested = idle >= (Self.archiveExts.contains(ext) ? 90 : 180) * day && !(isApp && lastUsed > 0) && beside == nil
            if isDir, let zip = dirs[name.lowercased()]?.from {
                hint = "从“\(zip)”解压出来的"
                suggested = false
            }
        } else if bytes >= 100_000_000 {
            group = .large
            if Self.archiveExts.contains(ext), !isDir, Self.twin(name, dirs: dirs) != nil { hint = "旁边有同名文件夹" }
        }
    }

    var isApp: Bool { isDir && name.lowercased().hasSuffix(".app") }

    static let incompleteExts: Set<String> = ["crdownload", "download", "part", "partial", "opdownload"]
    static let installerExts: Set<String> = ["dmg", "pkg", "mpkg", "xip", "iso", "exe", "msi", "apk"]
    /// 自己也会做的磁盘映像：备份、刻盘、加密的保险箱都是这几种。
    static let imageExts: Set<String> = ["dmg", "iso"]
    static let archiveExts: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst"]

    /// `foo.zip`、`foo.tar.gz` 旁边有没有叫 `foo`（或 `foo.app`）的文件夹。
    static func twin(_ name: String, dirs: [String: Neighbor]) -> Neighbor? {
        var stem = (name as NSString).deletingPathExtension
        if stem.lowercased().hasSuffix(".tar") { stem = (stem as NSString).deletingPathExtension }
        guard !stem.isEmpty else { return nil }
        return [stem, stem + ".app"].lazy.compactMap { dirs[$0.lowercased()] }.first
    }

    /// measuring：还在量。停下了的写「没量完」，不能让 0 B 看着像真的。
    func rowModel(now: Date, measuring: Bool) -> FileRowModel {
        let kind: RelativeDate.Kind = lastUsed > 0 && lastUsed == activity ? .opened : .added
        let when = kind == .opened ? lastUsed : (added > 0 ? added : mtime)
        var parts = [RelativeDate.text(Date(timeIntervalSince1970: TimeInterval(when)), kind: added > 0 || kind == .opened ? kind : .modified,
                                       now: now)]
        if let hint { parts.append(hint) } else if let source { parts.append("来自 \(source)") }
        if !measured { parts.append(measuring ? "正在算大小…" : "没量完") }
        return FileRowModel(path: path, name: name, bytes: bytes, dateText: parts.filter { !$0.isEmpty }.joined(separator: " · "),
                            symbol: isDir && group != .installer ? "folder.fill" : (group?.symbol ?? "doc.fill"),
                            badges: links > 1 && !isDir ? [.hardlink] : [])
    }
}

@MainActor
@Observable
final class DownloadsModel {
    enum Status: Equatable { case idle, reading, ready, denied, failed(String) }

    private(set) var status: Status = .idle
    /// 已经亮出来的分组（第一次看时一张一张来）。
    private(set) var revealed: [DownloadGroup] = []
    /// 有东西的组，组里按大小从大到小。
    private(set) var groups: [DownloadGroup: [DownloadItem]] = [:]
    private(set) var measuring = false
    /// 有的文件夹没量完就停下了。
    private(set) var unfinished = false
    /// 展开看全部的组（默认每组先给 5 行）。
    private(set) var opened: Set<DownloadGroup> = []
    static let preview = 5

    @ObservationIgnored let tools: ToolsModel
    /// 第一层的全部东西，算不算得进哪一组都在里面；移走的记在 gone，撤销时还认得。
    @ObservationIgnored private var all: [DownloadItem] = []
    @ObservationIgnored private var gone: Set<String> = []
    @ObservationIgnored private var beside: [String: DownloadItem.Neighbor] = [:]
    @ObservationIgnored private var installed = InstalledNames(names: [])
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var job: UInt64?
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var scannedAt = Date.distantPast
    /// 这一遍从什么时候开始读的（见 RemovalCandidate.asOf）。
    @ObservationIgnored private var readAt: Int64 = 0

    init(tools: ToolsModel) { self.tools = tools }

    static var folder: String { ToolEnv.home + "/Downloads" }

    var isBusy: Bool { status == .reading || measuring }
    var items: [DownloadItem] { revealed.flatMap { groups[$0] ?? [] } }
    var count: Int { items.count }
    var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    var suggested: [DownloadItem] { items.filter(\.suggested) }
    /// 标题右边的合计：有没量完的时是「至少」。
    var caption: String { measuring ? "正在算文件夹的大小…" : unfinished ? "\(count.formatted()) 项 · 没有扫完" : "\(count.formatted()) 项可以收拾" }

    /// 切到这一栏时：没看过，或者离上次看已经过了一会儿，就重新列一遍（通常不到 1 秒）。
    func appear() {
        guard !isBusy, status == .idle || status == .denied || Date().timeIntervalSince(scannedAt) > 60 else { return }
        scan()
    }

    func stop() {
        if let job { Job.cancel(job) }
        job = nil
    }

    func scan() {
        stop()
        work?.cancel()
        seq += 1
        let mine = seq
        let first = revealed.isEmpty
        withAnimation(.hit) { status = .reading }
        measuring = false
        work = Task { await run(mine, showOff: first) }
    }

    private func run(_ mine: Int, showOff: Bool) async {
        let folder = Self.folder
        let roots = ToolEnv.appRoots
        let began = MoveGate.nowNs()
        // 1. 列目录、分组（文件夹先不算大小）
        let listing = await Task.detached(priority: .userInitiated) { () -> Listing in
            let installed = InstalledNames.load(roots)
            return Listing.read(folder, installed: installed)
        }.value
        guard mine == seq, !Task.isCancelled else { return }
        scannedAt = Date()
        readAt = began
        if let e = listing.error {
            withAnimation(.hit) { status = e == EPERM || e == EACCES ? .denied : .failed(String(cString: strerror(e))) }
            tell(status == .denied ? "看不到下载文件夹" : "没能读出下载文件夹")
            return
        }
        gone = []
        unfinished = false
        all = listing.items
        beside = listing.dirs
        installed = listing.installed
        regroup(animated: !showOff)
        // 2. 文件夹的大小边量边补；同时把分组一张一张亮出来
        let dirs = all.filter { !$0.measured }.map(\.path)
        measuring = !dirs.isEmpty
        let job = Job.begin()
        self.job = job
        async let sizes = Self.measure(dirs, job: job)
        if showOff { await reveal(mine) } else { settleReveal() }
        let got = await sizes
        guard mine == seq else { return }
        self.job = nil
        for i in all.indices where !all[i].measured {
            guard let m = got[all[i].path] else { continue } // 停下了，没量到它：不猜
            all[i].measured = true
            all[i].bytes = m.bytes
            all[i].inner = m.newestMtime
        }
        measuring = false
        unfinished = all.contains { !$0.measured && !gone.contains($0.path) }
        regroup(animated: true)
        withAnimation(.hit) { status = .ready }
        settleReveal()
        tell(count > 0 ? "下载文件夹里 \(caption)，\(Bytes.format(bytes))" : unfinished ? "没有扫完" : "下载文件夹很清爽")
    }

    /// 说给旁白听：还看着这一栏时才说。
    private func tell(_ s: String) {
        if tools.current == .bulky { Speak.say(s) }
    }

    /// 量完了的那些。中途停下时没量完的不要：它们的数是偏小的。
    nonisolated private static func measure(_ dirs: [String], job: UInt64) async -> [String: Measured] {
        guard !dirs.isEmpty, let r = try? await ToolEngine.measure(paths: dirs, job: job) else { return [:] }
        return Dictionary(r.items.lazy.filter { !$0.missing && !$0.partial }.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// 按现在的样子重新分组。旁边的文件夹移走了，压缩包就不再是「已解压」；压缩包移走了，文件夹也不再是「从它解压出来的」。
    private func regroup(animated: Bool) {
        let now = Int64(Date().timeIntervalSince1970)
        var near = gone.isEmpty ? beside : beside.filter { !gone.contains(Self.folder + "/" + $0.value.name) }
        for zip in all where zip.unpacked && !gone.contains(zip.path) {
            if let d = DownloadItem.twin(zip.name, dirs: near) { near[d.name.lowercased()]?.from = zip.name }
        }
        var out: [DownloadGroup: [DownloadItem]] = [:]
        for i in all.indices where !gone.contains(all[i].path) {
            all[i].classify(dirs: near, installed: installed, now: now)
            if let g = all[i].group { out[g, default: []].append(all[i]) }
        }
        for g in out.keys { out[g]?.sort { ($0.bytes, $1.name) > ($1.bytes, $0.name) } }
        guard out != groups else { return }
        if animated { withAnimation(.hit) { groups = out } } else { groups = out }
    }

    /// 一组一组亮出来，每张间隔 0.34 秒，配 found（和智能清理同一个节奏）。
    private func reveal(_ mine: Int) async {
        for g in DownloadGroup.allCases where !(groups[g] ?? []).isEmpty {
            guard mine == seq, !Task.isCancelled else { return }
            Sound.playThen(.found, volume: 0.6) {
                withAnimation(.hit) { if !self.revealed.contains(g) { self.revealed.append(g) } }
            }
            try? await Task.sleep(for: .seconds(0.34))
        }
    }

    /// 顺序和 allCases 一致；量完大小才冒出来的组补上，空了的组去掉。
    private func settleReveal() {
        let want = DownloadGroup.allCases.filter { !(groups[$0] ?? []).isEmpty }
        if want != revealed { withAnimation(.hit) { revealed = want } }
    }

    // MARK: 勾选

    func candidate(_ it: DownloadItem) -> RemovalCandidate {
        RemovalCandidate(path: it.path, dev: it.dev, ino: it.ino, bytes: it.bytes, page: .bulky, asOf: readAt,
                         unpackedTo: it.group == .extracted ? DownloadItem.twin(it.name, dirs: beside).map { Self.folder + "/" + $0.name } : nil)
    }

    func toggle(_ it: DownloadItem, from rect: CGRect?, reduceMotion: Bool) {
        tools.basket.toggle(candidate(it), from: rect, reduceMotion: reduceMotion)
    }

    /// 一次放进多项；已经全在篮子里时全部拿出来。
    func toggle(_ items: [DownloadItem], from rect: CGRect? = nil, reduceMotion: Bool) {
        guard !items.isEmpty else { return }
        if items.allSatisfy({ tools.basket.contains($0.path) }) {
            Sound.play(.click, volume: 0.5)
            tools.basket.remove(paths: items.map(\.path))
        } else {
            let a = tools.basket.anchor
            tools.basket.add(items.map(candidate), from: rect ?? CGRect(x: a.midX - 60, y: max(120, a.minY - 260), width: 120, height: 26),
                             reduceMotion: reduceMotion)
        }
    }

    func open(_ g: DownloadGroup, _ on: Bool) {
        Sound.play(.click, volume: 0.5)
        withAnimation(.hit) { if on { opened.insert(g) } else { opened.remove(g) } }
    }

    // MARK: 移走、放回（由 BulkyModel 转来）

    func follow(_ change: SpaceChange) {
        guard status != .idle, change.left || change.back else { return }
        var hit = false
        if change.left {
            for it in all where change.covering.covers(it.path) { hit = gone.insert(it.path).inserted || hit }
        } else {
            let back = gone.filter(change.covering.covers)
            gone.subtract(back)
            hit = !back.isEmpty
            // 放回了一样没见过的（从「移走记录」里）：重新列一遍才知道它算哪一组
            let known = Set(all.map(\.path))
            if change.items.contains(where: { ($0.path as NSString).deletingLastPathComponent == Self.folder && !known.contains($0.path) }) {
                scannedAt = .distantPast
                if tools.current == .bulky, !isBusy { return scan() }
            }
        }
        // 第一层的文件夹里面少了、多了东西（在别的页动的）：大小跟着变
        for i in all.indices where all[i].isDir && all[i].measured {
            let d = change.delta(inside: all[i].path)
            guard d != 0 else { continue }
            all[i].bytes = max(0, all[i].bytes + d)
            hit = true
        }
        guard hit else { return }
        regroup(animated: true)
        settleReveal()
    }

    /// `downloads:<步骤>`：suggest（勾选建议项）、group:<组>、open:<组>、scan。
    func autopilot(_ args: [String]) async {
        let g = args.count > 1 ? DownloadGroup(rawValue: args[1]) : nil
        switch args.first {
        case "suggest": toggle(suggested, reduceMotion: false)
        case "all": toggle(revealed.flatMap { groups[$0] ?? [] }, reduceMotion: false)
        case "group": if let g { toggle(groups[g] ?? [], reduceMotion: false) }
        case "open": if let g { open(g, true) }
        case "scan": scan()
        default: break
        }
        // 刚切过来时等分组亮完
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if !isBusy, status != .idle { break }
        }
    }

    // MARK: 读目录

    struct Listing: Sendable {
        var items: [DownloadItem] = []
        /// 第一层所有的文件夹（按小写的名字），找「旁边有没有解压好的」用。
        var dirs: [String: DownloadItem.Neighbor] = [:]
        var installed = InstalledNames(names: [])
        var error: Int32?

        /// 直接放在这里的应用：应用程序文件夹里有没有同一个，上次什么时候打开（Spotlight 记得比扩展属性全）。
        private static func noteApps(_ items: inout [DownloadItem]) {
            let apps = items.indices.filter { items[$0].isApp }
            guard !apps.isEmpty else { return }
            let ids = apps.map { AppInventory.infoDictionary(items[$0].path)?["CFBundleIdentifier"] as? String ?? "" }
            let places = AppCopies.find(ids)
            let roots = ToolEnv.appRoots.map { $0 + "/" }
            for (i, id) in zip(apps, ids) {
                items[i].installedElsewhere = places[id.lowercased()]?.contains { p in roots.contains { p.hasPrefix($0) } } ?? false
                if let used = AppInventory.lastUsed(items[i].path) { items[i].lastUsed = max(items[i].lastUsed, Int64(used.timeIntervalSince1970)) }
            }
        }

        /// 只读第一层：lstat 加几个扩展属性，不打开文件内容，不进符号链接，跳过只在云端的。
        static func read(_ folder: String, installed: InstalledNames) -> Listing {
            var out = Listing()
            out.installed = installed
            guard let d = opendir(folder) else {
                out.error = errno
                return out
            }
            defer { closedir(d) }
            var items: [DownloadItem] = []
            while let e = readdir(d) {
                let name = withUnsafePointer(to: e.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(e.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                guard !name.hasPrefix("."), name != "Icon\r" else { continue }
                let path = folder + "/" + name
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                let type = st.st_mode & S_IFMT
                let isDir = type == S_IFDIR
                let added = LastUsedLoader.added(path) ?? Int64(st.st_ctimespec.tv_sec)
                if isDir { out.dirs[name.lowercased()] = .init(name: name) }
                guard isDir || type == S_IFREG, st.st_flags & 0x4000_0000 == 0 else { continue } // SF_DATALESS
                items.append(DownloadItem(path: path, name: name, isDir: isDir, bytes: isDir ? 0 : Int64(st.st_blocks) * 512,
                                          measured: !isDir, added: added,
                                          mtime: Int64(st.st_mtimespec.tv_sec), lastUsed: LastUsedLoader.lastUsed(path) ?? 0,
                                          links: Int(st.st_nlink), dev: Int64(st.st_dev), ino: UInt64(st.st_ino)))
            }
            noteApps(&items)
            for i in items.indices where !items[i].isDir && (items[i].name as NSString).pathExtension.lowercased() == "zip" {
                if let d = DownloadItem.twin(items[i].name, dirs: out.dirs) { items[i].unpacked = ZipPeek.unpacked(items[i].path, into: folder + "/" + d.name) }
            }
            let now = Int64(Date().timeIntervalSince1970)
            for i in items.indices {
                items[i].classify(dirs: out.dirs, installed: installed, now: now) // 正式分组在 regroup，这里只为少读几个来源
                // 来源只给会列出来的读
                if items[i].group != nil || items[i].isDir {
                    items[i].source = LastUsedLoader.sourceHost(items[i].path) ?? LastUsedLoader.quarantineAgent(items[i].path)
                }
            }
            out.items = items
            return out
        }
    }
}

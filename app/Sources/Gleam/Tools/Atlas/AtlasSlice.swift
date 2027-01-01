import Foundation

// 空间星图一屏的原始数据：以某个文件夹为焦点、向外最多 4 层的切片（gleam_index_slice 拷成的 IndexSlice），
// 加上它的路径、以及右侧清单要用的那一层子项。算好之后不再改动，后台线程之间随便传。

/// 清单里的一行（焦点的一个直接子项）。
struct AtlasRow: Identifiable, Hashable, Sendable {
    /// 树上的节点；「其余 N 项」没有节点，用 IndexSlice.restID。
    var id: UInt32
    var name: String
    /// 给人看的名字（「Library」写成「资源库」）；拼路径用 name。
    var title: String
    var bytes: Int64
    var files: Int64
    var mtime: UInt32
    var kind: NodeKind
    var flags: NodeFlags
    var typeClass: TypeClass
    /// 占焦点的比例，0…1。
    var share: Double
    /// 和环上同一个颜色键（没画出来的项也有）。
    var key: AtlasKey
    /// 清单里的座位号，当作视图的身份。换一层时按位置沿用旧的行（只更新内容，不拆掉重建，省下十几毫秒）；
    /// 同一层里移走、撤销、换排序时跟着节点走，行才会滑到新位置。
    var slot = 0

    static func seated(_ rows: [AtlasRow], after old: [AtlasRow], sameLevel: Bool) -> [AtlasRow] {
        var out = rows
        guard sameLevel else {
            for i in out.indices { out[i].slot = i }
            return out
        }
        var seats: [UInt32: Int] = [:]
        for r in old { seats[r.id] = r.slot }
        var free = (old.map(\.slot).max() ?? -1) + 1
        for i in out.indices {
            if let s = seats[out[i].id] { out[i].slot = s } else {
                out[i].slot = free
                free += 1
            }
        }
        return out
    }

    var isRest: Bool { kind == .rest }
    var actionable: Bool { AtlasText.movable(flags) }
    var enterable: Bool { kind.isContainer && !isRest }
}

/// 标准文件夹在访达里的中文名。系统语言是中文时访达就这么显示，星图跟它一致。
/// 用固定的表，不问系统：`displayName(atPath:)` 会去读文件夹里的 .localized，碰到桌面、文稿会弹授权框。
enum AtlasNames {
    private static let home = ["Desktop": "桌面", "Documents": "文稿", "Downloads": "下载", "Library": "资源库", "Movies": "影片",
                               "Music": "音乐", "Pictures": "图片", "Public": "公共", "Applications": "应用程序", ".Trash": "废纸篓"]
    private static let disk = ["Applications": "应用程序", "Library": "资源库", "System": "系统", "Users": "用户"]
    private static let on = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false

    private static let cloudDocs = "com~apple~CloudDocs"

    static func known(_ name: String) -> Bool { on && (home[name] != nil || disk[name] != nil || name == cloudDocs) }

    static func title(_ name: String, in parent: String) -> String {
        guard on else { return name }
        if parent == ToolEnv.home { return home[name] ?? name }
        if name == cloudDocs, parent == ToolEnv.home + "/Library/Mobile Documents" { return "iCloud 云盘" }
        if parent == "/" || parent == "/System/Volumes/Data" { return disk[name] ?? name }
        return name
    }

    /// 查找时认得的中文名：打「影」「影片」都能找到 Movies。返回那几个文件夹的完整路径。
    static func paths(matching q: String) -> [String] {
        guard on, !q.isEmpty else { return [] }
        let hits = home.filter { $0.value.localizedCaseInsensitiveContains(q) }.map { ToolEnv.home + "/" + $0.key }
            + disk.filter { $0.value.localizedCaseInsensitiveContains(q) }.map { "/" + $0.key }
            + ("iCloud 云盘".localizedCaseInsensitiveContains(q) ? [ToolEnv.home + "/Library/Mobile Documents/" + cloudDocs] : [])
        return hits.sorted()
    }

    static func title(path: String) -> String {
        let p = path as NSString
        return title(p.lastPathComponent, in: p.deletingLastPathComponent)
    }
}

/// 某个焦点下、向外 4 层的切片。
struct AtlasSlice: Sendable {
    var raw: IndexSlice
    /// 焦点节点。
    var node: UInt32
    /// 焦点的完整路径（整个磁盘模式下已经按 firmlink 映射）。
    var path: String

    var count: Int { raw.count }
    var bytes: Int64 { Int64(clamping: raw.focusBytes) }

    func bytes(_ i: Int) -> Int64 { Int64(clamping: raw.bytes[i]) }

    /// 给人看的名字：家目录里的标准文件夹写成访达里的中文名。拼路径、按名字对节点时一律用 name。
    func title(_ i: Int) -> String {
        let n = name(i)
        let k = raw.nodeKind(i)
        guard AtlasNames.known(n), k.isContainer || k == .denied || k == .locked, let p = self.path(of: i) else { return n }
        return AtlasNames.title(n, in: (p as NSString).deletingLastPathComponent)
    }

    /// 引擎给「其余」行的名字是空的，这里补上。
    func name(_ i: Int) -> String {
        let k = raw.nodeKind(i)
        if k == .rest { return "其余 \(raw.rest[i].formatted()) 项" }
        let n = raw.name(i)
        if k == .smallFiles, n.isEmpty { return "\(raw.files[i].formatted()) 个小文件" }
        return n
    }

    /// 从焦点的直接子项一路到第 i 行（含）的行号。
    func chain(_ i: Int) -> [Int] {
        var out: [Int] = []
        var c = i
        while c > 0 {
            out.append(c)
            let p = raw.parent[c]
            guard p != IndexSlice.noParent else { break }
            c = Int(p)
        }
        return out.reversed()
    }

    /// 第 i 行的完整路径（由焦点路径和各级名字拼成）。汇总行没有路径。
    func path(of i: Int) -> String? {
        let k = raw.nodeKind(i)
        guard k != .rest, k != .smallFiles else { return nil }
        var p = path == "/" ? "" : path
        for r in chain(i) { p += "/" + raw.name(r) }
        return p.isEmpty ? "/" : p
    }

    /// 占上一层的比例。
    func share(_ i: Int) -> Double {
        let p = raw.parent[i]
        guard p != IndexSlice.noParent, raw.bytes[Int(p)] > 0 else { return 1 }
        return Double(raw.bytes[i]) / Double(raw.bytes[Int(p)])
    }
}

/// 清单这一次怎么动：座位号 → 原来在第几行减去现在第几行，还有新冒出来的行。
struct AtlasSlide: Equatable {
    var tick = 0
    var moved: [Int: Int] = [:]
    var born: Set<Int> = []
    var at: Double = 0
}

/// 类型的中文名（信息卡、旁白用）。
enum AtlasText {
    /// 能放进移走篮。只在云端的不行：移走它腾不出空间，还会把云端那份也移走。
    static func movable(_ flags: NodeFlags) -> Bool { flags.contains(.actionable) && !flags.contains(.dataless) }

    static func kind(_ k: NodeKind, _ t: TypeClass, _ flags: NodeFlags) -> String {
        if flags.contains(.dataless) { return "只在云端" }
        switch k {
        case .dir: return flags.contains(.smartRoot) ? "缓存文件夹" : "文件夹"
        case .package: return flags.contains(.managedLibrary) ? "资料库" : t == .app ? "应用" : "包"
        case .file: return t == .other ? "文件" : t.title
        case .smallFiles: return "小文件汇总"
        case .denied: return "没有权限"
        case .locked: return "需要授权"
        case .mount: return "另一个磁盘"
        case .cloud: return "在云端"
        case .symlink: return "链接"
        case .rest: return "汇总"
        }
    }

    static func symbol(_ k: NodeKind, _ t: TypeClass, _ flags: NodeFlags) -> String {
        if flags.contains(.dataless) { return "icloud" }
        switch k {
        case .dir: return "folder.fill"
        case .package: return flags.contains(.managedLibrary) ? "photo.stack.fill" : t == .app ? "app.fill" : "shippingbox.fill"
        case .file: return t.symbol
        case .smallFiles: return "circle.dotted"
        case .denied, .locked: return "lock.fill"
        case .mount: return "externaldrive.fill"
        case .cloud: return "icloud"
        case .symlink: return "arrowshape.turn.up.right.fill"
        case .rest: return "ellipsis"
        }
    }

    /// 大小不知道：没有权限进去，引擎给的 0 不是真的 0。
    static func unknown(_ k: NodeKind, _ bytes: Int64) -> Bool { bytes == 0 && (k == .denied || k == .locked) }

    /// 清单、信息卡上写大小的地方。不知道的、不在这台 Mac 上的不写成 0 B。
    static func size(_ k: NodeKind, _ flags: NodeFlags, _ bytes: Int64) -> String {
        guard bytes == 0 else { return Bytes.format(bytes) }
        if flags.contains(.dataless) || k == .cloud { return "在云端" }
        switch k {
        case .denied: return "读不了"
        case .locked: return "需要授权"
        case .mount: return "另一个磁盘"
        default: return Bytes.format(bytes)
        }
    }

    /// 旁白念的大小：不知道的说不知道。
    static func spokenSize(_ k: NodeKind, _ flags: NodeFlags, _ bytes: Int64, share: Double, of level: String) -> String {
        unknown(k, bytes) ? "\(size(k, flags, bytes))，不知道有多大" : "\(size(k, flags, bytes))，占\(level) \(percent(share))"
    }

    static func percent(_ s: Double) -> String {
        if s >= 0.995 { return "100%" }
        if s >= 0.1 { return "\(Int((s * 100).rounded()))%" }
        if s >= 0.001 { return String(format: "%.1f%%", s * 100) }
        return "不到 0.1%"
    }

    static func modified(_ mtime: UInt32) -> String {
        mtime == 0 ? "" : RelativeDate.ago(Date(timeIntervalSince1970: TimeInterval(mtime))) + "改动"
    }

    static func files(_ n: Int64) -> String { "\(n.formatted(.number.grouping(.automatic))) 个文件" }

    /// 不能放进移走篮的原因；能放时是 nil。
    static func refusal(kind: NodeKind, flags: NodeFlags, path: String?, scope: IndexScope) -> String? {
        if movable(flags) { return nil }
        if flags.contains(.dataless) { return "内容只在云端，不占本机空间" }
        switch kind {
        case .rest, .smallFiles: return "这是汇总，进到文件夹里才能单独挑"
        case .denied: return "没有权限读取它"
        case .locked: return "先授权，才能看到里面"
        case .mount: return "这是另一个磁盘"
        case .cloud: return "内容在云端，不占本地空间"
        default: break
        }
        if flags.contains(.inTrash) { return "已经在废纸篓里了" }
        if flags.contains(.managedLibrary) { return "请在“照片”“音乐”等 App 里管理这个资料库" }
        if flags.contains(.insidePackage) { return "在应用或资料库包里面，请整体处理" }
        if flags.contains(.lossyName) { return "文件名里有无法识别的字符，请在访达里处理" }
        if flags.contains(.cloud) { return "云盘里的东西请在访达里处理" }
        let home = ToolEnv.home
        guard let path else { return "这里只能查看" }
        guard path.hasPrefix(home + "/") else { return "个人文件夹以外的东西只能查看" }
        return ToolEngine.refusal(path) ?? "系统或账户需要它，Gleam 不会动"
    }
}

import Foundation

// gleam_tools.h 各函数输入、输出、事件的 Codable 结构体。
// JSON 一律是 snake_case，解码器、编码器在 ToolJSON 里统一转换成 Swift 的 camelCase。
// 引擎少给了某个计数字段时按 0 / false / 空数组处理（@Lenient），不让整份结果解码失败。

// MARK: - 宽松解码

/// 缺了就取默认值的字段类型。
protocol LenientDefault { static var lenientDefault: Self { get } }
extension Int: LenientDefault { static var lenientDefault: Int { 0 } }
extension UInt8: LenientDefault { static var lenientDefault: UInt8 { 0 } }
extension Int64: LenientDefault { static var lenientDefault: Int64 { 0 } }
extension UInt64: LenientDefault { static var lenientDefault: UInt64 { 0 } }
extension UInt32: LenientDefault { static var lenientDefault: UInt32 { 0 } }
extension Bool: LenientDefault { static var lenientDefault: Bool { false } }
extension String: LenientDefault { static var lenientDefault: String { "" } }
extension Array: LenientDefault { static var lenientDefault: [Element] { [] } }
extension Dictionary: LenientDefault { static var lenientDefault: [Key: Value] { [:] } }

/// JSON 里缺这个键（或是 null）时取类型的默认值。
@propertyWrapper
struct Lenient<T: Codable & LenientDefault & Sendable & Hashable>: Codable, Sendable, Hashable {
    var wrappedValue: T
    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        wrappedValue = c.decodeNil() ? T.lenientDefault : try c.decode(T.self)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode<T>(_ type: Lenient<T>.Type, forKey key: Key) throws -> Lenient<T> {
        try decodeIfPresent(type, forKey: key) ?? Lenient(wrappedValue: T.lenientDefault)
    }
}

// MARK: - 节点

/// 空间树节点的种类（gleam_slice_row.kind、query 结果里的 kind）。
enum NodeKind: UInt8, Codable, Sendable {
    case dir = 0, file, smallFiles, denied, mount, cloud, locked, package, symlink, rest
    var isContainer: Bool { self == .dir || self == .package }
}

/// 节点 flags（低 14 位）。slice 行里另有 0x4000 actionable、0x8000 has_more_depth。
struct NodeFlags: OptionSet, Codable, Sendable, Hashable {
    let rawValue: UInt32
    init(rawValue: UInt32) { self.rawValue = rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UInt32.self) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    static let package = NodeFlags(rawValue: 1)
    static let insidePackage = NodeFlags(rawValue: 2)
    static let multiLink = NodeFlags(rawValue: 4)
    static let hardlinkDup = NodeFlags(rawValue: 8)
    static let lossyName = NodeFlags(rawValue: 16)
    static let hasDenied = NodeFlags(rawValue: 32)
    static let removed = NodeFlags(rawValue: 64)
    static let cloud = NodeFlags(rawValue: 128)
    static let dataless = NodeFlags(rawValue: 256)
    static let managedLibrary = NodeFlags(rawValue: 512)
    static let smartRoot = NodeFlags(rawValue: 1024)
    static let inTrash = NodeFlags(rawValue: 2048)
    static let tooDeep = NodeFlags(rawValue: 4096)
    static let truncatedHere = NodeFlags(rawValue: 8192)
    /// 只出现在 slice 行里。
    static let actionable = NodeFlags(rawValue: 0x4000)
    static let hasMoreDepth = NodeFlags(rawValue: 0x8000)
}

/// kinds.rs 的 type_class。
enum TypeClass: UInt8, Codable, Sendable, CaseIterable {
    case other = 0, video, image, audio, document, archive, app, dev, cacheLog, vm

    var title: String {
        switch self {
        case .other: return "其他"
        case .video: return "视频"
        case .image: return "图片"
        case .audio: return "音频"
        case .document: return "文稿"
        case .archive: return "压缩包与映像"
        case .app: return "应用"
        case .dev: return "开发"
        case .cacheLog: return "缓存与日志"
        case .vm: return "虚拟机"
        }
    }

    var symbol: String {
        switch self {
        case .other: return "doc.fill"
        case .video: return "film.fill"
        case .image: return "photo.fill"
        case .audio: return "waveform"
        case .document: return "doc.text.fill"
        case .archive: return "archivebox.fill"
        case .app: return "app.fill"
        case .dev: return "hammer.fill"
        case .cacheLog: return "tray.full.fill"
        case .vm: return "cpu.fill"
        }
    }
}

// MARK: - 空间树：建树

struct IndexBuildRequest: Encodable, Sendable {
    var root: String
    var home: String
    /// home | disk | folder
    var mode: String
    var job: UInt64
    /// 单独成节点的最小尺寸。重影文件最小可以选「≥ 1 MB」（1,000,000 字节），不能比它大：差的那一点文件会没人比对，也没人说。
    var keepFileMin: Int64 = 1_000_000
    var maxNodes: Int = 3_000_000
    var lockedRoots: [String] = []
    var skipCloud: Bool = false
    /// 中途停下时仍然把扫到的部分建成树（结果 cancelled、partial 都是 true，并且带句柄）。
    var keepPartial: Bool = true
}

/// `index_progress` 事件，约 30 Hz。
struct IndexProgressEvent: Codable, Sendable, Hashable {
    /// 一级子项下面最大的几个文件夹（星图扫描时第二圈用）。
    struct Kid: Codable, Sendable, Hashable {
        var name: String
        @Lenient var bytes: Int64
        @Lenient var files: Int64
        @Lenient var done: Bool
    }
    struct Top: Codable, Sendable, Hashable {
        var name: String
        @Lenient var bytes: Int64
        @Lenient var files: Int64
        @Lenient var done: Bool
        /// dir、file 等；没有就当文件夹。
        var kind: String?
        @Lenient var kids: [Kid]
    }
    /// walk | finalize；老引擎没有这个字段。
    var stage: String?
    @Lenient var files: Int64
    @Lenient var dirs: Int64
    @Lenient var bytes: Int64
    @Lenient var denied: Int64
    @Lenient var path: String
    @Lenient var top: [Top]
}

/// `index_top_done` 事件：根目录的某个直接子项扫完了。
struct IndexTopDoneEvent: Codable, Sendable, Hashable {
    var name: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    var kind: String?
}

struct IndexBuildResult: Codable, Sendable, Hashable {
    struct Locked: Codable, Sendable, Hashable {
        var path: String
        @Lenient var reason: String
    }
    /// 取消时没有句柄（keepPartial 时例外：有句柄，partial 为 true）。
    var handle: UInt64?
    @Lenient var root: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    @Lenient var dirs: Int64
    @Lenient var nodes: Int64
    @Lenient var denied: Int64
    @Lenient var locked: [Locked]
    @Lenient var dataless: Int64
    @Lenient var mounts: Int64
    @Lenient var truncated: Bool
    @Lenient var memoryBytes: Int64
    @Lenient var elapsedMs: Int64
    @Lenient var cancelled: Bool
    /// 没扫完就停下的树：数字只包括扫到的部分。
    @Lenient var partial: Bool
    /// 小于它的文件没有单独成节点（树裁剪过时会比 keepFileMin 大）。
    @Lenient var floor: Int64
    /// 所在卷的总容量、可用空间（星图的图例用，引擎没给时是 0）。
    @Lenient var volumeTotal: Int64
    @Lenient var volumeFree: Int64
}

// MARK: - 空间树：查询

/// gleam_index_query 的输入。只填和 q 有关的字段，其余是 nil（编码时省略）。
struct IndexQuery: Encodable, Sendable {
    var handle: UInt64
    /// info | paths | files | find | peek | relocate | trash_sweep | evicted | stats
    var q: String
    var ids: [UInt32]?
    var query: String?
    var limit: Int?
    // files
    var minBytes: Int64?
    /// 只看这个节点下面（引擎一次只收一个节点）。
    var under: UInt32?
    var includeLibrary: Bool?
    var includeCloud: Bool?
    /// unix 秒；只要「最近一次动过」（上次打开、修改、放进来三者取最晚）早于它的。
    var touchedBefore: Int64?
    var kinds: [String]?
    // relocate
    var items: [TreeMove]?

    static func info(_ h: UInt64, _ ids: [UInt32]) -> IndexQuery { IndexQuery(handle: h, q: "info", ids: ids) }
    static func paths(_ h: UInt64, _ ids: [UInt32]) -> IndexQuery { IndexQuery(handle: h, q: "paths", ids: ids) }
    static func find(_ h: UInt64, _ text: String, limit: Int = 50) -> IndexQuery {
        IndexQuery(handle: h, q: "find", query: text, limit: limit)
    }
    /// 现场读一个文件夹（或「小文件汇总」节点）的第一层：看汇总里到底有什么。
    static func peek(_ h: UInt64, _ id: UInt32, limit: Int = 500) -> IndexQuery {
        IndexQuery(handle: h, q: "peek", ids: [id], limit: limit)
    }
    /// 东西换了地方，树跟着改（见 core/src/index/relocate.rs）。
    static func relocate(_ h: UInt64, _ items: [TreeMove]) -> IndexQuery { IndexQuery(handle: h, q: "relocate", items: items) }
    /// 对照废纸篓里还剩什么，清倒掉的从树上去掉。
    static func trashSweep(_ h: UInt64) -> IndexQuery { IndexQuery(handle: h, q: "trash_sweep") }
    static func evicted(_ h: UInt64, _ ids: [UInt32]) -> IndexQuery { IndexQuery(handle: h, q: "evicted", ids: ids) }
    static func stats(_ h: UInt64) -> IndexQuery { IndexQuery(handle: h, q: "stats") }
    static func files(_ h: UInt64, minBytes: Int64, under: UInt32? = nil, includeLibrary: Bool = false,
                      includeCloud: Bool = false, touchedBefore: Int64? = nil, kinds: [String]? = nil,
                      limit: Int = 2000) -> IndexQuery {
        IndexQuery(handle: h, q: "files", limit: limit, minBytes: minBytes, under: under,
                   includeLibrary: includeLibrary, includeCloud: includeCloud,
                   touchedBefore: touchedBefore, kinds: kinds)
    }
}

/// 换了地方的一项。没有 from：只是到了新地方；没有 to：从树上消失。
struct TreeMove: Encodable, Sendable, Hashable {
    var from: String?
    var to: String?
    var ino: UInt64 = 0
    /// 已分配。没有就用树上的数。
    var bytes: Int64?
    var files: Int64 = 0
    var dir = false

    func going(from: String?, to: String?) -> TreeMove {
        var m = self
        (m.from, m.to) = (from, to)
        return m
    }
}

/// `info` 的一项。
struct NodeInfo: Codable, Sendable, Hashable, Identifiable {
    var id: UInt32
    var path: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    var kind: NodeKind
    var flags: NodeFlags
    @Lenient var mtime: Int64
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
    var len: Int64?
    var added: Int64?
    var typeClass: UInt8?
    var domType: UInt8?
    /// 按路径规则能不能移到废纸篓。
    var actionable: Bool?
    /// 直接子项个数。
    var children: Int?
}

/// `peek` 的一项。id 是它在树里的节点；并进汇总里的没有节点，是 nil。
struct PeekItem: Codable, Sendable, Hashable, Identifiable {
    /// 树里的节点编号。
    var node: UInt32?
    var path: String
    @Lenient var name: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    var kind: NodeKind
    var flags: NodeFlags
    @Lenient var mtime: Int64
    @Lenient var added: Int64
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
    var typeClass: UInt8?
    @Lenient var actionable: Bool
    var id: String { path }

    private enum CodingKeys: String, CodingKey {
        case node = "id", path, name, bytes, files, kind, flags, mtime, added, dev, ino, typeClass, actionable
    }
}

struct PeekResult: Codable, Sendable, Hashable {
    @Lenient var path: String
    @Lenient var items: [PeekItem]
    @Lenient var total: Int64
    @Lenient var totalBytes: Int64
    @Lenient var limited: Bool
    @Lenient var generation: UInt32
}

struct InfoResult: Codable, Sendable { @Lenient var items: [NodeInfo] }
struct PathsResult: Codable, Sendable { @Lenient var paths: [String] }

/// `find` 的一项（find 的结果是顶层数组）。
struct FindHit: Codable, Sendable, Hashable, Identifiable {
    var id: UInt32
    var path: String
    @Lenient var bytes: Int64
    var kind: NodeKind
}

/// `files` 的一项（大件旧物）。
struct BigFile: Codable, Sendable, Hashable, Identifiable {
    var id: UInt32
    var path: String
    @Lenient var bytes: Int64
    @Lenient var len: Int64
    @Lenient var mtime: Int64
    @Lenient var added: Int64
    /// video | installer | archive | vm | raw | audio | package | other
    @Lenient var kind: String
    var flags: NodeFlags
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
    /// 上次打开（unix 秒）；系统没有记录时是 nil。
    var lastUsed: Int64?
    /// 最近一次动过 = max(上次打开, 修改, 放进来)。
    var activity: Int64?
    var actionable: Bool?

    /// 列表里显示的日期和它是哪一种：有「上次打开」就用它，否则用修改时间。
    var shownDate: (date: Date, kind: RelativeDate.Kind) {
        if let u = lastUsed, u > 0 { return (Date(timeIntervalSince1970: TimeInterval(u)), .opened) }
        return (Date(timeIntervalSince1970: TimeInterval(mtime)), .modified)
    }
}

struct FilesResult: Codable, Sendable, Hashable {
    @Lenient var generation: UInt32
    @Lenient var items: [BigFile]
    @Lenient var matched: Int64
    @Lenient var matchedBytes: Int64
    /// kind → [个数, 字节数]
    @Lenient var byKind: [String: [Int64]]
    /// 树不全（没扫完、节点太多）：可能漏掉了东西。
    @Lenient var truncated: Bool
    /// 结果超过 limit，只给了最大的那些。
    @Lenient var limited: Bool
    /// 没有权限进去的文件夹：里面有什么不知道。最多给 20 个路径和它们的编号。
    @Lenient var unreadableCount: Int64
    @Lenient var unreadable: [String]
    @Lenient var unreadableIds: [UInt32]
}

/// relocate、trash_sweep、evicted 之后树是什么样。
struct TreeChange: Codable, Sendable, Hashable {
    @Lenient var rootBytes: Int64
    /// 家目录的废纸篓在树上占多少（不在扫描范围里时是 0）。
    @Lenient var trashBytes: Int64
    @Lenient var generation: UInt32
    /// 删掉的里面有小的硬链接，减掉的不一定都腾出来了。
    @Lenient var unsure: Bool
    /// trash_sweep：废纸篓里没有了的（原来的路径）。
    @Lenient var gone: [String]
}

struct StatsResult: Codable, Sendable, Hashable {
    @Lenient var nodes: Int64
    @Lenient var memoryBytes: Int64
    @Lenient var trashBytes: Int64
    @Lenient var generation: UInt32
    @Lenient var truncated: Bool
}

// MARK: - 空间树：二进制切片（gleam_slice）

/// gleam_index_slice 的输入。
struct SliceRequest: Encodable, Sendable {
    var handle: UInt64
    var node: UInt32
    var depth: Int = 4
    var minFraction: Double = 0.0012
    var maxChildren: Int = 300
    var maxRows: Int = 4000
}

/// gleam_slice 拷贝成的 Swift 结构数组（SoA）。拷完马上 gleam_slice_free，之后和 Rust 再无关系。
/// 空间星图的 AtlasSlice 在它上面加自己的东西（布局、颜色键），不再改这里的字段。
struct IndexSlice: Sendable {
    static let noParent = UInt32.max
    static let restID = UInt32.max

    var ids: [UInt32] = []
    var parent: [UInt32] = []
    var bytes: [UInt64] = []
    var files: [UInt32] = []
    var mtime: [UInt32] = []
    var nameOff: [UInt32] = []
    var nameLen: [UInt16] = []
    var rest: [UInt32] = []
    var flags: [UInt16] = []
    var depth: [UInt8] = []
    var kind: [UInt8] = []
    var typeClass: [UInt8] = []
    var domType: [UInt8] = []
    /// 所有名字首尾相接（原样字节）。
    var names = Data()
    var generation: UInt32 = 0
    var focusBytes: UInt64 = 0

    var count: Int { ids.count }

    mutating func reserve(_ n: Int) {
        ids.reserveCapacity(n); parent.reserveCapacity(n); bytes.reserveCapacity(n); files.reserveCapacity(n)
        mtime.reserveCapacity(n); nameOff.reserveCapacity(n); nameLen.reserveCapacity(n); rest.reserveCapacity(n)
        flags.reserveCapacity(n); depth.reserveCapacity(n); kind.reserveCapacity(n)
        typeClass.reserveCapacity(n); domType.reserveCapacity(n)
    }

    /// 第 i 行的名字。不是合法 UTF-8 的字节按替换字符显示（这种节点带 LOSSY_NAME，不能移动）。
    func name(_ i: Int) -> String {
        let off = Int(nameOff[i]), len = Int(nameLen[i])
        guard off >= 0, len > 0, off + len <= names.count else { return "" }
        return String(decoding: names[names.startIndex + off ..< names.startIndex + off + len], as: UTF8.self)
    }

    func nodeKind(_ i: Int) -> NodeKind { NodeKind(rawValue: kind[i]) ?? .file }
    func nodeFlags(_ i: Int) -> NodeFlags { NodeFlags(rawValue: UInt32(flags[i])) }
    func hasMoreDepth(_ i: Int) -> Bool { flags[i] & 0x8000 != 0 }
}

// MARK: - 量大小（gleam_measure）

struct MeasureRequest: Encodable, Sendable {
    var paths: [String]
    var job: UInt64
    /// 同时估算「实际可释放」。
    var reclaim: Bool?
    /// unix 纳秒：数一数这之后改过的条目，结果在 Measured.touched 里。
    var since: Int64?
    /// 已经在废纸篓里的：估算能腾出多少时当作会一起清倒。
    var trashed: [String]?
}

/// walk::measure 的一项。
struct Measured: Codable, Sendable, Hashable {
    var path: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    @Lenient var denied: Int64
    /// 路径已经不在了。
    @Lenient var missing: Bool
    /// 子树里最新的修改时间（unix 秒）。
    @Lenient var newestMtime: Int64
    /// 给了 since 时：那之后改过的条目数（文件改了内容，文件夹里多了、少了东西）。
    @Lenient var touched: Int64
    /// 里面有照片图库这类资料库：第一个找到的路径。
    var library: String?
    /// 停下时它还没量完：上面的数只会偏小，不能当真。
    @Lenient var partial: Bool
}

/// `measured` 事件：量完一个路径就发一次。
struct MeasuredEvent: Codable, Sendable, Hashable {
    @Lenient var index: Int
    var path: String
    @Lenient var bytes: Int64
    @Lenient var files: Int64
}

/// gleam_measure 的结果。引擎返回 `{"items":[…],"reclaim"?,"cancelled"}`；也接受顶层数组。
struct MeasureResult: Decodable, Sendable {
    struct Reclaim: Codable, Sendable, Hashable {
        @Lenient var freedAtLeast: Int64
        @Lenient var allocated: Int64
        @Lenient var shared: Int64
        @Lenient var estimated: Bool
    }
    var items: [Measured]
    var cancelled: Bool
    var reclaim: Reclaim?

    private enum K: String, CodingKey { case items, cancelled, reclaim }
    init(items: [Measured], cancelled: Bool) { self.items = items; self.cancelled = cancelled }
    init(from decoder: Decoder) throws {
        if let arr = try? decoder.singleValueContainer().decode([Measured].self) {
            items = arr
            cancelled = false
            return
        }
        let c = try decoder.container(keyedBy: K.self)
        items = try c.decodeIfPresent([Measured].self, forKey: .items) ?? []
        cancelled = try c.decodeIfPresent(Bool.self, forKey: .cancelled) ?? false
        reclaim = try c.decodeIfPresent(Reclaim.self, forKey: .reclaim)
    }
}

// MARK: - 移到废纸篓前的核对（gleam_trash_check）

/// 用途。决定允许的范围，见 policy.rs 第 5 条。
enum TrashPurpose: String, Codable, Sendable {
    case files, uninstall, leftovers, reset, orphans, agents
}

struct TrashCheckRequest: Encodable, Sendable {
    struct Item: Encodable, Sendable {
        var path: String
        var dev: Int64
        var ino: UInt64
        var bytes: Int64?
        var files: Int64?
        var bundleId: String?
        /// 文件才有：逻辑大小和修改时间（unix 秒）也要没变。
        var len: Int64?
        var mtime: Int64?
    }
    var home: String
    var purpose: TrashPurpose
    var items: [Item]
    var keepGroups: [[KeepMember]]?
    var runningBundlePaths: [String]
    var runningBundleIds: [String]
    var selfBundle: String
    var appRoots: [String]?
    /// 确认之后会先停掉的启动项的程序：它们正在运行不算「应用正在运行」。只对卸载和清理残留有效。
    var stoppingPrograms: [String]?
}

/// 重影文件的一份（keep_groups 的成员）。
struct KeepMember: Codable, Sendable, Hashable {
    var path: String
    var dev: Int64
    var ino: UInt64
    var len: Int64
    var mtime: Int64
}

struct TrashCheckResult: Codable, Sendable {
    struct OK: Codable, Sendable, Hashable {
        var path: String
        @Lenient var dev: Int64
        @Lenient var ino: UInt64
        @Lenient var isDir: Bool
        /// icloud | app_data | large_tree | hardlinked | clone_shared
        @Lenient var warn: [String]
    }
    struct Refused: Codable, Sendable, Hashable {
        var path: String
        var code: String
        @Lenient var reason: String
        /// 是谁挡住的（正在运行的程序）。
        var by: String?
    }
    /// 在另一个选中的文件夹里面，跟着那个文件夹一起走：不用单独移，也不算被拒。
    struct Covered: Codable, Sendable, Hashable {
        var path: String
        var by: String
    }
    @Lenient var ok: [OK]
    @Lenient var refused: [Refused]
    @Lenient var covered: [Covered]
}

/// 警告代码对应的中文说明（确认表单里显示）。
enum TrashWarning {
    /// 界面自己加的：确认表单打开之后里面又有改动（见 MoveGate）。
    static let touched = "touched"
    /// 界面自己加的：列表读出来以后里面又有改动。
    static let edited = "edited"

    static let icloud = "icloud"

    static func text(_ code: String) -> String {
        switch code {
        case icloud: return "在 iCloud 云盘里：会从你所有设备上删除，30 天内可在 iCloud“最近删除”里找回"
        case "app_data": return "这是某个应用的数据"
        case "app_open": return "是一个正开着的应用存下的，移走以后在那个应用里会打不开"
        case "tool_home": return "是一个软件自己的文件夹，移走以后它装的东西要重新装"
        case "large_tree": return "里面东西很多，移动可能要一会儿"
        case "hardlinked": return "还有别的链接指向它，移走省不了空间"
        case "clone_shared": return "和保留的那份共用磁盘空间，移走几乎省不了空间"
        case touched: return "刚才里面又有改动"
        case edited: return "列出来之后，里面又有改动"
        default: return code
        }
    }
    static func symbol(_ code: String) -> String {
        switch code {
        case icloud: return "icloud.fill"
        case "app_data", "app_open", "tool_home": return "shippingbox.fill"
        case "large_tree": return "square.stack.3d.up.fill"
        case "hardlinked", "clone_shared": return "link"
        case touched, edited: return "pencil.circle.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }
}

// MARK: - 进程（gleam_procs）

struct ProcInfo: Codable, Sendable, Hashable {
    @Lenient var pid: Int
    @Lenient var path: String
    @Lenient var name: String
}

/// gleam_procs 的结果。引擎返回 `{"procs":[…]}`；也接受顶层数组。
struct ProcsResult: Decodable, Sendable {
    var procs: [ProcInfo]
    private enum K: String, CodingKey { case procs, processes }
    init(procs: [ProcInfo]) { self.procs = procs }
    init(from decoder: Decoder) throws {
        if let arr = try? decoder.singleValueContainer().decode([ProcInfo].self) {
            procs = arr
            return
        }
        let c = try decoder.container(keyedBy: K.self)
        procs = try c.decodeIfPresent([ProcInfo].self, forKey: .procs)
            ?? c.decodeIfPresent([ProcInfo].self, forKey: .processes) ?? []
    }
}

// MARK: - 重影文件（gleam_dupes）

struct DupesRequest: Encodable, Sendable {
    var handle: UInt64
    var job: UInt64
    var minBytes: Int64 = 1_000_000
    var under: [UInt32]?
    var includeLibrary: Bool = false
    /// 两个一模一样的应用、资料包当成一项来比。
    var includePackages: Bool = true
    var excludeDirNames: [String] = ["node_modules", ".git", ".venv", "venv", "DerivedData", "Pods", ".build", "target"]
}

/// `dupe_progress` 事件，最多 15 Hz。
struct DupeProgressEvent: Codable, Sendable, Hashable {
    /// size | head | full
    @Lenient var stage: String
    @Lenient var doneFiles: Int64
    @Lenient var totalFiles: Int64
    @Lenient var doneBytes: Int64
    @Lenient var totalBytes: Int64
}

struct DupeFile: Codable, Sendable, Hashable, Identifiable {
    var id: UInt32
    var path: String
    @Lenient var bytes: Int64
    @Lenient var mtime: Int64
    @Lenient var privateBytes: Int64
    @Lenient var clone: Bool
    @Lenient var cloneUnknown: Bool
    @Lenient var keep: Bool
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
}

struct DupeGroup: Codable, Sendable, Hashable {
    @Lenient var len: Int64
    /// 16 位十六进制
    @Lenient var hash: String
    @Lenient var reclaimable: Int64
    @Lenient var files: [DupeFile]
}

struct DupesResult: Codable, Sendable {
    @Lenient var groups: [DupeGroup]
    @Lenient var candidates: Int64
    @Lenient var hashedBytes: Int64
    @Lenient var changedDuringScan: Int64
    @Lenient var skippedDataless: Int64
    @Lenient var elapsedMs: Int64
    @Lenient var cancelled: Bool
}

// MARK: - 应用残留（gleam_app_leftovers）

struct AgentRef: Codable, Sendable, Hashable {
    var label: String
    var plist: String
    var program: String?
}

struct LeftoversRequest: Encodable, Sendable {
    struct App: Encodable, Sendable {
        var bundleId: String
        var names: [String]
        var path: String
        var teamId: String?
        var groups: [String] = []
    }
    struct Installed: Encodable, Sendable {
        var bundleId: String
        var names: [String]
        var groups: [String] = []
        /// 应用包在哪儿。同一个 id 在别处还有一份时，引擎靠它认出来。
        var path: String?
    }
    var home: String
    var job: UInt64
    var apps: [App]
    var installed: [Installed]
    var agents: [AgentRef]
}

struct Leftover: Codable, Sendable, Hashable, Identifiable {
    var path: String
    /// support | cache | logs | prefs | byhost_prefs | container | group_container | scripts | http_storage | webkit | cookies | saved_state | launch_agent
    @Lenient var kind: String
    /// exact | prefix | name | group | agent
    @Lenient var match: String
    /// high | medium
    @Lenient var confidence: String
    @Lenient var preselect: Bool
    @Lenient var bytes: Int64
    @Lenient var files: Int64
    @Lenient var mtime: Int64
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
    /// has_documents、shared_with:<id> 等
    var note: String?
    var id: String { path }
}

struct AppLeftovers: Codable, Sendable, Hashable {
    struct Readonly: Codable, Sendable, Hashable {
        var path: String
        @Lenient var reason: String
    }
    var bundleId: String
    @Lenient var items: [Leftover]
    @Lenient var readonly: [Readonly]
}

struct LeftoversResult: Codable, Sendable { @Lenient var apps: [AppLeftovers] }

// MARK: - 无主残留（gleam_orphans）

struct OrphansRequest: Encodable, Sendable {
    var home: String
    var job: UInt64
    var installedIds: [String]
    var runningIds: [String]
    var agents: [AgentRef]
}

struct OrphanItem: Codable, Sendable, Hashable, Identifiable {
    var path: String
    @Lenient var bytes: Int64
    @Lenient var kind: String
    @Lenient var dev: Int64
    @Lenient var ino: UInt64
    var id: String { path }
}

struct OrphanGroup: Codable, Sendable, Hashable, Identifiable {
    var bundleId: String
    @Lenient var bytes: Int64
    @Lenient var mtime: Int64
    @Lenient var recent: Bool
    @Lenient var items: [OrphanItem]
    var id: String { bundleId }
}

struct OrphansResult: Codable, Sendable { @Lenient var orphans: [OrphanGroup] }

import Foundation

// 一层星图要用到的全部东西：切片、布局、清单。在后台一次算好，提交到界面时只换一个引用。
// 上一层、下一层和悬停预取的各留一份（最多 8 份），点下去的时候通常已经在手上了。

struct AtlasCrumb: Identifiable, Hashable, Sendable {
    var id: UInt32
    var name: String
}

final class AtlasPage: Sendable {
    static let listLimit = 500

    let slice: AtlasSlice
    let layout: AtlasLayout
    let rows: [AtlasRow]
    let files: Int64
    let mode: AtlasColorMode
    /// 取这一层花了多久（调试日志用）。
    let loadMs: Double

    var node: UInt32 { slice.node }
    var path: String { slice.path }
    var bytes: Int64 { slice.bytes }

    private init(slice: AtlasSlice, layout: AtlasLayout, rows: [AtlasRow], files: Int64, mode: AtlasColorMode, loadMs: Double) {
        self.slice = slice
        self.layout = layout
        self.rows = rows
        self.files = files
        self.mode = mode
        self.loadMs = loadMs
    }

    static func load(handle: UInt64, node: UInt32, mode: AtlasColorMode) async throws -> AtlasPage {
        let t0 = DispatchTime.now().uptimeNanoseconds
        async let deep = ToolEngine.indexSlice(SliceRequest(handle: handle, node: node, depth: AtlasGeo.maxRing))
        async let flat = ToolEngine.indexSlice(SliceRequest(handle: handle, node: node, depth: 1, minFraction: 0,
                                                            maxChildren: listLimit, maxRows: listLimit + 2))
        async let info = ToolEngine.info(handle, [node])
        let (d, f, i) = try await (deep, flat, info)
        let path = i.first?.path ?? ToolEnv.home
        return await Task.detached(priority: .userInitiated) {
            let slice = AtlasSlice(raw: d, node: node, path: path)
            let layout = AtlasLayout.make(slice, mode: mode, hues: .shared)
            let rows = Self.rows(AtlasSlice(raw: f, node: node, path: path), layout, mode)
            return AtlasPage(slice: slice, layout: layout, rows: rows, files: Int64(d.files.first ?? 0), mode: mode,
                             loadMs: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }.value
    }

    /// 换一种着色：几何一样，只重新取颜色。
    func recolored(_ mode: AtlasColorMode) -> AtlasPage {
        let l = AtlasLayout.make(slice, mode: mode, hues: .shared)
        return AtlasPage(slice: slice, layout: l, rows: Self.recolor(rows, l, mode), files: files, mode: mode, loadMs: 0)
    }

    private static func rows(_ s: AtlasSlice, _ layout: AtlasLayout, _ mode: AtlasColorMode) -> [AtlasRow] {
        let total = Double(max(1, s.raw.focusBytes))
        var out: [AtlasRow] = []
        out.reserveCapacity(s.count)
        var folded = 0
        var rest: AtlasRow?
        for i in 1..<max(1, s.count) {
            let kind = s.raw.nodeKind(i)
            let bytes = s.bytes(i)
            let row = AtlasRow(id: s.raw.ids[i], name: s.name(i), title: s.title(i), bytes: bytes, files: Int64(s.raw.files[i]), mtime: s.raw.mtime[i],
                               kind: kind, flags: s.raw.nodeFlags(i),
                               typeClass: TypeClass(rawValue: kind == .file ? s.raw.typeClass[i] : max(s.raw.typeClass[i], s.raw.domType[i])) ?? .other,
                               share: Double(bytes) / total, key: AtlasKey(hue: 0, ring: 1))
            if kind == .rest {
                rest = row
                folded += Int(s.raw.rest[i])
            } else if bytes == 0, !row.flags.contains(.dataless), [.dir, .file, .package, .symlink, .smallFiles].contains(kind) {
                folded += 1   // 空的不单独占一行
            } else {
                out.append(row)
            }
        }
        if folded > 0 {
            var r = rest ?? AtlasRow(id: IndexSlice.restID, name: "", title: "", bytes: 0, files: 0, mtime: 0, kind: .rest, flags: [],
                                     typeClass: .other, share: 0, key: AtlasKey(hue: 0, ring: 1))
            r.title = r.bytes == 0 ? "\(folded.formatted()) 个空项目" : "其余 \(folded.formatted()) 项"
            out.append(r)
        }
        return recolor(out, layout, mode)
    }

    private static func recolor(_ rows: [AtlasRow], _ layout: AtlasLayout, _ mode: AtlasColorMode) -> [AtlasRow] {
        var keys: [UInt32: AtlasKey] = [:]
        for s in layout.byRing[0] { keys[layout.id[Int(s)]] = layout.key[Int(s)] }
        let now = UInt32(Date().timeIntervalSince1970)
        var at = 0.0
        return rows.map { r in
            var r = r
            let mid = Float(min(0.999, at + r.share / 2)) * AtlasGeo.tau
            at += r.share
            if let k = keys[r.id], r.id != IndexSlice.restID {
                r.key = k
            } else {
                let h: Int
                switch mode {
                case .place: h = AtlasColors.hue(at: mid)
                case .kind: h = Int(r.typeClass.rawValue)
                case .age: h = AtlasColors.ageBucket(mtime: r.mtime, now: now)
                }
                r.key = AtlasKey(hue: h, ring: 1, file: r.kind == .file, mode: mode)
            }
            return r
        }
    }
}

/// 最近用过的几层，以及悬停预取的。
@MainActor
final class AtlasPageCache {
    private var pages: [(node: UInt32, page: AtlasPage)] = []
    private var loading: [UInt32: Task<AtlasPage, Error>] = [:]
    static let limit = 8

    func peek(_ node: UInt32) -> AtlasPage? { pages.first { $0.node == node }?.page }

    func put(_ p: AtlasPage) {
        pages.removeAll { $0.node == p.node }
        pages.insert((p.node, p), at: 0)
        if pages.count > Self.limit { pages.removeLast(pages.count - Self.limit) }
    }

    /// 取一层；正在预取的就等那一次，不重复取。
    func page(_ node: UInt32, handle: UInt64, mode: AtlasColorMode) async throws -> AtlasPage {
        if let p = peek(node) {
            put(p)
            return p
        }
        let task: Task<AtlasPage, Error>
        if let t = loading[node] { task = t } else {
            task = Task.detached(priority: .userInitiated) { try await AtlasPage.load(handle: handle, node: node, mode: mode) }
            loading[node] = task
        }
        do {
            let p = try await task.value
            // 等的时候树变了（clear 过）：这一份不进缓存
            if loading[node] == task {
                loading[node] = nil
                put(p)
            }
            return p
        } catch {
            if loading[node] == task { loading[node] = nil }
            throw error
        }
    }

    func clear() {
        pages = []
        loading = [:]
    }
}

/// 沿父节点一路找到根，拼出面包屑（按名字查找时用）。
enum AtlasTrail {
    private struct Info: Decodable { var id: UInt32; var path: String; var kind: NodeKind; var parent: UInt32? }
    private struct Result: Decodable { var items: [Info] }

    static func resolve(_ id: UInt32, handle: UInt64, root: AtlasCrumb) async -> (crumbs: [AtlasCrumb], kind: NodeKind)? {
        var chain: [AtlasCrumb] = []
        var cur = id
        var kind = NodeKind.dir
        for step in 0..<512 {
            if cur == 0 { return ([root] + chain.reversed(), kind) }
            guard let r = try? await ToolEngine.indexQuery(.info(handle, [cur]), as: Result.self), let me = r.items.first else { return nil }
            if step == 0 { kind = me.kind }
            guard let p = me.parent else { return await walk(me.path, handle: handle, root: root).map { ($0, kind) } }
            chain.append(AtlasCrumb(id: cur, name: AtlasNames.title(path: me.path)))
            cur = p
        }
        return nil
    }

    /// 引擎没给父节点时，照着路径从根往下一层层找。
    private static func walk(_ path: String, handle: UInt64, root: AtlasCrumb) async -> [AtlasCrumb]? {
        guard let r = try? await ToolEngine.indexQuery(.info(handle, [0]), as: Result.self), let top = r.items.first,
              path.hasPrefix(top.path) else { return nil }
        var out = [root]
        var at = top.path == "/" ? "" : top.path
        for name in path.dropFirst(top.path.count).split(separator: "/").map(String.init) {
            guard let s = try? await ToolEngine.indexSlice(SliceRequest(handle: handle, node: out.last!.id, depth: 1, minFraction: 0,
                                                                       maxChildren: 100_000, maxRows: 100_002)),
                  let i = (1..<max(1, s.count)).first(where: { s.name($0) == name && s.ids[$0] != IndexSlice.restID }) else { return nil }
            out.append(AtlasCrumb(id: s.ids[i], name: AtlasNames.title(name, in: at.isEmpty ? "/" : at)))
            at += "/" + name
        }
        return out
    }
}

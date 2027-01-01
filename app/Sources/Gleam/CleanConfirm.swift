import SwiftUI

/// 清理之前的确认表单里写什么。打开那一刻算好，表单只照着它画。
///
/// 清理是整个应用里唯一直接删除、不进废纸篓的地方，所以要写清楚：删哪几类、各多少、删了会怎样；
/// AI 模型不是垃圾，删了得重新下载，每一个都单独列出来。
@MainActor
struct CleanConfirm: Equatable {
    /// 一类垃圾。
    struct Row: Equatable, Identifiable {
        var id: String
        var count: Int
        /// 占多大，其中实际能腾出多少（和别的文件共用空间的不算）。
        var bytes: Int64
        var real: Int64
        /// 删了会怎样。
        var detail: String
    }
    struct Model: Equatable, Identifiable {
        var id: String
        var name: String
        var source: String
        var bytes: Int64
        var inUse: Bool
    }
    /// 扫描时勾着、打开表单之前再看一遍时取消了勾选的。
    struct Skipped: Equatable, Identifiable {
        var path: String
        var name: String
        var why: String
        var id: String { path }
    }

    var title = ""
    /// 标题下面那句：一共多少项、约腾出多少。
    var lead = ""
    var rows: [Row] = []
    var models: [Model] = []
    /// 模型那一节的标题：“3 个 AI 模型，约腾出 332 MB，要用时得重新下载”。
    var modelsTitle = ""
    /// 要特别留意的：正在运行、里面有模型、共用空间。
    var notes: [String] = []
    var skipped: [Skipped] = []

    nonisolated init() {}

    /// cross：几类之间互相共用、这次全勾上了的部分（见 CleanerModel.crossSelected）。
    init(_ categories: [CategoryState], cross: Int64 = 0, skipped: [Skipped] = []) {
        self.skipped = skipped
        let junk = categories.filter { !$0.isModels && $0.selectedCount > 0 }
        rows = junk.map { c in
            Row(id: c.id, count: c.selectedCount, bytes: c.selectedBytes, real: c.selectedReclaimable, detail: Self.detail(c))
        }

        let running = junk.reduce(0) { n, c in n + c.items.filter { $0.selected && $0.isRunning }.count }
        if running > 0 { notes.append("其中 \(running.formatted()) 项是正在运行的应用的缓存，建议先退出这些应用再清理。") }
        let mixed = junk.flatMap { $0.items.filter { $0.selected && $0.hasModels } }
        if !mixed.isEmpty {
            let names = mixed.prefix(3).map { "“\(Catalog.title(for: $0, app: AppLookup.shared.entry(for: $0)))”" }.joined()
            notes.append("\(names)\(mixed.count > 3 ? "等 \(mixed.count.formatted()) 项" : "")里有下载来的 AI 模型，会一起永久删除，要用时得重新下载。")
        }

        let count = junk.reduce(0) { $0 + $1.selectedCount }
        var parts: [String] = []
        if count > 0 {
            let bytes = junk.reduce(0) { $0 + $1.selectedBytes }, real = junk.reduce(cross) { $0 + $1.selectedReclaimable }
            parts.append("\(count.formatted()) 项垃圾，\(Self.freeing(bytes: bytes, real: real))")
        }
        var noun = ""
        if let m = categories.first(where: \.isModels), m.selectedCount > 0 {
            let picked = m.items.filter(\.selected)
            noun = "\(picked.count) 个\(Catalog.spaced(Catalog.noun(for: picked)))"
            let size = Self.freeing(bytes: m.selectedBytes, real: m.selectedReclaimable)
            parts.append("\(noun)，\(size)")
            modelsTitle = "\(noun)，要用时得重新下载"
            // 写清楚是哪来的、多大：同一个名字可以既有模型又有数据集，还有别的软件里的一份
            models = picked.map { Model(id: $0.path, name: $0.name, source: Catalog.modelSource($0), bytes: $0.bytes, inUse: $0.inUse) }
            // 上面各项的大小都不含共用的那份，加起来会比合计小，要说明差在哪里
            if m.sharedWithin > 0 { notes.append("这些模型共用的 \(Bytes.format(m.sharedWithin)) 也会一起删掉，已经算在内。") }
            // 和没勾的模型共用的那部分删不掉，也没算进来
            if m.keepsShared { notes.append("和别的模型共用的部分没算在内，会留给它们用。") }
            let busy = picked.filter(\.inUse).count
            if busy > 0 { notes.append("其中 \(busy) 个模型正在使用，要先退出用它的程序，否则删不掉。") }
        }
        lead = parts.joined(separator: "；") + (parts.isEmpty ? "" : "。")
        title = parts.isEmpty ? "先不清理" : junk.isEmpty ? "永久删除\(Catalog.spaced(noun))？" : "永久删除 \((count + models.count).formatted()) 项？"
    }

    /// 没有什么可删的了：刚才勾着的都变了。
    var isEmpty: Bool { rows.isEmpty && models.isEmpty }

    /// 表单里从上到下的全部文字：旁白、自动演示的 dump 和测试用。
    var text: String {
        var out = [lead]
        out += rows.map { "\(Catalog.info($0.id).title)：\($0.count.formatted()) 项，\(Bytes.format($0.real))。\($0.detail)" }
        if !models.isEmpty {
            out.append(modelsTitle)
            out += models.map { "· \($0.name)（\($0.source)，\(Bytes.format($0.bytes))\($0.inUse ? "，正在使用" : "")）" }
        }
        out += notes
        if !skipped.isEmpty {
            out.append(Self.skippedTitle(skipped.count))
            out += skipped.map { "· \($0.name)：\($0.why)" }
        }
        return out.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let warning = "直接删除，不进废纸篓，删了找不回来"
    static func skippedTitle(_ n: Int) -> String { "扫描之后有变化的 \(n.formatted()) 项，已经取消勾选" }

    private static func detail(_ c: CategoryState) -> String {
        switch c.id {
        case "user_caches": return "需要时会重新生成"
        case "xcode", "dev_caches": return "要用时重新下载或编译"
        case "logs": return "都是以前的运行记录"
        case "trash":
            let recent = c.items.filter { $0.selected && $0.reason == TrashJournal.recentText }.count
            return "包括已锁定的" + (recent > 0 ? "。其中 \(recent.formatted()) 项是最近从工具页移来的，删了就不能再放回原处" : "")
        default: return ""
        }
    }

    /// 删掉占 bytes 的东西能腾出多少，怎么说。
    static func freeing(bytes: Int64, real: Int64) -> String {
        if real == 0 { return "占用 \(Bytes.format(bytes))，但和别的文件共用空间，只删这些几乎腾不出地方" }
        if real < bytes - bytes / 10 {
            return "占用 \(Bytes.format(bytes))，实际约腾出 \(Bytes.format(real))（有的内容和别的文件共用空间）"
        }
        return "约腾出 \(Bytes.format(real))"
    }
}

/// 清理之前的确认表单。回车和 Esc 都是取消，要删只能点那个红按钮。
struct CleanConfirmSheet: View {
    let confirm: CleanConfirm
    var onCancel: () -> Void
    var onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if !confirm.isEmpty { list }
            if !confirm.notes.isEmpty { notes }
            if !confirm.skipped.isEmpty { skipped }
            buttons
        }
        .toolSheet(width: 540, onCancel: onCancel)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            IconBadge(symbol: confirm.isEmpty ? "arrow.trianglehead.2.clockwise" : "xmark.bin.fill",
                      tint: confirm.isEmpty ? Color(hex: 0xFBBF24) : Color(hex: 0xFB7185), size: 46)
            VStack(alignment: .leading, spacing: 6) {
                Text(confirm.title)
                    .font(.rounded(20, .bold)).foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text(confirm.isEmpty ? "刚才勾着的在扫描之后都变了，什么都没有删。看过再决定要不要勾上。" : confirm.lead)
                    .font(.rounded(13)).foregroundStyle(.dim(0.75))
                    .fixedSize(horizontal: false, vertical: true)
                if !confirm.isEmpty {
                    Label(CleanConfirm.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.rounded(12.5, .semibold))
                        .foregroundStyle(Color(hex: 0xFDA4AF))
                        .padding(.top, 1)
                }
            }
        }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(confirm.rows) { r in
                    let info = Catalog.info(r.id)
                    let shared = r.real < r.bytes - r.bytes / 10
                    row(symbol: info.symbol, tint: info.tint, title: info.title,
                        note: r.detail + (shared ? "。占 \(Bytes.format(r.bytes))，右边是能腾出的" : ""),
                        trailing: "\(r.count.formatted()) 项", size: Bytes.format(r.real))
                }
                if !confirm.models.isEmpty {
                    let info = Catalog.info(Catalog.models)
                    Text(confirm.modelsTitle)
                        .font(.rounded(11.5, .semibold)).foregroundStyle(info.tint)
                        .padding(.horizontal, 8).padding(.top, confirm.rows.isEmpty ? 2 : 10).padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(confirm.models) { m in
                        row(symbol: info.symbol, tint: info.tint, title: m.name, note: m.source + (m.inUse ? " · 正在使用" : ""),
                            trailing: nil, size: Bytes.format(m.bytes))
                    }
                }
            }
            .padding(6)
        }
        .modifier(MoreBelow(count: confirm.rows.count + confirm.models.count, unit: "行"))
        .frame(maxHeight: 268)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.08)))
    }

    /// 一行：图标、名字、删了会怎样、多少。
    private func row(symbol: String, tint: Color, title: String, note: String, trailing: String?, size: String) -> some View {
        HStack(alignment: .center, spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.16)))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.rounded(13, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                if !note.isEmpty { Text(note).font(.rounded(11)).foregroundStyle(.onPanel) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let trailing { Text(trailing).font(.rounded(11.5)).foregroundStyle(.onPanel) }
            Text(size)
                .font(.rounded(12.5, .semibold)).monospacedDigit().foregroundStyle(.dim(0.9))
                .frame(minWidth: 62, alignment: .trailing)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(confirm.notes, id: \.self) { n in
                Label(n, systemImage: "info.circle").labelStyle(TopAlignedLabel())
            }
        }
        .font(.rounded(12)).foregroundStyle(.onPanel)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var skipped: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(CleanConfirm.skippedTitle(confirm.skipped.count), systemImage: "arrow.uturn.backward.circle.fill")
                .font(.rounded(12, .semibold)).foregroundStyle(Color(hex: 0xFBBF24))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(confirm.skipped) { s in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(s.name).font(.rounded(12, .medium)).foregroundStyle(.dim(0.85)).lineLimit(1).truncationMode(.middle)
                            Text(s.why).font(.rounded(11)).foregroundStyle(.onPanel).layoutPriority(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .modifier(MoreBelow(count: confirm.skipped.count))
            .frame(maxHeight: 78)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Spacer()
            SheetCancelButton(title: confirm.isEmpty ? "好" : "取消", hint: "不删除任何东西", action: onCancel)
            if !confirm.isEmpty {
                Button(role: .destructive, action: onConfirm) { Label("永久删除", systemImage: "xmark.bin.fill") }
                    .buttonStyle(GlowButtonStyle(tint: .destructive, large: false, shine: false))
                    .accessibilityHint(CleanConfirm.warning)
            }
        }
    }
}

/// 折成两行时图标对着第一行。
private struct TopAlignedLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon
            configuration.title
        }
    }
}

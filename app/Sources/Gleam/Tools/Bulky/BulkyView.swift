import AppKit
import SwiftUI

// 大件旧物：两栏「大件」「下载角落」。
// 上面是类型横条和筛选，下面是列表（或星河图）；勾选就是放进移走篮，确认、移动、撤销都是共用的那一套。

struct BulkyView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        BulkyPage(model: tools.model(BulkyModel.self) { BulkyModel(tools: tools) })
    }
}

private struct BulkyPage: View {
    let model: BulkyModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ToolScaffold(page: .bulky, subtitle: subtitle, rescan: model.tab == .big ? model.loaded : model.downloads.status == .ready) {
            BulkyStat(model: model)
        } content: {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    PillPicker(label: "分栏", options: [.init(.big, "大件", symbol: "shippingbox.fill"),
                                                      .init(.downloads, "下载角落", symbol: "arrow.down.circle.fill")],
                               selection: model.tab, tint: ToolPage.bulky.tint, large: true) { model.show($0) }
                    Spacer(minLength: 8)
                    if model.tab == .big { BigTools(model: model) } else { DownloadsTools(model: model.downloads) }
                }
                .padding(.horizontal, 30)
                .padding(.bottom, 14)
                ZStack {
                    switch model.tab {
                    case .big: BigPane(model: model).transition(paneTransition(-18))
                    case .downloads: DownloadsPane(model: model.downloads).transition(paneTransition(18))
                    }
                }
                .pane()
            }
        }
        .task(id: model.loadKey) { await model.load() }
        .onChange(of: model.tab) { FrameMonitor.mark("bulky:\(model.tab.rawValue)") }
    }

    private var subtitle: String { model.tab == .downloads ? "下载文件夹里可以收拾的东西" : ToolPage.bulky.subtitle }

    private func paneTransition(_ x: CGFloat) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(x: x)), removal: .opacity)
    }
}

/// 右上角的合计：跟着筛选走。
private struct BulkyStat: View {
    let model: BulkyModel

    var body: some View {
        if model.tab == .downloads {
            let d = model.downloads
            if d.status == .ready || !d.revealed.isEmpty {
                ToolStat(bytes: d.bytes, caption: d.caption)
            }
        } else if model.loaded {
            ToolStat(bytes: model.shownBytes, caption: caption)
        }
    }

    private var caption: String {
        var s = "\(model.rows.count.formatted()) 项"
        if model.filter.age != .any { s += " · \(model.filter.age.title)没动过" }
        if model.tools.index.maybeStale { s += " · 可能已过期" }
        return s
    }
}

/// 「大件」右边的排序和显示方式。
private struct BigTools: View {
    let model: BulkyModel

    var body: some View {
        if model.loaded {
            HStack(spacing: 10) {
                PillPicker(label: "排序", options: BulkySort.allCases.map { .init($0, $0.title) },
                           selection: model.filter.sort, tint: ToolPage.bulky.tint) { s in model.update { $0.sort = s } }
                    .opacity(model.style == .list ? 1 : 0)
                    .allowsHitTesting(model.style == .list)
                    .accessibilityHidden(model.style != .list)
                PillPicker(label: "显示方式", options: [.init(.list, "列表", symbol: "list.bullet"),
                                                      .init(.river, "星河图", symbol: "sparkles", help: "星河图：横着是多久没动，圆点越大越占地方")],
                           selection: model.style, tint: ToolPage.bulky.tint, iconOnly: true) { model.show($0) }
            }
            .transition(.opacity)
        }
    }
}

// MARK: - 大件

private struct BigPane: View {
    let model: BulkyModel
    private var tools: ToolsModel { model.tools }

    var body: some View {
        let store = tools.index
        let palette = ToolPage.bulky.palette
        ZStack {
            switch store.status {
            case .preflight, .building:
                ToolProgressState(palette: palette, progress: nil,
                                  title: tools.permissions.waitingFor.map { "正在等系统授权“\($0)”…" } ?? "正在读取文件大小…",
                                  detail: store.progress.map { ToolEnv.abbreviate($0.path) },
                                  bytes: store.progress?.bytes ?? 0, onStop: { tools.stop(.bulky) })
                    .transition(.opacity)
            case .failed(let msg):
                ToolEmptyState(palette: palette, title: "没能读完", detail: msg, actionTitle: "重新扫描",
                               action: { tools.rescan(.bulky) }, symbol: "exclamationmark.triangle.fill")
                    .transition(.opacity)
            default:
                if model.loaded {
                    BigResults(model: model).transition(.opacity)
                } else if let e = model.loadError {
                    ToolEmptyState(palette: palette, title: "没能列出来", detail: e, actionTitle: "重新扫描",
                                   action: { tools.rescan(.bulky) }, symbol: "exclamationmark.triangle.fill")
                } else if store.status == .ready, store.scope == .home {
                    Color.clear // 正在从树里取，几毫秒的事，不闪一下别的东西
                } else {
                    ToolEmptyState(palette: palette, title: store.status == .cancelled ? "停下了" : "找出占地方的大文件",
                                   detail: "先扫描一遍个人文件夹，之后也能只看很久没动过的。只看大小和日期，不打开文件内容，也不会预先勾选任何东西。",
                                   actionTitle: "扫描个人文件夹", action: { tools.rescan(.bulky) }, symbol: ToolPage.bulky.symbol)
                        .transition(.opacity)
                }
            }
        }
        .pane()
    }
}

private struct BigResults: View {
    let model: BulkyModel
    @State private var focus = ListFocus()
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if model.filter.kind != nil || model.totals.contains(where: { $0.count > 0 }) {
                    TypeBar(totals: model.totals, selected: model.filter.kind) { k in model.update { $0.kind = k } }
                }
                filters
                if model.incomplete { IncompleteNote(text: "上次没有扫完，可能漏了一些。") { model.tools.rescan(.bulky) } }
                if let u = model.unreadable {
                    IncompleteNote(text: u.bulky, button: u.settings == nil ? nil : "打开系统设置") { u.settings.map(model.tools.permissions.openSettings(for:)) }
                }
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 10)
            if !model.rows.isEmpty {
                BigSelectAll(model: model)
                    .padding(.horizontal, 30)
                    .padding(.bottom, 10)
            }
            ZStack {
                if model.rows.isEmpty {
                    let f = model.filter
                    ToolEmptyState(palette: ToolPage.bulky.palette, title: f.narrowed ? "没有符合条件的文件" : "没有大文件",
                                   detail: f.emptyText(unreadable: model.unreadable != nil),
                                   actionTitle: f.narrowed ? "看全部" : f.wideAction,
                                   action: f.narrowed ? { model.resetFilter() } : f.wideAction == nil ? nil : { model.widen() }, symbol: "sparkles")
                        .transition(.opacity)
                } else if model.style == .river {
                    StarRiver(model: model).transition(.opacity)
                } else {
                    NextFrame { list }.transition(.opacity)
                }
            }
            .pane()
        }
    }

    private var filters: some View {
        let f = model.filter
        let tint = ToolPage.bulky.tint
        return FlowRow(spacing: 10, lineSpacing: 8) {
            PillPicker(label: "大小", options: BulkyFilter.sizes.enumerated().map { i, b in
                .init(b, (i == 0 ? "≥ " : "") + Self.short(b), help: "只看 \(Self.short(b)) 以上的")
            }, selection: f.minBytes, tint: tint) { b in model.update { $0.minBytes = b } }
            PillPicker(label: "多久没动", options: BulkyAge.allCases.map {
                .init($0, $0 == .any ? "多久都行" : $0.title, help: $0 == .any ? "不看日期" : "\($0.title)没打开、没改过的")
            }, selection: f.age, tint: tint) { a in model.update { $0.age = a } }
            ToggleChip(title: "资源库", on: f.includeLibrary, tint: tint,
                       help: "也列出 ~/Library 里的大文件，多半是应用的数据") { model.update { $0.includeLibrary.toggle() } }
            ToggleChip(title: "云盘", on: f.includeCloud, tint: tint,
                       help: "也列出 iCloud 云盘和其他云盘里、已经下载到本机的文件") { model.update { $0.includeCloud.toggle() } }
        }
    }

    private static func short(_ b: Int64) -> String { b >= 1_000_000_000 ? "\(b / 1_000_000_000) GB" : "\(b / 1_000_000) MB" }

    private var list: some View {
        let rows = model.rows
        return KeyedList(label: "大件旧物，\(rows.count.formatted()) 项", ids: rows.map(\.id), focus: focus, resetTick: model.resetTick,
                         toggle: { id in if let it = rows.first(where: { $0.id == id }) { model.toggle(it, from: nil, reduceMotion: reduceMotion) } },
                         toggleAll: { model.toggleAll(reduceMotion: reduceMotion) }) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, it in
                BigRow(model: model, focus: focus, item: it, index: i)
                    .transition(FileRow.removal)
            }
        }
    }
}

/// 单独成一个视图：勾一行只重算这个圈，不重算整个列表。
private struct BigSelectAll: View {
    let model: BulkyModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        SelectAllButton(check: model.check, title: "全选 \(model.movableCount.formatted()) 项", tint: ToolPage.bulky.tint,
                        help: "勾上现在列出来、能移走的全部文件（⌘A）") { model.toggleAll(reduceMotion: reduceMotion) }
    }
}

/// 没有扫完就停下了：列着的不是全部，说出来，旁边就能重新扫描。
struct IncompleteNote: View {
    var text: String
    var button: String? = "重新扫描"
    var action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(Color(hex: 0xFBBF24)).accessibilityHidden(true)
            Text(text).foregroundStyle(.onAurora)
            if let button { Button(button, action: action).buttonStyle(QuietButtonStyle(tint: ToolPage.bulky.tint)) }
        }
        .font(.rounded(12))
    }
}

/// 一行。勾选、正在使用、键盘焦点都在这里读：勾一行只重算看得见的这十来行，不重算整个列表。
private struct BigRow: View {
    let model: BulkyModel
    let focus: ListFocus
    let item: BulkyItem
    let index: Int
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        FileRow(row: row, tint: item.kind.color, index: index, focused: focus.on(item.id),
                toggle: { rect in
                    if rect != nil { focus.id = item.id }
                    model.toggle(item, from: rect, reduceMotion: reduceMotion)
                },
                reveal: { ListActions.reveal(item.id) },
                quickLook: {
                    let rows = model.rows
                    QuickLook.shared.toggle(rows.map(\.id), at: rows.firstIndex { $0.id == item.id } ?? 0)
                },
                extraMenu: menu)
            .equatable()
    }

    private var row: FileRowModel {
        var r = item.row
        r.checked = model.tools.basket.contains(item.id)
        if model.inUse[item.id] != nil { r.badges.insert(.inUse, at: 0) }
        return r
    }

    private var menu: [(title: String, action: () -> Void)] {
        guard let locate = BulkyModel.locateInAtlas else { return [] }
        return [("在空间星图中定位", { locate(item.file.path, item.file.id) })]
    }
}

enum ListActions {
    @MainActor
    static func reveal(_ path: String) {
        if TestMode.skips("reveal") { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

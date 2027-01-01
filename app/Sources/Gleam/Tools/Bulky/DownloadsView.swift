import SwiftUI

// 下载角落的界面（数据在 DownloadsCorner.swift）：分组一张一张亮出来，每组一条标题加几行文件。
// 组标题和文件行摊平放进同一个 LazyVStack：「放了很久的」常有几百项，全展开时也只画看得见的那些。

/// 右上角：「勾选建议项」。
struct DownloadsTools: View {
    let model: DownloadsModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let picks = model.suggested
        let every = model.revealed.flatMap { model.groups[$0] ?? [] }
        if model.status == .ready, !every.isEmpty {
            SelectAllButton(check: .init(every.lazy.map { model.tools.basket.contains($0.path) }), title: "全选 \(every.count.formatted()) 项",
                            tint: ToolPage.bulky.tint, help: "几组全部勾上，收起来没显示的也算") {
                model.toggle(every, reduceMotion: reduceMotion)
            }
            .transition(.opacity)
        }
        if model.status == .ready, !picks.isEmpty {
            let on = picks.allSatisfy { model.tools.basket.contains($0.path) }
            Button {
                model.toggle(picks, reduceMotion: reduceMotion)
            } label: {
                Text(on ? "取消建议项" : "勾选建议项（\(picks.count.formatted()) 项 · \(Bytes.format(picks.reduce(0) { $0 + $1.bytes }))）")
            }
            .buttonStyle(QuietButtonStyle(tint: ToolPage.bulky.tint))
            .help("放了一个月以上的安装包、旁边已经解压好的压缩包、停了一周的下载，还有半年没动过的东西")
            .transition(.opacity)
        }
    }
}

struct DownloadsPane: View {
    let model: DownloadsModel
    private var palette: Palette { ToolPage.bulky.palette }

    var body: some View {
        ZStack {
            switch model.status {
            case .denied:
                ToolEmptyState(palette: palette, title: "看不到下载文件夹",
                               detail: "系统没有让 Gleam 读取它。\n到“隐私与安全性 › 文件和文件夹”里打开，再回来看。",
                               actionTitle: "打开系统设置", action: { model.tools.permissions.openFilesAndFoldersSettings() },
                               secondTitle: "重新扫描", second: { model.scan() }, symbol: "lock.fill")
            case .failed(let msg):
                ToolEmptyState(palette: palette, title: "没能读出下载文件夹", detail: msg, actionTitle: "重新扫描",
                               action: { model.scan() }, symbol: "exclamationmark.triangle.fill")
            case .ready where model.revealed.isEmpty && model.unfinished:
                ToolEmptyState(palette: palette, title: "没有扫完", detail: "有的文件夹还没量完，不知道有没有可以收拾的。",
                               actionTitle: "重新扫描", action: { model.scan() }, symbol: "pause.fill")
            case .ready where model.revealed.isEmpty:
                ToolEmptyState(palette: palette, title: "下载文件夹很清爽", detail: "没有找到可以收拾的东西。", symbol: "checkmark")
            case .idle:
                Color.clear
            case .reading where model.revealed.isEmpty:
                ToolProgressState(palette: palette, progress: nil, title: "正在看下载文件夹…").transition(.opacity)
            default:
                VStack(alignment: .leading, spacing: 10) {
                    if model.unfinished, !model.isBusy {
                        IncompleteNote(text: "没有扫完：有的文件夹没量完，没有替它们下结论。") { model.scan() }
                            .padding(.horizontal, 30)
                            .transition(.opacity)
                    }
                    DownloadsList(model: model)
                }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { model.appear() }
        // 去系统设置里打开了权限再回来：自己再看一次，不用按「再试一次」
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.status == .denied { model.appear() }
        }
    }
}

private struct DownloadsList: View {
    let model: DownloadsModel
    @State private var focus = ListFocus()
    @Environment(\.reduceMotion) private var reduceMotion

    private enum Line: Identifiable {
        case header(DownloadGroup)
        case item(DownloadItem, Int)
        case more(DownloadGroup, Int)

        var id: String {
            switch self {
            case .header(let g): return "h:" + g.rawValue
            case .item(let it, _): return it.path
            case .more(let g, _): return "m:" + g.rawValue
            }
        }
    }

    private var lines: [Line] {
        var out: [Line] = []
        for g in model.revealed {
            let items = model.groups[g] ?? []
            guard !items.isEmpty else { continue }
            out.append(.header(g))
            let all = model.opened.contains(g) || items.count <= DownloadsModel.preview + 1
            for (i, it) in (all ? items : Array(items.prefix(DownloadsModel.preview))).enumerated() { out.append(.item(it, i)) }
            if items.count > DownloadsModel.preview + 1 { out.append(.more(g, items.count)) }
        }
        return out
    }

    var body: some View {
        let lines = lines
        let shown: [DownloadItem] = lines.compactMap { if case .item(let it, _) = $0 { return it } else { return nil } }
        KeyedList(label: "下载角落", ids: shown.map(\.path), focus: focus,
                  toggle: { id in if let it = shown.first(where: { $0.path == id }) { model.toggle(it, from: nil, reduceMotion: reduceMotion) } },
                  toggleAll: { model.toggle(shown, reduceMotion: reduceMotion) }) {
            ForEach(lines) { line in
                switch line {
                case .header(let g):
                    DownloadGroupHeader(model: model, group: g)
                        .padding(.top, g == model.revealed.first ? 0 : 12)
                        .transition(cardTransition)
                case .item(let it, let i):
                    DownloadRow(model: model, focus: focus, item: it, index: i, tint: it.group?.tint ?? .white)
                        .transition(FileRow.removal)
                case .more(let g, let n):
                    let on = model.opened.contains(g)
                    Button(on ? "收起" : "显示全部 \(n.formatted()) 项") { model.open(g, !on) }
                        .buttonStyle(QuietButtonStyle())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .transition(.opacity)
                }
            }
        }
    }

    private var cardTransition: ShiftTransition {
        .shift(from: CGSize(width: 0, height: 26), to: nil, fromScale: 0.96)
    }
}

private struct DownloadGroupHeader: View {
    let model: DownloadsModel
    let group: DownloadGroup
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var at = RectBox()

    var body: some View {
        let items = model.groups[group] ?? []
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        let on = !items.isEmpty && items.allSatisfy { model.tools.basket.contains($0.path) }
        HStack(spacing: 12) {
            IconBadge(symbol: group.symbol, tint: group.tint, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title).font(.rounded(15, .semibold)).foregroundStyle(.white)
                Text(group.detail).font(.rounded(11.5)).foregroundStyle(.onPanel)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Text("\(items.count.formatted()) 项 · \(Bytes.format(bytes))")
                .font(.rounded(12.5, .medium)).monospacedDigit().foregroundStyle(.onAurora)
            Button(on ? "取消勾选" : "勾选这一组") {
                model.toggle(items, from: at.rect, reduceMotion: reduceMotion)
            }
            .buttonStyle(QuietButtonStyle(tint: group.tint))
            .accessibilityLabel(on ? "取消勾选\(group.title)" : "勾选\(group.title)这一组")
            .chipSource(at) // 筹码从按钮这里飞出去
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassPanel(cornerRadius: 16)
    }
}

private struct DownloadRow: View {
    let model: DownloadsModel
    let focus: ListFocus
    let item: DownloadItem
    let index: Int
    let tint: Color
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        FileRow(row: row, tint: tint, index: index, focused: focus.on(item.path),
                toggle: { rect in
                    if rect != nil { focus.id = item.path }
                    model.toggle(item, from: rect, reduceMotion: reduceMotion)
                },
                reveal: { ListActions.reveal(item.path) },
                quickLook: { QuickLook.shared.toggle([item.path]) })
            .equatable()
    }

    private var row: FileRowModel {
        var r = item.rowModel(now: Date(), measuring: model.measuring)
        r.checked = model.tools.basket.contains(item.path)
        return r
    }
}

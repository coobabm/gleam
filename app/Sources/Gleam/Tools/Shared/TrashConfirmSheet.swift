import SwiftUI

// 「移到废纸篓？」确认表单。
//
// - 副标题：「共 n 项，约 X。在废纸篓里可以找回；清倒废纸篓后就找不回了。」
// - 另起一行「清倒废纸篓后可释放约 Y（至少）」：后台按 APFS 克隆和硬链接算出来再填上。
// - 大小先用扫描时的，量完换成现在的：扫描之后长大的、变小的，写的都是真正要移走的那么多。
// - 按来源分组（或按阶段分节）列出路径（~ 缩写）和大小，最多 240 pt 高，放不下时底边淡出、写明往下还有；警告项带图标。
// - 有被拒绝的项时，单独一节「这些不会移动」，附上原因。
// - 「取消」是默认按钮（回车）；Esc 也是取消；「移到废纸篓」是破坏性按钮，快捷键 ⌘⌫。回车不会触发移动。
// - 点了确认之后还要核对一遍：正常几毫秒，超过 0.4 秒才写出「正在再核对一遍」，这时可以停下。
// - 看清单的时候里面又有改动的文件夹（touched）：换一个标题再问一次，它们排在前面、带标记。

struct TrashConfirmSheet: View {
    let request: ConfirmRequest
    var checking: MoveGate.Checking?
    var tint: Color
    var onCancel: () -> Void
    var onConfirm: () -> Void
    @State private var showRefused = false

    private var again: Bool { !request.touched.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            list
            if !request.refused.isEmpty { refusedSection }
            buttons
        }
        .toolSheet(width: 560, onCancel: onCancel)
        .animation(.hitShort, value: again)
        .animation(.hitShort, value: checking)
        .onChange(of: again) { _, on in if on { Speak.say(title + "。" + subtitle, urgent: true) } }
        .onChange(of: checking != nil) { _, on in if on { Speak.say("正在再核对一遍") } }
    }

    // MARK: 标题

    private var title: String {
        guard again else { return request.title ?? "移到废纸篓？" }
        return request.touched.count == 1 ? "刚才里面又有改动，还要移走吗？" : "刚才有 \(request.touched.count.formatted()) 个文件夹又有改动，还要移走吗？"
    }

    private var subtitle: String {
        let total = "共 \(request.count.formatted()) 项，约 \(Bytes.format(request.bytes))。"
        if again { return "标了铅笔的文件夹里又写进了东西，可能还有程序在用。\(total)现在什么都还没有移动。" }
        return request.note ?? total + "在废纸篓里可以找回；清倒废纸篓后就找不回了。"
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            IconBadge(symbol: again ? "pencil.circle.fill" : "trash.fill", tint: again ? Color(hex: 0xFBBF24) : tint, size: 46)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.rounded(20, .bold))
                    .foregroundStyle(.white)
                    .contentTransition(.opacity)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.rounded(13))
                    .foregroundStyle(.dim(0.7))
                    .contentTransition(.numericText())
                    .animation(.hitShort, value: request.bytes)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(request.remarks, id: \.self) { r in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: r.symbol).font(.system(size: 11))
                        Text(r.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.rounded(12.5, .medium))
                    .foregroundStyle(Color(hex: 0xFCD34D))
                    .accessibilityElement(children: .combine)
                }
                reclaimLine
                if request.covered > 0 {
                    Text("另有 \(request.covered.formatted()) 项就在这些文件夹里，会一起移走。")
                        .font(.rounded(12, .medium))
                        .foregroundStyle(.onPanel)
                }
            }
        }
    }

    @ViewBuilder
    private var reclaimLine: some View {
        HStack(spacing: 6) {
            if let r = request.reclaim {
                Image(systemName: "sparkles").foregroundStyle(tint)
                Text(reclaimText(r))
                    .contentTransition(.numericText())
                if r.freedAtLeast < r.allocated * 95 / 100 {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.onPanel)
                        .help("有些文件和别处共用磁盘空间（APFS 克隆或硬链接），移走它们不会腾出这部分。")
                }
            } else {
                ProgressView().controlSize(.mini)
                Text("正在算清倒后能腾出多少…")
            }
        }
        .font(.rounded(12, .medium))
        .foregroundStyle(.onPanel)
        .animation(.hitShort, value: request.reclaim)
    }

    private func reclaimText(_ r: ReclaimEstimate) -> String {
        if r.freedAtLeast == 0 && r.complete { return "清倒废纸篓也腾不出空间：这些数据别处还在用" }
        let more = r.complete ? "" : "，还在细算"
        return "清倒废纸篓后至少腾出 \(Bytes.format(r.freedAtLeast))\(more)"
    }

    // MARK: 列表

    private var groups: [(title: String, symbol: String?, tint: Color, items: [ConfirmRequest.Item], before: [String])] {
        // 分阶段的请求按阶段分节；普通请求按来源页分组
        if request.sections.count > 1 || !(request.sections.first?.label.isEmpty ?? true) {
            return request.sections.map { ($0.label, nil, tint, $0.items, $0.before) }
        }
        let items = request.items
        let before = request.sections.first?.before ?? []
        let pages = ToolPage.allCases.filter { p in items.contains { $0.candidate.page == p } }
        if pages == [.video] {
            // 一组一组列：不分开的话大小看着是乱的
            let kinds = VideoGroup.allCases.filter { k in items.contains { $0.candidate.video?.group == k } }
            if kinds.count > 1 { return kinds.map { k in (k.title, k.symbol, tint, items.filter { $0.candidate.video?.group == k }, []) } }
        }
        if pages.count <= 1 { return [("", nil, tint, items, before)] }
        return pages.map { p in (p.title, p.symbol, p.tint, items.filter { $0.candidate.page == p }, []) }
            + (before.isEmpty ? [] : [("", nil, tint, [], before)])
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, g in
                    if !g.title.isEmpty {
                        HStack(spacing: 6) {
                            Group {
                                if let s = g.symbol { Image(systemName: s) }
                                Text(g.title)
                            }
                            .foregroundStyle(g.tint)
                            Spacer()
                            Text(Bytes.format(g.items.reduce(0) { $0 + $1.candidate.bytes }))
                                .monospacedDigit()
                                .foregroundStyle(.onPanel)
                        }
                        .font(.rounded(11.5, .semibold))
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                        .padding(.horizontal, 8)
                        .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(g.before, id: \.self) { b in
                        Label(b, systemImage: "pause.circle.fill")
                            .font(.rounded(11.5, .medium))
                            .foregroundStyle(Color(hex: 0xFBBF24))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                    }
                    ForEach(g.items) { item in ConfirmRow(item: item) }
                }
            }
            .padding(.vertical, 6)
        }
        .modifier(MoreBelow(count: request.count))
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.08)))
    }

    private var refusedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.hitShort) { showRefused.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "nosign")
                    Text("这些不会移动（\(request.refused.count.formatted()) 项）")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(showRefused ? 90 : 0))
                }
                .font(.rounded(12, .semibold))
                .foregroundStyle(.onPanel)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(showRefused ? "收起原因" : "展开原因")
            if showRefused {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(request.refused, id: \.path) { r in
                            VStack(alignment: .leading, spacing: 1) {
                                Text((r.path as NSString).lastPathComponent)
                                    .font(.rounded(12, .medium)).foregroundStyle(.dim(0.8))
                                Text(r.reason.isEmpty ? r.code : r.reason)
                                    .font(.rounded(11)).foregroundStyle(Color(hex: 0xFCA5A5).opacity(0.85))
                            }
                            .padding(.horizontal, 8)
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .frame(maxHeight: 110)
                .transition(.opacity)
            }
        }
    }

    // MARK: 按钮

    private var buttons: some View {
        HStack(spacing: 12) {
            if let c = checking {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from: c.since, by: 1)) { t in
                        let s = max(0, Int(t.date.timeIntervalSince(c.since)))
                        Text("动手之前再核对一遍，\(c.count.formatted()) 项" + (s >= 2 ? "，已经 \(s) 秒" : "…"))
                            .font(.rounded(12, .medium)).monospacedDigit()
                            .foregroundStyle(.dim(0.8))
                    }
                }
                .accessibilityElement(children: .combine)
                .transition(.opacity)
            } else {
                Text("快捷键 ⌘⌫ 确认")
                    .font(.rounded(11))
                    .foregroundStyle(.dim(0.5))
                    .transition(.opacity)
            }
            Spacer()
            // 默认按钮：回车只会取消
            SheetCancelButton(title: checking == nil ? "取消" : "停下", action: onCancel)
            Button(role: .destructive, action: onConfirm) {
                Label("移到废纸篓", systemImage: "trash.fill")
            }
            .buttonStyle(GlowButtonStyle(tint: .destructive, large: false, shine: false))
            .disabled(checking != nil)
            .onDeleteKey(.command, enabled: checking == nil) { onConfirm() }
            .accessibilityHint("把 \(request.count.formatted()) 项移到废纸篓，可以撤销")
        }
    }
}

/// 表单里的一行。
private struct ConfirmRow: View, Equatable {
    let item: ConfirmRequest.Item

    nonisolated static func == (a: ConfirmRow, b: ConfirmRow) -> Bool { a.item == b.item }

    var body: some View {
        let c = item.candidate
        HStack(spacing: 10) {
            if c.path.lowercased().hasSuffix(".app") {
                AppIconImage(path: c.path, side: 20).frame(width: 18)
            } else {
                Image(systemName: item.isDir ? "folder.fill" : "doc.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(c.page.tint.opacity(0.9))
                    .frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(c.name).font(.rounded(12.5, .medium)).foregroundStyle(.white).lineLimit(1)
                Text(ToolEnv.abbreviate(c.path))
                    .font(.rounded(10.5)).foregroundStyle(.onPanel)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            ForEach(item.warn, id: \.self) { w in
                Image(systemName: TrashWarning.symbol(w))
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: 0xFBBF24))
                    .help(TrashWarning.text(w))
                    .accessibilityLabel(TrashWarning.text(w))
            }
            Text(Bytes.format(c.bytes))
                .font(.rounded(12, .medium)).monospacedDigit()
                .foregroundStyle(.dim(0.75))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(c.name)，\(Bytes.format(c.bytes))，在 \(ToolEnv.folder(of: c.path))"
            + (item.warn.isEmpty ? "" : "，" + item.warn.map(TrashWarning.text).joined(separator: "；")))
    }
}

import Darwin
import SwiftUI

// 「移走记录」面板：按批次组成时间线（时间、来自哪一页、项数、大小）。
// 每项可以「放回原处」（走 UndoCenter.restore）或「在废纸篓中显示」；整批放回要先确认。
// 废纸篓里已经找不到的项显示「已从废纸篓清除」；stat 返回 EPERM 时显示「状态未知」。
// 没能放回的，原因就写在那一行上（提示条在表单后面，看不清也点不到，所以这里不弹）。

struct HistorySheet: View {
    @Environment(ToolsModel.self) private var tools
    @Environment(\.dismiss) private var dismiss
    @State private var expanded: Set<String> = []
    @State private var status: [String: EntryStatus] = [:]
    @State private var confirmBatch: JournalBatch?
    /// 放回之后还有话要说（有几项没放回去、后台项没启动）。
    @State private var note: String?

    enum EntryStatus {
        case inTrash, gone, unknown
        var text: String {
            switch self {
            case .inTrash: return ""
            case .gone: return "已从废纸篓清除"
            case .unknown: return "状态未知"
            }
        }
    }

    var body: some View {
        let batches = tools.journal.batches
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(symbol: "clock.arrow.circlepath", tint: Palette.idle.glow, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("移走记录").font(.rounded(20, .bold)).foregroundStyle(.white)
                        .accessibilityAddTraits(.isHeader)
                    Text("最近 30 天由 Gleam 移进废纸篓的东西。清倒废纸篓之前都能放回原处。")
                        .font(.rounded(12.5)).foregroundStyle(.onPanel)
                }
                Spacer()
            }
            if batches.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.system(size: 34)).foregroundStyle(.dim(0.25))
                    Text("还没有移走过任何东西").font(.rounded(13)).foregroundStyle(.onPanel)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(batches) { b in batchCard(b) }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.never)
                .modifier(MoreBelow(count: batches.count, unit: "批"))
                .frame(minHeight: 220, maxHeight: 420)
            }
            HStack {
                if let note { Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.rounded(12, .medium)).foregroundStyle(Color(hex: 0xFCD34D))
                        .fixedSize(horizontal: false, vertical: true).transition(.opacity)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(GhostButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .toolSheet(width: 600) { dismiss() }
        .task(id: tools.journal.entries.count) { await refreshStatus() }
        .onChange(of: tools.historyOpens) { _, ids in withAnimation(.hitShort) { expanded.formUnion(ids) } }
        .alert("全部放回原处？", isPresented: Binding(get: { confirmBatch != nil }, set: { if !$0 { confirmBatch = nil } })) {
            Button("放回") {
                if let b = confirmBatch { restore(b.entries.filter { !tools.journal.isRestored($0) }) }
                confirmBatch = nil
            }
            Button("取消", role: .cancel) { confirmBatch = nil }
        } message: {
            if let b = confirmBatch { Text("\(b.entries.filter { !tools.journal.isRestored($0) }.count.formatted()) 项会回到原来的位置。原处已有同名项的会跳过。") }
        }
    }

    private func batchCard(_ b: JournalBatch) -> some View {
        let page = ToolPage(rawValue: b.page)
        let open = expanded.contains(b.id)
        let pending = b.entries.filter { !tools.journal.isRestored($0) && status[$0.trashed] != .gone }
        func toggleOpen() {
            withAnimation(.hitShort) {
                if open { expanded.remove(b.id) } else { expanded.insert(b.id) }
            }
        }
        return VStack(alignment: .leading, spacing: 6) {
            // 「全部放回…」不能放在展开按钮的 label 里：按钮套按钮时，里面那个点不准、VoiceOver 也念不到
            HStack(spacing: 10) {
                Button(action: toggleOpen) {
                    HStack(spacing: 10) {
                        Image(systemName: page?.symbol ?? "trash")
                            .foregroundStyle(page?.tint ?? .white)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(b.at.formatted(date: .abbreviated, time: .shortened))
                                .font(.rounded(13, .semibold)).foregroundStyle(.white)
                            Text("\(page?.title ?? b.page) · \(b.entries.count.formatted()) 项 · \(Bytes.format(b.bytes))")
                                .font(.rounded(11.5)).foregroundStyle(.onPanel)
                        }
                        Spacer()
                        if pending.isEmpty {
                            let allRestored = b.entries.allSatisfy { tools.journal.isRestored($0) }
                            Text(allRestored ? "已放回" : "已不在废纸篓")
                                .font(.rounded(11.5, .medium))
                                .foregroundStyle(allRestored ? AnyShapeStyle(Color(hex: 0x34D399)) : AnyShapeStyle(.onPanel))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(b.at.formatted(date: .abbreviated, time: .shortened))，\(page?.title ?? b.page)，\(b.entries.count.formatted()) 项，\(Bytes.format(b.bytes))")
                .accessibilityHint(open ? "收起" : "展开")
                if pending.count > 1 {
                    Button("全部放回…") { confirmBatch = b }
                        .buttonStyle(.plain)
                        .font(.rounded(12, .medium))
                        .foregroundStyle(.dim(0.8))
                }
                Button(action: toggleOpen) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.dim(0.45))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 18, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
            if open {
                // 一批可能有几千项：只建看得见的几行。全部建出来要停好几秒，还多占一个多 GB 内存
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(b.entries) { e in entryRow(e) }
                }
                .transition(.opacity)
            }
        }
        .padding(12)
        .glassPanel(cornerRadius: 14)
    }

    private func entryRow(_ e: JournalEntry) -> some View {
        let restored = tools.journal.isRestored(e)
        let st = status[e.trashed] ?? .inTrash
        let why = restored ? nil : tools.undo.failures[e.trashed]
        let open = !restored && st != .gone
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(e.name).font(.rounded(12.5, .medium)).foregroundStyle(.white).lineLimit(1)
                Text(ToolEnv.abbreviate(e.original)).font(.rounded(10.5)).foregroundStyle(.onPanel)
                    .lineLimit(1).truncationMode(.middle)
                if let why, open {
                    Label("没能放回：\(why.text)", systemImage: "exclamationmark.triangle.fill")
                        .font(.rounded(11.5, .medium)).foregroundStyle(Color(hex: 0xFCD34D))
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            Spacer(minLength: 8)
            Text(Bytes.format(e.bytes)).font(.rounded(11.5)).monospacedDigit().foregroundStyle(.onPanel)
            if restored {
                Label("已放回", systemImage: "checkmark").font(.rounded(11.5, .medium)).foregroundStyle(Color(hex: 0x34D399))
            } else if st == .gone {
                Text(st.text).font(.rounded(11.5)).foregroundStyle(.onPanel)
            } else {
                // 看不了废纸篓时也让用户试：访达能选中它，放不回时会说明原因
                if st == .unknown { Text(st.text).font(.rounded(11.5)).foregroundStyle(.onPanel) }
                Button("在废纸篓中显示") { tools.undo.revealInTrash([e.trashed]) }
                    .buttonStyle(.plain).font(.rounded(11.5)).foregroundStyle(.dim(0.7))
                Button(why == nil ? "放回原处" : "再试一次") { restore([e]) }
                    .buttonStyle(.plain).font(.rounded(11.5, .semibold)).foregroundStyle(Palette.idle.accent)
                    .disabled(tools.undo.restoring)
            }
        }
        .padding(.leading, 30)
        .opacity(st == .gone ? 0.6 : 1)
        // 旁白把一行当成一个：默认操作是「放回原处」。让系统自己合并的话，默认操作会落到第一个按钮上，也就是打开访达
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(e.name)，\(Bytes.format(e.bytes))，原来在 \(ToolEnv.folder(of: e.original))")
        .accessibilityValue(restored ? "已放回" : why.map { "没能放回，\($0.text)" } ?? st.text)
        .accessibilityHint(open ? "放回原处" : "")
        .accessibilityAddTraits(open ? .isButton : .isStaticText)
        .accessibilityActions {
            if open {
                Button("放回原处") { restore([e]) }
                Button("在废纸篓中显示") { tools.undo.revealInTrash([e.trashed]) }
            }
        }
        .accessibilityAction { if open { restore([e]) } }
    }

    private func restore(_ entries: [JournalEntry]) {
        guard !entries.isEmpty, !tools.undo.restoring else { return }
        Task {
            // 声音由 UndoCenter 响：真的放回了才有
            let outcome = await tools.undo.restore(entries)
            tools.undo.report(outcome, inSheet: true)
            withAnimation(.hitShort) {
                note = !outcome.agentsDown.isEmpty ? "后台项 \(outcome.agentsDown.joined(separator: "、")) 没能重新启动，注销再登录后生效"
                    : outcome.failed.count > 1 ? "\(outcome.failed.count.formatted()) 项没能放回，原因写在各自下面" : nil
                // 没放回去的那一批要展开着，才看得到原因
                for (e, _) in outcome.failed { expanded.insert(e.batch) }
            }
            await refreshStatus()
        }
    }

    /// 在后台看看每一项还在不在废纸篓里。
    private func refreshStatus() async {
        let paths = tools.journal.entries.map(\.trashed)
        let result = await Task.detached(priority: .utility) { () -> [String: EntryStatus] in
            var out: [String: EntryStatus] = [:]
            for p in paths {
                var st = stat()
                if lstat(p, &st) == 0 { out[p] = .inTrash }
                else if errno == EPERM || errno == EACCES { out[p] = .unknown }
                else { out[p] = .gone }
            }
            return out
        }.value
        status = result
    }
}

import SwiftUI

// 移走之前的两张表单：先列清单（公用的 TrashConfirmSheet），再是 VideoGate 的核对和追问。
// 同一张表单里换内容，不关了再开。追问时每一项都要自己点头，默认一个都不点；拦下来的写明原因。

/// ToolHost 的确认表单里放这个：平时是公用的那张，视频工程的闸门一开始工作就换成 VideoGateSheet，直到关上。
struct TrashSheetContent: View {
    let request: ConfirmRequest
    let trash: TrashService
    var tint: Color
    /// 闸门走完、表单往下收的时候，内容不能再闪回第一张。记的是走闸门时清单上标着哪些「又有改动」：
    /// 清单变了、要再问一次时，得回到第一张。
    @State private var gated: Set<String>?

    var body: some View {
        // 闸门之后的那一遍核对要是慢了（>0.4 秒），也回到第一张，那里写着在做什么
        let film = !trash.video.stage.isIdle || (gated == request.touched && trash.gate.checking == nil)
        ZStack {
            if film {
                VideoGateSheet(gate: trash.video, tint: tint, onCancel: { trash.cancel() })
                    .onAppear { gated = request.touched }
                    .transition(.opacity)
            } else {
                TrashConfirmSheet(request: request, checking: trash.gate.checking, tint: tint,
                                  onCancel: { trash.cancel() }, onConfirm: { trash.confirm() })
                    .transition(.opacity)
            }
        }
        .animation(.hitShort, value: film)
        .onChange(of: trash.gate.checking != nil) { _, slow in if slow { gated = nil } }
    }
}

struct VideoGateSheet: View {
    let gate: VideoGate
    var tint: Color
    var onCancel: () -> Void
    /// 收起的时候还显示最后的样子。
    @State private var last: VideoGate.Stage = .idle

    var body: some View {
        let stage = gate.stage.isIdle ? last : gate.stage
        VStack(alignment: .leading, spacing: 0) {
            switch stage {
            case .idle: Color.clear.frame(height: 120)
            case .checking(let c): Checking(checking: c, tint: tint, onCancel: onCancel).transition(.opacity)
            case .asking(let a): Asking(gate: gate, ask: a, tint: tint, onCancel: onCancel).transition(.opacity)
            }
        }
        .toolSheet(width: 600, onCancel: onCancel)
        .onChange(of: gate.stageTick, initial: true) { if !gate.stage.isIdle { last = gate.stage } }
        .animation(.hitShort, value: gate.stageTick)
    }
}

// MARK: - 正在核对

private struct Checking: View {
    var checking: VideoGate.Checking
    var tint: Color
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(symbol: "film.stack.fill", tint: tint, size: 46)
                VStack(alignment: .leading, spacing: 6) {
                    Text(checking.stopping ? "正在停下…" : checking.again ? "动手之前再核对一遍" : "正在核对\(who)").font(.rounded(20, .bold)).foregroundStyle(.white)
                        .lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                    Text(checking.stopping ? "等引擎把手上这一步收住就好。没有移动任何东西。" : "看看扫描以后有没有变、有没有程序正在用、别的工程和说明里有没有提到。还没有移动任何东西。")
                        .font(.rounded(13)).foregroundStyle(.dim(0.72)).fixedSize(horizontal: false, vertical: true)
                }
            }
            TimelineView(.periodic(from: checking.since, by: 1)) { t in
                let s = max(0, Int(t.date.timeIntervalSince(checking.since)))
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView().progressViewStyle(.linear).tint(tint)
                    Text(s < 3 ? "一共 \(checking.count.formatted()) 项" : "一共 \(checking.count.formatted()) 项，已经 \(s) 秒，一般不超过 10 秒")
                        .font(.rounded(12)).monospacedDigit().foregroundStyle(.dim(0.68))
                }
            }
            HStack {
                Spacer()
                SheetCancelButton(title: "停下", action: onCancel).disabled(checking.stopping)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var who: String { checking.projects.count == 1 ? "“\(checking.projects[0])”" : "" }
}

// MARK: - 再问一次

extension VideoGate {
    /// 按钮上写移几项、能腾出多少；一点也腾不出来时不写「0 B」（上面那句说明写着占用多少）。
    static func button(_ n: Int, whole: Bool, freed: Int64, upTo: Bool) -> String {
        if n == 0 || whole && freed == 0 { return "移到废纸篓" }
        let size = freed > 0 ? (upTo ? "最多 " : "") + Bytes.format(freed) : nil
        return "移走 " + [whole ? nil : "\(n.formatted()) 项", size].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct Asking: View {
    let gate: VideoGate
    var ask: VideoGate.Ask
    var tint: Color
    var onCancel: () -> Void
    /// 每一项都从眼前滚过去了，才能一次全点上。
    @State private var seenAll = false

    var body: some View {
        let moving = gate.willMove
        let freed = moving.reduce(0) { $0 + gate.size($1).bytes }
        let upTo = moving.contains { gate.size($0).upTo }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(symbol: ask.nothingLeft ? "nosign" : ask.whole ? "folder.fill" : "hand.raised.fill",
                          tint: ask.nothingLeft || ask.whole || !ask.doubtful.isEmpty ? VideoInk.amber : tint, size: 46)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.rounded(20, .bold)).foregroundStyle(.white).lineLimit(2).accessibilityAddTraits(.isHeader)
                    Text(detail).font(.rounded(13)).foregroundStyle(.dim(0.74)).fixedSize(horizontal: false, vertical: true)
                }
            }
            LongList(limit: 380, count: ask.doubtful.count + (ask.refused.isEmpty ? 0 : 1), seenAll: $seenAll) { content }
            HStack(spacing: 12) {
                if ask.doubtful.count > 2 {
                    let all = ask.doubtful.allSatisfy { gate.accepted.contains($0.id) }
                    Button(all ? "一个都不移" : "\(ask.doubtful.count.formatted()) 项都仍然移走") { gate.acceptAll(!all) }.buttonStyle(QuietButtonStyle())
                        .disabled(!seenAll && !all)
                        .opacity(seenAll || all ? 1 : 0.45)
                        .help(seenAll || all ? "" : "先往下看完每一项的提醒")
                }
                Spacer()
                SheetCancelButton(title: ask.nothingLeft ? "知道了" : "取消", hint: ask.nothingLeft ? "关上这张表单" : "不移动任何东西", action: onCancel)
                if !ask.nothingLeft {
                    Button(role: .destructive) { gate.proceed() } label: {
                        Label(VideoGate.button(moving.count, whole: ask.whole, freed: freed, upTo: upTo), systemImage: "trash.fill").monospacedDigit()
                    }
                    .buttonStyle(GlowButtonStyle(tint: .destructive, large: false, shine: false))
                    .disabled(moving.isEmpty)
                    .onDeleteKey(.command, enabled: !moving.isEmpty) { gate.proceed() }
                    .help(moving.isEmpty ? "先把上面要移走的点上" : "移到废纸篓，可以撤销（⌘⌫）")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var only: VideoVerdict? { ask.doubtful.first ?? ask.clean.first }

    private var title: String {
        if ask.nothingLeft { return ask.refused.count == 1 ? "“\(ask.refused[0].candidate.name)”没有移动" : "这几项都没有移动" }
        if ask.whole { return "移走整个“\(only?.candidate.name ?? "")”？" }
        if ask.changed { return "刚才又有变化，再确认一次" }
        if ask.doubtful.isEmpty { return "有 \(ask.refused.count.formatted()) 项不能移，其余的照常？" }
        return "有 \(ask.doubtful.count.formatted()) 项要你再看一眼"
    }

    private var detail: String {
        if ask.nothingLeft { return "原因写在下面。没有移动任何东西。" }
        if ask.whole, let c = only?.candidate {
            let size = gate.size(c)
            let extra = VideoText.occupied(c.video?.occupied ?? size.bytes, freed: size.bytes).map { "（\($0)）" } ?? ""
            let freed = size.upTo ? "清倒后最多腾出 \(Bytes.format(size.bytes))，正在逐个文件算实数" : "清倒后能腾出 \(Bytes.format(size.bytes))\(extra)"
            return "源码、素材和成片都会一起移到废纸篓：\((c.files ?? c.video?.files ?? 0).formatted()) 个文件，\(freed)。清倒之前都可以放回来。"
        }
        if ask.doubtful.isEmpty { return "拦下来的写着原因，不会动它们。" }
        return ask.clean.isEmpty ? "点上的才会移走，没点的留在原处。" : "点上的才会移走，没点的留在原处。其余 \(ask.clean.count.formatted()) 项没有问题，照常移走。"
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if ask.whole, let v = only { WholeFacts(verdict: v) }
            ForEach(ask.doubtful) { v in Doubt(gate: gate, verdict: v, whole: ask.whole) }
            if !ask.refused.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    if !ask.nothingLeft { Label("不会移动的 \(ask.refused.count.formatted()) 项", systemImage: "nosign").font(.rounded(12, .semibold)).foregroundStyle(.dim(0.72)) }
                    ForEach(ask.refused) { r in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(r.candidate.name).font(.rounded(13, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                            Text(r.reason).font(.rounded(12)).foregroundStyle(VideoInk.rose).fixedSize(horizontal: false, vertical: true)
                            Refs(paths: r.refs)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.05)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 放不下就滚动，并且说清楚下面还有几项（见 MoreBelow）。
private struct LongList<Content: View>: View {
    var limit: CGFloat
    var count: Int
    @Binding var seenAll: Bool
    @ViewBuilder var content: () -> Content
    @State private var full: CGFloat = 0

    var body: some View {
        ScrollView {
            content().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { full = $0 }
                .padding(.trailing, full > limit ? 10 : 0)
        }
        .scrollDisabled(full <= limit)
        .scrollIndicators(full > limit ? .visible : .hidden)
        .frame(height: min(full, limit))
        .modifier(MoreBelow(count: count) { if full > 0 { seenAll = true } })
        .onChange(of: full) { if full > 0, full <= limit { seenAll = true } }
    }
}

enum VideoInk {
    static let amber = Color(hex: 0xFCD34D)
    static let mint = Color(hex: 0x6EE7B7)
    static let rose = Color(hex: 0xFDA4AF)
}

/// 整个工程：源码仓库是什么情况、在哪里。
private struct WholeFacts: View {
    var verdict: VideoVerdict

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            line("folder", ToolEnv.abbreviate(verdict.candidate.path), .white.opacity(0.78))
            if verdict.git.isEmpty {
                line("arrow.triangle.branch", "没有 git 仓库：源码只有这一份，清倒以后就没有了", VideoInk.amber)
            }
            ForEach(Array(verdict.git.enumerated()), id: \.offset) { _, g in
                let name = g.path.map { $0 == verdict.candidate.path ? "git" : "git（\(($0 as NSString).lastPathComponent)）" } ?? "git"
                if g.settled {
                    // 仓库比要移走的大：stash 跟着仓库留在原处，有没有都不在这里说「没有」
                    let above = g.path.map { verdict.candidate.path.hasPrefix($0 + "/") } ?? false
                    line("checkmark.circle.fill", "\(name)：" + (above ? "这里面的都提交并推送了，没有被忽略的；仓库留在原处" : "都提交并推送了，没有被忽略的，也没有 stash"), VideoInk.mint)
                }
                // 只有一个仓库时，下面的提醒里已经说了有几处
                else if let c = g.concern { if verdict.git.count > 1 || !asked { line("exclamationmark.triangle.fill", "\(name)：\(c)", VideoInk.amber) } }
                else if verdict.git.count > 1 || !asked { line("arrow.triangle.branch", "\(name)：已提交的都推送了，别的看下面", .white.opacity(0.78)) }
            }
            if !verdict.questions.contains(where: { VideoQuestion.usage.contains($0.code) }) { line("checkmark.circle.fill", "没有找到别处在用它", VideoInk.mint) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.05)))
    }

    private var asked: Bool { verdict.questions.contains { $0.code.hasPrefix("git_") } }

    private func line(_ symbol: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).frame(width: 16).accessibilityHidden(true)
            Text(text).font(.rounded(12.5)).foregroundStyle(.dim(0.88)).lineLimit(1).truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 有提醒的一项：每个提醒一句话，下面是要用户自己点的「仍然移走」。
private struct Doubt: View {
    let gate: VideoGate
    var verdict: VideoVerdict
    var whole: Bool

    var body: some View {
        let on = gate.accepted.contains(verdict.id)
        VStack(alignment: .leading, spacing: 8) {
            if !whole {
                HStack(spacing: 8) {
                    Text(verdict.candidate.name).font(.rounded(13.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text((gate.size(verdict.candidate).upTo ? "最多 " : "") + Bytes.format(gate.size(verdict.candidate).bytes)).font(.rounded(12.5, .medium)).monospacedDigit().foregroundStyle(.dim(0.75))
                }
            }
            if let r = verdict.reason {
                Text(r).font(.rounded(12)).foregroundStyle(.dim(0.72)).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, whole ? 0 : -5)
            }
            ForEach(verdict.questions) { q in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: q.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(VideoInk.amber).frame(width: 16).accessibilityHidden(true)
                        Text(q.text).font(.rounded(12.5)).foregroundStyle(.dim(0.9)).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(q.quotes.prefix(4).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.rounded(12, .medium)).foregroundStyle(.dim(0.9)).lineLimit(3)
                            .padding(.leading, 9)
                            .overlay(alignment: .leading) { Capsule().fill(VideoInk.amber.opacity(0.7)).frame(width: 2) }
                            .padding(.leading, 24)
                            .accessibilityLabel("原话：\(line)")
                    }
                    if q.quotes.count > 4 { Text("还有 \(q.quotes.count - 4) 条").font(.rounded(11.5)).foregroundStyle(.dim(0.72)).padding(.leading, 24) }
                    // 云端的那句已经说了一共多少个，列出来的只是例子
                    Refs(paths: q.refs, examples: q.examples).padding(.leading, 24)
                }
            }
            Button { Sound.play(.click, volume: 0.6); withAnimation(.hitShort) { gate.toggle(verdict.id) } } label: {
                HStack(spacing: 8) {
                    CheckCircle(state: on ? .on : .off, tint: .destructive, size: 18)
                    Text(whole ? "我都知道了，仍然移走整个文件夹" : "仍然移走它").font(.rounded(12.5, .semibold)).foregroundStyle(.dim(on ? 1 : 0.85))
                }
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("仍然移走 \(verdict.candidate.name)")
            .accessibilityValue(on ? "已选" : "未选")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VideoInk.amber.opacity(on ? 0.12 : 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VideoInk.amber.opacity(on ? 0.5 : 0.22), lineWidth: 1))
    }
}

private struct Refs: View {
    var paths: [String]
    /// 只是例子：总数在上面那句话里，不再写「还有几处」。
    var examples = false
    private static let limit = 4

    var body: some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(paths.prefix(Self.limit).enumerated()), id: \.offset) { _, p in
                    Text(ToolEnv.abbreviate(p)).font(.rounded(11.5)).foregroundStyle(.dim(0.72)).lineLimit(1).truncationMode(.middle)
                }
                if paths.count > Self.limit, !examples { Text("还有 \(paths.count - Self.limit) 处").font(.rounded(11.5)).foregroundStyle(.dim(0.72)) }
            }
            .help(paths.map(ToolEnv.abbreviate).joined(separator: "\n"))
        }
    }
}


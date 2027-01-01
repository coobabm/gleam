import SwiftUI

// 一个工程（或其中一期）的明细：一条大横条、六组的标签、当前这一组的列表。
// 每一项用一行话说明为什么勾、为什么没勾；名字重复的（S01、frames、raw.mp4）带着上层文件夹和属于哪一期。

struct VideoDetail: View {
    let model: VideoModel
    let place: VideoPlace

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VideoBar(shares: place.shares, total: place.bytes, focus: focusGroup, height: 11)
                .padding(.horizontal, VideoLayout.side)
            TabBar(model: model, place: place)
                .padding(.horizontal, VideoLayout.side)
            ZStack {
                switch place.tab {
                case .episodes: EpisodeList(model: model, project: place.project)
                case .group(.versions): VideoSetList(model: model, sets: place.sets, showsEpisode: place.episode == nil)
                case .group(.whole): WholeList(model: model, project: place.project, episode: place.episode)
                case .group(let g): VideoItemList(model: model, group: g, list: place.list(g), showsEpisode: place.episode == nil)
                }
            }
            .pane(anchor: .top)
            .id(place.tab)
            .transition(.opacity.animation(.easeOut(duration: 0.14)))
        }
    }

    private var focusGroup: VideoGroup? {
        if case .group(let g) = place.tab, g != .whole { return g }
        return nil
    }
}

private struct TabBar: View {
    let model: VideoModel
    let place: VideoPlace

    var body: some View {
        let shares = place.shares, project = place.project
        let tabs = model.tabs(project, place.episode?.id)
        ChipRow(chips: tabs.map { t in
            switch t {
            case .episodes: return ChipText(title: "各期", detail: "\(project.episodes.count)", dot: false, on: place.tab == t)
            case .group(.whole): return ChipText(title: place.episode == nil ? "整个工程" : "整一期", on: place.tab == t)
            case .group(let g): return ChipText(title: g.title, detail: Bytes.format(shares.first { $0.group == g }?.bytes ?? 0), on: place.tab == t)
            }
        }, selected: place.tab.id) { fit in
            ForEach(tabs, id: \.id) { t in
                switch t {
                case .episodes:
                    VideoChip(title: "各期", detail: "\(project.episodes.count)", color: nil, on: place.tab == t, help: "按期看", fit: fit) { model.show(t) }
                case .group(.whole):
                    VideoChip(title: place.episode == nil ? "整个工程" : "整一期", detail: nil, color: VideoGroup.whole.color, on: place.tab == t, help: VideoGroup.whole.hint, fit: fit) { model.show(t) }
                case .group(let g):
                    VideoChip(title: g.title, detail: Bytes.format(shares.first { $0.group == g }?.bytes ?? 0), color: g.color, on: place.tab == t, help: g.hint, fit: fit) { model.show(t) }
                }
            }
        }
        .animation(.hitShort, value: place.tab)
        .transaction(value: shares) { $0.animation = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("分组")
    }
}

/// 一组上面的那句话和两个小按钮。
struct GroupLead: View {
    let model: VideoModel
    var group: VideoGroup
    var items: [VideoItem]
    var sets: [VideoSet] = []

    var body: some View {
        let on = items.filter { model.isOn($0.path) }.count
        HStack(spacing: 8) {
            Text(group.hint).font(.rounded(12)).foregroundStyle(.dim(0.68)).lineLimit(1)
            Spacer(minLength: 8)
            if group == .versions {
                Button { model.takeAdvice(in: sets) } label: { Label("按建议选中", systemImage: "wand.and.stars") }
                    .buttonStyle(QuietButtonStyle(tint: group.color))
                    .help("只勾建议移走的，“你来定”的一个都不勾")
            } else if group != .deps, items.contains(where: { $0.suggested != model.isOn($0.path) }) {
                Button("恢复默认") { model.resetPicks(items) }.buttonStyle(QuietButtonStyle(tint: group.color)).help("勾成 Gleam 建议的样子")
            }
            if on > 0 { Button("去掉 \(on) 个勾") { model.clearPicks(items) }.buttonStyle(QuietButtonStyle()) }
        }
        .slab(26)
        .padding(.horizontal, VideoLayout.side)
    }
}

// MARK: - 各期

private struct EpisodeList: View {
    let model: VideoModel
    let project: VideoProject
    @State private var born = Date()

    var body: some View {
        let list = project.episodes
        VideoList(label: "\(project.name)，\(list.count) 期", ids: list.map(\.id), focus: model.focus,
                  act: { model.open(VideoScope(project: project.id, episode: $0)) },
                  look: { id in if let c = project.episode(id)?.cover { QuickLook.shared.toggle([c]) } }) {
            ForEach(Array(list.enumerated()), id: \.element.id) { i, e in
                RowSlot(i, height: ScopeRow.height, born: born) {
                    ScopeRow(model: model, scope: VideoScope(project: project.id, episode: e.id), title: e.name, meta: meta(e),
                             short: e.finished == nil ? "还没有成品" : nil, badges: VideoBadge.of(e),
                             shares: e.shares, bytes: e.bytes, cover: e.cover, index: i)
                }
                .id(e.id)
            }
        }
    }

    private func meta(_ e: VideoEpisode) -> String {
        var s = [String]()
        if e.finished == nil { s.append("还没有成品") }
        if let a = VideoText.ago(e.lastActive) { s.append("\(a)动过") }
        return s.joined(separator: " · ")
    }
}

// MARK: - 逐帧画面、渲染缓存、中间文件、依赖

private struct VideoItemList: View {
    let model: VideoModel
    let group: VideoGroup
    let list: [VideoItem]
    let showsEpisode: Bool
    @State private var born = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupLead(model: model, group: group, items: list)
            VideoList(label: "\(group.title)，\(list.count.formatted()) 项", ids: list.map(\.id), focus: model.focus, spacing: 6,
                      act: { id in if let it = list.first(where: { $0.id == id }) { model.toggle(it) } },
                      look: { id in QuickLook.shared.toggle(list.map(Self.lookPath), at: list.firstIndex { $0.id == id } ?? 0) }) {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, it in
                    RowSlot(i, height: VideoItemRow.height, born: born) {
                        VideoItemRow(model: model, item: it, showsEpisode: showsEpisode) {
                            QuickLook.shared.toggle(list.map(Self.lookPath), at: list.firstIndex { $0.id == it.id } ?? 0)
                        }
                    }
                    .id(it.id)
                    .transition(VideoItemRow.leave)
                }
            }
        }
    }

    /// 逐帧画面看中间那一张，别的看它自己。
    private static func lookPath(_ it: VideoItem) -> String {
        it.group == .frames ? it.framePaths(3).dropFirst().first ?? it.path : it.path
    }
}

struct VideoItemRow: View {
    /// 移走：很快淡掉，剩下的往上补（补位跟着外面的 .hit 走）。
    static let leave: AnyTransition = .opacity.animation(.easeOut(duration: 0.14))
    static let height: CGFloat = 58

    let model: VideoModel
    let item: VideoItem
    var showsEpisode: Bool
    var look: () -> Void
    @State private var hover = false

    var body: some View {
        let carrier = model.carrier(of: item)
        let on = model.isOn(item.path) || carrier != nil
        HStack(spacing: 12) {
            CheckCircle(state: on ? .on : .off, tint: carrier == nil ? Palette.video.glow : .gray, size: 20)
                .opacity(carrier == nil ? 1 : 0.6)
                .frame(width: 24)
            picture
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(item.title).font(.rounded(13.5, .semibold)).foregroundStyle(.dim(on ? 1 : 0.88)).lineLimit(1).truncationMode(.middle)
                    if showsEpisode, let e = item.episode { EpisodeTag(name: e) }
                    if let c = item.count { Text("\(c) 张").font(.rounded(11)).foregroundStyle(.dim(0.68)) }
                    if let s = item.seconds { Text(VideoText.length(s)).font(.rounded(11)).monospacedDigit().foregroundStyle(.dim(0.68)) }
                }
                WhyLine(item: item, carrier: carrier?.title)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(Bytes.format(item.reclaimable)).font(.rounded(13.5, .semibold)).monospacedDigit().foregroundStyle(.dim(on ? 1 : 0.85))
                Text(VideoText.occupied(item.bytes, freed: item.reclaimable) ?? RelativeDate.ago(item.date)).font(.rounded(11)).monospacedDigit().foregroundStyle(.dim(0.68))
            }
            .lineLimit(1).fixedSize()
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .slab(Self.height)
        // 先合成一层，淡出和上移时不逐帧重画文字和齿孔
        .compositingGroup()
        .geometryGroup()
        .videoRow(hover: hover, focused: model.focus.on(item.id), on: on, radius: 12)
        .onTapGesture { model.focus.id = item.id; model.toggle(item) }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("快速查看", action: look)
            Button("在访达中显示") { VideoActions.reveal(item.path) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.title, item.episode, Bytes.format(item.reclaimable), item.reason, WhyLine.others(item).map { "还有：" + $0 }].compactMap { $0 }.joined(separator: "，"))
        .accessibilityValue(on ? "已勾选" : "未勾选")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.toggle(item) }
        .accessibilityAction(named: "快速查看", look)
        .accessibilityAction(named: "在访达中显示") { VideoActions.reveal(item.path) }
    }

    @ViewBuilder
    private var picture: some View {
        if item.group == .frames {
            VideoFrames(item: item)
        } else {
            VideoPicture(path: item.isFilm ? item.path : nil, size: CGSize(width: 62, height: 38), symbol: symbol, tint: item.group.color)
        }
    }

    private var symbol: String {
        switch item.kind {
        case "browser": return "globe"
        case "bundle": return "shippingbox"
        case "parts": return "rectangle.split.3x1.fill"
        case "stems": return "waveform"
        case "pass_log": return "doc.text.fill"
        default: return item.isDir ? item.group.symbol : "film"
        }
    }
}

struct EpisodeTag: View {
    var name: String

    var body: some View {
        Text(name).font(.rounded(10.5, .semibold)).foregroundStyle(.dim(0.82)).lineLimit(1)
            .padding(.horizontal, 7).frame(height: 17)
            .background(Capsule().fill(.white.opacity(0.1)))
    }
}

/// 一行话：为什么勾、为什么没勾。没勾的原因不止一个时，后面写上还有几个。
private struct WhyLine: View {
    var item: VideoItem
    var carrier: String?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold)).foregroundStyle(color)
            Text(text).lineLimit(1).truncationMode(.tail)
            if carrier == nil, let more { Text(more).foregroundStyle(color.opacity(0.95)).lineLimit(1).fixedSize() }
        }
        .font(.rounded(11.5))
        .foregroundStyle(.dim(0.7))
        .help(item.holds.isEmpty ? item.reason : item.reason + "\n没有默认勾的原因：" + item.holds.map(VideoGate.label).joined(separator: "、"))
    }

    /// reason 只说了第一个原因（写过要留的优先）：其余的是哪些。
    private static func rest(_ it: VideoItem) -> [String] {
        guard it.holds.count > 1 else { return [] }
        let first = it.holds.contains("keep_note") ? "keep_note" : it.holds[0]
        return it.holds.filter { $0 != first }
    }

    static func others(_ it: VideoItem) -> String? {
        let r = rest(it)
        return r.isEmpty ? nil : r.map(VideoGate.label).joined(separator: "、")
    }

    /// 源码后来改过，说明这一版不一定渲得回来：这件事不能只藏在提示里。
    private var more: String? {
        let r = Self.rest(item)
        guard !r.isEmpty else { return nil }
        guard r.contains("source_changed") else { return "另有 \(r.count) 个原因" }
        return "源码后来也改过" + (r.count > 1 ? "，还有 \(r.count - 1) 个原因" : "")
    }

    private var text: String {
        if let carrier { return "在 \(carrier) 里面，会跟着它一起移走" }
        return item.reason.isEmpty ? "没有说明" : item.reason
    }

    private var held: Bool { !item.suggested }
    private var symbol: String { carrier != nil ? "arrow.turn.down.right" : item.group == .deps ? "arrow.down.circle" : held ? "pause.circle.fill" : "checkmark.seal.fill" }
    private var color: Color { carrier != nil || item.group == .deps ? .white.opacity(0.7) : held ? Color(hex: 0xFCD34D) : Color(hex: 0x6EE7B7) }
}

// MARK: - 整个工程、整一期

/// 只能一个一个来：没有勾选圈，每一行自己一个按钮，点了先查清楚再问。
private struct WholeList: View {
    let model: VideoModel
    let project: VideoProject
    let episode: VideoEpisode?

    var body: some View {
        let e = episode
        let list: [VideoItem] = e.map { $0.whole.map { [$0] } ?? [] } ?? [project.whole].compactMap { $0 }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color(hex: 0xFCD34D)).accessibilityHidden(true)
                Text("源码、素材和成片都在里面。一次只能移一个，移走之前会查 git、查别处有没有用到它。").foregroundStyle(.dim(0.75)).lineLimit(1)
            }
            .font(.rounded(12))
            .frame(height: 26)
            .padding(.horizontal, VideoLayout.side)
            VideoList(label: "整个工程", ids: list.map(\.id) + (e == nil ? project.episodes.filter { $0.whole != nil }.map(\.id) : []), focus: model.focus,
                      act: { id in if let w = whole(id) { Task { await model.moveWhole(w) } } }, look: { _ in }) {
                ForEach(list) { w in
                    WholeRow(model: model, item: w, name: e?.name ?? project.name, badges: e.map(VideoBadge.of) ?? VideoBadge.of(project), id: w.id,
                             git: e == nil ? project.git : nil, big: true, scope: e?.bytes ?? project.bytes).id(w.id)
                }
                if e == nil {
                    ForEach(project.episodes.filter { $0.whole != nil }) { ep in
                        if let w = ep.whole { WholeRow(model: model, item: w, name: ep.name, badges: VideoBadge.of(ep), id: ep.id, git: nil, big: false, scope: ep.bytes).id(ep.id) }
                    }
                }
            }
        }
    }

    private func whole(_ id: String) -> VideoItem? {
        [project.whole].compactMap { $0 }.first { $0.id == id } ?? project.episode(id)?.whole ?? (episode?.whole?.id == id ? episode?.whole : nil)
    }
}

private struct WholeRow: View {
    let model: VideoModel
    let item: VideoItem
    var name: String
    var badges: [VideoBadge]
    var id: String
    var git: VideoGit?
    var big: Bool
    /// 列表里算在它名下的一共多少：比这个文件夹大，说明还有输出放在别处。
    var scope: Int64
    @State private var hover = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: big ? "folder.fill" : "folder").font(.system(size: big ? 22 : 17, weight: .semibold)).foregroundStyle(VideoGroup.whole.color)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VideoGroup.whole.color.opacity(0.16)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(name).font(.rounded(big ? 15.5 : 13.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                    ForEach(badges) { VideoBadgeView(badge: $0) }
                }
                // 放不下时先缩路径，后面的话说全
                HStack(spacing: 0) {
                    Text(ToolEnv.abbreviate(item.path)).truncationMode(.middle).frame(minWidth: 40, alignment: .leading)
                    Text(" · " + line).truncationMode(.tail).layoutPriority(1)
                }
                .font(.rounded(11.5)).foregroundStyle(.dim(0.7)).lineLimit(1)
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 8)
            Text((item.estimate ? "最多 " : "") + Bytes.format(item.reclaimable)).font(.rounded(14, .semibold)).monospacedDigit().foregroundStyle(.white).fixedSize()
                .help(item.estimate ? "和别处共用磁盘空间的部分腾不出来，所以是最多。点“移走”时会逐个文件算出实数" : "")
            Button(big ? "移走整个…" : "移走这一期…") { Task { await model.moveWhole(item) } }
                .buttonStyle(QuietButtonStyle(tint: Color(hex: 0xF87171)))
                .disabled(model.tools.trash.busy)
                .accessibilityLabel("移走整个 \(name)")
                .accessibilityHint("先核对，再列出 git 和别处的引用给你确认")
        }
        .padding(.horizontal, 12)
        .frame(height: big ? 72 : 58)
        .videoRow(hover: hover, focused: model.focus.on(id), radius: 13)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu { Button("在访达中显示") { VideoActions.reveal(item.path) } }
        .accessibilityElement(children: .contain)
    }

    private var line: String {
        var s = ["\(item.files.formatted()) 个文件"]
        if Double(item.bytes) < Double(scope) * 0.9 { s.append("只移这个文件夹，它放在别处的输出不算") }
        if let c = git?.concern { s.append("git：\(c)") }
        if !item.linkedBy.isEmpty { s.append("有 \(item.linkedBy.count) 处链接指着它") }
        return s.joined(separator: " · ")
    }
}

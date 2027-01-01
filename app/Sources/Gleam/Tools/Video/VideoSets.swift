import AVFoundation
import SwiftUI

// 多余的视频：一组版本一张卡片，几个版本并排放着，画面、长短、清晰度、大小、日期都能对着看。
// 建议留的那个有皇冠；可移走的、要你来定的各有标签。点一格就是勾上，一组里至少留一个（在 VideoModel.toggle 里拦）。

struct VideoSetList: View {
    let model: VideoModel
    let sets: [VideoSet]
    let showsEpisode: Bool
    /// 一排几格，跟着窗口宽窄变：太窄了日期写不下，太宽了每格中间一张小图、两边全是空的。
    @State private var columns = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupLead(model: model, group: .versions, items: sets.flatMap(\.items), sets: sets)
            ZStack {
                if columns > 0 {
                    // 方向键一格一格走：键盘停在某个版本上，空格看的就是它
                    VideoList(label: "多余的视频，\(sets.count.formatted()) 组", ids: sets.flatMap { $0.items.map(\.id) }, focus: model.focus, spacing: 0,
                              rows: SetPart.rows(sets, columns),
                              act: { id in if let it = sets.lazy.flatMap(\.items).first(where: { $0.id == id }) { model.toggle(it) } },
                              look: { id in if let s = sets.first(where: { $0.items.contains { $0.id == id } }) { Self.look(s, id) } },
                              place: { id in SetPart.place(of: id, in: sets, columns) },
                              head: { id in SetPart.head(over: id, in: sets, columns) }) {
                        ForEach(SetPart.parts(sets, columns)) { part in
                            SetCardPart(model: model, part: part, showsEpisode: showsEpisode).id(part.id)
                                .transition(VideoItemRow.leave)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: Int.self) { SetPart.fit($0.size.width) } action: { columns = $0 }
        }
    }

    static func look(_ s: VideoSet, _ id: String) {
        QuickLook.shared.toggle(s.items.map(\.path), at: s.items.firstIndex { $0.id == id } ?? 0)
    }
}

/// 一张卡片拆成一条一条放进列表：标题一条，每四个版本一条。同一支片子渲了几十版时，也只做看得见的那几条。
struct SetPart: Identifiable {
    var set: VideoSet
    /// 从第几个版本开始；nil 是标题。
    var at: Int?
    var columns: Int

    var id: String { "\(set.id)#\(at ?? -1)" }
    var isLast: Bool { at.map { $0 + columns >= set.items.count } ?? set.items.isEmpty }

    /// 列表有这么宽时排几格。
    static func fit(_ width: CGFloat) -> Int {
        guard width > 0 else { return 0 }
        return width < 790 ? 3 : width < 1120 ? 4 : width < 1400 ? 5 : 6
    }

    static func parts(_ sets: [VideoSet], _ columns: Int) -> [SetPart] {
        sets.flatMap { s in [SetPart(set: s, columns: columns)] + stride(from: 0, to: s.items.count, by: columns).map { SetPart(set: s, at: $0, columns: columns) } }
    }

    /// 每一排是哪几个版本：方向键按它走。
    static func rows(_ sets: [VideoSet], _ columns: Int) -> [[String]] {
        sets.flatMap { s in stride(from: 0, to: s.items.count, by: columns).map { s.items[$0..<min($0 + columns, s.items.count)].map(\.id) } }
    }

    /// 这个版本在它那一组的第一排时，上面那条标题；不在第一排是 nil。
    static func head(over item: String, in sets: [VideoSet], _ columns: Int) -> String? {
        sets.first { $0.items.prefix(columns).contains { $0.id == item } }.map { SetPart(set: $0, columns: columns).id }
    }

    /// 某个版本在哪一条里。
    static func place(of item: String, in sets: [VideoSet], _ columns: Int) -> String {
        for s in sets { if let i = s.items.firstIndex(where: { $0.id == item }) { return SetPart(set: s, at: i / columns * columns, columns: columns).id } }
        return item
    }
}

private struct SetCardPart: View {
    let model: VideoModel
    let part: SetPart
    var showsEpisode: Bool

    var body: some View {
        let set = part.set, spread = set.spans > 1
        Group {
            if let at = part.at {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(0..<part.columns, id: \.self) { k in
                        if at + k < set.items.count {
                            TileSlot(after: k) { VersionTile(model: model, set: set, item: set.items[at + k], spread: spread) }
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
                // 高度写死：长列表滚动时不用把每个格子的文字都量一遍
                .slab(VersionTile.height, anchor: .top)
                .padding(.bottom, part.isLast ? 14 : 10)
            } else {
                head(set).slab(44)
            }
        }
        .padding(.horizontal, 14)
        .background {
            let top: CGFloat = part.at == nil ? 18 : 0, bottom: CGFloat = part.isLast ? 18 : 0
            UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
                .fill(.white.opacity(0.07))
        }
        .padding(.bottom, part.isLast ? 12 : 0)
        .accessibilityElement(children: .contain)
    }

    private func head(_ set: VideoSet) -> some View {
        let on = set.items.filter { model.isOn($0.path) }
        return HStack(spacing: 8) {
            Text(set.name).font(.rounded(15, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
            if set.spans > 1 { EpisodeTag(name: "跨 \(set.spans) 期") } else if showsEpisode, let e = set.episode { EpisodeTag(name: e) }
            Text("\(set.items.count) 个版本" + (set.elsewhere > 0 ? "，另外 \(set.elsewhere) 个在别的期里" : "")).font(.rounded(11.5)).foregroundStyle(.dim(0.68)).fixedSize()
            Spacer(minLength: 8)
            Text(on.isEmpty ? (set.movable.isEmpty ? "没有建议移走的" : "建议移走 \(set.movable.count) 个，\(Bytes.format(set.movableBytes))")
                : "已勾 \(on.count) 个，\(Bytes.format(on.reduce(0) { $0 + $1.reclaimable }))，留 \(set.items.count - on.count) 个")
                .font(.rounded(12, .medium)).monospacedDigit().foregroundStyle(.dim(0.78)).fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// 一行四格，一帧做一格：四格一起做要二十多毫秒，滚动时会顿一下；错开以后每一帧都赶得上。
private struct TileSlot<Content: View>: View {
    var after: Int
    @ViewBuilder var content: () -> Content
    @State private var ready: Bool

    init(after: Int, @ViewBuilder content: @escaping () -> Content) {
        self.after = after
        self.content = content
        _ready = State(initialValue: after == 0)
    }

    var body: some View {
        ZStack {
            if ready { content() } else { Color.clear }
        }
        .slab(VersionTile.height)
        .task {
            guard !ready else { return }
            try? await Task.sleep(for: .milliseconds(9 * after))
            ready = true
        }
    }
}

private struct VersionTile: View {
    let model: VideoModel
    let set: VideoSet
    let item: VideoItem
    /// 这一组分在几期里：每一格都写清楚是哪一期的。
    let spread: Bool
    static let height: CGFloat = 183
    @State private var hover = false
    @State private var shape: FilmShape?

    var body: some View {
        let on = model.isOn(item.path)
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                VideoPicture(path: item.path, size: CGSize(width: 190, height: 100), symbol: "film", tint: VideoGroup.versions.color, fit: true, radius: 9)
                .overlay { if on { RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.black.opacity(0.42)) } }
                if let s = item.seconds ?? shape?.seconds {
                    Text(VideoText.length(s)).font(.rounded(11, .semibold)).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 6).frame(height: 18)
                        .background(Capsule().fill(.black.opacity(0.66)))
                        .padding(6)
                }
            }
            .frame(height: 100)
            .overlay(alignment: .topLeading) { SuggestTag(suggest: item.suggest ?? .review, on: on).padding(6) }
            .overlay(alignment: .topTrailing) { CheckCircle(state: on ? .on : .off, tint: Palette.video.glow, size: 20).background(Circle().fill(.black.opacity(on ? 0 : 0.45))).padding(6) }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(item.title).font(.rounded(12, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                    if spread, let e = item.episode { EpisodeTag(name: e).layoutPriority(1) }
                }
                Text(facts).font(.rounded(11)).monospacedDigit().foregroundStyle(.dim(0.72)).lineLimit(1)
                Text(item.reason).font(.rounded(11)).foregroundStyle(.dim(0.68)).lineLimit(2).frame(height: 28, alignment: .top)
            }
            .padding(.horizontal, 2)
        }
        .padding(6)
        .slab(Self.height, anchor: .top)
        .videoRow(hover: hover, focused: model.focus.on(item.id), on: on, radius: 13)
        .onTapGesture { model.focus.id = item.id; model.toggle(item) }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .help(item.reason)
        .contextMenu {
            Button("快速查看") { VideoSetList.look(set, item.id) }
            Button("在访达中显示") { VideoActions.reveal(item.path) }
        }
        // 引擎从 mp4、mov 的文件头里读长短和清晰度；别的格式在后台用 AVFoundation 补
        .task(id: item.path) {
            guard item.seconds == nil || item.width == nil else { return }
            shape = await FilmShape.read(item.path)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([item.title, spread ? item.episode : nil, (item.suggest ?? .review).title, item.newest ? "最新的一版" : nil, facts, item.reason].compactMap { $0 }.joined(separator: "，"))
        .accessibilityValue(on ? "已勾选，会移走" : "留着")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.toggle(item) }
        .accessibilityAction(named: "快速查看") { VideoSetList.look(set, item.id) }
    }

    private var facts: String {
        var s: [String] = []
        if let w = item.width ?? shape?.width, let h = item.height ?? shape?.height { s.append("\(w)×\(h)") }
        s.append(Bytes.format(item.reclaimable))
        s.append(RelativeDate.ago(item.date))
        return s.joined(separator: " · ")
    }
}

private struct SuggestTag: View {
    var suggest: VideoSuggest
    var on: Bool
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: on ? "trash.fill" : suggest.symbol).font(.system(size: 9.5, weight: .bold))
            Text(on ? "会移走" : suggest.title).font(.rounded(10.5, .bold)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(on ? .white : color)
        .padding(.horizontal, 7)
        .frame(height: 19)
        .background(Capsule().fill(on ? TintInk.of(Color(hex: 0xC2412D), high: highContrast).top.color : Color(hex: 0x120D18).opacity(highContrast ? 1 : 0.82)))
    }

    private var color: Color {
        switch suggest {
        case .keep: return Color(hex: 0xFDE68A)
        case .move: return Color(hex: 0xC9B2F7)
        case .review: return Color(hex: 0xBAE0F7)
        }
    }
}

/// 引擎读不出文件头的格式，用 AVFoundation 补长短和清晰度。只放在内存里。
struct FilmShape: Sendable {
    var seconds: Double?
    var width: Int?
    var height: Int?

    static func read(_ path: String) async -> FilmShape? {
        guard !Thumbnailer.isDataless(path) else { return nil }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let time = try? await asset.load(.duration), !Task.isCancelled else { return nil }
        var out = FilmShape(seconds: time.isNumeric ? time.seconds : nil)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, turn) = try? await track.load(.naturalSize, .preferredTransform) {
            let s = size.applying(turn)
            out.width = Int(abs(s.width).rounded())
            out.height = Int(abs(s.height).rounded())
        }
        return out
    }
}

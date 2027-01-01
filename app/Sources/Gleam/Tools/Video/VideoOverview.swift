import SwiftUI

// 总览：上面一排按组筛选（带大小，兼作横条的图例），下面每个工程一行，大的在前。
// 每行一个圈：勾上引擎建议的那些，或者全部去掉；点这一行进去看明细。

struct VideoOverview: View {
    let model: VideoModel
    /// 打开某个工程时它只是藏起来，不拆掉：退回来不用从头再建一遍，也停在原来的位置。
    var live = true
    @State private var born = Date()

    var body: some View {
        let list = model.shown
        VStack(alignment: .leading, spacing: 10) {
            GroupChips(model: model)
                .padding(.horizontal, VideoLayout.side)
            VideoList(label: "视频工程，\(list.count) 个", ids: list.map(\.id), focus: model.focus, resetTick: model.resetTick, live: live,
                      act: { model.open(VideoScope(project: $0)) },
                      look: { id in if let c = list.first(where: { $0.id == id })?.cover { QuickLook.shared.toggle([c]) } }) {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, p in
                    RowSlot(i, height: ScopeRow.height, born: born) {
                        ScopeRow(model: model, scope: VideoScope(project: p.id), title: p.name, meta: meta(p), short: VideoText.ago(p.lastActive).map { "\($0)动过" },
                                 badges: VideoBadge.of(p), shares: p.shares, bytes: p.bytes, cover: p.cover, index: i)
                    }
                    .id(p.id)
                }
            }
        }
        // 藏着的时候别的地方改了勾选、移走了东西：直接换好，不跟着做动画（看不见，却和看得见的抢每一帧）
        .transaction { if !live { $0.animation = nil } }
    }

    private func meta(_ p: VideoProject) -> String {
        var s = [p.kindTitle]
        if !p.episodes.isEmpty { s.append("\(p.episodes.count) 期") }
        if let a = VideoText.ago(p.lastActive) { s.append("\(a)动过") }
        return s.joined(separator: " · ")
    }
}

/// 按组筛选：颜色点就是横条里的颜色。
private struct GroupChips: View {
    let model: VideoModel

    var body: some View {
        let shares = model.library.shares
        HStack(spacing: 7) {
            let seen = shares.filter { $0.count > 0 }
            ChipRow(chips: [ChipText(title: "全部", dot: false, on: model.filter == nil)]
                        + seen.map { ChipText(title: $0.group.title, detail: Bytes.format($0.bytes), on: model.filter == $0.group) },
                    selected: model.filter?.rawValue ?? "", reserved: model.filter == .versions ? 126 : 0) { fit in
                VideoChip(title: "全部", detail: nil, color: nil, on: model.filter == nil, help: "列出全部工程", fit: fit) { model.show(filter: nil) }.id("")
                ForEach(seen, id: \.group) { s in
                    VideoChip(title: s.group.title, detail: Bytes.format(s.bytes), color: s.group.color, on: model.filter == s.group, help: s.group.hint, fit: fit) {
                        model.show(filter: model.filter == s.group ? nil : s.group)
                    }
                    .id(s.group.rawValue)
                }
            }
            if model.filter == .versions {
                Button { model.takeAdvice(in: model.library.projects.flatMap(\.sets)) } label: { Label("按建议选中", systemImage: "wand.and.stars") }
                    .buttonStyle(QuietButtonStyle(tint: VideoGroup.versions.color))
                    .help("只勾建议移走的，“你来定”的一个都不勾")
                    .transition(.opacity)
            }
        }
        .animation(.hitShort, value: model.filter)
        .transaction(value: shares) { $0.animation = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("按种类筛选")
    }
}

/// 换页时一屏的行不在同一帧里全部建好：头两行先出来，后面的一帧一行。
struct RowSlot<Content: View>: View {
    @ViewBuilder var content: () -> Content
    private let after: Int
    private let height: CGFloat
    @State private var ready: Bool

    /// `born`：这个列表是什么时候出现的。出现一会儿以后才滚进来的行直接就在。
    init(_ index: Int, height: CGFloat, born: Date, @ViewBuilder content: @escaping () -> Content) {
        self.height = height
        self.content = content
        after = born.timeIntervalSinceNow > -0.2 ? index : 0
        _ready = State(initialValue: after < 2)
    }

    var body: some View {
        ZStack {
            Color.clear
            if ready { content() }
        }
        .slab(height)
        .task {
            guard !ready else { return }
            try? await Task.sleep(for: .milliseconds(9 * (after - 1)), tolerance: .milliseconds(1))
            ready = true
        }
    }
}

/// 一排标签：放得下就写上大小；放不下先收紧，再放不下只留选中那个的大小（其余的在提示里），还放不下才左右滑。
/// 用哪一种是按字的宽度算出来的，不用 ViewThatFits：那要把几种全建一遍，正好都在换页最忙的那一帧里。
struct ChipRow<Content: View>: View {
    var chips: [ChipText]
    /// 选中的是哪一个（和标签的 .id 一致）：要滑的时候滑到它。
    var selected: String
    /// 右边还有按钮时，给它留的宽度。
    var reserved: CGFloat = 0
    @ViewBuilder var content: (_ fit: ChipFit) -> Content
    @Environment(\.videoWidth) private var width

    var body: some View {
        let room = width - VideoLayout.side * 2 - reserved
        Group {
            switch ChipFit.allCases.first(where: { ChipText.width(of: chips, $0) <= room }) {
            case let fit?: HStack(spacing: fit.spacing) { content(fit) }
            case nil:
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) { HStack(spacing: 5) { content(.bare) }.padding(.trailing, 26) }
                        .scrollIndicators(.hidden)
                        // 右边还有的时候淡出去，看得出能滑
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0.93), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
                        .onChange(of: selected, initial: true) { withAnimation(.hitShort) { proxy.scrollTo(selected, anchor: .center) } }
                }
            }
        }
        .slab(28, anchor: .leading)
    }
}

enum ChipFit: CaseIterable {
    case full, tight, bare
    var spacing: CGFloat { self == .full ? 7 : 5 }
    var inner: CGFloat { self == .full ? 6 : 5 }
    var side: CGFloat { self == .full ? 11 : 8 }
}

/// 标签上的字，用来算一排有多宽。
struct ChipText: Hashable {
    var title: String
    var detail: String?
    var dot = true
    var on = false

    @MainActor private static var seen: [String: CGFloat] = [:]
    @MainActor private static let fonts: (title: NSFont, detail: NSFont) = {
        func rounded(_ size: CGFloat, _ w: NSFont.Weight) -> NSFont {
            let f = NSFont.monospacedDigitSystemFont(ofSize: size, weight: w)
            return f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? f
        }
        return (rounded(12.5, .semibold), rounded(11.5, .medium))
    }()

    @MainActor private static func measure(_ s: String, _ font: NSFont) -> CGFloat {
        let key = "\(font.pointSize)|\(s)"
        if let w = seen[key] { return w }
        if seen.count > 400 { seen = [:] }
        let w = ceil((s as NSString).size(withAttributes: [.font: font]).width)
        seen[key] = w
        return w
    }

    @MainActor static func width(of chips: [ChipText], _ fit: ChipFit) -> CGFloat {
        chips.reduce(CGFloat(max(0, chips.count - 1)) * fit.spacing + 4) { sum, c in
            var w = fit.side * 2 + measure(c.title, fonts.title) + (c.dot ? 9 + fit.inner : 0)
            if let d = c.detail, fit != .bare || c.on { w += fit.inner + measure(d, fonts.detail) }
            return sum + w
        }
    }
}

extension EnvironmentValues {
    /// 这一页内容区有多宽。
    @Entry var videoWidth: CGFloat = 880
}

struct VideoChip: View {
    var title: String
    var detail: String?
    var color: Color?
    var on: Bool
    var help: String
    var fit = ChipFit.full
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: fit.inner) {
                if let color { RoundedRectangle(cornerRadius: 2.5).fill(color).frame(width: 9, height: 9) }
                Text(title).font(.rounded(12.5, .semibold)).foregroundStyle(.dim(on ? 1 : 0.85))
                if let detail, fit != .bare || on { Text(detail).font(.rounded(11.5, .medium)).monospacedDigit().foregroundStyle(.dim(on ? 0.85 : 0.68)) }
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, fit.side)
            .frame(height: 28)
            .background(Capsule().fill((color ?? .white).opacity(on ? 0.26 : hover ? 0.13 : 0.06)))
            .overlay(Capsule().strokeBorder(on ? (color ?? .white).opacity(0.7) : .white.opacity(0.13), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .help((fit == .bare ? detail.map { "\($0)，" } ?? "" : "") + help)
        .accessibilityLabel(title + (detail.map { "，\($0)" } ?? ""))
        .accessibilityHint(help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 一个工程，或工程里的一期。
struct ScopeRow: View {
    static let height: CGFloat = 68
    let model: VideoModel
    var scope: VideoScope
    var title: String
    var meta: String
    /// 放不下 meta 时用的短一点的说法；再放不下就不写，不留半截字。
    var short: String?
    var badges: [VideoBadge]
    var shares: [VideoShare]
    var bytes: Int64
    var cover: String?
    var index: Int
    @State private var hover = false
    @State private var shownUp: Bool

    init(model: VideoModel, scope: VideoScope, title: String, meta: String, short: String? = nil, badges: [VideoBadge], shares: [VideoShare], bytes: Int64, cover: String?, index: Int) {
        self.model = model
        self.scope = scope
        self.title = title
        self.meta = meta
        self.short = short
        self.badges = badges
        self.shares = shares
        self.bytes = bytes
        self.cover = cover
        self.index = index
        _shownUp = State(initialValue: !model.entrance || index >= 9)
    }

    private var id: String { scope.episode ?? scope.project }

    var body: some View {
        // 总览里筛了某一组：大小、圈、点圈勾上的，说的都是这一组
        let f = scope.episode == nil ? model.filter : nil
        let t = model.tallies[VideoModel.key(scope.project, scope.episode, group: f)] ?? VideoModel.Tally()
        let what = f == .deps ? "这里的依赖" : f == .versions ? "建议移走的 \(t.suggested) 个版本" : "建议移走的 \(t.suggested.formatted()) 项"
        let hint = t.count > 0 ? "全部去掉" : t.suggested > 0 || f == .deps && !shares.isEmpty ? "勾上\(what)"
            : t.able > 0 ? "勾上能清理的 \(t.able.formatted()) 项。默认没勾的原因，点进去看" : "这里的都要你看过再勾，点进去单独勾"
        let free = f.map { f in shares.first { $0.group == f }?.bytes ?? 0 } ?? shares.reduce(0) { $0 + $1.bytes }
        HStack(spacing: 14) {
            Button { model.toggleSuggested(scope, in: f) } label: {
                CheckCircle(state: t.check, tint: Palette.video.glow, size: 20)
                    .frame(width: 32, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(shares.isEmpty)
            .opacity(shares.isEmpty ? 0.35 : 1)
            .help(t.count > 0 ? "已勾 \(t.count.formatted()) 项\(f.map { "\($0.title)" } ?? "")，点一下全部去掉" : hint)
            .accessibilityLabel("\(title)：\(t.count > 0 ? "已勾 \(t.count.formatted()) 项" : "没有勾")")
            .accessibilityHint(hint)
            HStack(spacing: 14) {
                VideoPicture(path: cover, size: CGSize(width: 74, height: 44), symbol: "film", tint: Palette.video.glow, radius: 7)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(title).font(.rounded(14.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        ViewThatFits(in: .horizontal) {
                            Text(meta).fixedSize()
                            if let short { Text(short).fixedSize() }
                            Color.clear.frame(width: 0, height: 1)
                        }
                        .font(.rounded(11.5)).foregroundStyle(.dim(0.68)).lineLimit(1)
                        ForEach(badges) { VideoBadgeView(badge: $0) }
                        if model.refreshing.contains(scope.project) { ProgressView().controlSize(.mini).help("正在重新看这个工程") }
                    }
                    VideoBar(shares: shares, total: bytes, focus: f)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(free > 0 ? Bytes.format(free) : "没有可清理的").font(.rounded(free > 0 ? 15 : 12, .semibold)).monospacedDigit()
                        .foregroundStyle(.dim(free > 0 ? 1 : 0.68))
                    Text(free > 0 ? "能清理，共 \(Bytes.format(bytes))" : "共 \(Bytes.format(bytes))").font(.rounded(11)).monospacedDigit().foregroundStyle(.dim(0.68))
                }
                .lineLimit(1)
                .frame(width: 138, alignment: .trailing)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.dim(hover ? 0.9 : 0.4))
            }
            // 念成一句话；旁边的圈单独是一个按钮
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([title, meta] + badges.map(\.help) + [free > 0 ? "能清理 \(Bytes.format(free))" : "没有可清理的", "共 \(Bytes.format(bytes))"]).joined(separator: "，"))
            .accessibilityHint("打开明细")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.open(scope) }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .slab(Self.height)
        // 数字直接换，横条自己滑：整行的文字不跟着逐帧重画
        .transaction(value: shares) { $0.animation = nil }
        .geometryGroup()
        .videoRow(hover: hover, focused: model.focus.on(id), on: t.count > 0)
        .onTapGesture { model.open(scope) }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("打开明细") { model.open(scope) }
            if let cover { Button("看成片") { QuickLook.shared.toggle([cover]) } }
            Button("在访达中显示") { VideoActions.reveal(model.library.projects.first { $0.id == scope.project }?.episode(scope.episode)?.path ?? scope.project) }
        }
        // 先合成一层再淡入：不合成的话透明度会落到每段文字上，逐帧重画。只淡入，不各自位移：位移会让每一行逐帧重画，掉到 90 帧
        .compositingGroup()
        .opacity(shownUp ? 1 : 0)
        .onAppear { if !shownUp { withAnimation(.easeOut(duration: 0.16).delay(Double(index) * 0.03)) { shownUp = true } } }
        .accessibilityElement(children: .contain)
    }
}

enum VideoActions {
    @MainActor
    static func reveal(_ path: String) {
        if TestMode.skips("reveal") { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

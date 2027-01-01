import SwiftUI

// 几种行共用的部件：分组横条、画面、能用键盘走的列表。

/// 一条横条：这个工程（或这一期）里各组占多少，剩下的是源码、素材和成片。
/// 用图层画：清掉一组时各段滑到新位置，由渲染服务器做，不用每一帧重画整行（SwiftUI 的形状动画会连着文字和画面一起重画）。
struct VideoBar: View {
    var shares: [VideoShare]
    var total: Int64
    /// 只看某一组时，其余的变暗。
    var focus: VideoGroup?
    var height: CGFloat = 8
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        BarStrip(shares: shares, total: total, focus: focus, still: reduceMotion)
            .frame(height: height)
            .accessibilityHidden(true)
    }
}

private struct BarStrip: NSViewRepresentable {
    var shares: [VideoShare]
    var total: Int64
    var focus: VideoGroup?
    var still: Bool

    func makeNSView(context: Context) -> BarStripView { BarStripView() }

    func updateNSView(_ v: BarStripView, context: Context) {
        let sum = max(total, shares.reduce(0) { $0 + $1.bytes }, 1)
        v.set(VideoGroup.pickable.map { g in Double(shares.first { $0.group == g }?.bytes ?? 0) / Double(sum) }, focus: focus, still: still)
    }
}

private final class BarStripView: NSView {
    private var parts: [Double]?
    private var focus: VideoGroup?
    private let segments: [CALayer]

    override init(frame: NSRect) {
        // 五段固定不变：某一组清掉以后收成 0，后面的跟着滑过来
        segments = VideoGroup.pickable.map { g in
            let l = CALayer()
            l.backgroundColor = FilmReelView.cg(g.hex)
            l.anchorPoint = .zero
            return l
        }
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 1, alpha: 0.13)
        layer?.masksToBounds = true
        segments.forEach { layer?.addSublayer($0) }
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        place(animated: false)
    }

    func set(_ new: [Double], focus f: VideoGroup?, still: Bool) {
        guard new != parts || f != focus else { return }
        let first = parts == nil
        parts = new
        focus = f
        place(animated: !first && !still && window != nil)
    }

    private func place(animated: Bool) {
        guard let parts, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.6)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1))
        var x = 0.0
        for (i, l) in segments.enumerated() {
            let w = parts[i] * bounds.width
            // 段和段之间留 2 pt 的缝
            l.bounds = CGRect(x: 0, y: 0, width: w > 0.4 ? max(1.5, w - 2) : 0, height: bounds.height)
            l.position = CGPoint(x: x, y: 0)
            l.opacity = focus == nil || focus == VideoGroup.pickable[i] ? 1 : 0.22
            x += w
        }
        CATransaction.commit()
    }
}

/// 竖着的片子放进横着的格子：整幅画面放在中间，两边是它自己放大、压暗的影子。
/// 只裁中间一条的话，竖屏视频在胶片和列表里就只剩一截认不出来的画面。
enum Framed {
    /// 要不要这样放：画面是竖的，格子是横的。
    nonisolated static func needed(_ img: CGImage, in size: CGSize) -> Bool {
        size.width > size.height && Double(img.height) > Double(img.width) * 1.1
    }

    /// 合成一张和格子一样大的图。在后台线程里做，一张不到一毫秒。
    nonisolated static func compose(_ img: CGImage, size: CGSize, scale: CGFloat) -> CGImage? {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        // 先缩到十几个点再放大，就是一层很便宜的模糊
        let sw = 14, sh = max(1, sw * h / w)
        guard let small = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) else { return nil }
        small.interpolationQuality = .medium
        let tall = CGFloat(sw) * CGFloat(img.height) / CGFloat(img.width)
        small.draw(img, in: CGRect(x: 0, y: (CGFloat(sh) - tall) / 2, width: CGFloat(sw), height: tall))
        ctx.interpolationQuality = .high
        if let back = small.makeImage() { ctx.draw(back, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.5))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let fit = CGFloat(h) * CGFloat(img.width) / CGFloat(img.height)
        ctx.draw(img, in: CGRect(x: (CGFloat(w) - fit) / 2, y: 0, width: fit, height: CGFloat(h)))
        return ctx.makeImage()
    }

    /// 缩略图，竖的先合成好。合成过的留着，滚回来不重做。
    @MainActor
    static func picture(_ path: String, side: CGFloat, size: CGSize, scale: CGFloat) async -> CGImage? {
        if let hit = ready(path, size: size, scale: scale) { return hit }
        guard let img = await Thumbnailer.shared.thumbnail(path, side: side, scale: scale), !Task.isCancelled else { return nil }
        guard needed(img, in: size) else { return img }
        guard let out = await Task.detached(priority: .userInitiated, operation: { compose(img, size: size, scale: scale) }).value else { return img }
        if order.count >= 200 { made[order.removeFirst()] = nil }
        let k = key(path, size, scale)
        if made.updateValue(out, forKey: k) == nil { order.append(k) }
        return out
    }

    /// 已经合成好的。
    @MainActor
    static func ready(_ path: String, size: CGSize, scale: CGFloat) -> CGImage? { made[key(path, size, scale)] }

    @MainActor private static var made: [String: CGImage] = [:]
    @MainActor private static var order: [String] = []
    private static func key(_ path: String, _ s: CGSize, _ scale: CGFloat) -> String { "\(Int(s.width * scale))x\(Int(s.height * scale))|\(path)" }
}

/// 一张画面，按显示大小在后台解码；滚出去就取消。
struct VideoPicture: View {
    /// nil：没有画面，画图标。
    var path: String?
    var size: CGSize
    var symbol: String
    var tint: Color
    var fit = false
    var radius: CGFloat = 5
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?

    var body: some View {
        let side = max(size.width, size.height)
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(image == nil ? tint.opacity(0.15) : .black.opacity(0.55))
                .frame(maxWidth: fit ? .infinity : nil)
            if let image {
                Image(decorative: image, scale: scale)
                    .resizable()
                    .aspectRatio(contentMode: fit ? .fit : .fill)
                    .frame(maxWidth: fit ? .infinity : size.width)
                    .frame(height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            } else {
                Image(systemName: symbol).font(.system(size: min(size.height * 0.42, 20), weight: .semibold)).foregroundStyle(tint)
            }
        }
        // fit：宽度跟着外面走，size 只用来定解码的大小
        .frame(maxWidth: fit ? .infinity : size.width)
        .frame(height: size.height)
        .task(id: path) {
            guard let path else { if image != nil { image = nil }; return }
            if fit {
                if let hit = Thumbnailer.shared.cached(path, side: side, scale: scale) { image = hit; return }
            } else if let hit = Framed.ready(path, size: size, scale: scale)
                ?? Thumbnailer.shared.cached(path, side: side, scale: scale).flatMap({ Framed.needed($0, in: size) ? nil : $0 }) { image = hit; return }
            if image != nil { image = nil }
            let img = fit ? await Thumbnailer.shared.thumbnail(path, side: side, scale: scale) : await Framed.picture(path, side: side, size: size, scale: scale)
            if let img, !Task.isCancelled { image = img }
        }
        .accessibilityHidden(true)
    }
}

/// 三张小画面连成一段胶片：逐帧画面那一行用。
struct VideoFrames: View {
    var item: VideoItem

    var body: some View {
        let list = item.framePaths(3)
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { i in
                VideoPicture(path: list.indices.contains(i) ? list[i] : nil, size: CGSize(width: 56, height: 34), symbol: "photo", tint: item.group.color, radius: 3)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 3)
        .background(Holes().fill(.black.opacity(0.5), style: FillStyle(eoFill: true)))
    }

    private struct Holes: Shape {
        func path(in r: CGRect) -> Path {
            Path { p in
                p.addRoundedRect(in: r, cornerSize: CGSize(width: 5, height: 5))
                let n = Int(r.width / 9), step = r.width / CGFloat(n)
                for i in 0..<n {
                    for y in [r.minY + 1.3, r.maxY - 3.5] {
                        p.addRoundedRect(in: CGRect(x: r.minX + (CGFloat(i) + 0.5) * step - 2, y: y, width: 4, height: 2.2), cornerSize: CGSize(width: 0.8, height: 0.8))
                    }
                }
            }
        }
    }
}

/// 键盘停在哪一行。单独放一个对象：移动时只有看得见的行重算，列表本身不重算。
///
/// 几个列表共用一个，换页时新的先出现、旧的淡完才消失，所以记着现在归谁管：
/// 不归自己管的列表消失、失去焦点，都不能动 active，不然新列表里方向键照走，白框却没有了。
@MainActor
@Observable
final class VideoFocus {
    var id: String?
    private(set) var active = false
    @ObservationIgnored private var owner: UUID?

    func on(_ id: String) -> Bool { active && self.id == id }
    func take(_ who: UUID) { owner = who; if !active { active = true } }
    func leave(_ who: UUID) { if owner == who, active { active = false } }
}

/// 列表外壳：滚动、键盘、底部渐隐。↑↓ 走，回车打开（或勾选），空格快速查看，⌫ 由放映机那一行接管（⌘⌫）。
struct VideoList<Content: View>: View {
    var label: String
    var ids: [String]
    var focus: VideoFocus
    var resetTick = 0
    var spacing: CGFloat = 8
    /// 排成几列的（版本）：每一排的 id。给了它，←→ 走一格，↑↓ 走一排；不给就是一列。
    var rows: [[String]]?
    /// false：被别的页盖住、还留在原处，不接按键，回来时停在原来的位置。
    var live = true
    /// 回车。
    var act: (String) -> Void
    /// 空格。
    var look: (String) -> Void
    /// 滚到某一项时，实际滚到列表里的哪一条（几项排在同一条里时不是它自己）。
    var place: (String) -> String = { $0 }
    /// 这一项在它那一组的第一排时，上面的标题是哪一条。
    var head: (String) -> String? = { _ in nil }
    @ViewBuilder var content: () -> Content
    @FocusState private var focused: Bool
    @State private var me = UUID()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: spacing) {
                    Color.clear.frame(height: 0).id("video.top")
                    content()
                }
                .padding(.horizontal, VideoLayout.listSide)
            }
            // 用边距而不是 padding：方向键走到下面时，停着的那一行会避开底部渐隐的那一段
            .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
            .scrollIndicators(.hidden)
            .focusable(live)
            .focusEffectDisabled()
            .focused($focused)
            .onChange(of: focused) { _, on in if on { focus.take(me) } else { focus.leave(me) } }
            .onKeyPress(.downArrow) { move(.down, proxy); return .handled }
            .onKeyPress(.upArrow) { move(.up, proxy); return .handled }
            .onKeyPress(.leftArrow) { guard rows != nil else { return .ignored }; move(.left, proxy); return .handled }
            .onKeyPress(.rightArrow) { guard rows != nil else { return .ignored }; move(.right, proxy); return .handled }
            .onKeyOnce(.space) { guard let id = current else { return .ignored }; look(id); return .handled }
            .onKeyOnce(.return) { guard let id = current else { return .ignored }; act(id); return .handled }
            .onChange(of: resetTick) { proxy.scrollTo("video.top", anchor: .top) }
            .onAppear {
                guard live else { return }
                focused = true
                // 从明细退回来：停在刚才那一行
                if let id = current { proxy.scrollTo(place(id)) }
            }
            .onChange(of: live) { _, on in
                // 藏起来时不用自己放开：不能聚焦了，系统会收走，新页面的列表正等着接
                guard on else { return }
                focused = true
                if let id = current { proxy.scrollTo(place(id)) }
            }
            .clearOfDock()
            .accessibilityLabel(label)
        }
        .onDisappear { focus.leave(me) }
    }

    private var current: String? { focus.id.flatMap { ids.contains($0) ? $0 : nil } }

    private func move(_ way: ListStep.Way, _ proxy: ScrollViewProxy) {
        guard let next = ListStep.next(from: current, way, ids: ids, rows: rows), next != focus.id else { return }
        Sound.tick()
        focus.id = next
        // 往上走到一组的第一排：连它的标题一起露出来
        withAnimation(.hitShort) { proxy.scrollTo((way == .up || way == .left ? head(next) : nil) ?? place(next)) }
    }
}

/// 方向键从一项走到哪一项。
enum ListStep {
    enum Way { case up, down, left, right }

    static func next(from id: String?, _ way: Way, ids: [String], rows: [[String]]?) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let id, let at = ids.firstIndex(of: id) else { return way == .up || way == .left ? ids.last : ids.first }
        func by(_ d: Int) -> String { ids[max(0, min(ids.count - 1, at + d))] }
        guard let rows, let r = rows.firstIndex(where: { $0.contains(id) }), let c = rows[r].firstIndex(of: id) else {
            return by(way == .up || way == .left ? -1 : 1)
        }
        switch way {
        case .left: return by(-1)
        case .right: return by(1)
        case .up, .down:
            // 同一列的上一排、下一排；那一排没有这么长，就停在它的最后一格
            let to = r + (way == .up ? -1 : 1)
            guard rows.indices.contains(to), !rows[to].isEmpty else { return id }
            return rows[to][min(c, rows[to].count - 1)]
        }
    }
}

extension View {
    /// 列表里一行的底：悬停亮一点，键盘停在上面时有白框。
    func videoRow(hover: Bool, focused: Bool, on: Bool = false, tint: Color = Palette.video.glow, radius: CGFloat = 14) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.white.opacity(on ? 0.1 : hover ? 0.09 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(focused ? .white.opacity(0.85) : on ? tint.opacity(0.4) : .white.opacity(0.07), lineWidth: focused ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

import Observation
import SwiftUI

// 移走篮：各页加进来的项放在同一个篮子里，
// 切换页面时保留，上限 5000 项。底部一颗玻璃胶囊：「移走篮 3 项 · 12.4 GB」「清空」「记录」「移到废纸篓…」，点开看明细。
//
// 加入一项时，一块带名字和大小的小筹码从来源处飞进篮子：起步响 fly，沿 HitCurve.plunge 加速（撞上那一刻最快），
// absorb 的打点正好落在撞上的那一帧，篮子同时「吞」一下（1 → 1.12 → 1，峰值在 70 ms）。
// 减少动态效果时没有飞行的筹码，计数只跳一下。

/// 一块正在飞的筹码。
struct BasketFlight: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var bytes: Int64
    /// 来源和终点，都在 ToolHost 的坐标空间（ToolHost.space）里。
    var from: CGRect
    var to: CGPoint
    var tint: Color
}

@MainActor
@Observable
final class MoveBasket {
    static let capacity = 5000
    /// 飞行时长。
    static let flightDuration = HitCurve.plunge.duration

    private(set) var items: [RemovalCandidate] = []
    /// 篮子上显示的数字：筹码撞上篮子那一刻才变（加入的项本身立刻生效）。
    private(set) var shownCount = 0
    private(set) var shownBytes: Int64 = 0
    /// 每「吞」一下加 1。
    private(set) var pulse = 0
    private(set) var flights: [BasketFlight] = []
    /// 明细是否展开。
    var expanded = false

    /// 篮子胶囊在 ToolHost.space 里的位置（由 MoveBasketBar 写入，不触发重画）。
    @ObservationIgnored var anchor = CGRect(x: 400, y: 640, width: 320, height: 48)
    /// 被观察：行的勾选状态靠 contains(_:) 读它。
    private var paths: Set<String> = []
    /// 就在篮子里另一个文件夹里面的：会跟着那个文件夹一起走，不再数一遍。
    private(set) var nested: Set<String> = []
    /// 筹码还没撞上时篮子里「已到」的部分。
    @ObservationIgnored private var landedCount = 0
    @ObservationIgnored private var landedBytes: Int64 = 0

    /// 会移走几项、一共多大。套在另一项里面的不重复算（和确认表单上的一样）。
    var count: Int { items.count - nested.count }
    var bytes: Int64 { items.reduce(0) { nested.contains($1.path) ? $0 : $0 + $1.bytes } }
    var isEmpty: Bool { items.isEmpty }
    var isFull: Bool { items.count >= Self.capacity }

    func contains(_ path: String) -> Bool { paths.contains(path) }

    /// 按来源页分组（确认表单、明细用）。
    var byPage: [(page: ToolPage, items: [RemovalCandidate])] {
        ToolPage.allCases.compactMap { p in
            let its = items.filter { $0.page == p }
            return its.isEmpty ? nil : (p, its)
        }
    }

    /// 加入或移出。返回加入后是否在篮子里。from 是来源在 ToolHost.space 里的位置（没有就不飞）。
    @discardableResult
    func toggle(_ c: RemovalCandidate, from: CGRect? = nil, reduceMotion: Bool = false) -> Bool {
        if contains(c.path) {
            remove(paths: [c.path])
            Sound.play(.click, volume: 0.5)
            return false
        }
        return add(c, from: from, reduceMotion: reduceMotion)
    }

    /// 加入一项。篮子满了返回 false（并响 deny）。
    @discardableResult
    func add(_ c: RemovalCandidate, from: CGRect? = nil, reduceMotion: Bool = false) -> Bool {
        guard !contains(c.path) else { return true }
        guard !isFull else {
            Sound.play(.deny)
            return false
        }
        items.append(c)
        paths.insert(c.path)
        renest()
        land(count: 1, bytes: c.bytes, from: from, title: c.name, tint: c.page.tint, reduceMotion: reduceMotion)
        return true
    }

    /// 一次加入多项（只飞一块筹码，上面写「n 项」）。
    func add(_ cs: [RemovalCandidate], from: CGRect? = nil, reduceMotion: Bool = false) {
        let new = cs.filter { !contains($0.path) }.prefix(Self.capacity - items.count)
        guard !new.isEmpty else {
            if !cs.isEmpty, isFull { Sound.play(.deny) }
            return
        }
        items.append(contentsOf: new)
        paths.formUnion(new.map(\.path))
        renest()
        let bytes = new.reduce(Int64(0)) { $0 + $1.bytes }
        let title = new.count == 1 ? new.first!.name : "\(new.count.formatted()) 项"
        land(count: new.count, bytes: bytes, from: from, title: title, tint: new.first!.page.tint, reduceMotion: reduceMotion)
    }

    func remove(paths gone: Set<String>) {
        guard !gone.isEmpty else { return }
        let before = items.count
        items.removeAll { gone.contains($0.path) }
        paths.subtract(gone)
        guard items.count != before else { return }
        renest()
        syncShown()
    }

    func remove(paths gone: [String]) { remove(paths: Set(gone)) }

    /// 这些东西走了：它们，和就在它们里面的，都不用再列着。
    func remove(inside c: Covering) { remove(paths: Set(items.lazy.map(\.path).filter(c.covers))) }

    private func renest() {
        let all = Covering(paths)
        let now = Set(items.lazy.map(\.path).filter(all.encloses))
        if now != nested { nested = now }
    }

    func clear() {
        guard !items.isEmpty else { return }
        Sound.play(.click, volume: 0.6)
        withAnimation(.hit) {
            items = []
            paths = []
            nested = []
            expanded = false
            syncShown()
        }
    }

    private func syncShown() {
        landedCount = self.count
        landedBytes = bytes
        withAnimation(.hitShort) {
            shownCount = landedCount
            shownBytes = landedBytes
        }
    }

    /// 飞一块筹码，撞上时更新数字、吞一下。
    private func land(count: Int, bytes: Int64, from: CGRect?, title: String, tint: Color, reduceMotion: Bool) {
        let to = CGPoint(x: anchor.minX + 30, y: anchor.midY)
        guard let from, !reduceMotion else {
            Sound.play(.absorb, volume: 0.7)
            impact(count: count, bytes: bytes)
            return
        }
        let f = BasketFlight(title: title, bytes: bytes, from: from, to: to, tint: tint)
        flights.append(f)
        Sound.play(.fly)
        Sound.play(.absorb, hittingIn: Self.flightDuration)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flightDuration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flights.removeAll { $0.id == f.id }
                self.impact(count: count, bytes: bytes)
            }
        }
    }

    private func impact(count: Int, bytes: Int64) {
        landedCount = min(self.count, landedCount + count)
        landedBytes = min(self.bytes, landedBytes + bytes)
        pulse += 1
        Haptics.tap(.alignment)
        withAnimation(.hitShort) {
            shownCount = landedCount
            shownBytes = landedBytes
        }
    }
}

// MARK: - 篮子胶囊

/// 底部的玻璃胶囊。放在 ToolHost 的底部浮层里。
struct MoveBasketBar: View {
    @Environment(ToolsModel.self) private var tools
    @Environment(\.reduceMotion) private var reduceMotion
    var tint: Color

    var body: some View {
        @Bindable var basket = tools.basket
        HStack(spacing: 14) {
            Button {
                basket.expanded.toggle()
                Sound.play(.click, volume: 0.5)
            } label: {
                HStack(spacing: 10) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "tray.full.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(tint)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(tint.opacity(0.18)))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("移走篮").font(.rounded(13, .semibold)).foregroundStyle(.white)
                        Text(progressText ?? "\(basket.shownCount.formatted()) 项 · \(Bytes.format(basket.shownBytes))")
                            .font(.rounded(11.5, .medium))
                            .foregroundStyle(.onPanel)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .gpuText(margin: 3)
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.dim(0.45))
                        .rotationEffect(.degrees(basket.expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("看看篮子里有什么")
            .accessibilityLabel("移走篮，\(basket.count.formatted()) 项，\(Bytes.format(basket.bytes))")
            .accessibilityHint("展开明细")
            .popover(isPresented: $basket.expanded, arrowEdge: .top) {
                BasketDetail()
                    .environment(tools)
                    .modifier(LegibilityPolicy())
            }

            Divider().frame(height: 22).overlay(.white.opacity(0.15))

            Button("清空") { basket.clear() }
                .buttonStyle(.plain)
                .font(.rounded(12.5, .medium))
                .foregroundStyle(.dim(0.7))
                .help("把篮子清空（不会移动任何东西）")
            Button {
                Task { await tools.trashBasket() }
            } label: {
                Label("移到废纸篓…", systemImage: "trash.fill")
            }
            .buttonStyle(GlowButtonStyle(tint: tint, large: false))
            .disabled(tools.trash.busy || basket.isEmpty)
            .onDeleteKey([.command, .shift], enabled: !tools.trash.busy && !basket.isEmpty) {
                Task { await tools.trashBasket() }
            }
            .help("先列出全部项给你确认（⌘⇧⌫）")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .dockBacking(cornerRadius: 26)
        .glassPanel(cornerRadius: 26, highlight: tint.opacity(0.35))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
        // 筹码撞上：篮子吞一下，峰值在 70 ms
        .keyframeAnimator(initialValue: 1.0, trigger: basket.pulse) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            CubicKeyframe(1.12, duration: 0.07)
            SpringKeyframe(1.0, duration: 0.45, spring: .init(response: 0.3, dampingRatio: 0.55))
        }
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { basket.anchor = geo.frame(in: .named(ToolHost.space)) }
                .onChange(of: geo.frame(in: .named(ToolHost.space))) { _, f in basket.anchor = f }
        })
    }

    private var progressText: String? {
        guard let p = tools.trash.progress, p.total > 1 else { return nil }
        return "正在移动 \(p.done)/\(p.total)…"
    }
}

/// 篮子明细：按来源页分组，每项可以拿出来。
private struct BasketDetail: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        let groups = tools.basket.byPage
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("移走篮").font(.rounded(14, .bold)).foregroundStyle(.white).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(tools.basket.count.formatted()) 项 · \(Bytes.format(tools.basket.bytes))")
                    .font(.rounded(12)).monospacedDigit().foregroundStyle(.onPanel)
            }
            if groups.isEmpty {
                Text("篮子是空的。在各页勾选、或按 ⌘⌫ 把东西放进来。")
                    .font(.rounded(12)).foregroundStyle(.onPanel)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups, id: \.page) { g in
                            Section {
                                ForEach(g.items) { c in row(c) }
                            } header: {
                                Label(g.page.title, systemImage: g.page.symbol)
                                    .font(.rounded(11.5, .semibold))
                                    .foregroundStyle(g.page.tint)
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    // 钉在顶上时要盖住后面的行，颜色和面板一样
                                    .background(PanelInk.top)
                            }
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding(14)
        .frame(width: 380)
        .popoverPanel()
    }

    private func row(_ c: RemovalCandidate) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(c.name).font(.rounded(12.5, .medium)).foregroundStyle(.white).lineLimit(1)
                Text(ToolEnv.abbreviate(c.path))
                    .font(.rounded(10.5)).foregroundStyle(.onPanel).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if tools.basket.nested.contains(c.path) {
                Text("跟着文件夹走").font(.rounded(11)).foregroundStyle(.onPanel)
                    .help("它在篮子里的另一个文件夹里面，会一起移走，不重复计算")
            } else {
                Text(Bytes.format(c.bytes)).font(.rounded(11.5)).monospacedDigit().foregroundStyle(.onPanel)
            }
            Button {
                tools.basket.remove(paths: [c.path])
                Sound.play(.click, volume: 0.5)
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.onPanel)
            }
            .buttonStyle(.plain)
            .help("从篮子里拿出来")
            .accessibilityLabel("从篮子里拿出 \(c.name)")
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 飞行的筹码

/// 盖在 ToolHost 上的一层，只画正在飞的筹码。没有飞行时是空的，不占任何逐帧工作。
struct BasketFlightLayer: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(tools.basket.flights) { f in FlightChip(flight: f) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct FlightChip: View {
    let flight: BasketFlight
    @State private var arrived = false

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(flight.tint).frame(width: 7, height: 7)
            Text(flight.title).font(.rounded(11.5, .semibold)).lineLimit(1)
            Text(Bytes.format(flight.bytes)).font(.rounded(11)).opacity(0.7)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(flight.tint.opacity(0.32)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
        .shadow(color: flight.tint.opacity(0.6), radius: 10)
        .fixedSize()
        .scaleEffect(arrived ? 0.45 : 1)
        .opacity(arrived ? 0.2 : 1)
        .position(arrived ? flight.to : CGPoint(x: flight.from.midX, y: flight.from.midY))
        .onAppear {
            // 加速冲过去，撞上篮子那一刻最快
            withAnimation(HitCurve.plunge.animation) { arrived = true }
        }
    }
}

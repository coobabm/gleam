import SwiftUI

// 右侧的清单：当前焦点的子项，和环同样的顺序、同样的颜色。
// 行视图是 Equatable 的；悬停高亮是行里单独一小块，只有它读 AtlasPointer，所以指针在环上扫过时清单几乎不重算。

enum AtlasSort: String, CaseIterable, Hashable {
    case size, name, recent

    var title: String {
        switch self {
        case .size: return "按大小"
        case .name: return "按名称"
        case .recent: return "按最近改动"
        }
    }

    func apply(_ rows: [AtlasRow]) -> [AtlasRow] {
        switch self {
        case .size: return rows
        case .name:
            return rows.sorted { a, b in
                a.isRest != b.isRest ? b.isRest : a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        case .recent: return rows.sorted { a, b in a.isRest != b.isRest ? b.isRest : a.mtime > b.mtime }
        }
    }
}

struct AtlasList: View {
    let model: AtlasModel
    /// 底部浮层盖住的高度。
    var bottomInset: CGFloat
    static let width: CGFloat = 300
    static let rowHeight: CGFloat = 40

    var body: some View {
        VStack(spacing: 0) {
            AtlasListHeader(model: model)
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 8)
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
            ZStack {
                if model.stage == .scanning {
                    AtlasLiveList(model: model).transition(.opacity)
                } else if model.search.active, !model.search.text.isEmpty {
                    AtlasSearchResults(model: model, bottomInset: bottomInset).transition(.opacity)
                } else {
                    NextFrame { AtlasRows(model: model, bottomInset: bottomInset) }.transition(.opacity)
                }
            }
            .pane()
        }
        .frame(width: Self.width)
        .glassPanel(cornerRadius: 18)
    }
}

private struct AtlasListHeader: View {
    let model: AtlasModel

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 8) {
            if model.stage == .scanning {
                Text("边扫边看").font(.rounded(12.5, .semibold)).foregroundStyle(.white)
                Spacer()
                Text("还在变").font(.rounded(11)).foregroundStyle(.onPanel)
            } else {
                Menu {
                    Picker("排序", selection: $model.sort) {
                        ForEach(AtlasSort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    HStack(spacing: 4) {
                        Text(model.sort.title).font(.rounded(12.5, .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).opacity(0.7)
                    }
                    .foregroundStyle(.white)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("排序，\(model.sort.title)")
                Spacer()
                AtlasFreshness(tools: model.tools)
            }
        }
        .frame(height: 18)
    }
}

/// 「12 分钟前扫描」。一分钟更新一次。
private struct AtlasFreshness: View {
    let tools: ToolsModel

    var body: some View {
        let store = tools.index
        TimelineView(.everyMinute) { tl in
            Text(text(store, tl.date))
                .font(.rounded(11, .medium))
                .foregroundStyle(store.maybeStale || store.partial ? AnyShapeStyle(Color(hex: 0xFCD34D)) : AnyShapeStyle(.onPanel))
                .lineLimit(1)
        }
        .help(store.partial ? "中途停下了，数字只包括扫到的部分" : store.maybeStale ? "清理之后数字可能不准，重新扫描就好" : "")
    }

    private func text(_ s: IndexStore, _ now: Date) -> String {
        if s.partial { return "未扫完" }
        if s.maybeStale { return "可能已过期" }
        guard let at = s.scannedAt else { return "" }
        let m = Int(now.timeIntervalSince(at) / 60)
        return m < 1 ? "刚刚扫描" : m < 60 ? "\(m) 分钟前扫描" : m < 1440 ? "\(m / 60) 小时前扫描" : "\(m / 1440) 天前扫描"
    }
}

// MARK: - 行

private struct AtlasRows: View {
    let model: AtlasModel
    var bottomInset: CGFloat
    @FocusState private var focused: Bool
    @State private var cursor: UInt32?
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let rows = model.rows
        let node = model.focus.node
        let shift = model.shift
        let paths = model.tools.basket.isEmpty ? nil : model.tools.basket
        let base = model.page.map { $0.path == "/" ? "" : $0.path } ?? ""
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(rows, id: \.slot) { r in
                        AtlasRowView(model: model, row: r, inBasket: paths?.contains(base + "/" + r.name) ?? false,
                                     cursor: focused && cursor == r.id)
                            .equatable()
                            .modifier(AtlasRowSlide(steps: reduceMotion ? 0 : shift.moved[r.slot] ?? 0, tick: shift.tick,
                                                    born: shift.born.contains(r.slot) && AtlasModel.now - shift.at < 0.4))
                    }
                }
                .padding(.horizontal, 6)
            }
            .contentMargins(.top, 6, for: .scrollContent)
            .contentMargins(.bottom, 6 + bottomInset, for: .scrollContent)
            // 换一层：从头看起，整列淡入、往上收 8 pt（一个图层的动画，行本身不重算）
            .onChange(of: node) {
                if let first = rows.first { proxy.scrollTo(first.slot, anchor: .top) }
                cursor = nil
            }
            .keyframeAnimator(initialValue: 1.0, trigger: node) { [still = reduceMotion] view, k in
                view.opacity(k).offset(y: still ? 0 : 8 * (1 - k))
            } keyframes: { _ in
                MoveKeyframe(0.0)
                CubicKeyframe(0.86, duration: 0.10)
                CubicKeyframe(1.0, duration: 0.20)
            }
            .scrollIndicators(.automatic)
            .clearOfDock(below: 18)
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(.downArrow) { step(1, rows, proxy) }
            .onKeyPress(.upArrow) { step(-1, rows, proxy) }
            .onKeyOnce(.return) {
                guard let r = current(rows) else { return .ignored }
                if r.enterable { model.enter(row: r) } else { model.quickLook(model.target(row: r)) }
                return .handled
            }
            .onKeyOnce(.space) {
                guard let r = current(rows) else { return .ignored }
                model.quickLook(model.target(row: r))
                return .handled
            }
            .onKeyPress(.escape) { model.escape(); return .handled }
            .onChange(of: cursor) { _, id in
                guard focused else { return }
                model.hoverRow(rows.first { $0.id == id })
                model.listCursor = id
            }
            .onChange(of: focused) { _, on in model.listCursor = on ? cursor : nil }
        }
        // 行的增删一律不交给 LazyVStack 做动画，见 AtlasRowSlide
        .transaction(value: node) { $0.animation = nil }
        .transaction(value: shift.tick) { $0.animation = nil }
        // 底下的留白跟着移走篮出现和消失，不做动画：看不见的变化，不值得每帧排版
        .transaction(value: bottomInset) { $0.animation = nil }
        .accessibilityLabel("\(model.focus.name)里的东西")
    }

    private func current(_ rows: [AtlasRow]) -> AtlasRow? { rows.first { $0.id == cursor } }

    private func step(_ d: Int, _ rows: [AtlasRow], _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let at = rows.firstIndex { $0.id == cursor }
        let n = max(0, min(rows.count - 1, (at ?? (d > 0 ? -1 : rows.count)) + d))
        guard n != at else { return .handled }
        Sound.tick()
        cursor = rows[n].id
        proxy.scrollTo(rows[n].slot)
        return .handled
    }
}

private struct AtlasRowView: View, Equatable {
    let model: AtlasModel
    var row: AtlasRow
    var inBasket: Bool
    var cursor: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.inBasket == b.inBasket && a.cursor == b.cursor }

    var body: some View {
        let tint = AtlasColors.swatch(row.key)
        let can = row.actionable
        HStack(spacing: 9) {
            Image(systemName: AtlasText.symbol(row.kind, row.typeClass, row.flags))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(row.isRest ? AnyShapeStyle(.onPanel) : AnyShapeStyle(tint))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(row.title)
                        .font(.rounded(12.5, .medium))
                        .foregroundStyle(.dim(row.isRest ? 0.66 : 0.95))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(AtlasText.size(row.kind, row.flags, row.bytes))
                        .font(.rounded(12, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.dim(0.86))
                        .fixedSize()
                }
                // 占比条：和环上的角宽是同一个比例
                AtlasShareBar(share: row.share, tint: tint.opacity(row.isRest ? 0.35 : 0.85)).frame(width: 206, height: 3)
            }
            .frame(width: 206)
            CheckCircle(state: inBasket ? .on : .off, tint: Palette.atlas.glow, size: 16)
                .opacity(can || inBasket ? 1 : 0.22)
                .frame(width: 26, height: AtlasList.rowHeight)
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .named(ToolHost.space)) { p in
                    model.toggleBasket(model.target(row: row, rect: CGRect(x: p.x - 50, y: p.y - 13, width: 100, height: 26)))
                }
                .help(can ? (inBasket ? "从移走篮拿出来（⌘⌫）" : "加入移走篮（⌘⌫）") : "这一项不能移动")
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(height: AtlasList.rowHeight)
        .background { AtlasRowGlow(pointer: model.pointer, id: row.id, cursor: cursor, isRest: row.isRest) }
        .contentShape(Rectangle())
        .onTapGesture {
            if row.enterable { model.enter(row: row) }
            else if let s = model.page?.layout.segment(ofNode: row.id), !row.isRest { model.select(s) }
            else if !row.isRest { model.enter(row: row) }
        }
        .onHover { model.hoverRow($0 ? row : nil) }
        .contextMenu { if !row.isRest { AtlasRowMenu(model: model, row: row, inBasket: inBasket) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.title)，\(AtlasText.spokenSize(row.kind, row.flags, row.bytes, share: row.share, of: "这一层"))")
        .accessibilityValue(inBasket ? "在移走篮里" : "")
        .accessibilityHint(row.enterable ? "按回车进入" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if row.enterable { model.enter(row: row) } }
        .accessibilityAction(named: inBasket ? "从移走篮拿出来" : "加入移走篮") { model.toggleBasket(model.target(row: row)) }
        .accessibilityAction(named: "快速查看") { model.quickLook(model.target(row: row)) }
    }
}

/// 行从旧位置滑到新位置：只挪画面，不排版。新冒出来的行等别的行让开了再淡入。
private struct AtlasRowSlide: ViewModifier {
    var steps: Int
    var tick: Int
    var born: Bool
    @State private var arrived = false

    private struct Shift: ViewModifier, Animatable {
        var distance: CGFloat
        /// 动画走到第几次：在 tick − 1 和 tick 之间插值，差多少就还剩多少没滑完。
        var at: Double
        var tick: Double
        var animatableData: Double {
            get { at }
            set { at = newValue }
        }

        func body(content: Content) -> some View { content.offset(y: distance * min(1, max(0, tick - at))) }
    }

    func body(content: Content) -> some View {
        content
            .modifier(Shift(distance: CGFloat(steps) * (AtlasList.rowHeight + 1), at: Double(tick), tick: Double(tick)))
            .animation(.hit, value: tick)
            .opacity(born && !arrived ? 0 : 1)
            .onAppear {
                guard born else { return }
                withAnimation(.hitShort.delay(0.10)) { arrived = true }
            }
    }
}

/// 占比条。长短用横向缩放：只改图层的变换，不排版也不重画。
private struct AtlasShareBar: View {
    var share: Double
    var tint: Color

    var body: some View {
        ZStack {
            Capsule().fill(.white.opacity(0.07))
            Capsule().fill(tint).scaleEffect(x: min(1, max(0.01, share)), y: 1, anchor: .leading)
        }
    }
}

/// 行的底色。只有它读 AtlasPointer。
private struct AtlasRowGlow: View {
    let pointer: AtlasPointer
    var id: UInt32
    var cursor: Bool
    var isRest: Bool

    var body: some View {
        let on = !isRest && (pointer.hoveredID == id || pointer.hoveredTopID == id)
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(.white.opacity(on ? 0.13 : cursor ? 0.09 : 0))
            .overlay {
                if cursor { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 1.5) }
            }
            .animation(.easeOut(duration: 0.12), value: on)
    }
}

private struct AtlasRowMenu: View {
    let model: AtlasModel
    var row: AtlasRow
    var inBasket: Bool

    var body: some View {
        if row.enterable { Button("进入") { model.enter(row: row) } }
        if row.kind != .smallFiles {
            Button("快速查看") { model.quickLook(model.target(row: row)) }
            Button("在访达中显示") { model.reveal(model.target(row: row)) }
            Button("拷贝路径") { model.copyPath(model.target(row: row)) }
        }
        Divider()
        Button(inBasket ? "从移走篮拿出来" : "加入移走篮") { model.toggleBasket(model.target(row: row)) }
        if row.kind != .smallFiles, CloudEvict.offer(model.target(row: row)?.path) != nil {
            Button("只留在云端…") { model.askEvict(model.target(row: row)) }
        }
        if row.flags.contains(.smartRoot) { Button("交给智能清理") { model.tools.handToSmartClean() } }
    }
}

// MARK: - 扫描中

private struct AtlasLiveList: View {
    let model: AtlasModel

    var body: some View {
        VStack(spacing: 1) {
            ForEach(model.liveRows) { r in
                let tint = AtlasColors.swatch(AtlasKey(hue: r.hue, ring: 1))
                HStack(spacing: 9) {
                    ZStack {
                        Circle().strokeBorder(tint.opacity(0.7), style: StrokeStyle(lineWidth: 1.4, dash: r.done ? [] : [2, 2.6]))
                        Circle().fill(tint).padding(3).scaleEffect(r.done ? 1 : 0.01)
                    }
                    .frame(width: 12, height: 12)
                    .frame(width: 22)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(r.name).font(.rounded(12.5, .medium)).foregroundStyle(.dim(0.95)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Bytes.format(r.bytes)).font(.rounded(12, .semibold)).monospacedDigit().foregroundStyle(.dim(0.86))
                                .fixedSize()
                        }
                        AtlasShareBar(share: r.share, tint: tint.opacity(r.done ? 0.85 : 0.5)).frame(width: 230, height: 3)
                    }
                    .frame(width: 230)
                }
                .padding(.leading, 8)
                .frame(height: AtlasList.rowHeight, alignment: .leading)
                .transition(.opacity)
            }
            Spacer(minLength: 0)
        }
        // 每秒换两三次的数字直接换：逐字过渡要在主线程上一帧帧重画这十几行字，扫描时正忙着，也没人看得清
        .contentTransition(.identity)
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 查找

struct AtlasSearchField: View {
    let model: AtlasModel
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var search = model.search
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(.onPanel)
            if search.active {
                TextField("按名字查找", text: $search.text)
                    .textFieldStyle(.plain)
                    .font(.rounded(12.5))
                    .foregroundStyle(.white)
                    .focused($focused)
                    .onSubmit { search.go() }
                    .onKeyPress(.downArrow) { search.step(1); return .handled }
                    .onKeyPress(.upArrow) { search.step(-1); return .handled }
                    .onKeyPress(.escape) { search.close(); return .handled }
                    .onAppear { focused = true }
                Button { search.close() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.onPanel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭查找")
            } else {
                Text("查找").font(.rounded(12.5)).foregroundStyle(.onPanel)
                Spacer(minLength: 0)
                Text("⌘F").font(.rounded(11)).foregroundStyle(.dim(0.5))
            }
        }
        .padding(.horizontal, 11)
        .frame(width: AtlasList.width, height: 28)
        .background(Capsule().fill(.black.opacity(0.18)))
        .background(Capsule().fill(.white.opacity(search.active ? 0.12 : 0.07)))
        .overlay(Capsule().strokeBorder(.white.opacity(search.active ? 0.4 : 0.14), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture { search.open() }
        .accessibilityElement(children: search.active ? .contain : .ignore)
        .accessibilityLabel("按名字查找")
        .accessibilityAddTraits(search.active ? [] : .isButton)
        .accessibilityAction { search.open() }
    }
}

private struct AtlasSearchResults: View {
    let model: AtlasModel
    var bottomInset: CGFloat

    var body: some View {
        let s = model.search
        if s.hits.isEmpty {
            Text(s.busy ? "正在找…" : "没有叫这个名字的大东西")
                .font(.rounded(12.5)).foregroundStyle(.onPanel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(s.hits.enumerated()), id: \.element.id) { i, h in
                            let on = i == s.picked
                            Button { s.go(h) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: AtlasText.symbol(h.kind, .other, [])).font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Palette.atlas.accent).frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(AtlasNames.title(path: h.path)).font(.rounded(12.5, .medium)).foregroundStyle(.white).lineLimit(1)
                                        Text(ToolEnv.folder(of: h.path))
                                            .font(.rounded(10.5)).foregroundStyle(.onPanel).lineLimit(1).truncationMode(.head)
                                    }
                                    Spacer(minLength: 4)
                                    Text(AtlasText.size(h.kind, [], h.bytes)).font(.rounded(12, .semibold)).monospacedDigit().foregroundStyle(.dim(0.86))
                                }
                                .padding(.horizontal, 8)
                                .frame(height: AtlasList.rowHeight)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(on ? 0.13 : 0)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(h.id)
                        }
                    }
                    .padding(6)
                    .padding(.bottom, bottomInset)
                }
                .onChange(of: s.picked) { _, i in if s.hits.indices.contains(i) { proxy.scrollTo(s.hits[i].id) } }
            }
        }
    }
}

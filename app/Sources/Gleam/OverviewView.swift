import SwiftUI

/// 主界面：光球 + 当前阶段的文字 + 分类卡片 + 按钮。
struct OverviewView: View {
    @Environment(CleanerModel.self) private var model
    @Environment(\.reduceMotion) private var reduceMotion
    /// 卡片和光球的位置。故意放在一个不被观察的引用里：布局过程中写它不会触发重绘。
    /// 以前用 @State 存，布局回调里一写状态就会让整页重算，偶尔还会让页面停在旧阶段不刷新。
    @State private var geo = GeometryBox()

    private var palette: Palette { Palette.for(model.mood) }

    private var orbSize: CGFloat {
        switch model.mood {
        case .idle: return 236
        case .scanning: return 230
        case .results: return 150
        case .cleaning: return 190
        case .done: return 176
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 36)
            OverviewOrb(size: orbSize)
                .onGeometryChange(for: CGPoint.self) { proxy in
                    let f = proxy.frame(in: .named("overview"))
                    return CGPoint(x: f.midX, y: f.midY)
                } action: { new in
                    geo.orb = new
                }
                .padding(.bottom, 26)
            header
                .padding(.horizontal, 40)
            middle
                .padding(.top, 22)
                .padding(.horizontal, 36)
            Spacer(minLength: 16)
            buttons
                .padding(.bottom, 34)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            ConfettiBurst(trigger: model.confetti, origin: { [geo] in geo.orb },
                          colors: [Color(hex: 0x34D399), Color(hex: 0x6EE7B7), Color(hex: 0xFDE68A),
                                   Color(hex: 0x93C5FD), Color(hex: 0xF9A8D4), .white])
        }
        .coordinateSpace(.named("overview"))
    }

    // MARK: 光球（独立成子视图：扫描/清理时数字每秒变几十次，只让这一小块重算）

    // MARK: 文字

    @ViewBuilder
    private var header: some View {
        VStack(spacing: 8) {
            switch model.phase {
            case .idle:
                title("让你的 Mac 清爽起来")
                subtitle("找出可以放心删除的缓存、日志和开发垃圾。扫描只读取，不会改动任何文件。")
            case .scanning:
                title(model.activeScanCategory.map { "正在扫描 " + Catalog.info($0).title } ?? "马上就好…", rolling: true)
                ScanPathLine()
            case .results:
                // 先看是不是中途停下来的：那时候“非常干净”之类的话都不成立
                if model.cleanStopped {
                    title(model.stoppedCleanTitle)
                } else if model.scanStopped {
                    title("扫描已停止")
                } else if model.foundCount == 0 && model.trashDenied {
                    // 废纸篓根本没读到，不能说“非常干净”
                    title("其他位置都很干净")
                } else if model.foundCount == 0 {
                    title("很干净")
                } else {
                    title("找到 \(model.foundText) 可清理内容")
                }
                // 这几种情况下面那句怎么说，都在 Summary.swift 里
                subtitle(model.resultsSubtitle)
            case .cleaning:
                if model.stopping {
                    title("正在停止…")
                    subtitle("已删除的内容无法恢复，其余的会留在列表里。")
                } else {
                    title("正在清理…")
                    subtitle(model.cleaningNote)
                }
            case .done:
                title(model.doneTitle)
                subtitle(model.doneSubtitle)
            }
        }
        .multilineTextAlignment(.center)
        // 换阶段时整块淡入；清理中按了停止，标题换成“正在停止…”时也一样
        .id(model.phase == .cleaning && model.stopping ? "stopping" : "\(model.phase)")
        .transition(.asymmetric(insertion: AnyTransition(.shift(y: 14)),
                                removal: .opacity.animation(.easeOut(duration: 0.12))))
    }

    /// 大标题。只有扫描时的标题会在同一个阶段里换字（换分类名），给它逐字滚动的过渡；
    /// 其他阶段的标题在本阶段内不变，不挂 numericText：挂着它的文字在任何动画期间（比如换阶段时的淡入）
    /// 都要在主线程上逐帧重新栅格化，一帧约 2.7 毫秒，切到结果页时一共要多花一百多毫秒。
    @ViewBuilder
    private func title(_ s: String, rolling: Bool = false) -> some View {
        let text = Text(s).font(.rounded(26, .bold)).foregroundStyle(.white)
        Group {
            if rolling {
                // 扫描时分类名每 0.34 秒换一次，滚动过渡几乎一直在播：交给 GPU 画，不占主线程
                text.contentTransition(.numericText()).gpuText()
            } else {
                text.contentTransition(.identity)
            }
        }
        .accessibilityAddTraits(.isHeader)
    }

    private func subtitle(_ s: String) -> some View {
        Text(s).font(.rounded(14)).foregroundStyle(.onAurora).frame(maxWidth: 560)
    }

    // MARK: 中间区域

    @ViewBuilder
    private var middle: some View {
        switch model.phase {
        case .idle:
            diskPanel
                .transition(.shift(y: 16))
        case .scanning:
            ScanChips()
                .transition(.shift(y: 16))
        case .results where model.spotless:
            // 没找到垃圾：不摆一排空卡片，有 AI 模型时只留那一张
            VStack(spacing: 14) {
                diskPanel
                if !cards.isEmpty { cardGrid }
            }
            .transition(.shift(y: 16))
        case .results, .cleaning:
            VStack(spacing: 12) {
                // 清理中途停下来时，没删掉的项在这里列出来（被停止打断的那一项不算，它标成了“未删完”）
                if model.phase == .results, model.cleanStopped, !model.failures.isEmpty {
                    FailureList(failures: model.failures, maxListHeight: 84)
                        .transition(.opacity)
                }
                cardGrid
            }
        case .done:
            VStack(spacing: 12) {
                diskPanel
                if !model.failures.isEmpty { FailureList(failures: model.failures) }
            }
            .transition(.shift(y: 16))
        }
    }

    private var diskPanel: some View {
        DiskBar(disk: model.disk, tint: palette.glow)
            .padding(18)
            .frame(width: 400)
            .glassPanel()
    }

    private var cards: [CategoryState] {
        if model.phase == .cleaning { return model.categories.filter { $0.selectedCount > 0 } }
        // 没有 AI 模型的人不用看见那张卡片
        return model.categories.filter { $0.isModels ? !$0.items.isEmpty : !model.spotless }
    }

    private var cardGrid: some View {
        let shown = cards
        return CardGrid(minWidth: 200, maxWidth: 280, height: CategoryCard.height, spacing: 14) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, state in
                // 一张张轮流放进来。刚扫完时每隔 0.05 秒弹出一张；从明细页回来时卡片跟着页面一起滑进来，不再弹，
                // 只是分在头几帧里建，免得都挤在换页那一帧
                let popping = model.cardsArriving
                Staged(delay: Double(index) * (popping ? 0.05 : 0.01)) {
                    CategoryCard(state: state, compact: model.phase == .cleaning) {
                        model.toggleAll(in: state.id)
                    } onOpen: {
                        guard model.phase == .results else { return }
                        Sound.play(.click)
                        withAnimation(.hit) { model.selection = .category(state.id) }
                    } onGrant: {
                        model.openFullDiskAccessSettings()
                    }
                    .modifier(PopIn(animated: popping))
                }
                // 用系统自带的缩放、位移、透明度来做飞行：这些属性在渲染层插值，不用每帧重新求值视图。
                // “减少动态效果”时卡片不飞，只在原地淡出。
                .scaleEffect(state.absorbed && !reduceMotion ? 0.08 : 1)
                .offset(state.absorbed && !reduceMotion ? delta(for: state.id) : .zero)
                // 透明度单独走：飞行途中一直是实的，撞上那一帧才消失。
                .animation(cardFade(absorbed: state.absorbed)) { $0.opacity(state.absorbed ? 0 : 1) }
                // 量位置必须放在上面这些变换的外层：放在里层的话，量到的是“正在飞”的位置，
                // 每帧都变，又反过来改飞行目标，整个页面每帧重算，帧率会掉到 15。
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("overview")) } action: { new in
                    geo.cards[state.id] = new
                }
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .frame(maxWidth: 900)
    }

    /// 卡片透明度的动画。飞行是越来越快的，最显眼的就是最后几帧，提前变淡的话正好看不见。
    /// “减少动态效果”时没有飞行，用同样长的时间在原地淡出。停止清理后卡片回到原位，要马上看得见。
    private func cardFade(absorbed: Bool) -> Animation {
        guard absorbed else { return .hitShort }
        if reduceMotion { return .easeIn(duration: Beat.flight) }
        let cut = 1.0 / 120
        return .linear(duration: cut).delay(Beat.flight - cut)
    }

    private func delta(for id: String) -> CGSize {
        guard let f = geo.cards[id] else { return CGSize(width: 0, height: -200) }
        return CGSize(width: geo.orb.x - f.midX, height: geo.orb.y - f.midY)
    }

    // MARK: 按钮

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 14) {
            switch model.phase {
            case .idle:
                Text("按 ⏎ 也可以开始扫描")
                    .font(.rounded(12)).foregroundStyle(.onAurora)
            case .scanning, .cleaning:
                Button("停止") { model.stop() }
                    .buttonStyle(GhostButtonStyle())
                    // Esc 也能停（菜单里还有 ⌘.）
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.stopping)
            case .results:
                Button("重新扫描") { model.startScan() }
                    .buttonStyle(GhostButtonStyle())
                    .disabled(model.looking)
                if model.junk.contains(where: \.canToggleAll) {
                    let check = model.junkCheck
                    Button { model.toggleJunk() } label: {
                        HStack(spacing: 8) {
                            CheckCircle(state: check, tint: Color(hex: 0xF59E0B), size: 17)
                            Text(check == .on ? "全部不选" : "全选")
                        }
                    }
                    .buttonStyle(GhostButtonStyle())
                    .disabled(model.looking)
                    .onCommandKey("a", enabled: !model.looking) { model.toggleJunk() }
                    .help("一次勾上全部垃圾（⌘A）。AI 模型不算垃圾，要在它那张卡片上勾")
                }
                if model.spotless, model.selectedCount == 0 {
                    nextStep
                } else if model.foundCount > 0 || model.models != nil {
                    Button {
                        model.requestClean()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                            Text(model.lookingLong ? "再看一遍…" : "清理 \(model.selectedText)")
                                .contentTransition(.numericText())
                                // 勾选时金额会滚动：交给 GPU 画（见 gpuText）。图标不放进去，位置才和原来分毫不差
                                .gpuText()
                        }
                    }
                    .buttonStyle(GlowButtonStyle(tint: Color(hex: 0xF59E0B)))
                    .disabled(model.selectedCount == 0 || model.looking)
                    .keyboardShortcut(.defaultAction)
                }
            case .done:
                Button("重新扫描") { model.startScan() }
                    .buttonStyle(GhostButtonStyle())
                Button("完成") { model.finish() }
                    .buttonStyle(GlowButtonStyle(tint: Color(hex: 0x10B981)))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(height: 52)
        .animation(.hit, value: model.phase)
    }

    /// 没找到垃圾时主按钮做什么：废纸篓还没读到就去授权，否则去看看空间都用在哪儿。
    @ViewBuilder
    private var nextStep: some View {
        if model.trashDenied {
            Button("打开系统设置") { model.openFullDiskAccessSettings() }
                .buttonStyle(GlowButtonStyle(tint: Color(hex: 0x10B981)))
                .keyboardShortcut(.defaultAction)
        } else {
            Button("去看空间星图") {
                Sound.play(.click)
                withAnimation(.hit) { model.selection = .tool(.atlas) }
            }
            .buttonStyle(GlowButtonStyle(tint: Color(hex: 0x10B981)))
            .keyboardShortcut(.defaultAction)
        }
    }
}

/// 待机时点击光球的手感。
struct OrbPressStyle: ButtonStyle {
    var glow: Color
    func makeBody(configuration: Configuration) -> some View {
        PressBody(configuration: configuration, glow: glow)
    }

    private struct PressBody: View {
        let configuration: Configuration
        let glow: Color
        @State private var hover = false
        var body: some View {
            configuration.label
                .background(Circle().fill(glow.opacity(hover ? 0.16 : 0)).blur(radius: 10))
                .scaleEffect(configuration.isPressed ? 0.94 : 1)
                .animation(.snappySpring, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.2), value: hover)
                .onHover { hover = $0 }
                .help("开始扫描")
        }
    }
}

/// 完成时对勾一笔画出来。
struct CheckmarkReveal: View {
    @State private var progress = 0.0
    var body: some View {
        DrawnCheckmark(progress: progress)
            .onAppear {
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.7).delay(0.05)) { progress = 1 }
            }
    }
}

/// 扫描时一排分类标签：扫到哪个亮哪个，扫完“啵”地弹一下。
struct ScanChips: View {
    @Environment(CleanerModel.self) private var model
    @Environment(MotionClock.self) private var clock
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Catalog.order, id: \.self) { id in
                let info = Catalog.info(id)
                let state = model.category(id)
                let active = model.activeScanCategory == id
                let locked = state.map { $0.denied && $0.items.isEmpty } ?? false
                // 还没扫到的标签淡一些；“增强对比度”时照样看得清
                let waiting = highContrast ? 0.92 : 0.45
                HStack(spacing: 6) {
                    // 没读到的那一类不打勾
                    Image(systemName: state == nil ? info.symbol : locked ? "lock.fill" : "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(state != nil || active ? info.tint : .white.opacity(waiting))
                        .symbolEffect(.pulse, isActive: active && clock.visible)
                        .contentTransition(.symbolEffect(.replace))
                    Text(info.title)
                        .font(.rounded(12, .semibold))
                        .foregroundStyle(.white.opacity(state != nil || active ? 0.95 : waiting))
                        .lineLimit(1)
                        .fixedSize()
                    if let state {
                        Text(locked ? "没读到" : Bytes.format(state.reclaimable))
                            .font(.rounded(11, .medium))
                            .foregroundStyle(.dim(0.65))
                            .lineLimit(1)
                            .fixedSize()
                            .transition(.pop(0.5, .leading))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Capsule().fill(state != nil ? info.tint.opacity(0.22) : .white.opacity(0.06)))
                .overlay(Capsule().strokeBorder(active ? info.tint.opacity(0.8) : .white.opacity(0.12), lineWidth: 1))
                .keyframeAnimator(initialValue: 1.0, trigger: state != nil) { v, s in
                    v.scaleEffect(s)
                } keyframes: { _ in
                    // “啵”一开头就最响，所以第一帧就最快：只给初速度，由弹簧拉回来（最大约 1.14 倍）
                    SpringKeyframe(1.0, duration: 0.45, spring: .init(response: 0.3, dampingRatio: 0.5),
                                   startVelocity: 5.4)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(info.title)
                .accessibilityValue(state.map { locked ? "没读到，需要授权" : "已扫描，" + Bytes.format($0.reclaimable) } ?? (active ? "正在扫描" : "等待扫描"))
            }
        }
    }
}

/// 卡片网格：每张一样高、一样宽，放得下几列就几列，整体居中。
/// 不用 LazyVGrid：总共就几张卡片，懒加载那一套（先量样张、再估算）在切到结果页那一帧要多花几毫秒。
struct CardGrid: Layout {
    var minWidth: CGFloat
    var maxWidth: CGFloat
    var height: CGFloat
    var spacing: CGFloat

    private func columns(_ width: CGFloat) -> (count: Int, cell: CGFloat) {
        let n = max(1, Int((width + spacing) / (minWidth + spacing)))
        return (n, min(maxWidth, (width - spacing * CGFloat(n - 1)) / CGFloat(n)))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 900
        let rows = (subviews.count + columns(width).count - 1) / columns(width).count
        return CGSize(width: width, height: max(0, CGFloat(rows) * (height + spacing) - spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (n, cell) = columns(bounds.width)
        let across = CGFloat(min(n, max(1, subviews.count)))
        let used = cell * across + spacing * (across - 1)
        let left = bounds.minX + (bounds.width - used) / 2
        for (i, view) in subviews.enumerated() {
            let at = CGPoint(x: left + CGFloat(i % n) * (cell + spacing), y: bounds.minY + CGFloat(i / n) * (height + spacing))
            view.place(at: at, proposal: ProposedViewSize(width: cell, height: height))
        }
    }
}

struct CategoryCard: View {
    var state: CategoryState
    var compact = false
    var onToggle: () -> Void
    var onOpen: () -> Void
    var onGrant: () -> Void
    @State private var hover = false

    static let height: CGFloat = 124
    /// AI 模型不是垃圾，卡片要一眼看出和别的不一样：虚线边、写明“不算垃圾”。勾选圈照样有，默认是空的。
    /// 清理时（compact）和别的卡片一样，等着飞进光球。
    private var aside: Bool { state.isModels && !compact }

    var body: some View {
        let info = Catalog.info(state.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                IconBadge(symbol: info.symbol, tint: info.tint, size: 34)
                Spacer()
                if aside {
                    Text(state.allLocked ? "不算垃圾，只能看" : "不算垃圾")
                        .font(.rounded(11, .semibold))
                        .foregroundStyle(info.tint)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(info.tint.opacity(0.14)))
                }
                if state.canToggleAll && !compact {
                    Button(action: onToggle) {
                        // 圈外面一圈也算点中：点偏一点就打开明细的话，很难在外面打勾
                        CheckCircle(state: state.check, tint: info.tint, size: 22).padding(9).contentShape(Rectangle())
                    }
                    .padding(-9)
                        .buttonStyle(.plain)
                        .help(state.clearsAll ? "全部不选" : "全部选中")
                        // 键盘焦点只停在整张卡片上：空格会被外层卡片收走，焦点停在这个小圆上时按空格会打开明细，
                        // 而不是全选。用键盘的人进明细页可以全选，那里也有授权按钮。
                        .focusable(false)
                }
            }
            Text(info.title)
                .font(.rounded(14.5, .semibold))
                .foregroundStyle(.white)
            if state.denied && state.items.isEmpty {
                HStack(spacing: 8) {
                    Text("需要“完全磁盘访问权限”")
                        .font(.rounded(11.5)).foregroundStyle(.onPanel)
                    Button("打开系统设置", action: onGrant)
                        .buttonStyle(.plain)
                        .font(.rounded(11.5, .semibold))
                        .foregroundStyle(info.tint)
                        .focusable(false)
                }
            } else if state.items.isEmpty {
                Text("很干净，没有可清理的内容").font(.rounded(12)).foregroundStyle(.onPanel)
            } else if aside && state.selectedCount == 0 {
                Text(state.occupiedText)
                    .font(.rounded(12)).foregroundStyle(.onPanel)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    BytesText(bytes: Double(state.selectedReclaimable), size: 22)
                        .foregroundStyle(.white)
                        .animation(.hitShort, value: state.selectedReclaimable)
                    Spacer()
                    Text(state.countText)
                        .font(.rounded(11)).foregroundStyle(.onPanel)
                }
            }
        }
        .padding(14)
        // 从顶上排起：最后一行字号小的卡片（没有勾选的、AI 模型）图标和名字也和旁边的对齐
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .topLeading)
        .modifier(CardSurface(aside: aside, tint: info.tint, hover: hover && !compact))
        // 整张卡片交给 Metal 画：飞进光球时逐帧缩放，里面的阴影不用在 CPU 上重新模糊。
        .drawingGroup()
        .scaleEffect(hover && !compact ? 1.025 : 1)
        .animation(.snappySpring, value: hover)
        .contentShape(RoundedRectangle(cornerRadius: 18))
        // 旁白把整张卡片当成一个按钮：默认操作是看明细，全选和授权放在操作菜单里（VO + ⌘ + 空格）。
        // 清理中的卡片点了没反应，就只当成一段文字。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(aside ? "\(info.title)，不算垃圾" : info.title)
        .accessibilityValue(state.spokenSummary)
        .accessibilityAddTraits(compact ? .isStaticText : .isButton)
        .accessibilityActions {
            if state.canToggleAll && !compact {
                Button(state.clearsAll ? "全部不选" : "全部选中", action: onToggle)
            }
            if state.denied && state.items.isEmpty { Button("打开系统设置", action: onGrant) }
        }
        .activatable(!compact, cornerRadius: 18, action: onOpen)
        .onHover { hover = $0 }
    }
}

/// 卡片的底：平时是玻璃面板；aside 时只有一圈虚线和很淡的底色。
private struct CardSurface: ViewModifier {
    var aside: Bool
    var tint: Color
    var hover: Bool
    @Environment(\.solidSurfaces) private var solid

    @ViewBuilder
    func body(content: Content) -> some View {
        if aside {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            content
                .background(shape.fill(.black.opacity(solid ? 0.5 : 0.16)))
                .overlay(shape.strokeBorder(tint.opacity(hover ? 0.9 : solid ? 0.8 : 0.45),
                                            style: StrokeStyle(lineWidth: hover ? 1.5 : 1, dash: [5, 4])))
        } else {
            content.glassPanel(highlight: hover ? tint : nil)
        }
    }
}

struct FailureList: View {
    var failures: [CleanFailure]
    /// 展开后列表最多多高。结果页上面还有卡片和按钮，给得矮一些（约两项），免得把按钮挤出窗口。
    var maxListHeight: CGFloat = 136
    @Environment(CleanerModel.self) private var model
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.hit) { open.toggle() }
            } label: {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    Text("\(failures.count.formatted()) 项没能删除").font(.rounded(12.5, .semibold))
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0)).accessibilityHidden(true)
                }
                .foregroundStyle(.white.opacity(0.85))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "已展开" : "已折叠")
            if open {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        // 每项两行：上面是哪一项（路径太长时省略中间），下面是原因，原因一定能看全
                        ForEach(failures, id: \.self) { f in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(PathText.abbreviate(f.path))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.onPanel)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(f.reason)
                                    .font(.rounded(11.5, .medium))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button("在访达中显示") { model.reveal(path: f.path) }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAction(named: "在访达中显示") { model.reveal(path: f.path) }
                        }
                    }
                }
                .modifier(MoreBelow(count: failures.count))
                .frame(maxHeight: maxListHeight)
                // 项少时面板不留一大块空白
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 400)
        .glassPanel()
        .onReceive(NotificationCenter.default.publisher(for: .autopilotExpandFailures)) { _ in
            withAnimation(.hit) { open = true }
        }
    }
}

extension CleanFailure {
    /// 给人看的原因。引擎的错误一般是“<出错的那个深层路径>: <原因>”，路径上面已经有了，这里只留原因；
    /// 还带着系统英文错误（“… (os error N)”）的按错误码换成中文。
    var reason: String {
        if error == CleanerModel.cancelledError { return "已停止" }
        var msg = error
        // 原因里不会有半角的“: ”（中文用全角冒号），最后一个“: ”前面就是路径
        if let r = msg.range(of: ": ", options: .backwards) { msg = String(msg[r.upperBound...]) }
        if let r = msg.range(of: #"\(os error \d+\)"#, options: .regularExpression) {
            switch Int(msg[r].filter(\.isNumber)) {
            case 1, 13: return "没有权限"
            case 2: return "已经不存在"
            case 16: return "正被占用"
            case 30: return "磁盘只读"
            case 66: return "删除时应用又写入了新文件"
            default: break
            }
        }
        return msg
    }
}

/// 不参与 SwiftUI 观察的位置记录。
final class GeometryBox {
    var orb: CGPoint = .zero
    var cards: [String: CGRect] = [:]
}

/// 光球和球里的内容。
struct OverviewOrb: View {
    @Environment(CleanerModel.self) private var model
    var size: CGFloat

    var body: some View {
        let palette = Palette.for(model.mood)
        OrbView(phase: model.mood, palette: palette,
                progress: model.phase == .cleaning ? model.cleanProgress : model.scanProgress,
                size: size, burst: model.orbBurst, gulp: model.orbGulp, charge: model.orbCharge) {
            OrbCenter(size: size)
        }
        .animation(.hit, value: model.mood)
        .overlay {
            if model.phase == .idle {
                Button { model.startScan() } label: {
                    Circle().fill(.clear).contentShape(Circle())
                }
                .buttonStyle(OrbPressStyle(glow: palette.glow))
                .contentShape(.focusEffect, Circle())
                .keyboardShortcut(.defaultAction)
                // 按钮的标签是个透明的圆，名字要自己写
                .accessibilityLabel("开始扫描")
                .accessibilityHint("只读取，不会改动文件")
            }
        }
    }
}

private struct OrbCenter: View {
    @Environment(CleanerModel.self) private var model
    @Environment(\.highContrast) private var highContrast
    var size: CGFloat

    var body: some View {
        content
            .background {
                // “增强对比度”：字后面垫一块静态的暗色。结果页的光球是亮橙色，白字直接写上去只有 2.5:1
                if highContrast {
                    Circle()
                        .fill(RadialGradient(colors: [.black.opacity(0.6), .black.opacity(0.5), .clear], center: .center,
                                             startRadius: 0, endRadius: size * 0.45))
                        .frame(width: size * 0.9, height: size * 0.9)
                }
            }
            // 数字和下面那行小字当成一段读。待机时上面盖着“开始扫描”按钮，不用再读一遍；
            // 完成页的对勾和感叹号，标题已经说了
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits([.isStaticText, .updatesFrequently])
            .accessibilityHidden(model.mood == .idle || model.mood == .done)
    }

    /// 数字下面那行小字的透明度。
    private var caption: Double { highContrast ? 1 : 0.7 }

    @ViewBuilder
    private var content: some View {
        switch model.mood {
        case .idle:
            VStack(spacing: 4) {
                Text("扫描").font(.rounded(34, .bold))
                Text("点一下开始").font(.rounded(12, .medium)).opacity(caption)
            }
            .foregroundStyle(.white)
            .transition(.pop(0.7))
        case .scanning:
            VStack(spacing: 2) {
                LiveBytes(name: "found", size: 40, animation: .hitShort) { $0.scanDisplayBytes }
                Text("已找到").font(.rounded(12, .medium)).opacity(caption)
            }
            .foregroundStyle(.white)
            .transition(.pop(0.7))
        case .results:
            VStack(spacing: 0) {
                LiveBytes(name: "selected", size: 28, animation: .hitShort) { $0.selectedReclaimable }
                // 停下来之前什么都没找到：不能说有 0 B 等着清理
                Text(model.foundCount == 0 && model.selectedCount == 0 ? "已找到" : "待清理").font(.rounded(11, .medium)).opacity(caption)
            }
            .foregroundStyle(.white)
            .transition(.pop(0.7))
        case .cleaning:
            VStack(spacing: 2) {
                LiveBytes(name: "freed", size: 32, animation: .hit) { $0.displayFreed }
                Text("已腾出").font(.rounded(12, .medium)).opacity(caption)
            }
            .foregroundStyle(.white)
            .transition(.pop(0.7))
        case .done:
            if model.phase == .results || model.cleanOutcome == .cleaned || model.cleanOutcome == .alreadyGone {
                CheckmarkReveal()
                    .frame(width: size * 0.5, height: size * 0.5)
                    .transition(.pop(0.4))
            } else {
                // 一项也没删干净或引擎出错：不画对勾
                Image(systemName: "exclamationmark")
                    .font(.system(size: size * 0.3, weight: .heavy))
                    .foregroundStyle(.white)
                    .transition(.pop(0.4))
            }
        }
    }
}

/// 只订阅一个数字的小视图。
private struct LiveBytes: View {
    @Environment(CleanerModel.self) private var model
    /// 只用在 GLEAM_FPS_LOG 的日志里。
    var name: String
    var size: CGFloat
    var animation: Animation
    var value: (CleanerModel) -> Int64

    var body: some View {
        let v = value(model)
        let _ = FrameMonitor.note("live \(name) \(v)")
        // 扫描、清理时数字每帧都在滚：交给 GPU 画（见 gpuText）
        BytesText(bytes: Double(v), size: size)
            .gpuText()
            .animation(animation, value: v)
    }
}

/// 扫描时下面那行正在读的路径。
private struct ScanPathLine: View {
    @Environment(CleanerModel.self) private var model

    var body: some View {
        Text(model.currentPath.isEmpty ? " " : PathText.abbreviate(model.currentPath))
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.onAurora)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 520)
            // 路径每秒变几十次，交给 GPU 画，不用每次在主线程重新栅格化
            .gpuText(margin: 2)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

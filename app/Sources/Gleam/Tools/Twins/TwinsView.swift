import SwiftUI

// 重影文件的页面：开始 → 比对 → 结果。
// 比对时光球先在中间，找到第一组后缩到上面，卡片从它下面弹出来。

struct TwinsView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        TwinsPage(model: tools.model(TwinsModel.self) { TwinsModel(tools: tools) })
    }
}

private struct TwinsPage: View {
    let model: TwinsModel

    var body: some View {
        ToolScaffold(page: .twins, rescan: model.phase == .ready) {
            if model.groupCount > 0 {
                // 小字随进度一直在变：直接换，不做逐字插值（那要在主线程逐帧重画文字）
                ToolStat(bytes: model.reclaimable, caption: caption).transaction { $0.animation = nil }
            }
        } content: {
            ZStack {
                switch model.phase {
                // 退场要快：和进来的光球叠在一起会糊
                case .idle: TwinsStart(model: model).transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.12))))
                // 这几种都带着「在哪里找」「多大算起」：不然换不了条件，按多少次都是同一个结果
                case .failed(let msg):
                    TwinsNothing(model: model, title: "没能找完", detail: msg).transition(.opacity)
                case .ready where model.bare != nil:
                    TwinsNothing(model: model, title: model.bare?.title ?? "", detail: model.bare?.detail(model.scope.title, model.minBytes) ?? "")
                        .transition(.opacity)
                case .ready where model.entries.isEmpty:
                    TwinsNothing(model: model, title: model.gaps.nothing,
                                 detail: "\(model.scope.title)里 \(model.minBytes / 1_000_000) MB 以上的，没有两个内容一样。",
                                 warning: model.gaps.note, note: TwinGaps.skipped(library: model.scope == .home && !model.includeLibrary)).transition(.opacity)
                case .indexing, .comparing, .ready: TwinsWork(model: model).transition(.opacity)
                }
            }
            .pane()
        }
        .onChange(of: model.phase) { FrameMonitor.mark("twins:\(model.phase)") }
    }

    private var caption: String {
        if model.reclaimable <= 0, model.phase == .ready { return "剩下 \(model.groupCount.formatted()) 组共用磁盘空间" }
        let n = "可省 · \(model.groupCount.formatted()) 组"
        if model.phase == .comparing { return n + "，还在找" }
        if model.stopped { return n + " · 没核对完" }
        return n
    }
}

// MARK: - 条件

/// 在哪里找、多大算起。
private struct TwinsOptions: View {
    let model: TwinsModel

    var body: some View {
        let tint = ToolPage.twins.tint
        FlowRow(spacing: 10, lineSpacing: 8) {
            Menu {
                Button("个人文件夹（不含资源库）") { model.set(scope: .home) }
                Divider()
                ForEach(TwinScope.common, id: \.dir) { c in
                    Button(c.title) { model.set(scope: .folder(ToolEnv.home + "/" + c.dir)) }
                }
                Divider()
                Button("选择文件夹…") { model.chooseFolder() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.scope == .home ? "house.fill" : "folder.fill").font(.system(size: 11, weight: .semibold))
                    Text(model.scope.title).font(.rounded(12, .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).opacity(0.7)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Capsule().fill(.black.opacity(0.24)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("在哪里找")
            .accessibilityLabel("在哪里找：\(model.scope.title)")
            PillPicker(label: "多大算起", options: TwinsModel.sizes.enumerated().map { i, b in
                .init(b, (i == 0 ? "≥ " : "") + "\(b / 1_000_000) MB", help: "只找 \(b / 1_000_000) MB 以上的")
            }, selection: model.minBytes, tint: tint) { model.set(minBytes: $0) }
            if model.scope == .home {
                ToggleChip(title: "资源库", on: model.includeLibrary, tint: tint,
                           help: "连 ~/Library 一起找。里面多半是应用自己的数据，移走可能让应用出问题") { model.set(includeLibrary: !model.includeLibrary) }
            }
        }
    }
}

private struct TwinsStart: View {
    let model: TwinsModel

    var body: some View {
        VStack(spacing: 22) {
            TwinCore(palette: .twins, running: false, progress: nil, size: 150)
            VStack(spacing: 7) {
                Text("找出内容一模一样的文件").font(.rounded(19, .semibold)).foregroundStyle(.white)
                Text("先比大小，再比开头和结尾，最后逐字节核对。\n只读文件，不会预先勾选任何东西。")
                    .font(.rounded(13)).foregroundStyle(.onAurora).multilineTextAlignment(.center).frame(maxWidth: 440)
            }
            TwinsOptions(model: model).fixedSize()
            Button("开始查找") { model.start() }
                .buttonStyle(GlowButtonStyle(tint: Palette.twins.glow, large: false))
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset / 2)
    }
}

/// 没有可看的结果：一组也没有、选的地方没什么可比的、没能找完。
private struct TwinsNothing: View {
    let model: TwinsModel
    var title: String
    var detail: String
    var warning: String?
    var note: String?

    var body: some View {
        VStack(spacing: 20) {
            TwinCore(palette: .twins, running: false, progress: nil, size: 130)
            VStack(spacing: 7) {
                Text(title).font(.rounded(19, .semibold)).foregroundStyle(.white)
                Text(detail).font(.rounded(13)).foregroundStyle(.onAurora).multilineTextAlignment(.center).frame(maxWidth: 460)
                if let warning {
                    Label(warning, systemImage: "lock.fill").font(.rounded(12.5, .medium)).foregroundStyle(Color(hex: 0xFDE68A)).multilineTextAlignment(.center)
                }
                if let note { Text(note).font(.rounded(12)).foregroundStyle(.onAurora).multilineTextAlignment(.center).frame(maxWidth: 460) }
            }
            TwinsOptions(model: model).fixedSize()
            HStack(spacing: 12) {
                Button("重新扫描") { model.rescan() }.buttonStyle(GhostButtonStyle())
                if let p = model.gaps.folders?.settings {
                    Button("打开系统设置") { model.tools.permissions.openSettings(for: p) }.buttonStyle(GhostButtonStyle())
                }
                if model.scope != .home {
                    Button("在整个个人文件夹里找") { model.set(scope: .home) }
                        .buttonStyle(GlowButtonStyle(tint: Palette.twins.glow, large: false))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset / 2)
    }
}

// MARK: - 比对和结果

private struct TwinsWork: View {
    let model: TwinsModel

    var body: some View {
        VStack(spacing: 0) {
            if model.isBusy {
                TwinsProgressPanel(model: model, compact: !model.entries.isEmpty)
                    .transition(.pop(0.92, .top))
            } else {
                TwinsToolbar(model: model)
                    .transition(.shift(y: -10))
            }
            if !model.entries.isEmpty { TwinsList(model: model).pane().transition(.opacity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// 比对时的光球和进度。没有卡片时占满中间，有了卡片就缩成上面的一条。
private struct TwinsProgressPanel: View {
    let model: TwinsModel
    var compact: Bool

    var body: some View {
        let p = model.progress
        let indexing = model.phase == .indexing
        let store = model.tools.index
        let shape = compact ? AnyLayout(HStackLayout(spacing: 22)) : AnyLayout(VStackLayout(spacing: 26))
        shape {
            TwinCore(palette: .twins, running: true, progress: indexing ? nil : p.fraction, size: compact ? 92 : 168, pulse: model.foundTick)
                .overlay {
                    if !indexing {
                        Text("\(Int((p.fraction * 100).rounded(.down)))%")
                            .font(.rounded(compact ? 17 : 26, .bold)).monospacedDigit().foregroundStyle(.white)
                            .contentTransition(.identity)
                            .shadow(color: .black.opacity(0.4), radius: 4)
                    }
                }
                .geometryGroup() // 缩到上面去的时候，数字跟着光球一起走
            VStack(alignment: compact ? .leading : .center, spacing: 6) {
                Text(title(indexing)).font(.rounded(16, .semibold)).foregroundStyle(.white)
                Text(detail(indexing)).font(.rounded(12)).monospacedDigit().foregroundStyle(.onAurora)
                Text(path(indexing, store)).font(.rounded(11)).foregroundStyle(.onPanel)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 420, alignment: compact ? .leading : .center)
                    .opacity(path(indexing, store) == " " ? 0 : 1)
            }
            .contentTransition(.identity)
            if compact { Spacer(minLength: 0) }
            Button("停止") { model.tools.stop(.twins) }
                .buttonStyle(GhostButtonStyle())
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, compact ? 40 : 30)
        .padding(.bottom, compact ? 14 : 60)
        .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title(indexing)) \(indexing ? "" : "\(Int(p.fraction * 100))%")")
    }

    private func title(_ indexing: Bool) -> String {
        guard indexing else { return model.progress.title }
        return model.tools.permissions.waitingFor.map { "正在等系统授权“\($0)”…" } ?? "正在读取文件大小…"
    }

    private func detail(_ indexing: Bool) -> String {
        if indexing { return "已看过 \(Bytes.format(model.tools.index.progress?.bytes ?? 0))" }
        let p = model.progress
        var s = p.stage == .full ? "\(Bytes.format(p.doneBytes)) / \(Bytes.format(p.totalBytes))" : "很快就好"
        if model.groupCount > 0 { s += " · 找到 \(model.groupCount.formatted()) 组" }
        return s
    }

    private func path(_ indexing: Bool, _ store: IndexStore) -> String {
        guard let p = indexing ? store.progress?.path : model.progress.path, !p.isEmpty else { return " " }
        return ToolEnv.abbreviate(p)
    }
}

/// 结果上面的一条：智能选择、规则说明，和条件。
private struct TwinsToolbar: View {
    let model: TwinsModel
    @State private var button = RectBox()
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button { model.select(by: model.rule, from: button.rect, reduceMotion: reduceMotion) } label: {
                    Label("智能选择", systemImage: "wand.and.stars")
                }
                .buttonStyle(GlowButtonStyle(tint: Palette.twins.glow, large: false))
                .chipSource(button)
                .help(model.rule.detail + KeepRule.note)
                PillPicker(label: "留哪一份", options: KeepRule.allCases.map { .init($0, $0.title, help: $0.detail) },
                           selection: model.rule, tint: ToolPage.twins.tint) { model.select(by: $0, from: button.rect, reduceMotion: reduceMotion) }
                if model.pickedCount > 0 {
                    Button("全部不选") { model.clearPicks() }.buttonStyle(QuietButtonStyle()).transition(.opacity)
                }
                Spacer(minLength: 0)
            }
            Text(model.rule.detail + KeepRule.note).font(.rounded(12)).foregroundStyle(.onAurora)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                TwinsOptions(model: model)
                if let n = note { Text(n).font(.rounded(12)).foregroundStyle(Color(hex: 0xFDE68A)).lineLimit(1).truncationMode(.middle).help(n) }
                if let p = model.gaps.folders?.settings, note == model.gaps.note {
                    Button("打开系统设置") { model.tools.permissions.openSettings(for: p) }.buttonStyle(QuietButtonStyle())
                }
            }
        }
        .padding(.horizontal, 30)
        .padding(.bottom, 14)
        .animation(.hitShort, value: model.pickedCount > 0)
    }

    private var note: String? {
        if model.stopped { return "停下了，只核对了一部分" }
        if model.limited { return "只列出能省最多的 \(model.groupCount.formatted()) 组" }
        if let n = model.gaps.note { return n }
        if model.behind || model.tools.index.maybeStale { return "文件可能变过，建议重新查找" }
        return nil
    }
}

private struct TwinsList: View {
    let model: TwinsModel
    @FocusState private var focused: Bool
    /// 卡片里小标签那一行的宽度：按 20 pt 取整，拖窗口大小时不用每一点都重算。
    @State private var room: CGFloat = 360
    @Environment(\.reduceMotion) private var reduceMotion
    private static let top = "twins.top"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    Color.clear.frame(height: 0).id(Self.top)
                    ForEach(Array(model.entries.enumerated()), id: \.element.id) { i, e in
                        switch e {
                        case .group(let g): TwinCardHost(model: model, group: g, rank: i + 1, room: room).transition(cardTransition)
                        case .pending(let p): PendingTwinCard(twin: p).transition(.opacity)
                        }
                    }
                }
                .padding(.horizontal, 26)
                .padding(.top, 4)
            }
            // 用边距而不是 padding：方向键走到下面时，停着的那一行会避开底部渐隐的那一段
            .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
            .scrollIndicators(.hidden)
            // 减掉卡片里别的东西：左右边距、缩略图、右边的数字、圈和箭头
            .onGeometryChange(for: CGFloat.self) { ((($0.size.width - 390) / 20).rounded(.down)) * 20 } action: { room = $0 }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onChange(of: focused) { _, on in model.focus.active = on }
            .onKeyPress(.downArrow) { step(1, proxy); return .handled }
            .onKeyPress(.upArrow) { step(-1, proxy); return .handled }
            .onKeyPress(.rightArrow) { fold(true); return .handled }
            .onKeyPress(.leftArrow) { fold(false); return .handled }
            .onKeyOnce(.space) { preview(); return .handled }
            .onKeyOnce(.return) { toggle(); return .handled }
            .onKeyOnce(KeyEquivalent("k")) {
                guard let f = model.focused, let m = f.member else { return .ignored }
                model.keep(m, in: f.group)
                return .handled
            }
            .onDeleteKey(.command) { toggle() }
            .onChange(of: model.resetTick) { proxy.scrollTo(Self.top, anchor: .top) }
            .clearOfDock()
            .accessibilityLabel("重影文件，\(model.groupCount.formatted()) 组")
        }
        .onAppear { focused = true }
        .onDisappear { model.focus.active = false }
    }

    /// 从上面光球的方向滑下来；移走时向右滑出再收起。
    private var cardTransition: ShiftTransition {
        .shift(from: CGSize(width: 0, height: -34), to: CGSize(width: 12, height: 0), fromScale: 0.94)
    }

    private func step(_ d: Int, _ proxy: ScrollViewProxy) {
        guard let id = model.move(d) else { return }
        withAnimation(.hitShort) { proxy.scrollTo(id) }
    }

    private func fold(_ open: Bool) {
        guard let f = model.focused else { return }
        if !open { model.focus.member = nil }
        model.setExpanded(f.group.id, open)
    }

    private func preview() {
        guard let f = model.focused else { return }
        let paths = f.group.members.map(\.path)
        QuickLook.shared.toggle(paths, at: paths.firstIndex(of: f.member?.path ?? f.group.keeper) ?? 0)
    }

    private func toggle() {
        guard let f = model.focused else { return }
        if let m = f.member { model.toggle(m, in: f.group, reduceMotion: reduceMotion) } else { model.toggle(group: f.group, reduceMotion: reduceMotion) }
    }
}

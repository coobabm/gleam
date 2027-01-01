import SwiftUI

// 「应用与残留」页面：上面是分栏、搜索、排序，左边应用列表，右边明细。
// 键盘：⌘F 搜索，↑↓ 选应用，→ 或 Tab 进明细，空格勾选残留，⌘⌫ 卸载…，⌘⇧R 只重置数据…。

struct AppsView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        AppsPage(model: tools.model(AppsModel.self) { AppsModel(tools: tools) })
    }
}

private struct AppsPage: View {
    @Bindable var model: AppsModel
    @Environment(ToolsModel.self) private var tools
    @Environment(\.reduceMotion) private var reduceMotion
    @FocusState private var focus: AppsFocus?
    /// 明细里键盘停在哪一行。
    @State private var rowFocus: String?

    var body: some View {
        ToolScaffold(page: .apps, subtitle: model.tab == .orphans ? "应用已经不在了，数据还留着" : nil,
                     rescan: model.tab == .orphans ? model.orphans.state == .ready : model.load == .ready) {
            stat
        } content: {
            VStack(spacing: 14) {
                toolbar.padding(.horizontal, 30)
                ZStack {
                    switch model.tab {
                    case .installed: installed.transition(.opacity)
                    case .orphans: OrphansView(model: model.orphans).transition(.opacity)
                    }
                }
                .pane()
            }
        }
        .overlay {
            if let d = model.uninstall.dissolve { AppDissolve(request: d).id(d.id) }
        }
        .onAppear {
            model.uninstall.reduceMotion = reduceMotion
            model.appear()
            focus = .list
        }
        .onChange(of: reduceMotion) { _, on in model.uninstall.reduceMotion = on }
        .onChange(of: model.selected?.id) { rowFocus = nil }
    }

    // MARK: 标题右边

    @ViewBuilder
    private var stat: some View {
        if model.tab == .orphans {
            if model.orphans.state == .ready, !model.orphans.groups.isEmpty {
                ToolStat(bytes: model.orphans.totalBytes, caption: "\(model.orphans.groups.count) 个应用留下的")
                    .transition(.opacity)
            }
        } else if model.load == .ready {
            AppsTotal(model: model).transition(.opacity)
        }
    }

    // MARK: 工具条

    private var toolbar: some View {
        HStack(spacing: 12) {
            GlassSegments(items: [(AppsModel.Tab.installed, "已安装"), (.orphans, "无主残留")], selection: $model.tab,
                          tint: model.tab == .orphans ? Palette.orphans.glow : Palette.apps.glow, label: "分栏")
            Spacer(minLength: 0)
            if model.tab == .installed {
                SearchField(text: $model.search, focus: $focus) { focus = .list }
                    .frame(maxWidth: 240)
                GlassSegments(items: AppsModel.Sort.allCases.map { ($0, $0.title) }, selection: $model.sort,
                              tint: Palette.apps.glow, label: "排序")
            }
        }
        .disabled(model.uninstall.busy)
        .background {
            // ⌘F：不占位置的按钮
            Button("") { if model.tab != .installed { model.tab = .installed }; focus = .search }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    // MARK: 已安装

    @ViewBuilder
    private var installed: some View {
        if model.load != .ready {
            Late { ToolProgressState(palette: .apps, progress: nil, title: "正在清点应用…", onStop: { model.stop() }) }
        } else if model.entries.isEmpty {
            ToolEmptyState(palette: .apps, title: "没有可以卸载的应用", detail: "macOS 自带的应用不在这里。",
                           actionTitle: "重新扫描", action: { model.reload(remeasure: true) }, symbol: "app.dashed")
        } else {
            WithEntrance { entrance in
                HStack(spacing: 16) {
                    VStack(spacing: 8) {
                        AppsPickBar(model: model)
                        NextFrame { list(entrance) }.pane()
                    }
                    .pane().frame(width: 322)
                    // 明细晚一点点再建，不和第一屏的行挤在同一帧
                    Staged(delay: 0.09) { detail.pane() }.pane()
                }
            }
            .padding(.leading, 22)
            .padding(.trailing, 26)
        }
    }

    private func list(_ entrance: Entrance) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(model.sections) { s in
                        AppSectionHeader(section: s)
                        ForEach(s.entries) { e in
                            // 第一节的前 12 行轮到了才建，自己滑进来：一次全建好的话，出结果那一帧特别长
                            let order = model.sections.first?.id == s.id ? s.entries.firstIndex { $0 === e } ?? 99 : 99
                            let delay = entrance.delay(order, limit: 12, step: 0.028)
                            let listFocused = focus == .list
                            Staged(delay: delay, height: AppRow.height) {
                                AppRow(entry: e,
                                       selected: model.selected === e, listFocused: listFocused, tint: Palette.apps.glow,
                                       ticked: model.isTicked(e), tickable: model.canTick(e), tick: { model.tick(e) },
                                       select: { focus = .list; model.select(e) }, quit: { model.quit(e) },
                                       reveal: { model.reveal(e.id) })
                                    .modifier(SlideIn(animated: delay != nil, from: -16))
                            }
                            .id(e.id)
                            .transition(.shift(outX: -14))
                        }
                    }
                    if model.sections.isEmpty {
                        Text("没有找到“\(model.search)”").font(.rounded(12.5)).foregroundStyle(ToolInk.secondary)
                            .frame(maxWidth: .infinity).padding(.top, 60)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 6)
            }
            // 用边距而不是 padding：滚到某一行时会避开底部渐隐的那一段
            .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .list)
            .onKeyPress(.downArrow) { step(1, proxy) }
            .onKeyPress(.upArrow) { step(-1, proxy) }
            .onKeyPress(.rightArrow) { enterDetail() }
            .onKeyPress(.tab) { enterDetail() }
            .onKeyOnce(.space) { if let e = model.selected { model.tick(e) }; return .handled }
            .onCommandKey("a") { model.tickAll() }
            .clearOfDock(top: 9)
            .accessibilityLabel("已安装的应用")
            // 列表比页面晚出来：它自己接键盘，除非已经在搜索框里
            .onAppear { if focus == nil { focus = .list } }
            .onChange(of: model.selected?.id) { _, id in
                // 从别处选中的（自动演示、访达里移走之后）：滚到看得见的地方
                if let id { withAnimation(.hitShort) { proxy.scrollTo(id) } }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        ZStack {
            if let e = model.selected {
                AppDetailPanel(model: model, entry: e, focus: $focus, rowFocus: $rowFocus)
                    .id(e.id)
                    .transition(.shift(x: 24))
            } else {
                AppsHint(farewell: model.farewell, kept: model.farewellKept)
                    .transition(.opacity)
            }
        }
    }

    private func step(_ d: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        if let e = model.moveSelection(d) { withAnimation(.hitShort) { proxy.scrollTo(e.id) } }
        return .handled
    }

    private func enterDetail() -> KeyPress.Result {
        guard let e = model.selected else { return .ignored }
        rowFocus = model.rows(e, resetting: model.resetting).first?.1.first?.id
        focus = .detail
        return .handled
    }
}

enum AppsFocus: Hashable { case search, list, detail }

/// 标题右边的大数字：单独成一个视图，大小一个个到的时候只重画它。
private struct AppsTotal: View {
    let model: AppsModel

    var body: some View {
        let sum = model.entries.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        ToolStat(bytes: sum, caption: "\(model.entries.count) 个应用" + (model.measuring ? "，正在量" : model.entries.contains { $0.hidden > 0 } ? "，有的看不到大小" : "，连同数据"))
    }
}

private struct AppSectionHeader: View {
    let section: AppSection

    var body: some View {
        HStack(spacing: 6) {
            Text(section.title).font(.rounded(11.5, .semibold)).foregroundStyle(.dim(0.82))
            Text("\(section.entries.count)").font(.rounded(11, .medium)).foregroundStyle(ToolInk.secondary)
            Spacer()
            if section.id == "stale" {
                Text(Bytes.format(section.entries.reduce(0) { $0 + ($1.totalBytes ?? 0) }))
                    .font(.rounded(11, .medium)).monospacedDigit().foregroundStyle(ToolInk.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, section.id == "rest" ? 12 : 2)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// 列表上面：全选，和「卸载勾着的」。
private struct AppsPickBar: View {
    let model: AppsModel

    var body: some View {
        let picked = model.tickedApps
        let size = picked.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        HStack(spacing: 8) {
            SelectAllButton(check: model.tickCheck, tint: Palette.apps.glow, help: "勾上列出来的应用（⌘A）。正在运行的、要管理员权限的不会勾") { model.tickAll() }
            Spacer(minLength: 4)
            if picked.isEmpty {
                Text("勾上几个，可以一起卸载").font(.rounded(11.5)).foregroundStyle(ToolInk.secondary).lineLimit(1)
            } else {
                Button { model.uninstall.start(picked) } label: {
                    Label(model.uninstall.batch.isEmpty || model.uninstall.stage != .checking ? "卸载 \(picked.count) 个 · \(Bytes.format(size))…" : "正在核对…", systemImage: "trash.fill")
                        .monospacedDigit()
                }
                .buttonStyle(QuietButtonStyle(tint: Color(hex: 0xFB7185)))
                .help("先列出每个应用和它的残留给你确认，再移到废纸篓")
            }
        }
        .frame(height: 28)
        .padding(.horizontal, 10)
        .disabled(model.uninstall.busy)
    }
}

/// 列表里的一个应用。
private struct AppRow: View {
    let entry: ListedApp
    var selected: Bool
    var listFocused: Bool
    var tint: Color
    var ticked: Bool
    var tickable: Bool
    var tick: () -> Void
    var select: () -> Void
    var quit: () -> Void
    var reveal: () -> Void
    static let height: CGFloat = 50
    @State private var hover = false

    var body: some View {
        let app = entry.app
        HStack(spacing: 11) {
            Button(action: tick) {
                CheckCircle(state: ticked ? .on : .off, tint: tint, size: 18)
                    .opacity(tickable ? 1 : 0.3)
                    .frame(width: 30, height: Self.height).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -6)
            .help(tickable ? "勾上，和别的一起卸载" : entry.running ? "正在运行，先退出它才能勾" : "不能在这里勾，点开看原因")
            Group {
                if entry.gone {
                    Image(systemName: "app.dashed").font(.system(size: 25, weight: .light)).foregroundStyle(.dim(0.5)).frame(width: 34, height: 34)
                } else {
                    AppIconImage(path: entry.id, side: 34)
                }
            }
                .overlay(alignment: .bottomTrailing) {
                    if app.isStale(), !entry.gone {
                        BreathingGlyph(kind: .moon, color: NSColor(srgbRed: 0.99, green: 0.90, blue: 0.54, alpha: 1), side: 17, period: 3.6)
                            .offset(x: 6, y: 5)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.rounded(13, .semibold)).foregroundStyle(.white).lineLimit(1)
                HStack(spacing: 5) {
                    if entry.running {
                        BreathingGlyph(kind: .dot, color: NSColor(srgbRed: 0.2, green: 0.83, blue: 0.6, alpha: 1), side: 11, period: 2.4)
                        Text("正在运行").foregroundStyle(Color(hex: 0x6EE7B7))
                    } else {
                        Text(entry.gone ? "已经移走，只剩数据" : Self.opened(app)).foregroundStyle(ToolInk.secondary)
                    }
                }
                .font(.rounded(11)).lineLimit(1)
            }
            Spacer(minLength: 4)
            if entry.running {
                Button(action: quit) {
                    Text(entry.quitting ? "正在退出…" : "退出").font(.rounded(11, .medium)).foregroundStyle(.dim(0.9))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(.white.opacity(0.13)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(entry.quitting)
                .accessibilityLabel("退出 \(app.name)")
            } else {
                if !app.movable, !entry.gone {
                    Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(ToolInk.secondary)
                        .help("需要管理员权限")
                }
                Text(entry.totalText ?? "…")
                    .font(.rounded(12, .semibold)).monospacedDigit()
                    .foregroundStyle(.dim(entry.bundleBytes == nil ? 0.55 : 0.85))
            }
        }
        .opacity(entry.running && !selected ? 0.72 : 1)
        .padding(.leading, 10).padding(.trailing, 12)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(selected ? tint.opacity(0.28) : .white.opacity(hover ? 0.08 : 0)).allowsHitTesting(false))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(listFocused ? 0.75 : 0.25), lineWidth: listFocused ? 1.5 : 1).allowsHitTesting(false)
            }
        }
        .slab(Self.height)
        .contentShape(Rectangle())
        .geometryGroup()
        .onTapGesture(perform: select)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("在访达中显示", action: reveal)
            Button("拷贝 bundle id") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(app.bundleID, forType: .string)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, select)
        .accessibilityValue(ticked ? "已勾选" : "")
        .accessibilityActions {
            if entry.running { Button("退出", action: quit) }
            if tickable { Button(ticked ? "去掉勾" : "勾上", action: tick) }
        }
    }

    static func opened(_ a: InstalledApp) -> String {
        a.lastUsed == nil ? RelativeDate.text(a.modified, kind: .modified) : RelativeDate.text(a.lastUsed, kind: .opened)
    }

    /// 「Foo，2.1 GB，上次打开 3 个月前，正在运行」
    private var spoken: String {
        [entry.app.name, entry.totalText, entry.gone ? "已经移走，只剩数据" : Self.opened(entry.app),
         entry.running ? "正在运行" : nil, entry.app.movable || entry.gone ? nil : "需要管理员权限，不能在这里卸载"]
            .compactMap { $0 }.joined(separator: "，")
    }
}

/// 还没选中应用时右边的说明，或者刚卸载完的一句话。
private struct AppsHint: View {
    var farewell: String?
    var kept: Bool
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: farewell == nil ? "hand.point.left.fill" : kept ? "archivebox.fill" : "checkmark.seal.fill")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(farewell == nil || kept ? Palette.apps.accent.opacity(0.75) : Color(hex: 0x6EE7B7))
                .contentTransition(.symbolEffect(.replace))
            Text(farewell ?? "选一个应用，看看它在电脑里留下了什么")
                .font(.rounded(14, .medium)).foregroundStyle(.dim(0.85))
                .multilineTextAlignment(.center)
            Text(farewell == nil ? "缓存、设置、容器、启动项都会列出来，带走哪些由你定。"
                 : kept ? "一个月没有动过之后，会出现在“无主残留”里。"
                 // ⌘Z 只管最近的一批：之后又移走了别的，就只剩移走记录这一条路
                 : tools.undo.last?.page == .apps ? "都在废纸篓里。按 ⌘Z 撤销，或者在“移走记录”里放回。" : "都在废纸篓里，可以在“移走记录”里放回。")
                .font(.rounded(12)).foregroundStyle(ToolInk.secondary)
                .multilineTextAlignment(.center)
            if farewell != nil, !kept {
                Button("移走记录…") {
                    Sound.play(.click, volume: 0.5)
                    tools.showHistory = true
                }
                .buttonStyle(GhostButtonStyle())
            }
        }
        .frame(maxWidth: 340)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - 小部件

/// 玻璃分段控件：选中的底块在各段之间滑动，起步最快。
struct GlassSegments<Value: Hashable>: View {
    var items: [(value: Value, title: String)]
    @Binding var selection: Value
    var tint: Color
    var label: String
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { it in
                let on = it.value == selection
                Text(it.title)
                    .font(.rounded(12.5, on ? .semibold : .medium))
                    .foregroundStyle(.dim(on ? 1 : 0.72))
                    .padding(.horizontal, 13).padding(.vertical, 6)
                    .background {
                        if on {
                            Capsule().fill(tint.opacity(0.42))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1))
                                .slidingMark("seg", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                    .onTapGesture {
                        guard !on else { return }
                        Sound.play(.click, volume: 0.5)
                        withAnimation(.hitShort) { selection = it.value }
                    }
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selection = it.value }
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.22)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// 搜索框。Esc 清空并回到列表，↓ 或回车直接到列表。
private struct SearchField: View {
    @Binding var text: String
    var focus: FocusState<AppsFocus?>.Binding
    var done: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(ToolInk.secondary)
            TextField("", text: $text)
                .textFieldStyle(.plain)
                // 系统的占位文字太暗，自己画一个
                .overlay(alignment: .leading) {
                    if text.isEmpty {
                        Text("搜索应用").foregroundStyle(ToolInk.secondary).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .font(.rounded(12.5))
                .foregroundStyle(.white)
                .focused(focus, equals: .search)
                .onSubmit(done)
                .onKeyPress(.downArrow) { done(); return .handled }
                .onExitCommand { text = ""; done() }
                .accessibilityLabel("搜索应用")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(ToolInk.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 6.5)
        .background(Capsule().fill(.black.opacity(0.22)))
        .overlay(Capsule().strokeBorder(.white.opacity(focus.wrappedValue == .search ? 0.6 : 0.1),
                                        lineWidth: focus.wrappedValue == .search ? 1.5 : 1))
        .contentShape(Capsule())
        .onTapGesture { focus.wrappedValue = .search }
    }
}

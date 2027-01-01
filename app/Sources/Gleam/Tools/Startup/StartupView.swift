import SwiftUI

// 「开机自启」页面。
// 键盘：↑↓ 选择，空格拨开关（先问一声，回车确认、Esc 取消），⌘⌫ 移走失效项。

struct StartupView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        StartupPage(model: tools.model(StartupModel.self) { StartupModel(tools: tools) })
    }
}

private struct StartupPage: View {
    let model: StartupModel
    @Environment(ToolsModel.self) private var tools
    @State private var focus: String?
    @FocusState private var listFocused: Bool
    private let tint = Palette.startup.glow

    var body: some View {
        ToolScaffold(page: .startup, rescan: model.load == .ready) {
            if model.load == .ready, !model.sections.isEmpty { stat }
        } content: {
            if model.load != .ready {
                Late { ToolProgressState(palette: .startup, progress: nil, title: "正在看登录时会启动什么…") }
            } else if model.sections.isEmpty, model.disabledByUs.isEmpty, !model.unreadable {
                ToolEmptyState(palette: .startup, title: "没有自己启动的后台程序",
                               detail: "登录时打开的应用和其他后台项目，在系统设置里管理。",
                               actionTitle: "打开登录项设置", action: { model.openLoginItemsSettings() }, symbol: "checkmark")
            } else {
                WithEntrance { list($0) }
            }
        }
        .onAppear { model.appear() }
        .onDisappear { model.cancelAsk() }
    }

    private var stat: some View {
        let mine = model.sections.filter { $0.scope == .user || $0.scope == .everyone }.flatMap(\.entries).filter { !$0.item.label.isEmpty }
        let on = mine.filter(\.on).count
        return VStack(alignment: .trailing, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(on)").font(.rounded(30, .bold)).monospacedDigit().contentTransition(.numericText())
                Text("/ \(mine.count)").font(.rounded(14, .semibold)).opacity(0.72)
            }
            .foregroundStyle(.white)
            .gpuText()
            .animation(.hitShort, value: on)
            Text("项开着").font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(mine.count.formatted()) 项里开着 \(on.formatted()) 项")
        .accessibilityAddTraits(.isStaticText)
    }

    private func list(_ entrance: Entrance) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if model.unreadable { unreadableCard }
                    if !model.disabledByUs.isEmpty {
                        ours.transition(.shift(y: -10))
                    }
                    ForEach(model.sections) { s in
                        header(s)
                        ForEach(s.entries) { e in
                            // 第一屏的行轮到了才建，依次滑进来：一次全建好要六十毫秒，换页会顿一下
                            let delay = entrance.delay(model.entries.firstIndex { $0 === e } ?? 99, limit: 14, step: 0.03)
                            let focused = listFocused && focus == e.id
                            Staged(delay: delay, height: StartupRow.height(e)) {
                                StartupRow(entry: e, asking: model.ask?.id == e.id ? model.ask : nil,
                                           focused: focused, tint: tint,
                                           toggle: { focus = e.id; model.request(e) }, confirm: { model.confirmAsk() },
                                           cancel: { model.cancelAsk() }, remove: { model.remove(e) }, reveal: { model.reveal($0) })
                                    .modifier(SlideIn(animated: delay != nil))
                            }
                            .id(e.id)
                            .transition(.shift(outX: 16))
                        }
                    }
                    if model.sections.isEmpty {
                        Text("没有第三方的启动项。").font(.rounded(13)).foregroundStyle(ToolInk.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    settingsCard
                }
                .padding(.horizontal, 30)
                .padding(.top, 2)
            }
            .contentMargins(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset, for: .scrollContent)
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(.downArrow) { move(1, proxy) }
            .onKeyPress(.upArrow) { move(-1, proxy) }
            .onKeyOnce(.space) {
                guard let e = focus.flatMap(model.entry) else { return .ignored }
                model.request(e)
                return .handled
            }
            .clearOfDock()
            .accessibilityLabel("启动项")
        }
        // 列表比页面晚出来：它自己接键盘。在页面出现时接的话，那时还没有它
        .onAppear { listFocused = true }
        .onDeleteKey(.command) { if let e = focus.flatMap(model.entry) { model.remove(e) } }
    }

    private func header(_ s: StartupSection) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(s.title).font(.rounded(13, .semibold)).foregroundStyle(.dim(0.9))
            Text("\(s.entries.count)").font(.rounded(12, .medium)).foregroundStyle(ToolInk.secondary)
            Text(s.detail).font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
            Spacer()
        }
        .padding(.top, 10).padding(.leading, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var ours: some View {
        HStack(spacing: 13) {
            Image(systemName: "moon.zzz.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("Gleam 停用过的").font(.rounded(13, .semibold)).foregroundStyle(.white)
                Text(model.disabledByUs.map(\.title).joined(separator: "、")).font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            SmallButton(title: model.restoringAll ? "正在恢复…" : "全部恢复", symbol: "arrow.uturn.backward", tint: Color(hex: 0x65A30D)) { model.restoreAll() }
                .disabled(model.restoringAll)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .glassPanel(cornerRadius: 14, highlight: tint.opacity(0.4))
        .accessibilityElement(children: .contain)
    }

    private var unreadableCard: some View {
        HStack(spacing: 13) {
            Image(systemName: "eye.trianglebadge.exclamationmark.fill").font(.system(size: 18)).foregroundStyle(ToolInk.amber).frame(width: 34)
            Text("这个版本的系统给出的启动记录 Gleam 认不出来，所以这一页只能看。要改请到系统设置。")
                .font(.rounded(12)).foregroundStyle(.dim(0.88)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .glassPanel(cornerRadius: 14, highlight: ToolInk.amber.opacity(0.4))
    }

    private var settingsCard: some View {
        HStack(spacing: 13) {
            Image(systemName: "gearshape.2.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(.dim(0.8)).frame(width: 34)
            Text("登录时打开的应用和其他后台项目，在系统设置里管理。那里关掉的项，在这里打开也不会启动。")
                .font(.rounded(12)).foregroundStyle(.dim(0.85)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            SmallButton(title: "打开登录项设置") { model.openLoginItemsSettings() }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .glassPanel(cornerRadius: 14)
        .padding(.top, 14)
    }

    private func move(_ d: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        let ids = model.entries.map(\.id)
        guard !ids.isEmpty else { return .handled }
        let i = focus.flatMap { ids.firstIndex(of: $0) } ?? (d > 0 ? -1 : ids.count)
        let n = max(0, min(ids.count - 1, i + d))
        if n != i { Sound.tick() }
        focus = ids[n]
        withAnimation(.hitShort) { proxy.scrollTo(ids[n]) }
        return .handled
    }
}

import SwiftUI

// 右边的明细：图标、版本、签名者、「应用本体 / 数据」比例，横幅，按钮，按类别分组的残留。
// 按钮放在上面：底部是撤销提示和移走篮出现的地方。

struct AppDetailPanel: View {
    static let iconSide: CGFloat = 64

    let model: AppsModel
    let entry: ListedApp
    var focus: FocusState<AppsFocus?>.Binding
    @Binding var rowFocus: String?
    private let tint = Palette.apps.glow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AppDetailHeader(model: model, entry: entry)
            AppShare(entry: entry, tint: tint)
            if entry.hidden > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(ToolInk.amber).accessibilityHidden(true)
                    Text("没有完全磁盘访问权限，有 \(entry.hidden.formatted()) 项看不到大小。").font(.rounded(12)).foregroundStyle(.dim(0.85))
                    Spacer(minLength: 6)
                    SmallButton(title: "允许访问…") { model.openFullDiskAccessSettings() }
                }
                .transition(.opacity)
            }
            if let b = entry.banner {
                AppBannerView(model: model, entry: entry, banner: b)
                    .transition(.shift(y: -8))
            }
            AppActions(model: model, entry: entry, tint: tint)
            leftovers
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .glassPanel(cornerRadius: 20)
        .padding(.bottom, 22)
    }

    private var leftovers: some View {
        let resetting = model.resetting
        let groups = model.rows(entry, resetting: resetting, focus: focus.wrappedValue == .detail ? rowFocus : nil)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if entry.data == nil {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在找它留下的数据…").font(.rounded(12.5)).foregroundStyle(ToolInk.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 40)
                    } else if groups.isEmpty, resetting || entry.data?.readonly.isEmpty ?? true {
                        Text(resetting ? "没有可以重置的数据。" : "它没有在“资源库”里留下东西。")
                            .font(.rounded(12.5)).foregroundStyle(ToolInk.secondary)
                            .frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    ForEach(groups, id: \.0) { c, rows in
                        LeftoverGroup(category: c, rows: rows, tint: tint, folded: model.uninstall.folded,
                                      toggle: { rowFocus = $0.id; model.toggle($0.id, in: entry) }, reveal: { model.reveal($0.id) })
                    }
                    if !resetting, let ro = entry.data?.readonly, !ro.isEmpty { ReadonlyGroup(items: ro) { model.reveal($0) } }
                }
            }
            .contentMargins(.bottom, 74, for: .scrollContent)
            .scrollIndicators(.never)
            .focusable()
            .focusEffectDisabled()
            .focused(focus, equals: .detail)
            .onKeyPress(.downArrow) { step(1, groups, proxy) }
            .onKeyPress(.upArrow) { step(-1, groups, proxy) }
            .onKeyOnce(.space) {
                guard let p = rowFocus else { return .ignored }
                model.toggle(p, in: entry)
                return .handled
            }
            .onKeyPress(.leftArrow) { focus.wrappedValue = .list; return .handled }
            .onKeyPress(.escape) {
                if model.resetting { withAnimation(.hit) { model.resetting = false } } else { focus.wrappedValue = .list }
                return .handled
            }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.86),
                                         .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            .accessibilityLabel(resetting ? "可以重置的数据" : "\(entry.app.name) 留下的数据")
        }
    }

    private func step(_ d: Int, _ groups: [(LeftoverCategory, [LeftoverRowModel])], _ proxy: ScrollViewProxy) -> KeyPress.Result {
        let ids = groups.flatMap { $0.1.map(\.id) }
        guard !ids.isEmpty else { return .handled }
        let i = rowFocus.flatMap { ids.firstIndex(of: $0) } ?? (d > 0 ? -1 : ids.count)
        let n = max(0, min(ids.count - 1, i + d))
        if n != i { Sound.tick() }
        rowFocus = ids[n]
        withAnimation(.hitShort) { proxy.scrollTo(ids[n]) }
        return .handled
    }
}

private struct AppDetailHeader: View {
    let model: AppsModel
    let entry: ListedApp
    @Environment(\.reduceMotion) private var reduceMotion
    /// 转过的角度；model.uninstall.spin 每加 1 转一圈。
    @State private var angle = 0.0

    var body: some View {
        let app = entry.app
        HStack(spacing: 15) {
            AppIconImage(path: entry.id, side: AppDetailPanel.iconSide)
                .rotationEffect(.degrees(angle))
                .opacity(entry.iconGone || entry.gone ? 0 : 1)
                .overlay { if entry.gone { Image(systemName: "app.dashed").font(.system(size: 44, weight: .ultraLight)).foregroundStyle(.dim(0.5)) } }
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear { model.uninstall.iconFrame = geo.frame(in: .named(ToolHost.space)) }
                        .onChange(of: geo.frame(in: .named(ToolHost.space))) { _, f in model.uninstall.iconFrame = f }
                })
                .onChange(of: model.uninstall.spin) {
                    guard model.uninstall.target === entry, !reduceMotion else { return }
                    withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.45)) { angle += 360 }
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(app.name).font(.rounded(20, .bold)).foregroundStyle(.white).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                // 窄的时候先去掉签名，再去掉版本：「上次打开」最有用，留到最后
                ViewThatFits(in: .horizontal) {
                    ForEach(factLines, id: \.self) { Text($0).lineLimit(1) }
                }
                .font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
                .help(factLines.first ?? "")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(factLines.first ?? "")
                .accessibilityAddTraits(.isStaticText)
                HStack(spacing: 6) {
                    if let s = app.source { chip(s.title, "bag.fill") }
                    if app.isStale() { chip(RelativeDate.text(app.lastUsed, kind: .opened), "moon.fill") }
                    if !app.movable && !entry.gone { chip("需要管理员权限", "lock.fill") }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 0) {
                BytesText(bytes: Double(entry.totalBytes ?? 0), size: 26)
                    .foregroundStyle(.white)
                    .gpuText()
                    .animation(.hit, value: entry.totalBytes)
                Text(entry.hidden > 0 ? "至少" : "一共").font(.rounded(11)).foregroundStyle(ToolInk.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.hidden > 0 ? entry.totalText ?? "" : "一共 \(Bytes.format(entry.totalBytes ?? 0))")
        }
    }

    /// 同一行的几种写法，从全到短。
    private var factLines: [String] {
        let version = entry.app.version.isEmpty ? nil : "版本 \(entry.app.version)"
        let sign: String? = switch entry.signing?.state {
        case .signed: entry.signing?.signer ?? "已签名"
        case .adhoc: "没有开发者签名"
        case .unsigned: "未签名"
        default: nil
        }
        // 很久没打开的已经写在下面的小标签里了
        let used = entry.app.isStale() ? nil : entry.app.lastUsed == nil ? "没有打开记录" : RelativeDate.text(entry.app.lastUsed, kind: .opened)
        var out: [String] = []
        for parts in [[version, sign, used], [version, used], [used ?? version]] {
            let s = parts.compactMap { $0 }.joined(separator: " · ")
            if !s.isEmpty, out.last != s { out.append(s) }
        }
        return out
    }

    private func chip(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.rounded(10.5, .medium))
            .foregroundStyle(.dim(0.85))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(0.1)))
    }
}

/// 「应用本体 / 数据」比例胶囊。
private struct AppShare: View {
    let entry: ListedApp
    var tint: Color

    var body: some View {
        let body = Double(entry.bodyBytes ?? 0), data = Double(entry.dataBytes)
        let part = body + data > 0 ? body / (body + data) : 1
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let w = geo.size.width
                let left = min(w, max(part > 0 ? 8 : 0, w * part))
                HStack(spacing: left >= w - 1 || left <= 0 ? 0 : 3) {
                    Capsule().fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                        .frame(width: data > 0 ? min(left, w - 11) : left)
                    Capsule().fill(LinearGradient(colors: [Color(hex: 0xE879F9).opacity(0.85), Color(hex: 0xC026D3).opacity(0.75)],
                                                  startPoint: .leading, endPoint: .trailing))
                }
            }
            .frame(height: 8)
            HStack(spacing: 14) {
                legend(tint, "应用本体", Int64(body))
                legend(Color(hex: 0xE879F9), entry.hidden > 0 ? "数据至少" : "数据", Int64(data))
                Spacer()
            }
        }
        .animation(.hit, value: part)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("应用本体 \(Bytes.format(Int64(body)))，数据\(entry.hidden > 0 ? "至少" : "") \(Bytes.format(Int64(data)))")
    }

    private func legend(_ c: Color, _ t: String, _ b: Int64) -> some View {
        HStack(spacing: 6) {
            Circle().fill(c).frame(width: 7, height: 7)
            Text(t).foregroundStyle(ToolInk.secondary)
            Text(Bytes.format(b)).foregroundStyle(.dim(0.9)).monospacedDigit()
        }
        .font(.rounded(11, .medium))
    }
}

/// 两个按钮，和「会移走多少」。
private struct AppActions: View {
    let model: AppsModel
    let entry: ListedApp
    var tint: Color

    var body: some View {
        // 窗口窄时放不下一行：按钮一行，说明另起一行，不把字挤成两截
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { buttons; Spacer(minLength: 4); note }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) { buttons }
                note
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDeleteKey(.command, enabled: !model.resetting) { model.uninstall.start(entry) }
        .background {
            Button("") { enterReset() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(entry.running || entry.data?.items.isEmpty ?? true || entry.gone)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        let flow = model.uninstall
        let blocked = entry.blocker != nil && !entry.gone
        if model.resetting {
            Button { flow.startReset(entry) } label: { Label("重置…", systemImage: "arrow.counterclockwise") }
                .buttonStyle(GlowButtonStyle(tint: Color(hex: 0xC026D3), large: false))
                .disabled(flow.busy || entry.resetChecked.isEmpty || entry.running)
                .modifier(Shake(trigger: flow.shake))
                .accessibilityHint("应用本身保留，先列出要移走的数据给你确认")
            Button("返回") { Sound.play(.click, volume: 0.5); withAnimation(.hit) { model.resetting = false } }
                .buttonStyle(GhostButtonStyle())
        } else {
            Button { flow.start(entry) } label: { Label(entry.gone ? "清理数据…" : "卸载…", systemImage: "trash.fill") }
                .buttonStyle(GlowButtonStyle(tint: tint, large: false))
                .disabled(flow.busy || blocked || (entry.gone && entry.checked.isEmpty))
                .modifier(Shake(trigger: flow.shake))
                .help("先列出全部要移走的东西给你确认（⌘⌫）")
                .accessibilityHint(blocked ? entry.blocker?.reason ?? "" : "先列出全部要移走的东西给你确认")
            if !entry.gone {
                Button("只重置数据…") { enterReset() }
                    .buttonStyle(GhostButtonStyle())
                    .disabled(flow.busy || entry.running || entry.data?.items.isEmpty ?? true)
                    .help(entry.running ? "请先退出 \(entry.app.name)" : "清掉设置和缓存，应用本身保留（⌘⇧R）")
            }
        }
    }

    @ViewBuilder
    private var note: some View {
        if entry.running {
            HStack(spacing: 9) {
                BreathingGlyph(kind: .dot, color: NSColor(srgbRed: 0.2, green: 0.83, blue: 0.6, alpha: 1), side: 11, period: 2.4)
                Text("正在运行").font(.rounded(11.5, .medium)).foregroundStyle(Color(hex: 0x6EE7B7))
                SmallButton(title: entry.quitting ? "正在退出…" : "先退出它") { model.quit(entry) }
                    .disabled(entry.quitting)
                    .accessibilityHint("退出之后才能卸载或重置")
            }
            .transition(.opacity)
        } else {
            Text(summary)
                .font(.rounded(11.5, .medium)).monospacedDigit()
                .foregroundStyle(ToolInk.secondary)
                .contentTransition(.numericText())
                .gpuText(margin: 4)
                .animation(.hitShort, value: summary)
                .transition(.opacity)
        }
    }

    private func enterReset() {
        guard !model.resetting, !model.uninstall.busy else { return }
        Sound.play(.click, volume: 0.6)
        withAnimation(.hit) { model.resetting = true }
    }

    private var summary: String {
        if entry.blocker != nil, !entry.gone, !model.resetting { return "" }
        let picked = model.resetting ? entry.resetChecked : entry.checked
        let items = (entry.data?.items ?? []).filter { picked.contains($0.path) && !(model.resetting && $0.kind == "launch_agent") }
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes } + (model.resetting || entry.gone ? 0 : entry.bodyBytes ?? 0)
        let n = items.count + (model.resetting || entry.gone ? 0 : 1)
        return n == 0 ? "还没有勾选" : "移走 \(n.formatted()) 项 · \(items.contains(where: \.sizeHidden) ? "至少 " : "")\(Bytes.format(bytes))"
    }
}

/// 被拒绝时左右晃两下，第一下最快。
struct Shake: ViewModifier {
    var trigger: Int
    @Environment(\.reduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: 0.0, trigger: reduceMotion ? 0 : trigger) { v, x in
            v.offset(x: x)
        } keyframes: { _ in
            CubicKeyframe(-7, duration: 0.05)
            CubicKeyframe(6, duration: 0.08)
            CubicKeyframe(-4, duration: 0.08)
            CubicKeyframe(0, duration: 0.12)
        }
    }
}

// MARK: - 横幅

private struct AppBannerView: View {
    let model: AppsModel
    let entry: ListedApp
    var banner: AppBanner

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: look.symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(look.tint).frame(width: 22)
            Text(look.text).font(.rounded(12)).foregroundStyle(.dim(0.88))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            buttons
        }
        .padding(.horizontal, 13).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(look.tint.opacity(0.13)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(look.tint.opacity(0.4)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(look.text)
        .onAppear { Speak.say(look.text) }
    }

    private var look: (symbol: String, tint: Color, text: String) {
        let name = entry.app.name
        switch banner {
        case .needsAdmin(let watching):
            return ("lock.fill", ToolInk.amber,
                    watching ? "在访达里把 \(name) 拖到废纸篓，系统会让你输入密码。移走之后，这里会接着问要不要清理它的数据。"
                        : "这个应用属于系统管理员，Gleam 不申请管理员权限。在访达里把它拖到废纸篓时，系统会让你输入密码。")
        case .appManagement(let watching):
            return ("hand.raised.fill", ToolInk.amber,
                    watching ? "在访达里把 \(name) 拖到废纸篓。移走之后，这里会接着问要不要清理它的数据。"
                        : "系统的“App 管理”权限挡住了移动，什么都没有动。允许 Gleam 之后再试一次，或者在访达里手动拖。")
        case .gone: return ("checkmark.circle.fill", Color(hex: 0x6EE7B7), "\(name) 已经移走了。要清理它留下的数据吗？")
        case .helperRunning(let why): return ("bolt.fill", ToolInk.amber, "\(why)。")
        case .stillRunning(let who): return ("bolt.fill", ToolInk.amber, "\(who) 还在运行。在它自己的窗口里退出后再试，Gleam 不会强制结束。")
        case .cachedPrefs: return ("info.circle.fill", Color(hex: 0x93C5FD), "设置还留在系统缓存里，注销后重新登录即可完全生效。")
        case .blocked(let why): return ("nosign", ToolInk.amber, why)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch banner {
        case .needsAdmin(let watching), .appManagement(let watching):
            HStack(spacing: 8) {
                if case .appManagement(false) = banner { small("打开系统设置") { model.openAppManagementSettings() } }
                small(watching ? "再显示一次" : "在访达中显示") { model.removeInFinder(entry) }
            }
        case .gone: small("先留着") { model.keepData(entry) }
        case .helperRunning: small(entry.quitting ? "正在退出…" : "先退出它") { model.quit(entry) }
        case .stillRunning: small("再试一次") { model.quit(entry) }
        case .cachedPrefs: small("知道了") { withAnimation(.hit) { entry.banner = nil } }
        case .blocked: EmptyView()
        }
    }

    private func small(_ t: String, _ f: @escaping () -> Void) -> some View { SmallButton(title: t, action: f) }
}

/// 横幅和行里用的小按钮。
struct SmallButton: View {
    var title: String
    var symbol: String?
    var tint: Color?
    var action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.highContrast) private var highContrast

    init(title: String, symbol: String? = nil, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.action = action
    }

    var body: some View {
        let ink = tint.map { TintInk.of($0, high: highContrast) }
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.rounded(12, .semibold))
            .foregroundStyle(ink?.text.color ?? .white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background {
                if let ink {
                    Capsule().fill(ink.fill).shadow(color: (tint ?? .clear).opacity(hover ? 0.7 : 0.3), radius: hover ? 9 : 5, y: 1)
                } else {
                    Capsule().fill(.white.opacity(hover ? 0.24 : 0.16))
                }
            }
            .overlay(Capsule().strokeBorder(.white.opacity(highContrast ? 0.7 : 0.22)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// 系统级的残留：只列出来，不动。
private struct ReadonlyGroup: View {
    var items: [AppLeftovers.Readonly]
    var reveal: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold)).frame(width: 16)
                Text("需要管理员权限，Gleam 不会动").font(.rounded(11.5, .semibold))
                Spacer()
            }
            .foregroundStyle(.dim(0.85))
            .padding(.horizontal, 10).padding(.top, 8)
            .accessibilityAddTraits(.isHeader)
            ForEach(items, id: \.path) { it in
                HStack(spacing: 10) {
                    Text(it.path).font(.rounded(11.5)).foregroundStyle(ToolInk.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button { reveal(it.path) } label: {
                        Image(systemName: "arrow.up.forward.square").font(.system(size: 12)).foregroundStyle(ToolInk.secondary)
                            .frame(width: 22, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("在访达中显示")
                    .accessibilityLabel("在访达中显示 \((it.path as NSString).lastPathComponent)")
                }
                .padding(.leading, 33).padding(.trailing, 8)
            }
        }
        .padding(.bottom, 9)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.black.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(0.07)))
    }
}

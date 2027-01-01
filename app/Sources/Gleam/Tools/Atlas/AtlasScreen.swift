import SwiftUI

// 空间星图这一页。
//   标题区：范围菜单、着色分段、重新扫描；下面一行：后退前进、面包屑、查找；
//   中间：地图（正方形）和清单（300 pt，⌘⌥L 收起）；地图下面是图例。底部的移走篮、撤销提示由 ToolHost 提供。

struct AtlasScreen: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        AtlasContent(model: tools.model(AtlasModel.self) { AtlasModel(tools: tools) })
    }
}

private struct AtlasContent: View {
    let model: AtlasModel
    @Environment(ToolsModel.self) private var tools
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ToolScaffold(page: .atlas, rescan: model.stage == .ready) {
            if model.stage == .ready || model.stage == .scanning { AtlasControls(model: model).transition(.opacity) }
        } content: {
            ZStack {
                switch model.stage {
                case .empty, .failed:
                    AtlasEmpty(model: model).transition(.opacity)
                case .scanning, .ready:
                    AtlasStage(model: model).transition(.opacity)
                }
            }
        }
        .background { AtlasShortcuts(model: model) }
        .background { AtlasScanPump(model: model) }
        .background { AtlasFenceView() }
        .sheet(item: Binding(get: { model.eviction }, set: { if $0 == nil { model.cancelEvict() } })) { r in
            CloudEvictSheet(model: model, request: r)
        }
        .onAppear {
            model.reduceMotion = reduceMotion
            tools.register(model, for: .atlas)
            tools.registerAutopilot(.atlas) { [model] args in await model.autopilot(args) }
            model.sync()
        }
        .onChange(of: reduceMotion) { _, r in model.reduceMotion = r }
        .onChange(of: tools.index.status) { model.sync() }
        .onChange(of: tools.index.revision) { model.sync() }
    }
}

/// 扫描进度每秒来 15 次：单独一个看不见的小视图去听，整页不跟着重算。
private struct AtlasScanPump: View {
    let model: AtlasModel

    var body: some View {
        Color.clear
            .onChange(of: model.tools.index.progress) { model.progressed() }
            .onChange(of: model.tools.index.topDoneTick) { model.topsDone() }
            .accessibilityHidden(true)
    }
}

/// 这一页的快捷键。只在页面挂着时有效。
private struct AtlasShortcuts: View {
    let model: AtlasModel

    var body: some View {
        let ready = model.stage == .ready
        ZStack {
            Button("返回上一层") { model.goUp() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(!ready)
            Button("后退") { model.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(!model.canGoBack)
            Button("前进") { model.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(!model.canGoForward)
            Button("查找") { model.search.active ? model.search.close() : model.search.open() }
                .keyboardShortcut("f", modifiers: .command).disabled(!ready)
            Button("清单") { model.toggleList() }
                .keyboardShortcut("l", modifiers: [.command, .option]).disabled(!ready)
            // Esc：停止扫描、关掉说明、返回上一层。焦点在哪都有效
            Button("返回") { model.escape() }.keyboardShortcut(.escape, modifiers: [])
                .disabled(!(model.stage == .scanning || ready))
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onDeleteKey(.command, enabled: ready) { model.toggleBasket(model.activeTarget) }
    }
}

// MARK: - 地图和清单

private struct AtlasStage: View {
    let model: AtlasModel
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        // 移走篮、提示条浮在底部：图例让位，清单底下留白。地图不动
        let dock = !tools.basket.isEmpty || tools.trash.busy || tools.undo.toast != nil
        // 底部有别的东西要说话时，图例让开
        let quiet = dock || model.notice != nil
        VStack(spacing: 10) {
            AtlasTopRow(model: model).frame(height: 30)
            HStack(spacing: 14) {
                VStack(spacing: 10) {
                    AtlasMap(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .topLeading) { AtlasUnreadable(model: model) }
                    AtlasLegend(model: model)
                        .opacity(quiet || model.stage == .scanning ? 0 : 1)
                        .animation(.hitShort, value: quiet)
                        .frame(height: 24)
                        .overlay { AtlasScanPath(model: model) }
                }
                if model.showsList {
                    AtlasList(model: model, bottomInset: ToolDock.height(tools))
                        .transition(.shift(x: 30, outX: 30))
                }
            }
        }
        .padding(.leading, 22)
        .padding(.trailing, 22)
        .padding(.bottom, 18)
    }
}

/// 扫描时图例的位置上写着正在读哪里，和「停止」。
private struct AtlasScanPath: View {
    let model: AtlasModel

    var body: some View {
        if model.stage == .scanning {
            HStack(spacing: 12) {
                let waiting = model.tools.permissions.waitingFor
                Text(waiting.map { "正在等系统授权“\($0)”…" } ?? ToolEnv.abbreviate(model.tools.index.progress?.path ?? ToolEnv.home))
                    .font(.rounded(11.5, .medium))
                    .foregroundStyle(.onAurora)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 330)
                Button("停止") { model.stop() }
                    .buttonStyle(.plain)
                    .font(.rounded(12, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .help("停下来，看已经扫到的部分（Esc 或 ⌘.）")
            }
            .fixedSize(horizontal: false, vertical: true)
            .transition(.opacity)
        }
    }
}

/// 左上角的牌子：这一层里有几个文件夹读不了。点开看是哪几个，去它那里，或者去打开权限。
private struct AtlasUnreadable: View {
    let model: AtlasModel

    var body: some View {
        @Bindable var model = model
        if model.stage == .ready, let u = model.unreadable {
            Button { model.showsUnreadable.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
                    Text("\(u.count.formatted()) 个读不了")
                }
                .font(.rounded(11.5, .semibold))
                .foregroundStyle(Color(hex: 0xFCD34D))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(Capsule().fill(Color(hex: 0xFCD34D).opacity(0.13)))
                .overlay(Capsule().strokeBorder(Color(hex: 0xFCD34D).opacity(0.35), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("这些文件夹读不了，里面有多大不知道")
            .accessibilityLabel("\(u.who)读不了，看是哪些")
            .popover(isPresented: $model.showsUnreadable, arrowEdge: .bottom) { AtlasUnreadableList(model: model, unreadable: u) }
            .transition(.opacity)
        }
    }
}

private struct AtlasUnreadableList: View {
    let model: AtlasModel
    let unreadable: Unreadable

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("这些文件夹读不了").font(.rounded(14, .semibold)).foregroundStyle(.white)
                Text("里面有多大不知道，这一层的数字只是读到的部分。").font(.rounded(11.5)).foregroundStyle(.onPanel)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(unreadable.folders) { f in row(f) }
                    if unreadable.count > unreadable.folders.count {
                        Text("还有 \((unreadable.count - unreadable.folders.count).formatted()) 个").font(.rounded(11.5)).foregroundStyle(.onPanel).padding(6)
                    }
                }
            }
            .frame(height: min(CGFloat(unreadable.folders.count) * 40 + (unreadable.count > unreadable.folders.count ? 28 : 0), 260))
            if let p = unreadable.settings {
                Button("打开系统设置") { model.tools.permissions.openSettings(for: p) }.buttonStyle(GhostButtonStyle())
            }
        }
        .padding(16)
        .frame(width: 330)
        .popoverPanel()
    }

    private func row(_ f: Unreadable.Folder) -> some View {
        Button {
            model.showsUnreadable = false
            if let n = f.node { model.locate(n) } else { model.reveal(path: f.path) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").font(.system(size: 13)).foregroundStyle(Color(hex: 0xFCD34D).opacity(0.85))
                VStack(alignment: .leading, spacing: 1) {
                    Text(AtlasNames.title(path: f.path)).font(.rounded(12.5, .medium)).foregroundStyle(.white).lineLimit(1)
                    Text(ToolEnv.abbreviate(f.path)).font(.rounded(10.5)).foregroundStyle(.onPanel).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(f.node == nil ? "在访达中显示" : "在星图里看它在哪")
    }
}

private struct AtlasMap: View {
    let model: AtlasModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                // 光晕比地图大一圈：外面套一个定死的尺寸，不然整层都被它撑大，环就压到下面的图例上
                AtlasBackdrop(side: side).frame(width: side, height: side)
                AtlasDim(pointer: model.pointer) {
                    ZStack {
                        AtlasBaseCanvas(model: model)
                        AtlasDustCanvas(model: model)
                    }
                }
                AtlasBasketLayer(model: model)
                AtlasHoverLayer(model: model)
                // 字在浮层上面：被提起来的那一段照样看得见自己的名字
                AtlasLabelCanvas(model: model)
                if model.mapFocused {
                    Circle().stroke(.white.opacity(0.55), lineWidth: 1.5)
                        // 贴着最外一圈的外沿，不压在扇区上
                        .frame(width: AtlasGeo.radius(side: side) * 2 * CGFloat(AtlasGeo.outer[4] + 0.018))
                        .transition(.opacity)
                }
                AtlasCore(model: model, side: side)
                AtlasInteractionView(model: model, version: model.layoutVersion)
                AtlasInfoCard(model: model, side: side)
                AtlasNoticeCard(model: model).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 10)
            }
            .frame(width: side, height: side)
            // 被拒绝：横着晃 3 pt，第一下最快，正好在 deny 的打点上
            .keyframeAnimator(initialValue: 0.0, trigger: model.shake) { [still = reduceMotion] view, x in
                view.offset(x: still ? 0 : x)
            } keyframes: { _ in
                CubicKeyframe(3, duration: 0.02)
                CubicKeyframe(-2.4, duration: 0.07)
                CubicKeyframe(1.4, duration: 0.07)
                CubicKeyframe(0, duration: 0.09)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ToolHost.space)) } action: { f in
                model.mapFrame = f
                model.setRadius(AtlasGeo.radius(side: f.width))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

/// 圆盘后面静止的一团光：让环浮在背景上面。
private struct AtlasBackdrop: View {
    var side: CGFloat

    var body: some View {
        let r = AtlasGeo.radius(side: side)
        ZStack {
            Circle().fill(RadialGradient(stops: [.init(color: Color(hex: 0x03101C).opacity(0.62), location: 0),
                                                 .init(color: Color(hex: 0x03101C).opacity(0.46), location: 0.72),
                                                 .init(color: Color(hex: 0x03101C).opacity(0), location: 1)],
                                         center: .center, startRadius: 0, endRadius: r * 1.02))
                .frame(width: r * 2.04, height: r * 2.04)
            // 四条淡淡的轨道：扫描还没长出来的时候也看得出是一张星图
            ForEach(1..<5) { k in
                Circle().stroke(.white.opacity(0.055), lineWidth: 1)
                    .frame(width: r * 2 * CGFloat(AtlasGeo.outer[k]), height: r * 2 * CGFloat(AtlasGeo.outer[k]))
            }
        }
        .drawingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct AtlasNoticeCard: View {
    let model: AtlasModel

    var body: some View {
        if let n = model.notice {
            HStack(spacing: 12) {
                Image(systemName: n.needsAccess ? "lock.shield.fill" : n.good ? "checkmark.icloud.fill" : "hand.raised.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(n.good ? Palette.atlas.accent : Color(hex: 0xFCD34D))
                VStack(alignment: .leading, spacing: 2) {
                    Text(n.title).font(.rounded(12.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                    Text(n.detail).font(.rounded(11.5)).foregroundStyle(.onPanel).fixedSize(horizontal: false, vertical: true)
                }
                if n.needsAccess {
                    Button("打开系统设置") { model.openAccessSettings() }.buttonStyle(GhostButtonStyle())
                        .help("打开完全磁盘访问设置")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .dockBacking(cornerRadius: 16)
            .glassPanel(cornerRadius: 16)
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
            .frame(maxWidth: 430)
            .transition(.shift(y: 10))
            .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - 上面两行

private struct AtlasTopRow: View {
    let model: AtlasModel

    var body: some View {
        HStack(spacing: 8) {
            if model.stage == .ready {
                HStack(spacing: 2) {
                    arrow("chevron.left", "后退（⌘[）", model.canGoBack) { model.goBack() }
                    arrow("chevron.right", "前进（⌘]）", model.canGoForward) { model.goForward() }
                }
                AtlasCrumbs(model: model)
                AtlasSearchField(model: model)
            } else {
                Text(model.tools.index.scope.title)
                    .font(.rounded(12.5, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(.white.opacity(0.12)))
                Spacer(minLength: 0)
            }
        }
    }

    private func arrow(_ symbol: String, _ help: String, _ on: Bool, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.white.opacity(on ? 0.9 : 0.25))
                .frame(width: 24, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!on)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// 面包屑：一串玻璃胶囊。放不下时中间的收进「…」，再放不下就把最后一个截短；这一行永远不会把页面撑宽。
private struct AtlasCrumbs: View {
    let model: AtlasModel
    @State private var width: CGFloat = 600

    var body: some View {
        let all = Array(model.crumbs.enumerated())
        let tail = fit(all.map(\.element.name))
        let hidden = all.count > 1 ? Array(all[1..<(all.count - tail)]) : []
        let shown = all.count > 1 ? Array(all.suffix(tail)) : []
        HStack(spacing: 3) {
            if let first = all.first { crumb(first.offset, first.element, last: all.count == 1) }
            if !hidden.isEmpty {
                chevron
                Menu {
                    ForEach(hidden, id: \.element.id) { i, c in Button(c.name) { model.jump(toCrumb: i) } }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11, weight: .bold)).foregroundStyle(.dim(0.8))
                        .frame(width: 28, height: 28).background(Capsule().fill(.white.opacity(0.07)))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("中间的 \(hidden.count) 层")
                .accessibilityLabel("中间的 \(hidden.count) 层")
            }
            ForEach(shown, id: \.element.id) { i, c in
                HStack(spacing: 3) {
                    chevron
                    crumb(i, c, last: i == all.count - 1)
                }
                .transition(.shift(x: 14, outX: 14))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private static let font: NSFont = {
        let f = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        return f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 12.5) } ?? f
    }()

    /// 一个胶囊里字的宽度，最多 150。
    private static func textWidth(_ s: String) -> CGFloat {
        min(150, ceil((s as NSString).size(withAttributes: [.font: font]).width) + 2)
    }

    /// 最后几个放得下。至少留一个（现在这一层）。
    private func fit(_ names: [String]) -> Int {
        guard names.count > 1 else { return 0 }
        // 胶囊的左右留白 22、箭头和间距 14
        func pill(_ n: String) -> CGFloat { Self.textWidth(n) + 36 }
        var left = width - pill(names[0]) - 16
        var n = 0
        for (i, name) in names.enumerated().dropFirst().reversed() {
            left -= pill(name)
            // 前面还有没显示的层时，要给「…」留地方
            if left < (i > 1 ? 45 : 0) { break }
            n += 1
        }
        return max(1, n)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.dim(0.35))
    }

    private func crumb(_ i: Int, _ c: AtlasCrumb, last: Bool) -> some View {
        Button { model.jump(toCrumb: i) } label: {
            HStack(spacing: 5) {
                if i == 0 { Image(systemName: "house.fill").font(.system(size: 10, weight: .semibold)) }
                Text(c.name).font(.rounded(12.5, last ? .semibold : .medium)).lineLimit(1).truncationMode(.middle)
                    // 刚好是字的宽度；只有最后一个在窗口很窄时可以再被压短
                    .frame(minWidth: last ? 20 : nil, idealWidth: Self.textWidth(c.name), maxWidth: Self.textWidth(c.name))
                    .fixedSize(horizontal: !last, vertical: true)
            }
            .foregroundStyle(.dim(last ? 1 : 0.8))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(.white.opacity(last ? 0.16 : 0.07)))
            .overlay(Capsule().strokeBorder(.white.opacity(last ? 0.28 : 0.10), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!last)
        .help(last ? "" : "回到\(c.name)")
        .accessibilityLabel(last ? "现在在\(c.name)" : "回到\(c.name)")
    }
}

/// 标题区右边：着色、范围。
private struct AtlasControls: View {
    let model: AtlasModel

    var body: some View {
        let busy = model.stage == .scanning
        HStack(spacing: 10) {
            AtlasModePicker(model: model).disabled(busy).opacity(busy ? 0.4 : 1)
            AtlasScopeMenu(model: model, startsNow: true).disabled(busy).opacity(busy ? 0.4 : 1)
        }
    }
}

private struct AtlasModePicker: View {
    let model: AtlasModel
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AtlasColorMode.allCases, id: \.self) { m in
                let on = model.mode == m
                Button { model.setMode(m) } label: {
                    Text(m.title)
                        .fixedSize() // 窗口窄时也写全，不缩成「…」
                        .font(.rounded(12.5, .semibold))
                        .foregroundStyle(.dim(on ? 1 : 0.72))
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background {
                            if on {
                                Capsule().fill(Palette.atlas.glow.opacity(0.32))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.32), lineWidth: 1))
                                    .slidingMark("mode", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(m.help)
                .accessibilityLabel("按\(m.title)着色")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.20)))
        .background(Capsule().fill(.white.opacity(0.07)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }
}

/// 范围菜单。
private struct AtlasScopeMenu: View {
    let model: AtlasModel
    /// 选了就马上扫（浏览时）；空状态里只是选好，等按「开始绘制」。
    var startsNow: Bool

    var body: some View {
        Menu {
            Button { pick(.home) } label: { Label("个人文件夹", systemImage: "house") }
            Button { pick(.disk) } label: { Label("整个磁盘（只能查看）", systemImage: "internaldrive") }
            Divider()
            Button { model.chooseFolder() } label: { Label("选择文件夹…", systemImage: "folder") }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.atlas.accent)
                Text(model.scope.title).font(.rounded(12.5, .semibold)).foregroundStyle(.white).lineLimit(1)
                    .frame(maxWidth: 130).fixedSize()
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.dim(0.6))
            }
            .padding(.horizontal, 13)
            .frame(height: 32)
            .background(Capsule().fill(.white.opacity(0.09)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("扫描哪里")
        .accessibilityLabel("扫描范围，\(model.scope.title)")
    }

    private var symbol: String {
        switch model.scope {
        case .home: return "house.fill"
        case .disk: return "internaldrive.fill"
        case .folder: return "folder.fill"
        }
    }

    private func pick(_ s: IndexScope) {
        Sound.play(.click, volume: 0.6)
        model.scope = s
        if startsNow { model.startScan() }
    }
}

// MARK: - 空状态

private struct AtlasEmpty: View {
    let model: AtlasModel
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VStack(spacing: 20) {
            ZStack {
                // 四条轨道的预览：还没扫描时它就是一张空星图
                ForEach(0..<4) { k in
                    Circle()
                        .stroke(Palette.atlas.accent.opacity(0.26 - Double(k) * 0.055),
                                style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: k % 2 == 0 ? [] : [2, 7]))
                        .frame(width: 178 + CGFloat(k) * 40, height: 178 + CGFloat(k) * 40)
                }
                OrbProgress(palette: .atlas, progress: nil, running: false, size: 122) {
                    Image(systemName: failed ? "exclamationmark.triangle.fill" : "circle.circle.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.dim(0.92))
                }
            }
            .frame(height: 306)
            VStack(spacing: 7) {
                Text(title).font(.rounded(20, .semibold)).foregroundStyle(.white)
                Text(detail)
                    .font(.rounded(13)).foregroundStyle(.onAurora)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
            HStack(spacing: 12) {
                AtlasScopeMenu(model: model, startsNow: false)
                Button(failed || model.stopped ? "重新扫描" : "开始绘制") { model.startScan() }
                    .buttonStyle(GlowButtonStyle(tint: Palette.atlas.glow, large: false))
                    .keyboardShortcut(.defaultAction)
            }
            if tools.permissions.fullDiskAccess == .denied, !ToolEnv.isFakeHome {
                ToolPermissionCard(tint: Palette.atlas.glow,
                                   onOpenSettings: { model.openAccessSettings() }, onContinue: { model.startScan() })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 30)
    }

    private var failed: Bool { if case .failed = model.stage { true } else { false } }

    private var title: String { failed ? "没能扫完" : model.stopped ? "停下了" : "把个人文件夹画成一张星图" }

    private var detail: String {
        if case .failed(let m) = model.stage { return m }
        if model.stopped { return "还没有扫到东西。" }
        return "每个文件夹是一段光环，越大占得越宽，点一下就能钻进去。\n只读大小，不打开文件内容。"
    }
}

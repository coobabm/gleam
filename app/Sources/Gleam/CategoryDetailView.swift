import SwiftUI

/// 某个分类的明细：逐项勾选、在访达中显示。
struct CategoryDetailView: View {
    let id: String
    @Environment(CleanerModel.self) private var model

    var body: some View {
        let info = Catalog.info(id)
        VStack(alignment: .leading, spacing: 0) {
            header(info)
                .padding(.top, 46)
                .padding(.horizontal, 30)
                .padding(.bottom, 18)

            if let state = model.category(id) {
                if state.denied {
                    denyBanner(info)
                        .padding(.horizontal, 30)
                        .padding(.bottom, 12)
                }
                if state.items.isEmpty {
                    if state.denied {
                        empty("授权后重新扫描就能看到这里的内容。", symbol: "lock.fill")
                    } else if let cleaned = state.cleanedText {
                        empty(cleaned) {
                            Button("回到概览") {
                                Sound.play(.click)
                                withAnimation(.hit) { model.selection = .overview }
                            }
                            .buttonStyle(GhostButtonStyle())
                            .padding(.top, 6)
                        }
                    } else {
                        empty(state.isModels ? "没有找到下载到本地的 AI 模型。" : "很干净，没有可清理的内容。")
                    }
                } else {
                    toolbar(state, info)
                        .padding(.horizontal, 30)
                        .padding(.bottom, 8)
                    // overlay 的用意同 RootView 里那一处：不让外面的 VStack 反复量整个列表
                    // 晚一帧再建列表：换页那一帧已经要换掉整个页面了，列表的十几行和它分开算
                    Color.clear.overlay {
                        Staged(delay: 0.01) { ItemList(id: id, items: state.items, tint: info.tint) }
                    }
                }
            } else {
                // 这一类还没有检查过，不能用打勾的图标
                empty(model.uncheckedText(id), symbol: "magnifyingglass")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .bottom) {
            // 模型那一页一个都没挑时不出现：这时按下去清的全是别的分类，容易看错
            if model.phase == .results, id == Catalog.models ? model.category(id)?.selectedCount ?? 0 > 0 : model.selectedCount > 0 {
                Button {
                    // 只打开确认表单：点“取消”还留在这一页；真的开始清理时 performClean 自己会回到总览
                    model.requestClean()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                        Text(model.lookingLong ? "再看一遍…" : "清理全部已选 \(model.selectedText)")
                            .contentTransition(.numericText())
                            // 勾选时金额会滚动：交给 GPU 画（见 gpuText）
                            .gpuText()
                    }
                }
                .buttonStyle(GlowButtonStyle(tint: Color(hex: 0xF59E0B), large: false))
                .disabled(model.looking)
                .padding(.bottom, 26)
                .transition(.pop(0.8))
            }
        }
    }

    private func header(_ info: CategoryInfo) -> some View {
        HStack(alignment: .center, spacing: 16) {
            IconBadge(symbol: info.symbol, tint: info.tint, size: 58)
            VStack(alignment: .leading, spacing: 5) {
                Text(info.title).font(.rounded(26, .bold)).foregroundStyle(.white).accessibilityAddTraits(.isHeader)
                Text(info.detail).font(.rounded(13)).foregroundStyle(.onAurora)
            }
            Spacer()
            if let state = model.category(id), !state.items.isEmpty {
                VStack(alignment: .trailing, spacing: 2) {
                    BytesText(bytes: Double(state.headerBytes), size: 30)
                        .foregroundStyle(.white)
                        .gpuText()
                        .animation(.hitShort, value: state.headerBytes)
                    Text(state.headerCaption)
                        .font(.rounded(11.5)).foregroundStyle(.onAurora)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isStaticText)
            }
        }
    }

    private func toolbar(_ state: CategoryState, _ info: CategoryInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                // 只能看的、混着模型要自己点的：没有“全部选中”，写明该怎么办
                if !state.canToggleAll {
                    Text(state.pickHint).font(.rounded(12.5, .medium)).foregroundStyle(.onAurora)
                } else {
                    Button {
                        model.toggleAll(in: id)
                    } label: {
                        HStack(spacing: 8) {
                            CheckCircle(state: state.check, tint: info.tint, size: 18)
                            Text(state.clearsAll ? "全部不选" : "全部选中")
                                .font(.rounded(12.5, .medium))
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // 清理中、完成页不能改勾选（见 CleanerModel.canToggle）。.plain 样式禁用时系统会自己变暗，不要再叠透明度
                    .disabled(!model.canToggle)
                }
                Spacer()
                Text(state.tallyText)
                    .font(.rounded(11.5)).foregroundStyle(.onAurora)
                    .contentTransition(.numericText())
                    .gpuText(margin: 4)
            }
            .frame(height: 20)
            if let note = state.sharedNote {
                Label(note, systemImage: "info.circle")
                    .font(.rounded(11.5)).foregroundStyle(.onAurora)
            }
        }
    }

    private func denyBanner(_ info: CategoryInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill").font(.system(size: 20)).foregroundStyle(info.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("需要“完全磁盘访问权限”").font(.rounded(13, .semibold)).foregroundStyle(.white)
                Text("在“系统设置 › 隐私与安全性 › 完全磁盘访问权限”里打开 Gleam。系统提示时选“退出并重新打开”，然后重新扫描。")
                    .font(.rounded(11.5)).foregroundStyle(.onPanel)
            }
            Spacer()
            Button("打开系统设置") { model.openFullDiskAccessSettings() }
                .buttonStyle(GhostButtonStyle())
        }
        .padding(14)
        .glassPanel(cornerRadius: 14)
    }

    private func empty(_ text: String, symbol: String = "checkmark.seal.fill", @ViewBuilder more: () -> some View = { EmptyView() }) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.25))
                .accessibilityHidden(true)
            Text(text).font(.rounded(14)).foregroundStyle(.onAurora)
            more()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 明细里的列表。单独成一个视图，是为了知道列表是什么时候出现的（openedAt）：扫描中可以先点开还没扫完的分类，
/// 等它扫完列表才出现，那时照样要一行行滑进来。
struct ItemList: View {
    let id: String
    var items: [ScanItem]
    var tint: Color
    @Environment(CleanerModel.self) private var model
    /// 只给自动演示滚动列表用（GLEAM_AUTOPILOT 的 detail:<id>:scroll）。
    @State private var scroll = ScrollPosition(edge: .top)
    /// 键盘焦点在哪一行（用鼠标时一直是 nil，不会引起重算）。
    @FocusState private var focusedRow: ScanItem.ID?
    @State private var openedAt = Date()
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 间隔算在每一行的高度里，不用 spacing：LazyVStack 一下跳到没建过的地方时（End 键、滚动到底），
                // 会把那些行整体放低一个 spacing，和 RowHighlight 按行号算的位置差 6 pt
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        let order = order(of: item)
                        Staged(delay: order.map { Double($0) * 0.03 }) {
                            // equatable：勾一项时只重算这一行，其他行原样不动（闭包每次都是新的，不比较它们）
                            ItemRow(item: item, app: AppLookup.shared.entry(for: item), tint: tint,
                                    enabled: model.canToggle) {
                                model.toggle(item: item, in: id)
                            } reveal: {
                                model.reveal(path: item.path)
                            }
                            .equatable()
                            .modifier(SlideIn(animated: order != nil))
                            .keyboardFocus($focusedRow, equals: item.id)
                        }
                        .frame(height: ItemRow.height)
                        .padding(.bottom, Self.gap)
                    }
                }
                .modifier(RowHighlight(pitch: ItemRow.height + Self.gap) { n in
                    model.canToggle && items.indices.contains(n) && !items[n].viewOnly
                })
                .padding(.horizontal, 22)
                .padding(.bottom, 90)
            }
            .scrollIndicators(.hidden)
            .scrollPosition($scroll)
            // 用 Tab 走到哪一行，就把哪一行滚到中间。列表是懒加载的：不跟着滚的话，
            // 后面的行一直没加载，Tab 走完屏幕上这十来行就跳到底下的按钮去了
            .onChange(of: focusedRow) { _, row in
                guard let row else { return }
                withAnimation(reduceMotion ? nil : .hitShort) { proxy.scrollTo(row, anchor: .center) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .autopilotScroll)) { note in
                guard let edge = note.object as? Edge else { return }
                withAnimation(.smooth(duration: 1.2)) { scroll.scrollTo(edge: edge) }
            }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                         .init(color: .black, location: 0.86),
                                         .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }
    }

    private static let gap: CGFloat = 6

    /// 列表刚打开时就在的行依次滑进来，这是第几个；往下滚才出现的行直接就在（nil），滚动时不再一行行开动画。
    /// 这一行真的要出现时才会问到这里，所以按出现的时间算，不按第几行算：窗口很高时一屏能放下二十多行。
    private func order(of item: ScanItem) -> Int? {
        guard Date().timeIntervalSince(openedAt) < 0.15 else { return nil }
        return min(20, items.firstIndex { $0.id == item.id } ?? 0)
    }
}

/// 鼠标停在哪一行，哪一行亮一些。整个列表只有一处监听鼠标，亮的那一块是垫在所有行下面的一个圆角矩形。
///
/// 不要给每一行各挂一个 onHover：行在动的时候（刚打开、滚动），系统每一帧都要对每个监听重新算一遍鼠标在不在里面、
/// 窗口哪里能拖动。量过，光这一样就占打开明细页头半秒主线程时间的三成。
private struct RowHighlight: ViewModifier {
    /// 每一行占多高（行高加间隔）。
    var pitch: CGFloat
    /// 第 n 行点了有没有反应；没反应的不亮。
    var responds: (Int) -> Bool
    @State private var row: Int?

    func body(content: Content) -> some View {
        content
            .background(alignment: .top) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(0.06))
                    .frame(height: ItemRow.height)
                    .offset(y: CGFloat(row ?? 0) * pitch)
                    // 从没有到有时直接出现在那一行，在行之间移动时滑过去
                    .opacity(row == nil ? 0 : 1)
                    .transaction(value: row == nil) { $0.animation = nil }
            }
            .onContinuousHover { phase in
                var hit: Int?
                if case let .active(at) = phase, at.y >= 0 { hit = Int(at.y / pitch) }
                if let n = hit, !responds(n) { hit = nil }
                guard hit != row else { return }
                withAnimation(.easeOut(duration: 0.12)) { row = hit }
            }
    }
}

struct ItemRow: View, Equatable {
    var item: ScanItem
    /// 属于哪个应用。名字和图标是后台查的，查到时只有这一行刷新。
    var app: AppEntry?
    var tint: Color
    /// 现在能不能改勾选（清理中、完成页不能）。
    var enabled: Bool
    var toggle: () -> Void
    var reveal: () -> Void
    @Environment(\.highContrast) private var highContrast

    static let height: CGFloat = 50

    /// 同一个分类里 tint 不变，app 由 item 决定；闭包只按 item 找东西，item 一样就等价。
    nonisolated static func == (a: ItemRow, b: ItemRow) -> Bool {
        a.item == b.item && a.enabled == b.enabled
    }

    private var canPick: Bool { enabled && !item.viewOnly }

    var body: some View {
        let title = Catalog.title(for: item, app: app)
        let subtitle = Catalog.subtitle(for: item, app: app)
        HStack(spacing: 12) {
            if item.viewOnly {
                // 只能看的没有勾选框，换成一把小锁
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.dim(0.5))
                    .frame(width: 20, height: 20)
            } else {
                CheckCircle(state: item.selected ? .on : .off, tint: tint, size: 20)
            }
            icon
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.rounded(13.5, .semibold))
                    .foregroundStyle(.white.opacity(item.selected ? 1 : dimmed(0.8)))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.rounded(11))
                    .foregroundStyle(.onAurora)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 几个都成立时都写：正在运行的应用的缓存，删到一半停下了
            if item.isRunning {
                chip("正在运行", text: Color(hex: 0xFCD34D), fill: Color(hex: 0xF59E0B))
            }
            if item.inUse {
                chip("正在使用", text: Color(hex: 0xFCD34D), fill: Color(hex: 0xF59E0B))
            }
            if item.hasModels {
                chip("有 AI 模型", text: Color(hex: 0xF5D0FE), fill: Color(hex: 0xE879F9))
            }
            if item.partial {
                chip("未删完", text: Color(hex: 0xFDA4AF), fill: Color(hex: 0xFB7185))
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(Bytes.format(item.bytes))
                    .font(.rounded(13, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(item.selected ? 0.95 : dimmed(0.55)))
                if let freed = item.freedText {
                    Text(freed).font(.rounded(10.5)).foregroundStyle(.onAurora)
                }
            }
            .fixedSize()
        }
        // 不要加 allowsHitTesting(false) 来省命中测试：实测（macOS 27）加了以后，滑进来的每一帧都会把行里的文字重新画一遍，
        // 打开明细页的第一秒从掉 2 帧变成掉 14–18 帧
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(0.045))
        )
        .contentShape(Rectangle())
        .help(hint)
        // 旁白把一行当成一个开关：默认操作是勾选，另有“在访达中显示”；小字（路径或应用 ID）放在“更多内容”里
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel(title))
        .accessibilityValue(item.viewOnly ? "只能查看" : item.selected ? "已选中" : "未选中")
        .accessibilityHint(hint)
        .accessibilityCustomContent("说明", subtitle)
        .accessibilityAddTraits(item.viewOnly ? .isStaticText : .isToggle)
        .accessibilityAction(named: "在访达中显示", reveal)
        .activatable(canPick, cornerRadius: 12, action: toggle)
        .contextMenu {
            Button("在访达中显示", action: reveal)
            Button("拷贝路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    /// 停在这一行上时的提示，旁白也读它：为什么默认不勾、为什么不能删。
    private var hint: String {
        var parts: [String] = []
        if item.isRunning {
            parts.append((item.reason ?? "这个应用正在运行") + "，默认不清理它的缓存")
        } else if let reason = item.reason, item.inUse || item.viewOnly {
            parts.append(reason)
        }
        if item.hasModels { parts.append("里面有下载来的 AI 模型，删了要用时得重新下载，所以默认不勾") }
        if item.partial { parts.append("上次清理没有删完这一项，显示的是剩下的大小") }
        return parts.joined(separator: "。")
    }

    private func spokenLabel(_ title: String) -> String {
        // 同一个名字可以有模型、数据集、别的软件里的一份，光听名字分不出来
        var s = Catalog.isModel(item) ? "\(title)，\(Catalog.modelSource(item))" : title
        s += "，\(Bytes.format(item.bytes))"
        if let freed = item.freedText { s += "，\(freed)" }
        if item.group == "temp_cache" { s += "，临时缓存" }
        if item.isRunning { s += "，正在运行" }
        if item.inUse { s += "，正在使用" }
        if item.hasModels { s += "，里面有 AI 模型" }
        if item.partial { s += "，未删完" }
        return s
    }

    private func chip(_ label: String, text: Color, fill: Color) -> some View {
        Text(label)
            .font(.rounded(10.5, .semibold))
            .foregroundStyle(text)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(fill.opacity(0.18)))
            .fixedSize()
    }

    /// 没勾选的项字淡一些；“增强对比度”时照样看得清。勾选时要跟着动画渐变，所以直接用 Color。
    private func dimmed(_ opacity: Double) -> Double { highContrast ? 0.92 : opacity }

    @ViewBuilder
    private var icon: some View {
        // 图标已经在后台按这个大小画好了，直接贴上去，不用再缩放
        if let img = app?.icon {
            Image(decorative: img, scale: AppLookup.shared.iconScale).resizable()
        } else {
            Image(systemName: Catalog.symbol(for: item))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint.opacity(0.16)))
        }
    }
}

extension ScanItem {
    /// 占用数字下面那行。只有实际能腾出的明显比占用少时才有。
    var freedText: String? {
        guard sharesSpace else { return nil }
        // 和它共用的那几项也在列表里：一起删就腾得出来，合计里会算上，所以要说“单独删”
        if tied { return reclaimable == 0 ? "单独删腾不出空间" : "单独删只腾出 \(Bytes.format(reclaimable))" }
        return reclaimable == 0 ? "几乎腾不出空间" : "实际约腾出 \(Bytes.format(reclaimable))"
    }
}

import SwiftUI

struct SidebarView: View {
    @Environment(CleanerModel.self) private var model
    @Namespace private var selectionNS
    @AppStorage(Sound.enabledKey) private var soundOn = true

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            brand
                .padding(.top, 50)
                .padding(.bottom, 16)
                .padding(.horizontal, 6)

            SidebarScroll(needed: Self.height(categories: visibleCategories.count, models: showsModels),
                          full: Self.height(categories: Catalog.order.count, models: true), selected: model.selection) {
                VStack(alignment: .leading, spacing: 3) {
                    SidebarRow(item: .overview, symbol: "sparkles", tint: Palette.for(model.mood).accent,
                               title: "智能清理", selectionNS: selectionNS)
                    // 分类行：有扫描结果，或正停在某个分类上时才显示；扫描途中随结果逐行长出来
                    ForEach(visibleCategories, id: \.self) { categoryRow($0) }
                    // AI 模型不是垃圾，和上面的分类隔开放
                    if showsModels {
                        SidebarHeading(title: "不算垃圾").transition(.opacity)
                        categoryRow(Catalog.models)
                    }
                    ToolsSidebarSection(selectionNS: selectionNS)
                }
                .animation(.hit, value: visibleCategories)
                .animation(.hit, value: showsModels)
            }

            DiskBar(disk: model.disk, tint: Palette.for(model.mood).glow, compact: true)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 12)

            HStack {
                Button {
                    soundOn.toggle()
                    if soundOn { Sound.play(.click) }
                } label: {
                    Image(systemName: soundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 26, height: 22)
                }
                .buttonStyle(.plain)
                .help(soundOn ? "关闭音效" : "打开音效")
                // 只有图标的按钮要自己起名字，否则旁白念的是符号名“高音量”“齿轮形状”
                .accessibilityLabel(soundOn ? "关闭音效" : "打开音效")
                Spacer()
                SettingsLink {
                    Image(systemName: "gearshape.fill").frame(width: 26, height: 22)
                }
                .buttonStyle(.plain)
                .help("设置")
                .accessibilityLabel("设置")
            }
            .font(.system(size: 13))
            .foregroundStyle(.dim(0.6))
            .padding(.horizontal, 10)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 12)
        .frame(width: 224)
        .background(.black.opacity(0.3))
    }

    /// 这么多行一共多高：一行 33、分类行 32、分组标题 27，行距 3（字号固定，不跟系统字号走）。
    private static func height(categories n: Int, models: Bool) -> CGFloat {
        let main = 1 + ToolPage.allCases.count
        let sub = n + (models ? 1 : 0)
        let headings = models ? 3 : 2
        return CGFloat(main * 33 + sub * 32 + headings * 27 + (main + sub + headings - 1) * 3)
    }

    private var visibleCategories: [String] {
        if case .category(let id) = model.selection, id != Catalog.models, model.categories.isEmpty { return [id] }
        return Catalog.order.filter { model.category($0) != nil }
    }

    private var showsModels: Bool { model.models != nil || model.selection == .category(Catalog.models) }

    private func categoryRow(_ id: String) -> some View {
        let info = Catalog.info(id)
        // 模型按占用算，和总览卡片、模型页的数字一致；垃圾按真正能腾出的算
        let state = model.category(id)
        let bytes = (id == Catalog.models ? state?.totalBytes : state?.reclaimable) ?? 0
        // 这一类刚清干净了：打个勾，不然行尾空着，看不出是没找到还是刚清掉
        let cleaned = state.map { $0.items.isEmpty && $0.cleaned.count > 0 } ?? false
        // 清理中不能进分类明细：要删的路径已经交给引擎，这时去改勾选也不会影响删除
        return SidebarRow(item: .category(id), symbol: info.symbol, tint: info.tint, title: info.title,
                          trailing: bytes > 0 ? Bytes.format(bytes) : nil, done: cleaned, selectionNS: selectionNS,
                          indent: 10, fontSize: 12.5, locked: model.phase == .cleaning)
            .transition(.shift(y: -6))
    }

    private var brand: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color(hex: 0x99F6E4), Color(hex: 0x0D9488), Color(hex: 0x1E1B4B)],
                                         center: UnitPoint(x: 0.35, y: 0.3), startRadius: 1, endRadius: 22))
                Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1)
                // 和应用图标同一个标志（不能用系统的 sparkle，见 GlintMark）
                GlintMark().fill(.white).frame(width: 18, height: 18)
            }
            .frame(width: 28, height: 28)
            .shadow(color: Color(hex: 0x2DD4BF).opacity(0.6), radius: 8)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text("Gleam").font(.rounded(17, .bold)).foregroundStyle(.white)
                Text("微光清理").font(.rounded(11, .medium)).foregroundStyle(.dim(0.5))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 装侧栏那些行。窗口够高时不用 ScrollView：扫描途中分类行一行行长出来，ScrollView 里的内容每变高一点，
/// AppKit 都要重新算整个窗口的可拖动区域，扫描时会从 118 帧掉到 60–100 帧。
/// 窗口矮、要滚动时，内容高度固定成“全都显示”的高度，也是为了不让它一直变。
private struct SidebarScroll<Content: View>: View {
    /// 现在这些行要多高。
    var needed: CGFloat
    /// 全都显示时要多高。
    var full: CGFloat
    /// 选中的那一行要看得见：窗口矮、分类行又多的时候，按 ⌘6 选中的可能在下面。
    var selected: SidebarItem
    @ViewBuilder var content: Content
    @State private var room: CGFloat = .infinity

    var body: some View {
        Group {
            if room >= full {
                content.frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollViewReader { proxy in
                    // 底下留的空要用 contentMargins：scrollTo 只认它，最后一行才不会停在淡出的那一段里
                    ScrollView(.vertical) { content.frame(minHeight: full, alignment: .top) }
                        .contentMargins(.bottom, 22, for: .scrollContent)
                        .onChange(of: selected) { _, s in withAnimation(.hitShort) { proxy.scrollTo(s) } }
                }
                    .scrollIndicators(.never)
                    .scrollDisabled(needed <= room)
                    // 下面还有时底边淡出，看得出能往下滚
                    .mask {
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: needed > room ? 22 : 0)
                        }
                    }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room = $0 }
    }
}

import SwiftUI

// 重影文件的一张组卡片。
// 左边一叠：要保留的那份亮着，副本错开 6 pt 垫在后面，悬停时扇形展开。展开后逐份列出：王冠是「保留」，圆圈是「放进移走篮」。
// 卡片是 Equatable 的：勾一份、换一份保留，只重画这一张。

/// 列表里的一行：在这里读移走篮、展开状态和键盘焦点，换成值交给卡片。
struct TwinCardHost: View {
    let model: TwinsModel
    let group: TwinGroup
    /// 第几组，从 1 数。只有旁白念：不交给卡片，比对时前面插进来一组，后面的卡片不用跟着全部重建。
    var rank: Int
    var room: CGFloat
    @State private var shown: Set<String>?
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let selected = model.selected(group)
        let f = model.focus
        TwinGroupCard(
            group: group, selected: shown ?? selected, expanded: model.expanded.contains(group.id),
            members: Array(model.shownMembers(group)), full: model.full.contains(group.id),
            focusedHeader: f.active && f.group == group.id && f.member == nil,
            focusedMember: f.active && f.group == group.id ? f.member : nil,
            room: room, takePop: { model.takePop(group.id) }, actions: actions)
            .equatable()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.summary(group, rank: rank))
            .onChange(of: selected) { _, now in
                // 「智能选择」时从上到下依次打勾；平时立刻跟上
                let wait = reduceMotion ? 0 : model.staggerDelay()
                guard wait > 0 else { shown = nil; return }
                if shown == nil { shown = [] }
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { shown = nil }
                _ = now
            }
    }

    static func summary(_ g: TwinGroup, rank: Int) -> String {
        "第 \(rank.formatted()) 组，\(g.members.count) 份相同文件，" + (g.cloneOnly ? "移走省不了空间" : "可省 \(Bytes.format(g.reclaimable))")
    }

    private var actions: TwinGroupCard.Actions {
        .init(expand: { model.focus.group = group.id; model.focus.member = nil; model.toggleExpanded(group.id) },
              toggleGroup: { model.toggle(group: group, from: $0, reduceMotion: reduceMotion) },
              toggle: { m, r in
                  model.focus.group = group.id
                  model.focus.member = m.path
                  model.toggle(m, in: group, from: r, reduceMotion: reduceMotion)
              },
              keep: { model.keep($0, in: group) },
              showAll: { model.showAll(group.id, $0) },
              preview: { m in
                  let paths = group.members.map(\.path)
                  QuickLook.shared.toggle(paths, at: paths.firstIndex(of: m.path) ?? 0)
              })
    }
}

struct TwinGroupCard: View, Equatable {
    struct Actions {
        var expand: () -> Void
        var toggleGroup: (CGRect?) -> Void
        var toggle: (TwinMember, CGRect?) -> Void
        var keep: (TwinMember) -> Void
        var showAll: (Bool) -> Void
        var preview: (TwinMember) -> Void
    }

    var group: TwinGroup
    var selected: Set<String>
    var expanded: Bool
    /// 展开时列出来的。
    var members: [TwinMember]
    var full: Bool
    var focusedHeader: Bool
    var focusedMember: String?
    /// 小标签那一行有多宽（收起时用）。
    var room: CGFloat
    var takePop: () -> Bool
    var actions: Actions

    @Namespace private var crown
    @State private var hover = false
    @State private var popped = 0
    @State private var circle = RectBox()
    @Environment(\.reduceMotion) private var reduceMotion

    static let tint = ToolPage.twins.tint

    nonisolated static func == (a: TwinGroupCard, b: TwinGroupCard) -> Bool {
        a.group == b.group && a.selected == b.selected && a.expanded == b.expanded && a.members == b.members
            && a.room == b.room && a.full == b.full && a.focusedHeader == b.focusedHeader && a.focusedMember == b.focusedMember
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if expanded {
                VStack(spacing: 4) {
                    ForEach(members) { m in
                        TwinMemberRow(member: m, title: group.name, isKeeper: m.path == group.keeper, isClone: group.isClone(m),
                                      checked: selected.contains(m.path), last: isLast(m), focused: focusedMember == m.path,
                                      crown: crown, actions: actions)
                            .id(m.path)
                            .transition(.shift(outX: 12))
                    }
                    if group.members.count > TwinsModel.preview + 1 {
                        Button(full ? "收起" : "显示全部 \(group.members.count) 份") { actions.showAll(!full) }
                            .buttonStyle(QuietButtonStyle()).padding(.vertical, 4)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
        .glassPanel(cornerRadius: 18)
        // 边框的颜色不做动画，只淡入淡出一层现成的：不然每一帧都要重画整张卡片大小的描边
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Self.tint.opacity(0.42), lineWidth: 1.5)
                .opacity(selected.isEmpty ? 0 : 1)
        }
        .overlay {
            if focusedHeader { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.85), lineWidth: 2) }
        }
        // 先把整张卡片合成一层，出现、移走时的淡入淡出才不会落到每段文字上
        .compositingGroup()
        .keyframeAnimator(initialValue: 1.0, trigger: popped) { view, s in
            view.scaleEffect(s)
        } keyframes: { _ in
            CubicKeyframe(1.04, duration: 0.07)
            SpringKeyframe(1.0, duration: 0.4, spring: .init(response: 0.28, dampingRatio: 0.6))
        }
        .onAppear { if takePop(), !reduceMotion { popped += 1 } }
    }

    /// 只剩它没勾：不能再勾了。
    private func isLast(_ m: TwinMember) -> Bool { !selected.contains(m.path) && selected.count >= group.members.count - 1 }

    private var header: some View {
        HStack(spacing: 16) {
            TwinStack(path: group.keeper, count: group.members.count, fanned: hover)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(group.name).font(.rounded(14.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                Text("\(group.members.count.formatted()) 份 · 每份 \(Bytes.format(group.len))")
                    .font(.rounded(12)).monospacedDigit().foregroundStyle(.onPanel)
                if !expanded { places }
            }
            .layoutPriority(1) // 名字先占地方，再轮到空白
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if group.cloneOnly {
                    Text("共用空间").font(.rounded(13, .semibold)).foregroundStyle(Color(hex: 0x93C5FD))
                    Text("移走省不了").font(.rounded(11)).foregroundStyle(.onPanel)
                } else {
                    Text(Bytes.format(group.reclaimable)).font(.rounded(17, .bold)).monospacedDigit().foregroundStyle(ToolPage.twins.palette.accent)
                    Text("可省").font(.rounded(11)).foregroundStyle(.onPanel)
                }
            }
            .fixedSize()
            Button { actions.toggleGroup(circle.rect) } label: {
                CheckCircle(state: state, tint: Self.tint, size: 22).opacity(group.cloneOnly && selected.isEmpty ? 0.45 : 1)
                    .padding(8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .chipSource(circle)
            .help(group.cloneOnly ? "这几份共用同一块磁盘空间，移走省不了空间" : "只留一份，其余放进移走篮")
            .accessibilityLabel("勾选这一组里多余的")
            .accessibilityValue(state == .off ? "未勾选" : state == .on ? "已勾选" : "勾了一部分")
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .bold)).foregroundStyle(.onPanel)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .padding(.trailing, 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: actions.expand)
        .onHover { hover = $0 }
        .contextMenu {
            Button("快速查看") { if let k = group.members.first(where: { $0.path == group.keeper }) { actions.preview(k) } }
            Button("在访达中显示保留的那份") { ListActions.reveal(group.keeper) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: expanded ? "收起" : "展开", actions.expand)
    }

    private var state: CategoryState.Check {
        let spare = group.spare
        if selected.isEmpty { return .off }
        return !spare.isEmpty && spare.allSatisfy { selected.contains($0.path) } ? .on : .mixed
    }

    /// 都在哪些文件夹里：收起时也看得到，保留的那份总在第一个。窗口窄、路径长时少列几个，不去挤右边的数字。
    private var places: some View {
        let shown = Array((group.members.filter { $0.path == group.keeper } + group.members.filter { $0.path != group.keeper }).prefix(3))
        let names = TwinGroup.placeNames(shown.map(\.folder))
        // 能放几个按字数估：ViewThatFits 要把每种排法都建出来量一遍，滚动时会掉帧
        let n = TwinGroup.fitting(names, in: room)
        return HStack(spacing: 5) {
            ForEach(Array(zip(shown.prefix(n), names)), id: \.0.id) { m, name in
                HStack(spacing: 4) {
                    if m.path == group.keeper {
                        Image(systemName: "crown.fill").font(.system(size: 8)).foregroundStyle(FileBadge.keep.color).accessibilityLabel("保留")
                    }
                    Text(name).lineLimit(1).fixedSize()
                }
                .font(.rounded(11))
                .foregroundStyle(.dim(0.8))
                .strikethrough(selected.contains(m.path), color: .white.opacity(0.7))
                .contentTransition(.identity)
                .opacity(selected.contains(m.path) ? 0.65 : 1)
                .padding(.horizontal, 7)
                .frame(height: 19)
                .background(Capsule().fill(.white.opacity(0.07)))
                .help(m.path)
            }
            if group.members.count > n {
                Text("+\(group.members.count - n)").font(.rounded(11, .medium)).foregroundStyle(.onPanel).fixedSize()
            }
        }
    }
}

/// 一叠：最上面是保留的那份的缩略图，后面最多垫三张半透明的。
struct TwinStack: View {
    var path: String?
    var count: Int
    var fanned: Bool
    var side: CGFloat = 56
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let n = min(3, max(1, count - 1))
        ZStack {
            ForEach((1...n).reversed(), id: \.self) { i in
                let k = CGFloat(i)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(TwinGroupCard.tint.opacity(0.34 - 0.08 * Double(i)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.3 - 0.06 * Double(i)), lineWidth: 1))
                    .frame(width: side, height: side)
                    .rotationEffect(.degrees(open ? 5 * Double(i) : 0), anchor: .bottomLeading)
                    .offset(x: k * (open ? 7 : 6), y: open ? -k * 2 : -k * 3)
            }
            Group {
                if let path {
                    ThumbnailView(path: path, side: side - 8, symbol: "doc.fill", tint: TwinGroupCard.tint)
                } else {
                    Image(systemName: "questionmark").font(.system(size: 18, weight: .semibold)).foregroundStyle(.dim(0.68))
                }
            }
            .frame(width: side, height: side)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(hex: 0x2A1428)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.45), lineWidth: 1))
        }
        .frame(width: side + 20, height: side + 12, alignment: .bottomLeading)
        .animation(.snappySpring, value: fanned)
        .accessibilityHidden(true)
    }

    private var open: Bool { fanned && !reduceMotion }
}

/// 展开后的一份。
private struct TwinMemberRow: View {
    var member: TwinMember
    var title: String
    var isKeeper: Bool
    var isClone: Bool
    var checked: Bool
    /// 这组里最后一份没勾的。
    var last: Bool
    var focused: Bool
    var crown: Namespace.ID
    var actions: TwinGroupCard.Actions
    @State private var hover = false

    var body: some View {
        HStack(spacing: 10) {
            Button { actions.keep(member) } label: {
                ZStack {
                    Circle().strokeBorder(.white.opacity(hover && !isKeeper ? 0.5 : 0.2), lineWidth: 1).opacity(isKeeper ? 0 : 1)
                    if isKeeper {
                        Circle().fill(FileBadge.keep.color.opacity(0.22)).slidingMark("crown", in: crown)
                        Image(systemName: "crown.fill").font(.system(size: 11, weight: .bold)).foregroundStyle(FileBadge.keep.color)
                            .slidingMark("crown.icon", in: crown)
                    } else {
                        Image(systemName: "crown").font(.system(size: 10, weight: .semibold)).foregroundStyle(.dim(hover ? 0.7 : 0.25))
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isKeeper ? "保留这一份" : "改成保留这一份（K）")
            CheckCircle(state: checked ? .on : .off, tint: TwinGroupCard.tint, size: 18)
                .opacity(last ? 0.35 : 1)
                .help(last ? "每组至少留一份" : "")
            VStack(alignment: .leading, spacing: 1) {
                Text(member.folder).font(.rounded(12.5, .semibold)).foregroundStyle(.dim(0.94))
                    .strikethrough(checked, color: .white.opacity(0.7))
                    .lineLimit(1).truncationMode(.middle)
                    .contentTransition(.identity)
                    .opacity(checked ? 0.72 : 1)
                Text(member.name == title ? member.dateText : "\(member.name) · \(member.dateText)")
                    .font(.rounded(11)).foregroundStyle(.onPanel).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if isKeeper { tag("保留", FileBadge.keep.color, FileBadge.keep.help) }
            if isClone { tag("克隆", FileBadge.clone.color, "和保留的那份共用磁盘空间，移走几乎省不了空间") }
            if member.links > 1 { tag("硬链接", FileBadge.hardlink.color, linkHelp) }
            Text(Bytes.format(member.bytes)).font(.rounded(12, .medium)).monospacedDigit().foregroundStyle(.onPanel)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.white.opacity(isKeeper ? 0.09 : hover ? 0.08 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(focused ? .white.opacity(0.85) : isKeeper ? FileBadge.keep.color.opacity(0.4) : .clear, lineWidth: focused ? 2 : 1))
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .named(ToolHost.space)) { p in
            actions.toggle(member, CGRect(x: p.x - 50, y: p.y - 13, width: 100, height: 26))
        }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("快速查看") { actions.preview(member) }
            Button("在访达中显示") { ListActions.reveal(member.path) }
            Button("拷贝路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(member.path, forType: .string)
            }
            Divider()
            Button("保留这一份") { actions.keep(member) }.disabled(isKeeper)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(isKeeper ? "保留" : isClone ? "克隆" : "副本")，在 \(member.folder)，\(member.name)，\(member.dateText)")
        .accessibilityValue(checked ? "已勾选" : "未勾选")
        .accessibilityHint(last ? "每组至少留一份" : "按回车加入或移出移走篮，按 K 改成保留这一份")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { actions.toggle(member, nil) }
        .accessibilityAction(named: "保留这一份") { actions.keep(member) }
        .accessibilityAction(named: "快速查看") { actions.preview(member) }
    }

    private var linkHelp: String {
        let others = member.linkPaths.prefix(3).map { ToolEnv.abbreviate($0) }.joined(separator: "\n")
        return "还有别的链接指向它，移走省不了空间" + (others.isEmpty ? "" : "\n" + others)
    }

    private func tag(_ text: String, _ color: Color, _ help: String) -> some View {
        Text(text).font(.rounded(10.5, .semibold)).foregroundStyle(color)
            .padding(.horizontal, 7).frame(height: 18)
            .background(Capsule().fill(color.opacity(0.14)))
            .help(help)
    }
}

/// 「核对中」的一组：虚线框，不能操作。
struct PendingTwinCard: View {
    var twin: PendingTwin

    var body: some View {
        HStack(spacing: 16) {
            TwinStack(path: nil, count: twin.count, fanned: false).opacity(0.55).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(twin.name).font(.rounded(14, .medium)).foregroundStyle(.dim(0.8)).lineLimit(1).truncationMode(.middle)
                Text("\(twin.count.formatted()) 份 · 每份 \(Bytes.format(twin.len))").font(.rounded(12)).foregroundStyle(.onPanel)
            }
            Spacer(minLength: 8)
            Text("核对中…").font(.rounded(12, .medium)).foregroundStyle(.onPanel)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(0.025)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(.white.opacity(0.24), style: StrokeStyle(lineWidth: 1, dash: [5, 5])))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(twin.name)，\(twin.count.formatted()) 份，还在核对")
    }
}

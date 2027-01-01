import SwiftUI

// 侧栏的一行。两部分（智能清理、分类、工具页）共用同一个 selectionNS，选中背景的 matchedGeometryEffect 能在分组之间滑动。

struct SidebarRow: View {
    let item: SidebarItem
    var symbol: String
    var tint: Color
    var title: String
    /// 行尾的数字（大小、个数）。nil 或空串时不显示。
    var trailing: String?
    /// 刚清理干净了：行尾打一个勾。
    var done = false
    var selectionNS: Namespace.ID
    /// 分类行缩进 10 pt、字号 12.5。
    var indent: CGFloat = 0
    var fontSize: CGFloat = 13.5
    /// 现在不能进（例如清理中的分类行）：变暗、点不动。
    var locked = false
    @Environment(CleanerModel.self) private var model
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        let selected = model.selection == item
        Button {
            guard model.selection != item else { return }
            Sound.play(.click, volume: 0.7)
            withAnimation(.hit) { model.selection = item }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: fontSize - 0.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 20)
                    .modifier(Bounce(trigger: selected))
                Text(title)
                    .font(.rounded(fontSize, selected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(selected || highContrast ? 1 : 0.78))
                    .lineLimit(1)
                    .fixedSize()
                    // 字重直接换，不渐变：渐变的每一帧都要重新算一遍字形轮廓，正好挤在换页那几帧里，而半粗和中等粗细差得很少
                    .transaction(value: selected) { $0.animation = nil }
                Spacer(minLength: 4)
                if let trailing, !trailing.isEmpty {
                    Text(trailing)
                        .font(.rounded(11.5, .medium))
                        .foregroundStyle(.dim(0.5))
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(.numericText())
                        .gpuText(margin: 4)
                        .transition(.pop(0.6, .trailing))
                } else if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color(hex: 0x6EE7B7))
                        .transition(.pop(0.6, .trailing))
                }
            }
            .padding(.leading, 12 + indent)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(0.13))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.12), lineWidth: 1))
                        .slidingMark("selection", in: selectionNS)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 键盘焦点框和选中底色用同一个圆角
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
        // .plain 样式禁用时系统会自己变暗，不要再叠透明度：叠两层对比度只剩不到 2:1，看不清
        .disabled(locked)
        .animation(.hit, value: trailing)
        .accessibilityLabel(title + (trailing.map { "，\($0)" } ?? "") + (done ? "，刚清理了" : ""))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .id(item) // SidebarScroll 按它滚到选中的那一行
    }
}

/// 侧栏分组标题（「分类」「空间」「应用」）。
struct SidebarHeading: View {
    var title: String

    var body: some View {
        Text(title)
            .font(.rounded(11, .semibold))
            .foregroundStyle(.dim(0.5))
            .padding(.top, 10)
            .padding(.bottom, 4)
            .padding(.horizontal, 12)
            .accessibilityAddTraits(.isHeader)
    }
}

import SwiftUI

// 大件旧物和重影文件共用的筛选控件：分段胶囊、开关胶囊、自动换行的一排。

/// 分段胶囊：选中的底块在选项之间滑动（.hitShort）。
struct PillPicker<Value: Hashable>: View {
    struct Option: Identifiable {
        var value: Value
        var title: String
        var symbol: String?
        var help: String?
        var id: Value { value }

        init(_ value: Value, _ title: String, symbol: String? = nil, help: String? = nil) {
            self.value = value
            self.title = title
            self.symbol = symbol
            self.help = help
        }
    }

    /// 这一组是什么（只给 VoiceOver 念）。
    var label: String
    var options: [Option]
    var selection: Value
    var tint: Color
    var large = false
    /// 只显示图标。
    var iconOnly = false
    var onSelect: (Value) -> Void
    @Namespace private var ns
    @State private var hover: Value?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { o in
                let on = o.value == selection
                Button {
                    guard !on else { return }
                    Sound.play(.click, volume: 0.6)
                    onSelect(o.value)
                } label: {
                    HStack(spacing: 6) {
                        if let s = o.symbol { Image(systemName: s).font(.system(size: large ? 12 : 11, weight: .semibold)) }
                        if !iconOnly { Text(o.title).font(.rounded(large ? 13 : 12, .semibold)).lineLimit(1).fixedSize() }
                    }
                    .foregroundStyle(.dim(on ? 1 : (hover == o.value ? 0.92 : 0.68)))
                    .padding(.horizontal, large ? 16 : 10)
                    .frame(height: large ? 30 : 24)
                    .background {
                        if on {
                            Capsule().fill(tint.opacity(0.34))
                                .overlay(Capsule().strokeBorder(.white.opacity(0.26), lineWidth: 1))
                                .slidingMark("on", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 ? o.value : (hover == o.value ? nil : hover) }
                .help(o.help ?? (iconOnly ? o.title : ""))
                .accessibilityLabel("\(label)：\(o.title)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.24)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 1))
        .animation(.hitShort, value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// 开关胶囊：「包括资源库」这类。
struct ToggleChip: View {
    var title: String
    var on: Bool
    var tint: Color
    var help: String
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button {
            Sound.play(.click, volume: 0.6)
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(on ? AnyShapeStyle(tint) : AnyShapeStyle(.dim(0.55)))
                Text(title).font(.rounded(12, .medium)).lineLimit(1).fixedSize()
            }
            .foregroundStyle(.dim(on ? 1 : (hover ? 0.92 : 0.7)))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Capsule().fill(on ? tint.opacity(0.2) : .white.opacity(hover ? 0.1 : 0.05)))
            .overlay(Capsule().strokeBorder(on ? tint.opacity(0.55) : .white.opacity(0.12), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.hitShort, value: on)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "打开" : "关闭")
        .accessibilityHint(help)
    }
}

/// 小的文字按钮（「勾选这一组」「显示全部」）。
struct QuietButtonStyle: ButtonStyle {
    var tint: Color = .white

    func makeBody(configuration: Configuration) -> some View { Quiet(configuration: configuration, tint: tint) }

    private struct Quiet: View {
        let configuration: Configuration
        let tint: Color
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.rounded(12, .semibold))
                .foregroundStyle(.dim(hover ? 1 : 0.85))
                .lineLimit(1)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(tint.opacity(hover ? 0.3 : 0.17)))
                .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 1))
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .opacity(enabled ? 1 : 0.4)
                .animation(.snappySpring, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// 列表外面的「全选」：圈跟着勾了多少变，点一下全勾上，已经全勾着就全去掉。
struct SelectAllButton: View {
    var check: CategoryState.Check
    var title = "全选"
    var tint: Color
    var help = ""
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                CheckCircle(state: check, tint: tint, size: 15)
                Text(check == .on ? "全部不选" : title).monospacedDigit()
            }
        }
        .buttonStyle(QuietButtonStyle(tint: tint))
        .help(help)
        .accessibilityValue(check == .on ? "全勾着" : check == .off ? "一项没勾" : "勾了一部分")
    }
}

extension CategoryState.Check {
    /// 一串勾没勾合成一个圈。看到两种就不再往下数。
    init(_ marks: some Sequence<Bool>) {
        var on = false, off = false
        for m in marks {
            if m { on = true } else { off = true }
            if on && off { self = .mixed; return }
        }
        self = on ? .on : .off
    }
}

/// 从左往右排，放不下就换行。
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let r = arrange(proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? r.width, height: r.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(bounds.width, subviews)
        for (v, p) in zip(subviews, r.points) {
            v.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), anchor: .topLeading, proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width + 0.5 {
                x = 0
                y += line + lineSpacing
                line = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            line = max(line, s.height)
            widest = max(widest, x - spacing)
        }
        return (points, widest, y + line)
    }
}

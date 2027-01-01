import SwiftUI

// 按类型分段的横条：每段的宽度按字节数，点一段就只看这个类型，再点一次看全部。
// 下面一排胶囊是同样的数据写成字：既是图例，也给 VoiceOver 和看不清颜色的人用。悬停在哪边，两边一起亮。

/// 大件旧物的类型（和 kinds.rs 的 bulky_kind 一一对应）。顺序固定，颜色跟着类型走，不跟着名次走。
enum BulkyKind: String, CaseIterable, Identifiable, Sendable {
    case video, installer, archive, vm, raw, audio, package, other

    var id: String { rawValue }

    init(engine: String) { self = BulkyKind(rawValue: engine) ?? .other }

    var title: String {
        switch self {
        case .video: return "视频"
        case .installer: return "安装包与映像"
        case .archive: return "压缩包"
        case .vm: return "虚拟机"
        case .raw: return "相机原片"
        case .audio: return "音频"
        case .package: return "应用与资料包"
        case .other: return "其他"
        }
    }

    var symbol: String {
        switch self {
        case .video: return "film.fill"
        case .installer: return "opticaldisc.fill"
        case .archive: return "archivebox.fill"
        case .vm: return "cpu.fill"
        case .raw: return "camera.aperture"
        case .audio: return "waveform"
        case .package: return "shippingbox.fill"
        case .other: return "doc.fill"
        }
    }

    /// 七种颜色按相邻段核对过色弱区分度（深色底，最差的一对 ΔE 8.4）；「其他」用灰色。段之间留 2 pt 缝，下面另有文字。
    var color: Color {
        switch self {
        case .video: return Color(hex: 0x3987E5)
        case .installer: return Color(hex: 0xD95926)
        case .archive: return Color(hex: 0x199E70)
        case .vm: return Color(hex: 0xC98500)
        case .raw: return Color(hex: 0xD55181)
        case .audio: return Color(hex: 0x008300)
        case .package: return Color(hex: 0x9085E9)
        case .other: return Color(hex: 0x7C8A99)
        }
    }
}

/// 一个类型的合计（套用了大小和时间筛选，没套用类型筛选）。
struct KindTotal: Equatable, Sendable, Identifiable {
    var kind: BulkyKind
    var count = 0
    var bytes: Int64 = 0
    var id: BulkyKind { kind }
}

struct TypeBar: View {
    var totals: [KindTotal]
    var selected: BulkyKind?
    var onSelect: (BulkyKind?) -> Void
    @State private var hover: BulkyKind?

    private static let gap: CGFloat = 2
    private static let minWidth: CGFloat = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { geo in
                let spans = Self.layout(totals, width: geo.size.width)
                ZStack(alignment: .leading) {
                    ForEach(totals) { t in
                        let s = spans[t.kind] ?? (0, 0)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(t.kind.color)
                            .overlay(alignment: .top) {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(LinearGradient(colors: [.white.opacity(0.3), .clear], startPoint: .top, endPoint: .center))
                            }
                            .opacity(opacity(t.kind))
                            .frame(width: s.width, height: hover == t.kind || selected == t.kind ? 16 : 12)
                            // 命中区域比段本身高，窄的也好点
                            .frame(height: 24)
                            .contentShape(Rectangle())
                            .onTapGesture { pick(t.kind) }
                            .onHover { set(t.kind, $0) }
                            .help("\(t.kind.title) · \(t.count.formatted()) 项 · \(Bytes.format(t.bytes))")
                            .offset(x: s.x)
                            .opacity(t.bytes > 0 ? 1 : 0)
                            .allowsHitTesting(t.bytes > 0)
                    }
                }
                .frame(width: geo.size.width, height: 24, alignment: .leading)
            }
            .frame(height: 24)
            .accessibilityHidden(true) // 下面那排胶囊说的是同一件事

            FlowRow {
                ForEach(totals.filter { $0.count > 0 || $0.kind == selected }) { t in chip(t) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("按类型筛选")
        }
        .animation(.hitShort, value: totals)
        .animation(.hitShort, value: selected)
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func chip(_ t: KindTotal) -> some View {
        let on = selected == t.kind
        return Button { pick(t.kind) } label: {
            HStack(spacing: 6) {
                Circle().fill(t.kind.color).frame(width: 8, height: 8)
                Text(t.kind.title).font(.rounded(12, .semibold)).foregroundStyle(.dim(0.92))
                Text(Bytes.format(t.bytes)).font(.rounded(11.5, .medium)).monospacedDigit().foregroundStyle(.onPanel)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(Capsule().fill(.white.opacity(on ? 0.2 : (hover == t.kind ? 0.13 : 0.06))))
            .overlay(Capsule().strokeBorder(.white.opacity(on ? 0.5 : 0.1), lineWidth: 1))
            .opacity(selected == nil || on || hover == t.kind ? 1 : 0.6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { set(t.kind, $0) }
        .help(on ? "看全部类型" : "只看\(t.kind.title)")
        .accessibilityLabel("\(t.kind.title)，\(t.count.formatted()) 项，\(Bytes.format(t.bytes))")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func opacity(_ k: BulkyKind) -> Double {
        if let selected { return selected == k ? 1 : (hover == k ? 0.6 : 0.26) }
        return hover == nil || hover == k ? 0.92 : 0.5
    }

    private func set(_ k: BulkyKind, _ inside: Bool) {
        if inside { hover = k } else if hover == k { hover = nil }
    }

    private func pick(_ k: BulkyKind) {
        Sound.play(.click, volume: 0.6)
        onSelect(selected == k ? nil : k)
    }

    /// 各段的位置和宽度。很小的类型也至少留 7 pt（看得见、点得到），多占的从大的那些里按比例扣。
    static func layout(_ totals: [KindTotal], width: CGFloat) -> [BulkyKind: (x: CGFloat, width: CGFloat)] {
        let live = totals.filter { $0.bytes > 0 }
        let sum = CGFloat(live.reduce(Int64(0)) { $0 + $1.bytes })
        guard sum > 0, width > 0 else { return [:] }
        let room = max(0, width - gap * CGFloat(live.count - 1))
        let raw = live.map { room * CGFloat($0.bytes) / sum }
        let small = raw.filter { $0 < minWidth }
        let bigSum = raw.filter { $0 >= minWidth }.reduce(0, +)
        let left = max(0, room - minWidth * CGFloat(small.count))
        var out: [BulkyKind: (x: CGFloat, width: CGFloat)] = [:]
        var x: CGFloat = 0
        for (t, w) in zip(live, raw) {
            let ww = w < minWidth ? min(minWidth, room / CGFloat(live.count)) : left * w / max(bigSum, 1)
            out[t.kind] = (x, ww)
            x += ww + gap
        }
        return out
    }
}

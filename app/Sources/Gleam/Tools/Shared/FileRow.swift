import AppKit
import SwiftUI

// 大件旧物和重影文件共用的一行：
// 勾选圈、缩略图、名字、所在文件夹（~ 缩写）、日期（写明是「上次打开」还是「上次修改」）、大小，以及角标。
// 行视图是 Equatable 的：勾一行时只重算这一行。首屏的 14 行依次滑进来（每行 30 ms），往下滚才出现的行直接就在。

/// 行尾的小角标。
enum FileBadge: String, Hashable, Sendable {
    case cloud, inUse, hardlink, package, clone, keep, inBasket

    var title: String {
        switch self {
        case .cloud: return "云端"
        case .inUse: return "正在使用"
        case .hardlink: return "硬链接"
        case .package: return "包"
        case .clone: return "克隆"
        case .keep: return "保留"
        case .inBasket: return "在篮子里"
        }
    }

    var symbol: String {
        switch self {
        case .cloud: return "icloud"
        case .inUse: return "bolt.fill"
        case .hardlink: return "link"
        case .package: return "shippingbox"
        case .clone: return "square.on.square.dashed"
        case .keep: return "crown.fill"
        case .inBasket: return "tray.full.fill"
        }
    }

    var color: Color {
        switch self {
        case .inUse: return Color(hex: 0xFCD34D)
        case .keep: return Color(hex: 0xFDE68A)
        case .clone, .hardlink: return Color(hex: 0x93C5FD)
        default: return .white.opacity(0.7)
        }
    }

    var help: String {
        switch self {
        case .cloud: return "在 iCloud 云盘或其他云盘里"
        case .inUse: return "有程序正打开着它"
        case .hardlink: return "还有别的链接指向它，移走省不了空间"
        case .package: return "应用或资料库包，整体算一项"
        case .clone: return "和保留的那份共用磁盘空间，移走几乎省不了空间"
        case .keep: return "这一份会保留"
        case .inBasket: return "已经放进移走篮"
        }
    }
}

/// 一行要显示的东西（值类型，比较它就知道要不要重画）。
struct FileRowModel: Equatable, Identifiable, Sendable {
    var path: String
    var name: String
    var bytes: Int64
    /// 「上次打开 1 年前」「上次修改 2 年前」：由页面按自己的数据拼好。
    var dateText: String
    var symbol: String = "doc.fill"
    var badges: [FileBadge] = []
    var checked = false
    /// 不能勾时的原因（勾选圈变灰，悬停显示原因）。
    var disabledReason: String?
    /// 显示缩略图（列表很长时只给前面的行）。
    var showsThumbnail = true

    var id: String { path }
    var folder: String { ToolEnv.folder(of: path) }
}

struct FileRow: View, Equatable {
    var row: FileRowModel
    var tint: Color
    /// 在列表里的位置：只有前 14 行做入场动画。
    var index: Int
    /// 键盘焦点在这一行上。
    var focused = false
    /// 点一行：切换勾选。参数是点击处附近的一小块（在 ToolHost.space 里），可以直接交给 MoveBasket 当飞行起点。
    var toggle: (CGRect?) -> Void
    var reveal: () -> Void
    var quickLook: () -> Void
    /// 右键菜单里额外的项（例如「在空间星图中定位」）。
    var extraMenu: [(title: String, action: () -> Void)] = []

    /// 缩略图 34，上下各 8。
    static let height: CGFloat = 50
    @State private var hover = false
    @State private var appeared: Bool
    @Environment(\.reduceMotion) private var reduceMotion

    init(row: FileRowModel, tint: Color, index: Int, focused: Bool = false, toggle: @escaping (CGRect?) -> Void,
         reveal: @escaping () -> Void, quickLook: @escaping () -> Void,
         extraMenu: [(title: String, action: () -> Void)] = []) {
        self.row = row
        self.tint = tint
        self.index = index
        self.focused = focused
        self.toggle = toggle
        self.reveal = reveal
        self.quickLook = quickLook
        self.extraMenu = extraMenu
        _appeared = State(initialValue: index >= 14)
    }

    /// 闭包每次都是新的，不比较；row 和焦点一样就等价。
    nonisolated static func == (a: FileRow, b: FileRow) -> Bool {
        a.row == b.row && a.index == b.index && a.focused == b.focused
    }

    var body: some View {
        HStack(spacing: 12) {
            CheckCircle(state: row.checked ? .on : .off, tint: row.disabledReason == nil ? tint : .gray, size: 20)
                .opacity(row.disabledReason == nil ? 1 : 0.45)
                .help(row.disabledReason ?? "")
            if row.showsThumbnail {
                ThumbnailView(path: row.path, side: 34, symbol: row.symbol, tint: tint)
            } else {
                Image(systemName: row.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(0.16)))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.rounded(13.5, .semibold))
                    .foregroundStyle(.dim(row.checked ? 1 : 0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(row.folder).lineLimit(1).truncationMode(.middle)
                    if !row.dateText.isEmpty {
                        Text("·")
                        Text(row.dateText).lineLimit(1).fixedSize()
                    }
                }
                .font(.rounded(11))
                .foregroundStyle(.onPanel)
            }
            Spacer(minLength: 8)
            ForEach(row.badges, id: \.self) { b in
                Label(b.title, systemImage: b.symbol)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(b.color)
                    .frame(width: 22, height: 20)
                    .background(Capsule().fill(.white.opacity(0.07)))
                    .help(b.help)
            }
            Text(Bytes.format(row.bytes))
                .font(.rounded(13, .semibold))
                .monospacedDigit()
                .foregroundStyle(.dim(row.checked ? 0.95 : 0.68))
                .frame(minWidth: 74, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(row.checked ? 0.09 : (hover ? 0.08 : 0.04)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(focused ? .white.opacity(0.85) : (row.checked ? tint.opacity(0.45) : .clear),
                              lineWidth: focused ? 2 : 1)
        )
        .contentShape(Rectangle())
        // 不挂双击：挂了之后单击要等双击判定超时才生效，点起来会慢半拍。快速查看用空格或右键菜单。
        .onTapGesture(coordinateSpace: .named(ToolHost.space)) { p in
            toggle(CGRect(x: p.x - 50, y: p.y - 13, width: 100, height: 26))
        }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .slab(Self.height)
        .contextMenu {
            Button("快速查看", action: quickLook)
            Button("在访达中显示", action: reveal)
            Button("拷贝路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.path, forType: .string)
            }
            if !extraMenu.isEmpty {
                Divider()
                ForEach(Array(extraMenu.enumerated()), id: \.offset) { _, m in Button(m.title, action: m.action) }
            }
        }
        // 先把整行合成一层再淡入（同 ItemRow：不合成的话透明度会落到每段文字上，逐帧重画很贵）
        .compositingGroup()
        .opacity(appeared ? 1 : 0)
        .offset(x: appeared || reduceMotion ? 0 : 18)
        .onAppear {
            guard !appeared else { return }
            withAnimation(.hit.delay(Double(index) * 0.03)) { appeared = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityValue(row.checked ? "已勾选" : "未勾选")
        .accessibilityHint(row.disabledReason ?? "按空格快速查看，按回车加入或移出移走篮")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle(nil) }
        .accessibilityAction(named: "快速查看", quickLook)
        .accessibilityAction(named: "在访达中显示", reveal)
    }

    private var accessibilityText: String {
        var parts = [row.name, Bytes.format(row.bytes)]
        if !row.dateText.isEmpty { parts.append(row.dateText) }
        parts.append("在 \(row.folder)")
        parts += row.badges.map(\.title)
        return parts.joined(separator: "，")
    }

    /// 移到废纸篓时行的退场：先向右滑出 12 pt，再收起高度（配合 .hit，在 sink 的打点开始）。
    static var removal: ShiftTransition {
        .shift(from: CGSize(width: -18, height: 0), to: CGSize(width: 12, height: 0), toScale: 0.98, anchor: .leading)
    }
}

/// 「上次打开 1 年前」这类相对时间。kind 写明是哪一种日期。
enum RelativeDate {
    enum Kind { case opened, modified, added }

    static func text(_ date: Date?, kind: Kind, now: Date = Date()) -> String {
        guard let date, date.timeIntervalSince1970 > 0 else { return "" }
        let prefix: String
        switch kind {
        case .opened: prefix = "上次打开"
        case .modified: prefix = "上次修改"
        case .added: prefix = "放入"
        }
        return prefix + " " + ago(date, now: now)
    }

    /// 按日历上隔了几天算：昨晚的到了今天早上就是「昨天」。以后的日期照实写出来。
    static func ago(_ date: Date, now: Date = Date(), zone: TimeZone = .current) -> String {
        let days = day(now, zone) - day(date, zone)
        if days < 0 { return date.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN"))) }
        if days < 1 { return "今天" }
        if days < 2 { return "昨天" }
        if days < 30 { return "\(days) 天前" }
        if days < 365 { return "\(days / 30) 个月前" }
        return "\(days / 365) 年前"
    }

    /// 当地的第几天。几千行都要算，不用 Calendar（慢一个数量级）。
    private static func day(_ d: Date, _ zone: TimeZone) -> Int {
        Int(((d.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: d))) / 86_400).rounded(.down))
    }
}

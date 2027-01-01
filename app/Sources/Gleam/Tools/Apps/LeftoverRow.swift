import SwiftUI

// 残留的分类、说明文字，以及明细里的一行。
// 行的外观只看值类型 LeftoverRowModel，勾一项时只重画这一行。

/// 应用与残留、开机自启两页的次要文字颜色。单独放一处：合进主干后把 secondary 换成 `DimWhite(opacity: 0.7)`，
/// 「增强对比度」就能一起生效。
enum ToolInk {
    static let secondary = DimWhite(opacity: 0.7)
    static let amber = Color(hex: 0xFBBF24)
}

/// 残留按类别分组：几个 kind 归成一类（HTTPStorages、WebKit、Cookies 都是「网页数据」）。
enum LeftoverCategory: Int, CaseIterable, Identifiable, Sendable {
    case support, cache, prefs, container, group, window, web, logs, scripts, agent

    var id: Int { rawValue }

    init(kind: String) {
        switch kind {
        case "cache": self = .cache
        case "prefs", "byhost_prefs": self = .prefs
        case "container": self = .container
        case "group_container": self = .group
        case "saved_state": self = .window
        case "http_storage", "webkit", "cookies": self = .web
        case "logs": self = .logs
        case "scripts": self = .scripts
        case "launch_agent": self = .agent
        default: self = .support
        }
    }

    var title: String {
        switch self {
        case .support: return "应用支持"
        case .cache: return "缓存"
        case .prefs: return "偏好设置"
        case .container: return "沙盒容器"
        case .group: return "共享容器"
        case .window: return "保存的窗口状态"
        case .web: return "网页数据"
        case .logs: return "日志"
        case .scripts: return "脚本"
        case .agent: return "启动项"
        }
    }

    var symbol: String {
        switch self {
        case .support: return "folder.fill"
        case .cache: return "bolt.fill"
        case .prefs: return "slider.horizontal.3"
        case .container: return "shippingbox.fill"
        case .group: return "square.on.square.fill"
        case .window: return "macwindow"
        case .web: return "globe"
        case .logs: return "doc.text.fill"
        case .scripts: return "curlybraces"
        case .agent: return "power"
        }
    }

    /// 「只重置数据」时默认勾上的：清掉它们相当于恢复出厂，不会丢作品。
    var resetByDefault: Bool {
        switch self {
        case .cache, .prefs, .window, .web, .logs: return true
        default: return false
        }
    }

    /// 重置时默认不勾的理由。
    var resetCaution: String? {
        switch self {
        case .support: return "可能有数据库、工程或账号数据"
        case .container: return "里面可能有文稿和账号数据"
        case .group: return "可能和其他应用共用"
        case .scripts: return "可能有你自己写的脚本"
        default: return nil
        }
    }
}

extension Leftover {
    /// 没有完全磁盘访问权限，量不到它多大：bytes 是 0，不能当真。
    var sizeHidden: Bool { note == "needs_fda" }
}

/// 明细里的一行要显示的东西。
struct LeftoverRowModel: Equatable, Identifiable {
    var item: Leftover
    var category: LeftoverCategory
    /// 为什么没有默认勾上。
    var reason: String?
    var checked: Bool
    var focused = false

    var id: String { item.path }
    var name: String { (item.path as NSString).lastPathComponent }
    var sure: Bool { item.confidence == "high" }
    /// 没有完全磁盘访问权限时，其他应用的容器量不到大小。
    var sizeText: String { item.sizeHidden ? "看不到大小" : Bytes.format(item.bytes) }

    /// 引擎给的 note 和匹配方式，换成一句话。copy：同一个应用的另一份放在哪个文件夹。
    static func reason(_ it: Leftover, appID: String, copy: String? = nil, name: (String) -> String?) -> String? {
        if let n = it.note {
            // 放程序数据的文件夹里也可能有用户自己的工程（引擎看文件夹名字和扩展名认出来的）
            if n == "has_documents" { return it.kind == "support" ? "可能有你的工程或文稿" : "里面有文稿" }
            if n == "has_secrets" { return "可能有密码库或钱包" }
            if n == "needs_fda" { return "没有完全磁盘访问权限" }
            if n.hasPrefix("shared_with:") {
                let id = String(n.dropFirst("shared_with:".count))
                if id.caseInsensitiveCompare(appID) == .orderedSame { return copy.map { "\($0) 里还有一份在用" } ?? "还装着另一份" }
                return "和 \(name(id) ?? id) 共用"
            }
        }
        switch it.match {
        case "name": return "只是名字相同"
        case "group": return "可能和其他应用共用"
        default: return it.confidence == "high" ? nil : "拿不准是不是它的"
        }
    }
}

extension View {
    /// 列表里能点的一行：里面的文字、圆角底、描边都不参与点按判断，整行只留一个矩形。
    /// 列表滚动或增减行的时候，SwiftUI 每帧都要把这些形状的轮廓算一遍（悬停、窗口拖动区域），行一多就掉帧。
    /// geometryGroup：行移动时只动这一行，不逐个重算里面的位置。
    func tappableRow() -> some View {
        allowsHitTesting(false).contentShape(Rectangle()).geometryGroup()
    }
}

struct LeftoverRow: View, Equatable {
    var row: LeftoverRowModel
    var tint: Color
    var toggle: () -> Void
    var reveal: () -> Void
    @State private var hover = false

    /// 闭包每次都是新的，不比较。
    nonisolated static func == (a: LeftoverRow, b: LeftoverRow) -> Bool { a.row == b.row && a.tint == b.tint }

    var body: some View {
        HStack(spacing: 10) {
            CheckCircle(state: row.checked ? .on : .off, tint: tint, size: 17)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name)
                    .font(.rounded(12.5, .medium))
                    .foregroundStyle(.dim(row.checked ? 1 : 0.82))
                    .lineLimit(1).truncationMode(.middle)
                Text(ToolEnv.folder(of: row.item.path))
                    .font(.rounded(10.5))
                    .foregroundStyle(ToolInk.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            if let r = row.reason {
                Text(r)
                    .font(.rounded(10.5, .medium))
                    .foregroundStyle(ToolInk.amber)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(Capsule().fill(ToolInk.amber.opacity(0.14)))
                    .fixedSize()
            }
            if !row.sure {
                Text("可能相关")
                    .font(.rounded(10.5, .medium))
                    .foregroundStyle(ToolInk.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(Capsule().fill(.white.opacity(0.08)))
                    .fixedSize()
            }
            Text(row.sizeText)
                .font(.rounded(12, .semibold)).monospacedDigit()
                .foregroundStyle(.dim(row.checked ? 0.95 : 0.7))
                .frame(minWidth: 62, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(.white.opacity(hover ? 0.09 : row.checked ? 0.06 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(.white.opacity(row.focused ? 0.85 : 0), lineWidth: 2))
        .tappableRow()
        .onTapGesture(perform: toggle)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("在访达中显示", action: reveal)
            Button("拷贝路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.item.path, forType: .string)
            }
        }
        .help(row.item.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityValue(row.checked ? "已勾选" : "未勾选")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, toggle)
        .accessibilityAction(named: "在访达中显示", reveal)
    }

    /// 「偏好设置，确定相关，12 KB」
    private var spoken: String {
        [row.category.title, row.sure ? "确定相关" : "可能相关", row.reason, row.sizeText, row.name]
            .compactMap { $0 }.joined(separator: "，")
    }
}

/// 一个类别：标题、合计，下面是这一类的各项。
/// 正在移走的行原地滑走、淡出，高度先不变：一行行地收高度，每帧都要重排整个面板；全部移走之后再一次收拢。
struct LeftoverGroup: View {
    var category: LeftoverCategory
    var rows: [LeftoverRowModel]
    var tint: Color
    /// 正在滑走的路径（卸载、重置进行中）。
    var folded: Set<String>
    var toggle: (LeftoverRowModel) -> Void
    var reveal: (LeftoverRowModel) -> Void
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let allGone = rows.allSatisfy { folded.contains($0.id) }
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Image(systemName: category.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 16)
                Text(category.title).font(.rounded(11.5, .semibold)).foregroundStyle(.dim(0.85))
                Spacer()
                if rows.count > 1 {
                    Text(Bytes.format(rows.reduce(0) { $0 + $1.item.bytes }))
                        .font(.rounded(11, .medium)).monospacedDigit().foregroundStyle(ToolInk.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 1)
            .opacity(allGone ? 0 : 1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(rows) { r in
                let gone = folded.contains(r.id)
                LeftoverRow(row: r, tint: tint, toggle: { toggle(r) }, reveal: { reveal(r) })
                    .equatable()
                    .id(r.id)
                    .opacity(gone ? 0 : 1)
                    .offset(x: gone && !reduceMotion ? 16 : 0)
                    .transition(.opacity)
            }
        }
        .padding(4)
        .padding(.bottom, 2)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.black.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(.white.opacity(0.07)).allowsHitTesting(false))
        .opacity(allGone ? 0.35 : 1)
        .transition(.pop(0.98, .top))
    }
}

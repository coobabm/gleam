import SwiftUI

// 侧栏里新的两组：「空间」（空间星图、大件旧物、重影文件）和「应用」（应用与残留、开机自启）。
// 行尾的数字来自 ToolsModel.badge(for:)。

struct ToolsSidebarSection: View {
    var selectionNS: Namespace.ID
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(["空间", "应用"], id: \.self) { group in
                SidebarHeading(title: group)
                ForEach(ToolPage.allCases.filter { $0.group == group }, id: \.self) { p in
                    SidebarRow(item: .tool(p), symbol: p.symbol, tint: p.tint, title: p.title,
                               trailing: tools.badge(for: p), selectionNS: selectionNS)
                }
            }
        }
    }
}

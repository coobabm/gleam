import SwiftUI

// 右侧的工具页容器。
//
// - 按 page 挂上各工具页的视图。
// - 底部浮层：撤销提示 + 移走篮（ToolDock），飞行的筹码（BasketFlightLayer）。
// - 「移到废纸篓？」确认表单、「移走记录」面板都从这里弹出。
// - 只有当前选中的工具页挂在视图树上；离开时它的 TimelineView 随之卸载，数据留在 ToolsModel 里。

struct ToolHost: View {
    /// 飞行动画和篮子位置共用的坐标空间。页面传给 MoveBasket 的来源矩形要在这个空间里量。
    static let space = "gleam.toolHost"

    let page: ToolPage
    @Environment(ToolsModel.self) private var tools
    @Environment(CleanerModel.self) private var model

    var body: some View {
        @Bindable var trash = tools.trash
        @Bindable var tools = tools
        GeometryReader { geo in
            pageBody
                .frame(width: geo.size.width, height: geo.size.height)
                .overlay(alignment: .bottom) { ToolDock(tint: page.palette.glow) }
                .overlay { BasketFlightLayer() }
                .onAppear { placeDock(geo.size) }
                .onChange(of: geo.size) { _, s in placeDock(s) }
        }
        .coordinateSpace(.named(Self.space))
        .background(QuickLookAnchor())
        .modifier(UndoKey())
        .sheet(item: $trash.pending, onDismiss: { tools.trash.cancel() }) { req in
            // 平时就是 TrashConfirmSheet；视频工程的项还要核对和追问，在同一张表单里换内容
            TrashSheetContent(request: req, trash: tools.trash, tint: page.palette.glow)
        }
        .sheet(isPresented: $tools.showHistory) {
            HistorySheet().environment(tools)
        }
        .onAppear { tools.pageAppeared(page) }
        .onDisappear { tools.pageDisappeared(page) }
    }

    @ViewBuilder
    private var pageBody: some View {
        switch page {
        case .atlas: AtlasScreen()
        case .bulky: BulkyView()
        case .twins: TwinsView()
        case .apps: AppsView()
        case .startup: StartupView()
        case .video: VideoView()
        }
    }

    /// 篮子还没出现时，飞行的终点先按底部正中估一个（篮子出现后会写入实际位置）。
    private func placeDock(_ size: CGSize) {
        guard tools.basket.isEmpty else { return }
        tools.basket.anchor = CGRect(x: size.width / 2 - 190, y: size.height - 22 - 52, width: 380, height: 52)
    }
}

/// ⌘Z 把最近移走的那一批放回去，提示条收起以后也管用。只在工具页上：智能清理是永久删除，
/// 在那一页按 ⌘Z 却放回了别的东西，会让人以为清理也能撤销。
/// 不靠菜单里那一条的快捷键：系统自己的「撤销」也是 ⌘Z，排在前面，灰着也照样把按键吞掉。
private struct UndoKey: ViewModifier {
    @Environment(ToolsModel.self) private var tools

    func body(content: Content) -> some View {
        content.onCommandKey("z", enabled: tools.canUndoNow, afterTyping: true) {
            Task { await tools.undo.undo() }
        }
    }
}

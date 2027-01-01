import AppKit
import SwiftUI

// 菜单命令。在 GleamApp 的 `.commands` 里挂上：
//   CommandMenu("清理") { ScanMenuItems(model: model, tools: tools) { 原来的「开始扫描」「停止」两个按钮 } }
//   ToolCommands(model: model, tools: tools)            新菜单「前往」，和「编辑」里的「撤销移走…」
// ⌘R 要跟着页面走：startScan() 会强制把页面切回总览，在星图页按 ⌘R 却被拉回首页会让人意外。
//
// 菜单项都放在 View 里，不直接写在 Commands.body 里：Commands.body 读 @Observable 的状态不会跟着刷新，
// 「停止」会一直是灰的，表单开着时也照样能换页。

/// 「前往」菜单：⌘1 智能清理，⌘2–⌘6 各工具页，⌘9 移走记录。
struct ToolCommands: Commands {
    let model: CleanerModel
    let tools: ToolsModel

    var body: some Commands {
        CommandGroup(after: .undoRedo) { UndoMenuItem(model: model, tools: tools) }
        CommandMenu("前往") { GoMenuItems(model: model, tools: tools) }
    }
}

/// 「编辑」里的「撤销移走 n 项」：和工具页上的 ⌘Z 是同一件事（按键在 ToolHost 里接）。
private struct UndoMenuItem: View {
    let model: CleanerModel
    let tools: ToolsModel

    var body: some View {
        Button(tools.undo.last.map { "撤销移走 \($0.entries.count.formatted()) 项" } ?? "撤销移走") {
            guard tools.canUndoNow else { return }
            Task { await tools.undo.undo() }
        }
        .keyboardShortcut("z") // 只为了在菜单上写出来：ToolHost 先接到，见 UndoKey
        .disabled(!tools.canUndoNow || !onTool)
    }

    private var onTool: Bool { if case .tool = model.selection { true } else { false } }
}

private struct GoMenuItems: View {
    let model: CleanerModel
    let tools: ToolsModel

    var body: some View {
        // 「移到废纸篓？」表单开着时不换页：表单挂在当前页上
        let asking = tools.trash.pending != nil
        Button("智能清理") { go(.overview) }
            .keyboardShortcut("1")
            .disabled(asking)
        Divider()
        ForEach(ToolPage.allCases, id: \.self) { p in
            Button(p.title) { go(.tool(p)) }
                .keyboardShortcut(p.shortcut)
                .disabled(asking)
        }
        Divider()
        Button("移走记录…") { openHistory(model: model, tools: tools) }
            .keyboardShortcut("9")
            .disabled(asking)
    }

    private func go(_ item: SidebarItem) {
        // 菜单状态可能晚一帧才更新，这里再挡一次
        guard model.selection != item, tools.trash.pending == nil else { return }
        Sound.play(.click, volume: 0.7)
        withAnimation(.hit) { model.selection = item }
    }
}

/// 「清理」菜单里的「扫描」和「停止」：在工具页上 ⌘R 是重新扫描这一页、⌘. 是停止这一页；
/// 在智能清理的页面上显示 smart，也就是 GleamApp 里原来那两个按钮（它们的禁用条件留在 GleamApp，不在这里抄一份）。
struct ScanMenuItems<Smart: View>: View {
    let model: CleanerModel
    let tools: ToolsModel
    @ViewBuilder var smart: () -> Smart

    var body: some View {
        if case .tool(let p) = model.selection {
            Button("重新扫描\(p.title)") { tools.rescan(p) }
                .keyboardShortcut("r")
                .disabled(tools.isBusy(p) || tools.trash.pending != nil)
            Button("停止") { tools.stop(p) }
                .keyboardShortcut(".")
                .disabled(!tools.isBusy(p))
        } else {
            smart()
        }
    }
}

/// 打开「移走记录」：面板挂在工具页上，不在工具页时先切到最近用过的工具页（没有就空间星图）。
@MainActor
func openHistory(model: CleanerModel, tools: ToolsModel) {
    guard tools.trash.pending == nil else { return }
    if case .tool = model.selection {} else {
        withAnimation(.hit) { model.selection = .tool(tools.lastPage) }
    }
    if !TestMode.on { NSApp.activate() }
    tools.showHistory = true
}

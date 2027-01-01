import SwiftUI

// 设置页里工具模块的一节。
// Settings 场景也要注入 `.environment(tools)`（没注入时「移走记录…」按钮不显示）。

struct ToolSettingsSection: View {
    static let skipCloudKey = "toolsSkipCloud"
    static let menuBarKey = "menuBarMonitor"

    @AppStorage(skipCloudKey) private var skipCloud = false
    @AppStorage(menuBarKey) private var menuBar = false
    @Environment(ToolsModel.self) private var tools: ToolsModel?
    @Environment(CleanerModel.self) private var model: CleanerModel?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section("空间与应用") {
            Toggle("扫描空间时跳过云盘", isOn: $skipCloud)
                .help("打开后，iCloud 云盘和其他云盘只算作一项，不进入里面，也不会触发下载")
            Toggle("在菜单栏显示仪表", isOn: $menuBar)
                .help("在菜单栏随手看看 CPU、内存、磁盘和电池；只显示，不做任何“加速”")
            MonitorSettingsRow()
            if let tools, let model {
                LabeledContent("移走记录") {
                    Button("打开…") {
                        openWindow(id: "main")
                        openHistory(model: model, tools: tools)
                    }
                }
                .help("最近 30 天由 Gleam 移进废纸篓的东西，可以放回原处")
            }
        }
    }
}

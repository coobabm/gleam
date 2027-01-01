import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        TestMode.prepareApp()
        Sound.followApp()
        Prewarm.run()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 打开了菜单栏仪表时，关掉窗口还留在菜单栏
        !MonitorLifecycle.keepsAppAlive
    }
}

@main
struct GleamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = CleanerModel()
    @State private var clock = MotionClock()
    @State private var tools = ToolsModel()
    @State private var monitor = MonitorModel()

    init() {
        if let i = CommandLine.arguments.firstIndex(of: "--export-icon"), i + 1 < CommandLine.arguments.count {
            IconExporter.export(to: CommandLine.arguments[i + 1])
            exit(0)
        }
        FakeHome.exitIfInvalid()
        ScrollPrefetch.turnOff()
        Sound.warmUp()
    }

    var body: some Scene {
        Window("Gleam", id: "main") {
            RootView()
                .environment(model)
                .environment(clock)
                .environment(tools)
                .modifier(ReduceMotionPolicy())
                .modifier(LegibilityPolicy())
                // 窗口看不见时暂停所有持续动画（同时给 GLEAM_FPS_LOG 挂显示链接）
                .background(WindowVisibilityReader(clock: clock))
                .task { await model.runAutopilot() }
                .task { tools.attach(model); await tools.runAutopilot() }
                .task { monitor.attach(model: model, tools: tools) }
                .frame(minWidth: 980, minHeight: 680)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(width: 1100, height: 740)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("清理") {
                // 工具页上 ⌘R、⌘. 跟着页面走；智能清理的页面上还是下面这两个
                ScanMenuItems(model: model, tools: tools) {
                    Button("开始扫描") { model.startScan() }
                        .keyboardShortcut("r")
                        .disabled(model.phase == .scanning || model.phase == .cleaning || model.confirming)
                    Button("停止") { model.stop() }
                        .keyboardShortcut(".")
                        .disabled((model.phase != .scanning && model.phase != .cleaning) || model.stopping)
                }
            }
            ToolCommands(model: model, tools: tools)
        }

        Settings {
            SettingsView()
                .environment(model)
                .environment(tools)
                .preferredColorScheme(.dark)
        }

        MonitorScene(monitor: monitor)
    }
}

/// 根视图只搭骨架，自己不读 phase、selection：读它们的是下面两个小视图。
/// 这样换阶段、换页时只重算背景或页面那一块，根视图不跟着重算。
struct RootView: View {
    @Environment(CleanerModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ZStack {
            PhaseBackground()
            HStack(spacing: 0) {
                SidebarView()
                    // 旁白和 Tab 键都按位置从上到下走，会在侧栏和右边页面之间来回跳；让它们先走完侧栏再到页面
                    .accessibilitySortPriority(1)
                    .focusSection()
                Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
                // 页面放在一块空白的 overlay 里：直接放进 HStack 的话，HStack 要先按最窄、最宽各问一遍才知道怎么分，
                // 整个页面就在换页那一帧里白白多量两遍；这里宽度本来就是定的
                Color.clear.overlay { PageSwitcher() }
                    .focusSection()
            }
            // 引擎出错（扫描或清理没有完成）时告诉用户，不能悄悄当成“什么也没找到”。
            // 和确认表单挂在不同的视图上，互不干扰。
            .alert("出错了", isPresented: $model.showingError) {
                Button("好") {}
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        .ignoresSafeArea()
        .sheet(isPresented: $model.confirmingClean) {
            CleanConfirmSheet(confirm: model.confirm) { model.confirmingClean = false } onConfirm: {
                model.confirmingClean = false
                model.performClean()
            }
        }
    }
}

/// 深色底和极光：跟着阶段换配色，工具页有自己的配色。
private struct PhaseBackground: View {
    @Environment(CleanerModel.self) private var model
    @Environment(\.highContrast) private var highContrast

    var body: some View {
        let palette = ToolPalettes.page(model.selection, phase: model.mood)
        ZStack {
            palette.deep.ignoresSafeArea()
            AuroraBackground(palette: palette)
            // “增强对比度”：背景整体压暗一层。结果页最亮处连纯白字都只有 4.7:1，光把字调亮不够。
            // “降低透明度”不压暗：那个设置管的是半透明的面板，背景的颜色本来就是不透明的，不该跟着变灰。
            if highContrast { Color.black.opacity(0.35).ignoresSafeArea() }
        }
        // GLEAM_FPS_LOG：记下阶段切换的时刻，卡顿就能对上是哪次切换引起的（没设这个变量时什么也不做）。
        .onChange(of: model.phase) { FrameMonitor.mark("phase=\(model.phase)") }
    }
}

/// 右侧的页面：总览、某个分类的明细，或者一个工具页。
private struct PageSwitcher: View {
    @Environment(CleanerModel.self) private var model
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch model.selection {
            case .overview:
                OverviewView()
                    .transition(pageTransition(fromX: -24))
            case .category(let id):
                CategoryDetailView(id: id)
                    .id(id)
                    .transition(pageTransition(fromX: 24))
            case .tool(let p):
                ToolHost(page: p)
                    .id(p)
                    .transition(pageTransition(fromX: 24))
            }
        }
        .onChange(of: model.selection) {
            WindowCalm.hold()
            FrameMonitor.mark("selection=\(selectionName)")
        }
    }

    /// 换页：新页面从侧面滑进来；“减少动态效果”时只淡入。
    /// 旧页面很快淡出就拿掉：留着它，光球和一排卡片就要陪着新页面再画半秒，而它早就看不清了。
    private func pageTransition(fromX x: CGFloat) -> AnyTransition {
        .asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(x: x)),
                    removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

    private var selectionName: String {
        switch model.selection {
        case .overview: return "overview"
        case .category(let id): return id
        case .tool(let p): return "tool:\(p.rawValue)"
        }
    }
}

struct SettingsView: View {
    @AppStorage(Sound.enabledKey) private var soundOn = true
    @AppStorage(Haptics.enabledKey) private var hapticsOn = true
    @AppStorage(ReduceMotionPolicy.followSystemKey) private var followReduceMotion = false
    @AppStorage(CleanerModel.volumeTrashKey) private var volumeTrash = false

    var body: some View {
        Form {
            Section {
                Toggle("界面音效", isOn: $soundOn)
                Toggle("触控板触感反馈", isOn: $hapticsOn)
                Toggle("跟随系统“减少动态效果”", isOn: $followReduceMotion)
                    .help("打开后，系统开启“减少动态效果”时，光球和背景会停下，换页只淡入淡出")
            }
            Section {
                Toggle("包括其他磁盘上的废纸篓", isOn: $volumeTrash)
                Text("扫描时一并检查其他本地磁盘（比如移动硬盘）的废纸篓。找到的项目默认不勾选，下次扫描时生效。第一次扫描时系统可能会询问是否允许访问移动磁盘；不允许的话，那些废纸篓不会列出来。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ToolSettingsSection()
            Section("关于") {
                LabeledContent("引擎版本", value: Engine.version)
                LabeledContent("音效", value: "Freesound · CC0")
                Text("智能清理只删除规则允许的缓存、日志和开发垃圾。系统自己的 `com.apple.*` 缓存只扫描三种：Xcode 的缓存、着色器缓存和拖放留下的副本；文稿、桌面、下载等个人文件夹不扫描。AI 模型只列出来，自己挑了才会删。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("空间星图、大件旧物、重影文件和视频工程只在你打开它们时才读取个人文件夹，不上传任何东西。工具页移走的东西一律放进废纸篓，可以在“移走记录”里放回。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

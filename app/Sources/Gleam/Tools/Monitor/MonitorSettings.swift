import AppKit
import SwiftUI

// 菜单栏仪表的设置，以及它带来的应用生命周期变化。

/// 设置页里跟在「在菜单栏显示仪表」后面的一行：打开之后才出现。集成时放进 ToolSettingsSection 那个 Toggle 的下面。
struct MonitorSettingsRow: View {
    @AppStorage(MonitorLifecycle.key) private var on = false
    @AppStorage(MonitorLabelStyle.key) private var style = MonitorLabelStyle.icon.rawValue

    var body: some View {
        if on {
            Picker("菜单栏上显示", selection: $style) {
                ForEach(MonitorLabelStyle.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .help("只显示光球时完全不采样；显示数字时每 2 秒读一次")
            Text("打开后，关掉窗口 Gleam 会留在菜单栏，程序坞里的图标收起来。要完全退出，点菜单栏里的光球，再选“退出 Gleam”。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// 有了菜单栏仪表，关掉最后一个窗口就不等于退出了。
@MainActor
enum MonitorLifecycle {
    /// 设置里「在菜单栏显示仪表」的开关，和 ToolSettingsSection.menuBarKey 是同一个（那个只能在主线程读）。
    nonisolated static let key = "menuBarMonitor"

    /// AppDelegate.applicationShouldTerminateAfterLastWindowClosed 返回它的反面。
    nonisolated static var keepsAppAlive: Bool {
        !TestMode.on && UserDefaults.standard.bool(forKey: MonitorLifecycle.key)
    }

    private static var observers: [NSObjectProtocol] = []

    /// 正在清理或移动文件：这时不能退出。由 MonitorModel.attach 设置。
    static var isBusy: () -> Bool = { false }

    static func start() {
        // 测试模式下应用是 .prohibited，绝不能改它的激活方式
        guard observers.isEmpty, !TestMode.on else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            // 通知发出时窗口还算开着，等它真的关掉再数
            DispatchQueue.main.async { MainActor.assumeIsolated { windowsChanged() } }
        })
        observers.append(nc.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { showInDock() }
        })
    }

    /// 普通窗口（主窗口、设置）都关了：只留菜单栏里的光球，程序坞图标收起来。
    private static func windowsChanged() {
        guard keepsAppAlive, !hasWindows else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    /// 菜单栏仪表被关掉（设置里关，或者按住 ⌘ 把光球拖出菜单栏）。窗口也都关着的话，应用就没有任何入口了，直接退出；
    /// 正在清理就先不退，把程序坞图标放回来，点它能重新打开窗口。
    static func menuBarRemoved() {
        guard !TestMode.on, !hasWindows else { return }
        if isBusy() { showInDock() } else { NSApp.terminate(nil) }
    }

    static func showInDock() {
        guard !TestMode.on, NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
    }

    private static var hasWindows: Bool {
        // 应用被 ⌘H 隐藏时窗口都不算可见，但它们还在
        NSApp.isHidden || NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain && $0.styleMask.contains(.titled) }
    }
}

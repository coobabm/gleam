import AppKit

/// 后台测试模式：自动演示、量帧率、截图的时候不打扰正在用电脑的人。
///
/// 只要设了下面任何一个调试变量就自动进入；录屏时想让窗口正常出现在前台，加 GLEAM_BACKGROUND=0。
/// 进入后：不进程序坞、不抢焦点；窗口垫在所有窗口后面，也不接收鼠标；不出声、不给触感；
/// 不打开访达、系统设置和快速查看这类会跳到前台的东西。
enum TestMode {
    static let on: Bool = {
        let env = ProcessInfo.processInfo.environment
        if let v = env["GLEAM_BACKGROUND"] { return v != "0" }
        return ["GLEAM_HOME", "GLEAM_AUTOPILOT", "GLEAM_TOOLS_AUTOPILOT", "GLEAM_FPS_LOG", "GLEAM_SFX_LOG"]
            .contains { env[$0] != nil }
    }()

    @MainActor private static var signals: [DispatchSourceSignal] = []

    /// 在 applicationWillFinishLaunching 里调用，赶在第一个窗口出现之前。
    @MainActor
    static func prepareApp() {
        guard on else { return }
        // 不能用 .accessory：SwiftUI 启动时会把应用激活到前台。.prohibited 下系统不会激活它，窗口照样能画。
        NSApp.setActivationPolicy(.prohibited)
        // 外面没法隐藏一个 .prohibited 的应用，所以用信号代替：USR1 隐藏，USR2 重新显示（不激活）。
        for (sig, hide) in [(SIGUSR1, true), (SIGUSR2, false)] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { hide ? NSApp.hide(nil) : NSApp.unhideWithoutActivation() }
            }
            source.resume()
            signals.append(source)
        }
    }

    /// 窗口一挂上就垫到最底下（壁纸之上、桌面图标之下）。
    @MainActor
    static func sendToBack(_ window: NSWindow) {
        guard on else { return }
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        window.ignoresMouseEvents = true
        // GLEAM_WINDOW=980x708：把窗口开成这么大，看最小尺寸下的样子（小于最小尺寸时按最小的来）。
        // 系统会把它记成下次打开的大小，看完用 1100x740 再跑一次就回到默认
        let size = (ProcessInfo.processInfo.environment["GLEAM_WINDOW"] ?? "").split(separator: "x").compactMap { Double($0) }
        if size.count == 2 {
            window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: size[0], height: size[1])), display: true)
        }
        window.orderBack(nil)
    }

    /// 要看得见窗口才做得了的自检，开头自己把窗口叫出来（照样垫在最底下，不激活）。返回看得见的主窗口。
    @MainActor
    static func showWindow() async -> NSWindow? {
        func found() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }
        guard on, found() == nil else { return found() }
        NSApp.unhideWithoutActivation()
        for _ in 0..<100 where found() == nil { try? await Task.sleep(for: .milliseconds(20)) }
        try? await Task.sleep(for: .milliseconds(300))
        return found()
    }

    /// 会跳到前台的动作先问一下：测试时只在日志里记一笔，返回 true 表示不要做。
    static func skips(_ what: @autoclosure () -> String) -> Bool {
        guard on else { return false }
        FileHandle.standardError.write(Data("test-mode skip \(what())\n".utf8))
        return true
    }
}

import AppKit
import SwiftUI

// 自动演示（GLEAM_TOOLS_AUTOPILOT 里 apps:、reset:、orphans 开头的步骤）。只有调试时才会走到这里。
//
// - `apps:<bundle id>`：选中它，等残留查完；`reset:<bundle id>`：选中它，打开「只重置数据…」的确认表单；
// - `apps:uninstall`、`apps:reset`、`apps:quit`、`apps:finder`、`apps:keep`：按当前应用的那个按钮；
// - `apps:check:<类别>`：切换某一类残留的勾选（support、container、group…）；
// - `apps:search:<字>`、`apps:sort:<size|name|used>`、`apps:tab:<installed|orphans>`；
// - `apps:launched`：假的正在运行列表变了，通知一声；`apps:ready`：等全部量完；`apps:dump`：把当前状态打印出来；
// - `orphans`：切到无主残留并扫描；`orphans:check:<id>`、`orphans:expand:<id>`、`orphans:trash`、`orphans:dump`；
// - `apps:key:<键>`：往窗口送 left、right、tab、f 等 AutopilotKeys 没有的键（可带 cmd+、shift+）。
// - `apps:click:<x>:<y>`：在窗口里的这个位置（左上角为原点）按一下鼠标，只在进程内部。
// 会移动或停用东西的步骤只在假家目录里执行。

extension AppsModel {
    func autopilot(_ args: [String]) async {
        let fake = ToolEnv.isFakeHome
        switch args.first {
        case "reset":
            guard args.count > 1, await pick(args[1]), let e = selected else { return }
            withAnimation(.hit) { resetting = true }
            try? await Task.sleep(for: .seconds(1))
            if fake { uninstall.startReset(e) }
            try? await Task.sleep(for: .seconds(1))
        case "orphans":
            await autopilotOrphans(Array(args.dropFirst()), fake: fake)
        case "uninstall" where fake:
            if let e = selected { uninstall.start(e) }
            try? await Task.sleep(for: .seconds(1))
        case "doreset" where fake:
            if let e = selected { uninstall.startReset(e) }
            try? await Task.sleep(for: .seconds(1))
        case "tick" where args.count > 1: if let e = entries.first(where: { $0.app.bundleID == args[1] }) { tick(e) }
        case "tickall": tickAll()
        case "uninstallticked" where fake:
            uninstall.start(tickedApps)
            try? await Task.sleep(for: .seconds(1))
        case "quit" where fake:
            if let e = selected { quit(e) }
            try? await Task.sleep(for: .seconds(1))
        case "finder":
            if let e = selected { removeInFinder(e) }
        case "keep":
            if let e = selected { keepData(e) }
        case "check" where args.count > 1:
            guard let e = selected else { return }
            for it in e.data?.items ?? [] where "\(LeftoverCategory(kind: it.kind))" == args[1] { toggle(it.path, in: e) }
        case "search": search = args.dropFirst().joined(separator: ":")
        case "sort": sort = args.dropFirst().first.flatMap(Sort.init(rawValue:)) ?? .size
        case "tab": withAnimation(.hitShort) { tab = args.dropFirst().first.flatMap(Tab.init(rawValue:)) ?? .installed }
        case "launched":
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
            try? await Task.sleep(for: .seconds(0.4))
        case "ready":
            for _ in 0..<600 where isBusy || load != .ready { try? await Task.sleep(for: .milliseconds(100)) }
        case "dump": dump()
        case "key" where fake: ExtraKeys.press(args.dropFirst().joined(separator: ":"))
        case "click" where fake: ExtraKeys.click(args)
        case let id?: _ = await pick(id)
        case nil: break
        }
    }

    private func pick(_ id: String) async -> Bool {
        while load != .ready { try? await Task.sleep(for: .milliseconds(50)) }
        guard let e = entries.first(where: { $0.app.bundleID == id }) else { say("apps no such app \(id)"); return false }
        select(e)
        for _ in 0..<200 where e.data == nil { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .seconds(0.8))
        return true
    }

    private func autopilotOrphans(_ args: [String], fake: Bool) async {
        if tab != .orphans { withAnimation(.hitShort) { tab = .orphans } }
        let m = orphans
        func group() -> OrphanGroup? { args.count > 1 ? m.all.first { $0.bundleId == args[1] } : nil }
        switch args.first {
        case nil:
            try? await Task.sleep(for: .milliseconds(200))
            for _ in 0..<300 where m.isScanning || m.state == .idle { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(1))
        case "check": if let g = group() { m.toggle(g) }
        case "all": m.toggleAll()
        case "expand": if let g = group() { m.expand(g) }
        case "trash" where fake:
            m.trash()
            try? await Task.sleep(for: .seconds(1))
        case "dump":
            say("orphans state=\(m.state)")
            for g in m.all {
                say("orphan \(g.bundleId) name=\(OrphansModel.readableName(g.bundleId) ?? "-") bytes=\(g.bytes) recent=\(g.recent) check=\(m.check(g)) kinds=\(g.items.map(\.kind).joined(separator: ","))")
            }
        default: break
        }
    }

    private func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    private func dump() {
        say("apps ticked=\(tickedApps.map(\.app.name).sorted().joined(separator: "|")) check=\(tickCheck)")
        say("apps n=\(entries.count) load=\(load) busy=\(isBusy) stage=\(uninstall.stage) resetting=\(resetting) sections=" +
            sections.map { "\($0.id):\($0.entries.map(\.app.name).joined(separator: "|"))" }.joined(separator: " / "))
        guard let e = selected else { return say("selected none farewell=\(farewell ?? "-")") }
        say("selected \(e.app.bundleID) body=\(e.bodyBytes ?? -1) data=\(e.dataBytes) running=\(e.running) movable=\(e.app.movable) blocker=\(e.blocker?.code ?? "-") banner=\(e.banner.map { "\($0)" } ?? "-") gone=\(e.gone) signing=\(e.signing.map { "\($0.state) groups=\($0.groups)" } ?? "-")")
        for (c, rows) in rows(e, resetting: resetting) {
            for r in rows { say("  \(r.checked ? "[x]" : "[ ]") \(c) \(r.item.match)/\(r.item.confidence) \(r.item.bytes) \(ToolEnv.abbreviate(r.item.path)) \(r.reason ?? "")") }
        }
        for r in e.data?.readonly ?? [] { say("  readonly \(ToolEnv.abbreviate(r.path))") }
    }
}

/// 往当前窗口送一次按键（只在进程内部，不经过系统）。
enum ExtraKeys {
    @MainActor
    static func click(_ args: [String]) {
        guard args.count > 2, let x = Double(args[1]), let y = Double(args[2]),
              let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        let p = NSPoint(x: x, y: window.frame.height - y)
        // 后台窗口不是 key，窗口会吞掉「第一下」点击：直接交给这个位置上的视图
        guard let view = window.contentView?.hitTest(p) else { return }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            if type == .leftMouseDown { view.mouseDown(with: ev) } else { view.mouseUp(with: ev) }
        }
        FileHandle.standardError.write(Data("click \(Int(x)),\(Int(y)) \(String(describing: type(of: view)).prefix(30))\n".utf8))
    }

    @MainActor
    static func press(_ combo: String) {
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        let codes: [String: CGKeyCode] = ["left": 123, "right": 124, "down": 125, "up": 126, "tab": 48, "space": 49, "f": 3, "r": 15,
                                          "esc": 53, "return": 36, "delete": 51]
        guard let key = parts.last, let code = codes[key], let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { return }
        var flags: CGEventFlags = []
        if parts.contains("cmd") { flags.insert(.maskCommand) }
        if parts.contains("shift") { flags.insert(.maskShift) }
        cg.flags = flags
        guard let ev = NSEvent(cgEvent: cg) else { return }
        let target = window.attachedSheet ?? window
        let handled = target.performKeyEquivalent(with: ev)
        // 后台窗口不是 key，SwiftUI 不会把焦点真的放进去：把事件交给窗口的正常分发流程
        if !handled { target.sendEvent(ev) }
        let who = String((target.firstResponder.map { String(describing: type(of: $0)) } ?? "nil").prefix(40))
        FileHandle.standardError.write(Data("key \(combo) equivalent=\(handled) responder=\(who) key=\(target.isKeyWindow)\n".utf8))
    }
}

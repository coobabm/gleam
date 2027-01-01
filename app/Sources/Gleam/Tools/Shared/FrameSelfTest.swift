import AppKit
import QuartzCore

// 自动演示步骤 `selftest:frames`：省下来的活有没有又跑回来。
// 每一帧主窗口排几遍版、停着的页面还排不排、窗口藏起来以后还有没有东西在动、晚一点才建的列表方向键管不管用、
// 版面大动和滚动时窗口有没有停住（之后有没有放开）、几千项的移走记录展开时主线程要忙多久。
// 窗口要看得见才量得到帧，看不见时这一项记成 skip。

@MainActor
enum FrameSelfTest {
    private static func log(_ ok: Bool?, _ what: String) {
        FileHandle.standardError.write(Data("frames-selftest \(ok.map { $0 ? "ok" : "FAIL" } ?? "skip") \(what)\n".utf8))
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
    private static var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }
    /// 主线程到现在一共算了多少毫秒。
    private static var mainCPU: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    static func run(_ tools: ToolsModel, _ cleaner: CleanerModel) async {
        guard ToolEnv.fakeHome != nil, let window = await TestMode.showWindow() else { return log(false, "not a fake home, or no window") }
        await keys(cleaner) // 要赶在第一次打开这两页时：那时列表还没读好，比页面晚出来得最多
        await passes(window, cleaner)
        await still(window, cleaner)
        await calm(window, cleaner)
        await history(window, tools)
        log(true, "done")
    }

    // MARK: 每一帧排几遍

    /// 换页时数一秒：NSHostingView 排了几遍版，屏幕走了几帧。应该差不多一样多；
    /// SwiftUI 又开始要空闲时间的话（见 ScrollPrefetch）会变成两倍。
    private static func passes(_ w: NSWindow, _ cleaner: CleanerModel) async {
        guard let host = w.contentView?.superview.flatMap(hosting) ?? w.contentView.flatMap(hosting) else { return log(false, "no hosting view") }
        guard let count = LayoutCount(host) else { return log(false, "cannot count layouts") }
        defer { count.stop() }
        for p in [ToolPage.startup, .apps] {
            cleaner.selection = .tool(p)
            await pause(0.1)
            count.reset()
            await pause(1)
            let (n, f) = (count.layouts, count.frames)
            log(f < 30 ? nil : Double(n) < Double(f) * 1.35, "\(p.rawValue): \(n) layouts in \(f) frames")
        }
    }

    /// 页面停着、只有背景和光球在动时，主窗口不该再排版：它们各动各的（见 Metronome、Island、CalmOrb）。
    /// 哪里又多了一条一直在走的 TimelineView，这里会变成每帧一遍，一个核白白占掉两到四成。
    private static func still(_ w: NSWindow, _ cleaner: CleanerModel) async {
        guard let host = w.contentView?.superview.flatMap(hosting) ?? w.contentView.flatMap(hosting), let count = LayoutCount(host) else {
            return log(false, "cannot count layouts")
        }
        defer { count.stop() }
        guard await OrbPainter.prepared.value != nil else { return log(nil, "no Metal: the orb stays with SwiftUI") }
        for s in [SidebarItem.tool(.atlas), .tool(.startup), .tool(.bulky), .overview] {
            cleaner.selection = s
            await pause(4) // 行都进场了，光球也停稳换过去了
            count.reset()
            await pause(2)
            let (n, f) = (count.layouts, count.frames)
            log(f < 60 ? nil : n < f / 10, "\(s) at rest: \(n) layouts in \(f) frames")
        }
        // 窗口一看不见，谁都不能再要节拍；回来以后接着动
        NSApp.hide(nil)
        await pause(0.5)
        let hidden = Metronome.shared.beats.count
        _ = await TestMode.showWindow()
        await pause(0.5)
        log(hidden == 0 && !Metronome.shared.beats.isEmpty, "hidden: \(hidden) beats, back: \(Metronome.shared.beats.count)")
        // 关掉窗口再打开（有菜单栏仪表时应用还在）也一样，哪怕它没有成为当前窗口
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.alphaValue = 0
        TestMode.sendToBack(other) // 一个窗口都没有，应用就退出了
        defer { other.orderOut(nil) }
        w.orderOut(nil)
        await pause(0.5)
        let closed = Metronome.shared.beats.count
        w.orderBack(nil)
        await pause(0.5)
        log(closed == 0 && !Metronome.shared.beats.isEmpty, "window closed: \(closed) beats, opened again: \(Metronome.shared.beats.count)")
    }

    private static func hosting(_ v: NSView) -> NSView? {
        if String(describing: type(of: v)).contains("HostingView") { return v }
        for s in v.subviews { if let h = hosting(s) { return h } }
        return nil
    }

    @MainActor private final class LayoutCount: NSObject {
        private(set) var layouts = 0
        private(set) var frames = 0
        private var link: CADisplayLink?
        private var restore: (() -> Void)?

        init?(_ host: NSView) {
            super.init()
            guard let cls: AnyClass = object_getClass(host), let m = class_getInstanceMethod(cls, #selector(NSView.layout)) else { return nil }
            typealias Layout = @convention(c) (AnyObject, Selector) -> Void
            let sel = #selector(NSView.layout), old = method_getImplementation(m), call = unsafeBitCast(old, to: Layout.self)
            let block: @convention(block) (AnyObject) -> Void = { [weak self, weak host] o in
                call(o, sel)
                if o === host { MainActor.assumeIsolated { self?.layouts += 1 } }
            }
            class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(m))
            restore = { class_replaceMethod(cls, sel, old, method_getTypeEncoding(m)) }
            let l = host.displayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
        }

        @objc private func tick() { frames += 1 }
        func reset() { layouts = 0; frames = 0 }
        func stop() { link?.invalidate(); restore?(); restore = nil }
    }

    // MARK: 晚一点建的列表，键盘还在不在

    /// 列表比页面晚一两帧出来：它出来以后要自己把键盘接过去，不然一进页面方向键不管用。
    private static func keys(_ cleaner: CleanerModel) async {
        for p in [ToolPage.startup, .apps] {
            cleaner.selection = .tool(p)
            await pause(1.2)
            let t = CACurrentMediaTime()
            for k in ["down", "down", "up"] { AutopilotKeys.press(k); await pause(0.12) }
            log(!Sound.ticks(since: t).isEmpty, "\(p.rawValue): the arrow keys work without a click")
        }
    }

    // MARK: 窗口停住、放开

    private static func calm(_ w: NSWindow, _ cleaner: CleanerModel) async {
        await pause(1)
        log(w.isMovable, "at rest the window can be dragged")
        guard !WindowCalm.aims(NSEvent.mouseLocation, at: w.frame), NSEvent.pressedMouseButtons == 0 else {
            return log(nil, "the pointer is on the title bar strip")
        }
        cleaner.selection = .tool(.startup)
        await pause(0.1)
        log(!w.isMovable, "it is held while a page comes in")
        await pause(1.6)
        log(w.isMovable, "and let go afterwards")
        WindowCalm.hold(30)
        let held = !w.isMovable
        WindowCalm.release()
        log(held && w.isMovable, "a mouse button lets go at once")
        guard let s = (w.contentView.flatMap(scroll)) else { return log(nil, "nothing to scroll here") }
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: s)
        let still = !w.isMovable
        await pause(0.6)
        log(still && w.isMovable, "held while a list scrolls, let go when it stops")
    }

    private static func scroll(_ v: NSView) -> NSScrollView? {
        if let s = v as? NSScrollView { return s }
        for s in v.subviews { if let f = scroll(s) { return f } }
        return nil
    }

    // MARK: 几千项的移走记录

    private static func history(_ w: NSWindow, _ tools: ToolsModel) async {
        let n = 3000, batch = "frames-\(Int(Date().timeIntervalSince1970))", trash = ToolEnv.home + "/.Trash/"
        let entries = (0..<n).map { i in
            JournalEntry(batch: batch, original: ToolEnv.home + "/frames/\(i).bin", trashed: trash + "frames-\(i).bin", bytes: 4096,
                         at: Date().timeIntervalSince1970, purpose: .files, page: ToolPage.bulky.rawValue, parentDev: 0, parentIno: 0)
        }
        guard await tools.journal.append(entries) else { return log(false, "the journal cannot be written") }
        tools.showHistory = true
        await pause(1)
        let before = mainCPU
        tools.historyOpens = [batch]
        await pause(1.2)
        let ms = mainCPU - before
        log(w.attachedSheet != nil && ms < 700, "a batch of \(n) items opens in \(Int(ms)) ms of main thread time")
        tools.historyOpens = []
        tools.showHistory = false
        await pause(0.6)
        // 只是记录，废纸篓里没有这些东西：记成已放回，这个家目录以后还能接着测别的
        tools.journal.markRestored(entries)
    }
}

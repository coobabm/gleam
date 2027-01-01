import AppKit
import Quartz
import SwiftUI

// 快速查看（空格）：QLPreviewPanel 的控制器。
//
// QLPreviewPanel 顺着响应链找愿意控制它的对象。SwiftUI 的视图不在那条链上，所以这里把一个小的 NSResponder
// 插到窗口和它原来的 nextResponder 之间（QuickLookAnchor 挂在 ToolHost 后面时做这件事）。

@MainActor
final class QuickLook: NSResponder, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()

    private var urls: [URL] = []
    private var index = 0
    private weak var window: NSWindow?

    var isVisible: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    /// 插进这个窗口的响应链（重复调用无害）。
    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        var r: NSResponder? = window
        while let cur = r {
            if cur.nextResponder === self { return }
            r = cur.nextResponder
        }
        nextResponder = window.nextResponder
        window.nextResponder = self
    }

    /// 显示这些文件（已经在显示就关上）。
    func toggle(_ paths: [String], at i: Int = 0) {
        if isVisible {
            QLPreviewPanel.shared().orderOut(nil)
            return
        }
        show(paths, at: i)
    }

    func show(_ paths: [String], at i: Int = 0) {
        urls = paths.map { URL(fileURLWithPath: $0) }
        index = max(0, min(i, urls.count - 1))
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.reloadData()
            panel.currentPreviewItemIndex = index
        } else {
            if TestMode.skips("quicklook") { return }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    // 响应链：QLPreviewPanel 来问谁能控制它

    override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
            panel.currentPreviewItemIndex = index
        }
    }

    override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { urls[max(0, min(index, urls.count - 1))] as NSURL }
    }
}

/// 垫在 ToolHost 后面的一个空 NSView：进了窗口就把 QuickLook 插进响应链。
struct QuickLookAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { QuickLook.shared.attach(to: window) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

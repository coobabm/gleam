import CoreGraphics
import Observation

// 指针和键盘焦点在哪一段上。单独一个很小的 @Observable：指针移动时只写它，而且只在换了扇区时才写。
// 读它的只有浮层 Canvas、信息卡和清单行的高亮，所以悬停从不重算布局，也不重画底层。

@MainActor
@Observable
final class AtlasPointer {
    /// 指针下面的段（布局里的下标）。
    private(set) var hovered: Int?
    /// 指针下面的星尘（layout.dust 的下标）。
    private(set) var hoveredDust: Int?
    /// 键盘焦点，或者单击选中的段。
    private(set) var focused: Int?
    /// 悬停的段对应的节点，以及它在第一圈的祖先：清单行据此高亮。
    private(set) var hoveredID: UInt32?
    private(set) var hoveredTopID: UInt32?
    /// 指针在核心上（显示「返回」）。
    private(set) var overCore = false

    /// 信息卡和提亮跟着谁：有悬停用悬停，否则用键盘焦点。
    var active: Int? { hovered ?? focused }

    func hover(_ hit: AtlasLayout.Hit?, in layout: AtlasLayout?) {
        var seg: Int?, dust: Int?, core = false
        switch hit {
        case .segment(let s): seg = s
        case .dust(let d): dust = d
        case .core: core = true
        case nil: break
        }
        guard hovered != seg || hoveredDust != dust || overCore != core else { return }
        AtlasFence.change(nil) {
            if hovered != seg {
                hovered = seg
                let id = seg.flatMap { s in layout.map { $0.id[s] } }
                if hoveredID != id { hoveredID = id }
                let top = seg.flatMap { s in layout.map { $0.id[$0.top(s)] } }
                if hoveredTopID != top { hoveredTopID = top }
            }
            if hoveredDust != dust { hoveredDust = dust }
            if overCore != core { overCore = core }
        }
    }

    /// 清单行上的悬停：环上没画出来的项也要让行自己亮。
    func hoverRow(_ id: UInt32?, in layout: AtlasLayout?) {
        let seg = id.flatMap { layout?.segment(ofNode: $0) }
        AtlasFence.change(nil) {
            if hovered != seg { hovered = seg }
            if hoveredID != id { hoveredID = id }
            if hoveredTopID != id { hoveredTopID = id }
            if hoveredDust != nil { hoveredDust = nil }
        }
    }

    func focus(_ seg: Int?) {
        if focused != seg { AtlasFence.change(nil) { focused = seg } }
    }

    /// 换了一层：旧的下标全部作废。只在 AtlasFence.change 里调用。
    func reset() {
        if hovered != nil { hovered = nil }
        if hoveredDust != nil { hoveredDust = nil }
        if focused != nil { focused = nil }
        if hoveredID != nil { hoveredID = nil }
        if hoveredTopID != nil { hoveredTopID = nil }
        if overCore { overCore = false }
    }
}

import SwiftUI

/// 大小由外面定：宽度给多少用多少，高度写死（nil 就是剩下多高用多高）。里面不用为了排版先被量一遍。
/// 一层套一层的 VStack 每层都要问里面最小多高、最大多高，问到最里面就是好几十遍：换页那一帧一半时间花在这上面。
/// `.frame(minHeight:maxHeight:)` 做不到：它也会去问里面。
struct Slab: Layout {
    var height: CGFloat?
    var anchor: UnitPoint = .center

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 320, height: height ?? proposal.height ?? 200)
    }

    func placeSubviews(in r: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let at = CGPoint(x: r.minX + r.width * anchor.x, y: r.minY + r.height * anchor.y)
        for v in subviews { v.place(at: at, anchor: anchor, proposal: ProposedViewSize(r.size)) }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in r: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in r: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func spacing(subviews: Subviews, cache: inout ()) -> ViewSpacing { ViewSpacing() }
}

extension View {
    /// 高度写死，宽度占满。长列表里的行也用它：不然滚动时每来一行，列表都要把整行先量一遍、再排一遍。
    func slab(_ height: CGFloat, anchor: UnitPoint = .center) -> some View { Slab(height: height, anchor: anchor) { self } }
    /// 剩下多大就用多大。
    func pane(anchor: UnitPoint = .center) -> some View { Slab(anchor: anchor) { self } }
}

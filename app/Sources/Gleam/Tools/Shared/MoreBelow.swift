import SwiftUI

/// 表单里放不下的清单：下面还有时底边淡出，并且写一句「一共 n 项，往下还有」。
/// 滚动条平时是藏着的，正好切在两行中间时看着就像到底了。用在 ScrollView 上。
struct MoreBelow: ViewModifier {
    var count: Int
    var unit = "项"
    var backing: Color = Color(hex: 0x27304C)
    /// 滚到底了（或者本来就放得下）。
    var onEnd: () -> Void = {}
    /// 下面还有没有露不出来的。
    @State private var more = false

    /// 滚动时只在这个变了的时候才通知，不是每一帧。
    private enum Below { case unknown, none, some }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Below.self) { g in
                guard g.contentSize.height > 0 else { return .unknown }
                return g.contentSize.height - g.containerSize.height - g.contentOffset.y > 12 ? .some : .none
            } action: { _, b in
                more = b == .some
                if b == .none { onEnd() }
            }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: more ? 0.82 : 1),
                                         .init(color: more ? .clear : .black, location: 1)], startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .bottom) {
                if more {
                    Label(count > 1 ? "一共 \(count.formatted()) \(unit)，往下还有" : "往下还有", systemImage: "chevron.down")
                        .font(.rounded(11.5, .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 11).frame(height: 24)
                        .background(Capsule().fill(backing))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
                        .padding(.bottom, 2)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: more)
    }
}

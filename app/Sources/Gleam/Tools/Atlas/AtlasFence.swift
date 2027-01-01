import SwiftUI

// 改界面状态时的一道「垫片」，专门绕开 SwiftUI 的一个坑（macOS 27 上实测，约一半的概率出现）：
//
// 上一笔更新还没画，又用另一种动画（或不带动画）改了 B，SwiftUI 会在 B 的赋值途中先把上一笔冲刷掉。
// 这时读 B 的视图如果正好也要重算，读到的还是旧值，并且重新登记了观察；B 随后写进去，却不会再有通知。
// 画面就停在旧的一步，直到下一次改动才补上（表现为面包屑、图例晚一拍）。
//
// 办法：每一组改动都从这里走，先发一个垫片通知，再改真正的状态。冲刷发生在垫片上，读旧值也无所谓；
// 同一组里后面的改动用的是同一笔 Transaction，不会再触发冲刷。
// 垫片用 ObservableObject 而不是 @Observable：前者的订阅一直有效，后者每次重算视图之后才重新登记，
// 同一轮里连着改两组时第二组就垫不住。AtlasFenceView 必须挂在页面上，否则没人订阅，起不到作用。
@MainActor
final class AtlasFence: ObservableObject {
    static let shared = AtlasFence()

    /// 把一组状态改动合成一笔更新。animation 传 nil 就是不带动画。
    static func change(_ animation: Animation?, _ body: () -> Void) {
        withTransaction(Transaction(animation: animation)) {
            shared.objectWillChange.send()
            body()
        }
    }
}

/// 只负责订阅垫片，不画东西。
struct AtlasFenceView: View {
    @ObservedObject private var fence = AtlasFence.shared

    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
    }
}

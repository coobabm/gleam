import AppKit
import SwiftUI

/// 启动时把结果页和明细页在屏幕外先排一遍版，第一次真的切过去时就不用现查。
///
/// 量过（xctrace，M2 Max）：第一次切到结果页那一帧 44 毫秒，第二次起 22 毫秒，多出来的一半都是只发生一次的事：
/// 每个 SF Symbol 按字号和粗细第一次查要 1–2 毫秒，一页有十几个；再加上 SwiftUI 第一次认识这些视图类型。
/// 这些结果系统都会记住，所以提前用同样的视图走一遍就行。这时窗口还没出现，多花的几十毫秒看不见。
@MainActor
enum Prewarm {
    static func run() {
        guard ProcessInfo.processInfo.environment["GLEAM_PREWARM"] != "0" else { return }
        let start = CACurrentMediaTime()
        let model = CleanerModel(disk: DiskInfo(total: 1, available: 1))
        model.categories = (Catalog.order + [Catalog.models]).map(sample)
        model.phase = .results
        for id in ["user_caches", Catalog.models] { layOut(CategoryDetailView(id: id), model) }
        layOut(OverviewView(), model)
        // 页面里的列表、行和卡片是一个个轮流放进来的（见 Staged），屏幕外不会轮到，单独排一遍
        if let c = model.categories.first { layOut(ItemList(id: c.id, items: c.items, tint: .white), model) }
        layOut(VStack {
            ForEach(model.categories) { c in
                CategoryCard(state: c, onToggle: {}, onOpen: {}, onGrant: {})
                ForEach(c.items) { item in
                    ItemRow(item: item, app: nil, tint: .white, enabled: true, toggle: {}, reveal: {})
                        .modifier(SlideIn(animated: true))
                }
            }
        }, model)
        FrameMonitor.note(String(format: "prewarm ms=%.1f", (CACurrentMediaTime() - start) * 1000))
    }

    private static func layOut(_ page: some View, _ model: CleanerModel) {
        let host = NSHostingView(rootView: page
            .environment(model)
            .environment(MotionClock())
            .environment(\.displayScale, NSScreen.main?.backingScaleFactor ?? 2)
            .preferredColorScheme(.dark)
            .frame(width: 876, height: 740))
        host.frame = CGRect(x: 0, y: 0, width: 876, height: 740)
        host.layoutSubtreeIfNeeded()
    }

    /// 每种图标、标签都有一行的样品分类。
    private static func sample(_ id: String) -> CategoryState {
        let groups = switch id {
        case "user_caches": ["app_cache", "temp_cache", "drag_copy", "temp_cache"]
        case "xcode": ["derived_data", "device_support", "simulator_cache"]
        case "dev_caches": ["npm"]
        case Catalog.models: ["huggingface", "ollama"]
        default: [id]
        }
        let names = ["com.example.app", "clang", "copy", "com.apple.metal"]
        let items = groups.enumerated().map { i, group in
            ScanItem(path: "/\(id)/\(i)", name: names[i % names.count], group: group, bytes: 1_000_000,
                     reclaimable: i == 0 ? 0 : 1_000_000, selected: i == 0, note: i == 1 ? "running" : nil,
                     viewOnly: group == "ollama")
        }
        return CategoryState(id: id, items: items, denied: false)
    }
}

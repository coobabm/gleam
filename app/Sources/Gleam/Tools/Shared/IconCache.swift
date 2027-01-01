import AppKit
import Observation
import SwiftUI

// 应用图标缓存：以应用路径为键，在后台把图标画成正好那么大的 CGImage，
// 主线程只读缓存（做法同 Catalog.swift 的 AppLookup）。还没画好时视图先显示占位，画好后自己刷新。

@MainActor
@Observable
final class IconCache {
    static let shared = IconCache()

    private(set) var icons: [String: CGImage] = [:]
    @ObservationIgnored private var requested: Set<String> = []

    private func key(_ path: String, _ px: Int) -> String { "\(px)|\(path)" }

    /// 已经画好的图标；没有就返回 nil 并在后台开始画。
    func icon(forPath path: String, side: CGFloat, scale: CGFloat) -> CGImage? {
        let px = Int((side * scale).rounded())
        if let img = icons[key(path, px)] { return img }
        prefetch([path], side: side, scale: scale)
        return nil
    }

    /// 在后台把这些应用的图标画好，每 20 个交回主线程一次。
    func prefetch(_ paths: [String], side: CGFloat, scale: CGFloat) {
        let px = Int((side * scale).rounded())
        let todo = paths.filter { !requested.contains(key($0, px)) }
        guard !todo.isEmpty, px > 0 else { return }
        requested.formUnion(todo.map { key($0, px) })
        Task.detached(priority: .utility) {
            var batch: [(String, CGImage)] = []
            for (n, p) in todo.enumerated() {
                if let img = Self.render(NSWorkspace.shared.icon(forFile: p), side: px) { batch.append((p, img)) }
                if batch.count == 20 || n == todo.count - 1 {
                    let done = batch
                    batch = []
                    await MainActor.run {
                        for (p, img) in done { IconCache.shared.icons["\(px)|\(p)"] = img }
                    }
                }
            }
        }
    }

    nonisolated private static func render(_ image: NSImage, side: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        ns.imageInterpolation = .high
        NSGraphicsContext.current = ns
        image.draw(in: CGRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}

/// 应用图标视图（按路径）：画好之前显示占位。
struct AppIconImage: View {
    var path: String
    var side: CGFloat = 32
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            if let img = IconCache.shared.icon(forPath: path, side: side, scale: scale) {
                Image(decorative: img, scale: scale)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: side * 0.6))
                    .foregroundStyle(.dim(0.35))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

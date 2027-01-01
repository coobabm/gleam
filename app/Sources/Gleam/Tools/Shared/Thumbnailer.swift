import AppKit
import Darwin
import QuickLookThumbnailing
import SwiftUI

// 文件缩略图：QLThumbnailGenerator 在后台生成，
// 只给看得见的行生成（视图消失就取消），LRU 缓存 300 张。云端占位文件（dataless）从不生成，免得触发下载。

@MainActor
final class Thumbnailer {
    static let shared = Thumbnailer()
    static let capacity = 300

    private var cache: [String: CGImage] = [:]
    private var order: [String] = []

    private func key(_ path: String, _ px: Int) -> String { "\(px)|\(path)" }

    /// 已经生成好的缩略图（不触发生成）。
    func cached(_ path: String, side: CGFloat, scale: CGFloat) -> CGImage? {
        cache[key(path, Int(side * scale))]
    }

    /// 取缩略图：有缓存直接给，没有就在后台生成。调用方的 Task 被取消时生成请求也取消。
    func thumbnail(_ path: String, side: CGFloat, scale: CGFloat) async -> CGImage? {
        let k = key(path, Int(side * scale))
        if let img = cache[k] {
            touch(k)
            return img
        }
        // lstat 放到后台：云盘目录里它也可能要等一会儿
        let dataless = await Task.detached(priority: .utility) { Self.isDataless(path) }.value
        guard !dataless, !Task.isCancelled else { return nil }
        let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: side, height: side),
                                               scale: scale, representationTypes: [.thumbnail, .icon])
        let gen = QLThumbnailGenerator.shared
        let img: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                gen.generateBestRepresentation(for: req) { rep, _ in cont.resume(returning: rep?.cgImage) }
            }
        } onCancel: {
            gen.cancel(req)
        }
        guard let img, !Task.isCancelled else { return nil }
        cache[k] = img
        touch(k)
        while order.count > Self.capacity { cache[order.removeFirst()] = nil }
        return img
    }

    private func touch(_ k: String) {
        if let i = order.firstIndex(of: k) { order.remove(at: i) }
        order.append(k)
    }

    /// SF_DATALESS：内容不在本机，读它会触发下载。
    nonisolated static func isDataless(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return true }
        return st.st_flags & 0x4000_0000 != 0
    }
}

/// 一个方形缩略图；还没生成好时显示类型图标。
struct ThumbnailView: View {
    var path: String
    var side: CGFloat
    var symbol: String
    var tint: Color
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: scale)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .transition(.opacity)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.45, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: side, height: side)
                    .background(RoundedRectangle(cornerRadius: side * 0.26, style: .continuous).fill(tint.opacity(0.16)))
            }
        }
        .frame(width: side, height: side)
        .task(id: path) {
            if let hit = Thumbnailer.shared.cached(path, side: side, scale: scale) {
                image = hit
                return
            }
            if image != nil { image = nil } // 这一行换了文件：先退回类型图标，不留着上一个的缩略图
            let img = await Thumbnailer.shared.thumbnail(path, side: side, scale: scale)
            // 不渐显：每张图一次 withAnimation 会让整页逐帧重算，两千行的列表滚起来就掉到 70 帧
            if let img, !Task.isCancelled { image = img }
        }
        .accessibilityHidden(true)
    }
}

import AppKit
import SwiftUI

/// 图标正中的“微光”：一道斜着的长光芒，偏下的地方横着一道短得多的，旁边飘着一粒小光点。
///
/// 是自己画的形状。苹果的条款不许把 SF Symbols（以及和它很像的图形）用在应用图标和标志里，
/// 所以不要换回系统的 sparkle，也不要改成端正、四边一样长、和它分不出来的样子。
struct GlintMark: Shape {
    func path(in rect: CGRect) -> Path {
        // 坐标以边长 100 的方框为准：交叉点在 (46, 58)，上面的光芒比下面的长，整个再往右斜 14 度。
        let turn = Angle.degrees(14).radians
        let k = min(rect.width, rect.height) / 100
        let pt = { (x: CGFloat, y: CGFloat) in
            let (dx, dy) = ((x - 50) * k, (y - 50) * k)
            return CGPoint(x: rect.midX + dx * cos(turn) - dy * sin(turn),
                           y: rect.midY + dx * sin(turn) + dy * cos(turn))
        }
        let tips = [pt(46, 2), pt(74, 58), pt(46, 98), pt(18, 58)]
        // 相邻两道光芒之间的收束点：离交叉点越近，光芒越细。
        let waists = [pt(49, 55), pt(49, 61), pt(43, 61), pt(43, 55)]
        var p = Path()
        p.move(to: tips[0])
        for i in tips.indices { p.addQuadCurve(to: tips[(i + 1) % tips.count], control: waists[i]) }
        p.closeSubpath()
        let dot = pt(75, 24), r = 5.5 * k
        p.addEllipse(in: CGRect(x: dot.x - r, y: dot.y - r, width: r * 2, height: r * 2))
        return p
    }
}

/// 应用图标：圆角方块里一颗发光的玻璃球。打包脚本用 `--export-icon` 把它渲染成 PNG。
struct AppIconView: View {
    var body: some View {
        let s: CGFloat = 1024
        let body: CGFloat = 824
        let shape = RoundedRectangle(cornerRadius: body * 0.2237, style: .continuous)
        ZStack {
            shape
                .fill(MeshGradient(width: 3, height: 3,
                                   points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.55, 0.45], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                                   colors: [Color(hex: 0x0B1730), Color(hex: 0x1E1B4B), Color(hex: 0x0B1730),
                                            Color(hex: 0x0C3442), Color(hex: 0x0F766E), Color(hex: 0x172A78),
                                            Color(hex: 0x06111C), Color(hex: 0x0C3442), Color(hex: 0x0B1730)]))
                .overlay {
                    ZStack {
                        Circle()
                            .fill(Color(hex: 0x2DD4BF).opacity(0.5))
                            .frame(width: 560, height: 560)
                            .blur(radius: 80)
                        Circle()
                            .stroke(Color(hex: 0x99F6E4).opacity(0.7),
                                    style: StrokeStyle(lineWidth: 10, lineCap: .round, dash: [4, 34]))
                            .frame(width: 600, height: 600)
                        Circle()
                            .fill(RadialGradient(colors: [Color(hex: 0xCCFBF1), Color(hex: 0x2DD4BF), Color(hex: 0x0F3D5E), Color(hex: 0x111339)],
                                                 center: UnitPoint(x: 0.33, y: 0.27), startRadius: 6, endRadius: 400))
                            .frame(width: 470, height: 470)
                            .overlay(
                                Ellipse()
                                    .fill(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                                    .frame(width: 300, height: 150)
                                    .offset(y: -128)
                            )
                            .overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 5))
                        GlintMark()
                            .fill(.white)
                            .frame(width: 300, height: 300)
                            .shadow(color: .white.opacity(0.7), radius: 16)
                            .offset(x: 6, y: 14)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.05)],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: 6))
                .frame(width: body, height: body)
                .shadow(color: .black.opacity(0.3), radius: 20, y: 10)
        }
        .frame(width: s, height: s)
    }
}

enum IconExporter {
    @MainActor
    static func export(to path: String) {
        let renderer = ImageRenderer(content: AppIconView())
        renderer.scale = 1
        guard let cg = renderer.cgImage else {
            FileHandle.standardError.write("图标渲染失败\n".data(using: .utf8)!)
            exit(1)
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            FileHandle.standardError.write("写入失败：\(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }
}

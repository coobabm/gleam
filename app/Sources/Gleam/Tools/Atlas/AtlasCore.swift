import SwiftUI

// 星图正中的玻璃核心：现在在哪个文件夹、它有多大；点它返回上一层。
// 浏览时是静态的（和 OrbView.sphere 同一套渐变，没有粒子、没有 TimelineView）；扫描时换成转着的 OrbView。

struct AtlasCore: View {
    let model: AtlasModel
    /// 地图边长。
    var side: CGFloat
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        let d = AtlasGeo.radius(side: side) * CGFloat(AtlasGeo.core) * 2
        let scanning = model.stage == .scanning
        ZStack {
            if scanning {
                OrbView(phase: .scanning, palette: .atlas, progress: 0, size: d * 0.9, burst: model.burst, gulp: 0, charge: 0) {
                    AtlasScanReadout(tools: model.tools, size: d)
                }
                .transition(.opacity)
            } else {
                AtlasGlass(size: d)
                    .overlay { AtlasCoreText(model: model, size: d) }
                    // 环撞进来：吞一下，峰值在 60 ms，然后回弹
                    .keyframeAnimator(initialValue: 1.0, trigger: model.gulp) { view, s in
                        view.scaleEffect(s)
                    } keyframes: { _ in
                        CubicKeyframe(reduceMotion ? 1 : 1.05, duration: 0.06)
                        SpringKeyframe(1.0, duration: 0.5, spring: .init(response: 0.32, dampingRatio: 0.55))
                    }
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(!scanning)
    }
}

/// 一颗静止的玻璃球。
struct AtlasGlass: View {
    var size: CGFloat
    private let palette = Palette.atlas

    var body: some View {
        sphere
            .frame(width: size, height: size)
            .clipShape(Circle())
            .drawingGroup()
            .background {
                Circle()
                    .fill(RadialGradient(colors: [palette.glow.opacity(0.46), palette.glow.opacity(0.12), .clear],
                                         center: .center, startRadius: size * 0.42, endRadius: size * 0.80))
                    .frame(width: size * 1.6, height: size * 1.6)
            }
    }

    private var sphere: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(stops: [.init(color: palette.accent, location: 0),
                                             .init(color: palette.glow, location: 0.20),
                                             .init(color: palette.mid, location: 0.60),
                                             .init(color: palette.deep, location: 1)],
                                     center: UnitPoint(x: 0.30, y: 0.22), startRadius: 0, endRadius: size * 0.84))
            // 中间压暗一点，字才清楚
            Circle()
                .fill(RadialGradient(colors: [Color(hex: 0x03101C).opacity(0.58), Color(hex: 0x03101C).opacity(0.34), .clear],
                                     center: .center, startRadius: 0, endRadius: size * 0.46))
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.46), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.60, height: size * 0.28)
                .offset(y: -size * 0.32)
                .blur(radius: 2)
            Ellipse()
                .fill(EllipticalGradient(stops: [.init(color: palette.accent.opacity(0.34), location: 0),
                                                 .init(color: palette.accent.opacity(0.16), location: 0.5),
                                                 .init(color: palette.accent.opacity(0), location: 1)],
                                         center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5))
                .frame(width: size * 0.82, height: size * 0.30)
                .offset(y: size * 0.38)
            Circle()
                .strokeBorder(AngularGradient(colors: [.white.opacity(0.80), .white.opacity(0.10), .white.opacity(0.45),
                                                       .white.opacity(0.06), .white.opacity(0.80)],
                                              center: .center, angle: .degrees(-128)), lineWidth: 1.5)
        }
    }
}

private struct AtlasCoreText: View {
    let model: AtlasModel
    var size: CGFloat

    var body: some View {
        let up = model.crumbs.count > 1
        let over = model.pointer.overCore && up
        VStack(spacing: size * 0.012) {
            ZStack {
                Image(systemName: "chevron.compact.up")
                    .font(.system(size: size * 0.12, weight: .semibold))
                    .foregroundStyle(.white.opacity(over ? 1 : 0.55))
                    .offset(y: over ? -3 : 0)
                    .opacity(up ? 1 : 0)
            }
            .frame(height: size * 0.09)
            Text(model.focus.name)
                .font(.rounded(size * 0.088, .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: size * 0.74)
                .contentTransition(.opacity)
                .id(model.focus.node)
                .transition(.opacity)
            BytesText(bytes: Double(model.focus.bytes), size: size * 0.20)
                .foregroundStyle(.white)
                .gpuText()
            // 有读不了的文件夹时数字只是下限：哪些读不了，点左上角的牌子看（AtlasUnreadable）
            Text(over ? "返回上一层" : (model.focus.partial ? "至少 " : "") + AtlasText.files(model.focus.files))
                .font(.rounded(size * 0.064, .medium))
                .foregroundStyle(.white.opacity(0.78))
                .monospacedDigit()
                .contentTransition(.opacity)
        }
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        .animation(.hitShort, value: over)
    }
}

/// 扫描中球里的字：字节数往上滚。单独一个小视图，每秒 15 次的进度只重算它。
private struct AtlasScanReadout: View {
    let tools: ToolsModel
    var size: CGFloat

    var body: some View {
        let p = tools.index.progress
        VStack(spacing: 2) {
            BytesText(bytes: Double(p?.bytes ?? 0), size: size * 0.20)
                .foregroundStyle(.white)
                .gpuText()
                .animation(.linear(duration: 0.1), value: p?.bytes ?? 0)
            Text(p.map { AtlasText.files($0.files) } ?? "正在准备")
                .font(.rounded(size * 0.066, .medium))
                .foregroundStyle(.white.opacity(0.8))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

import AppKit
import SwiftUI

// 菜单栏上的那一小块：一颗小光球，可以带一个紧凑的数字。
//
// 整块画成一张 NSImage 再交给 MenuBarExtra：菜单栏里的 SwiftUI 文字不保证保留等宽数字和行高，画成图才能让
// 宽度固定、数字不跳。平时是模板图，深色浅色菜单栏由系统上色；内存或磁盘告急时光球变成橙色、红色，
// 中间镂空一个感叹号（不靠颜色也看得出来），字还是菜单栏平常的黑或白。
// 只有四舍五入后的文字变了才重画，没有时间轴，也没有动画。

/// 菜单栏上显示什么。
enum MonitorLabelStyle: String, CaseIterable, Sendable {
    case icon, cpu, memory, network, disk

    static let key = "menuBarMonitorLabel"

    static var saved: MonitorLabelStyle {
        UserDefaults.standard.string(forKey: key).flatMap(MonitorLabelStyle.init) ?? .icon
    }

    var title: String {
        switch self {
        case .icon: return "只显示光球"
        case .cpu: return "CPU 占用"
        case .memory: return "内存占用"
        case .network: return "网速"
        case .disk: return "磁盘可用"
        }
    }
}

/// 菜单栏那一块的全部内容。和上次相等就不重画。
struct LabelSnapshot: Equatable, Sendable {
    /// 一行或两行文字；只显示图标时为空。
    var lines: [String] = []
    /// 这种样式里最宽的文字：宽度按它留，数字变了左右不晃。
    var widest: [String] = []
    var tone: MonitorTone = .normal
    /// 旁白念的话。
    var spoken = "Gleam 仪表"

    static func make(_ style: MonitorLabelStyle, _ s: MonitorSample) -> LabelSnapshot {
        let pressure = s.memory.map { MonitorTone($0.pressure) } ?? .normal
        var l = LabelSnapshot(tone: pressure)
        switch style {
        case .icon:
            break
        case .cpu:
            let p = s.cpu.map { "\(MonitorFormat.percent($0.total))%" } ?? "–"
            l.lines = ["CPU " + p]
            l.widest = ["CPU 100%"]
            l.spoken = "Gleam 仪表，CPU 占用 " + (s.cpu == nil ? "正在读取" : p)
        case .memory:
            let p = s.memory.map { "\(MonitorFormat.percent($0.fraction))%" } ?? "–"
            l.lines = ["内存 " + p]
            l.widest = ["内存 100%"]
            l.spoken = "Gleam 仪表，内存占用 " + p
        case .network:
            let up = s.net.map { MonitorFormat.rateText($0.up) } ?? "–"
            let down = s.net.map { MonitorFormat.rateText($0.down) } ?? "–"
            l.lines = ["↑ " + up, "↓ " + down]
            l.widest = ["↓ 888 MB/s"]
            l.spoken = "Gleam 仪表，下载 \(down)，上传 \(up)"
        case .disk:
            // 菜单栏上只到整数：小数一直在跳，看不出意义
            let f = s.disk.map { Self.wholeUnits($0.free) } ?? "–"
            l.lines = ["可用 " + f]
            l.widest = ["可用 888 GB"]
            l.tone = max(pressure, s.disk?.level ?? .normal)
            l.spoken = "Gleam 仪表，磁盘可用 " + f
        }
        if pressure != .normal { l.spoken += "，内存压力" + (pressure == .critical ? "紧张" : "偏高") }
        return l
    }

    private static func wholeUnits(_ b: Int64) -> String {
        if b >= 1_000_000_000_000 { return String(format: "%.1f TB", Double(b) / 1e12) }
        if b >= 1_000_000_000 { return "\(b / 1_000_000_000) GB" }
        return "\(max(b, 0) / 1_000_000) MB"
    }
}

enum MonitorLabelImage {
    static let height: CGFloat = 18
    private static let orb: CGFloat = 13
    private static let gap: CGFloat = 5

    /// 告急时光球的颜色。浅色菜单栏上用深一些的：系统橙在浅灰底上只有 1.9:1，看不清。
    private static func alarm(_ t: MonitorTone, dark: Bool) -> NSColor {
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1) }
        return t == .critical ? (dark ? .systemRed : c(0xC8, 0x22, 0x1E)) : (dark ? .systemOrange : c(0xCC, 0x58, 0x00))
    }

    /// 画成一张图。平时是模板图（系统上色）；告急时只有光球变成橙、红，字还是菜单栏平常的黑或白。
    /// dark：菜单栏现在是深是浅，见 MenuBarShade。不知道时仍然画成模板图：没有颜色，但字一定看得清。
    /// 不能在画的那一刻看 NSAppearance.currentDrawing：拿到的可能是应用自己的深色，浅色菜单栏上就成了白底白字。
    static func image(_ s: LabelSnapshot, dark: Bool? = nil) -> NSImage {
        let font = s.lines.count > 1 ? NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
            : NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        func width(_ t: String) -> CGFloat { (t as NSString).size(withAttributes: [.font: font]).width }
        let text = s.lines.isEmpty ? 0 : ceil((s.widest + s.lines).map(width).max() ?? 0)
        let size = NSSize(width: orb + 2 + (text > 0 ? gap + text : 0), height: height)
        let tone = s.tone, lines = s.lines
        let img = NSImage(size: size, flipped: false) { _ in
            let ink: NSColor = tone != .normal && dark == true ? .white : .black
            drawOrb(in: NSRect(x: 1, y: (height - orb) / 2, width: orb, height: orb),
                    ink: tone == .normal ? ink : dark.map { alarm(tone, dark: $0) } ?? ink, mark: tone != .normal)
            guard !lines.isEmpty else { return true }
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let x = 1 + orb + gap
            if lines.count == 1 {
                // 按大写字母的高度居中，和旁边系统图标的数字对齐
                let y = (height - font.capHeight) / 2
                (lines[0] as NSString).draw(at: NSPoint(x: x, y: y + font.descender), withAttributes: attrs)
            } else {
                for (i, line) in lines.prefix(2).enumerated() {
                    // 箭头靠左对齐，数字和单位靠右对齐：位数变了箭头不动
                    let y = i == 0 ? height / 2 + 1 : 1.5
                    let arrow = String(line.prefix(1)), rest = String(line.dropFirst(2))
                    (arrow as NSString).draw(at: NSPoint(x: x, y: y + font.descender), withAttributes: attrs)
                    (rest as NSString).draw(at: NSPoint(x: x + text - width(rest), y: y + font.descender), withAttributes: attrs)
                }
            }
            return true
        }
        img.isTemplate = tone == .normal || dark == nil
        img.accessibilityDescription = s.spoken
        return img
    }

    /// 玻璃光球：左上最亮、右下渐暗，外面一圈细边，右上角一点微光。mark：告急，球更实，中间镂空一个感叹号。
    private static func drawOrb(in r: NSRect, ink: NSColor, mark: Bool) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let c = ink.usingColorSpace(.sRGB)?.cgColor ?? ink.cgColor
        let body = r.insetBy(dx: 1.7, dy: 1.7)
        ctx.saveGState()
        ctx.addEllipse(in: body)
        ctx.clip()
        let stops = [c.copy(alpha: 1), c.copy(alpha: mark ? 0.96 : 0.82), c.copy(alpha: mark ? 0.84 : 0.34)].compactMap { $0 } as CFArray
        if let g = CGGradient(colorsSpace: space, colors: stops, locations: [0, 0.42, 1]) {
            let p = CGPoint(x: body.minX + body.width * 0.36, y: body.minY + body.height * 0.68)
            ctx.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: body.width * 0.82,
                                   options: .drawsAfterEndLocation)
        }
        if mark {
            ctx.setBlendMode(.clear)
            ctx.addPath(CGPath(roundedRect: CGRect(x: r.midX - 0.9, y: r.midY - 0.9, width: 1.8, height: 4.4), cornerWidth: 0.9, cornerHeight: 0.9, transform: nil))
            ctx.addEllipse(in: CGRect(x: r.midX - 1, y: r.midY - 3.7, width: 2, height: 2))
            ctx.fillPath()
        }
        ctx.restoreGState()
        ctx.setStrokeColor(c.copy(alpha: 0.9) ?? c)
        ctx.setLineWidth(1)
        // 外圈留一个缺口，微光从缺口里冒出来
        ctx.addArc(center: CGPoint(x: r.midX, y: r.midY), radius: r.width / 2 - 0.5, startAngle: .pi * 0.36,
                   endAngle: .pi * 0.14, clockwise: false)
        ctx.setLineCap(.round)
        ctx.strokePath()
        ctx.setFillColor(c)
        let a = CGFloat.pi * 0.25, R = r.width / 2 - 0.2
        ctx.fillEllipse(in: CGRect(x: r.midX + cos(a) * R - 1.1, y: r.midY + sin(a) * R - 1.1, width: 2.2, height: 2.2))
    }
}

/// 菜单栏现在是深是浅。它跟着壁纸走，和系统的深浅外观不是一回事，只能问菜单栏里自己的那个按钮。
/// 只在告急、要上颜色时才去找；变了会来通知。
@MainActor
final class MenuBarShade {
    var onChange: (() -> Void)?
    private weak var button: NSView?
    private var watch: NSKeyValueObservation?

    /// nil：还没放进菜单栏，或者认不出来。
    var isDark: Bool? {
        if button?.window == nil {
            button = NSApplication.shared.windows.first { $0.className.contains("StatusBar") }?.contentView
            watch = button?.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.onChange?() } }
            }
        }
        return button.map { Self.isDark($0.effectiveAppearance) }
    }

    nonisolated static func isDark(_ a: NSAppearance) -> Bool {
        let m = a.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return m == .darkAqua || m == .vibrantDark
    }
}

/// MenuBarExtra 的 label。
struct MonitorLabel: View {
    let monitor: MonitorModel

    var body: some View {
        Image(nsImage: monitor.labelImage)
            .accessibilityLabel(monitor.label.spoken)
    }
}

/// 整个菜单栏场景。GleamApp 的 body 里加一行就行；测试模式下永远不插入菜单栏。
struct MonitorScene: Scene {
    let monitor: MonitorModel
    // 用 @AppStorage 而不是读 monitor.inserted：场景要靠它知道开关变了；系统把图标拖出菜单栏时也是写回这里，
    // MonitorModel 听着 UserDefaults 的变化，会跟着停掉采样
    @AppStorage(MonitorLifecycle.key) private var on = false

    var body: some Scene {
        MenuBarExtra(isInserted: TestMode.on ? .constant(false) : $on) {
            MonitorPanel(monitor: monitor)
        } label: {
            MonitorLabel(monitor: monitor)
        }
        .menuBarExtraStyle(.window)
    }
}

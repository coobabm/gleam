import AppKit
import CoreText
import SwiftUI

// 环上的字：沿着圆弧排，直接取字形轮廓拼成路径，在后台算好；画的时候只填两三条路径。
// 上半圈的字头朝外、顺时针读，下半圈的字头朝内、逆时针读，所以哪里都不会倒过来。
// 字号是固定的 pt，所以它和地图的实际半径有关：窗口大小变了要重排一次（同样在后台）。

struct AtlasLabels: Sendable {
    /// 亮底上用深色字，暗底上用白字。
    var dark = Path()
    var light = Path()
    var lightSmall = Path()
    var darkSmall = Path()
    /// 排版时的半径（pt）。
    var radius: CGFloat = 0
    var count = 0

    static let maxFirst = 12
    static let maxSecond = 10

    private struct Fonts {
        let name: CTFont, size: CTFont, second: CTFont

        init() {
            func make(_ s: CGFloat, _ w: NSFont.Weight) -> CTFont {
                let f = NSFont.systemFont(ofSize: s, weight: w)
                return (f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: s) } ?? f) as CTFont
            }
            name = make(12, .semibold)
            size = make(10, .medium)
            second = make(10.5, .medium)
        }
    }

    static func make(_ layout: AtlasLayout, _ slice: AtlasSlice, radius R: CGFloat) -> AtlasLabels {
        var out = AtlasLabels()
        out.radius = R
        guard R > 60 else { return out }
        let fonts = Fonts()
        let light = CGMutablePath(), dark = CGMutablePath(), lightS = CGMutablePath(), darkS = CGMutablePath()
        for k in 1...2 {
            let r0 = CGFloat(AtlasGeo.inner[k]) * R, r1 = CGFloat(AtlasGeo.outer[k]) * R
            let mid = (r0 + r1) / 2
            let twoLines = k == 1 && r1 - r0 >= 33
            var used = 0
            // 从最大的开始：放得下的先占名额
            let segs = layout.byRing[k - 1].sorted { layout.end[Int($0)] - layout.start[Int($0)] > layout.end[Int($1)] - layout.start[Int($1)] }
            for s in segs {
                if used >= (k == 1 ? maxFirst : maxSecond) { break }
                let i = Int(s)
                let arc = CGFloat(layout.end[i] - layout.start[i]) * mid
                let room = arc - 13
                if room < 22 { break }
                if layout.key[i].special == .locked || layout.key[i].special == .cloud || layout.key[i].special == .mount { continue }
                let row = Int(layout.row[i])
                let full = line(slice.title(row), k == 1 ? fonts.name : fonts.second)
                let width = CTLineGetTypographicBounds(full, nil, nil, nil)
                // 放不下大半个名字的不写：看不懂，还乱
                let shown: CTLine
                if width <= room { shown = full }
                else if room >= 50, room >= width * 0.62,
                        let cut = CTLineCreateTruncatedLine(full, room, .end, line("…", k == 1 ? fonts.name : fonts.second)) { shown = cut }
                else { continue }
                let angle = CGFloat(layout.start[i] + layout.end[i]) / 2
                let flip = angle > .pi * 0.56 && angle < .pi * 1.44
                let onDark = prefersLightText(layout.key[i])
                used += 1
                let big = onDark ? light : dark, small = onDark ? lightS : darkS
                if twoLines {
                    let sz = line(Bytes.format(slice.bytes(row)), fonts.size)
                    let fits = CTLineGetTypographicBounds(sz, nil, nil, nil) <= room
                    place(shown, on: big, angle: angle, r: fits ? mid + (flip ? -7 : 7) : mid, cap: 8.6, flip: flip)
                    if fits { place(sz, on: small, angle: angle, r: mid + (flip ? 8.5 : -8.5), cap: 7.2, flip: flip) }
                } else {
                    place(shown, on: k == 1 ? big : small, angle: angle, r: mid, cap: k == 1 ? 8.6 : 7.5, flip: flip)
                }
                out.count += 1
            }
        }
        out.light = Path(light); out.dark = Path(dark)
        out.lightSmall = Path(lightS); out.darkSmall = Path(darkS)
        return out
    }

    /// 这个颜色上用白字还是深色字。
    private static func prefersLightText(_ key: AtlasKey) -> Bool {
        let c = AtlasColors.base(key)
        // 段的中部被压暗了四成，按压暗之后的亮度判断
        let l = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        return l < 0.80
    }

    private static func line(_ s: String, _ font: CTFont) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
    }

    /// 把一行字沿半径 r 的圆弧放上去，正中在 angle。cap 是大写字母的高度，用来把字的中线对到 r 上。
    private static func place(_ line: CTLine, on path: CGMutablePath, angle: CGFloat, r: CGFloat, cap: CGFloat, flip: Bool) {
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let base = flip ? r + cap / 2 : r - cap / 2
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let f = attrs[kCTFontAttributeName as String] else { continue }
            let font = f as! CTFont
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var pos = [CGPoint](repeating: .zero, count: n)
            var adv = [CGSize](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &pos)
            CTRunGetAdvances(run, CFRange(), &adv)
            for g in 0..<n {
                let half = adv[g].width / 2
                let u = pos[g].x + half - width / 2
                let a = flip ? angle - u / base : angle + u / base
                let s = sin(a), c = cos(a)
                // 字形的坐标是 x 向右、y 向上：映到「沿弧前进」和「朝字头」两个方向
                let dir: CGFloat = flip ? -1 : 1
                var t = CGAffineTransform(a: c * dir, b: s * dir, c: s * dir, d: -c * dir,
                                          tx: s * base - c * dir * half, ty: -c * base - s * dir * half)
                if let gp = CTFontCreatePathForGlyph(font, glyphs[g], &t) { path.addPath(gp) }
            }
        }
    }
}

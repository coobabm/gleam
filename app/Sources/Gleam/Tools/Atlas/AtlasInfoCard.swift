import SwiftUI

// 悬停（或键盘选中）时的信息卡：名字、类型 · 大小 · 占上一层多少、文件数和最近改动。
// 锚在扇区的形心旁边，自己找一个不盖住这条分支的位置；只在换了扇区时才变，不跟着指针逐帧移动。

struct AtlasInfoCard: View {
    let model: AtlasModel
    /// 地图边长。
    var side: CGFloat
    static let width: CGFloat = 212
    static let height: CGFloat = 76

    var body: some View {
        let version = model.layoutVersion
        let seg = model.pointer.active
        let dust = model.pointer.hoveredDust
        ZStack {
            if let page = model.page, model.stage == .ready {
                if let seg, seg < page.layout.count {
                    let row = Int(page.layout.row[seg])
                    card(page, row)
                        .position(place(page.layout.centroid(seg), page.layout.start[seg], page.layout.end[seg], Int(page.layout.ring[seg])))
                        .id("\(version).\(seg)")
                        .transition(.pop(0.96))
                } else if let dust, dust < page.layout.dust.count {
                    let d = page.layout.dust[dust], k = Int(d.ring)
                    dustCard(page, d)
                        .position(place(AtlasGeo.point((d.start + d.end) / 2, (AtlasGeo.inner[k] + AtlasGeo.outer[k]) / 2), d.start, d.end, k))
                        .id("\(version).d\(dust)")
                        .transition(.opacity)
                }
            }
        }
        .frame(width: side, height: side)
        .animation(.easeOut(duration: 0.12), value: seg)
        .animation(.easeOut(duration: 0.12), value: dust)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 卡片中心放哪：在形心周围试几个方向和距离，挑一个不盖住这一段（和它的后代）、不盖住核心、又离得最近的。
    /// 只在换了扇区时算一次。
    private func place(_ c: CGPoint, _ start: Float, _ end: Float, _ ring: Int) -> CGPoint {
        let R = AtlasGeo.radius(side: side)
        let w = Self.width, h = Self.height
        func at(_ a: Float, _ r: Float) -> CGPoint {
            let p = AtlasGeo.point(a, r)
            return CGPoint(x: side / 2 + p.x * R, y: side / 2 + p.y * R)
        }
        let home = CGPoint(x: side / 2 + c.x * R, y: side / 2 + c.y * R)
        // 要让开的点：这一段本身（权重大）和它外面的后代（权重小）
        var keep: [(CGPoint, CGFloat)] = []
        for k in 0...6 {
            let a = start + (end - start) * Float(k) / 6
            keep.append((at(a, (AtlasGeo.inner[ring] + AtlasGeo.outer[ring]) / 2), 60))
            keep.append((at(a, AtlasGeo.outer[ring]), 40))
            for o in stride(from: ring + 1, through: AtlasGeo.maxRing, by: 1) { keep.append((at(a, (AtlasGeo.inner[o] + AtlasGeo.outer[o]) / 2), 14)) }
        }
        var best = home, bestCost = CGFloat.infinity
        for step in 0..<20 {
            let t = CGFloat(step) / 20 * 2 * .pi
            for far in [CGFloat(1), 1.45, 1.95] {
                // 椭圆上的一点：横着放得远，竖着放得近，正好贴着卡片的边
                var p = CGPoint(x: home.x + cos(t) * (w / 2 + 26) * far, y: home.y + sin(t) * (h / 2 + 30) * far)
                p.x = min(max(p.x, w / 2 - 8), side - w / 2 + 8)
                p.y = min(max(p.y, h / 2 + 2), side - h / 2 - 2)
                let box = CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h).insetBy(dx: -5, dy: -5)
                var cost = hypot(p.x - home.x, p.y - home.y) * 0.45
                for (q, weight) in keep where box.contains(q) { cost += weight }
                // 核心
                let nx = min(max(side / 2, box.minX), box.maxX) - side / 2, ny = min(max(side / 2, box.minY), box.maxY) - side / 2
                let gap = hypot(nx, ny) - R * CGFloat(AtlasGeo.core)
                if gap < 0 { cost += 60 - gap * 1.2 }
                if cost < bestCost { bestCost = cost; best = p }
            }
        }
        return best
    }

    private func card(_ page: AtlasPage, _ row: Int) -> some View {
        let raw = page.slice.raw
        let kind = raw.nodeKind(row), flags = raw.nodeFlags(row)
        let type = TypeClass(rawValue: raw.typeClass[row]) ?? .other
        let seg = Int(page.layout.segOfRow[row])
        let inBasket = page.slice.path(of: row).map { model.tools.basket.contains($0) } ?? false
        let more = [kind == .dir || kind == .package || kind == .smallFiles ? AtlasText.files(Int64(raw.files[row])) : nil,
                    AtlasText.modified(raw.mtime[row])].compactMap { $0?.isEmpty == false ? $0 : nil }
        return body(title: page.slice.title(row), symbol: AtlasText.symbol(kind, type, flags), tint: AtlasColors.swatch(page.layout.key[seg]),
                    line: AtlasText.unknown(kind, page.slice.bytes(row)) ? "\(AtlasText.kind(kind, type, flags))，不知道有多大"
                        : "\(AtlasText.kind(kind, type, flags)) · \(Bytes.format(page.slice.bytes(row)))\n占\(Self.whole(page, Int(raw.parent[row]))) \(AtlasText.percent(page.slice.share(row)))",
                    detail: more.joined(separator: " · "), basket: inBasket, partial: flags.contains(.hasDenied))
    }

    /// 占的是谁的百分之几：外圈的比例是相对上一圈的，不是光球里写的那个数。
    private static func whole(_ page: AtlasPage, _ row: Int) -> String {
        let name = row == 0 ? AtlasNames.title(path: page.path) : page.slice.title(row)
        return row == 0 && page.path == ToolEnv.home ? "个人文件夹的" : "“\(name.count > 9 ? name.prefix(8) + "…" : name[...])”的"
    }

    private func dustCard(_ page: AtlasPage, _ d: AtlasLayout.Dust) -> some View {
        let whole = d.parent >= 0 ? page.slice.bytes(Int(page.layout.row[Int(d.parent)])) : page.bytes
        let span = d.parent >= 0 ? page.layout.end[Int(d.parent)] - page.layout.start[Int(d.parent)] : AtlasGeo.tau
        let share = Double((d.end - d.start) / max(span, 1e-6))
        return body(title: "星尘：\(d.items.formatted()) 个小项", symbol: "sparkles", tint: AtlasColors.swatch(d.key),
                    line: "合计 \(Bytes.format(Int64(Double(whole) * share)))\n占\(Self.whole(page, d.parent >= 0 ? Int(page.layout.row[Int(d.parent)]) : 0)) \(AtlasText.percent(share))",
                    detail: d.parent >= 0 ? "太小了画不出来，点一下进去看" : "太小了画不出来，在清单里看", basket: false, partial: false)
    }

    private func body(title: String, symbol: String, tint: Color, line: String, detail: String, basket: Bool, partial: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 18)
                Text(title).font(.rounded(13.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if basket {
                    Image(systemName: "tray.full.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.atlas.accent)
                }
            }
            Text(line).font(.rounded(12, .medium)).foregroundStyle(.dim(0.92)).monospacedDigit()
            if !detail.isEmpty { Text(detail).font(.rounded(11)).foregroundStyle(.onPanel).lineLimit(1) }
            if partial { Text("里面有些文件夹没有权限，实际会更大").font(.rounded(10.5)).foregroundStyle(Color(hex: 0xFCD34D)).lineLimit(1) }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(width: Self.width, alignment: .leading)
        .dockBacking(cornerRadius: 14)
        .glassPanel(cornerRadius: 14, highlight: tint.opacity(0.45))
        .shadow(color: .black.opacity(0.4), radius: 14, y: 6)
    }
}

import AppKit
import Observation
import QuartzCore
import SwiftUI

// 这一页的招牌：光球当放映机，一条真的胶片从它里面抽出来。
//
// - 每一格是能清理的东西里的一张真画面，格数按大小分给六组，下沿的颜色是它属于哪一组；勾着的亮，没勾的暗。
//   移走一批，那几格闪白、烧掉，后面的格子补上来：最快的一帧落在 sink 的打点上，然后刹住。胶片就这样越来越短。
// - 扫描时先抽出空白的片头，每看完一个工程就曝光一格，写上它的名字，片头圆圈里的数字是还剩几个。
// - 全部是 CALayer：位移由渲染服务器按屏幕刷新率做，主线程只在起步那一下设好动画。
//   两次抽片之间什么也不做；窗口看不见、减少动态效果时不抽。

struct ReelCell: Identifiable, Equatable, Sendable {
    var id: String
    /// 属于哪一项（移走它，这一格就烧掉）。
    var item: String
    var project: String
    var episode: String?
    var group: VideoGroup
    /// 画面的路径；没有画面的（缓存、依赖、声音）是 nil，画图标。
    var picture: String?
    var title: String
    var bytes: Int64

    static let limit = 18

    /// 按各组大小分格子：每组至少一格；同一组里按每一项的大小分；没有画面的格子均匀地夹在中间。
    static func cells(for items: [VideoItem]) -> [ReelCell] {
        let live = items.filter { $0.counted && $0.reclaimable > 0 }
        let total = live.reduce(0) { $0 + $1.reclaimable }
        guard total > 0 else { return [] }
        var placed: [(at: Double, cell: ReelCell)] = []
        for g in VideoGroup.pickable {
            let mine = live.filter { $0.group == g }.sorted { $0.reclaimable > $1.reclaimable }
            let sum = mine.reduce(0) { $0 + $1.reclaimable }
            guard sum > 0 else { continue }
            let n = max(1, Int((Double(limit) * Double(sum) / Double(total)).rounded()))
            // 第 k 格落在这一组累计大小的哪里，就是哪一项的
            var share: [Int: Int] = [:]
            var pick: [Int] = []
            for k in 0..<n {
                let target = (Double(k) + 0.5) / Double(n) * Double(sum)
                var acc = 0.0, i = 0
                while i < mine.count - 1, acc + Double(mine[i].reclaimable) < target { acc += Double(mine[i].reclaimable); i += 1 }
                pick.append(i)
                share[i, default: 0] += 1
            }
            var used: [Int: Int] = [:]
            for (k, i) in pick.enumerated() {
                let it = mine[i], nth = used[i, default: 0]
                used[i] = nth + 1
                let picture: String?
                switch g {
                case .frames:
                    let list = it.framePaths(max(2, share[i] ?? 1) + 1)
                    picture = list.isEmpty ? nil : list[min(nth, list.count - 1)]
                case .versions: picture = it.path
                case .intermediate: picture = it.isFilm ? it.path : nil
                default: picture = nil
                }
                let who = it.episode ?? (it.project as NSString).lastPathComponent
                placed.append(((Double(k) + 0.5) / Double(n) + Double(placed.count) * 1e-6,
                               ReelCell(id: it.path + "#\(nth)", item: it.path, project: it.project, episode: it.episode, group: g,
                                        picture: picture, title: "\(who) · \(it.title)", bytes: it.reclaimable)))
            }
        }
        return placed.sorted { $0.at < $1.at }.map(\.cell)
    }
}

/// 页面发给胶片的指令。视图没挂上时先记着，挂上那一刻照着摆好。
@MainActor
@Observable
final class FilmReelModel {
    /// 鼠标停在哪一格上。
    fileprivate(set) var hover: ReelCell?

    @ObservationIgnored fileprivate(set) var cells: [ReelCell] = []
    @ObservationIgnored fileprivate(set) var lit: Set<String> = []
    @ObservationIgnored fileprivate(set) var scanning = false
    @ObservationIgnored fileprivate var left = 0
    /// 只剩两三个时，下一个多半要看好几秒：片头里写上它的名字。
    @ObservationIgnored fileprivate var next: String?
    @ObservationIgnored fileprivate weak var view: FilmReelView?
    @ObservationIgnored var onOpen: ((ReelCell) -> Void)?

    func show(_ new: [ReelCell], lit: Set<String>, animated: Bool) {
        scanning = false
        cells = new
        self.lit = lit
        hover = nil
        view?.show(new, lit: lit, animated: animated)
    }

    func light(_ picked: Set<String>) {
        lit = picked
        view?.light(picked)
    }

    func burn(_ gone: (String) -> Bool) {
        let dead = Set(cells.filter { gone($0.item) }.map(\.id))
        guard !dead.isEmpty else { return }
        cells.removeAll { dead.contains($0.id) }
        hover = nil
        view?.burn(dead)
    }

    func beginScan() {
        scanning = true
        left = 0
        next = nil
        hover = nil
        view?.beginScan()
    }

    /// 看完一个工程：从镜头里抽出一格，写着它的名字。
    func expose(_ name: String, left: Int, next: String? = nil) {
        self.left = left
        self.next = next
        view?.expose(name)
    }

    /// 隔一会儿抽一格：平时是把尾巴上的一格送回镜头前，扫描时是抽一格空白片头。
    func advance() { view?.advance() }

    /// 自动演示：鼠标停在第 n 格上；-1 是移开。
    func probe(_ n: Int) { view?.point(at: n < 0 ? nil : CGPoint(x: FilmReelView.lead + (CGFloat(n) + 0.5) * FilmReelView.pitch, y: 40)) }
}

struct FilmReel: NSViewRepresentable {
    let model: FilmReelModel
    var still: Bool

    func makeNSView(context: Context) -> FilmReelView {
        let v = FilmReelView()
        v.model = model
        v.still = still
        model.view = v
        return v
    }

    func updateNSView(_ v: FilmReelView, context: Context) { v.still = still }
}

final class FilmReelView: NSView {
    static let height: CGFloat = 86
    private static let picture = CGSize(width: 106, height: 60)
    fileprivate static let pitch: CGFloat = 114
    /// 第一格从光球底下露出来的位置。
    fileprivate static let lead: CGFloat = 8

    fileprivate weak var model: FilmReelModel?
    /// 减少动态效果：直接换，不滑动。
    var still = false

    private final class Cell {
        let id: String
        let cell: ReelCell?
        let base = CALayer()
        let image = CALayer()
        let edge = CALayer()
        let flash = CALayer()
        var load: Task<Void, Never>?
        init(id: String, cell: ReelCell?) { self.id = id; self.cell = cell }
    }

    private let strip = CALayer()
    private var ring: [Cell] = []
    private var serial = 0
    private var hovered: Cell?
    private var placed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        let mask = CAGradientLayer()
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)]
        mask.locations = [0, 0.05, 0.86, 1]
        // 拿掉一格时系统会让整条胶片自己淡一下（sublayers 的默认动画）：滑着的胶片就叠出两份来。不要它
        strip.actions = ["sublayers": NSNull()]
        layer?.addSublayer(strip)
        layer?.mask = mask
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.mask?.frame = bounds
        strip.frame = bounds
        CATransaction.commit()
        if !placed, bounds.width > 0, let model {
            placed = true
            if model.scanning { beginScan() } else { show(model.cells, lit: model.lit, animated: false) }
        } else if placed {
            pad()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { ring.forEach { $0.load?.cancel() } }
    }

    // MARK: 摆放

    private func x(_ i: Int) -> CGFloat { Self.lead + (CGFloat(i) + 0.5) * Self.pitch }
    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }
    /// 露得出来的格数。
    private var visible: Int { Int((bounds.width / Self.pitch).rounded(.up)) + 1 }

    private func make(id: String, cell: ReelCell?) -> Cell {
        let c = Cell(id: id, cell: cell)
        c.base.bounds = CGRect(x: 0, y: 0, width: Self.pitch, height: Self.height)
        c.base.contents = FilmArt.base(size: c.base.bounds.size, scale: scale)
        c.base.contentsScale = scale
        c.image.frame = CGRect(x: (Self.pitch - Self.picture.width) / 2, y: (Self.height - Self.picture.height) / 2,
                               width: Self.picture.width, height: Self.picture.height)
        c.image.cornerRadius = 4
        c.image.masksToBounds = true
        c.image.contentsGravity = .resizeAspectFill
        c.image.contentsScale = scale
        c.image.backgroundColor = CGColor(srgbRed: 0.09, green: 0.07, blue: 0.1, alpha: 1)
        c.edge.frame = CGRect(x: 0, y: Self.picture.height - 3, width: Self.picture.width, height: 3)
        c.flash.frame = c.image.bounds
        c.flash.backgroundColor = CGColor(srgbRed: 1, green: 0.94, blue: 0.86, alpha: 1)
        c.flash.opacity = 0
        c.image.addSublayer(c.edge)
        c.image.addSublayer(c.flash)
        c.base.addSublayer(c.image)
        return c
    }

    private func make(_ r: ReelCell) -> Cell {
        let c = make(id: r.id, cell: r)
        c.edge.backgroundColor = Self.cg(r.group.hex)
        c.image.contents = FilmArt.symbol(r.group, size: Self.picture, scale: scale)
        if let p = r.picture {
            let s = scale
            c.load = Task { [weak c] in
                guard let img = await Framed.picture(p, side: 112, size: Self.picture, scale: s), !Task.isCancelled, let c else { return }
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.2)
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.2
                c.image.add(fade, forKey: "develop")
                c.image.contents = img
                CATransaction.commit()
            }
        }
        return c
    }

    static func cg(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
    }

    private static let hit = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)

    /// 位移：起步最快，随后刹住。from 不给就从现在画面上的位置接着走。
    private func slide(_ l: CALayer, to: CGPoint, from: CGPoint? = nil, duration: Double = 0.55) {
        let start = from ?? l.presentation()?.position ?? l.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        l.position = to
        CATransaction.commit()
        guard !still, start != to else { l.removeAnimation(forKey: "slide"); return }
        let a = CABasicAnimation(keyPath: "position")
        a.fromValue = start
        a.toValue = to
        a.duration = duration
        a.timingFunction = Self.hit
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        l.add(a, forKey: "slide")
    }

    private func home(_ i: Int) -> CGPoint { CGPoint(x: x(i), y: Self.height / 2) }

    private func put(_ c: Cell, at p: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        c.base.position = p
        if c.base.superlayer == nil { strip.addSublayer(c.base) }
        CATransaction.commit()
    }

    private func discard(_ c: Cell) {
        c.load?.cancel()
        c.base.removeFromSuperlayer()
        if hovered === c { hovered = nil }
    }

    // MARK: 指令

    func show(_ cells: [ReelCell], lit: Set<String>, animated: Bool) {
        guard placed else { return }
        let old = Dictionary(ring.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // 从现在排在最前面、换过以后还在的那一格接着排，画面不会整条跳
        var list = cells
        if animated, let first = ring.first(where: { c in cells.contains { $0.id == c.id } }), let at = cells.firstIndex(where: { $0.id == first.id }) {
            list = Array(cells[at...] + cells[..<at])
        }
        let keep = Set(list.map(\.id))
        for c in ring where !keep.contains(c.id) {
            if animated, !still { leave(c) } else { discard(c) }
        }
        ring = list.enumerated().map { i, r in
            if let c = old[r.id] {
                slide(c.base, to: home(i))
                return c
            }
            let c = make(r)
            put(c, at: home(i))
            if !still, i < visible {
                // 从镜头里依次抽出来
                slide(c.base, to: home(i), from: animated ? CGPoint(x: x(i) + 40, y: Self.height / 2) : home(-1), duration: 0.5 + Double(i) * 0.035)
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0
                a.toValue = 1
                a.duration = 0.22
                c.base.add(a, forKey: "in")
            }
            return c
        }
        pad()
        light(lit, instantly: !animated)
    }

    /// 画面不够铺满时，后面接没曝光的空白片子，一直到右边淡出的地方：不然胶片在半空一刀切断。
    /// from：从右边几格以外滑过来（移走了几格，后面的补上来）。
    private func pad(from shift: Int = 0) {
        guard let model, !model.scanning else { return }
        let real = ring.count { $0.cell != nil }
        let want = real == 0 ? 0 : max(0, visible - real)
        var have = ring.count - real
        while have > want { discard(ring.removeLast()); have -= 1 }
        while have < want {
            serial += 1
            let c = make(id: "blank#\(serial)", cell: nil)
            c.image.contents = FilmArt.blank(size: Self.picture, scale: scale)
            put(c, at: home(ring.count + shift))
            if shift > 0 { slide(c.base, to: home(ring.count), duration: 0.7) }
            ring.append(c)
            have += 1
        }
    }

    func light(_ picked: Set<String>) { light(picked, instantly: false) }

    private func light(_ picked: Set<String>, instantly: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(instantly || still)
        CATransaction.setAnimationDuration(0.25)
        CATransaction.setAnimationTimingFunction(Self.hit)
        for c in ring { if let r = c.cell { c.image.opacity = picked.contains(r.item) ? 1 : 0.36 } }
        CATransaction.commit()
    }

    /// 移走：闪白、向下掉、淡掉，后面的补上来。
    func burn(_ dead: Set<String>) {
        let gone = ring.filter { dead.contains($0.id) }
        ring.removeAll { dead.contains($0.id) }
        for c in gone { if still { discard(c) } else { leave(c, burning: true) } }
        for (i, c) in ring.enumerated() { slide(c.base, to: home(i), duration: 0.7) }
        pad(from: gone.count)
    }

    private func leave(_ c: Cell, burning: Bool = false) {
        c.load?.cancel()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in MainActor.assumeIsolated { self?.discard(c) } }
        if burning {
            let f = CAKeyframeAnimation(keyPath: "opacity")
            f.values = [0.95, 0.9, 0]
            f.keyTimes = [0, 0.25, 1]
            f.duration = 0.4
            c.flash.add(f, forKey: "flash")
            c.image.opacity = 1
            let drop = CABasicAnimation(keyPath: "position.y")
            drop.toValue = Self.height / 2 + 26
            drop.duration = 0.45
            drop.timingFunction = Self.hit
            c.base.add(drop, forKey: "drop")
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.toValue = 0.82
            shrink.duration = 0.45
            shrink.timingFunction = Self.hit
            c.base.add(shrink, forKey: "shrink")
        }
        let o = CABasicAnimation(keyPath: "opacity")
        o.fromValue = c.base.presentation()?.opacity ?? 1
        o.toValue = 0
        o.duration = burning ? 0.45 : 0.18
        o.timingFunction = CAMediaTimingFunction(name: burning ? .easeIn : .easeOut)
        c.base.opacity = 0
        c.base.add(o, forKey: "out")
        c.base.zPosition = -1
        CATransaction.commit()
    }

    func beginScan() {
        guard placed else { return }
        for c in ring { if still { discard(c) } else { leave(c) } }
        ring = []
        for i in 0..<visible {
            let c = leader(number: nil)
            put(c, at: home(i))
            ring.append(c)
        }
    }

    private func leader(number: Int?, name: String? = nil) -> Cell {
        serial += 1
        let c = make(id: "leader#\(serial)", cell: nil)
        c.image.contents = FilmArt.leader(number: number, name: name, size: Self.picture, scale: scale)
        return c
    }

    func expose(_ name: String) {
        guard placed, let model else { return }
        serial += 1
        let c = make(id: "name#\(serial)", cell: nil)
        c.image.contents = FilmArt.title(name, left: model.left, size: Self.picture, scale: scale)
        push(c)
        if !still {
            let f = CABasicAnimation(keyPath: "opacity")
            f.fromValue = 0.9
            f.toValue = 0
            f.duration = 0.35
            f.timingFunction = CAMediaTimingFunction(name: .easeOut)
            c.flash.add(f, forKey: "flash")
        }
    }

    /// 新的一格从哪里进来：紧挨着现在排第一的那格。上一格还没停稳就来了下一格时（好几个工程一起看完），
    /// 都从同一个地方出发会叠在一起，胶片就不像一整条了。
    private var entry: CGPoint {
        let first = ring.first.map { ($0.base.presentation()?.position ?? $0.base.position).x } ?? x(0)
        return CGPoint(x: min(x(-1), first - Self.pitch), y: Self.height / 2)
    }

    /// 从镜头里抽出一格，后面的往右让一格。
    private func push(_ c: Cell) {
        let from = entry
        put(c, at: from)
        ring.insert(c, at: 0)
        for (i, o) in ring.enumerated() { slide(o.base, to: home(i), from: i == 0 ? from : nil) }
        while ring.count > visible + 1 { discard(ring.removeLast()) }
    }

    func advance() {
        guard placed, !still, let model else { return }
        if model.scanning {
            push(leader(number: model.left > 0 ? model.left : nil, name: model.next))
            return
        }
        // 短到一眼看得完时就不转了
        guard ring.count >= visible, ring.last?.cell != nil, let last = ring.popLast() else { return }
        let from = entry
        ring.insert(last, at: 0)
        for (i, c) in ring.enumerated() { slide(c.base, to: home(i), from: i == 0 ? from : nil) }
    }

    // MARK: 鼠标

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { point(at: nil) }
    override func mouseDown(with event: NSEvent) {
        point(at: convert(event.locationInWindow, from: nil))
        if let r = hovered?.cell { model?.onOpen?(r) } else { super.mouseDown(with: event) }
    }

    /// 自动演示也走这里。
    func point(at p: CGPoint?) {
        let hit = p.flatMap { p in ring.first { $0.cell != nil && abs($0.base.position.x - p.x) < Self.pitch / 2 && p.x < bounds.width * 0.93 } }
        guard hit !== hovered else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        hovered?.image.borderWidth = 0
        hit?.image.borderWidth = 1.5
        hit?.image.borderColor = CGColor(gray: 1, alpha: 0.9)
        CATransaction.commit()
        hovered = hit
        model?.hover = hit?.cell
    }
}

/// 胶片上画的东西。片基、图标各画一次就留着用。
@MainActor
enum FilmArt {
    private static var cache: [String: CGImage] = [:]

    private static func draw(_ key: String?, _ size: CGSize, _ scale: CGFloat, _ body: (CGContext) -> Void) -> CGImage? {
        let k = key.map { "\($0)|\(size.width)x\(size.height)@\(scale)" }
        if let k, let hit = cache[k] { return hit }
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // 左上角为原点
        ctx.translateBy(x: 0, y: size.height * scale)
        ctx.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        body(ctx)
        NSGraphicsContext.restoreGraphicsState()
        let img = ctx.makeImage()
        if let k { cache[k] = img }
        return img
    }

    /// 片基：深色半透明，上下两排齿孔是真的洞，后面的极光透得过来。
    static func base(size: CGSize, scale: CGFloat) -> CGImage? {
        draw("base", size, scale) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.035, blue: 0.06, alpha: 0.82))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.1))
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 0.75))
            ctx.fill(CGRect(x: 0, y: size.height - 0.75, width: size.width, height: 0.75))
            let n = 6, step = size.width / CGFloat(n)
            ctx.setBlendMode(.clear)
            for i in 0..<n {
                for y in [3.5, size.height - 9.5] {
                    let r = CGRect(x: (CGFloat(i) + 0.5) * step - 4.5, y: y, width: 9, height: 6)
                    ctx.addPath(CGPath(roundedRect: r, cornerWidth: 1.6, cornerHeight: 1.6, transform: nil))
                }
            }
            ctx.fillPath()
        }
    }

    /// 没有画面的格子：这一组的图标和名字。
    static func symbol(_ g: VideoGroup, size: CGSize, scale: CGFloat) -> CGImage? {
        draw("symbol-\(g.rawValue)", size, scale) { ctx in
            let color = NSColor(cgColor: FilmReelView.cg(g.hex)) ?? .white
            ctx.setFillColor(color.withAlphaComponent(0.2).cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            let conf = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold).applying(.init(paletteColors: [color.blended(withFraction: 0.35, of: .white) ?? color]))
            if let img = NSImage(systemSymbolName: g.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(conf) {
                img.draw(in: CGRect(x: (size.width - img.size.width) / 2, y: 9, width: img.size.width, height: img.size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            text(g.title, size: 9.5, color: .white.withAlphaComponent(0.78), in: CGRect(x: 4, y: size.height - 21, width: size.width - 8, height: 14))
        }
    }

    /// 片头：十字、两个圈，中间是还剩几个工程。
    static func leader(number: Int?, name: String? = nil, size: CGSize, scale: CGFloat) -> CGImage? {
        draw("leader-\(number.map(String.init) ?? "")-\(name ?? "")", size, scale) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.17, green: 0.13, blue: 0.16, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.85, blue: 0.75, alpha: 0.26))
            ctx.setLineWidth(1)
            ctx.strokeLineSegments(between: [CGPoint(x: 0, y: c.y), CGPoint(x: size.width, y: c.y), CGPoint(x: c.x, y: 0), CGPoint(x: c.x, y: size.height)])
            for r in [24.0, 19.0] { ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)) }
            if let number {
                text(String(number), size: 19, weight: .bold, color: NSColor(srgbRed: 1, green: 0.88, blue: 0.8, alpha: 0.9),
                     in: CGRect(x: 0, y: c.y - 12, width: size.width, height: 24))
            }
            if let name {
                ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.07, blue: 0.1, alpha: 0.72))
                ctx.fill(CGRect(x: 0, y: size.height - 15, width: size.width, height: 15))
                text(name, size: 9, color: .white.withAlphaComponent(0.85), in: CGRect(x: 5, y: size.height - 14, width: size.width - 10, height: 13))
            }
        }
    }

    /// 没曝光的一格。
    static func blank(size: CGSize, scale: CGFloat) -> CGImage? {
        draw("blank", size, scale) { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.13, green: 0.1, blue: 0.13, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// 看完的工程：一格写着它的名字。
    static func title(_ name: String, left: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        draw(nil, size, scale) { ctx in
            let colors = [FilmReelView.cg(0xFF9A6E), FilmReelView.cg(0xA8433A)] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            text(name, size: 11.5, weight: .bold, color: .white, in: CGRect(x: 7, y: 8, width: size.width - 14, height: 32), lines: 2)
            text(left > 0 ? "还剩 \(left) 个" : "看完了", size: 9, color: .white.withAlphaComponent(0.8), in: CGRect(x: 7, y: size.height - 17, width: size.width - 14, height: 12))
        }
    }

    private static func text(_ s: String, size: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor, in r: CGRect, lines: Int = 1) {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
        let str = NSAttributedString(string: s, attributes: a)
        let h = min(r.height, ceil(str.boundingRect(with: CGSize(width: r.width, height: r.height), options: [.usesLineFragmentOrigin]).height))
        str.draw(with: CGRect(x: r.minX, y: r.minY + (r.height - h) / 2, width: r.width, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

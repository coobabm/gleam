import AppKit
import SwiftUI

// 自动演示里星图自己的步骤（GLEAM_TOOLS_AUTOPILOT=atlas:<步骤>…，只用于调试和验收）：
// - `atlas:scan`：扫一遍并等它显示出来（`atlas:start` 只开始、不等，`atlas:stop` 停下）；下面的步骤在还没有地图时会先自动扫；
// - `atlas:dive:<n>`、`atlas:up:<n>`：连着钻入最大的文件夹、返回；`atlas:dive:<名字>` 钻进叫这个名字的；
// - `atlas:sweep`：指针依次扫过 100 个扇区（走真正的命中测试）；`atlas:hover:<名字|序号>`、`atlas:hover:off`；
// - `atlas:collect:<n>`：把当前这一层最大的几个可以移动的项放进移走篮；`atlas:refuse`：试着放一个不能移动的；
// - `atlas:mode:kind|age|place`、`atlas:sort:name`、`atlas:find:<字>`、`atlas:list`、`atlas:back`、`atlas:forward`；
// - `atlas:click:<名字>`：造一次鼠标按下松开（直接交给视图，不经过系统）；`atlas:key:<键>`：同理的键盘；
// - `atlas:pin:<0…1>`：下一次变形停在这个进度，`atlas:unpin` 放开（截图用）；
// - `atlas:shot:<名字>`：停一秒，让外部脚本照着日志截图；
// - `atlas:evict:<名字>|ok|cancel`：只留在云端（假家目录里只是装样子，不动文件）；
// - `atlas:storm`：同一轮里连着改几组状态（查 AtlasFence 有没有丢更新）；
// - `atlas:ax`：打印旁白会读到的元素；`atlas:check`：布局、命中测试、变形的自检；`atlas:bench`：量布局和变形的耗时。

extension AtlasModel {
    func autopilot(_ args: [String]) async {
        guard let step = args.first else { return }
        let arg = args.count > 1 ? args[1] : ""
        func nap(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        if stage != .ready, !["scan", "check", "bench", "shot", "state", "start", "stop"].contains(step) { await ensureMap() }
        switch step {
        case "scan":
            await ensureMap(force: true)
        case "start": startScan()                 // 只按下「开始绘制」，不等
        case "stop": stop(); await nap(1.2)
        case "dive":
            if let n = Int(arg.isEmpty ? "1" : arg) {
                for _ in 0..<n {
                    guard let seg = firstFolder() else { break }
                    enter(segment: seg)
                    await nap(1.1)
                }
            } else if let seg = segment(named: arg) {
                enter(segment: seg)
                await nap(1.1)
            }
        case "up":
            for _ in 0..<(Int(arg) ?? 1) {
                goUp()
                await nap(1.0)
            }
        case "unreadable": showsUnreadable.toggle(); await nap(0.6)
        case "back": goBack(); await nap(0.9)
        case "forward": goForward(); await nap(0.9)
        case "sweep":
            guard let l = page?.layout, let mouse else { return }
            FrameMonitor.mark("atlas=sweep")
            for i in 0..<100 {
                // 顺时针绕圈，同时由里往外
                let ring = 1 + (i / 7) % AtlasGeo.maxRing
                let a = AtlasGeo.tau * Float(i) / 34
                let p = AtlasGeo.point(a.truncatingRemainder(dividingBy: AtlasGeo.tau), (AtlasGeo.inner[ring] + AtlasGeo.outer[ring]) / 2)
                mouse.track(mouse.rect(center: p, size: .zero).origin)
                await nap(0.04)
            }
            mouse.track(nil)
            log("sweep segments=\(l.count)")
            FrameMonitor.mark("atlas=sweep-end")
            await nap(0.6)
        case "hover":
            guard let l = page?.layout, let mouse else { return }
            if arg == "off" { mouse.track(nil) }
            else if arg == "core" { mouse.track(mouse.rect(center: .zero, size: .zero).origin) }
            else if arg == "dust", let d = l.dust.first {
                let k = Int(d.ring)
                mouse.track(mouse.rect(center: AtlasGeo.point((d.start + d.end) / 2, (AtlasGeo.inner[k] + AtlasGeo.outer[k]) / 2), size: .zero).origin)
            } else if let s = Int(arg).flatMap({ $0 < l.count ? $0 : nil }) ?? segment(named: arg) {
                mouse.track(mouse.rect(center: l.centroid(s), size: .zero).origin)
            }
            await nap(0.7)
        case "collect":
            var left = Int(arg) ?? 2
            for r in rows where left > 0 {
                guard let t = target(row: r), refusal(t) == nil, !(t.path.map { tools.basket.contains($0) } ?? false) else { continue }
                toggleBasket(t)
                left -= 1
                await nap(0.4)
            }
            await nap(0.7)
        case "refuse":
            if let r = rows.first(where: { target(row: $0).map { refusal($0) != nil } ?? false }) { toggleBasket(target(row: r)) }
            await nap(0.8)
        case "mode":
            setMode(arg == "kind" ? .kind : arg == "age" ? .age : .place)
            await nap(0.9)
        case "sort":
            sort = AtlasSort(rawValue: arg) ?? .size
            await nap(0.5)
        case "list":
            toggleList()
            await nap(0.8)
        case "find":
            search.open()
            search.text = arg
            await nap(0.9)
        case "go":
            search.go()
            await nap(1.2)
        case "click":
            guard let l = page?.layout, let mouse, let s = segment(named: arg) else { log("click: no \(arg)"); return }
            mouse.synthesizeClick(at: mouse.rect(center: l.centroid(s), size: .zero).origin)
            await nap(1.1)
        case "core":
            guard let mouse else { return }
            mouse.synthesizeClick(at: mouse.rect(center: .zero, size: .zero).origin)
            await nap(1.1)
        case "key":
            press(args.dropFirst().joined(separator: ":"))
            await nap(0.35)
        case "pin": pinNext = Double(arg) ?? 0.2
        case "unpin": unpin(); await nap(0.8)
        case "shot": await nap(1.2)   // 外部脚本看到这一步的日志就去截图
        case "evict":
            if arg == "ok" { confirmEvict(); await nap(1.4) }
            else if arg == "cancel" { cancelEvict(); await nap(0.6) }
            else { askEvict(segment(named: arg).flatMap { target(segment: $0) }); await nap(0.9) }
        case "storm":
            // 同一轮里连着改几组、动画各不相同：最后画面应该是清单收起、有焦点光、提示卡在
            setMapFocused(true)
            toggleList()
            tell(Notice(title: "同一轮里改了三组", detail: "清单应该已经收起"))
            setMapFocused(false)
            setMapFocused(true)
            await nap(1.2)
        case "ax": dumpAccessibility()
        case "state": logState()
        case "check": await Task.detached(priority: .userInitiated) { AtlasSelfTest.run() }.value
        case "bench": await Task.detached(priority: .userInitiated) { AtlasSelfTest.bench() }.value
        default: log("unknown step \(step)")
        }
    }

    private func log(_ s: String) { FileHandle.standardError.write(Data("atlas \(s)\n".utf8)) }

    private func ensureMap(force: Bool = false) async {
        if stage != .ready || force {
            if tools.index.status == .ready, !force { sync() } else { startScan() }
        }
        for _ in 0..<3000 {
            try? await Task.sleep(for: .milliseconds(50))
            if stage == .ready { break }
            if case .failed(let m) = stage { log("scan failed: \(m)"); return }
        }
        try? await Task.sleep(for: .seconds(1.1))
    }

    private func firstFolder() -> Int? {
        guard let page else { return nil }
        return page.layout.byRing[0].map(Int.init).first { s in
            let r = Int(page.layout.row[s])
            return page.slice.raw.nodeKind(r).isContainer
        }
    }

    private func segment(named n: String) -> Int? {
        guard let page else { return nil }
        return (0..<page.layout.count).first { page.slice.name(Int(page.layout.row[$0])) == n }
    }

    private func logState() {
        let sel = pointer.active.flatMap { s in page.map { $0.slice.name(Int($0.layout.row[s])) } } ?? "-"
        log("state stage=\(stage) focus=\(focus.name) bytes=\(focus.bytes) crumbs=\(crumbs.map(\.name).joined(separator: "/")) rows=\(rows.count) segs=\(page?.layout.count ?? 0) dust=\(page?.layout.dust.count ?? 0) labels=\(labels.count) active=\(sel) basket=\(tools.basket.count) back=\(canGoBack) fwd=\(canGoForward) mode=\(mode) list=\(showsList) search=\(search.active ? search.text + "(\(search.hits.count))" : "-") notice=\(notice?.title ?? "-") animating=\(animating)")
    }

    private func dumpAccessibility() {
        guard let mouse else { return }
        log("ax group \(mouse.accessibilityLabel() ?? "-")")
        let kids = (mouse.accessibilityChildren() as? [AtlasAccessibility.Element]) ?? []
        log("ax children=\(kids.count)")
        for k in kids.prefix(8) {
            let f = mouse.window.map { mouse.convert($0.convertFromScreen(k.accessibilityFrame()), from: nil) } ?? .zero
            log("ax  \(k.accessibilityLabel() ?? "-") | \(k.accessibilityValue() ?? "-") | \(k.accessibilityHelp() ?? "-") | \((k.accessibilityCustomActions() ?? []).map(\.name).joined(separator: "/")) | \(Int(f.midX)),\(Int(f.midY))")
        }
    }

    /// 造一次按键，直接交给地图视图或窗口，不发到系统里。
    private func press(_ combo: String) {
        guard let mouse, let window = mouse.window else { return }
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.last else { return }
        let codes: [String: (UInt16, String)] = [
            "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"), "return": (36, "\r"),
            "space": (49, " "), "esc": (53, "\u{1B}"), "delete": (51, "\u{7F}"), "[": (33, "["), "]": (30, "]"), "f": (3, "f"), "l": (37, "l"),
        ]
        guard let (code, chars) = codes[key] else { return }
        var mods: NSEvent.ModifierFlags = []
        if parts.contains("cmd") { mods.insert(.command) }
        if parts.contains("shift") { mods.insert(.shift) }
        if parts.contains("alt") { mods.insert(.option) }
        guard let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                        isARepeat: false, keyCode: code) else { return }
        if window.performKeyEquivalent(with: ev) { log("key \(combo) -> shortcut") }
        else {
            window.makeFirstResponder(mouse)
            mouse.keyDown(with: ev)
            log("key \(combo) -> map")
        }
    }
}

extension AtlasMouseView {
    /// 造一次单击（坐标是本视图的），走和真鼠标同一条路：mouseDown → mouseUp。
    func synthesizeClick(at p: NSPoint) {
        guard let window else { return }
        let w = convert(p, to: nil)
        func ev(_ t: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: t, location: w, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        if let d = ev(.leftMouseDown), let u = ev(.leftMouseUp) {
            mouseDown(with: d)
            mouseUp(with: u)
        }
    }
}

// MARK: - 自检

/// 不需要界面的核对：布局的角度铺得满不满、命中测试对不对、变形的起点终点和两份布局一致不一致。
enum AtlasSelfTest {
    private static func say(_ s: String) { FileHandle.standardError.write(Data("atlas-check \(s)\n".utf8)) }

    /// 造一棵合成的切片：每层 fan 个子项，大小递减（flat 时一样大，段数最多），最后带一行「其余」。
    static func synthetic(fan: Int, depth: Int, limit: Int = 4000, base: UInt32 = 0, flat: Bool = false) -> AtlasSlice {
        var s = IndexSlice()
        var names = Data()
        func emit(_ name: String, _ parent: UInt32, _ bytes: UInt64, _ d: Int, _ kind: NodeKind, _ id: UInt32) -> Int {
            let i = s.count
            s.ids.append(id); s.parent.append(parent); s.bytes.append(bytes); s.files.append(UInt32(1 + bytes % 97))
            s.mtime.append(1_700_000_000 + UInt32(i * 86_400 % 90_000_000)); s.nameOff.append(UInt32(names.count))
            names.append(Data(name.utf8)); s.nameLen.append(UInt16(name.utf8.count)); s.rest.append(kind == .rest ? 37 : 0)
            s.flags.append(kind == .rest ? 0 : 0x4000); s.depth.append(UInt8(d)); s.kind.append(kind.rawValue)
            s.typeClass.append(UInt8(i % 10)); s.domType.append(UInt8(i % 10))
            return i
        }
        func grow(_ i: Int, _ d: Int) {
            guard d < depth, s.count < limit else { return }
            var left = Double(s.bytes[i]) * 0.97
            let even = left / Double(fan)
            for k in 0..<fan where s.count < limit {
                let b = UInt64(flat ? even : left * 0.32)
                left -= Double(b)
                guard Double(b) / Double(s.bytes[0]) >= 0.0012 else { break }
                let c = emit("项\(d)-\(k)", UInt32(i), b, d + 1, k % 3 == 2 ? .file : .dir, base + UInt32(s.count))
                if k % 3 != 2 { grow(c, d + 1) }
            }
            _ = emit("", UInt32(i), UInt64(left), d + 1, .rest, IndexSlice.restID)
        }
        _ = emit("根", IndexSlice.noParent, 900_000_000_000, 0, .dir, base)
        grow(0, 0)
        s.names = names
        s.focusBytes = s.bytes[0]
        return AtlasSlice(raw: s, node: base, path: "/根")
    }

    static func run() {
        var fail = 0, ok = 0
        func check(_ c: Bool, _ what: String) {
            if c { ok += 1 } else { fail += 1; say("FAIL \(what)") }
        }
        let slice = synthetic(fan: 24, depth: 4)
        let l = AtlasLayout.make(slice, mode: .place)
        check(l.count > 200, "segments \(l.count)")
        // 每段都在父段的角度里；同一圈里不重叠；后代连续
        var nested = true, tiled = true, spans = true
        for i in 0..<l.count {
            let p = Int(l.parent[i])
            if p >= 0 {
                nested = nested && l.start[i] >= l.start[p] - 1e-4 && l.end[i] <= l.end[p] + 1e-4 && l.ring[i] == l.ring[p] + 1
                spans = spans && i < Int(l.subEnd[p])
            }
            nested = nested && l.end[i] - l.start[i] >= AtlasGeo.minAngle * 0.99
        }
        for ring in l.byRing { for (a, b) in zip(ring, ring.dropFirst()) { tiled = tiled && l.end[Int(a)] <= l.start[Int(b)] + 1e-4 } }
        check(nested, "children inside parents"); check(tiled, "no overlap"); check(spans, "descendants contiguous")
        // 第一圈的角宽和字节数成比例
        var prop = true
        for s in l.byRing[0] {
            let share = Float(slice.share(Int(l.row[Int(s)])))
            prop = prop && abs((l.end[Int(s)] - l.start[Int(s)]) / AtlasGeo.tau - share) < 1e-4
        }
        check(prop, "angle proportional to bytes")
        // 命中测试：每段的形心都落在自己身上，和逐个查的结果一致
        check((0..<l.count).allSatisfy { l.hit(l.centroid($0)) == .segment($0) }, "hit centroid")
        check(l.hit(.zero) == .core, "hit core"); check(l.hit(CGPoint(x: 0.95, y: 0)) == nil, "hit outside")
        var agree = true
        for i in 0..<4000 {
            let a = AtlasStars.noise(i, 1) * AtlasGeo.tau, r = 0.32 + 0.55 * AtlasStars.noise(i, 2)
            var brute: AtlasLayout.Hit?
            if let k = AtlasGeo.ring(at: r), k > 0 {
                brute = (0..<l.count).first { Int(l.ring[$0]) == k && a >= l.start[$0] && a < l.end[$0] }.map { .segment($0) }
                    ?? l.dust.indices.first { Int(l.dust[$0].ring) == k && a >= l.dust[$0].start && a < l.dust[$0].end }.map { .dust($0) }
            }
            agree = agree && l.hit(AtlasGeo.point(a, r)) == brute
        }
        check(agree, "binary search agrees with brute force")
        // 变形：起点画面 = 旧布局，终点 = 新布局；钻入再返回，两边对得上
        let from = AtlasFigure(l, focus: slice.node)
        let x = l.byRing[0].map(Int.init).first { slice.raw.nodeKind(Int(l.row[$0])) == .dir }!
        let sub = subslice(slice, Int(l.row[x]))
        let l2 = AtlasLayout.make(sub, mode: .place)
        let dive = AtlasMorph.make(from: from, to: l2, focus: sub.node)
        check(dive.kind == .dive, "dive detected")
        dive.startedAt = 0
        let end = dive.snapshot(at: 10)
        check(zip(end.start, l2.start).allSatisfy { abs($0 - $1) < 1e-5 } && zip(end.outer, AtlasFigure(l2, focus: 0).outer).allSatisfy { abs($0 - $1) < 1e-5 }, "dive ends on target")
        let back = AtlasMorph.make(from: AtlasFigure(l2, focus: sub.node), to: l, focus: slice.node)
        check(back.kind == .up, "up detected")
        back.startedAt = 0
        check(zip(back.snapshot(at: 10).end, l.end).allSatisfy { abs($0 - $1) < 1e-5 }, "up ends on target")
        // 拿掉一段：其余的铺满，拿掉的收成一条线
        let gone = l.id[Int(l.byRing[0][1])]
        let cut = removing(slice, gone)
        let l3 = AtlasLayout.make(cut, mode: .place)
        let shrink = AtlasMorph.make(from: from, to: l3, focus: slice.node)
        check(shrink.kind == .same && shrink.bursts.count == 1, "removal collapses one branch (\(shrink.bursts.count))")
        check(l3.segment(ofNode: gone) == nil && abs((l3.dust.filter { $0.ring == 1 }.map(\.end).max() ?? 0) - AtlasGeo.tau) < 0.25, "ring closes after removal")
        check(AtlasMorph.make(from: from, to: l2, focus: sub.node, reduce: true).kind == .fade, "reduce motion fades")
        check(AtlasMorph.make(from: AtlasFigure(focus: 0), to: l, focus: slice.node, reveal: true).kind == .reveal, "reveal")
        // 着色换了，几何不变
        let k = AtlasLayout.make(slice, mode: .kind)
        check(k.start == l.start && k.key != l.key, "recolor keeps geometry")
        // 颜色跟着文件夹：拿掉一段以后，剩下的还是原来的颜色
        let hues = AtlasHues()
        let was = AtlasLayout.make(slice, mode: .place, hues: hues), now = AtlasLayout.make(cut, mode: .place, hues: hues)
        check(was.key == l.key, "first look colours by angle")
        check(now.byRing[0].allSatisfy { s in was.segment(ofNode: now.id[Int(s)]).map { was.key[$0].hue == now.key[Int(s)].hue } ?? true }, "colours stay with their folders")
        check(AtlasHues.fill([nil, 4, nil, nil, 10, nil]) == [2, 4, 6, 8, 10, 12] && AtlasHues.fill([nil, nil]) == nil, "newcomers sit between their neighbours")
        // 三种极端：空的、只有一个子项、只有画不出来的小东西
        var empty = slice.raw; empty.bytes[0] = 0
        check(AtlasLayout.make(AtlasSlice(raw: empty, node: 0, path: "/"), mode: .place).isEmpty, "empty focus")
        var one = IndexSlice()
        for (i, b) in [UInt64(100), 100].enumerated() {
            one.ids.append(UInt32(i)); one.parent.append(i == 0 ? IndexSlice.noParent : 0); one.bytes.append(b); one.files.append(1); one.mtime.append(0)
            one.nameOff.append(0); one.nameLen.append(0); one.rest.append(0); one.flags.append(0); one.depth.append(UInt8(i)); one.kind.append(0)
            one.typeClass.append(0); one.domType.append(0)
        }
        let full = AtlasLayout.make(AtlasSlice(raw: one, node: 0, path: "/"), mode: .place)
        check(full.count == 1 && full.hit(AtlasGeo.point(3, 0.4)) == .segment(0), "single child fills the ring")
        // 只留云端：除了「云盘里、传完、没在动、没冲突、本机是最新」这一种组合，别的一律不动
        let bools = [false, true]
        var evictable = 0, wrong = 0
        for u in bools { for up in bools { for ing in bools { for down in bools { for c in bools { for copy in CloudEvict.State.Copy.allCases {
            let s = CloudEvict.State(ubiquitous: u, uploaded: up, uploading: ing, downloading: down, conflicts: c, copy: copy)
            let want = u && up && !ing && !down && !c && copy == .current
            if CloudEvict.verdict(s) == .evict { evictable += 1 }
            if (CloudEvict.verdict(s) == .evict) != want { wrong += 1 }
        } } } } } }
        check(evictable == 1 && wrong == 0, "evict verdict (\(evictable), \(wrong))")
        let h = "/Users/a"
        check(CloudEvict.offer(h + "/Library/Mobile Documents/com~apple~CloudDocs/x", home: h) == .icloud
              && CloudEvict.offer(h + "/Library/Mobile Documents/com~apple~CloudDocs", home: h) == nil
              && CloudEvict.offer(h + "/Library/CloudStorage/Drop/x", home: h) == .thirdParty
              && CloudEvict.offer(h + "/Documents/x", home: h) == nil
              && CloudEvict.offer("/Users/b/Library/Mobile Documents/c/x", home: h) == nil
              && CloudEvict.offer(h + "/Library/Mobile Documents/c/../../../Documents", home: h) == nil, "evict offer")
        say("ok=\(ok) fail=\(fail)")
    }

    /// 以第 i 行为焦点重新取一份（只含原来切片里有的层数）。
    static func subslice(_ s: AtlasSlice, _ i: Int) -> AtlasSlice {
        var out = IndexSlice()
        out.names = s.raw.names
        var map: [Int: UInt32] = [:]
        for r in i..<s.count {
            if r > i, s.raw.depth[r] <= s.raw.depth[i] { break }
            map[r] = UInt32(out.count)
            copy(s.raw, r, into: &out, parent: r == i ? IndexSlice.noParent : map[Int(s.raw.parent[r])]!, depth: s.raw.depth[r] - s.raw.depth[i])
        }
        out.focusBytes = out.bytes[0]
        return AtlasSlice(raw: out, node: s.raw.ids[i], path: "/sub")
    }

    static func removing(_ s: AtlasSlice, _ id: UInt32) -> AtlasSlice {
        var out = IndexSlice()
        out.names = s.raw.names
        var map: [Int: UInt32] = [:]
        let i = s.raw.ids.firstIndex(of: id)!
        for r in 0..<s.count {
            if r == i { continue }
            guard s.raw.parent[r] == IndexSlice.noParent || map[Int(s.raw.parent[r])] != nil else { continue }
            map[r] = UInt32(out.count)
            copy(s.raw, r, into: &out, parent: r == 0 ? IndexSlice.noParent : map[Int(s.raw.parent[r])]!, depth: s.raw.depth[r])
        }
        out.bytes[0] -= s.raw.bytes[i]
        out.focusBytes = out.bytes[0]
        return AtlasSlice(raw: out, node: s.node, path: s.path)
    }

    private static func copy(_ s: IndexSlice, _ r: Int, into o: inout IndexSlice, parent: UInt32, depth: UInt8) {
        o.ids.append(s.ids[r]); o.parent.append(parent); o.bytes.append(s.bytes[r]); o.files.append(s.files[r]); o.mtime.append(s.mtime[r])
        o.nameOff.append(s.nameOff[r]); o.nameLen.append(s.nameLen[r]); o.rest.append(s.rest[r]); o.flags.append(s.flags[r]); o.depth.append(depth)
        o.kind.append(s.kind[r]); o.typeClass.append(s.typeClass[r]); o.domType.append(s.domType[r])
    }

    static func bench() {
        func ms(_ n: Int, _ body: () -> Void) -> Double {
            var best = Double.infinity
            for _ in 0..<n {
                let t = DispatchTime.now().uptimeNanoseconds
                body()
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            }
            return best
        }
        // 最后两种是最坏情况：几乎每段都刚好够画
        for (fan, flat) in [(8, false), (24, false), (5, true), (28, true)] {
            let s = synthetic(fan: fan, depth: 4, flat: flat)
            let l = AtlasLayout.make(s, mode: .place)
            let from = AtlasFigure(l, focus: s.node)
            let x = Int(l.byRing[0][0])
            let sub = subslice(s, Int(l.row[x]))
            let l2 = AtlasLayout.make(sub, mode: .place)
            let m = AtlasMorph.make(from: from, to: l2, focus: sub.node)
            var hits = 0
            let pts = (0..<1000).map { AtlasGeo.point(AtlasStars.noise($0, 1) * AtlasGeo.tau, 0.32 + 0.52 * AtlasStars.noise($0, 2)) }
            say(String(format: "bench rows=%d segs=%d buckets=%d layout=%.2fms morph-build=%.2fms (items=%d groups=%d) frame-paths=%.2fms branch=%.2fms labels=%.2fms hit=%.0fns",
                       s.count, l.count, l.buckets.count, ms(20) { _ = AtlasLayout.make(s, mode: .place) },
                       ms(20) { _ = AtlasMorph.make(from: from, to: l2, focus: sub.node) }, m.count, m.groups.count,
                       ms(40) { m.buildPathsOnly(0.12) }, ms(40) { _ = AtlasBranch(l, x, version: 0) },
                       ms(10) { _ = AtlasLabels.make(l, s, radius: 280) },
                       ms(10) { for p in pts { if l.hit(p) != nil { hits += 1 } } } * 1000))
        }
    }
}

extension AtlasMorph {
    /// 只量每帧拼路径的耗时（不画）。
    func buildPathsOnly(_ x: Float) {
        let p = AtlasEase.hit(x)
        for g in groups {
            let path = CGMutablePath()
            for i in g.range {
                let v = pose(i, p)
                AtlasPath.sector(path, v.x, v.y, v.z, v.w, corner: v.y - v.x > 0.09 ? AtlasGeo.corner : 0)
            }
            _ = Path(path)
        }
    }
}

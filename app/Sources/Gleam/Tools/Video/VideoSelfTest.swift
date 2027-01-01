import AppKit
import Darwin
import Foundation

// 自检（只在假家目录的自动演示里跑）。
// - `video:check`：宽松解码、名字、勾选、至少留一个、套着的文件夹、闸门的每一种拒绝和追问（核对的回答是编的）。
// - `video:live`：真引擎核对 + 假废纸篓：移走、撤销（文件和整一期），扫描之后变过的不动，绕过闸门的不动。

@MainActor
enum VideoSelfTest {
    static var ok = 0, fail = 0

    static func check(_ what: String, _ pass: Bool, _ more: String = "") {
        if pass { ok += 1 } else { fail += 1 }
        FileHandle.standardError.write(Data("video-check \(pass ? "ok  " : "FAIL") \(what)\(pass || more.isEmpty ? "" : "：\(more)")\n".utf8))
    }

    static func summary(_ name: String) {
        FileHandle.standardError.write(Data("video-check \(name) \(fail == 0 ? "PASS" : "FAILED") ok=\(ok) fail=\(fail)\n".utf8))
        ok = 0
        fail = 0
    }

    // MARK: 解码、名字、勾选

    static func decoding() {
        let odd = #"""
        {"projects":[{"path":"/h/p","name":"甲","kind":"未来的种类","bytes":"不是数","episodes":[{"name":"S01","id":"S01","path":"/h/p/S01"},{"nope":1}],
          "groups":[{"id":"frames","items":[
              {"path":"/h/p/S01/out/frames","name":"frames","episode":"S01","bytes":100,"files":3,"mtime":5,"selected":true,"reason":"r","is_dir":true,"dev":1,"ino":2,"meta":{"kind":"frames","count":240,"first":"f_0001.png","last":"f_0240.png","holds":["某个新代码"],"新字段":[1]}},
              {"path":"/h/p/S02/out/frames","name":"frames","episode":"S02","bytes":100},{"没有路径":1}, 7]},
            {"id":"将来的组","items":[{"path":"/h/p/x"}]},
            {"id":"old_versions","items":[
              {"path":"/h/p/S01/v1.mp4","name":"v1.mp4","episode":"S01","bytes":10,"selected":true,"meta":{"set":"s","set_name":"甲","suggest":"move"}},
              {"path":"/h/p/S01/v2.mp4","name":"v2.mp4","episode":"S01","bytes":10,"meta":{"set":"s","suggest":"keep"}},
              {"path":"/h/p/S01/v3.mp4","name":"v3.mp4","episode":"S01","bytes":10,"meta":{"set":"s","suggest":"以后的建议"}}]},
            {"id":"deps","items":[{"path":"/h/p/node_modules","bytes":50,"selected":true,"meta":{"contains":["/h/p/node_modules/.cache"]}}]}]},
          {"没有路径":true}],"roots":[{"path":"/h/Documents","state":"denied"}],"以后的字段":{}}
        """#
        guard let w = try? ToolJSON.decoder.decode(VideoWire.Scan.self, from: Data(odd.utf8)) else { return check("怪数据也解得出来", false) }
        let lib = VideoLibrary(w)
        check("怪数据：坏条目跳过，其余照收", lib.projects.count == 1 && lib.projects[0].items.count == 6, "\(lib.projects.first?.items.count ?? -1)")
        guard let p = lib.projects.first else { return }
        check("不认识的种类按原样写", p.kindTitle == "未来的种类")
        check("少了 reclaimable 就当和占用一样", p.items.first { $0.group == .frames }?.reclaimable == 100)
        check("多余的视频、依赖给了 selected 也不认", !p.items.contains { ($0.group == .versions || $0.group == .deps) && $0.suggested })
        check("不认识的建议按「你来定」", p.sets.first?.items.last?.suggest == .review)
        check("建议留的排最前", p.sets.first?.items.first?.name == "v2.mp4")
        check("frames 带上层文件夹", p.items.first { $0.group == .frames }?.title == "out/frames", p.items.first { $0.group == .frames }?.title ?? "")
        check("没权限的文件夹认得出来", lib.denied.count == 1)
        let f = p.items.first { $0.group == .frames }?.framePaths(3) ?? []
        check("逐帧画面取头中尾", f.count == 3 && f[1] == "/h/p/S01/out/frames/f_0121.png", f.description)
        var same = [item("/p/a/x/clip.mp4"), item("/p/b/x/clip.mp4"), item("/p/c/other.mp4"), item("/p/raw.mp4")]
        VideoProject.nameApart(&same, root: "/p")
        check("重名的带到分得开的那一层", same.map(\.title) == ["a/x/clip.mp4", "b/x/clip.mp4", "other.mp4", "raw.mp4"], same.map(\.title).description)
        check("占用差一成以上才写", VideoText.occupied(100, freed: 95) == nil && VideoText.occupied(100, freed: 80) != nil)
        check("胶片每组至少一格，不超过上限太多", {
            let c = ReelCell.cells(for: [item("/p/big", .frames, 1_000_000), item("/p/small", .cache, 1), item("/p/mid", .deps, 500_000)])
            return Set(c.map(\.group)) == [.frames, .cache, .deps] && c.count <= ReelCell.limit + 5 && Set(c.map(\.id)).count == c.count
        }())
    }

    /// 方向键、焦点、一组版本分在几期里、扫描进度、废纸篓里还有多少、自动演示的名单。
    static func parts() async {
        let rows = [["a", "b", "c"], ["d"], ["e", "f"]], ids = rows.flatMap { $0 }
        func go(_ from: String?, _ w: ListStep.Way) -> String? { ListStep.next(from: from, w, ids: ids, rows: rows) }
        check("版本格子：左右走一格，跨到下一排", go("a", .right) == "b" && go("c", .right) == "d" && go("d", .left) == "c" && go("f", .right) == "f")
        check("版本格子：上下走一排，短的停在最后一格", go("b", .down) == "d" && go("d", .down) == "e" && go("f", .up) == "d" && go("a", .up) == "a" && go("e", .down) == "e")
        check("一列的：上下走一项", ListStep.next(from: "b", .down, ids: ids, rows: nil) == "c" && ListStep.next(from: nil, .up, ids: ids, rows: nil) == "f")

        let focus = VideoFocus(), old = UUID(), new = UUID()
        focus.id = "x"
        focus.take(old)
        focus.take(new)
        focus.leave(old)
        check("换页：旧列表消失，不带走新列表的焦点框", focus.on("x"))
        focus.leave(new)
        check("自己走开：焦点框没了", !focus.on("x"))

        var one = item("/p/S01/成片/甲.mp4", .versions), two = item("/p/S02/成片/甲.mp4", .versions), three = item("/p/S02/成片/乙.mp4", .versions)
        one.episode = "S01"; two.episode = "S02"; three.episode = "S02"
        let set = VideoSet(id: "s", name: "甲", episode: "S01", items: [one, two, three])
        check("一组版本分在两期里：写得出来", set.spans == 2)
        check("只看一期：只列这一期的，说清楚另外还有几个", set.only("S02")?.items.map(\.path) == [two.path, three.path] && set.only("S02")?.elsewhere == 1 && set.only("S03") == nil)
        var pair = [one, two]
        VideoProject.nameApart(&pair, root: "/p", acrossEpisodes: true)
        check("同名的在不同期里：名字分得开", pair[0].title != pair[1].title, pair.map(\.title).description)
        check("一排几格跟着宽度走", [0, 700, 900, 1200, 1500].map { SetPart.fit($0) } == [0, 3, 4, 5, 6])
        check("一排几格：键盘走的和画出来的是同一排", SetPart.rows([set], 2) == [[one.path, two.path], [three.path]] && SetPart.place(of: three.path, in: [set], 2) == "s#2")

        let chips = ["全部", "逐帧画面", "渲染缓存", "中间文件", "多余的视频", "依赖", "整个工程"].enumerated().map { ChipText(title: $1, detail: "104.86 GB", on: $0 == 4) }
        let wide = ChipFit.allCases.map { ChipText.width(of: chips, $0) }
        check("一排标签：一种比一种窄，最窄的放得进最小的窗口", wide[0] > wide[1] && wide[1] > wide[2] && wide[2] < 760 - 60, "\(wide)")

        let box = VideoInbox()
        func event(_ s: String) { box.push(ToolEvent.make(Data(s.utf8))) }
        event(#"{"type":"found","count":5,"names":["甲","乙","丙","丁","大工程"]}"#)
        event(#"{"type":"looking","name":"大工程","film":"终版.mp4"}"#)
        check("还多的时候不列还剩哪几个", box.left.isEmpty && box.film == nil && box.total == 5)
        for n in ["甲", "乙", "丙", "丁"] { event("{\"type\":\"progress\",\"name\":\"\(n)\",\"bytes\":1}") }
        check("只剩一个：写出是谁、在看哪支片子", box.left == ["大工程"] && box.film == "终版.mp4", "\(box.left) \(box.film ?? "")")

        check("自动演示：会动文件的步骤只在假家目录里做", ["move", "ok", "whole", "wholenow", "accept", "go", "check", "live", "trash", "以后加的"].allSatisfy {
            !VideoModel.autopilotAllows($0, fakeHome: false) && VideoModel.autopilotAllows($0, fakeHome: true)
        } && VideoModel.autopilotAllows("scan", fakeHome: false))
        check("往上找每一层，到家目录为止", VideoModel.above("/h/p/a/b", home: "/h") == ["/h/p/a/b", "/h/p/a", "/h/p"] && VideoModel.above("/x/y", home: "/h").isEmpty)

        // 版本格子：第一排的上面有标题，滚到它时要连标题一起露出来；别的排只滚到自己
        let grid = VideoSet(id: "s", name: "成片", items: (0..<8).map { item("/p/v\($0).mp4", .versions) })
        check("回到第一排时滚到标题，别的排不用", (0..<8).map { SetPart.head(over: "/p/v\($0).mp4", in: [grid], 3) != nil } == [true, true, true, false, false, false, false, false]
            && SetPart.head(over: "/p/v0.mp4", in: [grid], 3) == SetPart(set: grid, columns: 3).id)

        // 废纸篓里还有多少：看真的文件，不自己记账
        let dir = ToolEnv.home + "/Library/s6-trash-test"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func entry(_ name: String, _ bytes: Int64, ino n: UInt64? = nil, upTo: Bool = false) -> JournalEntry {
            FileManager.default.createFile(atPath: dir + "/" + name, contents: Data())
            return JournalEntry(batch: "b", original: "/h/" + name, trashed: dir + "/" + name, bytes: bytes, at: 0, purpose: .files, page: "video",
                                parentDev: 0, parentIno: 0, dev: 0, ino: n ?? ino(dir + "/" + name), extra: upTo ? .init(upTo: true) : nil)
        }
        let a = entry("a", 10), b = entry("b", 20, upTo: true), other = entry("c", 40, ino: 1)
        var now = VideoTrash([a, a, b, other])
        check("废纸篓：同一个只算一次，换成别的了不算", now.bytes == 30 && now.count == 2 && now.upTo, "\(now)")
        try? FileManager.default.removeItem(atPath: a.trashed)
        now = VideoTrash([a, b, other])
        check("废纸篓：在别处清倒了，就不再算", now.bytes == 20 && now.count == 1 && !now.unreadable, "\(now)")
    }

    /// 竖着的画面放进横着的格子：整幅都在，不裁掉上下。
    static func framing() {
        func picture(_ w: Int, _ h: Int) -> CGImage? {
            guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            c.setFillColor(CGColor(gray: 0.5, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)) // 最上面一条红的
            c.fill(CGRect(x: 0, y: h * 9 / 10, width: w, height: h / 10))
            return c.makeImage()
        }
        let cell = CGSize(width: 106, height: 60)
        guard let tall = picture(108, 192), let wide = picture(192, 108), let out = Framed.compose(tall, size: cell, scale: 2) else { return check("竖屏画面合成得出来", false) }
        check("竖的才要合成", Framed.needed(tall, in: cell) && !Framed.needed(wide, in: cell) && !Framed.needed(tall, in: CGSize(width: 60, height: 106)))
        let px = out.dataProvider?.data.flatMap { d -> [UInt8]? in
            guard let p = CFDataGetBytePtr(d) else { return nil }
            let at = 3 * out.bytesPerRow + out.width / 2 * 4 // 正中间那一列，最上面
            return [p[at], p[at + 1], p[at + 2]]
        }
        check("合成以后最上面那条还在", out.width == 212 && out.height == 120 && (px.map { $0[0] > 200 && $0[1] < 60 } ?? false), "\(px ?? [])")
    }

    private static func item(_ path: String, _ g: VideoGroup = .intermediate, _ bytes: Int64 = 1) -> VideoItem {
        VideoItem(path: path, group: g, project: "/p", name: (path as NSString).lastPathComponent, title: "", bytes: bytes, reclaimable: bytes, files: 1,
                  mtime: 0, isDir: false, dev: 1, ino: 1, suggested: false, reason: "", holds: [])
    }

    static func selecting(_ m: VideoModel) {
        let all = m.library.projects.flatMap(\.items)
        guard !all.isEmpty else { return check("列表里有东西", false) }
        check("默认勾的正好是引擎说的", m.picked == Set(all.filter(\.suggested).map(\.path)))
        check("默认不勾多余的视频和依赖", !all.contains { m.isOn($0.path) && ($0.group == .versions || $0.group == .deps) })
        let sets = m.library.projects.flatMap(\.sets)
        m.takeAdvice(in: sets)
        let v = all.filter { $0.group == .versions }
        check("按建议选中：正好是 move 的那些", Set(v.filter { m.isOn($0.path) }.map(\.path)) == Set(v.filter { $0.suggest == .move }.map(\.path)))
        check("按建议选中：review 一个都不带", !v.contains { $0.suggest == .review && m.isOn($0.path) })
        // 乱点一通，每组都还剩一个
        for it in v + v.shuffled() where !m.isOn(it.path) { m.toggle(it) }
        check("怎么点，每组都至少留一个", sets.allSatisfy { s in s.items.contains { !m.isOn($0.path) } })
        // 套着的：勾了 node_modules，里面的缓存不另算
        if let deps = all.first(where: { $0.group == .deps && !$0.contains.isEmpty }), let inner = all.first(where: { deps.contains.contains($0.path) }) {
            if !m.isOn(deps.path) { m.toggle(deps) }
            check("套在里面的跟着外层走", m.carrier(of: inner)?.path == deps.path)
            let before = m.isOn(inner.path)
            m.toggle(inner)
            check("跟着外层走的不能单独勾", m.isOn(inner.path) == before)
            let box = m.parcels(all).first { $0.item.path == deps.path }
            check("带着一起走的算进它那一件里", box?.along.map(\.path) == [inner.path] && box?.freed == deps.reclaimable + inner.reclaimable)
            check("按钮上的数等于单子上每一项加起来", m.total.freed == m.parcels(all).reduce(0) { $0 + $1.freed } && m.total.count == m.parcels(all).count)
        } else { check("演示里有 node_modules/.cache", false) }
        m.clearPicks(all)
        check("全不勾", m.picked.isEmpty && m.total == VideoModel.Tally() || m.total.count == 0)
        for p in m.library.projects { m.toggleSuggested(VideoScope(project: p.id)) }
        let advised = m.library.projects.filter { $0.items.contains(where: \.suggested) }.flatMap(\.items)
        check("行上的圈：有建议的工程只勾建议的", m.picked.intersection(advised.map(\.path)) == Set(advised.filter(\.suggested).map(\.path)))
        let plain = m.library.projects.filter { p in !p.items.contains(where: \.suggested) && p.items.contains(where: VideoModel.sweepable) }
        check("行上的圈：没有建议的工程也能在外面勾上", plain.allSatisfy { p in m.tallies[VideoModel.key(p.id)]?.check == .on })
        m.clearPicks(all)
        m.pickAll()
        check("全选：能一起勾的都勾上了", !m.picked.isEmpty && all.allSatisfy { !VideoModel.sweepable($0) || m.isOn($0.path) || $0.group == .versions } && m.total.check == .on)
        check("全选：你来定的、建议留下的视频一个都不带", !v.contains { $0.suggest != .move && m.isOn($0.path) })
        check("全选：每组都还留着一个", sets.allSatisfy { s in s.items.contains { !m.isOn($0.path) } })
        check("整个工程从不在能勾的里面", !all.contains { $0.group == .whole })
        // 只看某一组时，行上的圈只管这一组
        m.clearPicks(all)
        m.show(filter: .versions)
        for p in m.shown where (m.tallies[VideoModel.key(p.id, group: .versions)]?.suggested ?? 0) > 0 { m.toggleSuggested(VideoScope(project: p.id), in: m.filter) }
        check("筛多余的视频：圈勾上的正好是建议移走的", !m.picked.isEmpty && m.picked == Set(v.filter { $0.suggest == .move }.map(\.path)))
        m.show(filter: .deps)
        check("换一组看：说得出别的组还勾着几项", m.elsewhere == m.picked.count)
        if let p = m.shown.first(where: { p in p.items.contains { $0.group == .deps } }) {
            let before = m.picked
            m.toggleSuggested(VideoScope(project: p.id), in: m.filter)
            let added = m.picked.subtracting(before)
            check("筛依赖：圈勾上的是依赖", !added.isEmpty && added == Set(p.items.filter { $0.group == .deps }.map(\.path)))
            m.toggleSuggested(VideoScope(project: p.id), in: m.filter)
            check("筛依赖：再点只去掉依赖", m.picked == before)
        }
        m.show(filter: nil)
        m.resetPicks(all)
    }

    // MARK: 闸门（编的回答）

    private static func cand(_ path: String, _ g: VideoGroup = .frames, home: String = "/h", ino: UInt64 = 7, ticket: Bool = true) -> RemovalCandidate {
        RemovalCandidate(path: path, dev: 1, ino: ino, bytes: 10, files: 1, page: .video,
                         video: ticket ? VideoTicket(home: home, project: "/h/p", group: g, files: 1, mtime: 1, occupied: 10) : nil)
    }

    private static func okJSON(_ path: String, group: String = "frames", ino: Int = 7, warn: [String] = [], extra: String = "") -> String {
        #"{"path":"\#(path)","group":"\#(group)","is_dir":false,"dev":1,"ino":\#(ino),"warn":[\#(warn.map { "\"\($0)\"" }.joined(separator: ","))]\#(extra)}"#
    }

    private static func answer(ok: [String] = [], refused: String = "", nested: [String] = []) -> String {
        #"{"ok":[\#(ok.joined(separator: ","))],"refused":[\#(refused)],"nested":[\#(nested.map { "\"\($0)\"" }.joined(separator: ","))]}"#
    }

    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String]
        private(set) var calls = 0
        init(_ a: [String]) { answers = a }
        func next() throws -> VideoWire.Check {
            try lock.withLock {
                calls += 1
                let a = answers.count > 1 ? answers.removeFirst() : answers[0]
                if a == "throw" { throw ToolEngineError.engine("坏了") }
                return try ToolJSON.decoder.decode(VideoWire.Check.self, from: Data(a.utf8))
            }
        }
    }

    /// 跑一遍闸门：每次问的时候由 onAsk 决定点哪些、继续还是取消。
    private static func run(_ items: [RemovalCandidate], _ answers: [String], measured: Int64? = nil, onAsk: @escaping (VideoGate, VideoGate.Ask) -> Bool = { _, _ in false }) async
        -> (outcome: VideoGate.Outcome, asks: [VideoGate.Ask], calls: Int) {
        let script = Script(answers)
        let gate = VideoGate(home: "/h", checker: { _, _, _ in
            try await Task.sleep(for: .milliseconds(5))
            return try script.next()
        }, measurer: { _, _ in measured })
        var asks: [VideoGate.Ask] = []
        let done = Task { await gate.clear(items) }
        var over = false
        Task { _ = await done.value; over = true }
        var tick = -1
        while !over {
            if case .asking(let a) = gate.stage, gate.stageTick != tick {
                tick = gate.stageTick
                asks.append(a)
                if onAsk(gate, a), !gate.willMove.isEmpty { gate.proceed() } else { gate.cancel() } // 一项都不剩时，界面上只有「知道了」
            }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return (await done.value, asks, script.calls)
    }

    private static func cleared(_ o: VideoGate.Outcome) -> VideoGate.Clearance? { if case .cleared(let c) = o { return c } else { return nil } }
    private static func isCancelled(_ o: VideoGate.Outcome) -> Bool { if case .cancelled = o { return true } else { return false } }

    static func gate() async {
        let a = "/h/p/a", b = "/h/p/b"
        var r = await run([cand(a)], [answer(ok: [okJSON(a)])])
        check("没有提醒：核对一次就放行", cleared(r.outcome)?.passes[a] != nil && r.asks.isEmpty && r.calls == 1)
        r = await run([cand(a, ticket: false)], [answer(ok: [okJSON(a)])], onAsk: { _, _ in true })
        check("没有扫描记录：不核对、不放行", cleared(r.outcome) == nil && r.calls == 0 && r.asks.first?.nothingLeft == true)
        r = await run([cand(a, home: "/other")], [answer(ok: [okJSON(a)])], onAsk: { _, _ in true })
        check("家目录和扫描时不一样：不放行", cleared(r.outcome) == nil && r.calls == 0)
        r = await run([cand(a, ino: 0)], [answer(ok: [okJSON(a)])], onAsk: { _, _ in true })
        check("扫描时没有 inode：不放行", cleared(r.outcome) == nil && r.calls == 0)
        r = await run([cand(a)], ["throw"])
        check("引擎出错：整次都不动", { if case .failed = r.outcome { return true } else { return false } }())
        r = await run([cand(a)], [answer()], onAsk: { _, _ in true })
        check("引擎没提这一条：不放行", cleared(r.outcome) == nil && r.asks.first?.refused.first?.code == "unanswered")
        r = await run([cand(a)], [#"{"ok":[{"path":"/h/p/a","group":"frames","is_dir":false,"dev":1,"ino":7}],"refused":[],"nested":[]}"#], onAsk: { _, _ in true })
        check("回答里没有 warn：不放行", cleared(r.outcome) == nil)
        r = await run([cand(a)], [answer(ok: [okJSON(a, ino: 8)])], onAsk: { _, _ in true })
        check("回答的 inode 和扫描时不一样：不放行", cleared(r.outcome) == nil && r.asks.first?.refused.first?.code == "changed")
        r = await run([cand(a)], [answer(ok: [okJSON(a, group: "whole")])], onAsk: { _, _ in true })
        check("现在成了整个工程：不放行", cleared(r.outcome) == nil && r.asks.first?.refused.first?.code == "whole_alone")
        r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "frames")])], onAsk: { _, _ in true })
        check("整个工程的票换来别的组：不放行", cleared(r.outcome) == nil)
        r = await run([cand(a, .whole), cand(b)], [answer(ok: [okJSON(b)])], onAsk: { _, _ in true })
        check("整个工程不能和别的一起移", cleared(r.outcome)?.passes[a] == nil && cleared(r.outcome)?.passes[b] != nil && r.asks.count == 1)

        // 提醒
        let warned = answer(ok: [okJSON(a), okJSON(b, warn: ["no_finished", "没见过的代码", "refs_cloud"], extra: #","reason":"引擎的话","refs":["/h/x.sh"]"#)])
        r = await run([cand(a), cand(b)], [warned], onAsk: { _, _ in true })
        check("有提醒、没点头：只移没问题的", cleared(r.outcome)?.passes[b] == nil && cleared(r.outcome)?.passes[a] != nil && r.calls == 2)
        let ask = r.asks.first
        check("每个代码一句话，没查 iCloud 上的也要问", ask?.doubtful.first?.questions.map(\.code) == ["no_finished", "没见过的代码", "refs_cloud"])
        check("不认识的代码用引擎的原因", ask?.doubtful.first?.questions[1].text == "引擎的话")
        check("没有分开写的出处也不丢", ask?.doubtful.first?.questions.flatMap(\.refs) == ["/h/x.sh"])
        r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "whole", warn: ["refs_cloud"], extra: #","refs":["/h/x.sh"],"refs_by":{"refs_cloud":["/h/x.sh"]},"cloud_count":15125"#)])])
        let cloud = r.asks.first?.doubtful.first?.questions.first
        check("只在 iCloud 上的：写真正的个数，要点头", cloud?.text.contains("15,125") == true && cloud?.refs == ["/h/x.sh"], cloud?.text ?? "没有问")

        // 整个工程的 git：没说全就不能说「都提交并推送了」
        func git(_ more: String, warn: [String] = []) async -> VideoVerdict? {
            let r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "whole", warn: warn, extra: #","git":[{"path":"/h/p/a","dirty":0,"unpushed":0,"remote":true\#(more)}]"#)])])
            return r.asks.first.flatMap { $0.doubtful.first ?? $0.clean.first }
        }
        var g = await git(#","tracked":true,"ignored":0,"stashes":0"#)
        check("git：每一样都是零才说都推送了", g?.git.first?.settled == true && g?.questions.isEmpty == true)
        g = await git("")
        check("git：没说有没有被忽略的，当作没查清楚", g?.git.first?.settled == false && g?.questions.map(\.code) == ["git_unknown"])
        g = await git(#","tracked":true,"ignored":2,"ignored_some":["/h/p/a/原片","/h/p/a/录音"],"stashes":0"#, warn: ["git_ignored"])
        check("git：被忽略的写出是哪几样", g?.git.first?.settled == false && g?.questions.first?.refs == ["/h/p/a/原片", "/h/p/a/录音"] && g?.questions.first?.text.contains("2 样") == true)
        g = await git(#","tracked":false,"ignored":1,"ignored_some":["/h/p/a"],"stashes":0"#, warn: ["git_ignored"])
        check("git：整个不在仓库里", g?.questions.first?.text.contains("不在 git 里") == true)
        g = await git(#","tracked":false,"ignored":1,"ignored_some":["/h/p/a/原声"],"stashes":0"#, warn: ["git_ignored"])
        check("git：刚建的空仓库，说的是里面哪一样被忽略，不说整个不在", g?.questions.first?.text.contains("1 样") == true && g?.questions.first?.refs == ["/h/p/a/原声"])
        g = await git(#","tracked":true,"ignored":0,"stashes":2"#, warn: ["git_stash"])
        check("git：stash 要问", g?.git.first?.settled == false && g?.questions.first?.text.contains("2 份 stash") == true)

        // 说明里的原话；说明是谁家的
        r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "whole", warn: ["keep_note", "mentioned"], extra: #"""
        ,"reason":"进度.md 里写着要留着：别删","refs":["/h/p/进度.md"],"refs_by":{"keep_note":["/h/p/进度.md"],"mentioned":["/h/p/a/说明.md"]},"notes":[{"file":"/h/p/进度.md","line":"a 是母带，别删"}]
        """#)])])
        let v = r.asks.first?.doubtful.first
        check("写过要留着：说出是哪个文件，附上原话", v?.questions.first?.text.contains("进度.md") == true && v?.questions.first?.quotes == ["a 是母带，别删"] && v?.reason == nil)
        check("自己工程的说明提到它，不说成别的工程", v?.questions.last?.text == "有说明文件提到了它。")
        check("别的工程的说明提到它，说清楚", VideoGate.question("mentioned", refs: ["/h/别家/说明.md"], project: "/h/p").text.contains("别的工程"))
        r = await run([cand(a), cand(b)], [warned], onAsk: { g, _ in g.toggle(b); return true })
        check("点了头：动手之前再核对一遍才放行", cleared(r.outcome)?.passes[b] != nil && r.calls == 2 && r.asks.count == 1)
        r = await run([cand(b)], [answer(ok: [okJSON(b, warn: ["newest"])]), answer(ok: [okJSON(b, warn: ["newest", "in_use"])])], onAsk: { g, _ in g.acceptAll(true); return true })
        check("点头之后又冒出新提醒：再问", r.asks.count == 2 && r.asks.last?.changed == true && cleared(r.outcome)?.passes[b] != nil)
        r = await run([cand(a), cand(b)], [warned, answer(ok: [okJSON(a)], refused: #"{"path":"/h/p/b","code":"busy","reason":"刚改过"}"#)],
                      onAsk: { g, ask in if ask.changed { return false }; g.acceptAll(true); return true })
        check("点头之后被拦下：说明原因再问，取消就都不动", isCancelled(r.outcome) && r.asks.count == 2 && r.asks.last?.refused.first?.reason == "刚改过")
        r = await run([cand(a), cand(b)], [answer(ok: [okJSON(a)], refused: #"{"path":"/h/p/b","code":"in_use","reason":"正在使用"}"#)], onAsk: { _, _ in true })
        check("有一项被拦：确认之后其余的照常", cleared(r.outcome)?.passes.keys.sorted() == [a] && cleared(r.outcome)?.refused.first?.code == "in_use" && r.asks.count == 1)
        r = await run([cand(a), cand(b)], [answer(ok: [okJSON(a)], refused: #"{"path":"/h/p/b","code":"in_use","reason":"正在使用"}"#)])
        check("有一项被拦、用户取消：都不动", isCancelled(r.outcome))
        r = await run([cand("/h/p/a"), cand("/h/p/a/in")], [answer(ok: [okJSON(a)], nested: ["/h/p/a/in"])])
        check("里面的跟着外层走，不单独发通行证", cleared(r.outcome)?.passes.keys.sorted() == [a] && cleared(r.outcome)?.nested == ["/h/p/a/in"])
        r = await run([cand("/h/p/a"), cand("/h/p/a/in")], [answer(refused: #"{"path":"/h/p/a","code":"busy","reason":"x"}"#, nested: ["/h/p/a/in"])], onAsk: { _, _ in true })
        check("外层被拦，里面的也不动", cleared(r.outcome)?.passes.isEmpty ?? true)
        r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "whole")])], onAsk: { _, _ in true })
        check("整个工程没有提醒也要问一次，问完再核对", r.asks.count == 1 && r.asks[0].whole && r.calls == 2 && cleared(r.outcome)?.passes[a] != nil)
        r = await run([cand(a, .whole)], [answer(ok: [okJSON(a, group: "whole", warn: ["git_dirty"], extra: #","git":[{"path":"/h/p/a","dirty":3,"unpushed":0,"remote":true}]"#)])])
        check("git 没提交：说清楚有几处", r.asks.first?.doubtful.first?.questions.first?.text.contains("3 处") == true && isCancelled(r.outcome))
        r = await run([cand(a)], [answer(refused: #"{"path":"/h/p/a","code":"cancelled","reason":"停了"}"#)])
        check("核对被停：当作取消", isCancelled(r.outcome))
        // 点了「停下」，引擎还没答话：表单马上换成「正在停下」，再点一次也不变；答完就当取消
        let script = Script([answer(ok: [okJSON(a)])])
        let slow = VideoGate(home: "/h", checker: { _, _, _ in
            try? await Task.sleep(for: .milliseconds(120))
            return try script.next()
        }, measurer: { _, _ in nil })
        let waiting = Task { await slow.clear([cand(a)]) }
        try? await Task.sleep(for: .milliseconds(20))
        func stopping() -> Bool? { if case .checking(let c) = slow.stage { return c.stopping } else { return nil } }
        let before = stopping()
        slow.cancel()
        let after = stopping()
        slow.cancel()
        check("点了停下，引擎还没答话：写正在停下", before == false && after == true && stopping() == true)
        let ended = await waiting.value
        check("停下之后答的话不算数", isCancelled(ended) && slow.stage.isIdle)

        // 整个工程能腾出多少：核对的时候顺便逐个文件算
        var big = cand(a, .whole)
        big.bytes = 1000
        big.video?.upTo = true
        r = await run([big], [answer(ok: [okJSON(a, group: "whole")])], measured: 420, onAsk: { g, _ in
            check("算好的实数写在表单上", g.size(big).bytes == 420 && !g.size(big).upTo)
            return true
        })
        check("算好的实数跟着放行一起交出去", cleared(r.outcome)?.freed == 420)
        r = await run([big], [answer(ok: [okJSON(a, group: "whole")])], onAsk: { g, _ in
            check("没算完：写明是最多", g.size(big).bytes == 1000 && g.size(big).upTo)
            return true
        })
        check("没算完：不冒充实数", cleared(r.outcome) != nil && cleared(r.outcome)?.freed == nil)

        // 通行证在动手那一刻
        r = await run([cand(a)], [answer(ok: [okJSON(a)])])
        if let p = cleared(r.outcome)?.passes[a] {
            var st = stat()
            st.st_dev = 1
            st.st_ino = 7
            st.st_mode = S_IFREG
            check("通行证：样子没变就过", p.problem(path: a, st) == nil)
            check("通行证：换了路径不认", p.problem(path: b, st) != nil)
            st.st_ino = 8
            check("通行证：inode 变了不认", p.problem(path: a, st) != nil)
            st.st_ino = 7
            st.st_mode = S_IFDIR
            check("通行证：文件变成文件夹不认", p.problem(path: a, st) != nil)
            st.st_mode = S_IFREG
            check("通行证：过了 60 秒不认", p.problem(path: a, st, now: p.issued + VideoPass.lifetime + 1)?.code == "video_expired")
        } else { check("拿到通行证", false) }
        let known = ["active", "project_in_use", "in_use", "keep_note", "no_finished", "finished_older", "finished_unclear", "different_cut", "picture_unknown",
                     "source_changed", "odd_name", "newest", "last_copy", "suggested_keep", "used_elsewhere", "refs_unread", "linked", "mentioned", "git_dirty",
                     "git_unpushed", "git_ignored", "git_stash", "git_unknown", "refs_cloud", "editor_files"]
        let texts = known.map { VideoGate.question($0).text }
        check("引擎现有的 \(known.count) 个代码各有自己的话", Set(texts).count == known.count && !texts.contains { $0.contains("还不认识") })
    }

    // MARK: 真引擎核对，假废纸篓

    private static func ino(_ p: String) -> UInt64 {
        var st = stat()
        return lstat(p, &st) == 0 ? UInt64(st.st_ino) : 0
    }

    /// 替用户走完表单：先确认清单，问到了就照 accept 点头或取消。返回问过的内容。
    private static func drive(_ tools: ToolsModel, accept: Bool, until done: @escaping () -> Bool) async -> [VideoGate.Ask] {
        var asks: [VideoGate.Ask] = [], tick = -1, confirmed = false
        let end = Date().addingTimeInterval(60)
        while !done(), Date() < end {
            if case .asking(let a) = tools.trash.video.stage, tools.trash.video.stageTick != tick {
                tick = tools.trash.video.stageTick
                asks.append(a)
                if accept, !a.nothingLeft { tools.trash.video.acceptAll(true); tools.trash.video.proceed() } else { tools.trash.cancel() }
            } else if !confirmed, tools.trash.pending != nil, tools.trash.video.stage.isIdle {
                confirmed = true
                tools.trash.confirm()
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return asks
    }

    private static func move(_ m: VideoModel, accept: Bool = true, _ act: @escaping () async -> MoveOutcome?) async -> (MoveOutcome?, [VideoGate.Ask]) {
        var over = false, out: MoveOutcome?
        Task { out = await act(); over = true }
        let asks = await drive(m.tools, accept: accept) { over }
        return (out, asks)
    }

    static func live(_ m: VideoModel) async {
        guard ToolEnv.isFakeHome else { return check("只在假家目录里跑", false) }
        let tools = m.tools
        let all = m.library.projects.flatMap(\.items)
        func settle() async { while !m.refreshing.isEmpty { try? await Task.sleep(for: .milliseconds(50)) } }

        // 1. 默认勾着的里拿一个工程的，移走再撤销
        guard let p = m.library.projects.first(where: { p in (m.tallies[p.id]?.count ?? 0) > 1 }) else { return check("有勾着的工程", false) }
        let paths = p.items.filter { m.isOn($0.path) && m.carrier(of: $0) == nil }.map(\.path)
        let inodes = paths.map(ino)
        m.open(VideoScope(project: p.id))
        var r = await move(m) { await m.movePicked() }
        check("真核对后移走 \(paths.count) 项", r.0?.moved.count == paths.count && paths.allSatisfy { ino($0) == 0 }, r.0.map { "\($0.moved.count) \($0.refused.map(\.reason))" } ?? "没有结果")
        check("结果里说清楚要清倒才腾出", r.0?.notes.contains { $0.contains("清倒废纸篓") } == true)
        try? await Task.sleep(for: .milliseconds(400)) // 列表在 sink 的打点上才改，比 requestMove 返回稍晚
        await settle()
        check("页面上记着还在废纸篓里的大小", m.trash.bytes > 0 && m.trash.count == paths.count, "\(m.trash)")
        await tools.undo.undo()
        try? await Task.sleep(for: .milliseconds(400))
        await settle()
        check("撤销：都回来了，还是原来的文件", paths.map(ino) == inodes)
        check("撤销以后列表也回来了", Set(paths).isSubset(of: Set(m.library.projects.flatMap(\.items).map(\.path))) && m.trash == VideoTrash())

        // 1b. 单子上、按钮上、废纸篓那一行是同一个数，连着里面的缓存一起算；在别处清倒了就不再说
        if let deps = m.library.projects.flatMap(\.items).first(where: { $0.group == .deps && !$0.contains.isEmpty }) {
            m.clearPicks(m.library.projects.flatMap(\.items))
            m.open(VideoScope(project: deps.project))
            m.toggle(deps)
            let said = m.current.freed
            var asked: Int64 = -1
            r = await move(m) {
                Task { while tools.trash.pending == nil { try? await Task.sleep(for: .milliseconds(5)) }; asked = tools.trash.pending?.bytes ?? -1 }
                return await m.movePicked()
            }
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("node_modules 连里面的缓存：按钮、单子、废纸篓三处一样", said > deps.reclaimable && asked == said && m.trash.bytes == said, "\(said) \(asked) \(m.trash.bytes)")
            if let e = tools.journal.entries.last {
                try? FileManager.default.moveItem(atPath: e.trashed, toPath: e.trashed + ".away")
                m.recountTrash()
                try? await Task.sleep(for: .milliseconds(150))
                check("在别处清倒了：不再说还在废纸篓里", m.trash == VideoTrash(), "\(m.trash)")
                try? FileManager.default.moveItem(atPath: e.trashed + ".away", toPath: e.trashed)
            }
            // 1c. 扫描途中撤销：扫完以后列表里也要有它
            m.scan()
            await tools.undo.undo()
            while m.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
            await settle()
            check("扫描途中放回的：扫完列表里有", m.library.projects.flatMap(\.items).contains { $0.path == deps.path } && ino(deps.path) == deps.ino)
            // 1d. 扫描快完时移走：扫完以后列表里不能还有它
            if let f = m.library.projects.flatMap(\.items).first(where: { $0.group == .frames && $0.suggested && $0.project != p.id }) {
                m.clearPicks(m.library.projects.flatMap(\.items))
                m.back()
                m.back()
                if let now = m.library.projects.flatMap(\.items).first(where: { $0.path == f.path }) { m.toggle(now) }
                m.scan()
                r = await move(m) { await m.movePicked() }
                while m.isBusy { try? await Task.sleep(for: .milliseconds(50)) }
                await settle()
                check("扫描途中移走的：扫完列表里没有", r.0?.moved.count == 1 && ino(f.path) == 0 && !m.library.projects.flatMap(\.items).contains { $0.path == f.path }, "移走 \(r.0?.moved.count ?? -1)")
                await tools.undo.undo()
                try? await Task.sleep(for: .milliseconds(400))
                await settle()
            }
        } else { check("演示里有 node_modules/.cache", false) }

        // 1e. 移走一项以后工程就认不出来了：撤销以后还要回到列表里
        if let lone = m.library.projects.first(where: { $0.kind == "frames" && $0.items.count == 1 && !$0.active }) {
            let f = lone.items[0]
            m.clearPicks(m.library.projects.flatMap(\.items))
            m.back()
            m.back()
            m.toggle(f)
            r = await move(m) { await m.movePicked() }
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("只有逐帧画面的工程：移走以后列表里没有了", r.0?.moved.count == 1 && !m.library.projects.contains { $0.id == lone.id }, "移走 \(r.0?.moved.count ?? -1) 勾着 \(m.isOn(f.path)) 在 \(ino(f.path))")
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("撤销以后工程回到列表里", ino(f.path) == f.ino && m.library.projects.contains { $0.id == lone.id && $0.items.contains { $0.path == f.path } })
        } else { check("演示里有只剩逐帧画面的工程", false) }

        // 2. 扫描之后变过：引擎拦下，用户取消，什么都不动；重新看过以后再移就行了
        if let f = m.library.projects.flatMap(\.items).first(where: { $0.group == .frames && $0.suggested }) {
            // 接着编号多渲出来一张
            let extra = f.last.map { name in
                let digits = name.filter(\.isNumber)
                return f.path + "/" + name.replacingOccurrences(of: digits, with: String(format: "%0\(digits.count)d", (Int(digits) ?? 0) + 1))
            } ?? f.path + "/later.png"
            FileManager.default.createFile(atPath: extra, contents: Data("x".utf8))
            let then = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: Double(f.mtime))]
            for q in [extra, f.path] { try? FileManager.default.setAttributes(then, ofItemAtPath: q) }
            m.clearPicks(all)
            m.back()
            if let now = m.library.projects.flatMap(\.items).first(where: { $0.path == f.path }), !m.isOn(f.path) { m.toggle(now) }
            r = await move(m) { await m.movePicked() }
            check("扫描以后多了文件：拦下，没有动", ino(f.path) == f.ino && r.0 == nil && r.1.first?.refused.isEmpty == false, r.1.first?.refused.first?.reason ?? "没有问")
            await settle()
            let seen = m.library.projects.flatMap(\.items).first { $0.path == f.path }
            check("拦下以后自己重新看过", seen?.files == f.files + 1, "\(seen?.files ?? -1) \(f.files)")
            if let seen {
                if !m.isOn(seen.path) { m.toggle(seen) }
                r = await move(m) { await m.movePicked() }
                check("再点一次就能移，不是死胡同", r.0?.moved.count == 1 && ino(f.path) == 0, r.1.first?.refused.first?.reason ?? "")
                try? await Task.sleep(for: .milliseconds(400))
                await tools.undo.undo()
                try? await Task.sleep(for: .milliseconds(400))
                await settle()
            }
            try? FileManager.default.removeItem(atPath: extra)
            for q in [f.path] { try? FileManager.default.setAttributes(then, ofItemAtPath: q) }
        } else { check("演示里有默认勾的逐帧画面", false) }

        // 3. 整一期：问一次，移走，撤销以后还是原来的文件夹
        if let whole = m.library.projects.flatMap(\.episodes).filter({ $0.whole != nil && !$0.active }).min(by: { $0.bytes < $1.bytes })?.whole {
            let was = ino(whole.path)
            r = await move(m) { await m.moveWhole(whole) }
            check("整一期：问过才移", r.1.count >= 1 && r.1[0].whole && ino(whole.path) == 0, r.1.first.map { "\($0.refused.map(\.reason))" } ?? "没有问")
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("整一期：列表里没有了", !m.library.projects.flatMap(\.episodes).contains { $0.path == whole.path })
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("整一期：撤销后是原来的文件夹，列表也有了", ino(whole.path) == was && m.library.projects.flatMap(\.episodes).contains { $0.path == whole.path })
        } else { check("演示里有能移的一期", false) }

        // 3b. 整个工程：别处用到它的要拦下；能移的从它自己的明细里移走，退回总览，胶片换成总览的画面（不能烧完就空着）
        var blocked = 0, moved = false
        for w in m.library.projects.filter({ $0.whole != nil && !$0.active && $0.id != p.id }).sorted(by: { $0.bytes < $1.bytes }) where !moved {
            guard let whole = w.whole else { continue }
            let was = ino(whole.path)
            m.open(VideoScope(project: w.id))
            r = await move(m) { await m.moveWhole(whole) }
            if let q = r.1.first, !q.refused.isEmpty {
                blocked += 1
                check("整个工程被拦下：没有动", ino(whole.path) == was && r.0 == nil && m.scope?.project == w.id, q.refused.map(\.reason).joined(separator: "；"))
                continue
            }
            moved = true
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("整个工程：问过才移，列表里没有了", !r.1.isEmpty && ino(whole.path) == 0 && !m.library.projects.contains { $0.id == w.id })
            check("整个工程：退回总览，胶片是总览的画面", m.scope == nil && !m.reel.cells.isEmpty && !m.reel.cells.contains { $0.project == w.id }, "\(m.reel.cells.count) 格")
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("整个工程：撤销后是原来的文件夹，列表也有了", ino(whole.path) == was && m.library.projects.contains { $0.id == w.id })
        }
        check("演示里两种整个工程都试到了", moved && blocked > 0, "拦下 \(blocked) 个")

        // 3c. 有别处共用磁盘空间的工程：扫描时写的是最多，移走时按逐个文件算出来的写
        if let w = m.library.projects.first(where: { $0.name == "山谷来信" }), let whole = w.whole {
            r = await move(m) {
                await m.moveWhole(whole)
            }
            let e = tools.journal.entries.last
            check("整个工程：记的是算出来的实数，不是上限", whole.estimate && e?.original == whole.path && (e?.bytes ?? .max) < whole.reclaimable && e?.extra?.upTo != true,
                  "\(whole.reclaimable) \(e?.bytes ?? -1)")
            check("别处用着的写过要留的，都问了", r.1.first?.doubtful.first?.questions.isEmpty == false || r.1.first?.clean.isEmpty == false)
            try? await Task.sleep(for: .milliseconds(400))
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
        } else { check("演示里有和别处共用空间的工程", false) }

        // 3d. 在别的页移走的：工程里的一个文件夹、包着整个工程的文件夹。这一页的列表和选中的都跟着变，放回也跟着回来
        func files(_ path: String) -> RemovalCandidate? { RemovalCandidate.current(path: path, bytes: 0, page: .atlas) }
        if let f = m.library.projects.flatMap(\.items).first(where: { $0.group == .frames && $0.isDir && m.carrier(of: $0) == nil }), let c = files(f.path) {
            let listed = m.library.projects.first { $0.path == f.project }?.items.count ?? 0
            r = await move(m) { await tools.trash.requestMove([c], purpose: .files) }
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            let now = m.library.projects.first { $0.path == f.project }
            check("别的页移走了工程里的文件夹：这一页也没有了", r.0?.moved.count == 1 && now?.items.contains { $0.path == f.path } != true && !m.isOn(f.path))
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            let back = m.library.projects.first { $0.path == f.project }
            check("别的页撤销：又在列表里", back?.items.count == listed && back?.items.contains { $0.path == f.path } == true)
        } else { check("演示里有单张画面的文件夹", false) }
        // 把两个工程收进一个文件夹，重新扫一遍，再在别的页移走那个文件夹
        let box = ToolEnv.home + "/Projects/收起来的", pair = m.library.projects.map(\.path).filter { ($0 as NSString).deletingLastPathComponent == ToolEnv.home + "/Projects" }.sorted().prefix(2)
        let fm = FileManager.default
        func rescan() async { m.scan(); while m.isBusy { try? await Task.sleep(for: .milliseconds(50)) }; await settle() }
        try? fm.createDirectory(atPath: box, withIntermediateDirectories: true)
        for q in pair { try? fm.moveItem(atPath: q, toPath: box + "/" + (q as NSString).lastPathComponent) }
        await rescan()
        let every = Set(m.library.projects.map(\.path)), inside = every.filter { $0.hasPrefix(box + "/") }
        if inside.count == 2, let c = files(box) {
            r = await move(m) { await tools.trash.requestMove([c], purpose: .files) }
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("别的页移走了包着两个工程的文件夹：都不在列表里了，别的还在", r.0?.moved.count == 1 && Set(m.library.projects.map(\.path)) == every.subtracting(inside),
                  "移走 \(r.0?.moved.count ?? -1)，列表 \(m.library.projects.count)")
            await tools.undo.undo()
            try? await Task.sleep(for: .milliseconds(400))
            await settle()
            check("别的页撤销：两个工程都回来了", Set(m.library.projects.map(\.path)) == every, "列表 \(m.library.projects.count)")
        } else { check("收进一个文件夹的两个工程都扫到了", false, "\(inside.count)") }
        for q in pair { try? fm.moveItem(atPath: box + "/" + (q as NSString).lastPathComponent, toPath: q) }
        try? fm.removeItem(atPath: box)
        await rescan()

        // 4. 绕过闸门
        if let it = m.library.projects.flatMap(\.items).first(where: { $0.group == .cache }) {
            let c = RemovalCandidate(path: it.path, dev: it.dev, ino: it.ino, bytes: it.bytes, page: .video)
            // 普通的那张通行证有了（引擎核对过），视频工程的那张没有：照样不能移；两张都没有更不能
            let gate = MoveGate()
            await gate.freeze([c])
            let pass = try? await gate.check(.init(stages: [MoveStage(label: "", items: [c])], purpose: .files, keepGroups: [])).passes[it.path]
            for (p, want) in [(pass ?? nil, "video_unchecked"), (nil, "unchecked")] {
                switch TrashService.moveOne(c, pass: p, mover: tools.trash.mover, purpose: .files) {
                case .success: check("直接移、没有通行证：拒绝", false, "移走了")
                case .failure(let f): check("直接移、没有通行证：拒绝", f.code == want && ino(it.path) == it.ino, f.code)
                }
            }
            r = await move(m) { await tools.trash.requestMove([c], purpose: .files) }
            check("别的调用方交来没有扫描记录的：拒绝", ino(it.path) == it.ino && (r.0?.moved.isEmpty ?? true))
        }
        // 5. 源码不能当成可清理的移
        if let src = m.library.projects.first(where: { FileManager.default.fileExists(atPath: $0.path + "/package.json") }) {
            let f = src.path + "/package.json"
            var st = stat()
            lstat(f, &st)
            let c = RemovalCandidate(path: f, dev: Int64(st.st_dev), ino: UInt64(st.st_ino), bytes: 1, page: .video,
                                     video: VideoTicket(home: ToolEnv.home, project: src.path, group: .intermediate, files: 1, mtime: Int64(st.st_mtimespec.tv_sec), occupied: 1))
            r = await move(m) { await tools.trash.requestMove([c], purpose: .files) }
            check("源码冒充中间文件：引擎拦下", ino(f) != 0 && (r.0?.moved.isEmpty ?? true), r.1.first?.refused.first?.reason ?? "")
        }
    }
}

// MARK: - 自动演示

extension VideoModel {
    /// 只看、只改勾选的步骤，在真的家目录里也能跑。其余的（会替用户点「移走」、点头的，和自检）只在假家目录里做：
    /// 没设 GLEAM_HOME 时，废纸篓是真的那个，表单又没有人看着。新加的步骤不写在这里，就只能在假家目录里用。
    nonisolated static let lookOnly: Set<String> = ["scan", "begin", "stop", "halt", "open", "named", "episode", "back", "group", "filter", "suggest", "default", "none",
                                                    "row", "pick", "hover", "scroll", "settle"]
    nonisolated static func autopilotAllows(_ step: String, fakeHome: Bool) -> Bool { fakeHome || lookOnly.contains(step) }

    /// GLEAM_TOOLS_AUTOPILOT 里 `video:` 后面的步骤。
    func autopilot(_ args: [String]) async {
        guard let step = args.first, Self.autopilotAllows(step, fakeHome: ToolEnv.isFakeHome) else {
            FileHandle.standardError.write(Data("video autopilot refused \(args.first ?? "")\n".utf8))
            return
        }
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func n(_ i: Int) -> Int { args.count > i ? Int(args[i]) ?? 0 : 0 }
        func gateSettled() async {
            await pause(0.15)
            for _ in 0..<600 { if case .checking = tools.trash.video.stage { await pause(0.05) } else { break } }
        }
        let gate = tools.trash.video
        switch step {
        case "scan":
            scan()
            while isBusy { await pause(0.05) }
        case "begin": scan()
        case "stop": tools.stop(.video)
        case "halt": // 重新扫描，刚起步就停：看手上有结果时停下来的样子
            scan()
            await pause(0.12)
            tools.stop(.video)
            while isBusy { await pause(0.05) }
        case "open": if shown.indices.contains(n(1)) { open(VideoScope(project: shown[n(1)].id)) }
        case "named": if let p = library.projects.first(where: { $0.name == args.dropFirst().first }) { open(VideoScope(project: p.id)) }
        case "episode": if let p = project, p.episodes.indices.contains(n(1)) { open(VideoScope(project: p.id, episode: p.episodes[n(1)].id)) }
        case "back": back()
        case "group":
            if args.count > 1 { show(args[1] == "episodes" ? .episodes : VideoGroup(rawValue: args[1]).map { .group($0) } ?? tab) }
        case "filter": show(filter: args.count > 1 ? VideoGroup(rawValue: args[1]) : nil)
        case "suggest": takeAdvice(in: scope == nil ? library.projects.flatMap(\.sets) : place?.sets ?? [])
        case "default": resetPicks(scopeItems)
        case "none": clearPicks(scopeItems)
        case "all": pickAll()
        case "row": if shown.indices.contains(n(1)) { toggleSuggested(VideoScope(project: shown[n(1)].id), in: filter) }
        case "pick":
            if case .group(let g) = tab {
                let list = g == .versions ? (place?.sets ?? []).flatMap(\.items) : place?.list(g) ?? []
                if list.indices.contains(n(1)) { focus.id = list[n(1)].id; toggle(list[n(1)]) }
            }
        case "move":
            Task { await movePicked() }
            await pause(0.8)
        case "ok": // 第一张表单点「移到废纸篓」，等核对完
            tools.trash.confirm()
            await gateSettled()
        case "whole":
            if let w = episode?.whole ?? project?.whole { Task { await moveWhole(w) } }
            await gateSettled()
        case "wholenow": // 不等核对完，用来看核对中的样子
            if let w = episode?.whole ?? project?.whole { Task { await moveWhole(w) } }
        case "accept": gate.acceptAll(true)
        case "sheetend": // 把表单里的清单滚到底：看完了，「都仍然移走」才点得动
            func lists(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(lists) }
            for w in NSApp.windows {
                for s in w.attachedSheet?.contentView.map(lists) ?? [] {
                    s.contentView.scroll(to: CGPoint(x: 0, y: max(0, (s.documentView?.frame.height ?? 0) - s.contentView.bounds.height)))
                    s.reflectScrolledClipView(s.contentView)
                }
            }
        case "go":
            gate.proceed()
            await gateSettled()
        case "settle": while !refreshing.isEmpty || tools.trash.busy { await pause(0.05) }
        case "trash": goEmptyTrash(); await pause(1)
        case "hover": reel.probe(n(1))
        case "scroll": await ScrollProbe.run(seconds: Double(max(1, n(1))))
        case "check":
            VideoSelfTest.decoding()
            VideoSelfTest.framing()
            await VideoSelfTest.parts()
            VideoSelfTest.selecting(self)
            await VideoSelfTest.gate()
            VideoSelfTest.summary("check")
        case "live":
            await VideoSelfTest.live(self)
            VideoSelfTest.summary("live")
        default: break
        }
        await pause(0.9)
    }
}

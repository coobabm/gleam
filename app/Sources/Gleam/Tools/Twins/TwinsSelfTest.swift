import Foundation

// 自检（只在假家目录的自动演示里跑：`GLEAM_TOOLS_AUTOPILOT=twins:start,twins:check`）：
// 可省空间的算法、三种保留规则、「每组至少留一份」在各种点法下都守得住。

@MainActor
enum TwinsSelfTest {
    static func run(_ model: TwinsModel) {
        guard ToolEnv.isFakeHome else { return }
        var ok = 0, fail = 0
        func check(_ what: String, _ pass: Bool) {
            if pass { ok += 1 } else { fail += 1 }
            FileHandle.standardError.write(Data("twins-check \(pass ? "ok  " : "FAIL") \(what)\n".utf8))
        }
        func file(_ id: UInt32, _ path: String, mtime: Int64, priv: Int64, family: Int, keep: Bool = false, links: Int = 1) -> String {
            #"{"id":\#(id),"path":"\#(path)","bytes":100,"mtime":\#(mtime),"private_bytes":\#(priv),"clone":\#(!keep && family == 0),"keep":\#(keep),"dev":1,"ino":\#(id),"links":\#(links),"family":\#(family)}"#
        }
        func group(_ files: [String], _ fam: String) -> TwinGroup? {
            let json = #"{"len":100,"hash":"abc","reclaimable":0,"family_bytes":\#(fam),"files":[\#(files.joined(separator: ","))]}"#
            return (try? ToolJSON.decoder.decode(TwinWire.Group.self, from: Data(json.utf8))).flatMap { TwinGroup($0, now: Date()) }
        }
        // 保留的那份有一个克隆；另外两份互为克隆；还有一份硬链接
        let files = [file(1, "/h/Documents/a", mtime: 30, priv: 0, family: 0, keep: true), file(2, "/h/Documents/a copy", mtime: 30, priv: 0, family: 0),
                     file(3, "/h/Downloads/a", mtime: 10, priv: 0, family: 1), file(4, "/h/Desktop/a", mtime: 50, priv: 0, family: 1),
                     file(5, "/h/Music/a", mtime: 20, priv: 0, family: 2, links: 2)]
        if let g = group(files, "[100,100,0]") {
            check("只移走两个克隆里的一个，腾不出空间", g.freed(by: ["/h/Downloads/a"]) == 0)
            check("两个克隆都移走，腾出一份", g.freed(by: ["/h/Downloads/a", "/h/Desktop/a"]) == 100)
            check("可省空间按保留的那份算", g.reclaimable == 100)
            check("智能选择不勾克隆和硬链接", g.spare.map(\.path) == ["/h/Downloads/a", "/h/Desktop/a"])
            check("留最早的", KeepRule.oldest.keeper(g.members) == 2)
            check("留最新的", KeepRule.newest.keeper(g.members) == 3)
            check("留最合适的", KeepRule.smart.keeper(g.members) == 0)
            var h = g
            h.keep("/h/Desktop/a")
            check("换一份保留后，原来那两份才是多余的", h.spare.map(\.path) == ["/h/Documents/a", "/h/Documents/a copy"] && h.reclaimable == 100)
            check("移走一份后组还在，移到只剩一份就没了",
                  g.without(["/h/Music/a"])?.members.count == 4 && g.without(Set(g.members.dropFirst().map(\.path))) == nil)
            check("保留的那份没了就换下一份", g.without(["/h/Documents/a"])?.keeper == "/h/Documents/a copy")
        } else { check("造一组", false) }
        check("小标签：短的照写，长的留头尾", TwinGroup.placeNames(["~/Movies", "~/Documents/项目资料/2024/第一季度/素材"]) == ["~/Movies", "~/Docume…资料/2024/第一季度/素材"])
        check("小标签：看起来一样时写出不同的那一段",
              TwinGroup.placeNames(["~/some-project/out/v34/bundle/public/v22", "~/some-project/out/v35/bundle/public/v22"]) == ["…/v34/…", "…/v35/…"])
        check("小标签：放不下就少放，至少放一个",
              TwinGroup.fitting(["~/Movies", "~/Documents", "~/Downloads"], in: 360) == 3 && TwinGroup.fitting(["~/Docume…资料/2024/第一季度/素材", "~/Movies"], in: 200) == 1
                  && TwinGroup.fitting(["~/very…long", "~/b"], in: 10) == 1)
        check("小标签：同一个文件夹里的两份就写一样的", Set(TwinGroup.placeNames(["~/a", "~/a"])).count == 1)
        // 「可省」有自己的快算法：和 freed(by:) 对一遍，随便造的组也要一样
        var same = true
        for i in 0..<400 {
            let n = 2 + i % 6
            let fs = (0..<n).map { file(UInt32($0 + 1), "/h/\($0)", mtime: Int64($0), priv: Int64.random(in: 0...100), family: Int.random(in: 0..<n)) }
            guard var g = group(fs, "[\((0..<n).map { _ in String(Int.random(in: 0...100)) }.joined(separator: ","))]") else { same = false; continue }
            g.keep("/h/\(Int.random(in: 0..<n))")
            same = same && g.reclaimable == g.freed(by: Set(g.members.filter { $0.path != g.keeper && !g.isClone($0) }.map(\.path)))
        }
        check("可省空间的快算法和逐个算的一致（400 组）", same)

        model.clearPicks()
        // 用真的列表：不管怎么点，每组都留得下一份，而且保留的那份不在篮子里
        func holds() -> Bool {
            model.entries.allSatisfy { e in
                guard case .group(let g) = e else { return true }
                let s = model.selected(g)
                return s.count < g.members.count && !s.contains(g.keeper)
            }
        }
        let groups: [TwinGroup] = model.entries.compactMap { if case .group(let g) = $0 { return g } else { return nil } }
        check("有结果可以试（\(groups.count) 组）", !groups.isEmpty)
        for g in groups {
            for m in g.members { if let now = model.group(g.id) { model.toggle(m, in: now, reduceMotion: true) } }
            check("\(g.name)：挨个勾一遍，剩 \(g.members.count - model.selected(g).count) 份", holds() && model.selected(g).count == g.members.count - 1)
            if let now = model.group(g.id), let m = now.members.first(where: { $0.path != now.keeper }) { model.keep(m, in: now) }
            check("\(g.name)：换一份保留之后仍然留得下", holds())
            if let now = model.group(g.id) { model.toggle(group: now, reduceMotion: true) }
            check("\(g.name)：再点整组的圈", holds())
        }
        for r in KeepRule.allCases {
            model.select(by: r, reduceMotion: true)
            check("\(r.title)之后每组留一份", holds())
        }
        let sent = model.tools.keepGroupsProvider?(model.tools.basket.items) ?? []
        check("交给引擎核对的组都带着留下的那份",
              sent.allSatisfy { g in g.contains { !model.tools.basket.contains($0.path) } } && (model.pickedCount == 0 || !sent.isEmpty))
        model.clearPicks()
        check("全部不选", model.pickedCount == 0)
        FileHandle.standardError.write(Data("twins-check done ok=\(ok) fail=\(fail)\n".utf8))
    }
}

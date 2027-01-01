import Foundation

// 自检：launchctl 输出解析、label 核对、生成的命令、plist 的几种写法、日志。
// 由 GLEAM_TOOLS_AUTOPILOT 的 `startup:selftest` 触发，只在假家目录里跑；用的全是假 launchctl，从不执行真的命令。

enum StartupSelfTest {
    static func run() async {
        var ok = 0, bad = 0
        func check(_ name: String, _ pass: Bool, _ info: @autoclosure () -> String = "") {
            if pass { ok += 1 } else { bad += 1 }
            FileHandle.standardError.write(Data("selftest startup \(pass ? "ok  " : "FAIL") \(name)\(pass ? "" : " " + info())\n".utf8))
        }

        // 解析 print-disabled：新旧两种写法、前后有别的内容
        let now = "\tdisabled services = {\n\t\t\"com.foo.helper\" => disabled\n\t\t\"com.bar.agent\" => enabled\n\t}\n\tlogin item associations = {\n\t\t\"x\" => y\n\t}\n"
        check("print-disabled 新写法", Launchctl.parseDisabled(now) == ["com.foo.helper": true, "com.bar.agent": false])
        check("print-disabled 旧写法", Launchctl.parseDisabled("disabled services = {\n\"a.b\" => true\n\"c.d\" => false\n}") == ["a.b": true, "c.d": false])
        check("print-disabled 空的", Launchctl.parseDisabled("disabled services = {\n}") == [:])
        for (n, s) in [("没有这一块", "something else\n"), ("没有收尾", "disabled services = {\n\"a\" => disabled\n"),
                       ("值认不出", "disabled services = {\n\"a\" => maybe\n}"), ("行认不出", "disabled services = {\na = disabled\n}"), ("空输出", "")] {
            check("print-disabled 认不出：\(n)", Launchctl.parseDisabled(s) == nil)
        }
        // 解析 list
        check("list", Launchctl.parseList("PID\tStatus\tLabel\n-\t0\tcom.a\n4321\t0\tcom.b\n-\t-9\tcom.c d\n") == ["com.a": 0, "com.b": 4321, "com.c d": 0])
        for (n, s) in [("表头变了", "Label\tPID\ncom.a\t1\n"), ("少一列", "PID\tStatus\tLabel\n12\tcom.a\n"), ("PID 不是数字", "PID\tStatus\tLabel\nx\t0\tcom.a\n"), ("空输出", "")] {
            check("list 认不出：\(n)", Launchctl.parseList(s) == nil)
        }

        // 核对
        let dir = LaunchAgentReader.directory(.user)!
        let real = dir + "/com.selftest.agent.plist"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let plist: [String: Any] = ["Label": "com.selftest.agent", "ProgramArguments": ["/usr/bin/true"], "RunAtLoad": true]
        FileManager.default.createFile(atPath: real, contents: try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0))
        defer { try? FileManager.default.removeItem(atPath: real) }
        check("合规的 label", Launchctl.refusal(label: "com.selftest.agent", plist: real) == nil)
        for l in ["", "com.apple.dock", "COM.Apple.x", "dev.gleam.x", "a b", "a/b", "a;rm -rf", String(repeating: "a", count: 256), "名字"] {
            check("拒绝 label“\(l.prefix(12))”", Launchctl.refusal(label: l, plist: real) != nil)
        }
        for p in ["/tmp/x.plist", dir + "/sub/x.plist", dir + "/none.plist", dir + "/../x.plist", (LaunchAgentReader.directory(.daemon) ?? "") + "/com.example.vaultd.plist"] {
            check("拒绝 plist \((p as NSString).lastPathComponent)", Launchctl.refusal(label: "com.selftest.agent", plist: p) != nil)
        }

        // 生成的命令：停用是 disable 再 bootout，启用是 enable 再 bootstrap
        let dry = DryRunLaunchctl(seed: LaunchdStatus(overrides: [:], loaded: ["com.selftest.agent": 77]))
        let ctl = Launchctl(runner: dry, uid: 501)
        let off = await ctl.disable(label: "com.selftest.agent", plist: real)
        check("停用成功", off == .ok, "\(off)")
        check("停用的命令", dry.commands == [["disable", "gui/501/com.selftest.agent"], ["bootout", "gui/501/com.selftest.agent"]], "\(dry.commands)")
        let on = await ctl.enable(label: "com.selftest.agent", plist: real, load: true)
        check("启用成功", on == .ok, "\(on)")
        check("启用的命令", Array(dry.commands.dropFirst(2)) == [["enable", "gui/501/com.selftest.agent"], ["bootstrap", "gui/501", real]], "\(dry.commands)")
        let quiet = await ctl.enable(label: "com.selftest.agent", plist: real, load: false)
        check("不加载时只 enable", quiet == .ok && dry.commands.last == ["enable", "gui/501/com.selftest.agent"])
        let n = dry.commands.count
        let no = await ctl.disable(label: "com.apple.dock", plist: real)
        check("拒绝时一条命令都不跑", !no.isOK && dry.commands.count == n)
        let boot = await ctl.bootout(label: "com.selftest.agent", plist: real)
        check("bootout 记下原来加载着", boot.wasLoaded && boot.result.isOK)
        let again = await ctl.bootout(label: "com.selftest.agent", plist: real)
        check("没加载就不跑 bootout", !again.wasLoaded && again.result.isOK && dry.commands.count == n + 1)
        check("撤销时重新加载", await ctl.bootstrap(label: "com.selftest.agent", plist: real).isOK)
        // 输出认不出：一律不动
        let odd = OddLaunchctl()
        let blind = Launchctl(runner: odd, uid: 501)
        let s = await blind.status()
        check("认不出时状态是 nil", s == nil)
        let b = await blind.bootout(label: "com.selftest.agent", plist: real)
        check("认不出时不 bootout", !b.result.isOK && !odd.ran.contains("bootout"))

        // plist 的写法
        let p1 = LaunchAgentReader.parse(["Label": "a", "Program": "/x/y", "ProgramArguments": ["zz", "-a"]], plist: "p", scope: .user) { _ in .exists }
        check("Program 优先", p1.program == "/x/y" && p1.arguments == ["/x/y", "-a"])
        let p2 = LaunchAgentReader.parse(["Label": "a", "ProgramArguments": ["/bin/zsh", "-l", "/u/s.sh"]], plist: "p", scope: .user) { $0 == "/u/s.sh" ? .missing : .exists }
        check("解释器后面的脚本", p2.isScript && p2.program == "/u/s.sh" && p2.target == .missing)
        let p3 = LaunchAgentReader.parse(["Label": "a", "ProgramArguments": ["/bin/sh", "-c", "/u/s.sh"]], plist: "p", scope: .user) { _ in .exists }
        check("sh -c 不当作脚本路径", !p3.isScript && p3.program == "/bin/sh")
        let p4 = LaunchAgentReader.parse(["KeepAlive": ["SuccessfulExit": false]], plist: "p", scope: .user) { _ in .exists }
        check("KeepAlive 字典、没有 Label", p4.keepAlive && p4.runAtLoad && p4.label.isEmpty)
        check("二进制 plist", LaunchAgentReader.read(real, scope: .user)?.label == "com.selftest.agent")
        check("没插上的外接盘不算失效", LaunchAgentReader.probe("/Volumes/没有这个盘/x") == .unknown && LaunchAgentReader.probe("relative") == .unknown)
        check("程序不在", LaunchAgentReader.probe("/private/tmp/没有这个文件") == .missing)

        // 日志：先写后改、同一项只留最早的、坏文件不覆盖
        let url = URL(fileURLWithPath: ToolEnv.home + "/startup-journal-selftest.json")
        try? FileManager.default.removeItem(at: url)
        let j = StartupJournal(url: url)
        let r = StartupRecord(label: "a.b", plist: "/p/a", scope: .user, wasLoaded: true, wasDisabled: false, at: 1)
        try? await j.add(r)
        var later = r
        later.wasLoaded = false
        try? await j.add(later)
        let back = await StartupJournal(url: url).records()
        check("日志重读，保留最早的状态", back == [r])
        await j.remove(plist: "/p/a", label: "a.b")
        let empty = await StartupJournal(url: url).records()
        check("日志删除", empty.isEmpty)
        try? Data("坏的".utf8).write(to: url)
        let broken = await StartupJournal(url: url).records()
        let kept = ((try? FileManager.default.contentsOfDirectory(atPath: ToolEnv.home)) ?? []).filter { $0.contains("journal-selftest") && $0.contains("damaged") }
        check("坏日志另存、不覆盖", broken.isEmpty && kept.count == 1)
        kept.forEach { try? FileManager.default.removeItem(atPath: ToolEnv.home + "/" + $0) }

        // 无主残留的名字
        for (id, name) in [("com.oldworks.Gone", "Gone"), ("app.fernweh.desktop", "Fernweh"), ("com.tiny-fox.camera", "Camera"), ("com.acme.my-tool", "My tool")] {
            check("名字 \(id)", OrphansModel.readableName(id) == name, OrphansModel.readableName(id) ?? "nil")
        }
        func orphan(_ id: String, _ kind: String, _ bytes: Int64) -> OrphanGroup {
            let j = "{\"bundle_id\":\"\(id)\",\"bytes\":\(bytes),\"items\":[{\"path\":\"/p/\(id)\",\"kind\":\"\(kind)\",\"bytes\":\(bytes)}]}"
            return try! ToolJSON.decoder.decode(OrphanGroup.self, from: Data(j.utf8))
        }
        func agent(_ id: String, _ t: LaunchItem.Target) -> LaunchItem {
            LaunchAgentReader.parse(["Label": id, "Program": "/x"], plist: "/p/" + id, scope: .user) { _ in t }
        }
        let tidy = OrphansModel.tidy([orphan("com.a.app.updater", "launch_agent", 4), orphan("com.a.app", "support", 9), orphan("com.my.script", "launch_agent", 4),
                                      orphan("com.b", "support", 20), orphan("com.b.other", "support", 1)],
                                     agents: [agent("com.a.app.updater", .missing), agent("com.my.script", .exists)])
        check("残留归并：助手并进应用、程序还在的启动项不算、两段的 id 不并",
              tidy.map(\.bundleId) == ["com.b", "com.a.app", "com.b.other"] && tidy[1].items.count == 2 && tidy[1].bytes == 13, "\(tidy.map(\.bundleId))")
        check("签名者简称", CodeSigning.shortSigner("Developer ID Application: Foo Inc. (ABCDE12345)") == "Foo Inc.")
        FileHandle.standardError.write(Data("selftest startup done ok=\(ok) fail=\(bad)\n".utf8))
    }

    /// 输出格式完全变了的 launchctl。
    private final class OddLaunchctl: LaunchctlRunning, @unchecked Sendable {
        var isDryRun: Bool { true }
        var ran: [String] = []
        func run(_ args: [String]) -> LaunchctlOutput {
            ran.append(args.first ?? "")
            return LaunchctlOutput(status: 0, out: "{\"services\": []}", err: "")
        }
    }
}

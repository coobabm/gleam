import SwiftUI

// 开机自启的一行：应用图标、名字、label、程序、签名、行为、状态、开关；
// 拨开关时在行里展开确认气泡。

/// 自绘的玻璃开关。滑块用 .hitShort，起步最快，起步那一帧由调用方对准 click 的打点。
struct GlassSwitch: View {
    var on: Bool
    var tint: Color
    var working = false
    var locked = false

    var body: some View {
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? AnyShapeStyle(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                              : AnyShapeStyle(Color.white.opacity(0.12)))
            Capsule().strokeBorder(.white.opacity(on ? 0.45 : 0.3), lineWidth: 1)
            // 滑块下面的影子：用一圈半透明的圆代替 .shadow，十几行一起移动时省下每帧的阴影计算
            Circle().fill(.black.opacity(0.22)).frame(width: 20.5, height: 20.5).offset(y: 0.8).padding(.horizontal, 1.75)
            Circle().fill(LinearGradient(colors: [.white, .white.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                .overlay { if locked { Image(systemName: "lock.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.black.opacity(0.55)) } }
                .padding(3)
                .frame(width: 24, height: 24)
        }
        .frame(width: 42, height: 24)
        .opacity(locked ? 0.45 : working ? 0.75 : 1)
        .tappableRow()
    }
}

struct StartupRow: View {
    let entry: StartupEntry
    var asking: StartupModel.Ask?
    var focused: Bool
    var tint: Color
    var toggle: () -> Void
    var confirm: () -> Void
    var cancel: () -> Void
    var remove: () -> Void
    var reveal: (String) -> Void
    @State private var hover = false

    /// 轮到它进场之前先占多高：三行字，或者名字就是 label 时只有两行。
    static func height(_ e: StartupEntry) -> CGFloat { e.item.label.isEmpty || e.title == e.item.label ? 54 : 68 }

    var body: some View {
        let it = entry.item
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                icon.allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(entry.title).font(.rounded(13.5, .semibold)).foregroundStyle(.white)
                            .lineLimit(1).truncationMode(.middle)
                            .overlay(alignment: .center) {
                                // 停用后淡入一条删除线
                                Rectangle().fill(.white.opacity(0.8)).frame(height: 1.2)
                                    .scaleEffect(x: entry.on ? 0 : 1, anchor: .leading)
                                    .opacity(entry.on ? 0 : 1)
                            }
                            .layoutPriority(1)
                        state
                    }
                    if !it.label.isEmpty, entry.title != it.label {
                        Text(it.label).font(.rounded(11)).foregroundStyle(ToolInk.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Text(program).font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(entry.missing ? AnyShapeStyle(Color(hex: 0xFCA5A5)) : AnyShapeStyle(ToolInk.secondary))
                        .lineLimit(1).truncationMode(.middle)
                }
                .opacity(entry.on || entry.missing ? 1 : 0.62)
                .allowsHitTesting(false)
                Spacer(minLength: 10)
                chips.opacity(entry.on ? 1 : 0.62).allowsHitTesting(false)
                if entry.removable { SmallButton(title: "移走失效项…", tint: .destructive, action: remove) }
                Button(action: toggle) {
                    GlassSwitch(on: entry.on, tint: tint, working: entry.working, locked: entry.readOnly != nil)
                }
                .buttonStyle(.plain)
                .disabled(entry.readOnly != nil || entry.working)
                .help(entry.readOnly ?? (entry.on ? "停用（先问一声）" : "重新打开（先问一声）"))
                .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if let p = entry.problem, asking == nil {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ToolInk.amber)
                    Text("没改成：\(p)").foregroundStyle(.dim(0.85))
                    Spacer()
                }
                .font(.rounded(11.5)).padding(.leading, 61).padding(.trailing, 14).padding(.bottom, 10)
                .transition(.opacity)
            }
            if let a = asking { bubble(a).transition(.shift(y: -10)) }
        }
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(hover || asking != nil ? 0.09 : 0.05))
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black.opacity(0.18))
            }
            .allowsHitTesting(false)
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(focused ? .white.opacity(0.85) : asking != nil ? tint.opacity(0.5) : .white.opacity(0.08), lineWidth: focused ? 2 : 1)
            .allowsHitTesting(false))
        .contentShape(Rectangle())
        .geometryGroup()
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .contextMenu {
            Button("在访达中显示启动项文件") { reveal(it.plist) }
            if let p = it.program, !entry.missing { Button("在访达中显示程序") { reveal(p) } }
            Button("拷贝名字") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(it.label, forType: .string)
            }
        }
        .accessibilityElement(children: asking == nil ? .ignore : .contain)
        .accessibilityLabel(spoken)
        .accessibilityValue(entry.on ? "开" : "关")
        .accessibilityHint(entry.readOnly ?? "按空格切换，会先问一声")
        .accessibilityAddTraits(.isToggle)
        .accessibilityAction(.default, toggle)
        .accessibilityActions {
            if entry.removable { Button("移走失效项", action: remove) }
            Button("在访达中显示") { reveal(it.plist) }
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let p = entry.ownerPath {
            AppIconImage(path: p, side: 34).opacity(entry.on ? 1 : 0.55)
        } else {
            Image(systemName: entry.item.isScript ? "terminal.fill" : "gearshape.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint.opacity(entry.on ? 0.95 : 0.5))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.opacity(0.15)))
        }
    }

    @ViewBuilder
    private var state: some View {
        if entry.pid > 0 {
            HStack(spacing: 3) {
                BreathingGlyph(kind: .dot, color: NSColor(srgbRed: 0.29, green: 0.87, blue: 0.5, alpha: 1), side: 12, period: 2.4)
                Text("正在运行").font(.rounded(11, .medium)).foregroundStyle(Color(hex: 0x86EFAC))
            }
            .fixedSize()
        } else if entry.missing {
            Text("程序已不存在").font(.rounded(11, .medium)).foregroundStyle(Color(hex: 0xFCA5A5)).fixedSize()
        } else if !entry.on {
            Text("已停用").font(.rounded(11, .medium)).foregroundStyle(ToolInk.secondary).fixedSize()
        }
    }

    private var program: String {
        let it = entry.item
        guard let p = it.program else { return it.label.isEmpty ? "空文件，launchd 不会加载它" : "没有写要运行什么" }
        return ToolEnv.abbreviate(p)
    }

    private var chips: some View {
        HStack(spacing: 5) {
            ForEach(Self.tags(entry.item), id: \.self) { t in chip(t) }
            if let s = signature { chip(s.text, warn: s.warn) }
        }
    }

    private func chip(_ t: String, warn: Bool = false) -> some View {
        Text(t).font(.rounded(10.5, .medium)).lineLimit(1)
            .foregroundStyle(warn ? AnyShapeStyle(ToolInk.amber) : AnyShapeStyle(ToolInk.secondary))
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Capsule().fill(warn ? ToolInk.amber.opacity(0.14) : .white.opacity(0.08)))
            .fixedSize()
    }

    /// 「开机运行」「常驻」「每 N 分钟」。
    static func tags(_ it: LaunchItem) -> [String] {
        var out: [String] = []
        if it.keepAlive { out.append("常驻") } else if it.runAtLoad { out.append("登录时运行") }
        if let s = it.interval, s > 0 {
            out.append(s < 60 ? "每 \(s) 秒" : s < 3600 ? "每 \(s / 60) 分钟" : s % 86400 == 0 ? "每 \(s / 86400) 天" : "每 \(s / 3600) 小时")
        }
        if it.scheduled { out.append("定时") }
        if it.watches { out.append("文件有变化时") }
        return out
    }

    private var signature: (text: String, warn: Bool)? {
        if entry.item.isScript { return ("脚本", false) }
        switch entry.signing?.state {
        case .signed: return ("已签名" + (entry.signing?.signer.map { " · \($0)" } ?? ""), false)
        case .adhoc: return ("没有开发者签名", true)
        case .unsigned: return ("未签名", true)
        default: return nil
        }
    }

    // MARK: 确认气泡

    private func bubble(_ a: StartupModel.Ask) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(a.turnOn ? "重新打开 \(entry.item.label)？" : "停用 \(entry.item.label)？")
                    .font(.rounded(12.5, .semibold)).foregroundStyle(.white).lineLimit(2)
                Text(question(a)).font(.rounded(11.5)).foregroundStyle(ToolInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            SmallButton(title: "取消", action: cancel)
                .keyboardShortcut(.cancelAction)
            SmallButton(title: a.turnOn ? "打开" : "停用", tint: a.turnOn ? Color(hex: 0x65A30D) : Color(hex: 0xD97706), action: confirm)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.white.opacity(0.1)))
        .padding(.leading, 61).padding(.trailing, 14).padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .onAppear { Speak.say((a.turnOn ? "重新打开？" : "停用？") + question(a)) }
    }

    private func question(_ a: StartupModel.Ask) -> String {
        if a.turnOn { return entry.item.runAtLoad ? "它会在登录时自动启动，现在也会启动。" : "它会按自己的时间表运行。" }
        let mine = entry.item.scope == .everyone ? "只对你停用，不影响其他用户。" : ""
        return mine + "它不会再在登录时自动启动，正在运行的也会停下。随时可以在这里重新打开。"
    }

    /// 「Foo 更新助手，已签名 · Foo Inc.，登录时运行，正在运行」
    private var spoken: String {
        ([entry.title, signature?.text] + Self.tags(entry.item)
            + [entry.pid > 0 ? "正在运行" : entry.missing ? "程序已不存在" : nil, entry.readOnly])
            .compactMap { $0 }.joined(separator: "，")
    }
}

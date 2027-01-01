import AppKit
import SwiftUI

// 视频工程的页面：标题、放映机（光球 + 胶片，一直留在原处）、下面是总览或某个工程的明细。
// 打开一个工程时胶片换成它自己的画面，光球里的数字换成这个范围勾着的大小。

struct VideoView: View {
    @Environment(ToolsModel.self) private var tools

    var body: some View {
        VideoPage(model: tools.model(VideoModel.self) { VideoModel(tools: tools) })
    }
}

/// 右边内容区统一的左右边距。
enum VideoLayout {
    static let side: CGFloat = 30
    static let listSide: CGFloat = 22
}

private struct VideoPage: View {
    let model: VideoModel
    @State private var width: CGFloat = 880

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 上边距和别的工具页一样（ToolScaffold）。光球的粒子会飘上来：标题画在它们前面
            VideoHeader(model: model)
                .padding(.top, 46)
                .padding(.horizontal, VideoLayout.side)
                .padding(.bottom, 20)
                .slab(124)
                .zIndex(1)
            NextFrame {
                ZStack {
                    switch model.phase {
                    case .idle: VideoStart(model: model).transition(leaveFast)
                    case .failed(let why):
                        ToolEmptyState(palette: .video, title: "没能看完", detail: why, actionTitle: "重新扫描", action: { model.scan() },
                                       symbol: "exclamationmark.triangle.fill").transition(.opacity)
                    case .ready where model.library.projects.isEmpty: VideoNothing(model: model).transition(.opacity)
                    case .scanning, .ready: VideoWork(model: model).transition(fadeFast)
                    }
                }
            }
            .pane()
        }
        .pane(anchor: .top)
        .environment(\.videoWidth, width)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // 光球的粒子和光晕飘出去的部分，到侧栏边上为止
        .clipped()
        .onChange(of: model.phase) { FrameMonitor.mark("video:phase \(model.phase)") }
        // 废纸篓可能在别处清倒了、放回了：回到这一页、回到窗口、移走记录读好时都重新数一遍
        .onAppear { model.recountTrash() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.recountTrash() }
        .onChange(of: model.tools.journal.entries.count) { model.recountTrash() }
    }

    /// 整页淡入的时间越短越好：透明度变着的时候，里面的文字和画面每一帧都要重新合成。动静留给光球和胶片。
    private var fadeFast: AnyTransition { .opacity.animation(.easeOut(duration: 0.14)) }
    // 退场要快：和进来的光球叠在一起会糊
    private var leaveFast: AnyTransition { .asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.12))) }
}

// MARK: - 标题

private struct VideoHeader: View {
    let model: VideoModel
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if let p = model.project, model.phase == .ready {
                opened(p).id(model.scope).transition(move(22))
            } else {
                ToolHeader(page: .video, subtitle: ToolPage.video.subtitle, rescan: model.phase == .ready) {
                    if model.phase == .ready, !model.library.projects.isEmpty {
                        ToolStat(bytes: model.library.bytes, caption: "\(model.library.projects.count) 个工程一共占用")
                    }
                }
                .transition(move(-22))
            }
        }
        .slab(58, anchor: .leading)
    }

    private func move(_ x: CGFloat) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14)).combined(with: .offset(x: x)), removal: .opacity.animation(.easeOut(duration: 0.1)))
    }

    private func opened(_ p: VideoProject) -> some View {
        let e = model.episode
        return HStack(spacing: 14) {
            Button { model.back() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(.white.opacity(0.1)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help(e == nil ? "回到全部工程（Esc）" : "回到“\(p.name)”（Esc）")
            .accessibilityLabel(e == nil ? "回到全部工程" : "回到 \(p.name)")
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    if e != nil { Text(p.name).foregroundStyle(.dim(0.7)); Text("›").foregroundStyle(.dim(0.5)) }
                    Text(e?.name ?? p.name).foregroundStyle(.white)
                }
                .font(.rounded(24, .bold)).lineLimit(1).truncationMode(.middle)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                HStack(spacing: 7) {
                    Text(meta(p, e)).font(.rounded(12.5)).foregroundStyle(.dim(0.68)).lineLimit(1)
                    ForEach(e.map(VideoBadge.of) ?? VideoBadge.of(p)) { b in VideoBadgeView(badge: b) }
                }
            }
            Spacer(minLength: 12)
            ToolStat(bytes: e?.bytes ?? p.bytes, caption: e == nil ? "整个工程占用" : "这一期占用")
            PageTools(page: .video, rescan: true)
        }
    }

    private func meta(_ p: VideoProject, _ e: VideoEpisode?) -> String {
        var s = [String]()
        if let e {
            s.append("一期")
            if e.finished == nil { s.append("还没有成品") }
            if let a = VideoText.ago(e.lastActive) { s.append("\(a)动过") }
        } else {
            s.append(p.kindTitle)
            if !p.episodes.isEmpty { s.append("\(p.episodes.count) 期") }
            if let a = VideoText.ago(p.lastActive) { s.append("\(a)动过") }
        }
        return s.joined(separator: " · ")
    }
}

/// 工程旁边的小标签。
struct VideoBadge: Identifiable, Hashable {
    var title: String
    var symbol: String
    var help: String
    var strong = false
    var id: String { title }

    static func of(_ p: VideoProject) -> [VideoBadge] {
        var out: [VideoBadge] = []
        if p.inUse { out.append(.init(title: "正在使用", symbol: "bolt.fill", help: p.usedBy.isEmpty ? "有程序正开着里面的文件" : "\(p.usedBy.joined(separator: "、")) 正开着里面的文件", strong: true)) }
        else if p.active { out.append(.init(title: "最近动过", symbol: "clock.fill", help: "7 天内动过，里面的东西先不默认勾", strong: true)) }
        if let c = p.git?.concern { out.append(.init(title: "git", symbol: "arrow.triangle.branch", help: "源码仓库：\(c)")) }
        if p.editorFiles > 0 { out.append(.init(title: "剪辑工程", symbol: "slider.horizontal.below.rectangle", help: "里面有 \(p.editorFiles) 个剪辑软件的工程文件，只看不动")) }
        if p.denied > 0 { out.append(.init(title: "没看全", symbol: "lock.fill", help: "有 \(p.denied.formatted()) 个文件夹没有权限读")) }
        return out
    }

    static func of(_ e: VideoEpisode) -> [VideoBadge] {
        if e.inUse { return [.init(title: "正在使用", symbol: "bolt.fill", help: "有程序正开着里面的文件", strong: true)] }
        return e.active ? [.init(title: "最近动过", symbol: "clock.fill", help: "7 天内动过，里面的东西先不默认勾", strong: true)] : []
    }
}

struct VideoBadgeView: View {
    let badge: VideoBadge

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: badge.symbol).font(.system(size: 9, weight: .bold))
            Text(badge.title).font(.rounded(10.5, .semibold)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(badge.strong ? Color(hex: 0xFCD34D) : .white.opacity(0.72))
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(badge.strong ? Color(hex: 0xFCD34D).opacity(0.14) : .white.opacity(0.08)))
        .help(badge.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(badge.help)
    }
}

// MARK: - 开始、什么都没找到

private struct VideoStart: View {
    let model: VideoModel

    var body: some View {
        ToolEmptyState(palette: .video, title: model.stopped ? "停下了" : "看看拍片子剩下了什么",
                       detail: "在 Projects、影片、文稿和桌面里找 Remotion、HyperFrames 这类视频工程，挑出逐帧画面、渲染缓存和旧版本。只读，不改动任何文件；要比对画面，第一次大约十几秒。",
                       actionTitle: "开始找", action: { model.scan() }, symbol: ToolPage.video.symbol)
    }
}

private struct VideoNothing: View {
    let model: VideoModel

    var body: some View {
        let denied = model.library.denied
        VStack(spacing: 0) {
            if !denied.isEmpty { VideoDeniedCard(model: model).padding(.top, 8) }
            ToolEmptyState(palette: .video, title: denied.isEmpty ? "没有找到视频工程" : "能看的地方都没有视频工程",
                           detail: "找过 " + model.library.roots.filter { $0.state == "ok" }.map { ToolEnv.abbreviate($0.path) }.joined(separator: "、")
                               + "。工程里要有 remotion.config、hyperframes.json、分镜表.md 这类文件，或者成片加逐帧画面。",
                           actionTitle: "重新扫描", action: { model.scan() }, symbol: "film")
        }
    }
}

struct VideoDeniedCard: View {
    let model: VideoModel

    var body: some View {
        let names = model.library.denied.map { "“" + (["Documents": "文稿", "Desktop": "桌面", "Movies": "影片", "Projects": "Projects"][($0.path as NSString).lastPathComponent] ?? ($0.path as NSString).lastPathComponent) + "”" }.joined()
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill").font(.system(size: 20)).foregroundStyle(Palette.video.glow).accessibilityHidden(true)
            Text("没有权限读\(names)，那里面的工程没有算进来。移走整个工程之前，也没法确认那里有没有用到它。")
                .font(.rounded(12)).foregroundStyle(.dim(0.75)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("打开系统设置") { if !TestMode.skips("open settings") { model.tools.openFullDiskAccessSettings() } }.buttonStyle(GhostButtonStyle())
            Button("重新扫描") { model.scan() }.buttonStyle(GhostButtonStyle())
        }
        .padding(14)
        .glassPanel(cornerRadius: 14)
        .frame(maxWidth: 680)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - 放映机和下面的内容

private struct VideoWork: View {
    let model: VideoModel
    private var opened: Bool { model.place != nil }
    /// 打开工程时总览留在原处、只是藏起来：退回来不用从头建一屏的行。
    /// 可是藏着的也要跟着每一帧走一遍，滚几百项的长列表时每秒会少几帧：看到长列表就先拆掉，退回来再一行一行建。
    @State private var kept = true
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VideoProjector(model: model)
                .slab(VideoProjector.height, anchor: .top)
                .padding(.bottom, 12)
            if model.phase == .ready { VideoNotices(model: model) }
            ZStack(alignment: .top) {
                if model.phase == .scanning {
                    VideoScanning(model: model).transition(.opacity.animation(.easeOut(duration: 0.12)))
                } else {
                    if !opened || kept {
                        NextFrame { VideoOverview(model: model, live: !opened) }
                            .opacity(opened ? 0 : 1)
                            .offset(x: opened && !reduceMotion ? -26 : 0)
                            .animation(.easeOut(duration: opened ? 0.12 : 0.14), value: opened)
                            .allowsHitTesting(!opened)
                            .accessibilityHidden(opened)
                            .transition(.opacity.animation(.easeOut(duration: 0.14)))
                    }
                    if let place = model.place {
                        NextFrame { VideoDetail(model: model, place: place) }.id(model.scope).transition(move(26))
                    }
                }
            }
            .pane(anchor: .top)
        }
        .onChange(of: model.place.map { $0.length > 40 }) { _, long in
            if long == nil { kept = true } else if long == true { kept = false }
        }
    }

    private func move(_ x: CGFloat) -> AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14)).combined(with: .offset(x: x)), removal: .opacity.animation(.easeOut(duration: 0.12)))
    }
}

/// 光球、光束、胶片，和它们下面的一行：勾了多少、移到废纸篓。
private struct VideoProjector: View {
    let model: VideoModel
    @Environment(MotionClock.self) private var clock
    @Environment(\.reduceMotion) private var reduceMotion
    private static let orb: CGFloat = 112
    static let height: CGFloat = 144

    var body: some View {
        let t = model.current
        ZStack(alignment: .topLeading) {
            ZStack {
                Beam().fill(LinearGradient(stops: [.init(color: Palette.video.glow.opacity(0.55), location: 0), .init(color: Palette.video.accent.opacity(0.16), location: 0.3),
                                                   .init(color: .clear, location: 0.8)], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 122)
                    .allowsHitTesting(false)
                FilmReel(model: model.reel, still: reduceMotion)
                    .frame(height: FilmReelView.height)
            }
            .padding(.leading, VideoLayout.side + Self.orb * 0.62)
            .padding(.top, -6)
            OrbProgress(palette: .video, progress: model.progress.fraction, running: model.phase == .scanning, size: Self.orb,
                        burst: model.burst, gulp: model.gulp) { inside(t) }
                .frame(width: Self.orb, height: Self.orb)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(t))
                .padding(.leading, VideoLayout.side - 4)
            ProjectorBar(model: model)
                // 按钮的宽度跟着数字变：要是做成动画，它的光晕每一帧都得重新模糊一遍，掉到 50 帧
                .transaction { $0.animation = nil }
                .padding(.leading, VideoLayout.side + Self.orb + 16)
                .padding(.trailing, VideoLayout.side)
                // 离胶片的齿孔远一点
                .padding(.top, 102)
        }
        .frame(height: Self.height, alignment: .top)
        // 抽片：平时每 3 秒一格，扫描时快一些。看不见、减少动态效果时不抽
        .task(id: running) {
            guard running else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(model.phase == .scanning ? 0.85 : 3))
                if !Task.isCancelled { model.reel.advance() }
            }
        }
    }

    private func spoken(_ t: VideoModel.Tally) -> String {
        let p = model.progress
        if model.phase == .scanning { return p.total > 0 ? "正在扫描，看完 \(p.done) 个，共 \(p.total) 个" : "正在扫描" }
        return t.count > 0 ? "已勾选的能腾出 \(Bytes.format(t.freed))" : "还没有勾选"
    }

    private var running: Bool { clock.visible && !reduceMotion && !clock.lowPower && MotionClock.frozenTime == nil }

    @ViewBuilder
    private func inside(_ t: VideoModel.Tally) -> some View {
        if model.phase == .scanning {
            let p = model.progress
            VStack(spacing: 0) {
                Text(p.total > 0 ? "\(p.done)" : "…").font(.rounded(30, .bold)).monospacedDigit().foregroundStyle(.white)
                    .contentTransition(.numericText()).gpuText()
                if p.total > 0 { Text("/ \(p.total)").font(.rounded(12, .semibold)).foregroundStyle(.dim(0.72)) }
            }
            .animation(.hitShort, value: p.done)
        } else if t.count == 0 {
            Text("还没勾").font(.rounded(15, .semibold)).foregroundStyle(.dim(0.8))
        } else {
            BytesText(bytes: Double(t.freed), size: 25, unitScale: 0.5)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                .gpuText()
                .animation(.hit, value: t.freed)
        }
    }
}

/// 从镜头打到胶片上的光。
private struct Beam: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX - 20, y: r.midY - 18))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX - 20, y: r.midY + 18))
            p.closeSubpath()
        }
    }
}

/// 放得下就写全，放不下写短的。
private struct Shorter: View {
    var full: String
    var short: String
    init(_ full: String, _ short: String) { self.full = full; self.short = short }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(full).lineLimit(1).fixedSize()
            Text(short).lineLimit(1).fixedSize()
            Text(short).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(full)
        .accessibilityAddTraits(.isStaticText)
        .help(full)
    }
}

private struct ProjectorBar: View {
    let model: VideoModel

    var body: some View {
        HStack(spacing: 12) {
            if model.phase == .scanning {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.rounded(13.5, .semibold)).foregroundStyle(.white)
                    Text(detail).font(.rounded(11.5)).foregroundStyle(.dim(0.68)).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button("停止") { model.stop() }.buttonStyle(GhostButtonStyle()).keyboardShortcut(.cancelAction)
            } else {
                let t = model.current
                VStack(alignment: .leading, spacing: 2) {
                    if let c = model.reel.hover {
                        Text((model.scope == nil && c.episode != nil ? (c.project as NSString).lastPathComponent + " · " : "") + c.title).font(.rounded(13.5, .semibold)).foregroundStyle(.white).lineLimit(1).truncationMode(.middle)
                        Text("\(c.group.title) · \(Bytes.format(c.bytes)) · 点一下去看").font(.rounded(11.5)).foregroundStyle(.dim(0.68)).lineLimit(1)
                    } else {
                        // 只看某一组时，这里的数还是全部勾着的：不说清楚，就会以为只移眼前这一组
                        // 窗口窄、按钮又多时放不下整句，换成短的，不留半截字
                        Shorter(t.count == 0 ? "勾上要移走的，再移到废纸篓" : model.elsewhere > 0 ? "一共勾了 \(t.count.formatted()) 项，其中 \(model.elsewhere.formatted()) 项在别的组里" : "已勾 \(t.count.formatted()) 项，清倒废纸篓后能腾出这么多",
                                t.count == 0 ? "还没有勾" : model.elsewhere > 0 ? "已勾 \(t.count.formatted()) 项，别的组 \(model.elsewhere.formatted()) 项" : "已勾 \(t.count.formatted()) 项")
                            .font(.rounded(13.5, .semibold)).foregroundStyle(.white)
                        // 底部的提示条正说着同一件事时，先不重复
                        if model.trash.bytes > 0 || model.trash.unreadable, model.tools.undo.toast?.kind != .undo {
                            TrashLine(model: model)
                        } else {
                            let s = second(t)
                            Shorter(s, s.split(separator: "，").first.map(String.init) ?? s).font(.rounded(11.5)).foregroundStyle(.dim(0.68))
                        }
                    }
                }
                Spacer(minLength: 8)
                let f = model.scope == nil ? model.filter : nil
                let part = f.map { model.tallies[VideoModel.key("", group: $0)] ?? VideoModel.Tally() } ?? t
                if part.ableOn < part.able {
                    Button("全选") { model.pickAll() }.buttonStyle(GhostButtonStyle())
                        .onCommandKey("a") { model.pickAll() }
                        .help("\(f.map { "把“\($0.title)”" } ?? "把能清理的")都勾上（⌘A）。要你看过再定的视频和素材不会跟着勾")
                        .transition(.opacity)
                }
                if t.count > 0 {
                    Button("全不勾") { model.clearPicks(model.scopeItems) }.buttonStyle(GhostButtonStyle())
                        .transition(.opacity)
                }
                Button {
                    Task { await model.movePicked() }
                } label: {
                    Label(t.count > 0 ? "移到废纸篓 \(Bytes.format(t.freed))…" : "移到废纸篓…", systemImage: "trash.fill").monospacedDigit()
                }
                .buttonStyle(GlowButtonStyle(tint: Palette.video.glow, large: false))
                .disabled(t.count == 0 || model.tools.trash.busy)
                .onDeleteKey(.command, enabled: t.count > 0 && !model.tools.trash.busy) { Task { await model.movePicked() } }
                .help("先核对一遍，再列出全部项给你确认（⌘⌫）")
            }
        }
        .frame(height: 40)
    }

    private var headline: String {
        let p = model.progress
        if p.total == 0 { return "正在找视频工程…" }
        if p.matching { return "都看完了，正在各个工程之间互相核对…" }
        guard let n = p.left.first else { return "正在看里面的画面，找出能清理的…" }
        return p.left.count == 1 ? "还在看“\(n)”，工程大，要多几秒" : "还在看“\(n)”等 \(p.left.count) 个"
    }

    private var detail: String {
        let p = model.progress
        if p.total == 0 { return "只读，不改动任何文件" }
        if p.matching { return "看看哪些文件被别的片子用着、内容是不是一样" }
        if let f = p.film { return "已看完 \(p.done) / \(p.total) 个 · 正在比对 \(f)" }
        var s = "已看完 \(p.done) / \(p.total) 个"
        if p.bytes > 0 { s += "，共 \(Bytes.format(p.bytes))" }
        if let c = p.current, !c.isEmpty { s += " · \(c)" }
        return s
    }

    private func second(_ t: VideoModel.Tally) -> String {
        let shares = model.scopeShares
        let all = shares.reduce(0) { $0 + $1.bytes }
        if all == 0 { return shares.isEmpty ? "这里没有能清理的" : "这些文件和别处共用磁盘空间，移走也腾不出多少" }
        var s = model.scope == nil ? "全部能清理的有 \(Bytes.format(all))" : "这里能清理的有 \(Bytes.format(all))"
        if t.freed < all { s += "，没勾的都写着原因" }
        if let o = VideoText.occupied(t.occupied, freed: t.freed) { s += " · 勾着的\(o)" }
        return s
    }
}

extension VideoModel {
    /// 现在这个范围里的全部项和各组合计。
    var scopeItems: [VideoItem] { project?.items(in: scope?.episode) ?? library.projects.flatMap(\.items) }
    var scopeShares: [VideoShare] { episode?.shares ?? project?.shares ?? library.shares }
}

// MARK: - 提醒：没权限、没扫完、废纸篓

private struct VideoNotices: View {
    let model: VideoModel

    var body: some View {
        VStack(spacing: 8) {
            if model.scope == nil, !model.library.denied.isEmpty { VideoDeniedCard(model: model) }
            if model.stopped {
                HStack(spacing: 10) {
                    Label("刚才的扫描停下了，下面是上一次的结果。", systemImage: "pause.circle.fill")
                        .font(.rounded(12)).foregroundStyle(.dim(0.72))
                    Button("重新扫描") { model.scan() }.buttonStyle(QuietButtonStyle())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, VideoLayout.side)
        .padding(.bottom, model.stopped || (model.scope == nil && !model.library.denied.isEmpty) ? 10 : 0)
    }
}

/// 移走以后一直留着的一句实话。放在原来那行说明的位置上：另开一条会把整个列表往下推，移走那一下就掉帧。
private struct TrashLine: View {
    let model: VideoModel

    var body: some View {
        // 旁边的按钮宽的时候先收起「移走记录」（标题区右上角也有），再换一句短的：数字不能被截掉
        ViewThatFits(in: .horizontal) {
            line(history: true)
            line()
            line(short: true)
        }
        .padding(.leading, 8).padding(.trailing, 3)
        .frame(height: 22)
        .background(Capsule().fill(Palette.video.glow.opacity(0.2)))
        .padding(.leading, -8)
        // 占的高度和原来那行小字一样：不然上面的标题会被顶到胶片的齿孔上
        .padding(.vertical, -4)
        .accessibilityElement(children: .contain)
    }

    private func line(history: Bool = false, short: Bool = false) -> some View {
        let t = model.trash
        return HStack(spacing: 7) {
            Image(systemName: "trash.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.video.accent).accessibilityHidden(true)
            Text(t.text(short: short))
                .font(.rounded(11.5, .medium)).foregroundStyle(.dim(0.9))
                .lineLimit(1)
                .accessibilityLabel(t.text())
            if t.bytes > 0 {
                link("去清倒") { model.goEmptyTrash() }
                    .help("到“智能清理 › 废纸篓”。刚移走的 7 天内默认不勾，要自己勾上")
            }
            if history {
                link("移走记录") { model.tools.showHistory = true }
                    .help("想放回来，随时可以在这里一批一批放回")
            }
        }
    }

    private func link(_ title: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title).font(.rounded(11, .semibold)).foregroundStyle(.white).lineLimit(1).fixedSize()
                .padding(.horizontal, 7).frame(height: 16)
                .background(Capsule().fill(.white.opacity(0.17)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 正在扫描

/// 看完一个，名字就落下来一个。最后剩下的几个也写出来，转着圈：大工程要多看几秒，不然像是卡住了。
private struct VideoScanning: View {
    let model: VideoModel
    @State private var names: [String] = []
    @Environment(\.reduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            FlowRow(spacing: 8, lineSpacing: 8) {
                ForEach(Array(names.enumerated()), id: \.offset) { _, n in
                    chip(n) { Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(Palette.video.glow) }
                        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: -26)).combined(with: .scale(scale: 0.8)), removal: .identity))
                }
                ForEach(Array(model.progress.left.enumerated()), id: \.offset) { _, n in
                    chip(n, waiting: true) { Image(systemName: "ellipsis").font(.system(size: 9, weight: .heavy)).foregroundStyle(.dim(0.7)) }
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, VideoLayout.side)
            .padding(.top, 14)
        }
        .scrollIndicators(.hidden)
        .onChange(of: model.progress.done) {
            guard let n = model.progress.current, !n.isEmpty else { return }
            withAnimation(.hit) { names.append(n) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已看完 \(model.progress.done) 个工程，共 \(model.progress.total) 个" + (model.progress.left.first.map { "，还在看 \($0)" } ?? ""))
    }

    private func chip(_ n: String, waiting: Bool = false, @ViewBuilder _ mark: () -> some View) -> some View {
        HStack(spacing: 6) {
            mark()
            Text(n).font(.rounded(12.5, .medium)).foregroundStyle(.dim(waiting ? 0.72 : 0.9)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Capsule().fill(.white.opacity(waiting ? 0.03 : 0.08)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: waiting ? [3, 3] : [])))
    }
}

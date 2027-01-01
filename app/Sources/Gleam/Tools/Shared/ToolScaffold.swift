import SwiftUI

// 工具页的骨架：
// 顶部是和 CategoryDetailView.header 同一种样式的标题区（IconBadge、标题、一句话说明、右侧大数字），
// 中间是内容，外加三种通用状态：空状态、权限卡片、进度。底部给移走篮和撤销提示留出 bottomInset。

struct ToolScaffold<Trailing: View, Content: View>: View {
    let page: ToolPage
    var subtitle: String?
    /// 标题区右边放不放「重新扫描」：有结果了才放。
    var rescan: Bool
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    /// 底部浮层（提示条 + 移走篮）大约要占的高度：列表在最后留这么多空白，最后一行不会被盖住。
    static var bottomInset: CGFloat { 96 }

    init(page: ToolPage, subtitle: String? = nil, rescan: Bool = false, @ViewBuilder trailing: @escaping () -> Trailing,
         @ViewBuilder content: @escaping () -> Content) {
        self.page = page
        self.subtitle = subtitle
        self.rescan = rescan
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ToolHeader(page: page, subtitle: subtitle ?? page.subtitle, rescan: rescan, trailing: trailing)
                .padding(.top, 46)
                .padding(.horizontal, 30)
                .padding(.bottom, 18)
            NextFrame { content() }
                .pane()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension ToolScaffold where Trailing == EmptyView {
    init(page: ToolPage, subtitle: String? = nil, rescan: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.init(page: page, subtitle: subtitle, rescan: rescan, trailing: { EmptyView() }, content: content)
    }
}

/// 标题区。最右边总是「重新扫描」（有结果时）和「移走记录」，每一页都在同一个地方。
struct ToolHeader<Trailing: View>: View {
    let page: ToolPage
    var subtitle: String
    var rescan = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            IconBadge(symbol: page.symbol, tint: page.tint, size: 58)
            VStack(alignment: .leading, spacing: 5) {
                Text(page.title).font(.rounded(26, .bold)).foregroundStyle(.white)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(.rounded(13)).foregroundStyle(.onAurora).lineLimit(1)
            }
            Spacer(minLength: 0)
            trailing()
            PageTools(page: page, rescan: rescan)
        }
    }
}

/// 标题区右边的大数字（滚动的 BytesText 加一行小字）。
struct ToolStat: View {
    var bytes: Int64
    var caption: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            BytesText(bytes: Double(bytes), size: 30)
                .foregroundStyle(.white)
                .gpuText()
                .animation(.hit, value: bytes)
            Text(caption).font(.rounded(11.5)).foregroundStyle(.onAurora)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(caption) \(Bytes.format(bytes))")
        .accessibilityAddTraits(.isStaticText)
    }
}

/// 空状态：一颗静止的小光球、一句话、一个主按钮（回车也能触发），有时还有一个次要的。
struct ToolEmptyState: View {
    var palette: Palette
    var title: String
    var detail: String?
    var actionTitle: String?
    var action: (() -> Void)?
    /// 第二个按钮（次要的做法）。
    var secondTitle: String?
    var second: (() -> Void)?
    var symbol: String?

    var body: some View {
        VStack(spacing: 18) {
            OrbProgress(palette: palette, progress: nil, running: false, size: 120) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.dim(0.9))
                }
            }
            VStack(spacing: 6) {
                Text(title).font(.rounded(19, .semibold)).foregroundStyle(.white)
                if let detail {
                    Text(detail).font(.rounded(13)).foregroundStyle(.onAurora)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            }
            HStack(spacing: 12) {
                if let secondTitle, let second { Button(secondTitle, action: second).buttonStyle(GhostButtonStyle()) }
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(GlowButtonStyle(tint: palette.glow, large: false))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, ToolScaffold<EmptyView, EmptyView>.bottomInset / 2)
    }
}

/// 进度状态：转着的光球（有确定进度时带进度弧）、阶段文字、当前路径、停止按钮（Esc）。
struct ToolProgressState: View {
    var palette: Palette
    /// nil 表示不确定进度（只有彗星弧在转）。
    var progress: Double?
    var title: String
    var detail: String?
    var bytes: Int64?
    var onStop: (() -> Void)?

    var body: some View {
        // 扫描时粒子会飞到光球外面一圈：文字离远一点，并且画在粒子上面
        VStack(spacing: 34) {
            OrbProgress(palette: palette, progress: progress, running: true, size: 150) {
                if let bytes {
                    BytesText(bytes: Double(bytes), size: 26)
                        .foregroundStyle(.white)
                        .gpuText()
                        .animation(.linear(duration: 0.1), value: bytes)
                } else if let progress {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.rounded(26, .bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .gpuText()
                }
            }
            VStack(spacing: 6) {
                Text(title).font(.rounded(16, .semibold)).foregroundStyle(.white)
                if let detail {
                    Text(detail).font(.rounded(11.5)).foregroundStyle(.onAurora)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 460)
                }
            }
            .zIndex(1)
            if let onStop {
                Button("停止", action: onStop)
                    .buttonStyle(GhostButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .padding(.top, -14)
                    .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title + (progress.map { "，\(Int($0 * 100))%" } ?? ""))
    }
}

/// 权限卡片：没有完全磁盘访问权限时，放在范围菜单下方。
struct ToolPermissionCard: View {
    var tint: Color
    var text = "想看全，建议先开启完全磁盘访问权限。系统会依次询问桌面、文稿、下载和 iCloud 云盘。"
    var onOpenSettings: () -> Void
    var onContinue: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill").font(.system(size: 20)).foregroundStyle(tint)
            Text(text).font(.rounded(12)).foregroundStyle(.dim(0.75))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("打开系统设置", action: onOpenSettings).buttonStyle(GhostButtonStyle())
            if let onContinue {
                Button("先扫能读到的", action: onContinue).buttonStyle(GhostButtonStyle())
            }
        }
        .padding(14)
        .glassPanel(cornerRadius: 14)
        .frame(maxWidth: 620)
    }
}

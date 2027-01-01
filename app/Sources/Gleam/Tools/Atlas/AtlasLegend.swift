import SwiftUI

// 地图下面的一条图例：地图的合计加上地图以外的部分，正好等于整个磁盘。

struct AtlasLegend: View {
    let model: AtlasModel
    @Environment(CleanerModel.self) private var cleaner

    var body: some View {
        let store = model.tools.index
        // 和侧栏用同一个「可用」（含系统随时能腾出来的部分）：同一屏上不能有两个数
        let total = cleaner.disk.total, free = cleaner.disk.available
        // 克隆按 du 的口径重复计算，扫到的可能比已用的还多一点
        // 移到废纸篓的还在家目录里、还占着地方：合计不变，另外写明有多少清倒了才腾得出来
        let scanned = store.rootBytes, trash = min(store.trashBytes, scanned)
        let outside = max(0, total - free - scanned)
        let whole = Double(max(1, scanned + outside + free))
        VStack(spacing: 7) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    Capsule().fill(LinearGradient(colors: [Color(hex: 0x2DD4BF), Color(hex: 0x38BDF8), Color(hex: 0xC084FC)],
                                                  startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, (geo.size.width - 4) * Double(scanned) / whole))
                        .overlay(alignment: .trailing) {
                            if trash > 0 { Rectangle().fill(.black.opacity(0.45)).frame(width: max(2, (geo.size.width - 4) * Double(trash) / whole)) }
                        }
                        .clipShape(Capsule())
                    Capsule().fill(.white.opacity(0.30)).frame(width: max(4, (geo.size.width - 4) * Double(outside) / whole))
                    Capsule().fill(.white.opacity(0.10))
                }
            }
            .frame(height: 4)
            // 这一条说的是整个磁盘，下面写着哪段是什么；换成类型、新旧时没有这几个字，就收起来
            .opacity(model.mode == .place ? 1 : 0)
            ZStack {
                switch model.mode {
                case .place:
                    let row = { (note: Bool, rest: Bool) in
                        HStack(spacing: 14) {
                            item(AnyShapeStyle(Color(hex: 0x38BDF8)), store.partial ? "扫到" : "已扫描", scanned)
                            if trash > 0 { bin(trash, note: note).transition(.opacity) }
                            if rest { item(AnyShapeStyle(.white.opacity(0.5)), store.partial ? "没扫到的" : others(store.scope), outside) }
                            item(AnyShapeStyle(.white.opacity(0.18)), "可用", free)
                        }
                    }
                    // 窗口窄时先省掉「清倒后腾出」，再省掉扫描范围以外的，留住「可用」；数字不能被截断
                    ViewThatFits(in: .horizontal) {
                        row(true, true)
                        row(false, true)
                        row(false, false)
                    }
                    .help("按实际占用的磁盘块计算，硬链接只算一次。APFS 克隆会重复计算，所以合计可能比磁盘已用的略多。")
                case .kind:
                    HStack(spacing: 12) {
                        ForEach(kinds, id: \.self) { k in
                            key(AtlasColors.color(AtlasColors.base(kind: k)), k.title)
                        }
                    }
                case .age:
                    HStack(spacing: 8) {
                        Text("一周内")
                        Capsule()
                            .fill(LinearGradient(colors: AtlasColors.ages.map { AtlasColors.color($0) }, startPoint: .leading, endPoint: .trailing))
                            .frame(width: 190, height: 6)
                        Text("三年以上")
                    }
                    .font(.rounded(11.5, .medium))
                    .foregroundStyle(.onAurora)
                    .help("按最近一次改动的时间着色")
                }
            }
            .transition(.opacity)
            .animation(.hitShort, value: model.mode)
        }
        .frame(maxWidth: trash > 0 ? 640 : 480)
        .accessibilityElement(children: .combine)
    }

    /// 这张图上真的出现了的类型，占得多的在前，最多七种。
    private var kinds: [TypeClass] {
        _ = model.layoutVersion
        guard let page = model.page else { return [] }
        var sum: [UInt8: Float] = [:]
        for i in 0..<page.layout.count {
            let r = Int(page.layout.row[i])
            let leaf = page.slice.raw.nodeKind(r) == .dir ? page.slice.raw.domType[r] : page.slice.raw.typeClass[r]
            sum[leaf, default: 0] += page.layout.end[i] - page.layout.start[i]
        }
        return sum.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(7).compactMap { TypeClass(rawValue: $0.key) }
    }

    /// 「已扫描」里面有多少在废纸篓里。
    private func bin(_ bytes: Int64, note: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "trash.fill").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            Text("其中废纸篓 \(Bytes.format(bytes))" + (note ? "，清倒后腾出" : "")).monospacedDigit()
        }
        .font(.rounded(11.5, .medium))
        .foregroundStyle(.onAurora)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("其中废纸篓 \(Bytes.format(bytes))，清倒后腾出")
        .help("移到废纸篓的东西还占着地方，清倒之后才腾得出来")
    }

    private func key(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(color).frame(width: 9, height: 9)
            Text(title).foregroundStyle(.onAurora)
        }
        .font(.rounded(11.5, .medium))
        .fixedSize()
    }

    private func others(_ s: IndexScope) -> String {
        switch s {
        case .home: return "个人文件夹以外"
        case .disk: return "系统、快照与未授权"
        case .folder: return "这个文件夹以外"
        }
    }

    private func item(_ dot: AnyShapeStyle, _ title: String, _ bytes: Int64) -> some View {
        HStack(spacing: 5) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(title).foregroundStyle(.onAurora)
            Text(Bytes.format(bytes)).foregroundStyle(.dim(0.92)).monospacedDigit()
        }
        .font(.rounded(11.5, .medium))
        .fixedSize()
    }
}

import Foundation

/// 总览、卡片和明细页上那几句“多少项、多大”。单独放一处，是为了各处说的是同一批东西、同一个数，也好写测试。
///
/// 三条规矩：
/// - 标题“找到多少”只算垃圾。勾了 AI 模型时，垃圾和模型分开说，不然“找到 3 MB”下面会写着“约腾出 110 MB”；
/// - 个数和旁边的大小说的必须是同一批：只能看的要么两边都算，要么两边都不算；
/// - 和别的文件共用空间、实际腾不出来的，不写“约腾出 0 B”。
extension CleanerModel {
    /// 勾上的能腾出多少。
    private static func estimate(_ bytes: Int64) -> String {
        bytes == 0 ? "几乎腾不出空间" : "约腾出 \(Bytes.format(bytes))"
    }

    /// 勾上的垃圾有几项、约腾出多少；没勾时是 nil。
    private var pickedJunk: (count: Int, estimate: String)? {
        let count = junk.reduce(0) { $0 + $1.selectedCount }
        return count > 0 ? (count, Self.estimate(junk.reduce(crossSelected) { $0 + $1.selectedReclaimable })) : nil
    }

    /// 挑了的模型：“3 个 AI 模型，约腾出 145 MB”；没挑时是 nil。
    private var pickedModels: String? {
        guard let models, models.selectedCount > 0 else { return nil }
        let noun = Catalog.noun(for: models.items.filter(\.selected))
        return "\(models.selectedCount) 个\(Catalog.spaced(noun))，\(Self.estimate(models.selectedReclaimable))"
    }

    /// 勾了什么，一句话说完，不带句号。什么都没勾时也有话说。
    private var pickedText: String {
        switch (pickedJunk, pickedModels) {
        case let (j?, nil): "已勾选 \(j.count.formatted()) 项，\(j.estimate)"
        case let (j?, m?): "已勾选 \(j.count.formatted()) 项垃圾，\(j.estimate)；另外挑了 \(m)"
        case let (nil, m?): "没有勾选垃圾，挑了 \(m)"
        case (nil, nil): "还没有勾选要清理的内容"
        }
    }

    /// 结果页标题下面那句。
    var resultsSubtitle: String {
        if cleanStopped { return stoppedCleanSubtitle }
        if scanStopped { return stoppedScanSubtitle }
        let also = pickedModels.map { "另外挑了 \($0)。" } ?? ""
        if foundCount == 0 {
            // 废纸篓根本没读到时，不能说“没有找到”
            return (trashDenied ? "废纸篓需要“完全磁盘访问权限”才能检查。" : "没有找到可清理的内容。") + also
        }
        return pickedText + "。" + (also.isEmpty ? "点卡片查看明细，调整要清理的内容。" : "")
    }

    /// 没能删除的已经取消勾选（见 finishStoppedClean），两句话说的不会是同一项。
    private var stoppedCleanSubtitle: String {
        var left: [String] = []
        if let j = pickedJunk { left.append("还有 \(j.count.formatted()) 项\(pickedModels == nil ? "" : "垃圾")没删，\(j.estimate)") }
        if let m = pickedModels { left.append("还有挑好的 \(m)") }
        let s = left.isEmpty ? "" : left.joined(separator: "；") + (left.count > 1 ? "。" : "，") + "可以再点“清理”接着删。"
        // 没能删除的几项就列在下面，这里不再数一遍
        return s.isEmpty ? "现在没有勾选要清理的内容。" : s
    }

    private var stoppedScanSubtitle: String {
        let checked = "只检查了 \(junk.count)/\(Catalog.order.count) 类"
        let also = pickedModels.map { "另外挑了 \($0)。" } ?? ""
        guard foundCount > 0 else { return checked + "，没有找到可清理的内容。" + also }
        return checked + "，找到 \(foundText)。" + pickedText + "。"
    }

    /// 明细页上，这一类没有结果时说什么。结果页和完成页也会走到这里：扫描中途停下或出错时，后面的分类没有检查，
    /// 这两页的光球点了没反应，要告诉用户去按哪个按钮。
    func uncheckedText(_ id: String) -> String {
        // 模型是扫完垃圾之后接着列的，进来得快时可能还没列完
        if id == Catalog.models, listingModels { return "正在查找…" }
        let again = "回到“智能清理”点“重新扫描”"
        switch phase {
        case .scanning: return "正在扫描…"
        case .idle: return "还没有扫描。回到“智能清理”点一下光球。"
        // 垃圾都查完了，只有模型没列完：不能说整个扫描没完成
        case _ where id == Catalog.models && modelsCut: return "模型还没列完就停了，\(again)就能看到。"
        case .results, .cleaning, .done: return "上次扫描没有完成，这一类还没有检查。\(again)。"
        }
    }

    /// 完成页标题下面那句。
    /// 只报一个“释放了多少”（标题里引擎算的那个）。“比清理前多出”的磁盘可用空间差值会被可清除空间、
    /// APFS 快照和别的程序影响，常常和释放的大小对不上，看起来像在说谎，所以不显示。
    var doneSubtitle: String {
        // 要解释共用空间时别的都不说，免得折成两行：可用空间在下面的卡片里，没能删除的几项在卡片下面的列表里
        if let note = sharedSpaceNote { return note }
        return "现在可用 \(Bytes.format(disk.available))。"
    }
}

extension CategoryState {
    /// 只能看的有几项、占多大。
    var lockedCount: Int { items.count - sums.selectable }
    var lockedBytes: Int64 { sums.bytes - sums.selectableBytes }

    /// 只有能看的，没有能挑的（比如只用 Ollama 的人）。
    var allLocked: Bool { sums.selectable == 0 && !items.isEmpty }

    /// “AI 模型”卡片上一个都没挑时写的：全部几个、一共占多大，和明细页各行加起来一样。
    var occupiedText: String { "\(items.count) 个，占用 \(Bytes.format(sums.bytes))" }

    /// 卡片右下角。
    var countText: String {
        isModels ? "已选 \(selectedCount) / \(sums.selectable) 个" : "共 \(Bytes.format(reclaimable)) · \(sums.selectable.formatted()) 项"
    }

    /// 明细页列表上面右边那行。只能看的另外说。模型那一页几个数加起来就是侧栏、卡片和页面右上角的“一共占用”。
    var tallyText: String {
        let unit = isModels ? "个" : "项"
        var parts: [String]
        if allLocked {
            parts = ["\(items.count) \(unit)"]
        } else if isModels {
            parts = [(selectedCount > 0 ? "已选 \(selectedCount) / " : "能删的 ") + "\(sums.selectable) 个，占 \(Bytes.format(sums.selectableBytes))"]
        } else {
            parts = ["\(selectedCount.formatted()) / \(sums.selectable.formatted()) 项"]
        }
        if !allLocked, lockedCount > 0 { parts.append("只能看的 \(lockedCount) \(unit)，占 \(Bytes.format(lockedBytes))") }
        return (parts + ["按占用空间排序"]).joined(separator: " · ")
    }

    /// 明细页右上角大数字下面那行，和侧栏、卡片说的是同一个数。
    var headerCaption: String {
        guard isModels else { return allLocked ? "占用空间" : "已选 / 共 \(Bytes.format(reclaimable))" }
        return selectedCount == 0 ? "一共占用" : "已选能腾出 / 一共占用 \(Bytes.format(totalBytes))"
    }
    var headerBytes: Int64 { allLocked || (isModels && selectedCount == 0) ? totalBytes : selectedReclaimable }

    /// 有的内容和别的文件共用空间时，整页只解释这一次；每一行只写数字。
    var sharedNote: String? {
        guard sharesSpace else { return nil }
        guard isModels else { return "有的内容和别的文件共用空间，删了腾不出那么多，合计按实际能腾出的算" }
        return "能删的里面有 \(Bytes.format(sums.selectableBytes - sums.reclaimable)) 和别的文件共用空间，删了腾不出来"
    }

    /// 清理过、现在一项都不剩时，明细页中间那句。
    var cleanedText: String? {
        guard items.isEmpty, cleaned.count > 0 else { return nil }
        return "刚清理了 \(cleaned.count.formatted()) \(isModels ? "个" : "项")" + (cleaned.bytes > 0 ? "，腾出 \(Bytes.format(cleaned.bytes))" : "")
    }

    /// 还没有东西可以“全部不选”时，工具栏左边写的：该怎么挑，或者为什么不能挑。
    var pickHint: String {
        if allLocked {
            return items.allSatisfy { $0.group == "ollama" } ? "这些模型由 Ollama 管理，只能查看" : "现在都只能查看，原因写在每一行里"
        }
        return "这些缓存里有下载来的 AI 模型，要清理的自己点一下"
    }

    /// 勾上的几个模型之间共用、会跟着一起删掉的有多大。
    var sharedWithin: Int64 {
        let picked = Set(items.lazy.filter(\.selected).map(\.path))
        return together.reduce(0) { $0 + ($1.paths.isSubset(of: picked) ? $1.bytes : 0) }
    }

    /// 勾上的模型还和没勾的、不能删的模型共用着内容：那部分会留下，不算在能腾出的里面。
    var keepsShared: Bool {
        let picked = Set(items.lazy.filter(\.selected).map(\.path))
        let gone = together.filter { $0.bytes > 0 && $0.paths.isSubset(of: picked) }
        return items.contains { i in
            i.selected && i.sharedBytes > gone.reduce(0) { $0 + ($1.paths.contains(i.path) ? $1.bytes : 0) }
        }
    }

    /// 旁白读卡片时的内容，和卡片上写的一致。
    var spokenSummary: String {
        if items.isEmpty { return denied ? "需要“完全磁盘访问权限”" : "很干净，没有可清理的内容" }
        if isModels {
            guard selectedCount > 0 else { return occupiedText + (allLocked ? "，只能查看" : "") }
            return "已选 \(selectedCount) / \(sums.selectable) 个，\(Bytes.format(selectedReclaimable))"
        }
        return "已选 \(Bytes.format(selectedReclaimable))，共 \(Bytes.format(reclaimable))，\(sums.selectable.formatted()) 项"
    }
}

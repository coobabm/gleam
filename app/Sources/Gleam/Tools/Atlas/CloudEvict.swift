import Foundation
import SwiftUI

// 只留云端：把已经传完的 iCloud 云盘项从这台 Mac 上移除下载，文件还在云端。
//
// - 不删除任何东西。只处理 ~/Library/Mobile Documents 里、已经传完、本机有最新副本的项；差一条都跳过，并说明原因。
// - 每一项在动手前那一刻再查一次状态：确认表单打开期间可能又改了文件。
// - 第三方云盘（~/Library/CloudStorage）不碰，只提示去访达里操作。
// - 列目录时不进入还没下载的文件夹，不会触发下载。
// - 假家目录和测试模式一律走 FakeCloudDrive，不调用系统接口。

enum CloudEvict {
    // MARK: 能不能（纯函数，AtlasSelfTest 覆盖所有组合）

    struct State: Equatable, Sendable {
        enum Copy: CaseIterable, Sendable { case current, outdated, none, unknown }
        var ubiquitous = false
        var uploaded = false
        var uploading = false
        var downloading = false
        var conflicts = false
        /// 本机这份副本：最新 / 旧的 / 没有 / 系统没说。
        var copy = Copy.unknown
    }

    enum Verdict: Equatable, Sendable { case evict, inCloudAlready, notUploaded, busy, notCloud }

    static func verdict(_ s: State) -> Verdict {
        guard s.ubiquitous else { return .notCloud }
        if s.copy == .none { return .inCloudAlready }
        if s.uploading || s.downloading { return .busy }
        guard s.uploaded, !s.conflicts else { return .notUploaded }
        // 旧副本或状态不明：可能正要同步，不动
        return s.copy == .current ? .evict : .busy
    }

    enum Offer: Equatable { case icloud, thirdParty }

    /// 这个位置要不要给「只留在云端」。至少在某个云盘容器里面一层，容器自己不给。
    static func offer(_ path: String?, home: String = ToolEnv.home) -> Offer? {
        guard let path else { return nil }
        func below(_ root: String) -> Int? {
            let r = home + root
            guard path.hasPrefix(r) else { return nil }
            let rest = path.dropFirst(r.count).split(separator: "/")
            return rest.contains("..") ? nil : rest.count
        }
        if let n = below("/Library/Mobile Documents/"), n >= 2 { return .icloud }
        if let n = below("/Library/CloudStorage/"), n >= 2 { return .thirdParty }
        return nil
    }

    // MARK: 清点

    struct Item: Sendable { var path: String; var bytes: Int64 }

    struct Plan: Sendable {
        var items: [Item] = []
        var notUploaded = 0
        var busy = 0
        var already = 0
        var other = 0
        /// 太多，只列了前面这些。
        var truncated = false
        var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
        var skipped: Int { notUploaded + busy + other }
    }

    static let limit = 20_000

    /// 列出一个文件或文件夹里可以移除下载的项。在后台线程里跑，可以取消。
    static func plan(_ root: String, drive: any CloudDrive) -> Plan {
        // 这条线程读目录和属性时，绝不让系统顺手把云端内容下载下来（和扫描用的是同一个开关）
        let policy = getiopolicy_np(3, 1)
        _ = setiopolicy_np(3, 1, 1)
        defer { if policy >= 0 { _ = setiopolicy_np(3, 1, policy) } }
        var out = Plan()
        var queue = [root]
        while let p = queue.popLast() {
            if Task.isCancelled { break }
            if out.items.count >= limit {
                out.truncated = true
                break
            }
            var st = stat()
            guard lstat(p, &st) == 0 else { continue }
            let type = st.st_mode & S_IFMT
            let dataless = st.st_flags & UInt32(SF_DATALESS) != 0
            // 普通文件夹往里走；.pages 这类包在云盘里是一个整体。没下载的文件夹不进去：一列目录就会触发下载
            if type == S_IFDIR, !drive.isPackage(p) {
                if dataless { out.already += 1; continue }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []
                queue.append(contentsOf: names.sorted(by: >).map { p + "/" + $0 })
                continue
            }
            guard type == S_IFREG || type == S_IFDIR else { continue }
            if dataless { out.already += 1; continue }
            guard (p as NSString).lastPathComponent != ".DS_Store" else { continue }
            switch verdict(drive.state(p)) {
            case .evict: out.items.append(Item(path: p, bytes: type == S_IFDIR ? size(p) : Int64(st.st_blocks) * 512))
            case .inCloudAlready: out.already += 1
            case .notUploaded: out.notUploaded += 1
            case .busy: out.busy += 1
            case .notCloud: out.other += 1
            }
        }
        return out
    }

    private static func size(_ dir: String) -> Int64 {
        var total: Int64 = 0
        for case let p as String in FileManager.default.enumerator(atPath: dir) ?? .init() {
            var st = stat()
            if lstat(dir + "/" + p, &st) == 0 { total += Int64(st.st_blocks) * 512 }
        }
        return total
    }

    struct Outcome: Sendable {
        var done: [Item] = []
        var changed = 0
        var failed: [(path: String, message: String)] = []
        var bytes: Int64 { done.reduce(0) { $0 + $1.bytes } }
    }

    /// 逐项移除下载。动手前重新查状态：表单打开的这段时间里又改过的，就跳过。
    static func run(_ plan: Plan, drive: any CloudDrive) -> Outcome {
        var out = Outcome()
        for i in plan.items {
            if Task.isCancelled { break }
            guard verdict(drive.state(i.path)) == .evict else { out.changed += 1; continue }
            do {
                try drive.evict(i.path)
                out.done.append(i)
            } catch {
                out.failed.append((i.path, error.localizedDescription))
            }
        }
        return out
    }

    static var drive: any CloudDrive { ToolEnv.isFakeHome || TestMode.on ? FakeCloudDrive() : ICloudDrive() }
}

// MARK: - 系统接口

protocol CloudDrive: Sendable {
    func state(_ path: String) -> CloudEvict.State
    func isPackage(_ path: String) -> Bool
    func evict(_ path: String) throws
}

/// 真的 iCloud 云盘。
struct ICloudDrive: CloudDrive {
    private static let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey,
                                                    .ubiquitousItemIsDownloadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
                                                    .ubiquitousItemDownloadingStatusKey]

    func state(_ path: String) -> CloudEvict.State {
        guard let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: Self.keys) else { return .init() }
        let copy: CloudEvict.State.Copy = switch v.ubiquitousItemDownloadingStatus {
        case .current: .current
        case .downloaded: .outdated
        case .notDownloaded: .none
        default: .unknown
        }
        return .init(ubiquitous: v.isUbiquitousItem ?? false, uploaded: v.ubiquitousItemIsUploaded ?? false,
                     uploading: v.ubiquitousItemIsUploading ?? false, downloading: v.ubiquitousItemIsDownloading ?? false,
                     conflicts: v.ubiquitousItemHasUnresolvedConflicts ?? false, copy: copy)
    }

    func isPackage(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }

    func evict(_ path: String) throws { try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path)) }
}

/// 假家目录用的：什么都不碰，只当作已经移除。.pages 当成还没传完，好让「会跳过」那一行也看得到。
struct FakeCloudDrive: CloudDrive {
    func state(_ path: String) -> CloudEvict.State {
        .init(ubiquitous: true, uploaded: !path.hasSuffix(".pages"), copy: .current)
    }

    func isPackage(_ path: String) -> Bool { false }

    func evict(_ path: String) throws { FileHandle.standardError.write(Data("cloud-evict (fake) \((path as NSString).lastPathComponent)\n".utf8)) }
}

// MARK: - 确认

/// 一次「只留在云端」的请求。清点完之前 plan 是 nil。
@MainActor
@Observable
final class CloudEvictRequest: Identifiable {
    let name: String
    let path: String
    let node: UInt32
    fileprivate(set) var plan: CloudEvict.Plan?
    fileprivate(set) var running = false
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    init(name: String, path: String, node: UInt32) {
        self.name = name
        self.path = path
        self.node = node
    }
}

extension AtlasModel {
    /// 右键「只留在云端…」：先清点，再请用户确认。
    func askEvict(_ t: Target?) {
        guard let t, let path = t.path, let offer = CloudEvict.offer(path) else { return }
        if offer == .thirdParty {
            tell(Notice(title: "“\(t.name)” 由第三方云盘管理", detail: "请在访达里右键点它，选“移除下载”。"))
            return
        }
        guard ToolEnv.isFakeHome || ToolEnv.home == ToolEnv.realHome else { return }
        let r = CloudEvictRequest(name: t.name, path: path, node: t.id)
        let drive = CloudEvict.drive
        r.task = Task {
            let p = await Task.detached(priority: .userInitiated) { CloudEvict.plan(path, drive: drive) }.value
            guard !Task.isCancelled else { return }
            AtlasFence.change(.hitShort) { r.plan = p }
        }
        setEviction(r)
    }

    func cancelEvict() {
        guard let r = eviction, !r.running else { return }
        r.task?.cancel()
        setEviction(nil)
    }

    func confirmEvict() {
        guard let r = eviction, let plan = r.plan, !plan.items.isEmpty, !r.running else { return }
        AtlasFence.change(.hitShort) { r.running = true }
        let drive = CloudEvict.drive
        Task {
            let out = await Task.detached(priority: .userInitiated) { CloudEvict.run(plan, drive: drive) }.value
            setEviction(nil)
            let whole = out.done.count == plan.items.count && plan.skipped == 0 && !plan.truncated
            if !out.done.isEmpty {
                Sound.play(.fly, volume: 0.5)
                try? await Task.sleep(for: .seconds(Sfx.fly.hitOffset))
                // 全部成功：树上直接减掉。只成了一部分：哪些节点变了说不清，请用户重新扫描
                if whole { await markEvicted(r.node) } else { tools.index.markMaybeStale() }
            } else {
                Sound.play(.deny)
            }
            var detail: [String] = []
            if out.changed > 0 { detail.append("\(out.changed) 个刚刚又有改动，没有动") }
            if let f = out.failed.first { detail.append("\(out.failed.count) 个没成功：\(f.message)") }
            if plan.skipped > 0 { detail.append("\(plan.skipped) 个还没上传完，留在本机") }
            if !whole, !out.done.isEmpty { detail.append("重新扫描后大小会更新") }
            tell(Notice(title: out.done.isEmpty ? "没有移除任何下载" : "已只留在云端，腾出约 \(Bytes.format(out.bytes))",
                        detail: detail.isEmpty ? "需要时打开它，就会重新下载。" : detail.joined(separator: "；") + "。",
                        good: !out.done.isEmpty))
        }
    }
}

/// 「只留在云端？」确认表单。回车和 Esc 都是取消。
struct CloudEvictSheet: View {
    let model: AtlasModel
    let request: CloudEvictRequest

    var body: some View {
        let plan = request.plan
        let tint = Palette.atlas.glow
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(symbol: "icloud.fill", tint: tint, size: 46)
                VStack(alignment: .leading, spacing: 6) {
                    Text("只留在云端？").font(.rounded(20, .bold)).foregroundStyle(.white).accessibilityAddTraits(.isHeader)
                    Text("“\(request.name)” 不会被删除，只是从这台 Mac 上移除下载，随时可以再下载。没有网络时打不开它。")
                        .font(.rounded(13)).foregroundStyle(.onPanel).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                if let plan {
                    Image(systemName: plan.items.isEmpty ? "exclamationmark.triangle.fill" : "arrow.down.circle.dotted")
                        .foregroundStyle(plan.items.isEmpty ? Color(hex: 0xFCD34D) : tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(plan.items.isEmpty ? nothing(plan) : "\(plan.items.count.formatted()) 个文件，约 \(Bytes.format(plan.bytes))\(plan.truncated ? "（太多了，先处理这些）" : "")")
                            .foregroundStyle(.white)
                        if !plan.items.isEmpty, plan.skipped > 0 {
                            Text("另有 \(plan.skipped.formatted()) 个还没上传完，会留在本机").font(.rounded(12)).foregroundStyle(.onPanel)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在看哪些已经传完…").foregroundStyle(.onPanel)
                }
                Spacer(minLength: 0)
            }
            .font(.rounded(13, .medium))
            .padding(14)
            .frame(minHeight: 58)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.25)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
            HStack(spacing: 12) {
                Spacer()
                SheetCancelButton(hint: "留在本机，什么都不改") { model.cancelEvict() }.disabled(request.running)
                Button(request.running ? "正在移除…" : "移除下载") { model.confirmEvict() }
                    .buttonStyle(GlowButtonStyle(tint: tint, large: false))
                    .disabled(request.running || plan?.items.isEmpty ?? true)
            }
        }
        .toolSheet(width: 480) { model.cancelEvict() }
        .interactiveDismissDisabled(request.running)
    }

    private func nothing(_ p: CloudEvict.Plan) -> String {
        if p.notUploaded + p.busy > 0 { return "还没上传完，等同步好了再来" }
        if p.already > 0 { return "这些已经只在云端了，不占本机空间" }
        return "这里没有可以移除下载的文件"
    }
}

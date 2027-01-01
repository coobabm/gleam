import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI

// 撤销最近一批移动，以及底部提示条的状态。
//
// 只撤销最近一批：提示条显示 8 秒，上面有「撤销」；提示条收起以后，按 ⌘Z 或用菜单里的「撤销移走…」照样管用，
// 直到又移走了别的、已经放回去了，或者废纸篓清倒了。逐项放回：原处必须没有同名项，
// 父目录的 (dev, ino) 必须和日志一致，绝不新建原来的父目录。路径短的先放回。
// 这一批里有启动项时，全部放回之后再交给 agentRestorer（Launchctl）重新 bootstrap：它要启动的程序可能也在这一批里。
// 放不回的退路：在废纸篓里选中它，提示「在废纸篓里右键『放回原处』」。原因记在 failures 里，移走记录写在那一行上。
//
// 声音跟着结果走：真的放回了至少一项才响 glideOut，画面（提示条、星图张开、行回来）落在它的打点上；一项都没失败才接 sparkle。

/// 底部提示条。
struct ToolToast: Identifiable, Equatable {
    enum Kind: Equatable {
        /// 「已移到废纸篓 · 撤销」
        case undo
        /// 普通说明（放回结果等）
        case info
        /// 出错、被拒
        case warning
    }
    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String?
    /// 「在废纸篓中显示」要选中的路径。
    var reveal: [String] = []
    var seconds: Double = 8
}

enum RestoreFailure: String, Sendable {
    /// 原处已经有同名项
    case nameTaken = "name_taken"
    /// 原来的父目录不在了，或者已经换成了别的目录
    case parentChanged = "parent_changed"
    /// 废纸篓里已经找不到它（被清倒了）
    case gone
    /// 废纸篓里的它被换过了
    case changed
    /// 移走时没能记下它的身份：不能确认废纸篓里同名的这个就是它
    case unknown
    /// 系统不让 Gleam 看废纸篓（没有完全磁盘访问权限）
    case noAccess = "no_access"
    case failed

    var text: String {
        switch self {
        case .nameTaken: return "原处已经有同名的项"
        case .parentChanged: return "原来的文件夹已经不在或换过了"
        case .gone: return "已从废纸篓清除"
        case .changed: return "废纸篓里的它被换过了"
        case .unknown: return "没有记下它的身份，不能确认废纸篓里的还是它"
        case .noAccess: return "没有权限读取废纸篓"
        case .failed: return "移动失败"
        }
    }
}

struct RestoreOutcome: Sendable {
    var restored: [JournalEntry]
    var failed: [(JournalEntry, RestoreFailure)]
    /// plist 放回去了、却没能重新启动的后台项（launchd 的名字）。
    var agentsDown: [String] = []
}

/// 可以撤销的那一批。
struct UndoBatch: Sendable {
    var id: String
    var entries: [JournalEntry]
    var page: ToolPage?
    var at: Date
    var bytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
}

@MainActor
@Observable
final class UndoCenter {
    /// 最近一批里还能放回的。
    private(set) var last: UndoBatch?
    /// 底部提示条。
    private(set) var toast: ToolToast?
    private(set) var restoring = false
    /// 试过、没能放回的项和原因。键是它在废纸篓里的路径；再试一次成功了就去掉。
    private(set) var failures: [String: RestoreFailure] = [:]
    var canUndo: Bool { last != nil && !restoring }

    /// 撤销时重新加载启动项：参数是 label 和 plist 路径，返回是否成功。假家目录模式下应只记录不执行。
    @ObservationIgnored var agentRestorer: (@Sendable (_ label: String, _ plist: String) async -> Bool)?
    /// 放回之后的记账（写日志、unforget），由 ToolsModel 接上。
    @ObservationIgnored var onRestored: ((RestoreOutcome) -> Void)?

    @ObservationIgnored private let mover: TrashMoving
    @ObservationIgnored private let queue = DispatchQueue(label: "dev.gleam.tools.restore", qos: .userInitiated)
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var pinned = false
    /// 提示条该消失的时刻：鼠标移开后按它接着数，不会比原定的 8 秒短。
    @ObservationIgnored private var deadline = Date.distantPast

    init(mover: TrashMoving) {
        self.mover = mover
    }

    /// 移动完成后调用：这一批可以撤销，显示「已移到废纸篓 · 撤销」8 秒。
    /// name：只有一项时写的名字；不给就用文件名。
    func offer(_ entries: [JournalEntry], page: ToolPage?, name: String? = nil, failed: Int = 0, note: String? = nil) {
        guard let first = entries.first else { return }
        last = UndoBatch(id: first.batch, entries: entries, page: page, at: Date())
        let bytes = entries.reduce(Int64(0)) { $0 + $1.bytes }
        var detail = entries.count == 1 ? "\(name ?? first.name) · \(Bytes.format(bytes))" : "\(entries.count.formatted()) 项 · \(Bytes.format(bytes))"
        if failed > 0 { detail += " · \(failed.formatted()) 项没有移动" }
        if let note { detail += " · " + note }
        show(ToolToast(kind: .undo, title: "已移到废纸篓", detail: detail))
    }

    /// 显示一条普通提示。
    func notice(_ title: String, detail: String? = nil, warning: Bool = false, reveal: [String] = []) {
        show(ToolToast(kind: warning ? .warning : .info, title: title, detail: detail, reveal: reveal,
                       seconds: warning ? 6 : 4))
    }

    func dismissToast() {
        dismissTask?.cancel()
        withAnimation(.hitShort) { toast = nil }
    }

    /// 鼠标停在提示条上时不让它消失。
    func pinToast(_ on: Bool) {
        pinned = on
        if !on, let t = toast { scheduleDismiss(t, after: max(2.5, deadline.timeIntervalSinceNow)) }
    }

    private func show(_ t: ToolToast) {
        // 上一条如果是被鼠标钉住的，它消失时不会再收到「移开」：新的一条从没钉住开始
        pinned = false
        FrameMonitor.note("tools toast \(t.kind) \(t.title) | \(t.detail ?? "-")")
        withAnimation(.hit) { toast = t }
        deadline = Date().addingTimeInterval(t.seconds)
        scheduleDismiss(t, after: t.seconds)
    }

    private func scheduleDismiss(_ t: ToolToast, after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.toast?.id == t.id, !self.pinned else { return }
            withAnimation(.hitShort) { self.toast = nil }
        }
    }

    /// 撤销最近一批（⌘Z、菜单，或者提示条上的「撤销」）。
    func undo() async {
        guard let batch = last, !restoring else { return }
        last = nil
        dismissTask?.cancel()
        // 平时几毫秒就好；东西多、磁盘忙时说一声，免得按了没反应
        let slow = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled, let self, self.restoring else { return }
            self.show(ToolToast(kind: .info, title: "正在放回 \(batch.entries.count.formatted()) 项…", seconds: 600))
        }
        let outcome = await restore(batch.entries)
        slow.cancel()
        // 没放回去的还能再试（比如先把原处那个同名的改个名字）
        let again = outcome.failed.filter { $0.1 != .gone }.map(\.0)
        if last == nil, !again.isEmpty { last = UndoBatch(id: batch.id, entries: again, page: batch.page, at: batch.at) }
        report(outcome)
    }

    /// 放回这些项（撤销和「移走记录」共用）。
    func restore(_ entries: [JournalEntry]) async -> RestoreOutcome {
        restoring = true
        defer { restoring = false }
        let mover = mover
        // 路径短的先放回：父目录先回来，子项才有地方放
        let ordered = entries.sorted { $0.original.count < $1.original.count }
        var restored: [JournalEntry] = []
        var failed: [(JournalEntry, RestoreFailure)] = []
        for e in ordered {
            let r: RestoreFailure? = await withCheckedContinuation { cont in
                queue.async { cont.resume(returning: Self.restoreOne(e, mover: mover)) }
            }
            if let r {
                failed.append((e, r))
            } else {
                restored.append(e)
            }
        }
        var down: [String] = []
        for e in restored {
            if let label = e.extra?.agentLabel, let plist = e.extra?.plist, e.extra?.wasLoaded == true {
                let up = await agentRestorer?(label, plist) ?? false
                if !up { down.append(label) }
            }
        }
        for e in restored { failures[e.trashed] = nil }
        for (e, why) in failed { failures[e.trashed] = why }
        forget(Set(restored.map(\.trashed)))
        let outcome = RestoreOutcome(restored: restored, failed: failed, agentsDown: down)
        if !restored.isEmpty {
            await Sound.playToHit(.glideOut)
            if failed.isEmpty, down.isEmpty { Sound.play(.sparkle, volume: 0.5) }
        }
        onRestored?(outcome)
        return outcome
    }

    /// 这些已经不在废纸篓里了（放回了、清倒了）：⌘Z 不再提它们。
    func forget(_ trashed: Set<String>) {
        guard var l = last, l.entries.contains(where: { trashed.contains($0.trashed) }) else { return }
        l.entries.removeAll { trashed.contains($0.trashed) }
        last = l.entries.isEmpty ? nil : l
        // 提示条上的「撤销」已经没有东西可放了
        if last == nil, toast?.kind == .undo { dismissToast() }
    }

    /// 放回之后给用户的说明。inSheet：移走记录开着，结果写在那一行上，不在表单后面弹提示条；声音和旁白照旧。
    func report(_ outcome: RestoreOutcome, inSheet: Bool = false) {
        let down = outcome.agentsDown.isEmpty ? nil
            : "后台项 \(outcome.agentsDown.joined(separator: "、")) 没能重新启动，注销再登录后生效"
        func tell(_ title: String, _ detail: String?, warning: Bool = false, reveal: [String] = []) {
            if warning { Sound.play(.deny) }
            if inSheet {
                Speak.say([title, detail].compactMap { $0 }.joined(separator: "，"), urgent: warning)
            } else {
                notice(title, detail: detail, warning: warning, reveal: reveal)
            }
        }
        if outcome.failed.isEmpty, let down {
            tell("文件都放回了，后台项没有启动", down, warning: true)
        } else if outcome.failed.isEmpty {
            tell(outcome.restored.count == 1 ? "已放回原处" : "已放回 \(outcome.restored.count.formatted()) 项",
                 outcome.restored.count == 1 ? outcome.restored.first?.name : nil)
        } else {
            let reasons = Set(outcome.failed.map(\.1.text)).sorted().joined(separator: "；")
            let still = outcome.failed.filter { $0.1 != .gone }.map(\.0.trashed)
            tell(outcome.restored.isEmpty ? "没能放回" : "放回了 \(outcome.restored.count.formatted()) 项，\(outcome.failed.count.formatted()) 项没能放回",
                 reasons + (still.isEmpty ? "" : "。可以在废纸篓里右键“放回原处”") + (down.map { "。" + $0 } ?? ""),
                 warning: true, reveal: still)
        }
    }

    /// 在访达里选中这些（废纸篓里的）项。
    func revealInTrash(_ paths: [String]) {
        // 只去掉确实不在了的：没有权限看废纸篓时 lstat 也会失败，但访达照样能选中它
        let urls = paths.filter {
            var st = stat()
            return lstat($0, &st) == 0 || errno == EPERM || errno == EACCES
        }.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        if TestMode.skips("reveal \(urls.count)") { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// 在后台线程放回一项。成功返回 nil。
    nonisolated private static func restoreOne(_ e: JournalEntry, mover: TrashMoving) -> RestoreFailure? {
        var st = stat()
        // 看不了废纸篓时没法核对 inode，不冒险移动，请用户在访达里放回
        guard lstat(e.trashed, &st) == 0 else { return errno == EPERM || errno == EACCES ? .noAccess : .gone }
        guard let was = e.identity else { return .unknown }
        guard UInt64(st.st_ino) == was.ino else { return .changed }
        var probe = stat()
        if lstat(e.original, &probe) == 0 { return .nameTaken }
        var pst = stat()
        let parent = (e.original as NSString).deletingLastPathComponent
        guard lstat(parent, &pst) == 0, (pst.st_mode & S_IFMT) == S_IFDIR, UInt64(pst.st_ino) == e.parentIno
        else { return .parentChanged }
        // 重启之后同一个卷的设备号可能换了：它和原来的文件夹以前在一个卷上，现在也还在一个卷上，就是同一个卷
        if Int64(st.st_dev) != was.dev || Int64(pst.st_dev) != e.parentDev {
            guard was.dev == e.parentDev, st.st_dev == pst.st_dev else { return .parentChanged }
        }
        do {
            try mover.restore(e.trashed, to: e.original)
            if let at = e.addedAt { AddedDate.write(e.original, at) }
            return nil
        } catch {
            return .failed
        }
    }
}

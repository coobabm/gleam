import AppKit
import Darwin
import Foundation
import Observation

// 隐私权限（TCC）的探测与预检。
//
// - 完全磁盘访问：试着只读打开 ~/Library/Application Support/com.apple.TCC/TCC.db，成功是有，EPERM/EACCES 是没有；
//   ENOENT 时再试 ~/Library/Safari/Bookmarks.plist，还判断不了就是「不确定」。探测本身不会弹窗。应用每次回到前台重新探测。
// - 预检：第一次扫描前，在一个后台线程上依次 opendir 桌面、文稿、下载、iCloud 云盘，让系统授权框一个一个出现，
//   不在并行扫描中途接连弹窗。某一项超过 1 秒还没返回，界面显示「正在等系统授权…」。假家目录模式下跳过。
// - lockedRoots：没有完全磁盘访问权限时，其他应用的 Containers / Group Containers 和照片图库记成「需要授权」叶子，不进入。

@MainActor
@Observable
final class PermissionGate {
    enum Access: Equatable { case unknown, granted, denied }

    private(set) var fullDiskAccess: Access = .unknown
    /// 预检时正在等系统授权的文件夹名（显示「正在等系统授权…」）。
    private(set) var waitingFor: String?
    private(set) var preflighted = false

    static let fullDiskAccessURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    static let appManagementURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
    static let filesAndFoldersURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
    static let loginItemsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

    @ObservationIgnored private var observer: NSObjectProtocol?

    func start() {
        guard observer == nil else { return }
        probe()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.probe() }
        }
    }

    /// 在后台重新探测完全磁盘访问权限。
    func probe() {
        Task.detached(priority: .utility) {
            let a = Self.probeFullDiskAccess()
            await MainActor.run { [weak self] in
                if self?.fullDiskAccess != a { self?.fullDiskAccess = a }
            }
        }
    }

    nonisolated static func probeFullDiskAccess() -> Access {
        let home = ToolEnv.realHome
        for path in [home + "/Library/Application Support/com.apple.TCC/TCC.db", home + "/Library/Safari/Bookmarks.plist"] {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            if fd >= 0 {
                close(fd)
                return .granted
            }
            if errno == EPERM || errno == EACCES { return .denied }
        }
        return .unknown
    }

    /// 第一次扫描前依次预检受保护的文件夹。每个最多等系统授权框 2 分钟；cancelled 变成 true 就马上停下（授权框还开着也不等）。
    func preflight(cancelled: @MainActor () -> Bool = { false }) async {
        guard !ToolEnv.isFakeHome, !preflighted else { return }
        let home = ToolEnv.realHome
        let folders: [(String, String)] = [("桌面", home + "/Desktop"), ("文稿", home + "/Documents"),
                                           ("下载", home + "/Downloads"), ("iCloud 云盘", home + "/Library/Mobile Documents")]
        for (title, path) in folders {
            // opendir 会一直卡到用户回应授权框，停不下来：放到自己的线程上，这里只隔一会儿看一眼
            let flag = DoneFlag()
            Thread.detachNewThread {
                if let d = opendir(path) { closedir(d) }
                flag.set()
            }
            let start = Date()
            var nap = 1
            while !flag.isSet {
                try? await Task.sleep(for: .milliseconds(nap))
                nap = min(50, nap * 2)
                let waited = Date().timeIntervalSince(start)
                if waited > 1, waitingFor != title { waitingFor = title }
                if cancelled() || waited > 120 { break }
            }
            waitingFor = nil
            if cancelled() { return }
        }
        preflighted = true
    }

    /// 扫描前用：先重新探测一次权限（刚启动时探测可能还没回来），再在后台列出不进入的目录。
    func currentLockedRoots() async -> [String] {
        guard !ToolEnv.isFakeHome else { return [] }
        let (access, roots) = await Task.detached(priority: .userInitiated) {
            let a = Self.probeFullDiskAccess()
            return (a, Self.lockedRoots(access: a))
        }.value
        if fullDiskAccess != access { fullDiskAccess = access }
        return roots
    }

    /// 没有完全磁盘访问权限时不进入的目录（规范路径）。假家目录模式下为空。
    nonisolated static func lockedRoots(access: Access) -> [String] {
        guard !ToolEnv.isFakeHome, access != .granted else { return [] }
        let home = ToolEnv.realHome
        let fm = FileManager.default
        var out: [String] = []
        for dir in [home + "/Library/Containers", home + "/Library/Group Containers"] {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] { out.append(dir + "/" + name) }
        }
        for name in (try? fm.contentsOfDirectory(atPath: home + "/Pictures")) ?? [] where name.hasSuffix(".photoslibrary") {
            out.append(home + "/Pictures/" + name)
        }
        return out
    }

    /// 同上，用已经探测到的权限（同步，会列目录，只在后台需要时用）。
    func lockedRoots() -> [String] { Self.lockedRoots(access: fullDiskAccess) }

    func openFullDiskAccessSettings() { openSettings(Self.fullDiskAccessURL) }
    func openAppManagementSettings() { openSettings(Self.appManagementURL) }
    /// 桌面、文稿、下载：在「文件和文件夹」里逐个打开。
    func openFilesAndFoldersSettings() { openSettings(Self.filesAndFoldersURL) }
    func openLoginItemsSettings() { openSettings(Self.loginItemsURL) }

    private func openSettings(_ url: URL) {
        guard !TestMode.skips("open \(url.absoluteString)") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// 一次性的「做完了」标记（跨线程）。
private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() { lock.lock(); done = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

import SwiftUI

/// 没有权限进去的文件夹：里面有什么不知道。每一页都要说出来，不能当成「没有」。
struct Unreadable: Equatable, Sendable {
    enum Pane { case filesAndFolders, fullDisk }
    struct Folder: Hashable, Sendable, Identifiable {
        var path: String
        /// 树上的编号。没有打开过的（需要授权）不带。
        var node: UInt32?
        var id: String { path }
    }

    /// 最多列出来的那些，`count` 是一共几个。
    var folders: [Folder]
    var count: Int
    /// 去系统设置的哪一页能打开它；不是隐私权限的事（文件夹自己就没有读的权限）时是 nil。
    var settings: Pane?

    init?(count: Int, folders: [Folder], fullDisk: PermissionGate.Access) {
        guard count > 0, !folders.isEmpty else { return nil }
        (self.count, self.folders) = (count, folders)
        let asked = ["Desktop", "Documents", "Downloads"].map { ToolEnv.home + "/" + $0 }
        settings = folders.contains { asked.contains($0.path) } ? .filesAndFolders : fullDisk == .denied ? .fullDisk : nil
    }

    init?(_ r: FilesResult, fullDisk: PermissionGate.Access) {
        self.init(count: Int(r.unreadableCount),
                  folders: r.unreadable.enumerated().map { Folder(path: $1, node: r.unreadableIds.indices.contains($0) ? r.unreadableIds[$0] : nil) },
                  fullDisk: fullDisk)
    }

    /// “下载”；“下载”等 3 个文件夹。
    var who: String {
        let name = "“\(AtlasNames.title(path: folders[0].path))”"
        return count == 1 ? name : name + "等 \(count.formatted()) 个文件夹"
    }

    /// 树上这一块里读不了的。
    static func find(_ handle: UInt64, under: UInt32? = nil, includeLibrary: Bool, fullDisk: PermissionGate.Access) async -> Unreadable? {
        let r = try? await ToolEngine.files(.files(handle, minBytes: .max, under: under, includeLibrary: includeLibrary, includeCloud: true, limit: 1))
        return r.flatMap { Unreadable($0, fullDisk: fullDisk) }
    }
}

extension PermissionGate {
    func openSettings(for p: Unreadable.Pane) {
        switch p {
        case .filesAndFolders: openFilesAndFoldersSettings()
        case .fullDisk: openFullDiskAccessSettings()
        }
    }
}

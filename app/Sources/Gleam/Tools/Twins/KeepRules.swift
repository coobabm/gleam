import Foundation

// 重影文件：每组留下哪一份。
// 「最合适的」由引擎排好（dupes.rs 的 keep_rank，留在第一位），这里只负责说清楚规则，以及另外两种按日期的留法。

enum KeepRule: String, CaseIterable, Sendable {
    case smart, oldest, newest

    var title: String {
        switch self {
        case .smart: return "留最合适的"
        case .oldest: return "留最早的"
        case .newest: return "留最新的"
        }
    }

    /// 点「智能选择」之前给用户看的一句话。
    var detail: String {
        switch self {
        case .smart: return "留下不在下载和桌面、名字不像副本、放得最早的那份，其余的勾上。"
        case .oldest: return "留下修改时间最早的那份，其余的勾上。"
        case .newest: return "留下修改时间最新的那份，其余的勾上。"
        }
    }

    static let note = "克隆和硬链接不勾，移走也省不了空间。"

    /// 留哪一个（下标）。members 按「越该留越靠前」排好了。时间一样时留排在前面的，结果总是确定的。
    func keeper(_ members: [TwinMember]) -> Int {
        switch self {
        case .smart: return 0
        case .oldest: return members.indices.min { (members[$0].mtime, $0) < (members[$1].mtime, $1) } ?? 0
        case .newest: return members.indices.min { (-members[$0].mtime, $0) < (-members[$1].mtime, $1) } ?? 0
        }
    }
}

/// 在哪里找。
enum TwinScope: Hashable, Sendable {
    case home
    case folder(String)

    var title: String {
        switch self {
        case .home: return "个人文件夹"
        case .folder(let p):
            return Self.common.first { ToolEnv.home + "/" + $0.dir == p }?.title ?? (p as NSString).lastPathComponent
        }
    }

    /// 菜单里直接列出来的几个文件夹。
    static let common: [(dir: String, title: String)] = [("Desktop", "桌面"), ("Documents", "文稿"), ("Downloads", "下载"),
                                                         ("Pictures", "图片"), ("Movies", "影片"), ("Music", "音乐")]
}

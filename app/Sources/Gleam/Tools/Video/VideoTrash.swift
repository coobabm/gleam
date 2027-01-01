import Darwin
import Foundation

// 这一页移走的东西还有多少在废纸篓里。
//
// 不自己记账：从移走记录里取这一页的、没有放回的，一条条看废纸篓里还在不在、是不是原来那个。
// 用户在应用里清倒、在访达里清倒或者拖回来，数字都跟着对。只用 lstat，不读内容。

struct VideoTrash: Equatable, Sendable {
    /// 清倒以后能腾出的。
    var bytes: Int64 = 0
    var count = 0
    /// 里面有的只算到了上限（整个工程，移走时还没逐个文件算完）。
    var upTo = false
    /// 里面有几份和别的共用磁盘空间：各自移走时都没把共用的那份算上，一起清倒会腾出更多。
    var atLeast = false
    /// 数字前面的那个词。有的是上限、有的是下限时，只能说大约。
    var about: String { upTo && atLeast ? "大约 " : upTo ? "最多 " : atLeast ? "至少 " : "" }
    /// 没有权限看废纸篓：移走过东西，但说不出还在不在。
    var unreadable = false

    /// 留在页面上的那一句。短的给窄窗口用：话可以少说，数字不能少。
    func text(short: Bool = false) -> String {
        if bytes == 0 { return short ? "没有权限看废纸篓" : "没有权限看废纸篓，说不出移走的还在不在" }
        let size = about + Bytes.format(bytes)
        return short ? "废纸篓清倒后腾出 \(size)" : "已移到废纸篓，清倒后才会真正腾出 \(size)"
    }

    init() {}

    init(_ entries: [JournalEntry]) {
        // 同一个东西放回去又移走过，会有两条记录指着它：只算后一条
        var seen = Set<String>(), sharing = 0
        for e in entries.reversed() {
            var st = stat()
            guard lstat(e.trashed, &st) == 0 else {
                if errno == EPERM || errno == EACCES { unreadable = true }
                continue
            }
            let ino = UInt64(st.st_ino)
            if let was = e.ino, was != 0, was != ino { continue } // 废纸篓里现在的是另一个同名的
            guard seen.insert("\(st.st_dev):\(ino)").inserted else { continue }
            bytes += e.bytes
            count += 1
            if e.extra?.upTo == true { upTo = true }
            if let whole = e.occupied, e.extra?.upTo != true, e.bytes < whole { sharing += 1 }
        }
        atLeast = sharing > 1
    }
}

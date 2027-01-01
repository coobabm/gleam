import Darwin
import Foundation

// 从扩展属性里读文件的来历：上次打开、从哪个网站下载、哪个 App 放进来的。只读，不碰 Spotlight。
//
// 「上次打开」不用 MDItem：实测，≥50 MB 的 1230 项里 Spotlight 只有 18 项有 kMDItemLastUsedDate，
// 而 com.apple.lastuseddate#PS 这个扩展属性标的正是同样的 18 项，读一次只要几微秒，也不依赖索引。
// macOS 的数据卷是 noatime 挂载的，atime 不能用。
//
// 「最近一次动过」= max(上次打开, 修改时间, 放进来的时间)。解压、拷贝出来的文件常常带着几年前的修改时间，
// 只看修改时间会把昨天才放进来的东西说成「很久没动」。

enum LastUsedLoader {
    /// 上次打开（com.apple.lastuseddate#PS：两个 Int64，秒和纳秒）。没有记录时返回 nil。
    static func lastUsed(_ path: String) -> Int64? {
        var ts: (Int64, Int64) = (0, 0)
        let n = withUnsafeMutableBytes(of: &ts) {
            getxattr(path, "com.apple.lastuseddate#PS", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard n == 16, ts.0 > 0 else { return nil }
        return Int64(littleEndian: ts.0)
    }

    /// 引擎没给 last_used、activity 时补上（Rust 引擎都会给；假引擎不给）。在后台线程上调用。
    static func fill(_ files: inout [BigFile]) {
        for i in files.indices where files[i].activity == nil {
            if files[i].lastUsed == nil, !files[i].flags.contains(.dataless) { files[i].lastUsed = lastUsed(files[i].path) }
            files[i].activity = max(files[i].lastUsed ?? 0, files[i].mtime, files[i].added)
        }
    }

    /// 下载来源网站的主机名（com.apple.metadata:kMDItemWhereFroms，一个二进制 plist 字符串数组）。
    /// 只取主机名，只在本机显示。
    static func sourceHost(_ path: String) -> String? {
        guard let data = xattr(path, "com.apple.metadata:kMDItemWhereFroms"),
              let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] else { return nil }
        // 第一项是文件本身的地址（常常是 CDN），第二项是点下载时所在的网页：后者用户才认得
        for s in list.reversed() {
            if let h = URL(string: s)?.host(), !h.isEmpty { return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h }
        }
        return nil
    }

    /// 放它进来的 App（com.apple.quarantine：`flags;时间;App;UUID`）。
    static func quarantineAgent(_ path: String) -> String? {
        guard let data = xattr(path, "com.apple.quarantine") else { return nil }
        let parts = String(decoding: data, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count > 2 else { return nil }
        let agent = parts[2].trimmingCharacters(in: .whitespaces.union(.controlCharacters))
        if agent.isEmpty { return nil }
        return agent == "sharingd" ? "隔空投送" : agent
    }

    /// 放进这个文件夹的时间（ATTR_CMN_ADDEDTIME）。
    static func added(_ path: String) -> Int64? {
        var al = attrlist()
        al.bitmapcount = 5 // ATTR_BIT_MAP_COUNT
        al.commonattr = 0x1000_0000 // ATTR_CMN_ADDEDTIME
        var buf = [UInt8](repeating: 0, count: 64)
        let rc = buf.withUnsafeMutableBytes { getattrlist(path, &al, $0.baseAddress, $0.count, 0x1) } // FSOPT_NOFOLLOW
        guard rc == 0 else { return nil }
        let sec = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
        return sec > 0 ? sec : nil
    }

    private static func xattr(_ path: String, _ name: String) -> Data? {
        let n = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard n > 0, n < 1 << 20 else { return nil }
        var d = Data(count: n)
        let got = d.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, n, 0, XATTR_NOFOLLOW) }
        guard got > 0 else { return nil }
        return d.prefix(got)
    }
}

extension BigFile {
    /// 「最近一次动过」是哪一种：打开、修改、放进来，取最晚的那个，并写明是哪一种。
    /// 列表里显示的日期和「多久没动」的筛选用同一个数，不会出现「上次打开 2 年前」却被「一年没动」筛掉的怪事。
    var lastActivity: (date: Date, kind: RelativeDate.Kind) {
        let used = lastUsed ?? 0
        let latest = max(used, mtime, added)
        let kind: RelativeDate.Kind = used > 0 && used == latest ? .opened : (mtime >= added ? .modified : .added)
        return (Date(timeIntervalSince1970: TimeInterval(latest)), kind)
    }
}

import Darwin
import Foundation

/// 旁边的文件夹是不是从这个 ZIP 解压出来的：只读 ZIP 末尾的目录（不解压），里面每个文件在文件夹里都要有、大小一样。
/// 名字像、大小差不多都不算数：说「已解压过」就等于告诉用户压缩包可以不要了。
/// 只认得 ZIP。别的格式、读不懂的、名字不是 UTF-8 的，一律当作说不准。
enum ZipPeek {
    struct Entry: Equatable { var name: String; var size: Int64 }

    /// 目录再大就不读了：几十万个文件的压缩包，逐个核对也太慢。
    private static let maxDirectory = 32 << 20, maxEntries = 100_000

    /// 里面的文件（不含文件夹和系统自己加的）。读不懂时是 nil。
    static func entries(_ path: String) -> [Entry]? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_flags & 0x4000_0000 == 0 else { return nil } // SF_DATALESS
        let size = Int64(st.st_size)
        func read(_ at: Int64, _ n: Int) -> [UInt8]? {
            guard at >= 0, n >= 0, at + Int64(n) <= size else { return nil }
            var b = [UInt8](repeating: 0, count: n)
            return pread(fd, &b, n, off_t(at)) == n ? b : nil
        }
        // 结尾记录：最后 22 个字节，后面可能跟着不超过 64 KB 的注释
        let tailSize = Int(min(size, 22 + 65_535))
        guard let tail = read(size - Int64(tailSize), tailSize),
              let end = stride(from: tailSize - 22, through: 0, by: -1).first(where: { u32(tail, $0) == 0x0605_4b50 }) else { return nil }
        var count = UInt64(u16(tail, end + 10)), length = UInt64(u32(tail, end + 12)), start = UInt64(u32(tail, end + 16))
        if count == 0xffff || length == 0xffff_ffff || start == 0xffff_ffff {
            // ZIP64：前面 20 个字节指出大号的结尾记录在哪里
            guard end >= 20, u32(tail, end - 20) == 0x0706_4b50, let at = Int64(exactly: u64(tail, end - 12)),
                  let big = read(at, 56), u32(big, 0) == 0x0606_4b50 else { return nil }
            (count, length, start) = (u64(big, 32), u64(big, 40), u64(big, 48))
        }
        guard count <= UInt64(maxEntries), length <= UInt64(maxDirectory), let at = Int64(exactly: start), let dir = read(at, Int(length)) else { return nil }
        var out: [Entry] = []
        var i = 0
        for _ in 0..<Int(count) {
            guard i + 46 <= dir.count, u32(dir, i) == 0x0201_4b50 else { return nil }
            let nameLen = Int(u16(dir, i + 28)), extraLen = Int(u16(dir, i + 30)), noteLen = Int(u16(dir, i + 32))
            let nameAt = i + 46, extraAt = nameAt + nameLen, next = extraAt + extraLen + noteLen
            guard next <= dir.count, let name = String(validating: dir[nameAt..<extraAt], as: UTF8.self) else { return nil }
            var bytes = UInt64(u32(dir, i + 24))
            if bytes == 0xffff_ffff {
                guard let big = zip64Size(dir[extraAt..<extraAt + extraLen]) else { return nil }
                bytes = big
            }
            i = next
            if name.hasSuffix("/") || isSystem(name) { continue }
            // 想跑到文件夹外面去的不认
            guard !name.hasPrefix("/"), !name.split(separator: "/").contains(".."), let n = Int64(exactly: bytes) else { return nil }
            out.append(Entry(name: name, size: n))
        }
        return out
    }

    /// `folder` 里有没有它的每一个文件，大小都一样。压缩包里只有一个最外层文件夹时，那一层可以就是 `folder` 自己。
    static func unpacked(_ zip: String, into folder: String) -> Bool {
        guard let all = entries(zip), let first = all.first else { return false }
        func matches(_ names: [(Substring, Int64)]) -> Bool {
            names.allSatisfy { name, size in
                var st = stat()
                guard lstat(folder + "/" + name, &st) == 0 else { return false }
                let kind = st.st_mode & S_IFMT
                return (kind == S_IFREG || kind == S_IFLNK) && Int64(st.st_size) == size
            }
        }
        if matches(all.map { ($0.name[...], $0.size) }) { return true }
        guard let slash = first.name.firstIndex(of: "/") else { return false }
        let top = first.name[...slash]
        guard all.allSatisfy({ $0.name.hasPrefix(top) }) else { return false }
        return matches(all.map { ($0.name.dropFirst(top.count), $0.size) })
    }

    /// 打包时系统自己加的，解压后不会出现，或者随时会变。
    private static func isSystem(_ name: String) -> Bool {
        name.hasPrefix("__MACOSX/") || (name as NSString).lastPathComponent.hasPrefix("._") || (name as NSString).lastPathComponent == ".DS_Store"
    }

    /// ZIP64 附加信息（编号 1）里的第一个 8 字节就是解压后的大小。
    private static func zip64Size(_ extra: ArraySlice<UInt8>) -> UInt64? {
        let b = Array(extra)
        var i = 0
        while i + 4 <= b.count {
            let n = Int(u16(b, i + 2))
            if u16(b, i) == 1 { return n >= 8 && i + 12 <= b.count ? u64(b, i + 4) : nil }
            i += 4 + n
        }
        return nil
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(u16(b, i)) | UInt32(u16(b, i + 2)) << 16 }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) | UInt64(u32(b, i + 4)) << 32 }
}

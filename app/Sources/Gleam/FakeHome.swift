import Foundation

/// 假家目录：演示和测试用的 GLEAM_HOME。
///
/// 自动演示的清理不弹确认框，所以这里要的是正面证明，不能只排除“看起来像真实家目录”的路径：
/// 目录里必须有 make-demo-home.sh 留下的标记文件，并且不是真实家目录或它的上级目录。
enum FakeHome {
    /// 标记文件名，和 scripts/make-demo-home.sh 里的 MARKER 一致。
    static let marker = ".gleam-fake-home"

    /// GLEAM_HOME 的值；没设时是 nil。
    static let path = ProcessInfo.processInfo.environment["GLEAM_HOME"]

    /// 只读属性，不改任何东西。
    static func isFake(_ path: String) -> Bool {
        guard path.hasPrefix("/"), let id = fileID(path),
              FileManager.default.fileExists(atPath: path + "/" + marker),
              let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return false }
        // 按 inode 比，不比路径字符串：同一个目录可以有几种写法
        // （大小写、/System/Volumes/Data 前缀、符号链接），stat 出来都是同一个。
        var real = URL(fileURLWithPath: String(cString: dir)).resolvingSymlinksInPath()
        while true {
            // 真实家目录或它的上级查不出来时按“不是假的”处理
            guard let other = fileID(real.path), other != id else { return false }
            if real.path == "/" { return true }
            real.deleteLastPathComponent()
        }
    }

    /// 设了 GLEAM_HOME 但它不是假家目录时，说明原因并退出，连窗口都不开。
    /// 不能退回去用真实的家目录：调试的人会以为看到的是演示文件，顺手就点了清理。
    static func exitIfInvalid() {
        guard let path, !isFake(path) else { return }
        FileHandle.standardError.write(Data("""
            GLEAM_HOME=\(path) 不是演示用的假家目录（没有 \(marker)，或者是真实的家目录、它的上级目录）。
            先运行 ./scripts/make-demo-home.sh <目录> 生成一个，再把 GLEAM_HOME 指过去。

            """.utf8))
        exit(2)
    }

    private struct FileID: Equatable { let dev: dev_t, ino: ino_t }

    private static func fileID(_ path: String) -> FileID? {
        var st = stat()
        return stat(path, &st) == 0 ? FileID(dev: st.st_dev, ino: st.st_ino) : nil
    }
}

import Foundation

// 安装包的名字能不能对上一个已经装好的应用：只用来提示「可能已经装过」，从不作为移动的依据。
// 比较之前先去掉版本号、处理器架构、mac / installer 这类后缀：`Figma-116.2.4-arm64.dmg` 和 `Figma.app` 都变成 `figma`。

struct InstalledNames: Sendable {
    /// 规整过的名字 → 应用的显示名
    private let names: [String: String]

    init(names: [String]) {
        var out: [String: String] = [:]
        for n in names {
            let k = Self.key(n)
            guard !k.isEmpty else { continue }
            out[k] = n
        }
        self.names = out
    }

    /// 列出这些目录（以及下面一层文件夹，例如 /Applications/Utilities）里的 .app。
    static func load(_ roots: [String]) -> InstalledNames {
        let fm = FileManager.default
        var found: [String] = []
        for root in roots {
            for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
                if name.hasSuffix(".app") {
                    found.append(String(name.dropLast(4)))
                } else if !name.hasPrefix("."), !name.contains(".") {
                    for inner in (try? fm.contentsOfDirectory(atPath: root + "/" + name)) ?? [] where inner.hasSuffix(".app") {
                        found.append(String(inner.dropLast(4)))
                    }
                }
            }
        }
        return InstalledNames(names: found)
    }

    /// 对得上的应用名；对不上返回 nil。
    func match(_ fileName: String) -> String? {
        let k = Self.key((fileName as NSString).deletingPathExtension)
        guard !k.isEmpty else { return nil }
        if let hit = names[k] { return hit }
        // 名字末尾的数字常常是大版本（iTerm2 装出来是 iTerm.app）
        let bare = k.trimmingCharacters(in: .decimalDigits)
        return bare.count >= 3 ? names[bare] : nil
    }

    private static let noise: Set<String> = [
        "mac", "macos", "osx", "darwin", "apple", "silicon", "intel", "arm", "arm64", "aarch64", "x64", "x86", "amd64",
        "universal", "installer", "install", "setup", "latest", "stable", "release", "signed", "notarized", "dmg", "pkg", "app",
    ]

    static func key(_ name: String) -> String {
        name.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
            .filter { !noise.contains($0) && !isVersion($0) }
            .joined()
    }

    /// `116`、`v2`、`3rc1`、`2024b` 这类版本片段；`1password`、`iterm2` 不算。
    private static func isVersion(_ t: String) -> Bool {
        var s = Substring(t)
        if s.first == "v" { s = s.dropFirst() }
        guard let c = s.first, c.isNumber else { return false }
        s = s.drop { $0.isNumber }
        for tag in ["alpha", "beta", "rc", "a", "b"] where s.hasPrefix(tag) {
            return s.dropFirst(tag.count).allSatisfy(\.isNumber)
        }
        return s.isEmpty
    }
}

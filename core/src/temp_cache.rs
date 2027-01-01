//! 用户临时缓存 `/private/var/folders/<xx>/<id>/C`（confstr 的 `_CS_DARWIN_USER_CACHE_DIR`）。
//!
//! 系统给每个用户分一个这样的目录，应用把着色器缓存、编译器把模块缓存放在这里。
//! 里面混着系统组件自己的东西，所以第一层只按名字挑认识的几类，其余一律不列也删不掉。

use crate::rules::{Filter, Rule, OWN_BUNDLE_ID};
use crate::util::account_home;
use std::ffi::CStr;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

pub const GROUP: &str = "temp_cache";

/// 编译器的模块缓存（`clang/ModuleCache`），删了下次编译会重建。
const COMPILER_DIRS: &[&str] = &["clang"];
/// Metal 着色器缓存。删了不会丢东西，但每个应用第一次打开都要重新编译着色器，所以默认不勾。
pub const SHADER_DIRS: &[&str] = &["com.apple.metal", "com.apple.metalfe"];

/// 反向域名开头可以是哪些顶级域（两个字母的国家域名另算）。
const TOP_DOMAINS: &[&str] = &[
    "com", "org", "net", "app", "dev", "edu", "gov", "info", "xyz", "pro", "cloud", "tech", "site", "online", "store",
    "design", "studio", "software", "tools", "games", "live", "one", "top", "team", "chat", "page", "email", "space",
];

/// 终端安全、设备管理软件的缓存不碰：动它们的文件可能触发防篡改告警。
const SECURITY_VENDORS: &[&str] = &[
    "com.crowdstrike", "com.sentinelone", "com.sentinellabs", "com.carbonblack", "com.vmware.carbonblack", "com.cylance",
    "com.sophos", "com.eset", "com.symantec", "com.broadcom", "com.mcafee", "com.trellix", "com.trendmicro",
    "com.paloaltonetworks", "com.cisco", "com.fortinet", "com.kaspersky", "com.bitdefender", "com.malwarebytes",
    "com.microsoft.wdav", "com.jamf", "com.jamfsoftware", "com.kandji", "io.kandji", "com.mosyle", "com.tanium",
    "com.elastic", "co.elastic", "com.f-secure", "com.withsecure", "com.checkpoint", "com.zscaler", "com.netskope",
    "com.objective-see",
];

/// `name` 等于 `id`，或者是 `id` 下面的（`id.xxx`）。两边都要是小写。
fn within_id(name: &str, id: &str) -> bool {
    name.strip_prefix(id).is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
}

/// 名字像第三方应用的 bundle id（反向域名），而且不是系统、安全软件或本应用自己的。
pub fn is_third_party_id(name: &str) -> bool {
    let mut parts = name.split('.');
    let top = parts.next().unwrap_or("");
    let known_top = TOP_DOMAINS.contains(&top) || (top.len() == 2 && top.bytes().all(|b| b.is_ascii_lowercase()));
    let mut rest = 0;
    let well_formed = parts.all(|p| {
        rest += 1;
        !p.is_empty() && p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    });
    if !(known_top && well_formed && rest >= 1 && name.len() <= 255) {
        return false;
    }
    let lower = name.to_ascii_lowercase();
    !within_id(&lower, "com.apple")
        && !within_id(&lower, &OWN_BUNDLE_ID.to_ascii_lowercase())
        && !SECURITY_VENDORS.iter().any(|v| within_id(&lower, v))
}

/// 辅助进程的名字去掉尾巴，得到应用那一段：`com.x.ego.helper.GPU` → `com.x.ego`，
/// `com.x.app.electron-helper` → `com.x.app`。不是辅助进程返回 None。参数要是小写。
pub(crate) fn helper_base(lower: &str) -> Option<&str> {
    let mut at = 0;
    for part in lower.split('.') {
        if part == "helper" || part.ends_with("-helper") {
            let base = lower[..at].trim_end_matches('.');
            // 至少要剩两段，否则 `com.helper` 会把所有 `com.*` 都当成父应用。
            return (base.matches('.').count() >= 1).then_some(base);
        }
        at += part.len() + 1;
    }
    None
}

/// 真实的用户临时缓存目录，只在 `home` 就是当前登录用户自己的家目录时才有。
///
/// 家目录被换成别处时（测试、演示用的假家目录，或者改了 `$HOME`）返回 None，
/// 免得在假家目录里点清理却删了真的临时缓存。
pub fn root_for(home: &Path) -> Option<PathBuf> {
    let same = |a: &Path, b: &Path| {
        let (a, b) = (std::fs::metadata(a).ok()?, std::fs::metadata(b).ok()?);
        Some((a.dev(), a.ino()) == (b.dev(), b.ino()))
    };
    if !same(home, &account_home()?)? {
        return None;
    }
    check_root(&confstr_cache_dir()?).ok()
}

fn confstr_cache_dir() -> Option<PathBuf> {
    let mut buf = vec![0u8; libc::PATH_MAX as usize];
    let n = unsafe { libc::confstr(libc::_CS_DARWIN_USER_CACHE_DIR, buf.as_mut_ptr() as *mut _, buf.len()) };
    if n == 0 || n > buf.len() {
        return None;
    }
    CStr::from_bytes_until_nul(&buf).ok().map(|c| bytes_to_path(c.to_bytes()))
}

fn bytes_to_path(b: &[u8]) -> PathBuf {
    use std::os::unix::ffi::OsStrExt;
    PathBuf::from(std::ffi::OsStr::from_bytes(b))
}

/// 核对临时缓存目录：自己是真实目录（不是符号链接）、属于当前用户，
/// 解析之后正好是 `/private/var/folders/<xx>/<id>/C`。返回解析后的路径。
pub fn check_root(path: &Path) -> Result<PathBuf, String> {
    let real = check_owned_dir(path)?;
    let parts: Vec<&std::ffi::OsStr> = real
        .strip_prefix("/private/var/folders")
        .map_err(|_| "不在 /private/var/folders 下".to_string())?
        .components()
        .filter_map(|c| match c {
            Component::Normal(n) => Some(n),
            _ => None,
        })
        .collect();
    match parts[..] {
        [_, _, last] if last == "C" => Ok(real),
        _ => Err(format!("不是用户临时缓存目录：{}", real.display())),
    }
}

/// 真实目录、属于当前用户、别人不能写。返回解析后的路径。
fn check_owned_dir(path: &Path) -> Result<PathBuf, String> {
    if !path.is_absolute() {
        return Err("不是绝对路径".into());
    }
    // 去掉末尾的斜杠：带着它 lstat 会跟随最后一层符号链接。
    let path: PathBuf = path.components().collect();
    let md = std::fs::symlink_metadata(&path).map_err(|e| format!("读不到：{e}"))?;
    if !md.file_type().is_dir() {
        return Err("不是真实目录".into());
    }
    if md.uid() != unsafe { libc::getuid() } {
        return Err("不属于当前用户".into());
    }
    if md.mode() & 0o022 != 0 {
        return Err("别的用户也能写".into());
    }
    path.canonicalize().map_err(|e| format!("无法解析：{e}"))
}

/// 临时缓存目录的规则。`root` 由引擎自己取（见 [`root_for`]），从不来自外部请求。
pub fn rules(root: &Path) -> Vec<Rule> {
    // 测试会换成沙盒里的目录，但“真实目录、属于自己”这一条照样要过。
    let Ok(root) = check_owned_dir(root) else { return Vec::new() };
    let rule = |filter, default_selected| Rule {
        category: "user_caches",
        group: GROUP,
        root: root.clone(),
        filter,
        default_selected,
    };
    vec![
        rule(Filter::WholeDirs(COMPILER_DIRS), true),
        rule(Filter::AppDirs, true),
        rule(Filter::WholeDirs(SHADER_DIRS), false),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn third_party_ids() {
        for ok in [
            "com.google.Chrome", "com.google.Chrome.helper", "com.unity3d.UnityEditor5.x", "org.python.python", "app.omlx",
            "cn.wflixu.RClick.FinderSyncExt", "com.todesktop.230313mzl4w4u92.helper", "com.Unity-Technologies.com.unity.template.urp-blank",
            "com.appleseed.Player",
        ] {
            assert!(is_third_party_id(ok), "{ok}");
        }
        for bad in [
            "com.apple.metal", "com.apple.Safari", "COM.APPLE.Safari", "Com.apple.x", "com.apple", "clang", "LaunchNext",
            "PKInstallSandboxManager", "Oracle.MacJREInstaller", "asc.onlyoffice.ONLYOFFICE", "com", "com.", ".com.x", "com..x",
            "com.x/y", "com.x y", "com.crowdstrike.falcon.Agent", "com.microsoft.wdav", "dev.gleam.Gleam", "dev.gleam.Gleam.helper",
            "com.apple.WebKit.GPU+com.x.y", "",
        ] {
            assert!(!is_third_party_id(bad), "{bad}");
        }
    }

    #[test]
    fn helper_names_map_to_their_app() {
        assert_eq!(helper_base("com.citrolabs.ego.helper"), Some("com.citrolabs.ego"));
        assert_eq!(helper_base("org.jcef.jcef.helper.gpu"), Some("org.jcef.jcef"));
        assert_eq!(helper_base("com.anysphere.sand.electron-helper"), Some("com.anysphere.sand"));
        assert_eq!(helper_base("com.google.chrome"), None);
        assert_eq!(helper_base("com.helper"), None);
        assert_eq!(helper_base("com.helperapp.main"), None);
    }

    /// 真实的目录能通过；别的目录、家目录换掉时都拿不到。
    #[test]
    fn root_only_for_the_login_home() {
        let real = confstr_cache_dir().and_then(|p| check_root(&p).ok());
        if let (Some(home), Some(real)) = (account_home(), real) {
            assert_eq!(root_for(&home), Some(real.clone()));
            assert!(real.starts_with("/private/var/folders") && real.ends_with("C"));
            // 同一层的 T、上一层、里面的子目录都不行。
            for other in [real.with_file_name("T"), real.parent().unwrap().to_path_buf(), real.join("clang")] {
                assert!(check_root(&other).is_err(), "{}", other.display());
            }
        }
        assert_eq!(root_for(Path::new(env!("CARGO_MANIFEST_DIR"))), None);
        assert_eq!(root_for(Path::new("/")), None);
        for bad in ["/", "/private/var/folders", "/private/var/folders/zz", "/tmp", "var/folders/a/b/C", "/no/such"] {
            assert!(check_root(Path::new(bad)).is_err(), "{bad}");
        }
    }
}

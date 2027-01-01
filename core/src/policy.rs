//! 唯一的「能不能移到废纸篓」判断：`gleam_trash_check` 的逻辑，和只看路径的 [`static_verdict`]。
//!
//! 这里只读、只判断，从不移动任何东西；真正的移动由 Swift 的 `FileManager.trashItem` 做，而且只移 `ok` 里的项。
//! 原则是宁可拒绝：范围之外、说不清是谁的、扫描之后变过的，一律不放行。
//!
//! 核对分两步。先只看路径（不碰磁盘，免得为了一个本来就要拒绝的位置去触发隐私授权），
//! 再看磁盘上的实物，并用磁盘上的真实写法把路径规则再过一遍：
//! APFS 不分大小写，还会折叠某些 Unicode 字符，`~/library/KEYCHAINS` 和 `~/Library/Keychains` 是同一个地方。

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::ffi::{CString, OsStr};
use std::fs::Metadata;
use std::os::macos::fs::MetadataExt as _;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::index::node::{KIND_DIR, KIND_FILE, KIND_PACKAGE, KIND_SYMLINK};
use crate::procs::{self, within_ci, OpenTarget};
use crate::{kinds, rules, sys, util, walk};

// =====================================================================================
// 用途和拒绝代码
// =====================================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Purpose {
    /// 星图、大件旧物、重影文件：家目录里的个人文件。
    Files,
    /// 应用本体。
    Uninstall,
    /// 卸载时的残留。
    Leftovers,
    /// 重置应用：残留里除了启动项以外的那些。
    Reset,
    /// 无主残留。
    Orphans,
    /// 程序已经不存在的用户启动项。
    Agents,
    /// 视频工程：工程和期、里面的输出文件夹、旧视频、依赖。`files` 的规则全都要过，范围再窄一些。
    /// 只管「这个东西能不能动」；它现在还是不是可以清理的，由 `gleam_video_check` 判断，两个都要过。
    Video,
}

macro_rules! refusals {
    ($($(#[$doc:meta])* $var:ident = $code:literal, $reason:literal;)*) => {
        /// 拒绝的原因。代码给程序用，中文给用户看。
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
        pub enum Refusal { $($(#[$doc])* $var,)* }
        impl Refusal {
            pub const ALL: &'static [Refusal] = &[$(Refusal::$var,)*];
            pub fn code(self) -> &'static str { match self { $(Refusal::$var => $code,)* } }
            /// `in_use` 的原因里有 `{进程}`，由 [`Refusal::text`] 填上。
            fn template(self) -> &'static str { match self { $(Refusal::$var => $reason,)* } }
        }
    };
}

refusals! {
    NotAbsolute = "not_absolute", "路径不完整";
    Missing = "missing", "已经不在了";
    Changed = "changed", "扫描之后有变化，请重新扫描";
    SymlinkInPath = "symlink_in_path", "路径经过符号链接，Gleam 不跟随";
    OutsideScope = "outside_scope", "这个功能不处理这个位置";
    System = "system", "系统文件，不能移动";
    StandardFolder = "standard_folder", "这是系统自带的文件夹，只能移动里面的东西";
    /// `~/Projects`、`~/视频` 本身：里面是全部工程。
    ProjectsFolder = "projects_folder", "这是放工程的总文件夹，只能移动里面的东西";
    Protected = "protected", "系统或账户需要它，Gleam 不会动";
    Credentials = "credentials", "里面是密钥和登录凭据";
    ManagedLibrary = "managed_library", "请在“照片”“音乐”等 App 里管理这个资料库";
    InPackage = "in_package", "在应用或资料库包里面，请整体处理";
    Mount = "mount", "这是另一个磁盘";
    InTrash = "in_trash", "已经在废纸篓里了";
    /// `.git` 本身和里面的东西。跟着整个工程一起移可以。
    RepoData = "repo_data", "这是代码仓库的历史记录，不能单独移走";
    Running = "running", "应用正在运行，请先退出";
    SelfApp = "self", "这是 Gleam 自己";
    AppleApp = "apple_app", "macOS 自带的应用不能卸载";
    NeedsAdmin = "needs_admin", "需要管理员权限，Gleam 不申请";
    NotOwner = "not_owner", "不属于你的账户";
    Locked = "locked", "已上锁，请先在访达里解锁";
    InUse = "in_use", "正在被 {进程} 使用，请先退出它";
    KeepOne = "keep_one", "每组至少要留一份";
    LossyName = "lossy_name", "文件名里有无法识别的字符，请在访达里处理";
    // 以下几条是规格的表以外补的。
    /// 云端占位：本机没有内容，移走腾不出空间，却会从所有设备上删掉。
    CloudOnly = "cloud_only", "内容只在云端，本机没有占用空间";
    /// 读不到（没有权限或没有授权），没法核对。
    Denied = "denied", "没有权限读取或移动它";
    /// 卸载时没给 bundle id，或者 id 不像样：分不清是谁的应用。
    NoBundleId = "no_bundle_id", "认不出这是哪个应用，请在访达里处理";
    /// 杀毒、设备管理、VPN 之类。
    VendorUninstaller = "vendor_uninstaller", "它装了系统级组件，请用厂商提供的卸载工具";
}

impl Refusal {
    /// 给用户看的原因。`by` 是占用它的进程名。
    pub fn text(self, by: Option<&str>) -> String {
        self.template().replace("{进程}", by.unwrap_or("其他程序"))
    }
}

// =====================================================================================
// 名单
// =====================================================================================

/// 家目录第一层的标准文件夹：本身不能动，只能动里面的东西。
const STANDARD_FOLDERS: &[&str] =
    &["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications", "Sites", ".Trash"];

/// 视频模块默认从这些目录往下找工程（除了上面已经有的）。它们本身同样不能动。
fn is_projects_folder(name: &[u8]) -> bool {
    crate::video::DEFAULT_ROOTS.iter().any(|r| eq_ci(name, r))
}

/// `~/Library` 下这些文件夹本身和里面的一切都不动。前两行是规格的表，后面是同类的系统数据。
const PROTECTED_LIBRARY: &[&str] = &[
    "Keychains", "Accounts", "Mail", "Messages", "Calendars", "Safari", "Cookies", "IdentityServices", "Photos", "Biome",
    "Suggestions", "Metadata", "Sharing", "Shortcuts", "HomeKit", "PersonalizationPortrait", "CloudStorage",
    "Accessibility", "AppleMediaServices", "Assistant", "CallServices", "Contacts", "ContainerManager", "CoreFollowUp",
    "Daemon Containers", "DataAccess", "DataDeliveryServices", "DoNotDisturb", "DuetExpertCenter", "Finance", "FrontBoard",
    "GameKit", "Health", "IntelligencePlatform", "Intents", "KeyboardServices", "LanguageModeling", "LockdownMode",
    "MediaAnalysis", "News", "Passes", "PrivateCloudCompute", "Reminders", "ResponseKit", "SafariSafeBrowsing", "Spotlight",
    "StatusKit", "Stocks", "SyncedPreferences", "Translation", "Trial", "UnifiedAssetFramework", "Weather", "homeenergyd",
    "studentd",
];

/// 不带 `com.apple.` 前缀、但属于系统的名字（Application Support、Caches、Preferences 等的第一层，去掉 .plist 后缀比较）。
const APPLE_OWNED_NAMES: &[&str] = &[
    // Application Support
    "AddressBook", "App Store", "CallHistoryDB", "CallHistoryTransactions", "CloudDocs", "ControlCenter", "CrashReporter",
    "DifferentialPrivacy", "DiskImages", "Dock", "FaceTime", "FileProvider", "Knowledge", "NotificationCenter",
    "SESStorage", "StatusKit", "SyncServices", "TrustedPeersHelper", "Ubiquity", "accessibilityd", "appplaceholdersyncd",
    "contactsd", "homeenergyd", "iCloud", "icdd", "icloudmailagent", "identityservicesd", "locationaccessstored",
    "networkserviceproxy", "privatecloudcomputed", "siriactionsd", "stickersd", "tipsd", "transparencyd",
    "videosubscriptionsd",
    // Caches
    "Animoji", "CloudKit", "FamilyCircle", "GameKit", "GeoServices", "PassKit", "familycircled",
    // Preferences
    ".GlobalPreferences", ".GlobalPreferences_m", "CommCenter", "ContextStoreAgent", "diagnostics_agent",
    "localizationswitcherd", "loginwindow", "mbuseragent", "pbs", "sharedfilelistd",
];

/// `~/Library` 第一层里系统自带的架子：本身不能动，点进去可以移里面的东西。
const LIBRARY_SHELVES: &[&str] = &[
    "Application Scripts", "Application Support", "Assistants", "Audio", "Autosave Information", "Caches", "ColorPickers", "Colors",
    "ColorSync", "Compositions", "Containers", "Developer", "Dictionaries", "Favorites", "FontCollections", "Fonts", "Frameworks",
    "Group Containers", "HTTPStorages", "Input Methods", "Internet Plug-Ins", "Java", "Keyboard Layouts", "LaunchAgents", "Logs",
    "Mobile Documents", "PreferencePanes", "Preferences", "Printers", "QuickLook", "Receipts", "Saved Application State", "Screen Savers",
    "Screen Recordings", "Scripts", "Services", "Sounds", "Spelling", "WebKit", "iTunes",
];

/// 第三方工具直接在 `~/Library` 第一层建的文件夹：不是系统的，可以整个移。
/// 只列认得的名字；不认得的照旧不动，免得把新系统加的文件夹当成别人的。
const LIBRARY_GUESTS: &[&str] = &[
    "Android", "Arduino15", "Citro Labs", "Eclipse", "Epic Games", "Google", "Jupyter", "Lemon", "Live2D", "Parallels", "Perplexity",
    "Python", "Rime", "ToDesk", "Unity", "VirtualBox", "apktool", "pnpm",
];

/// 密钥和登录凭据（相对家目录）。前两行是规格的表。
const CREDENTIALS: &[&[&str]] = &[
    &[".ssh"], &[".gnupg"], &[".aws"], &[".azure"], &[".kube"], &[".config", "gcloud"], &[".netrc"], &[".password-store"],
    &[".git-credentials"], &[".pypirc"], &[".npmrc"], &[".docker", "config.json"], &[".config", "gh"], &[".config", "op"],
    &[".config", "sops"], &[".cargo", "credentials.toml"], &[".cargo", "credentials"], &[".oci"], &[".terraform.d"],
    &[".local", "share", "keyrings"], &[".vault-token"],
];

/// 家目录以外的系统位置。只用来给出更准确的原因：家目录和应用目录以外的东西无论如何都不放行。
const SYSTEM_ROOTS: &[&str] = &["/System", "/usr", "/bin", "/sbin", "/private", "/Library", "/opt", "/cores", "/etc", "/var", "/tmp", "/dev"];

/// 装了系统扩展、守护进程或设备管理组件的安全 / VPN / 管理类产品。
/// 只移走 .app 会留下还在运行的系统组件，甚至断网，所以交给厂商自己的卸载工具。
const VENDOR_UNINSTALLERS: &[&str] = &[
    "at.obdev.littlesnitch", "com.absolute.", "com.addigy.", "com.ahnlab.", "com.avast.", "com.avg.", "com.bitdefender.",
    "com.carbonblack.", "com.checkpoint.", "com.cisco.anyconnect", "com.cisco.secureclient", "com.crowdstrike.", "com.cylance.",
    "com.eset.", "com.f5.", "com.forcepoint.", "com.fortinet.", "com.ivanti.", "com.jamf.", "com.jamfsoftware.",
    "com.kaspersky.", "com.malwarebytes.", "com.mcafee.", "com.microsoft.wdav", "com.mosyle.", "com.netskope.", "com.norton.",
    "com.paloaltonetworks.", "com.pulsesecure.", "com.sentinelone.", "com.sophos.", "com.symantec.", "com.tanium.",
    "com.trellix.", "com.trendmicro.", "com.zscaler.", "io.kandji.", "net.juniper.",
];

/// 名字里带这些词的，多半是密码、密钥或钱包：无主残留里不列，卸载时不预先勾选。
const SENSITIVE_WORDS: &[&str] = &[
    "1password", "agilebits", "authenticator", "authy", "bitwarden", "dashlane", "electrum", "enpass", "exodus", "gnupg",
    "gpgtools", "keepass", "keychain", "lastpass", "ledger", "metamask", "nordpass", "openssh", "password", "protonpass",
    "secretive", "strongbox", "trezor", "wallet", "yubico", "yubikey",
];

/// 超过这个大小的文件，移动前要查有没有进程开着它（虚拟机磁盘、Docker.raw、正在写的录像）。
pub const IN_USE_MIN: u64 = 64 << 20;
/// 找资料库时，一个文件夹最多往里读多少个子文件夹，一次请求总共最多读多少个。
const LOOK_INSIDE: usize = 400;
const LOOK_INSIDE_TOTAL: usize = 3000;
const LARGE_TREE_FILES: u64 = 10_000;
const LARGE_TREE_BYTES: u64 = 50_000_000_000;

// =====================================================================================
// 残留的位置表（查找和核对共用一份）
// =====================================================================================

/// `~/Library` 下的一个残留位置。
#[derive(Clone, Copy, Debug)]
pub struct Location {
    /// 相对 `~/Library`。
    pub dir: &'static str,
    pub kind: &'static str,
    /// 允许的后缀。空字符串表示可以没有后缀。
    pub suffixes: &'static [&'static str],
    /// 名字和应用名相同也算（只作为「可能相关」）。
    pub by_name: bool,
    /// 允许 `<厂商>/<产品>` 这样再深一层（例如 Google/Chrome）。
    pub nested: bool,
    /// 重置应用时可以动。
    pub reset: bool,
    /// 找无主残留时看这里。
    pub orphans: bool,
}

const fn loc(dir: &'static str, kind: &'static str, suffixes: &'static [&'static str]) -> Location {
    Location { dir, kind, suffixes, by_name: false, nested: false, reset: true, orphans: true }
}

const PLAIN: &[&str] = &[""];

pub const LOCATIONS: &[Location] = &[
    Location { by_name: true, nested: true, ..loc("Application Support", "support", PLAIN) },
    Location { by_name: true, nested: true, orphans: false, ..loc("Caches", "cache", PLAIN) },
    Location { by_name: true, ..loc("Preferences", "prefs", &[".plist"]) },
    loc("Preferences/ByHost", "byhost_prefs", &[".plist"]),
    loc("Containers", "container", PLAIN),
    Location { orphans: false, ..loc("Group Containers", "group_container", PLAIN) },
    loc("Saved Application State", "saved_state", &[".savedState"]),
    loc("HTTPStorages", "http_storage", &["", ".binarycookies"]),
    loc("WebKit", "webkit", PLAIN),
    loc("Cookies", "cookies", &[".binarycookies"]),
    Location { by_name: true, nested: true, orphans: false, ..loc("Logs", "logs", PLAIN) },
    loc("Application Scripts", "scripts", PLAIN),
    Location { reset: false, ..loc("LaunchAgents", "launch_agent", &[".plist"]) },
];

impl Location {
    /// 去掉后缀（ByHost 再去掉硬件 UUID）之后的名字；后缀不对时是 None。
    pub fn stem<'a>(&self, name: &'a str) -> Option<&'a str> {
        let mut s = self
            .suffixes
            .iter()
            .filter(|x| !x.is_empty())
            .find_map(|x| strip_suffix_ci(name, x))
            .or_else(|| self.suffixes.contains(&"").then_some(name))?;
        if self.kind == "byhost_prefs" {
            let (head, tail) = s.rsplit_once('.')?;
            if !is_host_id(tail) {
                return None;
            }
            s = head;
        }
        (!s.is_empty()).then_some(s)
    }

    fn matches_dir(&self, c: &[&[u8]]) -> bool {
        let mut n = 0;
        for d in self.dir.split('/') {
            if c.get(n).is_none_or(|x| !eq_ci(x, d)) {
                return false;
            }
            n += 1;
        }
        n == c.len()
    }
}

fn strip_suffix_ci<'a>(s: &'a str, suffix: &str) -> Option<&'a str> {
    let cut = s.len().checked_sub(suffix.len())?;
    (s.is_char_boundary(cut) && s[cut..].eq_ignore_ascii_case(suffix)).then(|| &s[..cut])
}

fn is_hex(s: &str) -> bool {
    s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// `0A1B2C3D-0000-1111-2222-333344445555`
pub fn is_uuid(s: &str) -> bool {
    s.len() == 36 && s.split('-').map(str::len).eq([8, 4, 4, 4, 12]) && s.split('-').all(is_hex)
}

/// ByHost 文件名里的机器标识：硬件 UUID，或者老系统的 12 位网卡地址。
fn is_host_id(s: &str) -> bool {
    is_uuid(s) || (s.len() == 12 && is_hex(s))
}

// =====================================================================================
// 名字规则
// =====================================================================================

fn eq_ci(a: &[u8], b: &str) -> bool {
    a.eq_ignore_ascii_case(b.as_bytes())
}

/// Apple 自己的标识：`com.apple.*`、`group.com.apple.*`、`<TEAM>.groups.com.apple.*`、`systemgroup.*`。
pub fn is_apple_id(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    if n.starts_with("systemgroup.") {
        return true;
    }
    n.match_indices("com.apple").any(|(i, m)| {
        let end = i + m.len();
        (i == 0 || n.as_bytes()[i - 1] == b'.') && (end == n.len() || n.as_bytes()[end] == b'.')
    })
}

/// Gleam 自己的标识。
pub fn is_own_id(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    let own = rules::OWN_BUNDLE_ID.to_ascii_lowercase();
    n == own || n.strip_prefix(&own).is_some_and(|r| r.starts_with('.')) || n.starts_with("dev.gleam.")
}

/// 不带 `com.apple.`、但属于系统的名字。
pub fn is_apple_owned_name(name: &str) -> bool {
    let stem = strip_suffix_ci(name, ".plist").unwrap_or(name);
    APPLE_OWNED_NAMES.iter().any(|n| n.eq_ignore_ascii_case(stem))
}

/// 像不像 bundle id：至少 `labels` 段，每段只有字母、数字、连字符（`underscore` 时也接受下划线），不以连字符开头。
pub fn looks_like_bundle_id(s: &str, labels: usize, underscore: bool) -> bool {
    s.len() <= 255
        && s.split('.').count() >= labels
        && s.split('.').all(|p| {
            p.bytes().next().is_some_and(|b| b.is_ascii_alphanumeric())
                && p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || (underscore && b == b'_'))
        })
}

/// `~/Library` 第一层的这个文件夹是第三方软件建的：认得的名字、不是 Apple 的反向域名，
/// 或者名字里带 `%20`（有的程序把 `Application Support` 写错，另外建出来的）。
fn is_library_guest(name: &str) -> bool {
    LIBRARY_GUESTS.iter().any(|g| g.eq_ignore_ascii_case(name))
        || name.contains("%20")
        || (looks_like_bundle_id(name, 3, true) && !is_apple_id(name) && !is_own_id(name) && !name.to_ascii_lowercase().starts_with("org.swift."))
}

/// 放在系统文件夹里、其实是用户自己的影片：没存到桌面的屏幕录制、QuickTime 没保存的录制、下载的动态墙纸。
/// 只认这几个位置里的单个文件，旁边的数据库和文件夹本身照旧不动。`c` 是相对家目录的各级名字。
fn is_stray_video(c: &[&[u8]]) -> bool {
    let at = |dir: &[&str]| c.len() == dir.len() + 1 && dir.iter().zip(c).all(|(d, x)| eq_ci(x, d));
    let Some(name) = c.last() else { return false };
    if name.starts_with(b".") {
        return false;
    }
    let video = kinds::type_class(name, false) == kinds::TC_VIDEO;
    (video && (at(&["Library", "Application Support", "com.apple.replayd"]) || at(&["Library", "Application Support", "com.apple.wallpaper", "aerials", "videos"])))
        || at(&["Library", "Containers", "com.apple.QuickTimePlayerX", "Data", "Library", "Autosave Information"])
}

/// 应用开着时也能单独移走的内容：影片、图片、录音、文稿、压缩包。数据库、设置这类文件不算。
fn is_user_content(name: &[u8]) -> bool {
    use kinds::{TC_ARCHIVE, TC_AUDIO, TC_DOC, TC_IMAGE, TC_VIDEO};
    !name.starts_with(b".") && matches!(kinds::type_class(name, false), TC_VIDEO | TC_IMAGE | TC_AUDIO | TC_DOC | TC_ARCHIVE)
}

/// 开头是不是 10 位的开发者团队编号（`UBF8T346G9.Office`）。
pub fn split_team(s: &str) -> Option<(&str, &str)> {
    let (t, rest) = s.split_once('.')?;
    (t.len() == 10 && !rest.is_empty() && t.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())).then_some((t, rest))
}

pub fn is_sensitive(id: &str) -> bool {
    let n = id.to_ascii_lowercase();
    SENSITIVE_WORDS.iter().any(|w| n.contains(w))
}

/// 这个应用该用厂商自己的卸载工具。
pub fn needs_vendor_uninstaller(bundle_id: &str) -> bool {
    let n = bundle_id.to_ascii_lowercase();
    VENDOR_UNINSTALLERS.iter().any(|p| n.starts_with(p))
}

// =====================================================================================
// 只看路径的规则
// =====================================================================================

/// 允许的应用目录。
#[derive(Clone, Debug)]
struct AppRoot {
    raw: Vec<u8>,
    real: Vec<u8>,
    /// 应用最深能在第几层（1 = 就在这个目录里）。
    depth: usize,
}

/// 各用途允许的根目录。`raw` 是调用方的写法，`real` 是解析过符号链接的写法。
#[derive(Clone, Debug)]
struct Roots {
    home_raw: Vec<u8>,
    home: Vec<u8>,
    apps: Vec<AppRoot>,
}

/// 绝对路径、没有 NUL、没有 `.` 和 `..`；去掉多余的斜杠，再把 `/System/Volumes/Data/...` 换回 `/...`。
fn normalize(path: &[u8]) -> Option<Vec<u8>> {
    if !path.starts_with(b"/") || path.contains(&0) {
        return None;
    }
    let mut out = Vec::with_capacity(path.len());
    for c in path.split(|&b| b == b'/').filter(|c| !c.is_empty()) {
        if c == b"." || c == b".." {
            return None;
        }
        out.push(b'/');
        out.extend_from_slice(c);
    }
    if out.is_empty() {
        out.push(b'/');
    }
    Some(if within_ci(&out, walk::DATA_ROOT.as_bytes()) { walk::to_system_path(walk::firmlinks(), &out) } else { out })
}

fn strip_root<'a>(path: &'a [u8], root: &[u8]) -> Option<&'a [u8]> {
    within_ci(path, root).then(|| {
        let rest = &path[root.len()..];
        rest.strip_prefix(b"/").unwrap_or(rest)
    })
}

fn comps(rel: &[u8]) -> Vec<&[u8]> {
    rel.split(|&b| b == b'/').filter(|c| !c.is_empty()).collect()
}

fn is_system_path(path: &[u8]) -> bool {
    SYSTEM_ROOTS.iter().any(|r| within_ci(path, r.as_bytes()))
}

/// 只看路径判断能不能移，不做任何 I/O。`path` 是 [`normalize`] 过、以真实根目录开头的写法。
fn classify(roots: &Roots, purpose: Purpose, path: &[u8]) -> Result<(), Refusal> {
    if std::str::from_utf8(path).is_err() {
        return Err(Refusal::LossyName);
    }
    // 假家目录常常就在 /private/tmp 下，家目录里面的东西不算系统文件。
    let at_home = [&roots.home, &roots.home_raw].iter().any(|h| within_ci(path, h));
    let outside = if is_system_path(path) && !at_home { Refusal::System } else { Refusal::OutsideScope };
    if purpose == Purpose::Uninstall {
        let Some((root, rel)) = roots.apps.iter().find_map(|r| Some((r, strip_root(path, &r.real)?))) else { return Err(outside) };
        let c = comps(rel);
        let Some((last, above)) = c.split_last() else { return Err(Refusal::OutsideScope) };
        if above.iter().any(|x| kinds::is_package_dir(x, 0)) {
            return Err(Refusal::InPackage);
        }
        if c.len() > root.depth || !is_app_name(last) {
            return Err(Refusal::OutsideScope);
        }
        return Ok(());
    }
    let Some(rel) = strip_root(path, &roots.home) else { return Err(outside) };
    let c = comps(rel);
    if c.is_empty() {
        return Err(Refusal::StandardFolder);
    }
    scope(purpose, &c)?;
    home_rules(purpose, &c)
}

fn is_app_name(name: &[u8]) -> bool {
    name.len() > 4 && name[name.len() - 4..].eq_ignore_ascii_case(b".app")
}

fn text(b: &[u8]) -> &str {
    std::str::from_utf8(b).unwrap_or("")
}

/// 第 5 条：这个用途允许的范围。`c` 是相对家目录的各级名字。
fn scope(purpose: Purpose, c: &[&[u8]]) -> Result<(), Refusal> {
    let in_library = eq_ci(c[0], "Library");
    match purpose {
        // 启动项要先停掉再移 plist，只能在「开机自启」和卸载里做。
        Purpose::Files if in_library && c.len() > 2 && eq_ci(c[1], "LaunchAgents") => Err(Refusal::OutsideScope),
        Purpose::Files => Ok(()),
        // 工程至少在家目录下的第二层；资源库和点开头的文件夹里没有。第一层的总文件夹留给 home_rules 说原因。
        Purpose::Video => {
            let ok = !in_library && !c[0].starts_with(b".") && (c.len() >= 2 || is_top_folder(c[0]));
            ok.then_some(()).ok_or(Refusal::OutsideScope)
        }
        Purpose::Uninstall => Err(Refusal::OutsideScope),
        Purpose::Agents => {
            let ok = in_library && c.len() == 3 && eq_ci(c[1], "LaunchAgents") && strip_suffix_ci(text(c[2]), ".plist").is_some_and(|s| !s.is_empty());
            ok.then_some(()).ok_or(Refusal::OutsideScope)
        }
        Purpose::Leftovers | Purpose::Reset | Purpose::Orphans => {
            if !in_library || c.len() < 3 {
                return Err(Refusal::OutsideScope);
            }
            let (leaf, dir) = (c[c.len() - 1], &c[1..c.len() - 1]);
            let allowed = |l: &&Location| match purpose {
                Purpose::Reset => l.reset,
                Purpose::Orphans => l.orphans,
                _ => true,
            };
            if let Some(l) = LOCATIONS.iter().filter(allowed).find(|l| l.matches_dir(dir)) {
                let Some(stem) = l.stem(text(leaf)) else { return Err(Refusal::OutsideScope) };
                // 无主残留只认反向域名；其他用途里，不按名字查找的位置也必须是 id 的样子。
                // 启动项认的是 label，文件名可以随便起。
                let ok = l.kind == "launch_agent"
                    || match purpose {
                        Purpose::Orphans => looks_like_bundle_id(stem, 3, false),
                        _ => l.by_name || looks_like_bundle_id(stem, 2, true),
                    };
                return ok.then_some(()).ok_or(Refusal::OutsideScope);
            }
            // <厂商>/<产品>
            let nested = purpose != Purpose::Orphans
                && dir.len() == 2
                && LOCATIONS.iter().filter(allowed).any(|l| l.nested && l.matches_dir(&dir[..1]));
            nested.then_some(()).ok_or(Refusal::OutsideScope)
        }
    }
}

fn is_top_folder(name: &[u8]) -> bool {
    STANDARD_FOLDERS.iter().any(|s| eq_ci(name, s)) || is_projects_folder(name)
}

/// 第 7–12 条，对家目录里的路径。
fn home_rules(purpose: Purpose, c: &[&[u8]]) -> Result<(), Refusal> {
    let n = c.len();
    if n == 1 && is_top_folder(c[0]) {
        return Err(if STANDARD_FOLDERS.iter().any(|s| eq_ci(c[0], s)) { Refusal::StandardFolder } else { Refusal::ProjectsFolder });
    }
    if eq_ci(c[0], "Library") {
        library_rules(purpose, c)?;
    }
    if CREDENTIALS.iter().any(|cred| n >= cred.len() && cred.iter().zip(c).all(|(x, p)| eq_ci(p, x))) {
        return Err(Refusal::Credentials);
    }
    if c.iter().any(|x| kinds::is_managed_library(x)) {
        return Err(Refusal::ManagedLibrary);
    }
    if c[..n - 1].iter().any(|x| kinds::is_package_dir(x, 0)) {
        return Err(Refusal::InPackage);
    }
    if eq_ci(c[0], ".Trash") {
        return Err(Refusal::InTrash);
    }
    if c.iter().any(|x| eq_ci(x, ".git")) {
        return Err(Refusal::RepoData);
    }
    Ok(())
}

fn library_rules(purpose: Purpose, c: &[&[u8]]) -> Result<(), Refusal> {
    let n = c.len();
    if n < 2 {
        return Err(Refusal::Protected);
    }
    let l1 = text(c[1]);
    if n == 2 {
        return match () {
            _ if purpose == Purpose::Files && is_library_guest(l1) => Ok(()),
            _ if LIBRARY_SHELVES.iter().any(|s| eq_ci(c[1], s)) => Err(Refusal::StandardFolder),
            _ => Err(Refusal::Protected),
        };
    }
    if purpose == Purpose::Files && is_stray_video(c) {
        return Ok(());
    }
    // 残留里的 Cookies/<id>.binarycookies 是例外（位置和后缀已经在 scope 里核对过）。
    let cookie_file = eq_ci(c[1], "Cookies") && matches!(purpose, Purpose::Leftovers | Purpose::Reset | Purpose::Orphans);
    if is_apple_id(l1) || (!cookie_file && PROTECTED_LIBRARY.iter().any(|s| eq_ci(c[1], s))) {
        return Err(Refusal::Protected);
    }
    if eq_ci(c[1], "Mobile Documents") {
        return mobile_documents(&c[2..]);
    }
    let l2 = text(c[2]);
    if is_apple_id(l2) || is_own_id(strip_suffix_ci(l2, ".plist").unwrap_or(l2)) || is_apple_owned_name(l2) {
        return Err(Refusal::Protected);
    }
    // 名字是一串 UUID 的沙盒容器（iPhone App 和一些系统服务），看不出是谁的：整个不动，里面的文件可以。
    if n <= 4 && (eq_ci(c[1], "Containers") || eq_ci(c[1], "Group Containers")) && is_uuid(l2) {
        return Err(Refusal::Protected);
    }
    if eq_ci(c[1], "Preferences") && eq_ci(c[2], "ByHost") {
        // ByHost 文件夹本身，和里面 Apple 的那些。
        let l3 = c.get(3).map(|x| text(x)).unwrap_or("com.apple");
        if is_apple_id(l3) || is_own_id(l3) || is_apple_owned_name(l3) {
            return Err(Refusal::Protected);
        }
    }
    Ok(())
}

/// iCloud 云盘。`c` 从各个 App 的容器名开始。
fn mobile_documents(c: &[&[u8]]) -> Result<(), Refusal> {
    // 容器本身，以及 App 容器里固定的 Documents 文件夹。
    if c.len() == 1 || (c.len() == 2 && eq_ci(c[1], "Documents")) {
        return Err(Refusal::Protected);
    }
    if eq_ci(c[1], ".Trash") {
        return Err(Refusal::InTrash);
    }
    // 打开「桌面与文稿」同步时，这里有指向 ~/Desktop 的链接。
    if c.len() == 2 && STANDARD_FOLDERS.iter().any(|s| eq_ci(c[1], s)) {
        return Err(Refusal::StandardFolder);
    }
    Ok(())
}

/// 只按路径判断一个家目录里的文件能不能加入移走篮（用途是 `files`），不做任何 I/O。
/// 给空间树的 actionable 位用；这只是界面提示，真正移动前仍要过 [`check`]。
/// `home` 是真实家目录（和树里的路径同一种写法）。
pub fn static_verdict(home: &[u8], path: &[u8]) -> bool {
    let Some(p) = normalize(path) else { return false };
    let Some(home) = normalize(home) else { return false };
    let roots = Roots { home_raw: Vec::new(), home, apps: Vec::new() };
    classify(&roots, Purpose::Files, &p).is_ok()
}

/// 界面要说明「为什么不能加入移走篮」时用：只按路径给出拒绝原因（用途是 `files`），不做任何 I/O。能移时是 None。
pub fn static_reason(home: &str, path: &str) -> Option<Refusal> {
    static_refusal(Path::new(home), Purpose::Files, Path::new(path))
}

/// 某个用途下，家目录里的一个路径按路径规则会不会被拒绝（不做 I/O）。
/// 查找残留时用它过滤：列出来的一定是 [`check`] 的路径规则也认可的。
pub fn static_refusal(home: &Path, purpose: Purpose, path: &Path) -> Option<Refusal> {
    let Some(p) = normalize(path.as_os_str().as_bytes()) else { return Some(Refusal::NotAbsolute) };
    let Some(home) = normalize(home.as_os_str().as_bytes()) else { return Some(Refusal::OutsideScope) };
    classify(&Roots { home_raw: Vec::new(), home, apps: Vec::new() }, purpose, &p).err()
}

// =====================================================================================
// 请求和结果
// =====================================================================================

#[derive(Debug, Default, Deserialize)]
pub struct CheckRequest {
    pub home: Option<String>,
    pub purpose: Option<Purpose>,
    #[serde(default)]
    pub items: Vec<CheckItem>,
    /// 重影文件：每组的全部成员。整个包（两个一样的 .app）也可以是一组。
    pub keep_groups: Option<Vec<Vec<KeepMember>>>,
    pub running_bundle_paths: Option<Vec<String>>,
    pub running_bundle_ids: Option<Vec<String>>,
    pub self_bundle: Option<String>,
    /// 只在 `uninstall`、`leftovers` 里有效：卸载流程接着就会停掉的启动项程序（可执行文件路径）。
    /// 它们常驻着、用户没法自己退出，所以不算「正在运行」。
    pub stopping_programs: Option<Vec<String>>,
    /// 应用目录，只在假家目录模式下有效；家目录是真的时忽略。
    pub app_roots: Option<Vec<String>>,
    /// 测试用：假装这些路径上挂着别的卷。
    #[cfg(feature = "test-hooks")]
    #[serde(skip)]
    pub fake_mounts: Vec<String>,
}

/// 扫描时看到的一项。`dev`、`ino` 必须有，否则没法确认还是不是同一个东西。
#[derive(Clone, Debug, Default, Deserialize)]
pub struct CheckItem {
    #[serde(default)]
    pub path: String,
    pub dev: Option<i64>,
    pub ino: Option<u64>,
    pub bytes: Option<i64>,
    pub files: Option<i64>,
    pub bundle_id: Option<String>,
    /// 可选：给了就要求文件的逻辑大小和修改时间也没变。
    pub len: Option<i64>,
    pub mtime: Option<i64>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct KeepMember {
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub dev: i64,
    #[serde(default)]
    pub ino: u64,
    #[serde(default)]
    pub len: i64,
    #[serde(default)]
    pub mtime: i64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Passed {
    /// 和请求里的写法一样，界面用它对回候选项。
    pub path: String,
    pub dev: u64,
    pub ino: u64,
    pub is_dir: bool,
    /// icloud | app_data | app_open | tool_home | large_tree | hardlinked | clone_shared
    pub warn: Vec<&'static str>,
    /// 磁盘上的真实写法，和 `path` 不同时才有（大小写、`/tmp` 这类）。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub real: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Refused {
    pub path: String,
    pub code: &'static str,
    pub reason: String,
    /// `in_use`、`running` 时：是哪个程序。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub by: Option<String>,
}

/// 已经包含在另一个选中的文件夹里，不用单独移。
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Covered {
    pub path: String,
    pub by: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct CheckResult {
    pub ok: Vec<Passed>,
    pub refused: Vec<Refused>,
    pub covered: Vec<Covered>,
}

// =====================================================================================
// 对着磁盘核对
// =====================================================================================

struct Fail {
    why: Refusal,
    by: Option<String>,
    who: Who,
}

/// `running` 时，正在运行的是谁。
#[derive(Clone, Copy, PartialEq, Eq)]
enum Who {
    /// 就是要移的这个应用。
    Itself,
    /// 这个应用包里的后台程序，应用自己没开着。
    Helper,
    /// 要移的文件夹里的某个程序。
    Inside,
}

impl Fail {
    fn by(why: Refusal, name: String, who: Who) -> Fail {
        Fail { why, by: Some(name), who }
    }

    fn reason(&self) -> String {
        match (&self.by, self.who) {
            (Some(name), Who::Helper) => format!("它的后台程序 {name} 还在运行，请先退出"),
            (Some(name), Who::Inside) => format!("里面的 {name} 正在运行，请先退出它"),
            (by, _) => self.why.text(by.as_deref()),
        }
    }
}

impl From<Refusal> for Fail {
    fn from(why: Refusal) -> Fail {
        Fail { why, by: None, who: Who::Itself }
    }
}

/// 通过了单项核对的一项。
struct Vetted {
    /// `items` 里的下标。
    at: usize,
    real: Vec<u8>,
    md: Metadata,
    /// 有程序随时可能在写它（应用开着时的数据、屏幕录制）：里面开着的文件不管多小都算占用。
    strict: bool,
}

struct Checker<'a> {
    purpose: Purpose,
    roots: Roots,
    /// 根目录（真实写法）→ 设备号。
    devs: HashMap<Vec<u8>, u64>,
    uid: u32,
    mounts: Vec<Vec<u8>>,
    running_paths: Vec<Vec<u8>>,
    running_ids: HashSet<String>,
    /// 接着就会停掉的启动项程序。
    stopping: Vec<Vec<u8>>,
    /// Gleam 自己：应用包和正在运行的可执行文件。
    own: Vec<Vec<u8>>,
    procs: Vec<procs::Proc>,
    /// 祖先目录 → 能不能从它下面经过。几千项常常在同一个文件夹里，只查一次。
    ancestors: RefCell<HashMap<Vec<u8>, Option<Refusal>>>,
    /// 还能往文件夹里读多少个子文件夹。用完了就只看第一层。
    look: Cell<usize>,
    req: &'a CheckRequest,
}

fn as_path(b: &[u8]) -> &Path {
    Path::new(OsStr::from_bytes(b))
}

fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// 当前用户在系统里登记的家目录（不看 HOME 环境变量），真实写法。
pub(crate) fn account_home() -> Option<PathBuf> {
    util::account_home()?.canonicalize().ok()
}

/// `home` 就是当前用户真正的家目录（不是演示用的假家目录）。
pub(crate) fn is_account_home(home: &Path) -> bool {
    match (home.canonicalize(), account_home()) {
        (Ok(a), Some(b)) => normalize(a.as_os_str().as_bytes()) == normalize(b.as_os_str().as_bytes()),
        _ => false,
    }
}

/// 错误 → 拒绝原因。
fn io_refusal(e: &std::io::Error) -> Refusal {
    match e.raw_os_error() {
        Some(libc::ENOENT) | Some(libc::ENOTDIR) => Refusal::Missing,
        Some(libc::ELOOP) => Refusal::SymlinkInPath,
        _ => Refusal::Denied,
    }
}

impl<'a> Checker<'a> {
    fn new(req: &'a CheckRequest, purpose: Purpose) -> Result<Checker<'a>, String> {
        let home = req.home.as_ref().map(PathBuf::from).unwrap_or_else(util::home_dir);
        util::check_home(&home)?;
        let bytes = |p: &Path| normalize(p.as_os_str().as_bytes()).ok_or_else(|| format!("家目录不对：{}", home.display()));
        let home_real = bytes(&home.canonicalize().map_err(|e| format!("家目录无法解析：{e}"))?)?;
        let home_raw = bytes(&home)?;
        let real = is_account_home(&home);

        let mut apps = Vec::new();
        let mut add = |raw: &Path, depth: usize| {
            let Some(raw) = normalize(raw.as_os_str().as_bytes()) else { return };
            let Some(real) = as_path(&raw).canonicalize().ok().and_then(|p| normalize(p.as_os_str().as_bytes())) else { return };
            apps.push(AppRoot { raw, real, depth });
        };
        let own_apps = home.join("Applications");
        match &req.app_roots {
            // 假家目录才听调用方的，而且不能指向系统位置（家目录自己常常就在 /private/tmp 下，所以先看是不是在家目录里）。
            Some(list) if !real => {
                for r in list {
                    add(Path::new(r), 3);
                }
                apps.retain(|a| within_ci(&a.real, &home_real) || !(is_system_path(&a.real) || within_ci(&a.real, b"/Applications") || a.real == b"/"));
            }
            _ => {
                if real {
                    add(Path::new("/Applications"), 2);
                }
                add(&own_apps, 3);
            }
        }

        let paths = |v: &Option<Vec<String>>| -> Vec<Vec<u8>> {
            v.iter().flatten().filter_map(|p| normalize(p.as_bytes())).filter(|p| p != b"/").collect()
        };
        let mut own: Vec<Vec<u8>> = req.self_bundle.iter().filter_map(|p| normalize(p.as_bytes())).filter(|p| p != b"/").collect();
        own.extend(std::env::current_exe().ok().and_then(|p| p.canonicalize().ok()).and_then(|p| normalize(p.as_os_str().as_bytes())));
        let stopping = match purpose {
            Purpose::Uninstall | Purpose::Leftovers => req.stopping_programs.iter().flatten().map(|p| procs::real_bytes(p)).collect(),
            _ => Vec::new(),
        };
        let roots = Roots { home_raw, home: home_real, apps };
        let devs = std::iter::once(&roots.home)
            .chain(roots.apps.iter().map(|a| &a.real))
            .filter_map(|r| Some((r.clone(), std::fs::metadata(as_path(r)).ok()?.dev())))
            .collect();
        #[allow(unused_mut)]
        let mut mounts = mount_points();
        #[cfg(feature = "test-hooks")]
        mounts.extend(req.fake_mounts.iter().filter_map(|p| normalize(p.as_bytes())));
        Ok(Checker {
            purpose,
            devs,
            roots,
            uid: unsafe { libc::getuid() },
            mounts,
            running_paths: paths(&req.running_bundle_paths),
            stopping,
            running_ids: req.running_bundle_ids.iter().flatten().map(|s| s.to_ascii_lowercase()).collect(),
            own,
            procs: procs::processes(),
            ancestors: RefCell::new(HashMap::new()),
            look: Cell::new(LOOK_INSIDE_TOTAL),
            req,
        })
    }

    /// 把请求里的路径换成「真实根目录 + 其余部分」。返回 (根目录, 路径)。
    fn locate(&self, path: &[u8]) -> Option<(&[u8], Vec<u8>)> {
        let join = |root: &[u8], rel: &[u8]| {
            let mut v = root.to_vec();
            if !rel.is_empty() {
                v.push(b'/');
                v.extend_from_slice(rel);
            }
            v
        };
        let pairs: Vec<(&[u8], &[u8])> = if self.purpose == Purpose::Uninstall {
            self.roots.apps.iter().map(|a| (&a.raw[..], &a.real[..])).collect()
        } else {
            vec![(&self.roots.home_raw, &self.roots.home)]
        };
        pairs.into_iter().find_map(|(raw, real)| {
            let rel = strip_root(path, real).or_else(|| strip_root(path, raw))?;
            Some((real, join(real, rel)))
        })
    }

    /// 根目录以下的每一级祖先：必须是真目录，不是符号链接、包、挂载点，也没上锁。
    fn check_ancestors(&self, root: &[u8], path: &[u8]) -> Result<(), Refusal> {
        let dev = self.devs.get(root).copied().ok_or(Refusal::Denied)?;
        let parent_len = path.iter().rposition(|&b| b == b'/').unwrap_or(0);
        let mut end = root.len();
        while end < parent_len {
            end = path[end + 1..].iter().position(|&b| b == b'/').map_or(path.len(), |i| end + 1 + i);
            let dir = &path[..end];
            let cached = self.ancestors.borrow().get(dir).copied();
            let verdict = cached.unwrap_or_else(|| {
                let v = check_dir(dir, dev).err();
                self.ancestors.borrow_mut().insert(dir.to_vec(), v);
                v
            });
            if let Some(r) = verdict {
                return Err(r);
            }
        }
        Ok(())
    }

    fn vet(&self, at: usize) -> Result<Vetted, Fail> {
        let item = &self.req.items[at];
        // 1、2：写法。JSON 里不是合法 UTF-8 的字节在传进来时已经变成了 U+FFFD，路径对不上了。
        let path = normalize(item.path.as_bytes()).ok_or(Refusal::NotAbsolute)?;
        if item.path.contains('\u{fffd}') {
            return Err(Refusal::LossyName.into());
        }
        // 5–12：先只看路径。
        let Some((root, path)) = self.locate(&path) else {
            return Err(classify(&self.roots, self.purpose, &path).err().unwrap_or(Refusal::OutsideScope).into());
        };
        classify(&self.roots, self.purpose, &path)?;
        // 3：祖先里没有符号链接。
        self.check_ancestors(root, &path)?;
        // 4：还在，而且就是扫描时的那一个。
        let md = std::fs::symlink_metadata(as_path(&path)).map_err(|e| io_refusal(&e))?;
        self.check_identity(item, &md)?;
        // 用磁盘上的真实写法再过一遍路径规则。
        let real = real_path(&path, &md)?;
        if strip_root(&real, root).is_none() {
            return Err(Refusal::SymlinkInPath.into());
        }
        if real != path {
            classify(&self.roots, self.purpose, &real)?;
        }
        // 11：别的磁盘，或者下面挂着别的磁盘。
        if Some(&md.dev()) != self.devs.get(root) || self.mounts.iter().any(|m| within_ci(m, &real)) {
            return Err(Refusal::Mount.into());
        }
        if md.st_flags() & sys::SF_DATALESS != 0 {
            return Err(Refusal::CloudOnly.into());
        }
        // 13：Gleam 自己、正在运行的应用。里面装着它们的文件夹也算。
        if self.own.iter().any(|o| within_ci(&real, o) || within_ci(o, &real)) {
            return Err(Refusal::SelfApp.into());
        }
        let strict = self.check_running(item, &real, &md)?;
        // 14：卸载专用。
        if self.purpose == Purpose::Uninstall {
            self.check_uninstall(item, &real, &md)?;
        }
        // 15：标志、归属、能不能写。
        self.check_flags(&real, &md)?;
        if matches!(self.purpose, Purpose::Files | Purpose::Video) && md.is_dir() {
            self.check_contents(&real)?;
        }
        let stray = self.purpose == Purpose::Files && is_stray_video(&comps(strip_root(&real, &self.roots.home).unwrap_or_default()));
        Ok(Vetted { at, real, md, strict: strict || stray })
    }

    fn check_identity(&self, item: &CheckItem, md: &Metadata) -> Result<(), Refusal> {
        let same = item.dev.is_some_and(|d| d as u32 == md.dev() as u32) && item.ino.is_some_and(|i| i != 0 && i == md.ino());
        let content = !md.is_file() || (item.len.is_none_or(|l| l as u64 == md.len()) && item.mtime.is_none_or(|t| t == md.mtime()));
        (same && content).then_some(()).ok_or(Refusal::Changed)
    }

    fn is_stopping(&self, p: &procs::Proc) -> bool {
        self.stopping.iter().any(|s| s.eq_ignore_ascii_case(&p.path))
    }

    /// 返回 `true`：它属于一个正开着的应用，但可以单独移走（见 [`Checker::movable_while_open`]）。
    fn check_running(&self, item: &CheckItem, real: &[u8], md: &Metadata) -> Result<bool, Fail> {
        if let Some(p) = self.running_paths.iter().find(|p| within_ci(real, p) || within_ci(p, real)) {
            let who = if p.len() > real.len() { Who::Inside } else { Who::Itself };
            return Err(Fail::by(Refusal::Running, procs::display_name(p), who));
        }
        // 应用自己的程序在 Contents/MacOS 里；先认它，再认后台助手。
        let main = [real, b"/Contents/MacOS"].concat();
        let mut running = self.procs.iter().filter(|p| within_ci(&p.path, real) && !self.is_stopping(p));
        if let Some(first) = running.next() {
            return Err(if !is_app_name(real) {
                let who = if first.path.len() == real.len() { Who::Itself } else { Who::Inside };
                Fail::by(Refusal::Running, first.display(), who)
            } else if within_ci(&first.path, &main) || running.any(|p| within_ci(&p.path, &main)) {
                Fail::by(Refusal::Running, first.display(), Who::Itself)
            } else {
                Fail::by(Refusal::Running, first.name(), Who::Helper)
            });
        }
        let c = comps(strip_root(real, &self.roots.home).unwrap_or_default());
        // 启动项的 id 正在运行是常态（移之前会先停掉它）。
        if self.purpose == Purpose::Agents || real_is_agent(&c) || self.running_ids.is_empty() {
            return Ok(false);
        }
        let mut ids: Vec<String> = Vec::new();
        // 应用自己的数据（~/Library/<位置>/<id>）和它里面的东西。规格只点名了 Containers，
        // 其他位置同理：运行中被抽走数据，应用可能会写坏或者丢东西。
        if c.first().is_some_and(|x| eq_ci(x, "Library")) {
            for l in LOCATIONS {
                let k = 1 + l.dir.split('/').count();
                if c.len() > k && l.matches_dir(&c[1..k]) {
                    ids.extend(l.stem(text(c[k])).map(|s| s.to_ascii_lowercase()));
                }
            }
        }
        if self.purpose != Purpose::Files {
            ids.extend(item.bundle_id.iter().map(|s| s.to_ascii_lowercase()));
        }
        match ids.iter().find(|id| self.running_ids.contains(*id)) {
            Some(_) if self.movable_while_open(real, &c, md) => Ok(true),
            Some(id) => Err(Fail::by(Refusal::Running, id.clone(), Who::Itself)),
            None => Ok(false),
        }
    }

    /// 应用开着时，它的数据里哪些仍然可以由用户自己挑走：缓存里的东西，以及影片、图片、文稿这类内容
    /// （聊天软件存下的视频），或者里面全是这类内容的文件夹。数据库、设置照旧要先退出应用。
    /// 正开着的文件由 [`Checker::in_use`] 再拦一次。
    fn movable_while_open(&self, real: &[u8], c: &[&[u8]], md: &Metadata) -> bool {
        // 应用自己的那一层（~/Library/<位置>/<id>）整个不行，只能是里面的。
        if self.purpose != Purpose::Files || c.len() < 4 {
            return false;
        }
        eq_ci(c[1], "Caches") || (md.is_file() && is_user_content(c[c.len() - 1])) || (md.is_dir() && self.only_user_content(real))
    }

    /// 文件夹里（包括下面各层）全是用户内容，而且至少有一个。太大、读不了的，一律当作不是。
    fn only_user_content(&self, dir: &[u8]) -> bool {
        let mut stack = vec![as_path(dir).to_path_buf()];
        let (mut folders, mut found) = (0, false);
        while let Some(d) = stack.pop() {
            folders += 1;
            if folders > LOOK_INSIDE {
                return false;
            }
            let Ok(list) = walk::list_children(&d) else { return false };
            for ch in list {
                match ch.kind {
                    KIND_DIR => stack.push(d.join(OsStr::from_bytes(&ch.name))),
                    KIND_FILE if is_user_content(&ch.name) => found = true,
                    KIND_FILE if ch.name == b".DS_Store" => {}
                    _ => return false,
                }
            }
        }
        found
    }

    fn check_uninstall(&self, item: &CheckItem, real: &[u8], md: &Metadata) -> Result<(), Refusal> {
        if !md.is_dir() {
            return Err(Refusal::OutsideScope);
        }
        let id = item.bundle_id.as_deref().unwrap_or_default();
        if is_apple_id(id) || md.st_flags() & sys::SF_RESTRICTED != 0 {
            return Err(Refusal::AppleApp);
        }
        if is_own_id(id) {
            return Err(Refusal::SelfApp);
        }
        if needs_vendor_uninstaller(id) {
            return Err(Refusal::VendorUninstaller);
        }
        if !looks_like_bundle_id(id, 2, true) {
            return Err(Refusal::NoBundleId);
        }
        // 属于别人的应用就算目录碰巧可写，里面的东西也清不掉。
        if md.uid() != self.uid || !writable(real) || !writable(parent_of(real)) {
            return Err(Refusal::NeedsAdmin);
        }
        Ok(())
    }

    fn check_flags(&self, real: &[u8], md: &Metadata) -> Result<(), Refusal> {
        let f = md.st_flags();
        if f & (sys::SF_IMMUTABLE | sys::SF_APPEND | sys::SF_RESTRICTED | sys::SF_NOUNLINK) != 0 {
            return Err(Refusal::Protected);
        }
        if f & (sys::UF_IMMUTABLE | sys::UF_APPEND) != 0 {
            return Err(Refusal::Locked);
        }
        if md.uid() != self.uid {
            return Err(Refusal::NotOwner);
        }
        if !writable(parent_of(real)) {
            return Err(Refusal::Denied);
        }
        Ok(())
    }

    /// 整个文件夹要移走时，看它里面有没有单独不能动的东西：密钥目录、照片等资料库。
    fn check_contents(&self, real: &[u8]) -> Result<(), Refusal> {
        let c = comps(strip_root(real, &self.roots.home).unwrap_or_default());
        for cred in CREDENTIALS.iter().filter(|x| x.len() > c.len()) {
            if c.iter().zip(*cred).all(|(p, x)| eq_ci(p, x)) {
                let p = cred.iter().fold(as_path(&self.roots.home).to_path_buf(), |d, x| d.join(x));
                if p.symlink_metadata().is_ok() {
                    return Err(Refusal::Credentials);
                }
            }
        }
        if kinds::is_package_dir(c.last().copied().unwrap_or_default(), 0) {
            return Ok(());
        }
        // 一层层往下找，读的文件夹有上限：只为不让「照片图库」跟着外面的文件夹一起走。
        // 文件夹太多、没找完的，动手之前量大小时会全部走一遍（walk::Measured::library），那时再拦。
        // 读不了的不拦：移动它不需要读它。list_children 不会触发云端下载。
        let mut left = LOOK_INSIDE.min(self.look.get()).max(1);
        let mut level = vec![as_path(real).to_path_buf()];
        let mut verdict = Ok(());
        'look: while !level.is_empty() {
            let mut next = Vec::new();
            for d in level {
                if left == 0 {
                    break 'look;
                }
                left -= 1;
                self.look.set(self.look.get().saturating_sub(1));
                for ch in walk::list_children(&d).unwrap_or_default() {
                    if kinds::is_managed_library(&ch.name) {
                        verdict = Err(Refusal::ManagedLibrary);
                        break 'look;
                    }
                    // 隐藏文件夹和依赖目录里不会有资料库。
                    if ch.kind == KIND_DIR && !ch.name.starts_with(b".") && ch.name != b"node_modules" {
                        next.push(d.join(OsStr::from_bytes(&ch.name)));
                    }
                }
            }
            level = next;
        }
        verdict
    }

    /// 第 16 条：≥64 MB 的文件正被打开着。文件夹看的是里面这么大的文件，还有谁正在里面干活。
    fn in_use(&self, list: &[Vetted]) -> HashMap<usize, String> {
        if self.purpose == Purpose::Agents {
            return HashMap::new();
        }
        // 文件夹一律查：所有目标只翻一遍进程，多几个目标不多花时间；稀疏文件占用小、逻辑大小大，不能按占用跳过。
        let big = |v: &Vetted| v.md.is_dir() || (v.md.is_file() && v.md.len().max(v.md.blocks() * 512) >= IN_USE_MIN);
        let wanted: Vec<&Vetted> = list.iter().filter(|v| big(v)).collect();
        let targets: Vec<(usize, OpenTarget)> = wanted.iter().filter_map(|v| Some((v.at, OpenTarget::stat(as_path(&v.real))?))).collect();
        let asked: Vec<OpenTarget> = targets.iter().map(|(_, t)| t.clone()).collect();
        let mut out = HashMap::new();
        for h in procs::open_holders(&asked, IN_USE_MIN).iter().filter(|h| !self.is_stopping(&h.proc)) {
            out.entry(targets[h.target].0).or_insert_with(|| h.proc.display());
        }
        let (at, strict): (Vec<usize>, Vec<OpenTarget>) =
            list.iter().filter(|v| v.strict).filter_map(|v| Some((v.at, OpenTarget::stat(as_path(&v.real))?))).unzip();
        for h in procs::open_holders(&strict, 0) {
            out.entry(at[h.target]).or_insert_with(|| h.proc.display());
        }
        // 有程序正停在这个文件夹里干活，例如从源码文件夹启动的开发服务器：代码早就读进内存了，查打开的文件看不出来。
        if matches!(self.purpose, Purpose::Files | Purpose::Video) {
            let dirs: Vec<&Vetted> = list.iter().filter(|v| v.md.is_dir()).collect();
            let paths: Vec<&[u8]> = dirs.iter().map(|v| &v.real[..]).collect();
            for (i, p) in procs::working_in(&paths) {
                out.entry(dirs[i].at).or_insert_with(|| p.display());
            }
        }
        out
    }

    /// 第 18 条。返回 (每组都要留一份而被拒绝的下标, 内容变过的下标, 和留下的那份共用空间的下标)。
    fn check_groups(&self, vetted: &[Vetted]) -> (HashSet<usize>, HashSet<usize>, HashSet<usize>) {
        let (mut keep_one, mut changed, mut shared) = (HashSet::new(), HashSet::new(), HashSet::new());
        let Some(groups) = &self.req.keep_groups else { return (keep_one, changed, shared) };
        // 这次请求里的全部路径：核对通过的用真实写法，其余用原样写法。
        let mut asked: Vec<Vec<u8>> = vetted.iter().map(|v| v.real.clone()).collect();
        asked.extend(self.req.items.iter().filter_map(|i| self.real_or_given(&i.path)));
        let exact: HashSet<&[u8]> = asked.iter().map(|v| &v[..]).collect();
        let by_real: HashMap<&[u8], &Vetted> = vetted.iter().map(|v| (&v.real[..], v)).collect();
        for g in groups {
            let mut survivors: Vec<Vec<u8>> = Vec::new();
            let mut wanted: Vec<&Vetted> = Vec::new();
            for m in g {
                let Some(p) = self.real_or_given(&m.path) else { continue };
                if let Some(v) = by_real.get(&p[..]) {
                    if !member_unchanged(m, &v.md, &v.real) {
                        changed.insert(v.at);
                    }
                    wanted.push(v);
                } else if !covered_by(&p, &exact) && self.survives(m, &p) {
                    survivors.push(p);
                }
            }
            if survivors.is_empty() {
                keep_one.extend(wanted.iter().map(|v| v.at));
                continue;
            }
            let kept: HashSet<u64> = survivors.iter().filter_map(|p| clone_id(p)).collect();
            shared.extend(wanted.iter().filter(|v| clone_id(&v.real).is_some_and(|c| kept.contains(&c))).map(|v| v.at));
        }
        (keep_one, changed, shared)
    }

    /// 磁盘上的真实写法；读不到时用规整过的原样写法。
    fn real_or_given(&self, path: &str) -> Option<Vec<u8>> {
        let p = normalize(path.as_bytes())?;
        let (_, p) = self.locate(&p).unwrap_or((b"", p));
        let md = std::fs::symlink_metadata(as_path(&p)).ok();
        Some(md.and_then(|md| real_path(&p, &md).ok()).unwrap_or(p))
    }

    /// 要留下的那一份真的还在：同一个文件、内容没变、不是云端占位、也不在废纸篓里。
    fn survives(&self, m: &KeepMember, path: &[u8]) -> bool {
        let Ok(md) = std::fs::symlink_metadata(as_path(path)) else { return false };
        let trash = strip_root(path, &self.roots.home).is_some_and(|r| comps(r).first().is_some_and(|c| eq_ci(c, ".Trash")));
        (md.is_file() || md.is_dir()) && !trash && md.st_flags() & sys::SF_DATALESS == 0 && member_unchanged(m, &md, path)
    }

    fn warnings(&self, v: &Vetted, shared: bool, synced: &HashMap<&'static str, bool>) -> Vec<&'static str> {
        let item = &self.req.items[v.at];
        let c = comps(strip_root(&v.real, &self.roots.home).unwrap_or_default());
        let mut w = Vec::new();
        let lib = |name: &str| c.len() > 1 && eq_ci(c[0], "Library") && eq_ci(c[1], name);
        if lib("Mobile Documents") || synced.iter().any(|(d, on)| *on && c.first().is_some_and(|x| eq_ci(x, d))) {
            w.push("icloud");
        }
        if c.len() == 2 && eq_ci(c[0], "Library") {
            w.push("tool_home");
        }
        if v.strict && !is_stray_video(&c) && !lib("Caches") {
            w.push("app_open");
        } else if lib("Containers") || lib("Group Containers") {
            w.push("app_data");
        }
        if item.files.unwrap_or(0) > LARGE_TREE_FILES as i64 || item.bytes.unwrap_or(0) > LARGE_TREE_BYTES as i64 {
            w.push("large_tree");
        }
        if v.md.is_file() && v.md.nlink() > 1 {
            w.push("hardlinked");
        }
        if shared {
            w.push("clone_shared");
        }
        w
    }
}

fn real_is_agent(c: &[&[u8]]) -> bool {
    c.len() == 3 && eq_ci(c[0], "Library") && eq_ci(c[1], "LaunchAgents")
}

/// 一级祖先目录能不能从它下面经过。
fn check_dir(dir: &[u8], dev: u64) -> Result<(), Refusal> {
    let md = std::fs::symlink_metadata(as_path(dir)).map_err(|e| io_refusal(&e))?;
    if md.file_type().is_symlink() {
        return Err(Refusal::SymlinkInPath);
    }
    if !md.is_dir() {
        return Err(Refusal::Missing);
    }
    if md.dev() != dev {
        return Err(Refusal::Mount);
    }
    if md.st_flags() & (sys::UF_IMMUTABLE | sys::UF_APPEND) != 0 {
        return Err(Refusal::Locked);
    }
    // 只靠访达标记才看得出来的包（没有扩展名）。
    if finder_flags(dir) & sys::K_HAS_BUNDLE != 0 {
        return Err(Refusal::InPackage);
    }
    Ok(())
}

fn parent_of(p: &[u8]) -> &[u8] {
    match p.iter().rposition(|&b| b == b'/') {
        Some(0) | None => b"/",
        Some(i) => &p[..i],
    }
}

fn cstr(p: &[u8]) -> Option<CString> {
    CString::new(p).ok()
}

fn writable(p: &[u8]) -> bool {
    cstr(p).is_some_and(|c| unsafe { libc::access(c.as_ptr(), libc::W_OK) } == 0)
}

/// 父目录解析成真实写法，再接上磁盘上的名字。
fn real_path(path: &[u8], md: &Metadata) -> Result<Vec<u8>, Refusal> {
    let parent = as_path(parent_of(path)).canonicalize().map_err(|e| io_refusal(&e))?;
    let mut out = normalize(parent.as_os_str().as_bytes()).ok_or(Refusal::Denied)?;
    let given = &path[parent_of(path).len()..];
    let given = given.strip_prefix(b"/").unwrap_or(given);
    let name = match disk_name(path) {
        // 硬链接有好几个名字，内核可能报出另一个：只有是同一个名字的不同写法时才采用。
        Some(n) if md.nlink() <= 1 || md.is_dir() || n.eq_ignore_ascii_case(given) => n,
        _ => given.to_vec(),
    };
    if out != b"/" {
        out.push(b'/');
    }
    out.extend_from_slice(&name);
    Ok(out)
}

/// 磁盘上的名字（不跟随符号链接）。
fn disk_name(path: &[u8]) -> Option<Vec<u8>> {
    let c = cstr(path)?;
    let mut al = libc::attrlist {
        bitmapcount: sys::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: sys::ATTR_CMN_NAME,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut buf = [0u8; 1100];
    let rc = unsafe {
        libc::getattrlist(c.as_ptr(), &mut al as *mut _ as *mut _, buf.as_mut_ptr() as *mut _, buf.len(), sys::FSOPT_NOFOLLOW as u32)
    };
    if rc != 0 {
        return None;
    }
    // u32 总长度，然后是 attrreference_t { i32 偏移（从自己算起）, u32 长度（含结尾的 NUL） }。
    let u = |i: usize| u32::from_ne_bytes(buf[i..i + 4].try_into().unwrap()) as usize;
    let (start, len) = (4 + u(4), u(8));
    let name = buf.get(start..start.checked_add(len)?)?;
    let name = &name[..name.iter().position(|&b| b == 0).unwrap_or(name.len())];
    (!name.is_empty() && !name.contains(&b'/')).then(|| name.to_vec())
}

fn xattr(path: &[u8], name: &str, buf: &mut [u8]) -> Option<usize> {
    let (p, n) = (cstr(path)?, CString::new(name).ok()?);
    let r = unsafe { libc::getxattr(p.as_ptr(), n.as_ptr(), buf.as_mut_ptr() as *mut _, buf.len(), 0, libc::XATTR_NOFOLLOW) };
    (r >= 0).then_some(r as usize)
}

fn finder_flags(path: &[u8]) -> u16 {
    let mut b = [0u8; 32];
    match xattr(path, "com.apple.FinderInfo", &mut b) {
        Some(n) if n >= 10 => u16::from_be_bytes([b[8], b[9]]),
        _ => 0,
    }
}

/// 桌面或文稿是不是在用 iCloud 同步：有文件提供程序的域标记，而且没有「已断开」标记。
fn icloud_synced(dir: &Path) -> bool {
    let mut b = [0u8; 1024];
    let p = dir.as_os_str().as_bytes();
    let has = |n: &str, b: &mut [u8]| xattr(p, n, b).is_some();
    has("com.apple.icloud.desktop", &mut b)
        || (has("com.apple.file-provider-domain-id", &mut b) && !has("com.apple.fileprovider.detached#B", &mut b))
}

/// 克隆编号；没和别人共享块时是 None。
fn clone_id(path: &[u8]) -> Option<u64> {
    let c = cstr(path)?;
    let mut al = libc::attrlist {
        bitmapcount: sys::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: sys::ATTR_CMN_RETURNED_ATTRS,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: sys::ATTR_CMNEXT_CLONEID | sys::ATTR_CMNEXT_EXT_FLAGS,
    };
    let mut buf = [0u64; 16];
    let opts = (sys::FSOPT_NOFOLLOW | sys::FSOPT_ATTR_CMN_EXTENDED) as u32;
    let size = std::mem::size_of_val(&buf);
    let rc = unsafe { libc::getattrlist(c.as_ptr(), &mut al as *mut _ as *mut _, buf.as_mut_ptr() as *mut _, size, opts) };
    if rc != 0 {
        return None;
    }
    let b = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, size) };
    let e = walk::parse_record(b).ok()?;
    (e.ext_flags & sys::EF_MAY_SHARE_BLOCKS != 0 && e.clone_id != 0).then_some(e.clone_id)
}

fn is_package(path: &[u8], md: &Metadata) -> bool {
    md.is_dir() && kinds::is_package_dir(comps(path).last().copied().unwrap_or_default(), finder_flags(path))
}

/// 还是扫描时的那一份。整个包（两个一样的 .app）的 `len` 是里面所有文件的大小之和，要重新数一遍。
fn member_unchanged(m: &KeepMember, md: &Metadata, path: &[u8]) -> bool {
    m.dev as u32 == md.dev() as u32
        && m.ino == md.ino()
        && m.mtime == md.mtime()
        && if md.is_dir() { is_package(path, md) && package_len(path) == Some(m.len as u64) } else { m.len as u64 == md.len() }
}

/// 包里所有普通文件的逻辑大小之和，和 `dupes::packages` 的算法一样。有读不到的就是 None。
fn package_len(path: &[u8]) -> Option<u64> {
    let mut sum = 0;
    let mut stack = vec![as_path(path).to_path_buf()];
    while let Some(dir) = stack.pop() {
        for ch in walk::list_children(&dir).ok()? {
            match ch.kind {
                KIND_FILE => sum += ch.len,
                KIND_DIR | KIND_PACKAGE => stack.push(dir.join(OsStr::from_bytes(&ch.name))),
                KIND_SYMLINK => {}
                _ => return None,
            }
        }
    }
    Some(sum)
}

/// `p` 在 `set` 里，或者在 `set` 里某个文件夹的下面。
fn covered_by(p: &[u8], set: &HashSet<&[u8]>) -> bool {
    let mut cur = p;
    loop {
        if set.contains(cur) {
            return true;
        }
        let up = parent_of(cur);
        if up == cur || up == b"/" {
            return false;
        }
        cur = up;
    }
}

/// 除了 `/` 以外的挂载点。
fn mount_points() -> Vec<Vec<u8>> {
    let mut v: Vec<libc::statfs> = Vec::new();
    unsafe {
        let n = libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT);
        if n <= 0 {
            return Vec::new();
        }
        v.reserve(n as usize + 8);
        let size = (v.capacity() * std::mem::size_of::<libc::statfs>()) as libc::c_int;
        let got = libc::getfsstat(v.as_mut_ptr(), size, libc::MNT_NOWAIT);
        v.set_len((got.max(0) as usize).min(v.capacity()));
    }
    v.iter()
        .filter_map(|m| {
            let p: &[u8] = unsafe { std::slice::from_raw_parts(m.f_mntonname.as_ptr() as *const u8, m.f_mntonname.len()) };
            normalize(&p[..p.iter().position(|&b| b == 0).unwrap_or(p.len())])
        })
        .filter(|p| p != b"/")
        .collect()
}

/// 核对一批要移到废纸篓的东西。只读。
pub fn check(req: &CheckRequest) -> Result<CheckResult, String> {
    let purpose = req.purpose.ok_or("缺少 purpose")?;
    let ck = Checker::new(req, purpose)?;
    let mut verdicts: Vec<Option<Fail>> = Vec::with_capacity(req.items.len());
    let mut vetted: Vec<Vetted> = Vec::new();
    for at in 0..req.items.len() {
        match ck.vet(at) {
            Ok(v) => {
                vetted.push(v);
                verdicts.push(None);
            }
            Err(f) => verdicts.push(Some(f)),
        }
    }
    for (at, name) in ck.in_use(&vetted) {
        verdicts[at] = Some(Fail::by(Refusal::InUse, name, Who::Itself));
    }
    let (keep_one, changed, shared) = ck.check_groups(&vetted);
    for at in keep_one {
        verdicts[at].get_or_insert(Refusal::KeepOne.into());
    }
    for at in changed {
        verdicts[at].get_or_insert(Refusal::Changed.into());
    }
    vetted.retain(|v| verdicts[v.at].is_none());

    // 19：选中的文件夹里面的东西不重复移；同一个路径给了两次，只算第一次。
    let mut out = CheckResult::default();
    let mut first: HashMap<&[u8], usize> = HashMap::new();
    for v in &vetted {
        first.entry(&v.real).or_insert(v.at);
    }
    let synced: HashMap<&'static str, bool> =
        ["Desktop", "Documents"].into_iter().map(|d| (d, icloud_synced(&as_path(&ck.roots.home).join(d)))).collect();
    for v in &vetted {
        let given = &req.items[v.at].path;
        let mut by = (first[&v.real[..]] != v.at).then_some(first[&v.real[..]]);
        // 一直找到最上面的那个：中间的也会被它带走。
        let mut up = parent_of(&v.real);
        while up != b"/" {
            by = first.get(up).copied().or(by);
            up = parent_of(up);
        }
        if let Some(b) = by {
            out.covered.push(Covered { path: given.clone(), by: req.items[b].path.clone() });
            continue;
        }
        let real = lossy(&v.real);
        out.ok.push(Passed {
            path: given.clone(),
            dev: v.md.dev(),
            ino: v.md.ino(),
            is_dir: v.md.is_dir(),
            warn: ck.warnings(v, shared.contains(&v.at), &synced),
            real: (real != *given).then_some(real),
        });
    }
    for (at, f) in verdicts.iter().enumerate() {
        if let Some(f) = f {
            let mut reason = f.reason();
            // 个人文件里可以往下走：整个文件夹不行，不等于里面的都不行。
            if purpose == Purpose::Files && f.why == Refusal::Running && f.who == Who::Inside {
                reason.push_str("；也可以点进去，单独移别的");
            }
            out.refused.push(Refused { path: req.items[at].path.clone(), code: f.why.code(), reason, by: f.by.clone() });
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn roots() -> Roots {
        let app = |p: &str, depth| AppRoot { raw: p.into(), real: p.into(), depth };
        Roots { home_raw: "/Users/demo".into(), home: "/Users/demo".into(), apps: vec![app("/Applications", 2), app("/Users/demo/Applications", 3)] }
    }

    fn verdict(purpose: Purpose, path: &str) -> Option<&'static str> {
        let p = normalize(path.as_bytes()).expect("normalize");
        classify(&roots(), purpose, &p).err().map(Refusal::code)
    }

    fn files(rel: &str) -> Option<&'static str> {
        verdict(Purpose::Files, &format!("/Users/demo/{rel}"))
    }

    #[test]
    fn normalize_rejects_relative_and_maps_firmlinks() {
        assert_eq!(normalize(b"Users/x"), None);
        assert_eq!(normalize(b"/Users/x/../y"), None);
        assert_eq!(normalize(b"/Users/./x"), None);
        assert_eq!(normalize(b"/Users/x\0y"), None);
        assert_eq!(normalize(b"//Users//x/").unwrap(), b"/Users/x");
        assert_eq!(normalize(b"/System/Volumes/Data/Users/x").unwrap(), b"/Users/x");
        assert_eq!(normalize(b"/").unwrap(), b"/");
    }

    #[test]
    fn files_scope_and_protection() {
        for ok in [
            "Documents/a.pdf", "Movies/x/y.mov", "Projects/node_modules", "Foo.app", "Library/Application Support/Foo",
            "Library/Caches/com.example.Foo", "Library/Developer/Xcode/DerivedData/X", ".config", ".config/nvim", "Pictures/x.key",
            "Library/pnpm", "Library/Python", "library/PNPM", "Library/Application%20Support", "Library/com.tencent.meeting",
            "Library/Application Support/com.apple.replayd/RPReplay_Final1798234045.mp4",
            "Library/Application Support/com.apple.wallpaper/aerials/videos/A.mov",
            "Library/Containers/com.apple.QuickTimePlayerX/Data/Library/Autosave Information/未命名.qtpxcomposition",
            "Library/Containers/com.example.Foo/Data/Documents/a.mov", "Library/Mobile Documents/com~apple~CloudDocs/a.pdf",
            "Library/Mobile Documents/com~apple~Pages/Documents/a.pages", "Library/Mobile Documents/iCloud~com~x/Documents/a",
        ] {
            assert_eq!(files(ok), None, "{ok}");
        }
        for (code, list) in [
            ("standard_folder", &["", "Desktop", "documents", "DOWNLOADS", "Library", ".Trash", "Library/Mobile Documents/com~apple~CloudDocs/Desktop",
                "Library/Caches", "Library/application support", "Library/Containers", "Library/Mobile Documents", "Library/LaunchAgents"][..]),
            ("protected", &[
                "Library/Keychains", "Library/com.apple.bluetoothuser", "Library/org.swift.swiftpm", "Library/SomethingNew", "Library/db.sqlite", "Library/dev.gleam.Gleam",
                "Library/Application Support/com.apple.replayd", "Library/Application Support/com.apple.replayd/state.db", "Library/Application Support/com.apple.replayd/a/x.mp4",
                "Library/Application Support/com.apple.replayd/.x.mp4", "Library/Application Support/com.apple.wallpaper/aerials/videos", "Library/Application Support/com.apple.wallpaper/x.mov",
                "Library/Containers/com.apple.Notes/Data/x.mp4", "Library/Containers/com.apple.QuickTimePlayerX/Data/Library/Autosave Information", "Library/Containers/com.apple.QuickTimePlayerX/Data/Library/Preferences/x",
                "Library/Keychains/login.keychain-db", "library/KEYCHAINS/x", "Library/Mail/V10/x", "Library/Cookies/com.x.y.binarycookies",
                "Library/CloudStorage/Dropbox/a.pdf", "Library/Mobile Documents/com~apple~CloudDocs", "Library/Mobile Documents/iCloud~com~x/Documents",
                "Library/Containers/com.apple.Notes/Data/x", "Library/Group Containers/group.com.apple.notes/NoteStore.sqlite",
                "Library/Group Containers/243LU875E5.groups.com.apple.podcasts/x", "Library/Application Support/com.apple.TCC/TCC.db",
                "Library/Preferences/com.apple.finder.plist", "Library/Preferences/ByHost", "Library/Preferences/ByHost/com.apple.x.plist", "Library/Preferences/.GlobalPreferences.plist",
                "Library/Application Support/dev.gleam.Gleam/journal.jsonl", "Library/Preferences/dev.gleam.Gleam.plist",
                "Library/Application Support/AddressBook/x", "Library/Application Support/CloudDocs/session/db", "Library/com.apple.bluetoothuser/x",
                "Library/Caches/CloudKit/x", "Library/Passes/x",
            ]),
            ("credentials", &[".ssh", ".SSH/id_ed25519", ".config/gcloud/x", ".aws/credentials", ".netrc", ".docker/config.json"]),
            ("managed_library", &["Pictures/Photos Library.photoslibrary", "Pictures/Photos Library.photoslibrary/originals/1", "Music/Music/Music Library.musiclibrary"]),
            ("in_package", &["Foo.app/Contents/MacOS/Foo", "VMs/Win.utm/Data/disk.qcow2"]),
            ("in_trash", &[".Trash/x", "Library/Mobile Documents/com~apple~CloudDocs/.Trash/x"]),
            ("projects_folder", &["Projects", "projects", "视频"]),
            ("repo_data", &["Projects/a/.git", "Projects/a/.GIT/objects/pack/p.pack", ".oh-my-zsh/.git"]),
            ("outside_scope", &["Library/LaunchAgents/com.x.y.plist"]),
        ] {
            for p in list {
                assert_eq!(files(p), Some(code), "{p}");
            }
        }
        for (p, code) in [("/System/Library/x", "system"), ("/usr/local/bin/x", "system"), ("/Library/Fonts/x", "system"), ("/private/tmp/x", "system"),
            ("/Users/other/x", "outside_scope"), ("/Users/demo2/x", "outside_scope"), ("/Applications/Foo.app", "outside_scope"), ("/Volumes/Disk/x", "outside_scope"), ("/", "outside_scope")] {
            assert_eq!(verdict(Purpose::Files, p), Some(code), "{p}");
        }
    }

    /// 视频模块会列的位置都放行，旁边的不放行；`files` 拒绝的它也一定拒绝。
    #[test]
    fn video_scope() {
        let v = |rel: &str| verdict(Purpose::Video, &format!("/Users/demo/{rel}"));
        for root in crate::video::DEFAULT_ROOTS {
            for rel in ["film", "film/out/frames", "film/成片/片子-v1.mp4", "film/node_modules", "film/node_modules/.cache", "film/out/.bundle", "film/v1-灯塔", "group/film/.venv"] {
                let p = format!("{root}/{rel}");
                assert_eq!((v(&p), files(&p)), (None, None), "{p}");
            }
        }
        assert_eq!(v("Work/film/out/frames"), None, "扫描根目录可以自己指定");
        for (p, code) in [
            ("Projects", "projects_folder"), ("视频", "projects_folder"), ("Movies", "standard_folder"), ("Desktop", "standard_folder"), ("", "standard_folder"),
            ("Projects/film/.git", "repo_data"), ("Projects/film/.git/HEAD", "repo_data"), ("Movies/.git", "repo_data"),
            ("raw.mp4", "outside_scope"), ("Work", "outside_scope"), (".cache/film/out", "outside_scope"), (".ssh/id", "outside_scope"),
            ("Library/Caches/com.example.Foo", "outside_scope"), ("Library/Mobile Documents/com~apple~CloudDocs/film", "outside_scope"), (".Trash/film", "outside_scope"),
            ("Movies/剪辑.imovielibrary/x", "managed_library"), ("Projects/Foo.app/Contents", "in_package"),
        ] {
            assert_eq!(v(p), Some(code), "{p}");
        }
        assert_eq!(verdict(Purpose::Video, "/Applications/Foo.app/x"), Some("outside_scope"));
        assert_eq!(verdict(Purpose::Video, "/System/Library/x"), Some("system"));
    }

    #[test]
    fn uninstall_scope() {
        let v = |p| verdict(Purpose::Uninstall, p);
        for ok in ["/Applications/Foo.app", "/applications/foo.APP", "/Applications/Utilities/Foo.app", "/Users/demo/Applications/a/b/Foo.app", "/System/Volumes/Data/Applications/Foo.app"] {
            assert_eq!(v(ok), None, "{ok}");
        }
        assert_eq!(v("/Applications"), Some("outside_scope"));
        assert_eq!(v("/Applications/Foo"), Some("outside_scope"));
        assert_eq!(v("/Applications/a/b/Foo.app"), Some("outside_scope"));
        assert_eq!(v("/Applications/Foo.app/Contents/Helper.app"), Some("in_package"));
        assert_eq!(v("/System/Applications/Music.app"), Some("system"));
        assert_eq!(v("/Users/demo/Downloads/Foo.app"), Some("outside_scope"));
        assert_eq!(v("/Users/demo/Applications/a/b/c/Foo.app"), Some("outside_scope"));
    }

    #[test]
    fn leftover_scopes() {
        let l = |purpose, rel: &str| verdict(purpose, &format!("/Users/demo/Library/{rel}"));
        use Purpose::*;
        for ok in [
            "Application Support/com.example.Foo", "Application Support/Foo", "Application Support/Google/Chrome", "Caches/com.example.Foo",
            "Logs/Foo", "Preferences/com.example.Foo.plist", "Preferences/ByHost/com.example.Foo.0A1B2C3D-0000-1111-2222-333344445555.plist",
            "Containers/com.example.Foo", "Group Containers/ABCDE12345.com.example.shared", "Application Scripts/com.example.Foo",
            "HTTPStorages/com.example.Foo.binarycookies", "WebKit/com.example.Foo", "Cookies/com.example.Foo.binarycookies",
            "Saved Application State/com.example.Foo.savedState", "LaunchAgents/com.example.Foo.helper.plist",
        ] {
            assert_eq!(l(Leftovers, ok), None, "{ok}");
        }
        for (p, code) in [
            ("Application Support", "outside_scope"), ("Containers/com.example.Foo/Data", "outside_scope"), ("Containers/Foo", "outside_scope"),
            ("Preferences/com.example.Foo", "outside_scope"), ("Preferences/ByHost", "outside_scope"), ("Preferences/ByHost/com.example.Foo.plist", "outside_scope"),
            ("Developer/com.example.Foo", "outside_scope"), ("Cookies/Cookies", "outside_scope"), ("Keychains/com.example.Foo", "outside_scope"),
            ("Preferences/com.apple.finder.plist", "protected"), ("Containers/com.apple.Notes", "protected"), ("Application Support/AddressBook", "protected"),
            ("Application Support/com.apple.TCC/x", "protected"), ("Application Support/a/b/c", "outside_scope"),
        ] {
            assert_eq!(l(Leftovers, p), Some(code), "{p}");
        }
        assert_eq!(l(Reset, "LaunchAgents/com.example.Foo.plist"), Some("outside_scope"));
        assert_eq!(l(Reset, "Caches/com.example.Foo"), None);
        for (p, code) in [
            ("Caches/com.example.Foo", Some("outside_scope")), ("Logs/com.example.Foo", Some("outside_scope")), ("Group Containers/group.com.example.x", Some("outside_scope")),
            ("Application Support/Foo", Some("outside_scope")), ("Application Support/com.example", Some("outside_scope")), ("Application Support/Google/Chrome", Some("outside_scope")),
            ("Application Support/com.example.Gone", None), ("Preferences/com.example.Gone.plist", None), ("LaunchAgents/com.example.Gone.plist", None),
            ("Containers/com.apple.Gone", Some("protected")),
        ] {
            assert_eq!(l(Orphans, p), code, "{p}");
        }
        assert_eq!(l(Agents, "LaunchAgents/com.example.Foo.plist"), None);
        assert_eq!(l(Agents, "LaunchAgents/com.apple.Foo.plist"), Some("protected"));
        assert_eq!(l(Agents, "Preferences/com.example.Foo.plist"), Some("outside_scope"));
    }

    #[test]
    fn id_rules() {
        assert!(is_apple_id("com.apple.Safari") && is_apple_id("group.com.apple.notes") && is_apple_id("243LU875E5.groups.com.apple.podcasts") && is_apple_id("COM.APPLE"));
        assert!(!is_apple_id("com.applet.x") && !is_apple_id("xcom.apple.y"));
        assert!(looks_like_bundle_id("com.example.Foo-1", 3, false) && !looks_like_bundle_id("com.example", 3, false));
        assert!(!looks_like_bundle_id("com.example.a b", 3, false) && !looks_like_bundle_id("com..x", 2, false) && !looks_like_bundle_id("-a.b.c", 3, false));
        assert!(!looks_like_bundle_id("com.example.a_b", 3, false) && looks_like_bundle_id("com.example.a_b", 3, true));
        assert_eq!(split_team("UBF8T346G9.Office"), Some(("UBF8T346G9", "Office")));
        assert_eq!(split_team("com.example.x"), None);
        let byhost = LOCATIONS.iter().find(|l| l.kind == "byhost_prefs").unwrap();
        assert_eq!(byhost.stem("com.a.b.0A1B2C3D-0000-1111-2222-333344445555.plist"), Some("com.a.b"));
        assert_eq!(byhost.stem("com.a.b.001122AABBCC.plist"), Some("com.a.b"));
        assert_eq!(byhost.stem("com.a.b.plist"), None);
    }

    #[test]
    fn every_code_is_unique_and_has_a_reason() {
        let codes: HashSet<_> = Refusal::ALL.iter().map(|r| r.code()).collect();
        assert_eq!(codes.len(), Refusal::ALL.len());
        assert!(Refusal::ALL.iter().all(|r| !r.text(None).contains('{')));
        assert_eq!(Refusal::InUse.text(Some("Docker")), "正在被 Docker 使用，请先退出它");
    }

    /// 空间树的提示（index::static_actionable）用的就是这里的规则：对普通文件夹，两边说的一样。
    #[test]
    fn index_hint_says_the_same() {
        let home = b"/Users/demo";
        for p in ["Documents", "Documents/a", "Library/Foo", "Library/Foo/x", ".ssh/x", ".config/gcloud", ".Trash/x", "Library/Containers/com.apple.x/y",
            "Library/Mobile Documents/a", "Library/Mobile Documents/a/b", "Library/Application Support/dev.gleam.Gleam/x", "../x", "", "Projects", "Projects/a/.git", "Projects/a/out"] {
            let path = [home, b"/".as_slice(), p.as_bytes()].concat();
            assert_eq!(static_verdict(home, &path), crate::index::static_actionable(home, &path, KIND_DIR, 0), "{p}");
        }
    }
}

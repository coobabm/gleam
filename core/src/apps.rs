//! 应用残留（`gleam_app_leftovers`）和无主残留（`gleam_orphans`）的查找逻辑。只读。
//!
//! 做法：`~/Library` 的几个固定位置各列一次第一层，把每个名字拆成「点号边界」上的候选 id，
//! 到一张哈希表里查是哪个应用的，最长的优先。所以查一个应用和查全部应用的代价几乎一样，
//! 时间都花在随后量大小上。位置表 [`policy::LOCATIONS`] 和移动前的核对共用一份，
//! 列出来的每一项都先过一遍核对用的路径规则。
//!
//! 应用的 Info.plist、签名、授权和启动项 plist 都由 Swift 读好传进来，这里不解析 plist。

use std::collections::{HashMap, HashSet};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::index::node::{KIND_CLOUD, KIND_DIR, KIND_MOUNT, KIND_PACKAGE, KIND_SYMLINK};
use crate::policy::{self, Location, Purpose, LOCATIONS};
use crate::procs::within_ci;
use crate::walk::{self, MeasureOptions, Measured};
use crate::util;

// =====================================================================================
// 名单
// =====================================================================================

/// 太常见、按名字匹配会认错的文件夹名。前两行是规格的名单。
const GENERIC_NAMES: &[&str] = &[
    "google", "microsoft", "adobe", "apple", "mozilla", "jetbrains", "electron", "python", "java", "oracle", "code",
    "crashreporter", "steam", "unity", "application", "backup", "caches", "chromium", "common", "crashpad", "data", "default",
    "desktop", "downloads", "extensions", "helper", "installer", "launcher", "library", "logs", "node", "plugins", "preferences",
    "profiles", "settings", "shared", "support", "temp", "uninstaller", "updater", "user", "users",
];

/// `com.foo` 只有两段时，`com.foo.x` 可能是同一厂商的另一个应用；后面接这些词才算它自己的助手。
const HELPER_LABELS: &[&str] = &[
    "agent", "crashpad", "daemon", "extension", "findersync", "gpu", "helper", "launcher", "loginitem", "plugin", "quicklook",
    "renderer", "service", "shareextension", "shipit", "updater", "widget", "widgets", "xpc",
];

/// 接在应用 id 后面、说明是同一产品另一个版本的词。那个版本可能还要用，所以不预先勾选。
const EDITION_LABELS: &[&str] = &["alpha", "beta", "canary", "debug", "dev", "insiders", "lite", "nightly", "preview", "pro", "setapp", "staging"];

/// 反向域名常见的第一段。两个字母的（io、me、cn……）一律算，不用列。
/// 第一段不在这里的（`unity.公司.项目`、`jetbrains.iu.253`、`auth.tests.xxx`）多半不是应用的 id，不当成无主残留。
const DOMAINS: &[&str] = &[
    "academy", "agency", "app", "apps", "art", "asia", "audio", "band", "bio", "biz", "blog", "build", "camera", "camp", "care",
    "cat", "center", "chat", "city", "click", "cloud", "club", "codes", "coffee", "com", "community", "company", "computer",
    "cool", "design", "dev", "digital", "direct", "download", "earth", "edu", "education", "email", "energy", "engineer",
    "engineering", "expert", "family", "film", "finance", "fit", "foundation", "fun", "games", "gmbh", "gov", "graphics",
    "group", "guide", "health", "help", "host", "house", "icu", "info", "ink", "institute", "int", "land", "life", "link",
    "live", "love", "ltd", "market", "marketing", "media", "mil", "mobi", "money", "music", "name", "net", "network", "news",
    "ninja", "one", "online", "org", "page", "partners", "photo", "photography", "photos", "pictures", "plus", "press", "pro",
    "productions", "pub", "red", "report", "rocks", "run", "school", "science", "services", "shop", "show", "site", "social",
    "software", "solutions", "space", "store", "studio", "support", "systems", "team", "tech", "technology", "tips", "today",
    "tools", "top", "town", "training", "video", "vip", "web", "website", "wiki", "work", "works", "world", "wtf", "xyz",
    "zone",
];

/// 应用把数据放在和 id、名字都对不上的文件夹里：(bundle id, 相对 ~/Library 的路径)。只作为「可能相关」列出。
const KNOWN_FOLDERS: &[(&str, &str)] = &[
    ("com.microsoft.vscode", "Application Support/Code"),
    ("com.microsoft.vscodeinsiders", "Application Support/Code - Insiders"),
    ("com.brave.browser", "Application Support/BraveSoftware/Brave-Browser"),
    ("com.brave.browser", "Caches/BraveSoftware/Brave-Browser"),
    ("com.obsproject.obs-studio", "Application Support/obs-studio"),
    ("com.valvesoftware.steam", "Application Support/Steam"),
    ("us.zoom.xos", "Application Support/zoom.us"),
    ("us.zoom.xos", "Logs/zoom.us"),
];

/// 前两段不代表厂商的 id：代码托管、打包工具的默认前缀、教程里的占位名。它们按前三段算厂商。
const SHARED_VENDORS: &[&str] = &[
    "app.netlify", "app.vercel", "com.bitbucket", "com.company", "com.defaultcompany", "com.electron", "com.example",
    "com.github", "com.gitlab", "com.googlecode", "com.mycompany", "com.tauri", "com.todesktop", "com.unity", "com.wails", "com.yourcompany",
    "io.flutter", "io.github", "io.gitlab", "net.sourceforge", "org.sourceforge",
];

/// 嵌在各种应用里的 SDK 和更新器：它们的数据不属于某一个应用，不算无主。
const SDK_PREFIXES: &[&str] = &[
    "org.sparkle-project.", "com.crashlytics", "io.sentry", "com.microsoft.autoupdate", "com.google.keystone",
    "com.google.googleupdater", "com.adobe.", "com.amplitude.", "com.appsflyer.", "com.bugsnag.", "com.firebase.",
    "com.github.squirrel", "com.google.firebase", "com.google.gmp", "com.microsoft.appcenter", "com.mixpanel.",
    "com.plausiblelabs.", "com.segment.", "io.fabric.", "net.hockeyapp.", "net.java.", "com.oracle.java", "org.chromium.",
    "org.jcef.", "org.llvm.", "org.nodejs.", "org.python.", "org.swift.",
];

/// 30 天内动过的先留着。
const RECENT_SECS: i64 = 30 * 86_400;
/// 比这小的组不列（除非里面有启动项或偏好设置）。
const SMALL_GROUP: u64 = 1 << 20;

// =====================================================================================
// 请求
// =====================================================================================

#[derive(Clone, Debug, Default, Deserialize)]
pub struct AppRef {
    pub bundle_id: Option<String>,
    pub names: Option<Vec<String>>,
    /// 应用包的路径。要卸载的应用必须给，用来认出程序在包里的启动项；`installed` 里也最好给：
    /// 同一个 id 在别的路径还有一份时，残留还有人用，一律不预先勾选（只剩数据的应用也认得出来）。
    /// 没有路径时，同一个 id 出现两次才当成装了两份。
    pub path: Option<String>,
    pub team_id: Option<String>,
    /// 授权里的 `com.apple.security.application-groups`。
    pub groups: Option<Vec<String>>,
    /// 可选：包里的助手、扩展、登录项自己的 bundle id（不以主 id 开头的那些才有必要给）。
    pub embedded_ids: Option<Vec<String>>,
}

#[derive(Clone, Debug, Default, Deserialize)]
pub struct AgentRef {
    pub label: Option<String>,
    pub plist: Option<String>,
    pub program: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub struct LeftoversRequest {
    pub home: Option<String>,
    pub job: Option<u64>,
    #[serde(default)]
    pub apps: Vec<AppRef>,
    /// 所有已安装的应用（包括 `apps` 里的），用来排除别的应用的东西。
    #[serde(default)]
    pub installed: Vec<AppRef>,
    pub agents: Option<Vec<AgentRef>>,
    /// 有没有完全磁盘访问权限。不给就自己试一次（假家目录一律当作有）。
    pub fda: Option<bool>,
    /// 测试用：代替 `/Library`。只在假家目录下有效。
    pub system_library: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub struct OrphansRequest {
    pub home: Option<String>,
    pub job: Option<u64>,
    /// 所有已安装应用的 id，最好连同包里的助手和扩展。
    #[serde(default)]
    pub installed_ids: Vec<String>,
    pub running_ids: Option<Vec<String>>,
    pub agents: Option<Vec<AgentRef>>,
    pub fda: Option<bool>,
    /// 应用清单没读全时传 false：这时什么也不列。
    pub complete: Option<bool>,
    /// 很小的组也列。确认之后再核对「现在还有没有主人」时用：移走几样之后，剩下的一组可能变得很小。
    #[serde(default)]
    pub keep_small: bool,
}

// =====================================================================================
// 结果
// =====================================================================================

#[derive(Clone, Debug, Serialize)]
pub struct Leftover {
    pub path: String,
    pub kind: &'static str,
    /// exact | prefix | name | group | agent
    #[serde(rename = "match")]
    pub matched: &'static str,
    /// high（确定相关）| medium（可能相关）
    pub confidence: &'static str,
    pub preselect: bool,
    pub bytes: u64,
    pub files: u64,
    pub mtime: i64,
    pub dev: u64,
    pub ino: u64,
    /// has_documents（容器的「文稿」、应用支持文件夹里有用户自己的东西） | shared_with:<id> | needs_fda | has_secrets
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// 启动项的 label，移走前要先停掉它。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct Readonly {
    pub path: String,
    pub reason: &'static str,
    pub kind: &'static str,
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct AppLeftovers {
    pub bundle_id: String,
    /// 全部残留合计。
    pub bytes: u64,
    pub items: Vec<Leftover>,
    pub readonly: Vec<Readonly>,
}

#[derive(Debug, Default, Serialize)]
pub struct LeftoversReport {
    pub apps: Vec<AppLeftovers>,
    /// 没有完全磁盘访问权限时为 false：沙盒容器和共享容器没有量大小。
    pub fda: bool,
    /// 读不了的位置。
    pub denied: Vec<String>,
    pub cancelled: bool,
    pub elapsed_ms: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct OrphanItem {
    pub path: String,
    pub bytes: u64,
    pub files: u64,
    pub mtime: i64,
    pub kind: &'static str,
    pub dev: u64,
    pub ino: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct OrphanGroup {
    pub bundle_id: String,
    pub bytes: u64,
    pub mtime: i64,
    /// 最近 30 天内动过：先留着。
    pub recent: bool,
    pub items: Vec<OrphanItem>,
}

/// 像无主残留、但出于谨慎没有列出来的 id 个数。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Hidden {
    /// 同一厂商还有别的应用装着。
    pub vendor: usize,
    /// SDK 和更新器。
    pub sdk: usize,
    /// 名字像密码管理器、密钥或钱包。
    pub sensitive: usize,
    /// 名字有三段，但不像应用的 id。
    pub unclear: usize,
    /// 不到 1 MB。
    pub small: usize,
}

#[derive(Debug, Default, Serialize)]
pub struct OrphansReport {
    pub orphans: Vec<OrphanGroup>,
    /// 应用清单不全时为 false，这时 `orphans` 一定是空的。
    pub complete: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<&'static str>,
    pub fda: bool,
    pub denied: Vec<String>,
    pub hidden: Hidden,
    pub cancelled: bool,
    pub elapsed_ms: u64,
}

// =====================================================================================
// 共用
// =====================================================================================

/// `~/Library` 里某个位置的一项。
#[derive(Clone, Debug)]
struct Entry {
    loc: &'static Location,
    name: String,
    path: PathBuf,
    is_dir: bool,
    is_link: bool,
    mtime: i64,
    dev: u64,
    ino: u64,
}

fn list(dir: &Path, loc: &'static Location) -> std::io::Result<Vec<Entry>> {
    let mut v: Vec<Entry> = walk::list_children(dir)?
        .into_iter()
        // 挂载点、云端占位不碰；不是 UTF-8 的名字传不过 JSON。
        .filter(|c| !matches!(c.kind, KIND_MOUNT | KIND_CLOUD))
        .filter_map(|c| {
            let name = String::from_utf8(c.name).ok()?;
            Some(Entry {
                loc,
                path: dir.join(&name),
                name,
                is_dir: matches!(c.kind, KIND_DIR | KIND_PACKAGE),
                is_link: c.kind == KIND_SYMLINK,
                mtime: c.mtime,
                dev: c.dev,
                ino: c.ino,
            })
        })
        .collect();
    v.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(v)
}

/// 每个位置列一次第一层。返回 (所有条目, 读不了的位置)。
fn snapshot(library: &Path, want: impl Fn(&Location) -> bool) -> (Vec<Entry>, Vec<String>) {
    let mut out = Vec::new();
    let mut denied = Vec::new();
    for loc in LOCATIONS.iter().filter(|l| want(l)) {
        let dir = library.join(loc.dir);
        match list(&dir, loc) {
            Ok(v) => out.extend(v),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => denied.push(dir.to_string_lossy().into_owned()),
        }
    }
    (out, denied)
}

fn lower(s: &str) -> String {
    s.to_lowercase()
}

fn labels(id: &str) -> usize {
    id.split('.').count()
}

/// id 自己和它在点号处断开的每个前缀，从长到短，至少 `min` 段。
fn dot_prefixes(id: &str, min: usize) -> impl Iterator<Item = &str> {
    let n = labels(id);
    let mut end = id.len();
    (0..n).filter_map(move |i| {
        if i > 0 {
            end = id[..end].rfind('.')?;
        }
        (n - i >= min).then(|| &id[..end])
    })
}

/// 厂商：前两段；前两段说明不了厂商的（`io.github` 等）取前三段。
fn vendor(id: &str) -> Option<String> {
    let id = lower(id);
    let two = dot_prefixes(&id, 2).last()?.to_string();
    if !SHARED_VENDORS.contains(&two.as_str()) {
        return Some(two);
    }
    dot_prefixes(&id, 3).last().map(str::to_string)
}

fn checked_home(home: &Option<String>) -> Result<PathBuf, String> {
    let home = home.as_ref().map(PathBuf::from).unwrap_or_else(util::home_dir);
    util::check_home(&home)?;
    home.canonicalize().map_err(|e| format!("家目录无法解析：{e}"))
}

/// 量大小用自己的线程，不排在共享池后面：星图扫整个家目录时，那个池要忙十几秒。
/// （线程数和共享池不同，`walk` 才会另建一个池。）
fn own_threads() -> MeasureOptions {
    let shared = walk::pool().current_num_threads();
    MeasureOptions { threads: Some(if shared > 2 { shared - 1 } else { shared + 1 }), ..Default::default() }
}

/// 有没有完全磁盘访问权限：只读地打开 TCC 数据库试一次，不会弹授权框。假家目录当作有。
fn full_disk_access(home: &Path, given: Option<bool>) -> bool {
    if let Some(v) = given {
        return v;
    }
    if !policy::is_account_home(home) {
        return true;
    }
    static FDA: OnceLock<bool> = OnceLock::new();
    *FDA.get_or_init(|| std::fs::File::open(home.join("Library/Application Support/com.apple.TCC/TCC.db")).is_ok())
}

fn is_app_data(kind: &str) -> bool {
    matches!(kind, "container" | "group_container")
}

/// 程序路径所在的最外层 .app；不在应用里就是 None。
fn enclosing_app(program: &str) -> Option<&str> {
    let mut at = 0;
    for comp in program.split('/') {
        let end = at + comp.len();
        if comp.len() > 4 && comp.is_char_boundary(comp.len() - 4) && comp[comp.len() - 4..].eq_ignore_ascii_case(".app") {
            return Some(&program[..end]);
        }
        at = end + 1;
    }
    None
}

// =====================================================================================
// 应用残留
// =====================================================================================

/// 一个 id 是谁的。
#[derive(Default)]
struct Claim {
    /// 要查的应用（`apps` 的下标）。
    wanted: Vec<usize>,
    /// 已安装的、也认这个 id 的应用：主 id（小写）和路径。同一个 id 装了两份就有两个。
    installed: Vec<(String, Option<PathBuf>)>,
}

struct Matcher<'a> {
    apps: &'a [AppRef],
    ids: Vec<String>,
    /// 要查的应用自己的路径（解析过）。
    paths: Vec<Option<PathBuf>>,
    claims: HashMap<String, Claim>,
    /// 名字（小写）→ 要查的应用。
    names: HashMap<String, Vec<usize>>,
    /// 已安装应用的 (主 id, 名字)。
    other_names: HashMap<String, HashSet<String>>,
    /// 共享容器 → 用到它的已安装应用。
    group_users: HashMap<String, Vec<String>>,
    /// 小写 id → 原来的写法。
    written: HashMap<String, &'a str>,
}

/// 一次匹配的结论。
#[derive(Clone)]
struct Hit {
    app: usize,
    matched: &'static str,
    high: bool,
    preselect: bool,
    note: Option<String>,
}

fn valid_id(id: &str) -> bool {
    policy::looks_like_bundle_id(id, 2, true) && !policy::is_apple_id(id) && !policy::is_own_id(id)
}

fn usable_name(n: &str) -> bool {
    let cjk = n.chars().any(|c| ('\u{3400}'..='\u{9fff}').contains(&c) || ('\u{3040}'..='\u{30ff}').contains(&c) || ('\u{ac00}'..='\u{d7af}').contains(&c));
    n.chars().count() >= if cjk { 2 } else { 4 }
        && !n.starts_with('.')
        && !n.contains('/')
        && !GENERIC_NAMES.contains(&lower(n).as_str())
        && !policy::is_apple_owned_name(n)
        && !policy::is_apple_id(n)
}

fn app_names(a: &AppRef) -> Vec<String> {
    let stem = a.path.as_deref().and_then(|p| Path::new(p).file_stem()).map(|s| s.to_string_lossy().into_owned());
    a.names.iter().flatten().cloned().chain(stem).map(|n| n.trim().to_string()).filter(|n| !n.is_empty()).collect()
}

fn app_ids(a: &AppRef) -> impl Iterator<Item = String> + '_ {
    a.bundle_id.iter().chain(a.embedded_ids.iter().flatten()).filter(|id| valid_id(id)).map(|id| lower(id))
}

impl<'a> Matcher<'a> {
    fn new(req: &'a LeftoversRequest) -> Matcher<'a> {
        let main = |a: &AppRef| a.bundle_id.as_deref().map(lower).unwrap_or_default();
        let real = |a: &AppRef| a.path.as_deref().map(|p| Path::new(p).canonicalize().unwrap_or_else(|_| PathBuf::from(p)));
        let ids: Vec<String> = req.apps.iter().map(main).collect();
        let paths = req.apps.iter().map(real).collect();
        let mut claims: HashMap<String, Claim> = HashMap::new();
        let mut names: HashMap<String, Vec<usize>> = HashMap::new();
        for (i, a) in req.apps.iter().enumerate().filter(|(i, _)| valid_id(&ids[*i])) {
            for id in app_ids(a) {
                let w = &mut claims.entry(id).or_default().wanted;
                if !w.contains(&i) {
                    w.push(i);
                }
            }
            for n in app_names(a).iter().filter(|n| usable_name(n)) {
                let v = names.entry(lower(n)).or_default();
                if !v.contains(&i) {
                    v.push(i);
                }
            }
        }
        let mut other_names: HashMap<String, HashSet<String>> = HashMap::new();
        let mut group_users: HashMap<String, Vec<String>> = HashMap::new();
        let mut bundles: HashSet<PathBuf> = HashSet::new();
        for a in &req.installed {
            // 同一个应用列了两遍（例如还有一个指向它的符号链接），不算装了两份。
            let path = real(a);
            if path.as_ref().is_some_and(|p| !bundles.insert(p.clone())) {
                continue;
            }
            let id = main(a);
            let mut own: Vec<String> = app_ids(a).collect();
            own.dedup();
            for x in own {
                claims.entry(x).or_default().installed.push((id.clone(), path.clone()));
            }
            for n in app_names(a) {
                other_names.entry(lower(&n)).or_default().insert(id.clone());
            }
            for g in a.groups.iter().flatten() {
                group_users.entry(lower(g)).or_default().push(id.clone());
            }
        }
        let written = req.apps.iter().chain(&req.installed).filter_map(|a| a.bundle_id.as_deref()).map(|b| (lower(b), b)).collect();
        Matcher { apps: &req.apps, ids, paths, claims, names, other_names, group_users, written }
    }

    /// 按 id 匹配：在点号处断开，最长的已知 id 说了算。所以装着 `com.foo.app.pro` 时，它的东西不会算到 `com.foo.app` 头上。
    fn by_id(&self, stem: &str) -> Vec<Hit> {
        let s = lower(stem);
        let Some((id, claim)) = dot_prefixes(&s, 2).find_map(|p| Some((p, self.claims.get(p)?))) else { return Vec::new() };
        let exact = id.len() == s.len();
        let sure = exact || {
            let next = s[id.len() + 1..].split('.').next().unwrap_or_default();
            HELPER_LABELS.contains(&next) || (labels(id) >= 3 && !EDITION_LABELS.contains(&next))
        };
        claim
            .wanted
            .iter()
            .map(|&app| {
                // 另一个应用也认这个 id，或者同一个应用装了两份：东西还有人用。
                let mine = &self.ids[app];
                let other = claim.installed.iter().map(|(id, _)| id).find(|x| *x != mine);
                let own = self.paths[app].as_ref();
                let same = || claim.installed.iter().filter(|(id, _)| id == mine).map(|(_, p)| p.as_ref());
                let elsewhere = same().any(|p| p.is_some() && own.is_some() && p != own);
                let unplaced = same().filter(|p| p.is_none() || own.is_none()).count();
                let note = other.or_else(|| (elsewhere || unplaced > 1).then_some(mine)).map(|x| format!("shared_with:{}", self.display_id(x)));
                Hit { app, matched: if exact { "exact" } else { "prefix" }, high: sure, preselect: sure && note.is_none(), note }
            })
            .collect()
    }

    /// 按原来的大小写写法，界面好拿它查应用名。
    fn display_id<'b>(&'b self, id: &'b str) -> &'b str {
        self.written.get(id).copied().unwrap_or(id)
    }

    fn by_group(&self, name: &str) -> Vec<Hit> {
        if policy::is_apple_id(name) {
            return Vec::new();
        }
        let g = lower(name);
        let has = |a: &AppRef| a.groups.iter().flatten().any(|x| lower(x) == g);
        (0..self.apps.len())
            .filter(|&i| valid_id(&self.ids[i]) && has(&self.apps[i]))
            .map(|app| {
                let other = self.group_users.get(&g).into_iter().flatten().find(|x| **x != self.ids[app]);
                Hit { app, matched: "group", high: false, preselect: false, note: other.map(|x| format!("shared_with:{}", self.display_id(x))) }
            })
            .collect()
    }

    /// 名字和应用名完全相同。另一个已安装的应用也叫这个名字时不算。
    fn by_name(&self, name: &str) -> Vec<Hit> {
        let n = lower(name);
        self.names.get(&n).into_iter().flatten().filter(|&&app| !self.claimed_by_other(&n, app)).map(|&app| Hit::name(app)).collect()
    }

    fn claimed_by_other(&self, name: &str, app: usize) -> bool {
        self.other_names.get(name).is_some_and(|ids| ids.iter().any(|x| *x != self.ids[app]))
    }

    /// 所有匹配，按把握从大到小；一个应用只取第一个。
    fn hits(&self, e: &Entry) -> Vec<Hit> {
        let mut out: Vec<Hit> = Vec::new();
        let mut add = |v: Vec<Hit>| {
            for h in v {
                if !out.iter().any(|o| o.app == h.app) {
                    out.push(h);
                }
            }
        };
        if e.loc.kind == "group_container" {
            add(self.by_group(&e.name));
            return out;
        }
        let Some(stem) = e.loc.stem(&e.name) else { return out };
        add(self.by_id(stem));
        if e.loc.kind == "scripts" {
            // <TEAM>.<id>：团队编号也要对得上。
            if let Some((team, rest)) = policy::split_team(stem) {
                add(self.by_id(rest).into_iter().filter(|h| self.apps[h.app].team_id.as_deref() == Some(team)).collect());
            }
            add(self.by_group(stem));
        }
        if e.loc.by_name && !policy::looks_like_bundle_id(stem, 3, true) {
            add(self.by_name(stem));
        }
        out
    }
}

impl Hit {
    fn name(app: usize) -> Hit {
        Hit { app, matched: "name", high: false, preselect: false, note: None }
    }
}

/// `<厂商>/<产品>` 里产品文件夹的可能名字（小写）：应用名、去掉厂商前缀的应用名、id 的最后一段。
fn product_keys(a: &AppRef, vendor: &str) -> HashSet<String> {
    let id = a.bundle_id.as_deref().map(lower).unwrap_or_default();
    let mut keys: HashSet<String> = app_names(a).iter().map(|n| lower(n)).collect();
    keys.extend(keys.clone().iter().filter_map(|n| n.strip_prefix(vendor)).map(|n| n.trim_start().to_string()));
    keys.extend(id.rsplit('.').next().map(str::to_string));
    keys.retain(|k| k.chars().count() >= 3 && !matches!(k.as_str(), "app" | "mac" | "macos" | "osx" | "client" | "beta" | "dev" | "canary") && !GENERIC_NAMES.contains(&k.as_str()));
    keys
}

/// 产品文件夹名对不对得上：完全相同，或者只多一个版本号（`WebStorm2025.1`）。
fn is_product(dir: &str, keys: &HashSet<String>) -> bool {
    let d = lower(dir);
    let base = d.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.').trim_end_matches([' ', '-']);
    keys.contains(&d) || (base.len() < d.len() && keys.contains(base))
}

/// id 的第二段，去掉说明不了厂商的那些。
fn vendor_token(id: &str) -> Option<&str> {
    let mut it = id.split('.');
    let (first, second, _) = (it.next()?, it.next()?, it.next()?);
    (second.len() >= 3 && !SHARED_VENDORS.contains(&&id[..first.len() + 1 + second.len()])).then_some(second)
}

enum Docs {
    No,
    Yes,
    Unknown,
}

/// 沙盒容器里的「文稿」有没有东西。隐藏文件不算；是符号链接（指向真正的文稿）也不算。
fn has_documents(container: &Path) -> Docs {
    let dir = container.join("Data/Documents");
    match std::fs::symlink_metadata(&dir) {
        Ok(md) if md.is_dir() => {}
        Ok(_) => return Docs::No,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Docs::No,
        Err(_) => return Docs::Unknown,
    }
    match walk::list_children(&dir) {
        Ok(v) if v.iter().any(|c| !c.name.starts_with(b".")) => Docs::Yes,
        Ok(_) => Docs::No,
        Err(_) => Docs::Unknown,
    }
}

/// 应用自己起的、专门放用户作品的文件夹。
const WORK_DIRS: &[&str] = &["documents", "my documents", "projects", "文稿", "文档", "项目", "工程"];
const WORK_EXTS: &[&str] = &["pdf", "doc", "docx", "pages", "numbers", "xls", "xlsx", "ppt", "pptx", "rtf", "rtfd", "odt", "ods", "odp", "scriv"];

/// 「应用支持」文件夹里有没有用户自己的东西。没有沙盒的应用常把用户的工程、文稿直接放在这里。
/// 只看第一层：有不空的 Documents、Projects 之类的文件夹，或者直接摆着文稿。
fn has_user_work(support: &Path) -> bool {
    let visible = |c: &walk::Child| !c.name.starts_with(b".");
    walk::list_children(support).unwrap_or_default().iter().filter(|c| visible(c)).any(|c| {
        let name = lower(&String::from_utf8_lossy(&c.name));
        if WORK_DIRS.contains(&name.as_str()) {
            let dir = support.join(std::ffi::OsStr::from_bytes(&c.name));
            return walk::list_children(&dir).unwrap_or_default().iter().any(visible);
        }
        name.rsplit_once('.').is_some_and(|(_, ext)| WORK_EXTS.contains(&ext))
    })
}

/// 找到、还没量大小的一项。
struct Found {
    app: usize,
    item: Leftover,
    path: PathBuf,
    /// 没有权限，不进去量。
    skip_measure: bool,
}

pub fn leftovers(req: &LeftoversRequest, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Result<LeftoversReport, String> {
    let t0 = Instant::now();
    let home = checked_home(&req.home)?;
    let library = home.join("Library");
    let fda = full_disk_access(&home, req.fda);
    let m = Matcher::new(req);
    let (entries, denied) = snapshot(&library, |l| l.kind != "launch_agent");

    let mut found: Vec<Found> = Vec::new();
    let mut seen: HashSet<(usize, PathBuf)> = HashSet::new();
    let mut push = |hit: Hit, e: &Entry, label: Option<String>| {
        if policy::static_refusal(&home, Purpose::Leftovers, &e.path).is_some() || !seen.insert((hit.app, e.path.clone())) {
            return;
        }
        let kind = e.loc.kind;
        let (mut note, mut preselect) = (hit.note, hit.preselect);
        let locked = !fda && is_app_data(kind);
        let extra = if locked {
            Some("needs_fda")
        } else if kind == "container" && !e.is_link {
            match has_documents(&e.path) {
                Docs::Yes => Some("has_documents"),
                Docs::Unknown => Some("needs_fda"),
                Docs::No => None,
            }
        } else if kind == "support" && !e.is_link && has_user_work(&e.path) {
            Some("has_documents")
        } else {
            None
        };
        // 密码管理器、钱包：数据没了可能就打不开保险库了，让用户自己勾。
        let extra = extra.or_else(|| (matches!(kind, "support" | "container") && policy::is_sensitive(&m.ids[hit.app])).then_some("has_secrets"));
        if let Some(x) = extra {
            preselect = false;
            note.get_or_insert_with(|| x.to_string());
        }
        let item = Leftover {
            path: e.path.to_string_lossy().into_owned(),
            kind,
            matched: hit.matched,
            confidence: if hit.high { "high" } else { "medium" },
            preselect,
            bytes: 0,
            files: 0,
            mtime: e.mtime,
            dev: e.dev,
            ino: e.ino,
            note,
            label,
        };
        found.push(Found { app: hit.app, item, path: e.path.clone(), skip_measure: locked });
    };

    for e in &entries {
        for h in m.hits(e) {
            push(h, e, None);
        }
    }
    for (h, e) in vendor_products(&m, req, &entries) {
        push(h, &e, None);
    }
    for (h, e) in known_folders(&m, &library) {
        push(h, &e, None);
    }
    let agents_dir = library.join("LaunchAgents");
    let mut readonly: Vec<Vec<Readonly>> = vec![Vec::new(); req.apps.len()];
    for (h, plist, label) in agent_hits(&m, req) {
        if let Some(e) = agent_entry(&plist, &agents_dir) {
            push(h, &e, Some(label));
        } else if within_ci(plist.as_os_str().as_encoded_bytes(), b"/Library") {
            let kind = if plist.starts_with("/Library/LaunchDaemons") { "launch_daemon" } else { "launch_agent" };
            readonly[h.app].push(Readonly { path: plist.to_string_lossy().into_owned(), reason: "admin", kind });
        }
    }
    let system = match &req.system_library {
        Some(s) if !policy::is_account_home(&home) => Some(PathBuf::from(s)),
        _ => policy::is_account_home(&home).then(|| PathBuf::from("/Library")),
    };
    if let Some(sys) = system {
        system_items(&m, &sys, &mut readonly);
    }

    let apps = measure_apps(req, found, readonly, cancel, emit);
    Ok(LeftoversReport { apps, fda, denied, cancelled: cancel.load(Ordering::Relaxed), elapsed_ms: t0.elapsed().as_millis() as u64 })
}

/// `Application Support/Google/Chrome` 这样按厂商分的两层文件夹。厂商名必须来自 bundle id 的第二段。
fn vendor_products(m: &Matcher, req: &LeftoversRequest, entries: &[Entry]) -> Vec<(Hit, Entry)> {
    let mut out = Vec::new();
    let mut by_vendor: HashMap<&str, Vec<usize>> = HashMap::new();
    for (i, id) in m.ids.iter().enumerate().filter(|(_, id)| valid_id(id)) {
        if let Some(v) = vendor_token(id) {
            by_vendor.entry(v).or_default().push(i);
        }
    }
    for e in entries.iter().filter(|e| e.loc.nested && e.is_dir) {
        let v = lower(&e.name);
        let Some(apps) = by_vendor.get(v.as_str()) else { continue };
        let Ok(children) = list(&e.path, e.loc) else { continue };
        // 同一厂商的其他已安装应用也认得的产品名，不归要查的应用。
        let others: Vec<(String, HashSet<String>)> = req
            .installed
            .iter()
            .filter_map(|a| {
                let id = lower(a.bundle_id.as_deref()?);
                (vendor_token(&id) == Some(v.as_str())).then(|| (id, product_keys(a, &v)))
            })
            .collect();
        for &i in apps {
            let keys = product_keys(&req.apps[i], &v);
            for c in children.iter().filter(|c| c.is_dir && is_product(&c.name, &keys)) {
                let exact = keys.contains(&lower(&c.name));
                let taken = others.iter().any(|(id, k)| *id != m.ids[i] && if exact { k.contains(&lower(&c.name)) } else { is_product(&c.name, k) });
                if !taken {
                    out.push((Hit::name(i), c.clone()));
                }
            }
        }
    }
    out
}

/// [`KNOWN_FOLDERS`] 里登记过的特例。
fn known_folders(m: &Matcher, library: &Path) -> Vec<(Hit, Entry)> {
    let mut out = Vec::new();
    for (id, rel) in KNOWN_FOLDERS {
        for i in m.ids.iter().enumerate().filter(|(_, x)| x == id).map(|(i, _)| i) {
            let path = library.join(rel);
            let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else { continue };
            let Some(loc) = LOCATIONS.iter().find(|l| rel.split('/').next() == Some(l.dir)) else { continue };
            let entry = list(dir, loc).ok().and_then(|v| v.into_iter().find(|e| e.name.as_str() == name));
            out.extend(entry.filter(|e| e.is_dir).map(|e| (Hit::name(i), e)));
        }
    }
    out
}

/// 属于某个应用的启动项：程序在它的包里，或者 label 以它的 id 开头。
fn agent_hits(m: &Matcher, req: &LeftoversRequest) -> Vec<(Hit, PathBuf, String)> {
    let mut out = Vec::new();
    let bundles: Vec<Option<PathBuf>> =
        req.apps.iter().map(|a| a.path.as_ref().map(|p| Path::new(p).canonicalize().unwrap_or_else(|_| PathBuf::from(p)))).collect();
    let bytes = |p: &Path| p.as_os_str().as_encoded_bytes().to_vec();
    for a in req.agents.iter().flatten() {
        let label = a.label.clone().unwrap_or_default();
        let Some(plist) = a.plist.as_ref().map(PathBuf::from).filter(|p| p.is_absolute()) else { continue };
        if policy::is_apple_id(&label) || policy::is_own_id(&label) {
            continue;
        }
        let program = a.program.as_deref().filter(|p| p.starts_with('/'));
        let real = program.map(|p| Path::new(p).canonicalize().unwrap_or_else(|_| PathBuf::from(p)));
        let inside: Vec<usize> = (0..req.apps.len())
            .filter(|&i| valid_id(&m.ids[i]))
            .filter(|&i| real.as_ref().zip(bundles[i].as_ref()).is_some_and(|(r, b)| within_ci(&bytes(r), &bytes(b))))
            .collect();
        if !inside.is_empty() {
            out.extend(inside.into_iter().map(|app| (Hit { app, matched: "agent", high: true, preselect: true, note: None }, plist.clone(), label.clone())));
            continue;
        }
        // 程序在另一个应用的包里：label 像，但多半不是它的。
        let elsewhere = program.and_then(enclosing_app).is_some();
        for h in m.by_id(&label) {
            let sure = h.high && !elsewhere;
            out.push((Hit { matched: "agent", high: sure, preselect: sure && h.note.is_none(), ..h }, plist.clone(), label.clone()));
        }
    }
    out
}

/// 当前用户的启动项 plist；不在 `~/Library/LaunchAgents` 里或已经不在了就是 None。
fn agent_entry(plist: &Path, dir: &Path) -> Option<Entry> {
    use std::os::unix::fs::MetadataExt;
    if plist.parent()?.canonicalize().ok()? != dir.canonicalize().ok()? {
        return None;
    }
    let name = plist.file_name()?.to_str()?.to_string();
    let path = dir.join(&name);
    let md = std::fs::symlink_metadata(&path).ok()?;
    let loc = LOCATIONS.iter().find(|l| l.kind == "launch_agent")?;
    Some(Entry { loc, name, path, is_dir: md.is_dir(), is_link: md.file_type().is_symlink(), mtime: md.mtime(), dev: md.dev(), ino: md.ino() })
}

/// `/Library` 下的东西：只列出来，不动。
fn system_items(m: &Matcher, sys: &Path, out: &mut [Vec<Readonly>]) {
    const DIRS: &[(&str, &str)] = &[
        ("Application Support", "support"), ("Caches", "cache"), ("Logs", "logs"), ("Preferences", "prefs"),
        ("LaunchAgents", "launch_agent"), ("LaunchDaemons", "launch_daemon"), ("PrivilegedHelperTools", "helper_tool"),
    ];
    for (dir, kind) in DIRS {
        let Ok(mut v) = walk::list_children(&sys.join(dir)) else { continue };
        v.sort_by(|a, b| a.name.cmp(&b.name));
        for c in v {
            let Ok(name) = String::from_utf8(c.name) else { continue };
            let stem = name.strip_suffix(".plist").unwrap_or(&name);
            let mut hits = m.by_id(stem);
            if hits.is_empty() && *kind == "support" {
                hits = m.by_name(stem);
            }
            let path = sys.join(dir).join(&name).to_string_lossy().into_owned();
            for h in hits {
                if !out[h.app].iter().any(|r| r.path == path) {
                    out[h.app].push(Readonly { path: path.clone(), reason: "admin", kind });
                }
            }
        }
    }
}

/// 量大小、归到各个应用。每个应用量完就发一次 `app_leftovers`，界面可以边量边填。
fn measure_apps(req: &LeftoversRequest, found: Vec<Found>, readonly: Vec<Vec<Readonly>>, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Vec<AppLeftovers> {
    // 同一个路径可能归好几个应用（共享容器），只量一次。
    let mut at: HashMap<&Path, usize> = HashMap::new();
    let mut paths: Vec<PathBuf> = Vec::new();
    for f in found.iter().filter(|f| !f.skip_measure) {
        at.entry(&f.path).or_insert_with(|| {
            paths.push(f.path.clone());
            paths.len() - 1
        });
    }
    let slots: Vec<Option<usize>> = found.iter().map(|f| if f.skip_measure { None } else { at.get(f.path.as_path()).copied() }).collect();
    let mut users: Vec<Vec<usize>> = vec![Vec::new(); paths.len()];
    for (f, s) in found.iter().zip(&slots) {
        if let Some(s) = s {
            users[*s].push(f.app);
        }
    }
    let pending: Vec<AtomicUsize> = (0..req.apps.len()).map(|i| AtomicUsize::new(users.iter().map(|u| u.iter().filter(|&&a| a == i).count()).sum())).collect();
    let results: Vec<OnceLock<Measured>> = paths.iter().map(|_| OnceLock::new()).collect();
    let order = |k: &str| LOCATIONS.iter().position(|l| l.kind == k).unwrap_or(usize::MAX);
    let assemble = |i: usize| -> AppLeftovers {
        let mut items: Vec<Leftover> = found
            .iter()
            .zip(&slots)
            .filter(|(f, _)| f.app == i)
            .map(|(f, s)| {
                let mut it = f.item.clone();
                if let Some(r) = s.and_then(|s| results[s].get()) {
                    it.bytes = r.bytes;
                    it.files = r.files;
                    it.mtime = it.mtime.max(r.newest_mtime);
                }
                it
            })
            .collect();
        items.sort_by(|a, b| order(a.kind).cmp(&order(b.kind)).then(b.bytes.cmp(&a.bytes)).then_with(|| a.path.cmp(&b.path)));
        AppLeftovers {
            bundle_id: req.apps[i].bundle_id.clone().unwrap_or_default(),
            bytes: items.iter().map(|x| x.bytes).sum(),
            items,
            readonly: readonly[i].clone(),
        }
    };
    let announce = |i: usize| {
        if !cancel.load(Ordering::Relaxed) {
            emit(json!({"type": "app_leftovers", "index": i, "app": assemble(i)}));
        }
    };
    for (i, p) in pending.iter().enumerate() {
        if p.load(Ordering::Relaxed) == 0 {
            announce(i);
        }
    }
    let done = |s: usize, r: &Measured| {
        let _ = results[s].set(r.clone());
        for &i in &users[s] {
            if pending[i].fetch_sub(1, Ordering::AcqRel) == 1 {
                announce(i);
            }
        }
    };
    if !paths.is_empty() {
        walk::measure_with(&paths, &own_threads(), cancel, &done, None);
    }
    (0..req.apps.len()).map(assemble).collect()
}

// =====================================================================================
// 无主残留
// =====================================================================================

/// 已安装、正在运行、启动项还活着的 id。
struct Known {
    ids: HashSet<String>,
    /// 这些 id 的所有点号前缀（≥3 段）：残留的 id 是某个已安装 id 的前缀时也不算无主。
    prefixes: HashSet<String>,
    vendors: HashSet<String>,
}

impl Known {
    fn new<'a>(ids: impl Iterator<Item = &'a str>, vendor_ids: impl Iterator<Item = &'a str>) -> Known {
        let ids: HashSet<String> = ids.map(lower).filter(|i| labels(i) >= 2).collect();
        let prefixes = ids.iter().flat_map(|i| dot_prefixes(i, 3).map(str::to_string)).collect();
        Known { prefixes, ids, vendors: vendor_ids.filter_map(vendor).collect() }
    }

    /// 相同、是它的点号扩展，或是它的点号前缀。
    fn covers(&self, id: &str) -> bool {
        self.prefixes.contains(id) || dot_prefixes(id, 2).any(|p| self.ids.contains(p))
    }
}

fn is_sdk(id: &str) -> bool {
    SDK_PREFIXES.iter().any(|p| id.starts_with(p) || id == p.trim_end_matches('.'))
}

/// 第一段像不像反向域名的开头。
fn is_domain(id: &str) -> bool {
    let first = id.split('.').next().unwrap_or_default();
    (first.len() == 2 && first.bytes().all(|b| b.is_ascii_alphabetic())) || DOMAINS.contains(&lower(first).as_str())
}

/// 去掉结尾的 UUID：测试程序每跑一次就留下一个 `com.foo.tests.<UUID>`，归成一组。
fn without_uuid(id: &str) -> &str {
    match id.rsplit_once('.') {
        Some((head, tail)) if labels(head) >= 2 && policy::is_uuid(tail) => head,
        _ => id,
    }
}

/// 程序是不是确实不在了。相对路径、读不到、装在没插上的外接盘里的都说不准，当作还在。
fn program_missing(program: Option<&str>) -> bool {
    let Some(p) = program.filter(|p| p.starts_with('/')) else { return false };
    if let Some(vol) = p.strip_prefix("/Volumes/").and_then(|r| r.split('/').next()) {
        if !Path::new("/Volumes").join(vol).exists() {
            return false;
        }
    }
    matches!(std::fs::symlink_metadata(p), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
}

struct Candidate {
    id: String,
    entry: Entry,
    label: Option<String>,
}

pub fn orphans(req: &OrphansRequest, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Result<OrphansReport, String> {
    use std::os::unix::fs::MetadataExt;
    let t0 = Instant::now();
    let home = checked_home(&req.home)?;
    let library = home.join("Library");
    let fda = full_disk_access(&home, req.fda);
    // 应用清单不全时，装着的应用看起来也像无主的：宁可什么都不列。
    if req.complete == Some(false) || !req.installed_ids.iter().any(|i| labels(i) >= 2) {
        return Ok(OrphansReport { reason: Some("没有拿到完整的应用列表"), fda, elapsed_ms: t0.elapsed().as_millis() as u64, ..Default::default() });
    }

    // 程序还在的启动项，它的 id 就是有主的（命令行工具常常没有 .app）。
    let agents: Vec<(&str, &AgentRef, bool)> =
        req.agents.iter().flatten().filter_map(|a| Some((a.label.as_deref()?, a, program_missing(a.program.as_deref())))).collect();
    let alive = agents.iter().filter(|(_, _, gone)| !gone).map(|(l, _, _)| *l);
    let running = || req.running_ids.iter().flatten().map(String::as_str);
    let installed = || req.installed_ids.iter().map(String::as_str);
    let known = Known::new(installed().chain(running()).chain(alive), installed().chain(running()));

    // 没有完全磁盘访问权限时不看沙盒容器：进去量大小会弹「访问其他 App 的数据」，也看不出最近有没有用过。
    let (entries, denied) = snapshot(&library, |l| l.orphans && l.kind != "launch_agent" && (fda || !is_app_data(l.kind)));
    let agents_dir = library.join("LaunchAgents");
    let named = entries.into_iter().filter_map(|e| Some((e.loc.stem(&e.name)?.to_string(), e, None)));
    let from_agents = agents.iter().filter(|(_, _, gone)| *gone).filter_map(|(l, a, _)| {
        Some((l.to_string(), agent_entry(Path::new(a.plist.as_deref()?), &agents_dir)?, Some(l.to_string())))
    });

    let uid = unsafe { libc::getuid() };
    let mut hidden = [HashSet::new(), HashSet::new(), HashSet::new(), HashSet::new()];
    let mut cands: Vec<Candidate> = Vec::new();
    for (id, entry, label) in named.chain(from_agents) {
        let l = lower(&id);
        // 10 位团队编号或 group. 开头的是共享容器那一类，说不清是谁的。
        if !policy::looks_like_bundle_id(&id, 3, false) || l.starts_with("group.") || policy::split_team(&id).is_some() {
            continue;
        }
        if policy::is_apple_id(&id) || policy::is_own_id(&id) || known.covers(&l) || entry.is_link {
            continue;
        }
        if policy::static_refusal(&home, Purpose::Orphans, &entry.path).is_some() {
            continue;
        }
        if is_sdk(&l) {
            hidden[1].insert(l);
        } else if label.is_none() && !is_domain(&l) {
            // 启动项不看这一条：它的程序确实不在了，证据够硬。
            hidden[3].insert(l);
        } else if vendor(&l).is_some_and(|v| known.vendors.contains(&v)) {
            hidden[0].insert(l);
        } else if policy::is_sensitive(&l) {
            hidden[2].insert(l);
        } else if std::fs::symlink_metadata(&entry.path).is_ok_and(|md| md.uid() == uid) {
            cands.push(Candidate { id, entry, label });
        }
    }

    let paths: Vec<PathBuf> = cands.iter().map(|c| c.entry.path.clone()).collect();
    let progress = |p: walk::MeasureProgress| emit(json!({"type": "orphan_progress", "done": p.done, "total": p.total, "bytes": p.bytes, "files": p.files}));
    let sizes = walk::measure_with(&paths, &own_threads(), cancel, &|_, _| {}, Some(&progress)).items;

    // `com.gone.app.ShipIt` 并进 `com.gone.app`，结尾的 UUID 不算。
    let all: HashSet<String> = cands.iter().map(|c| lower(without_uuid(&c.id))).collect();
    let mut groups: HashMap<String, OrphanGroup> = HashMap::new();
    for (c, m) in cands.into_iter().zip(sizes) {
        let l = lower(without_uuid(&c.id));
        let key = dot_prefixes(&l, 3).filter(|p| all.contains(*p)).last().unwrap_or(&l).to_string();
        let shown = c.id[..key.len()].to_string();
        let mtime = c.entry.mtime.max(m.newest_mtime);
        let g = groups.entry(key).or_insert_with(|| OrphanGroup { bundle_id: shown, bytes: 0, mtime: 0, recent: false, items: Vec::new() });
        g.bytes += m.bytes;
        g.mtime = g.mtime.max(mtime);
        g.items.push(OrphanItem {
            path: c.entry.path.to_string_lossy().into_owned(),
            bytes: m.bytes,
            files: m.files,
            mtime,
            kind: c.entry.loc.kind,
            dev: c.entry.dev,
            ino: c.entry.ino,
            label: c.label,
        });
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(i64::MAX);
    let before = groups.len();
    let mut list: Vec<OrphanGroup> = groups
        .into_values()
        .filter(|g| req.keep_small || g.bytes >= SMALL_GROUP || g.items.iter().any(|i| matches!(i.kind, "launch_agent" | "prefs" | "byhost_prefs")))
        .collect();
    let small = before - list.len();
    for g in &mut list {
        g.recent = g.mtime > now - RECENT_SECS;
        g.items.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.path.cmp(&b.path)));
    }
    list.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.bundle_id.cmp(&b.bundle_id)));
    // 停下时大小和「最近用过」都不可靠：不给半截结果。
    let cancelled = cancel.load(Ordering::Relaxed);
    if cancelled {
        list.clear();
    }
    Ok(OrphansReport {
        orphans: list,
        complete: true,
        reason: None,
        fda,
        denied,
        hidden: Hidden { vendor: hidden[0].len(), sdk: hidden[1].len(), sensitive: hidden[2].len(), unclear: hidden[3].len(), small },
        cancelled,
        elapsed_ms: t0.elapsed().as_millis() as u64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prefixes_break_at_dots() {
        assert_eq!(dot_prefixes("a.b.c.d", 2).collect::<Vec<_>>(), ["a.b.c.d", "a.b.c", "a.b"]);
        assert_eq!(dot_prefixes("a.b", 3).count(), 0);
        assert_eq!(dot_prefixes("a", 1).collect::<Vec<_>>(), ["a"]);
    }

    #[test]
    fn vendors() {
        assert_eq!(vendor("com.Google.Chrome").as_deref(), Some("com.google"));
        assert_eq!(vendor("io.github.someone.app").as_deref(), Some("io.github.someone"));
        assert_eq!(vendor("com.example.Demo").as_deref(), Some("com.example.demo"));
        assert_eq!(vendor_token("com.google.chrome"), Some("google"));
        assert_eq!(vendor_token("md.obsidian"), None);
        assert_eq!(vendor_token("io.github.someone.app"), None);
    }

    #[test]
    fn product_folders() {
        let chrome = AppRef { bundle_id: Some("com.google.Chrome".into()), names: Some(vec!["Google Chrome".into()]), ..Default::default() };
        let k = product_keys(&chrome, "google");
        assert!(is_product("Chrome", &k) && !is_product("Chrome Beta", &k) && !is_product("GoogleUpdater", &k));
        let ws = AppRef { bundle_id: Some("com.jetbrains.WebStorm".into()), names: Some(vec!["WebStorm".into()]), ..Default::default() };
        let k = product_keys(&ws, "jetbrains");
        assert!(is_product("WebStorm2025.1", &k) && !is_product("PyCharm2025.1", &k));
    }

    #[test]
    fn enclosing_app_is_outermost() {
        assert_eq!(enclosing_app("/A/Foo.app/Contents/Bar.app/x"), Some("/A/Foo.app"));
        assert_eq!(enclosing_app("/usr/bin/true"), None);
    }

    #[test]
    fn domains_and_uuid_tails() {
        for ok in ["com.a.b", "CN.a.b", "company.thebrowser.browser", "app.foo.bar", "dev.x.y"] {
            assert!(is_domain(ok), "{ok}");
        }
        for no in ["GUI.for.SingBox", "unity.co.game", "jetbrains.iu.253", "auth.tests.x", "local.me.tool", "a.b.c", "12.b.c"] {
            assert!(!is_domain(no), "{no}");
        }
        assert_eq!(without_uuid("com.a.tests.0A1B2C3D-0000-1111-2222-333344445555"), "com.a.tests");
        assert_eq!(without_uuid("com.a.tests"), "com.a.tests");
        assert!(DOMAINS.is_sorted());
    }
}

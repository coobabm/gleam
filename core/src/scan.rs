//! 只读扫描：按规则列出每个分类下的子项和它们实际占用的磁盘空间。

use crate::open_files::{process_name, OpenFiles};
use crate::reclaim::{measure, together, Ties, Together};
use crate::rules::{drag_copy_settled, mounted_volumes, rules, volume_trash_rules, Filter, Rule, CATEGORY_ORDER, DRAG_GROUP};
use crate::seen::{self, Detail, Known, State};
use crate::util::{home_dir, unix_secs, SetOnDrop};
use crate::{ai_models, temp_cache};
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

#[derive(Debug, Default, Deserialize)]
pub struct ScanOptions {
    /// 覆盖家目录，测试用。默认取 `$HOME`。
    #[serde(default)]
    pub home: Option<String>,
    /// 正在运行的应用的 bundle id，这些应用的缓存默认不勾选。
    #[serde(default)]
    pub running_bundle_ids: Vec<String>,
    /// 只扫这些分类；为空时扫全部。
    #[serde(default)]
    pub categories: Option<Vec<String>>,
    /// `gleam_begin()` 预留的操作编号，用来让“开始前就按了停止”也能生效。只在 C 接口里用。
    #[serde(default)]
    pub op: Option<u64>,
    /// 为 true 时最后返回的报告里不带子项列表（`items` 为空数组），
    /// 因为子项已经随 `category_done` 事件发过一遍了。
    #[serde(default)]
    pub summary_only: bool,
    /// 同时扫描其他本地卷上的废纸篓（`<卷>/.Trashes/<uid>`，分组 `volume_trash`，默认不勾）。
    /// 默认关闭：读外接卷可能弹出“可移除的宗卷”权限提示。
    #[serde(default)]
    pub include_volume_trash: bool,
    /// 同时列出本地 AI 模型（分类 `ai_models`，默认全不勾）。默认关闭：旧界面不认识这个分类，
    /// 会把几十 GB 的模型算进“找到的垃圾”里。在 `categories` 里点名要也可以。
    #[serde(default)]
    pub include_ai_models: bool,
    /// 只重新看这几项：路径 → 上次扫描给它的 [`Item::seen`]。规则、大小、默认勾不勾都和平时一样现算，
    /// 和上次说的对不上的，原因写在 [`Item::changed`] 里。界面打开清理确认框之前用它，确认框里写的才是现在的样子。
    #[serde(default)]
    pub only: Option<HashMap<String, String>>,
    /// 测试用：代替真实挂载列表的卷目录。不从 JSON 读，外部调用方无法指定。
    #[serde(skip)]
    pub volumes: Option<Vec<PathBuf>>,
    /// 测试用：代替真实的用户临时缓存目录。不从 JSON 读。
    #[serde(skip)]
    pub temp_cache: Option<PathBuf>,
    /// 测试用：代替现在的时间。不从 JSON 读。
    #[serde(skip)]
    pub now: Option<SystemTime>,
}

pub(crate) fn is_zero(n: &u64) -> bool {
    *n == 0
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Item {
    pub path: String,
    pub name: String,
    pub group: String,
    pub bytes: u64,
    pub files: u64,
    pub selected: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<i64>,
    /// 删掉它实际能腾出的空间，不大于 `bytes`。见 [`crate::reclaim`]。
    #[serde(default)]
    pub reclaimable: u64,
    /// 它还用着、但别的模型也在用的共享内容，不算在 `bytes` 里，删它时会留着。
    #[serde(default, skip_serializing_if = "is_zero")]
    pub shared_bytes: u64,
    /// 只能看：删除时一定会被拒绝，原因在 `reason` 里。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub view_only: bool,
    /// 里面有下载来的 AI 模型：不管哪一类都默认不勾，界面要写明，也不要让“全部选中”带上它。
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub has_models: bool,
    /// 给人看的一句说明（为什么默认不勾、为什么不能删、删了会怎样）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// 扫描时看到的是哪一个东西，删除时原样带回来，见 [`crate::seen`]。能删的每一项都有，只能看的可能没有。
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub seen: String,
    /// 只在 [`ScanOptions::only`] 时有：上次扫描之后变了什么，不能照上次的勾选删。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changed: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CategoryResult {
    pub id: String,
    pub bytes: u64,
    pub files: u64,
    pub items: Vec<Item>,
    /// 至少有一个根目录因为权限读不了（多半是没有“完全磁盘访问权限”）。
    pub denied: bool,
    /// 各项 `reclaimable` 之和，不含只能看的项。
    #[serde(default)]
    pub reclaimable: u64,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ScanReport {
    pub categories: Vec<CategoryResult>,
    pub total_bytes: u64,
    pub total_files: u64,
    pub elapsed_ms: u64,
    pub cancelled: bool,
    /// 各分类 `reclaimable` 之和。
    #[serde(default)]
    pub total_reclaimable: u64,
    /// 几项全都删掉时还能多腾出来的，见 [`Together`]。不算在上面的合计里，只列都能删的。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub together: Vec<Together>,
}

/// 扫描过程中共享的计数器。
pub(crate) struct Progress<'a> {
    pub bytes: AtomicU64,
    /// 到现在为止已经能确定腾得出来的（`reclaimable` 的下限，只增不减）。要等一项全部读完才知道的
    /// 那部分（整组克隆、硬链接），读完时一次补上，所以一个分类扫完时正好等于它的 `reclaimable`。
    pub reclaimable: AtomicU64,
    pub files: AtomicU64,
    pub current: Mutex<String>,
    pub cancel: &'a AtomicBool,
    /// 有多个硬链接的文件只算一次。
    seen_inodes: Mutex<HashSet<(u64, u64)>>,
    /// 各项里和外面共用的内容，全部量完之后用（见 [`together`]）。
    pub ties: Mutex<Ties>,
}

impl<'a> Progress<'a> {
    pub fn new(cancel: &'a AtomicBool) -> Self {
        Self {
            bytes: AtomicU64::new(0),
            reclaimable: AtomicU64::new(0),
            files: AtomicU64::new(0),
            current: Mutex::new(String::new()),
            cancel,
            seen_inodes: Mutex::new(HashSet::new()),
            ties: Mutex::default(),
        }
    }

    pub fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }

    /// 这个 inode 是不是这次扫描里第一次遇到。
    pub fn first_sight(&self, dev: u64, ino: u64) -> bool {
        self.seen_inodes.lock().unwrap_or_else(|e| e.into_inner()).insert((dev, ino))
    }

    /// 读完一个目录，累加进度；每过 64 个文件更新一次“正在看哪里”。
    pub fn add(&self, bytes: u64, reclaimable: u64, files: u64, path: &Path) {
        self.bytes.fetch_add(bytes, Ordering::Relaxed);
        self.reclaimable.fetch_add(reclaimable, Ordering::Relaxed);
        let before = self.files.fetch_add(files, Ordering::Relaxed);
        if before / 64 != (before + files) / 64 {
            if let Ok(mut cur) = self.current.try_lock() {
                *cur = path.to_string_lossy().into_owned();
            }
        }
    }
}

struct RootListing {
    entries: Vec<(PathBuf, String)>,
    dev: u64,
    denied: bool,
}

fn list_root(rule: &Rule) -> RootListing {
    let empty = |denied| RootListing { entries: vec![], dev: 0, denied };
    let md = match fs::symlink_metadata(&rule.root) {
        Ok(m) => m,
        Err(e) => return empty(e.kind() == ErrorKind::PermissionDenied),
    };
    // 根目录本身是符号链接或不是目录时不碰。
    if !md.file_type().is_dir() {
        return empty(false);
    }
    let rd = match fs::read_dir(&rule.root) {
        Ok(rd) => rd,
        Err(e) => return empty(e.kind() == ErrorKind::PermissionDenied),
    };
    let entries = rd
        .filter_map(|e| e.ok())
        .filter(|e| rule.filter.wants_dir().is_none_or(|want| e.file_type().is_ok_and(|t| t.is_dir() == want)))
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().into_owned();
            rule.filter.permits(&name).then(|| (e.path(), name))
        })
        .collect();
    RootListing { entries, dev: md.dev(), denied: false }
}

pub type Emit<'a> = &'a (dyn Fn(serde_json::Value) + Sync);

/// 用公司或应用的名字、而不是 bundle id 起名的缓存目录，名字又和 id 里的写法对不上的（其余的见 [`named_in`]）。
const VENDOR_DIRS: &[(&str, &str)] = &[("bravesoftware", "com.brave.browser"), ("microsoft edge", "com.microsoft.edgemac")];

/// 目录名就是 bundle id 里的一段：`Google` 对 `com.google.chrome`，`Citro Labs` 对 `com.citrolabs.ego.lite`，
/// `Codex` 对 `com.openai.codex`。同一家公司的另一个应用开着也算，宁可少勾。两三个字母的太容易碰巧，不认。
fn named_in(lower: &str, id: &str) -> bool {
    let plain: String = lower.chars().filter(|c| !matches!(c, ' ' | '-' | '_')).collect();
    plain.len() > 3 && id.split('.').skip(1).any(|part| part.chars().filter(|c| !matches!(c, '-' | '_')).eq(plain.chars()))
}

const MODELS_REASON: &str = "里面有下载来的 AI 模型，删了要用时得重新下载";
const SHADER_REASON: &str = "删后应用第一次打开会重新编译着色器，短暂变慢";

/// 这个子项是否属于正在运行的应用（`running` 里是小写的 bundle id）。只会让子项默认不勾，不会多删。
///
/// - 应用缓存：名字等于 bundle id，或以 “bundle id.” 开头（例如 Squirrel 更新器的 `<id>.ShipIt`），
///   或者是用公司、应用的名字起名的目录（Chrome 的缓存在 `Google/Chrome`），见 [`named_in`] 和 [`VENDOR_DIRS`]。
///   名字对不上的，还有 [`watches_open`] 那一道：里面有文件正开着就算。
/// - Xcode 自己的缓存：Xcode 开着时不勾；模拟器缓存：Xcode 或模拟器开着时不勾。
///   DerivedData 照常勾选：Xcode 开着时删掉它很常见，Xcode 会重新生成。
/// - 临时缓存：同应用缓存，再加上辅助进程（`<应用>.helper`）。
pub(crate) fn is_running(name: &str, rule: &Rule, running: &HashSet<String>) -> bool {
    if running.is_empty() {
        return false;
    }
    let lower = name.to_lowercase();
    let is_app = || {
        running.contains(&lower)
            || running
                .iter()
                .any(|id| lower.len() > id.len() && lower.starts_with(id.as_str()) && lower.as_bytes()[id.len()] == b'.')
    };
    match rule.group {
        // 辅助进程的名字不一定以应用的 id 开头：应用是 com.x.ego.lite，辅助进程却是 com.x.ego.helper。
        temp_cache::GROUP => {
            is_app()
                || temp_cache::helper_base(&lower)
                    .is_some_and(|base| running.iter().any(|id| id == base || id.starts_with(&format!("{base}."))))
        }
        "app_cache" => {
            is_app()
                || running.iter().any(|id| named_in(&lower, id))
                || VENDOR_DIRS.iter().any(|(dir, id)| *dir == lower && running.contains(*id))
        }
        "xcode_cache" => running.contains("com.apple.dt.xcode"),
        "simulator_cache" => running.contains("com.apple.dt.xcode") || running.contains("com.apple.iphonesimulator"),
        _ => false,
    }
}

/// 正在运行的应用的 id，比较时一律用小写。
pub(crate) fn lowercased(ids: &[String]) -> HashSet<String> {
    ids.iter().map(|s| s.to_lowercase()).collect()
}

/// 里面有文件正被别的进程打开着就算在用的几条规则：应用缓存、临时缓存、拖放副本。
/// 日志不看：写日志的程序一直开着它，删了也只是从新的一份接着写。
pub(crate) fn watches_open(rule: &Rule) -> bool {
    matches!(rule.group, "app_cache" | temp_cache::GROUP | DRAG_GROUP)
}

/// 这几条规则的根目录，解析过符号链接。
pub(crate) fn watched_roots<'a>(rules: impl IntoIterator<Item = &'a Rule>) -> Vec<PathBuf> {
    rules.into_iter().filter(|r| watches_open(r)).filter_map(|r| r.root.canonicalize().ok()).collect()
}

/// 这一类里要不要看有没有混着模型：只有应用缓存（模型那一类自己就是模型，别的地方不会有）。
pub(crate) fn may_hide_models(rule: &Rule) -> bool {
    rule.category == "user_caches"
}

pub fn run(opts: &ScanOptions, cancel: &AtomicBool, emit: Emit) -> ScanReport {
    let started = Instant::now();
    let home = opts.home.as_ref().map(PathBuf::from).unwrap_or_else(home_dir);
    let mut all_rules = rules(&home);
    if opts.include_volume_trash {
        let volumes = opts.volumes.clone().unwrap_or_else(mounted_volumes);
        all_rules.extend(volume_trash_rules(&volumes));
    }
    // 临时缓存目录由引擎自己取，家目录被换掉时没有（见 temp_cache::root_for）。
    let temp_root = opts.temp_cache.clone().or_else(|| temp_cache::root_for(&home));
    if let Some(root) = &temp_root {
        all_rules.extend(temp_cache::rules(root));
    }
    let now = opts.now.unwrap_or_else(SystemTime::now);
    let running = lowercased(&opts.running_bundle_ids);
    let wanted: Vec<&str> = CATEGORY_ORDER
        .iter()
        .copied()
        .filter(|c| match &opts.categories {
            Some(w) => w.iter().any(|x| x == c),
            None => *c != ai_models::CATEGORY || opts.include_ai_models,
        })
        .collect();

    emit(json!({ "type": "started", "categories": wanted }));

    let progress = Progress::new(cancel);
    let current_category = Mutex::new(String::new());
    let finished = AtomicBool::new(false);
    let mut results = Vec::new();
    let mut deletable: HashSet<String> = HashSet::new();
    let mut shared: Vec<Together> = Vec::new();
    // 哪些文件正被别的进程打开着。只有应用缓存、临时缓存、拖放副本和模型要看，用到时才查，只查一次。
    let open_files = OnceLock::new();
    let open_files = || {
        open_files.get_or_init(|| {
            let mut roots = Vec::new();
            if wanted.contains(&"user_caches") {
                roots.extend(watched_roots(&all_rules));
            }
            if wanted.contains(&ai_models::CATEGORY) {
                roots.extend(ai_models::watched_roots(&home));
            }
            roots.sort_unstable();
            roots.dedup();
            OpenFiles::snapshot(&roots)
        })
    };

    std::thread::scope(|s| {
        // 第一句：主体无论正常结束还是 panic，进度线程都会停下（见 SetOnDrop）。
        let _done = SetOnDrop(&finished);
        // 进度上报线程：约 30 Hz，界面据此平滑地滚动数字。
        s.spawn(|| {
            while !finished.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(33));
                let path = progress.current.lock().map(|c| c.clone()).unwrap_or_default();
                let cat = current_category.lock().map(|c| c.clone()).unwrap_or_default();
                emit(json!({
                    "type": "progress",
                    "category": cat,
                    "bytes": progress.bytes.load(Ordering::Relaxed),
                    "reclaimable": progress.reclaimable.load(Ordering::Relaxed),
                    "files": progress.files.load(Ordering::Relaxed),
                    "path": path,
                }));
            }
        });
        // 查打开的文件要几十毫秒，和量大小同时做。
        if wanted.contains(&"user_caches") || wanted.contains(&ai_models::CATEGORY) {
            s.spawn(open_files);
        }

        for cat in &wanted {
            if cancel.load(Ordering::Relaxed) {
                break;
            }
            *current_category.lock().unwrap() = cat.to_string();
            emit(json!({ "type": "category_started", "id": cat }));
            let mut denied = false;
            let mut items: Vec<Item> = Vec::new();
            if *cat == ai_models::CATEGORY {
                let found = ai_models::scan(&home, &progress, open_files());
                (items, denied) = (found.items, found.denied);
                shared.extend(found.together);
            }
            for rule in all_rules.iter().filter(|r| r.category == *cat) {
                let mut listing = list_root(rule);
                denied |= listing.denied;
                if matches!(rule.filter, Filter::DragCopies) {
                    listing.entries.retain(|(path, _)| drag_copy_settled(path, now));
                }
                if let Some(only) = &opts.only {
                    listing.entries.retain(|(path, _)| only.contains_key(&*path.to_string_lossy()));
                }
                if listing.entries.is_empty() {
                    continue;
                }
                let open = watches_open(rule).then(|| rule.root.canonicalize().ok()).flatten().map(|root| (open_files(), root));
                let dev = listing.dev;
                let detail = Detail::of(rule);
                let mut found: Vec<Item> = listing
                    .entries
                    .par_iter()
                    .filter_map(|(path, name)| {
                        let md = fs::symlink_metadata(path).ok()?;
                        // 在量大小之前记下来：量到一半被换掉的、改过的，删的时候也对不上。
                        let at = detail.watches_inside(&md).then(seen::now_ns);
                        let id = seen::token_at(path, &md, detail);
                        let sizes = measure(path, dev, &progress);
                        if sizes.bytes == 0 {
                            return None;
                        }
                        let user = open.as_ref().and_then(|(o, root)| o.user_of(&root.join(name)));
                        let in_use = user.is_some() || is_running(name, rule, &running);
                        let shader = rule.group == temp_cache::GROUP && temp_cache::SHADER_DIRS.contains(&name.as_str());
                        let note = match (shader, in_use) {
                            (true, _) => Some("shader_cache"),
                            (_, true) => Some("running"),
                            _ => None,
                        };
                        let has_models = sizes.models && may_hide_models(rule);
                        let state = State { models: has_models, used: in_use, at };
                        let then = opts.only.as_ref().and_then(|o| o.get(&*path.to_string_lossy()));
                        let changed = then
                            .and_then(|t| Known::read(t).check(&id, state, |since| seen::touched_since(path, since, cancel)).err());
                        Some(Item {
                            path: path.to_string_lossy().into_owned(),
                            name: name.clone(),
                            group: rule.group.to_string(),
                            bytes: sizes.bytes,
                            files: sizes.files,
                            reclaimable: sizes.reclaimable,
                            selected: rule.default_selected && !in_use && !has_models,
                            has_models,
                            note: note.map(str::to_string),
                            reason: match user {
                                _ if shader => Some(SHADER_REASON.into()),
                                Some(pid) => Some(format!("“{}”正在使用", process_name(pid))),
                                None => has_models.then(|| MODELS_REASON.into()),
                            },
                            modified: md.modified().ok().map(unix_secs),
                            seen: state.mark(&id),
                            changed: changed.map(|c| seen::what(c).to_string()),
                            ..Default::default()
                        })
                    })
                    .collect();
                items.append(&mut found);
            }
            items.sort_by(|a, b| b.bytes.cmp(&a.bytes));
            let mut result = CategoryResult {
                id: cat.to_string(),
                bytes: items.iter().map(|i| i.bytes).sum(),
                files: items.iter().map(|i| i.files).sum(),
                reclaimable: items.iter().filter(|i| !i.view_only).map(|i| i.reclaimable).sum(),
                items,
                denied,
            };
            emit(json!({ "type": "category_done", "category": &result }));
            deletable.extend(result.items.iter().filter(|i| !i.view_only).map(|i| i.path.clone()));
            if opts.summary_only {
                result.items = Vec::new();
            }
            results.push(result);
        }
    });

    shared.extend(together(&progress));
    // 有一项没列出来或者不能删，这几项就永远凑不齐，说了也白说。
    shared.retain(|t| t.paths.iter().all(|p| deletable.contains(p)));
    let report = ScanReport {
        together: shared,
        total_bytes: results.iter().map(|c| c.bytes).sum(),
        total_files: results.iter().map(|c| c.files).sum(),
        total_reclaimable: results.iter().map(|c| c.reclaimable).sum(),
        categories: results,
        elapsed_ms: started.elapsed().as_millis() as u64,
        cancelled: cancel.load(Ordering::Relaxed),
    };
    emit(json!({ "type": "finished", "total_bytes": report.total_bytes, "cancelled": report.cancelled }));
    report
}

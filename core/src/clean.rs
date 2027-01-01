//! 删除。每条路径删除前都按扫描规则重新核对一遍：
//!
//! - 必须是绝对路径，不含 `.` / `..`；
//! - 父目录解析掉符号链接后，必须严格位于某条规则的根目录之下（根目录本身不删）；
//!   根目录自己是符号链接时这条规则不算数，和扫描一致；
//! - 根目录下第一层的名字必须被该规则允许，而且要和磁盘上的写法逐字节一致
//!   （APFS 会把大小写和 Unicode 变体折叠成同一个名字，`Cloud\u{212A}it` 打开的其实是 `CloudKit`）；
//! - 不跟随符号链接（删的是链接本身），不跨文件系统；
//! - 临时缓存、拖放副本、AI 模型的规则只能整个删掉指定那一层的条目，而且类型、所有者要对；
//!   拖放副本要放够一天；模型要重新确认没有别的模型在用、没有进程正打开着；
//! - 请求里带着扫描时的标记（[`seen`]），路径上现在要还是当时那一个东西，核对时和动手前各比一次；
//!   扫描之后才下载到里面的 AI 模型、才打开的应用、才放进废纸篓那个文件夹的东西，用户都不知道，也不删。
//!   界面走的 C 接口一定要带标记；命令行里手写的路径没有扫描过，用核对那一刻看到的代替。
//!
//! 真正删除时不再按路径找文件：从规则根目录开始用 `openat(O_NOFOLLOW)` 一层层打开目录，
//! 之后的 `fstatat` / `unlinkat` 都对着目录句柄做。删除途中就算有目录被换成符号链接，
//! 也只会删掉链接本身，不会顺着它删到别处（和 Rust 标准库修 CVE-2022-21658 的做法相同），
//! 也不受 PATH_MAX（1024 字节）的限制。

use crate::open_files::OpenFiles;
use crate::reclaim::{before_unlink, measure, Unlink};
use crate::rules::{drag_copy_half_deleted, drag_copy_settled, mounted_volumes, rules, volume_trash_rules, Filter, Rule};
use crate::scan::{is_running, lowercased, may_hide_models, watched_roots, watches_open, Emit, Progress};
use crate::util::{check_home, home_dir, SetOnDrop};
use crate::seen::{self, Detail, Known, Stamp, State};
use crate::{ai_models, temp_cache};
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::ffi::{c_void, CStr, CString, OsString};
use std::fs;
use std::io;
use std::mem::MaybeUninit;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

#[derive(Debug, Default, Deserialize)]
pub struct CleanRequest {
    #[serde(default)]
    pub home: Option<String>,
    pub paths: Vec<String>,
    /// 和 `paths` 一一对应：扫描给出的 [`crate::scan::Item::seen`]。给了就必须每条都有，缺的不删；
    /// 整个不给（None）只有直接调用 Rust 函数时才行，C 接口不收。
    #[serde(default)]
    pub seen: Option<Vec<Option<String>>>,
    /// `gleam_begin()` 预留的操作编号，见 `gleam_core.h`。只在 C 接口里用。
    #[serde(default)]
    pub op: Option<u64>,
    /// 允许删除其他本地卷上废纸篓里的东西（和 `ScanOptions::include_volume_trash` 对应）。默认关闭。
    #[serde(default)]
    pub include_volume_trash: bool,
    /// 现在正在运行的应用的 bundle id。扫描之后才打开的应用，它的缓存不删（标记里没有写着“正在用”）。
    #[serde(default)]
    pub running_bundle_ids: Vec<String>,
    /// 测试用：代替真实挂载列表的卷目录。不从 JSON 读。
    #[serde(skip)]
    pub volumes: Option<Vec<PathBuf>>,
    /// 测试用：代替真实的用户临时缓存目录。不从 JSON 读，外部请求指定不了。
    #[serde(skip)]
    pub temp_cache: Option<PathBuf>,
    /// 测试用：代替现在的时间。不从 JSON 读。
    #[serde(skip)]
    pub now: Option<SystemTime>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Failure {
    pub path: String,
    pub error: String,
    /// 这一项虽然没删干净，但里面已经删掉了多少（字节）。界面用它把这一项的大小改成剩下的。
    pub freed: u64,
    /// 其中实际腾出的，和 `reclaimable` 同一种口径。
    #[serde(default)]
    pub reclaimed: u64,
    /// 里面已经删掉了一部分：剩下的这些现在的标记，接着删时用它代替扫描时的。
    /// 里面的变动是我们自己删出来的，拿旧标记来比会说“里面又有改动”。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct CleanReport {
    /// 删掉的东西占用的大小（和扫描的 `bytes` 同一种口径）。
    pub freed_bytes: u64,
    pub removed: Vec<String>,
    pub failed: Vec<Failure>,
    pub cancelled: bool,
    /// 实际腾出的空间（和扫描的 `reclaimable` 同一种口径）：还和别处共用的 APFS 克隆不算。
    #[serde(default)]
    pub reclaimed_bytes: u64,
}

// ---------------------------------------------------------------------------
// 核对

/// 一条核对通过的删除目标。
struct Target {
    /// 解析掉符号链接后的真实路径。
    real: PathBuf,
    /// 规则根目录（已解析）和它的 (dev, ino)。
    root: PathBuf,
    root_id: (u64, u64),
    /// 从根目录往下到目标父目录的各层名字，不含目标自己。
    between: Vec<OsString>,
    /// 父目录的 (dev, ino)，删除前打开时再核对一次。
    parent_id: (u64, u64),
    name: OsString,
    /// 核对时它的标记。真正动手之前（父目录已经打开）再算一遍，要一模一样。
    seen: (Detail, String),
    /// 废纸篓里的东西：允许解开用户自己加的锁和只读权限后再删。
    trash: bool,
    /// 拖放副本：核对时用的“现在”。删到一半停下要记下来，见 [`drag_copy_half_deleted`]。
    drag: Option<SystemTime>,
    /// 要先一起删掉的：模型放在 `hub/blobs` 里、只有它自己在用的文件。
    /// 先删它们再删模型文件夹：中途停下的话模型还在列表里，可以接着删；反过来就再也找不到主人了。
    first: Vec<Target>,
    /// 删除期间拿着的锁（Hugging Face 共享内容的）。
    _lock: Option<fs::File>,
}

/// 一条规则的根目录，核对时算一次。
struct Root {
    rule: Rule,
    real: PathBuf,
    id: (u64, u64),
}

/// `name` 是否是根目录下第一层某一项在磁盘上的原样写法。每个根目录只读一次。
fn on_disk(
    listings: &mut HashMap<PathBuf, Result<HashSet<OsString>, String>>,
    root: &Path,
    name: &std::ffi::OsStr,
) -> Result<bool, String> {
    let listing = listings.entry(root.to_path_buf()).or_insert_with(|| {
        fs::read_dir(root)
            .map(|rd| rd.filter_map(|e| e.ok().map(|e| e.file_name())).collect())
            .map_err(|e| format!("根目录读不到：{e}"))
    });
    match listing {
        Ok(names) => Ok(names.contains(name)),
        Err(e) => Err(e.clone()),
    }
}

/// 按规则核对路径。一次删除共用一个，根目录的解析结果和第一层名单只取一次。
struct Validator {
    roots: Vec<Root>,
    /// 根目录（已解析）→ 磁盘上第一层的名字，原样字节。
    listings: HashMap<PathBuf, Result<HashSet<OsString>, String>>,
    home: PathBuf,
    now: SystemTime,
    /// 正在运行的应用（小写的 bundle id）。
    running: HashSet<String>,
    /// 应用缓存、临时缓存、拖放副本里哪些文件正被打开着，用到时才查，只查一次。
    open: Option<OpenFiles>,
}

impl Validator {
    /// `home` 要先过 [`check_home`]。`extra` 是额外的规则（外接卷废纸篓）。
    fn new(home: &Path, temp_root: Option<PathBuf>, extra: Vec<Rule>, now: SystemTime) -> Self {
        let mut rules = rules(home);
        if let Some(root) = temp_root.or_else(|| temp_cache::root_for(home)) {
            rules.extend(temp_cache::rules(&root));
        }
        rules.extend(ai_models::rules(home));
        rules.extend(extra);
        let roots = rules
            .into_iter()
            .filter_map(|rule| {
                // 根目录本身是符号链接或不是目录时不算数（扫描也会跳过它）。
                let md = fs::symlink_metadata(&rule.root).ok()?;
                if !md.file_type().is_dir() {
                    return None;
                }
                let real = rule.root.canonicalize().ok()?;
                let md = fs::symlink_metadata(&real).ok()?;
                Some(Root { rule, real, id: (md.dev(), md.ino()) })
            })
            .collect();
        Validator { roots, listings: HashMap::new(), home: home.to_path_buf(), now, running: HashSet::new(), open: None }
    }

    /// `expect` 是扫描时的标记；None 表示没有扫描过（命令行里手写的路径）。
    fn check(&mut self, path: &Path, expect: Option<&str>, cancel: &AtomicBool) -> Result<Target, String> {
        if !path.is_absolute() {
            return Err("不是绝对路径".into());
        }
        if path
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return Err("路径里不能有 . 或 ..".into());
        }
        let name = path.file_name().ok_or("路径没有文件名")?;
        let parent = path.parent().ok_or("路径没有父目录")?;
        let real_parent = parent
            .canonicalize()
            .map_err(|e| format!("父目录无法解析：{e}"))?;
        let real = real_parent.join(name);
        let item_md = fs::symlink_metadata(&real).map_err(|e| format!("读不到：{e}"))?;

        for root in &self.roots {
            let Ok(rest) = real.strip_prefix(&root.real) else { continue };
            let Some(Component::Normal(first)) = rest.components().next() else {
                continue; // rest 为空：就是根目录本身
            };
            if !root.rule.filter.permits(&first.to_string_lossy()) {
                continue;
            }
            // 只能整个删的规则：层数不对就不算数。
            let exact = root.rule.filter.exact_depth();
            if exact.is_some_and(|n| rest.components().count() != n) {
                continue;
            }
            // 名字过滤只认磁盘上的原样写法，别名（大小写、Unicode 折叠）一律拒绝。
            if !on_disk(&mut self.listings, &root.real, first)? {
                return Err("名字和磁盘上的不一致".into());
            }
            // 目标在第二层时，它自己的名字也要和磁盘上的一致（中间的目录已经解析成原样写法）。
            if exact.is_some_and(|n| n > 1) && !on_disk(&mut self.listings, &real_parent, name)? {
                return Err("名字和磁盘上的不一致".into());
            }
            if item_md.dev() != root.id.0 {
                return Err("和根目录不在同一个文件系统".into());
            }
            if exact.is_some() {
                check_whole_item(&root.rule.filter, &real, &item_md, self.now)?;
            }
            let detail = Detail::of(&root.rule);
            let now = seen::token_at(&real, &item_md, detail);
            if let Some(known) = expect.map(Known::read) {
                // 扫描时没说过、现在才有的两件事：里面多了模型，有程序开始用它
                let models = !known.knew_models() && may_hide_models(&root.rule) && holds_models(&real, root.id.0, cancel);
                let used = is_running(&first.to_string_lossy(), &root.rule, &self.running)
                    || watches_open(&root.rule) && {
                        let open = self.open.get_or_insert_with(|| OpenFiles::snapshot(&watched_roots(self.roots.iter().map(|r| &r.rule))));
                        open.user_of(&real).is_some()
                    };
                known.check(&now, State { models, used, at: None }, |since| seen::touched_since(&real, since, cancel))?;
            }
            let mut target = target_under(root, real, root.rule.category == "trash", (detail, now))?;
            target.drag = matches!(root.rule.filter, Filter::DragCopies).then_some(self.now);
            if root.rule.category == ai_models::CATEGORY {
                let removal = ai_models::check_removal(&self.home, &root.rule, &target.real)?;
                target.first = removal
                    .shared
                    .into_iter()
                    .map(|p| {
                        let md = fs::symlink_metadata(&p).map_err(|e| format!("读不到：{e}"))?;
                        let now = seen::token_at(&p, &md, detail);
                        target_under(root, p, false, (detail, now))
                    })
                    .collect::<Result<_, _>>()?;
                target._lock = removal.lock;
            }
            return Ok(target);
        }
        Err("不在任何清理规则允许的范围内".into())
    }
}

/// 里面有没有 AI 模型，和扫描时看的办法一样。中途按了停止就当没有：反正接下来什么也不会删。
fn holds_models(path: &Path, dev: u64, cancel: &AtomicBool) -> bool {
    measure(path, dev, &Progress::new(cancel)).models
}

/// 只能整个删的规则，除了名字和层数还要满足的条件。
fn check_whole_item(filter: &Filter, real: &Path, md: &fs::Metadata, now: SystemTime) -> Result<(), String> {
    let want_dir = filter.wants_dir().unwrap_or(true);
    let kind = md.file_type();
    if if want_dir { !kind.is_dir() } else { !kind.is_file() } {
        return Err(if want_dir { "不是文件夹" } else { "不是普通文件" }.into());
    }
    if md.uid() != unsafe { libc::getuid() } {
        return Err("不属于当前用户".into());
    }
    if matches!(filter, Filter::DragCopies) && !drag_copy_settled(real, now) {
        return Err("一天之内还动过，先不删".into());
    }
    Ok(())
}

/// 根目录 `root` 下面、真实路径为 `real` 的删除目标。
fn target_under(root: &Root, real: PathBuf, trash: bool, seen: (Detail, String)) -> Result<Target, String> {
    let rest = real.strip_prefix(&root.real).map_err(|_| "不在规则根目录下".to_string())?;
    let name = rest.file_name().ok_or("路径没有文件名")?.to_os_string();
    let between = rest
        .parent()
        .map(|p| p.components().map(|c| c.as_os_str().to_os_string()).collect())
        .unwrap_or_default();
    let parent = real.parent().ok_or("路径没有父目录")?;
    let parent_md = fs::metadata(parent).map_err(|e| format!("父目录读不到：{e}"))?;
    Ok(Target {
        root: root.real.clone(),
        root_id: root.id,
        between,
        parent_id: (parent_md.dev(), parent_md.ino()),
        name,
        seen,
        trash,
        real,
        drag: None,
        first: Vec::new(),
        _lock: None,
    })
}

/// 核对路径能否删除；可以的话返回解析后的真实路径和它所在文件系统的设备号。
pub fn validate(path: &Path, home: &Path) -> Result<(PathBuf, u64), String> {
    check_home(home)?;
    Validator::new(home, None, Vec::new(), SystemTime::now()).check(path, None, &AtomicBool::new(false)).map(|t| (t.real, t.root_id.0))
}

/// 同 [`validate`]，但临时缓存目录和现在的时间由 `req` 给（测试用的字段）。
#[doc(hidden)]
pub fn validate_as(path: &Path, req: &CleanRequest) -> Result<PathBuf, String> {
    let home = req.home.as_ref().map(PathBuf::from).unwrap_or_else(home_dir);
    check_home(&home)?;
    validator_for(req, &home).check(path, None, &AtomicBool::new(false)).map(|t| t.real)
}

fn validator_for(req: &CleanRequest, home: &Path) -> Validator {
    let extra = if req.include_volume_trash {
        volume_trash_rules(&req.volumes.clone().unwrap_or_else(mounted_volumes))
    } else {
        Vec::new()
    };
    let mut v = Validator::new(home, req.temp_cache.clone(), extra, req.now.unwrap_or_else(SystemTime::now));
    v.running = lowercased(&req.running_bundle_ids);
    v
}

// ---------------------------------------------------------------------------
// 对着目录句柄的系统调用。所有按名字的操作都先过 check_name。

/// 并行删除只用在靠近顶层的这几层。更深的地方在一个线程里用显式栈逐个删，
/// 这样线程栈不随目录深度增长，同时打开的目录句柄也有个上限。
const PAR_DEPTH: usize = 6;
/// 目录层级上限，超过时这一项报错、不再往下删。
const MAX_DEPTH: usize = 1024;
/// 用户可以自己加、也可以自己去掉的锁（Finder 的“已锁定”就是 UF_IMMUTABLE）。
const UF_LOCK: u32 = libc::UF_IMMUTABLE | libc::UF_APPEND;

/// 目录里的一个名字只能是单层的：不能为空，不能是 `.` 或 `..`，不能含 `/`。
/// `readdir` 会返回 `.` 和 `..`，`..` 一旦漏进 openat/unlinkat，就会一路往上删。
fn check_name(name: &CStr) -> io::Result<()> {
    let b = name.to_bytes();
    if b.is_empty() || b == b"." || b == b".." || b.contains(&b'/') {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "非法的名字"));
    }
    Ok(())
}

fn cvt(r: libc::c_int) -> io::Result<libc::c_int> {
    if r < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(r)
    }
}

fn fstat(fd: BorrowedFd) -> io::Result<libc::stat> {
    let mut st = MaybeUninit::<libc::stat>::uninit();
    cvt(unsafe { libc::fstat(fd.as_raw_fd(), st.as_mut_ptr()) })?;
    Ok(unsafe { st.assume_init() })
}

/// 不跟随符号链接的 stat。
fn lstat_at(dir: BorrowedFd, name: &CStr) -> io::Result<libc::stat> {
    check_name(name)?;
    let mut st = MaybeUninit::<libc::stat>::uninit();
    cvt(unsafe { libc::fstatat(dir.as_raw_fd(), name.as_ptr(), st.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) })?;
    Ok(unsafe { st.assume_init() })
}

const DIR_FLAGS: libc::c_int = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;

/// 打开子目录。O_NOFOLLOW：它要是已经被换成了符号链接，打开会失败。
fn open_dir_at(dir: BorrowedFd, name: &CStr) -> io::Result<OwnedFd> {
    check_name(name)?;
    let fd = cvt(unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), DIR_FLAGS) })?;
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

fn unlink_at(dir: BorrowedFd, name: &CStr, is_dir: bool) -> io::Result<()> {
    check_name(name)?;
    let flags = if is_dir { libc::AT_REMOVEDIR } else { 0 };
    cvt(unsafe { libc::unlinkat(dir.as_raw_fd(), name.as_ptr(), flags) })?;
    Ok(())
}

/// 改条目自己的权限，不跟随符号链接。
fn chmod_at(dir: BorrowedFd, name: &CStr, mode: libc::mode_t) -> io::Result<()> {
    check_name(name)?;
    cvt(unsafe { libc::fchmodat(dir.as_raw_fd(), name.as_ptr(), mode, libc::AT_SYMLINK_NOFOLLOW) })?;
    Ok(())
}

/// 读出目录里全部名字（不含 `.` 和 `..`），读完就关掉目录流，再开始删。
/// fdopendir 会接管传给它的句柄，所以给它一个复制的。
fn read_names(dir: BorrowedFd) -> io::Result<Vec<CString>> {
    let dup = cvt(unsafe { libc::fcntl(dir.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) })?;
    let dirp = unsafe { libc::fdopendir(dup) };
    if dirp.is_null() {
        let e = io::Error::last_os_error();
        unsafe { libc::close(dup) };
        return Err(e);
    }
    // 复制出来的句柄和原句柄共享读取位置，从头读。
    unsafe { libc::rewinddir(dirp) };
    let mut names = Vec::new();
    let result = loop {
        unsafe { *libc::__error() = 0 };
        let ent = unsafe { libc::readdir(dirp) };
        if ent.is_null() {
            let e = io::Error::last_os_error();
            break if e.raw_os_error() == Some(0) { Ok(()) } else { Err(e) };
        }
        let ent = unsafe { &*ent };
        let bytes = unsafe { std::slice::from_raw_parts(ent.d_name.as_ptr() as *const u8, ent.d_namlen as usize) };
        if bytes == b"." || bytes == b".." {
            continue;
        }
        match CString::new(bytes) {
            Ok(n) => names.push(n),
            Err(_) => break Err(io::Error::new(io::ErrorKind::InvalidData, "名字里有空字符")),
        }
    };
    unsafe { libc::closedir(dirp) };
    result.map(|()| names)
}

/// 目录句柄现在的路径，只在出错提示和测试钩子里用。
fn fd_path(fd: BorrowedFd) -> Option<PathBuf> {
    let mut buf = vec![0u8; libc::MAXPATHLEN as usize];
    if unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) } != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Some(PathBuf::from(std::ffi::OsStr::from_bytes(&buf[..end])))
}

/// 出错时给人看的路径。
fn shown(dir: BorrowedFd, name: &CStr) -> String {
    let base = fd_path(dir).map(|p| p.display().to_string()).unwrap_or_else(|| "…".into());
    format!("{base}/{}", name.to_string_lossy())
}

#[derive(Clone, Copy)]
enum Op {
    Read,
    Write,
}

/// 把系统错误换成能照着处理的话。
fn explain(e: &io::Error, op: Op) -> String {
    match (e.raw_os_error(), op) {
        (Some(libc::EPERM), _) => "已上锁或受系统保护".into(),
        (Some(libc::EACCES), Op::Read) => "没有读取权限".into(),
        (Some(libc::EACCES), Op::Write) => "没有写权限".into(),
        (Some(libc::EMFILE), _) | (Some(libc::ENFILE), _) => "同时打开的文件太多".into(),
        _ => e.to_string(),
    }
}

fn fail(dir: BorrowedFd, name: &CStr, e: &io::Error, op: Op) -> String {
    format!("{}: {}", shown(dir, name), explain(e, op))
}

fn is_denied(e: &io::Error) -> bool {
    matches!(e.raw_os_error(), Some(libc::EPERM) | Some(libc::EACCES))
}

fn is_dir(st: &libc::stat) -> bool {
    st.st_mode & libc::S_IFMT == libc::S_IFDIR
}

fn id_of(st: &libc::stat) -> (u64, u64) {
    (st.st_dev as u64, st.st_ino)
}

fn st_bytes(st: &libc::stat) -> u64 {
    (st.st_blocks.max(0) as u64).saturating_mul(512)
}

// ---------------------------------------------------------------------------
// 删除

/// 一次删除里所有目标共享的状态。
struct Shared<'a> {
    freed: &'a AtomicU64,
    /// 实际腾出的空间，见 [`CleanReport::reclaimed_bytes`]。
    reclaimed: &'a AtomicU64,
    cancel: &'a AtomicBool,
    /// 有多个硬链接的文件：(dev, ino) → 还没删的链接数。删到 0 才算真正释放了空间。
    links: &'a Mutex<HashMap<(u64, u64), u64>>,
    /// 完整的 APFS 克隆：(dev, 克隆组) → 还没删的份数。和硬链接同样的道理，删到 0 才腾出空间。
    clones: &'a Mutex<HashMap<(u64, u64), u64>>,
}

/// 登记一份：第一次遇到时记下删之前一共有几份。
fn enlist(map: &Mutex<HashMap<(u64, u64), u64>>, key: (u64, u64), total: u64) {
    map.lock().unwrap_or_else(|e| e.into_inner()).entry(key).or_insert(total);
}

/// 删掉了一份，返回是不是最后一份。
fn last_one(map: &Mutex<HashMap<(u64, u64), u64>>, key: (u64, u64)) -> bool {
    let mut map = map.lock().unwrap_or_else(|e| e.into_inner());
    let Some(left) = map.get_mut(&key) else { return false };
    *left = left.saturating_sub(1);
    let last = *left == 0;
    if last {
        map.remove(&key);
    }
    last
}

/// 删除一个目标时的上下文。
struct Ctx<'a> {
    shared: &'a Shared<'a>,
    /// 目标所在文件系统，遇到别的文件系统（挂载点）就跳过。
    dev: u64,
    /// 废纸篓：允许解开用户自己加的锁、补上自己的写权限再删。
    unlock: bool,
    relocks: Relocks,
}

impl Ctx<'_> {
    fn cancelled(&self) -> bool {
        self.shared.cancel.load(Ordering::Relaxed)
    }
    fn add_freed(&self, bytes: u64, reclaimed: u64) {
        self.shared.freed.fetch_add(bytes, Ordering::Relaxed);
        self.shared.reclaimed.fetch_add(reclaimed, Ordering::Relaxed);
    }
}

/// 解开过的、文件却可能留下来的锁。
///
/// 锁记在文件本身（inode）上，不在名字上：废纸篓里一个上锁的文件如果在别处还有硬链接，解开它，
/// 别处那一份也就没锁了。所以有多个链接的文件，解锁之前先打开它、记下原来的锁；这一项处理完以后
/// （成功、出错、取消、panic 都一样，靠 Drop），还剩着链接的就把锁加回去。
/// 等到最后才加，是因为同一个文件的几个链接可能都在这一项里，正由别的线程删着。
///
/// 每个文件只开一个句柄，链接全删光时马上关掉，所以同时开着的不会越积越多。
#[derive(Default)]
struct Relocks(Mutex<HashMap<(u64, u64), (OwnedFd, u32)>>);

impl Relocks {
    fn map(&self) -> std::sync::MutexGuard<'_, HashMap<(u64, u64), (OwnedFd, u32)>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// 解锁之前调用：记下 `st` 里的锁。打不开（比如没有读权限）就返回错误，这时不能解锁。
    fn hold(&self, parent: &Dir, name: &CStr, st: &libc::stat) -> io::Result<()> {
        check_name(name)?;
        let mut map = self.map();
        if map.contains_key(&id_of(st)) {
            return Ok(());
        }
        // 都不跟随链接：O_SYMLINK 打开链接本身。O_NONBLOCK：万一是命名管道也不会卡住。
        let link = st.st_mode & libc::S_IFMT == libc::S_IFLNK;
        let flags = libc::O_RDONLY
            | libc::O_NONBLOCK
            | libc::O_CLOEXEC
            | if link { libc::O_SYMLINK } else { libc::O_NOFOLLOW };
        let fd = cvt(unsafe { libc::openat(parent.fd().as_raw_fd(), name.as_ptr(), flags) })?;
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        if id_of(&fstat(fd.as_fd())?) != id_of(st) {
            return Err(io::Error::other("删除途中被替换"));
        }
        map.insert(id_of(st), (fd, st.st_flags & UF_LOCK));
        Ok(())
    }

    /// 删掉了 `key` 的一个链接：要是一个都不剩了，锁不用再加回去，句柄也可以关了。
    fn unlinked(&self, key: (u64, u64)) {
        let mut map = self.map();
        if map.get(&key).is_some_and(|(fd, _)| fstat(fd.as_fd()).is_ok_and(|st| st.st_nlink == 0)) {
            map.remove(&key);
        }
    }
}

impl Drop for Relocks {
    fn drop(&mut self) {
        for (fd, lock) in self.map().values() {
            if let Ok(st) = fstat(fd.as_fd()) {
                if st.st_nlink > 0 {
                    unsafe { libc::fchflags(fd.as_raw_fd(), st.st_flags | lock) };
                }
            }
        }
    }
}

/// 一个打开着的目录。`inside` 表示它属于正在删的这一项：只有这样的目录才允许为了删除改它的锁和权限，
/// 目标的父目录（比如 `~/.Trash` 本身）永远不动。
struct Dir {
    fd: OwnedFd,
    inside: bool,
}

impl Dir {
    fn fd(&self) -> BorrowedFd<'_> {
        self.fd.as_fd()
    }
}

/// 条目是不是当前用户自己的、没有系统保护标记（SF_*）。只有这样的才可以解锁。
fn unlockable(st: &libc::stat) -> bool {
    st.st_uid == unsafe { libc::getuid() } && st.st_flags & libc::SF_SETTABLE == 0
}

/// 废纸篓：给属于这一项的目录去掉用户锁、补上 u+rwx。
///
/// 不告诉调用方“改没改”：目录里的东西是并行删的，几个线程会同时碰到没有权限，只有第一个线程看到要改的地方，
/// 其他线程看到的已经是改好的目录。调用之后一律重试一次就对了。
fn unlock_dir(dir: &Dir) {
    if !dir.inside {
        return;
    }
    let Ok(st) = fstat(dir.fd()) else { return };
    if !unlockable(&st) {
        return;
    }
    if st.st_flags & UF_LOCK != 0 {
        unsafe { libc::fchflags(dir.fd().as_raw_fd(), st.st_flags & !UF_LOCK) };
    }
    if st.st_mode & libc::S_IRWXU != libc::S_IRWXU {
        unsafe { libc::fchmod(dir.fd().as_raw_fd(), (st.st_mode & 0o7777) | libc::S_IRWXU) };
    }
}

/// 改一个非目录条目的标记（锁就是其中两个），不跟随链接，也不用打开它（没有读权限的也能改）。
fn set_flags_at(dir: BorrowedFd, name: &CStr, flags: u32) -> io::Result<()> {
    check_name(name)?;
    let mut attrs: libc::attrlist = unsafe { std::mem::zeroed() };
    attrs.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
    attrs.commonattr = libc::ATTR_CMN_FLAGS;
    let mut value: u32 = flags;
    cvt(unsafe {
        libc::setattrlistat(
            dir.as_raw_fd(),
            name.as_ptr(),
            &mut attrs as *mut _ as *mut c_void,
            &mut value as *mut _ as *mut c_void,
            std::mem::size_of::<u32>(),
            libc::FSOPT_NOFOLLOW,
        )
    })?;
    Ok(())
}

/// 废纸篓：去掉条目自己的用户锁。目录用已经打开的句柄（`own`）。
/// 文件在别处还有硬链接、又没法保证事后把锁加回去时，不解锁，返回错误。
fn unlock_entry(parent: &Dir, name: &CStr, st: &libc::stat, own: Option<BorrowedFd>, cx: &Ctx) -> Result<(), String> {
    if !unlockable(st) || st.st_flags & UF_LOCK == 0 {
        return Ok(());
    }
    let flags = st.st_flags & !UF_LOCK;
    if let Some(fd) = own {
        unsafe { libc::fchflags(fd.as_raw_fd(), flags) };
        return Ok(());
    }
    if st.st_nlink > 1 && cx.relocks.hold(parent, name, st).is_err() {
        return Err(format!("{}: 已上锁，而且在别处还有硬链接，没有解锁", shown(parent.fd(), name)));
    }
    let _ = set_flags_at(parent.fd(), name, flags);
    Ok(())
}

/// 解开了锁却还是删不掉：把锁加回去，前提是这个名字指向的还是原来那个文件。
/// 有多个链接的文件不走这里，由 [`Relocks`] 在最后统一加回去。
fn relock_entry(parent: &Dir, name: &CStr, st: &libc::stat) {
    if !unlockable(st) || st.st_flags & UF_LOCK == 0 || is_dir(st) || st.st_nlink > 1 {
        return;
    }
    if let Ok(now) = lstat_at(parent.fd(), name) {
        if id_of(&now) == id_of(st) {
            let _ = set_flags_at(parent.fd(), name, now.st_flags | (st.st_flags & UF_LOCK));
        }
    }
}

/// 子项的 stat。废纸篓里父目录没有进入权限时补上再试一次。
fn stat_child(parent: &Dir, name: &CStr, cx: &Ctx) -> io::Result<libc::stat> {
    match lstat_at(parent.fd(), name) {
        Err(e) if cx.unlock && is_denied(&e) => {
            // 权限可能刚被别的线程补上了，所以不管这里改没改都重试（见 unlock_dir）。
            unlock_dir(parent);
            lstat_at(parent.fd(), name)
        }
        r => r,
    }
}

/// 打开一个要删的子目录，并确认打开的就是刚才 stat 到的那个（没在中途被换掉）。
fn open_child_dir(parent: &Dir, name: &CStr, st: &libc::stat, cx: &Ctx) -> Result<Dir, String> {
    let fd = match open_dir_at(parent.fd(), name) {
        Ok(fd) => fd,
        Err(e) if cx.unlock && is_denied(&e) && unlockable(st) && st.st_mode & libc::S_IRWXU != libc::S_IRWXU => {
            // 废纸篓里的只读目录：给它自己补上 u+rwx（不跟随链接），再打开一次。
            let opened = chmod_at(parent.fd(), name, (st.st_mode & 0o7777) | libc::S_IRWXU)
                .and_then(|()| open_dir_at(parent.fd(), name));
            match opened {
                Ok(fd) => fd,
                Err(_) => return Err(fail(parent.fd(), name, &e, Op::Read)),
            }
        }
        Err(e) => return Err(fail(parent.fd(), name, &e, Op::Read)),
    };
    let now = fstat(fd.as_fd()).map_err(|e| fail(parent.fd(), name, &e, Op::Read))?;
    if id_of(&now) != id_of(st) {
        return Err(format!("{}: 删除途中被替换，跳过", shown(parent.fd(), name)));
    }
    Ok(Dir { fd, inside: true })
}

fn read_dir_names(dir: &Dir) -> Result<Vec<CString>, String> {
    let names = read_names(dir.fd()).map_err(|e| {
        let shown = fd_path(dir.fd()).map(|p| p.display().to_string()).unwrap_or_else(|| "…".into());
        format!("{shown}: {}", explain(&e, Op::Read))
    })?;
    #[cfg(feature = "test-hooks")]
    test_hooks::after_read_dir(dir.fd());
    Ok(names)
}

/// unlinkat，废纸篓里遇到锁或只读时解开再试一次。删掉了返回 true，名字已经不在了返回 false。
fn unlink_entry(parent: &Dir, name: &CStr, st: &libc::stat, own: Option<BorrowedFd>, cx: &Ctx) -> Result<bool, String> {
    let dir = is_dir(st);
    let unlink = || match unlink_at(parent.fd(), name, dir) {
        Ok(()) => {
            if cx.unlock && !dir {
                cx.relocks.unlinked(id_of(st));
            }
            Ok(true)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    };
    let e = match unlink() {
        Ok(removed) => return Ok(removed),
        Err(e) => e,
    };
    if !(cx.unlock && is_denied(&e)) {
        return Err(fail(parent.fd(), name, &e, Op::Write));
    }
    // 解开用户自己加的锁、补上自己的写权限（只动属于这一项的、归当前用户的），然后一律只重试一次。
    // 不能看“这里改没改”来决定要不要重试：别的线程可能刚好抢先改好了同一个父目录。
    unlock_dir(parent);
    unlock_entry(parent, name, st, own, cx)?;
    unlink().map_err(|e| {
        relock_entry(parent, name, st);
        if is_denied(&e) {
            format!("{}: 受系统保护或没有权限", shown(parent.fd(), name))
        } else {
            fail(parent.fd(), name, &e, Op::Write)
        }
    })
}

/// 删除文件、符号链接等非目录条目。
fn remove_file(parent: &Dir, name: &CStr, st: &libc::stat, cx: &Ctx) -> Result<(), String> {
    let key = id_of(st);
    let multi = st.st_nlink > 1;
    if multi {
        // 先按删除前的链接数登记，再删。这样并行删同一文件的几个链接时，正好在最后一个删掉时计数，
        // 而还留在这一项之外的链接会让计数永远到不了 0，不会多算。
        enlist(cx.shared.links, key, st.st_nlink as u64);
    }
    // 能腾出多少要在删之前问（只读），问不到就按占用大小算。
    let effect = before_unlink(parent.fd(), name, st_bytes(st));
    if let (false, Unlink::CloneOf { id, refs }) = (multi, effect) {
        enlist(cx.shared.clones, (key.0, id), refs);
    }
    if !unlink_entry(parent, name, st, None, cx)? {
        return Ok(());
    }
    if multi && !last_one(cx.shared.links, key) {
        return Ok(());
    }
    let reclaimed = match effect {
        Unlink::Frees(n) => n,
        Unlink::CloneOf { id, .. } if !multi && last_one(cx.shared.clones, (key.0, id)) => st_bytes(st),
        Unlink::CloneOf { .. } => 0,
    };
    cx.add_freed(st_bytes(st), reclaimed);
    Ok(())
}

/// 子目录已经删空，删它自己。删之前再核对一次名字指向的还是这个目录。
fn remove_dir_itself(parent: &Dir, name: &CStr, st: &libc::stat, dir: Dir, cx: &Ctx) -> Result<(), String> {
    match lstat_at(parent.fd(), name) {
        Ok(now) if id_of(&now) == id_of(st) => {}
        Ok(_) => return Err(format!("{}: 删除途中被替换，跳过", shown(parent.fd(), name))),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(fail(parent.fd(), name, &e, Op::Read)),
    }
    let removed = unlink_entry(parent, name, st, Some(dir.fd()), cx)?;
    drop(dir);
    if removed {
        cx.add_freed(st_bytes(st), st_bytes(st));
    }
    Ok(())
}

/// 删除 `parent` 里名为 `name` 的条目（文件、符号链接或整个目录）。`depth` 是它在这一项里的层级，
/// 这一项自己是 0。遇到删不掉的条目会继续删其余的，最后返回第一个错误。
fn remove_entry(parent: &Dir, name: &CStr, depth: usize, cx: &Ctx) -> Result<(), String> {
    if cx.cancelled() {
        return Err("已取消".into());
    }
    let st = match stat_child(parent, name, cx) {
        Ok(st) => st,
        // 里面的东西已经被别人删掉了，不算错。
        Err(e) if depth > 0 && e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(fail(parent.fd(), name, &e, Op::Read)),
    };
    if st.st_dev as u64 != cx.dev {
        return Err(format!("{}: 跨文件系统，跳过", shown(parent.fd(), name)));
    }
    if !is_dir(&st) {
        return remove_file(parent, name, &st, cx);
    }
    if depth >= PAR_DEPTH {
        return remove_dir_deep(parent, name, st, depth, cx);
    }
    let dir = open_child_dir(parent, name, &st, cx)?;
    let children = read_dir_names(&dir)?;
    let first_err = Mutex::new(None::<String>);
    let each = |c: &CString| {
        if let Err(e) = remove_entry(&dir, c, depth + 1, cx) {
            first_err.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(e);
        }
    };
    if children.len() > 1 {
        children.par_iter().for_each(each);
    } else {
        children.iter().for_each(each);
    }
    if let Some(e) = first_err.into_inner().unwrap_or_else(|e| e.into_inner()) {
        return Err(e);
    }
    remove_dir_itself(parent, name, &st, dir, cx)
}

/// 深层目录：在当前线程里用显式栈删，不再递归、不再并行。
fn remove_dir_deep(parent: &Dir, name: &CStr, st: libc::stat, depth: usize, cx: &Ctx) -> Result<(), String> {
    struct Frame {
        dir: Dir,
        name: CString,
        st: libc::stat,
        pending: Vec<CString>,
        failed: bool,
    }

    /// 处理一个子项：文件当场删掉；目录打开、读出名字，交回去压栈。
    fn step(parent: &Dir, name: CString, depth: usize, cx: &Ctx) -> Result<Option<Frame>, String> {
        let st = match stat_child(parent, &name, cx) {
            Ok(st) => st,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(fail(parent.fd(), &name, &e, Op::Read)),
        };
        if st.st_dev as u64 != cx.dev {
            return Err(format!("{}: 跨文件系统，跳过", shown(parent.fd(), &name)));
        }
        if !is_dir(&st) {
            return remove_file(parent, &name, &st, cx).map(|()| None);
        }
        if depth >= MAX_DEPTH {
            return Err(format!("{}: 目录层级过深", shown(parent.fd(), &name)));
        }
        let dir = open_child_dir(parent, &name, &st, cx)?;
        let pending = read_dir_names(&dir)?;
        Ok(Some(Frame { dir, name, st, pending, failed: false }))
    }

    if depth >= MAX_DEPTH {
        return Err(format!("{}: 目录层级过深", shown(parent.fd(), name)));
    }
    let dir = open_child_dir(parent, name, &st, cx)?;
    let pending = read_dir_names(&dir)?;
    let mut stack = vec![Frame { dir, name: name.to_owned(), st, pending, failed: false }];
    let mut first_err: Option<String> = None;
    loop {
        if cx.cancelled() {
            return Err("已取消".into());
        }
        let child_depth = depth + stack.len();
        let top = stack.last_mut().expect("栈不会是空的");
        if let Some(child) = top.pending.pop() {
            match step(&top.dir, child, child_depth, cx) {
                Ok(Some(frame)) => stack.push(frame),
                Ok(None) => {}
                Err(e) => {
                    top.failed = true;
                    first_err.get_or_insert(e);
                }
            }
            continue;
        }
        // 这一层的子项都处理完了：没出错就删掉它自己，出错了就让上一层也别删。
        let done = stack.pop().expect("栈不会是空的");
        let up = stack.last().map(|f| &f.dir).unwrap_or(parent);
        let ok = !done.failed
            && match remove_dir_itself(up, &done.name, &done.st, done.dir, cx) {
                Ok(()) => true,
                Err(e) => {
                    first_err.get_or_insert(e);
                    false
                }
            };
        match stack.last_mut() {
            Some(f) => f.failed |= !ok,
            None => return first_err.map_or(Ok(()), Err),
        }
    }
}

/// 删除一个核对过的目标：从规则根目录开始一层层打开到它的父目录，再删它。
fn remove_target(t: &Target, shared: &Shared) -> Result<(), String> {
    let root_c = CString::new(t.root.as_os_str().as_bytes()).map_err(|_| "路径里有空字符".to_string())?;
    let fd = cvt(unsafe { libc::open(root_c.as_ptr(), DIR_FLAGS) })
        .map_err(|e| format!("{}: {}", t.root.display(), explain(&e, Op::Read)))?;
    let mut dir = unsafe { OwnedFd::from_raw_fd(fd) };
    let st = fstat(dir.as_fd()).map_err(|e| e.to_string())?;
    if id_of(&st) != t.root_id {
        return Err("规则根目录在删除前被替换，跳过".into());
    }
    let dev = t.root_id.0;
    for comp in &t.between {
        let c = CString::new(comp.as_bytes()).map_err(|_| "路径里有空字符".to_string())?;
        let next = open_dir_at(dir.as_fd(), &c).map_err(|e| fail(dir.as_fd(), &c, &e, Op::Read))?;
        let st = fstat(next.as_fd()).map_err(|e| e.to_string())?;
        if st.st_dev as u64 != dev {
            return Err(format!("{}: 跨文件系统，跳过", shown(dir.as_fd(), &c)));
        }
        dir = next;
    }
    let st = fstat(dir.as_fd()).map_err(|e| e.to_string())?;
    if id_of(&st) != t.parent_id {
        return Err("父目录在删除前被替换，跳过".into());
    }
    let name = CString::new(t.name.as_bytes()).map_err(|_| "路径里有空字符".to_string())?;
    // 父目录已经打开了，现在这个名字下面的东西就是马上要删的那一个：最后比一次。
    let same = |dir: BorrowedFd| -> Result<(), String> {
        let st = lstat_at(dir, &name).map_err(|e| fail(dir, &name, &e, Op::Read))?;
        let now = Stamp::from(&st).token(t.seen.0, || seen::added_at(dir.as_raw_fd(), &name));
        if now == t.seen.1 { Ok(()) } else { Err(seen::CHANGED.into()) }
    };
    #[cfg(feature = "test-hooks")]
    test_hooks::before_remove(&t.real);
    same(dir.as_fd())?;
    if !t.first.is_empty() {
        for extra in &t.first {
            match remove_target(extra, shared) {
                // 上次删到一半，这一份已经没了。
                Err(_) if fs::symlink_metadata(&extra.real).is_err_and(|e| e.kind() == io::ErrorKind::NotFound) => {}
                r => r?,
            }
        }
        same(dir.as_fd())?;
    }
    let cx = Ctx { shared, dev, unlock: t.trash, relocks: Relocks::default() };
    let done = remove_entry(&Dir { fd: dir, inside: false }, &name, 0, &cx);
    if let (Err(_), Some(now)) = (&done, t.drag) {
        drag_copy_half_deleted(&t.real, now);
    }
    done
}

pub fn run(req: &CleanRequest, cancel: &AtomicBool, emit: Emit) -> CleanReport {
    crate::util::raise_fd_limit();
    let home = req.home.as_ref().map(PathBuf::from).unwrap_or_else(home_dir);
    // 家目录不对（比如 "/"）时一条也不删。
    let home_ok = check_home(&home);
    let mut validator = home_ok.is_ok().then(|| validator_for(req, &home));
    let freed = AtomicU64::new(0);
    let reclaimed = AtomicU64::new(0);
    let (links, clones) = (Mutex::new(HashMap::new()), Mutex::new(HashMap::new()));
    let shared = Shared { freed: &freed, reclaimed: &reclaimed, cancel, links: &links, clones: &clones };
    let finished = AtomicBool::new(false);
    let mut removed = Vec::new();
    let mut failed = Vec::new();
    let total = req.paths.len();

    std::thread::scope(|s| {
        // 第一句：主体无论正常结束还是 panic，进度线程都会停下（见 SetOnDrop）。
        let _done = SetOnDrop(&finished);
        s.spawn(|| {
            while !finished.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(33));
                emit(json!({
                    "type": "clean_tick",
                    "freed": freed.load(Ordering::Relaxed),
                    "reclaimed": reclaimed.load(Ordering::Relaxed),
                }));
            }
        });

        for (i, raw) in req.paths.iter().enumerate() {
            if cancel.load(Ordering::Relaxed) {
                break;
            }
            // 路径一条条删，remove_target 返回时它的并行部分也都结束了，所以前后一减就是这一项释放的。
            let totals = || (freed.load(Ordering::Relaxed), reclaimed.load(Ordering::Relaxed));
            let before = totals();
            let mut left = None;
            let outcome = match (&home_ok, validator.as_mut()) {
                (Ok(()), Some(v)) => match &req.seen {
                    None => Ok(None),
                    // 数目对不上时说不清哪个标记是哪一项的，一条也不删。
                    Some(all) if all.len() != total => Err(seen::UNSEEN.into()),
                    Some(all) => all[i].as_deref().map(Some).ok_or_else(|| seen::UNSEEN.into()),
                }
                .and_then(|then| match v.check(Path::new(raw), then, cancel) {
                    // 核对到一半按了停止：没看完不等于变了
                    Err(_) if cancel.load(Ordering::Relaxed) => Err("已取消".into()),
                    r => Ok((then, r?)),
                })
                .and_then(|(then, t)| {
                    remove_target(&t, &shared).inspect_err(|_| {
                        // 只删掉了一部分：剩下的换一个标记，好接着删
                        let part = totals() != before;
                        left = then.filter(|_| part).and_then(|k| Known::read(k).renewed(&t.real, t.seen.0));
                    })
                }),
                (Err(e), _) => Err(e.clone()),
                (Ok(()), None) => Err("家目录无效".into()),
            };
            let after = totals();
            let ok = outcome.is_ok();
            match outcome {
                Ok(()) => removed.push(raw.clone()),
                Err(error) => failed.push(Failure {
                    path: raw.clone(),
                    error,
                    freed: after.0 - before.0,
                    reclaimed: after.1 - before.1,
                    seen: left,
                }),
            }
            emit(json!({
                "type": "clean_progress",
                "path": raw,
                "ok": ok,
                "done": i + 1,
                "total": total,
                "freed": after.0,
                "reclaimed": after.1,
            }));
        }
    });

    let report = CleanReport {
        freed_bytes: freed.load(Ordering::Relaxed),
        reclaimed_bytes: reclaimed.load(Ordering::Relaxed),
        removed,
        failed,
        cancelled: cancel.load(Ordering::Relaxed),
    };
    emit(json!({ "type": "clean_finished", "freed": report.freed_bytes, "reclaimed": report.reclaimed_bytes }));
    report
}

/// 只给测试用的钩子（`test-hooks` 功能），用来在删除途中制造竞争。正式构建里没有这段代码。
#[cfg(feature = "test-hooks")]
pub mod test_hooks {
    use std::os::fd::BorrowedFd;
    use std::path::Path;
    use std::sync::{Arc, Mutex};

    type Hook = Arc<dyn Fn(&Path) + Send + Sync>;
    static AFTER_READ_DIR: Mutex<Option<Hook>> = Mutex::new(None);
    static BEFORE_REMOVE: Mutex<Option<Hook>> = Mutex::new(None);

    /// 设置“一项核对通过、父目录也打开了，马上要动手”时调用的钩子，参数是这一项的真实路径。
    pub fn set_before_remove(hook: Option<Hook>) {
        *BEFORE_REMOVE.lock().unwrap_or_else(|e| e.into_inner()) = hook;
    }

    pub(super) fn before_remove(item: &Path) {
        let hook = BEFORE_REMOVE.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(hook) = hook {
            hook(item);
        }
    }

    /// 设置“读完一个目录的条目之后、开始删它们之前”调用的钩子，参数是这个目录当时的真实路径。
    /// 钩子是全进程共享的，测试要自己只处理自己沙盒里的路径。传 None 取消。
    pub fn set_after_read_dir(hook: Option<Hook>) {
        *AFTER_READ_DIR.lock().unwrap_or_else(|e| e.into_inner()) = hook;
    }

    pub(super) fn after_read_dir(dir: BorrowedFd) {
        let hook = AFTER_READ_DIR.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let (Some(hook), Some(path)) = (hook, super::fd_path(dir)) {
            hook(&path);
        }
    }
}

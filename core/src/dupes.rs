//! 重影文件：找出内容一模一样的副本。只读，从不删除任何东西。
//!
//! 流程：
//! 1. **按大小分组**：从空间树里取候选（不再走一遍磁盘），只留大小相同的。
//! 2. **合并身份**：同一个 inode 的硬链接、克隆编号相同的 APFS 克隆，本来就是同一份数据，合成一个身份，只读一次。
//! 3. **头尾指纹**：前 4 KiB + 后 4 KiB（不超过 8 KiB 的文件直接算全文），再分一次组。
//! 4. **全文哈希**：SHA-256，8 个线程，按可能省下的空间从大到小算；大文件切成 32 MiB 一段并行算。
//! 5. **复查**：读完再核对一遍 (inode, 大小, 修改时间)，克隆编号也现读现比；变过的剔掉。
//!
//! 包（应用、录音工程……）里面的文件从不拆开列；打开 `include_packages` 后，整个包当作一项来比，见 dupes/packages.rs。
//!
//! 哈希用系统自带的 CommonCrypto（Apple 芯片上走硬件指令，单线程约 2.5 GB/s，不增加依赖）。
//! sha2 0.10 在 aarch64 上不开 `asm` 就是纯软件实现，实测只有 0.36 GB/s，会反过来拖慢读盘。
//!
//! 空间树的读锁只在第 1 步持有（几毫秒），算哈希期间界面照样可以移走、放回。

use crate::index::node::*;
use crate::index::query::OneOrMany;
use crate::index::{self, Index};
use crate::sys::*;
use crate::walk::{self, Mode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::cmp::Reverse;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{c_int, c_void, CStr, CString};
use std::fs::File;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicU8, AtomicUsize, Ordering::*};
use std::sync::{mpsc, Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

mod packages;
use packages::{PackRun, PackSet};

/// 默认最小文件大小。空间树里小于 1 MiB 的文件不单独成节点，再小也找不到。
pub const DEFAULT_MIN: u64 = 1 << 20;
/// 算哈希的线程数。实测 8 个线程以后不再变快。
pub const HASH_THREADS: usize = 8;
/// 头尾指纹各读多少。
pub const EDGE: u64 = 4096;
/// 一段多大：大文件切开并行算，取消也停得快。
pub const CHUNK: u64 = 32 << 20;
/// 一次读多少。磁盘优先级降档之后，1、2、4 MiB 实测没有差别，取小的：省内存，停得也快。
const READ_BUF: usize = 1 << 20;
/// 结果和事件最多给这么多组。
pub const MAX_GROUPS: usize = 5000;
/// 「可能重复」事件里最多带几组、每组最多几个文件。
const LIKELY_GROUPS: usize = 200;
const LIKELY_FILES: usize = 8;

/// 默认不进去的文件夹：依赖、版本库和编译产物，里面的重复是工具自己管理的。
pub const EXCLUDE_DIRS: &[&str] = &["node_modules", ".git", ".venv", "venv", "DerivedData", "Pods", ".build", "target"];

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

// =====================================================================================
// SHA-256（CommonCrypto，在 libSystem 里）
// =====================================================================================

pub type Digest = [u8; 32];

/// `CC_SHA256_CTX`（<CommonCrypto/CommonDigest.h>）。
#[repr(C)]
struct CcSha256 {
    count: [u32; 2],
    hash: [u32; 8],
    wbuf: [u32; 16],
}

extern "C" {
    fn CC_SHA256_Init(c: *mut CcSha256) -> c_int;
    fn CC_SHA256_Update(c: *mut CcSha256, data: *const c_void, len: u32) -> c_int;
    fn CC_SHA256_Final(md: *mut u8, c: *mut CcSha256) -> c_int;
}

struct Sha(CcSha256);

impl Sha {
    fn new() -> Sha {
        let mut c = CcSha256 { count: [0; 2], hash: [0; 8], wbuf: [0; 16] };
        unsafe { CC_SHA256_Init(&mut c) };
        Sha(c)
    }

    fn update(&mut self, data: &[u8]) {
        for part in data.chunks(1 << 30) {
            unsafe { CC_SHA256_Update(&mut self.0, part.as_ptr() as *const c_void, part.len() as u32) };
        }
    }

    fn finish(mut self) -> Digest {
        let mut md = [0u8; 32];
        unsafe { CC_SHA256_Final(md.as_mut_ptr(), &mut self.0) };
        md
    }
}

fn hex16(d: &Digest) -> String {
    d[..8].iter().map(|b| format!("{b:02x}")).collect()
}

/// 几段哈希合成一个文件的指纹。只有一段时就是普通的 SHA-256。
/// 只在大小相同的文件之间比较，段的切法只由大小决定，所以「指纹相同」和「全文 SHA-256 相同」一样可靠。
fn combine(len: u64, parts: &[Digest]) -> Digest {
    if parts.len() == 1 {
        return parts[0];
    }
    let mut h = Sha::new();
    h.update(b"gleam-twins/1");
    h.update(&len.to_le_bytes());
    for p in parts {
        h.update(p);
    }
    h.finish()
}

fn chunk_count(len: u64) -> u32 {
    len.div_ceil(CHUNK).max(1) as u32
}

/// 页对齐的读缓冲区（F_NOCACHE 直接读盘时要求对齐才不会多拷贝一次）。
struct AlignedBuf(*mut u8);

const BUF_LAYOUT: std::alloc::Layout = match std::alloc::Layout::from_size_align(READ_BUF, 16384) {
    Ok(l) => l,
    Err(_) => panic!(),
};

impl AlignedBuf {
    fn new() -> AlignedBuf {
        let p = unsafe { std::alloc::alloc_zeroed(BUF_LAYOUT) };
        if p.is_null() {
            std::alloc::handle_alloc_error(BUF_LAYOUT);
        }
        AlignedBuf(p)
    }

    fn as_mut(&mut self) -> &mut [u8] {
        unsafe { std::slice::from_raw_parts_mut(self.0, READ_BUF) }
    }
}

impl Drop for AlignedBuf {
    fn drop(&mut self) {
        unsafe { std::alloc::dealloc(self.0, BUF_LAYOUT) };
    }
}

// =====================================================================================
// 选项
// =====================================================================================

#[derive(Clone, Debug)]
pub struct Options {
    pub min_bytes: u64,
    /// 只看这些节点下面的；空 = 整棵树（整个磁盘模式下是家目录）。用户点名的文件夹不受排除规则限制。
    pub under: Vec<u32>,
    pub include_library: bool,
    /// 看不看点开头的文件夹（.cargo、.ollama 之类，由各自的工具管理）。
    pub include_hidden: bool,
    /// 把应用、工程这类包也当成一整份来找重复。
    pub include_packages: bool,
    pub exclude_dir_names: Vec<String>,
    pub threads: usize,
    pub max_groups: usize,
    pub progress_interval: Duration,
}

impl Default for Options {
    fn default() -> Self {
        Options {
            min_bytes: DEFAULT_MIN,
            under: Vec::new(),
            include_library: false,
            include_hidden: false,
            include_packages: false,
            exclude_dir_names: EXCLUDE_DIRS.iter().map(|s| s.to_string()).collect(),
            threads: default_threads(),
            max_groups: MAX_GROUPS,
            progress_interval: Duration::from_millis(66),
        }
    }
}

/// 最多 8 个；核少的机器按核数来。
pub fn default_threads() -> usize {
    std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(2, HASH_THREADS)
}

/// `gleam_dupes` 的输入。带 † 的可以不写。
#[derive(Debug, Default, Deserialize)]
pub struct DupesRequest {
    pub handle: Option<u64>,
    pub job: Option<u64>,
    pub min_bytes: Option<u64>,
    /// 一个节点 id 或者一组；不给或者空数组表示整棵树。
    pub under: Option<OneOrMany>,
    #[serde(default)]
    pub include_library: bool,
    /// † 默认 false：点开头的文件夹不看。
    #[serde(default)]
    pub include_hidden: bool,
    /// † 默认 false：打开后，两份一模一样的应用、录音工程之类的包也各成一项（组里 `package` 为真）。
    #[serde(default)]
    pub include_packages: bool,
    pub exclude_dir_names: Option<Vec<String>>,
    /// † 线程数，默认 8。
    pub threads: Option<usize>,
    /// † 最多返回几组，默认 5000。
    pub max_groups: Option<usize>,
}

impl DupesRequest {
    pub fn options(&self) -> Options {
        let d = Options::default();
        Options {
            min_bytes: self.min_bytes.unwrap_or(d.min_bytes).max(1),
            under: match &self.under {
                None => Vec::new(),
                Some(OneOrMany::One(id)) => vec![*id],
                Some(OneOrMany::Many(v)) => v.clone(),
            },
            include_library: self.include_library,
            include_hidden: self.include_hidden,
            include_packages: self.include_packages,
            exclude_dir_names: self.exclude_dir_names.clone().unwrap_or(d.exclude_dir_names),
            threads: self.threads.unwrap_or(d.threads).clamp(1, 16),
            max_groups: self.max_groups.unwrap_or(d.max_groups).clamp(1, 50_000),
            progress_interval: d.progress_interval,
        }
    }
}

/// `gleam_dupes`：在一棵建好的树上找重影文件，返回输出 JSON。
pub fn run(req: &DupesRequest, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Result<Value, String> {
    let handle = req.handle.ok_or("缺少 handle")?;
    let opts = req.options();
    let t0 = Instant::now();
    let plan = index::with(handle, |t| collect(t, &opts)).ok_or("句柄不存在（树可能已经释放）")?;
    let mut out = find(&plan, &opts, cancel, emit);
    out.elapsed_ms = t0.elapsed().as_millis() as u64;
    serde_json::to_value(&out).map_err(|e| e.to_string())
}

// =====================================================================================
// 1–2. 候选、按大小分组、合并身份
// =====================================================================================

/// 数据的身份：没共用数据块的文件用 inode，克隆用克隆编号。两种编号分开放，免得原件的 inode 和别人的克隆编号撞上。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
enum DataKey {
    Inode(u64),
    Clone(u64),
}

#[derive(Debug)]
struct FileRef {
    id: u32,
    ino: u64,
    path: CString,
}

/// 同一份数据的几个路径：`files[first..first + count]`。
#[derive(Clone, Copy, Debug)]
struct Ident {
    first: u32,
    count: u32,
    len: u64,
}

/// 从树里取出来的工作清单，之后不再需要那棵树。
#[derive(Debug, Default)]
pub struct Plan {
    files: Vec<FileRef>,
    idents: Vec<Ident>,
    /// 大小相同的一段身份：`idents[a..b]`。
    runs: Vec<(u32, u32)>,
    /// 文件数和别的包相同的包。
    packs: Vec<FileRef>,
    /// 文件数相同的一段包：`packs[a..b]`，第三个是文件数。
    pack_runs: Vec<(u32, u32, u32)>,
    home: Vec<u8>,
    counts: PlanCounts,
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct PlanCounts {
    /// 范围内、够大、可以比对的文件数。
    pub candidates: u64,
    pub candidate_bytes: u64,
    /// 其中大小和别人相同的。
    pub same_size: u64,
    pub skipped_dataless: u64,
    pub skipped_cloud: u64,
    /// 应用、资料库等包里面的文件：包是一个整体，不拆开列。
    pub skipped_package: u64,
    /// 当作一整份去比的包（`include_packages`）。
    pub packages: u64,
    /// 文件名不是合法 UTF-8：移不走，也就不列。
    pub skipped_lossy: u64,
    /// 因为是硬链接或克隆而省掉的读取次数。
    pub hard_link_aliases: u64,
    pub clone_aliases: u64,
    pub truncated: bool,
    pub floor: u64,
    pub generation: u32,
    pub collect_ms: u64,
}

/// 按完整路径找节点（路径用用户看到的写法）。
fn node_at(t: &Index, target: &[u8]) -> Option<u32> {
    let covers = |id: u32| {
        let p = t.path_bytes(id);
        target == p || (target.starts_with(&p) && (p.ends_with(b"/") || target.get(p.len()) == Some(&b'/')))
    };
    let mut cur = 0u32;
    loop {
        if t.path_bytes(cur) == target {
            return Some(cur);
        }
        cur = *t.children(cur).iter().find(|&&c| matches!(t.kind(c), KIND_DIR | KIND_PACKAGE) && covers(c))?;
    }
}

/// 从树里挑出「至少有另一个文件和它一样大」的文件，并按身份合并。只读树，不碰磁盘。
pub fn collect(t: &Index, o: &Options) -> Plan {
    const IN: u8 = 1;
    const OUT: u8 = 2;
    let t0 = Instant::now();
    let n = t.node_count();
    let mut plan = Plan { home: t.home().as_os_str().as_bytes().to_vec(), ..Default::default() };
    let c = &mut plan.counts;
    c.truncated = t.truncated() || t.floor() > o.min_bytes;
    c.floor = t.floor();
    c.generation = t.generation();
    if n == 0 {
        return plan;
    }

    // 哪些节点在范围里：父节点 id 一定小于子节点，正着扫一遍就行。
    let library = if o.include_library {
        None
    } else {
        let mut p = plan.home.clone();
        p.extend_from_slice(b"/Library");
        node_at(t, &p)
    };
    let mut starts: HashSet<u32> = o.under.iter().copied().filter(|&id| (id as usize) < n).collect();
    if o.under.is_empty() {
        // 整个磁盘模式下也只看自己的家目录，别人的文件不归我们管。
        let home = if t.mode() == Mode::Disk { node_at(t, &plan.home) } else { None };
        starts.insert(home.unwrap_or(0));
    }
    let mut scope = vec![0u8; n];
    for id in 0..n as u32 {
        let inherited = t.parent(id).map(|p| scope[p as usize]).unwrap_or(0);
        scope[id as usize] = if starts.contains(&id) {
            IN
        } else if inherited & IN != 0 && matches!(t.kind(id), KIND_DIR | KIND_PACKAGE) {
            let name = t.name(id);
            let excluded = Some(id) == library
                || (!o.include_hidden && name.first() == Some(&b'.'))
                || o.exclude_dir_names.iter().any(|e| name.eq_ignore_ascii_case(e.as_bytes()));
            if excluded {
                OUT
            } else {
                IN
            }
        } else {
            inherited
        };
    }

    struct Cand {
        len: u64,
        key: DataKey,
        ino: u64,
        id: u32,
    }
    let mut cands: Vec<Cand> = Vec::new();
    for id in t.file_nodes() {
        if scope[id as usize] != IN {
            continue;
        }
        let Some(x) = t.extra(id) else { continue };
        if x.len < o.min_bytes {
            continue;
        }
        let f = t.flags(id);
        if f & (F_IN_TRASH | F_MANAGED_LIBRARY | F_REMOVED) != 0 {
            continue;
        }
        if f & F_INSIDE_PACKAGE != 0 {
            c.skipped_package += 1;
            continue;
        }
        if f & F_DATALESS != 0 || x.st_flags & SF_DATALESS != 0 {
            c.skipped_dataless += 1;
            continue;
        }
        if f & F_CLOUD != 0 {
            c.skipped_cloud += 1;
            continue;
        }
        if f & F_LOSSY_NAME != 0 {
            c.skipped_lossy += 1;
            continue;
        }
        c.candidates += 1;
        c.candidate_bytes += x.len;
        let key = if x.ext_flags as u64 & EF_MAY_SHARE_BLOCKS != 0 && x.clone_id != 0 {
            DataKey::Clone(x.clone_id)
        } else {
            DataKey::Inode(t.ino(id))
        };
        cands.push(Cand { len: x.len, key, ino: t.ino(id), id });
    }
    cands.sort_unstable_by_key(|x| (x.len, x.key, x.ino, x.id));

    for run in cands.chunk_by(|a, b| a.len == b.len) {
        // 全是同一个 inode 的硬链接：移走哪个都省不了空间，不算重影。
        if run.iter().all(|x| x.ino == run[0].ino) {
            continue;
        }
        c.same_size += run.len() as u64;
        let first_ident = plan.idents.len() as u32;
        for ident in run.chunk_by(|a, b| a.key == b.key) {
            let inodes = ident.chunk_by(|a, b| a.ino == b.ino).count() as u64;
            c.hard_link_aliases += ident.len() as u64 - inodes;
            c.clone_aliases += inodes - 1;
            plan.idents.push(Ident { first: plan.files.len() as u32, count: ident.len() as u32, len: ident[0].len });
            for x in ident {
                // 路径里不可能有 NUL；真有的话这个文件也打不开。
                let path = CString::new(t.path_bytes(x.id)).unwrap_or_default();
                plan.files.push(FileRef { id: x.id, ino: x.ino, path });
            }
        }
        plan.runs.push((first_ident, plan.idents.len() as u32));
    }
    if o.include_packages {
        packages::candidates(t, o.min_bytes, &|id| scope[id as usize] == IN, &mut plan);
    }
    plan.counts.collect_ms = t0.elapsed().as_millis() as u64;
    plan
}

// =====================================================================================
// 读文件
// =====================================================================================

/// 一个文件用不了的原因。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Miss {
    /// 已经不在了。
    Gone,
    /// 换成了别的文件，或者大小、时间变了。
    Changed,
    /// 内容不在本机。从不读它，免得触发下载。
    Dataless,
    /// 有长度但一个块都没占（整个是空洞）：移走省不了空间。
    Hollow,
    Unreadable,
}

fn miss_of(errno: i32) -> Miss {
    match errno {
        libc::ENOENT | libc::ENOTDIR => Miss::Gone,
        libc::ELOOP => Miss::Changed,
        libc::EDEADLK => Miss::Dataless,
        _ => Miss::Unreadable,
    }
}

fn last_miss() -> Miss {
    miss_of(std::io::Error::last_os_error().raw_os_error().unwrap_or(0))
}

/// 用来判断「还是刚才那个文件、没被改过」。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Snap {
    dev: u64,
    ino: u64,
    len: u64,
    mtime: (i64, i64),
}

#[derive(Clone, Copy, Debug)]
struct Stat {
    snap: Snap,
    alloc: u64,
    nlink: u32,
    birth: (i64, i64),
    flags: u32,
    /// 有没有可执行位（包里的程序丢了它就打不开，不能当成一样的）。
    exec: bool,
}

fn to_stat(st: &libc::stat) -> Result<Stat, Miss> {
    if st.st_mode & libc::S_IFMT != libc::S_IFREG {
        return Err(Miss::Changed);
    }
    if st.st_flags & SF_DATALESS != 0 {
        return Err(Miss::Dataless);
    }
    // 透明压缩的小文件整个放在扩展属性里，不占块，但内容在本机。
    if st.st_blocks == 0 && st.st_size > 0 && st.st_flags & UF_COMPRESSED == 0 {
        return Err(Miss::Hollow);
    }
    Ok(raw_stat(st))
}

fn raw_stat(st: &libc::stat) -> Stat {
    Stat {
        snap: Snap {
            dev: st.st_dev as u64,
            ino: st.st_ino,
            len: st.st_size.max(0) as u64,
            mtime: (st.st_mtime, st.st_mtime_nsec),
        },
        alloc: (st.st_blocks.max(0) as u64) * 512,
        nlink: st.st_nlink as u32,
        birth: (st.st_birthtime, st.st_birthtime_nsec),
        flags: st.st_flags,
        exec: st.st_mode & 0o111 != 0,
    }
}

fn lstat(path: &CStr) -> Result<Stat, Miss> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::lstat(path.as_ptr(), &mut st) } != 0 {
        return Err(last_miss());
    }
    to_stat(&st)
}

fn fstat(f: &File) -> Result<Stat, Miss> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(f.as_raw_fd(), &mut st) } != 0 {
        return Err(last_miss());
    }
    to_stat(&st)
}

/// 先 lstat 再打开：不跟随符号链接，不碰云端占位，也不会卡在管道之类的特殊文件上。
fn open_ro(path: &CStr) -> Result<(File, Stat), Miss> {
    let seen = lstat(path)?;
    let fd = unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(last_miss());
    }
    let f = unsafe { File::from_raw_fd(fd) };
    let st = fstat(&f)?;
    if st.snap != seen.snap {
        return Err(Miss::Changed);
    }
    Ok((f, st))
}

/// 从 `off` 起读满 `buf`；读到文件尾还不够就是文件变短了。
fn read_full(f: &File, buf: &mut [u8], off: u64) -> Result<(), Miss> {
    let mut done = 0;
    while done < buf.len() {
        let n = unsafe {
            libc::pread(f.as_raw_fd(), buf[done..].as_mut_ptr() as *mut c_void, buf.len() - done, (off + done as u64) as libc::off_t)
        };
        if n == 0 {
            return Err(Miss::Changed);
        }
        if n < 0 {
            let e = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if e == libc::EINTR {
                continue;
            }
            return Err(miss_of(e));
        }
        done += n as usize;
    }
    Ok(())
}

/// 全文哈希用：不把读过的内容留在系统文件缓存里，免得几十 GB 的比对把别的应用的缓存挤掉。
fn no_cache(f: &File) {
    unsafe { libc::fcntl(f.as_raw_fd(), libc::F_NOCACHE, 1) };
}

/// 数据块共用情况。读不到（不是 APFS）时没有。
#[derive(Clone, Copy, Debug)]
struct Share {
    clone_id: u64,
    ext: u64,
    /// 只属于这个文件的字节数：单独移走它能腾出来的。
    private: Option<u64>,
    /// 这个克隆编号现在有几个文件在用。
    refs: u32,
}

impl Share {
    fn may_share(&self) -> bool {
        self.ext & EF_MAY_SHARE_BLOCKS != 0
    }

    fn key(&self, ino: u64) -> DataKey {
        if self.may_share() && self.clone_id != 0 {
            DataKey::Clone(self.clone_id)
        } else {
            DataKey::Inode(ino)
        }
    }
}

fn share_of(path: &CStr) -> Option<Share> {
    let mut al = libc::attrlist {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: ATTR_CMN_RETURNED_ATTRS,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT,
    };
    let mut buf = [0u64; 16];
    let rc = unsafe {
        libc::getattrlist(
            path.as_ptr(),
            &mut al as *mut _ as *mut c_void,
            buf.as_mut_ptr() as *mut c_void,
            std::mem::size_of_val(&buf),
            (FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED) as u32,
        )
    };
    if rc != 0 {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, std::mem::size_of_val(&buf)) };
    let e = walk::parse_record(bytes).ok()?;
    Some(Share { clone_id: e.clone_id, ext: e.ext_flags, private: e.private_size, refs: e.clone_refcnt })
}

// =====================================================================================
// 3–5. 比对
// =====================================================================================

#[derive(Clone, Debug, Serialize)]
pub struct DupeFile {
    pub id: u32,
    pub path: String,
    /// 占用的空间。
    pub bytes: u64,
    pub mtime: i64,
    /// 单独移走这一个能腾出多少（克隆和硬链接几乎为 0）。
    pub private_bytes: u64,
    /// 和保留的那份共用磁盘空间。
    pub clone: bool,
    /// 说不准和谁共用（读不到共用信息，或者是透明压缩的克隆）。
    pub clone_unknown: bool,
    pub keep: bool,
    pub dev: u64,
    pub ino: u64,
    /// 硬链接数。大于 1 时移走这一个腾不出空间。
    pub links: u32,
    /// 组内的数据编号：相同的是同一份数据。对应 `DupeGroup::family_bytes` 的下标。
    pub family: u32,
    /// 范围内指向同一个文件的其他路径（硬链接）。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub link_paths: Vec<String>,
}

#[derive(Clone, Debug, Serialize)]
pub struct DupeGroup {
    pub len: u64,
    pub hash: String,
    /// 只留一份（和它的克隆不动）时至少能腾出多少。
    pub reclaimable: u64,
    /// 每一份都是一整个包（应用、录音工程……），不是单个文件；`len` 是包里全部文件的逻辑大小之和。
    pub package: bool,
    /// 全是互相共用空间的克隆：移走省不了空间。没有读内容，靠文件系统的克隆编号认定。
    pub clone_only: bool,
    /// 某一份数据列出来的成员**全部**移走时，除了各自的 `private_bytes` 之外还能多腾出多少。
    pub family_bytes: Vec<u64>,
    /// 对应 `dupe_likely` 事件里的哪一组。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub likely: Option<String>,
    /// 保留的那份排第一，其余按「越该留越靠前」排。
    pub files: Vec<DupeFile>,
}

impl DupeGroup {
    /// 「智能选择」能腾出多少：保留的那份和它的克隆不动，其余移走。
    fn smart_savings(&self) -> u64 {
        self.freed_by(&(0..self.files.len()).filter(|&i| !self.files[i].keep && !self.files[i].clone).collect::<Vec<_>>())
    }

    /// 移走 `selected` 里的这些（`files` 的下标）至少能腾出多少。界面上的小计用同一条公式。
    pub fn freed_by(&self, selected: &[usize]) -> u64 {
        let on: HashSet<usize> = selected.iter().copied().collect();
        let single: u64 = on.iter().filter_map(|&i| self.files.get(i)).map(|f| f.private_bytes).sum();
        let shared: u64 = self
            .family_bytes
            .iter()
            .enumerate()
            .filter(|&(fam, _)| self.files.iter().enumerate().all(|(i, f)| f.family as usize != fam || on.contains(&i)))
            .map(|(_, &b)| b)
            .sum();
        single + shared
    }
}

#[derive(Clone, Debug, Default, Serialize)]
pub struct Outcome {
    pub groups: Vec<DupeGroup>,
    /// 一共多少组（`groups` 可能被 `max_groups` 截断）。
    pub total_groups: u64,
    pub limited: bool,
    pub reclaimable: u64,
    #[serde(flatten)]
    pub counts: PlanCounts,
    pub skipped_hollow: u64,
    pub unreadable: u64,
    pub missing: u64,
    pub changed_during_scan: u64,
    pub edge_bytes: u64,
    /// 头尾指纹之后还剩多少组、多少份数据要算全文。
    pub likely_groups: u64,
    pub likely_files: u64,
    pub hashed_bytes: u64,
    pub hashed_files: u64,
    pub threads: usize,
    pub head_ms: u64,
    pub full_ms: u64,
    pub elapsed_ms: u64,
    pub cancelled: bool,
}

const STAGE_SIZE: u8 = 0;
const STAGE_HEAD: u8 = 1;
const STAGE_FULL: u8 = 2;
const NO_FILE: u32 = u32::MAX;

/// 一次比对的共享状态。
struct Job<'a> {
    plan: &'a Plan,
    opts: &'a Options,
    cancel: &'a AtomicBool,
    emit: &'a (dyn Fn(Value) + Sync),
    /// 进度快照和发送放在同一把锁里，事件不会倒着到。
    progress: Mutex<()>,
    stage: AtomicU8,
    done_files: AtomicU64,
    total_files: AtomicU64,
    done_bytes: AtomicU64,
    total_bytes: AtomicU64,
    /// 正在读的：`plan.files` 的下标；从 `NO_FILE - 1` 往下数的是 `plan.packs`。
    current: AtomicU32,
    /// 每个文件只记一次「用不了」。前面是 `plan.files`，后面接着 `plan.packs`。
    dead: Vec<AtomicBool>,
    /// 身份已经进了某一组。
    used: Vec<AtomicBool>,
    dataless: AtomicU64,
    hollow: AtomicU64,
    unreadable: AtomicU64,
    missing: AtomicU64,
    changed: AtomicU64,
    edge_bytes: AtomicU64,
    hashed_bytes: AtomicU64,
    hashed_files: AtomicU64,
    found: AtomicU64,
    reclaimable: AtomicU64,
    groups: Mutex<Vec<DupeGroup>>,
}

/// 头尾指纹的结果，以身份为单位。
#[derive(Clone, Copy)]
struct Edge {
    ident: u32,
    /// 代表这个身份去读的文件（`plan.files` 的下标）。
    file: u32,
    snap: Snap,
    alloc: u64,
    digest: Digest,
}

/// 一份要算全文哈希的数据：切成几段，几个线程一起算，最后一段算完时合成指纹。
struct Blob<'p> {
    path: &'p CStr,
    snap: Snap,
    left: AtomicU32,
    /// 用不了的原因；有了它就没有指纹。
    bad: OnceLock<Miss>,
    file: Mutex<Option<Arc<File>>>,
    parts: Mutex<Vec<Digest>>,
    out: OnceLock<Digest>,
}

impl<'p> Blob<'p> {
    fn new(path: &'p CStr, snap: Snap) -> Blob<'p> {
        let chunks = chunk_count(snap.len);
        Blob {
            path,
            snap,
            left: AtomicU32::new(chunks),
            bad: OnceLock::new(),
            file: Mutex::new(None),
            parts: Mutex::new(vec![[0; 32]; chunks as usize]),
            out: OnceLock::new(),
        }
    }

    /// 已经知道指纹的（小文件在头尾那一步就读完了）。
    fn known(path: &'p CStr, snap: Snap, digest: Digest) -> Blob<'p> {
        let b = Blob { left: AtomicU32::new(0), parts: Mutex::new(Vec::new()), ..Blob::new(path, snap) };
        let _ = b.out.set(digest);
        b
    }

    /// 第一段打开文件并核对它没变；同一个文件的几段共用一个句柄。
    fn open(&self) -> Result<Arc<File>, Miss> {
        let mut slot = lock(&self.file);
        if let Some(f) = &*slot {
            return Ok(f.clone());
        }
        let (f, st) = open_ro(self.path)?;
        if st.snap != self.snap {
            return Err(Miss::Changed);
        }
        no_cache(&f);
        let f = Arc::new(f);
        *slot = Some(f.clone());
        Ok(f)
    }
}

/// 算完一段之后的情况。
#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    Stopped,
    More,
    /// 这份数据的最后一段算完了。
    Sealed,
}

/// 头尾相同、等着算全文的一份数据。
struct Work<'p> {
    edge: Edge,
    group: u32,
    blob: Blob<'p>,
}

/// 头尾和大小都相同的一组。
struct Likely {
    works: std::ops::Range<usize>,
    edge: Digest,
    left: AtomicU32,
}

enum Task {
    Chunk { work: u32, chunk: u32 },
    /// 小文件在上一步已经算过全文，直接收尾。
    Finish { group: u32 },
    PackChunk { run: u32, blob: u32, chunk: u32 },
    /// 几个包互为克隆，没有要读的。
    PackFinish { run: u32 },
}

/// 很可能重复的一组：头尾相同的文件，或者清单相同的包。
enum Unit {
    Files(Vec<Edge>),
    Packs(PackSet),
}

impl Unit {
    fn count(&self) -> usize {
        match self {
            Unit::Files(g) => g.len(),
            Unit::Packs(s) => s.packs.len(),
        }
    }

    /// 每份的逻辑大小。
    fn len(&self) -> u64 {
        match self {
            Unit::Files(g) => g[0].snap.len,
            Unit::Packs(s) => s.packs[0].1.logical,
        }
    }

    /// 最多能省多少：留下占用最大的那份，其余全部移走。
    fn gain(&self) -> u64 {
        let spare = |it: &mut dyn Iterator<Item = u64>| {
            let (sum, max) = it.fold((0u64, 0u64), |(s, m), x| (s + x, m.max(x)));
            sum - max
        };
        match self {
            Unit::Files(g) => spare(&mut g.iter().map(|e| e.alloc)),
            Unit::Packs(s) => spare(&mut s.packs.iter().map(|p| p.1.alloc)),
        }
    }

    fn key(&self) -> String {
        hex16(match self {
            Unit::Files(g) => &g[0].digest,
            Unit::Packs(s) => &s.packs[0].1.digest,
        })
    }

    fn first_id(&self, plan: &Plan) -> u32 {
        match self {
            Unit::Files(g) => plan.files[g[0].file as usize].id,
            Unit::Packs(s) => plan.packs[s.packs[0].0 as usize].id,
        }
    }

    fn preview(&self, plan: &Plan, max: usize) -> Vec<Value> {
        let show = |f: &FileRef| json!({"id": f.id, "path": lossy(f.path.as_bytes())});
        match self {
            Unit::Files(g) => g.iter().take(max).map(|e| show(&plan.files[e.file as usize])).collect(),
            Unit::Packs(s) => s.packs.iter().take(max).map(|p| show(&plan.packs[p.0 as usize])).collect(),
        }
    }
}


/// 起 `n` 个专用线程跑 `f`。不用 `gleam-tools` 共享池：算哈希要十几秒，占着它会让移动前的测量一直排队。
fn workers<T: Send>(n: usize, f: impl Fn() -> T + Sync) -> Vec<T> {
    std::thread::scope(|s| {
        let f = &f;
        let hs: Vec<_> = (0..n.max(1))
            .map(|i| {
                std::thread::Builder::new()
                    .name(format!("gleam-dupes-{i}"))
                    .spawn_scoped(s, move || {
                        // 关掉云端物化和访问时间更新；磁盘优先级降一档，前台应用要读盘时让它先读。
                        harden_current_thread(QOS_CLASS_USER_INITIATED);
                        unsafe { setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_UTILITY) };
                        f()
                    })
                    .expect("建不了 gleam-dupes 线程")
            })
            .collect();
        hs.into_iter().map(|h| h.join().unwrap_or_else(|e| std::panic::resume_unwind(e))).collect()
    })
}

/// 在取好的清单上比对。阻塞；事件从多个线程发出，返回之后不再有事件。
/// 取消时返回已经核对完的那些组，`cancelled` 为真。
pub fn find(plan: &Plan, opts: &Options, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Outcome {
    let t0 = Instant::now();
    let flags = |n: usize| (0..n).map(|_| AtomicBool::new(false)).collect::<Vec<_>>();
    let j = Job {
        plan,
        opts,
        cancel,
        emit,
        progress: Mutex::new(()),
        stage: AtomicU8::new(STAGE_SIZE),
        done_files: AtomicU64::new(0),
        total_files: AtomicU64::new(0),
        done_bytes: AtomicU64::new(0),
        total_bytes: AtomicU64::new(0),
        current: AtomicU32::new(NO_FILE),
        dead: flags(plan.files.len() + plan.packs.len()),
        used: flags(plan.idents.len()),
        dataless: AtomicU64::new(0),
        hollow: AtomicU64::new(0),
        unreadable: AtomicU64::new(0),
        missing: AtomicU64::new(0),
        changed: AtomicU64::new(0),
        edge_bytes: AtomicU64::new(0),
        hashed_bytes: AtomicU64::new(0),
        hashed_files: AtomicU64::new(0),
        found: AtomicU64::new(0),
        reclaimable: AtomicU64::new(0),
        groups: Mutex::new(Vec::new()),
    };
    let mut o = Outcome { counts: plan.counts.clone(), threads: opts.threads, ..Default::default() };
    std::thread::scope(|s| {
        // 发送端一放掉（正常结束或者 panic），进度线程立刻退出，不用等下一拍。
        let (_alive, gone) = mpsc::channel::<()>();
        let (j, every) = (&j, opts.progress_interval);
        s.spawn(move || {
            while let Err(mpsc::RecvTimeoutError::Timeout) = gone.recv_timeout(every) {
                j.report();
            }
        });
        j.enter(STAGE_SIZE, plan.counts.candidates, plan.counts.candidate_bytes);
        j.done_files.store(plan.counts.candidates, Relaxed);
        j.done_bytes.store(plan.counts.candidate_bytes, Relaxed);
        j.report();

        let t1 = Instant::now();
        let edges = j.edges();
        let units = j.likely(edges, j.list_packs());
        o.head_ms = t1.elapsed().as_millis() as u64;
        o.likely_groups = units.len() as u64;
        o.likely_files = units.iter().map(|u| u.count() as u64).sum();

        let t2 = Instant::now();
        j.full(&units);
        j.clone_only();
        o.full_ms = t2.elapsed().as_millis() as u64;
    });

    let mut groups = std::mem::take(&mut *lock(&j.groups));
    groups.sort_by(|a, b| {
        b.reclaimable.cmp(&a.reclaimable).then(b.len.cmp(&a.len)).then_with(|| a.files[0].path.cmp(&b.files[0].path))
    });
    o.total_groups = groups.len() as u64;
    o.limited = groups.len() > opts.max_groups;
    groups.truncate(opts.max_groups);
    o.groups = groups;
    o.reclaimable = j.reclaimable.load(Relaxed);
    o.counts.skipped_dataless += j.dataless.load(Relaxed);
    o.skipped_hollow = j.hollow.load(Relaxed);
    o.unreadable = j.unreadable.load(Relaxed);
    o.missing = j.missing.load(Relaxed);
    o.changed_during_scan = j.changed.load(Relaxed);
    o.edge_bytes = j.edge_bytes.load(Relaxed);
    o.hashed_bytes = j.hashed_bytes.load(Relaxed);
    o.hashed_files = j.hashed_files.load(Relaxed);
    o.elapsed_ms = t0.elapsed().as_millis() as u64;
    o.cancelled = cancel.load(Relaxed);
    o
}

impl Job<'_> {
    fn stop(&self) -> bool {
        self.cancel.load(Relaxed)
    }

    // ---- 进度 ----

    fn enter(&self, stage: u8, files: u64, bytes: u64) {
        {
            let _g = lock(&self.progress);
            self.stage.store(stage, Relaxed);
            self.current.store(NO_FILE, Relaxed);
            self.done_files.store(0, Relaxed);
            self.done_bytes.store(0, Relaxed);
            self.total_files.store(files, Relaxed);
            self.total_bytes.store(bytes, Relaxed);
        }
        self.report();
    }

    fn report(&self) {
        let _g = lock(&self.progress);
        let stage = match self.stage.load(Relaxed) {
            STAGE_SIZE => "size",
            STAGE_HEAD => "head",
            _ => "full",
        };
        let mut v = json!({
            "type": "dupe_progress",
            "stage": stage,
            "done_files": self.done_files.load(Relaxed),
            "total_files": self.total_files.load(Relaxed),
            "done_bytes": self.done_bytes.load(Relaxed),
            "total_bytes": self.total_bytes.load(Relaxed),
            "groups": self.found.load(Relaxed),
            "reclaimable": self.reclaimable.load(Relaxed),
        });
        let at = self.current.load(Relaxed);
        if let Some(f) = self.plan.files.get(at as usize) {
            v["path"] = json!(lossy(f.path.as_bytes()));
        } else if let Some(p) = (NO_FILE - 1).checked_sub(at).and_then(|i| self.plan.packs.get(i as usize)) {
            v["path"] = json!(lossy(p.path.as_bytes())); // 包只报包本身，不报里面的文件
        }
        (self.emit)(v);
    }

    fn miss(&self, file: u32, why: Miss) {
        if self.dead[file as usize].swap(true, Relaxed) {
            return;
        }
        let c = match why {
            Miss::Gone => &self.missing,
            Miss::Changed => &self.changed,
            Miss::Dataless => &self.dataless,
            Miss::Hollow => &self.hollow,
            Miss::Unreadable => &self.unreadable,
        };
        c.fetch_add(1, Relaxed);
    }

    fn members(&self, ident: u32) -> std::ops::Range<u32> {
        let i = &self.plan.idents[ident as usize];
        i.first..i.first + i.count
    }

    // ---- 3. 头尾指纹 ----

    fn edges(&self) -> Vec<Edge> {
        let p = self.plan;
        let mut todo: Vec<u32> = p.runs.iter().filter(|(a, b)| b - a >= 2).flat_map(|&(a, b)| a..b).collect();
        // 按 inode 排：元数据在磁盘上大致按它排列。
        todo.sort_unstable_by_key(|&i| p.files[p.idents[i as usize].first as usize].ino);
        let edge_len = |i: u32| p.idents[i as usize].len.min(2 * EDGE);
        self.enter(STAGE_HEAD, todo.len() as u64, todo.iter().map(|&i| edge_len(i)).sum());
        if todo.is_empty() || self.stop() {
            return Vec::new();
        }
        const BATCH: usize = 16;
        let next = AtomicUsize::new(0);
        let out: Vec<Vec<Edge>> = workers(self.opts.threads.min(todo.len()), || {
            let mut mine = Vec::new();
            let mut buf = [0u8; 2 * EDGE as usize];
            loop {
                let at = next.fetch_add(BATCH, Relaxed);
                if at >= todo.len() || self.stop() {
                    return mine;
                }
                for &i in &todo[at..(at + BATCH).min(todo.len())] {
                    mine.extend(self.edge(i, &mut buf));
                    self.done_files.fetch_add(1, Relaxed);
                    self.done_bytes.fetch_add(edge_len(i), Relaxed);
                }
            }
        });
        out.into_iter().flatten().collect()
    }

    /// 读一个身份的头尾；第一个路径用不了就换下一个。
    fn edge(&self, ident: u32, buf: &mut [u8; 2 * EDGE as usize]) -> Option<Edge> {
        let len = self.plan.idents[ident as usize].len;
        for file in self.members(ident) {
            let f = &self.plan.files[file as usize];
            let r = open_ro(&f.path).and_then(|(fd, st)| {
                if st.snap.ino != f.ino || st.snap.len != len {
                    return Err(Miss::Changed);
                }
                let n = len.min(2 * EDGE) as usize;
                if len <= 2 * EDGE {
                    read_full(&fd, &mut buf[..n], 0)?;
                } else {
                    read_full(&fd, &mut buf[..EDGE as usize], 0)?;
                    read_full(&fd, &mut buf[EDGE as usize..], len - EDGE)?;
                }
                self.edge_bytes.fetch_add(n as u64, Relaxed);
                let mut h = Sha::new();
                h.update(&buf[..n]);
                Ok(Edge { ident, file, snap: st.snap, alloc: st.alloc, digest: h.finish() })
            });
            match r {
                Ok(e) => return Some(e),
                Err(why) => self.miss(file, why),
            }
        }
        None
    }

    /// 按 (大小, 头尾指纹) 再分一次组，和清单相同的包放在一起，能省得多的排前面。
    fn likely(&self, mut edges: Vec<Edge>, packs: Vec<PackSet>) -> Vec<Unit> {
        edges.sort_unstable_by_key(|e| (e.snap.len, e.digest, e.ident));
        let mut out: Vec<Unit> = edges
            .chunk_by(|a, b| a.snap.len == b.snap.len && a.digest == b.digest)
            .filter(|g| g.len() >= 2)
            .map(|g| Unit::Files(g.to_vec()))
            .chain(packs.into_iter().map(Unit::Packs))
            .collect();
        out.sort_by_cached_key(|u| (Reverse(u.gain()), Reverse(u.len()), u.first_id(self.plan)));
        if !out.is_empty() && !self.stop() {
            let head: Vec<Value> = out
                .iter()
                .take(LIKELY_GROUPS)
                .map(|u| {
                    json!({
                        "likely": u.key(),
                        "len": u.len(),
                        "count": u.count(),
                        "reclaimable_max": u.gain(),
                        "package": matches!(u, Unit::Packs(_)),
                        "files": u.preview(self.plan, LIKELY_FILES),
                    })
                })
                .collect();
            (self.emit)(json!({
                "type": "dupe_likely",
                "groups": head,
                "total_groups": out.len(),
                "total_files": out.iter().map(Unit::count).sum::<usize>(),
                "reclaimable_max": out.iter().map(Unit::gain).sum::<u64>(),
            }));
        }
        out
    }

    // ---- 4. 全文哈希 ----

    fn full(&self, units: &[Unit]) {
        let mut works: Vec<Work> = Vec::new();
        let mut groups: Vec<Likely> = Vec::new();
        let mut runs: Vec<PackRun> = Vec::new();
        let mut tasks: Vec<Task> = Vec::new();
        let (mut bytes, mut files) = (0u64, 0u64);
        for u in units {
            match u {
                Unit::Files(g) => {
                    let (start, group, edge) = (works.len(), groups.len() as u32, g[0].digest);
                    files += g.len() as u64;
                    for &e in g {
                        let path = &self.plan.files[e.file as usize].path;
                        let blob = if e.snap.len <= 2 * EDGE {
                            Blob::known(path, e.snap, e.digest)
                        } else {
                            bytes += e.snap.len;
                            tasks.extend((0..chunk_count(e.snap.len)).map(|chunk| Task::Chunk { work: works.len() as u32, chunk }));
                            Blob::new(path, e.snap)
                        };
                        works.push(Work { edge: e, group, blob });
                    }
                    if works[start].blob.out.get().is_some() {
                        tasks.push(Task::Finish { group });
                    }
                    groups.push(Likely { left: AtomicU32::new((works.len() - start) as u32), works: start..works.len(), edge });
                }
                Unit::Packs(set) => {
                    let run = runs.len() as u32;
                    files += set.reads.len() as u64;
                    bytes += set.reads.iter().map(|x| x.snap.len).sum::<u64>();
                    if set.reads.is_empty() {
                        tasks.push(Task::PackFinish { run });
                    }
                    for (i, x) in set.reads.iter().enumerate() {
                        tasks.extend((0..chunk_count(x.snap.len)).map(|chunk| Task::PackChunk { run, blob: i as u32, chunk }));
                    }
                    let blobs = set.reads.iter().map(|x| Blob::new(&x.path, x.snap)).collect::<Vec<_>>();
                    runs.push(PackRun { set, left: AtomicU32::new(blobs.len() as u32), blobs });
                }
            }
        }
        self.enter(STAGE_FULL, files, bytes);
        if !tasks.is_empty() && !self.stop() {
            let next = AtomicUsize::new(0);
            workers(self.opts.threads.min(tasks.len()), || {
                let mut buf = AlignedBuf::new();
                // 用一个计数器按顺序领活：能省得多的组先算完、先冒出来。
                while let Some(t) = tasks.get(next.fetch_add(1, Relaxed)) {
                    match *t {
                        Task::Chunk { work, chunk } => {
                            let w = &works[work as usize];
                            self.current.store(w.edge.file, Relaxed);
                            match self.hash_chunk(&w.blob, chunk, buf.as_mut()) {
                                Step::Stopped => return,
                                Step::More => {}
                                Step::Sealed => {
                                    if let Some(&why) = w.blob.bad.get() {
                                        self.miss(w.edge.file, why);
                                    }
                                    let g = &groups[w.group as usize];
                                    if g.left.fetch_sub(1, AcqRel) == 1 {
                                        self.settle(g, &works[g.works.clone()], buf.as_mut());
                                    }
                                }
                            }
                        }
                        Task::Finish { group } => {
                            let g = &groups[group as usize];
                            self.done_files.fetch_add(g.works.len() as u64, Relaxed);
                            self.settle(g, &works[g.works.clone()], buf.as_mut());
                        }
                        Task::PackChunk { run, blob, chunk } => {
                            let r = &runs[run as usize];
                            self.current.store(NO_FILE - 1 - r.set.reads[blob as usize].pack, Relaxed);
                            match self.hash_chunk(&r.blobs[blob as usize], chunk, buf.as_mut()) {
                                Step::Stopped => return,
                                Step::More => {}
                                Step::Sealed => {
                                    if r.left.fetch_sub(1, AcqRel) == 1 {
                                        self.settle_packs(r);
                                    }
                                }
                            }
                        }
                        Task::PackFinish { run } => self.settle_packs(&runs[run as usize]),
                    }
                    if self.stop() {
                        return;
                    }
                }
            });
        }
        self.report();
    }

    /// 算一份数据的一段。文件用不了时把原因记在 `bad` 里，照样算「这一段完了」。
    fn hash_chunk(&self, b: &Blob, chunk: u32, buf: &mut [u8]) -> Step {
        let len = b.snap.len;
        let (from, to) = (chunk as u64 * CHUNK, ((chunk as u64 + 1) * CHUNK).min(len));
        let mut counted = 0u64;
        if b.bad.get().is_none() {
            match b.open().and_then(|f| self.hash_range(&f, b.path, from, to, buf, Some(&mut counted))) {
                Ok(None) => return Step::Stopped,
                Ok(Some(d)) => lock(&b.parts)[chunk as usize] = d,
                Err(why) => {
                    let _ = b.bad.set(why);
                }
            }
        }
        // 半路放弃的也把进度补齐，圆环才能走到头。
        self.done_bytes.fetch_add(to - from - counted, Relaxed);
        if b.left.fetch_sub(1, AcqRel) != 1 {
            return Step::More;
        }
        // 最后一段：再核对一遍它没变，合成指纹，关文件。
        let f = lock(&b.file).take();
        if b.bad.get().is_none() {
            match f.ok_or(Miss::Unreadable).and_then(|f| fstat(&f)) {
                Ok(st) if st.snap == b.snap => {
                    let _ = b.out.set(combine(len, &lock(&b.parts)));
                    self.hashed_files.fetch_add(1, Relaxed);
                }
                Ok(_) => {
                    let _ = b.bad.set(Miss::Changed);
                }
                Err(why) => {
                    let _ = b.bad.set(why);
                }
            }
        }
        self.done_files.fetch_add(1, Relaxed);
        Step::Sealed
    }

    /// 算 `[from, to)` 的 SHA-256。每读一块检查一次取消；取消时返回 `Ok(None)`。
    fn hash_range(&self, f: &File, path: &CStr, from: u64, to: u64, buf: &mut [u8], mut counted: Option<&mut u64>) -> Result<Option<Digest>, Miss> {
        let mut h = Sha::new();
        let mut at = from;
        while at < to {
            if self.stop() {
                return Ok(None);
            }
            let n = (to - at).min(READ_BUF as u64) as usize;
            read_full(f, &mut buf[..n], at)?;
            #[cfg(feature = "test-hooks")]
            test_hooks::after_read(path, at);
            #[cfg(not(feature = "test-hooks"))]
            let _ = path;
            h.update(&buf[..n]);
            at += n as u64;
            if let Some(c) = counted.as_deref_mut() {
                *c += n as u64;
                self.done_bytes.fetch_add(n as u64, Relaxed);
            }
            self.hashed_bytes.fetch_add(n as u64, Relaxed);
        }
        Ok(Some(h.finish()))
    }

    /// 单独算一个文件的指纹（复查时发现它不再是谁的克隆）。切法和并行时一样。
    fn hash_alone(&self, file: u32, want: &Snap, buf: &mut [u8]) -> Result<Option<Digest>, Miss> {
        let path = &self.plan.files[file as usize].path;
        let (f, st) = open_ro(path)?;
        if st.snap != *want {
            return Err(Miss::Changed);
        }
        no_cache(&f);
        let len = want.len;
        let mut parts = Vec::new();
        for c in 0..chunk_count(len) as u64 {
            // 这部分不在进度的总量里，不记。
            match self.hash_range(&f, path, c * CHUNK, ((c + 1) * CHUNK).min(len), buf, None)? {
                Some(d) => parts.push(d),
                None => return Ok(None),
            }
        }
        if fstat(&f)?.snap != *want {
            return Err(Miss::Changed);
        }
        Ok(Some(combine(len, &parts)))
    }

    // ---- 5. 复查、挑保留的那份、算能省多少 ----

    /// 一组里的每份数据都有结果了：按全文指纹拆开，两份以上的成一组。
    fn settle(&self, g: &Likely, works: &[Work], buf: &mut [u8]) {
        let mut same: BTreeMap<Digest, Vec<&Work>> = BTreeMap::new();
        for w in works {
            if let Some(d) = w.blob.out.get() {
                same.entry(*d).or_default().push(w);
            }
        }
        let likely = hex16(&g.edge);
        let mut any = false;
        for (digest, ws) in same.iter().filter(|(_, ws)| ws.len() >= 2) {
            let mut live: Vec<Live> = Vec::new();
            for w in ws {
                live.extend(self.recheck(w, digest, buf));
            }
            if self.stop() {
                return;
            }
            if self.publish(digest, live, Some(likely.clone())) {
                any = true;
                for w in ws {
                    self.used[w.edge.ident as usize].store(true, Relaxed);
                }
            }
        }
        if !any {
            (self.emit)(json!({ "type": "dupe_dissolved", "likely": likely }));
        }
    }

    fn look(&self, file: u32, len: u64) -> Option<Live> {
        if self.dead[file as usize].load(Relaxed) {
            return None;
        }
        let f = &self.plan.files[file as usize];
        match lstat(&f.path) {
            Ok(st) if st.snap.ino == f.ino && st.snap.len == len => Some(Live { file, st, share: share_of(&f.path) }),
            Ok(_) => {
                self.miss(file, Miss::Changed);
                None
            }
            Err(why) => {
                self.miss(file, why);
                None
            }
        }
    }

    /// 一个身份下的所有路径现在还是不是那份数据。树是之前扫的，克隆编号可能早变了，所以全部现读现比。
    fn recheck(&self, w: &Work, digest: &Digest, buf: &mut [u8]) -> Vec<Live> {
        let mut live: Vec<Live> = self.members(w.edge.ident).filter_map(|f| self.look(f, w.edge.snap.len)).collect();
        // 算过哈希的那个没变，才能拿它的 inode 和克隆编号给别人作保。
        let trusted = live.iter().find(|m| m.file == w.edge.file && m.st.snap == w.edge.snap).copied();
        live.retain(|m| {
            if m.file == w.edge.file {
                if trusted.is_none() {
                    self.miss(m.file, Miss::Changed);
                }
                return trusted.is_some();
            }
            if let Some(t) = &trusted {
                if m.st.snap == t.st.snap {
                    return true; // 硬链接
                }
                if let (Some(a), Some(b)) = (&m.share, &t.share) {
                    if a.may_share() && b.may_share() && a.clone_id != 0 && a.clone_id == b.clone_id {
                        return true;
                    }
                }
            }
            match self.hash_alone(m.file, &m.st.snap, buf) {
                Ok(Some(d)) if d == *digest => true,
                Ok(Some(_)) => {
                    self.miss(m.file, Miss::Changed);
                    false
                }
                Ok(None) => false,
                Err(why) => {
                    self.miss(m.file, why);
                    false
                }
            }
        });
        live
    }

    /// 只由克隆组成、没和别的数据配上的身份：内容相同由文件系统保证，不用读，但也省不了空间。
    fn clone_only(&self) {
        let p = self.plan;
        let todo: Vec<u32> = (0..p.idents.len() as u32)
            .filter(|&i| !self.used[i as usize].load(Relaxed))
            .filter(|&i| {
                let mut m = self.members(i).map(|f| p.files[f as usize].ino);
                let first = m.next();
                m.any(|x| Some(x) != first)
            })
            .collect();
        if todo.is_empty() || self.stop() {
            return;
        }
        let next = AtomicUsize::new(0);
        workers(self.opts.threads.min(todo.len()), || {
            while let Some(&i) = todo.get(next.fetch_add(1, Relaxed)) {
                if self.stop() {
                    return;
                }
                let len = p.idents[i as usize].len;
                let mut by_id: BTreeMap<u64, Vec<Live>> = BTreeMap::new();
                for m in self.members(i).filter_map(|f| self.look(f, len)) {
                    if let Some(s) = m.share.filter(|s| s.may_share() && s.clone_id != 0) {
                        by_id.entry(s.clone_id).or_default().push(m);
                    }
                }
                for (clone_id, live) in by_id {
                    let mut h = Sha::new();
                    h.update(b"gleam-clone/1");
                    h.update(&live[0].st.snap.dev.to_le_bytes());
                    h.update(&clone_id.to_le_bytes());
                    h.update(&len.to_le_bytes());
                    self.publish(&h.finish(), live, None);
                }
            }
        });
    }

    /// 拼出一组并发出去。不足两份（只剩一个，或者全是同一个 inode）时返回 false。
    fn publish(&self, digest: &Digest, live: Vec<Live>, likely: Option<String>) -> bool {
        let Some(g) = build_group(self.plan, live) else { return false };
        self.announce(DupeGroup { hash: hex16(digest), likely, ..g });
        true
    }

    fn announce(&self, g: DupeGroup) {
        self.reclaimable.fetch_add(g.reclaimable, Relaxed);
        if self.found.fetch_add(1, Relaxed) < self.opts.max_groups as u64 {
            (self.emit)(json!({ "type": "dupe_group", "group": &g }));
        }
        lock(&self.groups).push(g);
    }
}

/// 刚刚核对过、确实还在的一个文件。
#[derive(Clone, Copy, Debug)]
struct Live {
    file: u32,
    st: Stat,
    share: Option<Share>,
}

fn build_group(plan: &Plan, live: Vec<Live>) -> Option<DupeGroup> {
    // 同一个 inode 的几个硬链接只列一个。
    let mut by_ino: BTreeMap<u64, Vec<Live>> = BTreeMap::new();
    for m in live {
        by_ino.entry(m.st.snap.ino).or_default().push(m);
    }
    if by_ino.len() < 2 {
        return None;
    }
    let path = |m: &Live| plan.files[m.file as usize].path.as_bytes();
    let stems: HashSet<String> = by_ino.values().flatten().map(|m| stem(file_name(path(m))).to_lowercase()).collect();
    let mut list: Vec<(KeepRank, Live, Vec<String>)> = by_ino
        .into_values()
        .map(|links| {
            let mut links: Vec<(KeepRank, Live)> = links.into_iter().map(|m| (keep_rank(&plan.home, path(&m), &m.st, &stems), m)).collect();
            links.sort_by(|a, b| a.0.cmp(&b.0));
            let others = links[1..].iter().map(|(_, m)| lossy(path(m))).collect();
            let (rank, m) = links.swap_remove(0);
            (rank, m, others)
        })
        .collect();
    list.sort_by(|a, b| a.0.cmp(&b.0));

    // 共用数据块的归为一家，编号按出场顺序。
    let key = |m: &Live| m.share.map(|s| s.key(m.st.snap.ino)).unwrap_or(DataKey::Inode(m.st.snap.ino));
    let mut families: HashMap<DataKey, u32> = HashMap::new();
    let mut members: Vec<Vec<(Live, u64)>> = Vec::new();
    let mut files: Vec<DupeFile> = Vec::with_capacity(list.len());
    for (i, (_, m, link_paths)) in list.into_iter().enumerate() {
        let family = *families.entry(key(&m)).or_insert_with(|| {
            members.push(Vec::new());
            members.len() as u32 - 1
        });
        let (private_bytes, sure) = private_bytes(&m);
        members[family as usize].push((m, private_bytes));
        files.push(DupeFile {
            id: plan.files[m.file as usize].id,
            path: lossy(path(&m)),
            bytes: m.st.alloc,
            mtime: m.st.snap.mtime.0,
            private_bytes,
            clone: i > 0 && family == 0,
            clone_unknown: !sure,
            keep: i == 0,
            dev: m.st.snap.dev,
            ino: m.st.snap.ino,
            links: m.st.nlink,
            family,
            link_paths,
        });
    }
    let family_bytes: Vec<u64> = members.iter().map(|m| shared_bytes(m)).collect();
    let mut g = DupeGroup {
        len: members[0][0].0.st.snap.len,
        hash: String::new(),
        reclaimable: 0,
        package: false,
        clone_only: family_bytes.len() == 1,
        family_bytes,
        likely: None,
        files,
    };
    g.reclaimable = g.smart_savings();
    Some(g)
}

/// 单独移走这一个能腾出多少，以及这个数靠不靠谱。
fn private_bytes(m: &Live) -> (u64, bool) {
    let alloc = m.st.alloc;
    if m.st.nlink > 1 {
        return (0, true); // 还有别的链接指着它
    }
    match &m.share {
        None => (alloc, false),
        // 透明压缩的文件 PRIVATESIZE 恒为 0：没共用就按占用算；共用的话说不准，按 0。
        Some(s) if m.st.flags & UF_COMPRESSED != 0 => {
            if s.may_share() {
                (0, false)
            } else {
                (alloc, true)
            }
        }
        Some(s) => match s.private {
            Some(p) => (p.min(alloc), true),
            None => (alloc, false),
        },
    }
}

/// 一家克隆全部移走时，共用的那份数据能腾出多少。组外还有别的成员（引用数对不上）就是 0。
fn shared_bytes(family: &[(Live, u64)]) -> u64 {
    let (m, private) = &family[0];
    let Some(s) = &m.share else { return 0 };
    let whole = s.may_share()
        && family.iter().all(|(m, _)| m.st.nlink == 1 && m.share.is_some_and(|s| s.ext & EF_SHARES_ALL_BLOCKS != 0))
        && s.refs > 0
        && family.len() as u32 >= s.refs;
    if whole {
        m.st.alloc.saturating_sub(*private)
    } else {
        0
    }
}

// =====================================================================================
// 保留哪一份
// =====================================================================================

/// 越小越该留。依次比：位置、名字像不像副本、是不是硬链接、深浅、修改时间、创建时间、路径。
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct KeepRank {
    /// 0 文稿 / 图片 / 音乐 / 影片，1 其他，2 下载 / 桌面 / 废纸篓 / 临时和缓存文件夹。
    place: u8,
    copy_name: bool,
    /// 有别的硬链接的那份移走也腾不出空间，位置差不多时不如留它。
    single_link: bool,
    depth: u32,
    mtime: (i64, i64),
    birth: (i64, i64),
    path: Vec<u8>,
}

fn keep_rank(home: &[u8], path: &[u8], st: &Stat, stems: &HashSet<String>) -> KeepRank {
    KeepRank {
        place: place(home, path),
        copy_name: is_copy_name(file_name(path), stems),
        single_link: st.nlink <= 1,
        depth: path.iter().filter(|&&b| b == b'/').count() as u32,
        mtime: st.snap.mtime,
        birth: st.birth,
        path: path.to_vec(),
    }
}

fn file_name(path: &[u8]) -> &str {
    let name = path.rsplit(|&b| b == b'/').next().unwrap_or(path);
    std::str::from_utf8(name).unwrap_or("")
}

fn place(home: &[u8], path: &[u8]) -> u8 {
    let under_home = path.strip_prefix(home).filter(|r| r.first() == Some(&b'/'));
    let mut dirs: Vec<&[u8]> = under_home.unwrap_or(path).split(|&b| b == b'/').filter(|c| !c.is_empty()).collect();
    dirs.pop(); // 文件名
    let is = |d: &[u8], names: &[&str]| names.iter().any(|n| d.eq_ignore_ascii_case(n.as_bytes()));
    if dirs.iter().any(|d| is(d, &["tmp", "temp", "cache", "caches", ".cache", ".Trash"])) {
        return 2;
    }
    match dirs.first() {
        Some(d) if under_home.is_some() && is(d, &["Downloads", "Desktop"]) => 2,
        Some(d) if under_home.is_some() && is(d, &["Documents", "Pictures", "Music", "Movies"]) => 0,
        _ => 1,
    }
}

/// 去掉扩展名（`a.tar.gz` 去掉两层）。
fn stem(name: &str) -> &str {
    let cut = |s: &str| match s.rsplit_once('.') {
        Some((a, ext)) if !a.is_empty() && !ext.is_empty() && ext.len() <= 12 && !ext.contains(' ') => a.len(),
        _ => s.len(),
    };
    let s = &name[..cut(name)];
    match s.len().checked_sub(4) {
        Some(n) if n > 0 && s.is_char_boundary(n) && s[n..].eq_ignore_ascii_case(".tar") => &s[..n],
        _ => s,
    }
}

/// 名字像不像复制出来的：`x copy`、`x copy 2`、`x副本`、`x 拷贝`、`x (1)`。
/// `x 2`、`x-1` 可能本来就叫这个（第 2 集），只有同组里确实有一个叫 `x` 的才算。
fn is_copy_name(name: &str, stems: &HashSet<String>) -> bool {
    let s = stem(name).trim_end().to_lowercase();
    let word = |s: &str| {
        let s = s.trim_end();
        ["copy", "副本", "拷贝"].iter().any(|w| {
            s.strip_suffix(w).is_some_and(|rest| !rest.trim().is_empty() && (*w != "copy" || rest.ends_with([' ', '-', '_', '(', '（'])))
        })
    };
    if word(&s) || word(s.trim_end_matches([')', '）'])) {
        return true;
    }
    let number = |t: &str| (1..=3).contains(&t.len()) && t.bytes().all(|b| b.is_ascii_digit());
    for (open, close) in [('(', ')'), ('（', '）')] {
        if let Some((base, n)) = s.strip_suffix(close).and_then(|r| r.rsplit_once(open)) {
            if number(n) && !base.trim().is_empty() {
                return true;
            }
        }
    }
    match s.rsplit_once([' ', '-']) {
        Some((base, n)) if number(n) => word(base) || stems.contains(base.trim_end()),
        _ => false,
    }
}

/// 只给测试用的钩子（`test-hooks` 功能）：在算全文哈希途中改文件或按停止。正式构建里没有这段代码。
#[cfg(feature = "test-hooks")]
pub mod test_hooks {
    use super::*;
    use std::ffi::OsStr;
    use std::path::Path;

    type Hook = Arc<dyn Fn(&Path, u64) + Send + Sync>;
    static AFTER_READ: Mutex<Option<Hook>> = Mutex::new(None);

    /// 每读完一块（1 MiB）调用一次，参数是文件路径和这一块的起点。
    /// 钩子是全进程共享的，测试要自己只处理自己沙盒里的路径。传 None 取消。
    pub fn set_after_read(hook: Option<Hook>) {
        *lock(&AFTER_READ) = hook;
    }

    pub(super) fn after_read(path: &CStr, at: u64) {
        let hook = lock(&AFTER_READ).clone();
        if let Some(h) = hook {
            h(Path::new(OsStr::from_bytes(path.to_bytes())), at);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(d: &Digest) -> String {
        d.iter().map(|b| format!("{b:02x}")).collect()
    }

    #[test]
    fn sha256_known_answers() {
        assert_eq!(std::mem::size_of::<CcSha256>(), 104);
        let mut h = Sha::new();
        h.update(b"abc");
        assert_eq!(hex(&h.finish()), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert_eq!(hex(&Sha::new().finish()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        // 分几次喂和一次喂一样
        let data: Vec<u8> = (0..100_000u32).map(|i| (i * 7) as u8).collect();
        let (mut a, mut b) = (Sha::new(), Sha::new());
        a.update(&data);
        data.chunks(777).for_each(|c| b.update(c));
        assert_eq!(a.finish(), b.finish());
    }

    /// 真的云端占位文件造不出来，直接核对关口：带 SF_DATALESS 的一律拦下，不会走到 open 和 read。
    #[test]
    fn dataless_never_opened() {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        st.st_mode = libc::S_IFREG | 0o644;
        st.st_size = 5 << 20;
        st.st_blocks = 10240;
        assert!(to_stat(&st).is_ok());
        st.st_flags = SF_DATALESS;
        assert_eq!(to_stat(&st).unwrap_err(), Miss::Dataless);
        (st.st_flags, st.st_blocks) = (0, 0);
        assert_eq!(to_stat(&st).unwrap_err(), Miss::Hollow);
        st.st_mode = libc::S_IFLNK | 0o755;
        assert_eq!(to_stat(&st).unwrap_err(), Miss::Changed);
        // 扫描之后才被移到云端的：打开或读取得到 EDEADLK，同样算云端占位
        assert_eq!(miss_of(libc::EDEADLK), Miss::Dataless);
    }

    #[test]
    fn copy_names() {
        let none = HashSet::new();
        for n in ["talk copy.mp4", "talk copy 2.mp4", "talk副本.mp4", "talk 副本 3.mp4", "talk 拷贝.mp4", "talk (1).mp4", "talk（2）.mp4", "a copy.tar.gz", "talk - Copy.mp4", "talk (copy).mp4"] {
            assert!(is_copy_name(n, &none), "{n}");
        }
        for n in ["talk.mp4", "Photocopy.pdf", "Movie (2019).mkv", "copy.txt", "第2集.mp4", "Episode 2.mp4", "v1-2.mov", "(1).jpg", ".hidden"] {
            assert!(!is_copy_name(n, &none), "{n}");
        }
        let stems: HashSet<String> = ["talk".to_string()].into();
        assert!(is_copy_name("Talk 2.mp4", &stems) && is_copy_name("talk-1.mp4", &stems));
        assert!(!is_copy_name("Episode 2.mp4", &stems));
    }

    #[test]
    fn places() {
        let h = b"/Users/me";
        assert_eq!(place(h, b"/Users/me/Documents/a.mp4"), 0);
        assert_eq!(place(h, b"/Users/me/Projects/a.mp4"), 1);
        assert_eq!(place(h, b"/Users/me/Projects/Downloads/a.mp4"), 1);
        assert_eq!(place(h, b"/Users/me/Downloads/Documents/a.mp4"), 2);
        assert_eq!(place(h, b"/Users/me/Documents/tmp/a.mp4"), 2);
        assert_eq!(place(h, b"/Users/me2/Documents/a.mp4"), 1);
        // 假家目录就在 /private/tmp 下，家目录以上的部分不算临时文件夹
        assert_eq!(place(b"/private/tmp/demo", b"/private/tmp/demo/a.mp4"), 1);
    }
}

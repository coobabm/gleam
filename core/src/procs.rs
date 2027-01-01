//! 按可执行文件路径，或者按打开着的文件找进程（`gleam_procs` 的逻辑）。
//!
//! 只读：只问内核「谁在跑、谁开着什么」，不发信号、不附加、不结束任何进程。
//! 别的用户的进程看得到可执行文件路径，看不到打开的文件。
//!
//! 规格写的是用 `proc_listpidspath` 查打开的文件。它每查一个文件就要把所有进程翻一遍，本机一次 260–800 ms；
//! 这里改成把所有进程只翻一遍、同时对照所有目标（文件描述符约 17 ms，映射进内存的文件约 0.1–0.2 s），
//! 文件和文件夹都能查。内核不认那个查询映射的私有选项时，退回 `proc_listpidspath`。
//!
//! 问内核的那一层（[`all_pids`]、[`each_open_file`]、[`each_mapped_file`]、[`cwd_of`]、[`is_own_helper`]）全引擎共用；
//! 「怎样算在用」三处各有各的说法，没有合成一份：
//! - 这里的 [`open_holders`]（移到废纸篓前）：只看够大的普通文件，系统自带服务的只读打开不算；
//! - [`crate::open_files`]（智能清理，删了就没了）：最严，谁开着、映射着什么都算；
//! - [`crate::video`]：渲染程序常常只是停在工程文件夹里，所以还看工作目录，见 [`stays_in_folder`]。
//!
//! 三处都不把 Gleam 自己起的子进程当成使用者。

use std::collections::{HashMap, HashSet};
use std::ffi::{c_int, c_void, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use serde::{Deserialize, Serialize};

use crate::sys;
use crate::walk;

/// `proc_pidfdinfo` 的 vnode + 路径选项（`<sys/proc_info.h>`）。
const PROC_PIDFDVNODEPATHINFO: c_int = 2;
/// 只返回映射自文件的内存区（xnu 的 proc_info.h 私有部分，libproc 自己也用它）。用之前先对自己试一次。
const PROC_PIDREGIONPATHINFO2: c_int = 22;
/// 只为接收通知而打开（FSEvents、kqueue），不算在用。
pub(crate) const O_EVTONLY: u32 = 0x8000;
const FWRITE: u32 = 0x2;

#[repr(C)]
struct ProcFileInfo {
    openflags: u32,
    status: u32,
    offset: i64,
    ftype: i32,
    guardflags: u32,
}

/// `struct vnode_fdinfowithpath`。
#[repr(C)]
struct VnodeFdInfoWithPath {
    pfi: ProcFileInfo,
    pvip: libc::vnode_info_path,
}

const _: () = assert!(std::mem::size_of::<ProcFileInfo>() == 24);
const _: () = assert!(std::mem::size_of::<VnodeFdInfoWithPath>() == 24 + std::mem::size_of::<libc::vnode_info_path>());

#[derive(Debug, Default, Deserialize)]
pub struct ProcsRequest {
    /// 应用包（或任何文件夹）的路径：找可执行文件在里面的进程。
    #[serde(default)]
    pub under: Option<Vec<String>>,
    /// 文件或文件夹的路径：找打开着它（或里面的文件）的进程。
    #[serde(default)]
    pub open: Option<Vec<String>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ProcInfo {
    pub pid: i32,
    /// 可执行文件的完整路径；读不到时为空。
    pub path: String,
    /// 可执行文件名。
    pub name: String,
    /// 给人看的名字：最外层的 .app 名，不在应用里就是可执行文件名。
    pub display: String,
    pub uid: u32,
    /// 对应请求里的哪一个路径（原样写法）。
    #[serde(rename = "match")]
    pub matched: String,
    /// 只有 `open` 的结果有：进程打开着（或映射着）的那个文件。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
}

#[derive(Debug, Default, Serialize)]
pub struct ProcsResult {
    pub procs: Vec<ProcInfo>,
}

pub fn run(req: &ProcsRequest) -> ProcsResult {
    let mut procs = Vec::new();
    let under: Vec<&str> = req.under.iter().flatten().map(String::as_str).filter(|p| p.starts_with('/')).collect();
    if !under.is_empty() {
        let roots: Vec<Vec<u8>> = under.iter().map(|p| real_bytes(p)).collect();
        for p in processes() {
            if let Some(i) = roots.iter().position(|r| within_ci(&p.path, r)) {
                procs.push(p.info(under[i], None));
            }
        }
    }
    let open: Vec<&str> = req.open.iter().flatten().map(String::as_str).filter(|p| p.starts_with('/')).collect();
    if !open.is_empty() {
        let targets: Vec<OpenTarget> = open.iter().filter_map(|p| OpenTarget::stat(Path::new(p))).collect();
        for h in open_holders(&targets, 0) {
            let t = &targets[h.target];
            let asked = open.iter().find(|p| Path::new(p) == t.asked).copied().unwrap_or_default();
            procs.push(h.proc.info(asked, Some(lossy(&h.file))));
        }
    }
    ProcsResult { procs }
}

fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// 内核报的路径一律是解析过符号链接的，所以目标也先解析；不存在时用原样的。
pub(crate) fn real_bytes(p: &str) -> Vec<u8> {
    let real = Path::new(p).canonicalize().unwrap_or_else(|_| PathBuf::from(p));
    normalize(real.as_os_str().as_bytes())
}

/// 去掉结尾的斜杠，把 `/System/Volumes/Data/...` 换回用户看到的写法。
fn normalize(p: &[u8]) -> Vec<u8> {
    let mut v = walk::to_system_path(walk::firmlinks(), p);
    while v.len() > 1 && v.last() == Some(&b'/') {
        v.pop();
    }
    v
}

/// `path` 就是 `root`，或者在它里面。ASCII 不分大小写，在 `/` 处断开。
pub(crate) fn within_ci(path: &[u8], root: &[u8]) -> bool {
    !root.is_empty()
        && path.len() >= root.len()
        && path[..root.len()].eq_ignore_ascii_case(root)
        && (path.len() == root.len() || path[root.len()] == b'/' || root == b"/")
}

// =====================================================================================
// 所有进程
// =====================================================================================

/// 一个正在运行的进程。
#[derive(Clone, Debug)]
pub(crate) struct Proc {
    pub pid: i32,
    pub uid: u32,
    pub path: Vec<u8>,
}

impl Proc {
    fn info(&self, matched: &str, file: Option<String>) -> ProcInfo {
        ProcInfo {
            pid: self.pid,
            path: lossy(&self.path),
            name: self.name(),
            display: self.display(),
            uid: self.uid,
            matched: matched.to_string(),
            file,
        }
    }

    /// 给人看的名字：最外层 .app 的名字，例如 Docker 的后台程序显示成「Docker」。
    pub fn display(&self) -> String {
        display_name(&self.path)
    }

    /// 可执行文件名。
    pub fn name(&self) -> String {
        exec_name(&self.path)
    }

    /// 系统自带的后台服务（索引、预览、备份之类）。它们只读地打开文件，不算「正在被使用」。
    fn is_system_service(&self) -> bool {
        const DIRS: &[&[u8]] = &[b"/System/Library", b"/System/Volumes/Preboot", b"/System/Cryptexes", b"/usr/libexec", b"/usr/sbin", b"/Library/Apple"];
        DIRS.iter().any(|d| within_ci(&self.path, d))
    }
}

fn exec_name(path: &[u8]) -> String {
    lossy(path.rsplit(|&b| b == b'/').next().unwrap_or_default())
}

pub(crate) fn display_name(path: &[u8]) -> String {
    for comp in path.split(|&b| b == b'/') {
        if comp.len() > 4 && comp[comp.len() - 4..].eq_ignore_ascii_case(b".app") {
            return lossy(&comp[..comp.len() - 4]);
        }
    }
    exec_name(path)
}

pub(crate) fn all_pids() -> Vec<i32> {
    unsafe {
        let n = libc::proc_listallpids(std::ptr::null_mut(), 0);
        if n <= 0 {
            return Vec::new();
        }
        // 两次调用之间可能多出新进程，留点余量。
        let mut v = vec![0i32; n as usize + 256];
        let got = libc::proc_listallpids(v.as_mut_ptr() as *mut c_void, (v.len() * 4) as c_int);
        v.truncate(got.max(0) as usize);
        v.retain(|&p| p > 0);
        v
    }
}

fn pid_path(pid: i32) -> Vec<u8> {
    let mut buf = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
    if n <= 0 {
        return Vec::new();
    }
    normalize(&buf[..n as usize])
}

fn pid_uid(pid: i32) -> u32 {
    let mut i: libc::proc_bsdshortinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&i) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDT_SHORTBSDINFO, 0, &mut i as *mut _ as *mut c_void, size) };
    if n == size {
        i.pbsi_uid
    } else {
        u32::MAX
    }
}

fn proc_of(pid: i32) -> Proc {
    Proc { pid, uid: pid_uid(pid), path: pid_path(pid) }
}

/// 所有读得到可执行文件路径的进程。
pub(crate) fn processes() -> Vec<Proc> {
    all_pids().into_iter().map(proc_of).filter(|p| !p.path.is_empty()).collect()
}

/// 系统登记的进程名（最多 32 字节）。读不到时为空。
pub(crate) fn proc_name(pid: i32) -> String {
    let mut buf = [0u8; 256];
    let n = unsafe { libc::proc_name(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
    lossy(&buf[..(n.max(0) as usize).min(buf.len())])
}

fn bsd_info(pid: i32) -> Option<libc::proc_bsdinfo> {
    let mut i: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&i) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, &mut i as *mut _ as *mut c_void, size) };
    (n == size).then_some(i)
}

/// 进程还在不在（看得到它的基本信息就算）。
pub(crate) fn is_alive(pid: i32) -> bool {
    bsd_info(pid).is_some()
}

/// Gleam 自己起的子进程，永远不算「有人在用」：刚 fork 出来还没 exec 时，它拿着我们所有打开的文件和工作目录；
/// 扫描视频工程时跑的 git 会待在工程文件夹里。已经换成别的程序的子进程照样算。
pub(crate) fn is_own_helper(pid: i32) -> bool {
    /// `<sys/proc_info.h>`：已经调用过 exec。
    const PROC_FLAG_EXEC: u32 = 0x4000;
    let Some(i) = bsd_info(pid) else { return false };
    if i.pbi_ppid != std::process::id() {
        return false;
    }
    let name = proc_name(pid);
    i.pbi_flags & PROC_FLAG_EXEC == 0 || name == "git" || name.is_empty()
}

/// 系统的索引、缩略图和安全扫描。它们会自己挑新文件或改过的文件打开看一眼，几秒就放手，不是有人在用。
/// 只认这几样：系统自带的别的进程（例如替应用干活的 WebKit）打开着文件，照样算在用。
pub(crate) fn is_indexer(pid: i32) -> bool {
    is_indexer_path(&pid_path(pid))
}

fn is_indexer_path(path: &[u8]) -> bool {
    const PARTS: &[&str] = &["/metadata.framework/", "/quicklook.framework/", "/quicklookthumbnailing.framework/", "/xprotect.app/", "/xprotectframework.framework/"];
    if !within_ci(path, b"/System/Library") && !within_ci(path, b"/Library/Apple/System/Library") {
        return false;
    }
    let path = lossy(path).to_lowercase();
    PARTS.iter().any(|p| path.contains(p))
}

/// 内核报的一个文件的路径，原样写法。
pub(crate) fn vnode_path(vi: &libc::vnode_info_path) -> &[u8] {
    let raw: &[u8] = unsafe { std::slice::from_raw_parts(vi.vip_path.as_ptr() as *const u8, std::mem::size_of_val(&vi.vip_path)) };
    &raw[..raw.iter().position(|&b| b == 0).unwrap_or(raw.len())]
}

/// 一个进程的当前工作目录。
pub(crate) fn cwd_of(pid: i32) -> Option<Vec<u8>> {
    let mut i: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&i) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDVNODEPATHINFO, 0, &mut i as *mut _ as *mut c_void, size) };
    (n == size).then(|| vnode_path(&i.pvi_cdir).to_vec()).filter(|p| !p.is_empty())
}

/// 工作目录在某个文件夹里，算不算在用它：终端停在那里不算；从终端打开的界面应用也会带着这个目录，
/// 同样不算（后台渲染的 Blender 之类除外）。`name` 是 [`proc_name`]。
pub(crate) fn stays_in_folder(pid: i32, name: &str) -> bool {
    const SHELLS: &[&str] = &["zsh", "bash", "sh", "fish", "login", "tmux", "screen", "nu"];
    const WORKERS: &[&str] = &["blender", "houdini", "cinema", "after effects", "resolve", "aerender", "chrome", "electron"];
    if SHELLS.contains(&name) {
        return false;
    }
    let mut buf = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr() as *mut c_void, buf.len() as u32) };
    let in_app = lossy(&buf[..n.max(0) as usize]).contains(".app/Contents/MacOS/");
    let name = name.to_ascii_lowercase();
    !in_app || WORKERS.iter().any(|w| name.contains(w))
}

/// 一个进程打开着的每个文件（文件夹、管道对应的 vnode 也在内），连同打开时的标志。
/// 只为接收通知而打开的（`O_EVTONLY`）也报，要不要算由调用方决定。
pub(crate) fn each_open_file(pid: i32, f: &mut dyn FnMut(&libc::vnode_info_path, u32)) {
    const ONE: usize = std::mem::size_of::<libc::proc_fdinfo>();
    let need = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    if need <= 0 {
        return;
    }
    // 两次调用之间可能又打开了几个，多留一点。
    let mut fds: Vec<libc::proc_fdinfo> = Vec::with_capacity(need as usize / ONE + 32);
    let got = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr() as *mut c_void, (fds.capacity() * ONE) as c_int) };
    if got <= 0 {
        return;
    }
    unsafe { fds.set_len((got as usize / ONE).min(fds.capacity())) };
    for fd in fds.iter().filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_VNODE as u32) {
        let mut vi: VnodeFdInfoWithPath = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of_val(&vi) as c_int;
        let n = unsafe { libc::proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &mut vi as *mut _ as *mut c_void, size) };
        if n == size {
            f(&vi.pvip, vi.pfi.openflags);
        }
    }
}

/// 一个进程映射着的每块文件内存（描述符关掉了也算，例如 mmap 的模型权重）。
pub(crate) fn each_mapped_file(pid: i32, f: &mut dyn FnMut(&libc::proc_regionwithpathinfo)) {
    // 系统不认识快的那种就用公开的：逐块问，慢一个数量级，没有映射文件的块路径是空的。
    let flavor = if regions_supported() { PROC_PIDREGIONPATHINFO2 } else { libc::PROC_PIDREGIONPATHINFO };
    let mut addr = 0u64;
    // 上限只为防止内核给出不前进的地址；正常进程最多几千块。
    for _ in 0..200_000 {
        let Some(r) = next_region(pid, flavor, addr) else { return };
        f(&r);
        let next = r.prp_prinfo.pri_address.saturating_add(r.prp_prinfo.pri_size);
        if next <= addr {
            return;
        }
        addr = next;
    }
}

/// 从 `addr` 起的下一块。
fn next_region(pid: i32, flavor: c_int, addr: u64) -> Option<libc::proc_regionwithpathinfo> {
    let mut r: libc::proc_regionwithpathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&r) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid, flavor, addr, &mut r as *mut _ as *mut c_void, size) };
    (n == size).then_some(r)
}

/// 内核认不认 `PROC_PIDREGIONPATHINFO2`：对自己试一次，自己的可执行文件一定是映射着的。
fn regions_supported() -> bool {
    use std::sync::OnceLock;
    static OK: OnceLock<bool> = OnceLock::new();
    *OK.get_or_init(|| next_region(unsafe { libc::getpid() }, PROC_PIDREGIONPATHINFO2, 0).is_some())
}

// =====================================================================================
// 谁打开着这些文件
// =====================================================================================

/// 要查的一个文件或文件夹。
#[derive(Clone, Debug)]
pub(crate) struct OpenTarget {
    pub asked: PathBuf,
    real: Vec<u8>,
    dev: u32,
    ino: u64,
    is_dir: bool,
}

impl OpenTarget {
    /// 读不到（不存在、没权限）时是 None。符号链接按链接本身算，不会有进程「打开」它。
    pub fn stat(p: &Path) -> Option<OpenTarget> {
        use std::os::unix::fs::MetadataExt;
        let md = std::fs::symlink_metadata(p).ok()?;
        let real = match (p.parent().and_then(|d| d.canonicalize().ok()), p.file_name()) {
            (Some(d), Some(n)) => d.join(n),
            _ => p.to_path_buf(),
        };
        Some(OpenTarget {
            asked: p.to_path_buf(),
            real: normalize(real.as_os_str().as_bytes()),
            dev: md.dev() as u32,
            ino: md.ino(),
            is_dir: md.is_dir(),
        })
    }
}

/// 某个目标正被某个进程打开着。
#[derive(Clone, Debug)]
pub(crate) struct Holder {
    /// `targets` 里的下标。
    pub target: usize,
    pub proc: Proc,
    /// 打开着的那个文件。
    pub file: Vec<u8>,
}

struct Lookup<'a> {
    files: HashMap<(u32, u64), Vec<usize>>,
    dirs: Vec<(usize, &'a [u8])>,
    min_len: i64,
}

impl Lookup<'_> {
    /// 这个 vnode 命中了哪些目标。只看普通文件；文件夹按路径前缀比。
    fn hits(&self, vi: &libc::vnode_info_path, out: &mut Vec<(usize, Vec<u8>)>) {
        let st = &vi.vip_vi.vi_stat;
        if st.vst_mode & libc::S_IFMT != libc::S_IFREG || st.vst_size.max(st.vst_blocks.saturating_mul(512)) < self.min_len {
            return;
        }
        let by_id = self.files.get(&(st.vst_dev, st.vst_ino));
        if by_id.is_none() && self.dirs.is_empty() {
            return;
        }
        let path = normalize(vnode_path(vi));
        for &i in by_id.into_iter().flatten() {
            out.push((i, path.clone()));
        }
        for (i, d) in &self.dirs {
            if within_ci(&path, d) {
                out.push((*i, path.clone()));
            }
        }
    }
}

/// 找出打开着（或映射着）这些目标的进程。`min_len`：只算不小于它的文件，0 = 不限。
/// 同一个进程对同一个目标只报一次；不报自己和自己起的子进程，也不报系统自带服务的只读打开。
pub(crate) fn open_holders(targets: &[OpenTarget], min_len: u64) -> Vec<Holder> {
    if targets.is_empty() {
        return Vec::new();
    }
    let mut look = Lookup { files: HashMap::new(), dirs: Vec::new(), min_len: min_len.min(i64::MAX as u64) as i64 };
    for (i, t) in targets.iter().enumerate() {
        if t.is_dir {
            look.dirs.push((i, &t.real));
        } else {
            look.files.entry((t.dev, t.ino)).or_default().push(i);
        }
    }
    let me = unsafe { libc::getpid() };
    let regions = regions_supported();
    let pids = all_pids();
    let next = AtomicUsize::new(0);
    // 临时开几个线程，不用工具模块的共享池：扫整个家目录时那个池要忙十几秒，确认表单不能跟着等。
    let scan = || {
        let mut found: Vec<(i32, usize, Vec<u8>, bool)> = Vec::new();
        let mut hits = Vec::new();
        while let Some(&pid) = pids.get(next.fetch_add(1, Ordering::Relaxed)) {
            if pid == me {
                continue;
            }
            scan_fds(pid, &look, &mut hits);
            if regions {
                scan_regions(pid, &look, &mut hits);
            }
            // 命中的很少，这时才值得问它是不是我们自己起的。
            if !hits.is_empty() && is_own_helper(pid) {
                hits.clear();
            }
            found.extend(hits.drain(..).map(|(i, f, w)| (pid, i, f, w)));
        }
        found
    };
    let n = std::thread::available_parallelism().map_or(4, |n| n.get()).min(8);
    let found: Vec<(i32, usize, Vec<u8>, bool)> = std::thread::scope(|s| {
        let workers: Vec<_> = (0..n).map(|_| s.spawn(scan)).collect();
        workers.into_iter().flat_map(|w| w.join().unwrap_or_else(|e| std::panic::resume_unwind(e))).collect()
    });
    let mut seen: HashSet<(i32, usize)> = HashSet::new();
    let mut procs: HashMap<i32, Proc> = HashMap::new();
    let mut out = Vec::new();
    for (pid, i, file, write) in found {
        let p = procs.entry(pid).or_insert_with(|| proc_of(pid));
        if (!write && p.is_system_service()) || !seen.insert((pid, i)) {
            continue;
        }
        out.push(Holder { target: i, proc: p.clone(), file });
    }
    if !regions {
        for (i, t) in targets.iter().enumerate().filter(|(_, t)| !t.is_dir) {
            for pid in list_pids_path(&t.real) {
                if pid == me || seen.contains(&(pid, i)) {
                    continue;
                }
                let p = proc_of(pid);
                if !p.is_system_service() {
                    seen.insert((pid, i));
                    out.push(Holder { target: i, proc: p, file: t.real.clone() });
                }
            }
        }
    }
    out.sort_by_key(|h| (h.target, h.proc.pid));
    out
}

/// 正停在这些文件夹里干活的进程（例如从源码文件夹启动的开发服务器）：(文件夹的下标, 进程)。
/// 怎样算干活见 [`stays_in_folder`]；不算自己、自己起的子进程和系统自带的服务。`dirs` 要是真实路径。
pub(crate) fn working_in(dirs: &[&[u8]]) -> Vec<(usize, Proc)> {
    let me = std::process::id() as i32;
    let mut out = Vec::new();
    for pid in all_pids().into_iter().filter(|&p| p != me && !dirs.is_empty()) {
        let Some(cwd) = cwd_of(pid) else { continue };
        let cwd = normalize(&cwd);
        let hit: Vec<usize> = (0..dirs.len()).filter(|&i| within_ci(&cwd, dirs[i])).collect();
        if hit.is_empty() || is_own_helper(pid) || !stays_in_folder(pid, &proc_name(pid)) {
            continue;
        }
        let p = proc_of(pid);
        if !p.path.is_empty() && !p.is_system_service() {
            out.extend(hit.into_iter().map(|i| (i, p.clone())));
        }
    }
    out
}

/// 一个进程的文件描述符。命中的记 (目标, 文件, 是不是可写)。
fn scan_fds(pid: i32, look: &Lookup, out: &mut Vec<(usize, Vec<u8>, bool)>) {
    let mut hits = Vec::new();
    each_open_file(pid, &mut |vi, flags| {
        if flags & O_EVTONLY == 0 {
            look.hits(vi, &mut hits);
            out.extend(hits.drain(..).map(|(i, f)| (i, f, flags & FWRITE != 0)));
        }
    });
}

/// 映射进内存、但描述符已经关掉的文件（例如 mmap 的模型权重）。
fn scan_regions(pid: i32, look: &Lookup, out: &mut Vec<(usize, Vec<u8>, bool)>) {
    let mut hits = Vec::new();
    each_mapped_file(pid, &mut |r| {
        look.hits(&r.prp_vip, &mut hits);
        const VM_PROT_WRITE: u32 = 2;
        const SM_SHARED: [u32; 2] = [4, 5]; // SM_SHARED、SM_TRUESHARED
        let write = r.prp_prinfo.pri_protection & VM_PROT_WRITE != 0 && SM_SHARED.contains(&r.prp_prinfo.pri_share_mode);
        out.extend(hits.drain(..).map(|(i, f)| (i, f, write)));
    });
}

/// 公开接口的退路：每个文件单独问一次（慢，260–800 ms）。
fn list_pids_path(path: &[u8]) -> Vec<i32> {
    let Ok(c) = CString::new(path) else { return Vec::new() };
    let mut buf = vec![0i32; 1024];
    let n = unsafe {
        sys::proc_listpidspath(
            sys::PROC_ALL_PIDS,
            0,
            c.as_ptr(),
            sys::PROC_LISTPIDSPATH_EXCLUDE_EVTONLY,
            buf.as_mut_ptr() as *mut c_void,
            (buf.len() * 4) as c_int,
        )
    };
    buf.truncate(n.max(0) as usize / 4);
    buf.retain(|&p| p > 0);
    buf
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn within_needs_a_component_boundary() {
        assert!(within_ci(b"/A/Foo.app/Contents/MacOS/Foo", b"/a/foo.app"));
        assert!(within_ci(b"/A/Foo.app", b"/A/Foo.app"));
        assert!(!within_ci(b"/A/Foo.app2/x", b"/A/Foo.app"));
        assert!(!within_ci(b"/A", b"/A/Foo.app"));
        assert!(!within_ci(b"/A", b""));
        assert!(within_ci(b"/A", b"/"));
    }

    /// 索引和缩略图不算有人在用；替应用干活的系统进程、放在别处的同名程序照样算。
    #[test]
    fn indexers_are_told_apart() {
        const META: &str = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support";
        for p in [
            format!("{META}/mdworker_shared"),
            format!("{META}/mds_stores"),
            "/System/Library/Frameworks/QuickLookThumbnailing.framework/Support/com.apple.quicklook.ThumbnailsAgent".into(),
            "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect".into(),
        ] {
            assert!(is_indexer_path(p.as_bytes()), "{p}");
        }
        for p in [
            "",
            "/usr/bin/tail",
            "/Applications/Some.app/Contents/MacOS/mdworker_shared",
            "/Users/me/Metadata.framework/Support/mdworker_shared",
            "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU",
        ] {
            assert!(!is_indexer_path(p.as_bytes()), "{p}");
        }
        // 本机正跑着的索引进程（总有一个 mds）也认得出来。
        assert!(processes().iter().any(|p| is_indexer(p.pid)));
    }

    #[test]
    fn display_uses_outermost_app() {
        assert_eq!(display_name(b"/Applications/Docker.app/Contents/MacOS/Docker Desktop.app/Contents/MacOS/x"), "Docker");
        assert_eq!(display_name(b"/usr/local/bin/node"), "node");
    }

    /// 结束自己起的子进程。
    struct Kill(std::process::Child);
    impl Drop for Kill {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    /// 刚 fork 出来还没 exec 的子进程、自己起的 git 不算使用者；换成了别的程序的子进程照样算。
    #[test]
    fn own_helpers_are_told_apart() {
        use std::os::unix::process::CommandExt;
        use std::process::Command;
        let forked = std::thread::spawn(|| {
            let mut c = Command::new("/bin/sleep");
            // exec 之前停一会儿。带 pre_exec 时一定走 fork + exec。
            unsafe {
                c.arg("30").pre_exec(|| {
                    libc::usleep(600_000);
                    Ok(())
                })
            };
            Kill(c.spawn().unwrap())
        });
        let t = std::time::Instant::now();
        let mut early = Vec::new();
        while early.is_empty() && t.elapsed().as_secs() < 5 {
            early = all_pids().into_iter().filter(|&p| is_own_helper(p)).collect();
        }
        let sleeper = forked.join().unwrap();
        let pid = sleeper.0.id() as i32;
        assert!(early.contains(&pid), "还没 exec 时应当认出是自己人：{early:?} 里没有 {pid}");
        assert!(!is_own_helper(pid), "已经变成 sleep，算别的程序");
        assert!(!is_own_helper(std::process::id() as i32) && !is_own_helper(1) && is_alive(pid));

        let dir = std::env::temp_dir().join(format!("gleam-procs-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let git = dir.join("git");
        std::fs::copy("/bin/sleep", &git).unwrap();
        let k = Kill(Command::new(&git).arg("30").spawn().unwrap());
        let ours = is_own_helper(k.0.id() as i32);
        std::fs::remove_file(&git).unwrap();
        std::fs::remove_dir(&dir).unwrap();
        assert!(ours, "自己起的 git");
    }

    #[test]
    fn region_flavor_works_here_and_fallback_api_links() {
        assert!(regions_supported());
        let exe = std::env::current_exe().unwrap();
        let pids = list_pids_path(exe.as_os_str().as_bytes());
        assert!(pids.contains(&unsafe { libc::getpid() }), "自己的可执行文件应当被自己映射着：{pids:?}");
    }
}

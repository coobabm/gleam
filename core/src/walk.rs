//! 快速只读遍历器：`getattrlistbulk` 一次取回整个目录的条目和属性。
//!
//! - [`build`]：给空间树用。每个目录是一个 `rayon::Scope::spawn` 任务（不递归，5000 层深也不会把栈撑爆），
//!   目录的整棵子树扫完时（子任务计数归零）就地收尾：太小的子树直接并进父目录的「小文件汇总」，
//!   所以峰值内存只跟留下来的节点数有关，和文件总数无关。
//! - [`measure`]：只算大小不留树，给应用大小、残留大小和下载角落的文件夹用；可选算「实际可释放」。
//! - [`list_children`]：只读一个目录的第一层。
//!
//! 安全：只读元数据，不打开文件内容；线程池的每个线程都关掉了 dataless 物化、atime 更新和 autofs 触发
//! （见 [`crate::sys::harden_current_thread`]）；不跟随符号链接；不跨设备、不进挂载点和 firmlink。
//!
//! 解析器和回退的思路参考了 dua-cli 的 macOS 实现（MIT），代码是自己写的。

use crate::index::node::*;
use crate::kinds;
use crate::sys::*;
use crate::util::SetOnDrop;
use serde_json::{json, Value};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_int, c_void};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::*};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

// =====================================================================================
// 线程池
// =====================================================================================

/// 遍历线程数的上限。
pub const MAX_THREADS: usize = 10;

/// 默认线程数：性能核个数（`hw.perflevel0.physicalcpu`），取不到就用逻辑核数的一半，上限 10。
/// 实测 8 线程最好；再多只会增加内核锁竞争。
pub fn default_threads() -> usize {
    sysctl_u32("hw.perflevel0.physicalcpu")
        .map(|n| n as usize)
        .filter(|&n| n > 0)
        .or_else(|| std::thread::available_parallelism().ok().map(|n| (n.get() / 2).max(2)))
        .unwrap_or(4)
        .clamp(1, MAX_THREADS)
}

fn make_pool(n: usize) -> rayon::ThreadPool {
    rayon::ThreadPoolBuilder::new()
        .num_threads(n)
        .thread_name(|i| format!("gleam-tools-{i}"))
        .start_handler(|_| harden_current_thread(QOS_CLASS_USER_INITIATED))
        .build()
        .expect("建不了 gleam-tools 线程池")
}

/// 工具模块共用的线程池（懒建，线程名 `gleam-tools-N`）。和智能清理用的全局 rayon 池分开，两边同时跑时互不抢线程。
pub fn pool() -> &'static rayon::ThreadPool {
    static POOL: OnceLock<rayon::ThreadPool> = OnceLock::new();
    POOL.get_or_init(|| make_pool(default_threads()))
}

enum PoolRef {
    Shared(&'static rayon::ThreadPool),
    Own(rayon::ThreadPool),
}

impl PoolRef {
    fn get(&self) -> &rayon::ThreadPool {
        match self {
            PoolRef::Shared(p) => p,
            PoolRef::Own(p) => p,
        }
    }
}

/// 指定了线程数（只给基准测试用）时临时建一个池，否则用共享池。
fn pool_for(threads: Option<usize>) -> PoolRef {
    match threads {
        Some(n) if n >= 1 && n != pool().current_num_threads() => PoolRef::Own(make_pool(n.min(64))),
        _ => PoolRef::Shared(pool()),
    }
}

// =====================================================================================
// 条目与解析器
// =====================================================================================

/// 一个目录条目。`name` 借用读目录的缓冲区，只在回调期间有效。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Entry<'a> {
    pub name: &'a [u8],
    /// ATTR_CMN_ERROR：这一项的属性取不全时的 errno。
    pub err: u32,
    /// 和 `std::os::unix::fs::MetadataExt::dev()` 同一种写法（st_dev 按有符号扩展）。
    pub dev: u64,
    pub objtype: u32,
    pub mtime: i64,
    /// `mtime` 的纳秒部分。
    pub mtime_nsec: u32,
    /// FinderInfo 的 finderFlags（大端），kHasBundle 等。
    pub finder_flags: u16,
    /// st_flags。
    pub flags: u32,
    pub ino: u64,
    /// 放进所在目录的时间，0 = 未知。
    pub added: i64,
    pub mntstatus: u32,
    pub nlink: u32,
    /// 已分配字节（目录为 0）。
    pub alloc: u64,
    /// 逻辑大小。
    pub len: u64,
    /// ATTR_CMNEXT_PRIVATESIZE（只在 reclaim 模式请求）。
    pub private_size: Option<u64>,
    pub clone_id: u64,
    pub ext_flags: u64,
    pub clone_refcnt: u32,
    /// 返回的属性位图：common、vol、dir、file、fork。
    pub returned: [u32; 5],
}

impl Entry<'_> {
    pub fn is_dir(&self) -> bool {
        self.objtype == VDIR
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ParseError {
    /// 记录或字段越过了缓冲区。
    Short,
    /// 记录长度不合理。
    BadLength,
    /// 名字的偏移、长度或内容不合理。
    BadName,
    /// 返回了解析器不认识的属性（无法确定后面字段的位置）。
    UnknownAttr,
}

const COMMON_KNOWN: u32 = ATTR_CMN_RETURNED_ATTRS
    | ATTR_CMN_ERROR
    | ATTR_CMN_NAME
    | ATTR_CMN_DEVID
    | ATTR_CMN_OBJTYPE
    | ATTR_CMN_MODTIME
    | ATTR_CMN_FNDRINFO
    | ATTR_CMN_FLAGS
    | ATTR_CMN_FILEID
    | ATTR_CMN_ADDEDTIME;
const DIR_KNOWN: u32 = ATTR_DIR_MOUNTSTATUS;
const FILE_KNOWN: u32 = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH;
const FORK_KNOWN: u32 = ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_CLONE_REFCNT;
/// 记录头：长度 u32 + attribute_set_t（5 个 u32）。
const REC_HEADER: usize = 24;

struct Cur<'a> {
    b: &'a [u8],
    p: usize,
}

impl<'a> Cur<'a> {
    #[inline]
    fn take(&mut self, n: usize) -> Result<&'a [u8], ParseError> {
        let end = self.p.checked_add(n).ok_or(ParseError::Short)?;
        let s = self.b.get(self.p..end).ok_or(ParseError::Short)?;
        self.p = end;
        Ok(s)
    }
    #[inline]
    fn u32(&mut self) -> Result<u32, ParseError> {
        Ok(u32::from_ne_bytes(self.take(4)?.try_into().unwrap()))
    }
    #[inline]
    fn i32(&mut self) -> Result<i32, ParseError> {
        Ok(self.u32()? as i32)
    }
    /// u64 字段只按 4 字节对齐，按字节读。
    #[inline]
    fn u64(&mut self) -> Result<u64, ParseError> {
        Ok(u64::from_ne_bytes(self.take(8)?.try_into().unwrap()))
    }
    #[inline]
    fn i64(&mut self) -> Result<i64, ParseError> {
        Ok(self.u64()? as i64)
    }
    /// struct timespec：秒 + 纳秒，各 8 字节。
    #[inline]
    fn ts(&mut self) -> Result<i64, ParseError> {
        self.timespec().map(|t| t.0)
    }
    #[inline]
    fn timespec(&mut self) -> Result<(i64, u32), ParseError> {
        Ok((self.i64()?, self.i64()? as u32))
    }
}

/// 解析一条记录（`rec` 正好是这一条，开头 4 字节是它的长度）。顺序：长度 → attribute_set_t →
/// ERROR（如果有）→ 其余按 getattrlist(2) 的位序；字段是否存在一律以返回的位图为准。
pub fn parse_record(rec: &[u8]) -> Result<Entry<'_>, ParseError> {
    let mut c = Cur { b: rec, p: 0 };
    let len = c.u32()? as usize;
    if len < REC_HEADER || len > rec.len() {
        return Err(ParseError::BadLength);
    }
    let rec = &rec[..len];
    c.b = rec;
    let common = c.u32()?;
    let vol = c.u32()?;
    let dir = c.u32()?;
    let file = c.u32()?;
    let fork = c.u32()?;
    if common & !COMMON_KNOWN != 0 || vol != 0 || dir & !DIR_KNOWN != 0 || file & !FILE_KNOWN != 0 || fork & !FORK_KNOWN != 0 {
        return Err(ParseError::UnknownAttr);
    }
    let mut e = Entry { returned: [common, vol, dir, file, fork], ..Default::default() };
    if common & ATTR_CMN_ERROR != 0 {
        e.err = c.u32()?;
    }
    if common & ATTR_CMN_NAME != 0 {
        let pos = c.p as i64;
        let off = c.i32()? as i64;
        let nlen = c.u32()? as usize;
        let start = pos + off;
        if start < 0 || nlen == 0 {
            return Err(ParseError::BadName);
        }
        let start = start as usize;
        let end = start.checked_add(nlen).ok_or(ParseError::BadName)?;
        let mut n = rec.get(start..end).ok_or(ParseError::BadName)?;
        if n.last() == Some(&0) {
            n = &n[..n.len() - 1];
        }
        if n.is_empty() || n.contains(&0) || n.contains(&b'/') || n == b"." || n == b".." {
            return Err(ParseError::BadName);
        }
        e.name = n;
    }
    if common & ATTR_CMN_DEVID != 0 {
        e.dev = c.i32()? as u64;
    }
    if common & ATTR_CMN_OBJTYPE != 0 {
        e.objtype = c.u32()?;
    }
    if common & ATTR_CMN_MODTIME != 0 {
        (e.mtime, e.mtime_nsec) = c.timespec()?;
    }
    if common & ATTR_CMN_FNDRINFO != 0 {
        let fi = c.take(32)?;
        e.finder_flags = u16::from_be_bytes([fi[8], fi[9]]);
    }
    if common & ATTR_CMN_FLAGS != 0 {
        e.flags = c.u32()?;
    }
    if common & ATTR_CMN_FILEID != 0 {
        e.ino = c.u64()?;
    }
    if common & ATTR_CMN_ADDEDTIME != 0 {
        e.added = c.ts()?;
    }
    if dir & ATTR_DIR_MOUNTSTATUS != 0 {
        e.mntstatus = c.u32()?;
    }
    if file & ATTR_FILE_LINKCOUNT != 0 {
        e.nlink = c.u32()?;
    }
    if file & ATTR_FILE_ALLOCSIZE != 0 {
        e.alloc = c.i64()?.max(0) as u64;
    }
    if file & ATTR_FILE_DATALENGTH != 0 {
        e.len = c.i64()?.max(0) as u64;
    }
    if fork & ATTR_CMNEXT_PRIVATESIZE != 0 {
        e.private_size = Some(c.i64()?.max(0) as u64);
    }
    if fork & ATTR_CMNEXT_CLONEID != 0 {
        e.clone_id = c.u64()?;
    }
    if fork & ATTR_CMNEXT_EXT_FLAGS != 0 {
        e.ext_flags = c.u64()?;
    }
    if fork & ATTR_CMNEXT_CLONE_REFCNT != 0 {
        e.clone_refcnt = c.u32()?;
    }
    Ok(e)
}

/// 目录条目一定带名字（我们总是请求 NAME）。没有名字的记录当作坏记录：
/// 空名字拼成的路径会指回目录自己，不能放它过去。
#[inline]
fn named(e: Entry<'_>) -> Result<Entry<'_>, ParseError> {
    if e.name.is_empty() {
        Err(ParseError::BadName)
    } else {
        Ok(e)
    }
}

/// 依次解析 `count` 条记录，交给 `f`。遇到坏记录立即停下并返回错误（之前的条目已经交出去了）。
pub fn for_each_record<'a>(buf: &'a [u8], count: usize, f: &mut dyn FnMut(&Entry<'a>)) -> Result<(), ParseError> {
    let mut off = 0usize;
    for _ in 0..count {
        let hdr = buf.get(off..off + 4).ok_or(ParseError::Short)?;
        let len = u32::from_ne_bytes(hdr.try_into().unwrap()) as usize;
        if len < REC_HEADER {
            return Err(ParseError::BadLength);
        }
        let rec = buf.get(off..off + len).ok_or(ParseError::Short)?;
        let e = named(parse_record(rec)?)?;
        f(&e);
        off += len;
    }
    Ok(())
}

/// 把整个缓冲区当作连续的记录解析到底（模糊测试用的纯函数）。
pub fn parse_entries(buf: &[u8]) -> Result<Vec<Entry<'_>>, ParseError> {
    let mut v = Vec::new();
    let mut off = 0usize;
    while off < buf.len() {
        let hdr = buf.get(off..off + 4).ok_or(ParseError::Short)?;
        let len = u32::from_ne_bytes(hdr.try_into().unwrap()) as usize;
        if len < REC_HEADER {
            return Err(ParseError::BadLength);
        }
        let rec = buf.get(off..off + len).ok_or(ParseError::Short)?;
        v.push(named(parse_record(rec)?)?);
        off += len;
    }
    Ok(v)
}

// =====================================================================================
// 读一个目录
// =====================================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct AttrSet {
    common: u32,
    dir: u32,
    file: u32,
    fork: u32,
    opts: u64,
}

const BASE_COMMON: u32 = ATTR_CMN_RETURNED_ATTRS
    | ATTR_CMN_ERROR
    | ATTR_CMN_NAME
    | ATTR_CMN_DEVID
    | ATTR_CMN_OBJTYPE
    | ATTR_CMN_MODTIME
    | ATTR_CMN_FNDRINFO
    | ATTR_CMN_FLAGS
    | ATTR_CMN_FILEID
    | ATTR_CMN_ADDEDTIME;

/// 遍历用的属性：实测最快的一组（不要 FSOPT_PACK_INVAL_ATTRS，它没有任何好处；加上克隆编号、扩展标志、FinderInfo）。
pub(crate) const WALK_ATTRS: AttrSet = AttrSet {
    common: BASE_COMMON,
    dir: ATTR_DIR_MOUNTSTATUS,
    file: ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH,
    fork: ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS,
    opts: FSOPT_ATTR_CMN_EXTENDED,
};

/// 算「实际可释放」时多要 PRIVATESIZE 和 CLONE_REFCNT（慢 3–4 倍，只用在选中的子树上）。
pub(crate) const RECLAIM_ATTRS: AttrSet = AttrSet {
    fork: ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS | ATTR_CMNEXT_PRIVATESIZE | ATTR_CMNEXT_CLONE_REFCNT,
    ..WALK_ATTRS
};

const NO_EXT: AttrSet = AttrSet { fork: 0, opts: 0, ..WALK_ATTRS };

/// EACCES 时退而只要名字和类型（dua 的做法）：至少还能知道里面有什么。
const LIST_ONLY: AttrSet = AttrSet {
    common: ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE,
    dir: 0,
    file: 0,
    fork: 0,
    opts: 0,
};

/// 读目录的缓冲区大小。实测 16–256 KiB 没有差别，64 KiB 每个线程省下 192 KiB。
const BULK_BUF: usize = 64 * 1024;

thread_local! {
    static BULK: RefCell<Vec<u64>> = const { RefCell::new(Vec::new()) };
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum ListMode {
    #[default]
    Bulk,
    /// EINVAL 后不带扩展属性重试（非 APFS）。
    NoExt,
    /// EACCES 后只要名字和类型。
    ListOnly,
    /// ENOTSUP：readdir + fstatat。
    Readdir,
}

#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct ListResult {
    pub mode: ListMode,
    /// 中途出错（errno）；之前的条目已经交出去了。
    pub error: Option<i32>,
    pub parse_error: bool,
    pub cancelled: bool,
}

fn errno() -> i32 {
    std::io::Error::last_os_error().raw_os_error().unwrap_or(libc::EIO)
}

/// 读一个已经打开的目录，每个条目调用一次 `f`。
pub(crate) fn list_dir(fd: c_int, want: AttrSet, force_readdir: bool, cancel: &AtomicBool, f: &mut dyn FnMut(&Entry)) -> ListResult {
    if force_readdir {
        return readdir_list(fd, cancel, f);
    }
    let mut attrs = want;
    let mut res = ListResult::default();
    let mut fallback = false;
    BULK.with(|cell| {
        let mut b = cell.borrow_mut();
        if b.len() * 8 < BULK_BUF {
            b.resize(BULK_BUF / 8, 0);
        }
        let buf: &mut [u8] = unsafe { std::slice::from_raw_parts_mut(b.as_mut_ptr() as *mut u8, b.len() * 8) };
        let mut got = 0usize;
        loop {
            if cancel.load(Relaxed) {
                res.cancelled = true;
                return;
            }
            let mut al = libc::attrlist {
                bitmapcount: ATTR_BIT_MAP_COUNT,
                reserved: 0,
                commonattr: attrs.common,
                volattr: 0,
                dirattr: attrs.dir,
                fileattr: attrs.file,
                forkattr: attrs.fork,
            };
            let n = unsafe {
                libc::getattrlistbulk(fd, &mut al as *mut _ as *mut c_void, buf.as_mut_ptr() as *mut c_void, buf.len(), attrs.opts)
            };
            if n < 0 {
                let e = errno();
                if e == libc::EINTR {
                    continue;
                }
                if got == 0 {
                    if e == libc::EINVAL && attrs.fork != 0 {
                        attrs = AttrSet { common: attrs.common, ..NO_EXT };
                        res.mode = ListMode::NoExt;
                        unsafe { libc::lseek(fd, 0, libc::SEEK_SET) };
                        continue;
                    }
                    if (e == libc::EACCES || e == libc::EPERM) && attrs != LIST_ONLY {
                        attrs = LIST_ONLY;
                        res.mode = ListMode::ListOnly;
                        unsafe { libc::lseek(fd, 0, libc::SEEK_SET) };
                        continue;
                    }
                    if e == libc::ENOTSUP || e == libc::EOPNOTSUPP || e == libc::EINVAL {
                        fallback = true;
                        return;
                    }
                }
                res.error = Some(e);
                return;
            }
            if n == 0 {
                return;
            }
            let r = for_each_record(buf, n as usize, &mut |e| {
                got += 1;
                f(e)
            });
            if r.is_err() {
                res.parse_error = true;
                return;
            }
        }
    });
    if fallback {
        return readdir_list(fd, cancel, f);
    }
    res
}

/// 退路：readdir + fstatat(AT_SYMLINK_NOFOLLOW)。exFAT、SMB 等不支持 getattrlistbulk 的卷用它。
fn readdir_list(fd: c_int, cancel: &AtomicBool, f: &mut dyn FnMut(&Entry)) -> ListResult {
    let mut res = ListResult { mode: ListMode::Readdir, ..Default::default() };
    let dfd = unsafe { libc::dup(fd) };
    if dfd < 0 {
        res.error = Some(errno());
        return res;
    }
    let dirp = unsafe { libc::fdopendir(dfd) };
    if dirp.is_null() {
        res.error = Some(errno());
        unsafe { libc::close(dfd) };
        return res;
    }
    unsafe { libc::rewinddir(dirp) };
    let mut cname = [0u8; 1100];
    loop {
        if cancel.load(Relaxed) {
            res.cancelled = true;
            break;
        }
        unsafe { *libc::__error() = 0 };
        let de = unsafe { libc::readdir(dirp) };
        if de.is_null() {
            let e = errno();
            if e != 0 {
                res.error = Some(e);
            }
            break;
        }
        let d = unsafe { &*de };
        let nlen = (d.d_namlen as usize).min(d.d_name.len());
        let name: &[u8] = unsafe { std::slice::from_raw_parts(d.d_name.as_ptr() as *const u8, nlen) };
        if name == b"." || name == b".." || name.is_empty() || nlen + 1 > cname.len() {
            continue;
        }
        cname[..nlen].copy_from_slice(name);
        cname[nlen] = 0;
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::fstatat(fd, cname.as_ptr() as *const c_char, &mut st, libc::AT_SYMLINK_NOFOLLOW) };
        let e = if rc != 0 {
            Entry { name, err: errno() as u32, ..Default::default() }
        } else {
            entry_from_stat(name, &st)
        };
        f(&e);
    }
    unsafe { libc::closedir(dirp) };
    res
}

fn entry_from_stat<'a>(name: &'a [u8], st: &libc::stat) -> Entry<'a> {
    let objtype = match st.st_mode & libc::S_IFMT {
        libc::S_IFREG => VREG,
        libc::S_IFDIR => VDIR,
        libc::S_IFLNK => VLNK,
        libc::S_IFBLK => 3,
        libc::S_IFCHR => 4,
        libc::S_IFSOCK => 6,
        libc::S_IFIFO => 7,
        _ => 0,
    };
    Entry {
        name,
        err: 0,
        dev: st.st_dev as u64,
        objtype,
        mtime: st.st_mtime,
        mtime_nsec: st.st_mtime_nsec as u32,
        finder_flags: 0,
        flags: st.st_flags,
        ino: st.st_ino,
        added: 0,
        mntstatus: 0,
        nlink: st.st_nlink as u32,
        alloc: if objtype == VDIR { 0 } else { (st.st_blocks.max(0) as u64) * 512 },
        len: st.st_size.max(0) as u64,
        private_size: None,
        clone_id: 0,
        ext_flags: 0,
        clone_refcnt: 0,
        returned: [0; 5],
    }
}

/// 打开一个目录：`O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC`，`dirfd` 为 `AT_FDCWD` 时按完整路径。
fn open_dir_at(dirfd: c_int, path: &[u8]) -> Result<OwnedFd, i32> {
    let mut c = Vec::with_capacity(path.len() + 1);
    c.extend_from_slice(path);
    c.push(0);
    loop {
        let fd = unsafe {
            libc::openat(dirfd, c.as_ptr() as *const c_char, libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        };
        if fd >= 0 {
            return Ok(unsafe { OwnedFd::from_raw_fd(fd) });
        }
        let e = errno();
        if e != libc::EINTR {
            return Err(e);
        }
    }
}

#[inline]
fn round512(x: u64) -> u64 {
    x.div_ceil(512).saturating_mul(512)
}

#[inline]
fn secs32(t: i64) -> u32 {
    t.clamp(0, u32::MAX as i64) as u32
}

/// 路径长度的软上限：超过它就改用「锚点目录 fd + 相对路径」打开（PATH_MAX 是 1024）。
const PATH_SOFT: usize = 900;

/// 很深的路径用的锚点：某个祖先目录的 fd，子孙用相对它的路径 `openat`。
struct Anchor {
    fd: OwnedFd,
    /// 锚点目录的完整路径长度（相对路径从 `path[len + 1..]` 开始）。
    len: usize,
}

// =====================================================================================
// 只读一层
// =====================================================================================

/// 一个直接子项（[`list_children`] 的结果）。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Child {
    pub name: Vec<u8>,
    pub kind: u8,
    pub dev: u64,
    pub ino: u64,
    pub mtime: i64,
    pub added: i64,
    pub alloc: u64,
    pub len: u64,
    pub nlink: u32,
    pub st_flags: u32,
    pub ext_flags: u64,
    pub clone_id: u64,
    pub package: bool,
}

/// 只读一个目录的第一层（不进入子目录）。kind 用 [`crate::index::node`] 的取值：目录 0、文件 1、符号链接 8、
/// 包 7、云端占位目录 5、挂载点 4、其他 2。调用线程上临时关掉 dataless 物化。
pub fn list_children(dir: &Path) -> std::io::Result<Vec<Child>> {
    let fd = open_dir_at(libc::AT_FDCWD, dir.as_os_str().as_bytes()).map_err(std::io::Error::from_raw_os_error)?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    unsafe { libc::fstat(fd.as_raw_fd(), &mut st) };
    let dev = st.st_dev as u64;
    let prev = unsafe { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) };
    unsafe { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) };
    let mut out = Vec::new();
    let never = AtomicBool::new(false);
    let r = list_dir(fd.as_raw_fd(), WALK_ATTRS, false, &never, &mut |e| {
        if e.err != 0 && e.objtype == 0 {
            return;
        }
        let kind = match e.objtype {
            VDIR if e.dev != dev || e.mntstatus & (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0 => KIND_MOUNT,
            VDIR if e.flags & SF_DATALESS != 0 => KIND_CLOUD,
            VDIR if kinds::is_package_dir(e.name, e.finder_flags) => KIND_PACKAGE,
            VDIR => KIND_DIR,
            VREG => KIND_FILE,
            VLNK => KIND_SYMLINK,
            _ => KIND_SMALL,
        };
        out.push(Child {
            name: e.name.to_vec(),
            kind,
            dev: e.dev,
            ino: e.ino,
            mtime: e.mtime,
            added: e.added,
            alloc: round512(e.alloc),
            len: e.len,
            nlink: e.nlink,
            st_flags: e.flags,
            ext_flags: e.ext_flags,
            clone_id: e.clone_id,
            package: kind == KIND_PACKAGE,
        });
    });
    if prev >= 0 {
        unsafe { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, prev) };
    }
    match r.error {
        Some(e) if out.is_empty() => Err(std::io::Error::from_raw_os_error(e)),
        _ => Ok(out),
    }
}

// =====================================================================================
// firmlink
// =====================================================================================

/// 整个磁盘模式的根。
pub const DATA_ROOT: &str = "/System/Volumes/Data";

/// `/usr/share/firmlinks` 的表：(系统卷上的路径, 数据卷里的相对路径)。读不到时用内置的常见几项。
pub fn firmlinks() -> &'static [(Vec<u8>, Vec<u8>)] {
    static T: OnceLock<Vec<(Vec<u8>, Vec<u8>)>> = OnceLock::new();
    T.get_or_init(|| {
        let text = std::fs::read("/usr/share/firmlinks").unwrap_or_else(|_| {
            b"/Applications\tApplications\n/Library\tLibrary\n/Users\tUsers\n/Volumes\tVolumes\n/opt\topt\n/private\tprivate\n/usr/local\tusr/local\n".to_vec()
        });
        parse_firmlinks(&text)
    })
}

/// 解析 firmlinks 表（每行「系统路径<TAB>数据卷相对路径」）。纯函数，测试用。
pub fn parse_firmlinks(text: &[u8]) -> Vec<(Vec<u8>, Vec<u8>)> {
    let mut v: Vec<(Vec<u8>, Vec<u8>)> = text
        .split(|&b| b == b'\n')
        .filter_map(|line| {
            let mut it = line.splitn(2, |&b| b == b'\t');
            let sys = it.next()?.trim_ascii();
            let rel = it.next()?.trim_ascii();
            (sys.starts_with(b"/") && !rel.is_empty() && !rel.starts_with(b"/")).then(|| (sys.to_vec(), rel.to_vec()))
        })
        .collect();
    // 长的优先，保证最长前缀匹配。
    v.sort_by(|a, b| b.1.len().cmp(&a.1.len()));
    v
}

fn strip_component_prefix<'a>(p: &'a [u8], prefix: &[u8]) -> Option<&'a [u8]> {
    let rest = p.strip_prefix(prefix)?;
    (rest.is_empty() || rest[0] == b'/').then_some(rest)
}

/// 数据卷上的路径（`/System/Volumes/Data/Users/x`）→ 用户看到的路径（`/Users/x`）。不在任何 firmlink 下的原样返回。
pub fn to_system_path(table: &[(Vec<u8>, Vec<u8>)], walk_path: &[u8]) -> Vec<u8> {
    let Some(rel) = strip_component_prefix(walk_path, DATA_ROOT.as_bytes()) else { return walk_path.to_vec() };
    let rel = rel.strip_prefix(b"/").unwrap_or(rel);
    for (sys, frel) in table {
        if let Some(rest) = strip_component_prefix(rel, frel) {
            let mut out = sys.clone();
            out.extend_from_slice(rest);
            return out;
        }
    }
    walk_path.to_vec()
}

/// 反过来：`/Users/x` → `/System/Volumes/Data/Users/x`。
pub fn to_data_path(table: &[(Vec<u8>, Vec<u8>)], sys_path: &[u8]) -> Vec<u8> {
    let mut best: Option<(&[u8], &[u8])> = None;
    for (sys, frel) in table {
        if strip_component_prefix(sys_path, sys).is_some() && best.is_none_or(|(s, _)| s.len() < sys.len()) {
            best = Some((sys, frel));
        }
    }
    match best {
        Some((sys, frel)) => {
            let rest = &sys_path[sys.len()..];
            let mut out = DATA_ROOT.as_bytes().to_vec();
            out.push(b'/');
            out.extend_from_slice(frel);
            out.extend_from_slice(rest);
            out
        }
        None => sys_path.to_vec(),
    }
}

// =====================================================================================
// 建树
// =====================================================================================

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    #[default]
    Home,
    Disk,
    Folder,
}

#[derive(Clone, Debug)]
pub struct BuildOptions {
    pub root: PathBuf,
    pub home: PathBuf,
    pub mode: Mode,
    /// 小于它的文件并进所在目录的「小文件汇总」节点。
    pub keep_file_min: u64,
    /// 整棵子树小于它的文件夹在扫完时并进父目录的汇总节点（根和第一层永远保留）。
    pub keep_dir_min: u64,
    /// 节点数上限：到了以后剩下的一律进汇总，并打 TRUNCATED_HERE。
    pub max_nodes: u64,
    pub locked_roots: Vec<PathBuf>,
    pub skip_cloud: bool,
    pub threads: Option<usize>,
    /// 进度事件里每个一级文件夹带几个最大的二级文件夹（让第二圈也能边扫边长）。
    pub live_kids: usize,
    pub progress_interval: Duration,
    /// 测试用：强制走 readdir 退路。
    pub force_readdir: bool,
}

impl BuildOptions {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        let root = root.into();
        BuildOptions {
            home: crate::util::home_dir(),
            root,
            mode: Mode::Folder,
            keep_file_min: 1 << 20,
            keep_dir_min: 1 << 20,
            max_nodes: 3_000_000,
            locked_roots: Vec::new(),
            skip_cloud: false,
            threads: None,
            live_kids: 8,
            progress_interval: Duration::from_millis(33),
            force_readdir: false,
        }
    }
}

/// 遍历得到的树（还没编号）。目录的 bytes 是扫描时的合计，收尾时会按叶子重新累加。
/// 子节点列表。释放时逐层摊平，很深的树也不会递归爆栈。
#[derive(Default, Debug)]
pub struct Kids(pub Vec<RawNode>);

impl std::ops::Deref for Kids {
    type Target = Vec<RawNode>;
    fn deref(&self) -> &Vec<RawNode> {
        &self.0
    }
}

impl std::ops::DerefMut for Kids {
    fn deref_mut(&mut self) -> &mut Vec<RawNode> {
        &mut self.0
    }
}

impl Kids {
    pub fn take_vec(&mut self) -> Vec<RawNode> {
        std::mem::take(&mut self.0)
    }
}

impl Drop for Kids {
    fn drop(&mut self) {
        let mut stack = std::mem::take(&mut self.0);
        while let Some(mut n) = stack.pop() {
            stack.append(&mut n.children.0);
        }
    }
}

#[derive(Default, Debug)]
pub struct RawNode {
    pub name: Box<[u8]>,
    pub children: Kids,
    pub bytes: u64,
    pub files: u64,
    pub ino: u64,
    pub len: u64,
    pub clone_id: u64,
    /// 这棵子树里的节点数（含自己）。
    pub node_count: u64,
    pub mtime: u32,
    pub added: u32,
    pub st_flags: u32,
    pub ext_flags: u32,
    /// kind 2：并进来的文件夹个数。
    pub folded: u32,
    pub flags: u16,
    pub kind: u8,
    pub type_class: u8,
    pub dom_type: u8,
    /// 子树里有必须保留的特殊叶子（无权限、挂载点、云端占位、需要授权）。
    pub special_inside: bool,
}

impl RawNode {
    pub fn is_special(&self) -> bool {
        matches!(self.kind, KIND_DENIED | KIND_MOUNT | KIND_CLOUD | KIND_LOCKED)
    }

    fn leaf(name: &[u8], kind: u8, flags: u16, ino: u64, mtime: u32) -> RawNode {
        RawNode { name: name.into(), kind, flags, ino, mtime, node_count: 1, ..Default::default() }
    }

    /// 并进汇总时按哪种类型计。
    pub fn effective_class(&self) -> u8 {
        if self.type_class != 0 {
            self.type_class
        } else if matches!(self.kind, KIND_DIR | KIND_PACKAGE | KIND_SMALL) {
            self.dom_type
        } else {
            0
        }
    }
}

/// 遍历的计数。
#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct WalkStats {
    pub files: u64,
    pub dirs: u64,
    pub symlinks: u64,
    pub others: u64,
    /// 按已分配块计，硬链接只算一次（先见到的算）。
    pub bytes: u64,
    pub logical: u64,
    pub entries: u64,
    /// 读不了的目录数（EACCES/EPERM）。
    pub denied: u64,
    pub dataless_files: u64,
    pub dataless_dirs: u64,
    pub dataless_logical: u64,
    pub mounts: u64,
    pub firmlinks: u64,
    pub errors: u64,
    pub purgeable_files: u64,
    pub purgeable_bytes: u64,
    pub folded_dirs: u64,
    pub truncated: bool,
    /// 遇到的「需要授权」根（真实路径）。
    pub locked: Vec<String>,
    pub volume_total: u64,
    pub volume_free: u64,
    pub elapsed_ms: u64,
}

pub struct RawTree {
    pub root: RawNode,
    pub stats: WalkStats,
    pub cancelled: bool,
    pub dev: u64,
    /// 遍历时用的根路径（canonical；整个磁盘模式下是 /System/Volumes/Data）。
    pub root_path: Vec<u8>,
    pub home: Vec<u8>,
    pub mode: Mode,
    pub keep_file_min: u64,
    pub keep_dir_min: u64,
}

const SP_LOCKED: u8 = 1;
const SP_CLOUD_ROOT: u8 = 2;
const SP_TRASH: u8 = 4;
const SP_SMART: u8 = 8;
/// 从不进入，也不去碰里面的挂载点：连着设备或网络盘时，光是列出来就可能卡住。
const SP_SKIP: u8 = 16;

/// 家目录里从不进入的文件夹：Xcode 把 iPhone 的文件系统挂在 `CoreDevice/DeviceFS`，进去会卡死。
const NEVER_ENTER: &str = "Library/Developer/CoreDevice";

/// 实时进度：每个一级、二级文件夹一个。
struct Live {
    name: Box<[u8]>,
    kind: u8,
    bytes: AtomicU64,
    files: AtomicU64,
    done: AtomicBool,
    kids: Mutex<Vec<Arc<Live>>>,
}

impl Live {
    fn new(name: &[u8], kind: u8, done: bool) -> Live {
        Live {
            name: name.into(),
            kind,
            bytes: AtomicU64::new(0),
            files: AtomicU64::new(0),
            done: AtomicBool::new(done),
            kids: Mutex::new(Vec::new()),
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// 64 分片的 inode 集合：小的多链接文件按「先见到的算」。
struct LinkSet {
    shards: Vec<Mutex<HashSet<(u64, u64)>>>,
}

impl LinkSet {
    fn new() -> Self {
        LinkSet { shards: (0..64).map(|_| Mutex::new(HashSet::new())).collect() }
    }
    /// 第一次见到 (dev, ino) 时返回 true。
    fn first(&self, dev: u64, ino: u64) -> bool {
        let h = (ino ^ (ino >> 7) ^ dev.rotate_left(17)) as usize;
        lock(&self.shards[h % self.shards.len()]).insert((dev, ino))
    }
}

/// 扫描中的目录：子任务计数归零时收尾。
struct TmpDir {
    parent: Option<Arc<TmpDir>>,
    name: Box<[u8]>,
    ino: u64,
    mtime: u32,
    depth: u32,
    type_class: u8,
    kind: u8,
    flags: u16,
    live: Option<Arc<Live>>,
    pending: AtomicUsize,
    acc: Mutex<Acc>,
}

#[derive(Default)]
struct Acc {
    kind_override: Option<u8>,
    flags: u16,
    bytes: u64,
    files: u64,
    mtime: u32,
    kids: Vec<RawNode>,
    bucket_bytes: u64,
    bucket_files: u64,
    folded: u32,
    hist: [u64; kinds::TYPE_CLASSES],
    special: bool,
    /// 小文件里有硬链接：汇总节点带 MULTI_LINK，删掉它时大小不一定都腾得出来。
    linked: bool,
}

struct Task {
    dir: Arc<TmpDir>,
    path: Vec<u8>,
    anchor: Option<Arc<Anchor>>,
    watch: bool,
    live1: Option<Arc<Live>>,
    live2: Option<Arc<Live>>,
}

struct Shared<'a> {
    o: &'a BuildOptions,
    cancel: &'a AtomicBool,
    emit: &'a (dyn Fn(Value) + Sync),
    root_dev: u64,
    attrs: AttrSet,
    files: AtomicU64,
    dirs: AtomicU64,
    bytes: AtomicU64,
    logical: AtomicU64,
    entries: AtomicU64,
    denied: AtomicU64,
    symlinks: AtomicU64,
    others: AtomicU64,
    dataless_files: AtomicU64,
    dataless_dirs: AtomicU64,
    dataless_logical: AtomicU64,
    mounts: AtomicU64,
    firmlinks: AtomicU64,
    errors: AtomicU64,
    purgeable_files: AtomicU64,
    purgeable_bytes: AtomicU64,
    folded_dirs: AtomicU64,
    nodes: AtomicU64,
    truncated: AtomicBool,
    current: Mutex<Vec<u8>>,
    links: LinkSet,
    special: HashMap<Vec<u8>, u8>,
    watch: HashSet<Vec<u8>>,
    top: Mutex<Vec<Arc<Live>>>,
    root_loose: Live,
    root_out: Mutex<Option<RawNode>>,
    locked_hit: Mutex<Vec<Vec<u8>>>,
    firm: &'static [(Vec<u8>, Vec<u8>)],
}

/// 再深就不进去了（打 TOO_DEEP）。所有处理都是迭代的，这个上限只是防病态目录。
const MAX_DEPTH: u32 = 16_384;

fn canonical_bytes(p: &Path) -> Vec<u8> {
    p.canonicalize().unwrap_or_else(|_| p.to_path_buf()).as_os_str().as_bytes().to_vec()
}

/// 遍历 `opts.root`，建出一棵没有编号的树。`emit` 收到 `index_progress`（约 30 Hz）和 `index_top_done` 事件。
/// 取消时尽快返回，`cancelled` 为真，没扫完的目录带 TRUNCATED_HERE。
pub fn build(opts: &BuildOptions, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Result<RawTree, String> {
    let t0 = Instant::now();
    if !opts.root.is_absolute() {
        return Err(format!("root 必须是绝对路径：{}", opts.root.display()));
    }
    let lmd = std::fs::symlink_metadata(&opts.root).map_err(|e| format!("读不到 root：{e}"))?;
    if lmd.file_type().is_symlink() {
        return Err(format!("root 不能是符号链接：{}", opts.root.display()));
    }
    if !lmd.is_dir() {
        return Err(format!("root 不是文件夹：{}", opts.root.display()));
    }
    crate::util::raise_fd_limit();
    let firm = firmlinks();
    let root_path = canonical_bytes(&opts.root);
    let home_c = canonical_bytes(&opts.home);
    let to_walk = |p: &[u8]| if opts.mode == Mode::Disk { to_data_path(firm, p) } else { p.to_vec() };
    let home_ws = to_walk(&home_c);

    // 需要特别处理的路径（遍历空间里的写法）和它们的所有祖先。
    let mut special: HashMap<Vec<u8>, u8> = HashMap::new();
    let mut add = |p: Vec<u8>, bit: u8| *special.entry(p).or_insert(0) |= bit;
    for lr in &opts.locked_roots {
        if lr.is_absolute() {
            add(to_walk(&canonical_bytes(lr)), SP_LOCKED);
        }
    }
    let joined = |rel: &str| {
        let mut p = home_ws.clone();
        p.push(b'/');
        p.extend_from_slice(rel.as_bytes());
        p
    };
    add(joined("Library/Mobile Documents"), SP_CLOUD_ROOT);
    add(joined("Library/CloudStorage"), SP_CLOUD_ROOT);
    add(joined(".Trash"), SP_TRASH);
    add(joined(NEVER_ENTER), SP_SKIP);
    if opts.mode == Mode::Disk {
        // 其他卷的挂载点都在这里；整个磁盘模式只看数据卷自己。
        add(format!("{DATA_ROOT}/Volumes").into_bytes(), SP_SKIP);
    }
    for r in crate::rules::rules(Path::new(std::ffi::OsStr::from_bytes(&home_c))) {
        add(to_walk(r.root.as_os_str().as_bytes()), SP_SMART);
    }
    let mut watch: HashSet<Vec<u8>> = HashSet::new();
    for p in special.keys() {
        let mut q = p.as_slice();
        while let Some(i) = q.iter().rposition(|&b| b == b'/') {
            q = &q[..i];
            if q.is_empty() {
                watch.insert(b"/".to_vec());
                break;
            }
            if !watch.insert(q.to_vec()) {
                break;
            }
        }
    }

    let root_fd = open_dir_at(libc::AT_FDCWD, &root_path).map_err(|e| format!("打不开 root：{}", std::io::Error::from_raw_os_error(e)))?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    unsafe { libc::fstat(root_fd.as_raw_fd(), &mut st) };
    let root_dev = st.st_dev as u64;
    drop(root_fd);
    let (volume_total, volume_free) = statfs_bytes(&root_path);

    let sh = Shared {
        o: opts,
        cancel,
        emit,
        root_dev,
        attrs: WALK_ATTRS,
        files: AtomicU64::new(0),
        dirs: AtomicU64::new(0),
        bytes: AtomicU64::new(0),
        logical: AtomicU64::new(0),
        entries: AtomicU64::new(0),
        denied: AtomicU64::new(0),
        symlinks: AtomicU64::new(0),
        others: AtomicU64::new(0),
        dataless_files: AtomicU64::new(0),
        dataless_dirs: AtomicU64::new(0),
        dataless_logical: AtomicU64::new(0),
        mounts: AtomicU64::new(0),
        firmlinks: AtomicU64::new(0),
        errors: AtomicU64::new(0),
        purgeable_files: AtomicU64::new(0),
        purgeable_bytes: AtomicU64::new(0),
        folded_dirs: AtomicU64::new(0),
        nodes: AtomicU64::new(0),
        truncated: AtomicBool::new(false),
        current: Mutex::new(Vec::new()),
        links: LinkSet::new(),
        watch,
        special,
        top: Mutex::new(Vec::new()),
        root_loose: Live::new(b"", KIND_SMALL, false),
        root_out: Mutex::new(None),
        locked_hit: Mutex::new(Vec::new()),
        firm,
    };

    let root_special = sh.special.get(&root_path).copied().unwrap_or(0);
    let mut root_flags = 0u16;
    if root_special & SP_TRASH != 0 {
        root_flags |= F_IN_TRASH | F_SMART_ROOT;
    }
    if root_special & SP_SMART != 0 {
        root_flags |= F_SMART_ROOT;
    }
    if root_special & SP_CLOUD_ROOT != 0 {
        root_flags |= F_CLOUD;
    }
    let root_name = if opts.mode == Mode::Disk { to_system_path(firm, &root_path) } else { root_path.clone() };
    let root_dir = Arc::new(TmpDir {
        parent: None,
        name: root_name.into(),
        ino: st.st_ino,
        mtime: secs32(st.st_mtime),
        depth: 0,
        type_class: kinds::type_class(file_name(&root_path), true),
        kind: if kinds::is_package_dir(file_name(&root_path), 0) { KIND_PACKAGE } else { KIND_DIR },
        flags: root_flags,
        live: None,
        pending: AtomicUsize::new(1),
        acc: Mutex::new(Acc::default()),
    });
    let task = Task {
        dir: root_dir,
        watch: sh.watch.contains(&root_path),
        path: root_path.clone(),
        anchor: None,
        live1: None,
        live2: None,
    };

    let finished = AtomicBool::new(false);
    let pool = pool_for(opts.threads);
    std::thread::scope(|ts| {
        ts.spawn(|| ticker(&sh, &finished, t0, volume_total, volume_free));
        let _done = SetOnDrop(&finished);
        pool.get().scope(|s| run_task(task, s, &sh));
    });

    let cancelled = cancel.load(Relaxed);
    let root = lock(&sh.root_out).take().ok_or("遍历没有产生根节点")?;
    let mut stats = WalkStats {
        files: sh.files.load(Relaxed),
        dirs: sh.dirs.load(Relaxed),
        symlinks: sh.symlinks.load(Relaxed),
        others: sh.others.load(Relaxed),
        bytes: sh.bytes.load(Relaxed),
        logical: sh.logical.load(Relaxed),
        entries: sh.entries.load(Relaxed),
        denied: sh.denied.load(Relaxed),
        dataless_files: sh.dataless_files.load(Relaxed),
        dataless_dirs: sh.dataless_dirs.load(Relaxed),
        dataless_logical: sh.dataless_logical.load(Relaxed),
        mounts: sh.mounts.load(Relaxed),
        firmlinks: sh.firmlinks.load(Relaxed),
        errors: sh.errors.load(Relaxed),
        purgeable_files: sh.purgeable_files.load(Relaxed),
        purgeable_bytes: sh.purgeable_bytes.load(Relaxed),
        folded_dirs: sh.folded_dirs.load(Relaxed),
        truncated: sh.truncated.load(Relaxed),
        locked: Vec::new(),
        volume_total,
        volume_free,
        elapsed_ms: t0.elapsed().as_millis() as u64,
    };
    let mut locked = std::mem::take(&mut *lock(&sh.locked_hit));
    locked.sort();
    stats.locked = locked
        .iter()
        .map(|p| {
            let p = if opts.mode == Mode::Disk { to_system_path(firm, p) } else { p.clone() };
            String::from_utf8_lossy(&p).into_owned()
        })
        .collect();
    Ok(RawTree {
        root,
        stats,
        cancelled,
        dev: root_dev,
        root_path,
        home: home_c,
        mode: opts.mode,
        keep_file_min: opts.keep_file_min,
        keep_dir_min: opts.keep_dir_min,
    })
}

fn file_name(p: &[u8]) -> &[u8] {
    match p.iter().rposition(|&b| b == b'/') {
        Some(i) => &p[i + 1..],
        None => p,
    }
}

/// statfs：(总字节, 可用字节)。
pub fn statfs_bytes(path: &[u8]) -> (u64, u64) {
    let mut c = path.to_vec();
    c.push(0);
    let mut s: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(c.as_ptr() as *const c_char, &mut s) } != 0 {
        return (0, 0);
    }
    let bs = s.f_bsize as u64;
    (s.f_blocks.saturating_mul(bs), s.f_bavail.saturating_mul(bs))
}

fn run_task<'s>(t: Task, s: &rayon::Scope<'s>, sh: &'s Shared<'s>) {
    let o = sh.o;
    let dir = t.dir.clone();
    if sh.cancel.load(Relaxed) {
        lock(&dir.acc).flags |= F_TRUNCATED_HERE;
        finish(dir, sh);
        return;
    }
    if dir.depth > MAX_DEPTH {
        lock(&dir.acc).flags |= F_TOO_DEEP;
        finish(dir, sh);
        return;
    }
    if let Ok(mut cur) = sh.current.try_lock() {
        cur.clear();
        cur.extend_from_slice(&t.path);
    }
    let opened = match &t.anchor {
        Some(a) => open_dir_at(a.fd.as_raw_fd(), &t.path[a.len + 1..]),
        None => open_dir_at(libc::AT_FDCWD, &t.path),
    };
    let fd = match opened {
        Ok(fd) => fd,
        Err(e) => {
            let mut acc = lock(&dir.acc);
            match e {
                libc::EACCES | libc::EPERM => {
                    acc.kind_override = Some(KIND_DENIED);
                    sh.denied.fetch_add(1, Relaxed);
                }
                libc::EDEADLK => {
                    acc.kind_override = Some(KIND_CLOUD);
                    acc.flags |= F_DATALESS;
                    sh.dataless_dirs.fetch_add(1, Relaxed);
                }
                // 扫描期间被删掉了：当作空目录。
                libc::ENOENT | libc::ENOTDIR => {}
                _ => {
                    acc.kind_override = Some(KIND_DENIED);
                    sh.errors.fetch_add(1, Relaxed);
                }
            }
            drop(acc);
            finish(dir, sh);
            return;
        }
    };

    struct Sub {
        name: Box<[u8]>,
        ino: u64,
        mtime: u32,
        flags: u16,
        kind: u8,
        tc: u8,
    }
    let inherit = (dir.flags & INHERITED) | if dir.kind == KIND_PACKAGE { F_INSIDE_PACKAGE } else { 0 };
    let mut subs: Vec<Sub> = Vec::new();
    let mut kids: Vec<RawNode> = Vec::new();
    let mut special = false;
    let mut linked = false;
    let (mut n_files, mut n_entries, mut tree_bytes, mut live_bytes, mut logical) = (0u64, 0u64, 0u64, 0u64, 0u64);
    let (mut bucket_bytes, mut bucket_files) = (0u64, 0u64);
    let mut hist = [0u64; kinds::TYPE_CLASSES];
    let mut mtime = dir.mtime;
    let mut truncated_here = false;
    let mut new_nodes = 0u64;
    let mut child_path: Vec<u8> = Vec::new();
    let res = list_dir(fd.as_raw_fd(), sh.attrs, o.force_readdir, sh.cancel, &mut |e| {
        n_entries += 1;
        if e.err != 0 && e.objtype == 0 {
            sh.errors.fetch_add(1, Relaxed);
            return;
        }
        let name = e.name;
        let lossy = || if std::str::from_utf8(name).is_err() { F_LOSSY_NAME } else { 0 };
        let em = secs32(e.mtime);
        match e.objtype {
            VDIR => {
                if e.dev != sh.root_dev || e.mntstatus & (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0 {
                    sh.mounts.fetch_add(1, Relaxed);
                    kids.push(RawNode::leaf(name, KIND_MOUNT, inherit | lossy(), e.ino, em));
                    new_nodes += 1;
                    special = true;
                    return;
                }
                if e.flags & SF_FIRMLINK != 0 {
                    sh.firmlinks.fetch_add(1, Relaxed);
                    return;
                }
                let mut sp = 0u8;
                if t.watch {
                    child_path.clear();
                    child_path.extend_from_slice(&t.path);
                    child_path.push(b'/');
                    child_path.extend_from_slice(name);
                    sp = sh.special.get(&child_path).copied().unwrap_or(0);
                    if sp & SP_SKIP != 0 {
                        sh.mounts.fetch_add(1, Relaxed);
                        kids.push(RawNode::leaf(name, KIND_MOUNT, inherit | lossy(), e.ino, em));
                        new_nodes += 1;
                        special = true;
                        return;
                    }
                    if sp & SP_LOCKED != 0 {
                        lock(&sh.locked_hit).push(child_path.clone());
                        kids.push(RawNode::leaf(name, KIND_LOCKED, inherit | lossy(), e.ino, em));
                        new_nodes += 1;
                        special = true;
                        return;
                    }
                    if sp & SP_CLOUD_ROOT != 0 && o.skip_cloud {
                        kids.push(RawNode::leaf(name, KIND_CLOUD, inherit | lossy() | F_CLOUD, e.ino, em));
                        new_nodes += 1;
                        special = true;
                        return;
                    }
                }
                let mut flags = inherit | lossy();
                if sp & SP_CLOUD_ROOT != 0 {
                    flags |= F_CLOUD;
                }
                if sp & SP_TRASH != 0 {
                    flags |= F_IN_TRASH | F_SMART_ROOT;
                }
                if sp & SP_SMART != 0 {
                    flags |= F_SMART_ROOT;
                }
                if e.flags & SF_DATALESS != 0 {
                    sh.dataless_dirs.fetch_add(1, Relaxed);
                    kids.push(RawNode::leaf(name, KIND_CLOUD, flags | F_DATALESS, e.ino, em));
                    new_nodes += 1;
                    special = true;
                    return;
                }
                let pkg = kinds::is_package_dir(name, e.finder_flags);
                if pkg {
                    flags |= F_PACKAGE;
                    if kinds::is_managed_library(name) {
                        flags |= F_MANAGED_LIBRARY;
                    }
                }
                subs.push(Sub {
                    name: name.into(),
                    ino: e.ino,
                    mtime: em,
                    flags,
                    kind: if pkg { KIND_PACKAGE } else { KIND_DIR },
                    tc: kinds::type_class(name, true),
                });
            }
            VREG => {
                n_files += 1;
                logical += e.len;
                let alloc = round512(e.alloc);
                let dataless = e.flags & SF_DATALESS != 0;
                if dataless {
                    sh.dataless_files.fetch_add(1, Relaxed);
                    sh.dataless_logical.fetch_add(e.len, Relaxed);
                }
                if e.ext_flags & EF_IS_PURGEABLE != 0 {
                    sh.purgeable_files.fetch_add(1, Relaxed);
                    sh.purgeable_bytes.fetch_add(alloc, Relaxed);
                }
                let multi = e.nlink > 1;
                let counted = !multi || sh.links.first(e.dev, e.ino);
                let big = alloc >= o.keep_file_min || (dataless && e.len >= o.keep_file_min);
                if em > mtime {
                    mtime = em;
                }
                // 先占一个名额再建节点，几个线程同时扫也不会超过上限。
                let reserved = big && {
                    let ok = sh.nodes.fetch_add(1, Relaxed) < o.max_nodes;
                    if !ok {
                        sh.nodes.fetch_sub(1, Relaxed);
                    }
                    ok
                };
                if reserved {
                    let mut flags = inherit | lossy();
                    if multi {
                        flags |= F_MULTI_LINK;
                    }
                    if dataless {
                        flags |= F_DATALESS;
                    }
                    kids.push(RawNode {
                        name: name.into(),
                        bytes: alloc,
                        files: 1,
                        ino: e.ino,
                        len: e.len,
                        clone_id: e.clone_id,
                        node_count: 1,
                        mtime: em,
                        added: secs32(e.added),
                        st_flags: e.flags,
                        ext_flags: e.ext_flags as u32,
                        flags,
                        kind: KIND_FILE,
                        type_class: kinds::type_class(name, false),
                        ..Default::default()
                    });
                    tree_bytes += alloc;
                    if counted {
                        live_bytes += alloc;
                    }
                } else {
                    if big {
                        truncated_here = true;
                    }
                    let b = if counted { alloc } else { 0 };
                    linked |= multi;
                    bucket_bytes += b;
                    bucket_files += 1;
                    if b > 0 {
                        hist[kinds::type_class(name, false) as usize] += b;
                    }
                    tree_bytes += b;
                    live_bytes += b;
                }
            }
            VLNK => {
                sh.symlinks.fetch_add(1, Relaxed);
                let b = round512(e.alloc);
                bucket_bytes += b;
                tree_bytes += b;
                live_bytes += b;
            }
            _ => {
                if e.err != 0 {
                    sh.errors.fetch_add(1, Relaxed);
                    return;
                }
                sh.others.fetch_add(1, Relaxed);
                let b = round512(e.alloc);
                bucket_bytes += b;
                tree_bytes += b;
                live_bytes += b;
            }
        }
    });
    if res.parse_error || res.error.is_some() {
        sh.errors.fetch_add(1, Relaxed);
        truncated_here = true;
    }
    if res.cancelled {
        truncated_here = true;
    }
    let list_only = res.mode == ListMode::ListOnly;
    if list_only {
        sh.denied.fetch_add(1, Relaxed);
    }
    if truncated_here {
        sh.truncated.store(true, Relaxed);
    }

    // 本目录自己的东西先记进 acc，再派子任务（子任务完成时也要锁 acc）。
    sh.nodes.fetch_add(new_nodes, Relaxed);
    {
        let mut acc = lock(&dir.acc);
        if truncated_here {
            acc.flags |= F_TRUNCATED_HERE;
        }
        if list_only {
            acc.flags |= F_HAS_DENIED;
        }
        acc.bytes += tree_bytes;
        acc.files += n_files;
        acc.mtime = acc.mtime.max(mtime);
        acc.kids.append(&mut kids);
        acc.bucket_bytes += bucket_bytes;
        acc.bucket_files += bucket_files;
        for (a, b) in acc.hist.iter_mut().zip(hist.iter()) {
            *a += b;
        }
        acc.special |= special;
        acc.linked |= linked;
    }
    sh.files.fetch_add(n_files, Relaxed);
    sh.bytes.fetch_add(live_bytes, Relaxed);
    sh.logical.fetch_add(logical, Relaxed);
    sh.dirs.fetch_add(1, Relaxed);
    sh.entries.fetch_add(n_entries, Relaxed);
    for l in [&t.live1, &t.live2].into_iter().flatten() {
        l.bytes.fetch_add(live_bytes, Relaxed);
        l.files.fetch_add(n_files, Relaxed);
    }

    if dir.depth == 0 {
        // 根目录第一层的大文件和特殊叶子直接进实时第一圈；零碎的进 root_loose。
        sh.root_loose.bytes.fetch_add(bucket_bytes, Relaxed);
        sh.root_loose.files.fetch_add(bucket_files, Relaxed);
        let acc = lock(&dir.acc);
        let mut top = lock(&sh.top);
        for k in &acc.kids {
            let l = Live::new(&k.name, k.kind, true);
            l.bytes.store(k.bytes, Relaxed);
            l.files.store(k.files, Relaxed);
            top.push(Arc::new(l));
        }
    }

    let stop = sh.cancel.load(Relaxed) || res.cancelled;
    if !stop && !subs.is_empty() {
        dir.pending.fetch_add(subs.len(), AcqRel);
        let mut new_anchor: Option<Arc<Anchor>> = None;
        for sub in subs {
            let mut path = Vec::with_capacity(t.path.len() + 1 + sub.name.len());
            path.extend_from_slice(&t.path);
            path.push(b'/');
            path.extend_from_slice(&sub.name);
            let anchor = if path.len() < PATH_SOFT {
                None
            } else {
                match &t.anchor {
                    Some(a) if path.len() - a.len - 1 < PATH_SOFT => Some(a.clone()),
                    _ => {
                        if new_anchor.is_none() {
                            let dfd = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
                            if dfd >= 0 {
                                new_anchor = Some(Arc::new(Anchor { fd: unsafe { OwnedFd::from_raw_fd(dfd) }, len: t.path.len() }));
                            }
                        }
                        new_anchor.clone()
                    }
                }
            };
            let watch = t.watch && sh.watch.contains(&path);
            let (live1, live2, own_live) = match dir.depth {
                0 => {
                    let l = Arc::new(Live::new(&sub.name, sub.kind, false));
                    lock(&sh.top).push(l.clone());
                    (Some(l.clone()), None, Some(l))
                }
                1 => {
                    let l = Arc::new(Live::new(&sub.name, sub.kind, false));
                    if let Some(p) = &t.live1 {
                        lock(&p.kids).push(l.clone());
                    }
                    (t.live1.clone(), Some(l.clone()), Some(l))
                }
                _ => (t.live1.clone(), t.live2.clone(), None),
            };
            let child = Arc::new(TmpDir {
                parent: Some(dir.clone()),
                name: sub.name,
                ino: sub.ino,
                mtime: sub.mtime,
                depth: dir.depth + 1,
                type_class: sub.tc,
                kind: sub.kind,
                flags: sub.flags,
                live: own_live,
                pending: AtomicUsize::new(1),
                acc: Mutex::new(Acc::default()),
            });
            let task = Task { dir: child, path, anchor, watch, live1, live2 };
            s.spawn(move |s| run_task(task, s, sh));
        }
    } else if !subs.is_empty() {
        // 取消了：子目录不再进入，按「没扫完」的空目录记下，好让 keep_partial 时还能看到它们的名字。
        let mut acc = lock(&dir.acc);
        acc.flags |= F_TRUNCATED_HERE;
        for sub in subs {
            let mut n = RawNode::leaf(&sub.name, sub.kind, sub.flags | F_TRUNCATED_HERE, sub.ino, sub.mtime);
            n.type_class = sub.tc;
            acc.kids.push(n);
        }
    }
    drop(fd);
    finish(dir, sh);
}

/// 子任务计数减一；归零时收尾，并沿着父链往上走（迭代，不递归）。
fn finish(mut d: Arc<TmpDir>, sh: &Shared) {
    loop {
        if d.pending.fetch_sub(1, AcqRel) != 1 {
            return;
        }
        let acc = std::mem::take(&mut *lock(&d.acc));
        let node = complete(&d, acc, sh);
        if d.depth == 2 {
            if let Some(l) = &d.live {
                l.done.store(true, Relaxed);
            }
        }
        if d.depth == 1 {
            if let Some(l) = &d.live {
                l.done.store(true, Relaxed);
                (sh.emit)(json!({
                    "type": "index_top_done",
                    "name": String::from_utf8_lossy(&node.name),
                    "bytes": l.bytes.load(Relaxed),
                    "files": l.files.load(Relaxed),
                    "kind": kind_name(node.kind),
                }));
            }
        }
        match d.parent.clone() {
            None => {
                *lock(&sh.root_out) = Some(node);
                return;
            }
            Some(p) => {
                attach(&p, node, d.depth, sh);
                d = p;
            }
        }
    }
}

fn argmax(hist: &[u64; kinds::TYPE_CLASSES]) -> u8 {
    let mut best = 0usize;
    for (i, &v) in hist.iter().enumerate() {
        if v > hist[best] {
            best = i;
        }
    }
    best as u8
}

/// 目录扫完：把累加的东西变成一个 RawNode（含小文件汇总）。
fn complete(d: &TmpDir, mut acc: Acc, sh: &Shared) -> RawNode {
    let kind = acc.kind_override.unwrap_or(d.kind);
    let mut flags = d.flags | acc.flags;
    let mut hist = acc.hist;
    let mut special = acc.special || matches!(kind, KIND_DENIED | KIND_CLOUD);
    let mut node_count = 1u64;
    for k in &acc.kids {
        if k.kind == KIND_DENIED || k.flags & F_HAS_DENIED != 0 {
            flags |= F_HAS_DENIED;
        }
        // 多链接的大文件也必须留下：硬链接要在收尾时按最小 id 定归属，并进汇总就会重复计数。
        special |= k.special_inside || k.is_special() || (k.kind == KIND_FILE && k.flags & F_MULTI_LINK != 0);
        node_count += k.node_count;
        hist[k.effective_class() as usize] += k.bytes;
    }
    if acc.bucket_files > 0 || acc.bucket_bytes > 0 || acc.folded > 0 {
        acc.kids.push(RawNode {
            bytes: acc.bucket_bytes,
            files: acc.bucket_files,
            node_count: 1,
            folded: acc.folded,
            flags: (d.flags & INHERITED)
                | if d.kind == KIND_PACKAGE { F_INSIDE_PACKAGE } else { 0 }
                | if acc.linked { F_MULTI_LINK } else { 0 },
            kind: KIND_SMALL,
            dom_type: argmax(&acc.hist),
            mtime: acc.mtime,
            ..Default::default()
        });
        node_count += 1;
        sh.nodes.fetch_add(1, Relaxed);
    }
    sh.nodes.fetch_add(1, Relaxed);
    let dom = if d.type_class != 0 { d.type_class } else { argmax(&hist) };
    RawNode {
        name: d.name.clone(),
        children: Kids(std::mem::take(&mut acc.kids)),
        bytes: acc.bytes,
        files: acc.files,
        ino: d.ino,
        node_count,
        mtime: acc.mtime.max(d.mtime),
        flags,
        kind,
        type_class: d.type_class,
        dom_type: dom,
        special_inside: special,
        ..Default::default()
    }
}

/// 把扫完的子目录挂到父目录上：够大的（或者带特殊叶子的）留下，其余并进父目录的汇总。
fn attach(p: &TmpDir, node: RawNode, depth: u32, sh: &Shared) {
    let o = sh.o;
    let mut pa = lock(&p.acc);
    pa.bytes += node.bytes;
    pa.files += node.files;
    pa.mtime = pa.mtime.max(node.mtime);
    let must_keep = depth <= 1 || node.is_special() || node.special_inside;
    let keeps_special = node.special_inside || node.is_special();
    let over_cap = sh.nodes.load(Relaxed) > o.max_nodes;
    let keep = must_keep || (node.bytes >= o.keep_dir_min && !over_cap);
    if keep {
        pa.special |= keeps_special;
        pa.kids.push(node);
        return;
    }
    if over_cap && node.bytes >= o.keep_dir_min {
        pa.flags |= F_TRUNCATED_HERE;
        sh.truncated.store(true, Relaxed);
    }
    pa.bucket_bytes += node.bytes;
    pa.bucket_files += node.files;
    pa.folded += 1;
    pa.linked |= node.children.iter().any(|k| k.flags & F_MULTI_LINK != 0);
    let c = node.effective_class() as usize;
    pa.hist[c] += node.bytes;
    if node.flags & F_HAS_DENIED != 0 {
        pa.flags |= F_HAS_DENIED;
    }
    drop(pa);
    sh.nodes.fetch_sub(node.node_count, Relaxed);
    sh.folded_dirs.fetch_add(1, Relaxed);
    drop(node);
}

fn live_json(l: &Live, kids: usize, min_kid: u64) -> Value {
    let mut v = json!({
        "name": String::from_utf8_lossy(&l.name),
        "kind": kind_name(l.kind),
        "bytes": l.bytes.load(Relaxed),
        "files": l.files.load(Relaxed),
        "done": l.done.load(Relaxed),
    });
    if kids > 0 {
        let ks = lock(&l.kids).clone();
        let mut ks: Vec<(u64, Arc<Live>)> = ks.into_iter().map(|k| (k.bytes.load(Relaxed), k)).filter(|(b, _)| *b >= min_kid).collect();
        ks.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.name.cmp(&b.1.name)));
        ks.truncate(kids);
        if !ks.is_empty() {
            v["kids"] = Value::Array(
                ks.iter()
                    .map(|(b, k)| {
                        json!({
                            "name": String::from_utf8_lossy(&k.name),
                            "bytes": b,
                            "files": k.files.load(Relaxed),
                            "done": k.done.load(Relaxed),
                        })
                    })
                    .collect(),
            );
        }
    }
    v
}

fn progress_json(sh: &Shared, t0: Instant, volume_total: u64, volume_free: u64, stage: &str) -> Value {
    let bytes = sh.bytes.load(Relaxed);
    let tops = lock(&sh.top).clone();
    let mut items: Vec<(u64, Arc<Live>)> = tops.into_iter().map(|l| (l.bytes.load(Relaxed), l)).collect();
    items.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.name.cmp(&b.1.name)));
    let min_kid = bytes / 500;
    let mut top: Vec<Value> = Vec::new();
    const MAX_TOP: usize = 64;
    let loose_b = sh.root_loose.bytes.load(Relaxed);
    let room = if loose_b > 0 { MAX_TOP - 1 } else { MAX_TOP };
    if items.len() > room {
        let rest = items.split_off(room - 1);
        let rb: u64 = rest.iter().map(|r| r.0).sum();
        let rf: u64 = rest.iter().map(|r| r.1.files.load(Relaxed)).sum();
        let rd = rest.iter().all(|r| r.1.done.load(Relaxed));
        for (_, l) in &items {
            top.push(live_json(l, sh.o.live_kids, min_kid));
        }
        top.push(json!({"name": "", "kind": "rest", "bytes": rb, "files": rf, "done": rd, "rest": rest.len()}));
    } else {
        for (_, l) in &items {
            top.push(live_json(l, sh.o.live_kids, min_kid));
        }
    }
    if loose_b > 0 {
        top.push(json!({"name": "", "kind": "small", "bytes": loose_b, "files": sh.root_loose.files.load(Relaxed), "done": sh.root_loose.done.load(Relaxed)}));
    }
    let path = {
        let cur = lock(&sh.current).clone();
        let p = if sh.o.mode == Mode::Disk { to_system_path(sh.firm, &cur) } else { cur };
        String::from_utf8_lossy(&p).into_owned()
    };
    json!({
        "type": "index_progress",
        "stage": stage,
        "files": sh.files.load(Relaxed),
        "dirs": sh.dirs.load(Relaxed),
        "entries": sh.entries.load(Relaxed),
        "bytes": bytes,
        "denied": sh.denied.load(Relaxed),
        "nodes": sh.nodes.load(Relaxed),
        "path": path,
        "top": top,
        "elapsed_ms": t0.elapsed().as_millis() as u64,
        "volume_total": volume_total,
        "volume_free": volume_free,
        "volume_used": volume_total.saturating_sub(volume_free),
    })
}

fn ticker(sh: &Shared, finished: &AtomicBool, t0: Instant, vt: u64, vf: u64) {
    let step = Duration::from_millis(4);
    let mut next = Instant::now() + sh.o.progress_interval;
    loop {
        if finished.load(Acquire) {
            break;
        }
        let now = Instant::now();
        if now >= next {
            (sh.emit)(progress_json(sh, t0, vt, vf, "walk"));
            next = now + sh.o.progress_interval;
        }
        std::thread::sleep(step.min(next.saturating_duration_since(Instant::now())).max(Duration::from_millis(1)));
    }
    sh.root_loose.done.store(true, Relaxed);
    (sh.emit)(progress_json(sh, t0, vt, vf, "finalize"));
}

// =====================================================================================
// 测量（只算大小，不留树）
// =====================================================================================

/// 一个路径的测量结果。
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize)]
pub struct Measured {
    #[serde(serialize_with = "lossy_path")]
    pub path: PathBuf,
    /// 按已分配块计，硬链接（在这次调用的所有路径之间）只算一次。
    pub bytes: u64,
    pub files: u64,
    pub dirs: u64,
    /// 读不了的目录数。
    pub denied: u64,
    pub missing: bool,
    pub dataless: u64,
    /// 子树里最新的修改时间（unix 秒）。
    pub newest_mtime: i64,
    pub logical: u64,
    /// 给了 [`MeasureOptions::since`] 时：那之后改过的条目有几个（文件改了内容，文件夹里多了、少了东西）。
    pub touched: u64,
    /// 里面有照片图库这类资料库（自己就是的不算）：第一个找到的路径。它不能跟着外面的文件夹一起移走。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub library: Option<String>,
    /// 被取消时这个路径还没量完：上面的数只会偏小。
    pub partial: bool,
}

#[derive(Clone, Debug, Default)]
pub struct MeasureOptions {
    /// 同时估算「实际可释放」（考虑 APFS 克隆和硬链接）。
    pub reclaim: bool,
    pub threads: Option<usize>,
    /// 数一数这一刻（unix 纳秒）之后改过的条目，见 [`Measured::touched`]。确认表单打开着的时候东西有没有变，靠它看。
    pub since: Option<i64>,
    /// 估算「实际可释放」时，这些东西已经在废纸篓里了，会一起被清倒：和它们共用的数据也算腾得出来，
    /// 但它们自己那一份不算进来。只在选中的东西确实和别处共用时才去量它们。
    pub trashed: Vec<PathBuf>,
}

/// 「实际可释放」的估算：把这些路径全部移走、清倒废纸篓之后，至少能腾出多少。
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize)]
pub struct Reclaim {
    /// 至少能腾出的字节数。
    pub freed_at_least: u64,
    /// 已分配合计（同一个 inode 只算一次）。
    pub allocated: u64,
    /// 和选中范围以外的文件共用（克隆或其他硬链接），移走也腾不出来的部分。
    pub shared: u64,
    /// 有文件读不到 PRIVATESIZE（非 APFS），按已分配大小估算。
    pub estimated: bool,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct MeasureReport {
    pub items: Vec<Measured>,
    pub bytes: u64,
    pub files: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reclaim: Option<Reclaim>,
    pub elapsed_ms: u64,
    pub cancelled: bool,
}

/// 测量进度（给 `measure_progress` 事件）。
#[derive(Clone, Copy, Debug, Default)]
pub struct MeasureProgress {
    pub done: usize,
    pub total: usize,
    pub files: u64,
    pub bytes: u64,
}

fn lossy_path<S: serde::Serializer>(p: &Path, s: S) -> Result<S::Ok, S::Error> {
    s.serialize_str(&p.to_string_lossy())
}

struct RootAcc {
    bytes: AtomicU64,
    files: AtomicU64,
    dirs: AtomicU64,
    denied: AtomicU64,
    dataless: AtomicU64,
    logical: AtomicU64,
    newest: AtomicU64,
    touched: AtomicU64,
    library: std::sync::OnceLock<Vec<u8>>,
    pending: AtomicUsize,
    missing: AtomicBool,
    /// 停下时它还没量完。
    cut: AtomicBool,
    /// 和前面某个路径相同，或者就在另一个路径里面：自己的大小照算，但不再计入合计和「实际可释放」。
    nested: bool,
}

/// reclaim 模式下需要成组判断的文件（多链接或可能共享块）。
#[derive(Clone, Copy)]
struct ShareRec {
    dev: u64,
    ino: u64,
    nlink: u32,
    clone_id: u64,
    refcnt: u32,
    alloc: u64,
    private: u64,
    has_private: bool,
    may_share: bool,
    shares_all: bool,
}

struct MShared<'a> {
    attrs: AttrSet,
    cancel: &'a AtomicBool,
    roots: Vec<RootAcc>,
    links: LinkSet,
    done: AtomicUsize,
    files: AtomicU64,
    bytes: AtomicU64,
    on_done: &'a (dyn Fn(usize, &Measured) + Sync),
    paths: &'a [PathBuf],
    reclaim: bool,
    /// 修改时间落在这中间（unix 纳秒，不含左端）的算「之后改过」。比现在还晚很多的是时间本来就不对的文件，不算。
    window: Option<(i64, i64)>,
    plain_freed: AtomicU64,
    plain_alloc: AtomicU64,
    estimated: AtomicBool,
    share: Mutex<Vec<ShareRec>>,
}

impl<'a> MShared<'a> {
    fn new(paths: &'a [PathBuf], opts: &MeasureOptions, cancel: &'a AtomicBool, on_done: &'a (dyn Fn(usize, &Measured) + Sync)) -> Self {
        let nested = nested_paths(paths);
        MShared {
            attrs: if opts.reclaim { RECLAIM_ATTRS } else { WALK_ATTRS },
            cancel,
            roots: nested
                .into_iter()
                .map(|nested| RootAcc {
                    nested,
                    bytes: AtomicU64::new(0),
                    files: AtomicU64::new(0),
                    dirs: AtomicU64::new(0),
                    denied: AtomicU64::new(0),
                    dataless: AtomicU64::new(0),
                    logical: AtomicU64::new(0),
                    newest: AtomicU64::new(0),
                    touched: AtomicU64::new(0),
                    library: Default::default(),
                    pending: AtomicUsize::new(1),
                    missing: AtomicBool::new(false),
                    cut: AtomicBool::new(false),
                })
                .collect(),
            links: LinkSet::new(),
            done: AtomicUsize::new(0),
            files: AtomicU64::new(0),
            bytes: AtomicU64::new(0),
            on_done,
            paths,
            reclaim: opts.reclaim,
            window: opts.since.map(|t| (t, now_ns().saturating_add(60_000_000_000))),
            plain_freed: AtomicU64::new(0),
            plain_alloc: AtomicU64::new(0),
            estimated: AtomicBool::new(false),
            share: Mutex::new(Vec::new()),
        }
    }
}

struct MTask {
    root: usize,
    dev: u64,
    path: Vec<u8>,
    anchor: Option<Arc<Anchor>>,
}

/// 测量一组路径（文件或文件夹），每个路径算完就调用一次 `on_done(下标, 结果)`（可能来自任意线程）。
/// 不跟随符号链接，不跨设备，不进挂载点和云端占位目录。
pub fn measure(paths: &[PathBuf], cancel: &AtomicBool, on_done: &(dyn Fn(usize, &Measured) + Sync)) -> Vec<Measured> {
    measure_with(paths, &MeasureOptions::default(), cancel, on_done, None).items
}

/// [`measure`] 的完整版：可以估算「实际可释放」，并按约 15 Hz 回报进度。
pub fn measure_with(
    paths: &[PathBuf],
    opts: &MeasureOptions,
    cancel: &AtomicBool,
    on_done: &(dyn Fn(usize, &Measured) + Sync),
    progress: Option<&(dyn Fn(MeasureProgress) + Sync)>,
) -> MeasureReport {
    let t0 = Instant::now();
    crate::util::raise_fd_limit();
    let sh = MShared::new(paths, opts, cancel, on_done);
    let finished = AtomicBool::new(false);
    let pool = pool_for(opts.threads);
    std::thread::scope(|ts| {
        if let Some(cb) = progress {
            let sh = &sh;
            let finished = &finished;
            ts.spawn(move || {
                let total = sh.paths.len();
                while !finished.load(Acquire) {
                    std::thread::sleep(Duration::from_millis(66));
                    cb(MeasureProgress {
                        done: sh.done.load(Relaxed),
                        total,
                        files: sh.files.load(Relaxed),
                        bytes: sh.bytes.load(Relaxed),
                    });
                }
            });
        }
        let _f = SetOnDrop(&finished);
        pool.get().scope(|s| {
            for (i, p) in paths.iter().enumerate() {
                let sh = &sh;
                s.spawn(move |s| measure_root(i, p, s, sh));
            }
        });
    });
    let items: Vec<Measured> = (0..paths.len()).map(|i| measured_of(&sh, i)).collect();
    let reclaim = opts.reclaim.then(|| {
        let recs = std::mem::take(&mut *lock(&sh.share));
        let alone = finish_reclaim(&sh, &recs, &[]);
        if alone.shared == 0 || opts.trashed.is_empty() || cancel.load(Relaxed) {
            return alone;
        }
        let with_trash = finish_reclaim(&sh, &recs, &share_records(&opts.trashed, opts.threads, cancel));
        if cancel.load(Relaxed) { alone } else { with_trash }
    });
    MeasureReport {
        bytes: items.iter().zip(&sh.roots).filter(|(_, r)| !r.nested).map(|(m, _)| m.bytes).sum(),
        files: items.iter().zip(&sh.roots).filter(|(_, r)| !r.nested).map(|(m, _)| m.files).sum(),
        items,
        reclaim,
        elapsed_ms: t0.elapsed().as_millis() as u64,
        cancelled: cancel.load(Relaxed),
    }
}

/// 每个路径是不是重复的，或者在另一个路径里面。
fn nested_paths(paths: &[PathBuf]) -> Vec<bool> {
    let mut first: HashMap<&Path, usize> = HashMap::with_capacity(paths.len());
    for (i, p) in paths.iter().enumerate() {
        first.entry(p.as_path()).or_insert(i);
    }
    paths.iter().enumerate().map(|(i, p)| first[p.as_path()] != i || p.ancestors().skip(1).any(|a| first.contains_key(a))).collect()
}

fn measured_of(sh: &MShared, i: usize) -> Measured {
    let r = &sh.roots[i];
    Measured {
        path: sh.paths[i].clone(),
        bytes: r.bytes.load(Relaxed),
        files: r.files.load(Relaxed),
        dirs: r.dirs.load(Relaxed),
        denied: r.denied.load(Relaxed),
        missing: r.missing.load(Relaxed),
        dataless: r.dataless.load(Relaxed),
        newest_mtime: r.newest.load(Relaxed) as i64,
        logical: r.logical.load(Relaxed),
        touched: r.touched.load(Relaxed),
        library: r.library.get().map(|p| String::from_utf8_lossy(p).into_owned()),
        partial: r.cut.load(Relaxed),
    }
}

fn now_ns() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos() as i64)
}

/// 记下修改时间。访达给看过的文件夹写的 `.DS_Store` 不算改过。
fn note_mtime(sh: &MShared, r: &RootAcc, name: &[u8], sec: i64, nsec: i64) {
    r.newest.fetch_max(sec.max(0) as u64, Relaxed);
    if let Some((since, until)) = sh.window {
        let t = sec.saturating_mul(1_000_000_000).saturating_add(nsec);
        if t > since && t <= until && name != b".DS_Store" {
            r.touched.fetch_add(1, Relaxed);
        }
    }
}

fn root_finish(sh: &MShared, i: usize) {
    if sh.cancel.load(Relaxed) {
        sh.roots[i].cut.store(true, Relaxed);
    }
    if sh.roots[i].pending.fetch_sub(1, AcqRel) == 1 {
        sh.done.fetch_add(1, Relaxed);
        let m = measured_of(sh, i);
        (sh.on_done)(i, &m);
    }
}

/// 一个普通文件的「至少能腾出」：PRIVATESIZE；压缩文件的 PRIVATESIZE 恒为 0，按已分配算。
fn private_or_alloc(alloc: u64, private: Option<u64>, st_flags: u32, ext: u64) -> (u64, bool) {
    match private {
        _ if st_flags & UF_COMPRESSED != 0 && ext & EF_MAY_SHARE_BLOCKS == 0 => (alloc, true),
        Some(p) => (p.min(alloc), true),
        None => (alloc, false),
    }
}

fn account_file(sh: &MShared, root: usize, e: &Entry, share: &mut Vec<ShareRec>) {
    let r = &sh.roots[root];
    let alloc = round512(e.alloc);
    r.files.fetch_add(1, Relaxed);
    r.logical.fetch_add(e.len, Relaxed);
    note_mtime(sh, r, e.name, e.mtime, e.mtime_nsec as i64);
    if !r.nested {
        sh.files.fetch_add(1, Relaxed);
    }
    if e.flags & SF_DATALESS != 0 {
        r.dataless.fetch_add(1, Relaxed);
    }
    // 重复或嵌套的路径各自去重，免得把外面那个路径的份额抢走。
    let salt = if r.nested { (root as u64 + 1) << 32 } else { 0 };
    let counted = e.nlink <= 1 || sh.links.first(e.dev ^ salt, e.ino);
    if counted {
        r.bytes.fetch_add(alloc, Relaxed);
        if !r.nested {
            sh.bytes.fetch_add(alloc, Relaxed);
        }
    }
    if !sh.reclaim || r.nested {
        return;
    }
    let may_share = e.ext_flags & EF_MAY_SHARE_BLOCKS != 0;
    let (private, has_private) = private_or_alloc(alloc, e.private_size, e.flags, e.ext_flags);
    if e.nlink > 1 || may_share {
        share.push(ShareRec {
            dev: e.dev,
            ino: e.ino,
            nlink: e.nlink,
            clone_id: e.clone_id,
            refcnt: e.clone_refcnt,
            alloc,
            private,
            has_private,
            may_share,
            shares_all: e.ext_flags & EF_SHARES_ALL_BLOCKS != 0,
        });
    } else {
        sh.plain_freed.fetch_add(private, Relaxed);
        sh.plain_alloc.fetch_add(alloc, Relaxed);
        if !has_private {
            sh.estimated.store(true, Relaxed);
        }
    }
}

/// 只要这些路径里可能和别处共用的文件的记录。
fn share_records(paths: &[PathBuf], threads: Option<usize>, cancel: &AtomicBool) -> Vec<ShareRec> {
    let quiet = |_: usize, _: &Measured| {};
    let sh = MShared::new(paths, &MeasureOptions { reclaim: true, ..Default::default() }, cancel, &quiet);
    pool_for(threads).get().scope(|s| {
        for (i, p) in paths.iter().enumerate() {
            let sh = &sh;
            s.spawn(move |s| measure_root(i, p, s, sh));
        }
    });
    let out = std::mem::take(&mut *lock(&sh.share));
    out
}

/// `trashed`：已经在废纸篓里的。能腾出多少 = 两边一起清倒能腾出的 − 只清倒废纸篓能腾出的。
fn finish_reclaim(sh: &MShared, recs: &[ShareRec], trashed: &[ShareRec]) -> Reclaim {
    let (plain_freed, plain_alloc) = (sh.plain_freed.load(Relaxed), sh.plain_alloc.load(Relaxed));
    let mine = settle(recs.to_vec());
    let freed = if trashed.is_empty() {
        mine.freed
    } else {
        let all = settle(recs.iter().chain(trashed).copied().collect());
        all.freed.saturating_sub(settle(trashed.to_vec()).freed).max(mine.freed)
    };
    let allocated = plain_alloc + mine.allocated;
    let freed = (plain_freed + freed).min(allocated);
    Reclaim { freed_at_least: freed, allocated, shared: allocated - freed, estimated: sh.estimated.load(Relaxed) || mine.estimated }
}

#[derive(Default)]
struct Settled {
    freed: u64,
    allocated: u64,
    estimated: bool,
}

/// 可能共用数据的这些文件一起删掉，能腾出多少。
fn settle(mut recs: Vec<ShareRec>) -> Settled {
    let mut out = Settled::default();
    // 同一个 inode 的几个链接合成一份；链接没有全选中就一点也腾不出来。
    recs.sort_by_key(|r| (r.dev, r.ino));
    let mut inodes: Vec<(ShareRec, bool)> = Vec::new();
    let mut i = 0;
    while i < recs.len() {
        let mut j = i;
        while j < recs.len() && recs[j].dev == recs[i].dev && recs[j].ino == recs[i].ino {
            j += 1;
        }
        let r = recs[i];
        let all_links = (j - i) as u32 >= r.nlink.max(1);
        out.allocated += r.alloc;
        inodes.push((r, all_links));
        i = j;
    }
    // 克隆：各自独有的部分（PRIVATESIZE）都算；共用的部分只有整组（CLONE_REFCNT 个成员）都选中时才算一次。
    let mut groups: HashMap<(u64, u64), (u32, u32, u64)> = HashMap::new();
    for (r, all_links) in &inodes {
        if !all_links {
            continue;
        }
        if !r.has_private {
            out.estimated = true;
        }
        if r.may_share {
            // 独有部分总能腾出来；整份共用的克隆（SHARES_ALL）只有整组都选中时，共用的那份才算一次。
            // 只共用一部分的克隆不知道还和谁共用，保守地只算独有部分。
            out.freed += r.private.min(r.alloc);
            if r.shares_all && r.clone_id != 0 {
                let g = groups.entry((r.dev, r.clone_id)).or_insert((0, r.refcnt, 0));
                g.0 += 1;
                g.2 = g.2.max(r.alloc.saturating_sub(r.private.min(r.alloc)));
            }
        } else {
            out.freed += r.private.min(r.alloc);
        }
    }
    for (_, (selected, refcnt, shared_part)) in groups {
        if refcnt > 0 && selected >= refcnt {
            out.freed += shared_part;
        }
    }
    out
}

fn measure_root<'s>(i: usize, p: &Path, s: &rayon::Scope<'s>, sh: &'s MShared<'s>) {
    let bytes = p.as_os_str().as_bytes();
    let r = &sh.roots[i];
    if sh.cancel.load(Relaxed) || !p.is_absolute() {
        if !p.is_absolute() {
            r.missing.store(true, Relaxed);
        }
        root_finish(sh, i);
        return;
    }
    let md = match std::fs::symlink_metadata(p) {
        Ok(m) => m,
        Err(e) => {
            if e.kind() == std::io::ErrorKind::PermissionDenied {
                r.denied.fetch_add(1, Relaxed);
            } else {
                r.missing.store(true, Relaxed);
            }
            root_finish(sh, i);
            return;
        }
    };
    use std::os::unix::fs::MetadataExt;
    if !md.is_dir() {
        let name = file_name(bytes);
        let e = Entry {
            name,
            dev: md.dev(),
            objtype: if md.file_type().is_symlink() { VLNK } else { VREG },
            mtime: md.mtime(),
            mtime_nsec: md.mtime_nsec() as u32,
            flags: std::os::macos::fs::MetadataExt::st_flags(&md),
            ino: md.ino(),
            nlink: md.nlink() as u32,
            alloc: md.blocks() * 512,
            len: md.size(),
            ..Default::default()
        };
        let mut share = Vec::new();
        if sh.reclaim {
            // 单个文件也要 PRIVATESIZE：用 getattrlist 读一次。
            let mut e2 = e;
            if let Some((private, clone_id, ext, refcnt)) = file_private_size(bytes) {
                e2.private_size = Some(private);
                e2.clone_id = clone_id;
                e2.ext_flags = ext;
                e2.clone_refcnt = refcnt;
            }
            account_file(sh, i, &e2, &mut share);
        } else {
            account_file(sh, i, &e, &mut share);
        }
        if !share.is_empty() {
            lock(&sh.share).append(&mut share);
        }
        root_finish(sh, i);
        return;
    }
    note_mtime(sh, r, file_name(bytes), md.mtime(), md.mtime_nsec());
    let t = MTask { root: i, dev: md.dev(), path: bytes.to_vec(), anchor: None };
    measure_dir(t, s, sh);
}

/// `path` 是不是在一个包里面，或者自己就是包：包当成一整件东西，不管里面装着什么。`root`：量的那个路径有多长。
fn in_package(path: &[u8], root: usize) -> bool {
    let from = path[..root.min(path.len())].iter().rposition(|&b| b == b'/').map_or(0, |i| i + 1);
    path[from..].split(|&b| b == b'/').any(|c| kinds::is_package_dir(c, 0))
}

fn measure_dir<'s>(t: MTask, s: &rayon::Scope<'s>, sh: &'s MShared<'s>) {
    let r = &sh.roots[t.root];
    if sh.cancel.load(Relaxed) {
        root_finish(sh, t.root);
        return;
    }
    let opened = match &t.anchor {
        Some(a) => open_dir_at(a.fd.as_raw_fd(), &t.path[a.len + 1..]),
        None => open_dir_at(libc::AT_FDCWD, &t.path),
    };
    let fd = match opened {
        Ok(fd) => fd,
        Err(e) => {
            match e {
                libc::EACCES | libc::EPERM => {
                    r.denied.fetch_add(1, Relaxed);
                }
                libc::EDEADLK => {
                    r.dataless.fetch_add(1, Relaxed);
                }
                _ => {}
            }
            root_finish(sh, t.root);
            return;
        }
    };
    r.dirs.fetch_add(1, Relaxed);
    let mut subs: Vec<Box<[u8]>> = Vec::new();
    let mut share: Vec<ShareRec> = Vec::new();
    let res = list_dir(fd.as_raw_fd(), sh.attrs, false, sh.cancel, &mut |e| {
        if e.err != 0 && e.objtype == 0 {
            return;
        }
        match e.objtype {
            VDIR => {
                if e.dev != t.dev || e.mntstatus & (DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0 || e.flags & SF_FIRMLINK != 0 {
                    return;
                }
                if e.name == b"CoreDevice" && t.path.ends_with(b"/Library/Developer") {
                    return; // 见 NEVER_ENTER
                }
                if kinds::is_managed_library(e.name) && !in_package(&t.path, sh.paths[t.root].as_os_str().len()) {
                    r.library.get_or_init(|| [&t.path[..], b"/", e.name].concat());
                }
                note_mtime(sh, r, e.name, e.mtime, e.mtime_nsec as i64);
                if e.flags & SF_DATALESS != 0 {
                    r.dataless.fetch_add(1, Relaxed);
                    return;
                }
                subs.push(e.name.into());
            }
            _ if e.err != 0 => {}
            VREG => account_file(sh, t.root, e, &mut share),
            _ => {
                let b = round512(e.alloc);
                r.bytes.fetch_add(b, Relaxed);
                if !r.nested {
                    sh.bytes.fetch_add(b, Relaxed);
                }
            }
        }
    });
    if res.mode == ListMode::ListOnly || res.error.is_some() {
        r.denied.fetch_add(1, Relaxed);
    }
    if res.mode == ListMode::NoExt || res.mode == ListMode::Readdir {
        if sh.reclaim {
            sh.estimated.store(true, Relaxed);
        }
    }
    if !share.is_empty() {
        lock(&sh.share).append(&mut share);
    }
    if !sh.cancel.load(Relaxed) && !subs.is_empty() {
        r.pending.fetch_add(subs.len(), AcqRel);
        let mut new_anchor: Option<Arc<Anchor>> = None;
        for name in subs {
            let mut path = Vec::with_capacity(t.path.len() + 1 + name.len());
            path.extend_from_slice(&t.path);
            path.push(b'/');
            path.extend_from_slice(&name);
            let anchor = if path.len() < PATH_SOFT {
                None
            } else {
                match &t.anchor {
                    Some(a) if path.len() - a.len - 1 < PATH_SOFT => Some(a.clone()),
                    _ => {
                        if new_anchor.is_none() {
                            let dfd = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
                            if dfd >= 0 {
                                new_anchor = Some(Arc::new(Anchor { fd: unsafe { OwnedFd::from_raw_fd(dfd) }, len: t.path.len() }));
                            }
                        }
                        new_anchor.clone()
                    }
                }
            };
            let task = MTask { root: t.root, dev: t.dev, path, anchor };
            s.spawn(move |s| measure_dir(task, s, sh));
        }
    }
    drop(fd);
    root_finish(sh, t.root);
}

/// 用 getattrlist 读一个文件的 (PRIVATESIZE, CLONEID, EXT_FLAGS, CLONE_REFCNT)。
fn file_private_size(path: &[u8]) -> Option<(u64, u64, u64, u32)> {
    let mut c = path.to_vec();
    c.push(0);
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
            c.as_ptr() as *const c_char,
            &mut al as *mut _ as *mut c_void,
            buf.as_mut_ptr() as *mut c_void,
            std::mem::size_of_val(&buf),
            (FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED) as u32,
        )
    };
    if rc != 0 {
        return None;
    }
    let b: &[u8] = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, std::mem::size_of_val(&buf)) };
    // getattrlist 的缓冲区开头是 u32 总长度，后面同 getattrlistbulk 的记录。
    let e = parse_record(b).ok()?;
    Some((e.private_size?, e.clone_id, e.ext_flags, e.clone_refcnt))
}

/// 读 `com.apple.lastuseddate#PS`（访达记的「上次打开」），unix 秒；没有就是 None。不跟随符号链接。
pub fn last_used(path: &[u8]) -> Option<i64> {
    let mut c = path.to_vec();
    c.push(0);
    let mut buf = [0u8; 16];
    let n = unsafe {
        libc::getxattr(
            c.as_ptr() as *const c_char,
            XATTR_LAST_USED.as_ptr() as *const c_char,
            buf.as_mut_ptr() as *mut c_void,
            buf.len(),
            0,
            libc::XATTR_NOFOLLOW,
        )
    };
    if n < 8 {
        return None;
    }
    let secs = i64::from_ne_bytes(buf[..8].try_into().unwrap());
    (secs > 0).then_some(secs)
}

/// 测试用：对一个目录调一次 getattrlistbulk（遍历用的属性），返回原始缓冲区和条目数，给模糊测试当种子。
#[doc(hidden)]
pub fn raw_bulk(dir: &Path) -> std::io::Result<(Vec<u8>, usize)> {
    let fd = open_dir_at(libc::AT_FDCWD, dir.as_os_str().as_bytes()).map_err(std::io::Error::from_raw_os_error)?;
    let mut buf = vec![0u64; BULK_BUF / 8];
    let mut al = libc::attrlist {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: WALK_ATTRS.common,
        volattr: 0,
        dirattr: WALK_ATTRS.dir,
        fileattr: WALK_ATTRS.file,
        forkattr: WALK_ATTRS.fork,
    };
    let n = unsafe {
        libc::getattrlistbulk(fd.as_raw_fd(), &mut al as *mut _ as *mut c_void, buf.as_mut_ptr() as *mut c_void, BULK_BUF, WALK_ATTRS.opts)
    };
    if n < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let bytes: Vec<u8> = buf.iter().flat_map(|w| w.to_ne_bytes()).collect();
    Ok((bytes, n as usize))
}

/// 测试用：当前进程的 RSS 峰值（字节）。
#[doc(hidden)]
pub fn peak_rss() -> u64 {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) };
    ru.ru_maxrss as u64
}

/// 当前进程的 phys_footprint（和活动监视器的「内存」一致），读不到返回 0。
pub fn footprint() -> u64 {
    let mut info: libc::rusage_info_v4 = unsafe { std::mem::zeroed() };
    let rc = unsafe {
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, &mut info as *mut _ as *mut libc::rusage_info_t)
    };
    if rc == 0 {
        info.ri_phys_footprint
    } else {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compressed_files_use_allocated_size() {
        // 透明压缩的文件 PRIVATESIZE 恒为 0，没和别人共享时要按占用大小算。
        assert_eq!(private_or_alloc(8192, Some(0), UF_COMPRESSED, 0), (8192, true));
        assert_eq!(private_or_alloc(8192, Some(0), UF_COMPRESSED, EF_MAY_SHARE_BLOCKS), (0, true));
        assert_eq!(private_or_alloc(8192, Some(4096), 0, EF_MAY_SHARE_BLOCKS), (4096, true));
        assert_eq!(private_or_alloc(8192, None, 0, 0), (8192, false), "非 APFS：按占用估算");
    }
}

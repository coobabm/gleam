//! 计算一项占用多少空间，以及删掉它实际能腾出多少空间。
//!
//! “占用”和 `du` 一致：按已分配的块算，硬链接只算一次，APFS 克隆每份都算。
//! “实际可释放”（`reclaimable`）扣掉还和别处共用的部分：
//!
//! - APFS 克隆：数据块还被这一项之外的文件用着时，删掉它一个字节也腾不出来；
//!   一组完整的克隆全在这一项里时，删掉整项能腾出一份；
//! - 只共用了一部分的文件：问系统要“只属于它自己”的大小（`ATTR_CMNEXT_PRIVATESIZE`）；
//! - 硬链接：这一项之外还有别的链接时算 0；
//! - 透明压缩的文件：系统对它们总是报 0，所以没有共用时按占用大小算。
//!
//! 用 `getattrlistbulk` 一次读出整个目录里每个文件的属性，不再逐个 `lstat`。
//! 查“只属于自己的大小”很贵（几十微秒到几毫秒一个文件），所以先看便宜的标志位：
//! 只有标着“可能共用、又不是整个共用”的文件才去查，这样的文件通常不到千分之二。
//!
//! 一项一项量时，两项互相是克隆的话各自都算 0，可是一起删就能腾出一份。这种“要一起删才算”的部分在全部量完之后
//! 用 [`together`] 单独列出来，界面按用户勾了哪几项再加上。
//!
//! 三处量「实际可释放」，口径不同，没有合成一份：这里一项一项地量，克隆整组都在这一项里就算一份；
//! `walk.rs` 的 `measure_with(reclaim)` 把选中的所有路径合起来量，给确认单用；`video.rs` 只把每个文件独占的部分加起来，
//! 整组克隆算 0，所以只会少报。单个文件的独占大小（[`private_size`]）是同一份代码。
//!
//! 结果是估计：克隆改过一部分之后和原来那份仍共用的块，系统不告诉我们跟谁共用；
//! 快照里还留着的数据也要等快照删掉才腾得出来。

use crate::ai_models::{is_model_dir, is_model_file};
use crate::scan::Progress;
use crate::sys::{ATTR_CMNEXT_CLONE_REFCNT, ATTR_CMN_ERROR, EF_MAY_SHARE_BLOCKS, EF_SHARES_ALL_BLOCKS, VDIR};
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::ffi::{c_void, CStr, CString, OsStr};
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::Mutex;

// `EF_MAY_SHARE_BLOCKS`：可能和别的文件共用数据块。
// `EF_SHARES_ALL_BLOCKS`：所有数据块都和别的文件共用（完整的克隆）。别的副本都删掉之后，系统会去掉这个标志。

const COMMON: u32 = libc::ATTR_CMN_RETURNED_ATTRS
    | libc::ATTR_CMN_NAME
    | libc::ATTR_CMN_DEVID
    | libc::ATTR_CMN_OBJTYPE
    | libc::ATTR_CMN_FLAGS
    | libc::ATTR_CMN_FILEID;
const FILE: u32 = libc::ATTR_FILE_LINKCOUNT | libc::ATTR_FILE_ALLOCSIZE;
/// 遍历时要的扩展属性。克隆份数不在里面：每个文件都要它会让整个扫描慢一半，
/// 所以只在同一项里真的出现了两份以上时，再对每组问一次（见 `ItemScan::finish`）。
const EXT: u32 = libc::ATTR_CMNEXT_CLONEID | libc::ATTR_CMNEXT_EXT_FLAGS;

const BUF_BYTES: usize = 128 * 1024;

thread_local! {
    /// 每个线程一块读目录用的缓冲。用 u64 是为了 8 字节对齐。
    static BUF: RefCell<Vec<u64>> = RefCell::new(vec![0; BUF_BYTES / 8]);
}

/// 一项的大小。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Sizes {
    /// 占用，和 `du` 一致。
    pub bytes: u64,
    pub files: u64,
    /// 删掉它实际能腾出的空间，不会大于占用。
    pub reclaimable: u64,
    /// 里面有下载来的 AI 模型（看文件名和大小、文件夹名字）。
    pub models: bool,
}

/// 几项全都删掉才腾得出来的空间：它们互相是克隆、是同一个文件的硬链接，或者共用一份模型内容。
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Together {
    /// 这几项的路径，写法和 [`crate::scan::Item::path`] 一样。
    pub paths: Vec<String>,
    /// 全删掉时，在各项的 `reclaimable` 之外还能多腾出多少。
    pub reclaimable: u64,
    /// 其中没算进任何一项 `bytes` 的占用（模型共用的 `hub/blobs`）。
    #[serde(default, skip_serializing_if = "crate::scan::is_zero")]
    pub bytes: u64,
}

/// 某一项里有、但这一项之外也有的内容：只删这一项腾不出来。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Loose {
    /// 是同一组的排在一起：(设备, 是不是硬链接, 克隆组或 inode)。
    group: (u64, bool, u64),
    /// 第几项，见 [`Ties::owners`]。
    owner: u32,
    ino: u64,
    /// 这一项里见到几份、总共几份（0：还没问过系统）。
    seen: u64,
    total: u64,
    /// 全删掉时能腾出多少。
    bytes: u64,
}

/// 一次扫描里所有项的 [`Loose`]。
#[derive(Default)]
pub(crate) struct Ties {
    owners: Vec<String>,
    loose: Vec<Loose>,
}

/// 全部量完之后，看哪些内容的每一份都在扫到的几项里，按“是哪几项”合并起来。
pub(crate) fn together(p: &Progress) -> Vec<Together> {
    let Ties { owners, mut loose } = std::mem::take(&mut *p.ties.lock().unwrap_or_else(|e| e.into_inner()));
    if owners.len() < 2 {
        return Vec::new();
    }
    loose.par_sort_unstable();
    // 一项在一组里最多一条，所以两条以上就是至少两项。
    let shared: Vec<&[Loose]> = loose.chunk_by(|a, b| a.group == b.group).filter(|g| g.len() >= 2).collect();
    let complete: Vec<(Vec<u32>, u64)> = shared
        .par_iter()
        .filter_map(|g| {
            let total = match g.iter().map(|l| l.total).max() {
                Some(0) | None => clone_refs(g[0].group.0, g[0].ino)? as u64,
                Some(n) => n,
            };
            let all = g.iter().map(|l| l.seen).sum::<u64>() >= total;
            all.then(|| (g.iter().map(|l| l.owner).collect(), g[0].bytes))
        })
        .collect();
    let mut sets: BTreeMap<Vec<u32>, u64> = BTreeMap::new();
    for (who, bytes) in complete {
        *sets.entry(who).or_default() += bytes;
    }
    sets.into_iter()
        .map(|(who, reclaimable)| Together {
            paths: who.iter().map(|&i| owners[i as usize].clone()).collect(),
            reclaimable,
            bytes: 0,
        })
        .collect()
}

/// 一个目录条目里用得到的属性。
#[derive(Clone, Copy, Debug, Default)]
struct Attrs {
    dev: u64,
    ino: u64,
    is_dir: bool,
    nlink: u64,
    alloc: u64,
    compressed: bool,
    ext_flags: u64,
    clone_id: u64,
    clone_refs: u32,
}

impl Attrs {
    fn from_metadata(md: &std::fs::Metadata) -> Self {
        Attrs {
            dev: md.dev(),
            ino: md.ino(),
            is_dir: md.file_type().is_dir(),
            nlink: md.nlink(),
            alloc: crate::util::allocated_bytes(md),
            ..Default::default()
        }
    }

    fn may_share(&self) -> bool {
        self.ext_flags & (EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS) != 0
    }

    fn shares_all(&self) -> bool {
        self.ext_flags & EF_SHARES_ALL_BLOCKS != 0
    }

    /// 一组只剩它一份时，“所有数据块都共用”就不作数了：几份并行删的时候，系统报的份数已经是 1，
    /// 这个标志却还没来得及去掉。这时问“只属于它自己”的大小，那个数是对的。
    fn alone(mut self) -> Self {
        if self.clone_refs == 1 {
            self.ext_flags &= !EF_SHARES_ALL_BLOCKS;
        }
        self
    }

    /// 完整的克隆，而且能知道一组有几份（压缩文件的份数系统总是报 0，不算）。
    fn is_whole_clone(&self) -> bool {
        self.shares_all() && !self.compressed
    }
}

fn attr_request(common: u32, dir: u32, file: u32, fork: u32) -> libc::attrlist {
    libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: common,
        volattr: 0,
        dirattr: dir,
        fileattr: file,
        forkattr: fork,
    }
}

// ---------------------------------------------------------------------------
// 解析 getattrlist 系列返回的缓冲

/// 从一条记录里按顺序取定长字段，越界时返回 None。
struct Fields<'a> {
    rec: &'a [u8],
    at: usize,
}

impl Fields<'_> {
    fn take<const N: usize>(&mut self) -> Option<[u8; N]> {
        let b = self.rec.get(self.at..self.at.checked_add(N)?)?;
        self.at += N;
        b.try_into().ok()
    }
    fn u32(&mut self) -> Option<u32> {
        self.take().map(u32::from_ne_bytes)
    }
    fn u64(&mut self) -> Option<u64> {
        self.take().map(u64::from_ne_bytes)
    }
}

/// 一条记录：名字和属性；`Err` 是系统说这个条目读不了，带着它的名字。
type Record<'a> = Result<(&'a [u8], Attrs), &'a [u8]>;

/// 解析一条记录（从长度字段开始的整条）。字段在不在以返回的位图为准，格式不对时返回 None。
fn parse_record(rec: &[u8]) -> Option<Record<'_>> {
    let mut f = Fields { rec, at: 4 };
    let common = f.u32()?;
    let _vol = f.u32()?;
    let dir = f.u32()?;
    let file = f.u32()?;
    let fork = f.u32()?;
    let error = if common & ATTR_CMN_ERROR != 0 { f.u32()? } else { 0 };
    let mut name: &[u8] = b"";
    if common & libc::ATTR_CMN_NAME != 0 {
        let base = f.at;
        let off = f.u32()? as i32;
        let len = f.u32()? as usize;
        let start = base.checked_add_signed(off as isize)?;
        let raw = rec.get(start..start.checked_add(len)?)?;
        name = raw.split(|&b| b == 0).next().unwrap_or(b"");
    }
    if error != 0 {
        return Some(Err(name));
    }
    let mut a = Attrs { nlink: 1, ..Default::default() };
    if common & libc::ATTR_CMN_DEVID != 0 {
        a.dev = f.u32()? as i32 as u64;
    }
    if common & libc::ATTR_CMN_OBJTYPE != 0 {
        a.is_dir = f.u32()? == VDIR;
    }
    if common & libc::ATTR_CMN_FLAGS != 0 {
        a.compressed = f.u32()? & libc::UF_COMPRESSED != 0;
    }
    if common & libc::ATTR_CMN_FILEID != 0 {
        a.ino = f.u64()?;
    }
    if dir & libc::ATTR_DIR_ALLOCSIZE != 0 {
        a.alloc = f.u64()?;
    }
    if file & libc::ATTR_FILE_LINKCOUNT != 0 {
        a.nlink = f.u32()? as u64;
    }
    if file & libc::ATTR_FILE_ALLOCSIZE != 0 {
        a.alloc = f.u64()?;
    }
    if fork & libc::ATTR_CMNEXT_CLONEID != 0 {
        a.clone_id = f.u64()?;
    }
    if fork & libc::ATTR_CMNEXT_EXT_FLAGS != 0 {
        a.ext_flags = f.u64()?;
    }
    if fork & ATTR_CMNEXT_CLONE_REFCNT != 0 {
        a.clone_refs = f.u32()?;
    }
    Some(Ok((name, a)))
}

/// 目录句柄里某个名字的属性，不跟随符号链接。`AT_FDCWD` 加绝对路径也可以。
/// `ext` 是要哪些扩展属性。
fn attrs_at(dir: libc::c_int, name: &CStr, ext: u32) -> Option<Attrs> {
    let mut req = attr_request(COMMON, libc::ATTR_DIR_ALLOCSIZE, FILE, ext);
    let mut buf = [0u64; 256];
    let size = std::mem::size_of_val(&buf);
    let r = unsafe {
        libc::getattrlistat(
            dir,
            name.as_ptr(),
            &mut req as *mut _ as *mut c_void,
            buf.as_mut_ptr() as *mut c_void,
            size,
            (libc::FSOPT_NOFOLLOW | libc::FSOPT_ATTR_CMN_EXTENDED) as libc::c_ulong,
        )
    };
    if r != 0 {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, size) };
    let len = u32::from_ne_bytes(bytes[..4].try_into().ok()?) as usize;
    parse_record(bytes.get(..len)?)?.ok().map(|(_, a)| a)
}

/// 这个文件所在的克隆组一共有几份。按 inode 找（`/.vol/<dev>/<ino>`），不用记下每个文件的路径。
fn clone_refs(dev: u64, ino: u64) -> Option<u32> {
    let path = CString::new(format!("/.vol/{dev}/{ino}")).ok()?;
    let a = attrs_at(libc::AT_FDCWD, &path, EXT | ATTR_CMNEXT_CLONE_REFCNT)?;
    (a.ino == ino && a.clone_refs > 0).then_some(a.clone_refs)
}

/// 只属于这个文件自己的字节数（删掉它马上能腾出的），取不到时返回 None。
fn private_size_at(dir: libc::c_int, name: &CStr) -> Option<u64> {
    let mut req = attr_request(libc::ATTR_CMN_RETURNED_ATTRS, 0, 0, libc::ATTR_CMNEXT_PRIVATESIZE);
    let mut buf = [0u64; 8];
    let size = std::mem::size_of_val(&buf);
    let r = unsafe {
        libc::getattrlistat(
            dir,
            name.as_ptr(),
            &mut req as *mut _ as *mut c_void,
            buf.as_mut_ptr() as *mut c_void,
            size,
            (libc::FSOPT_NOFOLLOW | libc::FSOPT_ATTR_CMN_EXTENDED) as libc::c_ulong,
        )
    };
    if r != 0 {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, size) };
    // 长度 4 + 位图 20，之后是值；位图里没有这一位说明文件系统不支持。
    let fork = u32::from_ne_bytes(bytes[20..24].try_into().ok()?);
    if fork & libc::ATTR_CMNEXT_PRIVATESIZE == 0 {
        return None;
    }
    Some(i64::from_ne_bytes(bytes[24..32].try_into().ok()?).max(0) as u64)
}

/// [`private_size_at`]，按绝对路径。压缩文件系统总是报 0，调用方自己先排除。
pub(crate) fn private_size(path: &Path) -> Option<u64> {
    private_size_at(libc::AT_FDCWD, &CString::new(path.as_os_str().as_bytes()).ok()?)
}

/// 单看这一个文件（不管同一项里有没有它的克隆），删掉它的最后一个链接能腾出多少。
fn own_reclaimable(a: &Attrs, dir: libc::c_int, name: &CStr) -> u64 {
    if !a.may_share() {
        a.alloc
    } else if a.shares_all() {
        0
    } else if a.compressed {
        a.alloc
    } else {
        private_size_at(dir, name).map_or(a.alloc, |p| p.min(a.alloc))
    }
}

/// 单独删掉这一个文件能腾出多少。取不到属性时按占用 `alloc` 算。
pub(crate) fn freed_alone(path: &Path, alloc: u64) -> u64 {
    let Ok(c) = CString::new(path.as_os_str().as_bytes()) else { return alloc };
    attrs_at(libc::AT_FDCWD, &c, EXT).map_or(alloc, |a| own_reclaimable(&a, libc::AT_FDCWD, &c).min(alloc))
}

/// 删掉一个文件的最后一个链接会怎样。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Unlink {
    /// 马上腾出这么多。
    Frees(u64),
    /// 它是一份完整的克隆：一组 `refs` 份全删掉才腾出一份的空间。
    CloneOf { id: u64, refs: u64 },
}

/// 删除前调用：现在删掉目录里这个文件（假设这是它的最后一个链接）能腾出多少。只读。
pub(crate) fn before_unlink(dir: BorrowedFd, name: &CStr, alloc: u64) -> Unlink {
    if alloc == 0 {
        return Unlink::Frees(0);
    }
    match attrs_at(dir.as_raw_fd(), name, EXT | ATTR_CMNEXT_CLONE_REFCNT) {
        Some(a) if a.is_whole_clone() && a.clone_refs >= 2 => Unlink::CloneOf { id: a.clone_id, refs: a.clone_refs as u64 },
        Some(a) => Unlink::Frees(own_reclaimable(&a.alone(), dir.as_raw_fd(), name).min(alloc)),
        None => Unlink::Frees(alloc),
    }
}

// ---------------------------------------------------------------------------
// 遍历

struct Link {
    seen: u64,
    total: u64,
    reclaimable: u64,
}

/// 统计一项时共享的状态。
struct ItemScan<'a> {
    dev: u64,
    p: &'a Progress<'a>,
    /// 这一项里遇到的多链接文件：inode → 见到几个链接、一共几个。
    links: Mutex<HashMap<u64, Link>>,
    /// 这一项里的完整克隆。
    clones: Mutex<Vec<CloneFile>>,
}

/// 一份完整的克隆。同一组的 `id` 相同，数据也完全相同。
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct CloneFile {
    id: u64,
    ino: u64,
    alloc: u64,
}

/// 一个目录里文件部分的小计。
#[derive(Default)]
struct Tally {
    sizes: Sizes,
    clones: Vec<CloneFile>,
}

impl ItemScan<'_> {
    fn add_file(&self, a: &Attrs, dir: libc::c_int, name: &CStr, t: &mut Tally) {
        t.sizes.files += 1;
        t.sizes.models |= is_model_file(name.to_bytes(), a.alloc);
        if a.nlink > 1 {
            // 占用：同一次扫描里每个 inode 只算一次。
            if self.p.first_sight(a.dev, a.ino) {
                t.sizes.bytes += a.alloc;
            }
            let mut links = self.links.lock().unwrap_or_else(|e| e.into_inner());
            links
                .entry(a.ino)
                .or_insert_with(|| Link { seen: 0, total: a.nlink, reclaimable: own_reclaimable(a, dir, name) })
                .seen += 1;
            return;
        }
        t.sizes.bytes += a.alloc;
        if a.is_whole_clone() {
            t.clones.push(CloneFile { id: a.clone_id, ino: a.ino, alloc: a.alloc });
        } else if a.alloc > 0 {
            t.sizes.reclaimable += own_reclaimable(a, dir, name);
        }
    }

    /// 一个目录读完，把小计并进总数和进度。
    fn commit(&self, path: &Path, mut t: Tally) -> Sizes {
        if !t.clones.is_empty() {
            self.clones.lock().unwrap_or_else(|e| e.into_inner()).append(&mut t.clones);
        }
        self.p.add(t.sizes.bytes, t.sizes.reclaimable, t.sizes.files, path);
        t.sizes
    }

    /// `path` 自己已经由上一层算过，这里算它下面的全部内容。
    fn walk(&self, path: &Path) -> Sizes {
        if self.p.cancelled() {
            return Sizes::default();
        }
        let mut t = Tally::default();
        let subdirs = match self.read_bulk(path, &mut t) {
            Ok(d) => d,
            Err(e) if matches!(e.raw_os_error(), Some(libc::EINVAL) | Some(libc::ENOTSUP)) => {
                // 文件系统不支持成批读属性（部分网络盘、exFAT），退回逐个 lstat。
                t = Tally::default();
                self.read_slow(path, &mut t)
            }
            Err(_) => return Sizes::default(),
        };
        let own = self.commit(path, t);
        let below = if subdirs.len() > 1 {
            subdirs.par_iter().map(|d| self.walk(d)).reduce(Sizes::default, add)
        } else {
            subdirs.iter().map(|d| self.walk(d)).fold(Sizes::default(), add)
        };
        add(own, below)
    }

    /// 用 getattrlistbulk 读一个目录：文件记进小计，返回子目录。
    fn read_bulk(&self, path: &Path, t: &mut Tally) -> io::Result<Vec<PathBuf>> {
        let c = CString::new(path.as_os_str().as_bytes())?;
        let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        let fd = unsafe { libc::open(c.as_ptr(), flags) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(fd.as_raw_fd(), &mut st) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // 打开的是挂在这里的另一个文件系统：不进去。
        if st.st_dev as u64 != self.dev {
            return Ok(Vec::new());
        }
        let mut subdirs = Vec::new();
        // 只有一条都还没处理时才算“整个目录读不了”，可以换慢的办法重读；
        // 读到一半出错就保留已经读到的，重读会把硬链接数两遍。
        let mut done = 0usize;
        let result = BUF.with_borrow_mut(|buf| {
            let mut req = attr_request(COMMON | ATTR_CMN_ERROR, libc::ATTR_DIR_ALLOCSIZE, FILE, EXT);
            loop {
                let n = unsafe {
                    libc::getattrlistbulk(
                        fd.as_raw_fd(),
                        &mut req as *mut _ as *mut c_void,
                        buf.as_mut_ptr() as *mut c_void,
                        BUF_BYTES,
                        libc::FSOPT_ATTR_CMN_EXTENDED as u64,
                    )
                };
                match n {
                    0 => return Ok(()),
                    n if n < 0 => {
                        let e = io::Error::last_os_error();
                        match e.raw_os_error() {
                            Some(libc::EINTR) => continue,
                            _ => return Err(e),
                        }
                    }
                    _ => {}
                }
                let bytes = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const u8, BUF_BYTES) };
                let mut at = 0;
                for _ in 0..n {
                    let bad = || io::Error::from_raw_os_error(libc::EINVAL);
                    let head = bytes.get(at..at + 4).ok_or_else(bad)?;
                    let len = u32::from_ne_bytes(head.try_into().map_err(|_| bad())?) as usize;
                    let rec = bytes.get(at..at + len).filter(|r| r.len() >= 24).ok_or_else(bad)?;
                    at += len;
                    let parsed = parse_record(rec).ok_or_else(bad)?;
                    done += 1;
                    match parsed {
                        Ok((name, a)) => self.entry(path, &fd, name, a, t, &mut subdirs),
                        Err(name) => {
                            // 成批读不到这一个的属性，单独再问一次。
                            if let Some(a) = CString::new(name).ok().and_then(|c| attrs_at(fd.as_raw_fd(), &c, EXT)) {
                                self.entry(path, &fd, name, a, t, &mut subdirs);
                            }
                        }
                    }
                }
            }
        });
        match result {
            Err(e) if done == 0 => Err(e),
            _ => Ok(subdirs),
        }
    }

    fn entry(&self, dir: &Path, fd: &OwnedFd, name: &[u8], a: Attrs, t: &mut Tally, subdirs: &mut Vec<PathBuf>) {
        if a.dev != self.dev {
            return;
        }
        if a.is_dir {
            t.sizes.bytes += a.alloc;
            t.sizes.reclaimable += a.alloc;
            t.sizes.models |= is_model_dir(name);
            subdirs.push(dir.join(OsStr::from_bytes(name)));
        } else if let Ok(c) = CString::new(name) {
            self.add_file(&a, fd.as_raw_fd(), &c, t);
        }
    }

    fn read_slow(&self, path: &Path, t: &mut Tally) -> Vec<PathBuf> {
        let mut subdirs = Vec::new();
        let Ok(rd) = std::fs::read_dir(path) else { return subdirs };
        for e in rd.flatten() {
            let p = e.path();
            let (Ok(md), Ok(c)) = (std::fs::symlink_metadata(&p), CString::new(p.as_os_str().as_bytes())) else { continue };
            let a = Attrs::from_metadata(&md);
            if a.dev != self.dev {
                continue;
            }
            if a.is_dir {
                t.sizes.bytes += a.alloc;
                t.sizes.reclaimable += a.alloc;
                t.sizes.models |= is_model_dir(e.file_name().as_bytes());
                subdirs.push(p);
            } else {
                self.add_file(&a, libc::AT_FDCWD, &c, t);
            }
        }
        subdirs
    }

    /// 全部读完之后，补上“整组都在这一项里”的硬链接和克隆；外面还有的记下来，看会不会在别的项里凑齐。
    fn finish(self, mut s: Sizes, owner: &str) -> Sizes {
        let reported = s.reclaimable;
        let dev = self.dev;
        let loose = |link, id, ino, seen, total, bytes| Loose { group: (dev, link, id), owner: 0, ino, seen, total, bytes };
        let mut outside: Vec<Loose> = Vec::new();
        for (ino, l) in self.links.into_inner().unwrap_or_else(|e| e.into_inner()) {
            if l.seen >= l.total {
                s.reclaimable += l.reclaimable;
            } else if l.reclaimable > 0 {
                outside.push(loose(true, ino, ino, l.seen, l.total, l.reclaimable));
            }
        }
        let mut clones = self.clones.into_inner().unwrap_or_else(|e| e.into_inner());
        clones.sort_unstable();
        // 只有一份在这一项里的，另一份一定在外面；两份以上的才值得问一共有几份。
        let groups: Vec<(&[CloneFile], u64)> = clones
            .chunk_by(|a, b| a.id == b.id)
            .collect::<Vec<_>>()
            .into_par_iter()
            .map(|g| (g, if g.len() >= 2 { clone_refs(dev, g[0].ino).unwrap_or(0) as u64 } else { 0 }))
            .collect();
        for (g, refs) in groups {
            let seen = g.len() as u64;
            if refs > 0 && seen >= refs {
                s.reclaimable += g[0].alloc;
            } else if g[0].alloc > 0 {
                outside.push(loose(false, g[0].id, g[0].ino, seen, refs, g[0].alloc));
            }
        }
        if !outside.is_empty() {
            let mut ties = self.p.ties.lock().unwrap_or_else(|e| e.into_inner());
            let n = ties.owners.len() as u32;
            ties.owners.push(owner.to_string());
            ties.loose.extend(outside.into_iter().map(|l| Loose { owner: n, ..l }));
        }
        s.reclaimable = s.reclaimable.min(s.bytes);
        self.p.reclaimable.fetch_add(s.reclaimable.saturating_sub(reported), Ordering::Relaxed);
        s
    }
}

fn add(a: Sizes, b: Sizes) -> Sizes {
    Sizes {
        bytes: a.bytes + b.bytes,
        files: a.files + b.files,
        reclaimable: a.reclaimable + b.reclaimable,
        models: a.models || b.models,
    }
}

/// 把几个路径当成一项来算（模型文件夹加上只有它在用的共享文件）。
/// 不跟随符号链接，不进入和 `dev` 不同的文件系统。
/// `owner` 是这一项报给界面的路径，[`together`] 用它说明“哪几项要一起删”。
pub(crate) fn measure_all(owner: &str, paths: &[&Path], dev: u64, p: &Progress) -> Sizes {
    let item = ItemScan { dev, p, links: Mutex::new(HashMap::new()), clones: Mutex::new(Vec::new()) };
    let mut total = Sizes::default();
    for path in paths {
        if p.cancelled() {
            break;
        }
        let Ok(c) = CString::new(path.as_os_str().as_bytes()) else { continue };
        let a = match attrs_at(libc::AT_FDCWD, &c, EXT) {
            Some(a) => a,
            None => match std::fs::symlink_metadata(path) {
                Ok(md) => Attrs::from_metadata(&md),
                Err(_) => continue,
            },
        };
        if a.dev != dev {
            continue;
        }
        let mut t = Tally::default();
        if a.is_dir {
            t.sizes.bytes = a.alloc;
            t.sizes.reclaimable = a.alloc;
            t.sizes.models = is_model_dir(c.to_bytes());
        } else {
            item.add_file(&a, libc::AT_FDCWD, &c, &mut t);
        }
        total = add(total, item.commit(path, t));
        if a.is_dir {
            total = add(total, item.walk(path));
        }
    }
    item.finish(total, owner)
}

pub(crate) fn measure(path: &Path, dev: u64, p: &Progress) -> Sizes {
    measure_all(&path.to_string_lossy(), &[path], dev, p)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 边扫边报的“腾得出来的”和这一项最后的结果是同一个数：整组克隆、硬链接读完时补上，
    /// 外面还有的不算。
    #[test]
    fn progress_ends_at_the_final_figure() {
        let dir = std::env::temp_dir().join(format!("gleam-progress-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let item = dir.join("item");
        std::fs::create_dir_all(item.join("sub")).unwrap();
        let write = |p: &Path, n: usize| std::fs::write(p, vec![0x5a_u8; n]).unwrap();
        let clone = |a: &Path, b: &Path| {
            let c = |p: &Path| CString::new(p.as_os_str().as_bytes()).unwrap();
            assert_eq!(unsafe { libc::clonefile(c(a).as_ptr(), c(b).as_ptr(), 0) }, 0);
        };
        write(&item.join("plain"), 300_000);
        write(&item.join("a"), 200_000);
        clone(&item.join("a"), &item.join("sub/a2"));
        write(&dir.join("outside"), 500_000);
        clone(&dir.join("outside"), &item.join("copy"));
        write(&item.join("h"), 100_000);
        std::fs::hard_link(item.join("h"), item.join("sub/h2")).unwrap();
        unsafe { libc::sync() };
        let cancel = std::sync::atomic::AtomicBool::new(false);
        let p = Progress::new(&cancel);
        let dev = std::fs::symlink_metadata(&item).unwrap().dev();
        let s = measure(&item, dev, &p);
        std::fs::remove_dir_all(&dir).unwrap();
        let load = |n: &std::sync::atomic::AtomicU64| n.load(Ordering::Relaxed);
        assert_eq!((load(&p.bytes), load(&p.files)), (s.bytes, s.files));
        assert_eq!(load(&p.reclaimable), s.reclaimable);
        assert!(s.reclaimable >= 600_000 && s.reclaimable < 700_000, "{s:?}");
    }

    /// 几份克隆并行删到只剩一份时，标志可能还写着“全部共用”，份数已经是 1：以份数为准。
    #[test]
    fn last_clone_is_not_shared_any_more() {
        let a = |refs, flags| Attrs { alloc: 4096, clone_refs: refs, ext_flags: flags, ..Default::default() };
        let all = EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS;
        assert!(!a(1, all).alone().is_whole_clone() && a(1, all).alone().may_share());
        assert!(a(2, all).alone().is_whole_clone());
        // 没问到份数（0）：说不清，照标志算。
        assert!(a(0, all).alone().is_whole_clone());
    }

    /// 截断、长度乱写的记录都只会得到 None，不会越界。
    #[test]
    fn parse_record_survives_garbage() {
        let mut rec = vec![0u8; 96];
        rec[4..8].copy_from_slice(&(COMMON | ATTR_CMN_ERROR).to_ne_bytes());
        rec[16..20].copy_from_slice(&FILE.to_ne_bytes());
        rec[20..24].copy_from_slice(&EXT.to_ne_bytes());
        for cut in 0..rec.len() {
            let _ = parse_record(&rec[..cut]);
        }
        // 名字的偏移指到记录外面。
        for off in [i32::MIN, -1000, 1000, i32::MAX] {
            rec[28..32].copy_from_slice(&off.to_ne_bytes());
            rec[32..36].copy_from_slice(&u32::MAX.to_ne_bytes());
            assert!(parse_record(&rec).is_none(), "{off}");
        }
        let mut x = 0x9e37_79b9_u32;
        for _ in 0..20_000 {
            for b in rec.iter_mut() {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                *b = x as u8;
            }
            let _ = parse_record(&rec);
        }
    }
}

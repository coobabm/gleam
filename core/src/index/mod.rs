//! 空间树：节点数组 + 名字区 + 平行表，以及句柄注册表。
//!
//! - [`build`]：把遍历得到的 [`crate::walk::RawNode`] 收尾成紧凑的 [`Index`]（BFS 编号、硬链接归属、累加、排序）。
//! - [`slice`]：二进制切片，给星图画图。
//! - [`query`]：JSON 查询（info / paths / find / files / peek / evicted / stats）。
//! - [`relocate`]：移走、放回、清理之后改这棵树，全在这一处。
//!
//! 给其他 Rust 模块（重影文件）用的接口：[`with`] 拿读锁访问一棵树，[`Index`] 上的访问方法见下。

pub mod build;
pub mod node;
mod peek;
pub mod query;
pub mod relocate;
pub mod slice;

use crate::walk::{self, Mode, WalkStats};
use node::*;
use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock, RwLockReadGuard, RwLockWriteGuard};

/// 一棵建好的空间树。节点 id 是按名字排序的 BFS 编号（0 是根），父节点 id 小于子节点；
/// `relocate` 只往后加节点，不改已有的编号。
pub struct Index {
    pub(crate) nodes: Vec<Node>,
    pub(crate) child_ids: Vec<u32>,
    pub(crate) ino: Vec<u64>,
    pub(crate) names: Vec<u8>,
    pub(crate) extras: Vec<FileExtra>,
    /// 遍历时的根路径（整个磁盘模式下是 /System/Volumes/Data）。
    pub(crate) walk_root: Vec<u8>,
    pub(crate) home: Vec<u8>,
    pub(crate) mode: Mode,
    pub(crate) dev: u64,
    pub(crate) generation: u32,
    pub(crate) truncated: bool,
    /// 单独成节点的最小尺寸：平时等于 keep_file_min；节点数超预算被裁剪过时更大。
    pub(crate) floor: u64,
    pub(crate) keep_file_min: u64,
    pub(crate) stats: WalkStats,
    pub(crate) cancelled: bool,
    /// 直接移走的节点（不含它们的子孙），放回时按它还原。
    pub(crate) forgotten: std::collections::HashSet<u32>,
    /// `com.apple.lastuseddate#PS` 的缓存（按需读），0 = 没有。
    pub(crate) last_used: Mutex<HashMap<u32, i64>>,
}

impl Index {
    pub fn node_count(&self) -> usize {
        self.nodes.len()
    }

    pub fn root(&self) -> u32 {
        0
    }

    pub fn generation(&self) -> u32 {
        self.generation
    }

    pub fn truncated(&self) -> bool {
        self.truncated
    }

    /// 单独成节点的最小尺寸（小于它的文件都在汇总节点里）。
    pub fn floor(&self) -> u64 {
        self.floor
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    pub fn stats(&self) -> &WalkStats {
        &self.stats
    }

    pub fn home(&self) -> &Path {
        Path::new(OsStr::from_bytes(&self.home))
    }

    /// 整棵树所在的设备（不跨设备，所有节点同一个 dev）。
    pub fn dev(&self) -> u64 {
        self.dev
    }

    pub fn node(&self, id: u32) -> Option<&Node> {
        self.nodes.get(id as usize)
    }

    pub fn kind(&self, id: u32) -> u8 {
        self.nodes[id as usize].kind
    }

    pub fn flags(&self, id: u32) -> u16 {
        self.nodes[id as usize].flags
    }

    pub fn bytes(&self, id: u32) -> u64 {
        self.nodes[id as usize].bytes
    }

    pub fn files(&self, id: u32) -> u32 {
        self.nodes[id as usize].files
    }

    pub fn mtime(&self, id: u32) -> u32 {
        self.nodes[id as usize].mtime
    }

    pub fn ino(&self, id: u32) -> u64 {
        self.ino[id as usize]
    }

    pub fn parent(&self, id: u32) -> Option<u32> {
        let p = self.nodes[id as usize].parent;
        (p != NONE).then_some(p)
    }

    /// 子节点，按 bytes 从大到小。
    pub fn children(&self, id: u32) -> &[u32] {
        let n = &self.nodes[id as usize];
        if n.count == 0 || n.kind == KIND_SMALL {
            return &[];
        }
        &self.child_ids[n.first as usize..(n.first + n.count) as usize]
    }

    pub fn name(&self, id: u32) -> &[u8] {
        let n = &self.nodes[id as usize];
        &self.names[n.name_off as usize..n.name_off as usize + n.name_len as usize]
    }

    /// 汇总节点里并进来的文件夹个数（其他节点为 0）。
    pub fn folded_dirs(&self, id: u32) -> u32 {
        let n = &self.nodes[id as usize];
        if n.kind == KIND_SMALL {
            n.first
        } else {
            0
        }
    }

    /// 文件节点的额外信息。
    pub fn extra(&self, id: u32) -> Option<&FileExtra> {
        self.extras.binary_search_by_key(&id, |e| e.node).ok().map(|i| &self.extras[i])
    }

    /// 逻辑大小：文件取 st_size，其他节点取 bytes。
    pub fn len(&self, id: u32) -> u64 {
        self.extra(id).map(|e| e.len).unwrap_or_else(|| self.bytes(id))
    }

    pub fn clone_id(&self, id: u32) -> u64 {
        self.extra(id).map(|e| e.clone_id).unwrap_or(0)
    }

    pub fn added(&self, id: u32) -> u32 {
        self.extra(id).map(|e| e.added).unwrap_or(0)
    }

    pub fn st_flags(&self, id: u32) -> u32 {
        self.extra(id).map(|e| e.st_flags).unwrap_or(0)
    }

    pub fn ext_flags(&self, id: u32) -> u32 {
        self.extra(id).map(|e| e.ext_flags).unwrap_or(0)
    }

    pub fn actionable(&self, id: u32) -> bool {
        self.nodes[id as usize].aux & AUX_ACTIONABLE != 0
    }

    /// 单独成节点、没移走的普通文件（kind 1）。是否跳过 HARDLINK_DUP、INSIDE_PACKAGE、DATALESS 等由调用方决定。
    pub fn file_nodes(&self) -> impl Iterator<Item = u32> + '_ {
        self.extras
            .iter()
            .map(|e| e.node)
            .filter(move |&id| self.nodes[id as usize].flags & F_REMOVED == 0)
    }

    /// `id` 是不是 `ancestor` 本身或者在它下面。
    pub fn is_under(&self, id: u32, ancestor: u32) -> bool {
        let mut cur = id;
        loop {
            if cur == ancestor {
                return true;
            }
            if cur < ancestor {
                return false;
            }
            let p = self.nodes[cur as usize].parent;
            if p == NONE {
                return false;
            }
            cur = p;
        }
    }

    /// 遍历空间里的完整路径（整个磁盘模式下还没经过 firmlink 映射）。
    pub(crate) fn walk_path(&self, id: u32) -> Vec<u8> {
        let mut chain: Vec<u32> = Vec::with_capacity(16);
        let mut cur = id;
        while cur != 0 {
            chain.push(cur);
            cur = self.nodes[cur as usize].parent;
            if cur == NONE {
                break;
            }
        }
        let mut out = self.walk_root.clone();
        for &c in chain.iter().rev() {
            out.push(b'/');
            out.extend_from_slice(self.name(c));
        }
        out
    }

    /// 用户看到的完整路径（原样字节；整个磁盘模式下已经按 firmlink 映射回 `/Users/...`）。
    pub fn path_bytes(&self, id: u32) -> Vec<u8> {
        let p = self.walk_path(id);
        if self.mode == Mode::Disk {
            walk::to_system_path(walk::firmlinks(), &p)
        } else {
            p
        }
    }

    pub fn path_of(&self, id: u32) -> PathBuf {
        PathBuf::from(OsStr::from_bytes(&self.path_bytes(id)))
    }

    /// 估算这棵树占用的内存（各个数组的容量）。
    pub fn memory_bytes(&self) -> u64 {
        (self.nodes.capacity() * std::mem::size_of::<Node>()
            + self.child_ids.capacity() * 4
            + self.ino.capacity() * 8
            + self.names.capacity()
            + self.extras.capacity() * std::mem::size_of::<FileExtra>()
            + self.walk_root.capacity()
            + self.home.capacity()) as u64
    }

    /// 按相对路径找节点（测试和命令行用）：从根往下逐级按名字匹配。
    pub fn lookup(&self, rel: &str) -> Option<u32> {
        let mut cur = 0u32;
        for comp in rel.split('/').filter(|c| !c.is_empty()) {
            cur = *self.children(cur).iter().find(|&&c| self.name(c) == comp.as_bytes())?;
        }
        Some(cur)
    }
}

// =====================================================================================
// 「能不能加入移走篮」的静态判断（不做 I/O）
// =====================================================================================

/// 只按节点种类、flags 和路径判断能不能加入移走篮（purpose = files），给 slice 的 actionable 位用。
/// 路径规则只有一份，在 `policy.rs`；这只是界面提示，真正的核对在 `gleam_trash_check`。
pub fn static_actionable(home: &[u8], path: &[u8], kind: u8, flags: u16) -> bool {
    matches!(kind, KIND_DIR | KIND_FILE | KIND_PACKAGE)
        && flags & (F_INSIDE_PACKAGE | F_MANAGED_LIBRARY | F_IN_TRASH | F_LOSSY_NAME | F_REMOVED | F_DATALESS) == 0
        && crate::policy::static_verdict(home, path)
}

// =====================================================================================
// 注册表
// =====================================================================================

/// 最多同时留几棵树；建第三棵时释放最旧的。
pub const MAX_LIVE: usize = 2;

struct Registry {
    next: u64,
    live: Vec<(u64, Arc<RwLock<Index>>)>,
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry { next: 1, live: Vec::new() });

fn registry() -> std::sync::MutexGuard<'static, Registry> {
    REGISTRY.lock().unwrap_or_else(|e| e.into_inner())
}

/// 登记一棵树，返回 (句柄, 因此被释放的旧句柄)。
pub fn register(idx: Index) -> (u64, Vec<u64>) {
    let mut dropped = Vec::new();
    let (h, released) = {
        let mut r = registry();
        let h = r.next;
        r.next += 1;
        r.live.push((h, Arc::new(RwLock::new(idx))));
        let mut released = Vec::new();
        while r.live.len() > MAX_LIVE {
            let (old, t) = r.live.remove(0);
            released.push(old);
            dropped.push(t);
        }
        (h, released)
    };
    drop(dropped); // 在锁外释放大数组
    (h, released)
}

pub fn get(handle: u64) -> Option<Arc<RwLock<Index>>> {
    registry().live.iter().find(|(h, _)| *h == handle).map(|(_, t)| t.clone())
}

/// 释放一棵树；句柄不存在时返回 false。
pub fn free(handle: u64) -> bool {
    let t = {
        let mut r = registry();
        let pos = r.live.iter().position(|(h, _)| *h == handle);
        pos.map(|p| r.live.remove(p))
    };
    t.is_some()
}

/// 当前登记着的句柄（从旧到新）。
pub fn handles() -> Vec<u64> {
    registry().live.iter().map(|(h, _)| *h).collect()
}

fn read(t: &RwLock<Index>) -> RwLockReadGuard<'_, Index> {
    t.read().unwrap_or_else(|e| e.into_inner())
}

fn write(t: &RwLock<Index>) -> RwLockWriteGuard<'_, Index> {
    t.write().unwrap_or_else(|e| e.into_inner())
}

/// 拿读锁访问一棵树；句柄不存在时返回 None。给 dupes 等模块用。
pub fn with<R>(handle: u64, f: impl FnOnce(&Index) -> R) -> Option<R> {
    let t = get(handle)?;
    let g = read(&t);
    Some(f(&g))
}

/// 拿写锁（relocate / evicted 用）。
pub(crate) fn with_mut<R>(handle: u64, f: impl FnOnce(&mut Index) -> R) -> Option<R> {
    let t = get(handle)?;
    let mut g = write(&t);
    Some(f(&mut g))
}

// =====================================================================================
// 测试用的假树
// =====================================================================================

/// [`Index::from_fake`] 的一项。路径相对于根，用 `/` 分隔；中间缺的文件夹自动补上。
#[derive(Clone, Debug, Default)]
pub struct FakeItem {
    pub path: String,
    pub kind: u8,
    pub bytes: u64,
    /// 汇总节点的文件数；文件默认 1。
    pub files: u64,
    pub len: u64,
    pub ino: u64,
    pub mtime: u32,
    pub added: u32,
    pub flags: u16,
    pub clone_id: u64,
}

impl FakeItem {
    pub fn file(path: &str, bytes: u64) -> FakeItem {
        FakeItem { path: path.into(), kind: KIND_FILE, bytes, files: 1, len: bytes, ..Default::default() }
    }

    pub fn dir(path: &str) -> FakeItem {
        FakeItem { path: path.into(), kind: KIND_DIR, ..Default::default() }
    }

    pub fn small(path: &str, bytes: u64, files: u64) -> FakeItem {
        FakeItem { path: path.into(), kind: KIND_SMALL, bytes, files, ..Default::default() }
    }

    pub fn with_ino(mut self, ino: u64) -> FakeItem {
        self.ino = ino;
        self
    }

    pub fn with_mtime(mut self, mtime: u32) -> FakeItem {
        self.mtime = mtime;
        self
    }

    pub fn with_flags(mut self, flags: u16) -> FakeItem {
        self.flags |= flags;
        self
    }

    pub fn with_kind(mut self, kind: u8) -> FakeItem {
        self.kind = kind;
        self
    }
}

impl Index {
    /// 不碰文件系统，直接由一组假条目建树（重影文件和基准测试用）。`root` 和 `home` 只用来拼路径和算 actionable。
    pub fn from_fake(root: &Path, home: &Path, items: &[FakeItem]) -> Index {
        build::from_fake(root, home, items)
    }
}

//! 收尾：把遍历得到的 [`RawNode`] 树变成紧凑的 [`Index`]。
//!
//! 1. 节点数超过预算时自底向上裁剪（门槛从 keep_dir_min 起翻倍），报告实际的 `floor`；
//! 2. 按名字排序做 BFS，重新编号，保证父节点 id 小于子节点；
//! 3. 硬链接：同一个 inode 的多链接大文件，编号最小的保留大小（废纸篓里的排在最后），其余 bytes=0 并打 HARDLINK_DUP；
//! 4. 倒序扫一遍，累加 bytes、files、最新 mtime 和 dom_type；
//! 5. 每个目录的 child_ids 按 bytes 从大到小排；
//! 6. 并行算每个节点的 actionable 位。

use super::node::*;
use super::{static_actionable, FakeItem, Index};
use crate::kinds;
use crate::walk::{self, BuildOptions, Kids, Mode, RawNode, RawTree, WalkStats};
use rayon::prelude::*;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// 默认的节点预算。约 60 万个节点、≈50 MB；这台 600 万条目的家目录按 1 MiB 门槛只留下约 18 万个。
pub const DEFAULT_NODE_BUDGET: u64 = 600_000;

fn sat32(v: u64) -> u32 {
    v.min(u32::MAX as u64) as u32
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

// ---------------------------------------------------------------------------------
// 1. 裁剪
// ---------------------------------------------------------------------------------

struct Frame {
    node: RawNode,
    pending: std::vec::IntoIter<RawNode>,
    done: Vec<RawNode>,
    depth: u32,
}

impl Frame {
    fn new(mut node: RawNode, depth: u32) -> Frame {
        let kids = node.children.take_vec();
        let cap = kids.len();
        Frame { node, pending: kids.into_iter(), done: Vec::with_capacity(cap), depth }
    }
}

/// 把 `t` 以下的文件和文件夹并进各自父目录的汇总节点（根和第一层不动；特殊叶子和多链接大文件不动）。迭代后序。
pub(crate) fn prune(root: &mut RawNode, t: u64) {
    let mut stack = vec![Frame::new(std::mem::take(root), 0)];
    loop {
        let top = stack.last_mut().expect("栈不会空");
        if let Some(child) = top.pending.next() {
            if child.children.is_empty() {
                top.done.push(child);
            } else {
                let d = top.depth + 1;
                stack.push(Frame::new(child, d));
            }
            continue;
        }
        let f = stack.pop().expect("栈不会空");
        let node = fold_children(f, t);
        match stack.last_mut() {
            Some(p) => p.done.push(node),
            None => {
                *root = node;
                return;
            }
        }
    }
}

fn fold_children(f: Frame, t: u64) -> RawNode {
    let Frame { mut node, done, depth, .. } = f;
    let mut bucket: Option<RawNode> = None;
    let mut hist = [0u64; kinds::TYPE_CLASSES];
    let mut kept: Vec<RawNode> = Vec::with_capacity(done.len());
    let bucket_flags = (node.flags & INHERITED) | if node.kind == KIND_PACKAGE { F_INSIDE_PACKAGE } else { 0 };
    for c in done {
        if c.kind == KIND_SMALL {
            hist[c.dom_type as usize] += c.bytes;
            match &mut bucket {
                None => bucket = Some(c),
                Some(b) => {
                    b.bytes += c.bytes;
                    b.files += c.files;
                    b.folded += c.folded;
                    b.mtime = b.mtime.max(c.mtime);
                    b.flags |= c.flags & F_MULTI_LINK;
                }
            }
            continue;
        }
        let foldable = depth >= 1
            && c.bytes < t
            && !c.is_special()
            && !c.special_inside
            && matches!(c.kind, KIND_DIR | KIND_FILE | KIND_PACKAGE)
            && !(c.kind == KIND_FILE && c.flags & F_MULTI_LINK != 0);
        if !foldable {
            kept.push(c);
            continue;
        }
        hist[c.effective_class() as usize] += c.bytes;
        let b = bucket.get_or_insert_with(|| RawNode { kind: KIND_SMALL, flags: bucket_flags, node_count: 1, ..Default::default() });
        b.bytes += c.bytes;
        b.files += c.files;
        b.mtime = b.mtime.max(c.mtime);
        if c.kind != KIND_FILE {
            b.folded += 1;
            if c.children.iter().any(|k| k.flags & F_MULTI_LINK != 0) {
                b.flags |= F_MULTI_LINK;
            }
        }
        if c.flags & F_HAS_DENIED != 0 {
            node.flags |= F_HAS_DENIED;
        }
    }
    let mut count = 1u64;
    for k in &kept {
        count += k.node_count;
    }
    if let Some(mut b) = bucket {
        b.dom_type = argmax(&hist);
        b.node_count = 1;
        count += 1;
        kept.push(b);
    }
    node.node_count = count;
    node.children = Kids(kept);
    node
}

// ---------------------------------------------------------------------------------
// 2–6. 编号、硬链接、累加、排序、actionable
// ---------------------------------------------------------------------------------

/// 收尾。`node_budget` 为 0 表示不裁剪。
pub fn finalize(raw: RawTree, node_budget: u64) -> Index {
    let RawTree { mut root, stats, cancelled, dev, root_path, home, mode, keep_file_min, keep_dir_min } = raw;
    let mut floor = keep_file_min;
    if node_budget > 0 && root.node_count > node_budget {
        let mut t = keep_dir_min.max(keep_file_min).max(4096);
        while root.node_count > node_budget && t < (1u64 << 50) {
            t = t.saturating_mul(2);
            prune(&mut root, t);
        }
        floor = floor.max(t);
    }
    let truncated = stats.truncated;
    let mut idx = flatten(root);
    idx.walk_root = root_path;
    idx.home = home;
    idx.mode = mode;
    idx.dev = dev;
    idx.floor = floor;
    idx.keep_file_min = keep_file_min;
    idx.truncated = truncated;
    idx.cancelled = cancelled;
    idx.stats = stats;
    resolve_hardlinks(&mut idx);
    roll_up(&mut idx);
    sort_children(&mut idx);
    mark_actionable(&mut idx);
    idx
}

fn flatten(root: RawNode) -> Index {
    let cap = root.node_count as usize;
    let mut nodes: Vec<Node> = Vec::with_capacity(cap);
    let mut ino: Vec<u64> = Vec::with_capacity(cap);
    let mut names: Vec<u8> = Vec::with_capacity(cap * 20);
    let mut extras: Vec<FileExtra> = Vec::new();
    let mut queue: VecDeque<(RawNode, u32)> = VecDeque::new();
    queue.push_back((root, NONE));
    let mut next_id: u64 = 1;
    while let Some((mut r, parent)) = queue.pop_front() {
        let id = nodes.len() as u32;
        let mut kids = r.children.take_vec();
        kids.sort_unstable_by(|a, b| a.name.cmp(&b.name).then(a.kind.cmp(&b.kind)));
        let name_off = names.len() as u32;
        let name_len = r.name.len().min(u16::MAX as usize);
        names.extend_from_slice(&r.name[..name_len]);
        let first = if kids.is_empty() {
            if r.kind == KIND_SMALL {
                r.folded
            } else {
                0
            }
        } else {
            next_id as u32
        };
        nodes.push(Node {
            bytes: r.bytes,
            files: sat32(r.files),
            parent,
            first,
            count: kids.len() as u32,
            name_off,
            mtime: r.mtime,
            name_len: name_len as u16,
            flags: r.flags,
            kind: r.kind,
            type_class: r.type_class,
            dom_type: r.dom_type,
            aux: 0,
        });
        ino.push(r.ino);
        if r.kind == KIND_FILE {
            extras.push(FileExtra {
                node: id,
                added: r.added,
                len: r.len,
                clone_id: r.clone_id,
                st_flags: r.st_flags,
                ext_flags: r.ext_flags,
            });
        }
        next_id += kids.len() as u64;
        for k in kids {
            queue.push_back((k, id));
        }
    }
    let n = nodes.len();
    nodes.shrink_to_fit();
    ino.shrink_to_fit();
    names.shrink_to_fit();
    extras.shrink_to_fit();
    Index {
        child_ids: (0..n as u32).collect(),
        nodes,
        ino,
        names,
        extras,
        walk_root: Vec::new(),
        home: Vec::new(),
        mode: Mode::Folder,
        dev: 0,
        generation: 1,
        truncated: false,
        floor: 0,
        keep_file_min: 0,
        stats: WalkStats::default(),
        cancelled: false,
        forgotten: Default::default(),
        last_used: Mutex::new(HashMap::new()),
    }
}

/// ≥ keep_file_min 的多链接文件：同一个 inode 的所有节点里，编号最小的保留大小（编号是按名字排序的 BFS 编号，结果确定）。
/// 废纸篓里的排在最后：别处还有一份时，清倒也腾不出它，不能记在废纸篓名下。
fn resolve_hardlinks(idx: &mut Index) {
    let mut multi: Vec<(u64, bool, u32)> = idx
        .extras
        .iter()
        .map(|e| e.node)
        .filter(|&id| idx.nodes[id as usize].flags & F_MULTI_LINK != 0)
        .map(|id| (idx.ino[id as usize], idx.nodes[id as usize].flags & F_IN_TRASH != 0, id))
        .collect();
    if multi.len() < 2 {
        return;
    }
    multi.sort_unstable();
    let mut i = 0;
    while i < multi.len() {
        let mut j = i + 1;
        while j < multi.len() && multi[j].0 == multi[i].0 {
            let n = &mut idx.nodes[multi[j].2 as usize];
            n.bytes = 0;
            n.flags |= F_HARDLINK_DUP;
            j += 1;
        }
        i = j;
    }
}

/// 倒序累加：父节点 id 一定小于子节点，所以处理到某个节点时它的子节点都已经算好了。
fn roll_up(idx: &mut Index) {
    let n = idx.nodes.len();
    let mut files: Vec<u64> = idx.nodes.iter().map(|x| x.files as u64).collect();
    for id in (0..n).rev() {
        let node = idx.nodes[id];
        if node.count == 0 || node.kind == KIND_SMALL {
            continue;
        }
        let (first, count) = (node.first as usize, node.count as usize);
        let mut bytes = 0u64;
        let mut f = 0u64;
        let mut mtime = node.mtime;
        let mut denied = false;
        let mut hist = [0u64; kinds::TYPE_CLASSES];
        for c in first..first + count {
            let cn = &idx.nodes[c];
            bytes += cn.bytes;
            f += files[c];
            mtime = mtime.max(cn.mtime);
            denied |= cn.kind == KIND_DENIED || cn.flags & F_HAS_DENIED != 0;
            let class = match cn.kind {
                KIND_FILE => cn.type_class,
                _ if cn.type_class != 0 => cn.type_class,
                _ => cn.dom_type,
            };
            hist[class as usize] += cn.bytes;
        }
        files[id] = f;
        let x = &mut idx.nodes[id];
        x.bytes = bytes;
        x.files = sat32(f);
        x.mtime = mtime;
        if denied {
            x.flags |= F_HAS_DENIED;
        }
        x.dom_type = if x.type_class != 0 { x.type_class } else { argmax(&hist) };
    }
}

fn sort_children(idx: &mut Index) {
    let Index { nodes, child_ids, .. } = idx;
    for n in nodes.iter() {
        if n.count > 1 && n.kind != KIND_SMALL {
            let r = &mut child_ids[n.first as usize..(n.first + n.count) as usize];
            r.sort_unstable_by(|&a, &b| nodes[b as usize].bytes.cmp(&nodes[a as usize].bytes).then(a.cmp(&b)));
        }
    }
}

/// 只给一个父节点的子节点重新排序（relocate / evicted 之后用）。
pub(crate) fn resort_children_of(idx: &mut Index, id: u32) {
    let Index { nodes, child_ids, .. } = idx;
    let n = nodes[id as usize];
    if n.count > 1 && n.kind != KIND_SMALL {
        let r = &mut child_ids[n.first as usize..(n.first + n.count) as usize];
        r.sort_unstable_by(|&a, &b| nodes[b as usize].bytes.cmp(&nodes[a as usize].bytes).then(a.cmp(&b)));
    }
}

fn mark_actionable(idx: &mut Index) {
    let n = idx.nodes.len() as u32;
    let acts: Vec<bool> = {
        let idx_ref: &Index = idx;
        walk::pool().install(|| {
            (0..n)
                .into_par_iter()
                .with_min_len(512)
                .map(|id| {
                    let node = &idx_ref.nodes[id as usize];
                    if !matches!(node.kind, KIND_DIR | KIND_FILE | KIND_PACKAGE) {
                        return false;
                    }
                    let path = idx_ref.path_bytes(id);
                    static_actionable(&idx_ref.home, &path, node.kind, node.flags)
                })
                .collect()
        })
    };
    for (node, a) in idx.nodes.iter_mut().zip(acts) {
        if a {
            node.aux |= AUX_ACTIONABLE;
        }
    }
}

// ---------------------------------------------------------------------------------
// 假树
// ---------------------------------------------------------------------------------

pub(crate) fn from_fake(root: &Path, home: &Path, items: &[FakeItem]) -> Index {
    struct F {
        name: Vec<u8>,
        parent: usize,
        item: Option<usize>,
        smalls: Vec<usize>,
    }
    let mut arena: Vec<F> = vec![F { name: root.as_os_str().as_bytes().to_vec(), parent: usize::MAX, item: None, smalls: Vec::new() }];
    let mut map: HashMap<(usize, Vec<u8>), usize> = HashMap::new();
    for (ii, it) in items.iter().enumerate() {
        let comps: Vec<&str> = it.path.split('/').filter(|c| !c.is_empty()).collect();
        let mut cur = 0usize;
        for (k, c) in comps.iter().enumerate() {
            let key = (cur, c.as_bytes().to_vec());
            let next = match map.get(&key) {
                Some(&x) => x,
                None => {
                    arena.push(F { name: c.as_bytes().to_vec(), parent: cur, item: None, smalls: Vec::new() });
                    let x = arena.len() - 1;
                    map.insert(key, x);
                    x
                }
            };
            cur = next;
            if k + 1 == comps.len() && it.kind != KIND_SMALL {
                arena[cur].item = Some(ii);
            }
        }
        if it.kind == KIND_SMALL {
            arena[cur].smalls.push(ii);
        }
    }
    drop(map);
    let mut built: Vec<Vec<RawNode>> = (0..arena.len()).map(|_| Vec::new()).collect();
    let mut root_node: Option<RawNode> = None;
    for i in (0..arena.len()).rev() {
        let f = &arena[i];
        let mut kids = std::mem::take(&mut built[i]);
        for &si in &f.smalls {
            let it = &items[si];
            kids.push(RawNode {
                kind: KIND_SMALL,
                bytes: it.bytes,
                files: it.files,
                mtime: it.mtime,
                flags: it.flags,
                node_count: 1,
                ..Default::default()
            });
        }
        let it = f.item.map(|x| &items[x]);
        let kind = it.map(|x| x.kind).unwrap_or(KIND_DIR);
        let is_dir = kind != KIND_FILE;
        let mut special = false;
        let mut count = 1u64;
        for k in &kids {
            special |= k.special_inside || k.is_special() || (k.kind == KIND_FILE && k.flags & F_MULTI_LINK != 0);
            count += k.node_count;
        }
        let node = RawNode {
            name: f.name.clone().into(),
            children: Kids(kids),
            bytes: it.map(|x| x.bytes).unwrap_or(0),
            files: it.map(|x| if x.kind == KIND_FILE { x.files.max(1) } else { x.files }).unwrap_or(0),
            ino: it.map(|x| x.ino).unwrap_or(i as u64 + 1_000_000),
            len: it.map(|x| if x.len > 0 { x.len } else { x.bytes }).unwrap_or(0),
            clone_id: it.map(|x| x.clone_id).unwrap_or(0),
            node_count: count,
            mtime: it.map(|x| x.mtime).unwrap_or(0),
            added: it.map(|x| x.added).unwrap_or(0),
            flags: it.map(|x| x.flags).unwrap_or(0) | if kind == KIND_PACKAGE { F_PACKAGE } else { 0 },
            kind,
            type_class: kinds::type_class(&f.name, is_dir),
            special_inside: special,
            ..Default::default()
        };
        if i == 0 {
            root_node = Some(node);
        } else {
            built[f.parent].push(node);
        }
    }
    // 包里面的东西：标 INSIDE_PACKAGE（真实遍历时由 walk 继承）。
    let mut root_node = root_node.expect("至少有根");
    mark_inside_packages(&mut root_node);
    let raw = RawTree {
        root: root_node,
        stats: WalkStats::default(),
        cancelled: false,
        dev: 1,
        root_path: root.as_os_str().as_bytes().to_vec(),
        home: home.as_os_str().as_bytes().to_vec(),
        mode: Mode::Folder,
        keep_file_min: 1 << 20,
        keep_dir_min: 1 << 20,
    };
    finalize(raw, 0)
}

fn mark_inside_packages(root: &mut RawNode) {
    let mut stack: Vec<(&mut RawNode, u16)> = vec![(root, 0)];
    while let Some((n, inherit)) = stack.pop() {
        n.flags |= inherit;
        let next = (n.flags & INHERITED) | if n.kind == KIND_PACKAGE { F_INSIDE_PACKAGE } else { 0 };
        for c in n.children.iter_mut() {
            stack.push((c, next));
        }
    }
}

// ---------------------------------------------------------------------------------
// JSON 入口（FFI 和命令行共用）
// ---------------------------------------------------------------------------------

/// `gleam_index_build` 的输入。带 † 的可以不写。
#[derive(Debug, Default, Deserialize)]
pub struct BuildRequest {
    pub root: Option<String>,
    pub home: Option<String>,
    #[serde(default)]
    pub mode: Option<Mode>,
    pub job: Option<u64>,
    pub keep_file_min: Option<u64>,
    /// † 子树小于它的文件夹并进汇总，默认等于 keep_file_min。
    pub keep_dir_min: Option<u64>,
    pub max_nodes: Option<u64>,
    /// † 节点数超过它时自底向上裁剪，默认 600000；0 表示不裁剪。
    pub node_budget: Option<u64>,
    #[serde(default)]
    pub locked_roots: Vec<String>,
    #[serde(default)]
    pub skip_cloud: bool,
    /// † 线程数（只给基准测试用）。
    pub threads: Option<usize>,
    /// † 进度事件里每个一级文件夹带几个二级文件夹，默认 8。
    pub live_kids: Option<usize>,
    /// † 进度事件的间隔（毫秒），默认 33。
    pub progress_ms: Option<u64>,
    /// † 取消时仍然建树并返回句柄（`cancelled: true`，没扫完的目录带 TRUNCATED_HERE）。默认 false：取消时不返回句柄。
    #[serde(default)]
    pub keep_partial: bool,
    /// † 测试用：强制走 readdir 退路。
    #[serde(default)]
    pub force_readdir: bool,
}

impl BuildRequest {
    pub fn options(&self) -> Result<(BuildOptions, u64), String> {
        let root = self.root.as_deref().filter(|r| !r.is_empty()).ok_or("缺少 root")?;
        let root = PathBuf::from(root);
        if !root.is_absolute() {
            return Err(format!("root 必须是绝对路径：{}", root.display()));
        }
        let mode = self.mode.unwrap_or(Mode::Home);
        let home = self.home.as_ref().map(PathBuf::from).unwrap_or_else(crate::util::home_dir);
        if mode == Mode::Home {
            crate::util::check_home(&home)?;
        } else if !home.is_absolute() {
            return Err(format!("home 必须是绝对路径：{}", home.display()));
        }
        let keep_file_min = self.keep_file_min.unwrap_or(1 << 20).max(1);
        let mut o = BuildOptions::new(root);
        o.home = home;
        o.mode = mode;
        o.keep_file_min = keep_file_min;
        o.keep_dir_min = self.keep_dir_min.unwrap_or(keep_file_min);
        o.max_nodes = self.max_nodes.unwrap_or(3_000_000).max(16);
        o.locked_roots = self.locked_roots.iter().map(PathBuf::from).collect();
        o.skip_cloud = self.skip_cloud;
        o.threads = self.threads;
        o.live_kids = self.live_kids.unwrap_or(8).min(64);
        o.progress_interval = Duration::from_millis(self.progress_ms.unwrap_or(33).clamp(5, 5000));
        o.force_readdir = self.force_readdir;
        Ok((o, self.node_budget.unwrap_or(DEFAULT_NODE_BUDGET)))
    }
}

/// 建树并登记，返回 `gleam_index_build` 的输出 JSON。
pub fn run(req: &BuildRequest, cancel: &AtomicBool, emit: &(dyn Fn(Value) + Sync)) -> Result<Value, String> {
    let t0 = Instant::now();
    let (opts, budget) = req.options()?;
    let raw = walk::build(&opts, cancel, emit)?;
    let walk_ms = t0.elapsed().as_millis() as u64;
    let cancelled = raw.cancelled;
    let stats = raw.stats.clone();
    let display_root = if raw.mode == Mode::Disk { walk::to_system_path(walk::firmlinks(), &raw.root_path) } else { raw.root_path.clone() };
    let mut out = json!({
        "root": String::from_utf8_lossy(&display_root),
        "mode": opts.mode,
        "files": stats.files,
        "dirs": stats.dirs,
        "entries": stats.entries,
        "symlinks": stats.symlinks,
        "denied": stats.denied,
        "locked": stats.locked.iter().map(|p| json!({"path": p, "reason": "tcc"})).collect::<Vec<_>>(),
        "dataless": stats.dataless_files + stats.dataless_dirs,
        "dataless_logical": stats.dataless_logical,
        "mounts": stats.mounts,
        "errors": stats.errors,
        "purgeable_bytes": stats.purgeable_bytes,
        "volume_total": stats.volume_total,
        "volume_free": stats.volume_free,
        "walk_ms": walk_ms,
        "cancelled": cancelled,
        "threads": opts.threads.unwrap_or_else(|| walk::pool().current_num_threads()),
    });
    if cancelled && !req.keep_partial {
        drop(raw);
        out["handle"] = Value::Null;
        out["bytes"] = json!(stats.bytes);
        out["truncated"] = json!(true);
        out["elapsed_ms"] = json!(t0.elapsed().as_millis() as u64);
        return Ok(out);
    }
    let t1 = Instant::now();
    let idx = finalize(raw, budget);
    let finalize_ms = t1.elapsed().as_millis() as u64;
    let summary = json!({
        "bytes": idx.nodes[0].bytes,
        "nodes": idx.nodes.len(),
        "truncated": idx.truncated || cancelled,
        "floor": idx.floor,
        "memory_bytes": idx.memory_bytes(),
        "generation": idx.generation,
    });
    let (handle, released) = super::register(idx);
    for (k, v) in summary.as_object().unwrap() {
        out[k] = v.clone();
    }
    out["handle"] = json!(handle);
    out["released"] = json!(released);
    out["finalize_ms"] = json!(finalize_ms);
    out["elapsed_ms"] = json!(t0.elapsed().as_millis() as u64);
    out["partial"] = json!(cancelled);
    Ok(out)
}

//! `q:"relocate"`：东西换了地方，树跟着改。移到废纸篓、放回、清理、清倒，都是同一件事：从 `from` 离开，到 `to` 出现。
//!
//! 界面上各页的数字都从这棵树来，所以只有这一处改它，而且按路径认，不按节点编号：
//! 在别的页面移走的、重新扫描之前勾的、小到没有自己节点的，都能算对。
//!
//! - 家目录里的废纸篓也在树上。移进去的东西还占着地方，根的大小不变，只是从原来的文件夹挪到 `.Trash` 下面；
//!   清倒之后（没有 `to`）才变小。只扫了一个文件夹、废纸篓不在里面时，移走就是变小。
//! - 有自己节点的：原来的节点打 REMOVED，子树抄一份挂到新的位置（编号只往后加，父节点的编号仍然小于子节点）。
//!   放回时原来的节点直接恢复，编号不变。
//! - 小于门槛、并在「小文件」汇总里的：从那个汇总里减，加到新位置的汇总里。
//! - 扫描之后才出现的：离开时什么也不用减，到了新位置照样加上。
//! - 硬链接的大小只记在一个节点上。记着大小的那个走了，由还在的另一个接着记；废纸篓里的排在最后，
//!   这样「清倒能腾出多少」里没有别处还留着的。
//!
//! 同一件事说两遍，结果不变（小文件除外：它们没有名字可认）。

use super::build::resort_children_of;
use super::node::*;
use super::query::lossy;
use super::{static_actionable, with, with_mut, Index};
use crate::kinds;
use crate::walk::{self, Mode};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;

/// 换了地方的一项。路径是用户看到的那种。
#[derive(Clone, Debug, Default, Deserialize)]
pub struct Moved {
    /// 从哪里离开。没有 = 只是到了新地方。
    pub from: Option<String>,
    /// 到了哪里。没有、或者不在扫描范围里 = 从树上消失（清理、清倒）。
    pub to: Option<String>,
    /// 0 = 不知道。
    #[serde(default)]
    pub ino: u64,
    /// 现在占多大（已分配）。没有就用树上的数字。
    pub bytes: Option<u64>,
    #[serde(default)]
    pub files: u64,
    #[serde(default)]
    pub dir: bool,
}

/// 大小差这么一点就当没变：访达写个 .DS_Store 不值得把整棵子树重来。
const SAME: u64 = 1 << 20;

/// 每个文件夹里按名字找子节点。几千项从同一个文件夹离开时，不能每一项都把它的子节点数一遍。
#[derive(Default)]
struct Names {
    map: HashMap<u32, HashMap<Vec<u8>, Vec<u32>>>,
    /// 这一轮新加的子节点，最后一起并进 `child_ids`。
    added: HashMap<u32, Vec<u32>>,
}

/// 离开时从树上带走了什么。
#[derive(Clone, Copy, Debug, Default)]
struct Left {
    node: Option<u32>,
    bytes: u64,
    files: u32,
}

struct Relocator<'a> {
    t: &'a mut Index,
    names: Names,
    touched: HashSet<u32>,
    /// 多链接的大文件：inode → 节点。用到才建。
    links: Option<HashMap<u64, Vec<u32>>>,
    /// 走掉的小文件里有硬链接：别处可能还有一份，减掉的大小不一定都腾出来了。
    unsure: bool,
}

impl Relocator<'_> {
    fn kids(&mut self, id: u32) -> &mut HashMap<Vec<u8>, Vec<u32>> {
        let t = &*self.t;
        self.names.map.entry(id).or_insert_with(|| {
            let mut m: HashMap<Vec<u8>, Vec<u32>> = HashMap::with_capacity(t.children(id).len());
            for &c in t.children(id) {
                if t.kind(c) != KIND_SMALL {
                    m.entry(t.name(c).to_vec()).or_default().push(c);
                }
            }
            m
        })
    }

    fn live(&self, id: u32) -> bool {
        self.t.nodes[id as usize].flags & F_REMOVED == 0
    }

    /// 还在的那个子节点。
    fn child(&mut self, parent: u32, name: &[u8]) -> Option<u32> {
        let ids = self.kids(parent).get(name)?.clone();
        ids.into_iter().find(|&c| self.live(c))
    }

    /// 沿着路径往下走到最深的、还在的节点；第二个数是走完了几级。
    fn deepest(&mut self, rel: &[Vec<u8>]) -> (u32, usize) {
        let mut cur = 0u32;
        for (i, name) in rel.iter().enumerate() {
            match self.child(cur, name) {
                Some(c) => cur = c,
                None => return (cur, i),
            }
        }
        (cur, rel.len())
    }

    /// 给一个节点和它的祖先加（或减）大小。
    fn bump(&mut self, id: u32, bytes: i64, files: i64) {
        let mut p = id;
        while p != NONE {
            let n = &mut self.t.nodes[p as usize];
            n.bytes = n.bytes.saturating_add_signed(bytes);
            n.files = (n.files as i64 + files).clamp(0, u32::MAX as i64) as u32;
            self.touched.insert(p);
            p = n.parent;
        }
    }

    fn bucket(&self, dir: u32) -> Option<u32> {
        let small = |&c: &u32| self.t.kind(c) == KIND_SMALL && self.live(c);
        self.t.children(dir).iter().copied().find(small).or_else(|| self.names.added.get(&dir)?.iter().copied().find(small))
    }

    /// 能放东西的文件夹。读不了的废纸篓（没有完全磁盘访问权限）也收，大小直接记在它自己身上。
    fn holds(&self, id: u32) -> bool {
        matches!(self.t.kind(id), KIND_DIR | KIND_PACKAGE)
    }

    // ---------------------------------------------------------------- 离开

    fn leave(&mut self, path: &[u8], m: &Moved) -> Left {
        let Some(rel) = relative(self.t, path) else { return Left::default() };
        let (at, depth) = self.deepest(&rel);
        if depth == rel.len() {
            if at == 0 {
                return Left::default(); // 不会移走根
            }
            let n = self.t.nodes[at as usize];
            // 这个文件夹是放回大文件时补上的（见 ensure_dirs），里面别的小文件还记在上一级的汇总里
            if self.patched(at) && m.bytes.is_some_and(|b| b > n.bytes) {
                let (b, f) = (m.bytes.unwrap_or(0) - n.bytes, m.files.saturating_sub(n.files as u64));
                self.take_small(n.parent, b, f);
            }
            self.remove(at);
            return Left { node: Some(at), bytes: n.bytes, files: n.files };
        }
        // 没有自己的节点。已经走过一次的不再减。
        let gone = self.kids(at).get(&rel[depth]).is_some_and(|v| !v.is_empty());
        let want = m.bytes.unwrap_or(0);
        if gone || want == 0 {
            return Left::default();
        }
        if !self.holds(at) {
            let have = self.t.bytes(at).min(want);
            self.bump(at, -(have as i64), -(m.files.max(1) as i64));
            return Left { node: None, bytes: have, files: m.files as u32 };
        }
        // 够大的文件要是扫描时就在，一定有自己的节点：没有就是后来才出现的，树上从来没算过它。
        if want >= self.t.floor {
            return Left::default();
        }
        self.take_small(at, want, m.files.max(1))
    }

    /// 从一个文件夹的「小文件」汇总里减掉。
    fn take_small(&mut self, dir: u32, bytes: u64, files: u64) -> Left {
        let Some(b) = self.bucket(dir) else { return Left::default() };
        let (have, files) = (self.t.bytes(b).min(bytes), (self.t.files(b) as u64).min(files));
        self.unsure |= self.t.flags(b) & F_MULTI_LINK != 0;
        self.bump(b, -(have as i64), -(files as i64));
        Left { node: None, bytes: have, files: files as u32 }
    }

    fn patched(&self, id: u32) -> bool {
        id != 0 && self.t.ino(id) == 0 && self.holds(id)
    }

    /// 打 REMOVED（连同整棵子树），从祖先上减掉。
    fn remove(&mut self, id: u32) {
        let mut linked: Vec<u32> = Vec::new();
        let mut stack = vec![id];
        while let Some(x) = stack.pop() {
            let n = &mut self.t.nodes[x as usize];
            if n.flags & F_REMOVED != 0 {
                continue; // 它自己早就走了
            }
            n.flags |= F_REMOVED;
            if n.flags & F_MULTI_LINK != 0 {
                if n.kind == KIND_FILE {
                    if n.bytes > 0 {
                        linked.push(x);
                    }
                } else {
                    self.unsure = true;
                }
            }
            stack.extend_from_slice(self.t.children(x));
            if let Some(v) = self.names.added.get(&x) {
                stack.extend_from_slice(v);
            }
        }
        self.t.forgotten.insert(id);
        let n = self.t.nodes[id as usize];
        self.bump(n.parent, -(n.bytes as i64), -(n.files as i64));
        for x in linked {
            if let Some(to) = self.other_link(x, false) {
                self.hand_over(x, to);
            }
        }
    }

    /// 同一个 inode 还在的另一个链接。`trashed`：只要废纸篓里正记着大小的那个；否则先挑不在废纸篓里的。
    fn other_link(&mut self, id: u32, trashed: bool) -> Option<u32> {
        let t = &*self.t;
        let links = self.links.get_or_insert_with(|| {
            let mut m: HashMap<u64, Vec<u32>> = HashMap::new();
            for e in &t.extras {
                if t.flags(e.node) & F_MULTI_LINK != 0 {
                    m.entry(t.ino(e.node)).or_default().push(e.node);
                }
            }
            m
        });
        let in_trash = |x: u32| t.flags(x) & F_IN_TRASH != 0;
        let live = links.get(&t.ino(id))?.iter().copied().filter(|&x| x != id && t.flags(x) & F_REMOVED == 0);
        if trashed {
            live.into_iter().find(|&x| in_trash(x) && t.bytes(x) > 0)
        } else {
            live.min_by_key(|&x| (in_trash(x), x))
        }
    }

    /// 硬链接的大小从 `from` 交给 `to`。`from` 从此是「重复的」：走掉的那个放回来也不再算第二遍，所以放回时不用反过来做。
    fn hand_over(&mut self, from: u32, to: u32) {
        let b = self.t.bytes(from);
        self.t.nodes[from as usize].flags |= F_HARDLINK_DUP;
        self.t.nodes[to as usize].flags &= !F_HARDLINK_DUP;
        self.bump(to, b as i64, 0);
        // 已经走掉的只减到它走掉的那一级：再往上早就减过了
        let mut p = from;
        while p != NONE {
            let n = &mut self.t.nodes[p as usize];
            n.bytes = n.bytes.saturating_sub(b);
            self.touched.insert(p);
            if self.t.forgotten.contains(&p) {
                break;
            }
            p = self.t.nodes[p as usize].parent;
        }
    }

    /// 从废纸篓回到了原处的硬链接：大小由它记着，清倒废纸篓腾不出这一份。
    fn take_back(&mut self, top: u32) {
        let mut stack = vec![top];
        while let Some(x) = stack.pop() {
            let f = self.t.flags(x);
            if self.t.kind(x) == KIND_FILE && f & (F_HARDLINK_DUP | F_IN_TRASH) == F_HARDLINK_DUP {
                if let Some(from) = self.other_link(x, true) {
                    self.hand_over(from, x);
                }
            }
            stack.extend(self.t.children(x).iter().copied().filter(|&c| self.live(c)));
        }
    }

    // ---------------------------------------------------------------- 到达

    fn arrive(&mut self, path: &[u8], m: &Moved, left: Left) {
        let Some(rel) = relative(self.t, path) else { return };
        let Some((name, dirs)) = rel.split_last() else { return };
        let bytes = m.bytes.unwrap_or(left.bytes);
        let files = m.files.max(left.files as u64).max(1);
        let (deep, depth) = self.deepest(dirs);
        if left.node.is_none() && bytes < self.t.floor && depth < dirs.len() && self.holds(deep) {
            return self.add_small(deep, bytes, files); // 它的文件夹本来就小到没有自己的节点
        }
        let dir = self.ensure_dirs(dirs);
        if !self.holds(dir) {
            self.bump(dir, bytes as i64, files as i64);
            return;
        }
        let there = self.kids(dir).get(name).cloned().unwrap_or_default();
        if let Some(c) = there.iter().copied().find(|&c| self.live(c)) {
            if m.ino == 0 || self.t.ino(c) == m.ino {
                return; // 已经在这里了（边扫边移：新的树上就是移完的样子）
            }
            self.remove(c); // 同一个位置只能有一个：树上那个是旧的
        }
        // 原来就在这里：恢复原来的节点
        let back = there.iter().copied().find(|&c| {
            !self.live(c) && self.t.forgotten.contains(&c) && (m.ino == 0 || self.t.ino(c) == m.ino) && self.same_size(c, m)
        });
        if let Some(c) = back {
            self.restore(c);
            self.take_back(c);
            return;
        }
        match left.node {
            Some(src) if self.same_size(src, m) => {
                let id = self.copy(src, dir, name, m);
                self.take_back(id);
            }
            // 文件夹扫描之后变大了：子树照抄，多出来的记在它的「小文件」里
            Some(src) if self.t.kind(src) != KIND_FILE && bytes > self.t.bytes(src) => {
                let extra = bytes - self.t.bytes(src);
                let more = files.saturating_sub(self.t.files(src) as u64);
                let id = self.copy(src, dir, name, m);
                self.add_small(id, extra, more);
            }
            None if bytes < self.t.floor => self.add_small(dir, bytes, files),
            // 扫描之后才出现的，或者变小了很多的文件夹：里面有什么不清楚，只记总数（点进去时现场读）
            _ if m.dir => {
                let id = self.append(dir, name, KIND_DIR, m.ino);
                self.add_small(id, bytes, files);
            }
            _ => {
                let id = self.append(dir, name, KIND_FILE, m.ino);
                self.bump(id, bytes as i64, 1);
                self.t.extras.last_mut().expect("刚加的").len = bytes;
            }
        }
    }

    /// 树上的大小和现在量的一样（文件夹差一点点也算）。里面有硬链接时没法比，相信树上的。
    fn same_size(&self, id: u32, m: &Moved) -> bool {
        let Some(want) = m.bytes else { return true };
        let have = self.t.bytes(id);
        if have == want {
            return true;
        }
        if self.t.kind(id) == KIND_FILE {
            return self.t.flags(id) & F_MULTI_LINK != 0;
        }
        !self.patched(id) && (have.abs_diff(want) < SAME || self.has_links(id))
    }

    fn has_links(&self, id: u32) -> bool {
        let mut stack = vec![id];
        while let Some(x) = stack.pop() {
            if self.t.flags(x) & F_MULTI_LINK != 0 {
                return true;
            }
            stack.extend_from_slice(self.t.children(x));
        }
        false
    }

    /// 去掉 REMOVED，把大小加回祖先。它下面单独走掉、还没回来的仍然是走掉的。
    fn restore(&mut self, id: u32) {
        self.t.forgotten.remove(&id);
        let mut stack = vec![id];
        while let Some(x) = stack.pop() {
            self.t.nodes[x as usize].flags &= !F_REMOVED;
            stack.extend(self.t.children(x).iter().copied().filter(|c| !self.t.forgotten.contains(c)));
        }
        let n = self.t.nodes[id as usize];
        self.bump(n.parent, n.bytes as i64, n.files as i64);
    }

    /// 路径上缺的文件夹补上（`.Trash` 太小时在树上没有自己的节点）。中间是读不了的地方时，停在那一级。
    fn ensure_dirs(&mut self, dirs: &[Vec<u8>]) -> u32 {
        let (mut cur, depth) = self.deepest(dirs);
        for name in &dirs[depth..] {
            if !self.holds(cur) {
                break;
            }
            cur = self.append(cur, name, KIND_DIR, 0);
        }
        cur
    }

    fn add_small(&mut self, dir: u32, bytes: u64, files: u64) {
        let b = match self.bucket(dir) {
            Some(b) => b,
            None => self.append(dir, b"", KIND_SMALL, 0),
        };
        self.bump(b, bytes as i64, files as i64);
    }

    /// 在末尾加一个空的节点；大小由调用的人用 [`Self::bump`] 从它往上加。
    fn append(&mut self, parent: u32, name: &[u8], kind: u8, ino: u64) -> u32 {
        let id = self.t.nodes.len() as u32;
        let p = self.t.nodes[parent as usize];
        let mut flags = p.flags & INHERITED;
        if p.kind == KIND_PACKAGE {
            flags |= F_INSIDE_PACKAGE;
        }
        let is_dir = matches!(kind, KIND_DIR | KIND_PACKAGE);
        let kind = if is_dir && kinds::is_package_dir(name, 0) { KIND_PACKAGE } else { kind };
        if kind == KIND_PACKAGE {
            flags |= F_PACKAGE;
        }
        let name_off = self.t.names.len() as u32;
        self.t.names.extend_from_slice(name);
        let class = if kind == KIND_SMALL { 0 } else { kinds::type_class(name, is_dir) };
        self.t.nodes.push(Node {
            parent,
            name_off,
            name_len: name.len().min(u16::MAX as usize) as u16,
            flags,
            kind,
            type_class: class,
            dom_type: class,
            mtime: p.mtime,
            ..Default::default()
        });
        self.t.ino.push(ino);
        if kind == KIND_FILE {
            self.t.extras.push(FileExtra { node: id, ..Default::default() });
        }
        self.hook(parent, name, id);
        let path = self.t.path_bytes(id);
        if is_dir && path == trash_path(self.t) {
            self.t.nodes[id as usize].flags |= F_IN_TRASH | F_SMART_ROOT;
        }
        self.judge(id, &path);
        id
    }

    fn hook(&mut self, parent: u32, name: &[u8], id: u32) {
        self.kids(parent);
        if self.t.kind(id) != KIND_SMALL {
            self.kids(parent).entry(name.to_vec()).or_default().push(id);
        }
        self.names.added.entry(parent).or_default().push(id);
        self.touched.insert(parent);
    }

    fn judge(&mut self, id: u32, path: &[u8]) {
        let n = self.t.nodes[id as usize];
        let ok = static_actionable(&self.t.home, path, n.kind, n.flags);
        let aux = &mut self.t.nodes[id as usize].aux;
        *aux = if ok { *aux | AUX_ACTIONABLE } else { *aux & !AUX_ACTIONABLE };
    }

    /// 把 `src` 的整棵子树抄一份，挂到 `dir` 下面叫 `name`，大小加到祖先上。单独走掉的部分不抄。
    fn copy(&mut self, src: u32, dir: u32, name: &[u8], m: &Moved) -> u32 {
        let p = self.t.nodes[dir as usize];
        let place = p.flags & (F_IN_TRASH | F_CLOUD);
        let top = self.t.nodes.len() as u32;
        // 一层一层抄：同一个父节点的子节点编号相连，可以直接在 child_ids 里占一段
        let mut order: Vec<(u32, u32)> = vec![(src, dir)];
        let mut i = 0;
        while i < order.len() {
            let (from, parent) = order[i];
            let id = top + i as u32;
            i += 1;
            let mut n = self.t.nodes[from as usize];
            n.flags = n.flags & !(F_REMOVED | F_IN_TRASH | F_CLOUD | F_SMART_ROOT) | place;
            n.parent = parent;
            let kids: Vec<u32> = if n.kind == KIND_SMALL {
                Vec::new()
            } else {
                let own = |c: &u32| *c == src || !self.t.forgotten.contains(c);
                let more = self.names.added.get(&from).map(Vec::as_slice).unwrap_or(&[]);
                self.t.children(from).iter().chain(more).copied().filter(own).collect()
            };
            if n.kind != KIND_SMALL {
                n.first = self.t.child_ids.len() as u32;
                n.count = kids.len() as u32;
                for c in kids {
                    self.t.child_ids.push(top + order.len() as u32);
                    order.push((c, id));
                }
                self.touched.insert(id); // 刚交出过硬链接的，次序可能已经变了
            }
            if from == src {
                n.name_off = self.t.names.len() as u32;
                n.name_len = name.len().min(u16::MAX as usize) as u16;
                self.t.names.extend_from_slice(name);
            }
            self.t.nodes.push(n);
            let ino = self.t.ino[from as usize];
            self.t.ino.push(if from == src && m.ino != 0 { m.ino } else { ino });
            if let Some(e) = self.t.extra(from).copied() {
                self.t.extras.push(FileExtra { node: id, ..e });
                if let Some(l) = self.links.as_mut().filter(|_| n.flags & F_MULTI_LINK != 0) {
                    l.entry(ino).or_default().push(id);
                }
            }
        }
        for id in top..self.t.nodes.len() as u32 {
            // 废纸篓里的一律不能再加入移走篮，不用拼路径
            let path = if place & F_IN_TRASH != 0 { Vec::new() } else { self.t.path_bytes(id) };
            self.judge(id, &path);
        }
        self.hook(dir, name, top);
        let n = self.t.nodes[top as usize];
        self.bump(dir, n.bytes as i64, n.files as i64);
        top
    }

    // ---------------------------------------------------------------- 收尾

    fn finish(mut self) -> bool {
        for (parent, more) in std::mem::take(&mut self.names.added) {
            let t = &mut *self.t;
            let n = t.nodes[parent as usize];
            let first = t.child_ids.len() as u32;
            t.child_ids.extend_from_within(n.first as usize..(n.first + n.count) as usize);
            t.child_ids.extend_from_slice(&more);
            let p = &mut t.nodes[parent as usize];
            p.first = first;
            p.count = n.count + more.len() as u32;
        }
        for p in std::mem::take(&mut self.touched) {
            resort_children_of(self.t, p);
        }
        self.t.generation += 1;
        self.unsure
    }
}

/// 用户看到的路径 → 从根往下的各级名字。不在这棵树里时是 None。
fn relative(t: &Index, path: &[u8]) -> Option<Vec<Vec<u8>>> {
    let path = if t.mode == Mode::Disk { walk::to_data_path(walk::firmlinks(), path) } else { path.to_vec() };
    let rest = path.strip_prefix(t.walk_root.as_slice())?;
    if !(rest.is_empty() || rest[0] == b'/' || t.walk_root.ends_with(b"/")) {
        return None;
    }
    Some(rest.split(|&b| b == b'/').filter(|c| !c.is_empty()).map(<[u8]>::to_vec).collect())
}

fn trash_path(t: &Index) -> Vec<u8> {
    [t.home.as_slice(), b"/.Trash"].concat()
}

/// 家目录的废纸篓在树上的节点。
fn trash_node(t: &Index) -> Option<u32> {
    let rel = relative(t, &trash_path(t))?;
    let mut cur = 0u32;
    for name in &rel {
        cur = *t.children(cur).iter().find(|&&c| t.name(c) == name && t.flags(c) & F_REMOVED == 0)?;
    }
    Some(cur)
}

pub(super) fn trash_bytes(t: &Index) -> u64 {
    trash_node(t).map_or(0, |id| t.bytes(id))
}

/// 一批东西换了地方。
pub(super) fn relocate(t: &mut Index, items: &[Moved]) -> Value {
    let mut r = Relocator { t, names: Names::default(), touched: HashSet::new(), links: None, unsure: false };
    for m in items {
        let before = r.unsure;
        let left = m.from.as_ref().map(|p| r.leave(p.as_bytes(), m)).unwrap_or_default();
        // 没有新位置（清理、清倒），或者移到了扫描范围外面：从树上消失
        if let Some(to) = m.to.as_ref().filter(|to| relative(r.t, to.as_bytes()).is_some()) {
            r.arrive(to.as_bytes(), m, left);
            r.unsure = before; // 还在树上，总数不变，谈不上准不准
        }
    }
    let unsure = r.finish();
    json!({
        "root_bytes": t.nodes[0].bytes,
        "trash_bytes": trash_bytes(t),
        "unsure": unsure,
        "generation": t.generation,
    })
}

/// `q:"trash_sweep"`：在访达里清倒过废纸篓吗？对照一下树上的废纸篓里还剩什么，没了的从树上去掉。
/// 只读一次废纸篓的目录，读盘时不拿树的锁。句柄不存在时返回 `Ok(None)`。
pub(super) fn sweep(handle: u64) -> Result<Option<Value>, String> {
    let plan = with(handle, |t| {
        let id = trash_node(t)?;
        let kids: Vec<Vec<u8>> =
            t.children(id).iter().filter(|&&c| t.kind(c) != KIND_SMALL && t.flags(c) & F_REMOVED == 0).map(|&c| t.name(c).to_vec()).collect();
        Some((t.path_bytes(id), kids, t.bytes(id)))
    });
    let Some(plan) = plan else { return Ok(None) };
    let same = |readable: bool| {
        with(handle, |t| {
            json!({"root_bytes": t.nodes[0].bytes, "trash_bytes": trash_bytes(t), "unsure": false, "generation": t.generation, "gone": [], "readable": readable})
        })
    };
    let Some((dir, kids, bytes)) = plan else { return Ok(same(true)) };
    if bytes == 0 {
        return Ok(same(true));
    }
    let there: HashSet<Vec<u8>> = match std::fs::read_dir(OsStr::from_bytes(&dir)) {
        Ok(d) => d.flatten().map(|e| e.file_name().as_bytes().to_vec()).filter(|n| n != b".DS_Store").collect(),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => HashSet::new(),
        Err(_) => return Ok(same(false)),
    };
    let gone: Vec<String> = kids.iter().filter(|n| !there.contains(*n)).map(|n| lossy(&[dir.as_slice(), b"/", n].concat())).collect();
    let empty = there.is_empty();
    if gone.is_empty() && !empty {
        return Ok(same(true));
    }
    Ok(with_mut(handle, |t| {
        let items: Vec<Moved> = gone.iter().map(|p| Moved { from: Some(p.clone()), ..Default::default() }).collect();
        let mut out = relocate(t, &items);
        // 一样都不剩：并在汇总里的小文件也没了
        if let Some(id) = trash_node(t).filter(|_| empty) {
            let left = t.nodes[id as usize];
            let mut p = id;
            while p != NONE {
                let n = &mut t.nodes[p as usize];
                n.bytes = n.bytes.saturating_sub(left.bytes);
                n.files = n.files.saturating_sub(left.files);
                p = n.parent;
            }
            for c in t.children(id).to_vec() {
                if t.kind(c) == KIND_SMALL {
                    t.nodes[c as usize].bytes = 0;
                    t.nodes[c as usize].files = 0;
                }
            }
            out["root_bytes"] = json!(t.nodes[0].bytes);
            out["trash_bytes"] = json!(0);
        }
        out["gone"] = json!(gone);
        out["readable"] = json!(true);
        out
    }))
}

//! 二进制切片：从焦点节点开始广度优先挑行，按先序输出，兄弟之间从大到小。给星图画图用。
//!
//! - 子项 bytes ≥ `min_fraction × focus.bytes`，每个目录最多 `max_children` 个，总行数不超过 `max_rows`；
//! - 每个父节点剩下的子项合成一行 kind 9（`rest` 记合并了多少项），所以每一层的字节数都对得上；
//! - 跳过 REMOVED；
//! - flags = 节点 flags 的低 14 位 | 0x4000 actionable | 0x8000 has_more_depth（还有更深的子项没有展开）。
//!
//! 只读内存，不做任何 I/O。

use super::node::*;
use super::Index;

/// 对应 C 的 `gleam_slice_row`，40 字节。
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SliceRow {
    /// 节点 id；伪节点（其余 N 项）为 u32::MAX。
    pub id: u32,
    /// 父行在本 slice 里的下标；焦点行为 u32::MAX。
    pub parent: u32,
    pub bytes: u64,
    pub files: u32,
    pub mtime: u32,
    pub name_off: u32,
    /// kind 9：合并了多少项；kind 2：并进来的文件夹个数。
    pub rest: u32,
    pub name_len: u16,
    pub flags: u16,
    /// 0 = 焦点。
    pub depth: u8,
    pub kind: u8,
    pub type_class: u8,
    pub dom_type: u8,
}

const _: () = assert!(std::mem::size_of::<SliceRow>() == 40);

pub const SLICE_ACTIONABLE: u16 = 0x4000;
pub const SLICE_HAS_MORE_DEPTH: u16 = 0x8000;
pub const SLICE_FLAG_MASK: u16 = 0x3FFF;

#[derive(Clone, Copy, Debug)]
pub struct SliceParams {
    pub node: u32,
    pub depth: u8,
    pub min_fraction: f64,
    pub max_children: u32,
    pub max_rows: u32,
}

impl Default for SliceParams {
    fn default() -> Self {
        SliceParams { node: 0, depth: 4, min_fraction: 0.0012, max_children: 300, max_rows: 4000 }
    }
}

/// 一份切片（行 + 名字区）。
#[derive(Clone, Debug, Default)]
pub struct SliceBuf {
    pub rows: Vec<SliceRow>,
    pub names: Vec<u8>,
    pub generation: u32,
    pub focus_bytes: u64,
}

impl SliceBuf {
    pub fn name(&self, row: &SliceRow) -> &[u8] {
        &self.names[row.name_off as usize..row.name_off as usize + row.name_len as usize]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SliceError {
    NoNode,
}

#[derive(Clone, Copy)]
struct Sel {
    node: u32,
    parent: u32,
    depth: u8,
    rest: u32,
    rest_bytes: u64,
    rest_files: u64,
    rest_mtime: u32,
    expanded: bool,
}

pub fn slice(idx: &Index, p: &SliceParams) -> Result<SliceBuf, SliceError> {
    let focus = p.node;
    let fnode = idx.nodes.get(focus as usize).ok_or(SliceError::NoNode)?;
    if fnode.flags & F_REMOVED != 0 {
        return Err(SliceError::NoNode);
    }
    let frac = if p.min_fraction.is_finite() { p.min_fraction.clamp(0.0, 1.0) } else { 0.0 };
    let min_bytes = (frac * fnode.bytes as f64).ceil() as u64;
    let max_rows = p.max_rows.max(1) as usize;
    let max_children = p.max_children.max(1) as usize;
    let max_depth = p.depth;

    let mut sel: Vec<Sel> = Vec::with_capacity(max_rows.min(8192));
    sel.push(Sel { node: focus, parent: NONE, depth: 0, rest: 0, rest_bytes: 0, rest_files: 0, rest_mtime: 0, expanded: false });
    let mut i = 0;
    while i < sel.len() {
        let s = sel[i];
        i += 1;
        if s.node == NONE || s.depth >= max_depth {
            continue;
        }
        let kids = idx.children(s.node);
        if kids.is_empty() {
            continue;
        }
        let mut taken = 0usize;
        let (mut rest, mut rest_bytes, mut rest_files, mut rest_mtime) = (0u32, 0u64, 0u64, 0u32);
        for &c in kids {
            let cn = &idx.nodes[c as usize];
            if cn.flags & F_REMOVED != 0 {
                continue;
            }
            // 留一行给「其余」。
            if taken < max_children && cn.bytes >= min_bytes && sel.len() + 1 < max_rows {
                sel.push(Sel {
                    node: c,
                    parent: (i - 1) as u32,
                    depth: s.depth + 1,
                    rest: 0,
                    rest_bytes: 0,
                    rest_files: 0,
                    rest_mtime: 0,
                    expanded: false,
                });
                taken += 1;
            } else {
                rest += 1;
                rest_bytes += cn.bytes;
                rest_files += cn.files as u64;
                rest_mtime = rest_mtime.max(cn.mtime);
            }
        }
        if taken > 0 {
            sel[i - 1].expanded = true;
        }
        if rest > 0 && sel.len() < max_rows {
            sel.push(Sel { node: NONE, parent: (i - 1) as u32, depth: s.depth + 1, rest, rest_bytes, rest_files, rest_mtime, expanded: false });
            sel[i - 1].expanded = true;
        }
    }

    // 按父行分组（BFS 里同一个父行的子行是连续的），然后先序输出。
    let n = sel.len();
    let mut kid_start = vec![0u32; n + 1];
    for s in &sel[1..] {
        kid_start[s.parent as usize + 1] += 1;
    }
    for k in 1..=n {
        kid_start[k] += kid_start[k - 1];
    }
    let mut fill = kid_start.clone();
    let mut kid_list = vec![0u32; n.saturating_sub(1)];
    for (j, s) in sel.iter().enumerate().skip(1) {
        let slot = &mut fill[s.parent as usize];
        kid_list[*slot as usize] = j as u32;
        *slot += 1;
    }

    let mut out = SliceBuf { rows: Vec::with_capacity(n), names: Vec::with_capacity(n * 16), generation: idx.generation, focus_bytes: fnode.bytes };
    let mut out_index = vec![NONE; n];
    let mut stack: Vec<u32> = vec![0];
    while let Some(j) = stack.pop() {
        let s = sel[j as usize];
        let parent = if s.parent == NONE { NONE } else { out_index[s.parent as usize] };
        out_index[j as usize] = out.rows.len() as u32;
        let row = if s.node == NONE {
            SliceRow {
                id: NONE,
                parent,
                bytes: s.rest_bytes,
                files: s.rest_files.min(u32::MAX as u64) as u32,
                mtime: s.rest_mtime,
                name_off: out.names.len() as u32,
                rest: s.rest,
                name_len: 0,
                flags: 0,
                depth: s.depth,
                kind: KIND_REST,
                type_class: 0,
                dom_type: 0,
            }
        } else {
            let nd = &idx.nodes[s.node as usize];
            let name = idx.name(s.node);
            let name_off = out.names.len() as u32;
            out.names.extend_from_slice(name);
            let mut flags = nd.flags & SLICE_FLAG_MASK;
            if nd.aux & AUX_ACTIONABLE != 0 {
                flags |= SLICE_ACTIONABLE;
            }
            if !s.expanded && idx.children(s.node).iter().any(|&c| idx.nodes[c as usize].flags & F_REMOVED == 0) {
                flags |= SLICE_HAS_MORE_DEPTH;
            }
            SliceRow {
                id: s.node,
                parent,
                bytes: nd.bytes,
                files: nd.files,
                mtime: nd.mtime,
                name_off,
                rest: if nd.kind == KIND_SMALL { nd.first } else { 0 },
                name_len: name.len() as u16,
                flags,
                depth: s.depth,
                kind: nd.kind,
                type_class: nd.type_class,
                dom_type: nd.dom_type,
            }
        };
        out.rows.push(row);
        let (a, b) = (kid_start[j as usize] as usize, kid_start[j as usize + 1] as usize);
        for &k in kid_list[a..b].iter().rev() {
            stack.push(k);
        }
    }
    Ok(out)
}

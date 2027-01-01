//! `q:"peek"`：现场读一个文件夹的第一层，看汇总节点里到底有什么。
//!
//! 空间树只给 ≥ 门槛的文件和文件夹单独建节点，其余并进「小文件汇总」。用户点开汇总、
//! 或者钻进被裁剪过的文件夹时，用这个查询现场重读：一次 `getattrlistbulk` 只要几毫秒。
//!
//! 只读元数据；读盘期间不拿树的锁，所以不会挡住 slice 和 relocate。

use super::node::*;
use super::query::lossy;
use super::{static_actionable, with, Index};
use crate::kinds;
use crate::sys::SF_DATALESS;
use crate::walk;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;

/// 读盘需要的东西，从树里拷出来，之后就不用再拿锁。
struct Plan {
    walk_dir: Vec<u8>,
    show_dir: Vec<u8>,
    home: Vec<u8>,
    /// 已经单独成节点的名字 → id。
    known: HashMap<Vec<u8>, u32>,
    inherit: u16,
    /// 点的是汇总节点：只列没有单独成节点的。
    only_unknown: bool,
    generation: u32,
}

fn plan(t: &Index, id: u32) -> Result<Plan, String> {
    let n = t.node(id).ok_or("节点不存在")?;
    let dir = match n.kind {
        KIND_SMALL => n.parent,
        KIND_DIR | KIND_PACKAGE => id,
        _ => return Err("这一项里面没有可以列出的东西".into()),
    };
    let d = t.node(dir).ok_or("节点不存在")?;
    Ok(Plan {
        walk_dir: t.walk_path(dir),
        show_dir: t.path_bytes(dir),
        home: t.home.clone(),
        known: t.children(dir).iter().filter(|&&c| t.kind(c) != KIND_SMALL).map(|&c| (t.name(c).to_vec(), c)).collect(),
        inherit: (d.flags & INHERITED) | if d.kind == KIND_PACKAGE { F_INSIDE_PACKAGE } else { 0 },
        only_unknown: n.kind == KIND_SMALL,
        generation: t.generation,
    })
}

fn join(dir: &[u8], name: &[u8]) -> Vec<u8> {
    [dir, b"/", name].concat()
}

/// 句柄不存在时返回 `Ok(None)`。子文件夹的大小现场量一遍；每项的 `id` 是它在树里的节点（没有就是 null）。
pub(super) fn peek(handle: u64, id: Option<u32>, limit: Option<usize>) -> Result<Option<Value>, String> {
    let id = id.ok_or("缺少 ids")?;
    let Some(p) = with(handle, |t| plan(t, id)) else { return Ok(None) };
    let p = p?;
    let mut kids = walk::list_children(&PathBuf::from(OsStr::from_bytes(&p.walk_dir))).map_err(|e| format!("读不了这个文件夹：{e}"))?;
    if p.only_unknown {
        kids.retain(|k| !p.known.contains_key(&k.name));
    }

    // 子文件夹量一遍大小；挂载点和云端占位不进入。
    let dirs: Vec<usize> = (0..kids.len()).filter(|&i| matches!(kids[i].kind, KIND_DIR | KIND_PACKAGE)).collect();
    let paths: Vec<PathBuf> = dirs.iter().map(|&i| PathBuf::from(OsStr::from_bytes(&join(&p.walk_dir, &kids[i].name)))).collect();
    let mut files = vec![1u64; kids.len()];
    let never = AtomicBool::new(false);
    for (m, &i) in walk::measure(&paths, &never, &|_, _| {}).iter().zip(&dirs) {
        kids[i].alloc = m.bytes;
        kids[i].len = m.logical;
        kids[i].mtime = kids[i].mtime.max(m.newest_mtime);
        files[i] = m.files;
    }

    let total = kids.len();
    let total_bytes: u64 = kids.iter().map(|k| k.alloc).sum();
    let mut order: Vec<usize> = (0..total).collect();
    order.sort_unstable_by(|&a, &b| kids[b].alloc.cmp(&kids[a].alloc).then_with(|| kids[a].name.cmp(&kids[b].name)));
    let limit = limit.unwrap_or(500).clamp(1, 5000);
    let items: Vec<Value> = order
        .iter()
        .take(limit)
        .map(|&i| {
            let k = &kids[i];
            let show = join(&p.show_dir, &k.name);
            let is_dir = matches!(k.kind, KIND_DIR | KIND_PACKAGE | KIND_CLOUD | KIND_MOUNT);
            let mut flags = p.inherit;
            if k.package {
                flags |= F_PACKAGE;
            }
            if kinds::is_managed_library(&k.name) && k.package {
                flags |= F_MANAGED_LIBRARY;
            }
            if k.nlink > 1 && !is_dir {
                flags |= F_MULTI_LINK;
            }
            if std::str::from_utf8(&k.name).is_err() {
                flags |= F_LOSSY_NAME;
            }
            if k.st_flags & SF_DATALESS != 0 {
                flags |= F_DATALESS;
            }
            json!({
                "id": p.known.get(&k.name),
                "path": lossy(&show),
                "name": lossy(&k.name),
                "bytes": k.alloc,
                "len": k.len,
                "files": files[i],
                "kind": k.kind,
                "flags": flags,
                "mtime": k.mtime,
                "added": k.added,
                "dev": k.dev,
                "ino": k.ino,
                "type_class": kinds::type_class(&k.name, is_dir),
                "actionable": static_actionable(&p.home, &show, k.kind, flags),
            })
        })
        .collect();
    Ok(Some(json!({
        "path": lossy(&p.show_dir),
        "items": items,
        "total": total,
        "total_bytes": total_bytes,
        "limited": total > limit,
        "generation": p.generation,
    })))
}

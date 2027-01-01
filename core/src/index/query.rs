//! `gleam_index_query` 的 JSON 查询：info / paths / find / files / peek / relocate / trash_sweep / evicted / stats。
//! 改树的（relocate、trash_sweep）在 relocate.rs。

use super::build::resort_children_of;
use super::node::*;
use super::{with, with_mut, Index};
use crate::kinds;
use crate::walk;
use rayon::prelude::*;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::BinaryHeap;

/// 一个 id 或者一组 id。
#[derive(Clone, Debug, Deserialize)]
#[serde(untagged)]
pub enum OneOrMany {
    One(u32),
    Many(Vec<u32>),
}

#[derive(Debug, Default, Deserialize)]
pub struct QueryRequest {
    pub handle: Option<u64>,
    pub q: Option<String>,
    #[serde(default)]
    pub ids: Vec<u32>,
    // find
    pub query: Option<String>,
    pub limit: Option<usize>,
    // files
    pub min_bytes: Option<u64>,
    /// 只看这些文件夹下面的；不给或者空数组表示整棵树。
    pub under: Option<OneOrMany>,
    #[serde(default)]
    pub include_library: bool,
    #[serde(default)]
    pub include_cloud: bool,
    /// 只要「最近一次动过」早于它的（unix 秒）。最近一次动过 = max(上次打开, 修改时间, 放进来的时间)。
    pub touched_before: Option<i64>,
    pub kinds: Option<Vec<String>>,
    /// relocate：换了地方的东西。
    #[serde(default)]
    pub items: Vec<super::relocate::Moved>,
}

pub(super) fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// 运行一个查询，返回 JSON 字符串。
pub fn run(req: &QueryRequest) -> Result<String, String> {
    let handle = req.handle.ok_or("缺少 handle")?;
    let q = req.q.as_deref().ok_or("缺少 q")?;
    let v = match q {
        "peek" => super::peek::peek(handle, req.ids.first().copied(), req.limit)?,
        "info" => with(handle, |t| info(t, &req.ids)),
        "paths" => with(handle, |t| json!({ "paths": req.ids.iter().filter(|&&id| (id as usize) < t.nodes.len()).map(|&id| lossy(&t.path_bytes(id))).collect::<Vec<_>>() })),
        "find" => with(handle, |t| find(t, req.query.as_deref().unwrap_or(""), req.limit.unwrap_or(50))),
        "files" => with(handle, |t| files(t, req)),
        "relocate" => with_mut(handle, |t| super::relocate::relocate(t, &req.items)),
        "trash_sweep" => super::relocate::sweep(handle)?,
        "evicted" => with_mut(handle, |t| evicted(t, &req.ids)),
        "stats" => with(handle, stats),
        other => return Err(format!("不认识的查询：{other}")),
    };
    let v = v.ok_or("句柄不存在（树可能已经释放）")?;
    serde_json::to_string(&v).map_err(|e| e.to_string())
}

fn stats(t: &Index) -> Value {
    json!({
        "nodes": t.nodes.len(),
        "memory_bytes": t.memory_bytes(),
        "trash_bytes": super::relocate::trash_bytes(t),
        "generation": t.generation,
        "truncated": t.truncated,
        "floor": t.floor,
        "keep_file_min": t.keep_file_min,
        "bytes": t.nodes.first().map(|n| n.bytes).unwrap_or(0),
        "files": t.stats.files,
        "dirs": t.stats.dirs,
        "denied": t.stats.denied,
        "cancelled": t.cancelled,
        "file_nodes": t.extras.len(),
    })
}

fn item_json(t: &Index, id: u32) -> Value {
    let n = &t.nodes[id as usize];
    let mut m = Map::new();
    m.insert("id".into(), json!(id));
    m.insert("path".into(), json!(lossy(&t.path_bytes(id))));
    m.insert("name".into(), json!(lossy(t.name(id))));
    m.insert("parent".into(), json!(if n.parent == NONE { Value::Null } else { json!(n.parent) }));
    m.insert("bytes".into(), json!(n.bytes));
    m.insert("files".into(), json!(n.files));
    m.insert("kind".into(), json!(n.kind));
    m.insert("flags".into(), json!(n.flags));
    m.insert("mtime".into(), json!(n.mtime));
    m.insert("dev".into(), json!(t.dev));
    m.insert("ino".into(), json!(t.ino[id as usize]));
    m.insert("type_class".into(), json!(n.type_class));
    m.insert("dom_type".into(), json!(n.dom_type));
    m.insert("actionable".into(), json!(n.aux & AUX_ACTIONABLE != 0));
    m.insert("children".into(), json!(t.children(id).len()));
    if let Some(e) = t.extra(id) {
        m.insert("len".into(), json!(e.len));
        m.insert("added".into(), json!(e.added));
        m.insert("clone_id".into(), json!(e.clone_id));
        m.insert("st_flags".into(), json!(e.st_flags));
        m.insert("ext_flags".into(), json!(e.ext_flags));
    }
    if n.kind == KIND_SMALL {
        m.insert("folded_dirs".into(), json!(n.first));
    }
    Value::Object(m)
}

fn info(t: &Index, ids: &[u32]) -> Value {
    let items: Vec<Value> = ids.iter().filter(|&&id| (id as usize) < t.nodes.len()).map(|&id| item_json(t, id)).collect();
    json!({ "items": items, "generation": t.generation })
}

/// 不分大小写的子串（ASCII 按字节比；含非 ASCII 时转小写字符串再比）。
fn matcher(query: &str) -> impl Fn(&[u8]) -> bool + Sync + '_ {
    let ascii = query.is_ascii();
    let lower_bytes: Vec<u8> = query.bytes().map(|b| b.to_ascii_lowercase()).collect();
    let lower_str = query.to_lowercase();
    move |name: &[u8]| {
        if ascii {
            let q = &lower_bytes;
            if q.is_empty() {
                return true;
            }
            if name.len() < q.len() {
                return false;
            }
            let first = q[0];
            (0..=name.len() - q.len()).any(|i| name[i].to_ascii_lowercase() == first && name[i..i + q.len()].eq_ignore_ascii_case(q))
        } else {
            String::from_utf8_lossy(name).to_lowercase().contains(&lower_str)
        }
    }
}

fn find(t: &Index, query: &str, limit: usize) -> Value {
    let limit = limit.clamp(1, 1000);
    let m = matcher(query);
    // 并行扫名字区，每块留最大的 limit 个，再合并。
    let n = t.nodes.len();
    let best: Vec<(u64, u32)> = walk::pool().install(|| {
        (1..n as u32)
            .into_par_iter()
            .with_min_len(4096)
            .filter(|&id| {
                let nd = &t.nodes[id as usize];
                nd.flags & F_REMOVED == 0 && !matches!(nd.kind, KIND_SMALL | KIND_REST) && m(t.name(id))
            })
            .map(|id| (t.nodes[id as usize].bytes, id))
            .fold(BinaryHeap::new, |mut h: BinaryHeap<std::cmp::Reverse<(u64, u32)>>, x| {
                h.push(std::cmp::Reverse(x));
                if h.len() > limit {
                    h.pop();
                }
                h
            })
            .map(|h| h.into_iter().map(|r| r.0).collect::<Vec<_>>())
            .reduce(Vec::new, |mut a, b| {
                a.extend(b);
                a
            })
    });
    let mut best = best;
    best.sort_unstable_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    best.truncate(limit);
    Value::Array(
        best.iter()
            .map(|&(bytes, id)| json!({"id": id, "path": lossy(&t.path_bytes(id)), "name": lossy(t.name(id)), "bytes": bytes, "kind": t.nodes[id as usize].kind}))
            .collect(),
    )
}

/// 家目录下的 Library（大件旧物默认不看）。
fn library_id(t: &Index) -> Option<u32> {
    let lib = {
        let mut p = t.home.clone();
        p.extend_from_slice(b"/Library");
        p
    };
    // 根就是家目录时直接在第一层找；否则按路径前缀比。
    t.children(0).iter().copied().find(|&c| t.nodes[c as usize].kind == KIND_DIR && t.path_bytes(c) == lib)
}

fn under_library(t: &Index, path: &[u8]) -> bool {
    let mut lib = t.home.clone();
    lib.extend_from_slice(b"/Library");
    path.starts_with(&lib) && (path.len() == lib.len() || path[lib.len()] == b'/')
}

/// `under` 对应的起点：去掉不存在的，以及已经在别的起点下面的（免得同一个文件列两次）。
fn start_nodes(t: &Index, under: Option<&OneOrMany>) -> Vec<u32> {
    let ids: &[u32] = match under {
        None => return vec![0],
        Some(OneOrMany::One(id)) => std::slice::from_ref(id),
        Some(OneOrMany::Many(v)) if v.is_empty() => return vec![0],
        Some(OneOrMany::Many(v)) => v,
    };
    let mut ids: Vec<u32> = ids.iter().copied().filter(|&id| (id as usize) < t.nodes.len()).collect();
    ids.sort_unstable(); // 祖先的 id 一定更小，先看到
    ids.dedup();
    let mut out: Vec<u32> = Vec::with_capacity(ids.len());
    for id in ids {
        if !out.iter().any(|&a| t.is_under(id, a)) {
            out.push(id);
        }
    }
    out
}

fn files(t: &Index, req: &QueryRequest) -> Value {
    let min = req.min_bytes.unwrap_or(50 << 20);
    let limit = req.limit.unwrap_or(2000).clamp(1, 20000);
    let lib = if req.include_library { None } else { library_id(t) };
    let kinds_filter: Option<Vec<&str>> = req.kinds.as_ref().map(|v| v.iter().map(String::as_str).collect());

    // 候选：单独成节点的文件，加上整体算一项的包（不进入包里面）。
    let mut cands: Vec<u32> = Vec::new();
    let mut stack: Vec<u32> = start_nodes(t, req.under.as_ref());
    while let Some(id) = stack.pop() {
        let n = &t.nodes[id as usize];
        if n.flags & (F_REMOVED | F_IN_TRASH | F_MANAGED_LIBRARY) != 0 {
            continue;
        }
        if !req.include_cloud && n.flags & F_CLOUD != 0 {
            continue;
        }
        if Some(id) == lib {
            continue;
        }
        match n.kind {
            KIND_FILE => {
                if n.flags & (F_HARDLINK_DUP | F_INSIDE_PACKAGE) == 0 && n.bytes >= min {
                    cands.push(id);
                }
            }
            KIND_PACKAGE if id != 0 => {
                if n.flags & F_INSIDE_PACKAGE == 0 && n.bytes >= min {
                    cands.push(id);
                }
            }
            KIND_DIR | KIND_PACKAGE => {
                // 目录的整棵子树都小于门槛就不用进去了（子节点按大小排好）。
                if n.bytes >= min {
                    for &c in t.children(id) {
                        if t.nodes[c as usize].bytes < min {
                            break;
                        }
                        stack.push(c);
                    }
                }
            }
            _ => {}
        }
    }
    // 不在家目录树里时（例如整个磁盘模式），按路径排除 Library。
    if !req.include_library && lib.is_none() && !t.home.is_empty() {
        cands.retain(|&id| !under_library(t, &t.path_bytes(id)));
    }

    // 分类 + 读「上次打开」（只对候选读 xattr，结果缓存）。
    let need_last_used: Vec<u32> = {
        let cache = t.last_used.lock().unwrap_or_else(|e| e.into_inner());
        cands.iter().copied().filter(|id| !cache.contains_key(id)).collect()
    };
    if !need_last_used.is_empty() {
        let got: Vec<(u32, i64)> = walk::pool().install(|| {
            need_last_used
                .par_iter()
                .map(|&id| {
                    let dataless = t.nodes[id as usize].flags & F_DATALESS != 0;
                    let v = if dataless { None } else { walk::last_used(&t.path_bytes(id)) };
                    (id, v.unwrap_or(0))
                })
                .collect()
        });
        let mut cache = t.last_used.lock().unwrap_or_else(|e| e.into_inner());
        cache.extend(got);
    }
    let cache = t.last_used.lock().unwrap_or_else(|e| e.into_inner()).clone();

    struct Row {
        id: u32,
        bytes: u64,
        kind: &'static str,
        activity: i64,
        last_used: i64,
    }
    let mut rows: Vec<Row> = Vec::with_capacity(cands.len());
    for id in cands {
        let n = &t.nodes[id as usize];
        let kind = kinds::bulky_kind(t.name(id), n.kind == KIND_PACKAGE);
        let last_used = cache.get(&id).copied().unwrap_or(0);
        let added = t.added(id) as i64;
        let activity = (n.mtime as i64).max(added).max(last_used);
        rows.push(Row { id, bytes: n.bytes, kind, activity, last_used });
    }
    // by_kind 按「只套用大小、库、云盘这几条」统计，给类型横条用（不受类型和时间筛选影响）。
    let mut by_kind = Map::new();
    for k in kinds::BULKY_KINDS {
        by_kind.insert((*k).into(), json!([0u64, 0u64]));
    }
    for r in &rows {
        if let Some(Value::Array(a)) = by_kind.get_mut(r.kind) {
            a[0] = json!(a[0].as_u64().unwrap_or(0) + 1);
            a[1] = json!(a[1].as_u64().unwrap_or(0) + r.bytes);
        }
    }
    rows.retain(|r| {
        kinds_filter.as_ref().is_none_or(|ks| ks.contains(&r.kind)) && req.touched_before.is_none_or(|tb| r.activity < tb)
    });
    rows.sort_unstable_by(|a, b| b.bytes.cmp(&a.bytes).then(a.id.cmp(&b.id)));
    let matched = rows.len();
    let matched_bytes: u64 = rows.iter().map(|r| r.bytes).sum();
    let limited = rows.len() > limit;
    rows.truncate(limit);
    let items: Vec<Value> = rows
        .iter()
        .map(|r| {
            let n = &t.nodes[r.id as usize];
            json!({
                "id": r.id,
                "path": lossy(&t.path_bytes(r.id)),
                "name": lossy(t.name(r.id)),
                "bytes": r.bytes,
                "len": t.len(r.id),
                "mtime": n.mtime,
                "added": t.added(r.id),
                "last_used": if r.last_used > 0 { json!(r.last_used) } else { Value::Null },
                "activity": r.activity,
                "kind": r.kind,
                "type_class": n.type_class,
                "flags": n.flags,
                "dev": t.dev,
                "ino": t.ino[r.id as usize],
                "actionable": n.aux & AUX_ACTIONABLE != 0,
            })
        })
        .collect();
    let shut = unreadable(t, req);
    json!({
        "generation": t.generation,
        "items": items,
        "unreadable_count": shut.len(),
        "unreadable": shut.iter().take(20).map(|&id| lossy(&t.path_bytes(id))).collect::<Vec<_>>(),
        "unreadable_ids": &shut[..shut.len().min(20)],
        "matched": matched,
        "matched_bytes": matched_bytes,
        "by_kind": by_kind,
        // 树不全（节点数到了上限、扫描被取消，或者门槛高于 min_bytes）时结果可能漏掉东西。
        "truncated": t.truncated || t.cancelled || t.floor > min,
        "limited": limited,
        "floor": t.floor,
    })
}

/// 读不了的文件夹（没有权限）：列大文件时要说出来，不能当成「里面没有」。范围和 files 一样。
fn unreadable(t: &Index, req: &QueryRequest) -> Vec<u32> {
    let lib = if req.include_library { None } else { library_id(t) };
    let mut out = Vec::new();
    let mut stack = start_nodes(t, req.under.as_ref());
    while let Some(id) = stack.pop() {
        let n = &t.nodes[id as usize];
        if n.flags & (F_REMOVED | F_IN_TRASH | F_MANAGED_LIBRARY) != 0
            || !req.include_cloud && n.flags & F_CLOUD != 0
            || Some(id) == lib
        {
            continue;
        }
        match n.kind {
            KIND_DENIED => out.push(id),
            // 下面没有读不了的，就不用进去
            KIND_DIR | KIND_PACKAGE if n.flags & F_HAS_DENIED != 0 => stack.extend_from_slice(t.children(id)),
            _ => {}
        }
    }
    if !req.include_library && lib.is_none() && !t.home.is_empty() {
        out.retain(|&id| !under_library(t, &t.path_bytes(id)));
    }
    out.sort_unstable();
    out
}

/// 「只留云端」：减掉 bytes、打 DATALESS，节点照样留着（以虚线显示）。
fn evicted(t: &mut Index, ids: &[u32]) -> Value {
    let mut evicted_bytes = 0u64;
    let mut touched: Vec<u32> = Vec::new();
    for &id in ids {
        if id == 0 || id as usize >= t.nodes.len() || t.nodes[id as usize].flags & (F_REMOVED | F_DATALESS) != 0 {
            continue;
        }
        let b = t.nodes[id as usize].bytes;
        evicted_bytes += b;
        let mut stack = vec![id];
        while let Some(x) = stack.pop() {
            let n = &mut t.nodes[x as usize];
            n.flags |= F_DATALESS;
            n.bytes = 0;
            stack.extend_from_slice(t.children(x));
        }
        let mut p = t.nodes[id as usize].parent;
        while p != NONE {
            let pn = &mut t.nodes[p as usize];
            pn.bytes = pn.bytes.saturating_sub(b);
            touched.push(p);
            p = pn.parent;
        }
    }
    touched.sort_unstable();
    touched.dedup();
    for p in touched {
        resort_children_of(t, p);
    }
    t.generation += 1;
    json!({
        "evicted_bytes": evicted_bytes,
        "root_bytes": t.nodes[0].bytes,
        "generation": t.generation,
    })
}

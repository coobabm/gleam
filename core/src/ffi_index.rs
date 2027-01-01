//! 空间树和测量的 C 接口：`gleam_index_build`、`gleam_index_query`、`gleam_index_free`、
//! `gleam_index_slice`、`gleam_slice_free`、`gleam_measure`。见 include/gleam_tools.h。
//! `gleam_job_begin` / `gleam_job_cancel` 在 jobs.rs。

use std::ffi::{c_char, c_void, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::Mutex;

use serde::Deserialize;
use serde_json::json;

use crate::index::slice::{slice, SliceBuf, SliceParams, SliceRow};
use crate::jobs::JobToken;
use crate::{guarded, index, read_json, walk, Emitter, EventCallback};

/// 对应 C 的 `gleam_slice_row`，40 字节。
pub type GleamSliceRow = SliceRow;

/// 对应 C 的 `gleam_slice`。`owner` 是 Rust 私有的，C 侧不要动。
#[repr(C)]
#[derive(Debug)]
pub struct GleamSlice {
    pub rows: *const GleamSliceRow,
    pub count: u32,
    pub names: *const u8,
    pub names_len: u32,
    pub generation: u32,
    pub focus_bytes: u64,
    pub owner: *mut c_void,
}

const _: () = assert!(std::mem::size_of::<GleamSliceRow>() == 40);
const _: () = assert!(std::mem::size_of::<GleamSlice>() == 48);

impl GleamSlice {
    const EMPTY: GleamSlice = GleamSlice {
        rows: std::ptr::null(),
        count: 0,
        names: std::ptr::null(),
        names_len: 0,
        generation: 0,
        focus_bytes: 0,
        owner: std::ptr::null_mut(),
    };
}

/// 建树。阻塞调用，放在后台线程。事件：`index_progress`（约 30 Hz）、`index_top_done`。
/// 取消时（没有 `keep_partial`）`handle` 为 null，树直接释放。
#[no_mangle]
pub extern "C" fn gleam_index_build(json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        let req: index::build::BuildRequest = read_json(json)?;
        let token = JobToken::register(req.job);
        let out = index::build::run(&req, token.flag(), &|v| emitter.emit(v))?;
        Ok(out.to_string())
    })
}

/// `{"handle","q":"info|paths|files|find|peek|relocate|trash_sweep|evicted|stats", ...}`。
#[no_mangle]
pub extern "C" fn gleam_index_query(json: *const c_char) -> *mut c_char {
    guarded(|| {
        if json.is_null() {
            return Err("缺少查询".into());
        }
        let req: index::query::QueryRequest = read_json(json)?;
        index::query::run(&req)
    })
}

/// 释放一棵树。句柄不存在时什么也不做。
#[no_mangle]
pub extern "C" fn gleam_index_free(handle: u64) {
    let _ = catch_unwind(|| index::free(handle));
}

#[derive(Debug, Default, Deserialize)]
struct SliceReq {
    handle: Option<u64>,
    node: Option<u32>,
    depth: Option<u8>,
    min_fraction: Option<f64>,
    max_children: Option<u32>,
    max_rows: Option<u32>,
}

/// 0 成功；-1 JSON 错；-2 句柄不存在；-3 节点不存在；-4 内部错误。成功后必须 `gleam_slice_free`。
#[no_mangle]
pub extern "C" fn gleam_index_slice(json: *const c_char, out: *mut GleamSlice) -> i32 {
    if out.is_null() {
        return -4;
    }
    unsafe { out.write(GleamSlice::EMPTY) };
    let r = catch_unwind(AssertUnwindSafe(|| -> i32 {
        if json.is_null() {
            return -1;
        }
        let Ok(s) = unsafe { CStr::from_ptr(json) }.to_str() else { return -1 };
        let Ok(req) = serde_json::from_str::<SliceReq>(s) else { return -1 };
        let Some(handle) = req.handle else { return -1 };
        let d = SliceParams::default();
        let p = SliceParams {
            node: req.node.unwrap_or(0),
            depth: req.depth.unwrap_or(d.depth),
            min_fraction: req.min_fraction.unwrap_or(d.min_fraction),
            max_children: req.max_children.unwrap_or(d.max_children),
            max_rows: req.max_rows.unwrap_or(d.max_rows),
        };
        let res = index::with(handle, |t| slice(t, &p));
        let buf: SliceBuf = match res {
            None => return -2,
            Some(Err(_)) => return -3,
            Some(Ok(b)) => b,
        };
        let boxed = Box::new(buf);
        let s = GleamSlice {
            rows: boxed.rows.as_ptr(),
            count: boxed.rows.len() as u32,
            names: boxed.names.as_ptr(),
            names_len: boxed.names.len() as u32,
            generation: boxed.generation,
            focus_bytes: boxed.focus_bytes,
            owner: Box::into_raw(boxed) as *mut c_void,
        };
        unsafe { out.write(s) };
        0
    }));
    r.unwrap_or(-4)
}

/// 释放 slice 并把结构清空。可以传空指针，重复调用也安全。
#[no_mangle]
pub extern "C" fn gleam_slice_free(s: *mut GleamSlice) {
    if s.is_null() {
        return;
    }
    let owner = unsafe { (*s).owner };
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner as *mut SliceBuf) });
    }
    unsafe { s.write(GleamSlice::EMPTY) };
}

#[derive(Debug, Default, Deserialize)]
struct MeasureReq {
    #[serde(default)]
    paths: Vec<String>,
    job: Option<u64>,
    /// 同时估算「实际可释放」（考虑 APFS 克隆和硬链接）。
    #[serde(default)]
    reclaim: bool,
    threads: Option<usize>,
    /// 数一数这一刻（unix 纳秒）之后改过的条目，结果在各项的 `touched` 里。
    since: Option<i64>,
    /// 已经在废纸篓里的东西：估算「实际可释放」时当作会一起清倒。
    #[serde(default)]
    trashed: Vec<String>,
}

/// `{"paths":[...],"job","reclaim"?,"since"?,"trashed"?}` → `{"items":[{path,bytes,files,dirs,denied,missing,dataless,newest_mtime,logical,touched,library?,partial}],
/// "bytes","files","reclaim"?:{freed_at_least,allocated,shared,estimated},"elapsed_ms","cancelled"}`。
/// 事件：每个路径算完发一次 `measured {index,path,bytes,files,dirs,denied,missing,partial}`；约 15 Hz 的 `measure_progress`。
#[no_mangle]
pub extern "C" fn gleam_measure(json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        let req: MeasureReq = read_json(json)?;
        let token = JobToken::register(req.job);
        let paths: Vec<PathBuf> = req.paths.iter().map(PathBuf::from).collect();
        // 用自己的线程，不排在共享池后面：星图扫整个家目录时那个池要忙十几秒，确认表单不能跟着等。
        let own = walk::pool().current_num_threads().saturating_sub(1).max(1);
        let opts = walk::MeasureOptions { reclaim: req.reclaim, threads: req.threads.or(Some(own)), since: req.since, trashed: req.trashed.iter().map(PathBuf::from).collect() };
        let on_done = |i: usize, m: &walk::Measured| {
            emitter.emit(json!({
                "type": "measured",
                "index": i,
                "path": m.path.to_string_lossy(),
                "bytes": m.bytes,
                "files": m.files,
                "dirs": m.dirs,
                "denied": m.denied,
                "missing": m.missing,
                "partial": m.partial,
            }))
        };
        let progress = |p: walk::MeasureProgress| {
            emitter.emit(json!({
                "type": "measure_progress",
                "done": p.done,
                "total": p.total,
                "files": p.files,
                "bytes": p.bytes,
            }))
        };
        let report = walk::measure_with(&paths, &opts, token.flag(), &on_done, Some(&progress));
        serde_json::to_string(&report).map_err(|e| e.to_string())
    })
}

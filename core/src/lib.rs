//! Gleam 引擎。Swift 界面通过 C 函数调用它，数据一律用 JSON 字符串传递。下面是智能清理用的几个；
//! 工具模块（空间星图、重影文件、应用残留等）见 `include/gleam_tools.h`，视频工程见 `include/gleam_video.h`。
//!
//! ```c
//! typedef void (*gleam_event_cb)(void *ctx, const char *json);
//! char    *gleam_scan(const char *options_json, gleam_event_cb cb, void *ctx);
//! char    *gleam_clean(const char *request_json, gleam_event_cb cb, void *ctx);
//! uint64_t gleam_begin(void);
//! void     gleam_cancel(void);
//! void     gleam_string_free(char *s);
//! const char *gleam_version(void);
//! ```
//!
//! `gleam_scan` / `gleam_clean` 是阻塞调用，请放在后台线程里跑。回调可能来自任意线程，
//! 但同一次调用里的回调不会并发进入；调用返回之后不会再有回调，ctx 此时就可以释放。
//!
//! 取消：每次调用有自己的取消标记。`gleam_cancel()` 取消所有正在进行的调用，
//! 以及所有已经用 `gleam_begin()` 预留了编号、但还没开始的调用；之后新开始的调用不受影响。
//! 工具模块和视频工程另有一套编号，一次只停一个，见 [`jobs`]。

pub mod ai_models;
pub mod clean;
pub mod open_files;
pub mod reclaim;
pub mod rules;
pub mod scan;
pub mod seen;
pub mod temp_cache;
pub mod util;

// 工具模块（空间星图、大件旧物、重影文件、应用与残留、开机自启）。C 接口见 include/gleam_tools.h。
pub mod apps;
pub mod dupes;
mod ffi_dupes;
mod ffi_index;
mod ffi_tools;
pub mod index;
pub mod jobs;
pub mod kinds;
pub mod policy;
pub mod procs;
pub mod sys;
pub mod walk;

// 视频工程。C 接口见 include/gleam_video.h。
mod ffi_video;
pub mod look;
pub mod video;

use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// 下一个操作编号。从 1 开始。
static NEXT_OP: AtomicU64 = AtomicU64::new(1);

/// 正在进行的调用和它们的取消标记。
static OPS: Mutex<OpRegistry> = Mutex::new(OpRegistry { cancel_below: 0, next_serial: 0, live: Vec::new() });

struct OpRegistry {
    /// 编号小于它的操作都算已取消：`gleam_cancel()` 时记下当时的 `NEXT_OP`。
    cancel_below: u64,
    next_serial: u64,
    /// (登记序号, 取消标记)。同一个编号被用了两次也不会互相顶掉。
    live: Vec<(u64, Arc<AtomicBool>)>,
}

fn ops() -> MutexGuard<'static, OpRegistry> {
    OPS.lock().unwrap_or_else(|e| e.into_inner())
}

/// 一次调用自己的取消标记。离开作用域（包括出错和 panic）时自动注销。
///
/// 以前所有调用共用一个全局标记，每次调用开始都把它清零，于是“按了停止又马上重新扫描”
/// 会把还没停下的删除重新放行。现在新调用只登记自己的标记，不会动别人的。
pub struct CancelToken {
    serial: u64,
    flag: Arc<AtomicBool>,
}

impl CancelToken {
    /// 为编号 `op` 的操作登记取消标记；没有编号时现取一个。
    /// 如果这个编号在登记之前就被 `gleam_cancel()` 取消过，标记一开始就是“已取消”。
    pub fn register(op: Option<u64>) -> Self {
        let op = op.unwrap_or_else(|| gleam_begin());
        let mut reg = ops();
        let flag = Arc::new(AtomicBool::new(op < reg.cancel_below));
        let serial = reg.next_serial;
        reg.next_serial += 1;
        reg.live.push((serial, flag.clone()));
        CancelToken { serial, flag }
    }

    pub fn flag(&self) -> &AtomicBool {
        &self.flag
    }

    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }
}

impl Drop for CancelToken {
    fn drop(&mut self) {
        ops().live.retain(|(s, _)| *s != self.serial);
    }
}

/// 当前登记着的调用数，测试用。
#[doc(hidden)]
pub fn live_calls() -> usize {
    ops().live.len()
}

pub type EventCallback = Option<extern "C" fn(ctx: *mut c_void, json: *const c_char)>;

struct Emitter {
    cb: EventCallback,
    ctx: *mut c_void,
    lock: Mutex<()>,
}

// ctx 由调用方保证在整个调用期间有效且可跨线程使用。
unsafe impl Send for Emitter {}
unsafe impl Sync for Emitter {}

impl Emitter {
    fn emit(&self, v: serde_json::Value) {
        let Some(cb) = self.cb else { return };
        let Ok(s) = CString::new(v.to_string()) else { return };
        let _g = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        cb(self.ctx, s.as_ptr());
    }
}

fn read_json<T: serde::de::DeserializeOwned + Default>(ptr: *const c_char) -> Result<T, String> {
    if ptr.is_null() {
        return Ok(T::default());
    }
    let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy();
    if s.trim().is_empty() {
        return Ok(T::default());
    }
    serde_json::from_str(&s).map_err(|e| format!("JSON 解析失败：{e}"))
}

fn to_c(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"error\":\"输出含有空字符\"}").unwrap())
        .into_raw()
}

fn error_json(msg: impl std::fmt::Display) -> String {
    serde_json::json!({ "error": msg.to_string() }).to_string()
}

fn guarded(f: impl FnOnce() -> Result<String, String>) -> *mut c_char {
    let out = match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => error_json(e),
        Err(_) => error_json("引擎内部错误（panic）"),
    };
    to_c(out)
}

/// 请求里的家目录（没给时用当前用户的），先核对再用，见 [`util::check_home`]。
fn checked_home(home: &Option<String>) -> Result<(), String> {
    let home = home.as_ref().map(PathBuf::from).unwrap_or_else(util::home_dir);
    util::check_home(&home)
}

/// 扫描。返回 `ScanReport` 的 JSON，出错时返回 `{"error": "..."}`。用 `gleam_string_free` 释放。
#[no_mangle]
pub extern "C" fn gleam_scan(options_json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        util::raise_fd_limit();
        let opts: scan::ScanOptions = read_json(options_json)?;
        let token = CancelToken::register(opts.op);
        checked_home(&opts.home)?;
        let report = scan::run(&opts, token.flag(), &|v| emitter.emit(v));
        serde_json::to_string(&report).map_err(|e| e.to_string())
    })
}

/// 删除。`request_json` 形如 `{"paths": ["/Users/me/Library/Caches/foo", ...], "seen": ["…", ...]}`，
/// `seen` 是扫描给每一项的标记。不带标记就不知道界面上勾的是不是现在这一个，整个请求都不接受。
/// 返回 `CleanReport` 的 JSON。
#[no_mangle]
pub extern "C" fn gleam_clean(request_json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        util::raise_fd_limit();
        let req: clean::CleanRequest = read_json(request_json)?;
        let token = CancelToken::register(req.op);
        checked_home(&req.home)?;
        if !req.paths.is_empty() && req.seen.is_none() {
            return Err("缺少 seen：每条路径都要带上扫描时的标记".into());
        }
        let report = clean::run(&req, token.flag(), &|v| emitter.emit(v));
        serde_json::to_string(&report).map_err(|e| e.to_string())
    })
}

/// 预留一个操作编号，放进下一次 `gleam_scan` / `gleam_clean` 的 JSON 的 `"op"` 字段里。
/// 在发起调用的线程上同步调用它，这样调用真正开始之前按下的停止也不会丢。
#[no_mangle]
pub extern "C" fn gleam_begin() -> u64 {
    NEXT_OP.fetch_add(1, Ordering::SeqCst)
}

/// 让正在进行的扫描或删除尽快停下，包括已经预留了编号、还没开始的调用。之后新开始的调用不受影响。
#[no_mangle]
pub extern "C" fn gleam_cancel() {
    let mut reg = ops();
    for (_, flag) in &reg.live {
        flag.store(true, Ordering::SeqCst);
    }
    reg.cancel_below = NEXT_OP.load(Ordering::SeqCst);
}

#[no_mangle]
pub extern "C" fn gleam_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe { drop(CString::from_raw(s)) };
    }
}

/// 引擎版本，静态字符串，不要释放。
#[no_mangle]
pub extern "C" fn gleam_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char
}

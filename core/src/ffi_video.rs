//! 视频工程的 C 接口，见 include/gleam_video.h。约定同 gleam_core.h：返回 UTF-8 JSON（出错时 `{"error"}`），
//! 用 `gleam_string_free` 释放；回调可能来自任意线程，但同一次调用里不会并发进入，调用返回后不再回调。
//!
//! 取消和别的工具共用 [`crate::jobs`] 的登记表，编号来自 `gleam_job_begin()`。

use std::ffi::{c_char, c_void};
use std::sync::Mutex;

use crate::jobs::JobToken;
use crate::{guarded, read_json, util, video, Emitter, EventCallback};

/// 扫描视频工程。只读。返回 `VideoReport` 的 JSON。
#[no_mangle]
pub extern "C" fn gleam_video_scan(options_json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        util::raise_fd_limit();
        let opts: video::VideoOptions = read_json(options_json)?;
        let job = JobToken::register(opts.job);
        let report = video::scan(&opts, job.flag(), &|v| emitter.emit(v))?;
        serde_json::to_string(&report).map_err(|e| e.to_string())
    })
}

/// 移到废纸篓之前再核对一遍。只读。返回 `CheckReport` 的 JSON。
#[no_mangle]
pub extern "C" fn gleam_video_check(request_json: *const c_char) -> *mut c_char {
    guarded(|| {
        util::raise_fd_limit();
        let req: video::CheckRequest = read_json(request_json)?;
        let job = JobToken::register(req.job);
        let report = video::check(&req, job.flag())?;
        serde_json::to_string(&report).map_err(|e| e.to_string())
    })
}

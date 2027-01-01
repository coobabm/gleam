//! `gleam_trash_check`、`gleam_procs`、`gleam_app_leftovers`、`gleam_orphans` 的 C 接口。
//! 见 include/gleam_tools.h。四个都只读：不移动、不删除、不结束进程。
//! 都是阻塞调用，放在后台线程；出错时返回 `{"error": "..."}`，结果用 `gleam_string_free` 释放。

use std::ffi::{c_char, c_void};
use std::sync::Mutex;

use crate::jobs::JobToken;
use crate::{apps, checked_home, guarded, policy, procs, read_json, util, Emitter, EventCallback};

/// 移到废纸篓之前的核对。
/// `{"home","purpose":"files|uninstall|leftovers|reset|orphans|agents","items":[{path,dev,ino,bytes?,files?,bundle_id?,len?,mtime?}],
///   "keep_groups"?,"running_bundle_paths","running_bundle_ids","self_bundle","stopping_programs"?,"app_roots"?}`
/// → `{"ok":[{path,dev,ino,is_dir,warn,real?}],"refused":[{path,code,reason,by?}],"covered":[{path,by}]}`。
#[no_mangle]
pub extern "C" fn gleam_trash_check(json: *const c_char) -> *mut c_char {
    guarded(|| {
        let req: policy::CheckRequest = read_json(json)?;
        checked_home(&req.home)?;
        serde_json::to_string(&policy::check(&req)?).map_err(|e| e.to_string())
    })
}

/// 只按路径说明一样东西为什么不能加入移走篮（用途 `files`）。不碰文件系统，主线程上也能调用。
/// `{"home","path"}` → `{"code","reason"}`；能移时是 `{}`。
#[no_mangle]
pub extern "C" fn gleam_refusal(json: *const c_char) -> *mut c_char {
    #[derive(Default, serde::Deserialize)]
    #[serde(default)]
    struct Req {
        home: String,
        path: String,
    }
    guarded(|| {
        let req: Req = read_json(json)?;
        Ok(match policy::static_reason(&req.home, &req.path) {
            Some(r) => serde_json::json!({"code": r.code(), "reason": r.text(None)}).to_string(),
            None => "{}".into(),
        })
    })
}

/// `{"under":[应用包或文件夹],"open":[文件或文件夹]}` → `{"procs":[{pid,path,name,display,uid,match,file?}]}`。
#[no_mangle]
pub extern "C" fn gleam_procs(json: *const c_char) -> *mut c_char {
    guarded(|| {
        let req: procs::ProcsRequest = read_json(json)?;
        serde_json::to_string(&procs::run(&req)).map_err(|e| e.to_string())
    })
}

/// 找应用的残留。事件：每个应用量完发一次 `app_leftovers {index, app}`，`app` 和结果里的一项相同。
#[no_mangle]
pub extern "C" fn gleam_app_leftovers(json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        util::raise_fd_limit();
        let req: apps::LeftoversRequest = read_json(json)?;
        let token = JobToken::register(req.job);
        let out = apps::leftovers(&req, token.flag(), &|v| emitter.emit(v))?;
        serde_json::to_string(&out).map_err(|e| e.to_string())
    })
}

/// 找无主残留。事件：约 15 Hz 的 `orphan_progress {done, total, files, bytes}`。
#[no_mangle]
pub extern "C" fn gleam_orphans(json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        util::raise_fd_limit();
        let req: apps::OrphansRequest = read_json(json)?;
        let token = JobToken::register(req.job);
        let out = apps::orphans(&req, token.flag(), &|v| emitter.emit(v))?;
        serde_json::to_string(&out).map_err(|e| e.to_string())
    })
}

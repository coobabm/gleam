//! 工具模块的取消注册表：和 gleam_begin / gleam_cancel 互不相干；开始前取消也有效；20 万个文件的树 200 ms 内停下。

mod fakefs;

use gleam_core::jobs::{gleam_job_begin, gleam_job_cancel, live_jobs, JobToken, FIRST_JOB};
use serde_json::Value;
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

type Cb = Option<extern "C" fn(*mut c_void, *const c_char)>;

extern "C" {
    fn gleam_index_build(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_measure(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_video_scan(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_video_check(json: *const c_char) -> *mut c_char;
}

/// 这几个测试会看 live_jobs 的计数，排队跑。
static SERIAL: Mutex<()> = Mutex::new(());

fn take(raw: *mut c_char) -> Value {
    let s = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    serde_json::from_str(&s).unwrap()
}

#[test]
fn job_ids_start_high_and_never_overlap_gleam_begin() {
    let a = gleam_job_begin();
    let b = gleam_job_begin();
    assert!(a >= FIRST_JOB && b > a);
    let op = gleam_core::gleam_begin();
    assert!(op < FIRST_JOB);
}

#[test]
fn precancel_before_start_and_unregister_on_drop() {
    let _s = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let before = live_jobs();
    let j = gleam_job_begin();
    gleam_job_cancel(j);
    let t = JobToken::register(Some(j));
    assert!(t.is_cancelled(), "开始前取消也有效");
    let other = JobToken::register(Some(gleam_job_begin()));
    assert!(!other.is_cancelled(), "只影响这一个编号");
    assert_eq!(live_jobs(), before + 2);
    drop(t);
    drop(other);
    assert_eq!(live_jobs(), before);
    // 正在跑的取消：同一个编号的两个调用都停。
    let j2 = gleam_job_begin();
    let x = JobToken::register(Some(j2));
    let y = JobToken::register(Some(j2));
    gleam_job_cancel(j2);
    assert!(x.is_cancelled() && y.is_cancelled());
}

#[test]
fn gleam_cancel_does_not_touch_jobs() {
    let _s = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = JobToken::register(Some(gleam_job_begin()));
    gleam_core::gleam_cancel();
    assert!(!t.is_cancelled());
    // 反过来：job 的取消不影响智能清理的取消标记。
    let c = gleam_core::CancelToken::register(None);
    gleam_job_cancel(t.job());
    assert!(!c.is_cancelled());
    assert!(t.is_cancelled());
}

/// 视频工程的扫描和核对也用这一份登记表。
#[test]
fn video_jobs_stop_with_the_same_call() {
    let _s = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let home = fakefs::sandbox("ca_video_jobs");
    let project = home.join("Projects/film");
    fs::create_dir_all(project.join("out")).unwrap();
    fs::write(project.join("remotion.config.ts"), "").unwrap();
    fs::write(project.join("out/a.mp4"), vec![1u8; 2 << 20]).unwrap();
    let ask = |job: u64, cb: Cb, ctx: *mut c_void| {
        let req = CString::new(serde_json::json!({"home": home, "job": job}).to_string()).unwrap();
        take(unsafe { gleam_video_scan(req.as_ptr(), cb, ctx) })
    };
    let null = std::ptr::null_mut();
    let before = live_jobs();

    // 开始之前就取消；没取消的照常。
    let job = gleam_job_begin();
    gleam_job_cancel(job);
    assert_eq!(ask(job, None, null)["cancelled"], true);
    let req = CString::new(serde_json::json!({"home": home, "job": job, "paths": [project]}).to_string()).unwrap();
    let c = take(unsafe { gleam_video_check(req.as_ptr()) });
    assert_eq!(c["refused"][0]["code"], "cancelled", "{c}");
    // 同一个编号给别的工具用，也是已经取消的。
    assert!(JobToken::register(Some(job)).is_cancelled());
    let r = ask(gleam_job_begin(), None, null);
    assert_eq!((r["cancelled"].as_bool(), r["projects"].as_array().map(Vec::len)), (Some(false), Some(1)), "{r}");

    // 扫到一半取消：从进度回调里喊停。gleam_cancel()（智能清理的停止）停不了它。
    extern "C" fn stop_midway(ctx: *mut c_void, json: *const c_char) {
        let v: Value = serde_json::from_str(&unsafe { CStr::from_ptr(json) }.to_string_lossy()).unwrap();
        if v["type"] == "found" {
            gleam_job_cancel(ctx as u64);
        }
    }
    extern "C" fn stop_smart_clean(_: *mut c_void, _: *const c_char) {
        gleam_core::gleam_cancel();
    }
    let job = gleam_job_begin();
    let r = ask(job, Some(stop_midway), job as *mut c_void);
    assert_eq!((r["cancelled"].as_bool(), r["projects"].as_array().map(Vec::len)), (Some(true), Some(0)), "{r}");
    assert_eq!(ask(gleam_job_begin(), Some(stop_smart_clean), null)["cancelled"], false);
    assert_eq!(live_jobs(), before, "都注销了");
    fakefs::remove(&home);
}

struct Ctx {
    events: AtomicU64,
    files: AtomicU64,
}

extern "C" fn on_event(ctx: *mut c_void, json: *const c_char) {
    let ctx = unsafe { &*(ctx as *const Ctx) };
    ctx.events.fetch_add(1, Ordering::Relaxed);
    let s = unsafe { CStr::from_ptr(json) }.to_string_lossy();
    if let Ok(v) = serde_json::from_str::<Value>(&s) {
        if v["type"] == "index_progress" {
            ctx.files.store(v["files"].as_u64().unwrap_or(0), Ordering::Relaxed);
        }
    }
}

#[test]
fn job_cancel_isolated() {
    let root = fakefs::tree_200k();
    let _s = SERIAL.lock().unwrap_or_else(|e| e.into_inner());

    // 1. gleam_cancel() 停不了正在建的树。
    let job = gleam_job_begin();
    let req = CString::new(serde_json::json!({"root": root, "mode": "folder", "job": job, "progress_ms": 5}).to_string()).unwrap();
    let ctx = Ctx { events: AtomicU64::new(0), files: AtomicU64::new(0) };
    let out = std::thread::scope(|s| {
        let h = s.spawn(|| take(unsafe { gleam_index_build(req.as_ptr(), Some(on_event), &ctx as *const Ctx as *mut c_void) }));
        let t0 = Instant::now();
        while ctx.events.load(Ordering::Relaxed) == 0 && t0.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(1));
        }
        gleam_core::gleam_cancel();
        h.join().unwrap()
    });
    assert_eq!(out["cancelled"], false, "{out}");
    assert!(out["handle"].is_u64());
    assert_eq!(out["files"], 200_001, "20 万个文件加上标记文件");
    gleam_core::index::free(out["handle"].as_u64().unwrap());

    // 2. gleam_job_cancel 能停，而且很快。
    let job = gleam_job_begin();
    let req = CString::new(serde_json::json!({"root": root, "mode": "folder", "job": job, "progress_ms": 5}).to_string()).unwrap();
    let ctx = Ctx { events: AtomicU64::new(0), files: AtomicU64::new(0) };
    let (out, stop) = std::thread::scope(|s| {
        let h = s.spawn(|| {
            let v = take(unsafe { gleam_index_build(req.as_ptr(), Some(on_event), &ctx as *const Ctx as *mut c_void) });
            (v, Instant::now())
        });
        let t0 = Instant::now();
        while ctx.files.load(Ordering::Relaxed) < 5_000 && t0.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_micros(200));
        }
        let t_cancel = Instant::now();
        gleam_job_cancel(job);
        let (v, t_done) = h.join().unwrap();
        (v, t_done.duration_since(t_cancel))
    });
    assert_eq!(out["cancelled"], true);
    assert!(out["handle"].is_null(), "取消时不返回句柄");
    assert!(out["files"].as_u64().unwrap() < 200_000);
    fakefs::check_speed("取消到返回", stop, 200);

    // 2b. 扫到一半停下、要求保留（keep_partial）：给一棵能用的树，合计和子项对得上。
    let job = gleam_job_begin();
    let req = CString::new(serde_json::json!({"root": root, "mode": "folder", "job": job, "progress_ms": 5, "keep_partial": true}).to_string()).unwrap();
    let ctx = Ctx { events: AtomicU64::new(0), files: AtomicU64::new(0) };
    let out = std::thread::scope(|s| {
        let h = s.spawn(|| take(unsafe { gleam_index_build(req.as_ptr(), Some(on_event), &ctx as *const Ctx as *mut c_void) }));
        let t0 = Instant::now();
        while ctx.files.load(Ordering::Relaxed) < 5_000 && t0.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_micros(200));
        }
        gleam_job_cancel(job);
        h.join().unwrap()
    });
    assert_eq!((&out["cancelled"], &out["partial"], &out["truncated"]), (&true.into(), &true.into(), &true.into()), "{out}");
    let h = out["handle"].as_u64().unwrap();
    gleam_core::index::with(h, |t| {
        let files: u64 = t.children(0).iter().map(|&c| t.files(c) as u64).sum();
        assert_eq!(files, t.files(0) as u64);
        assert!(files >= 5_000 && files < 200_000, "{files}");
        assert_eq!(files, out["files"].as_u64().unwrap());
        assert!(t.children(0).len() >= 20, "没扫到的一级文件夹也要看得见");
    })
    .unwrap();
    gleam_core::index::free(h);

    // 3. 开始前就取消：立即返回。
    let job = gleam_job_begin();
    gleam_job_cancel(job);
    let req = CString::new(serde_json::json!({"root": root, "mode": "folder", "job": job}).to_string()).unwrap();
    let out = take(unsafe { gleam_index_build(req.as_ptr(), None, std::ptr::null_mut()) });
    assert_eq!(out["cancelled"], true);
    assert!(out["files"].as_u64().unwrap() < 5_000, "{out}");
    let mreq = CString::new(serde_json::json!({"paths": [root], "job": job}).to_string()).unwrap();
    let m = take(unsafe { gleam_measure(mreq.as_ptr(), None, std::ptr::null_mut()) });
    assert_eq!(m["cancelled"], true);

    // 4. keep_partial：取消时仍然给一棵没扫完的树。
    let job = gleam_job_begin();
    gleam_job_cancel(job);
    let req = CString::new(serde_json::json!({"root": root, "mode": "folder", "job": job, "keep_partial": true}).to_string()).unwrap();
    let out = take(unsafe { gleam_index_build(req.as_ptr(), None, std::ptr::null_mut()) });
    assert_eq!(out["cancelled"], true);
    assert_eq!(out["partial"], true);
    let h = out["handle"].as_u64().unwrap();
    let f = gleam_core::index::with(h, |t| t.flags(0)).unwrap();
    assert_ne!(f & gleam_core::index::node::F_TRUNCATED_HERE, 0);
    gleam_core::index::free(h);
}

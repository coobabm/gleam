//! 取消。这些测试会调用全局的 gleam_cancel()，单独放一个测试程序（单独的进程），
//! 免得取消掉别的测试正在进行的调用；文件里的测试也一个一个跑。

mod common;

use common::*;
use gleam_core::{clean, gleam_begin, gleam_cancel, gleam_clean, gleam_scan, gleam_string_free, live_calls, CancelToken};
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};

static LOCK: Mutex<()> = Mutex::new(());

fn lock() -> MutexGuard<'static, ()> {
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

fn call(f: extern "C" fn(*const c_char, gleam_core::EventCallback, *mut c_void) -> *mut c_char, input: &str, cb: gleam_core::EventCallback, ctx: *mut c_void) -> String {
    let c = CString::new(input).unwrap();
    let raw = f(c.as_ptr(), cb, ctx);
    let out = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_string_free(raw);
    out
}

fn clean_json(home: &Path, paths: &[PathBuf], op: Option<u64>) -> String {
    let seen = seen_now(home, paths);
    let paths: Vec<String> = paths.iter().map(|p| s(p)).collect();
    let mut v = serde_json::json!({ "home": s(home), "paths": paths, "seen": seen });
    if let Some(op) = op {
        v["op"] = op.into();
    }
    v.to_string()
}

#[test]
fn cancel_survives_next_call() {
    let _g = lock();
    let a = CancelToken::register(None);
    gleam_cancel();
    let b = CancelToken::register(None);
    assert!(a.is_cancelled(), "gleam_cancel 应取消正在进行的调用");
    assert!(!b.is_cancelled(), "之后开始的调用不受影响");
    // b 开始不会把 a 重新放行。
    assert!(a.is_cancelled());
}

#[test]
fn cancel_between_begin_and_call_is_honoured() {
    let _g = lock();
    let (home, _) = sandbox("cancel_begin");
    let chrome = home.join("Library/Caches/com.google.Chrome");
    let op = gleam_begin();
    gleam_cancel();
    let out = call(gleam_clean, &clean_json(&home, std::slice::from_ref(&chrome), Some(op)), None, std::ptr::null_mut());
    let report: clean::CleanReport = serde_json::from_str(&out).unwrap();
    assert!(report.cancelled && report.removed.is_empty(), "{out}");
    assert!(chrome.exists());
    // 停止之后新预留的编号照常工作。
    let op = gleam_begin();
    let out = call(gleam_clean, &clean_json(&home, std::slice::from_ref(&chrome), Some(op)), None, std::ptr::null_mut());
    let report: clean::CleanReport = serde_json::from_str(&out).unwrap();
    assert_eq!(report.removed.len(), 1, "{out}");
    assert_eq!(live_calls(), 0);
}

struct State {
    home: PathBuf,
    fired: AtomicBool,
}

/// 第一次 clean_progress 时按“停止”，再在另一个线程里完整地扫一遍（以前新调用会把取消标记清掉）。
extern "C" fn stop_then_rescan(ctx: *mut c_void, json: *const c_char) {
    let st = unsafe { &*(ctx as *const State) };
    let ev: serde_json::Value = serde_json::from_str(&unsafe { CStr::from_ptr(json) }.to_string_lossy()).unwrap();
    if ev["type"] == "clean_progress" && !st.fired.swap(true, Ordering::SeqCst) {
        gleam_cancel();
        let opts = serde_json::json!({ "home": s(&st.home) }).to_string();
        let out = std::thread::spawn(move || call(gleam_scan, &opts, None, std::ptr::null_mut())).join().unwrap();
        assert!(out.contains("\"categories\""), "{out}");
    }
}

#[test]
fn cancel_is_not_revived_by_next_call() {
    let _g = lock();
    let base = fresh("cancel_revive");
    let home = base.join("home");
    let caches = home.join("Library/Caches");
    let items: Vec<PathBuf> = (0..50).map(|i| caches.join(format!("com.example.N{i}"))).collect();
    for it in &items {
        write(&it.join("blob"), 4_000);
    }
    let st = State { home: home.clone(), fired: AtomicBool::new(false) };
    let out = call(gleam_clean, &clean_json(&home, &items, None), Some(stop_then_rescan), &st as *const State as *mut c_void);
    let report: clean::CleanReport = serde_json::from_str(&out).unwrap();
    assert!(report.cancelled, "{out}");
    assert_eq!(report.removed.len(), 1, "{out}");
    assert_eq!(items.iter().filter(|p| p.exists()).count(), 49);
    assert_eq!(live_calls(), 0);
}

#[test]
fn no_live_calls_after_error_json() {
    let _g = lock();
    let out = call(gleam_clean, "{not json", None, std::ptr::null_mut());
    assert!(out.contains("\"error\""));
    let out = call(gleam_clean, "{\"home\": \"/\", \"paths\": []}", None, std::ptr::null_mut());
    assert!(out.contains("\"error\""));
    let out = call(gleam_scan, "{\"home\": \"/System/Volumes/Data\"}", None, std::ptr::null_mut());
    assert!(out.contains("\"error\""));
    assert_eq!(live_calls(), 0, "出错返回的调用也要注销自己的取消标记");
}

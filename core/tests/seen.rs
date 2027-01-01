//! 智能清理只删扫描时看到的那一个东西：同一个路径上换了东西、放回去又重新移走的，一律不删。

mod common;

use common::*;
use gleam_core::clean::{self, test_hooks};
use gleam_core::{scan, seen};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

fn scan_all(home: &Path, volumes: Option<Vec<PathBuf>>, temp: Option<PathBuf>) -> scan::ScanReport {
    let opts = scan::ScanOptions {
        home: Some(s(home)),
        include_ai_models: true,
        include_volume_trash: volumes.is_some(),
        volumes,
        temp_cache: temp,
        ..Default::default()
    };
    scan::run(&opts, &AtomicBool::new(false), &|_| {})
}

fn items(r: &scan::ScanReport) -> Vec<scan::Item> {
    r.categories.iter().flat_map(|c| c.items.clone()).collect()
}

/// 扫描那一刻的标记。
fn seen_of(home: &Path, path: &Path) -> String {
    seen_now(home, &[path.to_path_buf()]).remove(0).unwrap_or_else(|| panic!("没扫到 {}", path.display()))
}

fn request(home: &Path, list: &[(&Path, Option<&str>)]) -> clean::CleanRequest {
    clean::CleanRequest {
        home: Some(s(home)),
        paths: list.iter().map(|(p, _)| s(p)).collect(),
        seen: Some(list.iter().map(|(_, t)| t.map(str::to_string)).collect()),
        ..Default::default()
    }
}

fn run(req: &clean::CleanRequest) -> clean::CleanReport {
    clean::run(req, &AtomicBool::new(false), &|_| {})
}

/// 带着旧标记删 `path`，要被拒绝，而且一个字节都没删。
fn refused(home: &Path, path: &Path, then: &str) {
    let r = run(&request(home, &[(path, Some(then))]));
    assert!(r.removed.is_empty() && r.freed_bytes == 0, "{r:?}");
    assert_eq!(r.failed[0].error, seen::CHANGED, "{r:?}");
    assert!(fs::symlink_metadata(path).is_ok(), "不该删掉 {}", path.display());
}

fn removed(home: &Path, path: &Path, then: &str) {
    let r = run(&request(home, &[(path, Some(then))]));
    assert_eq!(r.removed, [s(path)], "{r:?}");
    assert!(fs::symlink_metadata(path).is_err());
}

#[test]
fn trash_item_replaced_under_the_same_name_is_kept() {
    let (home, _) = sandbox("seen_replaced");
    let trash = home.join(".Trash");
    let old = trash.join("旧的安装包.dmg");
    write(&old, 40_000);
    write(&trash.join("文件夹/a"), 10_000);
    let (file, dir) = (seen_of(&home, &old), seen_of(&home, &trash.join("文件夹")));
    // 在别处清倒了，工具页又移进来一个同名的（大小、修改时间都做成一样）。
    let mtime = fs::metadata(&old).unwrap().modified().unwrap();
    fs::remove_file(&old).unwrap();
    let from = home.join("Downloads/旧的安装包.dmg");
    write(&from, 40_000);
    fs::File::options().write(true).open(&from).unwrap().set_modified(mtime).unwrap();
    fs::rename(&from, &old).unwrap();
    refused(&home, &old, &file);
    fs::remove_dir_all(trash.join("文件夹")).unwrap();
    write(&trash.join("文件夹/我的论文.docx"), 10_000);
    refused(&home, &trash.join("文件夹"), &dir);
    // 重新扫描之后就是它，能删。
    removed(&home, &old, &seen_of(&home, &old));
}

/// 放回原处又移走一次：inode 没变，进废纸篓的时间变了。
#[test]
fn trash_item_put_back_and_moved_again_is_kept() {
    let (home, _) = sandbox("seen_again");
    for name in ["归档.zip", "相册"] {
        let (inside, out) = (home.join(".Trash").join(name), home.join("Downloads").join(name));
        fs::create_dir_all(out.parent().unwrap()).unwrap();
        if name == "相册" { write(&inside.join("1.jpg"), 9_000) } else { write(&inside, 9_000) }
        let then = seen_of(&home, &inside);
        // “@”后面是看的时刻，每次都不同
        let id = |t: &str| t.split('@').next().unwrap().to_string();
        assert_eq!(id(&then), id(&seen_of(&home, &inside)), "没动过就不变");
        fs::rename(&inside, &out).unwrap();
        std::thread::sleep(Duration::from_millis(3));
        fs::rename(&out, &inside).unwrap();
        refused(&home, &inside, &then);
    }
}

/// 废纸篓里的文件被打开改过：原地写的 inode 不变，大小和修改时间变了。
#[test]
fn trash_file_rewritten_in_place_is_kept() {
    let (home, _) = sandbox("seen_rewritten");
    let file = home.join(".Trash/old report.pdf");
    let then = seen_of(&home, &file);
    let old = fs::read(&file).unwrap();
    fs::write(&file, vec![1u8; old.len()]).unwrap();
    refused(&home, &file, &then);
}

/// 已经在废纸篓里的文件夹，扫描之后又往里面存了东西、改了东西：用户没看到，不能跟着清掉。
/// 在访达里看过一眼（改写了 `.DS_Store`）不算。
#[test]
fn trash_folder_that_got_something_new_is_kept() {
    let (home, _) = sandbox("seen_trash_inside");
    let dir = home.join(".Trash/旧项目");
    for f in ["old.bin", "a/b/deep.txt", ".DS_Store"] {
        write(&dir.join(f), 9_000);
    }
    let changes: [(&str, &dyn Fn()); 4] = [
        ("new", &|| write(&dir.join("刚放进来的论文.docx"), 9_000)),
        ("deep", &|| write(&dir.join("a/b/c/x"), 9_000)),
        ("edited", &|| write(&dir.join("a/b/deep.txt"), 9_000)),
        // 旧文件搬进来：文件自己的时间都是旧的，看得出来的是文件夹变了
        ("moved in", &|| fs::rename(home.join("Library/Logs/Foo/old.log"), dir.join("a/old.log")).unwrap()),
    ];
    for (what, change) in changes {
        let then = seen_of(&home, &dir);
        std::thread::sleep(Duration::from_millis(3));
        change();
        let r = run(&request(&home, &[(&dir, Some(&then))]));
        assert!(r.removed.is_empty() && r.freed_bytes == 0 && r.failed[0].error == seen::TOUCHED, "{what}: {r:?}");
    }
    let then = seen_of(&home, &dir);
    std::thread::sleep(Duration::from_millis(3));
    write(&dir.join(".DS_Store"), 6_000);
    removed(&home, &dir, &then);
}

/// 只删掉了一部分：报告里给剩下的新标记，接着删得动；旧标记会说“里面又有改动”。
#[test]
fn half_deleted_trash_folder_can_be_continued() {
    let (home, _) = sandbox("seen_half");
    let _unlock = Unlock(home.clone());
    let dir = home.join(".Trash/旧项目");
    write(&dir.join("a"), 9_000);
    write(&dir.join("留着/b"), 9_000);
    deny_delete(&dir.join("留着/b"));
    let then = seen_of(&home, &dir);
    let r = run(&request(&home, &[(&dir, Some(&then))]));
    assert!(r.removed.is_empty() && r.failed[0].freed > 0, "{r:?}");
    let now = r.failed[0].seen.clone().expect("删掉了一部分，要有新标记");
    unlock_tree(&dir);
    assert_eq!(run(&request(&home, &[(&dir, Some(&then))])).failed[0].error, seen::TOUCHED);
    removed(&home, &dir, &now);
}

/// 扫描之后才下载到缓存里的模型、才打开的应用：用户不知道，不删；扫描时就说过的，用户自己勾了就删。
#[test]
fn what_came_after_the_scan_is_kept() {
    let (home, _) = sandbox("seen_after");
    let tool = home.join("Library/Caches/com.lm.Tool");
    write(&tool.join("junk"), 9_000);
    let then = seen_of(&home, &tool);
    write(&tool.join("models/llama.gguf"), 2_000_000);
    let r = run(&request(&home, &[(&tool, Some(&then))]));
    assert!(r.removed.is_empty() && r.freed_bytes == 0 && r.failed[0].error == seen::MODELS, "{r:?}");
    removed(&home, &tool, &seen_of(&home, &tool));

    let app = home.join("Library/Caches/com.running.App");
    let then = seen_of(&home, &app);
    let mut req = request(&home, &[(&app, Some(&then))]);
    req.running_bundle_ids = vec!["com.Running.app".into()];
    let r = run(&req);
    assert!(r.removed.is_empty() && r.freed_bytes == 0 && r.failed[0].error == seen::USED, "{r:?}");
    let opts = scan::ScanOptions { home: Some(s(&home)), running_bundle_ids: req.running_bundle_ids.clone(), ..Default::default() };
    let known = items(&scan::run(&opts, &AtomicBool::new(false), &|_| {})).into_iter().find(|i| i.path == s(&app)).unwrap();
    assert_eq!((known.selected, known.note.as_deref()), (false, Some("running")));
    req.seen = Some(vec![Some(known.seen)]);
    assert_eq!(run(&req).removed, [s(&app)]);
}

/// 临时缓存：扫描之后有程序打开了里面的文件，也不删。
#[test]
fn temp_cache_opened_after_the_scan_is_kept() {
    let (home, _) = sandbox("seen_opened");
    let temp = home.parent().unwrap().join("C");
    let file = temp.join("clang/ModuleCache/x.pcm");
    write(&file, 20_000);
    let item = items(&scan_all(&home, None, Some(temp.clone()))).into_iter().find(|i| i.name == "clang").unwrap();
    assert!(item.selected);
    let dir = temp.join("clang");
    let mut req = request(&home, &[(&dir, Some(&item.seen))]);
    req.temp_cache = Some(temp);
    let mut tail = std::process::Command::new("/usr/bin/tail").arg("-f").arg(&file).stdout(std::process::Stdio::null()).spawn().unwrap();
    let canon = file.canonicalize().unwrap();
    for _ in 0..100 {
        let q = gleam_core::procs::ProcsRequest { open: Some(vec![s(&canon)]), ..Default::default() };
        if !gleam_core::procs::run(&q).procs.is_empty() { break }
        std::thread::sleep(Duration::from_millis(20));
    }
    let r = run(&req);
    tail.kill().unwrap();
    tail.wait().unwrap();
    assert!(r.removed.is_empty() && r.failed[0].error == seen::USED, "{r:?}");
    assert_eq!(run(&req).removed, [s(&dir)]);
}

/// 应用缓存也一样，哪怕名字和正在运行的应用对不上（`Citro Labs` 里其实是浏览器 ego lite 的缓存）：
/// 里面有文件开着就不预先勾；扫描之后才打开的，删的时候不动它。
#[test]
fn app_cache_held_open_is_kept() {
    let (home, _) = sandbox("seen_app_opened");
    let dir = home.join("Library/Caches/Some Vendor");
    let file = dir.join("Some App/Default/Cache/data_0");
    write(&file, 20_000);
    let look = || items(&scan_all(&home, None, None)).into_iter().find(|i| i.path == s(&dir)).unwrap();
    let before = look();
    assert!(before.selected && before.note.is_none(), "{before:?}");
    let mut tail = std::process::Command::new("/usr/bin/tail").arg("-f").arg(&file).stdout(std::process::Stdio::null()).spawn().unwrap();
    // 子进程打开文件要一点时间。
    let during = (0..100).map(|_| look()).find(|i| !i.selected || { std::thread::sleep(Duration::from_millis(20)); false });
    let r = run(&request(&home, &[(&dir, Some(&before.seen))]));
    tail.kill().unwrap();
    tail.wait().unwrap();
    let during = during.expect("应当看出有进程正开着它");
    assert_eq!(during.note.as_deref(), Some("running"));
    assert!(during.reason.unwrap().contains("tail"));
    assert!(r.removed.is_empty() && r.failed[0].error == seen::USED, "{r:?}");
    assert!(file.exists());
    removed(&home, &dir, &before.seen);
}

/// 打开确认框之前重新看勾着的几项：只看它们，大小是现在的，变了的说明原因；没变的照旧，标记还能用。
#[test]
fn looking_again_at_the_ticked_items() {
    let (home, _) = sandbox("seen_only");
    let caches = home.join("Library/Caches");
    let (tool, chrome, running, trash, gone) = (caches.join("com.lm.Tool"), caches.join("com.google.Chrome"),
        caches.join("com.running.App"), home.join(".Trash/旧项目"), home.join("Library/Logs/Foo"));
    write(&tool.join("junk"), 9_000);
    write(&trash.join("old.bin"), 9_000);
    let paths = [&tool, &chrome, &running, &trash, &gone].map(|p| p.to_path_buf());
    let seen: Vec<String> = seen_now(&home, &paths).into_iter().map(Option::unwrap).collect();
    std::thread::sleep(Duration::from_millis(3));
    write(&tool.join("models/llama.gguf"), 2_000_000);
    write(&chrome.join("Default/more"), 500_000);
    write(&trash.join("论文.docx"), 9_000);
    fs::remove_dir_all(&gone).unwrap();
    let opts = scan::ScanOptions {
        home: Some(s(&home)),
        running_bundle_ids: vec!["com.running.App".into()],
        only: Some(paths.iter().map(|p| s(p)).zip(seen).collect()),
        ..Default::default()
    };
    let now = items(&scan::run(&opts, &AtomicBool::new(false), &|_| {}));
    let of = |p: &Path| now.iter().find(|i| i.path == s(p));
    assert_eq!(now.len(), 4, "{now:?}");
    assert!(of(&gone).is_none());
    assert_eq!(of(&tool).unwrap().changed.as_deref(), Some(seen::what(seen::MODELS)));
    assert_eq!(of(&running).unwrap().changed.as_deref(), Some(seen::what(seen::USED)));
    assert_eq!(of(&trash).unwrap().changed.as_deref(), Some("扫描之后里面又有改动"));
    let c = of(&chrome).unwrap();
    assert!(c.changed.is_none() && c.bytes > 900_000, "{c:?}");
    removed(&home, &chrome, &c.seen);
    // 重新看过、用户还是勾上的：带着新标记就能删。
    removed(&home, &trash, &of(&trash).unwrap().seen);
}

/// 应用开着时缓存一直在变：里面多了、少了、重写了东西，照常能删；整个被换掉的才拦。
#[test]
fn caches_that_only_changed_inside_are_still_removed() {
    let (home, _) = sandbox("seen_caches");
    let caches = home.join("Library/Caches");
    let chrome = caches.join("com.google.Chrome");
    let then = seen_of(&home, &chrome);
    write(&chrome.join("Default/Cache/data_9"), 5_000);
    write(&chrome.join("新的一层/x"), 5_000);
    fs::remove_file(chrome.join("Default/Cache/data_0")).unwrap();
    fs::write(chrome.join("Default/Cache/data_1"), "x").unwrap();
    removed(&home, &chrome, &then);
    // 第一层就是一个文件的缓存：接着写还是它。
    let log = home.join("Library/Logs/app.log");
    write(&log, 9_000);
    let then = seen_of(&home, &log);
    use std::io::Write;
    fs::File::options().append(true).open(&log).unwrap().write_all(&[1; 9_000]).unwrap();
    removed(&home, &log, &then);
    // 整个换掉：文件夹删了重建、文件换成文件夹。
    let brew = caches.join("Homebrew");
    let then = seen_of(&home, &brew);
    fs::rename(&brew, home.join("留着")).unwrap();
    write(&brew.join("downloads/new"), 9_000);
    refused(&home, &brew, &then);
    write(&log, 9_000);
    let then = seen_of(&home, &log);
    fs::remove_file(&log).unwrap();
    write(&log.join("x"), 9_000);
    refused(&home, &log, &then);
}

/// 核对已经通过、父目录也打开了，动手前的一瞬间被换掉。
#[test]
fn replaced_just_before_removal_is_kept() {
    let (home, _) = sandbox("seen_race");
    let file = home.join(".Trash/old report.pdf");
    let dir = home.join("Library/Caches/com.google.Chrome");
    let (a, b) = (seen_of(&home, &file), seen_of(&home, &dir));
    let fired = Arc::new(AtomicBool::new(false));
    for (path, then) in [(&file, &a), (&dir, &b)] {
        let (real, aside, fired) = (path.canonicalize().unwrap(), home.join("aside"), fired.clone());
        let is_dir = real.is_dir();
        fired.store(false, Ordering::SeqCst);
        let inner = fired.clone();
        test_hooks::set_before_remove(Some(Arc::new(move |p: &Path| {
            if p == real && !inner.swap(true, Ordering::SeqCst) {
                fs::rename(&real, &aside).unwrap();
                write(&if is_dir { real.join("重要.txt") } else { real.clone() }, 30_000);
            }
        })));
        refused(&home, path, then);
        // 命令行里手写的路径没有扫描标记，也以核对那一刻看到的为准。
        fired.store(false, Ordering::SeqCst);
        let _ = std::process::Command::new("rm").arg("-rf").arg(home.join("aside")).status();
        let r = run(&clean::CleanRequest { home: Some(s(&home)), paths: vec![s(path)], ..Default::default() });
        assert!(r.removed.is_empty() && fired.load(Ordering::SeqCst) && path.exists(), "{r:?}");
        test_hooks::set_before_remove(None);
        let _ = std::process::Command::new("rm").arg("-rf").arg(home.join("aside")).status();
    }
}

/// 说不清扫描时看到了什么就不删：少一个标记、数目对不上、C 接口整个没带。
#[test]
fn no_token_no_removal() {
    let (home, _) = sandbox("seen_missing");
    let (file, logs) = (home.join(".Trash/old report.pdf"), home.join("Library/Logs/Foo"));
    let then = seen_of(&home, &file);
    let r = run(&request(&home, &[(&file, None), (&logs, Some(&seen_of(&home, &logs)))]));
    assert_eq!((r.removed, r.failed[0].error.as_str()), (vec![s(&logs)], seen::UNSEEN));
    let mut req = request(&home, &[(&file, Some(&then))]);
    req.seen.as_mut().unwrap().push(Some(then.clone()));
    assert!(run(&req).removed.is_empty() && file.exists());
    let raw = serde_json::json!({ "home": s(&home), "paths": [s(&file)] }).to_string();
    let c = std::ffi::CString::new(raw).unwrap();
    let out = gleam_core::gleam_clean(c.as_ptr(), None, std::ptr::null_mut());
    let text = unsafe { std::ffi::CStr::from_ptr(out) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(out);
    assert!(text.contains("\"error\"") && file.exists(), "{text}");
}

/// 每一类扫出来的东西，带着它自己的标记都删得掉：扫描和删除算出来的标记是同一个。
#[test]
fn every_scanned_item_carries_a_token_that_works() {
    let (home, _) = sandbox("seen_all");
    let base = home.parent().unwrap().to_path_buf();
    let uid = unsafe { libc::getuid() };
    let vol = base.join("vol");
    write(&vol.join(format!(".Trashes/{uid}/old.mov")), 40_000);
    let temp = base.join("C");
    write(&temp.join("clang/x"), 20_000);
    write(&home.join(".cache/torch/hub/checkpoints/resnet50-0676ba61.pth"), 20_000);
    write(&home.join(".cache/huggingface/hub/models--Org--A/blobs/x"), 20_000);
    write(&home.join(".lmstudio/models/org/model/m.gguf"), 20_000);
    write(&home.join("Library/Caches/某个应用 (副本)/数据"), 20_000);
    let report = scan_all(&home, Some(vec![vol.clone()]), Some(temp.clone()));
    let all: Vec<scan::Item> = items(&report).into_iter().filter(|i| !i.view_only).collect();
    let groups: std::collections::BTreeSet<&str> = all.iter().map(|i| i.group.as_str()).collect();
    for g in ["temp_cache", "volume_trash", "trash", "torch", "huggingface", "lmstudio", "app_cache", "npm"] {
        assert!(groups.contains(g), "没造出 {g}：{groups:?}");
    }
    let req = clean::CleanRequest {
        paths: all.iter().map(|i| i.path.clone()).collect(),
        seen: Some(all.iter().map(|i| Some(i.seen.clone())).collect()),
        include_volume_trash: true,
        volumes: Some(vec![vol]),
        temp_cache: Some(temp),
        home: Some(s(&home)),
        ..Default::default()
    };
    let r = run(&req);
    assert!(r.failed.is_empty(), "{:?}", r.failed);
    assert_eq!(r.removed.len(), all.len());
}

/// 访达放在废纸篓里的 .DS_Store 记着「放回原处」的位置，不是用户扔的。
#[test]
fn finders_own_file_in_the_trash_is_left_alone() {
    let (home, _) = sandbox("seen_dsstore");
    let own = home.join(".Trash/.DS_Store");
    write(&own, 6_000);
    assert_eq!(seen_now(&home, std::slice::from_ref(&own)), [None]);
    assert!(clean::validate(&own, &home).is_err());
    assert!(clean::validate(&home.join(".Trash/.ds_store"), &home).is_err());
}

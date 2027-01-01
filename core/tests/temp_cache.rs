//! 用户临时缓存（`/private/var/folders/…/C`）和拖放副本：只列认识的，删除时同样的条件再核对一遍。
//! 临时缓存用沙盒里的目录代替（`temp_cache` 字段，只有测试能设）。

mod common;

use common::*;
use gleam_core::{clean, scan};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, SystemTime};

/// 离开作用域时一定结束掉的子进程。
struct Kill(Child);
impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// 沙盒里的 `C` 目录。
fn temp_root(home: &Path) -> PathBuf {
    let c = home.parent().unwrap().join("C");
    for name in [
        "clang/ModuleCache/A/x.pcm",
        "com.vendor.Player/com.apple.metal/functions.data",
        "com.vendor.Player.helper/com.apple.metal/functions.data",
        "com.maker.ego.helper/data",
        "com.other.Idle.helper.GPU/data",
        "com.apple.metal/1/functions.data",
        "com.apple.metalfe/modules/x",
        "com.apple.Safari/db",
        "com.apple.WebPrivacy/db",
        "LaunchNext/state",
        "com.crowdstrike.falcon.Agent/x",
        "dev.gleam.Gleam/x",
    ] {
        write(&c.join(name), 20_000);
    }
    write(&c.join("com.vendor.lockfile"), 5_000);
    write(&c.join("outside/keep.txt"), 5_000);
    symlink(c.join("outside"), c.join("com.vendor.Linked")).unwrap();
    c
}

fn options(home: &Path, temp: Option<&Path>, running: &[&str]) -> scan::ScanOptions {
    scan::ScanOptions {
        home: Some(s(home)),
        temp_cache: temp.map(Path::to_path_buf),
        running_bundle_ids: running.iter().map(|r| r.to_string()).collect(),
        ..Default::default()
    }
}

fn caches(opts: &scan::ScanOptions) -> Vec<scan::Item> {
    let mut r = scan::run(opts, &AtomicBool::new(false), &|_| {});
    let c = r.categories.iter_mut().find(|c| c.id == "user_caches").unwrap();
    std::mem::take(&mut c.items)
}

fn request(home: &Path, temp: Option<&Path>, paths: &[PathBuf]) -> clean::CleanRequest {
    clean::CleanRequest {
        home: Some(s(home)),
        temp_cache: temp.map(Path::to_path_buf),
        paths: paths.iter().map(|p| s(p)).collect(),
        ..Default::default()
    }
}

fn run_clean(req: &clean::CleanRequest) -> clean::CleanReport {
    clean::run(req, &AtomicBool::new(false), &|_| {})
}

#[test]
fn lists_only_known_folders() {
    let (home, _) = sandbox("v1_temp_list");
    let c = temp_root(&home);
    let items = caches(&options(&home, Some(&c), &["com.vendor.Player", "com.maker.ego.lite"]));
    let temp: Vec<&scan::Item> = items.iter().filter(|i| i.group == "temp_cache").collect();
    let mut names: Vec<&str> = temp.iter().map(|i| i.name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(
        names,
        [
            "clang",
            "com.apple.metal",
            "com.apple.metalfe",
            "com.maker.ego.helper",
            "com.other.Idle.helper.GPU",
            "com.vendor.Player",
            "com.vendor.Player.helper",
        ]
    );
    let get = |n: &str| *temp.iter().find(|i| i.name == n).unwrap();
    for n in ["clang", "com.other.Idle.helper.GPU"] {
        assert!(get(n).selected && get(n).note.is_none(), "{n}");
    }
    // 父应用在运行：本体、辅助进程（包括名字对不上前缀的那种）都不勾。
    for n in ["com.vendor.Player", "com.vendor.Player.helper", "com.maker.ego.helper"] {
        assert!(!get(n).selected, "{n}");
        assert_eq!(get(n).note.as_deref(), Some("running"), "{n}");
    }
    for n in ["com.apple.metal", "com.apple.metalfe"] {
        assert!(!get(n).selected, "{n}");
        assert_eq!(get(n).note.as_deref(), Some("shader_cache"), "{n}");
        assert!(get(n).reason.as_deref().unwrap().contains("重新编译着色器"), "{n}");
    }
}

/// 换了家目录就不碰真实的临时缓存，扫描和删除都一样；外部 JSON 也指定不了这个目录。
#[test]
fn real_temp_folder_is_out_of_reach_for_another_home() {
    let (home, _) = sandbox("v1_temp_other_home");
    let c = temp_root(&home);
    assert!(caches(&options(&home, None, &[])).iter().all(|i| i.group != "temp_cache"));
    assert!(clean::validate(&c.join("clang"), &home).is_err());

    let out = Command::new("getconf").arg("DARWIN_USER_CACHE_DIR").output().unwrap();
    let real = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
    // 只核对，不删除。
    for name in fs::read_dir(&real).into_iter().flatten().flatten().map(|e| e.file_name()) {
        assert!(clean::validate(&real.join(&name), &home).is_err(), "{name:?}");
    }

    let json = format!("{{\"home\": {:?}, \"temp_cache\": {:?}, \"now\": 1, \"paths\": []}}", s(&home), s(&c));
    let req: clean::CleanRequest = serde_json::from_str(&json).unwrap();
    assert!(req.temp_cache.is_none() && req.now.is_none());
    let opts: scan::ScanOptions = serde_json::from_str(&json).unwrap();
    assert!(opts.temp_cache.is_none() && opts.now.is_none());
}

#[test]
fn delete_checks_the_same_rules_again() {
    let (home, _) = sandbox("v1_temp_delete");
    let c = temp_root(&home);
    let refused = [
        c.clone(),
        c.join("com.apple.Safari"),
        c.join("com.apple.WebPrivacy"),
        c.join("LaunchNext"),
        c.join("com.crowdstrike.falcon.Agent"),
        c.join("dev.gleam.Gleam"),
        c.join("COM.APPLE.SAFARI"),
        c.join("Com.vendor.Player"),                   // 大小写和磁盘上不一致
        c.join("com.vendor.player"),
        c.join("Clang"),
        c.join("com.vendor.lockfile"),                 // 不是文件夹
        c.join("com.vendor.Linked"),                   // 符号链接
        c.join("com.vendor.Linked/keep.txt"),
        c.join("com.vendor.Player/com.apple.metal"),   // 只能整个删
        c.join("clang/ModuleCache"),
        c.join("clang/ModuleCache/A/x.pcm"),
        c.join("com.vendor.Player/../com.apple.Safari"),
        c.parent().unwrap().to_path_buf(),
    ];
    let report = run_clean(&request(&home, Some(&c), &refused));
    assert!(report.removed.is_empty(), "{report:?}");
    assert_eq!(report.failed.len(), refused.len());
    assert!(c.join("com.apple.Safari/db").exists() && c.join("outside/keep.txt").exists());

    let wanted = [c.join("clang"), c.join("com.vendor.Player"), c.join("com.apple.metal")];
    let report = run_clean(&request(&home, Some(&c), &wanted));
    assert_eq!(report.removed.len(), 3, "{report:?}");
    assert!(wanted.iter().all(|p| !p.exists()));
    assert!(c.join("com.vendor.Player.helper").exists() && c.join("com.apple.metalfe").exists());
    assert_eq!(report.freed_bytes, report.reclaimed_bytes);
}

/// 根目录是符号链接、或者别人也能写，规则就不成立。
#[test]
fn untrustworthy_root_disables_the_rules() {
    use std::os::unix::fs::PermissionsExt;
    let (home, _) = sandbox("v1_temp_root");
    let c = temp_root(&home);
    let link = c.with_file_name("C-link");
    symlink(&c, &link).unwrap();
    assert!(caches(&options(&home, Some(&link), &[])).iter().all(|i| i.group != "temp_cache"));
    assert!(clean::validate_as(&link.join("clang"), &request(&home, Some(&link), &[])).is_err());
    assert!(clean::validate_as(&c.join("clang"), &request(&home, Some(&link), &[])).is_err());
    assert!(clean::validate_as(&c.join("clang"), &request(&home, Some(&c), &[])).is_ok());
    fs::set_permissions(&c, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(clean::validate_as(&c.join("clang"), &request(&home, Some(&c), &[])).is_err());
}

/// bundle id 对不上也没关系：有进程正打开着里面的文件就不默认勾。
#[test]
fn open_files_count_as_running() {
    let (home, _) = sandbox("v1_temp_open");
    let c = temp_root(&home);
    let held = c.join("com.other.Idle.helper.GPU/data");
    let child = Command::new("/usr/bin/tail").arg("-f").arg(&held).stdout(Stdio::null()).spawn().unwrap();
    let _kill = Kill(child);
    let find = || {
        let items = caches(&options(&home, Some(&c), &[]));
        items.into_iter().find(|i| i.name == "com.other.Idle.helper.GPU").unwrap()
    };
    // 子进程打开文件要一点时间。
    let it = (0..50).map(|_| find()).find(|i| !i.selected || { std::thread::sleep(Duration::from_millis(100)); false });
    let it = it.expect("应当看出有进程正开着它");
    assert_eq!(it.note.as_deref(), Some("running"));
    assert!(it.reason.unwrap().contains("tail"));
}

// ---- 拖放副本 --------------------------------------------------------------

const DRAG: &str = "com.apple.SwiftUI.Drag-54351FAB-9F8A-4041-8CEF-B907B56213CD";

#[test]
fn drag_copies_need_a_day_of_rest() {
    let (home, _) = sandbox("v1_drag");
    let dir = home.join("Library/Caches");
    write(&dir.join(DRAG).join("Some.app/Contents/MacOS/Some"), 50_000);
    write(&dir.join("com.apple.SwiftUI.Drag-not-a-uuid/x"), 50_000);
    write(&dir.join("com.apple.SwiftUI.Other/x"), 50_000);
    let later = |hours: u64| Some(SystemTime::now() + Duration::from_secs(hours * 3600));
    let drags = |now| {
        let items = caches(&scan::ScanOptions { now, ..options(&home, None, &[]) });
        assert!(!items.iter().any(|i| i.path.contains("com.apple.") && i.group != "drag_copy"), "{items:?}");
        items.into_iter().filter(|i| i.group == "drag_copy").collect::<Vec<_>>()
    };
    // 刚放下的、还差一点到一天的不列，也删不掉。
    for now in [None, later(23)] {
        assert!(drags(now).is_empty());
        let req = clean::CleanRequest { now, ..request(&home, None, &[dir.join(DRAG)]) };
        assert!(run_clean(&req).removed.is_empty());
    }
    let found = drags(later(25));
    assert_eq!(found.len(), 1);
    assert_eq!(found[0].name, DRAG);
    assert!(found[0].selected);

    let at = |p: PathBuf| clean::CleanRequest { now: later(25), ..request(&home, None, &[p]) };
    for bad in [
        dir.join(DRAG).join("Some.app"),
        dir.join("com.apple.SwiftUI.Drag-not-a-uuid"),
        dir.join("com.apple.SwiftUI.Other"),
        dir.join(DRAG.to_lowercase()),
        dir.join("com.apple.Safari"),
    ] {
        assert!(run_clean(&at(bad.clone())).removed.is_empty(), "{}", bad.display());
    }
    assert!(dir.join(DRAG).join("Some.app/Contents/MacOS/Some").exists());
    assert_eq!(run_clean(&at(dir.join(DRAG))).removed.len(), 1);
    assert!(!dir.join(DRAG).exists());
    assert!(dir.join("com.apple.Safari/WebKitCache").exists());
}

/// 副本变成符号链接时不跟过去。
#[test]
fn drag_copy_symlink_is_refused() {
    let (home, outside) = sandbox("v1_drag_link");
    let link = home.join("Library/Caches").join(DRAG);
    symlink(&outside, &link).unwrap();
    let now = Some(SystemTime::now() + Duration::from_secs(48 * 3600));
    let items = caches(&scan::ScanOptions { now, ..options(&home, None, &[]) });
    assert!(items.iter().all(|i| i.group != "drag_copy"));
    for p in [link.clone(), link.join("precious.txt")] {
        assert!(run_clean(&clean::CleanRequest { now, ..request(&home, None, &[p]) }).removed.is_empty());
    }
    assert!(outside.join("precious.txt").exists());
}

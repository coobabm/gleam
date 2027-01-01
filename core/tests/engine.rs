//! 在临时造的假家目录上测扫描和删除，不碰真实文件。

mod common;

use common::*;
use gleam_core::{clean, scan};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Mutex, MutexGuard};
use std::time::Duration;

/// 调用 gleam_* 的测试串行跑（C 接口有进程级的状态）。会调 gleam_cancel 的测试在 tests/cancel.rs 里。
static FFI_LOCK: Mutex<()> = Mutex::new(());

fn ffi_lock() -> MutexGuard<'static, ()> {
    FFI_LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

fn run_scan(home: &Path) -> scan::ScanReport {
    let opts = scan::ScanOptions {
        home: Some(home.to_string_lossy().into_owned()),
        running_bundle_ids: vec!["com.running.app".into()],
        ..Default::default()
    };
    scan::run(&opts, &AtomicBool::new(false), &|_| {})
}

#[test]
fn scan_sorts_items_into_categories() {
    let (home, _) = sandbox("scan");
    let report = run_scan(&home);
    let ids: Vec<&str> = report.categories.iter().map(|c| c.id.as_str()).collect();
    assert_eq!(ids, ["user_caches", "logs", "xcode", "dev_caches", "trash"]);

    let cat = |id: &str| report.categories.iter().find(|c| c.id == id).unwrap();
    let names = |id: &str| cat(id).items.iter().map(|i| i.name.clone()).collect::<Vec<_>>();

    let user = names("user_caches");
    assert!(user.contains(&"com.google.Chrome".to_string()));
    assert!(!user.iter().any(|n| n.starts_with("com.apple.")), "不应扫到 com.apple.*: {user:?}");
    assert!(!user.contains(&"Homebrew".to_string()), "Homebrew 应归到开发缓存");
    assert!(!user.contains(&"link-to-outside".to_string()), "符号链接不应算大小");

    let running = cat("user_caches").items.iter().find(|i| i.name == "com.running.App").unwrap();
    assert!(!running.selected);
    assert_eq!(running.note.as_deref(), Some("running"));

    let dev = cat("dev_caches");
    assert!(dev.items.iter().any(|i| i.name == "Homebrew" && i.selected));
    assert!(dev.items.iter().any(|i| i.name == "_cacache" && i.group == "npm"));
    assert!(dev.items.iter().any(|i| i.name == "ms-playwright" && !i.selected));
    assert!(!dev.items.iter().any(|i| i.name == "_logs"));

    let xcode = cat("xcode");
    assert!(xcode.items.iter().any(|i| i.group == "derived_data" && i.selected));
    assert!(xcode.items.iter().any(|i| i.group == "device_support" && !i.selected));

    assert_eq!(names("trash"), ["old report.pdf"]);
    assert_eq!(names("logs"), ["Foo"]);
}

#[test]
fn sizes_match_du() {
    let (home, _) = sandbox("du");
    let report = run_scan(&home);
    for c in &report.categories {
        for item in &c.items {
            assert_eq!(item.bytes, du_bytes(Path::new(&item.path)), "{}", item.path);
        }
    }
}

#[test]
fn hard_links_counted_once() {
    let (home, _) = sandbox("hardlink");
    let dir = home.join("Library/Caches/org.example.Linked");
    write(&dir.join("a"), 100_000);
    fs::hard_link(dir.join("a"), dir.join("b")).unwrap();
    let report = run_scan(&home);
    let item = report.categories[0].items.iter().find(|i| i.name == "org.example.Linked").unwrap();
    assert_eq!(item.files, 2);
    assert_eq!(item.bytes, du_bytes(&dir));
}

#[test]
fn validate_rejects_everything_outside_the_rules() {
    let (home, outside) = sandbox("validate");
    let caches = home.join("Library/Caches");
    let rejected = [
        caches.clone(),                                   // 根目录本身
        home.join("Library"),                             // 根目录之上
        caches.join("com.apple.Safari"),                  // 系统缓存
        caches.join("COM.APPLE.SAFARI"),                  // 换个大小写也不行
        caches.join("link-to-outside/precious.txt"),      // 经过符号链接逃出去
        caches.join("com.google.Chrome/../../Preferences"), // ..
        home.join(".npm/_logs"),                          // 允许名单之外
        outside.join("precious.txt"),                     // 规则以外
        PathBuf::from("Library/Caches/com.google.Chrome"), // 相对路径
    ];
    for p in &rejected {
        assert!(clean::validate(p, &home).is_err(), "应当拒绝 {}", p.display());
    }
    let accepted = [
        caches.join("com.google.Chrome"),
        caches.join("com.google.Chrome/Default/Cache/data_0"),
        caches.join("link-to-outside"), // 删的是链接本身
        home.join(".npm/_cacache"),
        home.join(".Trash/old report.pdf"),
        home.join("Library/Developer/Xcode/DerivedData/Proj-abc"),
    ];
    for p in &accepted {
        assert!(clean::validate(p, &home).is_ok(), "应当允许 {}", p.display());
    }
}

#[test]
fn clean_removes_only_what_was_asked() {
    let (home, outside) = sandbox("clean");
    let caches = home.join("Library/Caches");
    let chrome = caches.join("com.google.Chrome");
    let trash_item = home.join(".Trash/old report.pdf");
    let link = caches.join("link-to-outside");
    let expected = du_bytes(&chrome) + du_bytes(&trash_item);

    let req = clean::CleanRequest {
        home: Some(home.to_string_lossy().into_owned()),
        paths: vec![
            chrome.to_string_lossy().into_owned(),
            trash_item.to_string_lossy().into_owned(),
            link.to_string_lossy().into_owned(),
            caches.join("com.apple.Safari").to_string_lossy().into_owned(),
            outside.join("precious.txt").to_string_lossy().into_owned(),
        ],
        ..Default::default()
    };
    let events = std::sync::Mutex::new(Vec::new());
    let report = clean::run(&req, &AtomicBool::new(false), &|v| events.lock().unwrap().push(v));

    assert_eq!(report.removed.len(), 3, "{report:?}");
    assert_eq!(report.failed.len(), 2, "{report:?}");
    assert!(!chrome.exists());
    assert!(!trash_item.exists());
    assert!(fs::symlink_metadata(&link).is_err(), "链接本身应被删除");
    // 链接指向的目录和其他东西都还在。
    assert!(outside.join("precious.txt").exists());
    assert!(caches.join("com.apple.Safari/WebKitCache").exists());
    assert!(caches.exists(), "根目录本身不能删");
    assert!(caches.join("Homebrew/downloads/bottle.tar.gz").exists());
    assert_eq!(report.freed_bytes, expected);

    let events = events.into_inner().unwrap();
    let progress = events.iter().filter(|e| e["type"] == "clean_progress").count();
    assert_eq!(progress, 5);
    assert_eq!(events.last().unwrap()["type"], "clean_finished");
}

#[test]
fn ffi_round_trip() {
    let _g = ffi_lock();
    let (home, _) = sandbox("ffi");
    let opts = CString::new(format!("{{\"home\": {:?}, \"categories\": [\"trash\"]}}", home.to_string_lossy())).unwrap();
    let raw = gleam_core::gleam_scan(opts.as_ptr(), None, std::ptr::null_mut());
    let json = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    let report: scan::ScanReport = serde_json::from_str(&json).unwrap();
    assert_eq!(report.categories.len(), 1);
    assert_eq!(report.categories[0].items[0].name, "old report.pdf");

    let bad = CString::new("{not json").unwrap();
    let raw = gleam_core::gleam_clean(bad.as_ptr(), None, std::ptr::null_mut());
    let json = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    assert!(json.contains("error"));
}

fn clean_paths(home: &Path, paths: &[PathBuf]) -> clean::CleanReport {
    let req = clean::CleanRequest {
        home: Some(s(home)),
        paths: paths.iter().map(|p| s(p)).collect(),
        ..Default::default()
    };
    clean::run(&req, &AtomicBool::new(false), &|_| {})
}

fn ffi_json(f: extern "C" fn(*const c_char, gleam_core::EventCallback, *mut c_void) -> *mut c_char, input: &str) -> String {
    let c = CString::new(input).unwrap();
    let raw = f(c.as_ptr(), None, std::ptr::null_mut());
    let out = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    out
}

// ---- 规则 ----------------------------------------------------------------

#[test]
fn scan_skips_state_folders_and_splits_poetry() {
    let (home, _) = sandbox("statefolders");
    let caches = home.join("Library/Caches");
    write(&caches.join("ms-playwright-mcp/mcp-chrome-x/Default/Cookies"), 10_000);
    write(&caches.join("pypoetry/virtualenvs/p-py3.12/bin/python"), 10_000);
    write(&caches.join("pypoetry/cache/x"), 10_000);
    write(&caches.join("ccache/a"), 10_000);
    write(&caches.join("PassKit/b"), 10_000);
    let report = run_scan(&home);
    let all: Vec<&scan::Item> = report.categories.iter().flat_map(|c| c.items.iter()).collect();
    for bad in ["ms-playwright-mcp", "PassKit", "virtualenvs"] {
        assert!(!all.iter().any(|i| i.path.contains(bad)), "{bad} 不应出现：{all:?}");
    }
    let user = &report.categories.iter().find(|c| c.id == "user_caches").unwrap().items;
    assert!(!user.iter().any(|i| i.name == "pypoetry" || i.name == "ccache"));
    let dev = &report.categories.iter().find(|c| c.id == "dev_caches").unwrap().items;
    let poetry = dev.iter().find(|i| i.group == "poetry").expect("pypoetry/cache 应归到开发缓存");
    assert_eq!(poetry.name, "cache");
    assert!(poetry.selected);
    let ccache = dev.iter().find(|i| i.name == "ccache").unwrap();
    assert!(!ccache.selected);
    // 规则上也删不了。
    assert!(clean::validate(&caches.join("pypoetry/virtualenvs"), &home).is_err());
    assert!(clean::validate(&caches.join("ms-playwright-mcp"), &home).is_err());
    assert!(clean::validate(&caches.join("pypoetry/cache"), &home).is_ok());
}

#[test]
fn running_detection_covers_suffix_vendor_and_xcode() {
    let (home, _) = sandbox("running");
    let caches = home.join("Library/Caches");
    write(&caches.join("com.running.App.ShipIt/x"), 10_000);
    write(&caches.join("com.running.AppOther/x"), 10_000); // 不是 “id.” 开头，不算
    write(&caches.join("Google/Chrome/x"), 10_000);
    write(&caches.join("com.apple.dt.Xcode/x"), 10_000);
    // 用公司或应用的名字起名的：对着 id 里的一段认，空格和连字符不算；认不出的、太短的不算。
    for name in ["Citro Labs/ego lite", "Codex", "Night-Owl", "Microsoft Edge", "Other Labs", "ego"] {
        write(&caches.join(name).join("x"), 10_000);
    }
    let ids = ["com.running.app", "com.google.Chrome", "com.apple.dt.Xcode", "com.citrolabs.ego.lite", "com.openai.codex", "net.nightowl.Player", "com.microsoft.edgemac"];
    let opts = scan::ScanOptions {
        home: Some(s(&home)),
        running_bundle_ids: ids.map(String::from).to_vec(),
        ..Default::default()
    };
    let report = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    let items: Vec<&scan::Item> = report.categories.iter().flat_map(|c| c.items.iter()).collect();
    let find = |name: &str| *items.iter().find(|i| i.name == name).unwrap_or_else(|| panic!("缺 {name}"));
    for name in ["com.running.App.ShipIt", "Google", "com.running.App", "com.apple.dt.Xcode", "Citro Labs", "Codex", "Night-Owl", "Microsoft Edge"] {
        let it = find(name);
        assert!(!it.selected, "{name}");
        assert_eq!(it.note.as_deref(), Some("running"), "{name}");
    }
    for name in ["com.running.AppOther", "Other Labs", "ego"] {
        assert!(find(name).selected, "{name}");
    }
    // DerivedData 在 Xcode 开着时照常勾选。
    let dd = items.iter().find(|i| i.group == "derived_data").unwrap();
    assert!(dd.selected && dd.note.is_none());
}

#[test]
fn summary_only_report_omits_items_but_events_keep_them() {
    let (home, _) = sandbox("summary");
    let opts = scan::ScanOptions { home: Some(s(&home)), summary_only: true, ..Default::default() };
    let events = Mutex::new(Vec::new());
    let report = scan::run(&opts, &AtomicBool::new(false), &|v| events.lock().unwrap().push(v));
    let full = run_scan(&home);
    assert_eq!(report.total_bytes, full.total_bytes);
    assert!(report.categories.iter().all(|c| c.items.is_empty()));
    assert_eq!(report.categories.len(), 5);
    let events = events.into_inner().unwrap();
    let event_items: usize = events
        .iter()
        .filter(|e| e["type"] == "category_done")
        .map(|e| e["category"]["items"].as_array().unwrap().len())
        .sum();
    assert_eq!(event_items, full.categories.iter().map(|c| c.items.len()).sum::<usize>());
}

// ---- 核对 ----------------------------------------------------------------

#[test]
fn validate_rejects_unicode_aliases_of_denied_names() {
    let (home, _) = sandbox("alias");
    let caches = home.join("Library/Caches");
    write(&caches.join("CloudKit/db"), 10_000);
    write(&caches.join("GeoServices/x"), 10_000);
    let aliases = [
        (caches.join("Cloud\u{212A}it"), caches.join("CloudKit")),
        (caches.join("Geo\u{017F}ervices"), caches.join("GeoServices")),
    ];
    for (alias, real) in &aliases {
        // APFS 确实把别名解析成同一个目录，否则这个测试证明不了什么。
        assert_eq!(fs::metadata(alias).unwrap().ino(), fs::metadata(real).unwrap().ino());
        assert!(clean::validate(alias, &home).is_err(), "应当拒绝 {}", alias.display());
    }
    let report = clean_paths(&home, &aliases.iter().map(|(a, _)| a.clone()).collect::<Vec<_>>());
    assert!(report.removed.is_empty(), "{report:?}");
    assert!(caches.join("CloudKit/db").exists());
    assert!(caches.join("GeoServices/x").exists());

    // 名字用的是磁盘上的原样字节（这里是 NFD）时照常可以删。
    let nfd = home.join(".Trash/Re\u{301}sume\u{301}.pdf");
    write(&nfd, 5_000);
    assert!(clean::validate(&nfd, &home).is_ok());
    let report = clean_paths(&home, std::slice::from_ref(&nfd));
    assert_eq!(report.removed.len(), 1, "{report:?}");
    assert!(fs::symlink_metadata(&nfd).is_err());
}

#[test]
fn validate_ignores_symlinked_rule_root() {
    let (home, outside) = sandbox("symroot");
    fs::remove_dir_all(home.join(".Trash")).unwrap();
    symlink(&outside, home.join(".Trash")).unwrap();
    let via_link = home.join(".Trash/precious.txt");
    let direct = outside.join("precious.txt");
    assert!(clean::validate(&via_link, &home).is_err());
    assert!(clean::validate(&direct, &home).is_err());
    let report = clean_paths(&home, &[via_link, direct]);
    assert!(report.removed.is_empty(), "{report:?}");
    assert!(outside.join("precious.txt").exists());
}

#[test]
fn rejects_unowned_or_relative_home() {
    let _g = ffi_lock();
    for home in ["/", "/System/Volumes/Data", "/Users", "rel"] {
        let out = ffi_json(gleam_core::gleam_clean, &format!("{{\"home\": {home:?}, \"paths\": []}}"));
        assert!(out.contains("\"error\""), "{home}: {out}");
        assert!(clean::validate(Path::new("/Library/Caches/x"), Path::new(home)).is_err());
    }
    // 直接调 clean::run 也一样：一条都不删，全部报错。
    let req = clean::CleanRequest {
        home: Some("/".into()),
        paths: vec!["/Library/Caches/gleam-test-does-not-exist".into()],
        ..Default::default()
    };
    let report = clean::run(&req, &AtomicBool::new(false), &|_| {});
    assert!(report.removed.is_empty());
    assert!(report.failed[0].error.contains("家目录"), "{report:?}");
}

// ---- 删除 ----------------------------------------------------------------

#[test]
fn clean_with_cancel_preset_removes_nothing() {
    let (home, _) = sandbox("cancelpreset");
    let chrome = home.join("Library/Caches/com.google.Chrome");
    let req = clean::CleanRequest { home: Some(s(&home)), paths: vec![s(&chrome)], ..Default::default() };
    let events = Mutex::new(Vec::new());
    let report = clean::run(&req, &AtomicBool::new(true), &|v| events.lock().unwrap().push(v));
    assert!(report.removed.is_empty());
    assert!(report.cancelled);
    assert!(chrome.exists());
    assert_eq!(events.into_inner().unwrap().last().unwrap()["type"], "clean_finished");
}

#[test]
fn clean_reports_vanished_path() {
    let (home, _) = sandbox("vanished");
    let caches = home.join("Library/Caches");
    let report = run_scan(&home);
    assert!(report.total_bytes > 0);
    let gone = caches.join("com.running.App");
    fs::remove_dir_all(&gone).unwrap();
    let r = clean_paths(&home, &[gone.clone(), caches.join("com.google.Chrome")]);
    assert_eq!(r.removed, [s(&caches.join("com.google.Chrome"))]);
    assert_eq!(r.failed.len(), 1);
    assert!(r.failed[0].error.contains("读不到"), "{r:?}");
}

#[test]
fn clean_counts_internal_hard_links_once() {
    let base_home = sandbox("hardclean").0;
    let caches = base_home.join("Library/Caches");
    for round in 0..50 {
        let item = caches.join("org.example.Links");
        // 32 对硬链接分散在相邻的子目录里，再加一些填充文件，保证走并行分支。
        for i in 0..32 {
            write(&item.join(format!("d{i}/a")), 20_000);
            write(&item.join(format!("d{i}/filler")), 4_000);
        }
        for i in 0..32 {
            fs::hard_link(item.join(format!("d{i}/a")), item.join(format!("d{}/b", (i + 1) % 32))).unwrap();
        }
        let expected = du_bytes(&item);
        let r = clean_paths(&base_home, std::slice::from_ref(&item));
        assert_eq!(r.removed.len(), 1, "{r:?}");
        assert_eq!(r.freed_bytes, expected, "第 {round} 轮");
    }

    // 另一个链接在这一项之外：那个文件的空间没有真正释放，不算。
    let item = caches.join("org.example.Half");
    write(&item.join("a"), 100_000);
    write(&item.join("c"), 8_000);
    fs::create_dir_all(caches.join("org.example.Keep")).unwrap();
    fs::hard_link(item.join("a"), caches.join("org.example.Keep/b")).unwrap();
    let a_bytes = fs::metadata(item.join("a")).unwrap().blocks() * 512;
    let expected = du_bytes(&item) - a_bytes;
    let r = clean_paths(&base_home, std::slice::from_ref(&item));
    assert_eq!(r.removed.len(), 1);
    assert_eq!(r.freed_bytes, expected);
    assert!(caches.join("org.example.Keep/b").exists());
}

#[test]
fn clean_removes_tree_longer_than_path_max() {
    let (home, outside) = sandbox("pathmax");
    let item = home.join("Library/Caches/com.example.Deep");
    // 30 层、每层 100 个字符：路径约 3000 字节，远超 PATH_MAX（1024）。
    make_deep(&item, 30, &"d".repeat(100), 50_000);
    write(&item.join("top.bin"), 10_000);
    let r = clean_paths(&home, std::slice::from_ref(&item));
    assert_eq!(r.removed.len(), 1, "{r:?}");
    assert!(r.freed_bytes > 50_000);
    assert!(fs::symlink_metadata(&item).is_err());
    assert!(outside.join("precious.txt").exists());
}

/// 超过层级上限（1024）的树：这一项报错，进程不能崩。
fn very_deep_tree_does_not_crash(name: &str, levels: usize) {
    let (home, outside) = sandbox(name);
    let item = home.join("Library/Caches/com.example.VeryDeep");
    make_deep(&item, levels, "d", 1_000);
    let r = clean_paths(&home, std::slice::from_ref(&item));
    assert!(r.removed.is_empty(), "{r:?}");
    assert!(r.failed[0].error.contains("层级过深"), "{r:?}");
    assert!(outside.join("precious.txt").exists());
    // 系统建删很深的目录本身就很慢（每一步都和深度成正比），所以默认只多建几十层。
    let _ = Command::new("rm").arg("-rf").arg(&item).status();
}

#[test]
fn clean_very_deep_tree_does_not_crash() {
    very_deep_tree_does_not_crash("verydeep", 1100);
}

/// 5000 层的版本，建树和收拾要好几分钟：`cargo test -- --ignored clean_5000_level_tree_does_not_crash`。
#[test]
#[ignore]
fn clean_5000_level_tree_does_not_crash() {
    very_deep_tree_does_not_crash("verydeep5000", 5000);
}

/// 在子进程里把能打开的文件数压到 256（图形界面应用的默认值），再删一棵 8 路 × 40 层的树。
#[test]
fn clean_works_under_fd_limit_256() {
    const CHILD: &str = "GLEAM_TEST_FD_LIMIT_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let out = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "clean_works_under_fd_limit_256", "--test-threads=1", "--nocapture"])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout).into_owned() + &String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success() && text.contains("1 passed"), "{text}");
        return;
    }
    unsafe {
        let mut lim: libc::rlimit = std::mem::zeroed();
        assert_eq!(libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim), 0);
        lim.rlim_cur = 256;
        assert_eq!(libc::setrlimit(libc::RLIMIT_NOFILE, &lim), 0);
    }
    let (home, _) = sandbox("fdlimit");
    let item = home.join("Library/Caches/com.example.Wide");
    for b in 0..8 {
        let branch = item.join(format!("b{b}"));
        make_deep(&branch, 40, "level", 2_000);
        write(&branch.join("side.bin"), 2_000);
    }
    let r = clean_paths(&home, std::slice::from_ref(&item));
    assert_eq!(r.removed.len(), 1, "{r:?}");
    assert!(fs::symlink_metadata(&item).is_err());
}

#[test]
fn clean_empties_locked_and_readonly_trash_items() {
    let (home, _) = sandbox("locktrash");
    let _u = Unlock(home.clone());
    let trash = home.join(".Trash");
    let locked = trash.join("locked.txt");
    let ro = trash.join("ro");
    let noaccess = trash.join("noaccess");
    let noexec = trash.join("noexec");
    write(&locked, 30_000);
    write(&ro.join("f"), 20_000);
    write(&noaccess.join("sub/f"), 20_000);
    write(&noexec.join("f"), 20_000);
    let items = [locked.clone(), ro.clone(), noaccess.clone(), noexec.clone()];
    let expected: u64 = items.iter().map(|p| du_bytes(p)).sum();
    lock(&locked);
    fs::set_permissions(&ro, fs::Permissions::from_mode(0o555)).unwrap();
    fs::set_permissions(noaccess.join("sub"), fs::Permissions::from_mode(0o000)).unwrap();
    fs::set_permissions(&noaccess, fs::Permissions::from_mode(0o000)).unwrap();
    fs::set_permissions(&noexec, fs::Permissions::from_mode(0o444)).unwrap();
    let r = clean_paths(&home, &items);
    assert_eq!(r.removed.len(), 4, "{r:?}");
    assert_eq!(r.freed_bytes, expected);
    assert!(items.iter().all(|p| fs::symlink_metadata(p).is_err()));
    assert!(trash.exists(), "废纸篓本身不能删");
}

#[test]
fn clean_empties_locked_dir_in_trash() {
    let (home, _) = sandbox("lockdir");
    let _u = Unlock(home.clone());
    let dir = home.join(".Trash/lockeddir");
    write(&dir.join("f"), 20_000);
    write(&dir.join("sub/g"), 20_000);
    lock(&dir.join("sub"));
    lock(&dir);
    let expected = du_bytes(&dir);
    let r = clean_paths(&home, std::slice::from_ref(&dir));
    assert_eq!(r.removed.len(), 1, "{r:?}");
    assert_eq!(r.freed_bytes, expected);
    assert!(fs::symlink_metadata(&dir).is_err());
    // 废纸篓根目录的锁和权限没被动过。
    let md = fs::metadata(home.join(".Trash")).unwrap();
    assert_eq!(md.permissions().mode() & 0o777, 0o755);
}

/// 一个文件夹里的东西是几个线程同时删的：第一个线程把只读或上锁的文件夹改好以后，
/// 其他线程不能因为“没什么可改的了”就放弃（以前会随机失败，每十来次一次）。
#[test]
fn clean_empties_locked_trash_folders_with_many_files() {
    for round in 0..20 {
        let (home, _) = sandbox("locktrashmany");
        let _u = Unlock(home.clone());
        let trash = home.join(".Trash");
        let dirs = ["ro", "noexec", "locked"].map(|n| trash.join(n));
        for d in &dirs {
            for i in 0..40 {
                write(&d.join(format!("f{i}")), 100);
            }
        }
        fs::set_permissions(&dirs[0], fs::Permissions::from_mode(0o555)).unwrap();
        fs::set_permissions(&dirs[1], fs::Permissions::from_mode(0o444)).unwrap();
        lock(&dirs[2]);
        let r = clean_paths(&home, &dirs);
        assert!(r.failed.is_empty(), "第 {round} 轮：{r:?}");
        assert_eq!(r.removed.len(), 3, "第 {round} 轮：{r:?}");
    }
}

/// 锁记在文件本身上：删掉废纸篓里的那个链接以后，废纸篓外面的那一份必须还锁着。
#[test]
fn clean_keeps_lock_on_link_outside_trash() {
    let (home, _) = sandbox("lockoutside");
    let _u = Unlock(home.clone());
    let trash = home.join(".Trash");
    let docs = home.join("Documents");
    write(&docs.join("original.txt"), 5_000);
    write(&docs.join("in-folder.txt"), 5_000);
    fs::hard_link(docs.join("original.txt"), trash.join("link.txt")).unwrap();
    // 一个文件夹里有同一个文件的两个链接，外面还有第三个。
    fs::create_dir_all(trash.join("folder")).unwrap();
    for n in ["a", "b"] {
        fs::hard_link(docs.join("in-folder.txt"), trash.join("folder").join(n)).unwrap();
    }
    lock(&docs.join("original.txt"));
    lock(&docs.join("in-folder.txt"));
    let r = clean_paths(&home, &[trash.join("link.txt"), trash.join("folder")]);
    assert_eq!(r.removed.len(), 2, "{r:?}");
    assert!(fs::symlink_metadata(trash.join("link.txt")).is_err() && fs::symlink_metadata(trash.join("folder")).is_err());
    assert!(is_locked(&docs.join("original.txt")), "废纸篓外面那一份的锁不能丢");
    assert!(is_locked(&docs.join("in-folder.txt")), "废纸篓外面那一份的锁不能丢");
}

/// 两个链接都在废纸篓的同一个文件夹里：都要能删掉，空间只算一次。重复几轮，让两个线程有机会撞上。
#[test]
fn clean_removes_locked_links_inside_one_folder() {
    for round in 0..20 {
        let (home, _) = sandbox("lockpair");
        let _u = Unlock(home.clone());
        let dir = home.join(".Trash/pair");
        for i in 0..20 {
            write(&dir.join(format!("a{i}")), 5_000);
            fs::hard_link(dir.join(format!("a{i}")), dir.join(format!("b{i}"))).unwrap();
            lock(&dir.join(format!("a{i}")));
        }
        let expected = du_bytes(&dir);
        let r = clean_paths(&home, std::slice::from_ref(&dir));
        assert_eq!(r.removed.len(), 1, "第 {round} 轮：{r:?}");
        assert_eq!(r.freed_bytes, expected);
        assert!(fs::symlink_metadata(&dir).is_err());
    }
}

/// 上锁的符号链接、没有读权限的上锁文件，都没法正常打开，但照样要能删。
#[test]
fn clean_removes_locked_symlink_and_unreadable_file() {
    let (home, outside) = sandbox("locklink");
    let _u = Unlock(home.clone());
    let trash = home.join(".Trash");
    let link = trash.join("link");
    let secret = trash.join("secret");
    symlink(outside.join("precious.txt"), &link).unwrap();
    write(&secret, 5_000);
    fs::set_permissions(&secret, fs::Permissions::from_mode(0o000)).unwrap();
    lock_link(&link);
    lock(&secret);
    assert!(is_locked(&link) && is_locked(&secret) && !is_locked(&outside.join("precious.txt")));
    let r = clean_paths(&home, &[link.clone(), secret.clone()]);
    assert_eq!(r.removed.len(), 2, "{r:?}");
    assert!(fs::symlink_metadata(&link).is_err() && fs::symlink_metadata(&secret).is_err());
    assert!(outside.join("precious.txt").exists());
}

/// 解了锁还是删不掉的（访问控制不许删）：文件留着，原来的锁也要留着。
/// 打不开、又在别处有硬链接的：事后没法把锁加回去，所以干脆不解锁。
#[test]
fn clean_restores_lock_when_file_survives() {
    let (home, _) = sandbox("locksurvives");
    let _u = Unlock(home.clone());
    let trash = home.join(".Trash");
    let docs = home.join("Documents");
    let single = trash.join("single");
    let double = trash.join("double");
    let unreadable = trash.join("unreadable");
    write(&single, 5_000);
    write(&docs.join("double"), 5_000);
    write(&docs.join("unreadable"), 5_000);
    fs::hard_link(docs.join("double"), &double).unwrap();
    fs::hard_link(docs.join("unreadable"), &unreadable).unwrap();
    deny_delete(&single);
    deny_delete(&double);
    fs::set_permissions(&unreadable, fs::Permissions::from_mode(0o000)).unwrap();
    for p in [&single, &double, &unreadable] {
        lock(p);
    }
    let r = clean_paths(&home, &[single.clone(), double.clone(), unreadable.clone()]);
    assert!(r.removed.is_empty(), "{r:?}");
    assert_eq!(r.failed.len(), 3, "{r:?}");
    assert!(r.failed[0].error.contains("受系统保护或没有权限"), "{r:?}");
    assert!(r.failed[2].error.contains("硬链接"), "{r:?}");
    for p in [&single, &double, &unreadable, &docs.join("double"), &docs.join("unreadable")] {
        assert!(is_locked(p), "{} 的锁不能丢", p.display());
    }
}

/// 没删干净的项要报告里面已经删掉了多少，界面靠它显示剩下的大小。
#[test]
fn clean_reports_bytes_freed_inside_failed_items() {
    let (home, _) = sandbox("partialfreed");
    let _u = Unlock(home.clone());
    let caches = home.join("Library/Caches");
    let item = caches.join("com.example.Partial");
    let stuck = caches.join("com.example.Stuck");
    write(&item.join("a"), 100_000);
    write(&item.join("sub/b"), 60_000);
    write(&item.join("ro/keep"), 30_000);
    write(&stuck.join("keep"), 30_000);
    fs::set_permissions(item.join("ro"), fs::Permissions::from_mode(0o555)).unwrap();
    fs::set_permissions(&stuck, fs::Permissions::from_mode(0o555)).unwrap();
    let before = du_bytes(&item);
    let chrome = caches.join("com.google.Chrome");
    let whole = du_bytes(&chrome);
    let r = clean_paths(&home, &[item.clone(), chrome.clone(), stuck.clone()]);
    assert_eq!(r.removed, [s(&chrome)], "{r:?}");
    assert_eq!(r.failed.len(), 2, "{r:?}");
    assert!(r.failed[0].freed > 0, "{r:?}");
    assert_eq!(r.failed[0].freed, before - du_bytes(&item), "剩下的大小要对得上");
    assert_eq!(r.failed[1].freed, 0, "一点也没删掉的项是 0");
    assert_eq!(r.failed.iter().map(|f| f.freed).sum::<u64>() + whole, r.freed_bytes);
}

#[test]
fn clean_reports_locked_cache_file_readably() {
    let (home, _) = sandbox("lockcache");
    let _u = Unlock(home.clone());
    let item = home.join("Library/Caches/com.example.App");
    write(&item.join("locked"), 10_000);
    write(&item.join("a"), 10_000);
    write(&item.join("b"), 10_000);
    lock(&item.join("locked"));
    let r = clean_paths(&home, std::slice::from_ref(&item));
    assert_eq!(r.failed.len(), 1, "{r:?}");
    assert!(r.failed[0].error.contains("上锁"), "{r:?}");
    assert!(item.join("locked").exists(), "缓存里的锁不能被解开");
    assert!(!item.join("a").exists() && !item.join("b").exists());
}

#[test]
fn volume_trash_is_strictly_opt_in() {
    let (home, _) = sandbox("voltrash");
    let base = home.parent().unwrap().to_path_buf();
    let uid = unsafe { libc::getuid() };
    let vol = base.join("vol");
    let mine = vol.join(format!(".Trashes/{uid}"));
    let other = vol.join(format!(".Trashes/{}", uid + 1));
    write(&mine.join("old.mov"), 40_000);
    write(&other.join("x"), 10_000);

    let scan_with = |on: bool| {
        let opts = scan::ScanOptions {
            home: Some(s(&home)),
            include_volume_trash: on,
            volumes: Some(vec![vol.clone()]),
            ..Default::default()
        };
        scan::run(&opts, &AtomicBool::new(false), &|_| {})
    };
    let trash_items = |r: &scan::ScanReport| r.categories.iter().find(|c| c.id == "trash").unwrap().items.clone();
    assert!(!trash_items(&scan_with(false)).iter().any(|i| i.group == "volume_trash"));
    let on = trash_items(&scan_with(true));
    let item = on.iter().find(|i| i.group == "volume_trash").expect("打开后应扫到卷上的废纸篓");
    assert_eq!(item.name, "old.mov");
    assert!(!item.selected);
    assert!(!on.iter().any(|i| i.path.contains(&format!("{}", uid + 1))));

    let clean_with = |on: bool, paths: Vec<PathBuf>| {
        let req = clean::CleanRequest {
            home: Some(s(&home)),
            paths: paths.iter().map(|p| s(p)).collect(),
            include_volume_trash: on,
            volumes: Some(vec![vol.clone()]),
            ..Default::default()
        };
        clean::run(&req, &AtomicBool::new(false), &|_| {})
    };
    // 没打开时一律拒绝。
    let r = clean_with(false, vec![mine.join("old.mov")]);
    assert!(r.removed.is_empty() && mine.join("old.mov").exists());
    // 打开后也只认 .Trashes/<uid> 下面的东西。
    let r = clean_with(true, vec![vol.join(".Trashes"), mine.clone(), other.join("x"), mine.join("old.mov")]);
    assert_eq!(r.removed, [s(&mine.join("old.mov"))], "{r:?}");
    assert!(mine.exists() && other.join("x").exists());
}

// ---- panic 和回调 ----------------------------------------------------------

/// 在子线程里跑 f，5 秒内必须回来（以前主体 panic 会让进度线程空转，调用永远不返回）。
fn returns_within_5s(f: impl FnOnce() + Send + 'static) -> bool {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f));
        let _ = tx.send(r.is_err());
    });
    rx.recv_timeout(Duration::from_secs(5)).expect("调用卡住了，没有返回")
}

#[test]
fn scan_panic_in_emit_returns() {
    let (home, _) = sandbox("panicscan");
    let panicked = returns_within_5s(move || {
        let opts = scan::ScanOptions { home: Some(s(&home)), ..Default::default() };
        scan::run(&opts, &AtomicBool::new(false), &|v| {
            if v["type"] == "category_started" {
                panic!("测试：回调里 panic");
            }
        });
    });
    assert!(panicked);
}

#[test]
fn clean_panic_in_emit_returns() {
    let (home, _) = sandbox("panicclean");
    let panicked = returns_within_5s(move || {
        let chrome = home.join("Library/Caches/com.google.Chrome");
        let req = clean::CleanRequest { home: Some(s(&home)), paths: vec![s(&chrome)], ..Default::default() };
        clean::run(&req, &AtomicBool::new(false), &|v| {
            if v["type"] == "clean_progress" {
                panic!("测试：回调里 panic");
            }
        });
    });
    assert!(panicked);
}

struct CbState {
    inside: AtomicBool,
    overlapped: AtomicBool,
    /// 每次回调的事件类型，按到达的顺序。
    types: Mutex<Vec<String>>,
}

extern "C" fn recording_cb(ctx: *mut c_void, json: *const c_char) {
    let st = unsafe { &*(ctx as *const CbState) };
    if st.inside.swap(true, Ordering::SeqCst) {
        st.overlapped.store(true, Ordering::SeqCst);
    }
    // 在回调里多待一会儿：进度线程每 33 毫秒来一次，主体的回调加起来要跨过好几次，两个线程才会真的抢着进来。
    std::thread::sleep(Duration::from_millis(10));
    let ev: serde_json::Value = serde_json::from_str(&unsafe { CStr::from_ptr(json) }.to_string_lossy()).unwrap();
    st.types.lock().unwrap().push(ev["type"].as_str().unwrap().to_string());
    st.inside.store(false, Ordering::SeqCst);
}

#[test]
fn callbacks_never_overlap_and_stop_at_return() {
    let _g = ffi_lock();
    let (home, _) = sandbox("callbacks");
    let items: Vec<String> = (0..20)
        .map(|i| {
            let item = home.join(format!("Library/Caches/com.example.N{i}"));
            write(&item.join("blob"), 4_000);
            s(&item)
        })
        .collect();
    let st = CbState { inside: AtomicBool::new(false), overlapped: AtomicBool::new(false), types: Mutex::new(Vec::new()) };
    let ctx = &st as *const CbState as *mut c_void;
    let opts = CString::new(serde_json::json!({ "home": s(&home) }).to_string()).unwrap();
    let raw = gleam_core::gleam_scan(opts.as_ptr(), Some(recording_cb), ctx);
    gleam_core::gleam_string_free(raw);
    let seen = seen_now(&home, &items.iter().map(PathBuf::from).collect::<Vec<_>>());
    let req = CString::new(serde_json::json!({ "home": s(&home), "paths": items, "seen": seen }).to_string()).unwrap();
    let raw = gleam_core::gleam_clean(req.as_ptr(), Some(recording_cb), ctx);
    gleam_core::gleam_string_free(raw);
    let types = st.types.lock().unwrap().clone();
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(st.types.lock().unwrap().len(), types.len(), "调用返回之后不应再有回调");
    assert!(!st.overlapped.load(Ordering::SeqCst), "回调不应并发进入");
    assert_eq!(types.iter().filter(|t| *t == "clean_progress").count(), 20, "{types:?}");
    // 主体还在发事件的时候，进度线程确实也来过；否则两个线程从没碰上，上面的检查什么也证明不了。
    // 扫描和删除合起来只要有一次就行，机器忙的时候不会误报。
    let contended = |tick: &str, body: &str| {
        let last = types.iter().rposition(|t| t == body).unwrap();
        types[..last].iter().any(|t| t == tick)
    };
    assert!(contended("progress", "category_done") || contended("clean_tick", "clean_progress"), "{types:?}");
}

#[test]
fn ffi_null_inputs() {
    let _g = ffi_lock();
    // NULL 请求等于没有路径，什么都不删（家目录是当前用户的，不会扫描它）。
    let raw = gleam_core::gleam_clean(std::ptr::null(), None, std::ptr::null_mut());
    let json = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    let report: clean::CleanReport = serde_json::from_str(&json).unwrap();
    assert_eq!(report.freed_bytes, 0);
    assert!(report.removed.is_empty() && report.failed.is_empty());
    gleam_core::gleam_string_free(std::ptr::null_mut());
    let v = unsafe { CStr::from_ptr(gleam_core::gleam_version()) }.to_str().unwrap();
    assert_eq!(v, env!("CARGO_PKG_VERSION"));
    assert_eq!(gleam_core::live_calls(), 0);
}

/// 挂载点：这一项里挂了另一个卷，那部分要跳过，镜像文件和卷里的东西都不能动。
/// 需要 hdiutil，默认不跑：`cargo test -- --ignored clean_skips_mount_point_inside_item`。
#[test]
#[ignore]
fn clean_skips_mount_point_inside_item() {
    struct Detach(PathBuf);
    impl Drop for Detach {
        fn drop(&mut self) {
            let _ = Command::new("hdiutil").arg("detach").arg("-force").arg(&self.0).output();
        }
    }
    let (home, _) = sandbox("mountpoint");
    let base = home.parent().unwrap().to_path_buf();
    let item = home.join("Library/Caches/com.example.Mount");
    let mnt = item.join("mnt");
    write(&item.join("a"), 10_000);
    fs::create_dir_all(&mnt).unwrap();
    let img = base.join("img.dmg");
    let ok = Command::new("hdiutil")
        .args(["create", "-quiet", "-size", "16m", "-fs", "HFS+", "-volname", "GleamTest"])
        .arg(&img)
        .status()
        .unwrap();
    assert!(ok.success());
    let ok = Command::new("hdiutil")
        .args(["attach", "-quiet", "-nobrowse", "-mountpoint"])
        .arg(&mnt)
        .arg(&img)
        .status()
        .unwrap();
    assert!(ok.success());
    let _detach = Detach(mnt.clone());
    write(&mnt.join("inside.txt"), 5_000);
    let r = clean_paths(&home, std::slice::from_ref(&item));
    assert_eq!(r.failed.len(), 1, "{r:?}");
    assert!(r.failed[0].error.contains("跨文件系统"), "{r:?}");
    assert!(img.exists());
    assert!(mnt.join("inside.txt").exists());
    assert!(!item.join("a").exists());
}

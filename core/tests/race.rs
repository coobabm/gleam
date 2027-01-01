//! 删除途中有人把目录换成符号链接：只能删掉链接本身，链接指向的东西一点都不能动。
//! 用 test-hooks 功能的钩子在“读完目录、开始删它的子项之前”换掉目录（以前按路径删时正好会顺着链接删出去）。

mod common;

use common::*;
use gleam_core::clean::{self, test_hooks};
use gleam_core::scan;
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime};

/// 钩子是全进程共享的，这个文件里的测试一个一个跑。
static LOCK: Mutex<()> = Mutex::new(());

fn lock() -> MutexGuard<'static, ()> {
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

fn run_clean(home: &Path, item: &Path) -> clean::CleanReport {
    let req = clean::CleanRequest { home: Some(s(home)), paths: vec![s(item)], ..Default::default() };
    clean::run(&req, &AtomicBool::new(false), &|_| {})
}

/// `levels` 层之下有个 `sub` 目录；读完它的条目后把它挪走、换成指向 outside 的链接。
fn swap_after_listing(name: &str, levels: usize) {
    let _g = lock();
    let base = fresh(name);
    let home = base.join("home");
    let outside = base.join("outside");
    write(&outside.join("precious.txt"), 10_000);
    write(&outside.join("other.txt"), 10_000);
    let item = home.join("Library/Caches/com.example.Race");
    let mut parent = item.clone();
    for i in 0..levels {
        parent = parent.join(format!("l{i}"));
    }
    let sub = parent.join("sub");
    write(&sub.join("precious.txt"), 5_000);
    write(&sub.join("other.txt"), 5_000);
    write(&item.join("top.txt"), 5_000);

    let sub_real = sub.canonicalize().unwrap();
    let moved = base.join("moved-sub");
    let fired = Arc::new(AtomicBool::new(false));
    {
        let (fired, sub_real, moved, outside) = (fired.clone(), sub_real.clone(), moved.clone(), outside.clone());
        test_hooks::set_after_read_dir(Some(Arc::new(move |dir: &Path| {
            if dir == sub_real && !fired.swap(true, Ordering::SeqCst) {
                fs::rename(&sub_real, &moved).unwrap();
                symlink(&outside, &sub_real).unwrap();
            }
        })));
    }
    let report = run_clean(&home, &item);
    test_hooks::set_after_read_dir(None);

    assert!(fired.load(Ordering::SeqCst), "钩子没触发，测试没测到东西");
    assert!(outside.join("precious.txt").exists(), "顺着符号链接删到了外面：{report:?}");
    assert!(outside.join("other.txt").exists(), "顺着符号链接删到了外面：{report:?}");
    // 换上来的链接不是原来那个目录，这一项报“被替换”，链接本身留着。
    assert_eq!(report.failed.len(), 1, "{report:?}");
    assert!(report.failed[0].error.contains("替换"), "{report:?}");
    assert!(fs::symlink_metadata(&sub).unwrap().file_type().is_symlink());
}

#[test]
fn clean_never_follows_dir_swapped_for_symlink() {
    // 并行删除的那几层。
    swap_after_listing("race_shallow", 1);
}

#[test]
fn clean_never_follows_dir_swapped_for_symlink_deep() {
    // 深处用显式栈删除的那部分。
    swap_after_listing("race_deep", 9);
}

/// 后台线程反复把目录和符号链接换来换去（共 1 万次），同时删 200 遍。外面的东西每一遍都得完好。
#[test]
fn clean_swap_stress() {
    let _g = lock();
    let base = fresh("race_stress");
    let home = base.join("home");
    let outside = base.join("outside");
    write(&outside.join("precious.txt"), 10_000);
    let item = home.join("Library/Caches/com.example.Stress");
    let sub = item.join("sub");
    let parked: PathBuf = base.join("parked");

    for round in 0..200 {
        for i in 0..10 {
            write(&sub.join(format!("f{i}")), 2_000);
        }
        write(&sub.join("deeper/x"), 2_000);
        write(&item.join("x"), 2_000);
        let toggler = {
            let (sub, parked, outside) = (sub.clone(), parked.clone(), outside.clone());
            std::thread::spawn(move || {
                for _ in 0..50 {
                    if fs::rename(&sub, &parked).is_ok() {
                        let _ = symlink(&outside, &sub);
                        std::thread::yield_now();
                        // 只删链接本身：remove_file 不跟随链接，遇到真目录会失败。
                        if fs::symlink_metadata(&sub).is_ok_and(|m| m.file_type().is_symlink()) {
                            let _ = fs::remove_file(&sub);
                        }
                        let _ = fs::rename(&parked, &sub);
                    }
                    std::thread::yield_now();
                }
            })
        };
        let _ = run_clean(&home, &item);
        toggler.join().unwrap();
        let left: Vec<_> = fs::read_dir(&outside).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(left, ["precious.txt"], "第 {round} 遍删到了外面");
        let _ = std::process::Command::new("rm").arg("-rf").arg(&item).arg(&parked).status();
    }
}

/// 拖放副本删到一半按了停止：文件夹的时间刚被我们自己改新了，但接着删不用再等一天。
#[test]
fn stopped_drag_copy_can_be_finished() {
    const DAY: Duration = Duration::from_secs(24 * 3600);
    let _g = lock();
    let home = fresh("race_drag").join("home");
    let caches = home.join("Library/Caches");
    let name = |i: u32| caches.join(format!("com.apple.SwiftUI.Drag-54351FAB-9F8A-4041-8CEF-B907B56213C{i}"));
    // 0：之后没人动；1：之后有人往里放了东西；2：删的途中就有人放了东西。
    for i in 0..3 {
        for f in ["a", "b", "c"] {
            write(&name(i).join("Some.app").join(f).join("x"), 50_000);
        }
        write(&name(i).join("readme"), 5_000);
    }
    let made = SystemTime::now();
    std::thread::sleep(Duration::from_millis(2_500));
    // 按这个“现在”，刚才造的正好放够了一天；这之后的变动都还没有。
    let now = Some(made + DAY + Duration::from_millis(1_200));
    let clean = |p: &Path, cancel: &AtomicBool| {
        let req = clean::CleanRequest { home: Some(s(&home)), paths: vec![s(p)], now, ..Default::default() };
        clean::run(&req, cancel, &|_| {})
    };
    let listed = |p: &Path| {
        let opts = scan::ScanOptions { home: Some(s(&home)), now, ..Default::default() };
        let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
        r.categories.iter().flat_map(|c| &c.items).any(|i| i.path == s(p))
    };
    for i in 0..3 {
        let at = name(i);
        assert!(listed(&at));
        let cancel = Arc::new(AtomicBool::new(false));
        let (inner, stop, top) = (at.canonicalize().unwrap().join("Some.app/b"), cancel.clone(), at.clone());
        test_hooks::set_after_read_dir(Some(Arc::new(move |dir: &Path| {
            if dir == inner {
                if i == 2 {
                    fs::write(top.join("新放进来的"), "x").unwrap();
                }
                stop.store(true, Ordering::SeqCst);
            }
        })));
        let r = clean(&at, &cancel);
        test_hooks::set_after_read_dir(None);
        assert!(r.cancelled && r.removed.is_empty() && at.join("Some.app/b/x").exists(), "{r:?}");
        if i == 1 {
            std::thread::sleep(Duration::from_millis(20));
            fs::write(at.join("新放进来的"), "x").unwrap();
        }
        assert_eq!(listed(&at), i == 0, "{i}");
        let r = clean(&at, &AtomicBool::new(false));
        assert_eq!((r.removed.len(), at.exists()), if i == 0 { (1, false) } else { (0, true) }, "{i}：{r:?}");
    }
}

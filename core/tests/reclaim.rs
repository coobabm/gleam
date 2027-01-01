//! “实际约腾出”：APFS 克隆、硬链接、透明压缩各算多少，扫描和删除两边要对得上。
//! 沙盒在 CARGO_TARGET_TMPDIR 里，需要 APFS。

mod common;

use common::*;
use gleam_core::{clean, scan, walk};
use std::ffi::CString;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::AtomicBool;

const MB: u64 = 1 << 20;

fn clone(from: &Path, to: &Path) {
    fs::create_dir_all(to.parent().unwrap()).unwrap();
    let c = |p: &Path| CString::new(s(p)).unwrap();
    let r = unsafe { libc::clonefile(c(from).as_ptr(), c(to).as_ptr(), 0) };
    assert_eq!(r, 0, "clonefile: {}", std::io::Error::last_os_error());
}

fn sync() {
    unsafe { libc::sync() };
}

fn scan_items(home: &Path) -> (scan::ScanReport, Vec<scan::Item>) {
    let opts = scan::ScanOptions { home: Some(s(home)), ..Default::default() };
    let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    let items = r.categories.iter().flat_map(|c| c.items.clone()).collect();
    (r, items)
}

fn clean(home: &Path, paths: &[PathBuf]) -> clean::CleanReport {
    let req = clean::CleanRequest { home: Some(s(home)), paths: paths.iter().map(|p| s(p)).collect(), ..Default::default() };
    clean::run(&req, &AtomicBool::new(false), &|_| {})
}

struct Case {
    name: &'static str,
    bytes: u64,
    reclaimable: u64,
}

/// 造出各种共用情况，返回每一项应有的占用和实际可释放。
fn build(home: &Path, outside: &Path) -> Vec<Case> {
    let c = home.join("Library/Caches");
    let mb = MB as usize;
    // 三份克隆全在里面：删掉整项腾出一份。
    write(&c.join("com.t.inside/a/x"), 2 * mb);
    clone(&c.join("com.t.inside/a/x"), &c.join("com.t.inside/a/b/y"));
    clone(&c.join("com.t.inside/a/x"), &c.join("com.t.inside/z"));
    // 外面还有一份：什么也腾不出。
    write(&outside.join("o"), 2 * mb);
    clone(&outside.join("o"), &c.join("com.t.outside/1"));
    clone(&outside.join("o"), &c.join("com.t.outside/2"));
    // 克隆之后改了一部分：只有改过的那部分是自己的。
    write(&outside.join("p"), 4 * mb);
    clone(&outside.join("p"), &c.join("com.t.partial/p"));
    let mut f = fs::OpenOptions::new().write(true).open(c.join("com.t.partial/p")).unwrap();
    f.write_all(&vec![7u8; mb]).unwrap();
    drop(f);
    // 硬链接：两个都在里面的算一份，外面还有的算 0。
    write(&c.join("com.t.hard/h"), 2 * mb);
    fs::hard_link(c.join("com.t.hard/h"), c.join("com.t.hard/h2")).unwrap();
    write(&outside.join("h"), mb);
    fs::hard_link(outside.join("h"), c.join("com.t.hard/h3")).unwrap();
    // 不共用的。
    write(&c.join("com.t.plain/f"), 3 * mb);
    sync();
    let case = |name, bytes, reclaimable| Case { name, bytes: bytes * MB, reclaimable: reclaimable * MB };
    vec![
        case("com.t.inside", 6, 2),
        case("com.t.outside", 4, 0),
        case("com.t.partial", 4, 1),
        case("com.t.hard", 3, 2),
        case("com.t.plain", 3, 3),
    ]
}

#[test]
fn shared_blocks_are_not_promised() {
    let (home, outside) = sandbox("v1_reclaim");
    let cases = build(&home, &outside);
    let (report, items) = scan_items(&home);
    for c in &cases {
        let it = items.iter().find(|i| i.name == c.name).unwrap();
        assert_eq!((it.bytes, it.reclaimable), (c.bytes, c.reclaimable), "{}", c.name);
        assert_eq!(it.bytes, du_bytes(Path::new(&it.path)), "{}", c.name);
    }
    assert!(items.iter().all(|i| i.reclaimable <= i.bytes));
    for c in &report.categories {
        assert_eq!(c.reclaimable, c.items.iter().map(|i| i.reclaimable).sum::<u64>());
    }
    assert_eq!(report.total_reclaimable, report.categories.iter().map(|c| c.reclaimable).sum::<u64>());
    assert!(report.total_reclaimable < report.total_bytes);
}

/// 删除报告里的实际腾出和扫描时说的一致。
#[test]
fn clean_report_matches_the_scan() {
    let (home, outside) = sandbox("v1_reclaim_clean");
    for c in build(&home, &outside) {
        let r = clean(&home, &[home.join("Library/Caches").join(c.name)]);
        assert!(r.failed.is_empty(), "{}: {r:?}", c.name);
        assert_eq!(r.reclaimed_bytes, c.reclaimable, "{}", c.name);
        assert!(r.reclaimed_bytes <= r.freed_bytes, "{}", c.name);
    }
    for f in ["o", "p", "h"] {
        assert!(outside.join(f).exists());
    }
}

/// 没删干净的那一项：删掉了多少、其中实际腾出多少，都要报出来，界面靠它们改这一项剩下的大小。
#[test]
fn half_deleted_item_reports_both_sizes() {
    let (home, outside) = sandbox("v1_reclaim_half");
    let _unlock = Unlock(home.clone());
    let item = home.join("Library/Caches/com.t.half");
    write(&outside.join("o"), 2 * MB as usize);
    clone(&outside.join("o"), &item.join("copy"));
    write(&item.join("plain"), 3 * MB as usize);
    write(&item.join("keep/locked"), MB as usize);
    assert!(Command::new("chflags").arg("uchg").arg(item.join("keep/locked")).status().unwrap().success());
    sync();
    let r = clean(&home, &[item.clone()]);
    assert_eq!(r.removed.len(), 0);
    assert_eq!((r.failed[0].freed, r.failed[0].reclaimed), (5 * MB, 3 * MB), "{r:?}");
    assert_eq!((r.freed_bytes, r.reclaimed_bytes), (5 * MB, 3 * MB));
    assert!(item.join("keep/locked").exists());
}

/// 两项互相克隆：单看哪一项都腾不出，一起删时算一份。
#[test]
fn clones_across_two_items() {
    let (home, _) = sandbox("v1_reclaim_pair");
    let c = home.join("Library/Caches");
    write(&c.join("com.t.one/f"), 2 * MB as usize);
    clone(&c.join("com.t.one/f"), &c.join("com.t.two/f"));
    sync();
    let (report, items) = scan_items(&home);
    for n in ["com.t.one", "com.t.two"] {
        assert_eq!(items.iter().find(|i| i.name == n).unwrap().reclaimable, 0, "{n}");
    }
    let both = [c.join("com.t.one"), c.join("com.t.two")];
    // 单看各是 0，一起删能腾出一份：要另外说出来，界面才不会答应得比实际少。
    assert_eq!(together(&report), [(both.iter().map(|p| s(p)).collect(), 2 * MB)]);
    let r = clean(&home, &both);
    assert_eq!((r.freed_bytes, r.reclaimed_bytes), (4 * MB, 2 * MB));
}

/// 报告里“一起删才腾得出来”的几组：(哪几项，多少)，按路径排好。
fn together(r: &scan::ScanReport) -> Vec<(Vec<String>, u64)> {
    let mut sets: Vec<_> = r
        .together
        .iter()
        .map(|t| {
            let mut paths = t.paths.clone();
            paths.sort();
            (paths, t.reclaimable)
        })
        .collect();
    sets.sort();
    sets
}

/// 几项互相共用时，按“是哪几项”合起来报；外面还有一份的不报。勾上哪几项，说的数就等于真删它们腾出的数。
#[test]
fn sets_that_only_free_together() {
    let (home, outside) = sandbox("v1_reclaim_sets");
    let c = home.join("Library/Caches");
    let mb = MB as usize;
    let at = |n: &str| c.join(n);
    // a、b 之间两份不同的克隆，合成一组；a 里自己还有一份多出来的拷贝。
    for (f, n) in [("x", 1), ("y", 2)] {
        write(&at("com.t.a").join(f), n * mb);
        clone(&at("com.t.a").join(f), &at("com.t.b").join(f));
    }
    clone(&at("com.t.a/x"), &at("com.t.a/x2"));
    // a、b、日志三处：跨分类也算。
    write(&at("com.t.a/z"), 3 * mb);
    clone(&at("com.t.a/z"), &at("com.t.b/z"));
    clone(&at("com.t.a/z"), &home.join("Library/Logs/T/z"));
    // 硬链接分在两项里。
    write(&at("com.t.c/h"), 4 * mb);
    fs::create_dir_all(at("com.t.d")).unwrap();
    fs::hard_link(at("com.t.c/h"), at("com.t.d/h")).unwrap();
    // 占用只算在先扫到的那一项头上，所以两项都要有点自己的，不然另一项是 0，不会列出来。
    write(&at("com.t.c/own"), mb);
    write(&at("com.t.d/own"), mb);
    // 外面还有一份的，三项都删也腾不出。
    write(&outside.join("o"), 5 * mb);
    for n in ["com.t.a/o", "com.t.b/o", "com.t.d/o"] {
        clone(&outside.join("o"), &at(n));
    }
    sync();
    let (report, items) = scan_items(&home);
    let (a, b, logs) = (s(&at("com.t.a")), s(&at("com.t.b")), s(&home.join("Library/Logs/T")));
    let want = vec![
        (vec![a.clone(), b.clone()], 3 * MB),
        (vec![a.clone(), b.clone(), logs.clone()], 3 * MB),
        (vec![s(&at("com.t.c")), s(&at("com.t.d"))], 4 * MB),
    ];
    assert_eq!(together(&report), want);
    assert!(report.together.iter().all(|t| t.bytes == 0), "这些已经算在各项的占用里了");

    let promise = |picked: &[&String]| -> u64 {
        let own: u64 = items.iter().filter(|i| picked.contains(&&i.path)).map(|i| i.reclaimable).sum();
        own + report.together.iter().filter(|t| t.paths.iter().all(|p| picked.contains(&p))).map(|t| t.reclaimable).sum::<u64>()
    };
    let d = s(&at("com.t.d"));
    for step in [vec![&a, &b], vec![&d]] {
        let paths: Vec<PathBuf> = step.iter().map(PathBuf::from).collect();
        assert_eq!(clean(&home, &paths).reclaimed_bytes, promise(&step), "{step:?}");
    }
}

/// 应用缓存里混着下载来的模型：默认不勾、写明原因；名字像而已的、太小的不受影响。
#[test]
fn caches_with_models_inside_are_not_preselected() {
    let (home, _) = sandbox("v1_cache_models");
    let c = home.join("Library/Caches");
    let mb = MB as usize;
    let with = [
        "com.t.chat/models/Qwen3-4B-Q4_K_M.gguf",
        "sometool/v2/weights.SAFETENSORS",
        "facelib/net.pth",
        "whispercpp/ggml-large-v3.bin",
        "ct2/faster/model.bin",
        "loose.ckpt",
    ];
    for f in with {
        write(&c.join(f), 2 * mb);
    }
    // 整个 Hugging Face 缓存挪到了一个认不出名字的目录里：看文件夹名字就知道，多小都算。
    write(&c.join("my-hf/hub/models--Qwen--Qwen3-4B/blobs/aa"), 5_000);
    for f in ["com.t.plain/data.bin", "com.t.plain/gguf", "com.t.plain/note.gguf.txt", "com.t.plain/models-list--x/a"] {
        write(&c.join(f), 2 * mb);
    }
    write(&c.join("com.t.tiny/shader.pt"), 20_000);
    let (report, items) = scan_items(&home);
    let user: Vec<&scan::Item> = items.iter().filter(|i| i.group == "app_cache").collect();
    for name in with.iter().map(|f| f.split('/').next().unwrap()).chain(["my-hf"]) {
        let i = user.iter().find(|i| i.name == name).unwrap_or_else(|| panic!("{name} 要列出来"));
        assert!(i.has_models && !i.selected, "{i:?}");
        assert!(i.reason.as_deref().unwrap().contains("AI 模型"), "{i:?}");
        assert!(clean::validate(Path::new(&i.path), &home).is_ok(), "自己勾上的可以删");
    }
    for name in ["com.t.plain", "com.t.tiny", "com.google.Chrome"] {
        let i = user.iter().find(|i| i.name == name).unwrap();
        assert!(!i.has_models && i.selected && i.reason.is_none(), "{i:?}");
    }
    let json = serde_json::to_string(&report).unwrap();
    assert_eq!(json.matches("has_models").count(), with.len() + 1, "没有的不输出");
}

/// 透明压缩的文件系统总说“自己的大小是 0”，要按占用算。
#[test]
fn compressed_files_use_allocated_size() {
    let (home, outside) = sandbox("v1_reclaim_zip");
    let dir = home.join("Library/Caches/com.t.zip");
    fs::create_dir_all(&dir).unwrap();
    let text: String = (0..200_000).map(|i| format!("line {i}\n")).collect();
    fs::write(outside.join("text"), text).unwrap();
    let ok = Command::new("/usr/bin/ditto")
        .args(["--noclone", "--hfsCompression"])
        .args([outside.join("text"), dir.join("text")])
        .status()
        .unwrap()
        .success();
    assert!(ok);
    use std::os::macos::fs::MetadataExt;
    assert_ne!(fs::metadata(dir.join("text")).unwrap().st_flags() & libc::UF_COMPRESSED, 0, "没有压缩成功，测不出什么");
    sync();
    let (_, items) = scan_items(&home);
    let it = items.iter().find(|i| i.name == "com.t.zip").unwrap();
    assert!(it.bytes > 0);
    assert_eq!(it.reclaimable, it.bytes);
    assert_eq!(it.bytes, du_bytes(&dir));
}

/// 一层上万个文件、很多子目录时，成批读取和 `du` 一致，文件数也对。
#[test]
fn bulk_reading_matches_du() {
    let (home, _) = sandbox("v1_reclaim_bulk");
    let dir = home.join("Library/Caches/com.t.many");
    for i in 0..3_000 {
        write(&dir.join(format!("flat/一个比较长的文件名-{i:05}.bin")), 100 + i % 9_000);
    }
    for i in 0..300 {
        write(&dir.join(format!("deep/{}/{}/f", i % 17, i)), 5_000);
    }
    let (_, items) = scan_items(&home);
    let it = items.iter().find(|i| i.name == "com.t.many").unwrap();
    assert_eq!(it.files, 3_300);
    assert_eq!(it.bytes, du_bytes(&dir));
    assert_eq!(it.reclaimable, it.bytes);
}

/// 只加了可选字段：旧的 JSON 还能读，新字段没有内容时不输出（`reclaimable` 除外）。
#[test]
fn json_stays_backward_compatible() {
    let old = r#"{"path":"/a","name":"a","group":"g","bytes":5,"files":1,"selected":true}"#;
    let it: scan::Item = serde_json::from_str(old).unwrap();
    assert_eq!((it.reclaimable, it.shared_bytes, it.view_only), (0, 0, false));
    let v = serde_json::to_value(&it).unwrap();
    assert_eq!(v["reclaimable"], 0);
    for absent in ["shared_bytes", "view_only", "has_models", "reason", "note", "modified"] {
        assert!(v.get(absent).is_none(), "{absent}");
    }
    let old = r#"{"categories":[],"total_bytes":0,"total_files":0,"elapsed_ms":0,"cancelled":false}"#;
    let old = serde_json::from_str::<scan::ScanReport>(old).unwrap();
    assert!(old.together.is_empty() && serde_json::to_value(&old).unwrap().get("together").is_none());
    let old = r#"{"freed_bytes":1,"removed":[],"failed":[{"path":"/a","error":"e","freed":1}],"cancelled":false}"#;
    let old = serde_json::from_str::<clean::CleanReport>(old).unwrap();
    assert_eq!((old.reclaimed_bytes, old.failed[0].reclaimed), (0, 0));
}

/// 几份克隆分几次移走：前几次说「腾不出」是对的，最后一次移走时，废纸篓里那几份会一起清倒，共用的那份就腾得出来了。
#[test]
fn copies_already_in_the_trash_go_together() {
    let (_, base) = sandbox("trashed_clones");
    let (trash, mine) = (base.join(".Trash"), base.join("片子"));
    write(&mine.join("1.mov"), 3 * MB as usize);
    clone(&mine.join("1.mov"), &trash.join("2.mov"));
    clone(&mine.join("1.mov"), &trash.join("3.mov"));
    write(&mine.join("自己的.mov"), MB as usize);
    write(&mine.join("link.bin"), 2 * MB as usize);
    fs::hard_link(mine.join("link.bin"), trash.join("link.bin")).unwrap();
    sync();
    let freed = |paths: &[&str], trashed: &[&str]| {
        let opts = walk::MeasureOptions { reclaim: true, trashed: trashed.iter().map(|n| trash.join(n)).collect(), ..Default::default() };
        let paths: Vec<PathBuf> = paths.iter().map(|n| mine.join(n)).collect();
        walk::measure_with(&paths, &opts, &AtomicBool::new(false), &|_, _| {}, None).reclaim.unwrap()
    };
    let near = |a: u64, b: u64| a.abs_diff(b) < 65_536;
    let r = freed(&["1.mov"], &[]);
    assert!(near(r.freed_at_least, 0), "{r:?}");
    let r = freed(&["1.mov"], &["2.mov"]);
    assert!(near(r.freed_at_least, 0), "还差一份：{r:?}");
    let r = freed(&["1.mov"], &["2.mov", "3.mov"]);
    assert!(near(r.freed_at_least, 3 * MB) && near(r.shared, 0), "{r:?}");
    let r = freed(&["1.mov", "自己的.mov", "link.bin"], &["2.mov", "3.mov", "link.bin", "没有这个"]);
    assert!(near(r.freed_at_least, 6 * MB) && r.allocated == r.freed_at_least + r.shared, "{r:?}");
    // 只有废纸篓里的几份互相共用，和选中的无关：不算进来
    let r = freed(&["自己的.mov"], &["2.mov", "3.mov"]);
    assert!(near(r.freed_at_least, MB) && r.allocated < 2 * MB, "{r:?}");
}

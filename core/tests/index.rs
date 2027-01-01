//! 空间树的测试：汇总、大文件、硬链接、排序和编号、裁剪、slice、注册表、C 接口、files 查询、fixtures。

mod fakefs;

use fakefs::*;
use gleam_core::index::build::{self, BuildRequest};
use gleam_core::index::node::*;
use gleam_core::index::slice::{slice, SliceParams, SliceRow, SLICE_ACTIONABLE, SLICE_HAS_MORE_DEPTH};
use gleam_core::index::{self, FakeItem, Index};
use gleam_core::kinds;
use gleam_core::walk::{self, BuildOptions, Mode};
use serde_json::{json, Value};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::Instant;

/// 注册表是全局的，最多留两棵：用到句柄的测试排队，免得互相挤掉。
static REG: Mutex<()> = Mutex::new(());

fn reg() -> std::sync::MutexGuard<'static, ()> {
    REG.lock().unwrap_or_else(|e| e.into_inner())
}

#[repr(C)]
struct CSlice {
    rows: *const SliceRow,
    count: u32,
    names: *const u8,
    names_len: u32,
    generation: u32,
    focus_bytes: u64,
    owner: *mut c_void,
}

type Cb = Option<extern "C" fn(*mut c_void, *const c_char)>;

extern "C" {
    fn gleam_index_build(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_index_query(json: *const c_char) -> *mut c_char;
    fn gleam_index_free(h: u64);
    fn gleam_index_slice(json: *const c_char, out: *mut CSlice) -> i32;
    fn gleam_slice_free(s: *mut CSlice);
    fn gleam_measure(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
}

fn take(raw: *mut c_char) -> Value {
    assert!(!raw.is_null());
    let s = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    serde_json::from_str(&s).unwrap_or_else(|e| panic!("不是 JSON：{e}：{s}"))
}

fn query(v: Value) -> Value {
    let c = CString::new(v.to_string()).unwrap();
    take(unsafe { gleam_index_query(c.as_ptr()) })
}

fn tree_with(root: &Path, f: impl FnOnce(&mut BuildOptions)) -> Index {
    let mut o = BuildOptions::new(root);
    o.home = root.to_path_buf();
    o.mode = Mode::Folder;
    f(&mut o);
    let cancel = AtomicBool::new(false);
    let raw = walk::build(&o, &cancel, &|_| {}).expect("build");
    build::finalize(raw, 0)
}

fn tree(root: &Path) -> Index {
    tree_with(root, |_| {})
}

const MIB: u64 = 1 << 20;

#[test]
fn small_files_aggregated() {
    let base = sandbox("r1_small");
    let _c = Cleanup(base.clone());
    for i in 0..1000 {
        write_seeded(&base.join(format!("many/{i:04}.txt")), 4096, (i % 200) as u8);
    }
    let t = tree(&base);
    let many = t.lookup("many").unwrap();
    let kids = t.children(many);
    assert_eq!(kids.len(), 1, "1000 个小文件应当并成一个节点");
    let b = kids[0];
    assert_eq!(t.kind(b), KIND_SMALL);
    assert_eq!(t.files(b), 1000);
    assert_eq!(t.bytes(b), 1000 * 4096);
    assert_eq!(t.bytes(b), du_k(&base.join("many")) * 1024);
    assert_eq!(t.bytes(many), t.bytes(b));
    assert_eq!(t.files(0), 1000);
}

#[test]
fn big_files_are_nodes() {
    let base = sandbox("r1_big");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("two.mov"), 2 * MIB as usize, 1);
    write_seeded(&base.join("one-and-half.zip"), 3 * MIB as usize / 2, 2);
    write_seeded(&base.join("exactly-one.bin"), MIB as usize, 3);
    write_seeded(&base.join("almost.bin"), MIB as usize - 4096, 4);
    let t = tree(&base);
    for (n, tc) in [("two.mov", kinds::TC_VIDEO), ("one-and-half.zip", kinds::TC_ARCHIVE), ("exactly-one.bin", kinds::TC_OTHER)] {
        let id = t.lookup(n).unwrap_or_else(|| panic!("{n} 应当是节点"));
        assert_eq!(t.kind(id), KIND_FILE);
        assert_eq!(t.node(id).unwrap().type_class, tc);
        assert!(t.extra(id).is_some());
    }
    assert!(t.lookup("almost.bin").is_none());
    let small = t.children(0).iter().copied().find(|&c| t.kind(c) == KIND_SMALL).unwrap();
    assert_eq!(t.files(small), 1);
    assert_eq!(t.node(0).unwrap().dom_type, kinds::TC_VIDEO);
}

#[test]
fn hardlink_counted_once_deterministic() {
    let base = sandbox("r1_hardlink");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("c/z.bin"), 2 * MIB as usize, 5);
    fs::hard_link(base.join("c/z.bin"), base.join("a/x.bin").tap_mkdir()).unwrap();
    fs::hard_link(base.join("c/z.bin"), base.join("b/y.bin").tap_mkdir()).unwrap();
    let mut owner: Option<PathBuf> = None;
    for _ in 0..10 {
        let t = tree(&base);
        assert_eq!(t.bytes(0), 2 * MIB, "硬链接只算一次");
        let mut keeping = Vec::new();
        for n in ["a/x.bin", "b/y.bin", "c/z.bin"] {
            let id = t.lookup(n).unwrap();
            assert_ne!(t.flags(id) & F_MULTI_LINK, 0);
            if t.bytes(id) > 0 {
                keeping.push(t.path_of(id));
            } else {
                assert_ne!(t.flags(id) & F_HARDLINK_DUP, 0);
            }
        }
        assert_eq!(keeping.len(), 1);
        let k = keeping.pop().unwrap();
        assert!(k.ends_with("a/x.bin"), "编号最小的（按名字 BFS）保留：{}", k.display());
        if let Some(o) = &owner {
            assert_eq!(o, &k);
        }
        owner = Some(k);
    }
}

trait TapMkdir {
    fn tap_mkdir(self) -> Self;
}

impl TapMkdir for PathBuf {
    fn tap_mkdir(self) -> Self {
        fs::create_dir_all(self.parent().unwrap()).unwrap();
        self
    }
}

#[test]
fn children_sorted_desc_and_parent_id_lt_child_id() {
    let base = sandbox("r1_sorted");
    let _c = Cleanup(base.clone());
    for (i, sz) in [3, 1, 4, 1, 5, 9, 2, 6].iter().enumerate() {
        write_seeded(&base.join(format!("d{}/f{i}.bin", i % 3)), (*sz as usize) * MIB as usize / 2 + MIB as usize, i as u8);
    }
    for i in 0..20 {
        write(&base.join(format!("d1/small/{i}")), 100);
    }
    let t = tree_with(&base, |o| o.keep_dir_min = 0);
    for id in 0..t.node_count() as u32 {
        let kids = t.children(id);
        for w in kids.windows(2) {
            assert!(t.bytes(w[0]) >= t.bytes(w[1]), "{} 的子项没有从大到小", t.path_of(id).display());
        }
        for &c in kids {
            assert!(id < c);
            assert_eq!(t.parent(c), Some(id));
        }
        if !kids.is_empty() {
            let sum: u64 = kids.iter().map(|&c| t.bytes(c)).sum();
            assert_eq!(sum, t.bytes(id));
        }
    }
}

#[test]
fn small_dirs_fold_into_parent_but_specials_stay() {
    let base = sandbox("r1_fold");
    let _c = Cleanup(base.clone());
    for i in 0..50 {
        write(&base.join(format!("proj/tiny{i:02}/a.txt")), 8000);
    }
    write_seeded(&base.join("proj/big/blob.bin"), 2 * MIB as usize, 1);
    write(&base.join("proj/deep/er/still/x.txt"), 10);
    fs::create_dir_all(base.join("proj/deep/er/still/nope")).unwrap();
    fs::set_permissions(base.join("proj/deep/er/still/nope"), std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    let t = tree(&base);
    let proj = t.lookup("proj").unwrap();
    let bucket = t.children(proj).iter().copied().find(|&c| t.kind(c) == KIND_SMALL).unwrap();
    assert_eq!(t.folded_dirs(bucket), 50);
    assert_eq!(t.files(bucket), 50);
    assert!(t.lookup("proj/tiny00").is_none());
    assert!(t.lookup("proj/big/blob.bin").is_some());
    let nope = t.lookup("proj/deep/er/still/nope").expect("无权限的叶子连同祖先都要留下");
    assert_eq!(t.kind(nope), KIND_DENIED);
    assert_eq!(t.bytes(0), du_k(&base) * 1024);
    assert_eq!(t.stats().folded_dirs, 50);
}

#[test]
fn budget_prune_reports_floor_and_keeps_totals() {
    let mut items = Vec::new();
    for d in 0..40 {
        for f in 0..50 {
            items.push(FakeItem::file(&format!("top/d{d}/f{f}.bin"), MIB + (f as u64) * 64 * 1024));
        }
    }
    items.push(FakeItem::file("top/huge.bin", 500 * MIB));
    let t0 = Index::from_fake(Path::new("/r"), Path::new("/r"), &items);
    let total = t0.bytes(0);
    // 用同一批数据走一次带预算的收尾。
    let base = sandbox("r1_budget");
    let _c = Cleanup(base.clone());
    for d in 0..30 {
        for f in 0..10 {
            write_seeded(&base.join(format!("top/d{d:02}/f{f}.bin")), (MIB + f as u64 * 300_000) as usize, f as u8);
        }
    }
    let mut o = BuildOptions::new(&base);
    o.home = base.clone();
    let cancel = AtomicBool::new(false);
    let raw = walk::build(&o, &cancel, &|_| {}).unwrap();
    let before = raw.root.node_count;
    let t = build::finalize(raw, 120);
    assert!(before > 300, "{before}");
    assert!(t.node_count() <= 160, "裁剪后还有 {} 个节点", t.node_count());
    assert!(t.floor() > MIB, "裁剪过就要报告更高的门槛");
    assert_eq!(t.bytes(0), du_k(&base) * 1024, "裁剪不改变合计");
    assert!(total > 0);
}

#[test]
fn slice_budget_and_rest() {
    let mut items = Vec::new();
    for i in 0..1000u64 {
        items.push(FakeItem::file(&format!("lib/many/f{i:04}.bin"), MIB + i * 1000));
    }
    for i in 0..30u64 {
        items.push(FakeItem::file(&format!("lib/nested/a{i}/b/c/d/e.bin"), 3 * MIB + i));
    }
    items.push(FakeItem::small("lib/many", 5 * MIB, 400));
    let t = Index::from_fake(Path::new("/x/root"), Path::new("/x"), &items);
    let p = SliceParams { node: 0, depth: 3, min_fraction: 0.0, max_children: 50, max_rows: 400 };
    let s = slice(&t, &p).unwrap();
    assert!(s.rows.len() <= 400);
    assert_eq!(s.rows[0].parent, u32::MAX);
    assert_eq!(s.rows[0].depth, 0);
    assert_eq!(s.focus_bytes, t.bytes(0));
    // 每个展开了的父行：子行（含「其余」）加起来等于它。
    for (i, r) in s.rows.iter().enumerate() {
        let kids: Vec<&SliceRow> = s.rows.iter().filter(|k| k.parent == i as u32).collect();
        if kids.is_empty() {
            continue;
        }
        let sum: u64 = kids.iter().map(|k| k.bytes).sum();
        assert_eq!(sum, r.bytes, "第 {i} 行");
        assert!(kids.iter().filter(|k| k.kind != KIND_REST).count() <= 50);
        for w in kids.windows(2) {
            if w[1].kind != KIND_REST {
                assert!(w[0].bytes >= w[1].bytes);
            }
        }
        // 先序：子行都在父行后面。
        assert!(kids.iter().all(|k| k.depth == r.depth + 1));
    }
    let many_row = s.rows.iter().position(|r| s.name(r) == b"many").unwrap();
    let rest = s.rows.iter().find(|r| r.parent == many_row as u32 && r.kind == KIND_REST).expect("应当有「其余」行");
    assert_eq!(rest.id, u32::MAX);
    assert_eq!(rest.rest, 1001 - 50);
    // has_more_depth：深度用完了的目录。
    assert!(s.rows.iter().any(|r| r.flags & SLICE_HAS_MORE_DEPTH != 0 && r.depth == 3));
    // max_rows 生效。
    let s2 = slice(&t, &SliceParams { max_rows: 20, ..p }).unwrap();
    assert!(s2.rows.len() <= 20);
    // min_fraction 生效：大于 1/100 的只有几项。
    let s3 = slice(&t, &SliceParams { min_fraction: 0.01, depth: 1, ..p }).unwrap();
    assert!(s3.rows.iter().all(|r| r.kind == KIND_REST || r.bytes as f64 >= 0.01 * t.bytes(0) as f64 || r.depth == 0));
    assert!(slice(&t, &SliceParams { node: 999_999, ..p }).is_err());
}

#[test]
fn slice_row_layout() {
    use std::mem::{offset_of, size_of};
    assert_eq!(size_of::<SliceRow>(), 40);
    assert_eq!(offset_of!(SliceRow, id), 0);
    assert_eq!(offset_of!(SliceRow, parent), 4);
    assert_eq!(offset_of!(SliceRow, bytes), 8);
    assert_eq!(offset_of!(SliceRow, files), 16);
    assert_eq!(offset_of!(SliceRow, mtime), 20);
    assert_eq!(offset_of!(SliceRow, name_off), 24);
    assert_eq!(offset_of!(SliceRow, rest), 28);
    assert_eq!(offset_of!(SliceRow, name_len), 32);
    assert_eq!(offset_of!(SliceRow, flags), 34);
    assert_eq!(offset_of!(SliceRow, depth), 36);
    assert_eq!(offset_of!(SliceRow, kind), 37);
    assert_eq!(offset_of!(SliceRow, type_class), 38);
    assert_eq!(offset_of!(SliceRow, dom_type), 39);
    // gleam_slice 和头文件里的一样（C 编译器的布局）。
    assert_eq!(size_of::<CSlice>(), 48);
    assert_eq!(offset_of!(CSlice, count), 8);
    assert_eq!(offset_of!(CSlice, names), 16);
    assert_eq!(offset_of!(CSlice, names_len), 24);
    assert_eq!(offset_of!(CSlice, generation), 28);
    assert_eq!(offset_of!(CSlice, focus_bytes), 32);
    assert_eq!(offset_of!(CSlice, owner), 40);
    assert_eq!(size_of::<Node>(), 40);
}

fn fake_home() -> Vec<FakeItem> {
    vec![
        FakeItem::file("Movies/trip.mov", 900 * MIB).with_mtime(1_600_000_000),
        FakeItem::file("Movies/short.mp4", 60 * MIB).with_mtime(1_700_000_000),
        FakeItem::file("Downloads/Tool.dmg", 200 * MIB).with_mtime(1_650_000_000),
        FakeItem::file("Downloads/photos.zip", 120 * MIB),
        FakeItem::file("Documents/report.pdf", 2 * MIB),
        FakeItem::file("VMs/Linux.utm/Data/disk.img", 3000 * MIB).with_kind(KIND_FILE),
        FakeItem::dir("VMs/Linux.utm").with_kind(KIND_PACKAGE),
        FakeItem::file("Apps/Big.app/Contents/Resources/payload.bin", 400 * MIB),
        FakeItem::dir("Apps/Big.app").with_kind(KIND_PACKAGE),
        FakeItem::file("Library/Caches/huge.cache", 700 * MIB),
        FakeItem::file(".Trash/old.iso", 800 * MIB).with_flags(F_IN_TRASH),
        FakeItem::file("Pictures/raw/IMG_1.CR3", 55 * MIB),
        FakeItem::file("Music/a.flac", 51 * MIB),
        FakeItem::file("links/one.bin", 300 * MIB).with_ino(77).with_flags(F_MULTI_LINK),
        FakeItem::file("links/two.bin", 300 * MIB).with_ino(77).with_flags(F_MULTI_LINK),
        FakeItem::small("Documents", 3 * MIB, 120),
    ]
}

fn fake_index() -> Index {
    Index::from_fake(Path::new("/Users/demo"), Path::new("/Users/demo"), &fake_home())
}

/// 移走、放回的测试都在 relocate.rs；这里只留「只留云端」。
#[test]
fn evicted_keeps_the_node() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let ev = query(json!({"handle": h, "q": "evicted", "ids": [index::with(h, |t| t.lookup("Documents/report.pdf").unwrap()).unwrap()]}));
    assert_eq!(ev["evicted_bytes"], 2 * MIB);
    assert!(index::free(h));
}

#[test]
fn files_under_accepts_one_or_many() {
    let _g = reg();
    let t = fake_index();
    let (movies, down, mov) = (t.lookup("Movies").unwrap(), t.lookup("Downloads").unwrap(), t.lookup("Movies/trip.mov").unwrap());
    let (h, _) = index::register(t);
    let n = |under: Value| files_query(h, json!({"min_bytes": 50 * MIB, "under": under}))["matched"].as_u64().unwrap();
    assert_eq!(n(json!(movies)), 2);
    assert_eq!(n(json!([movies, down])), 4);
    assert_eq!(n(json!([mov, movies, movies])), 2, "重叠的起点不重复列");
    assert_eq!(n(json!([999_999])), 0, "不存在的起点不等于整棵树");
    assert_eq!(n(json!([])), n(Value::Null));
    index::free(h);
}

/// 读不了的文件夹要跟着结果一起说出来：范围和列出来的文件一样，资源库、废纸篓不看时也不算进去。
#[test]
fn files_says_what_it_could_not_read() {
    let _g = reg();
    let base = sandbox("r1_unreadable");
    struct Unlock(PathBuf);
    impl Drop for Unlock {
        fn drop(&mut self) {
            for d in ["Downloads", "Documents/work/secret", "Library/Private", ".Trash/old"] {
                let _ = fs::set_permissions(self.0.join(d), std::os::unix::fs::PermissionsExt::from_mode(0o755));
            }
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _u = Unlock(base.clone());
    write_seeded(&base.join("Movies/clip.mov"), 2 * MIB as usize, 1);
    for d in ["Downloads", "Documents/work/secret", "Library/Private", ".Trash/old"] {
        write(&base.join(d).join("x"), 10);
        fs::set_permissions(base.join(d), std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    }
    let (h, _) = index::register(tree(&base));
    let ask = |lib: bool| {
        let v = files_query(h, json!({"min_bytes": MIB, "include_library": lib}));
        let mut p: Vec<String> =
            v["unreadable"].as_array().unwrap().iter().map(|p| p.as_str().unwrap().replace(&format!("{}/", base.display()), "")).collect();
        p.sort();
        assert_eq!(v["unreadable_count"].as_u64().unwrap() as usize, p.len());
        assert_eq!(v["unreadable_ids"].as_array().unwrap().len(), p.len());
        assert_eq!(v["matched"], 1);
        p
    };
    assert_eq!(ask(false), ["Documents/work/secret", "Downloads"]);
    assert_eq!(ask(true), ["Documents/work/secret", "Downloads", "Library/Private"]);
    index::free(h);
}

#[test]
fn peek_lists_what_the_bucket_hides() {
    let _g = reg();
    let base = sandbox("r1_peek");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("Docs/big.pdf"), 2 * MIB as usize, 1);
    write_seeded(&base.join("Docs/mid.pdf"), 300_000, 2);
    write_seeded(&base.join("Docs/tiny.txt"), 100, 3);
    for i in 0..10 {
        write_seeded(&base.join(format!("Docs/notes/{i}.md")), 5000, i as u8);
    }
    let t = tree(&base);
    let docs = t.lookup("Docs").unwrap();
    let bucket = t.children(docs).iter().copied().find(|&c| t.kind(c) == KIND_SMALL).unwrap();
    let (bucket_bytes, bucket_files, docs_bytes) = (t.bytes(bucket), t.files(bucket), t.bytes(docs));
    let big = t.lookup("Docs/big.pdf").unwrap();
    let (h, _) = index::register(t);
    let v = query(json!({"handle": h, "q": "peek", "ids": [bucket]}));
    let names: Vec<&str> = v["items"].as_array().unwrap().iter().map(|i| i["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["mid.pdf", "notes", "tiny.txt"], "{v}");
    assert_eq!(v["total_bytes"], bucket_bytes, "现场读到的合计和汇总节点一致");
    assert_eq!(v["items"].as_array().unwrap().iter().map(|i| i["files"].as_u64().unwrap()).sum::<u64>(), bucket_files as u64);
    let mid = &v["items"][0];
    assert_eq!(mid["path"], base.join("Docs/mid.pdf").to_string_lossy().as_ref());
    assert_eq!(mid["actionable"], true);
    assert!(mid["id"].is_null() && mid["ino"].as_u64().unwrap() > 0);
    // 点文件夹：列出全部，已经是节点的带上 id。
    let v = query(json!({"handle": h, "q": "peek", "ids": [docs], "limit": 2}));
    assert_eq!(v["total"], 4);
    assert_eq!(v["limited"], true);
    assert_eq!(v["total_bytes"], docs_bytes);
    assert_eq!(v["items"][0]["id"], big);
    // 文件不能展开；文件夹没了要报错而不是崩。
    assert!(query(json!({"handle": h, "q": "peek", "ids": [big]}))["error"].is_string());
    assert!(query(json!({"handle": h, "q": "peek"}))["error"].is_string());
    remove(&base.join("Docs"));
    assert!(query(json!({"handle": h, "q": "peek", "ids": [docs]}))["error"].is_string());
    index::free(h);
}

#[test]
fn registry_keeps_two() {
    let _g = reg();
    let (a, ra) = index::register(fake_index());
    let (b, rb) = index::register(fake_index());
    let (c, rc) = index::register(fake_index());
    assert!(a < b && b < c);
    assert!(rc.contains(&a), "建第三棵时释放最旧的：{ra:?} {rb:?} {rc:?}");
    assert!(index::get(a).is_none());
    assert!(index::get(b).is_some() && index::get(c).is_some());
    assert!(index::handles().len() <= index::MAX_LIVE);
    let r = query(json!({"handle": a, "q": "stats"}));
    assert!(r["error"].is_string());
    unsafe { gleam_index_free(b) };
    unsafe { gleam_index_free(c) };
    unsafe { gleam_index_free(c) };
    assert!(index::get(c).is_none());
}

#[test]
fn ffi_null_and_bad_json() {
    let _g = reg();
    unsafe {
        let v = take(gleam_index_build(std::ptr::null(), None, std::ptr::null_mut()));
        assert!(v["error"].is_string());
        let bad = CString::new("{not json").unwrap();
        assert!(take(gleam_index_build(bad.as_ptr(), None, std::ptr::null_mut()))["error"].is_string());
        let rel = CString::new(r#"{"root":"relative/path","mode":"folder"}"#).unwrap();
        assert!(take(gleam_index_build(rel.as_ptr(), None, std::ptr::null_mut()))["error"].is_string());
        let nohome = CString::new(r#"{"root":"/","mode":"home","home":"/"}"#).unwrap();
        assert!(take(gleam_index_build(nohome.as_ptr(), None, std::ptr::null_mut()))["error"].is_string(), "/ 不是当前用户的家目录");
        assert!(take(gleam_index_query(std::ptr::null()))["error"].is_string());
        assert!(take(gleam_index_query(bad.as_ptr()))["error"].is_string());
        let unknown = CString::new(r#"{"handle":999999,"q":"stats"}"#).unwrap();
        assert!(take(gleam_index_query(unknown.as_ptr()))["error"].is_string());
        let mut s = CSlice { rows: std::ptr::null(), count: 7, names: std::ptr::null(), names_len: 0, generation: 0, focus_bytes: 0, owner: std::ptr::null_mut() };
        assert_eq!(gleam_index_slice(std::ptr::null(), &mut s), -1);
        assert_eq!(s.count, 0);
        assert_eq!(gleam_index_slice(bad.as_ptr(), &mut s), -1);
        assert_eq!(gleam_index_slice(unknown.as_ptr(), &mut s), -2);
        assert_eq!(gleam_index_slice(unknown.as_ptr(), std::ptr::null_mut()), -4);
        gleam_slice_free(std::ptr::null_mut());
        gleam_slice_free(&mut s);
        gleam_index_free(0);
        let m = take(gleam_measure(std::ptr::null(), None, std::ptr::null_mut()));
        assert_eq!(m["items"].as_array().unwrap().len(), 0);
        assert!(take(gleam_measure(bad.as_ptr(), None, std::ptr::null_mut()))["error"].is_string());
    }
    // 正常的一份 slice 走完整个 C 路径。
    let t = fake_index();
    let (h, _) = index::register(t);
    let j = CString::new(json!({"handle": h, "node": 0, "depth": 2}).to_string()).unwrap();
    let mut s = CSlice { rows: std::ptr::null(), count: 0, names: std::ptr::null(), names_len: 0, generation: 0, focus_bytes: 0, owner: std::ptr::null_mut() };
    assert_eq!(unsafe { gleam_index_slice(j.as_ptr(), &mut s) }, 0);
    assert!(s.count > 5 && !s.rows.is_null() && !s.owner.is_null());
    let rows = unsafe { std::slice::from_raw_parts(s.rows, s.count as usize) };
    let names = unsafe { std::slice::from_raw_parts(s.names, s.names_len as usize) };
    assert_eq!(&names[rows[0].name_off as usize..(rows[0].name_off + rows[0].name_len as u32) as usize], b"/Users/demo");
    assert_eq!(s.generation, 1);
    unsafe { gleam_slice_free(&mut s) };
    assert!(s.owner.is_null() && s.rows.is_null());
    unsafe { gleam_slice_free(&mut s) }; // 第二次也安全
    let j3 = CString::new(json!({"handle": h, "node": 123456}).to_string()).unwrap();
    assert_eq!(unsafe { gleam_index_slice(j3.as_ptr(), &mut s) }, -3);
    index::free(h);
}

fn files_query(h: u64, extra: Value) -> Value {
    let mut q = json!({"handle": h, "q": "files"});
    for (k, v) in extra.as_object().unwrap() {
        q[k] = v.clone();
    }
    query(q)
}

fn paths(v: &Value) -> Vec<String> {
    v["items"].as_array().unwrap().iter().map(|i| i["path"].as_str().unwrap().to_string()).collect()
}

#[test]
fn files_min_bytes_filter() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let v = files_query(h, json!({"min_bytes": 100 * MIB}));
    let p = paths(&v);
    assert_eq!(p[0], "/Users/demo/VMs/Linux.utm");
    assert!(p.contains(&"/Users/demo/Movies/trip.mov".to_string()));
    assert!(!p.iter().any(|x| x.ends_with("short.mp4")));
    let bytes: Vec<u64> = v["items"].as_array().unwrap().iter().map(|i| i["bytes"].as_u64().unwrap()).collect();
    assert!(bytes.windows(2).all(|w| w[0] >= w[1]));
    assert_eq!(v["matched"].as_u64().unwrap() as usize, p.len());
    let v2 = files_query(h, json!({"min_bytes": 50 * MIB, "limit": 3}));
    assert_eq!(v2["items"].as_array().unwrap().len(), 3);
    assert_eq!(v2["limited"], true);
    assert!(v2["matched"].as_u64().unwrap() > 3);
    index::free(h);
}

#[test]
fn files_skip_hardlink_dup_and_package_insides() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let v = files_query(h, json!({"min_bytes": 50 * MIB}));
    let p = paths(&v);
    assert!(p.contains(&"/Users/demo/Apps/Big.app".to_string()));
    assert!(!p.iter().any(|x| x.contains("Big.app/")), "包里面的东西不单独列出");
    let links = p.iter().filter(|x| x.contains("/links/")).count();
    assert_eq!(links, 1, "硬链接只列保留大小的那一个");
    index::free(h);
}

#[test]
fn files_package_listed_once() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let v = files_query(h, json!({"min_bytes": 50 * MIB, "kinds": ["vm"]}));
    let items = v["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["path"], "/Users/demo/VMs/Linux.utm");
    assert_eq!(items[0]["kind"], "vm");
    assert_eq!(items[0]["bytes"], 3000 * MIB);
    assert_eq!(v["by_kind"]["vm"][0], 1);
    assert_eq!(v["by_kind"]["video"][0], 2);
    assert_eq!(v["by_kind"]["installer"][0], 1);
    assert_eq!(v["by_kind"]["raw"][0], 1);
    assert_eq!(v["by_kind"]["audio"][0], 1);
    index::free(h);
}

#[test]
fn files_exclude_library_and_trash() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let p = paths(&files_query(h, json!({"min_bytes": 50 * MIB})));
    assert!(!p.iter().any(|x| x.contains("/Library/")));
    assert!(!p.iter().any(|x| x.contains("/.Trash/")));
    let p2 = paths(&files_query(h, json!({"min_bytes": 50 * MIB, "include_library": true})));
    assert!(p2.iter().any(|x| x.contains("/Library/Caches/huge.cache")));
    assert!(!p2.iter().any(|x| x.contains("/.Trash/")), "废纸篓里的永远不列");
    index::free(h);
    // 真实遍历：.Trash 和 Library 由路径识别。
    let base = sandbox("r1_files_lib");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join(".Trash/old.bin"), 2 * MIB as usize, 1);
    write_seeded(&base.join("Library/App Support/x.bin"), 2 * MIB as usize, 2);
    write_seeded(&base.join("Desktop/keep.bin"), 2 * MIB as usize, 3);
    let t = tree(&base);
    let (h, _) = index::register(t);
    let p = paths(&files_query(h, json!({"min_bytes": MIB})));
    assert_eq!(p.len(), 1, "{p:?}");
    assert!(p[0].ends_with("Desktop/keep.bin"));
    index::free(h);
}

#[test]
fn files_touched_before_uses_last_activity() {
    let _g = reg();
    let base = sandbox("r1_files_age");
    let _c = Cleanup(base.clone());
    let old = 1_500_000_000i64; // 2017 年
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
    write_seeded(&base.join("old-and-old.bin"), 2 * MIB as usize, 1);
    write_seeded(&base.join("old-mtime-new-added.bin"), 2 * MIB as usize, 2);
    write_seeded(&base.join("fresh.bin"), 2 * MIB as usize, 3);
    set_mtime(&base.join("old-and-old.bin"), old);
    set_mtime(&base.join("old-mtime-new-added.bin"), old);
    let can_set_added = set_added(&base.join("old-and-old.bin"), old);
    let t = tree(&base);
    let (h, _) = index::register(t);
    let cutoff = now - 180 * 86400;
    let v = files_query(h, json!({"min_bytes": MIB, "touched_before": cutoff}));
    let p = paths(&v);
    if can_set_added {
        assert_eq!(p.len(), 1, "{p:?}");
        assert!(p[0].ends_with("old-and-old.bin"));
        let it = &v["items"][0];
        assert_eq!(it["activity"], old);
    } else {
        // 设不了 ADDEDTIME 时两份都是刚放进来的，都不算旧。
        assert!(p.is_empty(), "{p:?}");
    }
    assert!(!p.iter().any(|x| x.ends_with("old-mtime-new-added.bin")), "刚放进来的旧文件不算旧");
    index::free(h);
}

#[test]
fn files_truncated_flag() {
    let _g = reg();
    let base = sandbox("r1_files_trunc");
    let _c = Cleanup(base.clone());
    for i in 0..40 {
        write_seeded(&base.join(format!("d{}/f{i}.bin", i % 4)), 2 * MIB as usize, i as u8);
    }
    let t = tree_with(&base, |o| o.max_nodes = 20);
    assert!(t.truncated());
    assert!(t.node_count() <= 32, "{}", t.node_count());
    assert_eq!(t.bytes(0), du_k(&base) * 1024, "截断了也要和磁盘对得上");
    let (h, _) = index::register(t);
    let v = files_query(h, json!({"min_bytes": MIB}));
    assert_eq!(v["truncated"], true);
    index::free(h);
    let (h2, _) = index::register(fake_index());
    assert_eq!(files_query(h2, json!({"min_bytes": 50 * MIB}))["truncated"], false);
    index::free(h2);
}

#[test]
fn kind_table() {
    let cases: &[(&str, bool, &str, u8)] = &[
        ("a.MOV", false, "video", kinds::TC_VIDEO),
        ("b.mkv", false, "video", kinds::TC_VIDEO),
        ("setup.dmg", false, "installer", kinds::TC_ARCHIVE),
        ("x.pkg", false, "installer", kinds::TC_ARCHIVE),
        ("game.iso", false, "installer", kinds::TC_ARCHIVE),
        ("a.tar.gz", false, "archive", kinds::TC_ARCHIVE),
        ("disk.vmdk", false, "vm", kinds::TC_VM),
        ("Docker.raw", false, "vm", kinds::TC_VM),
        ("IMG_0001.CR3", false, "raw", kinds::TC_IMAGE),
        ("song.flac", false, "audio", kinds::TC_AUDIO),
        ("paper.pdf", false, "other", kinds::TC_DOC),
        ("Linux.utm", true, "vm", kinds::TC_VM),
        ("Xcode.app", true, "package", kinds::TC_APP),
        ("Photos Library.photoslibrary", true, "package", kinds::TC_IMAGE),
        ("README", false, "other", kinds::TC_OTHER),
    ];
    for &(name, pkg, bk, tc) in cases {
        assert_eq!(kinds::bulky_kind(name.as_bytes(), pkg), bk, "{name}");
        assert_eq!(kinds::type_class(name.as_bytes(), pkg), tc, "{name}");
    }
    assert_eq!(kinds::type_class(b"node_modules", true), kinds::TC_DEV);
    assert_eq!(kinds::type_class(b"Caches", true), kinds::TC_CACHE);
    assert_eq!(kinds::type_class(b"DerivedData", true), kinds::TC_DEV);
    assert!(kinds::is_managed_library(b"Music Library.musiclibrary"));
    assert!(!kinds::is_managed_library(b"x.app"));
}

#[test]
fn find_is_case_insensitive_and_sorted() {
    let _g = reg();
    let (h, _) = index::register(fake_index());
    let v = query(json!({"handle": h, "q": "find", "query": "TRIP", "limit": 10}));
    let a = v.as_array().unwrap();
    assert_eq!(a.len(), 1);
    assert_eq!(a[0]["path"], "/Users/demo/Movies/trip.mov");
    let v = query(json!({"handle": h, "q": "find", "query": "i", "limit": 3}));
    let a = v.as_array().unwrap();
    assert_eq!(a.len(), 3);
    assert!(a[0]["bytes"].as_u64() >= a[1]["bytes"].as_u64());
    let info = query(json!({"handle": h, "q": "info", "ids": [0, a[0]["id"]]}));
    assert_eq!(info["items"][0]["path"], "/Users/demo");
    assert_eq!(query(json!({"handle": h, "q": "paths", "ids": [0]}))["paths"][0], "/Users/demo");
    index::free(h);
}

#[test]
fn actionable_follows_static_rules() {
    let items = vec![
        FakeItem::file("Documents/x/a.bin", 2 * MIB),
        FakeItem::file("Library/Keychains/login.keychain-db", 2 * MIB),
        FakeItem::file("Library/Application Support/Foo/data.bin", 2 * MIB),
        FakeItem::file("Library/Containers/com.apple.Notes/x.bin", 2 * MIB),
        FakeItem::file(".ssh/id_ed25519", 2 * MIB),
        FakeItem::file(".config/gcloud/creds.json", 2 * MIB),
        FakeItem::file("Library/Mobile Documents/com~apple~CloudDocs/doc.pdf", 2 * MIB),
    ];
    let t = Index::from_fake(Path::new("/Users/demo"), Path::new("/Users/demo"), &items);
    let a = |p: &str| t.actionable(t.lookup(p).unwrap());
    assert!(a("Documents/x/a.bin"));
    assert!(a("Documents/x"));
    assert!(!a("Documents"));
    assert!(!a("Library"));
    assert!(!a("Library/Application Support"));
    assert!(a("Library/Application Support/Foo"));
    assert!(!a("Library/Keychains/login.keychain-db"));
    assert!(!a("Library/Containers/com.apple.Notes/x.bin"));
    assert!(!a(".ssh/id_ed25519"));
    assert!(!a(".config/gcloud/creds.json"));
    assert!(a(".config"));
    assert!(!a("Library/Mobile Documents/com~apple~CloudDocs"));
    assert!(a("Library/Mobile Documents/com~apple~CloudDocs/doc.pdf"));
    assert!(!t.actionable(0));
}

#[test]
fn build_events_grow_during_scan() {
    // 进度事件里的 top 随扫描增长，每个一级文件夹扫完都有 index_top_done。
    let base = sandbox("r1_events");
    let _c = Cleanup(base.clone());
    for d in 0..6 {
        for i in 0..400 {
            write(&base.join(format!("top{d}/sub{}/f{i}", i % 8)), 2000);
        }
    }
    write_seeded(&base.join("loose.bin"), 2 * MIB as usize, 1);
    let events = Mutex::new(Vec::<Value>::new());
    let req = BuildRequest { root: Some(base.to_string_lossy().into_owned()), home: Some(base.to_string_lossy().into_owned()), mode: Some(Mode::Folder), progress_ms: Some(5), ..Default::default() };
    let cancel = AtomicBool::new(false);
    let _g = reg();
    let out = build::run(&req, &cancel, &|v| events.lock().unwrap().push(v)).unwrap();
    let events = events.into_inner().unwrap();
    let done: Vec<&Value> = events.iter().filter(|e| e["type"] == "index_top_done").collect();
    assert_eq!(done.len(), 6);
    let last = events.iter().rev().find(|e| e["type"] == "index_progress").unwrap();
    assert_eq!(last["stage"], "finalize");
    let top = last["top"].as_array().unwrap();
    assert!(top.iter().all(|t| t["done"] == true));
    let sum: u64 = top.iter().map(|t| t["bytes"].as_u64().unwrap()).sum();
    assert_eq!(sum, last["bytes"].as_u64().unwrap());
    assert_eq!(sum, out["bytes"].as_u64().unwrap());
    assert!(top.iter().any(|t| t["kids"].as_array().is_some_and(|k| !k.is_empty())), "带二级文件夹");
    index::free(out["handle"].as_u64().unwrap());
}

/// 一百万个节点上的 slice：p95 ≤ 1.5 ms。`cargo test --release -- --ignored slice_bench_1m --nocapture`
#[test]
#[ignore]
fn slice_bench_1m() {
    let mut items = Vec::with_capacity(1_000_000);
    let mut x: u64 = 7;
    for i in 0..1_000_000u64 {
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let size = MIB + (x >> 40) % (900 * MIB);
        items.push(FakeItem::file(&format!("a{}/b{}/c{}/f{i}.bin", i % 7, i % 61, i % 977), size));
    }
    let t0 = Instant::now();
    let t = Index::from_fake(Path::new("/Users/bench"), Path::new("/Users/bench"), &items);
    println!("建 {} 个节点用了 {:?}，内存 {} MB", t.node_count(), t0.elapsed(), t.memory_bytes() >> 20);
    let mut times = Vec::new();
    let focuses: Vec<u32> = std::iter::once(0).chain(t.children(0).iter().copied()).chain(t.children(t.children(0)[0]).iter().copied().take(20)).collect();
    for round in 0..200 {
        let f = focuses[round % focuses.len()];
        let t1 = Instant::now();
        let s = slice(&t, &SliceParams { node: f, ..Default::default() }).unwrap();
        times.push(t1.elapsed().as_secs_f64() * 1000.0);
        assert!(s.rows.len() <= 4000);
        let _ = s.rows.iter().filter(|r| r.flags & SLICE_ACTIONABLE != 0).count();
    }
    times.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p95 = times[times.len() * 95 / 100];
    println!("slice p50 {:.3} ms，p95 {:.3} ms，最大 {:.3} ms", times[times.len() / 2], p95, times[times.len() - 1]);
    let tf = Instant::now();
    let (h, _) = index::register(t);
    let v = query(json!({"handle": h, "q": "find", "query": "f12345", "limit": 50}));
    println!("find 用了 {:?}，{} 项", tf.elapsed(), v.as_array().unwrap().len());
    index::free(h);
    assert!(p95 <= 1.5, "p95 {p95:.3} ms");
}

/// 生成给 Swift 用的假数据：`cargo test --test index -- --ignored write_fixtures`。路径一律换成 /Users/demo。
#[test]
#[ignore]
fn write_fixtures() {
    let _g = reg();
    let (base, out, events) = demo_build();
    let _c = Cleanup(base.clone());
    // 路径换成 /Users/demo，卷的大小换成整数，不把这台机器的信息写进仓库。
    let norm = |v: &Value| -> Value {
        let s = v.to_string().replace(&base.to_string_lossy().into_owned(), "/Users/demo");
        let mut v: Value = serde_json::from_str(&s).unwrap();
        fn scrub(v: &mut Value) {
            match v {
                Value::Object(m) => {
                    for (k, x) in m.iter_mut() {
                        match k.as_str() {
                            "volume_total" => *x = json!(1_000_000_000_000u64),
                            "volume_free" => *x = json!(36_000_000_000u64),
                            "volume_used" => *x = json!(964_000_000_000u64),
                            "dev" => *x = json!(16_777_234u64),
                            _ => scrub(x),
                        }
                    }
                }
                Value::Array(a) => a.iter_mut().for_each(scrub),
                _ => {}
            }
        }
        scrub(&mut v);
        v
    };
    let h = out["handle"].as_u64().unwrap();
    let mut progress: Vec<Value> = events.iter().filter(|e| e["type"] == "index_progress").cloned().collect();
    let keep: Vec<Value> = if progress.len() > 3 { vec![progress.remove(0), progress[progress.len() / 2].clone(), progress.pop().unwrap()] } else { progress };
    let mut sample: Vec<Value> = keep;
    sample.extend(events.iter().filter(|e| e["type"] == "index_top_done").cloned());
    let request = json!({"root": "/Users/demo", "home": "/Users/demo", "mode": "home", "job": 1099511627776u64, "keep_file_min": 1048576, "max_nodes": 3000000, "locked_roots": ["/Users/demo/Library/Containers/com.other.App"], "skip_cloud": false});
    let mut result = norm(&out);
    for k in ["walk_ms", "finalize_ms", "elapsed_ms"] {
        result[k] = json!(12);
    }
    let build_fixture = json!({"request": request, "events": norm(&Value::Array(sample)), "result": result});
    let files_req = json!({"handle": h, "q": "files", "min_bytes": 1048576, "limit": 2000});
    let files_fixture = json!({"request": files_req, "result": norm(&query(files_req.clone()))});
    let ids: Vec<u64> = index::with(h, |t| t.children(0).iter().map(|&c| c as u64).take(3).collect()).unwrap();
    let info_req = json!({"handle": h, "q": "info", "ids": ids});
    let find_req = json!({"handle": h, "q": "find", "query": "mov", "limit": 50});
    let stats_req = json!({"handle": h, "q": "stats"});
    let paths_req = json!({"handle": h, "q": "paths", "ids": ids});
    let slice_rows: Vec<Value> = index::with(h, |t| {
        let s = slice(t, &SliceParams { node: 0, depth: 3, ..Default::default() }).unwrap();
        s.rows
            .iter()
            .map(|r| {
                json!({"id": r.id, "parent": r.parent, "bytes": r.bytes, "files": r.files, "mtime": r.mtime, "name": String::from_utf8_lossy(s.name(r)), "rest": r.rest, "flags": r.flags, "depth": r.depth, "kind": r.kind, "type_class": r.type_class, "dom_type": r.dom_type})
            })
            .collect()
    })
    .unwrap();
    let gen = index::with(h, |t| t.generation()).unwrap();
    let movie_id = index::with(h, |t| t.lookup("Movies/Trip.mov").unwrap()).unwrap();
    let query_fixture = json!({
        "info": {"request": info_req, "result": norm(&query(info_req.clone()))},
        "paths": {"request": paths_req, "result": norm(&query(paths_req.clone()))},
        "find": {"request": find_req, "result": norm(&query(find_req.clone()))},
        "stats": {"request": stats_req, "result": norm(&query(stats_req.clone()))},
    });
    let slice_fixture = json!({
        "request": {"handle": h, "node": 0, "depth": 3, "min_fraction": 0.0012, "max_children": 300, "max_rows": 4000},
        "generation": gen,
        "rows": norm(&Value::Array(slice_rows)),
        "note": "gleam_index_slice 返回的是二进制行（40 字节 gleam_slice_row）；这里把每行转成 JSON，name 从 names 区里取出。"
    });
    let mut query_fixture = query_fixture;
    let bucket = index::with(h, |t| {
        let docs = t.lookup("Documents").unwrap();
        t.children(docs).iter().copied().find(|&c| t.kind(c) == KIND_SMALL).unwrap()
    })
    .unwrap();
    let peek_req = json!({"handle": h, "q": "peek", "ids": [bucket], "limit": 500});
    query_fixture["peek"] = json!({"request": peek_req, "result": norm(&query(peek_req.clone()))});
    let path = index::with(h, |t| t.path_of(movie_id)).unwrap();
    let trash = path.ancestors().nth(2).unwrap().join(".Trash/Trip.mov");
    let req = json!({"handle": h, "q": "relocate", "items": [{"from": path, "to": trash}]});
    query_fixture["relocate"] = norm(&json!({"request": req, "result": query(req.clone())}));
    query_fixture["trash_sweep"] = norm(&json!({"request": {"handle": h, "q": "trash_sweep"}, "result": query(json!({"handle": h, "q": "trash_sweep"}))}));
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    fs::create_dir_all(&dir).unwrap();
    for (name, v) in [("index_build.json", build_fixture), ("index_files.json", files_fixture), ("index_query.json", query_fixture), ("index_slice.json", slice_fixture)] {
        fs::write(dir.join(name), serde_json::to_string_pretty(&v).unwrap() + "\n").unwrap();
    }
    index::free(h);
}

/// 演示用的假家目录（真实遍历），fixture 和形状测试共用。
fn demo_build() -> (PathBuf, Value, Vec<Value>) {
    let base = sandbox("r1_demo_home");
    write_seeded(&base.join("Movies/Trip.mov"), 6 * MIB as usize, 1);
    write_seeded(&base.join("Movies/Clips/short.mp4"), 3 * MIB as usize, 2);
    write_seeded(&base.join("Downloads/Tool.dmg"), 4 * MIB as usize, 3);
    write_seeded(&base.join("Downloads/photos.zip"), 2 * MIB as usize, 4);
    write_seeded(&base.join("Documents/report.pdf"), 2 * MIB as usize, 5);
    for i in 0..40 {
        write(&base.join(format!("Documents/notes/n{i}.md")), 3000);
    }
    write_seeded(&base.join("VMs/Linux.utm/Data/disk.img"), 5 * MIB as usize, 6);
    write_seeded(&base.join("Library/Caches/com.example/blob.bin"), 2 * MIB as usize, 7);
    write_seeded(&base.join("Library/Containers/com.other.App/Data/x.bin"), 2 * MIB as usize, 8);
    write_seeded(&base.join(".Trash/old.iso"), 2 * MIB as usize, 9);
    write(&base.join(".zshrc"), 400);
    let events = Mutex::new(Vec::<Value>::new());
    let req = BuildRequest {
        root: Some(base.to_string_lossy().into_owned()),
        home: Some(base.to_string_lossy().into_owned()),
        mode: Some(Mode::Home),
        locked_roots: vec![base.join("Library/Containers/com.other.App").to_string_lossy().into_owned()],
        progress_ms: Some(5),
        ..Default::default()
    };
    let cancel = AtomicBool::new(false);
    let out = build::run(&req, &cancel, &|v| events.lock().unwrap().push(v)).unwrap();
    (base, out, events.into_inner().unwrap())
}

fn keys(v: &Value) -> Vec<String> {
    let mut k: Vec<String> = v.as_object().map(|o| o.keys().cloned().collect()).unwrap_or_default();
    k.sort();
    k
}

#[test]
fn fixtures_parse_and_match_current_shape() {
    let _g = reg();
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let read = |n: &str| -> Value { serde_json::from_str(&fs::read_to_string(dir.join(n)).unwrap_or_else(|_| panic!("缺 {n}"))).unwrap() };
    let b = read("index_build.json");
    let f = read("index_files.json");
    let q = read("index_query.json");
    let s = read("index_slice.json");
    assert!(b["result"]["handle"].is_u64());
    assert!(f["result"]["items"].as_array().unwrap().len() >= 3);
    assert!(q["find"]["result"].is_array());
    for k in ["info", "paths", "stats", "peek", "relocate", "trash_sweep"] {
        assert!(q[k]["result"].is_object() && q[k]["result"]["error"].is_null(), "{k}");
    }
    assert!(s["rows"].as_array().unwrap().len() > 5);
    // 和现在的实现输出同样的字段。
    let (base, out, events) = demo_build();
    let _c = Cleanup(base);
    assert_eq!(keys(&b["result"]), keys(&out), "index_build.json 过期了：重新跑 write_fixtures");
    let h = out["handle"].as_u64().unwrap();
    let fr = query(json!({"handle": h, "q": "files", "min_bytes": 1048576}));
    assert_eq!(keys(&f["result"]), keys(&fr));
    assert_eq!(keys(&f["result"]["items"][0]), keys(&fr["items"][0]));
    let ev = events.iter().find(|e| e["type"] == "index_progress").unwrap();
    let fe = b["events"].as_array().unwrap().iter().find(|e| e["type"] == "index_progress").unwrap();
    assert_eq!(keys(fe), keys(ev));
    index::free(h);
}

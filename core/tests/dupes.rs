//! 重影文件的测试：分组、硬链接、克隆、排除规则、保留规则、复查、取消、事件、C 接口、fixtures。
//! 所有文件都造在 CARGO_TARGET_TMPDIR 里。

mod fakefs;

use fakefs::*;
use gleam_core::dupes::{self, DupeFile, DupeGroup, Options, Outcome};
use gleam_core::index::build;
use gleam_core::index::node::*;
use gleam_core::index::{self, FakeItem, Index};
use gleam_core::jobs::{gleam_job_begin, gleam_job_cancel};
use gleam_core::sys;
use gleam_core::walk::{self, BuildOptions, Mode};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, AtomicUsize, Ordering::*};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Instant;

const KIB: usize = 1024;
const MIB: usize = 1 << 20;

/// 空间树的注册表最多留两棵，读块钩子是全进程一个：用到它们的测试排队。
static REG: Mutex<()> = Mutex::new(());
static HOOK: Mutex<()> = Mutex::new(());

fn guard(m: &'static Mutex<()>) -> MutexGuard<'static, ()> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// 用完自动摘掉的读块钩子。
struct Hook(#[allow(dead_code)] MutexGuard<'static, ()>);

fn hook(f: impl Fn(&Path, u64) + Send + Sync + 'static) -> Hook {
    let g = guard(&HOOK);
    dupes::test_hooks::set_after_read(Some(Arc::new(f)));
    Hook(g)
}

impl Drop for Hook {
    fn drop(&mut self) {
        dupes::test_hooks::set_after_read(None);
    }
}

fn tree(root: &Path, keep: u64) -> Index {
    let mut o = BuildOptions::new(root);
    o.home = root.to_path_buf();
    o.mode = Mode::Folder;
    o.keep_file_min = keep;
    o.keep_dir_min = keep;
    let raw = walk::build(&o, &AtomicBool::new(false), &|_| {}).expect("build");
    build::finalize(raw, 0)
}

fn opts(min: usize) -> Options {
    Options { min_bytes: min as u64, ..Default::default() }
}

fn find_in(t: &Index, o: &Options) -> Outcome {
    dupes::find(&dupes::collect(t, o), o, &AtomicBool::new(false), &|_| {})
}

fn scan(root: &Path, min: usize) -> Outcome {
    find_in(&tree(root, min as u64), &opts(min))
}

fn rel(root: &Path, p: &str) -> String {
    Path::new(p).strip_prefix(root).unwrap_or(Path::new(p)).to_string_lossy().into_owned()
}

fn names(root: &Path, g: &DupeGroup) -> Vec<String> {
    let mut v: Vec<String> = g.files.iter().map(|f| rel(root, &f.path)).collect();
    v.sort();
    v
}

fn keeper(g: &DupeGroup) -> &DupeFile {
    let k: Vec<&DupeFile> = g.files.iter().filter(|f| f.keep).collect();
    assert_eq!(k.len(), 1, "每组恰好一个保留的");
    assert!(std::ptr::eq(k[0], &g.files[0]), "保留的排第一");
    k[0]
}

fn copy(from: &Path, to: &Path) {
    // fs::copy 在 APFS 上会走克隆，这里要的是真的另写一份。
    fs::create_dir_all(to.parent().unwrap()).unwrap();
    fs::write(to, fs::read(from).unwrap()).unwrap();
}

fn cstr(p: &Path) -> CString {
    CString::new(p.as_os_str().as_bytes()).unwrap()
}

/// APFS 克隆。卷不支持时返回 false。
fn clone(from: &Path, to: &Path) -> bool {
    fs::create_dir_all(to.parent().unwrap()).unwrap();
    unsafe { libc::clonefile(cstr(from).as_ptr(), cstr(to).as_ptr(), 0) == 0 }
}

fn poke(p: &Path, at: u64) {
    let f = OpenOptions::new().read(true).write(true).open(p).unwrap();
    let mut b = [0u8];
    f.read_exact_at(&mut b, at).unwrap();
    f.write_all_at(&[b[0] ^ 0xff], at).unwrap();
    f.sync_all().unwrap();
}

fn alloc(p: &Path) -> u64 {
    fs::symlink_metadata(p).unwrap().blocks() * 512
}

// ---------------------------------------------------------------------------------
// 分组
// ---------------------------------------------------------------------------------

#[test]
fn identical_copies_grouped() {
    let base = sandbox("r3_same");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("Movies/talk.mp4"), 3 * MIB, 1);
    copy(&base.join("Movies/talk.mp4"), &base.join("Projects/讲座.mp4"));
    copy(&base.join("Movies/talk.mp4"), &base.join("Downloads/x/other-name.bin"));
    write_seeded(&base.join("Movies/unrelated.mp4"), 3 * MIB, 2);
    write_seeded(&base.join("Movies/alone.mp4"), 2 * MIB, 3);
    let o = scan(&base, MIB);
    assert_eq!(o.groups.len(), 1);
    let g = &o.groups[0];
    assert_eq!(names(&base, g), ["Downloads/x/other-name.bin", "Movies/talk.mp4", "Projects/讲座.mp4"]);
    assert_eq!((g.len, g.clone_only, g.hash.len()), (3 * MIB as u64, false, 16));
    assert_eq!(g.reclaimable, 2 * alloc(&base.join("Movies/talk.mp4")));
    assert_eq!(o.reclaimable, g.reclaimable);
    assert_eq!(rel(&base, &keeper(g).path), "Movies/talk.mp4");
    assert!(g.files.iter().all(|f| !f.clone && !f.clone_unknown && f.links == 1 && f.private_bytes == f.bytes && f.link_paths.is_empty()));
    assert_eq!((o.counts.candidates, o.counts.same_size), (5, 4), "alone.mp4 没有和它一样大的");
    // 头尾不同的 unrelated 不必读全文
    assert_eq!(o.hashed_bytes, 9 * MIB as u64);
    assert_eq!(o.hashed_files, 3);
    for f in &g.files {
        let md = fs::metadata(&f.path).unwrap();
        assert_eq!((f.dev, f.ino, f.mtime), (md.dev(), md.ino(), md.mtime()));
    }
}

#[test]
fn same_size_diff_last_byte_not_grouped() {
    let base = sandbox("r3_last");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a.bin"), 2 * MIB, 1);
    copy(&base.join("a.bin"), &base.join("b.bin"));
    poke(&base.join("b.bin"), 2 * MIB as u64 - 1);
    let o = scan(&base, MIB);
    assert!(o.groups.is_empty());
    assert_eq!((o.hashed_bytes, o.likely_groups), (0, 0), "尾部指纹就分开了，不用读全文");
}

#[test]
fn same_size_diff_middle_byte_not_grouped() {
    let base = sandbox("r3_middle");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a.bin"), 2 * MIB, 1);
    copy(&base.join("a.bin"), &base.join("b.bin"));
    poke(&base.join("b.bin"), MIB as u64 + 5);
    let events = Mutex::new(Vec::new());
    let t = tree(&base, MIB as u64);
    let o = opts(MIB);
    let r = dupes::find(&dupes::collect(&t, &o), &o, &AtomicBool::new(false), &|v| events.lock().unwrap().push(v));
    assert!(r.groups.is_empty());
    assert_eq!((r.likely_groups, r.hashed_bytes), (1, 4 * MIB as u64), "头尾相同，靠全文分开");
    let ev = events.into_inner().unwrap();
    let likely = ev.iter().find(|e| e["type"] == "dupe_likely").unwrap();
    let gone = ev.iter().find(|e| e["type"] == "dupe_dissolved").unwrap();
    assert_eq!(likely["groups"][0]["likely"], gone["likely"]);
}

/// 超过 32 MiB 的文件切段并行算：不同的那个字节分别落在第一段、第二段和最后一段。
#[test]
fn big_files_hashed_in_chunks() {
    let base = sandbox("r3_chunks");
    let _c = Cleanup(base.clone());
    let len = 2 * dupes::CHUNK as usize + 3 * MIB + 123;
    let a = base.join("a.bin");
    write_seeded(&a, len, 9);
    // 用克隆造，省磁盘；改过之后各自有新的克隆编号，照样要读全文。
    let mk = |name: &str, at: u64| {
        let p = base.join(name);
        if !clone(&a, &p) {
            copy(&a, &p);
        }
        poke(&p, at);
        p
    };
    mk("first.bin", 10 * MIB as u64);
    mk("second.bin", dupes::CHUNK + 5);
    mk("last.bin", 2 * dupes::CHUNK + 1234);
    let twin = mk("twin.bin", 2 * dupes::CHUNK + 99);
    poke(&twin, 2 * dupes::CHUNK + 99); // 改回来：内容又和 a 一样，克隆编号不一样
    for threads in [1, 3, 8] {
        let o = Options { threads, ..opts(MIB) };
        let r = find_in(&tree(&base, MIB as u64), &o);
        assert_eq!(r.groups.len(), 1, "{threads} 线程");
        assert_eq!(names(&base, &r.groups[0]), ["a.bin", "twin.bin"]);
        assert_eq!(r.hashed_bytes, 5 * len as u64);
    }
}

#[test]
fn zero_and_below_min_ignored() {
    let base = sandbox("r3_min");
    let _c = Cleanup(base.clone());
    for d in ["a", "b"] {
        fs::create_dir_all(base.join(d)).unwrap();
        fs::write(base.join(d).join("empty"), b"").unwrap();
        write_seeded(&base.join(d).join("small.bin"), 100 * KIB, 1);
        write_seeded(&base.join(d).join("tiny.bin"), 5000, 2);
        write_seeded(&base.join(d).join("big.bin"), 300 * KIB, 3);
    }
    let r = scan(&base, 200 * KIB);
    assert_eq!(r.groups.iter().map(|g| names(&base, g)).collect::<Vec<_>>(), [["a/big.bin", "b/big.bin"]]);
    // 门槛放低：不超过 8 KiB 的在头尾那一步就读完了全文，不再读第二遍
    let r = scan(&base, 4096);
    assert_eq!(r.groups.len(), 3);
    assert_eq!(r.hashed_bytes, 2 * (100 + 300) * KIB as u64);
    let tiny = r.groups.iter().find(|g| g.len == 5000).unwrap();
    assert_eq!(names(&base, tiny), ["a/tiny.bin", "b/tiny.bin"]);
    assert!(r.groups.windows(2).all(|w| w[0].reclaimable >= w[1].reclaimable), "能省得多的在前");
    // 树的门槛比要求的高：说明可能不全
    let t = tree(&base, 200 * KIB as u64);
    assert!(dupes::find(&dupes::collect(&t, &opts(4096)), &opts(4096), &AtomicBool::new(false), &|_| {}).counts.truncated);
}

/// 随机造一批文件，和「把全部内容读出来分组」的笨办法逐组对照。
#[test]
fn matches_brute_force() {
    let base = sandbox("r3_oracle");
    let _c = Cleanup(base.clone());
    let mut x = 0x2545_f491u32;
    let mut rnd = |n: u32| {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        x % n
    };
    let sizes = [4096usize, 4097, 8191, 8192, 8193, 12288, 20000, 70000];
    let mut all: Vec<PathBuf> = Vec::new();
    for i in 0..400 {
        let p = base.join(format!("d{}/e{}/f{i}.bin", rnd(9), rnd(4)));
        match rnd(10) {
            0..=4 => {
                let (n, s) = (sizes[rnd(8) as usize], rnd(3) as u8);
                write_seeded(&p, n, s);
            }
            5 | 6 if !all.is_empty() => {
                let q = &all[rnd(all.len() as u32) as usize];
                copy(q, &p);
                let n = fs::metadata(&p).unwrap().len();
                poke(&p, rnd(n as u32) as u64);
            }
            7 if !all.is_empty() => {
                fs::create_dir_all(p.parent().unwrap()).unwrap();
                fs::hard_link(&all[rnd(all.len() as u32) as usize], &p).unwrap();
            }
            8 if !all.is_empty() => {
                if !clone(&all[rnd(all.len() as u32) as usize], &p) {
                    continue;
                }
            }
            _ => write_seeded(&p, sizes[rnd(8) as usize], rnd(200) as u8),
        }
        all.push(p);
    }
    let mut want: HashMap<Vec<u8>, BTreeSet<u64>> = HashMap::new();
    for p in &all {
        want.entry(fs::read(p).unwrap()).or_default().insert(fs::metadata(p).unwrap().ino());
    }
    let want: BTreeSet<BTreeSet<u64>> = want.into_values().filter(|s| s.len() >= 2).collect();
    assert!(want.len() > 20, "样本太少：{}", want.len());
    let t = tree(&base, 4096);
    for threads in [1, 8] {
        let r = find_in(&t, &Options { threads, ..opts(4096) });
        let got: BTreeSet<BTreeSet<u64>> = r.groups.iter().map(|g| g.files.iter().map(|f| f.ino).collect()).collect();
        assert_eq!(got, want);
        assert_eq!(r.changed_during_scan + r.missing + r.unreadable + r.skipped_hollow, 0);
        // 每个文件恰好出现一次：要么自己一行，要么列在同一个 inode 的 link_paths 里
        let listed: Vec<&String> = r.groups.iter().flat_map(|g| g.files.iter().flat_map(|f| std::iter::once(&f.path).chain(&f.link_paths))).collect();
        assert_eq!(listed.iter().collect::<BTreeSet<_>>().len(), listed.len());
        let inos: BTreeSet<u64> = want.iter().flatten().copied().collect();
        assert_eq!(listed.len(), all.iter().filter(|p| inos.contains(&fs::metadata(p).unwrap().ino())).count());
    }
}

// ---------------------------------------------------------------------------------
// 硬链接、克隆、能省多少
// ---------------------------------------------------------------------------------

#[test]
fn hard_links_excluded() {
    let base = sandbox("r3_links");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("Projects/a.bin"), 2 * MIB, 1);
    fs::create_dir_all(base.join("Other")).unwrap();
    fs::hard_link(base.join("Projects/a.bin"), base.join("Other/b.bin")).unwrap();
    let r = scan(&base, MIB);
    assert!(r.groups.is_empty(), "只有硬链接：本来就是同一个文件");
    assert_eq!(r.edge_bytes, 0, "一个字节都不用读");

    // 再来一份真的副本：硬链接只列一行，另一个路径写在 link_paths 里，也不算能省空间。
    copy(&base.join("Projects/a.bin"), &base.join("Projects/c.bin"));
    let r = scan(&base, MIB);
    assert_eq!(r.groups.len(), 1);
    let g = &r.groups[0];
    assert_eq!(g.files.len(), 2);
    let linked = g.files.iter().find(|f| f.links == 2).unwrap();
    let copy_ = g.files.iter().find(|f| f.links == 1).unwrap();
    assert_eq!((linked.private_bytes, linked.link_paths.len()), (0, 1));
    assert!(linked.keep, "位置一样时留有硬链接的那份，移走副本才真的省空间");
    assert_eq!(g.reclaimable, copy_.bytes);
    assert_eq!(r.hashed_files, 2, "硬链接只读一次");
    assert_eq!(r.counts.hard_link_aliases, 1);
}

#[test]
fn apfs_clone_flagged() {
    let base = sandbox("r3_clone");
    let _c = Cleanup(base.clone());
    let a = base.join("Movies/talk.mp4");
    write_seeded(&a, 3 * MIB, 1);
    if !clone(&a, &base.join("Movies/talk copy.mp4")) {
        eprintln!("这个卷不支持克隆，跳过");
        return;
    }
    // 只有克隆：成一组，标出来，可省 0，而且不用读内容
    let r = scan(&base, MIB);
    assert_eq!(r.groups.len(), 1);
    let g = &r.groups[0];
    assert!(g.clone_only && g.reclaimable == 0 && g.likely.is_none());
    assert_eq!(rel(&base, &keeper(g).path), "Movies/talk.mp4");
    assert!(g.files[1].clone && g.files[1].private_bytes == 0 && !g.files[1].clone_unknown);
    assert_eq!((r.edge_bytes, r.hashed_bytes, r.counts.clone_aliases), (0, 0, 1));

    // 加一份真的副本：克隆只读一次；可省 = 那份副本
    copy(&a, &base.join("Downloads/talk.mp4"));
    let r = scan(&base, MIB);
    assert_eq!(r.groups.len(), 1);
    let g = &r.groups[0];
    assert_eq!((g.files.len(), r.hashed_files, g.clone_only), (3, 2, false));
    let by: BTreeMap<String, &DupeFile> = g.files.iter().map(|f| (rel(&base, &f.path), f)).collect();
    assert!(by["Movies/talk.mp4"].keep);
    assert!(by["Movies/talk copy.mp4"].clone && !by["Downloads/talk.mp4"].clone);
    assert_eq!(by["Movies/talk copy.mp4"].family, by["Movies/talk.mp4"].family);
    assert_eq!(g.reclaimable, by["Downloads/talk.mp4"].bytes);
}

/// 保留的是独立的一份、要移走的几个互为克隆：各自单独移走都腾不出空间，全移走才腾出一份。
#[test]
fn clone_family_counts_once_when_all_removed() {
    let base = sandbox("r3_family");
    let _c = Cleanup(base.clone());
    let keep = base.join("Documents/a.bin");
    write_seeded(&keep, 2 * MIB, 1);
    copy(&keep, &base.join("Downloads/a.bin"));
    if !clone(&base.join("Downloads/a.bin"), &base.join("Desktop/a.bin")) {
        return;
    }
    let r = scan(&base, MIB);
    let g = &r.groups[0];
    assert_eq!(rel(&base, &keeper(g).path), "Documents/a.bin");
    let one = alloc(&keep);
    assert_eq!((g.files[1].private_bytes, g.files[2].private_bytes), (0, 0));
    assert!(!g.files[1].clone && !g.files[2].clone, "不是和保留的那份共用");
    assert_eq!(g.family_bytes, [0, one]);
    assert_eq!(g.freed_by(&[1]), 0);
    assert_eq!(g.freed_by(&[1, 2]), one);
    assert_eq!(g.reclaimable, one);

    // 组外还有一个成员（藏在不看的文件夹里）：全移走也腾不出来
    assert!(clone(&base.join("Desktop/a.bin"), &base.join("node_modules/a.bin")));
    let r = scan(&base, MIB);
    assert_eq!((r.groups[0].files.len(), r.groups[0].reclaimable), (3, 0));
}

/// 小计的公式和确认表单用的 `gleam_measure(reclaim)` 对得上。
#[test]
fn savings_agree_with_measure() {
    let base = sandbox("r3_savings");
    let _c = Cleanup(base.clone());
    let a = base.join("Documents/a.bin");
    write_seeded(&a, 2 * MIB, 1);
    copy(&a, &base.join("Projects/b.bin"));
    copy(&a, &base.join("Projects/c.bin"));
    fs::hard_link(base.join("Projects/c.bin"), base.join("Projects/c-link.bin")).unwrap();
    if !clone(&a, &base.join("Projects/a-clone.bin")) || !clone(&base.join("Projects/b.bin"), &base.join("Projects/b-clone.bin")) {
        return;
    }
    // 改一个字节再改回来：内容相同，只共用一部分数据块
    assert!(clone(&a, &base.join("Projects/part.bin")));
    poke(&base.join("Projects/part.bin"), MIB as u64);
    poke(&base.join("Projects/part.bin"), MIB as u64);
    let r = scan(&base, MIB);
    assert_eq!(r.groups.len(), 1);
    let g = &r.groups[0];
    assert_eq!(g.files.len(), 6);
    for mask in 0u32..1 << 6 {
        let pick: Vec<usize> = (0..6).filter(|i| mask >> i & 1 == 1).collect();
        let paths: Vec<PathBuf> = pick.iter().map(|&i| PathBuf::from(&g.files[i].path)).collect();
        let o = walk::MeasureOptions { reclaim: true, ..Default::default() };
        let m = walk::measure_with(&paths, &o, &AtomicBool::new(false), &|_, _| {}, None);
        assert_eq!(g.freed_by(&pick), m.reclaim.unwrap().freed_at_least, "选中 {:?}", paths);
    }
}

/// 树里记的克隆编号是旧的：之后改过的「克隆」必须重新读内容，不能跟着算相同。
#[test]
fn stale_clone_ids_rechecked() {
    let base = sandbox("r3_stale");
    let _c = Cleanup(base.clone());
    let a = base.join("a.bin");
    write_seeded(&a, 2 * MIB, 1);
    copy(&a, &base.join("b.bin"));
    if !clone(&a, &base.join("changed.bin")) || !clone(&a, &base.join("same.bin")) {
        return;
    }
    let t = tree(&base, MIB as u64);
    poke(&base.join("changed.bin"), MIB as u64); // 大小没变，内容变了
    poke(&base.join("same.bin"), MIB as u64); // 改一下再改回来：内容没变，不再是同一个克隆编号
    poke(&base.join("same.bin"), MIB as u64);
    let r = find_in(&t, &opts(MIB));
    assert_eq!(r.groups.len(), 1);
    assert_eq!(names(&base, &r.groups[0]), ["a.bin", "b.bin", "same.bin"]);
    assert_eq!(r.changed_during_scan, 1);

    // 只有克隆、不读内容的那条路也一样
    let base2 = sandbox("r3_stale2");
    let _c2 = Cleanup(base2.clone());
    write_seeded(&base2.join("a.bin"), 2 * MIB, 1);
    assert!(clone(&base2.join("a.bin"), &base2.join("b.bin")));
    let t = tree(&base2, MIB as u64);
    poke(&base2.join("a.bin"), MIB as u64); // 改的是原件
    assert!(find_in(&t, &opts(MIB)).groups.is_empty());
}

// ---------------------------------------------------------------------------------
// 范围
// ---------------------------------------------------------------------------------

#[test]
fn package_inside_and_tool_folders_excluded() {
    let base = sandbox("r3_scope");
    let _c = Cleanup(base.clone());
    let seed = base.join("Documents/a.bin");
    write_seeded(&seed, 2 * MIB, 1);
    for p in [
        "Demo.app/Contents/Resources/a.bin",
        "Pictures/Lib.photoslibrary/originals/a.bin",
        "web/node_modules/pkg/a.bin",
        "web/.git/objects/a.bin",
        "py/venv/lib/a.bin",
        "rs/TARGET/debug/a.bin",
        ".cargo/registry/a.bin",
        ".Trash/a.bin",
        "Library/Application Support/X/a.bin",
    ] {
        copy(&seed, &base.join(p));
    }
    let t = tree(&base, MIB as u64);
    let r = find_in(&t, &opts(MIB));
    assert!(r.groups.is_empty(), "{:?}", r.groups);
    assert_eq!(r.counts.candidates, 1);
    assert_eq!(r.counts.skipped_package, 1, "照片图库整体跳过，不计数");

    let lib = Options { include_library: true, ..opts(MIB) };
    assert_eq!(names(&base, &find_in(&t, &lib).groups[0]), ["Documents/a.bin", "Library/Application Support/X/a.bin"]);
    let hidden = Options { include_hidden: true, ..opts(MIB) };
    assert_eq!(names(&base, &find_in(&t, &hidden).groups[0]), [".cargo/registry/a.bin", "Documents/a.bin"], ".git 在排除名单里，废纸篓从不看");
    let all = Options { include_hidden: true, exclude_dir_names: vec![], ..opts(MIB) };
    assert_eq!(find_in(&t, &all).groups[0].files.len(), 6);

    // 用户点名的文件夹：只看它们下面，而且不受排除规则限制
    let id = |p: &str| t.lookup(p).unwrap();
    let under = Options { under: vec![id("web/node_modules"), id("Library")], ..opts(MIB) };
    assert_eq!(names(&base, &find_in(&t, &under).groups[0]), ["Library/Application Support/X/a.bin", "web/node_modules/pkg/a.bin"]);
    let inner = Options { under: vec![id("web")], ..opts(MIB) };
    assert!(find_in(&t, &inner).groups.is_empty(), "点名的文件夹里面仍然按名单排除");
    let bogus = Options { under: vec![9_999_999], ..opts(MIB) };
    assert_eq!(find_in(&t, &bogus).counts.candidates, 0, "不认识的 id 不能变成整棵树");
}

/// 云端占位和云盘里的文件从不进候选（没有真的占位文件可造，用假树的标志）。
#[test]
fn dataless_and_cloud_never_candidates() {
    let f = |p: &str, flags: u16| FakeItem::file(p, 5 * MIB as u64).with_flags(flags);
    let items = [
        f("Documents/a.bin", 0),
        f("Documents/b.bin", F_DATALESS),
        f("Documents/c.bin", F_CLOUD),
        f("Documents/d.bin", F_CLOUD | F_DATALESS),
        f("Documents/e.bin", F_LOSSY_NAME),
        f("Documents/f.bin", F_IN_TRASH),
        f("Documents/g.bin", F_MANAGED_LIBRARY),
        f("Documents/h.bin", F_REMOVED),
    ];
    let t = Index::from_fake(Path::new("/nonexistent-r3"), Path::new("/nonexistent-r3"), &items);
    let r = find_in(&t, &opts(MIB));
    assert_eq!(r.counts.candidates, 1);
    assert_eq!((r.counts.skipped_dataless, r.counts.skipped_cloud, r.counts.skipped_lossy), (2, 1, 1));
    assert!(r.groups.is_empty());
}

/// 整个是空洞的稀疏文件不占空间，也不读。
#[test]
fn hollow_and_unreadable_skipped() {
    let base = sandbox("r3_hollow");
    let _c = Cleanup(base.clone());
    for n in ["a.img", "b.img"] {
        write_seeded(&base.join(n), 4 * MIB, 1);
    }
    for n in ["locked1.bin", "locked2.bin", "open.bin"] {
        write_seeded(&base.join(n), 2 * MIB, 2);
    }
    let t = tree(&base, MIB as u64);
    for n in ["a.img", "b.img"] {
        let f = OpenOptions::new().write(true).truncate(true).open(base.join(n)).unwrap();
        f.set_len(4 * MIB as u64).unwrap();
        f.sync_all().unwrap();
        assert_eq!(alloc(&base.join(n)), 0);
    }
    for n in ["locked1.bin", "locked2.bin"] {
        fs::set_permissions(base.join(n), fs::Permissions::from_mode(0)).unwrap();
    }
    let r = find_in(&t, &opts(MIB));
    assert!(r.groups.is_empty());
    assert_eq!((r.skipped_hollow, r.unreadable), (2, 2));
}

// ---------------------------------------------------------------------------------
// 包：整个当一项
// ---------------------------------------------------------------------------------

/// 一个像样的包：大小文件、可执行文件、空文件、空文件夹、符号链接、里面再套一个包。
fn bundle(at: &Path, seed: u8) {
    write_seeded(&at.join("Contents/Info.plist"), 700, seed);
    write_seeded(&at.join("Contents/MacOS/tool"), 300 * KIB, seed);
    fs::set_permissions(at.join("Contents/MacOS/tool"), fs::Permissions::from_mode(0o755)).unwrap();
    write_seeded(&at.join("Contents/Resources/声音.caf"), MIB + 4321, seed);
    fs::write(at.join("Contents/Resources/empty"), b"").unwrap();
    fs::create_dir_all(at.join("Contents/PlugIns")).unwrap();
    std::os::unix::fs::symlink("Resources/声音.caf", at.join("Contents/link")).unwrap();
    write_seeded(&at.join("Contents/Helpers/Inner.app/Contents/x"), 90 * KIB, seed);
}

fn packs(min: usize) -> Options {
    Options { include_packages: true, ..opts(min) }
}

#[test]
fn packages_are_single_items() {
    let base = sandbox("r3_packs");
    let _c = Cleanup(base.clone());
    bundle(&base.join("Music/歌.band"), 1);
    bundle(&base.join("Downloads/歌 copy.band"), 1);
    bundle(&base.join("Projects/改了内容.band"), 1);
    poke(&base.join("Projects/改了内容.band/Contents/Info.plist"), 300); // 只差小文件里的一个字节
    bundle(&base.join("Projects/多一个.band"), 1);
    fs::write(base.join("Projects/多一个.band/extra"), b"").unwrap();
    bundle(&base.join("Projects/少执行位.band"), 1);
    fs::set_permissions(base.join("Projects/少执行位.band/Contents/MacOS/tool"), fs::Permissions::from_mode(0o644)).unwrap();
    bundle(&base.join("Projects/链接不同.band"), 1);
    fs::remove_file(base.join("Projects/链接不同.band/Contents/link")).unwrap();
    std::os::unix::fs::symlink("Resources/声音.CAF", base.join("Projects/链接不同.band/Contents/link")).unwrap();
    bundle(&base.join("Projects/名字不同.band"), 1);
    fs::rename(base.join("Projects/名字不同.band/Contents/Resources/empty"), base.join("Projects/名字不同.band/Contents/Resources/Empty2")).unwrap();
    // 不该看的地方
    bundle(&base.join("web/node_modules/歌.band"), 1);
    bundle(&base.join(".Trash/歌.band"), 1);
    bundle(&base.join("Pictures/图库.photoslibrary"), 1);
    bundle(&base.join("Pictures/图库 2.photoslibrary"), 1);
    // 包外面有一个和包里一模一样的文件：包里的不拆开列
    copy(&base.join("Music/歌.band/Contents/Resources/声音.caf"), &base.join("Documents/声音.caf"));

    let t = tree(&base, 4096);
    assert!(find_in(&t, &opts(MIB)).groups.is_empty(), "默认不看包");
    let hidden = Options { include_hidden: true, ..packs(MIB) };
    assert_eq!(find_in(&t, &hidden).counts.packages, 7, "废纸篓里的从不看");
    for threads in [1, 8] {
        let events = Mutex::new(Vec::new());
        let o = Options { threads, ..packs(MIB) };
        let r = dupes::find(&dupes::collect(&t, &o), &o, &AtomicBool::new(false), &|v| events.lock().unwrap().push(v));
        assert_eq!(r.groups.len(), 1, "{:?}", r.groups);
        let g = &r.groups[0];
        assert_eq!(names(&base, g), ["Downloads/歌 copy.band", "Music/歌.band"]);
        assert!(g.package && !g.clone_only);
        assert_eq!(rel(&base, &keeper(g).path), "Music/歌.band");
        assert_eq!(g.len, (700 + 300 * KIB + MIB + 4321 + 90 * KIB) as u64);
        assert_eq!((r.counts.packages, r.counts.candidates), (7, 1));
        let copy_ = &g.files[1];
        assert_eq!((g.reclaimable, copy_.private_bytes), (copy_.bytes, copy_.bytes));
        assert_eq!(copy_.bytes, du_k(&base.join("Downloads/歌 copy.band")) * 1024);
        for f in &g.files {
            let md = fs::metadata(&f.path).unwrap();
            assert_eq!((f.dev, f.ino, f.mtime, f.links), (md.dev(), md.ino(), md.mtime(), 1));
            assert_eq!(index_lookup(&t, &base, &f.path), Some(f.id));
        }
        // 清单不同的在读内容之前就分开了：只读了三个包，每个 4 个非空文件
        assert_eq!((r.likely_groups, r.likely_files, r.hashed_files), (1, 3, 12));
        assert_eq!(r.hashed_bytes, 3 * g.len);
        assert_eq!(r.changed_during_scan + r.unreadable + r.missing, 0);
        let ev = events.into_inner().unwrap();
        let likely = &ev.iter().find(|e| e["type"] == "dupe_likely").unwrap()["groups"][0];
        assert_eq!((likely["package"].as_bool(), likely["count"].as_u64(), likely["len"].as_u64()), (Some(true), Some(3), Some(g.len)));
        assert_eq!(g.likely.as_deref(), likely["likely"].as_str());
        let last = ev.iter().rfind(|e| e["type"] == "dupe_progress").unwrap();
        assert_eq!((&last["done_bytes"], &last["done_files"]), (&last["total_bytes"], &last["total_files"]));
        assert_eq!(last["done_files"], 12);
    }
}

fn index_lookup(t: &Index, base: &Path, p: &str) -> Option<u32> {
    t.lookup(&rel(base, p))
}

/// 访达里「复制」出来的包是整个克隆：不用读内容，也省不了空间。
#[test]
fn cloned_packages_flagged() {
    let base = sandbox("r3_pack_clone");
    let _c = Cleanup(base.clone());
    let a = base.join("Music/a.logicx");
    bundle(&a, 1);
    if !clone(&a, &base.join("Music/a copy.logicx")) {
        return;
    }
    let r = find_in(&tree(&base, 4096), &packs(MIB));
    let g = &r.groups[0];
    assert!(g.package && g.clone_only && g.files[1].clone);
    assert_eq!((r.groups.len(), g.reclaimable, r.hashed_bytes), (1, 0, 0));
    assert_eq!(rel(&base, &keeper(g).path), "Music/a.logicx");

    // 再来一份真的副本和它的克隆：两家各读一次；副本那家全移走才腾得出来
    bundle(&base.join("Downloads/a.logicx"), 1);
    assert!(clone(&base.join("Downloads/a.logicx"), &base.join("Desktop/a.logicx")));
    let r = find_in(&tree(&base, 4096), &packs(MIB));
    assert_eq!((r.groups.len(), r.groups[0].files.len()), (1, 4));
    let g = &r.groups[0];
    assert_eq!(r.hashed_bytes, 2 * g.len);
    let kept: Vec<bool> = g.files.iter().map(|f| f.family == 0).collect();
    assert_eq!(kept, [true, true, false, false]);
    assert!(!g.files[2].clone && !g.files[3].clone && !g.clone_only);
    // 和确认表单的测量逐种选法对照
    for mask in 0u32..1 << 4 {
        let pick: Vec<usize> = (0..4).filter(|i| mask >> i & 1 == 1).collect();
        let paths: Vec<PathBuf> = pick.iter().map(|&i| PathBuf::from(&g.files[i].path)).collect();
        let o = walk::MeasureOptions { reclaim: true, ..Default::default() };
        let m = walk::measure_with(&paths, &o, &AtomicBool::new(false), &|_, _| {}, None).reclaim.unwrap();
        assert_eq!(g.freed_by(&pick), m.freed_at_least, "选中 {pick:?}");
    }
    assert_eq!(g.reclaimable, g.freed_by(&[2, 3]));
    assert!(g.reclaimable > MIB as u64);

    // 大部分独立、只共用一个小文件的，不能说成「移走省不了空间」
    let b = base.join("Projects/partly.logicx");
    bundle(&b, 1);
    fs::remove_file(b.join("Contents/Info.plist")).unwrap();
    assert!(clone(&a.join("Contents/Info.plist"), &b.join("Contents/Info.plist")));
    let r = find_in(&tree(&base, 4096), &packs(MIB));
    let f = r.groups[0].files.iter().find(|f| f.path.ends_with("partly.logicx")).unwrap();
    assert!(f.family == 0 && !f.clone && f.private_bytes > MIB as u64);
}

/// 算到一半包里多出一个文件、改了一个文件，或者有读不了的：整个包不算。
#[test]
fn packages_changed_or_unreadable_dropped() {
    let base = sandbox("r3_pack_change");
    let _c = Cleanup(base.clone());
    for n in ["a", "b", "c", "d"] {
        bundle(&base.join(format!("{n}.band")), 1);
    }
    let t = tree(&base, 4096);
    fs::set_permissions(base.join("d.band/Contents/Info.plist"), fs::Permissions::from_mode(0)).unwrap();
    let once = AtomicBool::new(false);
    let r = {
        let root = base.clone();
        let _h = hook(move |p, _| {
            if p.starts_with(&root) && !once.swap(true, Relaxed) {
                fs::write(root.join("b.band/Contents/PlugIns/new"), b"").unwrap();
            }
        });
        dupes::find(&dupes::collect(&t, &packs(MIB)), &Options { threads: 1, ..packs(MIB) }, &AtomicBool::new(false), &|_| {})
    };
    assert_eq!(names(&base, &r.groups[0]), ["a.band", "c.band"]);
    assert_eq!((r.changed_during_scan, r.unreadable), (1, 1));

    // 文件数没变，只是一个早就读过的小文件被改了：靠最后那遍复查
    let base2 = sandbox("r3_pack_change2");
    let _c2 = Cleanup(base2.clone());
    for n in ["a", "b", "c"] {
        bundle(&base2.join(format!("{n}.band")), 1);
    }
    let t2 = tree(&base2, 4096);
    let r = {
        let root = base2.clone();
        let _h = hook(move |p, _| {
            if p == root.join("a.band/Contents/Resources/声音.caf") {
                poke(&root.join("c.band/Contents/Info.plist"), 9);
            }
        });
        dupes::find(&dupes::collect(&t2, &packs(MIB)), &Options { threads: 1, ..packs(MIB) }, &AtomicBool::new(false), &|_| {})
    };
    assert_eq!(names(&base2, &r.groups[0]), ["a.band", "b.band"]);
    assert_eq!(r.changed_during_scan, 1);

    // 扫描之后、比对之前就变了的，在列清单时剔掉
    poke(&base.join("a.band/Contents/MacOS/tool"), 5);
    fs::remove_file(base.join("c.band/Contents/Resources/empty")).unwrap();
    let r = find_in(&t, &packs(MIB));
    assert!(r.groups.is_empty());
    assert_eq!(r.changed_during_scan, 2, "b 和 c 的文件数都和扫描时对不上");
}

#[test]
fn packages_cancel() {
    let base = sandbox("r3_pack_cancel");
    let _c = Cleanup(base.clone());
    bundle(&base.join("a.band"), 1);
    bundle(&base.join("b.band"), 1);
    let t = tree(&base, 4096);
    let o = Options { threads: 1, ..packs(MIB) };
    let plan = dupes::collect(&t, &o);
    let cancel = Arc::new(AtomicBool::new(false));
    let r = {
        let (c, root) = (cancel.clone(), base.clone());
        let _h = hook(move |p, _| {
            if p.starts_with(&root) {
                c.store(true, Relaxed);
            }
        });
        dupes::find(&plan, &o, &cancel, &|_| {})
    };
    assert!(r.cancelled && r.groups.is_empty() && r.hashed_files <= 1);
}

// ---------------------------------------------------------------------------------
// 保留规则
// ---------------------------------------------------------------------------------

#[test]
fn keeper_rules_deterministic() {
    // 每一行从最该留的到最不该留的；前后两个只差一条规则。
    let orders: &[&[&str]] = &[
        &["Documents/deep/er/still/a.bin", "Projects/a.bin", "Downloads/a.bin"],
        &["Projects/deep/er/a.bin", "Desktop/a.bin"],
        &["Projects/x/y/a.bin", "Projects/a copy.bin"],
        &["Projects/x/y/a.bin", "Projects/a 2.bin", "Projects/tmp/a.bin"],
        &["Movies/a.bin", "Movies/a副本.bin", "Movies/a 副本 2.bin"],
        &["Projects/z.bin", "Projects/b/a.bin"],
    ];
    for (i, want) in orders.iter().enumerate() {
        let base = sandbox(&format!("r3_keep{i}"));
        let _c = Cleanup(base.clone());
        for (k, p) in want.iter().rev().enumerate() {
            write_seeded(&base.join(p), 100 * KIB, 7);
            set_mtime(&base.join(p), 1_700_000_000 + k as i64); // 越不该留的越旧，免得靠时间蒙对
        }
        for threads in [1, 8] {
            let r = find_in(&tree(&base, 4096), &Options { threads, ..opts(4096) });
            let got: Vec<String> = r.groups[0].files.iter().map(|f| rel(&base, &f.path)).collect();
            if i == 4 {
                assert_eq!(got[0], want[0]); // 两个副本之间按路径排，不在规则里
            } else {
                assert_eq!(&got, want);
            }
            keeper(&r.groups[0]);
        }
    }
    // 其余都一样时：修改时间早的优先；时间也一样，创建时间早的优先
    let base = sandbox("r3_keep_time");
    let _c = Cleanup(base.clone());
    for (n, t) in [("a.bin", 1_700_000_300), ("b.bin", 1_700_000_100), ("c.bin", 1_700_000_200)] {
        write_seeded(&base.join(n), 100 * KIB, 7);
        set_mtime(&base.join(n), t);
    }
    let r = scan(&base, 4096);
    assert_eq!(r.groups[0].files.iter().map(|f| rel(&base, &f.path)).collect::<Vec<_>>(), ["b.bin", "c.bin", "a.bin"]);
}

// ---------------------------------------------------------------------------------
// 读文件的规矩、复查
// ---------------------------------------------------------------------------------

/// 算哈希不改访问时间。这台机器的数据卷本来就是 noatime，所以另外在哈希线程上直接核对策略。
#[test]
fn atime_unchanged_after_hash() {
    let base = sandbox("r3_atime");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a.bin"), 2 * MIB, 1);
    copy(&base.join("a.bin"), &base.join("b.bin"));
    let old = |p: &Path| {
        let tv = [libc::timeval { tv_sec: 1_600_000_000, tv_usec: 0 }, libc::timeval { tv_sec: 1_700_000_000, tv_usec: 0 }];
        assert_eq!(unsafe { libc::lutimes(cstr(p).as_ptr(), tv.as_ptr()) }, 0);
    };
    old(&base.join("a.bin"));
    old(&base.join("b.bin"));
    let bad = Arc::new(AtomicI32::new(0));
    let seen = Arc::new(AtomicUsize::new(0));
    let r = {
        let (bad, seen, root) = (bad.clone(), seen.clone(), base.clone());
        let _h = hook(move |p, _| {
            if p.starts_with(&root) {
                seen.fetch_add(1, Relaxed);
                for (kind, want) in [
                    (sys::IOPOL_TYPE_VFS_ATIME_UPDATES, sys::IOPOL_ATIME_UPDATES_OFF),
                    (sys::IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, sys::IOPOL_MATERIALIZE_DATALESS_FILES_OFF),
                    (sys::IOPOL_TYPE_DISK, sys::IOPOL_UTILITY),
                ] {
                    if unsafe { sys::getiopolicy_np(kind, sys::IOPOL_SCOPE_THREAD) } != want {
                        bad.fetch_add(1, Relaxed);
                    }
                }
            }
        });
        scan(&base, MIB)
    };
    assert_eq!(r.groups.len(), 1);
    assert_eq!((seen.load(Relaxed), bad.load(Relaxed)), (4, 0));
    for n in ["a.bin", "b.bin"] {
        assert_eq!(fs::metadata(base.join(n)).unwrap().atime(), 1_600_000_000);
    }
}

#[test]
fn changed_during_hash_dropped() {
    let base = sandbox("r3_change");
    let _c = Cleanup(base.clone());
    for n in ["a.bin", "b.bin", "c.bin"] {
        write_seeded(&base.join(n), 3 * MIB, 1);
    }
    let once = AtomicBool::new(false);
    let target = base.join("b.bin");
    let r = {
        let target = target.clone();
        let _h = hook(move |p, at| {
            // 读完 b 的第一块之后改它的第一块：读到的是旧内容，算出来的指纹和别人一样
            if p == target && at == 0 && !once.swap(true, Relaxed) {
                poke(p, 100_000);
            }
        });
        scan(&base, MIB)
    };
    assert_eq!(r.changed_during_scan, 1);
    assert_eq!(r.groups.len(), 1);
    assert_eq!(names(&base, &r.groups[0]), ["a.bin", "c.bin"]);
}

/// 比对途中文件不见了：不算进组，进度照样走到头。
#[test]
fn progress_completes_when_files_vanish() {
    let base = sandbox("r3_vanish");
    let _c = Cleanup(base.clone());
    let big = 2 * dupes::CHUNK as usize + MIB;
    write_seeded(&base.join("a.bin"), big, 1);
    for n in ["b.bin", "c.bin"] {
        copy(&base.join("a.bin"), &base.join(n));
    }
    let events = Mutex::new(Vec::new());
    let (t, o) = (tree(&base, MIB as u64), Options { threads: 1, ..opts(MIB) });
    let r = {
        let root = base.clone();
        let _h = hook(move |p, _| {
            if p.starts_with(&root) {
                let _ = fs::remove_file(root.join("c.bin"));
            }
        });
        dupes::find(&dupes::collect(&t, &o), &o, &AtomicBool::new(false), &|v| events.lock().unwrap().push(v))
    };
    assert_eq!((r.groups.len(), r.groups[0].files.len(), r.missing), (1, 2, 1));
    assert_eq!(r.hashed_bytes, 2 * big as u64);
    let ev = events.into_inner().unwrap();
    let last = ev.iter().rfind(|e| e["type"] == "dupe_progress").unwrap();
    assert_eq!((last["done_bytes"].as_u64(), last["total_bytes"].as_u64()), (Some(3 * big as u64), Some(3 * big as u64)));
    assert_eq!((last["done_files"].as_u64(), last["total_files"].as_u64()), (Some(3), Some(3)));
}

#[test]
fn files_changed_since_tree_scan() {
    let base = sandbox("r3_since");
    let _c = Cleanup(base.clone());
    for n in ["a", "b", "gone", "replaced", "longer", "linked"] {
        write_seeded(&base.join(n), 2 * MIB, 1);
    }
    let t = tree(&base, MIB as u64);
    fs::remove_file(base.join("gone")).unwrap();
    write_seeded(&base.join("tmp"), 2 * MIB, 1);
    fs::rename(base.join("tmp"), base.join("replaced")).unwrap();
    OpenOptions::new().append(true).open(base.join("longer")).unwrap().write_all(b"x").unwrap();
    fs::remove_file(base.join("linked")).unwrap();
    std::os::unix::fs::symlink(base.join("a"), base.join("linked")).unwrap();
    let r = find_in(&t, &opts(MIB));
    assert_eq!(names(&base, &r.groups[0]), ["a", "b"]);
    assert_eq!((r.missing, r.changed_during_scan), (1, 3));
}

// ---------------------------------------------------------------------------------
// 取消、事件、C 接口
// ---------------------------------------------------------------------------------

type Cb = Option<extern "C" fn(*mut c_void, *const c_char)>;

extern "C" {
    fn gleam_dupes(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_index_build(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_index_query(json: *const c_char) -> *mut c_char;
}

fn take(raw: *mut c_char) -> Value {
    assert!(!raw.is_null());
    let s = unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned();
    gleam_core::gleam_string_free(raw);
    serde_json::from_str(&s).unwrap_or_else(|e| panic!("不是 JSON：{e}：{s}"))
}

#[derive(Default)]
struct Ctx {
    inside: AtomicI32,
    overlap: AtomicBool,
    events: Mutex<Vec<Value>>,
}

extern "C" fn on_event(ctx: *mut c_void, json: *const c_char) {
    let c = unsafe { &*(ctx as *const Ctx) };
    if c.inside.fetch_add(1, SeqCst) != 0 {
        c.overlap.store(true, SeqCst);
    }
    let v = serde_json::from_str(&unsafe { CStr::from_ptr(json) }.to_string_lossy()).expect("事件是 JSON");
    c.events.lock().unwrap().push(v);
    c.inside.fetch_sub(1, SeqCst);
}

fn call(req: Value) -> (Value, Vec<Value>) {
    let ctx = Ctx::default();
    let c = CString::new(req.to_string()).unwrap();
    let out = take(unsafe { gleam_dupes(c.as_ptr(), Some(on_event), &ctx as *const Ctx as *mut c_void) });
    assert!(!ctx.overlap.load(SeqCst), "回调不能并发进入");
    (out, ctx.events.into_inner().unwrap())
}

fn built(root: &Path, keep: usize) -> u64 {
    let c = CString::new(json!({"root": root, "home": root, "mode": "folder", "keep_file_min": keep}).to_string()).unwrap();
    take(unsafe { gleam_index_build(c.as_ptr(), None, std::ptr::null_mut()) })["handle"].as_u64().expect("handle")
}

fn query(v: Value) -> Value {
    let c = CString::new(v.to_string()).unwrap();
    take(unsafe { gleam_index_query(c.as_ptr()) })
}

#[test]
fn ffi_events_and_result() {
    let _g = guard(&REG);
    let base = sandbox("r3_ffi");
    let _c = Cleanup(base.clone());
    for i in 0..12u8 {
        for d in ["Documents", "Downloads", "Projects/x"] {
            write_seeded(&base.join(d).join(format!("file{i}.bin")), MIB + i as usize * 70_000, i);
        }
    }
    let h = built(&base, MIB);
    let (out, ev) = call(json!({"handle": h, "job": gleam_job_begin(), "min_bytes": MIB, "include_library": false,
        "exclude_dir_names": ["node_modules", ".git"]}));
    let groups = out["groups"].as_array().unwrap();
    assert_eq!((groups.len(), out["total_groups"].as_u64(), out["cancelled"].as_bool()), (12, Some(12), Some(false)));
    assert_eq!(out["candidates"], 36);
    // 每组一个事件，内容和最后的结果一样；能省得多的先算
    let sent: Vec<&Value> = ev.iter().filter(|e| e["type"] == "dupe_group").map(|e| &e["group"]).collect();
    assert_eq!(sent.len(), 12);
    for g in groups {
        assert!(sent.contains(&g));
        assert_eq!(g["files"][0]["keep"], true);
        assert!(g["files"][0]["path"].as_str().unwrap().contains("/Documents/"));
    }
    let likely = ev.iter().find(|e| e["type"] == "dupe_likely").unwrap();
    assert_eq!((likely["total_groups"].as_u64(), likely["total_files"].as_u64()), (Some(12), Some(36)));
    let keys: BTreeSet<&str> = likely["groups"].as_array().unwrap().iter().map(|g| g["likely"].as_str().unwrap()).collect();
    assert!(sent.iter().all(|g| keys.contains(g["likely"].as_str().unwrap())), "核对完的组能对上之前的候选");
    // 进度：阶段只往前走，同一阶段里只增不减，最后走到头
    let rank = |e: &Value| ["size", "head", "full"].iter().position(|s| e["stage"] == *s).unwrap();
    let prog: Vec<&Value> = ev.iter().filter(|e| e["type"] == "dupe_progress").collect();
    for w in prog.windows(2) {
        assert!(rank(w[0]) <= rank(w[1]));
        if rank(w[0]) == rank(w[1]) {
            assert!(w[0]["done_bytes"].as_u64() <= w[1]["done_bytes"].as_u64());
            assert_eq!(w[0]["total_bytes"], w[1]["total_bytes"]);
        }
    }
    let last = prog.last().unwrap();
    assert_eq!((rank(last), &last["done_bytes"], &last["done_files"]), (2, &last["total_bytes"], &last["total_files"]));
    assert_eq!(last["groups"], 12);
    assert_eq!(last["reclaimable"], out["reclaimable"]);

    // 截断：只给最值得看的几组，总数照实报
    let (few, ev) = call(json!({"handle": h, "min_bytes": MIB, "max_groups": 5}));
    assert_eq!((few["groups"].as_array().unwrap().len(), few["total_groups"].as_u64(), few["limited"].as_bool()), (5, Some(12), Some(true)));
    assert_eq!(few["reclaimable"], out["reclaimable"]);
    assert!(ev.iter().filter(|e| e["type"] == "dupe_group").count() <= 5);
    // 只看一个文件夹
    let docs = index::with(h, |t| t.lookup("Documents").unwrap()).unwrap();
    assert_eq!(call(json!({"handle": h, "min_bytes": MIB, "under": docs})).0["groups"].as_array().unwrap().len(), 0);
    let proj = index::with(h, |t| t.lookup("Projects").unwrap()).unwrap();
    assert_eq!(call(json!({"handle": h, "min_bytes": MIB, "under": [docs, proj]})).0["groups"][0]["files"].as_array().unwrap().len(), 2);
    index::free(h);

    for (req, msg) in [(json!({"handle": h}), "句柄不存在"), (json!({}), "缺少 handle")] {
        assert!(call(req).0["error"].as_str().unwrap().contains(msg));
    }
    let bad = CString::new("{oops").unwrap();
    assert!(take(unsafe { gleam_dupes(bad.as_ptr(), None, std::ptr::null_mut()) })["error"].is_string());
}

#[test]
fn job_precancel() {
    let _g = guard(&REG);
    let base = sandbox("r3_precancel");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a.bin"), 2 * MIB, 1);
    copy(&base.join("a.bin"), &base.join("b.bin"));
    let h = built(&base, MIB);
    let job = gleam_job_begin();
    gleam_job_cancel(job);
    let (out, ev) = call(json!({"handle": h, "job": job}));
    assert_eq!((out["cancelled"].as_bool(), out["groups"].as_array().unwrap().len()), (Some(true), 0));
    assert_eq!((out["edge_bytes"].as_u64(), out["hashed_bytes"].as_u64()), (Some(0), Some(0)));
    assert!(ev.iter().all(|e| e["type"] == "dupe_progress"));
    // gleam_cancel()（智能清理的停止）停不到这里
    gleam_core::gleam_cancel();
    assert_eq!(call(json!({"handle": h, "job": gleam_job_begin()})).0["groups"].as_array().unwrap().len(), 1);
    index::free(h);
}

#[test]
fn cancel_mid_hash() {
    let _g = guard(&REG);
    let base = sandbox("r3_cancel");
    let _c = Cleanup(base.clone());
    // 先核对完的一组大的，和一组读到一半就停的
    for n in ["big1.bin", "big2.bin"] {
        write_seeded(&base.join(n), 24 * MIB, 1);
    }
    for n in ["a.bin", "b.bin"] {
        write_seeded(&base.join(n), 20 * MIB, 2);
    }
    let h = built(&base, MIB);
    let job = gleam_job_begin();
    let at = Arc::new(Mutex::new(None::<Instant>));
    let out = {
        let (at, root) = (at.clone(), base.clone());
        let _h = hook(move |p, off| {
            if p.starts_with(&root) && off == 21 * MIB as u64 && p.ends_with("big1.bin") {
                at.lock().unwrap().get_or_insert_with(Instant::now);
                gleam_job_cancel(job);
            }
        });
        // 单线程：按顺序读，停下的位置是确定的
        call(json!({"handle": h, "job": job, "threads": 1})).0
    };
    let took = at.lock().unwrap().expect("钩子没触发").elapsed();
    assert_eq!(out["cancelled"], true);
    assert_eq!(out["groups"].as_array().unwrap().len(), 0);
    assert_eq!(out["hashed_bytes"], 22 * MIB as u64, "停在下一块之前");
    check_speed("取消到返回", took, 200);

    // 第二组读到一半停下：第一组已经核对完，照样返回
    let job = gleam_job_begin();
    let root = base.clone();
    let _h = hook(move |p, off| {
        if p.starts_with(&root) && off == 5 * MIB as u64 && p.ends_with("a.bin") {
            gleam_job_cancel(job);
        }
    });
    let out = call(json!({"handle": h, "job": job, "threads": 1})).0;
    assert_eq!(out["cancelled"], true);
    let g = out["groups"].as_array().unwrap();
    assert_eq!((g.len(), g[0]["len"].as_u64()), (1, Some(24 * MIB as u64)));
    index::free(h);
}

/// 算哈希时不占着空间树：界面这时把别的东西移走（relocate 要写锁）不用等。
#[test]
fn index_not_locked_while_hashing() {
    let _g = guard(&REG);
    let base = sandbox("r3_lock");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a.bin"), 2 * MIB, 1);
    copy(&base.join("a.bin"), &base.join("b.bin"));
    write_seeded(&base.join("other.bin"), 3 * MIB, 2);
    let h = built(&base, MIB);
    let removed = Arc::new(AtomicU64::new(0));
    let _h = {
        let (removed, root) = (removed.clone(), base.clone());
        hook(move |p, _| {
            if p.starts_with(&root) && removed.load(SeqCst) == 0 {
                removed.store({
                    let before = index::with(h, |t| t.bytes(0)).unwrap();
                    before - query(json!({"handle": h, "q": "relocate", "items": [{"from": root.join("other.bin")}]}))["root_bytes"].as_u64().unwrap()
                }, SeqCst);
            }
        })
    };
    let out = call(json!({"handle": h, "threads": 1})).0;
    assert_eq!(out["groups"].as_array().unwrap().len(), 1);
    assert_eq!(removed.load(SeqCst), 3 * MIB as u64);
    // 移走的副本不再出现在下一次结果里
    query(json!({"handle": h, "q": "relocate", "items": [{"from": base.join("b.bin")}]}));
    assert_eq!(call(json!({"handle": h})).0["groups"].as_array().unwrap().len(), 0);
    index::free(h);
}

// ---------------------------------------------------------------------------------
// 给 Swift 的假数据
// ---------------------------------------------------------------------------------

/// 四组：普通副本（带一个克隆）、互为克隆的一家配独立的一份、只有克隆、两个一样的包。外加一对头尾相同、中间不同的。
fn demo(name: &str) -> PathBuf {
    let base = sandbox(name);
    let movie = base.join("Movies/讲座录像.mp4");
    write_seeded(&movie, 6 * MIB, 1);
    copy(&movie, &base.join("Downloads/讲座录像.mp4"));
    copy(&movie, &base.join("Desktop/讲座录像 (1).mp4"));
    assert!(clone(&movie, &base.join("Movies/讲座录像副本.mp4")));
    let zip = base.join("Documents/素材.zip");
    write_seeded(&zip, 4 * MIB, 2);
    copy(&zip, &base.join("Downloads/素材.zip"));
    assert!(clone(&base.join("Downloads/素材.zip"), &base.join("Downloads/素材 2.zip")));
    write_seeded(&base.join("Pictures/全家福.tif"), 3 * MIB, 3);
    assert!(clone(&base.join("Pictures/全家福.tif"), &base.join("Pictures/全家福 copy.tif")));
    write_seeded(&base.join("Projects/disk-a.img"), 2 * MIB, 4);
    copy(&base.join("Projects/disk-a.img"), &base.join("Projects/disk-b.img"));
    poke(&base.join("Projects/disk-b.img"), MIB as u64);
    bundle(&base.join("Music/片头曲.band"), 5);
    bundle(&base.join("Downloads/片头曲.band"), 5);
    base
}

fn demo_events(name: &str) -> (PathBuf, Value, Vec<Value>) {
    let base = demo(name);
    let h = built(&base, MIB);
    let (out, ev) = call(json!({"handle": h, "job": gleam_job_begin(), "min_bytes": MIB, "threads": 1, "include_packages": true}));
    index::free(h);
    assert_eq!(out["groups"].as_array().map(Vec::len), Some(4), "{out}");
    (base, out, ev)
}

const FIXTURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/dupes.json");

/// 重新生成：`cargo test --test dupes -- --ignored write_fixtures`。路径换成 /Users/demo，编号和时间换成固定值。
#[test]
#[ignore]
fn write_fixtures() {
    let _g = guard(&REG);
    let (base, out, ev) = demo_events("r3_fixture");
    let _c = Cleanup(base.clone());
    let mut inos: BTreeMap<u64, u64> = BTreeMap::new();
    fn scrub(v: &mut Value, inos: &mut BTreeMap<u64, u64>) {
        match v {
            Value::Object(m) => {
                for (k, x) in m.iter_mut() {
                    match k.as_str() {
                        "dev" => *x = json!(16_777_234u64),
                        "ino" => {
                            let n = inos.len() as u64;
                            *x = json!(4_200_001 + *inos.entry(x.as_u64().unwrap()).or_insert(n));
                        }
                        "mtime" => *x = json!(1_790_000_000u64),
                        "elapsed_ms" | "head_ms" | "full_ms" | "collect_ms" => *x = json!(12),
                        _ => scrub(x, inos),
                    }
                }
            }
            Value::Array(a) => a.iter_mut().for_each(|x| scrub(x, inos)),
            _ => {}
        }
    }
    // 每个阶段的进度留第一条和最后一条
    let mut keep: Vec<Value> = Vec::new();
    for (i, e) in ev.iter().enumerate() {
        let same = |o: Option<&Value>| o.is_some_and(|o| o["type"] == e["type"] && o["stage"] == e["stage"]);
        let rest: Vec<&Value> = ev[i + 1..].iter().filter(|o| o["type"] == "dupe_progress").collect();
        if e["type"] != "dupe_progress" || !same(keep.iter().rfind(|o| o["type"] == "dupe_progress")) || !same(rest.first().copied()) {
            keep.push(e.clone());
        }
    }
    let request = json!({"handle": 1, "job": 1_099_511_627_776u64, "min_bytes": MIB, "include_library": false, "include_packages": true, "exclude_dir_names": dupes::EXCLUDE_DIRS});
    let text = json!({"events": keep, "result": out}).to_string().replace(&*base.to_string_lossy(), "/Users/demo");
    let mut v: Value = serde_json::from_str(&text).unwrap();
    scrub(&mut v, &mut inos);
    v["request"] = request;
    fs::write(FIXTURE, serde_json::to_string_pretty(&v).unwrap() + "\n").unwrap();
}

/// 夹具的字段和真实输出一致，数字自洽。
#[test]
fn fixtures_match_contract() {
    let _g = guard(&REG);
    let (base, out, ev) = demo_events("r3_contract");
    let _c = Cleanup(base.clone());
    let fx: Value = serde_json::from_str(&fs::read_to_string(FIXTURE).expect("先跑 write_fixtures")).unwrap();
    assert!(!fx.to_string().contains("cargo-target") && !fx.to_string().contains("/private/"));
    let keys = |v: &Value| v.as_object().unwrap().keys().cloned().collect::<BTreeSet<_>>();
    assert_eq!(keys(&fx["result"]), keys(&out), "dupes.json 过期了：重新跑 write_fixtures");
    let shape = |v: &Value| {
        let mut s: Vec<Value> = Vec::new();
        for g in v["groups"].as_array().unwrap() {
            let files: Vec<Value> = g["files"]
                .as_array()
                .unwrap()
                .iter()
                .map(|f| json!([Path::new(f["path"].as_str().unwrap()).file_name().unwrap().to_string_lossy(), f["clone"], f["keep"], f["family"], f["private_bytes"], keys(f)]))
                .collect();
            s.push(json!([g["len"], g["reclaimable"], g["package"], g["clone_only"], g["family_bytes"], keys(g), files]));
        }
        s
    };
    assert_eq!(shape(&fx["result"]), shape(&out));
    for ty in ["dupe_progress", "dupe_likely", "dupe_group", "dupe_dissolved"] {
        let of = |v: &[Value]| v.iter().find(|e| e["type"] == ty).map(|e| e.as_object().unwrap().keys().filter(|k| *k != "path").cloned().collect::<BTreeSet<_>>());
        assert_eq!(of(fx["events"].as_array().unwrap()), of(&ev), "{ty}");
        assert!(of(&ev).is_some(), "{ty}");
    }
}

// ---------------------------------------------------------------------------------
// 吞吐
// ---------------------------------------------------------------------------------

/// `cargo test --release --test dupes -- --ignored --nocapture bench`。2 GB 逻辑数据，实际占盘约 1 GB。
#[test]
#[ignore]
fn bench_throughput() {
    let base = sandbox("r3_bench");
    let _c = Cleanup(base.clone());
    for g in 0..8u8 {
        let a = base.join(format!("a/{g}.bin"));
        write_seeded(&a, 64 * MIB, g);
        copy(&a, &base.join(format!("b/{g}.bin")));
    }
    let t = tree(&base, MIB as u64);
    let mut best = 0f64;
    for _ in 0..5 {
        let r = find_in(&t, &opts(MIB));
        assert_eq!(r.groups.len(), 8);
        best = best.max(r.hashed_bytes as f64 / 1e6 / r.full_ms.max(1) as f64);
    }
    println!("热缓存全文哈希 {best:.2} GB/s");
    assert!(best >= 1.0);
}

//! 移走、放回、清理、清倒之后，空间树要和重新扫一遍的结果一样（见 src/index/relocate.rs）。

mod fakefs;

use fakefs::*;
use gleam_core::index::build;
use gleam_core::index::node::*;
use gleam_core::index::slice::{slice, SliceParams, SLICE_ACTIONABLE};
use gleam_core::index::{self, FakeItem, Index};
use gleam_core::walk::{self, BuildOptions, Mode};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::Instant;

const MIB: usize = 1 << 20;

static REG: Mutex<()> = Mutex::new(());

fn reg() -> std::sync::MutexGuard<'static, ()> {
    REG.lock().unwrap_or_else(|e| e.into_inner())
}

fn tree(root: &Path, home: &Path) -> Index {
    let mut o = BuildOptions::new(root);
    o.home = home.to_path_buf();
    o.mode = Mode::Folder;
    build::finalize(walk::build(&o, &AtomicBool::new(false), &|_| {}).expect("build"), 0)
}

fn query(v: Value) -> Value {
    serde_json::from_str(&index::query::run(&serde_json::from_value(v).unwrap()).unwrap()).unwrap()
}

/// 现在在 `at` 的这一项，说成「从 from 到 to」。
fn moved(from: Option<&Path>, to: Option<&Path>, at: &Path) -> Value {
    let m = &walk::measure(&[at.to_path_buf()], &AtomicBool::new(false), &|_, _| {})[0];
    let st = fs::symlink_metadata(at).unwrap();
    json!({"from": from, "to": to, "ino": st.ino(), "bytes": m.bytes, "files": m.files, "dir": st.is_dir()})
}

fn relocate(h: u64, items: &[Value]) -> Value {
    query(json!({"handle": h, "q": "relocate", "items": items}))
}

/// 真的移走，再告诉树。
fn mv(h: u64, from: &Path, to: &Path) -> Value {
    fs::create_dir_all(to.parent().unwrap()).unwrap();
    fs::rename(from, to).unwrap();
    relocate(h, &[moved(Some(from), Some(to), to)])
}

/// 还在的文件夹和大文件：路径 → 大小。顺便核对每个文件夹都等于它的子项之和、子项从大到小。
fn shape(t: &Index) -> HashMap<PathBuf, u64> {
    let mut out = HashMap::new();
    for id in 0..t.node_count() as u32 {
        if t.flags(id) & F_REMOVED != 0 {
            continue;
        }
        let kids: Vec<u32> = t.children(id).iter().copied().filter(|&c| t.flags(c) & F_REMOVED == 0).collect();
        if matches!(t.kind(id), KIND_DIR | KIND_PACKAGE) && !kids.is_empty() {
            assert_eq!(t.bytes(id), kids.iter().map(|&c| t.bytes(c)).sum::<u64>(), "{:?}", t.path_of(id));
            assert_eq!(t.files(id), kids.iter().map(|&c| t.files(c)).sum::<u32>(), "{:?}", t.path_of(id));
        }
        assert!(kids.windows(2).all(|w| t.bytes(w[0]) >= t.bytes(w[1])));
        assert!(kids.iter().all(|&c| c > id && t.parent(c) == Some(id)));
        if t.kind(id) != KIND_SMALL {
            assert!(out.insert(t.path_of(id), t.bytes(id)).is_none(), "两个还在的节点是同一个路径 {:?}", t.path_of(id));
        }
    }
    out
}

/// 和重新扫一遍的树比。两边都有的路径大小要一样；新树上有的，这棵树上也要有。
fn same_as_fresh(h: u64, root: &Path, home: &Path, what: &str) {
    let fresh = tree(root, home);
    // 同一个 inode 有几个链接时，大小记在哪一个上可以不同，总数和废纸篓的数要一样
    let links = (0..fresh.node_count() as u32).any(|id| fresh.flags(id) & F_HARDLINK_DUP != 0);
    if links {
        index::with(h, |t| {
            shape(t);
            let trash = |t: &Index| t.lookup(".Trash").map_or(0, |id| t.bytes(id));
            assert_eq!((t.bytes(0), trash(t)), (fresh.bytes(0), trash(&fresh)), "{what}: 总数、废纸篓");
        })
        .unwrap();
        return;
    }
    index::with(h, |t| {
        let (a, b) = (shape(t), shape(&fresh));
        assert_eq!(t.bytes(0), fresh.bytes(0), "{what}: 总数");
        assert_eq!(t.files(0), fresh.files(0), "{what}: 文件数");
        for (p, bytes) in &b {
            assert_eq!(a.get(p), Some(bytes), "{what}: {p:?}");
        }
        for (p, bytes) in &a {
            assert!(b.contains_key(p) || *bytes < MIB as u64, "{what}: 多出来的 {p:?}");
        }
    })
    .unwrap();
}

struct Rng(u64);
impl Rng {
    fn next(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

/// 随便移、随便放回、随便清掉几十次，每一步之后都和重新扫一遍的一样。
#[test]
fn agrees_with_a_fresh_scan_after_every_step() {
    let _g = reg();
    let base = sandbox("f2_random");
    let _c = Cleanup(base.clone());
    for d in 0..5 {
        for f in 0..3 {
            write_seeded(&base.join(format!("d{d}/sub{f}/big.bin")), MIB + (d * 3 + f) * 40_960, (d * 7 + f) as u8);
            write_seeded(&base.join(format!("d{d}/sub{f}/little.txt")), 8192 * (f + 1), 3);
            write_seeded(&base.join(format!("d{d}/tiny{f}/a.txt")), 4096 * (d + 1), 5);
            write_seeded(&base.join(format!("d{d}/tiny{f}/b.txt")), 4096, 6);
        }
        write_seeded(&base.join(format!("d{d}/note.txt")), 12_288, 9);
    }
    fs::create_dir_all(base.join(".Trash")).unwrap();
    for seed in [3u64, 77, 4242, 5, 91, 1234] {
        if seed == 5 {
            // 后三轮：几个大文件在别的文件夹里还有硬链接
            for (a, b) in [("d0/sub0", "d1/sub1"), ("d2/sub1", "d2/sub2"), ("d3/sub0", "d4/tiny0"), ("d0/sub0", "d3/sub2")] {
                fs::hard_link(base.join(a).join("big.bin"), base.join(b).join("link.bin")).ok();
            }
        }
        let (h, _) = index::register(tree(&base, &base));
        let mut rng = Rng(seed);
        let mut trash: Vec<(PathBuf, PathBuf)> = Vec::new();
        for step in 0..45 {
            let what = format!("第 {seed} 轮第 {step} 步");
            match rng.next(10) {
                0..=5 => {
                    let (d, f) = (rng.next(5), rng.next(3));
                    let name = [format!("d{d}/sub{f}"), format!("d{d}/sub{f}/big.bin"), format!("d{d}/tiny{f}"), format!("d{d}/note.txt"), format!("d{d}/sub{f}/little.txt"), format!("d{d}/tiny{f}/a.txt")][rng.next(6)].clone();
                    let from = base.join(&name);
                    if !from.exists() {
                        continue;
                    }
                    let to = base.join(".Trash").join(format!("{} {step}", from.file_name().unwrap().to_str().unwrap()));
                    mv(h, &from, &to);
                    trash.push((from, to));
                    same_as_fresh(h, &base, &base, &format!("{what}：移走 {name}"));
                }
                6..=8 if !trash.is_empty() => {
                    let (from, to) = trash.remove(rng.next(trash.len()));
                    if from.exists() {
                        trash.push((from, to));
                        continue;
                    }
                    mv(h, &to, &from);
                    same_as_fresh(h, &base, &base, &format!("{what}：放回 {from:?}"));
                }
                _ if !trash.is_empty() && step > 30 => {
                    let (_, to) = trash.remove(rng.next(trash.len()));
                    let gone = moved(Some(&to), None, &to);
                    if to.is_dir() { fs::remove_dir_all(&to).unwrap() } else { fs::remove_file(&to).unwrap() }
                    relocate(h, &[gone]);
                    same_as_fresh(h, &base, &base, &format!("{what}：清掉 {to:?}"));
                }
                _ => {}
            }
        }
        for (from, to) in trash {
            if !from.exists() {
                mv(h, &to, &from);
            }
        }
        same_as_fresh(h, &base, &base, "全部放回");
        index::free(h);
    }
}

fn fake() -> Index {
    let mib = MIB as u64;
    let items = [
        FakeItem::file("Movies/trip.mov", 900 * mib).with_ino(11),
        FakeItem::file("Movies/short.mp4", 60 * mib).with_ino(12),
        FakeItem::small("Documents", 5 * mib, 40),
        FakeItem::dir(".Trash").with_flags(F_IN_TRASH | F_SMART_ROOT),
    ];
    Index::from_fake(Path::new("/Users/demo"), Path::new("/Users/demo"), &items)
}

fn at(from: Option<&str>, to: Option<&str>, ino: u64) -> Value {
    json!({"from": from.map(|p| format!("/Users/demo/{p}")), "to": to.map(|p| format!("/Users/demo/{p}")), "ino": ino})
}

/// 先移走一个文件，再移走它所在的文件夹；两种放回顺序都要原样还原，编号也不变。
#[test]
fn back_to_the_same_nodes_in_any_order() {
    let _g = reg();
    let (h, _) = index::register(fake());
    let before = index::with(h, |t| (t.lookup("Movies/trip.mov").unwrap(), t.lookup("Movies").unwrap(), t.bytes(0), shape(t))).unwrap();
    let r = relocate(h, &[at(Some("Movies/trip.mov"), Some(".Trash/trip.mov"), 11)]);
    assert_eq!(r["root_bytes"], before.2, "移进废纸篓，家目录没有变小");
    assert_eq!(r["trash_bytes"], 900 << 20);
    assert_eq!(r["generation"], 2);
    let r = relocate(h, &[at(Some("Movies"), Some(".Trash/Movies"), 0)]);
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(before.2), Some(960 << 20)));
    index::with(h, |t| {
        let s = slice(t, &SliceParams::default()).unwrap();
        let trash = s.rows.iter().position(|r| s.name(r) == b".Trash").unwrap() as u32;
        let inside: Vec<_> = s.rows.iter().filter(|r| r.parent == trash).map(|r| s.name(r)).collect();
        assert_eq!(inside, [b"trip.mov".as_slice(), b"Movies"], "从大到小，单独移走的不在文件夹里再算一遍");
        assert!(s.rows.iter().filter(|r| r.flags & F_IN_TRASH != 0).all(|r| r.flags & SLICE_ACTIONABLE == 0));
    })
    .unwrap();
    relocate(h, &[at(Some(".Trash/Movies"), Some("Movies"), 0)]);
    let r = relocate(h, &[at(Some(".Trash/trip.mov"), Some("Movies/trip.mov"), 11)]);
    assert_eq!(r["trash_bytes"], 0);
    index::with(h, |t| {
        assert_eq!((t.flags(before.0) & F_REMOVED, t.flags(before.1) & F_REMOVED), (0, 0), "还是原来的节点");
        assert_eq!(shape(t), before.3);
    })
    .unwrap();
    // 同一件事说两遍，树上没有的、根本身：什么也不变
    let r = relocate(h, &[at(Some(".Trash/trip.mov"), Some("Movies/trip.mov"), 11), at(Some("没有/这个"), None, 0), at(Some(""), None, 0)]);
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(before.2), Some(0)));
    index::free(h);
}

/// 记着大小的那个硬链接走了，还在的另一个接着记；家目录一直是同一个数。
#[test]
fn a_hard_link_left_behind_takes_over_the_size() {
    let _g = reg();
    let base = sandbox("f2_links");
    let _c = Cleanup(base.clone());
    let (a, b) = (base.join("A/x.flac"), base.join("B/x.flac"));
    write_seeded(&a, 3 * MIB, 5);
    fs::create_dir_all(b.parent().unwrap()).unwrap();
    fs::create_dir_all(base.join(".Trash")).unwrap();
    fs::hard_link(&a, &b).unwrap();
    let (h, _) = index::register(tree(&base, &base));
    let bytes = |p: &str| index::with(h, |t| t.lookup(p).map(|id| t.bytes(id))).unwrap();
    let root = bytes("").unwrap();
    assert_eq!((bytes("A"), bytes("B")), (Some(3 << 20), Some(0)));
    let r = mv(h, &base.join("A"), &base.join(".Trash/A"));
    assert_eq!((r["root_bytes"].as_u64(), bytes("B")), (Some(root), Some(3 << 20)));
    index::with(h, |t| assert_eq!(t.flags(t.lookup("B/x.flac").unwrap()) & F_HARDLINK_DUP, 0)).unwrap();
    // 废纸篓里那份清倒掉：一点也腾不出来，数字也不变
    let gone = moved(Some(&base.join(".Trash/A")), None, &base.join(".Trash/A"));
    fs::remove_dir_all(base.join(".Trash/A")).unwrap();
    assert_eq!(relocate(h, &[gone])["root_bytes"], root);
    same_as_fresh(h, &base, &base, "清倒之后");
    // 最后一份也走了：这回真的没有了
    let gone = moved(Some(&b), None, &b);
    fs::remove_file(&b).unwrap();
    assert_eq!(relocate(h, &[gone])["root_bytes"], root - (3 << 20));
    index::free(h);
}

/// 两个链接一起移走再放回，任何时候都只算一份。
#[test]
fn both_hard_links_moved_and_put_back() {
    let _g = reg();
    let base = sandbox("f2_links2");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("A/x.bin"), 2 * MIB, 5);
    fs::hard_link(base.join("A/x.bin"), base.join("A/y.bin")).unwrap();
    write_seeded(&base.join("C/z.bin"), 2 * MIB, 6);
    fs::create_dir_all(base.join(".Trash")).unwrap();
    let (h, _) = index::register(tree(&base, &base));
    let root = index::with(h, |t| t.bytes(0)).unwrap();
    for n in ["x.bin", "y.bin"] {
        assert_eq!(mv(h, &base.join("A").join(n), &base.join(".Trash").join(n))["root_bytes"], root);
        same_as_fresh(h, &base, &base, n);
    }
    for n in ["x.bin", "y.bin"] {
        assert_eq!(mv(h, &base.join(".Trash").join(n), &base.join("A").join(n))["root_bytes"], root);
        same_as_fresh(h, &base, &base, n);
    }
    index::with(h, |t| assert_eq!(t.bytes(t.lookup("A").unwrap()), 2 << 20)).unwrap();
    index::free(h);
}

/// 小文件里有硬链接时，删掉一个文件夹不一定腾出它那么多：说「不准」，界面会标「可能已过期」。
#[test]
fn says_when_small_hard_links_make_it_uncertain() {
    let _g = reg();
    let base = sandbox("f2_small_links");
    let _c = Cleanup(base.clone());
    for d in ["a", "b", "c"] {
        write_seeded(&base.join(d).join("big.bin"), MIB, 1);
    }
    write_seeded(&base.join("a/deep/s.txt"), 4096, 2);
    fs::hard_link(base.join("a/deep/s.txt"), base.join("b/s.txt")).unwrap();
    fs::create_dir_all(base.join(".Trash")).unwrap();
    let (h, _) = index::register(tree(&base, &base));
    let drop = |n: &str| {
        let p = base.join(n);
        let gone = moved(Some(&p), None, &p);
        fs::remove_dir_all(&p).unwrap();
        relocate(h, &[gone])["unsure"].clone()
    };
    assert_eq!(drop("c"), false);
    assert_eq!(mv(h, &base.join("b"), &base.join(".Trash/b"))["unsure"], false, "还在树上，总数没变");
    assert_eq!(drop("a"), true);
    index::free(h);
}

/// 扫描之后长大的、变小的、才出现的。
#[test]
fn what_changed_since_the_scan_counts_as_it_is_now() {
    let _g = reg();
    let base = sandbox("f2_changed");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("vm/disk.img"), 2 * MIB, 1);
    write_seeded(&base.join("log/a/old.log"), 3 * MIB, 2);
    write_seeded(&base.join("log/b/old.log"), 9 * MIB, 3);
    fs::create_dir_all(base.join(".Trash")).unwrap();
    let (h, _) = index::register(tree(&base, &base));
    let trash = |n: &str| base.join(".Trash").join(n);
    write_seeded(&base.join("vm/disk.img"), 7 * MIB, 1);
    mv(h, &base.join("vm/disk.img"), &trash("disk.img"));
    same_as_fresh(h, &base, &base, "文件长大了");
    mv(h, &trash("disk.img"), &base.join("vm/disk.img"));
    same_as_fresh(h, &base, &base, "长大了的放回去");
    write_seeded(&base.join("log/a/more.txt"), 900_000, 4);
    write_seeded(&base.join("log/a/more2.txt"), 900_000, 4);
    let r = mv(h, &base.join("log/a"), &trash("a"));
    assert_eq!(r["trash_bytes"].as_u64().unwrap(), du_k(&trash("a")) * 1024);
    same_as_fresh(h, &base, &base, "文件夹长大了");
    fs::remove_file(base.join("log/b/old.log")).unwrap();
    write_seeded(&base.join("log/b/old.log"), MIB, 3);
    mv(h, &base.join("log/b"), &trash("b"));
    index::with(h, |t| assert_eq!(t.bytes(0), tree(&base, &base).bytes(0), "文件夹变小了")).unwrap();
    write_seeded(&base.join("新的/片子.mov"), 4 * MIB, 8);
    mv(h, &base.join("新的/片子.mov"), &trash("片子.mov"));
    index::with(h, |t| assert_eq!(t.bytes(0), tree(&base, &base).bytes(0), "扫描之后才有的")).unwrap();
    mv(h, &trash("片子.mov"), &base.join("新的/片子.mov"));
    index::with(h, |t| {
        assert_eq!(t.bytes(t.lookup("新的/片子.mov").unwrap()), 4 << 20);
        assert_eq!(t.len(t.lookup("新的/片子.mov").unwrap()), 4 << 20);
        assert!(t.actionable(t.lookup("新的/片子.mov").unwrap()));
    })
    .unwrap();
    // 同一个名字换成了另一个文件：移走的是现在这个，按它的大小算；扫描时的那个也已经不在了
    fs::remove_file(base.join("vm/disk.img")).unwrap();
    write_seeded(&base.join("vm/别的.img"), 4 * MIB, 9);
    fs::rename(base.join("vm/别的.img"), base.join("vm/disk.img")).unwrap();
    mv(h, &base.join("vm/disk.img"), &trash("disk.img"));
    index::with(h, |t| {
        let live = shape(t);
        let size = |p: &str| live.iter().find(|(k, _)| k.ends_with(p)).map(|(_, &b)| b);
        assert_eq!((size("vm/disk.img"), size(".Trash/disk.img")), (None, Some(4 << 20)));
        assert_eq!(t.bytes(0), tree(&base, &base).bytes(0), "换成了另一个");
    })
    .unwrap();
    index::free(h);
}

/// 只扫了一个文件夹：废纸篓不在里面，移走就是变小，放回就变回来。
#[test]
fn a_scanned_folder_shrinks_because_the_trash_is_outside() {
    let _g = reg();
    let base = sandbox("f2_folder");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("Movies/a/x.mov"), 2 * MIB, 1);
    write_seeded(&base.join("Movies/b/y.txt"), 8192, 1);
    write_seeded(&base.join("Movies/b/z.txt"), 8192, 1);
    let root = base.join("Movies");
    let (h, _) = index::register(tree(&root, &base));
    let before = index::with(h, |t| shape(t)).unwrap();
    assert_eq!(mv(h, &root.join("a"), &base.join(".Trash/a"))["root_bytes"], 16384);
    let r = mv(h, &root.join("b/y.txt"), &base.join(".Trash/y.txt"));
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(8192), Some(0)));
    mv(h, &base.join(".Trash/y.txt"), &root.join("b/y.txt"));
    mv(h, &base.join(".Trash/a"), &root.join("a"));
    assert_eq!(index::with(h, |t| shape(t)).unwrap(), before);
    index::free(h);
}

/// 没有完全磁盘访问权限时废纸篓读不了，移进去的大小记在它自己身上；放回也对得上。
#[test]
fn a_trash_that_cannot_be_read_still_holds_what_went_in() {
    let _g = reg();
    let base = sandbox("f2_denied");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("Movies/x.mov"), 2 * MIB, 1);
    write_seeded(&base.join(".Trash/old.bin"), MIB, 1);
    fs::set_permissions(base.join(".Trash"), fs::Permissions::from_mode(0)).unwrap();
    let (h, _) = index::register(tree(&base, &base));
    let root = index::with(h, |t| {
        assert_eq!(t.kind(t.lookup(".Trash").unwrap()), KIND_DENIED);
        t.bytes(0)
    })
    .unwrap();
    let (from, to) = (base.join("Movies/x.mov"), base.join(".Trash/x.mov"));
    let there = moved(Some(&from), Some(&to), &from);
    let r = relocate(h, &[there]);
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(root), Some(2 << 20)));
    assert_eq!(query(json!({"handle": h, "q": "trash_sweep"}))["readable"], false, "读不了就不猜");
    let r = relocate(h, &[moved(Some(&to), Some(&from), &from)]);
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(root), Some(0)));
    fs::set_permissions(base.join(".Trash"), fs::Permissions::from_mode(0o700)).unwrap();
    index::free(h);
}

/// 在访达里清倒了：对照一下就知道少了哪些。
#[test]
fn sweep_notices_what_was_emptied_elsewhere() {
    let _g = reg();
    let base = sandbox("f2_sweep");
    let _c = Cleanup(base.clone());
    for n in ["a.bin", "b.bin"] {
        write_seeded(&base.join(".Trash").join(n), 2 * MIB, 1);
    }
    write_seeded(&base.join(".Trash/s.txt"), 4096, 1);
    write_seeded(&base.join("keep.bin"), MIB, 1);
    let (h, _) = index::register(tree(&base, &base));
    let sweep = || query(json!({"handle": h, "q": "trash_sweep"}));
    let r = sweep();
    assert_eq!((r["gone"].as_array().unwrap().len(), r["generation"].as_u64()), (0, Some(1)), "什么都没少就不改树");
    fs::remove_file(base.join(".Trash/a.bin")).unwrap();
    let r = sweep();
    assert_eq!(r["gone"], json!([base.join(".Trash/a.bin")]));
    same_as_fresh(h, &base, &base, "少了一个");
    fs::remove_file(base.join(".Trash/b.bin")).unwrap();
    fs::remove_file(base.join(".Trash/s.txt")).unwrap();
    write_seeded(&base.join(".Trash/.DS_Store"), 0, 1);
    assert_eq!(sweep()["trash_bytes"], 0);
    index::with(h, |t| assert_eq!(t.bytes(0), 1 << 20)).unwrap();
    assert_eq!(sweep()["gone"], json!([]));
    index::free(h);
}

/// 几千项从同一个文件夹移进有几千项的废纸篓。
#[test]
fn thousands_at_once_are_quick() {
    let _g = reg();
    let mib = MIB as u64;
    let mut items: Vec<FakeItem> = (0..5000).map(|i| FakeItem::file(&format!("Downloads/{i:05}.mov"), 2 * mib).with_ino(100 + i)).collect();
    items.extend((0..5000).map(|i| FakeItem::file(&format!(".Trash/old{i:05}.mov"), 2 * mib).with_ino(9000 + i)));
    let (h, _) = index::register(Index::from_fake(Path::new("/Users/demo"), Path::new("/Users/demo"), &items));
    let all: Vec<Value> = (0..5000).map(|i| at(Some(&format!("Downloads/{i:05}.mov")), Some(&format!(".Trash/{i:05}.mov")), 100 + i)).collect();
    let t0 = Instant::now();
    let r = relocate(h, &all);
    let took = t0.elapsed();
    assert_eq!((r["root_bytes"].as_u64(), r["trash_bytes"].as_u64()), (Some(20_000 * mib), Some(20_000 * mib)));
    check_speed("移走 5000 项", took, 400);
    index::free(h);
}

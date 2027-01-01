//! 遍历器的测试：解析器、大小和 du 对得上、符号链接、权限、很深的目录、名字、readdir 退路、测量。
//! 假目录树都在 CARGO_TARGET_TMPDIR 下（沙盒名以 r1_ 开头）。

mod fakefs;

use fakefs::*;
use gleam_core::index::node::*;
use gleam_core::index::{self, Index};
use gleam_core::walk::{self, BuildOptions, Mode};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{symlink, MetadataExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

fn tree_with(root: &Path, f: impl FnOnce(&mut BuildOptions)) -> Index {
    let mut o = BuildOptions::new(root);
    o.home = root.to_path_buf();
    o.mode = Mode::Folder;
    f(&mut o);
    let cancel = AtomicBool::new(false);
    let raw = walk::build(&o, &cancel, &|_| {}).expect("build");
    index::build::finalize(raw, 0)
}

fn tree(root: &Path) -> Index {
    tree_with(root, |_| {})
}

fn all_ids(t: &Index) -> Vec<u32> {
    (0..t.node_count() as u32).collect()
}

#[test]
fn sys_constants_match_libc_and_sdk() {
    use gleam_core::sys;
    assert_eq!(libc::ATTR_CMNEXT_CLONEID, sys::ATTR_CMNEXT_CLONEID);
    assert_eq!(libc::ATTR_CMNEXT_EXT_FLAGS, sys::ATTR_CMNEXT_EXT_FLAGS);
    assert_eq!(libc::ATTR_CMNEXT_PRIVATESIZE, sys::ATTR_CMNEXT_PRIVATESIZE);
    assert_eq!(libc::FSOPT_ATTR_CMN_EXTENDED as u64, sys::FSOPT_ATTR_CMN_EXTENDED);
    assert_eq!(libc::FSOPT_PACK_INVAL_ATTRS as u64, sys::FSOPT_PACK_INVAL_ATTRS);
    assert_eq!(libc::ATTR_CMN_ADDEDTIME, sys::ATTR_CMN_ADDEDTIME);
    assert_eq!(libc::ATTR_CMN_RETURNED_ATTRS, sys::ATTR_CMN_RETURNED_ATTRS);
    assert_eq!(libc::ATTR_CMN_FNDRINFO, sys::ATTR_CMN_FNDRINFO);
    assert_eq!(libc::ATTR_DIR_MOUNTSTATUS, sys::ATTR_DIR_MOUNTSTATUS);
    assert_eq!(libc::DIR_MNTSTATUS_MNTPOINT, sys::DIR_MNTSTATUS_MNTPOINT);
    assert_eq!(libc::ATTR_FILE_DATALENGTH, sys::ATTR_FILE_DATALENGTH);
    assert_eq!(libc::ATTR_FILE_ALLOCSIZE, sys::ATTR_FILE_ALLOCSIZE);
    assert_eq!(libc::UF_COMPRESSED, sys::UF_COMPRESSED);
    assert_eq!(sys::SF_DATALESS, 0x4000_0000);
    assert_eq!(sys::SF_FIRMLINK, 0x0080_0000);
    assert_eq!(sys::IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, 3);
    // libc 提供的函数确实存在（取得到函数指针）。
    let _f: unsafe extern "C" fn(libc::c_int, *mut libc::c_void, *mut libc::c_void, libc::size_t, u64) -> libc::c_int =
        libc::getattrlistbulk;
    let _g = libc::renameatx_np as *const () as usize;
    assert!(_g != 0);
    // 线程策略真的设上了：在线程池里读回来。
    let (mat, atime) = walk::pool().install(|| unsafe {
        (
            sys::getiopolicy_np(sys::IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, sys::IOPOL_SCOPE_THREAD),
            sys::getiopolicy_np(sys::IOPOL_TYPE_VFS_ATIME_UPDATES, sys::IOPOL_SCOPE_THREAD),
        )
    });
    assert_eq!(mat, sys::IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
    assert_eq!(atime, sys::IOPOL_ATIME_UPDATES_OFF);
}

#[test]
fn parser_fuzz() {
    // 种子：真实目录的缓冲区，加上手工拼的记录。
    let base = sandbox("r1_fuzz");
    let _c = Cleanup(base.clone());
    for i in 0..40 {
        write(&base.join(format!("file-{i}-名字.bin")), 100 + i * 37);
    }
    fs::create_dir(base.join("sub")).unwrap();
    let (buf, n) = walk::raw_bulk(&base).unwrap();
    let mut parsed = 0;
    walk::for_each_record(&buf, n, &mut |_| parsed += 1).unwrap();
    assert_eq!(parsed, n);
    assert!(n >= 41);
    let used: usize = {
        let mut off = 0;
        for _ in 0..n {
            off += u32::from_ne_bytes(buf[off..off + 4].try_into().unwrap()) as usize;
        }
        off
    };
    let seed = &buf[..used];
    assert_eq!(walk::parse_entries(seed).unwrap().len(), n);

    // 没有名字的记录不能放过去：空名字拼成的路径会指回目录自己。
    let mut nameless = Vec::new();
    for w in [28u32, libc::ATTR_CMN_RETURNED_ATTRS | libc::ATTR_CMN_OBJTYPE, 0, 0, 0, 0, 2] {
        nameless.extend_from_slice(&w.to_ne_bytes());
    }
    assert!(walk::parse_record(&nameless).unwrap().is_dir());
    assert!(walk::parse_entries(&nameless).is_err());
    assert!(walk::for_each_record(&nameless, 1, &mut |_| panic!("不该交出去")).is_err());

    let mut x: u64 = 0x2545_f491_4f6c_dd1d;
    let mut rnd = || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x
    };
    let mut errs = 0;
    for round in 0..10_000 {
        let mut b: Vec<u8> = match round % 4 {
            // 截断
            0 => seed[..(rnd() as usize) % seed.len()].to_vec(),
            // 随机翻转字节
            1 => {
                let mut v = seed.to_vec();
                for _ in 0..(1 + rnd() % 8) {
                    let i = (rnd() as usize) % v.len();
                    v[i] = rnd() as u8;
                }
                v
            }
            // 完全随机
            2 => (0..(rnd() % 600) as usize).map(|_| rnd() as u8).collect(),
            // 篡改长度字段和名字偏移
            _ => {
                let mut v = seed.to_vec();
                let i = ((rnd() as usize) % (v.len() / 4)) * 4;
                let val = (rnd() as u32).to_ne_bytes();
                v[i..i + 4].copy_from_slice(&val);
                v
            }
        };
        if round % 7 == 0 {
            b.truncate(b.len().saturating_sub(3));
        }
        let r = std::panic::catch_unwind(|| {
            let _ = walk::parse_entries(&b);
            let _ = walk::for_each_record(&b, (round % 50) as usize, &mut |e| {
                assert!(!e.name.is_empty());
                assert!(!e.name.contains(&b'/'));
            });
        });
        assert!(r.is_ok(), "第 {round} 轮 panic");
        if walk::parse_entries(&b).is_err() {
            errs += 1;
        }
    }
    assert!(errs > 1000, "坏缓冲区应当大多返回 Err：{errs}");
}

#[test]
fn sizes_match_du() {
    let base = sandbox("r1_du");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("a/big.bin"), 3 << 20, 1);
    write_seeded(&base.join("a/b/c/mid.bin"), 1_500_000, 2);
    for i in 0..300 {
        write_seeded(&base.join(format!("a/b/small/{i}.txt")), 100 + i * 50, (i % 250) as u8);
    }
    write_seeded(&base.join("d/e/odd.bin"), 4097, 3);
    // 稀疏文件：逻辑 64 MiB，几乎不占块。
    let f = fs::File::create(base.join("d/sparse.img")).unwrap();
    f.set_len(64 << 20).unwrap();
    // 硬链接和克隆。
    fs::hard_link(base.join("a/big.bin"), base.join("d/big-link.bin")).unwrap();
    let src = std::ffi::CString::new(base.join("a/b/c/mid.bin").as_os_str().as_bytes()).unwrap();
    let dst = std::ffi::CString::new(base.join("d/mid-clone.bin").as_os_str().as_bytes()).unwrap();
    unsafe { libc::clonefile(src.as_ptr(), dst.as_ptr(), 0) };
    symlink("a/big.bin", base.join("d/link")).unwrap();
    fs::create_dir_all(base.join("empty/nested")).unwrap();

    let t = tree_with(&base, |o| o.keep_dir_min = 0);
    // 每个目录节点都和 du -sk 对一下（du 对 hardlink 在一次调用内只算一次，和我们一致）。
    let mut checked = 0;
    for id in all_ids(&t) {
        if !matches!(t.kind(id), KIND_DIR | KIND_PACKAGE) {
            continue;
        }
        let p = t.path_of(id);
        let du = du_k(&p) * 1024;
        let below: Vec<u32> = all_ids(&t).into_iter().filter(|&x| t.is_under(x, id)).collect();
        let dirs_below = below.iter().filter(|&&x| t.kind(x) == KIND_DIR).count() as u64;
        let diff = t.bytes(id).abs_diff(du);
        // 子树里有「归别人」的硬链接时，单独对这个子树跑 du 会把它算进来（du 只在一次调用里去重）：只在整棵树上比。
        let has_dup_below = below.iter().any(|&x| t.flags(x) & F_HARDLINK_DUP != 0);
        if !has_dup_below {
            assert!(diff <= 4096 * dirs_below, "{}: 我们 {} vs du {}", p.display(), t.bytes(id), du);
        }
        checked += 1;
    }
    assert!(checked >= 8);
    assert_eq!(t.bytes(0), du_k(&base) * 1024, "根目录必须和 du 完全一致");
}

#[test]
fn symlink_not_followed() {
    let base = sandbox("r1_symlink");
    let _c = Cleanup(base.clone());
    let root = base.join("root");
    let outside = base.join("outside");
    write(&outside.join("huge.bin"), 4 << 20);
    write(&root.join("own.bin"), 2 << 20);
    symlink(&outside, root.join("to-outside")).unwrap();
    symlink(".", root.join("loop")).unwrap();
    symlink("loop", root.join("loop2")).unwrap();
    symlink(outside.join("huge.bin"), root.join("file-link")).unwrap();
    let t = tree(&root);
    assert!(t.bytes(0) < 3 << 20, "跟随了符号链接：{}", t.bytes(0));
    assert_eq!(t.stats().symlinks, 4);
    assert!(t.lookup("to-outside").is_none(), "符号链接不单独成节点");
    assert_eq!(t.bytes(0), du_k(&root) * 1024);
}

#[test]
fn denied_dir_is_node() {
    let base = sandbox("r1_denied");
    let _c = Cleanup(base.clone());
    write(&base.join("parent/locked/secret.bin"), 2 << 20);
    write(&base.join("parent/visible.bin"), 10);
    fs::set_permissions(base.join("parent/locked"), std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    let t = tree(&base);
    let p = t.lookup("parent").expect("parent 很小也必须留下：里面有无权限的节点");
    let l = t.lookup("parent/locked").unwrap();
    assert_eq!(t.kind(l), KIND_DENIED);
    assert_ne!(t.flags(p) & F_HAS_DENIED, 0);
    assert_ne!(t.flags(0) & F_HAS_DENIED, 0, "祖先也带 HAS_DENIED");
    assert_eq!(t.stats().denied, 1);
    assert!(!t.actionable(l));
}

#[test]
fn locked_root_not_opened() {
    let base = sandbox("r1_locked");
    let _c = Cleanup(base.clone());
    let other = base.join("Library/Containers/com.other.app");
    for i in 0..5 {
        write(&other.join(format!("Data/d{i}/f.bin")), 2 << 20);
    }
    write(&base.join("Library/Containers/mine/x.bin"), 2 << 20);
    let t = tree_with(&base, |o| {
        o.locked_roots = vec![other.clone(), base.join("does-not-exist")];
    });
    let id = t.lookup("Library/Containers/com.other.app").unwrap();
    assert_eq!(t.kind(id), KIND_LOCKED);
    assert!(t.children(id).is_empty());
    assert_eq!(t.bytes(id), 0);
    // 读过的目录：根、Library、Containers、mine。锁住的那个和它下面的都没打开。
    assert_eq!(t.stats().dirs, 4);
    assert_eq!(t.stats().locked, vec![other.to_string_lossy().into_owned()]);
}

#[test]
fn deep_5000_levels_no_overflow() {
    let base = sandbox("r1_deep");
    let _c = Cleanup(base.clone());
    deep_chain(&base, 5000, "d", 2 << 20);
    // 在一个小栈的线程里做全部工作，证明没有递归。
    let b2 = base.clone();
    let h = std::thread::Builder::new()
        .stack_size(256 * 1024)
        .spawn(move || {
            let t = tree(&b2);
            let mut cur = 0u32;
            for _ in 0..5000 {
                cur = *t.children(cur).iter().find(|&&c| t.name(c) == b"d").expect("链断了");
            }
            let leaf = *t.children(cur).iter().find(|&&c| t.name(c) == b"leaf").unwrap();
            assert_eq!(t.bytes(leaf), 2 << 20);
            assert_eq!(t.bytes(0), 2 << 20);
            assert!(t.path_bytes(leaf).len() > 10_000);
            let s = index::slice::slice(&t, &index::slice::SliceParams { node: 0, depth: 255, ..Default::default() }).unwrap();
            assert!(s.rows.len() >= 256);
            drop(t);
        })
        .unwrap();
    h.join().expect("深目录让线程崩了");
}

#[test]
fn path_over_path_max_scanned() {
    let base = sandbox("r1_pathmax");
    let _c = Cleanup(base.clone());
    let name = "n".repeat(200);
    deep_chain(&base, 12, &name, 3 << 20); // 约 2.4 KB 的路径
    let t = tree(&base);
    assert_eq!(t.bytes(0), 3 << 20);
    let leaf = all_ids(&t).into_iter().find(|&id| t.name(id) == b"leaf").unwrap();
    assert!(t.path_bytes(leaf).len() > 2400);
    assert_eq!(t.stats().errors, 0);
    // 测量也走同一套锚点。
    let cancel = AtomicBool::new(false);
    let m = walk::measure(&[base.clone()], &cancel, &|_, _| {});
    assert_eq!(m[0].bytes, 3 << 20);
    assert_eq!(m[0].dirs, 13);
}

#[test]
fn names_nfd_newline_nonascii_roundtrip() {
    let base = sandbox("r1_names");
    let _c = Cleanup(base.clone());
    let names = ["cafe\u{301}.bin", "line\nbreak.bin", "日本語の動画.mov", "emoji😀.bin", " lead space", "tab\there"];
    for (i, n) in names.iter().enumerate() {
        write(&base.join(n), (1 << 20) + i * 4096);
    }
    let t = tree(&base);
    let on_disk: Vec<Vec<u8>> = fs::read_dir(&base).unwrap().map(|e| e.unwrap().file_name().as_bytes().to_vec()).collect();
    for id in t.children(0).iter().copied() {
        let n = t.name(id).to_vec();
        assert!(on_disk.contains(&n), "{:?}", String::from_utf8_lossy(&n));
        let p = t.path_of(id);
        assert_eq!(fs::symlink_metadata(&p).unwrap().ino(), t.ino(id), "{}", p.display());
        assert_eq!(t.flags(id) & F_LOSSY_NAME, 0);
    }
    assert_eq!(t.children(0).len(), names.len());
}

#[test]
fn readdir_fallback_matches_bulk() {
    let base = sandbox("r1_fallback");
    let _c = Cleanup(base.clone());
    for i in 0..30 {
        write(&base.join(format!("x/y{}/f{i}.bin", i % 4)), if i % 5 == 0 { 2 << 20 } else { 3000 + i * 100 });
    }
    write(&base.join("Thing.app/Contents/MacOS/bin"), 1 << 20);
    symlink("x", base.join("sl")).unwrap();
    fs::hard_link(base.join("x/y0/f0.bin"), base.join("hl.bin")).unwrap();
    let a = tree_with(&base, |o| o.keep_dir_min = 0);
    let b = tree_with(&base, |o| {
        o.keep_dir_min = 0;
        o.force_readdir = true;
    });
    assert_eq!(a.node_count(), b.node_count());
    for id in all_ids(&a) {
        assert_eq!(a.name(id), b.name(id), "id {id}");
        assert_eq!(a.kind(id), b.kind(id), "{}", a.path_of(id).display());
        assert_eq!(a.bytes(id), b.bytes(id), "{}", a.path_of(id).display());
        assert_eq!(a.files(id), b.files(id), "{}", a.path_of(id).display());
        assert_eq!(a.flags(id), b.flags(id), "{}", a.path_of(id).display());
        assert_eq!(a.ino(id), b.ino(id));
        assert_eq!(a.mtime(id), b.mtime(id));
        assert_eq!(a.len(id), b.len(id));
    }
    assert_eq!(a.stats().symlinks, b.stats().symlinks);
}

#[test]
fn finder_info_has_bundle_marks_package() {
    let base = sandbox("r1_bundlebit");
    let _c = Cleanup(base.clone());
    write(&base.join("Plain Name/inner.bin"), 2 << 20);
    write(&base.join("Normal/inner.bin"), 2 << 20);
    if !set_has_bundle(&base.join("Plain Name")) {
        eprintln!("设不了 FinderInfo，跳过");
        return;
    }
    let t = tree(&base);
    let p = t.lookup("Plain Name").unwrap();
    assert_eq!(t.kind(p), KIND_PACKAGE);
    assert_ne!(t.flags(p) & F_PACKAGE, 0);
    let inner = t.lookup("Plain Name/inner.bin").unwrap();
    assert_ne!(t.flags(inner) & F_INSIDE_PACKAGE, 0);
    assert_eq!(t.kind(t.lookup("Normal").unwrap()), KIND_DIR);
}

#[test]
fn mounts_and_special_paths() {
    // 家目录里的 .Trash、云盘和智能清理的根打上对应的 flag；skip_cloud 时云盘是不进入的叶子。
    let base = sandbox("r1_specials");
    let _c = Cleanup(base.clone());
    write(&base.join(".Trash/old.bin"), 2 << 20);
    write(&base.join("Library/Mobile Documents/com~apple~CloudDocs/doc.pdf"), 2 << 20);
    write(&base.join("Library/Caches/com.example/blob"), 2 << 20);
    write(&base.join("Documents/a.pdf"), 2 << 20);
    let t = tree(&base);
    let trash = t.lookup(".Trash").unwrap();
    assert_ne!(t.flags(trash) & F_IN_TRASH, 0);
    assert_ne!(t.flags(trash) & F_SMART_ROOT, 0);
    assert_ne!(t.flags(t.lookup(".Trash/old.bin").unwrap()) & F_IN_TRASH, 0);
    let doc = t.lookup("Library/Mobile Documents/com~apple~CloudDocs/doc.pdf").unwrap();
    assert_ne!(t.flags(doc) & F_CLOUD, 0);
    assert_ne!(t.flags(t.lookup("Library/Caches").unwrap()) & F_SMART_ROOT, 0);
    assert!(t.actionable(t.lookup("Documents/a.pdf").unwrap()));
    assert!(!t.actionable(t.lookup("Documents").unwrap()), "标准文件夹本身不能移");
    assert!(!t.actionable(t.lookup("Library/Caches").unwrap()), "资源库第一层不能移");
    // Xcode 挂 iPhone 文件系统的地方从不进入，但仍然看得见有这么一项。
    write(&base.join("Library/Developer/CoreDevice/DeviceFS/x.bin"), 2 << 20);
    write(&base.join("Library/Developer/Xcode/y.bin"), 2 << 20);
    let t1 = tree(&base);
    let cd = t1.lookup("Library/Developer/CoreDevice").unwrap();
    assert_eq!((t1.kind(cd), t1.bytes(cd), t1.children(cd).len()), (KIND_MOUNT, 0, 0));
    assert_eq!(t1.stats().mounts, 1);
    let cancel = AtomicBool::new(false);
    let m = walk::measure(&[base.join("Library/Developer")], &cancel, &|_, _| {});
    assert_eq!((m[0].files, m[0].bytes), (1, 2 << 20));
    // 用户直接选了它里面，就照常扫。
    assert_eq!(tree(&base.join("Library/Developer/CoreDevice")).bytes(0), 2 << 20);
    let t2 = tree_with(&base, |o| o.skip_cloud = true);
    let md = t2.lookup("Library/Mobile Documents").unwrap();
    assert_eq!(t2.kind(md), KIND_CLOUD);
    assert!(t2.children(md).is_empty());
    assert_eq!(t2.flags(md) & F_DATALESS, 0);
}

#[test]
fn firmlink_mapping_is_pure() {
    let table = walk::parse_firmlinks(b"/Applications\tApplications\n/Users\tUsers\n/usr/local\tusr/local\nbad line\n");
    assert_eq!(table.len(), 3);
    assert_eq!(walk::to_system_path(&table, b"/System/Volumes/Data/Users/demo/x"), b"/Users/demo/x");
    assert_eq!(walk::to_system_path(&table, b"/System/Volumes/Data/usr/local/bin"), b"/usr/local/bin");
    assert_eq!(walk::to_system_path(&table, b"/System/Volumes/Data/Usersx/a"), b"/System/Volumes/Data/Usersx/a");
    assert_eq!(walk::to_system_path(&table, b"/System/Volumes/Data/private/var"), b"/System/Volumes/Data/private/var");
    assert_eq!(walk::to_data_path(&table, b"/Users/demo"), b"/System/Volumes/Data/Users/demo");
    assert_eq!(walk::to_data_path(&table, b"/usr/local/x"), b"/System/Volumes/Data/usr/local/x");
    assert_eq!(walk::to_data_path(&table, b"/usr/bin"), b"/usr/bin");
}

/// 只读 `/` 和数据卷各自的第一层：firmlink 标志只出现在系统卷那一侧，所以从数据卷根往下扫不会漏掉 Users。
#[test]
fn firmlink_flag_only_on_system_side() {
    let flag = |dir: &str, name: &str| -> Option<bool> {
        let (buf, n) = walk::raw_bulk(Path::new(dir)).ok()?;
        let mut found = None;
        walk::for_each_record(&buf, n, &mut |e| {
            if e.name == name.as_bytes() {
                found = Some(e.flags & gleam_core::sys::SF_FIRMLINK != 0);
            }
        })
        .ok()?;
        found
    };
    let (Some(sys), Some(data)) = (flag("/", "Users"), flag(walk::DATA_ROOT, "Users")) else {
        eprintln!("这台机器没有分开的数据卷，跳过");
        return;
    };
    assert!(sys, "从 / 往下看，/Users 是 firmlink，要跳过");
    assert!(!data, "从数据卷往下看，Users 是普通文件夹，要进入");
}

#[test]
fn measure_counts_like_du() {
    let base = sandbox("r1_measure");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("app/Contents/a.bin"), 3 << 20, 1);
    for i in 0..50 {
        write_seeded(&base.join(format!("app/Contents/Res/{i}.png")), 5000 + i * 10, i as u8);
    }
    fs::hard_link(base.join("app/Contents/a.bin"), base.join("app/Contents/a-link.bin")).unwrap();
    write_seeded(&base.join("single.bin"), 70_000, 9);
    let paths = vec![base.join("app"), base.join("single.bin"), base.join("missing")];
    let cancel = AtomicBool::new(false);
    let done = std::sync::Mutex::new(Vec::new());
    let r = walk::measure(&paths, &cancel, &|i, m| done.lock().unwrap().push((i, m.bytes)));
    assert_eq!(r[0].bytes, du_k(&base.join("app")) * 1024);
    assert_eq!(r[0].files, 52);
    assert_eq!(r[1].bytes, du_k(&base.join("single.bin")) * 1024);
    assert!(r[2].missing);
    let mut d = done.into_inner().unwrap();
    d.sort();
    assert_eq!(d.len(), 3, "每个路径都要回调一次");
}

/// 量到一半停下：没量完的说得出来，已经量完的照样算数。
#[test]
fn stopping_a_measure_says_what_is_unfinished() {
    let base = sandbox("r1_measure_stop");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("first/a.bin"), 100_000, 1);
    let mut paths = vec![base.join("first")];
    for d in 0..40 {
        for i in 0..20 {
            write_seeded(&base.join(format!("many{d}/sub{i}/f.bin")), 4000, i as u8);
        }
        paths.push(base.join(format!("many{d}")));
    }
    let whole = walk::measure(&paths, &AtomicBool::new(false), &|_, _| {});
    assert!(whole.iter().all(|m| !m.partial));
    let cancel = AtomicBool::new(false);
    let r = walk::measure(&paths, &cancel, &|_, _| cancel.store(true, std::sync::atomic::Ordering::SeqCst));
    assert!(r.iter().any(|m| m.partial), "停下以后总有没量完的");
    assert!(r.iter().any(|m| !m.partial), "第一个量完的不受影响");
    for (a, b) in r.iter().zip(&whole).filter(|(a, _)| !a.partial) {
        assert_eq!((a.bytes, a.files, a.newest_mtime), (b.bytes, b.files, b.newest_mtime));
    }
}

#[test]
fn measure_reclaim_understands_clones_and_links() {
    let base = sandbox("r1_reclaim");
    let _c = Cleanup(base.clone());
    write_seeded(&base.join("pair/orig.bin"), 4 << 20, 7);
    let src = std::ffi::CString::new(base.join("pair/orig.bin").as_os_str().as_bytes()).unwrap();
    let dst = std::ffi::CString::new(base.join("pair/clone.bin").as_os_str().as_bytes()).unwrap();
    if unsafe { libc::clonefile(src.as_ptr(), dst.as_ptr(), 0) } != 0 {
        eprintln!("卷不支持 clonefile，跳过");
        return;
    }
    write_seeded(&base.join("plain/x.bin"), 2 << 20, 8);
    // 刚写的文件块可能还没分配完（延迟分配），PRIVATESIZE 会偏小：先落盘。
    for p in ["pair/orig.bin", "pair/clone.bin", "plain/x.bin"] {
        fs::File::open(base.join(p)).unwrap().sync_all().unwrap();
    }
    fs::hard_link(base.join("plain/x.bin"), base.join("x-link.bin")).unwrap();
    let cancel = AtomicBool::new(false);
    let opts = walk::MeasureOptions { reclaim: true, ..Default::default() };
    // 整对克隆都选中：共用的那份算一次。
    let r = walk::measure_with(&[base.join("pair")], &opts, &cancel, &|_, _| {}, None);
    let rc = r.reclaim.unwrap();
    assert_eq!(r.bytes, 8 << 20, "按 du 的口径克隆算两次");
    assert_eq!(rc.allocated, 8 << 20);
    assert_eq!(rc.freed_at_least, 4 << 20, "{rc:?}");
    // 只选克隆的一半：几乎腾不出空间。
    let r = walk::measure_with(&[base.join("pair/clone.bin")], &opts, &cancel, &|_, _| {}, None);
    assert!(r.reclaim.unwrap().freed_at_least < 64 * 1024);
    // 硬链接只选了一端：腾不出来；两端都选：算一次。
    let r = walk::measure_with(&[base.join("plain")], &opts, &cancel, &|_, _| {}, None);
    assert_eq!(r.reclaim.unwrap().freed_at_least, 0);
    let r = walk::measure_with(&[base.join("plain"), base.join("x-link.bin")], &opts, &cancel, &|_, _| {}, None);
    assert_eq!(r.reclaim.unwrap().freed_at_least, 2 << 20);
    // 同一个路径给两次、或者给了里外两层：合计不重复，也不会把一个链接当成两个。
    let x = base.join("plain/x.bin");
    let r = walk::measure_with(&[x.clone(), x.clone()], &opts, &cancel, &|_, _| {}, None);
    assert_eq!((r.bytes, r.items[0].bytes, r.items[1].bytes), (2 << 20, 2 << 20, 2 << 20));
    assert_eq!(r.reclaim.unwrap().freed_at_least, 0, "另一个链接还在外面");
    let r = walk::measure_with(&[base.join("pair/orig.bin"), base.join("pair")], &opts, &cancel, &|_, _| {}, None);
    assert_eq!((r.bytes, r.files, r.items[0].bytes, r.items[1].bytes), (8 << 20, 2, 4 << 20, 8 << 20));
    assert_eq!(r.reclaim.unwrap().freed_at_least, 4 << 20);
}

/// 确认表单打开之后有没有变：文件里写了字、多了文件、少了文件都看得出来；只是看过、和没变过的不算。
#[test]
fn measure_counts_what_changed_since() {
    let base = sandbox("r1_since");
    let _c = Cleanup(base.clone());
    for d in ["written", "added", "removed", "deep", "still", "seen"] {
        write(&base.join(d).join("x"), 9_000);
        write(&base.join(d).join("a/b/y"), 9_000);
    }
    write(&base.join("one.txt"), 100);
    // 时间在未来的文件（比如从别的机器解压出来的）不算改过。
    let far = std::time::SystemTime::now() + Duration::from_secs(86_400 * 30);
    fs::File::options().write(true).open(base.join("still/x")).unwrap().set_modified(far).unwrap();
    std::thread::sleep(Duration::from_millis(5));
    let since = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as i64;
    std::thread::sleep(Duration::from_millis(5));
    let touched = |since: Option<i64>| -> Vec<u64> {
        let paths: Vec<PathBuf> =
            ["written", "added", "removed", "deep", "still", "seen", "one.txt"].iter().map(|n| base.join(n)).collect();
        let opts = walk::MeasureOptions { since, ..Default::default() };
        walk::measure_with(&paths, &opts, &AtomicBool::new(false), &|_, _| {}, None).items.iter().map(|m| m.touched).collect()
    };
    assert_eq!(touched(Some(since)), [0; 7]);
    use std::io::Write;
    fs::File::options().append(true).open(base.join("written/x")).unwrap().write_all(b"!").unwrap();
    write(&base.join("added/new"), 10);
    fs::remove_file(base.join("removed/x")).unwrap();
    fs::File::options().append(true).open(base.join("deep/a/b/y")).unwrap().write_all(b"!").unwrap();
    fs::read(base.join("seen/x")).unwrap();
    fs::File::options().append(true).open(base.join("one.txt")).unwrap().write_all(b"!").unwrap();
    // 改了内容的一个文件；新文件和它所在的文件夹；少了文件的文件夹；很里面的一个文件；没动过的两个；单个文件。
    assert_eq!(touched(Some(since)), [1, 2, 1, 1, 0, 0, 1]);
    assert_eq!(touched(None), [0; 7], "没问就不数");
}

/// 文件夹太多、核对时没翻完的，量大小时也找得到埋得很深的资料库；包里面的不算，自己就是的也不算。
#[test]
fn measure_finds_a_library_at_any_depth() {
    let base = sandbox("r1_library");
    let _c = Cleanup(base.clone());
    write(&base.join("远/一/二/三/四/家庭.photoslibrary/x"), 100);
    write(&base.join("工程.fcpbundle/里面/a.photoslibrary/x"), 100);
    write(&base.join("自己.photoslibrary/b.photoslibrary/x"), 100);
    write(&base.join("外面/工程.fcpbundle/a.photoslibrary/x"), 100);
    write(&base.join("没有/photoslibrary/x"), 100);
    let paths: Vec<PathBuf> = ["远", "工程.fcpbundle", "自己.photoslibrary", "外面", "没有"].iter().map(|n| base.join(n)).collect();
    let r = walk::measure(&paths, &AtomicBool::new(false), &|_, _| {});
    let deep = base.join("远/一/二/三/四/家庭.photoslibrary").to_string_lossy().into_owned();
    assert_eq!(r.iter().map(|m| m.library.clone()).collect::<Vec<_>>(), [Some(deep), None, None, None, None]);
}

#[test]
fn list_children_one_level() {
    let base = sandbox("r1_children");
    let _c = Cleanup(base.clone());
    write(&base.join("a.dmg"), 5000);
    write(&base.join("Foo.app/Contents/x"), 10);
    fs::create_dir(base.join("folder")).unwrap();
    symlink("a.dmg", base.join("l")).unwrap();
    let mut v = walk::list_children(&base).unwrap();
    v.sort_by(|a, b| a.name.cmp(&b.name));
    let kinds: Vec<(String, u8)> = v.iter().map(|c| (String::from_utf8_lossy(&c.name).into_owned(), c.kind)).collect();
    assert_eq!(
        kinds,
        vec![("Foo.app".into(), KIND_PACKAGE), ("a.dmg".into(), KIND_FILE), ("folder".into(), KIND_DIR), ("l".into(), KIND_SYMLINK)]
    );
    assert!(v.iter().find(|c| c.name == b"a.dmg").unwrap().added > 0);
}

/// release 下：20 万个条目不到 1 秒，每秒不少于 30 万条。`cargo test --release -- --ignored bench_200k --nocapture`
#[test]
#[ignore]
fn bench_200k() {
    let root = tree_200k();
    let mut best = f64::MAX;
    for _ in 0..3 {
        let mut o = BuildOptions::new(&root);
        o.home = PathBuf::from("/nonexistent-home");
        o.mode = Mode::Folder;
        let cancel = AtomicBool::new(false);
        let t0 = Instant::now();
        let raw = walk::build(&o, &cancel, &|_| {}).unwrap();
        let walk_s = t0.elapsed().as_secs_f64();
        let entries = raw.stats.entries;
        let idx = index::build::finalize(raw, index::build::DEFAULT_NODE_BUDGET);
        let total = t0.elapsed().as_secs_f64();
        let rate = entries as f64 / walk_s;
        println!("bench_200k: 遍历 {walk_s:.3} s，合计 {total:.3} s，{entries} 条，{rate:.0} 条/秒，{} 个节点", idx.node_count());
        best = best.min(walk_s);
        assert!(entries >= 200_000);
    }
    let rate = 200_220.0 / best;
    assert!(best < 1.0, "20 万个条目用了 {best:.2} s");
    assert!(rate >= 300_000.0, "每秒只有 {rate:.0} 条");
}

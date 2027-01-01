//! 几个测试文件共用的小工具。所有东西都造在 CARGO_TARGET_TMPDIR 里，不碰真实文件。
#![allow(dead_code)]

use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn write(path: &Path, bytes: usize) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    // 用非零内容，避免被当成稀疏文件。
    fs::write(path, vec![0x5a_u8; bytes]).unwrap();
}

pub fn s(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

/// 去掉测试留下的锁、访问控制列表和只读权限（不跟随符号链接），否则下次清理沙盒会失败。
pub fn unlock_tree(path: &Path) {
    if fs::symlink_metadata(path).is_err() {
        return;
    }
    let _ = Command::new("chflags").args(["-R", "nouchg,nouappnd"]).arg(path).status();
    let _ = Command::new("chmod").args(["-R", "-N"]).arg(path).status();
    let _ = Command::new("chmod").args(["-R", "u+rwx"]).arg(path).status();
}

/// 离开作用域时解锁，测试失败时也一样。
pub struct Unlock(pub PathBuf);

impl Drop for Unlock {
    fn drop(&mut self) {
        unlock_tree(&self.0);
    }
}

/// `<tmp>/<name>`，先清空。很深的目录 std 的 remove_dir_all 也能删，但 `rm -rf` 更稳，直接用它。
pub fn fresh(name: &str) -> PathBuf {
    assert!(!name.is_empty() && !name.contains('/'), "沙盒名不对：{name}");
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
    unlock_tree(&base);
    let _ = Command::new("rm").arg("-rf").arg(&base).status();
    fs::create_dir_all(&base).unwrap();
    base
}

/// 每个测试一个独立的沙盒：`<tmp>/<name>/home` 和 `<tmp>/<name>/outside`。
pub fn sandbox(name: &str) -> (PathBuf, PathBuf) {
    let base = fresh(name);
    let home = base.join("home");
    let outside = base.join("outside");
    let caches = home.join("Library/Caches");
    write(&caches.join("com.google.Chrome/Default/Cache/data_0"), 300_000);
    write(&caches.join("com.google.Chrome/Default/Cache/data_1"), 120_000);
    write(&caches.join("com.apple.Safari/WebKitCache"), 50_000);
    write(&caches.join("Homebrew/downloads/bottle.tar.gz"), 80_000);
    write(&caches.join("com.running.App/blob"), 40_000);
    write(&caches.join("ms-playwright/chromium/bin"), 70_000);
    write(&home.join("Library/Logs/Foo/old.log"), 20_000);
    write(&home.join("Library/Developer/Xcode/DerivedData/Proj-abc/Build/obj.o"), 200_000);
    write(&home.join("Library/Developer/Xcode/iOS DeviceSupport/18.0 (22A)/Symbols/dyld"), 90_000);
    write(&home.join(".npm/_cacache/content-v2/sha512/aa"), 60_000);
    write(&home.join(".npm/_logs/debug.log"), 10_000);
    write(&home.join(".Trash/old report.pdf"), 30_000);
    write(&outside.join("precious.txt"), 10_000);
    symlink(&outside, caches.join("link-to-outside")).unwrap();
    (home, outside)
}

pub fn du_bytes(path: &Path) -> u64 {
    let out = Command::new("du").arg("-sk").arg(path).output().unwrap();
    let kb: u64 = String::from_utf8_lossy(&out.stdout)
        .split_whitespace()
        .next()
        .unwrap()
        .parse()
        .unwrap();
    kb * 1024
}

/// 用 mkdirat/openat 一层层往下建目录，可以超过 PATH_MAX。最底下放一个文件。
pub fn make_deep(top: &Path, levels: usize, segment: &str, file_bytes: usize) {
    use std::ffi::CString;
    fs::create_dir_all(top).unwrap();
    let seg = CString::new(segment).unwrap();
    let top_c = CString::new(top.to_string_lossy().as_bytes()).unwrap();
    unsafe {
        let mut fd = libc::open(top_c.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY);
        assert!(fd >= 0);
        for _ in 0..levels {
            assert_eq!(libc::mkdirat(fd, seg.as_ptr(), 0o755), 0, "{}", std::io::Error::last_os_error());
            let next = libc::openat(fd, seg.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY);
            assert!(next >= 0, "{}", std::io::Error::last_os_error());
            libc::close(fd);
            fd = next;
        }
        let name = CString::new("bottom.bin").unwrap();
        let f = libc::openat(fd, name.as_ptr(), libc::O_WRONLY | libc::O_CREAT, 0o644 as libc::c_uint);
        assert!(f >= 0);
        let buf = vec![0x5a_u8; file_bytes];
        assert_eq!(libc::write(f, buf.as_ptr() as *const _, buf.len()), file_bytes as isize);
        libc::close(f);
        libc::close(fd);
    }
}

/// 设置 UF_IMMUTABLE（Finder 里的“已锁定”）。
pub fn lock(path: &Path) {
    let st = Command::new("chflags").arg("uchg").arg(path).status().unwrap();
    assert!(st.success());
}

/// 给符号链接本身上锁。
pub fn lock_link(path: &Path) {
    let st = Command::new("chflags").args(["-h", "uchg"]).arg(path).status().unwrap();
    assert!(st.success());
}

/// 有没有上锁（UF_IMMUTABLE），不跟随符号链接。
pub fn is_locked(path: &Path) -> bool {
    use std::os::macos::fs::MetadataExt;
    fs::symlink_metadata(path).unwrap().st_flags() & libc::UF_IMMUTABLE != 0
}

/// 加一条访问控制：谁都不许删它。解了锁也还是删不掉。
pub fn deny_delete(path: &Path) {
    let st = Command::new("chmod").args(["+a", "everyone deny delete"]).arg(path).status().unwrap();
    assert!(st.success());
}

/// 现在扫一遍，取这几个路径的标记，和界面交给 `gleam_clean` 的一样。没扫到的是 None。
pub fn seen_now(home: &Path, paths: &[PathBuf]) -> Vec<Option<String>> {
    use gleam_core::scan;
    let opts = scan::ScanOptions { home: Some(s(home)), include_ai_models: true, ..Default::default() };
    let r = scan::run(&opts, &std::sync::atomic::AtomicBool::new(false), &|_| {});
    let of = |p: &PathBuf| r.categories.iter().flat_map(|c| &c.items).find(|i| i.path == s(p)).map(|i| i.seen.clone());
    paths.iter().map(of).collect()
}

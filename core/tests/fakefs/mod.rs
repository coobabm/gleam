//! 假目录树构造器。所有东西都造在 `CARGO_TARGET_TMPDIR` 下，不碰真实文件。
//! 别的测试可以用 `#[path = "fakefs/mod.rs"] mod fakefs;` 只读引用；需要新工具时放在自己的测试文件里。
#![allow(dead_code)]

use std::ffi::CString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::Command;

/// `<CARGO_TARGET_TMPDIR>/<name>`，先清空再建。名字里不能有斜杠。
pub fn sandbox(name: &str) -> PathBuf {
    assert!(!name.is_empty() && !name.contains('/'), "沙盒名不对：{name}");
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
    remove(&base);
    fs::create_dir_all(&base).unwrap();
    base.canonicalize().unwrap()
}

/// 删掉自己造的沙盒：先解锁（chmod u+rwx、去掉 uchg/uappnd），再逐个目录清空。
///
/// 子目录先改名提到沙盒根下再处理，所以每次操作都在一两层深的地方：5000 层深的目录不到 1 秒。
/// `rm -rf` 或者在原地逐层 unlinkat 都要几分钟，因为内核每删一层都要重走一遍整条路径。
pub fn remove(path: &Path) {
    let tmp = Path::new(env!("CARGO_TARGET_TMPDIR"));
    let canon_tmp = tmp.canonicalize().unwrap_or_else(|_| tmp.to_path_buf());
    assert!(path.starts_with(tmp) || path.starts_with(&canon_tmp), "只删沙盒里的东西：{}", path.display());
    assert!(path != tmp && path != canon_tmp, "不删整个临时目录");
    let Ok(md) = fs::symlink_metadata(path) else { return };
    let c = CString::new(path.as_os_str().as_bytes()).unwrap();
    unsafe { libc::lchflags(c.as_ptr(), 0) };
    if !md.is_dir() {
        unsafe { libc::unlink(c.as_ptr()) };
        return;
    }
    unsafe { libc::chmod(c.as_ptr(), 0o700) };
    const DIR: libc::c_int = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let root = unsafe { libc::open(c.as_ptr(), DIR) };
    if root < 0 {
        return;
    }
    let mut hoisted = 0usize;
    let mut work: Vec<CString> = Vec::new();
    empty_dir(root, &mut |name| work.push(name));
    while let Some(name) = work.pop() {
        let sub = unsafe {
            libc::fchmodat(root, name.as_ptr(), 0o700, 0);
            libc::openat(root, name.as_ptr(), DIR)
        };
        if sub >= 0 {
            unsafe { libc::fchflags(sub, 0) };
            empty_dir(sub, &mut |child| {
                let up = CString::new(format!(".r1-rm-{hoisted}")).unwrap();
                hoisted += 1;
                unsafe {
                    // 目录换父目录要求它自己可写、没上锁。
                    libc::fchmodat(sub, child.as_ptr(), 0o700, 0);
                    let f = libc::openat(sub, child.as_ptr(), DIR);
                    if f >= 0 {
                        libc::fchflags(f, 0);
                        libc::close(f);
                    }
                    if libc::renameat(sub, child.as_ptr(), root, up.as_ptr()) == 0 {
                        work.push(up);
                    }
                }
            });
            unsafe { libc::close(sub) };
        }
        unsafe { libc::unlinkat(root, name.as_ptr(), libc::AT_REMOVEDIR) };
    }
    unsafe {
        libc::close(root);
        libc::rmdir(c.as_ptr());
    }
}

/// 删掉一个目录里的所有非目录项，每个子目录交给 `on_dir`。
fn empty_dir(fd: libc::c_int, on_dir: &mut dyn FnMut(CString)) {
    for (name, is_dir) in list(fd) {
        if is_dir {
            on_dir(name);
            continue;
        }
        unsafe {
            if libc::unlinkat(fd, name.as_ptr(), 0) != 0 {
                // 上了锁的文件：打开它去掉标志再删。
                let f = libc::openat(fd, name.as_ptr(), libc::O_RDONLY | libc::O_CLOEXEC | libc::O_SYMLINK);
                if f >= 0 {
                    libc::fchflags(f, 0);
                    libc::close(f);
                }
                libc::unlinkat(fd, name.as_ptr(), 0);
            }
        }
    }
}

/// 一个目录里的名字和「是不是目录」（不跟随符号链接）。
fn list(fd: libc::c_int) -> Vec<(CString, bool)> {
    let mut out = Vec::new();
    let d = unsafe { libc::dup(fd) };
    let dir = unsafe { libc::fdopendir(d) };
    if dir.is_null() {
        unsafe { libc::close(d) };
        return out;
    }
    loop {
        let e = unsafe { libc::readdir(dir) };
        if e.is_null() {
            break;
        }
        let e = unsafe { &*e };
        let name = unsafe { std::slice::from_raw_parts(e.d_name.as_ptr() as *const u8, e.d_namlen as usize) };
        if name == b"." || name == b".." {
            continue;
        }
        out.push((CString::new(name).unwrap(), e.d_type == libc::DT_DIR));
    }
    unsafe { libc::closedir(dir) };
    out
}

/// 离开作用域时删掉沙盒（测试失败时也一样）。
pub struct Cleanup(pub PathBuf);

impl Drop for Cleanup {
    fn drop(&mut self) {
        remove(&self.0);
    }
}

/// 写一个非零内容的文件（不会被当成稀疏文件），自动建好父目录。
pub fn write(path: &Path, bytes: usize) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, vec![0x5a_u8; bytes]).unwrap();
}

/// 写带不同内容的文件（`seed` 决定内容），避免被 APFS 压缩或去重影响测试。
pub fn write_seeded(path: &Path, bytes: usize, seed: u8) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut v = vec![0u8; bytes];
    let mut x: u32 = 0x9e37_79b9 ^ seed as u32;
    for b in v.iter_mut() {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        *b = x as u8;
    }
    fs::write(path, v).unwrap();
}

/// 在 `dir` 里飞快地造 `n` 个空文件（`f00000`…），0 字节的文件不占块。
pub fn zero_files(dir: &Path, n: usize) {
    fs::create_dir_all(dir).unwrap();
    for i in 0..n {
        let p = CString::new(dir.join(format!("f{i:05}")).as_os_str().as_bytes()).unwrap();
        let fd = unsafe { libc::open(p.as_ptr(), libc::O_CREAT | libc::O_WRONLY | libc::O_CLOEXEC, 0o644) };
        assert!(fd >= 0, "建不了 {}", dir.display());
        unsafe { libc::close(fd) };
    }
}

/// `du -sk` 的结果（KiB）。
pub fn du_k(path: &Path) -> u64 {
    let out = Command::new("du").arg("-sk").arg(path).output().unwrap();
    String::from_utf8_lossy(&out.stdout).split_whitespace().next().unwrap().parse().unwrap()
}

/// 把修改时间设成 `secs`（unix 秒）。
pub fn set_mtime(path: &Path, secs: i64) {
    let p = CString::new(path.as_os_str().as_bytes()).unwrap();
    let tv = [libc::timeval { tv_sec: secs, tv_usec: 0 }, libc::timeval { tv_sec: secs, tv_usec: 0 }];
    assert_eq!(unsafe { libc::lutimes(p.as_ptr(), tv.as_ptr()) }, 0);
}

/// 设置「放进所在目录的时间」（ATTR_CMN_ADDEDTIME）。卷不支持时返回 false。
pub fn set_added(path: &Path, secs: i64) -> bool {
    #[repr(C)]
    struct Ts {
        s: i64,
        ns: i64,
    }
    let p = CString::new(path.as_os_str().as_bytes()).unwrap();
    let mut al = libc::attrlist {
        bitmapcount: 5,
        reserved: 0,
        commonattr: 0x1000_0000, // ATTR_CMN_ADDEDTIME
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut ts = Ts { s: secs, ns: 0 };
    let rc = unsafe {
        libc::setattrlist(
            p.as_ptr(),
            &mut al as *mut _ as *mut libc::c_void,
            &mut ts as *mut _ as *mut libc::c_void,
            std::mem::size_of::<Ts>(),
            libc::FSOPT_NOFOLLOW,
        )
    };
    rc == 0
}

/// 在 `base` 里建 `levels` 层名为 `name` 的目录（可以远超 PATH_MAX），在最深处放一个 `bytes` 字节的文件 `leaf`。
///
/// 从最深的一层往外套：每次在 `base` 下新建一个目录，把已有的链改名放进去，所以每步都在一两层深的地方
/// （从外往里 mkdirat 时，内核每次都要重走整条路径，5000 层要几十秒）。
pub fn deep_chain(base: &Path, levels: usize, name: &str, bytes: usize) {
    assert!(levels >= 1);
    let inner = base.join(".r1-chain-inner");
    let outer = base.join(".r1-chain-outer");
    write(&inner.join("leaf"), bytes);
    for _ in 1..levels {
        fs::create_dir(&outer).unwrap();
        fs::rename(&inner, outer.join(name)).unwrap();
        fs::rename(&outer, &inner).unwrap();
    }
    fs::rename(&inner, base.join(name)).unwrap();
}

/// 造（或复用）一棵 20 万个空文件的树：200 个目录 × 1000 个文件。用标记文件避免重复造。
pub fn tree_200k() -> PathBuf {
    let base = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("r1_tree200k");
    let mark = base.join(".complete");
    if mark.exists() {
        return base.canonicalize().unwrap();
    }
    remove(&base);
    let tmp = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("r1_tree200k.tmp{}", std::process::id()));
    remove(&tmp);
    for d in 0..200 {
        zero_files(&tmp.join(format!("g{:02}/d{d:03}", d % 20)), 1000);
    }
    fs::write(tmp.join(".complete"), b"").unwrap();
    fs::rename(&tmp, &base).unwrap();
    base.canonicalize().unwrap()
}

/// 在 `dir` 上设一个只带 kHasBundle 的 FinderInfo（访达把它当包显示）。
pub fn set_has_bundle(dir: &Path) -> bool {
    let mut fi = [0u8; 32];
    fi[8] = 0x20; // finderFlags 大端：0x2000 kHasBundle
    let p = CString::new(dir.as_os_str().as_bytes()).unwrap();
    let name = CString::new("com.apple.FinderInfo").unwrap();
    unsafe { libc::setxattr(p.as_ptr(), name.as_ptr(), fi.as_ptr() as *const libc::c_void, 32, 0, 0) == 0 }
}

/// 刚启动的进程要过一会儿才查得到：等到条件成立，最多十秒。
pub fn wait_until(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..500 {
        if ok() {
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    panic!("等了十秒还没有：{what}");
}

/// 快慢要看电脑忙不忙：平时只打印，设了 GLEAM_SPEED=1 才当成错误。
pub fn check_speed(what: &str, took: std::time::Duration, limit_ms: u64) {
    println!("{what} {took:?}（上限 {limit_ms} ms）");
    if std::env::var("GLEAM_SPEED").as_deref() == Ok("1") {
        assert!(took.as_millis() < limit_ms as u128, "{what} {took:?}");
    }
}

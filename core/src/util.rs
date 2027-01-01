use std::fs::Metadata;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Once;
use std::time::{SystemTime, UNIX_EPOCH};

/// 占用的磁盘空间：按已分配的块算，和 `du` 一致，稀疏文件的空洞不算。
/// APFS 克隆每一份都报全部大小，所以删掉之后实际能腾出多少要另外算，见 [`crate::reclaim`]。
pub fn allocated_bytes(md: &Metadata) -> u64 {
    md.blocks().saturating_mul(512)
}

pub fn home_dir() -> PathBuf {
    if let Some(h) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
        return PathBuf::from(h);
    }
    account_home().unwrap_or_else(|| PathBuf::from("/var/empty"))
}

/// 密码数据库里登记的家目录，不看环境变量。原样写法，没有解析符号链接。
pub(crate) fn account_home() -> Option<PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    unsafe {
        // 用 _r 的版本：几个工具可能同时在不同线程里问。
        let mut pwd: libc::passwd = std::mem::zeroed();
        let mut found: *mut libc::passwd = std::ptr::null_mut();
        let mut buf = vec![0 as libc::c_char; 4096];
        let r = libc::getpwuid_r(libc::getuid(), &mut pwd, buf.as_mut_ptr(), buf.len(), &mut found);
        if r != 0 || found.is_null() || pwd.pw_dir.is_null() {
            return None;
        }
        Some(PathBuf::from(std::ffi::OsStr::from_bytes(std::ffi::CStr::from_ptr(pwd.pw_dir).to_bytes())))
    }
}

/// 核对家目录：必须是绝对路径、真实存在的目录，并且属于当前用户。
/// 这样 `/`、`/Users`、`/System/Volumes/Data` 这类目录（属于 root）不会被当成家目录，
/// 否则 `/Library/Caches` 之类的系统目录就会落进清理规则里。
pub fn check_home(home: &Path) -> Result<(), String> {
    if !home.is_absolute() {
        return Err(format!("家目录必须是绝对路径：{}", home.display()));
    }
    let real = home.canonicalize().map_err(|e| format!("家目录无法解析：{e}"))?;
    let md = std::fs::metadata(&real).map_err(|e| format!("家目录读不到：{e}"))?;
    if !md.is_dir() {
        return Err(format!("家目录不是文件夹：{}", home.display()));
    }
    if md.uid() != unsafe { libc::getuid() } {
        return Err(format!("家目录不属于当前用户：{}", home.display()));
    }
    Ok(())
}

/// 把进程能同时打开的文件数（软上限）提高到 min(硬上限, 10240)，只升不降，整个进程只做一次。
///
/// 删除时每个正在处理的目录都要占一个句柄，几路并行加上深目录，图形界面应用默认的 256 不够用。
/// 引擎作为静态库链进 Swift 应用，Rust 运行时的初始化不会替我们做这件事。
pub fn raise_fd_limit() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| unsafe {
        // macOS 的 OPEN_MAX：setrlimit 不接受比它更大的软上限。
        const OPEN_MAX: libc::rlim_t = 10240;
        let mut lim: libc::rlimit = std::mem::zeroed();
        if libc::getrlimit(libc::RLIMIT_NOFILE, &mut lim) != 0 {
            return;
        }
        let want = lim.rlim_max.min(OPEN_MAX);
        if lim.rlim_cur < want {
            lim.rlim_cur = want;
            libc::setrlimit(libc::RLIMIT_NOFILE, &lim);
        }
    });
}

pub fn unix_secs(t: SystemTime) -> i64 {
    match t.duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_secs() as i64,
        Err(e) => -(e.duration().as_secs() as i64),
    }
}

/// 离开作用域时（包括 panic 展开时）把标记置为 true。
///
/// 扫描和删除的进度线程靠 `finished` 退出。如果主体 panic 了而 `finished` 没被置位，
/// `std::thread::scope` 会一直等进度线程结束，panic 永远传不到外层的 catch_unwind，调用就卡死了。
pub(crate) struct SetOnDrop<'a>(pub &'a std::sync::atomic::AtomicBool);

impl Drop for SetOnDrop<'_> {
    fn drop(&mut self) {
        self.0.store(true, std::sync::atomic::Ordering::Release);
    }
}

//! 扫描时看到的是哪一个东西。
//!
//! 删除按路径提交，可是从扫描到确认可能隔了很久：同一个路径上的东西也许已经换过了。最要紧的是废纸篓：
//! 工具页刚移进去的文件可以和上次扫描列出来的某一项同名，清倒旧的那一项，就把新的永久删掉了。
//! 所以扫描给每一项记一个标记（`seen`），删除请求原样带回来，删之前再算一遍，不一样就不删。
//!
//! 标记里有什么：
//! - 都有：设备号、inode、类型。只看这几样，缓存文件夹里面的东西随便变，还是同一个文件夹，照常能删；
//! - 废纸篓里的再加「什么时候放进来的」和创建时间：放回原处又移走一次的，inode 没变，这个会变；
//! - 废纸篓里的文件、一个文件就是一个模型的，再加大小和修改时间：在原地改写过的不算原来那个。
//!
//! 标记后面还跟着扫描时已经告诉用户的事，删之前再看一遍，多出来的就不删（见 [`Known`]）：
//! - `@时刻`：废纸篓里的文件夹。那之后又往里放了东西、改了东西的，不能跟着一起清掉；
//! - `~m`：当时就知道里面有 AI 模型；`~u`：当时就知道有程序正在用。没有这两个记号、现在却是的，
//!   是扫描之后才变成这样，用户并不知道。
//!
//! 标记对外面来说就是一串字，原样带回来就行。

use crate::ai_models;
use crate::rules::Rule;
use crate::sys;
use crate::walk::{self, MeasureOptions};
use std::ffi::{c_void, CStr, CString};
use std::fs::Metadata;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::atomic::AtomicBool;

/// 对不上时的说法，界面原样显示。
pub const CHANGED: &str = "扫描之后换成了别的东西，没有删；重新扫描就能看到现在的";
/// 请求里缺这一项的标记：说不清扫描时看到的是什么，不删。
pub const UNSEEN: &str = "没有扫描时的记录，没有删；重新扫描后再试";
/// 废纸篓里的文件夹，扫描之后又放进了东西，或者里面改过。
pub const TOUCHED: &str = "扫描之后里面又有改动，没有删；重新扫描就能看到现在的";
/// 扫描之后才有模型下载到里面。
pub const MODELS: &str = "扫描之后里面多了 AI 模型，没有删；重新扫描后再决定";
/// 扫描之后才打开的应用。
pub const USED: &str = "扫描之后有程序开始用它，没有删；退出那个程序再清理";

/// 上面几句的前半句：只说变了什么。还没动手删的时候（清理之前先再看一遍，见 `ScanOptions::only`）用它。
pub fn what(refusal: &str) -> &str {
    refusal.split("，没有删").next().unwrap_or(refusal)
}

/// 一项现在是什么情况。扫描时写进标记，删之前再看一遍来比。
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct State {
    pub models: bool,
    pub used: bool,
    /// 看的那一刻（unix 纳秒）。只有要看里面有没有改动的才记。
    pub at: Option<i64>,
}

impl State {
    /// 接在标记后面。
    pub fn mark(&self, id: &str) -> String {
        let at = self.at.map_or_else(String::new, |t| format!("@{t:x}"));
        format!("{id}{at}{}{}", if self.models { "~m" } else { "" }, if self.used { "~u" } else { "" })
    }
}

/// 拆开的标记：扫描时看到的是哪一个，以及当时已经知道的事。
#[derive(Clone, Copy, Debug)]
pub(crate) struct Known<'a> {
    id: &'a str,
    was: State,
}

impl<'a> Known<'a> {
    pub fn read(token: &'a str) -> Self {
        let (rest, used) = token.strip_suffix("~u").map_or((token, false), |r| (r, true));
        let (rest, models) = rest.strip_suffix("~m").map_or((rest, false), |r| (r, true));
        let (id, at) = rest.split_once('@').map_or((rest, None), |(id, t)| (id, i64::from_str_radix(t, 16).ok()));
        Known { id, was: State { models, used, at } }
    }

    /// 扫描时有没有说过里面有模型。说过的就不用再翻一遍了。
    pub fn knew_models(&self) -> bool {
        self.was.models
    }

    /// 删掉了一部分之后，剩下的现在的标记：当时说过的照旧，里面有没有改动从现在起算。
    pub fn renewed(&self, path: &Path, detail: Detail) -> Option<String> {
        let md = std::fs::symlink_metadata(path).ok()?;
        let at = self.was.at.map(|_| now_ns());
        Some(State { at, ..self.was }.mark(&token_at(path, &md, detail)))
    }

    /// 还是不是那一个，当时说过的情况还作不作数。`touched` 只在需要时才去看（要把文件夹走一遍）。
    pub fn check(&self, id: &str, now: State, touched: impl FnOnce(i64) -> bool) -> Result<(), &'static str> {
        if self.id != id {
            Err(CHANGED)
        } else if self.was.at.is_some_and(touched) {
            Err(TOUCHED)
        } else if now.models && !self.was.models {
            Err(MODELS)
        } else if now.used && !self.was.used {
            Err(USED)
        } else {
            Ok(())
        }
    }
}

/// 这个文件夹里面，从 `since`（unix 纳秒）起有没有放进、改过、少了东西。没能看完的也算有。
pub(crate) fn touched_since(path: &Path, since: i64, cancel: &AtomicBool) -> bool {
    let opts = MeasureOptions { since: Some(since), ..Default::default() };
    let r = walk::measure_with(&[path.to_path_buf()], &opts, cancel, &|_, _| {}, None);
    r.cancelled || r.items.first().is_none_or(|m| m.missing || m.partial || m.touched > 0)
}

/// 现在（unix 纳秒）。
pub(crate) fn now_ns() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos() as i64)
}

/// 记到多细。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Detail {
    /// 设备号、inode、类型。
    Same,
    /// 文件再加大小和修改时间。
    Content,
    /// 在 `Content` 之上再加创建时间和放进来的时间。
    Trash,
}

impl Detail {
    pub fn of(rule: &Rule) -> Self {
        match rule.category {
            "trash" => Detail::Trash,
            ai_models::CATEGORY => Detail::Content,
            _ => Detail::Same,
        }
    }

    /// 这一档的文件夹要不要管里面有没有改动：废纸篓的要，缓存里面一直在变，不管。
    pub fn watches_inside(self, md: &Metadata) -> bool {
        self == Detail::Trash && md.is_dir()
    }
}

/// 从 stat 里取的那几样。扫描用 `Metadata`，删除用 `fstatat` 的 `stat`，两边算出来必须一样。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Stamp {
    dev: u64,
    ino: u64,
    kind: char,
    len: u64,
    mtime: (i64, i64),
    born: (i64, i64),
}

fn kind_of(mode: u32) -> char {
    match mode as libc::mode_t & libc::S_IFMT {
        libc::S_IFDIR => 'd',
        libc::S_IFREG => 'f',
        libc::S_IFLNK => 'l',
        _ => 'o',
    }
}

impl From<&Metadata> for Stamp {
    fn from(md: &Metadata) -> Self {
        use std::os::macos::fs::MetadataExt as _;
        Stamp {
            dev: md.dev(),
            ino: md.ino(),
            kind: kind_of(md.mode()),
            len: md.len(),
            mtime: (md.mtime(), md.mtime_nsec()),
            born: (md.st_birthtime(), md.st_birthtime_nsec()),
        }
    }
}

impl From<&libc::stat> for Stamp {
    fn from(st: &libc::stat) -> Self {
        Stamp {
            dev: st.st_dev as u64,
            ino: st.st_ino,
            kind: kind_of(st.st_mode as u32),
            len: st.st_size.max(0) as u64,
            mtime: (st.st_mtime, st.st_mtime_nsec),
            born: (st.st_birthtime, st.st_birthtime_nsec),
        }
    }
}

impl Stamp {
    /// `added` 只在 [`Detail::Trash`] 时才会去取，见 [`added_at`]。
    pub fn token(&self, detail: Detail, added: impl FnOnce() -> Option<(i64, i64)>) -> String {
        let mut out = format!("{:x}.{:x}{}", self.dev, self.ino, self.kind);
        if detail == Detail::Trash {
            // 取不到（有的文件系统没有这一项）就写成 -，两次取都是 -，靠其余几样分辨。
            let (s, n) = self.born;
            out += &added().map_or_else(|| ".-".into(), |(s, n)| format!(".{s:x}+{n:x}"));
            out += &format!(".{s:x}+{n:x}");
        }
        if detail != Detail::Same && self.kind == 'f' {
            let (s, n) = self.mtime;
            out += &format!(".{:x}.{s:x}+{n:x}", self.len);
        }
        out
    }
}

/// 一个路径现在的标记。`md` 是它自己的（不跟随链接的）属性。
pub(crate) fn token_at(path: &Path, md: &Metadata, detail: Detail) -> String {
    Stamp::from(md).token(detail, || {
        added_at(libc::AT_FDCWD, &CString::new(path.as_os_str().as_bytes()).ok()?)
    })
}

/// 什么时候放进现在这个文件夹的（秒、纳秒），不跟随链接。改名、移动都会更新它。
pub(crate) fn added_at(dir: libc::c_int, name: &CStr) -> Option<(i64, i64)> {
    let mut req: libc::attrlist = unsafe { std::mem::zeroed() };
    req.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
    req.commonattr = sys::ATTR_CMN_RETURNED_ATTRS | sys::ATTR_CMN_ADDEDTIME;
    let mut buf = [0u8; 64];
    let r = unsafe {
        libc::getattrlistat(
            dir,
            name.as_ptr(),
            &mut req as *mut _ as *mut c_void,
            buf.as_mut_ptr() as *mut c_void,
            buf.len(),
            libc::FSOPT_NOFOLLOW as libc::c_ulong,
        )
    };
    if r != 0 {
        return None;
    }
    // 长度 4 + 位图 20，之后是 timespec；位图里没有这一位说明文件系统不支持。
    let common = u32::from_ne_bytes(buf[4..8].try_into().ok()?);
    if common & sys::ATTR_CMN_ADDEDTIME == 0 {
        return None;
    }
    let at = |i: usize| i64::from_ne_bytes(buf[i..i + 8].try_into().unwrap());
    Some((at(24), at(32)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn md(ino: u64, kind: char) -> Stamp {
        Stamp { dev: 1, ino, kind, len: 10, mtime: (5, 6), born: (3, 4) }
    }

    #[test]
    fn token_depends_only_on_what_the_detail_asks_for() {
        let none = || None;
        let (a, mut b) = (md(7, 'd'), md(7, 'd'));
        (b.len, b.mtime) = (99, (100, 0));
        // 文件夹里面变了（大小、修改时间）还是同一个。
        for d in [Detail::Same, Detail::Content, Detail::Trash] {
            assert_eq!(a.token(d, none), b.token(d, none), "{d:?}");
            assert_ne!(a.token(d, none), md(8, 'd').token(d, none), "{d:?}");
            assert_ne!(a.token(d, none), md(7, 'l').token(d, none), "{d:?}");
        }
        // 文件：只有细一点的几档才看内容。
        let (f, mut g) = (md(7, 'f'), md(7, 'f'));
        g.mtime.1 += 1;
        assert_eq!(f.token(Detail::Same, none), g.token(Detail::Same, none));
        assert_ne!(f.token(Detail::Content, none), g.token(Detail::Content, none));
        // 放进来的时间只算废纸篓的。
        assert_eq!(a.token(Detail::Content, || Some((1, 1))), a.token(Detail::Content, || Some((2, 1))));
        assert_ne!(a.token(Detail::Trash, || Some((1, 1))), a.token(Detail::Trash, || Some((1, 2))));
        assert_ne!(a.token(Detail::Trash, || Some((1, 1))), a.token(Detail::Trash, none));
    }

    #[test]
    fn what_the_user_did_not_know_is_refused() {
        let state = |models, used, at| State { models, used, at };
        for was in [state(false, false, None), state(true, true, Some(0x1f)), state(true, false, None), state(false, true, Some(7))] {
            let token = was.mark("1.2d.-.3+4");
            let k = Known::read(&token);
            assert_eq!((k.id, k.was.models, k.was.used, k.was.at), ("1.2d.-.3+4", was.models, was.used, was.at), "{token}");
        }
        let plain = state(false, false, None);
        let ok = |token: &str, now, touched| Known::read(token).check("1.2d", now, |_| touched);
        assert_eq!(ok("1.2d", plain, true), Ok(()), "没记时刻的不看里面");
        assert_eq!(ok("1.3d", plain, false), Err(CHANGED));
        assert_eq!(ok("1.2d@5", plain, true), Err(TOUCHED));
        assert_eq!(ok("1.2d@5", plain, false), Ok(()));
        // 扫描时没有、现在有的才拦；扫描时就说过的、现在没有了的，照常删。
        assert_eq!(ok("1.2d", state(true, false, None), false), Err(MODELS));
        assert_eq!(ok("1.2d", state(false, true, None), false), Err(USED));
        assert_eq!(ok("1.2d~m~u", state(true, true, None), false), Ok(()));
        assert_eq!(ok("1.2d~m~u", plain, false), Ok(()));
    }

    #[test]
    fn added_time_changes_when_moved() {
        let dir = std::env::temp_dir().join(format!("gleam-seen-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        let (a, b) = (dir.join("f"), dir.join("sub/f"));
        std::fs::write(&a, "x").unwrap();
        let of = |p: &Path| added_at(libc::AT_FDCWD, &CString::new(p.as_os_str().as_bytes()).unwrap());
        let first = of(&a).expect("APFS 有这一项");
        assert_eq!(of(&a), Some(first));
        std::thread::sleep(std::time::Duration::from_millis(5));
        std::fs::rename(&a, &b).unwrap();
        assert!(of(&b).unwrap() > first);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}

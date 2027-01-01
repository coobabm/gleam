//! 看一眼画面：从视频里取几帧、从编号图片里取几张，缩成很小的图再比。
//!
//! 光看名字、时长和比例，分不出「同一支片子压了两遍」和「同一段配音、重新设计过的画面」。
//! 这里用系统自带的 AVFoundation 解码，和播放、预览走的是同一条路；只读，不写任何文件。
//! AVFoundation 在运行时才加载（`dlopen`），链接时不用多加框架。

use std::ffi::{c_char, c_int, c_void, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::OnceLock;

/// 小图边长。
const SIDE: usize = 24;
/// 两张小图平均每个颜色分量差这么多（0~255）以内，算同一个画面。
/// 实测：同一次渲染压成不同大小、不同编码，差 0~10；换了画面设计差 20~170。
pub const SAME_PICTURE: f64 = 16.0;

/// 一张小图：`SIDE * SIDE` 个像素，每个 RGB 三个字节。
pub type Thumb = Vec<u8>;

/// 平均每个颜色分量差多少。
pub fn difference(a: &[u8], b: &[u8]) -> f64 {
    if a.len() != b.len() || a.is_empty() {
        return 255.0;
    }
    let sum: u64 = a.iter().zip(b).map(|(x, y)| x.abs_diff(*y) as u64).sum();
    sum as f64 / a.len() as f64
}

/// 从哪里取画面。
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum At {
    /// 视频的第几秒。
    Second(f64),
    /// 它自己就是一张图片（PNG、JPEG）。
    Still,
}

/// 取一组画面。取不出来的是 None：打不开、解不了、时间超出结尾。
pub fn thumbs(path: &Path, at: &[At]) -> Vec<Option<Thumb>> {
    let pool = unsafe { objc_autoreleasePoolPush() };
    let video = at.iter().any(|a| matches!(a, At::Second(_))).then(|| Generator::open(path)).flatten();
    let out = at
        .iter()
        .map(|a| {
            let img = match a {
                At::Second(t) => video.as_ref()?.image(*t)?,
                At::Still => still(path)?,
            };
            shrink(&img)
        })
        .collect();
    drop(video);
    unsafe { objc_autoreleasePoolPop(pool) };
    out
}

/// 挑几个取画面的时间点：`parts` 是片长的几分之几，尽量落在前面最近的关键帧后面一点点。
///
/// 解码要从关键帧开始一帧帧往后推，落得越近越快。同一支片子压成别的大小，编码器多半也在同样的
/// 镜头切换处放关键帧，所以另一边按这些时间点取也快。往后让 0.12 秒：正好卡在切换那一帧上的话，
/// 两边差一帧就成了两个镜头。
pub fn spots(path: &Path, secs: f64, parts: &[f64]) -> Vec<f64> {
    let pool = unsafe { objc_autoreleasePoolPush() };
    let mut out: Vec<f64> = Vec::with_capacity(parts.len());
    {
        let video = Generator::open(path);
        if let Some(v) = &video {
            v.reach_back(15.0);
        }
        for q in parts {
            let want = q * secs;
            let key = video.as_ref().and_then(|v| v.key_before(want)).map(|t| t + 0.12);
            // 两个点落到同一个关键帧上时，后一个用原来的时间。
            out.push(key.filter(|t| *t < want && !out.iter().any(|o| (o - t).abs() < 0.5)).unwrap_or(want));
        }
    }
    unsafe { objc_autoreleasePoolPop(pool) };
    out
}

// ---------------------------------------------------------------------------

type Id = *mut c_void;

#[repr(C)]
#[derive(Clone, Copy)]
struct Size {
    w: f64,
    h: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Rect {
    x: f64,
    y: f64,
    size: Size,
}

/// `CMTime`。
#[repr(C)]
#[derive(Clone, Copy)]
struct Time {
    value: i64,
    scale: i32,
    flags: u32,
    epoch: i64,
}

impl Time {
    fn secs(t: f64) -> Time {
        Time { value: (t * 600_000.0).round() as i64, scale: 600_000, flags: 1, epoch: 0 }
    }
}

#[link(name = "objc")]
extern "C" {
    fn objc_getClass(name: *const c_char) -> Id;
    fn sel_registerName(name: *const c_char) -> Id;
    fn objc_msgSend();
    fn objc_release(o: Id);
    fn objc_autoreleasePoolPush() -> *mut c_void;
    fn objc_autoreleasePoolPop(p: *mut c_void);
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFURLCreateFromFileSystemRepresentation(alloc: *const c_void, bytes: *const u8, len: isize, is_dir: u8) -> *const c_void;
    fn CFRelease(o: *const c_void);
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    static kCGColorSpaceSRGB: *const c_void;
    fn CGColorSpaceCreateWithName(name: *const c_void) -> *const c_void;
    fn CGBitmapContextCreate(data: *mut c_void, w: usize, h: usize, bits: usize, row: usize, space: *const c_void, info: u32) -> *const c_void;
    fn CGContextSetInterpolationQuality(c: *const c_void, q: c_int);
    fn CGContextDrawImage(c: *const c_void, r: Rect, img: *const c_void);
    fn CGDataProviderCreateWithFilename(name: *const c_char) -> *const c_void;
    fn CGImageCreateWithPNGDataProvider(p: *const c_void, decode: *const f64, smooth: bool, intent: c_int) -> *const c_void;
    fn CGImageCreateWithJPEGDataProvider(p: *const c_void, decode: *const f64, smooth: bool, intent: c_int) -> *const c_void;
}

/// 一个要自己释放的 CoreFoundation 对象。
struct Cf(*const c_void);

impl Cf {
    fn own(p: *const c_void) -> Option<Cf> {
        // 不能写 then_some(Cf(p))：那样空指针也会先包一层，丢掉时 CFRelease(NULL) 直接崩。
        (!p.is_null()).then(|| Cf(p))
    }
}

impl Drop for Cf {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) }
    }
}

fn sel(name: &std::ffi::CStr) -> Id {
    unsafe { sel_registerName(name.as_ptr()) }
}

/// 把 `objc_msgSend` 当成某种签名的函数来调。
macro_rules! send {
    ($to:expr, $sel:literal $(, $arg:expr => $ty:ty)* ; $ret:ty) => {{
        let f: unsafe extern "C" fn(Id, Id $(, $ty)*) -> $ret = std::mem::transmute(objc_msgSend as unsafe extern "C" fn());
        f($to, sel($sel) $(, $arg)*)
    }};
}

/// AVFoundation 里的两个类。系统里没有（不可能，但不至于为此崩掉）就是 None。
fn classes() -> Option<(Id, Id)> {
    static CLASSES: OnceLock<Option<(usize, usize)>> = OnceLock::new();
    CLASSES
        .get_or_init(|| unsafe {
            let lib = libc::dlopen(c"/System/Library/Frameworks/AVFoundation.framework/AVFoundation".as_ptr(), libc::RTLD_LAZY);
            if lib.is_null() {
                return None;
            }
            let (a, g) = (objc_getClass(c"AVURLAsset".as_ptr()), objc_getClass(c"AVAssetImageGenerator".as_ptr()));
            (!a.is_null() && !g.is_null()).then_some((a as usize, g as usize))
        })
        .map(|(a, g)| (a as Id, g as Id))
}

/// `AVAssetImageGenerator`，要求准确的时间点：两个编码的关键帧位置不同，取最近的关键帧会对不上。
struct Generator(Id);

impl Generator {
    fn open(path: &Path) -> Option<Generator> {
        let (asset, generator) = classes()?;
        let b = path.as_os_str().as_bytes();
        unsafe {
            let url = Cf::own(CFURLCreateFromFileSystemRepresentation(std::ptr::null(), b.as_ptr(), b.len() as isize, 0))?;
            let a = send!(asset, c"URLAssetWithURL:options:", url.0 as Id => Id, std::ptr::null_mut() => Id; Id);
            if a.is_null() {
                return None;
            }
            let g = send!(generator, c"alloc"; Id);
            let g = send!(g, c"initWithAsset:", a => Id; Id);
            if g.is_null() {
                return None;
            }
            send!(g, c"setAppliesPreferredTrackTransform:", 1 => i8; ());
            send!(g, c"setMaximumSize:", Size { w: 160.0, h: 160.0 } => Size; ());
            send!(g, c"setRequestedTimeToleranceBefore:", Time::secs(0.0) => Time; ());
            send!(g, c"setRequestedTimeToleranceAfter:", Time::secs(0.0) => Time; ());
            Some(Generator(g))
        }
    }

    fn image(&self, t: f64) -> Option<Cf> {
        self.copy(t, std::ptr::null_mut())
    }

    fn copy(&self, t: f64, actual: *mut Time) -> Option<Cf> {
        unsafe {
            Cf::own(send!(self.0, c"copyCGImageAtTime:actualTime:error:", Time::secs(t) => Time,
                actual => *mut Time, std::ptr::null_mut() => *mut Id; *const c_void))
        }
    }

    /// 允许往前找这么多秒：范围里有关键帧就直接用它。
    fn reach_back(&self, secs: f64) {
        unsafe { send!(self.0, c"setRequestedTimeToleranceBefore:", Time::secs(secs) => Time; ()) }
    }

    /// `t` 或者前面最近的关键帧的时间。要先 [`Self::reach_back`]。
    fn key_before(&self, t: f64) -> Option<f64> {
        let mut at = Time::secs(0.0);
        self.copy(t, &mut at)?;
        (at.flags & 1 != 0 && at.scale > 0).then(|| at.value as f64 / at.scale as f64)
    }
}

impl Drop for Generator {
    fn drop(&mut self) {
        unsafe { objc_release(self.0) }
    }
}

fn still(path: &Path) -> Option<Cf> {
    let name = CString::new(path.as_os_str().as_bytes()).ok()?;
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    unsafe {
        let p = Cf::own(CGDataProviderCreateWithFilename(name.as_ptr()))?;
        Cf::own(match ext.as_str() {
            "png" => CGImageCreateWithPNGDataProvider(p.0, std::ptr::null(), true, 0),
            "jpg" | "jpeg" => CGImageCreateWithJPEGDataProvider(p.0, std::ptr::null(), true, 0),
            _ => std::ptr::null(),
        })
    }
}

fn shrink(img: &Cf) -> Option<Thumb> {
    let mut px = vec![0u8; SIDE * SIDE * 4];
    unsafe {
        let space = Cf::own(CGColorSpaceCreateWithName(kCGColorSpaceSRGB))?;
        // 5 = kCGImageAlphaNoneSkipLast：透明的地方落在黑底上。
        let c = Cf::own(CGBitmapContextCreate(px.as_mut_ptr() as *mut c_void, SIDE, SIDE, 8, SIDE * 4, space.0, 5))?;
        CGContextSetInterpolationQuality(c.0, 3); // 高
        let size = Size { w: SIDE as f64, h: SIDE as f64 };
        CGContextDrawImage(c.0, Rect { x: 0.0, y: 0.0, size }, img.0);
    }
    Some(px.chunks_exact(4).flat_map(|p| [p[0], p[1], p[2]]).collect())
}

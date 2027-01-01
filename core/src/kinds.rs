//! 名字 → 类型：包扩展名、受管资料库、`type_class`（星图「类型」着色）和 `bulky_kind`（大件旧物分组）。
//!
//! 扩展名按 ASCII 不分大小写比较。热路径（每个小文件都要分一次类）用打包成 u128 的扩展名做 `match`，
//! 不分配、不转字符串。

use crate::sys::K_HAS_BUNDLE;

/// 当作包（整体处理、照样进入计算大小）的目录扩展名。系统把它们当成一个文件显示；
/// 除了常见的，还有 dsym pkg mpkg prefpane qlgenerator mdimporter saver component vst vst3 scptd download。
pub const PACKAGE_EXTS: &[&str] = &[
    "app", "appex", "bundle", "framework", "plugin", "kext", "xpc", "photoslibrary", "photolibrary", "aplibrary",
    "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "rtfd", "pages", "numbers", "key",
    "sparsebundle", "xcarchive", "xcodeproj", "xcworkspace", "playground", "utm", "pvm", "vmwarevm", "lrlibrary",
    "lrdata", "cocatalog", "dsym", "pkg", "mpkg", "prefpane", "qlgenerator", "mdimporter", "saver", "component", "vst",
    "vst3", "scptd", "download",
];

/// 由各自的 App 管理的资料库：整体也拒绝移动。
pub const MANAGED_LIBRARY_EXTS: &[&str] = &["photoslibrary", "photolibrary", "musiclibrary", "tvlibrary", "imovielibrary"];

pub const TC_OTHER: u8 = 0;
pub const TC_VIDEO: u8 = 1;
pub const TC_IMAGE: u8 = 2;
pub const TC_AUDIO: u8 = 3;
pub const TC_DOC: u8 = 4;
pub const TC_ARCHIVE: u8 = 5;
pub const TC_APP: u8 = 6;
pub const TC_DEV: u8 = 7;
pub const TC_CACHE: u8 = 8;
pub const TC_VM: u8 = 9;
/// 类型的个数（直方图大小）。
pub const TYPE_CLASSES: usize = 10;

/// 把最多 16 字节的小写 ASCII 扩展名打包成一个整数，供 `match` 用。
const fn key(s: &[u8]) -> u128 {
    let mut k: u128 = 0;
    let mut i = 0;
    while i < s.len() {
        k |= (s[i] as u128) << (8 * i);
        i += 1;
    }
    k
}

/// 名字的扩展名（最后一个点之后，1–16 字节，转小写）打包成整数；没有扩展名、太长或不是 ASCII 时为 0。
/// 以点开头、只有一个点的名字（`.zshrc`）不算有扩展名。
#[inline]
pub fn ext_key(name: &[u8]) -> u128 {
    let n = name.len();
    let lo = n.saturating_sub(17);
    for i in (lo..n).rev() {
        if name[i] == b'.' {
            if i == 0 || i + 1 == n {
                return 0;
            }
            let ext = &name[i + 1..];
            let mut k: u128 = 0;
            for (j, &c) in ext.iter().enumerate() {
                if !c.is_ascii() {
                    return 0;
                }
                k |= (c.to_ascii_lowercase() as u128) << (8 * j);
            }
            return k;
        }
    }
    0
}

macro_rules! keys {
    ($($name:ident = $s:literal),* $(,)?) => { $(const $name: u128 = key($s);)* };
}

keys! {
    MP4 = b"mp4", MOV = b"mov", M4V = b"m4v", MKV = b"mkv", AVI = b"avi", WEBM = b"webm", MTS = b"mts", BRAW = b"braw", R3D = b"r3d",
    JPG = b"jpg", JPEG = b"jpeg", HEIC = b"heic", PNG = b"png", GIF = b"gif", TIF = b"tif", TIFF = b"tiff", WEBP = b"webp",
    CR2 = b"cr2", CR3 = b"cr3", NEF = b"nef", ARW = b"arw", RAF = b"raf", DNG = b"dng", ORF = b"orf", RW2 = b"rw2",
    MP3 = b"mp3", M4A = b"m4a", WAV = b"wav", AIF = b"aif", AIFF = b"aiff", FLAC = b"flac",
    PDF = b"pdf", DOC = b"doc", DOCX = b"docx", PAGES = b"pages", KEY = b"key", NUMBERS = b"numbers", XLS = b"xls",
    XLSX = b"xlsx", PPT = b"ppt", PPTX = b"pptx", TXT = b"txt", MD = b"md", RTFD = b"rtfd",
    ZIP = b"zip", RAR = b"rar", SEVENZ = b"7z", TAR = b"tar", GZ = b"gz", TGZ = b"tgz", BZ2 = b"bz2", XZ = b"xz", ZST = b"zst",
    DMG = b"dmg", ISO = b"iso", IMG = b"img", XIP = b"xip", PKG = b"pkg", MPKG = b"mpkg", EXE = b"exe", MSI = b"msi", APK = b"apk",
    SPARSEBUNDLE = b"sparsebundle",
    APP = b"app", APPEX = b"appex",
    VMDK = b"vmdk", VDI = b"vdi", QCOW2 = b"qcow2", VHD = b"vhd", VHDX = b"vhdx", HDD = b"hdd", UTM = b"utm", PVM = b"pvm",
    VMWAREVM = b"vmwarevm",
    PHOTOSLIBRARY = b"photoslibrary", PHOTOLIBRARY = b"photolibrary", APLIBRARY = b"aplibrary", LRLIBRARY = b"lrlibrary",
    LRDATA = b"lrdata", COCATALOG = b"cocatalog", MUSICLIBRARY = b"musiclibrary", LOGICX = b"logicx", BAND = b"band",
    TVLIBRARY = b"tvlibrary", IMOVIELIBRARY = b"imovielibrary", FCPBUNDLE = b"fcpbundle",
    XCARCHIVE = b"xcarchive", XCODEPROJ = b"xcodeproj", XCWORKSPACE = b"xcworkspace", PLAYGROUND = b"playground", DSYM = b"dsym",
    BUNDLE = b"bundle", FRAMEWORK = b"framework", PLUGIN = b"plugin", KEXT = b"kext", XPC = b"xpc", PREFPANE = b"prefpane",
    QLGENERATOR = b"qlgenerator", MDIMPORTER = b"mdimporter", SAVER = b"saver", COMPONENT = b"component", VST = b"vst",
    VST3 = b"vst3", SCPTD = b"scptd", DOWNLOAD = b"download",
}

/// 按扩展名分类（文件和包共用）。
#[inline]
fn class_of_ext(k: u128) -> u8 {
    match k {
        0 => TC_OTHER,
        MP4 | MOV | M4V | MKV | AVI | WEBM | MTS | BRAW | R3D => TC_VIDEO,
        JPG | JPEG | HEIC | PNG | GIF | TIF | TIFF | WEBP | CR2 | CR3 | NEF | ARW | RAF | DNG | ORF | RW2 => TC_IMAGE,
        MP3 | M4A | WAV | AIF | AIFF | FLAC => TC_AUDIO,
        PDF | DOC | DOCX | PAGES | KEY | NUMBERS | XLS | XLSX | PPT | PPTX | TXT | MD | RTFD => TC_DOC,
        ZIP | RAR | SEVENZ | TAR | GZ | TGZ | BZ2 | XZ | ZST | DMG | ISO | IMG | XIP | PKG | MPKG | SPARSEBUNDLE => TC_ARCHIVE,
        APP | APPEX => TC_APP,
        VMDK | VDI | QCOW2 | VHD | VHDX | HDD | UTM | PVM | VMWAREVM => TC_VM,
        // 包：按里面装的东西归类。
        PHOTOSLIBRARY | PHOTOLIBRARY | APLIBRARY | LRLIBRARY | LRDATA | COCATALOG => TC_IMAGE,
        MUSICLIBRARY | LOGICX | BAND => TC_AUDIO,
        TVLIBRARY | IMOVIELIBRARY | FCPBUNDLE => TC_VIDEO,
        XCARCHIVE | XCODEPROJ | XCWORKSPACE | PLAYGROUND | DSYM => TC_DEV,
        _ => TC_OTHER,
    }
}

fn eq_any(name: &[u8], list: &[&str]) -> bool {
    list.iter().any(|n| n.as_bytes().eq_ignore_ascii_case(name))
}

const DEV_DIRS: &[&str] = &["node_modules", ".git", "target", "build", "DerivedData", ".venv", "venv", "Pods", ".gradle"];
const CACHE_DIRS: &[&str] = &["Caches", "Logs"];

/// 星图「类型」着色用的分类。
#[inline]
pub fn type_class(name: &[u8], is_dir: bool) -> u8 {
    if is_dir {
        if eq_any(name, DEV_DIRS) {
            return TC_DEV;
        }
        if eq_any(name, CACHE_DIRS) {
            return TC_CACHE;
        }
        return class_of_ext(ext_key(name));
    }
    if name.eq_ignore_ascii_case(b"Docker.raw") {
        return TC_VM;
    }
    class_of_ext(ext_key(name))
}

/// 是不是包目录：扩展名在 [`PACKAGE_EXTS`] 里，或者 FinderInfo 带 kHasBundle。
#[inline]
pub fn is_package_dir(name: &[u8], finder_flags: u16) -> bool {
    if finder_flags & K_HAS_BUNDLE != 0 {
        return true;
    }
    matches!(
        ext_key(name),
        APP | APPEX | BUNDLE | FRAMEWORK | PLUGIN | KEXT | XPC | PHOTOSLIBRARY | PHOTOLIBRARY | APLIBRARY
            | MUSICLIBRARY | TVLIBRARY | IMOVIELIBRARY | FCPBUNDLE | LOGICX | BAND | RTFD | PAGES | NUMBERS | KEY
            | SPARSEBUNDLE | XCARCHIVE | XCODEPROJ | XCWORKSPACE | PLAYGROUND | UTM | PVM | VMWAREVM | LRLIBRARY
            | LRDATA | COCATALOG | DSYM | PKG | MPKG | PREFPANE | QLGENERATOR | MDIMPORTER | SAVER | COMPONENT
            | VST | VST3 | SCPTD | DOWNLOAD
    )
}

/// 受管资料库（照片、音乐、TV、iMovie）。
#[inline]
pub fn is_managed_library(name: &[u8]) -> bool {
    matches!(ext_key(name), PHOTOSLIBRARY | PHOTOLIBRARY | MUSICLIBRARY | TVLIBRARY | IMOVIELIBRARY)
}

/// 大件旧物的分组：video / installer / archive / vm / raw / audio / package / other。
pub fn bulky_kind(name: &[u8], is_package: bool) -> &'static str {
    let k = ext_key(name);
    if is_package {
        return match k {
            UTM | PVM | VMWAREVM => "vm",
            _ => "package",
        };
    }
    if name.eq_ignore_ascii_case(b"Docker.raw") {
        return "vm";
    }
    match k {
        MP4 | MOV | M4V | MKV | AVI | WEBM | MTS | BRAW | R3D => "video",
        DMG | PKG | MPKG | ISO | IMG | XIP | EXE | MSI | APK => "installer",
        ZIP | RAR | SEVENZ | TAR | GZ | TGZ | BZ2 | XZ | ZST => "archive",
        VMDK | VDI | QCOW2 | VHD | VHDX | HDD => "vm",
        CR2 | CR3 | NEF | ARW | RAF | DNG | ORF | RW2 => "raw",
        MP3 | M4A | WAV | AIF | AIFF | FLAC => "audio",
        _ => "other",
    }
}

/// 所有 bulky 分组，按界面顺序。
pub const BULKY_KINDS: &[&str] = &["video", "installer", "archive", "vm", "raw", "audio", "package", "other"];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn package_list_and_matcher_agree() {
        for e in PACKAGE_EXTS {
            let name = format!("x.{e}");
            assert!(is_package_dir(name.as_bytes(), 0), "{e}");
            let upper = format!("x.{}", e.to_uppercase());
            assert!(is_package_dir(upper.as_bytes(), 0), "{e} upper");
        }
        for e in MANAGED_LIBRARY_EXTS {
            assert!(is_managed_library(format!("Photos Library.{e}").as_bytes()));
        }
        assert!(!is_package_dir(b"folder", 0));
        assert!(is_package_dir(b"folder", K_HAS_BUNDLE));
    }

    #[test]
    fn ext_key_edges() {
        assert_eq!(ext_key(b".zshrc"), 0);
        assert_eq!(ext_key(b"name."), 0);
        assert_eq!(ext_key(b"a.MP4"), key(b"mp4"));
        assert_eq!(ext_key(b"a.tar.gz"), key(b"gz"));
        assert_eq!(ext_key("视频.mov".as_bytes()), key(b"mov"));
        assert_eq!(ext_key("a.mövie".as_bytes()), 0);
        assert_eq!(ext_key(b"x.photoslibrary"), key(b"photoslibrary"));
        assert_eq!(ext_key(b"x.abcdefghijklmnopq"), 0); // 17 字节，太长
    }
}

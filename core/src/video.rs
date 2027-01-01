//! 视频工程：找出用代码做视频的项目，把「能重新生成的东西」分组列出来。只读，不删除、不移动任何东西。
//!
//! 最不能犯的错是把**没法重新生成**的东西列出来：手绘的帧、拍的素材、参考帧、原图、代码。
//! 所以规则一律往窄里写，拿不准就不列：
//!
//! - 只看「输出文件夹」（`out`、`output`、`build`、`render*`、`tmp`、`.cache`）里面。光叫 `frames` 或
//!   `draft` 不算数，那也可能是手绘的；
//! - 路径上只要经过一层保护目录（素材、参考、public、assets、src、备份、`ref*`…），下面的一概不列；
//! - 逐帧画面要整个文件夹只有一串连续编号的图片，混进别的文件就不列，并且工程里要有渲染脚本；
//! - 打包副本（Remotion bundle）里的 public 要和工程里的原件逐个对上，少一个都不列；
//! - 进度.md 之类的说明里写着「留着 / 别删 / 母带」的，列出来但不勾；
//! - 有成品不等于就是这一版：草稿和母版要和成品一样长、画面一样（真的取几帧来比，见 [`crate::look`]），
//!   源码后来改过、又没有 git 提交的，这一版再也渲不出来，也不勾。
//!
//! 移走之前用 [`check`] 再核对一遍：它把所在的工程重新扫一次，走的是同一套规则，不另写一份判断。
//!
//! 遍历用自己的 [`walk_dir`]，不用 `walk.rs`：这里要留下每个文件的名字、创建时间和链接指向，依赖目录只算总数，
//! 空间树那一份为了快和省内存，这些都不留。问进程、取独占大小用共享的 `procs.rs`、`reclaim.rs`。

use crate::look::{self, At, Thumb};
use crate::procs;
use crate::sys::{harden_current_thread, QOS_CLASS_USER_INITIATED, SF_DATALESS};
use crate::util::{allocated_bytes, check_home, home_dir};
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::os::macos::fs::MetadataExt as _;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub type Emit<'a> = &'a (dyn Fn(Value) + Sync);

/// 默认从家目录下的这几个文件夹往下找工程。
pub const DEFAULT_ROOTS: [&str; 5] = ["Projects", "Movies", "Documents", "Desktop", "视频"];
/// 多少天没动才默认勾选。
pub const IDLE_DAYS: i64 = 7;
/// 一个文件夹里至少有这么多张连续编号的图片，才算逐帧画面。
pub const MIN_FRAMES: usize = 60;
/// 比这小的视频和音频不单独列。
const MIN_MEDIA: u64 = 1 << 20;
/// 加起来不到这么多的逐帧文件夹不值得列（多半是抽出来检查的小图）。
const MIN_FRAME_BYTES: u64 = 5 << 20;
/// 从扫描根目录往下找工程的最大层数。
const MAX_FIND_DEPTH: usize = 5;
/// 工程内部的最大层数，超过的目录当作读不全。
const MAX_DEPTH: usize = 48;
/// 刚刚（这么多秒内）还在写的东西，移走前一律拦下：多半正在渲染。
const BUSY_SECS: i64 = 600;
const DAY: i64 = 86_400;

pub const GROUPS: [&str; 6] = ["frames", "render_cache", "intermediate", "old_versions", "deps", "whole"];

// ---------------------------------------------------------------------------
// 选项和结果

#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct VideoOptions {
    /// 家目录，默认当前用户的。
    pub home: Option<String>,
    /// 从哪些目录往下找。默认 ~/Projects、~/Movies、~/Documents、~/Desktop、~/视频。必须在家目录里。
    pub roots: Option<Vec<String>>,
    /// 只扫这些工程（移走东西之后刷新用）。路径必须是上次结果里的 `path`。
    pub projects: Option<Vec<String>>,
    /// 取消用的编号，见 `gleam_video.h`。只在 C 接口里用。
    pub job: Option<u64>,
    /// 测试用：代替当前时间。
    #[serde(skip)]
    pub now: Option<i64>,
    /// 测试用：代替真的解码。不从 JSON 读。
    #[serde(skip)]
    pub look: Option<Look>,
}

/// 取画面的函数，平时是 [`look::thumbs`]。
pub type Look = fn(&Path, &[At]) -> Vec<Option<Thumb>>;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoReport {
    pub projects: Vec<Project>,
    pub roots: Vec<RootInfo>,
    /// 所有工程的占用。
    pub bytes: u64,
    pub selected_bytes: u64,
    pub selected_reclaimable: u64,
    pub elapsed_ms: u64,
    pub cancelled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RootInfo {
    pub path: String,
    /// ok / missing / denied（没有权限读）/ refused（不是真实目录，或不在家目录里）
    pub state: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    pub path: String,
    pub name: String,
    /// remotion / hyperframes / motion-canvas / manim / workflow（立项单、分镜表）/ ai-video / frames（只有逐帧画面）
    pub kind: String,
    pub bytes: u64,
    pub files: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_active: Option<i64>,
    /// 7 天内动过。
    pub active: bool,
    pub in_use: bool,
    /// 正在用它的进程名。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub used_by: Vec<String>,
    /// 工程所在的仓库，加上工程里面的每一个仓库（源码文件夹自己带 .git 的），合起来算。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub git: Option<GitInfo>,
    /// `git` 的明细，每个仓库一条。核对时用，不输出。
    #[serde(skip)]
    pub repos: Vec<RepoState>,
    /// 全部成品（第几期，路径），包括只有一版、不在任何一组里的。核对时用，不输出。
    #[serde(skip)]
    pub films: Vec<(Option<usize>, String)>,
    /// 里面有几个剪辑或三维软件的工程文件（只看不动）。
    pub editor_files: u32,
    /// 有几个目录没权限读。
    pub denied: u32,
    pub episodes: Vec<Episode>,
    pub groups: Vec<Group>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct GitInfo {
    /// 没提交的改动数；None = 没查出来（没装 git 或超时），界面上按「不确定」处理。
    pub dirty: Option<u32>,
    /// 没推送的提交数；None 同上。
    pub unpushed: Option<u32>,
    /// 有远端。几个仓库里只要有一个没有，就是 false。
    pub remote: bool,
    /// 工程里面另外带着的仓库。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub nested: Vec<String>,
}

/// 一个仓库的状态。后面四项只有核对整个文件夹时才查，见 [`RepoState::look_closer`]。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct RepoState {
    pub path: String,
    pub dirty: Option<u32>,
    pub unpushed: Option<u32>,
    pub remote: bool,
    /// 要移的文件夹里有没有东西在这个仓库里。false = 一个文件都不在 git 里；None = 没查出来。
    pub tracked: Option<bool>,
    /// 要移的文件夹里，被 .gitignore 忽略、仓库里没有的东西有几样。依赖、缓存、输出文件夹不算。None = 没查出来。
    pub ignored: Option<u32>,
    /// 其中的几样（最多 5 个）。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub ignored_some: Vec<String>,
    /// 会跟着一起移走的 stash 有几份。仓库在外面、stash 不会走的，是 0。None = 没查出来。
    pub stashes: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Episode {
    /// 相对工程的路径，也是 item.episode 的值。
    pub id: String,
    pub name: String,
    /// 这一期自己的文件夹；只在共用的 out/ 里出现的期没有。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// 共用输出文件夹里属于这一期的部分，例如 out/v36。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub outs: Vec<String>,
    pub bytes: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_active: Option<i64>,
    pub active: bool,
    pub in_use: bool,
    /// 这一期最新的成品视频。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finished: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Group {
    pub id: String,
    /// old_versions 里建议保留的那一个不计入；deps 不含已经单独列在 render_cache 里的部分。
    pub bytes: u64,
    pub reclaimable: u64,
    pub items: Vec<Item>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Item {
    pub path: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub episode: Option<String>,
    pub bytes: u64,
    /// 清倒废纸篓后大约能腾出的空间（APFS 克隆和外面还有别的硬链接的不算）。
    pub reclaimable: u64,
    pub files: u64,
    /// 里面最新一个文件的修改时间，unix 秒。
    pub mtime: i64,
    pub selected: bool,
    pub reason: String,
    pub is_dir: bool,
    pub dev: u64,
    pub ino: u64,
    pub meta: Meta,
}

/// 每组自己的附加信息。没有的字段不出现。
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Meta {
    /// 更细的种类：webpack_cache / browser / bundle；raw / draft / parts / stems / pass_log；project / episode。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// 逐帧画面：张数、第一张、最后一张。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub count: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub first: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last: Option<String>,
    /// 作为依据的成品视频。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub finished: Option<String>,
    /// 多余的视频：同一组的编号和名字。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub set: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub set_name: Option<String>,
    /// keep（建议保留）/ move（建议移走）/ review（另一个清晰度或手机版，自己决定）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub suggest: Option<String>,
    /// 和哪个文件内容完全相同。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub same_as: Option<String>,
    /// 从 mp4 / mov 文件头读出来的时长和画面大小；mkv、webm 读不了，由界面用 AVFoundation 补。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// 多余的视频：这一组里最新的一版（不算草稿、没声音的和旧版，除非只剩这些）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub newest: bool,
    /// 多余的视频：和建议保留的那个不是同一个剪辑。length（长短不同）/ picture（画面不同）/ unknown（读不出来）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub differs: Option<String>,
    /// 不默认勾选的原因，全部列出，代码的含义见 gleam_video.h。`reason` 是其中第一个写成的话。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub holds: Vec<String>,
    /// 依赖：重新安装的命令、依据的锁文件、别处指向它的符号链接、里面单独列出的部分。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub install: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lock: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub linked_by: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub contains: Vec<String>,
    /// 别的期、别的工程里提到它的脚本和说明（最多 5 个）：它可能是别的片子的素材，所以不默认勾选。
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub used_in: Vec<String>,
    /// reclaimable 是估算的上限（whole 用）。
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub estimate: bool,
    /// 核对 whole 时用：说明里要留着它、或者要留着它里面东西的几行。放在 [`CheckOk::notes`] 里交出去。
    #[serde(skip)]
    pub notes: Vec<Said>,
}

#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct CheckRequest {
    pub home: Option<String>,
    /// 和扫描时一致。
    pub roots: Option<Vec<String>>,
    pub paths: Vec<String>,
    /// 可选：扫描时看到的样子，对不上就拒绝（`changed`）。键是路径。
    pub expect: HashMap<String, Expect>,
    pub job: Option<u64>,
    #[serde(skip)]
    pub now: Option<i64>,
    #[serde(skip)]
    pub look: Option<Look>,
}

#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct Expect {
    pub dev: Option<u64>,
    pub ino: Option<u64>,
    pub files: Option<u64>,
    pub mtime: Option<i64>,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct CheckReport {
    pub ok: Vec<CheckOk>,
    pub refused: Vec<Refused>,
    /// 已经包含在同一次请求的另一个文件夹里、或者和另一条是同一个路径，不用单独移。
    pub nested: Vec<String>,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CheckOk {
    /// 磁盘上的原样写法。
    pub path: String,
    pub group: String,
    pub project: String,
    pub is_dir: bool,
    pub dev: u64,
    pub ino: u64,
    pub bytes: u64,
    pub reclaimable: u64,
    /// 要再问一次的理由，代码的含义见 gleam_video.h。空的才可以不问。
    pub warn: Vec<String>,
    /// linked、mentioned、used_elsewhere、keep_note（whole）、git_*、refs_cloud 的出处，不重复。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<String>,
    /// 同样的出处，按代码分开。
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub refs_by: BTreeMap<String, Vec<String>>,
    /// 只在 iCloud 上、没有查的脚本和说明一共有几个（refs 里只举几个）。
    #[serde(default, skip_serializing_if = "is_zero")]
    pub cloud_count: u32,
    /// whole：说明里写着要留、是母带的那几行（最多 5 行）。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<Said>,
    /// 现在重新扫描时给它写的那句话；默认勾选的没有。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    /// whole：里面和所在的仓库各是什么状态。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub git: Vec<RepoState>,
}

/// 说明里的一行话。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Said {
    pub file: String,
    pub line: String,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Refused {
    pub path: String,
    pub code: String,
    pub reason: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<String>,
}

// ---------------------------------------------------------------------------
// 名字

mod cf {
    //! 只用来把名字统一成 NFC：NFD 的 `cafe\u{301}` 和 NFC 的 `café` 是同一个名字。
    use std::ffi::c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        pub fn CFStringCreateMutable(alloc: *const c_void, max: isize) -> *mut c_void;
        pub fn CFStringAppendCharacters(s: *mut c_void, chars: *const u16, n: isize);
        pub fn CFStringNormalize(s: *mut c_void, form: isize);
        pub fn CFStringGetLength(s: *const c_void) -> isize;
        pub fn CFStringGetCharacters(s: *const c_void, range: Range, out: *mut u16);
        pub fn CFRelease(s: *const c_void);
    }
    #[repr(C)]
    pub struct Range {
        pub loc: isize,
        pub len: isize,
    }
    pub const NFC: isize = 2;
}

/// 这些字符没有分解形式，也没有大小写：汉字、合成好的韩文、假名、中日文标点。ASCII 另说（只有大小写）。
fn is_plain(c: char) -> bool {
    c.is_ascii()
        || matches!(c, '\u{2010}'..='\u{2027}' | '\u{3000}'..='\u{3098}' | '\u{309b}'..='\u{9fff}' | '\u{ac00}'..='\u{d7a3}' | '\u{ff00}'..='\u{ff20}' | '\u{ff3b}'..='\u{ff40}' | '\u{ff5b}'..='\u{ff65}')
}

fn nfc(s: &str) -> String {
    if s.chars().all(is_plain) {
        return s.to_string();
    }
    let u: Vec<u16> = s.encode_utf16().collect();
    unsafe {
        let m = cf::CFStringCreateMutable(std::ptr::null(), 0);
        if m.is_null() {
            return s.to_string();
        }
        cf::CFStringAppendCharacters(m, u.as_ptr(), u.len() as isize);
        cf::CFStringNormalize(m, cf::NFC);
        let n = cf::CFStringGetLength(m);
        let mut out = vec![0u16; n as usize];
        cf::CFStringGetCharacters(m, cf::Range { loc: 0, len: n }, out.as_mut_ptr());
        cf::CFRelease(m);
        String::from_utf16_lossy(&out)
    }
}

/// 比较用的名字：NFC + 小写。只用来比较，返回给调用方的一律是磁盘上的原样写法。
fn fold(s: &str) -> String {
    if s.chars().all(is_plain) {
        return s.to_ascii_lowercase();
    }
    nfc(s).to_lowercase()
}

fn fold_path(p: &Path) -> String {
    fold(&p.to_string_lossy())
}

/// 扩展名（小写，不带点）和去掉扩展名的部分。
fn split_ext(name: &str) -> (&str, String) {
    match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], name[i + 1..].to_ascii_lowercase()),
        _ => (name, String::new()),
    }
}

const VIDEO_EXT: [&str; 6] = ["mp4", "mov", "webm", "mkv", "m4v", "avi"];
const IMAGE_EXT: [&str; 8] = ["png", "jpg", "jpeg", "webp", "exr", "tif", "tiff", "bmp"];
const STEM_EXT: [&str; 5] = ["wav", "aif", "aiff", "flac", "w64"];
const CODE_EXT: [&str; 10] = ["mjs", "js", "cjs", "ts", "tsx", "jsx", "py", "sh", "zsh", "command"];
/// 剪辑、三维软件的工程文件，只数一下，从不列出。
const EDITOR_EXT: [&str; 7] = ["blend", "prproj", "drp", "aep", "fcpbundle", "fcpxml", "motn"];
/// 看起来是文件夹、其实是一个整体的包。
const PACKAGE_EXT: [&str; 17] = [
    "app", "appex", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary", "tvlibrary",
    "imovielibrary", "fcpbundle", "logicx", "band", "rtfd", "xcodeproj", "xcarchive", "sparsebundle",
];

fn is_video(name: &str) -> bool {
    VIDEO_EXT.contains(&split_ext(name).1.as_str())
}

fn is_noise(name: &str) -> bool {
    matches!(name, ".DS_Store" | "Thumbs.db" | "desktop.ini" | ".localized" | ".metadata_never_index") || name.starts_with("._")
}

/// 一层目录名在判断里的角色。
#[derive(Debug, Clone, PartialEq)]
enum Role {
    /// 下面的一概不列。
    Protected,
    /// 输出文件夹。
    Output,
    /// 成片
    Delivery,
    /// 检查记录、预览
    Review,
    /// 旧版
    Old,
    Neutral,
}

/// 保护目录，整名相等。汉字和英文都按 NFC 小写比较。
const PROTECTED: &[&str] = &[
    // 原始材料
    "public", "static", "assets", "asset", "src", "source", "sources", "input", "inputs", "original", "originals",
    "footage", "rushes", "dailies", "camera", "recording", "recordings", "photo", "photos", "image", "images", "img",
    "imgs", "pic", "pics", "picture", "pictures", "media", "data", "dataset", "datasets", "sample", "samples",
    "model", "models", "font", "fonts", "audio", "music", "bgm", "song", "songs", "lyrics", "sfx", "sound", "sounds",
    "voice", "voices", "vo", "texture", "textures", "tex", "material", "materials", "sprite", "sprites", "drawing",
    "drawings", "artwork", "art", "illustration", "illustrations", "sketch", "sketches", "scan", "scans", "storyboard",
    "storyboards", "boards", "characters", "blend",
    // 代码和文档
    "script", "scripts", "tool", "tools", "lib", "libs", "vendor", "packages", "components", "compositions", "docs",
    "doc", "notes", "template", "templates", "skills", "config", "configs", "prompts",
    // 用户自己留的
    "archive", "archives", "keep", "_keep", "kept",
    "原片", "实拍", "录屏", "录音", "照片", "图片", "原图", "原画", "手绘", "分镜", "故事", "设定", "提示词", "片段",
    "帧", "存档", "备份", "保留", "字体", "讨论", "研究", "模板", "资料", "歌曲", "音乐", "配乐", "配音", "音效",
    "剧本", "拆解", "收藏", "头像", "指定",
];

/// 名字里只要含有这些字，就当保护目录。
const PROTECTED_PART: &[&str] = &["素材", "参考", "原片", "手绘", "原画", "备份", "存档", "模板", "拆解", "别删", "保留"];

fn role(name: &str) -> Role {
    let f = fold(name);
    if f == ".cache" {
        return Role::Output;
    }
    if f.starts_with('.') {
        return Role::Protected;
    }
    if PACKAGE_EXT.contains(&split_ext(&f).1.as_str()) {
        return Role::Protected;
    }
    // 「4-帧」「2-分镜」：去掉步骤编号再看。
    let base = f.trim_start_matches(|c: char| c.is_ascii_digit());
    let base = if base.len() < f.len() { base.trim_start_matches(['-', '_', '.', ' ']) } else { base };
    if PROTECTED.contains(&f.as_str()) || PROTECTED.contains(&base) || PROTECTED_PART.iter().any(|p| f.contains(p)) {
        return Role::Protected;
    }
    // ref、refs、ref30、ref-sample、reference…，以及 ep3ref、clip_ref。
    let word = f.split(|c: char| !c.is_ascii_alphanumeric()).any(|w| {
        let w = w.trim_end_matches(|c: char| c.is_ascii_digit());
        w == "ref" || w == "refs" || w.starts_with("reference") || w.ends_with("ref")
    });
    if word || f.starts_with("bak") || f.starts_with("backup") || f.ends_with("backup") || f.ends_with(".bak") {
        return Role::Protected;
    }
    if matches!(f.as_str(), "out" | "output" | "outputs" | "build" | "render" | "renders" | "rendered" | "tmp" | "temp" | "渲染")
        || f.starts_with("render-")
        || f.starts_with("render_")
        || f.starts_with("out-")
        || f.starts_with("out_")
    {
        return Role::Output;
    }
    if matches!(
        f.as_str(),
        "成片" | "成品" | "交付" | "final" | "finals" | "deliver" | "delivery" | "deliverables" | "export" | "exports" | "导出"
    ) {
        return Role::Delivery;
    }
    if f.starts_with('旧') || f == "old" || f.starts_with("old-") || f.starts_with("old_") {
        return Role::Old;
    }
    if matches!(
        f.as_str(),
        "检查记录" | "检查" | "review" | "reviews" | "preview" | "previews" | "预览" | "小样" | "审片" | "审核"
    ) {
        return Role::Review;
    }
    Role::Neutral
}

/// 源码文件夹自己带着 remotion.config 之类的标记，但它不是「一期」。
fn is_source_box(name: &str) -> bool {
    let f = fold(name);
    ["源码", "代码", "src", "source", "code", "app", "film", "remotion", "site", "web"].iter().any(|p| f.starts_with(p))
}

// --------- 文件名的版本后缀

#[derive(Debug, Clone, Default, PartialEq)]
struct Marks {
    last: bool,
    draft: bool,
    raw: bool,
    old: bool,
    phone: bool,
    height: Option<u32>,
    /// v7 → 700，只用来认出「同一版的另一个大小」。
    ver: Option<u32>,
    /// 明确叫 draft / 草稿（不含「预览」「小样」），只有它们算中间文件。
    draft_word: bool,
}

/// 文件名切成一段段：连续的英文数字一段，连续的汉字（或其他文字）一段，标点丢掉。
/// `v1.2` 这种数字中间的点不切。第二个值：这一段是不是在括号里。
fn runs(stem: &str) -> Vec<(String, bool)> {
    let cs: Vec<char> = stem.chars().collect();
    let mut out: Vec<(String, bool)> = Vec::new();
    let mut cur = String::new();
    let mut ascii = false;
    let mut paren = 0i32;
    let mut flush = |cur: &mut String, paren: i32| {
        if !cur.is_empty() {
            out.push((std::mem::take(cur), paren > 0));
        }
    };
    for (i, &c) in cs.iter().enumerate() {
        if c.is_ascii_alphanumeric() || (c == '.' && ascii && !cur.is_empty() && is_digit_at(&cs, i + 1) && i > 0 && is_digit_at(&cs, i - 1)) {
            if !ascii {
                flush(&mut cur, paren);
            }
            ascii = true;
            cur.push(c);
        } else if c.is_alphanumeric() {
            if ascii {
                flush(&mut cur, paren);
            }
            ascii = false;
            cur.push(c);
        } else {
            flush(&mut cur, paren);
            match c {
                '(' | '（' | '[' | '【' => paren += 1,
                ')' | '）' | ']' | '】' => paren -= 1,
                _ => {}
            }
        }
    }
    flush(&mut cur, paren);
    out
}

fn is_digit_at(cs: &[char], i: usize) -> bool {
    cs.get(i).is_some_and(|c| c.is_ascii_digit())
}

/// `word` + 可选的数字 + 可选的一个字母，例如 draft、draft2、raw60b。
fn is_word_n(t: &str, word: &str) -> bool {
    let Some(rest) = t.strip_prefix(word) else { return false };
    let rest = rest.trim_start_matches(|c: char| c.is_ascii_digit());
    rest.is_empty() || (rest.len() == 1 && rest.as_bytes()[0].is_ascii_lowercase() && t.len() > word.len() + 1)
}

fn is_version(t: &str) -> bool {
    let b = t.as_bytes();
    if b.len() < 2 || !(b[0] == b'v' || b[0] == b'r') || !b[1].is_ascii_digit() {
        return false;
    }
    let rest = t[1..].trim_start_matches(|c: char| c.is_ascii_digit() || c == '.');
    rest.is_empty() || (rest.len() == 1 && rest.as_bytes()[0].is_ascii_lowercase())
}

/// 1104、1108b、20261104。`day` 是文件自己的修改日期（月, 日）：四位数字和它差三天以内才算日期，
/// 不然 `sc-0100-0200` 这种镜头编号会被当成日期去掉。
fn is_date(t: &str, day: Option<(u32, u32)>) -> bool {
    let digits: String = t.chars().take_while(|c| c.is_ascii_digit()).collect();
    let rest = &t[digits.len()..];
    if !(rest.is_empty() || (rest.len() == 1 && rest.as_bytes()[0].is_ascii_lowercase())) {
        return false;
    }
    let mmdd = |s: &str| {
        let m: u32 = s[..2].parse().unwrap_or(0);
        let d: u32 = s[2..].parse().unwrap_or(0);
        let near = day.is_none_or(|(dm, dd)| ((m * 31 + d) as i32 - (dm * 31 + dd) as i32).abs() <= 3);
        (1..=12).contains(&m) && (1..=31).contains(&d) && near
    };
    match digits.len() {
        4 => mmdd(&digits),
        8 => digits.starts_with("20") && mmdd(&digits[4..]),
        _ => false,
    }
}

fn height_of(t: &str) -> Option<u32> {
    if let Some(k) = t.find('k') {
        let after = &t[k + 1..];
        if after.chars().all(|c| c.is_ascii_digit()) && after.len() <= 2 {
            return match &t[..k] {
                "2" => Some(1440),
                "4" => Some(2160),
                "8" => Some(4320),
                _ => None,
            };
        }
        return None;
    }
    let n: u32 = t.strip_suffix('p').unwrap_or(t).parse().ok()?;
    [360, 480, 540, 720, 810, 1080, 1440, 2160].contains(&n).then_some(n)
}

/// 本地时间的（月, 日）。
fn month_day(t: i64) -> (u32, u32) {
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&t, &mut tm);
        (tm.tm_mon as u32 + 1, tm.tm_mday as u32)
    }
}

/// v7 → 700，v7b → 702，v1.2 → 120。
fn version_number(t: &str) -> Option<u32> {
    let digits = t[1..].trim_end_matches(|c: char| c.is_ascii_alphabetic());
    let letter = t[1 + digits.len()..].bytes().next().map_or(0, |b| (b - b'a' + 1) as u32);
    digits.parse::<f64>().ok().map(|v| (v * 100.0).round() as u32 + letter)
}

/// 去掉版本后缀，得到主名和标记。
fn main_name(stem: &str, day: Option<(u32, u32)>) -> (String, Marks) {
    let mut m = Marks::default();
    let mut key: Vec<String> = Vec::new();
    // 上一段刚好是版本词时，紧跟着的一两位数字是它的编号（小样2、终版 3）。
    let mut after_mark = false;
    for (run, paren) in runs(&fold(stem)) {
        let first = run.chars().next().unwrap_or(' ');
        if first.is_ascii_alphanumeric() {
            let t = run.as_str();
            let mut hit = true;
            if is_version(t) {
                m.ver = version_number(t);
            } else if is_date(t, day) {
            } else if let Some(h) = height_of(t) {
                m.height = Some(m.height.unwrap_or(0).max(h));
            } else if is_word_n(t, "draft") {
                m.draft = true;
                m.draft_word = true;
            } else if ["preview", "prev", "rehearsal", "proxy"].iter().any(|w| is_word_n(t, w)) {
                m.draft = true;
            } else if ["raw", "nomusic", "silent", "mute", "muted", "noaudio"].iter().any(|w| is_word_n(t, w)) {
                m.raw = true;
            } else if ["final", "publish"].iter().any(|w| is_word_n(t, w)) {
                m.last = true;
            } else if ["small", "phone", "mobile", "half"].contains(&t) {
                m.phone = true;
            } else if ["bak", "old", "copy", "backup"].contains(&t) {
                m.old = true;
            } else if ["h264", "x264", "h265", "x265", "hevc", "hd", "fhd", "uhd"].contains(&t)
                || (t.ends_with("fps") || t.ends_with("mb") || t.ends_with("mib")) && first.is_ascii_digit()
                || (t.len() <= 2 && first.is_ascii_digit() && t.chars().all(|c| c.is_ascii_digit()) && (after_mark || paren))
            {
            } else {
                hit = false;
                key.push(run.clone());
            }
            after_mark = hit;
        } else {
            let mut t = run.as_str();
            let mut hit = false;
            if t == "旧" {
                m.old = true;
                t = "";
                hit = true;
            }
            'strip: while !t.is_empty() {
                for (w, kind) in [
                    ("最终版", 'f'), ("终版", 'f'), ("定稿", 'f'), ("最终", 'f'), ("成片", 'f'), ("최종본", 'f'), ("최종", 'f'),
                    ("小样", 'd'), ("样片", 'd'), ("样张", 'd'), ("预览版", 'd'), ("预览", 'd'), ("草稿", 'w'), ("초안", 'w'),
                    ("手机版", 'p'), ("手机", 'p'), ("小于", 'p'), ("旧版", 'o'), ("新版", ' '),
                ] {
                    let rest = t.strip_suffix(w).or_else(|| t.strip_prefix(w));
                    if let Some(rest) = rest {
                        match kind {
                            'f' => m.last = true,
                            'd' => m.draft = true,
                            'w' => {
                                m.draft = true;
                                m.draft_word = true;
                            }
                            'p' => m.phone = true,
                            'o' => m.old = true,
                            _ => {}
                        }
                        t = rest;
                        hit = true;
                        continue 'strip;
                    }
                }
                break;
            }
            if !t.is_empty() {
                key.push(t.to_string());
            }
            after_mark = hit;
        }
    }
    (key.join("-"), m)
}

/// 不能当作「成品」的名字：测试、对比、片段、单镜头……
fn is_scratch_video(stem: &str) -> bool {
    let f = fold(stem);
    if ["小样", "样片", "样张", "预览", "草稿", "试听", "测试", "对比", "片段", "前半", "后半", "接缝", "静帧", "备用", "演示"].iter().any(|w| f.contains(w)) {
        return true;
    }
    let rs = runs(&f);
    if rs.iter().all(|(r, _)| r.chars().all(|c| c.is_ascii_digit())) {
        return true;
    }
    rs.iter().any(|(r, _)| {
        [
            "test", "check", "chk", "spike", "cmp", "compare", "comparison", "clip", "clips", "part", "seg", "segment", "chunk",
            "slice", "sample", "samples", "demo", "probe", "take", "shot", "scene", "s", "f", "sfx", "audio", "loop", "wip",
            "try", "tmp", "temp", "partial", "before", "side", "fix", "crop", "zoom", "spec", "ref", "reference", "orig", "original",
        ]
        .iter()
        .any(|w| is_word_n(r, w))
    })
}

/// 不管在哪个文件夹，这些视频都不碰：原片、录屏、相机文件、AI 平台花钱生成的片段。
fn is_source_video(stem: &str) -> bool {
    let f = fold(stem);
    if ["原片", "原视频", "素材", "录屏", "屏幕录制", "实拍", "参考", "录像", "母带"].iter().any(|w| f.contains(w)) {
        return true;
    }
    let rs = runs(&f);
    let camera = ["img", "dsc", "dscf", "dscn", "mvi", "gopr", "gx", "vid", "pxl", "dji", "mov", "footage", "camera", "rec", "recording", "screenrecording"];
    let ai = [
        "seedance", "seedream", "kling", "runway", "sora", "veo", "vidu", "hailuo", "pika", "luma", "higgsfield", "wan", "jimeng",
        "即梦", "可灵", "海螺", "gen3", "gen4",
    ];
    // 平台作品号（抖音、X 的 18~19 位数字）：多半是下载来的参考。
    rs.iter().any(|(r, _)| {
        let letters = r.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
        camera.contains(&letters) || ai.contains(&letters) || ai.contains(&r.as_str()) || (r.len() >= 15 && r.chars().all(|c| c.is_ascii_digit()))
    })
}

// --------- 逐帧画面

#[derive(Debug, Clone, PartialEq)]
struct FrameInfo {
    count: usize,
    first: String,
    last: String,
    /// 前缀像不像逐帧画面（f_、frame、空…）。不像的（wall_、page_）也列出，但不勾。
    frame_like: bool,
}

/// 一个目录里的全部文件是不是一串连续编号的图片。不是就说明原因。
fn frame_info<'a>(names: impl Iterator<Item = &'a str>) -> Result<FrameInfo, String> {
    let mut series: Option<(String, String)> = None;
    let mut nums: Vec<(u64, &str)> = Vec::new();
    for name in names {
        if is_noise(name) {
            continue;
        }
        let (stem, ext) = split_ext(name);
        if !IMAGE_EXT.contains(&ext.as_str()) {
            return Err(format!("里面有不是图片的文件：{name}"));
        }
        let digits = stem.len() - stem.trim_end_matches(|c: char| c.is_ascii_digit()).len();
        if digits == 0 {
            return Err(format!("里面有不带编号的图片：{name}"));
        }
        if digits > 8 {
            return Err(format!("编号太长，像是下载来的作品号：{name}"));
        }
        let prefix = fold(&stem[..stem.len() - digits]);
        match &series {
            None => series = Some((prefix, ext)),
            Some((p, e)) if *p == prefix && *e == ext => {}
            Some(_) => return Err(format!("里面不止一串编号图片：{name}")),
        }
        nums.push((stem[stem.len() - digits..].parse().unwrap_or(0), name));
    }
    let n = nums.len();
    if n < MIN_FRAMES {
        return Err(format!("只有 {n} 张编号图片，少于 {MIN_FRAMES} 张"));
    }
    nums.sort();
    let (lo, hi) = (nums[0], nums[n - 1]);
    let span = (hi.0 - lo.0 + 1) as usize;
    if span > n + n / 20 + 2 {
        return Err(format!("编号不连续：{n} 张图片，编号从 {} 到 {}", lo.0, hi.0));
    }
    let prefix = series.map(|s| s.0).unwrap_or_default();
    let letters = prefix.trim_matches(|c: char| !c.is_alphanumeric());
    let camera = ["img", "dsc", "dscf", "dscn", "mg", "gopr", "p", "photo", "scan", "scr", "screenshot", "截屏", "照片", "扫描", "手绘", "原画"];
    if camera.contains(&letters) {
        return Err(format!("名字像照片、扫描件或手绘：{}", lo.1));
    }
    let frame_like = ["", "f", "fr", "frame", "frames", "out", "render", "r", "seq", "element"].contains(&letters);
    Ok(FrameInfo { count: n, first: lo.1.to_string(), last: hi.1.to_string(), frame_like })
}

// ---------------------------------------------------------------------------
// 遍历。只用 lstat 和 readdir，不跟随符号链接、不跨卷、不下载云端占位文件。

/// 专用线程池，不和智能清理抢全局的，也不占空间树的那个（扫整个家目录时它要忙十几秒）。
/// 线程上关掉「读到云端占位文件就下载」，读文件也不改访问时间。
fn pool() -> &'static rayon::ThreadPool {
    static POOL: OnceLock<rayon::ThreadPool> = OnceLock::new();
    POOL.get_or_init(|| {
        let n = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(2, 8);
        rayon::ThreadPoolBuilder::new()
            .num_threads(n)
            .stack_size(8 << 20)
            .thread_name(|i| format!("gleam-video-{i}"))
            .start_handler(|_| harden_current_thread(QOS_CLASS_USER_INITIATED))
            .build()
            .expect("建不了线程池")
    })
}

#[derive(Debug, Clone, Copy, Default)]
struct Totals {
    bytes: u64,
    files: u64,
    /// 最新的文件修改时间，0 = 没有文件。
    newest: i64,
    /// 有读不了的目录、挂载点或云端占位文件，内容不全。
    holes: u32,
}

impl Totals {
    fn add(&mut self, o: Totals) {
        self.bytes += o.bytes;
        self.files += o.files;
        self.newest = self.newest.max(o.newest);
        self.holes += o.holes;
    }
}

struct FileEnt {
    name: String,
    len: u64,
    alloc: u64,
    mtime: i64,
    /// 开始写的时间：渲染要好几分钟，途中改的源码不会进这一版。拷贝来的文件创建时间更晚，用修改时间。
    begun: i64,
    ino: u64,
    nlink: u64,
    flags: u32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Opaque {
    NodeModules,
    Venv,
    Other,
}

struct Dir {
    name: String,
    dev: u64,
    ino: u64,
    files: Vec<FileEnt>,
    dirs: Vec<Dir>,
    links: Vec<(String, PathBuf)>,
    /// 里面的内容只算了总数、没有逐个留下的目录。
    opaque: Option<Opaque>,
    /// 包括子目录。opaque 的不算进 newest：装依赖不等于在做片子。
    total: Totals,
    /// 套接字、名字不是 UTF-8 的条目之类。
    odd: u32,
    /// opaque 目录自己里面最新的文件时间。
    inner_newest: i64,
}

impl Dir {
    fn has_file(&self, name: &str) -> bool {
        self.files.iter().any(|f| f.name == name)
    }
    fn child(&self, name: &str) -> Option<&Dir> {
        self.dirs.iter().find(|d| d.name == name)
    }
    /// 内容完整、没有读不了的部分。
    fn complete(&self) -> bool {
        self.total.holes == 0 && self.odd == 0 && self.dirs.iter().all(|d| d.complete())
    }
}

/// 遍历一棵子树。`dir` 已经确认是真实目录（不是符号链接）。
fn walk_dir(path: &Path, name: String, md: &fs::Metadata, depth: usize, cancel: &AtomicBool) -> Dir {
    let mut d = Dir {
        name,
        dev: md.dev(),
        ino: md.ino(),
        files: Vec::new(),
        dirs: Vec::new(),
        links: Vec::new(),
        opaque: None,
        total: Totals::default(),
        odd: 0,
        inner_newest: 0,
    };
    let lower = d.name.to_ascii_lowercase();
    d.opaque = match lower.as_str() {
        "node_modules" => Some(Opaque::NodeModules),
        ".git" | "__pycache__" => Some(Opaque::Other),
        "target" if path.join("CACHEDIR.TAG").is_file() => Some(Opaque::Other),
        n if (n.starts_with(".venv") || n.starts_with("venv") || n == "env") && path.join("pyvenv.cfg").is_file() => Some(Opaque::Venv),
        _ => None,
    };
    if d.opaque.is_some() {
        let mut t = measure(path, md.dev(), depth, cancel);
        d.inner_newest = std::mem::take(&mut t.newest);
        d.total = t;
        if d.opaque == Some(Opaque::NodeModules) {
            // 这两个要单独列，记下身份和大小；它们的字节已经算在上面了。
            for sub in [".cache", ".remotion"] {
                let p = path.join(sub);
                if let Ok(m) = fs::symlink_metadata(&p) {
                    if m.is_dir() && m.dev() == md.dev() {
                        let total = measure(&p, m.dev(), depth + 1, cancel);
                        d.dirs.push(Dir {
                            name: sub.into(), dev: m.dev(), ino: m.ino(), files: vec![], dirs: vec![], links: vec![],
                            opaque: Some(Opaque::Other), total, odd: 0, inner_newest: total.newest,
                        });
                    }
                }
            }
        }
        return d;
    }
    if md.st_flags() & SF_DATALESS != 0 || depth > MAX_DEPTH || cancel.load(Ordering::Relaxed) {
        d.total.holes += 1;
        return d;
    }
    let Ok(rd) = fs::read_dir(path) else {
        d.total.holes += 1;
        return d;
    };
    let mut subs: Vec<(PathBuf, String, fs::Metadata)> = Vec::new();
    for e in rd {
        let Ok(e) = e else {
            d.total.holes += 1;
            continue;
        };
        let Ok(name) = e.file_name().into_string() else {
            d.odd += 1;
            continue;
        };
        let Ok(m) = e.metadata() else {
            d.total.holes += 1;
            continue;
        };
        let ft = m.file_type();
        if ft.is_symlink() {
            d.links.push((name, fs::read_link(e.path()).unwrap_or_default()));
        } else if ft.is_dir() {
            if m.dev() != md.dev() {
                d.total.holes += 1; // 挂载点
            } else {
                subs.push((e.path(), name, m));
            }
        } else if ft.is_file() {
            if m.st_flags() & SF_DATALESS != 0 {
                d.total.holes += 1; // 只在云端
            }
            d.total.bytes += allocated_bytes(&m);
            d.total.files += 1;
            if !is_noise(&name) {
                d.total.newest = d.total.newest.max(m.mtime());
            }
            d.files.push(FileEnt {
                name, len: m.len(), alloc: allocated_bytes(&m), mtime: m.mtime(), begun: m.mtime().min(m.st_birthtime()), ino: m.ino(),
                nlink: m.nlink(), flags: m.st_flags(),
            });
        } else {
            d.odd += 1;
        }
    }
    d.dirs = subs.into_par_iter().map(|(p, n, m)| walk_dir(&p, n, &m, depth + 1, cancel)).collect();
    d.dirs.sort_by(|a, b| a.name.cmp(&b.name));
    d.files.sort_by(|a, b| a.name.cmp(&b.name));
    for s in &d.dirs {
        d.total.add(s.total);
    }
    d
}

/// 只算总数，不留下名字。
fn measure(path: &Path, dev: u64, depth: usize, cancel: &AtomicBool) -> Totals {
    let mut t = Totals::default();
    if depth > MAX_DEPTH || cancel.load(Ordering::Relaxed) {
        t.holes += 1;
        return t;
    }
    let Ok(rd) = fs::read_dir(path) else {
        t.holes += 1;
        return t;
    };
    let mut subs = Vec::new();
    for e in rd.flatten() {
        let Ok(m) = e.metadata() else { continue };
        if m.is_dir() {
            if m.dev() == dev {
                subs.push(e.path());
            }
        } else if m.is_file() {
            t.bytes += allocated_bytes(&m);
            t.files += 1;
            t.newest = t.newest.max(m.mtime());
        }
    }
    let rest = subs.into_par_iter().map(|p| measure(&p, dev, depth + 1, cancel)).reduce(Totals::default, |mut a, b| {
        a.add(b);
        a
    });
    t.add(rest);
    t
}

/// 删掉这个文件真正能腾出多少：APFS 克隆共用的块不算。取不到就用占用大小。
fn private_bytes(path: &Path, alloc: u64, flags: u32) -> u64 {
    if alloc == 0 || flags & libc::UF_COMPRESSED != 0 {
        return alloc;
    }
    crate::reclaim::private_size(path).map_or(alloc, |p| p.min(alloc))
}

/// 一组文件一起删能腾出多少。硬链接：全部链接都在这组里才算一次，外面还有就算 0。
fn reclaim_files(files: Vec<(PathBuf, u64, u32, u64, u64)>) -> u64 {
    // (路径, 占用, 标志, ino, nlink)
    let mut links: HashMap<u64, (u64, u64, usize)> = HashMap::new();
    let mut plain = Vec::with_capacity(files.len());
    for (i, f) in files.iter().enumerate() {
        if f.4 > 1 {
            let e = links.entry(f.3).or_insert((0, f.4, i));
            e.0 += 1;
        } else {
            plain.push(i);
        }
    }
    plain.extend(links.values().filter(|(seen, nlink, _)| seen >= nlink).map(|(_, _, i)| *i));
    plain.par_iter().with_min_len(32).map(|&i| private_bytes(&files[i].0, files[i].1, files[i].2)).sum()
}

fn collect_files(path: &Path, d: &Dir, out: &mut Vec<(PathBuf, u64, u32, u64, u64)>) {
    for f in &d.files {
        out.push((path.join(&f.name), f.alloc, f.flags, f.ino, f.nlink));
    }
    for s in &d.dirs {
        collect_files(&path.join(&s.name), s, out);
    }
}

fn reclaim_dir(path: &Path, d: &Dir, cancel: &AtomicBool) -> u64 {
    let mut files = Vec::new();
    if d.opaque.is_some() {
        list_opaque(path, d.dev, 0, cancel, &mut files);
    } else {
        collect_files(path, d, &mut files);
    }
    reclaim_files(files)
}

fn list_opaque(path: &Path, dev: u64, depth: usize, cancel: &AtomicBool, out: &mut Vec<(PathBuf, u64, u32, u64, u64)>) {
    if depth > MAX_DEPTH || cancel.load(Ordering::Relaxed) {
        return;
    }
    let Ok(rd) = fs::read_dir(path) else { return };
    let mut subs = Vec::new();
    for e in rd.flatten() {
        let Ok(m) = e.metadata() else { continue };
        if m.is_dir() && m.dev() == dev {
            subs.push(e.path());
        } else if m.is_file() {
            out.push((e.path(), allocated_bytes(&m), m.st_flags(), m.ino(), m.nlink()));
        }
    }
    let rest: Vec<_> = subs
        .into_par_iter()
        .map(|p| {
            let mut v = Vec::new();
            list_opaque(&p, dev, depth + 1, cancel, &mut v);
            v
        })
        .collect();
    out.extend(rest.into_iter().flatten());
}

// ---------------------------------------------------------------------------
// 时长和画面大小。只读文件头里的几个字段，用来确认「成品和它真的是同一支」；
// 光看名字和时间，会把竖版的旧稿算到横版成品头上。

#[derive(Debug, Clone, Copy, PartialEq)]
struct Shape {
    secs: f64,
    /// 0 = 没有画面（音频）。
    w: u32,
    h: u32,
}

impl Shape {
    /// 时长相差不超过两成，画面比例一样。
    fn same_cut(&self, o: &Shape) -> bool {
        let long = self.secs.max(o.secs);
        let ratio = |s: &Shape| s.w as f64 / s.h as f64;
        let same_ratio = self.w == 0 || o.w == 0 || (ratio(self) / ratio(o) - 1.0).abs() < 0.03;
        long > 0.0 && (self.secs - o.secs).abs() <= long * 0.2 && same_ratio
    }
    /// 几乎一样长：差一秒以内，或者 `part`（百分之几）以内。
    fn same_length(&self, o: &Shape, part: f64) -> bool {
        (self.secs - o.secs).abs() <= (self.secs.max(o.secs) * part).max(1.0)
    }
}

/// 草稿、母版、混音和成品最多差这么多，才算同一个剪辑。
const EXACT: f64 = 0.01;
/// 「多余的视频」里，小样和保留的那个差得比这多，就不劝人移走。
const NEAR: f64 = 0.02;

fn be(b: &[u8]) -> u64 {
    b.iter().fold(0, |a, &x| a << 8 | x as u64)
}

/// 一层 box：(类型, 内容开始, 内容结束)。最多看 64 个，遇到不合理的大小就停。
fn boxes(f: &fs::File, mut at: u64, end: u64) -> Vec<([u8; 4], u64, u64)> {
    let mut out = Vec::new();
    while out.len() < 64 && at + 8 <= end {
        let mut h = [0u8; 16];
        if f.read_exact_at(&mut h[..8], at).is_err() {
            break;
        }
        let (mut size, mut head) = (be(&h[..4]), 8);
        if size == 1 {
            if f.read_exact_at(&mut h[8..], at + 8).is_err() {
                break;
            }
            (size, head) = (be(&h[8..]), 16);
        } else if size == 0 {
            size = end - at;
        }
        if size < head || size > end - at {
            break;
        }
        out.push(([h[4], h[5], h[6], h[7]], at + head, at + size));
        at += size;
    }
    out
}

fn mp4_shape(path: &Path, len: u64) -> Option<Shape> {
    use std::os::unix::fs::OpenOptionsExt;
    let f = fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(path).ok()?;
    let moov = boxes(&f, 0, len).into_iter().find(|b| &b.0 == b"moov")?;
    let parts = boxes(&f, moov.1, moov.2);
    let read = |at: u64, end: u64, n: usize| -> Option<Vec<u8>> {
        let mut b = vec![0u8; n.min((end - at) as usize)];
        f.read_exact_at(&mut b, at).ok()?;
        Some(b)
    };
    let mvhd = parts.iter().find(|b| &b.0 == b"mvhd")?;
    let b = read(mvhd.1, mvhd.2, 32)?;
    let (scale, dur) = match b.first()? {
        1 => (be(b.get(20..24)?), be(b.get(24..32)?)),
        _ => (be(b.get(12..16)?), be(b.get(16..20)?)),
    };
    if scale == 0 {
        return None;
    }
    let mut size = (0, 0);
    for t in parts.iter().filter(|b| &b.0 == b"trak") {
        let Some(tk) = boxes(&f, t.1, t.2).into_iter().find(|b| &b.0 == b"tkhd") else { continue };
        let b = read(tk.1, tk.2, 96)?;
        // 宽高是最后 8 个字节，16.16 定点数；前面是 3x3 矩阵，转了 90 度的 a 是 0。
        let at = if b.first() == Some(&1) { 88 } else { 76 };
        let (Some(w), Some(h), Some(a)) = (b.get(at..at + 4), b.get(at + 4..at + 8), b.get(at - 36..at - 32)) else { continue };
        let (w, h) = ((be(w) >> 16) as u32, (be(h) >> 16) as u32);
        if w > 0 && h > 0 {
            size = if be(a) == 0 { (h, w) } else { (w, h) };
            break;
        }
    }
    Some(Shape { secs: dur as f64 / scale as f64, w: size.0, h: size.1 })
}

/// wav 的时长：总字节数除以每秒字节数。
fn wav_shape(path: &Path, len: u64) -> Option<Shape> {
    let f = fs::File::open(path).ok()?;
    let mut b = [0u8; 4096];
    let n = f.read_at(&mut b, 0).ok()?;
    let b = &b[..n];
    if !(b.starts_with(b"RIFF") || b.starts_with(b"RF64")) {
        return None;
    }
    let at = b.windows(4).position(|w| w == b"fmt ")?;
    let rate = u32::from_le_bytes(b.get(at + 16..at + 20)?.try_into().ok()?);
    (rate > 0).then(|| Shape { secs: len as f64 / rate as f64, w: 0, h: 0 })
}

fn shape_of(path: &Path, len: u64) -> Option<Shape> {
    match split_ext(&path.file_name()?.to_string_lossy()).1.as_str() {
        "mp4" | "mov" | "m4v" => mp4_shape(path, len),
        "wav" | "w64" => wav_shape(path, len),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// 谁正开着这些文件

#[derive(Debug, Clone)]
struct OpenPath {
    proc_name: String,
    path: PathBuf,
}

/// 当前用户的进程打开着的文件，和（除了终端 shell 之外）它们的工作目录。
/// 只要 `under` 下面的。看不到别的用户的进程。
fn open_paths(under: &Path) -> Vec<OpenPath> {
    let me = std::process::id() as i32;
    let mut out = Vec::new();
    for pid in procs::all_pids().into_iter().filter(|&p| p != me) {
        let paths = paths_of(pid, under);
        if paths.is_empty() || procs::is_own_helper(pid) || procs::is_indexer(pid) {
            continue;
        }
        let mut name = procs::proc_name(pid);
        if name.is_empty() {
            // 名字都查不到：要么刚好退出了，那就没在用；要么还活着，照样算在用。
            if !procs::is_alive(pid) {
                continue;
            }
            name = format!("进程 {pid}");
        }
        for (path, is_cwd) in paths {
            if !is_cwd || procs::stays_in_folder(pid, &name) {
                out.push(OpenPath { proc_name: name.clone(), path });
            }
        }
    }
    out
}

/// 一个进程在 `under` 下面打开着的文件（false）和工作目录（true）。
fn paths_of(pid: i32, under: &Path) -> Vec<(PathBuf, bool)> {
    let mine = |raw: &[u8]| Some(Path::new(std::ffi::OsStr::from_bytes(raw))).filter(|p| p.starts_with(under)).map(Path::to_path_buf);
    let mut out = Vec::new();
    out.extend(procs::cwd_of(pid).and_then(|p| mine(&p)).map(|p| (p, true)));
    procs::each_open_file(pid, &mut |vi, flags| {
        // O_EVTONLY 只是在监视改动，不算打开。
        if flags & procs::O_EVTONLY == 0 {
            out.extend(mine(procs::vnode_path(vi)).map(|p| (p, false)));
        }
    });
    out
}

fn users_of(open: &[OpenPath], path: &Path) -> Vec<String> {
    let mut v: Vec<String> = open.iter().filter(|o| o.path.starts_with(path)).map(|o| o.proc_name.clone()).collect();
    v.sort();
    v.dedup();
    v
}

// ---------------------------------------------------------------------------
// git。只读：`--no-optional-locks` 不会去刷新 .git/index。

fn git_binary() -> Option<&'static Path> {
    static GIT: OnceLock<Option<PathBuf>> = OnceLock::new();
    // 不用 /usr/bin/git：没装命令行工具时它会弹出安装窗口。
    GIT.get_or_init(|| {
        [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
        .iter()
        .map(PathBuf::from)
        .find(|p| p.is_file())
    })
    .as_deref()
}

/// 在 `dir` 里问仓库 `repo`。
///
/// 只认 `repo` 自己：它的 `.git` 坏了的话，git 会接着往上找，拿外面那个大仓库的状态来充数，
/// 「查不出来」就成了「没有改动」。所以在 `repo` 的上一层拦住。
fn git_run(repo: &Path, dir: &Path, args: &[&str]) -> Option<String> {
    let mut cmd = Command::new(git_binary()?);
    cmd.arg("--no-optional-locks")
        .args(["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.quotepath=false"])
        .arg("-C")
        .arg(dir)
        .args(args)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env("GIT_CEILING_DIRECTORIES", repo.parent().unwrap_or(repo))
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = cmd.spawn().ok()?;
    let mut pipe = child.stdout.take()?;
    // 另起线程读，免得输出太多把管道塞满。
    let reader = std::thread::spawn(move || {
        let mut s = Vec::new();
        let _ = pipe.read_to_end(&mut s);
        s
    });
    let start = Instant::now();
    let ok = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st.success(),
            Ok(None) if start.elapsed() < Duration::from_secs(6) => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break false;
            }
        }
    };
    let text = reader.join().ok()?;
    ok.then(|| String::from_utf8_lossy(&text).into_owned())
}

/// `dir` 所在的仓库：往上找到扫描根目录为止（工程可能是一个大仓库里的子目录）。
fn repo_above(dir: &Path, root: &Path) -> Option<PathBuf> {
    dir.ancestors().take_while(|a| a.starts_with(root)).find(|a| a.join(".git").symlink_metadata().is_ok()).map(Path::to_path_buf)
}

/// 仓库 `repo` 的状态，没提交的改动只数 `dir` 下面的。
fn repo_state(repo: &Path, dir: &Path) -> RepoState {
    let dirty = git_run(repo, dir, &["status", "--porcelain", "--ignore-submodules=all", "--", "."]).map(|s| s.lines().count() as u32);
    let remote = git_run(repo, repo, &["remote"]).is_some_and(|s| !s.trim().is_empty());
    // --all 除了分支还有 HEAD：没有分支指着的提交（detached HEAD）也算。标签、notes 说不清推没推，不算；stash 另外数。
    let unpushed = git_run(repo, repo, &["rev-list", "--count", "--exclude=refs/stash", "--exclude=refs/tags/*", "--exclude=refs/notes/*", "--all", "--not", "--remotes"])
        .and_then(|s| s.trim().parse().ok());
    RepoState { path: repo.to_string_lossy().into_owned(), dirty, unpushed, remote, ..Default::default() }
}

/// 被忽略也没关系的：依赖、缓存、输出、系统和编辑器自己的文件，都能重新生成。`rel` 是相对仓库的路径。
fn is_regenerable(rel: &str) -> bool {
    rel.split('/').any(|c| {
        let f = fold(c);
        matches!(
            f.as_str(),
            "node_modules" | "__pycache__" | "venv" | "env" | "target" | "dist" | "coverage" | ".ds_store" | "thumbs.db" | ".next" | ".nuxt" | ".turbo" | ".vite"
                | ".parcel-cache" | ".svelte-kit" | ".remotion" | ".venv" | ".mypy_cache" | ".pytest_cache" | ".ruff_cache" | ".gradle" | ".idea" | ".vscode"
        ) || f.starts_with(".venv")
            || f.ends_with(".log")
            || f.ends_with(".pyc")
            || f.ends_with(".tsbuildinfo")
            || role(&f) == Role::Output
    })
}

impl RepoState {
    /// 移走整个文件夹 `target` 之前再查三样：它有没有东西在这个仓库里、有哪些是被忽略的、stash 会不会跟着走。
    /// 「没有改动、都推送了」说的只是 git 知道的部分，这三样都不在里面。`others`：另外报告的仓库，不当成被忽略的东西。
    fn look_closer(&mut self, target: &Path, others: &[PathBuf]) {
        let repo = PathBuf::from(&self.path);
        // 仓库就在要移的文件夹里面时，看整个仓库。
        let dir = if repo.starts_with(target) { repo.as_path() } else { target };
        self.tracked = git_run(&repo, dir, &["ls-files", "-z", "--", "."]).map(|s| !s.is_empty());
        let list = git_run(&repo, dir, &["status", "--porcelain", "-z", "--ignored=matching", "--ignore-submodules=all", "--", "."]);
        self.ignored = list.map(|s| {
            let mut n = 0;
            for rel in s.split('\0').filter_map(|l| l.strip_prefix("!! ")) {
                let at = repo.join(rel.trim_end_matches('/'));
                // 这个文件夹整个被忽略时，git 说的是它自己，或者上一层；里面别的仓库各说各的。
                let itself = dir.starts_with(&at);
                if others.contains(&at) || !itself && is_regenerable(rel) {
                    continue;
                }
                n += 1;
                if self.ignored_some.len() < 5 {
                    self.ignored_some.push(if itself { dir } else { &at }.to_string_lossy().into_owned());
                }
            }
            n
        });
        // 只有 .git 文件夹自己也在里面，stash 才会跟着走（worktree 和子模块的 .git 是一个文件，内容在别处）。
        self.stashes = if repo.starts_with(target) && repo.join(".git").symlink_metadata().is_ok_and(|m| m.is_dir()) {
            git_run(&repo, &repo, &["for-each-ref", "--format=x", "refs/stash"]).and_then(|s| {
                if s.trim().is_empty() {
                    return Some(0);
                }
                git_run(&repo, &repo, &["stash", "list", "--format=%H"]).map(|s| (s.lines().count() as u32).max(1))
            })
        } else {
            Some(0)
        };
    }
}

/// 提交的时间。没有提交、查不出来都是空的。
fn commit_times(repo: &Path) -> Vec<i64> {
    git_run(repo, repo, &["log", "--branches", "--max-count=20000", "--format=%ct"])
        .map(|s| s.lines().filter_map(|l| l.trim().parse().ok()).collect())
        .unwrap_or_default()
}

/// 树里面每一个带 `.git` 的目录（文件夹、文件都算：子模块和 worktree 里它是一个文件），不进依赖目录。
fn repos_in(path: &Path, d: &Dir, out: &mut Vec<PathBuf>) {
    if d.child(".git").is_some() || d.has_file(".git") || d.links.iter().any(|(n, _)| n == ".git") {
        out.push(path.to_path_buf());
    }
    for s in d.dirs.iter().filter(|s| s.opaque.is_none()) {
        repos_in(&path.join(&s.name), s, out);
    }
}

/// 几个仓库合起来：数字相加，有一个查不出来就是查不出来，有一个没远端就是没远端。
fn combine_repos(repos: &[RepoState], project: &Path) -> Option<GitInfo> {
    (!repos.is_empty()).then(|| GitInfo {
        dirty: repos.iter().map(|r| r.dirty).sum(),
        unpushed: repos.iter().map(|r| r.unpushed).sum(),
        remote: repos.iter().all(|r| r.remote),
        nested: repos.iter().map(|r| &r.path).filter(|p| !project.starts_with(p)).cloned().collect(),
    })
}

/// 仓库要在移走之前提醒什么。都已经 [`RepoState::look_closer`] 过。
fn repo_warnings(repos: &[RepoState]) -> Vec<&'static str> {
    let mut w = Vec::new();
    if repos.iter().any(|r| r.dirty.is_none() || r.unpushed.is_none() || r.tracked.is_none() || r.ignored.is_none() || r.stashes.is_none()) {
        w.push("git_unknown");
    }
    if repos.iter().any(|r| r.dirty.unwrap_or(0) > 0) {
        w.push("git_dirty");
    }
    // 一个文件都不在 git 里、又没有列成「没提交」的，也是被忽略的。
    if repos.iter().any(|r| r.ignored.unwrap_or(0) > 0 || r.tracked == Some(false) && r.dirty == Some(0)) {
        w.push("git_ignored");
    }
    if repos.iter().any(|r| r.stashes.unwrap_or(0) > 0) {
        w.push("git_stash");
    }
    if repos.iter().any(|r| r.unpushed.unwrap_or(0) > 0 || !r.remote) {
        w.push("git_unpushed");
    }
    w
}

// ---------------------------------------------------------------------------
// 找工程

/// 一层目录里的名字，不 stat。
#[derive(Default)]
struct Names {
    files: Vec<String>,
    dirs: Vec<String>,
    links: Vec<String>,
    /// 有条目读不出来，名单不全。
    holes: bool,
}

fn list_names(dir: &Path) -> std::io::Result<Names> {
    let mut n = Names::default();
    for e in fs::read_dir(dir)? {
        let Ok((name, ft)) = e.and_then(|e| Ok((e.file_name(), e.file_type()?))) else {
            n.holes = true;
            continue;
        };
        let Ok(name) = name.into_string() else { continue };
        if ft.is_symlink() {
            n.links.push(name);
        } else if ft.is_dir() {
            n.dirs.push(name);
        } else {
            n.files.push(name);
        }
    }
    Ok(n)
}

/// 强标记。看见就是工程。
fn strong_kind(dir: &Path, n: &Names) -> Option<&'static str> {
    let mut plan = false;
    let mut ai = (false, false);
    for f in &n.files {
        let f = nfc(f);
        if f.starts_with("remotion.config.") {
            return Some("remotion");
        }
        match f.as_str() {
            "hyperframes.json" => return Some("hyperframes"),
            "manim.cfg" => return Some("manim"),
            "立项单.md" | "分镜表.md" => plan = true,
            "项目.json" => ai.0 = true,
            "shots.json" | "账本.jsonl" | "要求清单.md" | "进度.md" => ai.1 = true,
            _ => {}
        }
    }
    if n.files.iter().any(|f| f == "package.json") {
        if let Some(k) = package_kind(&dir.join("package.json")) {
            return Some(k);
        }
    }
    if ai.0 && ai.1 {
        return Some("ai-video");
    }
    plan.then_some("workflow")
}

fn read_small(path: &Path, max: u64) -> Option<String> {
    let md = fs::symlink_metadata(path).ok()?;
    if !md.is_file() || md.len() > max || md.st_flags() & SF_DATALESS != 0 {
        return None;
    }
    fs::read(path).ok().map(|b| String::from_utf8_lossy(&b).into_owned())
}

fn package_kind(path: &Path) -> Option<&'static str> {
    let v: Value = serde_json::from_str(&read_small(path, 1 << 20)?).ok()?;
    let mut kind = None;
    for key in ["dependencies", "devDependencies"] {
        for name in v.get(key).and_then(Value::as_object).into_iter().flat_map(|m| m.keys()) {
            if name == "remotion" || name.starts_with("@remotion/") {
                return Some("remotion");
            }
            if name.starts_with("@motion-canvas/") {
                kind = Some("motion-canvas");
            }
            if name == "hyperframes" {
                kind = Some("hyperframes");
            }
        }
    }
    kind
}

fn is_render_script(name: &str) -> bool {
    let (stem, ext) = split_ext(name);
    let s = fold(stem);
    CODE_EXT.contains(&ext.as_str()) && (s.starts_with("render") || s.ends_with("render") || s.contains("_render") || s.contains("-render") || s.contains("渲染"))
}

fn is_audio_script(name: &str) -> bool {
    let (stem, ext) = split_ext(name);
    let s = fold(stem);
    CODE_EXT.contains(&ext.as_str())
        && ["audio", "mix", "master", "sound", "score", "sfx", "music", "bgm", "stem"].iter().any(|w| s.starts_with(w))
}

/// 弱标记：输出文件夹里有逐帧画面，同时有渲染脚本，或者输出文件夹里就有成品视频。
fn weak_kind(dir: &Path, n: &Names) -> bool {
    let outs: Vec<&String> = n.dirs.iter().filter(|d| role(d) == Role::Output).collect();
    if outs.is_empty() {
        return false;
    }
    let mut film = false;
    let mut frames = false;
    for o in outs {
        let root = dir.join(o);
        let Ok(names) = list_names(&root) else { continue };
        film |= names.files.iter().any(|f| is_video(f) && !is_scratch_video(split_ext(f).0) && !is_source_video(split_ext(f).0));
        frames |= has_frames(&root, &names, 0);
    }
    if !frames {
        return false;
    }
    film || n.files.iter().any(|f| is_render_script(f))
        || n.dirs.iter().any(|d| {
            matches!(fold(d).as_str(), "tools" | "scripts" | "src" | "源码" | "bin")
                && list_names(&dir.join(d)).is_ok_and(|n| n.files.iter().any(|f| is_render_script(f)))
        })
}

fn has_frames(dir: &Path, n: &Names, depth: usize) -> bool {
    if n.dirs.is_empty() && n.links.is_empty() && frame_info(n.files.iter().map(String::as_str)).is_ok() {
        return true;
    }
    depth < 3
        && n.dirs.iter().filter(|d| role(d) != Role::Protected).any(|d| {
            let p = dir.join(d);
            list_names(&p).is_ok_and(|n| has_frames(&p, &n, depth + 1))
        })
}

/// 往下找工程时不进这些目录。
fn skip_when_finding(name: &str) -> bool {
    let f = fold(name);
    f.starts_with('.')
        || matches!(f.as_str(), "node_modules" | "library" | "target" | "venv" | "site-packages" | "__pycache__" | "skills" | "template" | "templates")
        // 剪辑软件自己的工程库：只看不动。
        || matches!(f.as_str(), "jianyingpro" | "capcut" | "davinci resolve" | "resolve project library" | "final cut backups")
        || f.starts_with("模板")
        || PACKAGE_EXT.contains(&split_ext(&f).1.as_str())
}

fn project_kind(dir: &Path, names: &Names) -> Option<&'static str> {
    strong_kind(dir, names).or_else(|| weak_kind(dir, names).then_some("frames"))
}

/// 找到的工程，和找的路上看到的符号链接（链接本身的路径 → 解析后的目标）。
#[derive(Default)]
struct Found {
    projects: Vec<(PathBuf, &'static str)>,
    links: Vec<(PathBuf, PathBuf)>,
}

fn find_projects(dir: &Path, depth: usize, cancel: &AtomicBool) -> Found {
    let mut out = Found::default();
    if cancel.load(Ordering::Relaxed) {
        return out;
    }
    let Ok(names) = list_names(dir) else { return out };
    for l in &names.links {
        let p = dir.join(l);
        if let Ok(t) = p.canonicalize() {
            out.links.push((p, t));
        }
    }
    // 根目录自己从来不算工程：不然整个 ~/Projects 会被当成一个。
    if depth > 0 {
        if let Some(kind) = project_kind(dir, &names) {
            // 嵌套的标记归最外层，不再往里找。
            out.projects.push((dir.to_path_buf(), kind));
            return out;
        }
    }
    if depth >= MAX_FIND_DEPTH {
        return out;
    }
    let subs: Vec<Found> = names
        .dirs
        .par_iter()
        .filter(|n| !skip_when_finding(n))
        .map(|n| dir.join(n))
        .filter(|p| fs::symlink_metadata(p).is_ok_and(|m| m.is_dir() && m.st_flags() & SF_DATALESS == 0))
        .map(|p| find_projects(&p, depth + 1, cancel))
        .collect();
    for s in subs {
        out.projects.extend(s.projects);
        out.links.extend(s.links);
    }
    out
}

/// 从 `root` 往下走到 `path`，第一个是工程的目录。和 [`find_projects`] 用同一套判断。
fn project_above(root: &Path, path: &Path) -> Option<(PathBuf, &'static str)> {
    let rest = path.strip_prefix(root).ok()?;
    let mut at = root.to_path_buf();
    for (i, c) in rest.components().enumerate() {
        if i >= MAX_FIND_DEPTH {
            return None;
        }
        let name = c.as_os_str().to_str()?;
        if skip_when_finding(name) {
            return None;
        }
        at.push(name);
        if !fs::symlink_metadata(&at).ok()?.is_dir() {
            return None;
        }
        if let Some(kind) = project_kind(&at, &list_names(&at).ok()?) {
            return Some((at, kind));
        }
    }
    None
}

/// 扫描根目录，解析成真实路径。
fn resolve_roots(home: &Path, wanted: &Option<Vec<String>>) -> (Vec<PathBuf>, Vec<RootInfo>) {
    let list: Vec<PathBuf> = match wanted {
        Some(v) => v.iter().map(PathBuf::from).collect(),
        None => DEFAULT_ROOTS.iter().map(|n| home.join(n)).collect(),
    };
    let mut ok: Vec<PathBuf> = Vec::new();
    let mut info = Vec::new();
    for p in list {
        let shown = p.to_string_lossy().into_owned();
        let state = match fs::symlink_metadata(&p) {
            Err(_) => "missing",
            Ok(m) if !m.is_dir() => "refused",
            Ok(_) => match p.canonicalize() {
                // 家目录自己不能当根目录，家目录外面的也不行。
                Ok(real) if real != home && real.starts_with(home) => match fs::read_dir(&real) {
                    Ok(_) => {
                        ok.push(real);
                        "ok"
                    }
                    Err(_) => "denied",
                },
                _ => "refused",
            },
        };
        info.push(RootInfo { path: shown, state: state.into() });
    }
    ok.sort();
    ok.dedup();
    // 套在另一个根里面的不重复扫。
    let all = ok.clone();
    ok.retain(|p| !all.iter().any(|q| q != p && p.starts_with(q)));
    (ok, info)
}

// ---------------------------------------------------------------------------
// 说明文件里写着要留的

const KEEP_WORDS: [&str; 22] = [
    "留着", "保留", "别删", "不要删", "勿删", "不删", "没删", "未删", "备份", "存档", "归档", "留作", "留做", "留在", "留底", "留存", "留下",
    "留了", "留一", "do not delete", "keep", "kept",
];

/// 说明里指着某个文件说这是母版的。
const MASTER_WORDS: [&str; 3] = ["母带", "母版", "master copy"];

struct KeepNote {
    file: String,
    comps: Vec<String>,
    /// 写的是「这是母带」，不是「留着」：只认写出来的那个文件自己。
    master: bool,
    /// 在 [`Notes::lines`] 里的第几行。
    line: usize,
}

/// 说明里写着要留、是母带的话。
#[derive(Default)]
struct Notes {
    /// 其中写出了路径的：（哪一期的说明，路径）。
    paths: Vec<(Option<usize>, KeepNote)>,
    /// 每一行原话，和折叠过的样子。没写路径、只写了某一期名字的，也在这里。
    lines: Vec<(Option<usize>, Said, String)>,
}

impl KeepNote {
    fn says(&self) -> String {
        format!("{} 里写着{}", self.file, if self.master { "这是母带" } else { "要留着" })
    }
}

fn keep_notes(ep: Option<usize>, dir: &Path, d: &Dir, out: &mut Notes) {
    for f in &d.files {
        let ext = split_ext(&f.name).1;
        if ext != "md" && ext != "txt" {
            continue;
        }
        let Some(text) = read_small(&dir.join(&f.name), 1 << 20) else { continue };
        for line in text.lines() {
            let low = line.to_lowercase();
            let keep = KEEP_WORDS.iter().any(|w| low.contains(w));
            if !keep && !MASTER_WORDS.iter().any(|w| low.contains(w)) {
                continue;
            }
            let said = Said { file: dir.join(&f.name).to_string_lossy().into_owned(), line: line.trim().chars().take(160).collect() };
            out.lines.push((ep, said, fold(line)));
            for tok in line.split(|c: char| c.is_whitespace() || "`'\"“”「」《》（）()[]<>、，。；;：|".contains(c)) {
                let tok = tok.trim_matches(|c: char| ".,!！".contains(c));
                let named = tok.contains('/') || VIDEO_EXT.contains(&split_ext(tok).1.as_str()) || STEM_EXT.contains(&split_ext(tok).1.as_str());
                if !named || tok.contains("://") {
                    continue;
                }
                let comps: Vec<String> = tok.split('/').filter(|c| !c.is_empty() && *c != "." && *c != "..").map(fold).collect();
                if !comps.is_empty() {
                    out.paths.push((ep, KeepNote { file: f.name.clone(), comps, master: !keep, line: out.lines.len() - 1 }));
                }
            }
        }
    }
}

fn comp_match(pat: &str, name: &str) -> bool {
    match pat.split_once('*') {
        Some((a, b)) => name.len() >= a.len() + b.len() && name.starts_with(a) && name.ends_with(b.trim_start_matches('*')),
        None => pat == name,
    }
}

/// 只有一层的时候要足够具体：光写 out/ 或 frames 不算。
fn is_specific(comp: &str) -> bool {
    comp.len() >= 4 && role(comp) == Role::Neutral && !matches!(comp, "draft" | "frames" | "stills" | "bundle")
}

/// `text` 里有没有写出这个名字。汉字前后不用空格，所以只有字母和数字不能连着：v1 不是 v11，「v1-启航这一期」算。
fn names_it(text: &str, name: &str) -> bool {
    let glued = |a: Option<char>, b: Option<char>| a.zip(b).is_some_and(|(a, b)| a.is_ascii_alphanumeric() && b.is_ascii_alphanumeric());
    !name.is_empty()
        && text.match_indices(name).any(|(i, _)| {
            !glued(text[..i].chars().next_back(), name.chars().next()) && !glued(name.chars().next_back(), text[i + name.len()..].chars().next())
        })
}

/// `d` 下面有没有 `t` 这条路径，从 `d` 的下一层对起。
fn has_path(d: &Dir, t: &[String]) -> bool {
    match t {
        [] => true,
        [last] => d.files.iter().any(|f| comp_match(last, &fold(&f.name))) || d.dirs.iter().any(|s| comp_match(last, &fold(&s.name))),
        [first, rest @ ..] => d.dirs.iter().any(|s| comp_match(first, &fold(&s.name)) && has_path(s, rest)),
    }
}

/// `d` 里面任何一层有没有这些路径（不进依赖）。`hit[i]` 已经是 true 的不用再找。
fn find_paths(d: &Dir, want: &[&[String]], hit: &mut [bool]) {
    let names: HashSet<String> = d.files.iter().map(|f| fold(&f.name)).chain(d.dirs.iter().map(|s| fold(&s.name))).collect();
    for (i, t) in want.iter().enumerate() {
        let here = |c: &String| if c.contains('*') { names.iter().any(|n| comp_match(c, n)) } else { names.contains(c) };
        hit[i] = hit[i] || t.first().is_some_and(here) && has_path(d, t);
    }
    for s in d.dirs.iter().filter(|s| s.opaque.is_none()) {
        if hit.iter().all(|h| *h) {
            return;
        }
        find_paths(s, want, hit);
    }
}

/// 说明里提到的路径是不是这一项、它里面的、或者它的上一层。`rel` 是相对工程的各层名字。
fn note_hits(note: &KeepNote, rel: &[String]) -> bool {
    let t = &note.comps;
    if note.master {
        // 「母带 out/v36/raw-2k.mp4」：从最后一层往上对，通配符和文件夹不算。
        let ext = split_ext(&t[t.len() - 1]).1;
        let media = VIDEO_EXT.contains(&ext.as_str()) || STEM_EXT.contains(&ext.as_str());
        return media && !t.iter().any(|c| c.contains('*')) && (rel.ends_with(t) || t.ends_with(rel));
    }
    (0..rel.len()).any(|i| {
        let n = t.len().min(rel.len() - i);
        let same = (0..n).all(|k| comp_match(&t[k], &rel[i + k]));
        same && (n >= 2 || is_specific(&t[0])) && (n == t.len() || i + n == rel.len())
    })
}

// ---------------------------------------------------------------------------
// 分析一个工程

#[derive(Clone, Default)]
struct Ctx {
    protected: bool,
    /// 在输出文件夹里。
    output: bool,
    delivery: bool,
    review: bool,
    old: bool,
    episode: Option<usize>,
    /// 相对工程的各层名字（原样）。
    rel: Vec<String>,
}

impl Ctx {
    fn enter(&self, name: &str) -> Ctx {
        let mut c = self.clone();
        c.rel.push(name.to_string());
        match role(name) {
            Role::Protected => c.protected = true,
            Role::Output => c.output = true,
            Role::Delivery => {
                c.delivery = true;
                c.review = false;
            }
            Role::Review => c.review = true,
            Role::Old => c.old = true,
            Role::Neutral => {}
        }
        c
    }
    fn rel_path(&self) -> String {
        self.rel.join("/")
    }
}

struct EpState {
    id: String,
    name: String,
    path: Option<PathBuf>,
    outs: Vec<PathBuf>,
    total: Totals,
    /// 自己带的渲染 / 混音脚本。
    render: bool,
    audio: bool,
    /// AI 生成的片段是花钱买的，这一期的视频中间文件一概不列。
    ai: bool,
    /// 有「成片」文件夹（哪怕是空的）：成品只认里面的。
    delivery_dir: bool,
    finished: Vec<Vid>,
}

#[derive(Clone)]
struct Vid {
    path: PathBuf,
    rel: Vec<String>,
    name: String,
    len: u64,
    alloc: u64,
    flags: u32,
    mtime: i64,
    begun: i64,
    ino: u64,
    dev: u64,
    nlink: u64,
    episode: Option<usize>,
    output: bool,
    delivery: bool,
    /// 直接放在输出文件夹里（out/x.mp4），或者放在共用输出文件夹里这一期的那层（out/v9/x.mp4）。
    /// 再往下的（out/enc/t24.mp4、out/probe/a.mp4）是试验，不当成品。
    near_out: bool,
    old: bool,
    review: bool,
    key: String,
    marks: Marks,
    shape: Option<Shape>,
}

impl Vid {
    /// 清晰度：短边像素。读不出来时用文件名里写的。
    fn lines(&self) -> Option<u32> {
        self.shape.filter(|s| s.w > 0).map(|s| s.w.min(s.h)).or(self.marks.height)
    }
    /// 所在的输出文件夹（最外面那层）的相对路径。
    fn out_root(&self) -> &[String] {
        out_root(&self.rel)
    }
}

fn out_root(rel: &[String]) -> &[String] {
    let n = rel.iter().position(|n| role(n) == Role::Output).map_or(0, |i| i + 1);
    &rel[..n]
}

struct Cand<'a> {
    path: PathBuf,
    rel: Vec<String>,
    dir: &'a Dir,
    episode: Option<usize>,
}

struct FileCand {
    vid: Vid,
    kind: &'static str,
}

#[derive(Default)]
struct Finds<'a> {
    frames: Vec<(Cand<'a>, FrameInfo)>,
    caches: Vec<(Cand<'a>, &'static str)>,
    parts: Vec<Cand<'a>>,
    files: Vec<FileCand>,
    videos: Vec<Vid>,
    deps: Vec<(Cand<'a>, String, String)>,
    links: Vec<(PathBuf, PathBuf)>,
    editor: u32,
    holes: u32,
}

/// 期的编号：开头的 v36 / v35b / ep4 / e2。
fn ep_token(name: &str) -> Option<String> {
    let f = fold(name);
    let digits_at = ["v", "ep", "e"].iter().find_map(|p| {
        let r = f.strip_prefix(p)?;
        r.starts_with(|c: char| c.is_ascii_digit()).then_some(p.len())
    })?;
    let mut end = digits_at + f[digits_at..].chars().take_while(|c| c.is_ascii_digit()).count();
    // 一个字母的后缀算编号的一部分（v35b），再多就是别的词了。
    let tail: Vec<char> = f[end..].chars().take(2).collect();
    if tail.first().is_some_and(|c| c.is_ascii_lowercase()) && !tail.get(1).is_some_and(|c| c.is_alphanumeric()) {
        end += 1;
    } else if tail.first().is_some_and(|c| c.is_alphanumeric()) {
        return None;
    }
    Some(f[..end].to_string())
}

fn is_episode_dir(d: &Dir) -> bool {
    if d.opaque.is_some() || is_source_box(&d.name) || role(&d.name) != Role::Neutral {
        return false;
    }
    let marker = d.files.iter().any(|f| {
        let n = nfc(&f.name);
        n.starts_with("remotion.config.")
            || matches!(n.as_str(), "立项单.md" | "分镜表.md" | "进度.md" | "风格说明.md" | "hyperframes.json" | "manim.cfg" | "项目.json")
    });
    marker
        || d.child("成片").is_some()
        || ep_token(&d.name).is_some() && d.dirs.iter().any(|s| matches!(fold(&s.name).as_str(), "源码" | "素材" | "out" | "output" | "build"))
}

/// 除了脚本，这些文件变了渲出来的东西也会变。
const SOURCE_EXT: [&str; 14] = ["json", "css", "scss", "glsl", "vert", "frag", "wgsl", "metal", "html", "vue", "svelte", "toml", "yaml", "yml"];
/// 保护目录里只有这些装的是源码和直接喂给渲染的数据；素材、参考之类的不算源码。
const SOURCE_DIRS: [&str; 17] = [
    "src", "source", "sources", "script", "scripts", "tool", "tools", "lib", "libs", "components", "compositions", "packages", "config",
    "configs", "data", "public", "static",
];

/// 一个源码文件。`eps` 为空：工程公用的，或者说不清是哪一期的。
struct Src {
    rel: Vec<String>,
    mtime: i64,
    eps: Vec<usize>,
}

fn is_source_file(name: &str) -> bool {
    let ext = split_ext(name).1;
    let f = name.to_ascii_lowercase();
    // 装依赖、加一条命令就会改的，和画面无关。
    let setup = matches!(f.as_str(), "package.json" | "package-lock.json" | "npm-shrinkwrap.json" | "pnpm-lock.yaml" | "jsconfig.json")
        || f.starts_with("tsconfig") && ext == "json";
    // 做封面图的脚本也不影响片子；cover.tsx 说不定是片子里的一幕，照算。
    let cover = (f.starts_with("cover") || f.contains("封面")) && matches!(ext.as_str(), "py" | "sh");
    !setup && !cover && (CODE_EXT.contains(&ext.as_str()) || SOURCE_EXT.contains(&ext.as_str()))
}

struct Analysis<'a> {
    root: &'a Path,
    tree: &'a Dir,
    eps: Vec<EpState>,
    /// 目录的相对路径 → 期。
    ep_of: HashMap<String, usize>,
    finds: Finds<'a>,
    sources: Vec<Src>,
    code_kind: bool,
    ai: bool,
    render: bool,
    audio: bool,
    has_delivery: bool,
}

fn new_ep(id: String, name: String, path: Option<PathBuf>) -> EpState {
    EpState {
        id, name, path, outs: vec![], total: Totals::default(), render: false, audio: false, ai: false, delivery_dir: false, finished: vec![],
    }
}

/// 整棵子树里（不进依赖和 git）有没有满足条件的文件名。`skip` 是要跳过的子目录（期自己的文件夹）。
fn any_file(d: &Dir, rel: &str, skip: &HashMap<String, usize>, f: &dyn Fn(&str) -> bool) -> bool {
    d.files.iter().any(|x| f(&x.name))
        || d.dirs.iter().filter(|s| s.opaque.is_none()).any(|s| {
            let r = join_rel(rel, &s.name);
            !skip.contains_key(&r) && any_file(s, &r, skip, f)
        })
}

fn join_rel(rel: &str, name: &str) -> String {
    if rel.is_empty() { name.to_string() } else { format!("{rel}/{name}") }
}

fn is_ai_dir(d: &Dir) -> bool {
    d.files.iter().any(|f| matches!(nfc(&f.name).as_str(), "shots.json" | "账本.jsonl" | "项目.json"))
        || d.dirs.iter().any(|s| s.opaque.is_none() && matches!(nfc(&s.name).as_str(), "6-片段" | "2-分镜") && s.has_file("shots.json"))
        || d.child("6-片段").is_some()
}

impl<'a> Analysis<'a> {
    fn new(root: &'a Path, tree: &'a Dir, kind: &str) -> Self {
        let mut a = Analysis {
            root,
            tree,
            eps: Vec::new(),
            ep_of: HashMap::new(),
            finds: Finds::default(),
            sources: Vec::new(),
            code_kind: matches!(kind, "remotion" | "hyperframes" | "motion-canvas" | "manim"),
            ai: is_ai_dir(tree),
            render: false,
            audio: false,
            has_delivery: tree.dirs.iter().any(|d| nfc(&d.name) == "成片"),
        };
        a.find_episodes();
        let none = HashMap::new();
        for (rel, &i) in &a.ep_of {
            let Some(d) = lookup(tree, rel) else { continue };
            let ep = &mut a.eps[i];
            if ep.path.as_deref() != Some(&root.join(rel)) {
                continue;
            }
            ep.render = any_file(d, rel, &none, &is_render_script);
            ep.audio = any_file(d, rel, &none, &is_audio_script);
            ep.ai = is_ai_dir(d);
            ep.delivery_dir = d.dirs.iter().any(|s| nfc(&s.name) == "成片");
        }
        a.render = any_file(tree, "", &a.ep_of, &is_render_script);
        a.audio = any_file(tree, "", &a.ep_of, &is_audio_script);
        a.visit(tree, &Ctx::default());
        a.pick_finished();
        a.find_sources();
        a
    }

    /// 收集源码文件，分清是哪一期的：期自己文件夹里的；公用文件夹里 src/v38 这样写着编号的；
    /// tools/audio13.py 这样文件名里写着编号的。
    fn find_sources(&mut self) {
        let mut by_token: HashMap<String, Vec<usize>> = HashMap::new();
        let mut by_num: HashMap<String, Vec<usize>> = HashMap::new();
        for (i, e) in self.eps.iter().enumerate() {
            let names = std::iter::once(e.name.clone()).chain(e.outs.iter().map(|o| last_name(&o.to_string_lossy())));
            for t in names.filter_map(|n| ep_token(&n)) {
                let num = digit_runs(&t).next().unwrap_or("").trim_start_matches('0').to_string();
                for list in [by_num.entry(num).or_default(), by_token.entry(t).or_default()] {
                    if !list.contains(&i) {
                        list.push(i);
                    }
                }
            }
        }
        struct Walk<'w> {
            by_token: &'w HashMap<String, Vec<usize>>,
            by_num: &'w HashMap<String, Vec<usize>>,
            own: HashMap<&'w str, usize>,
            out: Vec<Src>,
        }
        fn go(w: &mut Walk, d: &Dir, rel: &mut Vec<String>, eps: &[usize]) {
            for f in d.files.iter().filter(|f| is_source_file(&f.name)) {
                let mut eps = eps.to_vec();
                if eps.is_empty() && CODE_EXT.contains(&split_ext(&f.name).1.as_str()) {
                    let named = digit_runs(split_ext(&f.name).0).filter_map(|n| w.by_num.get(n.trim_start_matches('0')));
                    eps = named.flatten().copied().collect();
                }
                let mut rel = rel.clone();
                rel.push(f.name.clone());
                w.out.push(Src { rel, mtime: f.mtime, eps });
            }
            for s in d.dirs.iter().filter(|s| s.opaque.is_none()) {
                let name = fold(&s.name);
                match role(&s.name) {
                    Role::Neutral => {}
                    Role::Protected if SOURCE_DIRS.contains(&name.as_str()) => {}
                    _ => continue,
                }
                rel.push(s.name.clone());
                let mine = match w.own.get(rel.join("/").as_str()) {
                    Some(&i) => vec![i],
                    None if eps.is_empty() => ep_token(&s.name).and_then(|t| w.by_token.get(&t)).cloned().unwrap_or_default(),
                    None => eps.to_vec(),
                };
                go(w, s, rel, &mine);
                rel.pop();
            }
        }
        let own = self.eps.iter().enumerate().filter(|(_, e)| e.path.is_some()).map(|(i, e)| (e.id.as_str(), i)).collect();
        let mut w = Walk { by_token: &by_token, by_num: &by_num, own, out: Vec::new() };
        go(&mut w, self.tree, &mut Vec::new(), &[]);
        self.sources = w.out;
    }

    fn find_episodes(&mut self) {
        let mut own: Vec<(String, &Dir)> = Vec::new();
        for d in &self.tree.dirs {
            if is_episode_dir(d) {
                own.push((d.name.clone(), d));
            } else if d.opaque.is_none() && role(&d.name) == Role::Neutral && !is_source_box(&d.name) {
                // 再往下一层，例如 合集/试拍-3。
                for s in d.dirs.iter().filter(|s| is_episode_dir(s)) {
                    own.push((format!("{}/{}", d.name, s.name), s));
                }
            }
        }
        for (rel, d) in own {
            let mut e = new_ep(rel.clone(), d.name.clone(), Some(self.root.join(&rel)));
            e.total = d.total;
            self.ep_of.insert(rel, self.eps.len());
            self.eps.push(e);
        }
        // 共用的 out/<期>。
        let mut by_token: HashMap<String, Vec<usize>> = HashMap::new();
        for (i, e) in self.eps.iter().enumerate() {
            if let Some(t) = ep_token(&e.name) {
                by_token.entry(t).or_default().push(i);
            }
        }
        // 没有分期文件夹的工程，out/v8b_chk 只是第 8 版的检查图，不是一期。
        if self.eps.is_empty() {
            return;
        }
        for o in self.tree.dirs.iter().filter(|d| role(&d.name) == Role::Output) {
            for x in o.dirs.iter().filter(|x| x.opaque.is_none()) {
                let rel = format!("{}/{}", o.name, x.name);
                let same: Vec<usize> = self.eps.iter().enumerate().filter(|(_, e)| e.path.is_some() && fold(&e.name) == fold(&x.name)).map(|(i, _)| i).collect();
                let token = ep_token(&x.name);
                let hit = match (same.as_slice(), &token) {
                    ([one], _) => Some(*one),
                    // 同一个编号有两期（v19-甲、v19-乙）就分不清，单独成一期，不借别人的成品。
                    (_, Some(t)) => by_token.get(t).filter(|v| v.len() == 1).map(|v| v[0]),
                    _ => None,
                };
                let i = match (hit, token) {
                    (Some(i), _) => i,
                    (None, Some(_)) => {
                        self.eps.push(new_ep(rel.clone(), x.name.clone(), None));
                        self.eps.len() - 1
                    }
                    (None, None) => continue,
                };
                self.eps[i].outs.push(self.root.join(&rel));
                self.eps[i].total.add(x.total);
                self.ep_of.insert(rel, i);
            }
        }
    }

    fn vid(&self, d: &Dir, f: &FileEnt, c: &Ctx) -> Vid {
        let (stem, _) = split_ext(&f.name);
        let (key, marks) = main_name(stem, Some(month_day(f.mtime)));
        let mut rel = c.rel.clone();
        rel.push(f.name.clone());
        let near_out = c.rel.last().is_some_and(|n| role(n) == Role::Output) || c.output && self.ep_of.contains_key(&c.rel_path());
        Vid {
            path: self.root.join(c.rel_path()).join(&f.name),
            rel,
            name: f.name.clone(),
            len: f.len,
            alloc: f.alloc,
            flags: f.flags,
            mtime: f.mtime,
            begun: f.begun,
            ino: f.ino,
            dev: d.dev,
            nlink: f.nlink,
            episode: c.episode,
            output: c.output,
            delivery: c.delivery,
            near_out,
            old: c.old || marks.old,
            review: c.review,
            key,
            marks,
            shape: shape_of(&self.root.join(c.rel_path()).join(&f.name), f.len),
        }
    }

    fn visit(&mut self, d: &'a Dir, c: &Ctx) {
        let path = if c.rel.is_empty() { self.root.to_path_buf() } else { self.root.join(c.rel_path()) };
        for (name, target) in &d.links {
            let p = path.join(name);
            let t = p.canonicalize().unwrap_or_else(|_| target.clone());
            self.finds.links.push((p, t));
        }
        if d.total.holes > 0 && d.dirs.iter().all(|s| s.total.holes == 0) {
            self.finds.holes += 1;
        }
        self.finds.editor += d.files.iter().filter(|f| EDITOR_EXT.contains(&split_ext(&f.name).1.as_str())).count() as u32;
        let cand = |dir: &'a Dir, c: &Ctx| Cand { path: self.root.join(c.rel_path()), rel: c.rel.clone(), dir, episode: c.episode };

        for s in &d.dirs {
            let mut sc = c.enter(&s.name);
            if let Some(&e) = self.ep_of.get(&sc.rel_path()) {
                sc.episode = Some(e);
            }
            match s.opaque {
                Some(Opaque::NodeModules) if !c.protected => {
                    for (sub, kind) in [(".cache", "webpack_cache"), (".remotion", "browser")] {
                        if let Some(x) = s.child(sub) {
                            let mut xc = sc.clone();
                            xc.rel.push(sub.into());
                            self.finds.caches.push((cand(x, &xc), kind));
                        }
                    }
                    let lock = ["package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb"]
                        .into_iter()
                        .find(|l| d.has_file(l));
                    if let Some(lock) = lock {
                        let cmd = match lock {
                            "yarn.lock" => "yarn install",
                            "pnpm-lock.yaml" => "pnpm install",
                            "bun.lock" | "bun.lockb" => "bun install",
                            _ => "npm ci",
                        };
                        self.finds.deps.push((cand(s, &sc), lock.into(), cmd.into()));
                    }
                    continue;
                }
                Some(Opaque::Venv) if !c.protected => {
                    let named = ["uv.lock", "poetry.lock", "pdm.lock", "Pipfile.lock"].into_iter().find(|l| d.has_file(l)).map(String::from);
                    let req = || d.files.iter().map(|f| f.name.clone()).find(|n| n.starts_with("requirements") && n.ends_with(".txt"));
                    if let Some(lock) = named.or_else(req) {
                        let cmd = match lock.as_str() {
                            "uv.lock" => "uv sync".to_string(),
                            "poetry.lock" => "poetry install".to_string(),
                            "pdm.lock" => "pdm install".to_string(),
                            "Pipfile.lock" => "pipenv sync".to_string(),
                            r => format!("python3 -m venv {} && {}/bin/pip install -r {r}", s.name, s.name),
                        };
                        self.finds.deps.push((cand(s, &sc), lock, cmd));
                    }
                    continue;
                }
                Some(_) => continue,
                None => {}
            }
            if !c.protected {
                if s.name == ".remotion" && s.complete() {
                    self.finds.caches.push((cand(s, &sc), "browser"));
                    continue;
                }
                // bundle 的样子很特别，又要求 public 逐个对上，所以不限定在输出文件夹里（有的放在 .bundle）。
                // 名字写着备份、保留的（bak-bundle）是特意留的，不碰。
                let named_keep = sc.protected && !s.name.starts_with('.');
                if !named_keep && s.has_file("bundle.js") && s.has_file("index.html") && bundle_ok(self.root, self.tree, &path.join(&s.name), s, &sc.rel).is_ok() {
                    self.finds.caches.push((cand(s, &sc), "bundle"));
                    continue;
                }
            }
            if sc.output && !sc.protected {
                if s.dirs.is_empty() && s.links.is_empty() && s.complete() {
                    if let Ok(info) = frame_info(s.files.iter().map(|f| f.name.as_str())) {
                        if self.can_render(sc.episode) && s.total.bytes >= MIN_FRAME_BYTES {
                            self.finds.frames.push((cand(s, &sc), info));
                        }
                        continue;
                    }
                }
                if !self.is_ai(sc.episode) && is_parts_dir(s) {
                    self.finds.parts.push(cand(s, &sc));
                    continue;
                }
            }
            self.visit(s, &sc);
        }

        if c.protected {
            return;
        }
        let stems_dir = c.output && c.rel.last().is_some_and(|n| matches!(fold(n).as_str(), "stems" | "stem" | "分轨"));
        for f in &d.files {
            let (stem, ext) = split_ext(&f.name);
            // 两遍编码的统计文件，只有编码器读它，编完就没用了；常常落在工程根目录。
            if f.name.ends_with(".log.mbtree") && f.alloc >= MIN_MEDIA {
                let vid = self.vid(d, f, c);
                self.finds.files.push(FileCand { vid, kind: "pass_log" });
                continue;
            }
            if f.len < MIN_MEDIA || f.flags & SF_DATALESS != 0 {
                continue;
            }
            if VIDEO_EXT.contains(&ext.as_str()) {
                if is_source_video(stem) {
                    continue;
                }
                let v = self.vid(d, f, c);
                if c.output && !c.delivery && !v.old && !self.is_ai(c.episode) && (v.marks.raw || v.marks.draft_word) {
                    let kind = if v.marks.raw { "raw" } else { "draft" };
                    self.finds.files.push(FileCand { vid: v, kind });
                } else {
                    self.finds.videos.push(v);
                }
            } else if STEM_EXT.contains(&ext.as_str()) && c.output && self.can_mix(c.episode) && (stems_dir || is_mix_name(stem)) && !is_voice_name(stem) {
                let vid = self.vid(d, f, c);
                self.finds.files.push(FileCand { vid, kind: "stems" });
            }
        }
    }

    /// 能重新渲染：这一期（或整个工程）里有渲染脚本，或者工程本身就是 Remotion 之类。
    fn can_render(&self, ep: Option<usize>) -> bool {
        self.code_kind || self.render || ep.is_some_and(|i| self.eps[i].render)
    }
    fn can_mix(&self, ep: Option<usize>) -> bool {
        self.audio || ep.is_some_and(|i| self.eps[i].audio)
    }
    fn is_ai(&self, ep: Option<usize>) -> bool {
        self.ai || ep.is_some_and(|i| self.eps[i].ai)
    }

    fn pick_finished(&mut self) {
        for v in &self.finds.videos {
            let Some(i) = v.episode else { continue };
            if is_finished(v, self.eps[i].delivery_dir) {
                self.eps[i].finished.push(v.clone());
            }
        }
        for e in &mut self.eps {
            e.finished.sort_by_key(|v| std::cmp::Reverse(v.mtime));
        }
    }

    /// 不属于任何一期的成品。
    fn loose_finished(&self) -> Vec<Vid> {
        let mut v: Vec<Vid> = self.finds.videos.iter().filter(|v| v.episode.is_none() && is_finished(v, self.has_delivery)).cloned().collect();
        v.sort_by_key(|v| std::cmp::Reverse(v.mtime));
        v
    }
}

fn lookup<'d>(tree: &'d Dir, rel: &str) -> Option<&'d Dir> {
    rel.split('/').filter(|c| !c.is_empty()).try_fold(tree, |d, c| d.child(c))
}

/// 成品视频。`delivery_dir`：这一期有「成片」文件夹，那就只认里面的，或者名字明写着终版的。
fn is_finished(v: &Vid, delivery_dir: bool) -> bool {
    let (stem, _) = split_ext(&v.name);
    if v.old || v.review || v.marks.draft || v.marks.raw || is_scratch_video(stem) {
        return false;
    }
    if v.delivery {
        return true;
    }
    if v.marks.last {
        return true;
    }
    !delivery_dir && v.output && v.near_out
}

/// 分段渲染的文件夹：全是 part0.mp4、seg_01.mp4 这样的视频，最多再加一个拼接清单。
fn is_parts_dir(d: &Dir) -> bool {
    if !d.dirs.is_empty() || !d.links.is_empty() || !d.complete() {
        return false;
    }
    let mut n = 0;
    for f in d.files.iter().filter(|f| !is_noise(&f.name)) {
        let (stem, ext) = split_ext(&f.name);
        if VIDEO_EXT.contains(&ext.as_str()) && is_part_name(stem) {
            n += 1;
        } else if !(matches!(ext.as_str(), "txt" | "ffconcat" | "log") && f.len < 1 << 20) {
            return false;
        }
    }
    n >= 2
}

fn is_part_name(stem: &str) -> bool {
    let s = fold(stem);
    ["part", "seg", "segment", "chunk", "分段"].iter().any(|w| {
        s.strip_prefix(w).is_some_and(|r| {
            let r = r.trim_start_matches(['-', '_', ' ']);
            !r.is_empty() && r.chars().all(|c| c.is_ascii_digit())
        })
    })
}

fn is_mix_name(stem: &str) -> bool {
    let (_, m) = main_name(stem, None);
    if m.raw {
        return true;
    }
    runs(&fold(stem)).iter().any(|(r, _)| {
        let r = r.trim_end_matches(|c: char| c.is_ascii_digit());
        matches!(r, "mix" | "stem" | "stems" | "master" | "premix" | "submix" | "mixdown" | "混音" | "分轨")
    })
}

/// 人声、歌曲、录音：配音是一条条挑出来的，歌可能是买的或花额度生成的，不当中间文件。
fn is_voice_name(stem: &str) -> bool {
    let f = fold(stem);
    if ["人声", "旁白", "配音", "录音", "口播", "原声", "歌", "唱"].iter().any(|w| f.contains(w)) {
        return true;
    }
    runs(&f).iter().any(|(r, _)| {
        let r = r.trim_end_matches(|c: char| c.is_ascii_digit());
        matches!(
            r,
            "vo" | "vox" | "voice" | "voices" | "vocal" | "vocals" | "narration" | "speech" | "tts" | "rec" | "recording" | "song" | "suno" | "udio" | "lyrics" | "lyric" | "sing" | "orig" | "original" | "guide"
        )
    })
}

/// Remotion 打包出来的文件夹，可以重新打包，但里面的 public 必须都能在工程里找到原件。
fn bundle_ok(root: &Path, tree: &Dir, path: &Path, b: &Dir, rel: &[String]) -> Result<(), String> {
    if !b.links.is_empty() || !b.complete() {
        return Err("里面有符号链接或读不了的东西".into());
    }
    for f in &b.files {
        let n = f.name.as_str();
        let known = matches!(n, "index.html" | "bundle.js" | "bundle.js.map" | "favicon.ico")
            || n.ends_with(".bundle.js")
            || n.ends_with(".bundle.js.map")
            || n.ends_with(".bundle.js.LICENSE.txt")
            || is_noise(n);
        if !known {
            return Err(format!("里面有不认识的文件：{n}"));
        }
    }
    if b.dirs.iter().any(|d| d.name != "public") {
        return Err("里面有 public 以外的文件夹".into());
    }
    if !read_small(&path.join("index.html"), 8 << 20).is_some_and(|t| t.contains("remotion")) {
        return Err("index.html 不是 Remotion 打包出来的".into());
    }
    let Some(copy) = b.child("public") else { return Ok(()) };
    if copy.total.files == 0 {
        return Ok(());
    }
    // 最近的一层带 public 的上级目录就是原件所在。
    for up in (0..rel.len()).rev() {
        let at = rel[..up].join("/");
        let Some(src) = lookup(tree, &at).and_then(|d| d.child("public")) else { continue };
        return same_files(copy, src, &path.join("public"), &root.join(&at).join("public"), "public");
    }
    // 工程外面不找：public 是符号链接时没法确认原件在哪。
    Err(format!("在 {} 里找不到 public 原件", root.display()))
}

/// 链接指向哪里：只按字面把 `..` 折掉，不去碰磁盘。
fn link_goal(dir: &Path, target: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in dir.join(target).components() {
        match c {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            c => out.push(c),
        }
    }
    out
}

/// `copy` 里的每个文件在 `src` 里都有同名同大小、而且没有更新过的原件。
/// 符号链接要在原件那边有同名的一个，指向同一个地方（Remotion 会把相对的改写成绝对的）。
fn same_files(copy: &Dir, src: &Dir, copy_at: &Path, src_at: &Path, at: &str) -> Result<(), String> {
    for (l, t) in &copy.links {
        let same = src.links.iter().any(|(n, o)| n == l && link_goal(src_at, o) == link_goal(copy_at, t));
        if !same {
            return Err(format!("{at}/{l} 是符号链接，和工程的 public 里的对不上"));
        }
    }
    let by: HashMap<&str, &FileEnt> = src.files.iter().map(|f| (f.name.as_str(), f)).collect();
    for f in copy.files.iter().filter(|f| !is_noise(&f.name)) {
        match by.get(f.name.as_str()) {
            None => return Err(format!("{at}/{} 在工程的 public 里已经没有了", f.name)),
            Some(s) if s.len != f.len => return Err(format!("{at}/{} 和工程的 public 里的不一样", f.name)),
            Some(s) if s.mtime > f.mtime => return Err(format!("{at}/{} 打包之后改过", f.name)),
            _ => {}
        }
    }
    for d in &copy.dirs {
        let Some(s) = src.child(&d.name).filter(|s| s.opaque.is_none() && d.opaque.is_none()) else {
            return Err(format!("{at}/{} 在工程的 public 里已经没有了", d.name));
        };
        same_files(d, s, &copy_at.join(&d.name), &src_at.join(&d.name), &format!("{at}/{}", d.name))?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// 把找到的东西变成可以显示的条目

struct Env<'e> {
    now: i64,
    open: &'e [OpenPath],
    links: &'e [(PathBuf, PathBuf)],
    cancel: &'e AtomicBool,
    root: &'e Path,
    look: Look,
    /// 用的是真的解码，不是测试里代替的。
    real_look: bool,
    /// 核对时只有要移的那几项需要看画面，而且不管有没有别的原因都要看；
    /// 扫描时（None）看全部，但别的条件都过了才看：解码是最慢的一步。
    focus: Option<&'e (dyn Fn(&Path) -> bool + Sync)>,
    /// 要解码一支片子之前说一声（工程，片子）：大工程要看好几秒，界面上得有动静。
    tell: Option<&'e (dyn Fn(&Path, &Path) + Sync)>,
}

/// 不默认勾选的一个原因：代码给程序用，话给人看。
#[derive(Debug, Clone)]
struct Why {
    code: &'static str,
    text: String,
}

fn why(code: &'static str, text: impl Into<String>) -> Why {
    Why { code, text: text.into() }
}

/// 没有不勾的原因就勾上。
fn decide(it: &mut Item, whys: Vec<Why>, good: String) {
    for w in &whys {
        if !it.meta.holds.iter().any(|h| h == w.code) {
            it.meta.holds.push(w.code.into());
        }
    }
    it.selected = whys.is_empty();
    // 自己写过要留的，先说这个。
    let first = whys.iter().position(|w| w.code == "keep_note").unwrap_or(0);
    it.reason = whys.into_iter().nth(first).map_or(good, |w| w.text);
}

fn days(secs: i64) -> i64 {
    secs.max(0) / DAY
}

/// 找成品作依据时要知道的：自己在哪、属于哪一期、主名、成品至少多大。
struct Need<'n> {
    rel: &'n [String],
    ep: Option<usize>,
    key: Option<&'n str>,
    /// 逐帧画面的张数。
    frames: u64,
    /// 视频和混音：必须和成品几乎一样长，差几秒就是另一个剪辑。Some(None) = 需要比但读不出时长。
    shape: Option<Option<Shape>>,
}

/// 两个主名是不是同一支片子：相同，或者短的那个的每一段都在长的里面（「潮水退了吗」和「小岛来信-第-5-期-潮水退了吗」）。
fn related(a: &str, b: &str) -> bool {
    let (short, long) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    let parts: Vec<&str> = long.split('-').collect();
    a == b || short.split('-').all(|w| parts.contains(&w))
}

fn one_film(list: &[&Vid]) -> bool {
    let Some(short) = list.iter().map(|v| v.key.as_str()).min_by_key(|k| k.len()) else { return true };
    let head = |k: &str| k.split('-').next().unwrap_or("").to_string();
    let first = head(short);
    short.is_empty() || list.iter().all(|v| related(short, &v.key)) || (first.len() >= 3 && list.iter().all(|v| head(&v.key) == first))
}

/// 两组小图里有几处不一样。能比的不到三处（或者不到要比的一半）就是说不好。
fn unlike_spots(a: &[Option<Thumb>], b: &[Option<Thumb>]) -> Option<usize> {
    let both: Vec<f64> = a.iter().zip(b).filter_map(|(x, y)| Some(look::difference(x.as_ref()?, y.as_ref()?))).collect();
    (both.len() >= 3 && both.len() * 2 > a.len()).then(|| both.iter().filter(|d| **d > look::SAME_PICTURE).count())
}

/// 名字结尾的编号。
fn tail_number(stem: &str) -> u64 {
    stem[stem.trim_end_matches(|c: char| c.is_ascii_digit()).len()..].parse().unwrap_or(0)
}

/// 按名字接起来时的顺序：S2 在 S10 前面。
fn natural(name: &str) -> (String, u64, String) {
    let head = name.trim_end_matches(|c: char| c.is_ascii_digit());
    (fold(head), tail_number(name), name.to_string())
}

/// 太笼统的主名：放在不同文件夹里就当是不同的片子。
fn is_generic_key(k: &str) -> bool {
    matches!(k, "" | "master" | "video" | "film" | "out" | "output" | "movie" | "main" | "render" | "result" | "full" | "compare" | "clip")
}

/// (dev, ino, 修改时间, 大小)
type FileId = (u64, u64, i64, u64);

/// 取过的画面。成品要和好几个草稿比，核对时又要再比一遍，解码一次就够了。
/// 文件变了 [`FileId`] 就变了，后面跟着的是第几毫秒。
static PICTURES: Mutex<BTreeMap<(FileId, i64), Thumb>> = Mutex::new(BTreeMap::new());
/// 每支片子取画面的时间点。
static MOMENTS: Mutex<BTreeMap<FileId, Vec<f64>>> = Mutex::new(BTreeMap::new());
/// 一张小图不到 2 KB，最多留这么多张。
const MAX_PICTURES: usize = 20_000;

/// 比画面时取这几个位置。
const SPOTS: [f64; 6] = [0.08, 0.25, 0.42, 0.6, 0.77, 0.94];
/// 常见的帧率。
const RATES: [f64; 7] = [24.0, 25.0, 30.0, 48.0, 50.0, 60.0, 120.0];

struct Builder<'e, 'a> {
    env: &'e Env<'e>,
    an: &'e Analysis<'a>,
    /// 工程所在的和里面的仓库，越靠里的越靠前；带着提交时间。
    repos: Vec<(PathBuf, Vec<i64>)>,
    notes: Notes,
    project_active: i64,
    loose: Vec<Vid>,
    /// 期或工程正被谁用着。
    ep_users: Vec<Vec<String>>,
    project_users: Vec<String>,
}

impl<'e, 'a> Builder<'e, 'a> {
    /// 进度.md 之类的说明里写着要留。
    fn noted(&self, rel: &[String], ep: Option<usize>) -> Option<Why> {
        let folded: Vec<String> = rel.iter().map(|r| fold(r)).collect();
        // 期里的说明只管这一期，工程根目录的说明都管。
        let hit = self.notes.paths.iter().find(|(e, n)| (e.is_none() || *e == ep) && note_hits(n, &folded));
        hit.map(|(_, n)| why("keep_note", n.says()))
    }

    /// 说明里要留着这一整个文件夹、或者要留着里面某样东西的话。`ep`：是哪一期；None 是整个工程。
    ///
    /// 比单独一项宽：只写了期的名字、没写路径的（「v1-启航 这一期是母带」）也算；写的那个文件已经不在了的不算。
    fn noted_inside(&self, d: &Dir, ep: Option<usize>) -> Vec<Said> {
        let mine = |e: &Option<usize>| ep.is_none() || e.is_none() || *e == ep;
        // 从工程自己的名字开始的各层：说明里也会写「纸船出海/out/…」。
        let mut chain = vec![fold(&self.an.tree.name)];
        chain.extend(ep.iter().flat_map(|&i| self.an.eps[i].id.split('/').map(fold)));
        let mut want: Vec<(&KeepNote, &[String])> = Vec::new();
        let mut lines: BTreeSet<usize> = BTreeSet::new();
        for (_, n) in self.notes.paths.iter().filter(|(e, _)| mine(e)) {
            // 绝对路径、带着工程名字的，从工程的名字对起。
            let t = &n.comps[n.comps.iter().rposition(|c| *c == chain[0]).unwrap_or(0)..];
            let ext = split_ext(&t[t.len() - 1]).1;
            let ok = if n.master {
                (VIDEO_EXT.contains(&ext.as_str()) || STEM_EXT.contains(&ext.as_str())) && !t.iter().any(|c| c.contains('*'))
            } else {
                t.len() >= 2 || is_specific(&t[0])
            };
            if !ok {
                continue;
            }
            let down = (0..chain.len()).any(|k| {
                let m = t.len().min(chain.len() - k);
                (0..m).all(|j| comp_match(&t[j], &chain[k + j])) && (m == t.len() || k + m == chain.len() && has_path(d, &t[m..]))
            });
            if down {
                lines.insert(n.line);
            } else {
                want.push((n, t));
            }
        }
        let paths: Vec<&[String]> = want.iter().map(|w| w.1).collect();
        let mut hit = vec![false; want.len()];
        if !want.is_empty() {
            find_paths(d, &paths, &mut hit);
        }
        lines.extend(want.iter().zip(hit).filter(|(_, h)| *h).map(|(w, _)| w.0.line));
        // 只写了名字的：这一期（移整个工程时是每一期）、工程自己。
        let mut names: Vec<String> = vec![chain[chain.len() - 1].clone()];
        for (_, e) in self.an.eps.iter().enumerate().filter(|(i, _)| ep.is_none_or(|x| x == *i)) {
            names.extend([fold(&e.name), fold(&last_name(&e.id))]);
            names.extend(ep_token(&last_name(&e.id)));
        }
        names.retain(|n| n.chars().count() >= 2);
        let said = &self.notes.lines;
        lines.extend(said.iter().enumerate().filter(|(_, (e, _, low))| mine(e) && names.iter().any(|n| names_it(low, n))).map(|(i, _)| i));
        lines.into_iter().take(5).map(|i| said[i].1.clone()).collect()
    }

    /// 默认勾选的共同条件：没人在用、说明里没写要留、7 天没动。返回全部不勾的原因。
    fn hold(&self, path: &Path, rel: &[String], newest: i64, ep: Option<usize>) -> Vec<Why> {
        let mut out = Vec::new();
        let by = users_of(self.env.open, path);
        let users = match ep {
            Some(i) => &self.ep_users[i],
            None => &self.project_users,
        };
        if let Some(p) = by.first() {
            out.push(why("in_use", format!("正在被 {p} 使用")));
        } else if let Some(p) = users.first() {
            out.push(why("project_in_use", format!("工程正在被 {p} 使用")));
        }
        out.extend(self.noted(rel, ep));
        let last = match ep {
            Some(i) => self.an.eps[i].total.newest,
            None => self.project_active,
        }
        .max(newest);
        if self.env.now - last < IDLE_DAYS * DAY {
            let d = days(self.env.now - last);
            let what = if ep.is_some() { "这一期" } else { "这个工程" };
            out.push(why("active", if d == 0 { format!("{what}今天还动过") } else { format!("{what} {d} 天前还动过") }));
        }
        out
    }

    /// `since` 之后改过、又没法从 git 里找回当时样子的源码（最新的一个）。有的话这一版就渲不回来了。
    fn changed_since(&self, ep: Option<usize>, since: i64) -> Option<&Src> {
        let mine = |s: &Src| ep.is_none_or(|i| s.eps.contains(&i));
        // 找不到这一期自己的源码（ep3 的源码在 src/v14 里），就只好看所有说不清归谁的。
        let known = self.an.sources.iter().any(mine);
        self.an
            .sources
            .iter()
            .filter(|s| s.mtime > since && if known { mine(s) } else { s.eps.is_empty() })
            .filter(|s| !self.committed_around(s, since))
            .max_by_key(|s| s.mtime)
    }

    /// 源码所在的仓库在 `t` 前后一天里有过提交：当时的样子多半找得回来。
    fn committed_around(&self, s: &Src, t: i64) -> bool {
        let at = self.an.root.join(s.rel.join("/"));
        let repo = self.repos.iter().find(|(r, _)| at.starts_with(r));
        repo.is_some_and(|(_, times)| times.iter().any(|c| (c - t).abs() <= DAY))
    }

    /// 核对时，这一项是不是要移的那几个之一。
    fn focused(&self, path: &Path) -> bool {
        self.env.focus.is_some_and(|f| f(path))
    }
    /// 要不要解码：扫描时别的条件都过了才看，核对时只看要移的。
    fn worth_looking(&self, path: &Path, clear: bool) -> bool {
        match self.env.focus {
            Some(f) => f(path),
            None => clear,
        }
    }

    fn pictures(&self, path: &Path, id: FileId, at: &[At]) -> Vec<Option<Thumb>> {
        if self.env.cancel.load(Ordering::Relaxed) {
            return vec![None; at.len()];
        }
        let cache = || PICTURES.lock().unwrap_or_else(|e| e.into_inner());
        let key = |a: &At| (id, if let At::Second(t) = a { (t * 1000.0) as i64 } else { -1 });
        let mut out: Vec<Option<Thumb>> = {
            let c = cache();
            at.iter().map(|a| c.get(&key(a)).cloned()).collect()
        };
        let missing: Vec<usize> = (0..at.len()).filter(|&i| out[i].is_none()).collect();
        if missing.is_empty() {
            return out;
        }
        // 解码在系统自己的线程里，那边不受「不许下载」的限制，所以只在云端的先挡在这里。
        if fs::symlink_metadata(path).map_or(true, |m| !m.is_file() || m.st_flags() & SF_DATALESS != 0) {
            return out;
        }
        if let Some(tell) = self.env.tell {
            tell(self.an.root, path);
        }
        let ask: Vec<At> = missing.iter().map(|&i| at[i]).collect();
        let got = (self.env.look)(path, &ask);
        let mut c = cache();
        if c.len() > MAX_PICTURES {
            c.clear();
        }
        for (i, t) in missing.into_iter().zip(got) {
            if let Some(t) = &t {
                c.insert(key(&at[i]), t.clone());
            }
            out[i] = t;
        }
        out
    }

    /// 一支片子取哪几个时间点。真的解码时挑关键帧附近的，快得多。
    fn moments(&self, v: &Vid, secs: f64, id: FileId) -> Vec<f64> {
        if !self.env.real_look || self.env.cancel.load(Ordering::Relaxed) {
            return SPOTS.iter().map(|q| q * secs).collect();
        }
        let known = || MOMENTS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(m) = known().get(&id) {
            return m.clone();
        }
        let m = look::spots(&v.path, secs, &SPOTS);
        known().insert(id, m.clone());
        m
    }

    /// 同样的时间点上有几处画面不一样。None = 有一边读不出来。
    fn unlike(&self, a: &Vid, b: &Vid, quick: bool) -> Option<usize> {
        let (x, y) = (a.shape?.secs, b.shape?.secs);
        let id = |v: &Vid| (v.dev, v.ino, v.mtime, v.len);
        // 按 b 取点，这样同一个 b 和好几个比时只用解码一次。
        let at: Vec<At> = self.moments(b, y, id(b)).into_iter().zip(SPOTS).map(|(t, q)| if t < x - 0.2 { t } else { q * x.min(y) }).map(At::Second).collect();
        let compare = |at: &[At]| unlike_spots(&self.pictures(&a.path, id(a), at), &self.pictures(&b.path, id(b), at));
        // 解码是扫描里最慢的一步。只是给建议时先看一半的点，全一样就够了；有不一样的再看全。
        // 要默认勾选的、核对时要移的，都看全。
        if quick && compare(&[at[1], at[3], at[5]]) == Some(0) {
            return Some(0);
        }
        compare(&at)
    }

    /// 能给这一项作依据的成品：属于同一支片子、比 `newest` 更新、而且长短对得上。最合适的排在最前面，至少有一个。
    fn finished_after(&self, need: &Need, newest: i64) -> Result<Vec<&Vid>, Why> {
        let all = match need.ep {
            Some(i) => &self.an.eps[i].finished,
            None => &self.loose,
        };
        if all.is_empty() {
            let drafts = self.an.finds.videos.iter().any(|v| v.episode == need.ep && v.marks.draft);
            return Err(why("no_finished", if drafts { "只有预览或小样，还没有成品视频" } else { "还没有找到成品视频" }));
        }
        let mut list: Vec<&Vid> = all.iter().collect();
        if need.ep.is_none() {
            // 一个工程的 out/ 里可能放着好几支片子：先看同一个子文件夹里的成品，再看整个工程；
            // 整个工程的成品不是同一支时就分不清，不能拿别的片子作依据。
            let out_at = need.rel.iter().position(|n| role(n) == Role::Output).map_or(0, |i| i + 1);
            let near = (out_at + 1..need.rel.len()).rev().find_map(|n| {
                let v: Vec<&Vid> = all.iter().filter(|v| v.rel.len() > n && v.rel[..n] == need.rel[..n]).collect();
                (!v.is_empty()).then_some(v)
            });
            if let Some(v) = near {
                list = v;
            }
            if !one_film(&list) && need.key.is_none_or(str::is_empty) {
                return Err(why("finished_unclear", "这个工程里有好几支片子，分不清它是哪一支的"));
            }
        }
        // 同一期里别的做法渲出来的（remotion/out 和 out）不能互相作依据；放进成片的可以。
        let mine = out_root(need.rel);
        if !mine.is_empty() {
            list.retain(|v| v.delivery || v.marks.last || v.out_root() == mine);
            if list.is_empty() {
                return Err(why("finished_unclear", "成品在别的输出文件夹里，可能不是同一次渲染的"));
            }
        }
        if let Some(key) = need.key.filter(|k| !k.is_empty()) {
            // draft、raw 这些词去掉以后还剩别的字，就得和成品的名字对得上。
            list.retain(|v| related(key, &v.key));
            if list.is_empty() {
                return Err(why("finished_unclear", "名字和成品对不上，可能是另一个版本"));
            }
        }
        list.retain(|v| v.mtime > newest);
        if list.is_empty() {
            return Err(why("finished_older", "成品视频比它旧，可能还没渲完"));
        }
        if need.frames > 0 {
            // 按 60 帧算都放不下这么多张，这个视频就不是它们的成品。读不出时长时按每帧至少 1 KB 估。
            list.retain(|v| match v.shape {
                Some(s) => s.secs * 60.0 * 1.2 >= need.frames as f64,
                None => v.len >= need.frames * 1024,
            });
        }
        if let Some(mine) = need.shape {
            // 差几秒就是另一个剪辑：那一版只剩下这一份了。
            list.retain(|v| matches!((mine, v.shape), (Some(a), Some(b)) if a.same_cut(&b) && a.same_length(&b, EXACT)));
        }
        if list.is_empty() {
            return Err(why("different_cut", "时长或画面比例和成品对不上，可能是另一个版本"));
        }
        list.sort_by_key(|v| std::cmp::Reverse((v.delivery, v.marks.last, !v.marks.phone, v.mtime)));
        Ok(list)
    }

    fn item(&self, path: &Path, dev: u64, ino: u64, is_dir: bool, total: Totals, ep: Option<usize>) -> Item {
        Item {
            path: path.to_string_lossy().into_owned(),
            name: path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            episode: ep.map(|i| self.an.eps[i].id.clone()),
            bytes: total.bytes,
            reclaimable: total.bytes,
            files: total.files,
            mtime: total.newest,
            selected: false,
            reason: String::new(),
            is_dir,
            dev,
            ino,
            meta: Meta::default(),
        }
    }

    fn dir_item(&self, c: &Cand) -> Item {
        let mut it = self.item(&c.path, c.dir.dev, c.dir.ino, true, c.dir.total, c.episode);
        it.mtime = it.mtime.max(c.dir.inner_newest);
        it.reclaimable = reclaim_dir(&c.path, c.dir, self.env.cancel);
        it
    }

    fn file_item(&self, v: &Vid) -> Item {
        let t = Totals { bytes: v.alloc, files: 1, newest: v.mtime, holes: 0 };
        let mut it = self.item(&v.path, v.dev, v.ino, false, t, v.episode);
        it.reclaimable = if v.nlink > 1 { 0 } else { private_bytes(&v.path, v.alloc, v.flags) };
        it
    }

    /// 中间文件：有同一个剪辑的成品，画面一样，源码也没再改过，才默认勾选。`kind` 见 [`Meta::kind`]。
    fn settle(&self, it: &mut Item, need: &Need, kind: &str, vid: Option<&Vid>) {
        let mut whys = Vec::new();
        let mut fin = Vec::new();
        match self.finished_after(need, it.mtime) {
            Ok(list) => fin = list,
            Err(w) => whys.push(w),
        }
        if kind != "pass_log" {
            if let Some(src) = self.changed_since(need.ep, vid.map_or(it.mtime, |v| v.begun)) {
                let name = src.rel.last().map_or("", String::as_str);
                whys.push(why(
                    "source_changed",
                    if kind == "stems" {
                        format!("旧剪辑的混音，成品里已有压缩过的声音；源码后来改过（{name}），不一定能再混出来")
                    } else {
                        format!("源码后来改过（{name}），这一版不一定渲得回来")
                    },
                ));
            }
        }
        whys.extend(self.hold(Path::new(&it.path), need.rel, it.mtime, need.ep));
        // 长短一样不等于画面一样：同一段配音可以换一套设计重做一遍。
        if let Some(v) = vid.filter(|_| matches!(kind, "raw" | "draft") && !fin.is_empty()) {
            if self.worth_looking(&v.path, whys.is_empty()) {
                let mut read = false;
                let same = fin.iter().take(3).copied().find(|f| {
                    let n = self.unlike(v, f, false);
                    read |= n.is_some();
                    n == Some(0)
                });
                match same {
                    Some(f) => fin = vec![f],
                    None => {
                        whys.push(if read {
                            why("different_cut", "画面和成品不一样，可能是另一套设计")
                        } else {
                            why("picture_unknown", "读不出画面，没法确认成品就是这一版")
                        });
                        fin.clear();
                    }
                }
            }
        }
        let name = fin.first().map_or("", |v| v.name.as_str());
        let good = match kind {
            "pass_log" => "这是两遍编码留下的统计文件",
            "stems" => "混音可以重新生成",
            "parts" => "分段渲染的片段已经拼好",
            _ => "要用时可以重新渲染",
        };
        it.meta.finished = fin.first().map(|v| v.path.to_string_lossy().into_owned());
        decide(it, whys, format!("之后已经有成品“{name}”，{good}"));
    }

    /// 每个逐帧文件夹在成品里从第几帧开始、整串一共多少帧。分镜头渲染的（S00、S01…）按名字接起来算。
    fn frame_places(&self) -> Vec<[(usize, usize); 2]> {
        let list = &self.an.finds.frames;
        let mut out = Vec::with_capacity(list.len());
        for (c, info) in list {
            let mut sibs: Vec<&(Cand, FrameInfo)> = list.iter().filter(|(o, _)| o.path.parent() == c.path.parent()).collect();
            sibs.sort_by_key(|(o, _)| natural(&o.dir.name));
            let before = sibs.iter().take_while(|(o, _)| o.path != c.path).map(|(_, i)| i.count).sum();
            out.push([(0, info.count), (before, sibs.iter().map(|(_, i)| i.count).sum())]);
        }
        out
    }

    /// 这些帧是不是就在成品里：先要求张数和成品的时长正好对得上，再取几张和成品同一刻的画面比。
    /// None = 对不上张数，或者有一边读不出来，说不好。
    fn frames_in(&self, c: &Cand, places: &[(usize, usize)], film: &Vid) -> Option<bool> {
        let secs = film.shape?.secs;
        let fits = |&(start, total): &(usize, usize)| {
            let off = |fps: f64| (fps * secs - total as f64).abs();
            let fps = RATES.into_iter().min_by(|a, b| off(*a).total_cmp(&off(*b)))?;
            (off(fps) <= (total as f64 / 500.0).max(2.0)).then_some((start, fps))
        };
        // 一段分镜头单独看也可能碰巧对得上，所以每一种接法都试：有一种一样就是一样。
        let tried: Vec<bool> = places.iter().filter_map(fits).filter_map(|(start, fps)| self.frames_at(c, start, fps, film)).collect();
        tried.iter().any(|t| *t).then_some(true).or((!tried.is_empty()).then_some(false))
    }

    /// 这些帧从成品的第 `start` 帧开始放，每秒 `fps` 帧，画面是不是都一样。
    fn frames_at(&self, c: &Cand, start: usize, fps: f64, film: &Vid) -> Option<bool> {
        let mut names: Vec<(u64, &FileEnt)> = c.dir.files.iter().filter(|f| !is_noise(&f.name)).map(|f| (tail_number(split_ext(&f.name).0), f)).collect();
        names.sort_by_key(|x| x.0);
        let pick: Vec<usize> = SPOTS.iter().map(|q| (q * names.len() as f64) as usize).collect();
        let at: Vec<At> = pick.iter().map(|&i| At::Second((start + i) as f64 / fps + 0.5 / fps)).collect();
        let theirs = self.pictures(&film.path, (film.dev, film.ino, film.mtime, film.len), &at);
        let mine: Vec<Option<Thumb>> = pick
            .iter()
            .map(|&i| {
                let f = names[i].1;
                self.pictures(&c.path.join(&f.name), (c.dir.dev, f.ino, f.mtime, f.len), &[At::Still]).pop().flatten()
            })
            .collect();
        unlike_spots(&mine, &theirs).map(|n| n == 0)
    }

    fn frames(&self) -> Vec<Item> {
        let places = self.frame_places();
        self.an
            .finds
            .frames
            .par_iter()
            .zip(places)
            .map(|((c, info), places)| {
                let mut it = self.dir_item(c);
                it.meta.count = Some(info.count as u64);
                it.meta.first = Some(info.first.clone());
                it.meta.last = Some(info.last.clone());
                let need = Need { rel: &c.rel, ep: c.episode, key: None, frames: info.count as u64, shape: None };
                let (mut whys, mut fin) = (Vec::new(), Vec::new());
                match self.finished_after(&need, it.mtime) {
                    Ok(list) => fin = list,
                    Err(w) => whys.push(w),
                }
                whys.extend(self.hold(&c.path, need.rel, it.mtime, need.ep));
                if !info.frame_like {
                    whys.push(why("odd_name", "是编号图片，但名字不像逐帧画面，请自己看一眼"));
                }
                // 在成品里找到了同样的画面，就算源码后来改过，这一版也还在；找不到的，得能重新渲染才行。
                let mut inside = None;
                if !fin.is_empty() && self.worth_looking(&c.path, whys.is_empty()) {
                    let mut other = false;
                    let same = fin.iter().take(3).copied().find(|f| {
                        let s = self.frames_in(c, &places, f);
                        other |= s == Some(false);
                        s == Some(true)
                    });
                    if let Some(f) = same {
                        (inside, fin) = (Some(true), vec![f]);
                    } else if other {
                        (inside, fin) = (Some(false), vec![]);
                    }
                }
                let changed = self.changed_since(need.ep, it.mtime).and_then(|s| s.rel.last());
                match (inside, changed) {
                    (Some(false), _) => whys.push(why("different_cut", "画面和成品对不上，可能是另一个版本的")),
                    (None, Some(n)) if whys.is_empty() || self.focused(&c.path) => {
                        whys.push(why("source_changed", format!("源码后来改过（{n}），也没法确认成品里就是这些画面")));
                    }
                    _ => {}
                }
                let name = fin.first().map_or("", |v| v.name.as_str());
                let good = match changed {
                    Some(_) => format!("画面都在之后的成品“{name}”里；源码后来改过，再渲染会和这一版不一样"),
                    None => format!("之后已经有成品“{name}”，要用时可以重新渲染"),
                };
                it.meta.finished = fin.first().map(|v| v.path.to_string_lossy().into_owned());
                decide(&mut it, whys, good);
                it
            })
            .collect()
    }

    fn caches(&self) -> Vec<Item> {
        self.an
            .finds
            .caches
            .par_iter()
            .map(|(c, kind)| {
                let mut it = self.dir_item(c);
                it.meta.kind = Some(kind.to_string());
                let good = match *kind {
                    "bundle" => "Remotion 打包副本，里面的素材在 public 里都有原件，渲染时会重新打包",
                    "browser" => "渲染用的浏览器，下次渲染会自动重新下载",
                    _ => "打包缓存，下次渲染会重新生成，第一次会慢一些",
                };
                let whys = self.hold(&c.path, &c.rel, it.mtime, c.episode);
                decide(&mut it, whys, good.into());
                it
            })
            .collect()
    }

    fn intermediate(&self) -> (Vec<Item>, Vec<Vid>) {
        // 还没有成品时，draft 就是手上最好的版本，放进「多余的视频」里按版本挑，不当中间文件。
        let (mut files, mut as_versions) = (Vec::new(), Vec::new());
        for f in &self.an.finds.files {
            let none = match f.vid.episode {
                Some(i) => self.an.eps[i].finished.is_empty(),
                None => self.loose.is_empty(),
            };
            if f.kind == "draft" && none { as_versions.push(f.vid.clone()) } else { files.push(f) }
        }
        let mut out: Vec<Item> = files
            .par_iter()
            .map(|f| {
                let v = &f.vid;
                let mut it = self.file_item(v);
                it.meta.kind = Some(f.kind.to_string());
                it.meta.seconds = v.shape.map(|s| s.secs);
                let key = matches!(f.kind, "raw" | "draft").then_some(v.key.as_str());
                let shape = (f.kind != "pass_log").then_some(v.shape);
                self.settle(&mut it, &Need { rel: &v.rel, ep: v.episode, key, frames: 0, shape }, f.kind, Some(v));
                it
            })
            .collect();
        out.extend(self.an.finds.parts.par_iter().map(|c| {
            let mut it = self.dir_item(c);
            it.meta.kind = Some("parts".into());
            let mut sum = Some(Shape { secs: 0.0, w: 0, h: 0 });
            for f in c.dir.files.iter().filter(|f| is_video(&f.name)) {
                sum = match (sum, shape_of(&c.path.join(&f.name), f.len)) {
                    (Some(a), Some(b)) => Some(Shape { secs: a.secs + b.secs, w: b.w, h: b.h }),
                    _ => None,
                };
            }
            let need = Need { rel: &c.rel, ep: c.episode, key: None, frames: 0, shape: Some(sum) };
            self.settle(&mut it, &need, "parts", None);
            it
        }).collect::<Vec<_>>());
        (out, as_versions)
    }

    /// 和建议保留的那个是不是同一个剪辑：length / picture / unknown，None = 是同一个。
    fn differs(&self, v: &Vid, best: &Vid) -> Option<&'static str> {
        let (Some(a), Some(b)) = (v.shape, best.shape) else { return Some("unknown") };
        // 名字上看不出是草稿的，差一秒以上就可能是另外发布过的一版。
        let part = if v.marks.draft || v.marks.raw || v.marks.phone { NEAR } else { 0.0 };
        if !a.same_length(&b, part) {
            return Some("length");
        }
        // 自己写着旧版的、换了清晰度的，反正不会因为画面改主意，扫描时就不解码了。
        let settled = v.old || !(v.marks.raw || v.marks.draft) && (v.mtime > best.mtime || v.marks.phone || v.lines() != best.lines());
        if !self.worth_looking(&v.path, !settled) {
            return None;
        }
        match self.unlike(v, best, !self.focused(&v.path)) {
            None => Some("unknown"),
            // 只有一处不一样，多半是镜头切换差了一两帧。
            Some(0 | 1) => None,
            Some(_) => Some("picture"),
        }
    }

    /// 一组里不是建议保留的、也没有一模一样的那种：移走还是自己决定。
    fn suggest(&self, v: &Vid, best: &Vid, differs: Option<&str>, evidence: bool) -> (&'static str, String) {
        let m = &v.marks;
        let (s, w) = if v.old {
            ("move", "旧版")
        } else if best.marks.phone && !m.phone && v.lines() > best.lines() {
            // 只剩手机版是「成品」时，更清楚的这一个不能劝人移走。
            ("review", "比建议保留的那个更清楚，请自己决定")
        } else if evidence && v.mtime > best.mtime {
            ("review", "比建议保留的那个更新，别的逐帧画面、中间文件也是拿它当成品的")
        } else if evidence {
            ("review", "别的逐帧画面、中间文件是拿它当成品的，移走之后那些就没有依据了")
        } else if !m.raw && !m.draft && v.mtime > best.mtime {
            ("review", "比建议保留的那个更新，请自己决定")
        } else {
            match differs {
                Some("length") if m.raw || m.draft => ("review", "长短和建议保留的不一样，是另一个剪辑"),
                Some("length") => ("review", "剪辑不同，可能发布过"),
                Some("picture") => ("review", "画面和建议保留的不一样，可能是另一套设计"),
                Some(_) => ("review", "读不出时长或画面，没法和建议保留的比，请自己看一眼"),
                None if m.raw => ("move", "没有声音或没配乐的版本"),
                None if m.draft => ("move", "小样或预览"),
                None if m.phone || v.lines() != best.lines() => ("review", "另一个清晰度的版本，看你还要不要发"),
                None if v.mtime < best.mtime => ("move", "更早的版本"),
                None => ("move", "同一支的另一个版本"),
            }
        };
        (s, w.into())
    }

    /// `evidence`：被逐帧画面、中间文件当成成品的那些视频。
    fn old_versions(&self, extra: Vec<Vid>, evidence: &HashSet<String>) -> Vec<Item> {
        let mut vids: Vec<Vid> = self.an.finds.videos.iter().filter(|v| v.output || v.delivery || v.review || v.old).cloned().collect();
        vids.extend(extra);
        vids.sort_by(|a, b| a.path.cmp(&b.path));
        let twins = identical(&vids, self.env.cancel);

        // 主名相同的归一组；内容完全相同的，名字再不一样也是同一支，两组并成一组。
        let mut parent: Vec<usize> = (0..vids.len()).collect();
        fn top(p: &mut [usize], mut i: usize) -> usize {
            while p[i] != i {
                p[i] = p[p[i]];
                i = p[i];
            }
            i
        }
        let mut first: HashMap<(Option<usize>, String, String), usize> = HashMap::new();
        for (i, v) in vids.iter().enumerate() {
            let scope = if is_generic_key(&v.key) && v.episode.is_none() { film_folder(&v.rel) } else { String::new() };
            let j = *first.entry((v.episode, scope, v.key.clone())).or_insert(i);
            let (a, b) = (top(&mut parent, i), top(&mut parent, j));
            parent[a.max(b)] = a.min(b);
        }
        for (&i, &j) in &twins {
            let (a, b) = (top(&mut parent, i), top(&mut parent, j));
            parent[a.max(b)] = a.min(b);
        }
        let mut sets: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
        for i in 0..vids.len() {
            sets.entry(top(&mut parent, i)).or_default().push(i);
        }
        // 时长差两成以上、或者画面比例不同（横版和竖版），名字一样也不算同一支：从里面最好的那个开始，一堆堆分开。
        let mut groups: Vec<Vec<usize>> = Vec::new();
        for mut left in sets.into_values() {
            while left.len() >= 2 {
                let b = vids[best_of(&vids, &left)].shape;
                let (same, rest): (Vec<usize>, Vec<usize>) = left.iter().partition(|&&i| match (b, vids[i].shape) {
                    (Some(x), Some(y)) => x.same_cut(&y),
                    _ => true,
                });
                if same.len() >= 2 {
                    groups.push(same.clone());
                }
                left = if same.is_empty() { vec![] } else { rest };
            }
        }
        let mut out: Vec<Item> = groups
            .par_iter()
            .flat_map_iter(|members| {
                let best = best_of(&vids, members);
                let twin = |i: usize| twins.get(&i).copied().unwrap_or(i);
                // 内容完全相同的几份里留哪一份：成片 > 检查记录之类存着的 > 输出文件夹里的。
                // 输出文件夹里的名字往往是写死的，下次预览就被覆盖了，靠不住。
                let place = |i: usize| {
                    let v = &vids[i];
                    (!v.old, v.delivery, !v.output, v.review, i == best, std::cmp::Reverse(i))
                };
                let first_of = |class: usize| members.iter().copied().filter(|&i| twin(i) == class).max_by_key(|&i| place(i)).unwrap_or(class);
                let best = first_of(twin(best));
                let newest = newest_of(&vids, members);
                let ep = vids[best].episode;
                let set = vids[members[0]].rel.join("/");
                let name = set_name(&vids, members).unwrap_or_else(|| ep.map_or(self.an.tree.name.clone(), |i| self.an.eps[i].name.clone()));
                members
                    .iter()
                    .map(|&i| {
                        let v = &vids[i];
                        let mut it = self.file_item(v);
                        let copies = members.iter().filter(|&&j| twin(j) == twin(i)).count();
                        let rep = first_of(twin(i));
                        // 优先说和建议保留的那个相同，其次是同样几份里留下的那一份。
                        let same = if i != rep { Some(rep) } else { members.iter().copied().find(|&j| j != i && twin(j) == twin(i)) };
                        let differs = if twin(i) == twin(best) { None } else { self.differs(v, &vids[best]) };
                        let (mut suggest, mut why) = if i == best {
                            let last = v.marks.draft || v.marks.raw || !(v.delivery || v.marks.last);
                            ("keep", if last { "建议保留：这是最新的一版" } else { "建议保留：这是成品" }.to_string())
                        } else if rep == best {
                            ("move", "内容和建议保留的那个完全相同".into())
                        } else if i != rep {
                            ("move", format!("内容和“{}”完全相同，留一份就够", vids[rep].name))
                        } else {
                            let (s, w) = self.suggest(v, &vids[best], differs, evidence.contains(it.path.as_str()));
                            if s == "move" && copies > 1 {
                                // 一样的几份不能全劝人移走，不然这一版就没了。
                                ("review", format!("有 {copies} 份完全一样的，先留着这一份"))
                            } else {
                                (s, w)
                            }
                        };
                        // 说明里写着要留的，不劝人移走。
                        if let Some(n) = self.noted(&v.rel, v.episode) {
                            it.meta.holds.push(n.code.into());
                            if suggest == "move" {
                                (suggest, why) = ("review", n.text);
                            }
                        }
                        it.reason = why;
                        it.meta.suggest = Some(suggest.into());
                        it.meta.newest = i == newest;
                        it.meta.differs = differs.map(String::from);
                        it.meta.set = Some(set.clone());
                        it.meta.set_name = Some(name.clone());
                        it.meta.seconds = v.shape.map(|s| s.secs);
                        it.meta.width = v.shape.map(|s| s.w).filter(|&w| w > 0);
                        it.meta.height = v.shape.map(|s| s.h).filter(|&h| h > 0);
                        it.meta.same_as = same.map(|r| vids[r].path.to_string_lossy().into_owned());
                        it
                    })
                    .collect::<Vec<_>>()
            })
            .collect();
        tell_apart(&mut out);
        out
    }

    fn deps(&self) -> Vec<Item> {
        self.an
            .finds
            .deps
            .par_iter()
            .map(|(c, lock, cmd)| {
                let mut it = self.dir_item(c);
                it.meta.lock = Some(lock.clone());
                it.meta.install = Some(cmd.clone());
                for s in &c.dir.dirs {
                    it.bytes = it.bytes.saturating_sub(s.total.bytes);
                    it.files = it.files.saturating_sub(s.total.files);
                    it.meta.contains.push(c.path.join(&s.name).to_string_lossy().into_owned());
                }
                it.reclaimable = it.reclaimable.min(it.bytes);
                it.meta.linked_by = links_into(self.env.links, &c.path);
                it.reason = match it.meta.linked_by.len() {
                    0 => format!("要用时重新安装：{cmd}"),
                    n => format!("另外有 {n} 处用符号链接指着它；要用时重新安装：{cmd}"),
                };
                it
            })
            .collect()
    }

    fn whole(&self, project: &Path) -> Vec<Item> {
        let mut out = Vec::new();
        let mut add = |path: &Path, d: &Dir, ep: Option<usize>, users: &[String]| {
            let mut it = self.item(path, d.dev, d.ino, true, d.total, ep);
            it.meta.kind = Some(if ep.is_some() { "episode" } else { "project" }.into());
            it.meta.estimate = true;
            it.meta.linked_by = links_into(self.env.links, path);
            let last = if d.total.newest == 0 { 0 } else { d.total.newest };
            it.reason = if let Some(p) = users.first() {
                format!("正在被 {p} 使用，不能移")
            } else if self.env.now - last < IDLE_DAYS * DAY {
                "最近 7 天还动过".into()
            } else if !it.meta.linked_by.is_empty() {
                format!("另外有 {} 处用符号链接指着它", it.meta.linked_by.len())
            } else {
                "整个文件夹，包括源码和素材，移走前请确认".into()
            };
            if self.focused(path) {
                it.meta.notes = self.noted_inside(d, ep);
            }
            if let Some(n) = it.meta.notes.first() {
                it.meta.holds.push("keep_note".into());
                it.reason = format!("{} 里写着要留着：{}", last_name(&n.file), n.line);
            }
            out.push(it);
        };
        add(project, self.an.tree, None, &self.project_users);
        for (i, e) in self.an.eps.iter().enumerate() {
            let Some(p) = &e.path else { continue };
            let Some(d) = lookup(self.an.tree, &e.id) else { continue };
            add(p, d, Some(i), &users_of(self.env.open, p));
        }
        out
    }
}

/// 一组里建议留哪一个：成片文件夹里的 > 名字写着终版的 > 清晰度高的 > 新的。
fn best_of(vids: &[Vid], members: &[usize]) -> usize {
    let rank = |i: usize| {
        let (v, m) = (&vids[i], &vids[i].marks);
        (!v.old, !m.raw, !m.draft, v.delivery, m.last, !m.phone)
    };
    let mut left = members.to_vec();
    if let Some(r) = left.iter().map(|&i| rank(i)).max() {
        left.retain(|&i| rank(i) == r);
    }
    if left.iter().all(|&i| vids[i].lines().is_some()) {
        let h = left.iter().map(|&i| vids[i].lines()).max().flatten();
        left.retain(|&i| vids[i].lines() == h);
    }
    let newest = left.iter().copied().max_by_key(|&i| (vids[i].mtime, std::cmp::Reverse(i))).unwrap_or(members[0]);
    // 写着同一个版本号，后来又压了一个小得多的：留大的。
    let n = &vids[newest];
    let again = |v: &Vid| v.marks.ver.is_some() && v.marks.ver == n.marks.ver && v.len > n.len + n.len / 4;
    left.into_iter()
        .filter(|&i| i == newest || again(&vids[i]) && n.mtime - vids[i].mtime < 3 * 3600)
        .max_by_key(|&i| (vids[i].len, std::cmp::Reverse(i)))
        .unwrap_or(newest)
}

/// 一组里最新的一版。草稿、没声音的、旧版和手机版不算，除非只剩这些。
fn newest_of(vids: &[Vid], members: &[usize]) -> usize {
    let full = |i: &usize| {
        let (v, m) = (&vids[*i], &vids[*i].marks);
        !(v.old || m.raw || m.draft || m.phone)
    };
    let pick = |list: Vec<usize>| list.into_iter().max_by_key(|&i| (vids[i].mtime, std::cmp::Reverse(i)));
    pick(members.iter().copied().filter(full).collect())
        .or_else(|| pick(members.iter().copied().filter(|&i| !vids[i].old).collect()))
        .or_else(|| pick(members.to_vec()))
        .unwrap_or(members[0])
}

/// 同一期里有两组名字一样（长短不同的剪辑、横版和竖版）时，在名字后面写上时长和方向。
fn tell_apart(items: &mut [Item]) {
    let mut tails: HashMap<String, (String, String)> = HashMap::new();
    for it in items.iter().filter(|i| i.meta.suggest.as_deref() == Some("keep")) {
        let m = &it.meta;
        let mut tail = m.seconds.map(|s| format!("{} 秒", s.round())).unwrap_or_default();
        if let (Some(w), Some(h)) = (m.width, m.height) {
            tail += if w > h { "，横版" } else if w < h { "，竖版" } else { "，方形" };
        }
        let name = format!("{}\0{}", it.episode.as_deref().unwrap_or(""), m.set_name.as_deref().unwrap_or(""));
        tails.insert(m.set.clone().unwrap_or_default(), (name, tail));
    }
    let mut seen: HashMap<String, usize> = HashMap::new();
    for (name, _) in tails.values() {
        *seen.entry(name.clone()).or_default() += 1;
    }
    for it in items {
        let Some((name, tail)) = tails.get(it.meta.set.as_deref().unwrap_or("")) else { continue };
        if seen[name] > 1 && !tail.is_empty() {
            if let Some(n) = &mut it.meta.set_name {
                *n = format!("{n}（{tail}）");
            }
        }
    }
}

/// 显示用的组名：成员文件名的公共开头。
fn set_name(vids: &[Vid], members: &[usize]) -> Option<String> {
    let mut it = members.iter().map(|&i| split_ext(&vids[i].name).0);
    let mut p = it.next()?.to_string();
    for n in it {
        let same: usize = p.chars().zip(n.chars()).take_while(|(a, b)| a == b).map(|(a, _)| a.len_utf8()).sum();
        p.truncate(same);
    }
    let sep = |c: char| " -_.·(（[【".contains(c);
    let mut t = p.trim_end_matches(sep);
    if let Some(r) = t.strip_suffix(['v', 'V']) {
        if r.ends_with(sep) {
            t = r.trim_end_matches(sep);
        }
    }
    // 一个汉字也能当名字，一个字母不行。
    (t.chars().count() >= 2 || !t.is_ascii()).then(|| t.to_string())
}

/// out/<片名>/… 里的 <片名>。
fn film_folder(rel: &[String]) -> String {
    let dirs = &rel[..rel.len().saturating_sub(1)];
    let Some(at) = dirs.iter().position(|n| role(n) == Role::Output) else { return String::new() };
    dirs.get(at + 1).filter(|n| role(n) == Role::Neutral).cloned().unwrap_or_default()
}

fn links_into(links: &[(PathBuf, PathBuf)], target: &Path) -> Vec<String> {
    let mut v: Vec<String> = links
        .iter()
        .filter(|(from, to)| to.starts_with(target) && !from.starts_with(target))
        .map(|(from, _)| from.to_string_lossy().into_owned())
        .collect();
    v.sort();
    v.dedup();
    v
}

/// 内容完全相同的视频：下标 → 第一个相同的下标。大小一样才逐块比。
fn identical(vids: &[Vid], cancel: &AtomicBool) -> HashMap<usize, usize> {
    let mut by_len: HashMap<u64, Vec<usize>> = HashMap::new();
    for (i, v) in vids.iter().enumerate() {
        by_len.entry(v.len).or_default().push(i);
    }
    by_len
        .into_par_iter()
        .filter(|(_, v)| v.len() >= 2)
        .flat_map_iter(|(_, v)| {
            let mut reps: Vec<usize> = Vec::new();
            let mut out = Vec::new();
            for i in v {
                match reps.iter().find(|&&r| {
                    // 同一个文件的两个名字（硬链接）不算重复。
                    (vids[r].dev, vids[r].ino) != (vids[i].dev, vids[i].ino) && same_content(&vids[r].path, &vids[i].path, cancel)
                }) {
                    Some(&r) => out.push((i, r)),
                    None => reps.push(i),
                }
            }
            out
        })
        .collect()
}

fn same_content(a: &Path, b: &Path, cancel: &AtomicBool) -> bool {
    let open = |p: &Path| {
        use std::os::unix::fs::OpenOptionsExt;
        fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(p)
    };
    let (Ok(a), Ok(b)) = (open(a), open(b)) else { return false };
    const N: usize = 1 << 20;
    let (mut x, mut y) = (vec![0u8; N], vec![0u8; N]);
    let mut at = 0u64;
    loop {
        if cancel.load(Ordering::Relaxed) {
            return false;
        }
        let read = |f: &fs::File, buf: &mut [u8]| -> std::io::Result<usize> {
            let mut n = 0;
            while n < buf.len() {
                match f.read_at(&mut buf[n..], at + n as u64)? {
                    0 => break,
                    k => n += k,
                }
            }
            Ok(n)
        };
        let (Ok(n), Ok(m)) = (read(&a, &mut x), read(&b, &mut y)) else { return false };
        if n != m || x[..n] != y[..n] {
            return false;
        }
        if n < N {
            return true;
        }
        at += n as u64;
    }
}

fn some_time(t: i64) -> Option<i64> {
    (t > 0).then_some(t)
}

fn group(id: &str, mut items: Vec<Item>) -> Group {
    items.sort_by(|a, b| (&a.meta.set, b.bytes, &a.path).cmp(&(&b.meta.set, a.bytes, &b.path)));
    let counted = |i: &&Item| i.meta.suggest.as_deref() != Some("keep") && i.meta.kind.as_deref() != Some("episode");
    Group {
        id: id.into(),
        bytes: items.iter().filter(counted).map(|i| i.bytes).sum(),
        reclaimable: items.iter().filter(counted).map(|i| i.reclaimable).sum(),
        items,
    }
}

/// 扫一个工程。`path` 已经是真实路径。
fn scan_project(path: &Path, kind: &str, env: &Env) -> Option<Project> {
    let md = fs::symlink_metadata(path).ok().filter(|m| m.is_dir())?;
    let name = path.file_name()?.to_str()?.to_string();
    let tree = walk_dir(path, name.clone(), &md, 0, env.cancel);
    let an = Analysis::new(path, &tree, kind);

    let mut notes = Notes::default();
    keep_notes(None, path, &tree, &mut notes);
    for (i, e) in an.eps.iter().enumerate() {
        if let (Some(p), Some(d)) = (&e.path, lookup(&tree, &e.id)) {
            keep_notes(Some(i), p, d, &mut notes);
        }
    }
    let ep_users: Vec<Vec<String>> = an
        .eps
        .iter()
        .map(|e| {
            let mut v: Vec<String> = e.path.iter().chain(&e.outs).flat_map(|p| users_of(env.open, p)).collect();
            v.sort();
            v.dedup();
            v
        })
        .collect();
    let users = users_of(env.open, path);
    let loose = an.loose_finished();

    // 工程可能在一个大仓库里，里面的源码文件夹、某一期也可能自己带着仓库，都要看。
    let mut places: Vec<PathBuf> = Vec::new();
    repos_in(path, &tree, &mut places);
    let inside = places.len();
    places.extend(repo_above(path, env.root).filter(|r| r != path));
    let repos: Vec<(RepoState, Vec<i64>)> = places
        .par_iter()
        .enumerate()
        .map(|(i, r)| (repo_state(r, if i < inside { r } else { path }), commit_times(r)))
        .collect();
    let mut commits: Vec<(PathBuf, Vec<i64>)> = places.iter().cloned().zip(repos.iter().map(|r| r.1.clone())).collect();
    commits.sort_by_key(|(p, _)| std::cmp::Reverse(p.components().count()));
    let repos: Vec<RepoState> = repos.into_iter().map(|r| r.0).collect();

    let b = Builder { env, an: &an, repos: commits, notes, project_active: tree.total.newest, loose, ep_users, project_users: users.clone() };

    let (inter, extra) = b.intermediate();
    let frames = b.frames();
    let evidence: HashSet<String> = frames.iter().chain(&inter).filter_map(|i| i.meta.finished.clone()).collect();
    let mut groups = vec![
        group("frames", frames),
        group("render_cache", b.caches()),
        group("intermediate", inter),
        group("old_versions", b.old_versions(extra, &evidence)),
        group("deps", b.deps()),
        group("whole", b.whole(path)),
    ];
    // 整个工程能腾出多少只给上限：占用减去已经查明是共用的部分。
    let shared: u64 = groups[..5].iter().map(|g| g.bytes.saturating_sub(g.reclaimable)).sum();
    for it in &mut groups[5].items {
        if it.meta.kind.as_deref() == Some("project") {
            it.reclaimable = it.bytes.saturating_sub(shared);
        }
    }
    let r = groups[5].items.iter().filter(|i| i.meta.kind.as_deref() == Some("project")).map(|i| i.reclaimable).sum();
    groups[5].reclaimable = r;
    groups.retain(|g| !g.items.is_empty());

    let recent = |t: i64| env.now - t < IDLE_DAYS * DAY;
    let episodes = an
        .eps
        .iter()
        .enumerate()
        .map(|(i, e)| Episode {
            id: e.id.clone(),
            name: e.name.clone(),
            path: e.path.as_ref().map(|p| p.to_string_lossy().into_owned()),
            outs: e.outs.iter().map(|p| p.to_string_lossy().into_owned()).collect(),
            bytes: e.total.bytes,
            last_active: some_time(e.total.newest),
            active: recent(e.total.newest),
            in_use: !b.ep_users[i].is_empty(),
            finished: e.finished.first().map(|v| v.path.to_string_lossy().into_owned()),
        })
        .collect();
    let id = path.to_string_lossy().into_owned();
    let of = |ep: Option<usize>, v: &[Vid]| v.iter().map(|v| (ep, v.path.to_string_lossy().into_owned())).collect::<Vec<_>>();
    let films = an.eps.iter().enumerate().flat_map(|(i, e)| of(Some(i), &e.finished)).chain(of(None, &b.loose)).collect();
    Some(Project {
        id: id.clone(),
        path: id,
        name,
        kind: kind.into(),
        bytes: tree.total.bytes,
        files: tree.total.files,
        last_active: some_time(tree.total.newest),
        active: recent(tree.total.newest),
        in_use: !users.is_empty(),
        used_by: users,
        git: combine_repos(&repos, path),
        repos,
        films,
        editor_files: an.finds.editor,
        denied: an.finds.holes,
        episodes,
        groups,
    })
}

// ---------------------------------------------------------------------------
// 被别的片子借用的输出
//
// v13 的无声母版后来被 v21 剪成了样片：它在 v13 里是中间文件，对 v21 来说却是素材。
// 所以把各个工程的脚本和说明读一遍，别的期、别的工程里点了名的，就不默认勾选。

struct Needle {
    /// 在哪个工程里（`projects` 的第几个）。
    project: usize,
    /// 文件（夹）自己的名字；逐帧画面还有它上一层的名字（draft/S09 里的 draft）。
    names: Vec<String>,
    ep: Option<usize>,
    /// 这一期在路径里的名字：v13-ferry、out/v13 里的 v13。
    ep_names: Vec<String>,
    /// 期的编号里的数字，13。
    num: Option<String>,
}

impl Needle {
    /// `frames`：`path` 是一个逐帧画面文件夹。`ep`：属于哪一期（`p.episodes` 的第几个）。
    fn new(project: usize, p: &Project, path: &str, frames: bool, ep: Option<usize>) -> Needle {
        let mut names = vec![last_name(path)];
        if frames {
            let up = Path::new(path).parent().and_then(|q| q.file_name()).map(|n| nfc(&n.to_string_lossy())).unwrap_or_default();
            if role(&up) == Role::Neutral && ep_token(&up).is_none() {
                names.push(up);
            }
        }
        let ep_names: Vec<String> = ep.map_or(vec![], |i| {
            let e = &p.episodes[i];
            e.path.iter().chain(&e.outs).map(|x| last_name(x)).collect()
        });
        let num = ep_names.iter().find_map(|n| ep_token(n)).and_then(|t| digit_runs(&t).next().map(String::from));
        Needle { project, names, ep, ep_names, num }
    }
}

fn digit_runs(s: &str) -> impl Iterator<Item = &str> {
    s.split(|c: char| !c.is_ascii_digit()).filter(|d| !d.is_empty())
}

fn last_name(p: &str) -> String {
    nfc(p.rsplit('/').next().unwrap_or(p))
}

/// `all`：要读哪些工程的脚本。`only`：看哪些条目（扫描时只看勾选的，核对时看要移的）。
fn mark_borrowed(projects: &mut [Project], all: &[PathBuf], only: &(dyn Fn(&Item) -> bool + Sync), cancel: &AtomicBool) {
    let mut needles: Vec<Needle> = Vec::new();
    let mut at: Vec<(usize, usize, usize)> = Vec::new();
    for (pi, p) in projects.iter().enumerate() {
        for (gi, g) in p.groups.iter().enumerate().filter(|(_, g)| matches!(g.id.as_str(), "frames" | "intermediate" | "old_versions")) {
            for (ii, it) in g.items.iter().enumerate().filter(|(_, i)| only(i) && i.meta.kind.as_deref() != Some("pass_log")) {
                let ep = it.episode.as_ref().and_then(|id| p.episodes.iter().position(|e| e.id == *id));
                needles.push(Needle::new(pi, p, &it.path, g.id == "frames", ep));
                at.push((pi, gi, ii));
            }
        }
    }
    if needles.is_empty() {
        return;
    }
    let (hits, unread) = borrowed(projects, all, &needles, cancel);
    if unread {
        // 有脚本没读成，就不敢说没人用到它们。
        for &(p, g, i) in &at {
            let it = &mut projects[p].groups[g].items[i];
            // 没勾选的也要记下来：核对的时候要提醒。
            it.meta.holds.push("refs_unread".into());
            if it.selected {
                it.selected = false;
                it.reason = "有脚本读不了，没法确认别的片子有没有用到它".into();
            }
        }
    }

    let mut refs: BTreeMap<usize, Vec<(bool, String)>> = BTreeMap::new();
    for (n, file, code) in hits {
        // 脚本排在说明前面
        refs.entry(n).or_default().push((!code, file));
    }
    let found: Vec<((usize, usize, usize), Vec<(bool, String)>)> = refs.into_iter().map(|(n, v)| (at[n], v)).collect();
    for ((p, g, i), mut v) in found {
        v.sort();
        v.dedup();
        v.truncate(5);
        let it = &mut projects[p].groups[g].items[i];
        it.meta.used_in = v.into_iter().map(|x| x.1).collect();
        it.meta.holds.push("used_elsewhere".into());
        if it.selected {
            it.selected = false;
            let f = Path::new(&it.meta.used_in[0]);
            let up = f.parent().and_then(|q| q.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            it.reason = format!("别的片子用到了它（{up}/{}）", f.file_name().map(|n| n.to_string_lossy()).unwrap_or_default());
        }
    }
}

/// 哪一根针，在哪个文件里，是不是代码。
type Hit = (usize, String, bool);

/// 把 `all` 这些工程的脚本和说明读一遍，看它们点了哪些名。第二个返回值：有文件没读成。
fn borrowed(projects: &[Project], all: &[PathBuf], needles: &[Needle], cancel: &AtomicBool) -> (Vec<Hit>, bool) {
    let mut by_name: HashMap<&str, Vec<usize>> = HashMap::new();
    for (i, n) in needles.iter().enumerate() {
        for name in &n.names {
            by_name.entry(name).or_default().push(i);
        }
    }
    let info: Vec<(&str, &[Episode])> = projects.iter().map(|p| (p.path.as_str(), p.episodes.as_slice())).collect();
    let unread = AtomicBool::new(false);
    let hits = all.par_iter().flat_map_iter(|root| borrow_walk(root, 0, root, needles, &by_name, &info, &unread, cancel)).collect();
    (hits, unread.into_inner())
}

/// 要移的是整个文件夹时：里面的输出和成品，有没有被外面的脚本、说明点名。每个文件夹一份，按文件列出来。
fn lent_out(projects: &[Project], targets: &[&Path], all: &[PathBuf], cancel: &AtomicBool) -> (Vec<Vec<String>>, bool) {
    let mut out = vec![Vec::new(); targets.len()];
    let mut needles: Vec<Needle> = Vec::new();
    let mut owner: Vec<usize> = Vec::new();
    for (t, target) in targets.iter().enumerate() {
        let mut seen: HashSet<&str> = HashSet::new();
        for (pi, p) in projects.iter().enumerate().filter(|(_, p)| target.starts_with(&p.path)) {
            let inside = |path: &str| Path::new(path) != *target && Path::new(path).starts_with(target);
            for g in p.groups.iter().filter(|g| matches!(g.id.as_str(), "frames" | "intermediate" | "old_versions")) {
                for it in g.items.iter().filter(|i| inside(&i.path) && i.meta.kind.as_deref() != Some("pass_log")) {
                    seen.insert(&it.path);
                    let ep = it.episode.as_ref().and_then(|id| p.episodes.iter().position(|e| e.id == *id));
                    needles.push(Needle::new(pi, p, &it.path, g.id == "frames", ep));
                    owner.push(t);
                }
            }
            // 只有一版的成品不在任何一组里，但别的片子最可能用的就是它。
            for (ep, f) in &p.films {
                if inside(f) && seen.insert(f) {
                    needles.push(Needle::new(pi, p, f, false, *ep));
                    owner.push(t);
                }
            }
        }
    }
    if needles.is_empty() {
        return (out, false);
    }
    let (hits, unread) = borrowed(projects, all, &needles, cancel);
    let mut files: Vec<BTreeSet<(bool, String)>> = vec![BTreeSet::new(); targets.len()];
    for (n, file, code) in hits {
        let t = owner[n];
        // 它自己里面提到自己，不算；脚本排在说明前面。
        if !Path::new(&file).starts_with(targets[t]) {
            files[t].insert((!code, file));
        }
    }
    for (o, f) in out.iter_mut().zip(files) {
        o.extend(f.into_iter().take(20).map(|x| x.1));
    }
    (out, unread)
}

#[allow(clippy::too_many_arguments)]
fn borrow_walk(
    dir: &Path, depth: usize, root: &Path, needles: &[Needle], by_name: &HashMap<&str, Vec<usize>>, info: &[(&str, &[Episode])], unread: &AtomicBool,
    cancel: &AtomicBool,
) -> Vec<Hit> {
    if depth > MAX_DEPTH {
        unread.store(true, Ordering::Relaxed);
        return vec![];
    }
    if cancel.load(Ordering::Relaxed) {
        return vec![];
    }
    // 扫描途中被别人删掉的不算没读成。
    let gone = |p: &Path| fs::symlink_metadata(p).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound);
    let Ok(n) = list_names(dir) else {
        if !gone(dir) {
            unread.store(true, Ordering::Relaxed);
        }
        return vec![];
    };
    if n.holes {
        unread.store(true, Ordering::Relaxed);
    }
    let mut out: Vec<Hit> = n
        .files
        .par_iter()
        .flat_map_iter(|f| {
            let ext = split_ext(f).1;
            let code = CODE_EXT.contains(&ext.as_str()) || matches!(ext.as_str(), "json" | "toml" | "yaml" | "yml" | "ffconcat");
            if !code && !matches!(ext.as_str(), "md" | "txt") {
                return vec![];
            }
            let p = dir.join(f);
            match read_small(&p, 1 << 20) {
                Some(text) => borrow_hits(&p, root, &text, code, needles, by_name, info),
                None => {
                    // 太大的是数据，不是脚本。
                    if !gone(&p) && fs::symlink_metadata(&p).is_ok_and(|m| m.len() <= 1 << 20) {
                        unread.store(true, Ordering::Relaxed);
                    }
                    vec![]
                }
            }
        })
        .collect();
    let subs: Vec<Vec<Hit>> = n
        .dirs
        .par_iter()
        .filter(|d| !matches!(d.as_str(), "node_modules" | ".git" | "site-packages" | "target" | "__pycache__" | ".cache" | ".remotion") && !d.starts_with(".venv"))
        .map(|d| borrow_walk(&dir.join(d), depth + 1, root, needles, by_name, info, unread, cancel))
        .collect();
    out.extend(subs.into_iter().flatten());
    out
}

fn borrow_hits(
    file: &Path, root: &Path, text: &str, code: bool, needles: &[Needle], by_name: &HashMap<&str, Vec<usize>>, info: &[(&str, &[Episode])],
) -> Vec<Hit> {
    let mut out: Vec<Hit> = Vec::new();
    // 这个脚本属于哪个工程的哪一期。
    let home = info.iter().position(|(p, _)| Path::new(p) == root);
    let file_ep = home.and_then(|h| {
        info[h].1.iter().position(|e| e.path.iter().chain(&e.outs).any(|x| file.starts_with(x)))
    });
    // 工程公用的脚本里，文件名或 src/v21 这样的目录名写着编号，就是那一期的（tools/clips21.sh）。
    let rel = file.strip_prefix(root).unwrap_or(file);
    let stem = file.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let mut file_nums: Vec<String> = digit_runs(&stem).map(String::from).collect();
    for c in rel.parent().iter().flat_map(|p| p.components()) {
        if let Some(t) = ep_token(&c.as_os_str().to_string_lossy()) {
            file_nums.extend(digit_runs(&t).take(1).map(String::from));
        }
    }
    let name_char = |c: char| c.is_alphanumeric() || "-_.·".contains(c);
    let words_of = |t: &'_ str| -> Vec<String> { t.split(|c: char| !name_char(c)).map(|w| w.trim_matches('.').to_string()).filter(|w| !w.is_empty()).collect() };
    for line in text.lines() {
        // 先粗筛：这一行有没有哪个名字。
        if !line.split(|c: char| !name_char(c)).any(|w| by_name.contains_key(w.trim_matches('.'))) {
            continue;
        }
        let whole = words_of(line);
        for chunk in line.split(|c: char| !(name_char(c) || "/$~{}".contains(c))).filter(|c| !c.is_empty()) {
            let mine = words_of(chunk);
            // 写成一条完整路径的，只看这条路径自己；用变量拼的、一段段写的（join(ROOT, "out", "v13", "raw.mp4")），看整行。
            let words = if mine.len() > 1 && !chunk.contains(['$', '{']) { &mine } else { &whole };
            for w in &mine {
                let Some(list) = by_name.get(w.as_str()) else { continue };
                for &i in list {
                    let n = &needles[i];
                    if is_borrowed(n, words, &whole, &file_nums, home == Some(n.project), file_ep, &last_name(info[n.project].0)) {
                        out.push((i, file.to_string_lossy().into_owned(), code));
                    }
                }
            }
        }
    }
    out.sort();
    out.dedup();
    out
}

/// `words`：能算作这条路径的词；`line`：整行的词；`nums`：脚本自己的编号。
fn is_borrowed(n: &Needle, words: &[String], line: &[String], nums: &[String], same_project: bool, file_ep: Option<usize>, project: &str) -> bool {
    let has = |x: &str| words.iter().any(|w| w == x);
    let names_episode = n.ep_names.iter().any(|e| has(e));
    if !same_project {
        // 别的工程要写出这个工程的名字才算；有期的还要写出是哪一期。
        return has(project) && (n.ep.is_none() || names_episode);
    }
    if n.ep.is_none() {
        // 不分期的输出，工程自己的脚本当然会提到它；写在某一期里的才算借用。
        return file_ep.is_some() && n.names.iter().all(|x| has(x)) && words.iter().any(|w| role(w) == Role::Output);
    }
    if !names_episode || file_ep == n.ep {
        return false;
    }
    if file_ep.is_some() {
        return true;
    }
    let Some(num) = &n.num else { return false };
    if !nums.is_empty() {
        return !nums.contains(num);
    }
    // 脚本没有编号（package.json）：这一行别处写着同一个编号（render13-60），就是这一期自己的命令。
    let own = line.iter().any(|w| !n.names.contains(w) && !n.ep_names.contains(w) && digit_runs(w).any(|d| d == num));
    !own
}

// ---------------------------------------------------------------------------
// 扫描

fn real_home(home: &Option<String>) -> Result<PathBuf, String> {
    let h = home.as_ref().map(PathBuf::from).unwrap_or_else(home_dir);
    check_home(&h)?;
    h.canonicalize().map_err(|e| format!("家目录无法解析：{e}"))
}

fn now_secs(now: Option<i64>) -> i64 {
    now.unwrap_or_else(|| crate::util::unix_secs(SystemTime::now()))
}

fn root_of<'r>(roots: &'r [PathBuf], path: &Path) -> Option<&'r PathBuf> {
    roots.iter().find(|r| path.starts_with(r) && path != r.as_path())
}

pub fn scan(opts: &VideoOptions, cancel: &AtomicBool, emit: Emit) -> Result<VideoReport, String> {
    let start = Instant::now();
    crate::util::raise_fd_limit();
    let home = real_home(&opts.home)?;
    let now = now_secs(opts.now);
    let (roots, info) = resolve_roots(&home, &opts.roots);
    emit(json!({ "type": "started", "roots": info }));

    let mut found = Found::default();
    pool().install(|| {
        for f in roots.par_iter().map(|r| find_projects(r, 0, cancel)).collect::<Vec<_>>() {
            found.projects.extend(f.projects);
            found.links.extend(f.links);
        }
    });
    let every: Vec<PathBuf> = found.projects.iter().map(|(p, _)| p.clone()).collect();
    if let Some(only) = &opts.projects {
        let want: HashSet<String> = only.iter().map(|p| fold_path(Path::new(p))).collect();
        found.projects.retain(|(p, _)| want.contains(&fold_path(p)));
    }
    found.projects.sort();
    let total = found.projects.len();
    let done = AtomicUsize::new(0);
    emit(json!({ "type": "found", "count": total, "names": found.projects.iter().map(|(p, _)| p.file_name().map(|n| n.to_string_lossy().into_owned())).collect::<Vec<_>>() }));

    let open = open_paths(&home);
    // 工程之间用符号链接共用 node_modules、字体很常见，先收齐再逐个判断。
    let links = Mutex::new(found.links);
    pool().install(|| {
        found.projects.par_iter().for_each(|(p, _)| {
            if let Ok(n) = list_names(p) {
                let mut v: Vec<_> = n.links.iter().filter_map(|l| p.join(l).canonicalize().ok().map(|t| (p.join(l), t))).collect();
                // 期里的链接也算，例如 v11-garden/node_modules。
                for d in n.dirs.iter().filter(|d| !skip_when_finding(d)) {
                    let sub = p.join(d);
                    if let Ok(n) = list_names(&sub) {
                        v.extend(n.links.iter().filter_map(|l| sub.join(l).canonicalize().ok().map(|t| (sub.join(l), t))));
                    }
                }
                links.lock().unwrap_or_else(|e| e.into_inner()).extend(v);
            }
        })
    });
    let links = links.into_inner().unwrap_or_else(|e| e.into_inner());

    let file_name = |p: &Path| p.file_name().map(|n| n.to_string_lossy().into_owned());
    let tell = |project: &Path, film: &Path| emit(json!({ "type": "looking", "name": file_name(project), "film": file_name(film) }));
    let mut projects: Vec<Project> = pool().install(|| {
        found
            .projects
            .par_iter()
            .with_max_len(1)
            .filter_map(|(p, kind)| {
                if cancel.load(Ordering::Relaxed) {
                    return None;
                }
                let root = root_of(&roots, p)?;
                let env = Env { now, open: &open, links: &links, cancel, root, look: opts.look.unwrap_or(look::thumbs), real_look: opts.look.is_none(), focus: None, tell: Some(&tell) };
                let out = scan_project(p, kind, &env);
                if cancel.load(Ordering::Relaxed) {
                    return None; // 半截的结果不能用：没读完的地方可能正是判断的依据
                }
                let n = done.fetch_add(1, Ordering::Relaxed) + 1;
                emit(json!({ "type": "progress", "done": n, "total": total, "name": p.file_name().map(|n| n.to_string_lossy()) }));
                out
            })
            .collect()
    });
    // 只刷新几个工程时，也要读全部工程的脚本才知道有没有被借用。
    pool().install(|| mark_borrowed(&mut projects, &every, &|i| i.selected, cancel));
    if cancel.load(Ordering::Relaxed) {
        projects.clear();
    }
    for pr in &projects {
        emit(json!({ "type": "project", "project": pr }));
    }
    projects.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.path.cmp(&b.path)));

    let chosen = || projects.iter().flat_map(|p| &p.groups).flat_map(|g| &g.items).filter(|i| i.selected);
    let report = VideoReport {
        bytes: projects.iter().map(|p| p.bytes).sum(),
        selected_bytes: chosen().map(|i| i.bytes).sum(),
        selected_reclaimable: chosen().map(|i| i.reclaimable).sum(),
        roots: info,
        elapsed_ms: start.elapsed().as_millis() as u64,
        cancelled: cancel.load(Ordering::Relaxed),
        projects,
    };
    emit(json!({ "type": "finished", "bytes": report.bytes, "selected_bytes": report.selected_bytes, "cancelled": report.cancelled }));
    Ok(report)
}

// ---------------------------------------------------------------------------
// 移走之前再核对

fn refuse(path: &str, code: &str, reason: impl Into<String>) -> Refused {
    Refused { path: path.into(), code: code.into(), reason: reason.into(), refs: vec![] }
}

pub fn check(req: &CheckRequest, cancel: &AtomicBool) -> Result<CheckReport, String> {
    let start = Instant::now();
    crate::util::raise_fd_limit();
    let home = real_home(&req.home)?;
    let now = now_secs(req.now);
    let (roots, info) = resolve_roots(&home, &req.roots);
    // 没权限读的根目录：里面有没有用到要移的东西，谁也不知道。
    let denied: Vec<PathBuf> = info.iter().filter(|r| r.state == "denied").map(|r| PathBuf::from(&r.path)).collect();
    let mut out = CheckReport::default();

    // 第一步：路径本身。留下来的都是真实存在、中间没有符号链接、在某个工程里的。
    struct Want {
        asked: String,
        real: PathBuf,
        md: fs::Metadata,
        project: PathBuf,
        kind: &'static str,
        root: PathBuf,
    }
    let mut wants: Vec<Want> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for asked in &req.paths {
        let p = Path::new(asked);
        if !p.is_absolute() || asked.contains('\0') || p.components().any(|c| matches!(c, Component::ParentDir | Component::CurDir)) || asked.contains("/./") {
            out.refused.push(refuse(asked, "not_absolute", "路径不完整"));
            continue;
        }
        let Ok(md) = fs::symlink_metadata(p) else {
            out.refused.push(refuse(asked, "missing", "已经不在了"));
            continue;
        };
        if md.file_type().is_symlink() {
            out.refused.push(refuse(asked, "symlink", "这是一个符号链接"));
            continue;
        }
        let (Some(parent), Some(name)) = (p.parent().and_then(|q| q.canonicalize().ok()), p.file_name()) else {
            out.refused.push(refuse(asked, "outside_scope", "这个功能不处理这个位置"));
            continue;
        };
        let real = parent.join(name);
        // 最后一层也换成磁盘上的原样写法。对不上就不换：硬链接解析出来可能是另一个名字。
        let real = real.canonicalize().ok().filter(|r| fold_path(r) == fold_path(&real)).unwrap_or(real);
        // 家目录以下的部分必须就是用户给的那条路径，不能绕过符号链接。
        let given = p.strip_prefix(&home).ok().map(|r| home.join(r)).or_else(|| {
            let h = req.home.as_ref().map(PathBuf::from).unwrap_or_else(home_dir);
            p.strip_prefix(h).ok().map(|r| home.join(r))
        });
        let Some(given) = given.filter(|_| real != home) else {
            out.refused.push(refuse(asked, "outside_scope", "这个功能不处理这个位置"));
            continue;
        };
        if fold_path(&given) != fold_path(&real) {
            out.refused.push(refuse(asked, "symlink_in_path", "路径经过符号链接，Gleam 不跟随"));
            continue;
        }
        let found = root_of(&roots, &real).and_then(|r| project_above(r, &real).map(|(p, k)| (r.clone(), p, k)));
        let Some((root, project, kind)) = found else {
            out.refused.push(refuse(asked, "outside_scope", "它不在任何视频工程里"));
            continue;
        };
        // 按路径认，不按 inode：两个硬链接是两个名字，各移各的。
        if !seen.insert(fold_path(&real)) {
            out.nested.push(asked.clone()); // 同一个路径写了两遍
            continue;
        }
        wants.push(Want { asked: asked.clone(), real, md, project, kind, root });
    }

    // 套在另一个要移的文件夹里面的，跟着外层走。
    let reals: Vec<PathBuf> = wants.iter().map(|w| w.real.clone()).collect();
    let mut inner: HashSet<PathBuf> = HashSet::new();
    wants.retain(|w| {
        let covered = reals.iter().any(|r| *r != w.real && w.real.starts_with(r));
        if covered {
            inner.insert(w.real.clone());
            out.nested.push(w.asked.clone());
        }
        !covered
    });

    // 第二步：把涉及的工程重新扫一遍，看它们现在还是不是可以清理的东西。
    let open = open_paths(&home);
    let links = pool().install(|| roots.par_iter().flat_map_iter(|r| find_links(r, 0, cancel)).collect::<Vec<_>>());
    let chosen: HashSet<String> = wants.iter().map(|w| fold_path(&w.real)).collect();
    let focus = |p: &Path| chosen.contains(&fold_path(p));
    let mut fresh: HashMap<PathBuf, Option<Project>> = HashMap::new();
    for w in &wants {
        if !fresh.contains_key(&w.project) {
            let look = req.look.unwrap_or(look::thumbs);
            let env = Env { now, open: &open, links: &links, cancel, root: &w.root, look, real_look: req.look.is_none(), focus: Some(&focus), tell: None };
            let pr = pool().install(|| scan_project(&w.project, w.kind, &env));
            fresh.insert(w.project.clone(), pr);
        }
    }
    let picked = |i: &Item| focus(Path::new(&i.path));
    let mut list: Vec<Project> = fresh.values().flatten().cloned().collect();
    // 移的是整个工程、整一期的那几个。
    let whole: Vec<(PathBuf, PathBuf)> = wants
        .iter()
        .filter(|w| {
            let items = fresh.get(&w.project).and_then(Option::as_ref).into_iter().flat_map(|p| &p.groups).filter(|g| g.id == "whole").flat_map(|g| &g.items);
            items.into_iter().any(|i| fold_path(Path::new(&i.path)) == fold_path(&w.real))
        })
        .map(|w| (w.real.clone(), w.project.clone()))
        .collect();
    let every = || pool().install(|| roots.par_iter().flat_map_iter(|r| find_projects(r, 0, cancel).projects).map(|(p, _)| p).collect::<Vec<PathBuf>>());
    let mut lent: HashMap<PathBuf, Vec<String>> = HashMap::new();
    let mut lent_unread = false;
    if !whole.is_empty() {
        let targets: Vec<&Path> = whole.iter().map(|w| w.0.as_path()).collect();
        let all = every();
        let (files, unread) = pool().install(|| lent_out(&list, &targets, &all, cancel));
        lent.extend(whole.iter().map(|w| w.0.clone()).zip(files));
        lent_unread = unread;
    }
    if list.iter().flat_map(|p| &p.groups).any(|g| matches!(g.id.as_str(), "frames" | "intermediate" | "old_versions") && g.items.iter().any(picked)) {
        let all = every();
        pool().install(|| mark_borrowed(&mut list, &all, &picked, cancel));
        for p in list {
            fresh.insert(PathBuf::from(&p.path), Some(p));
        }
    }
    if cancel.load(Ordering::Relaxed) {
        for w in &wants {
            out.refused.push(refuse(&w.asked, "cancelled", "已停止"));
        }
        return Ok(out);
    }

    // 每个版本组里要移走的数量：整组都选了就整组拦下。同时看清楚一模一样的那几份是不是全要移走。
    let moving = |path: &str| reals.iter().any(|r| Path::new(path).starts_with(r));
    let mut full_sets: HashSet<(PathBuf, String)> = HashSet::new();
    let mut lost: HashMap<String, Vec<&'static str>> = HashMap::new();
    for (proj, pr) in &fresh {
        let mut sets: HashMap<&str, Vec<&Item>> = HashMap::new();
        for it in pr.iter().flat_map(|p| &p.groups).filter(|g| g.id == "old_versions").flat_map(|g| &g.items) {
            sets.entry(it.meta.set.as_deref().unwrap_or("")).or_default().push(it);
        }
        for (set, items) in sets {
            // 读不到的不能算留下的那一个。
            let stays = |i: &&Item| !moving(&i.path) && Path::new(&i.path).is_file();
            if !items.iter().any(stays) {
                full_sets.insert((proj.clone(), set.to_string()));
            }
            for (path, copies) in same_content_as(&items) {
                if copies.iter().any(stays) {
                    continue;
                }
                let l = lost.entry(path).or_default();
                if copies.iter().any(|i| i.meta.newest) {
                    l.push("newest");
                }
                if copies.len() > 1 {
                    l.push("last_copy");
                }
            }
        }
    }

    // 要移整个文件夹的，一次把别处都查完：几个一起移时不用各走一遍。
    let mut found: HashMap<PathBuf, Refs> = HashMap::new();
    if !whole.is_empty() {
        let refs = pool().install(|| find_references(&whole, &roots, &denied, &home, cancel));
        found.extend(whole.into_iter().map(|w| w.0).zip(refs));
    }

    for w in wants {
        let shown = w.asked.as_str();
        let Some(pr) = fresh.get(&w.project).and_then(Option::as_ref) else {
            out.refused.push(refuse(shown, "missing", "工程已经不在了"));
            continue;
        };
        let key = fold_path(&w.real);
        let hit = pr.groups.iter().flat_map(|g| g.items.iter().map(move |i| (g.id.as_str(), i))).find(|(_, i)| fold_path(Path::new(&i.path)) == key);
        let Some((gid, it)) = hit else {
            out.refused.push(refuse(shown, "not_allowed", "现在的规则不把它当成可以清理的东西"));
            continue;
        };
        if (it.dev, it.ino) != (w.md.dev(), w.md.ino()) {
            out.refused.push(refuse(shown, "changed", "扫描之后它变了，没有动它"));
            continue;
        }
        if let Some(e) = req.expect.get(shown) {
            let differs = e.dev.is_some_and(|v| v != it.dev) || e.ino.is_some_and(|v| v != it.ino) || e.files.is_some_and(|v| v != it.files) || e.mtime.is_some_and(|v| v != it.mtime);
            if differs {
                out.refused.push(refuse(shown, "changed", "扫描之后它变了，没有动它"));
                continue;
            }
        }
        let users = users_of(&open, &w.real);
        if let Some(p) = users.first() {
            out.refused.push(refuse(shown, "in_use", format!("正在被 {p} 使用，请先退出它")));
            continue;
        }
        if now - it.mtime < BUSY_SECS {
            out.refused.push(refuse(shown, "busy", "刚刚还在写入，可能正在渲染"));
            continue;
        }
        if gid == "old_versions" && full_sets.contains(&(w.project.clone(), it.meta.set.clone().unwrap_or_default())) {
            out.refused.push(refuse(shown, "keep_one", "同一支视频至少要留一个版本"));
            continue;
        }
        let mut warn: Vec<&str> = Vec::new();
        // 哪个代码的出处是哪些文件。
        let mut by: BTreeMap<&str, Vec<String>> = BTreeMap::new();
        let mut git = Vec::new();
        let mut cloud_count = 0;
        if now - it.mtime < IDLE_DAYS * DAY {
            warn.push("active");
        }
        // 刚才重新扫描时不肯默认勾选的，把原因原样带出来。
        warn.extend(it.meta.holds.iter().map(String::as_str));
        // 依据的成品要是也在这次要移走的里面，就等于没有成品。
        if it.meta.finished.as_deref().is_some_and(moving) {
            warn.push("no_finished");
        }
        if matches!(gid, "frames" | "render_cache" | "intermediate") && !it.selected && warn.is_empty() {
            warn.push("not_suggested"); // 不该走到这里；万一有哪个原因漏了代码，也不能当成没事
        }
        if gid == "old_versions" {
            match it.meta.differs.as_deref() {
                Some("unknown") => warn.push("picture_unknown"),
                Some(_) => warn.push("different_cut"),
                None => {}
            }
            if it.meta.suggest.as_deref() == Some("keep") {
                warn.push("suggested_keep");
            }
            warn.extend(lost.get(&it.path).into_iter().flatten());
        }
        if !it.meta.linked_by.is_empty() {
            warn.push("linked");
            by.insert("linked", it.meta.linked_by.clone());
        }
        by.insert("used_elsewhere", it.meta.used_in.clone());
        by.insert("keep_note", it.meta.notes.iter().map(|n| n.file.clone()).collect());
        if gid == "whole" {
            // 别处的链接指着它，移走就断了。
            let mut found = found.remove(&w.real).unwrap_or_else(|| Refs { late: true, ..Default::default() });
            found.links.extend(it.meta.linked_by.iter().cloned());
            found.links.sort();
            found.links.dedup();
            if !found.links.is_empty() {
                out.refused.push(Refused { path: shown.into(), code: "referenced".into(), reason: "别处用符号链接指着它".into(), refs: found.links });
                continue;
            }
            if !found.code.is_empty() {
                out.refused.push(Refused { path: shown.into(), code: "referenced".into(), reason: "别的工程的代码按路径用到了它".into(), refs: found.code });
                continue;
            }
            if let Some(first) = found.unread.first() {
                let first = first.strip_prefix(home.to_string_lossy().as_ref()).filter(|r| r.starts_with('/')).map_or_else(|| first.clone(), |rest| format!("~{rest}"));
                let reason = format!("有 {} 处读不了（{first}），没法确认那里有没有用到它", found.unread.len());
                out.refused.push(Refused { path: shown.into(), code: "refs_unknown".into(), reason, refs: found.unread });
                continue;
            }
            if found.late {
                out.refused.push(refuse(shown, "refs_unknown", "没能查完别的工程有没有用到它，请稍后再试"));
                continue;
            }
            // 里面的某样东西是别的片子的素材：路径写得不全（没写上一层文件夹）、上面那一遍认不出来的。
            let used = lent.remove(&w.real).unwrap_or_default();
            if !used.is_empty() {
                warn.push("used_elsewhere");
            }
            if lent_unread {
                warn.push("refs_unread");
            }
            // 写着要留着它的说明、点名用到它的说明，前面已经问过了。
            found.docs.retain(|d| !used.contains(d) && !it.meta.notes.iter().any(|n| n.file == *d));
            by.insert("used_elsewhere", used);
            if !found.docs.is_empty() {
                warn.push("mentioned");
                by.insert("mentioned", found.docs);
            }
            if found.cloud_count > 0 {
                warn.push("refs_cloud");
                cloud_count = found.cloud_count;
                by.insert("refs_cloud", found.cloud);
            }
            git = pr.repos.iter().filter(|r| Path::new(&r.path).starts_with(&w.real)).cloned().collect::<Vec<_>>();
            if !git.iter().any(|r| Path::new(&r.path) == w.real) {
                // 它在一个更大的仓库里：没提交的只数它自己下面的。
                git.extend(repo_above(&w.real, &w.root).map(|r| repo_state(&r, &w.real)));
            }
            let places: Vec<PathBuf> = git.iter().map(|r| PathBuf::from(&r.path)).collect();
            git.par_iter_mut().for_each(|r| r.look_closer(&w.real, &places));
            for code in repo_warnings(&git) {
                let of = git.iter().filter(|r| repo_warnings(std::slice::from_ref(r)).contains(&code));
                by.insert(code, of.map(|r| r.path.clone()).collect());
                warn.push(code);
            }
            if pr.editor_files > 0 {
                warn.push("editor_files");
            }
        }
        let mut told = HashSet::new();
        warn.retain(|w| told.insert(*w));
        by.retain(|code, files| !files.is_empty() && warn.contains(code));
        for files in by.values_mut() {
            let mut once = HashSet::new();
            files.retain(|f| once.insert(f.clone()));
        }
        let mut refs: Vec<String> = Vec::new();
        for f in warn.iter().filter_map(|w| by.get(w)).flatten() {
            if !refs.contains(f) {
                refs.push(f.clone());
            }
        }
        out.ok.push(CheckOk {
            path: it.path.clone(),
            group: gid.into(),
            project: pr.path.clone(),
            is_dir: it.is_dir,
            dev: it.dev,
            ino: it.ino,
            bytes: it.bytes,
            reclaimable: it.reclaimable,
            reason: (!it.selected && !it.reason.is_empty()).then(|| it.reason.clone()),
            warn: warn.into_iter().map(String::from).collect(),
            refs,
            refs_by: by.into_iter().map(|(k, v)| (k.to_string(), v)).collect(),
            cloud_count,
            notes: it.meta.notes.clone(),
            git,
        });
    }
    out.elapsed_ms = start.elapsed().as_millis() as u64;
    Ok(out)
}

/// 扫描根目录下面的符号链接（不进依赖目录），给「谁指着它」用。
fn find_links(dir: &Path, depth: usize, cancel: &AtomicBool) -> Vec<(PathBuf, PathBuf)> {
    if depth > MAX_FIND_DEPTH || cancel.load(Ordering::Relaxed) {
        return vec![];
    }
    let Ok(n) = list_names(dir) else { return vec![] };
    let mut out: Vec<_> = n.links.iter().filter_map(|l| dir.join(l).canonicalize().ok().map(|t| (dir.join(l), t))).collect();
    let subs: Vec<Vec<_>> = n.dirs.par_iter().filter(|d| !skip_when_finding(d)).map(|d| find_links(&dir.join(d), depth + 1, cancel)).collect();
    out.extend(subs.into_iter().flatten());
    out
}

/// 每一项 → 和它内容一模一样的几份（包括它自己）。扫描结果里 `same_as` 是一条条的边，连起来就是一堆。
fn same_content_as<'i>(items: &[&'i Item]) -> Vec<(String, Vec<&'i Item>)> {
    let mut class: Vec<usize> = (0..items.len()).collect();
    for _ in 0..items.len() {
        let mut changed = false;
        for (i, it) in items.iter().enumerate() {
            let Some(j) = it.meta.same_as.as_ref().and_then(|p| items.iter().position(|o| o.path == *p)) else { continue };
            let low = class[i].min(class[j]);
            changed |= class[i] != low || class[j] != low;
            (class[i], class[j]) = (low, low);
        }
        if !changed {
            break;
        }
    }
    items.iter().enumerate().map(|(i, it)| (it.path.clone(), (0..items.len()).filter(|&j| class[j] == class[i]).map(|j| items[j]).collect())).collect()
}

// --------- 别处有没有用到它：代码里写着路径的，用符号链接指着的

#[derive(Default)]
struct Refs {
    code: Vec<String>,
    docs: Vec<String>,
    links: Vec<String>,
    /// 读不了的文件夹和脚本。有的话就不敢说没人用到它。
    unread: Vec<String>,
    /// 只在云端、不下载就读不了的脚本和说明（前几个），只提醒。
    cloud: Vec<String>,
    /// 这样的一共有几个。
    cloud_count: u32,
    /// 时间不够或者被取消，没查完。
    late: bool,
}

/// 要找的一个文件夹，和它在脚本里的几种写法（都已经折叠过大小写和 Unicode 写法）。
struct Quarry<'q> {
    target: &'q Path,
    project: &'q Path,
    /// 同一个工程里：写出名字就算。
    near: Vec<String>,
    /// 别的工程里：要写出上一层才算（Projects/foo、../foo、wifi/v29）。
    far: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum RefKind {
    Code,
    Doc,
    Link,
}

/// 名字在脚本里可能的写法：原样、JSON 转义（\u6d77）、网址转义（%E6%B5%B7）。
fn spellings(name: &str) -> Vec<String> {
    let f = fold(name);
    let mut v = vec![f.clone()];
    if !f.is_ascii() {
        v.push(f.encode_utf16().map(|u| if u < 128 { (u as u8 as char).to_string() } else { format!("\\u{u:04x}") }).collect());
    }
    if !f.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.~".contains(&b)) {
        v.push(f.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02x}") }).collect());
    }
    v
}

struct RefWalk<'q> {
    quarry: Vec<Quarry<'q>>,
    deadline: Instant,
    late: AtomicBool,
    unread: Mutex<Vec<PathBuf>>,
    cloud: Mutex<Vec<PathBuf>>,
    cancel: &'q AtomicBool,
}

/// 链接可以放在这些地方当命令用；这里只看链接，不读内容。
const COMMAND_DIRS: [&str; 2] = ["/opt/homebrew/bin", "/usr/local/bin"];

fn find_references(targets: &[(PathBuf, PathBuf)], roots: &[PathBuf], denied: &[PathBuf], home: &Path, cancel: &AtomicBool) -> Vec<Refs> {
    let quarry = targets
        .iter()
        .map(|(target, project)| {
            let name = |p: Option<&Path>| p.and_then(|p| p.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let (name, up) = (spellings(&name(Some(target))), spellings(&name(target.parent())));
            let mut far: Vec<String> = name.iter().map(|n| format!("../{n}")).collect();
            // 同一条路径里两层名字的转义方式是一样的；没有要转义的字时只有一种写法。
            far.extend(name.iter().flat_map(|n| up.iter().map(move |u| format!("{u}/{n}"))));
            Quarry { target, project, near: name, far }
        })
        .collect();
    let w = RefWalk {
        quarry,
        deadline: Instant::now() + Duration::from_secs(30),
        late: AtomicBool::new(false),
        unread: Mutex::new(denied.to_vec()),
        cloud: Mutex::new(vec![]),
        cancel,
    };
    let mut dirs: Vec<PathBuf> = roots.to_vec();
    let mut hits: Vec<(usize, String, RefKind)> = Vec::new();
    for extra in [".claude/skills", ".agents/skills", ".codex/skills", "bin", ".local/bin", "Library/LaunchAgents"] {
        let d = home.join(extra);
        // 这些文件夹自己（或者上一层）也可能是链接，指到某个工程里。
        for a in d.ancestors().take_while(|a| *a != home) {
            if fs::symlink_metadata(a).is_ok_and(|m| m.file_type().is_symlink()) {
                w.link(a, None, &mut hits);
            }
        }
        dirs.push(d);
    }
    for d in COMMAND_DIRS.map(Path::new) {
        for l in list_names(d).unwrap_or_default().links {
            w.link(&d.join(l), None, &mut hits);
        }
    }
    hits.extend(dirs.par_iter().flat_map_iter(|d| w.walk(d, 0, None)).collect::<Vec<_>>());

    let late = w.late.load(Ordering::Relaxed) || cancel.load(Ordering::Relaxed);
    let names = |m: Mutex<Vec<PathBuf>>, most: usize| {
        let mut v: Vec<String> = m.into_inner().unwrap_or_else(|e| e.into_inner()).iter().map(|p| p.to_string_lossy().into_owned()).collect();
        v.sort();
        v.dedup();
        let all = v.len() as u32;
        v.truncate(most);
        (v, all)
    };
    let ((unread, _), (cloud, cloud_count)) = (names(w.unread, 50), names(w.cloud, 5));
    let mut out: Vec<Refs> = targets.iter().map(|_| Refs { late, unread: unread.clone(), cloud: cloud.clone(), cloud_count, ..Default::default() }).collect();
    for (i, p, kind) in hits {
        let r = &mut out[i];
        match kind {
            RefKind::Code => &mut r.code,
            RefKind::Doc => &mut r.docs,
            RefKind::Link => &mut r.links,
        }
        .push(p);
    }
    for list in out.iter_mut().flat_map(|r| [&mut r.code, &mut r.docs, &mut r.links]) {
        list.sort();
        list.dedup();
        list.truncate(50);
    }
    out
}

impl RefWalk<'_> {
    fn miss(&self, p: &Path) {
        self.unread.lock().unwrap_or_else(|e| e.into_inner()).push(p.to_path_buf());
    }

    /// `at` 是一个符号链接，看它最后落在哪个目标里。`inside`：`at` 自己就在第几个目标里面。
    fn link(&self, at: &Path, inside: Option<usize>, out: &mut Vec<(usize, String, RefKind)>) {
        let Ok(goal) = at.canonicalize() else { return };
        for (i, q) in self.quarry.iter().enumerate() {
            if inside != Some(i) && goal.starts_with(q.target) {
                out.push((i, at.to_string_lossy().into_owned(), RefKind::Link));
            }
        }
    }

    fn walk(&self, dir: &Path, depth: usize, inside: Option<usize>) -> Vec<(usize, String, RefKind)> {
        if self.cancel.load(Ordering::Relaxed) {
            return vec![];
        }
        if Instant::now() > self.deadline {
            self.late.store(true, Ordering::Relaxed);
            return vec![];
        }
        let inside = inside.or_else(|| self.quarry.iter().position(|q| q.target == dir));
        if inside.is_some() && self.quarry.len() == 1 {
            return vec![]; // 它自己里面提到自己，不算
        }
        if depth > MAX_DEPTH {
            self.miss(dir);
            return vec![];
        }
        let n = match list_names(dir) {
            Ok(n) => n,
            Err(e) => {
                if e.kind() != std::io::ErrorKind::NotFound {
                    self.miss(dir);
                }
                return vec![];
            }
        };
        if n.holes {
            self.miss(dir);
        }
        let mut out = Vec::new();
        for l in &n.links {
            self.link(&dir.join(l), inside, &mut out);
        }
        out.extend(n.files.par_iter().with_min_len(16).flat_map_iter(|f| self.file(&dir.join(f), f, inside)).collect::<Vec<_>>());
        let subs: Vec<Vec<_>> = n
            .dirs
            .par_iter()
            .filter(|d| !matches!(d.as_str(), "node_modules" | ".git" | "site-packages" | "target" | "__pycache__" | ".cache" | ".remotion") && !d.starts_with(".venv"))
            .map(|d| self.walk(&dir.join(d), depth + 1, inside))
            .collect();
        out.extend(subs.into_iter().flatten());
        out
    }

    /// 没有后缀的文件：Makefile 之类，或者开头是 `#!` 的可执行文件。
    fn is_script(&self, p: &Path, name: &str) -> bool {
        if matches!(name, "Makefile" | "makefile" | "Justfile" | "justfile" | "Dockerfile" | "Procfile") {
            return true;
        }
        let Ok(md) = fs::symlink_metadata(p) else { return false };
        if !md.is_file() || md.mode() & 0o100 == 0 || md.len() < 2 || md.st_flags() & SF_DATALESS != 0 {
            return false;
        }
        let mut head = [0u8; 2];
        match fs::File::open(p).and_then(|mut f| f.read_exact(&mut head)) {
            Ok(()) => head == *b"#!",
            // 读不了：当成脚本，后面真的去读时会记下来。
            Err(_) => true,
        }
    }

    fn file(&self, p: &Path, name: &str, inside: Option<usize>) -> Vec<(usize, String, RefKind)> {
        let ext = split_ext(name).1;
        let code = CODE_EXT.contains(&ext.as_str()) || matches!(ext.as_str(), "json" | "toml" | "yaml" | "yml" | "html" | "css" | "plist" | "env" | "ffconcat");
        // ~/bin 里的命令一般没有后缀。
        let code = code || ext.is_empty() && self.is_script(p, name);
        if !code && !matches!(ext.as_str(), "md" | "txt") {
            return vec![];
        }
        let mut hit = vec![false; self.quarry.len()];
        let r = read_pieces(p, &mut |text, first, last| {
            for (i, q) in self.quarry.iter().enumerate().filter(|(i, _)| inside != Some(*i)) {
                let words = if q.target != q.project && p.starts_with(q.project) { &q.near } else { &q.far };
                hit[i] = hit[i] || words.iter().any(|w| mentions_in(text, w, first, last));
            }
            !self.cancel.load(Ordering::Relaxed)
        });
        match r {
            Err(Miss::Cloud) => self.cloud.lock().unwrap_or_else(|e| e.into_inner()).push(p.to_path_buf()),
            Err(Miss::Unread) => self.miss(p),
            Err(Miss::NotThere) | Ok(()) => {}
        }
        let kind = if code { RefKind::Code } else { RefKind::Doc };
        hit.into_iter().enumerate().filter(|(_, h)| *h).map(|(i, _)| (i, p.to_string_lossy().into_owned(), kind)).collect()
    }
}

enum Miss {
    /// 途中没了，或者不是普通文件。
    NotThere,
    /// 只在云端，读它就会下载。
    Cloud,
    Unread,
}

/// 大文件分几段读，每段折叠好再交给 `see`；前后两段重叠一截，免得正好把名字切断。
/// `see(文字, 是不是第一段, 是不是最后一段)`，返回 false 就不再往下读。
fn read_pieces(path: &Path, see: &mut dyn FnMut(&str, bool, bool) -> bool) -> Result<(), Miss> {
    use std::os::unix::fs::OpenOptionsExt;
    const PIECE: usize = 4 << 20;
    const OVERLAP: usize = 16 << 10;
    let miss = |e: std::io::Error| if e.kind() == std::io::ErrorKind::NotFound { Miss::NotThere } else { Miss::Unread };
    let md = fs::symlink_metadata(path).map_err(miss)?;
    if !md.is_file() {
        return Err(Miss::NotThere);
    }
    if md.st_flags() & SF_DATALESS != 0 {
        return Err(Miss::Cloud);
    }
    let mut f = fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path).map_err(miss)?;
    let mut buf: Vec<u8> = Vec::with_capacity((md.len() as usize + 1).min(PIECE + OVERLAP));
    let mut first = true;
    loop {
        let had = buf.len();
        let n = f.by_ref().take(PIECE as u64).read_to_end(&mut buf).map_err(miss)?;
        let last = n < PIECE;
        let text = String::from_utf8_lossy(&buf);
        // 每个字都没有别的写法时（绝大多数脚本），只用把 ASCII 变小写。
        if !see(&fold(&text), first, last) || last {
            return Ok(());
        }
        first = false;
        debug_assert!(had + n == buf.len());
        buf.drain(..buf.len() - OVERLAP);
    }
}

/// `text` 里有没有完整地出现这个路径片段：前后不能紧挨着别的名字字符。
#[cfg(test)]
fn mentions(text: &str, needle: &str) -> bool {
    mentions_in(text, needle, true, true)
}

/// `text` 可能只是一段：不是第一段时，紧贴开头的看不到前一个字；不是最后一段时，紧贴结尾的看不到后一个字。
/// 这些在前一段或后一段里会完整地出现，这里跳过。
fn mentions_in(text: &str, needle: &str, first: bool, last: bool) -> bool {
    const EDGE: usize = 16;
    let word = |c: char| c.is_alphanumeric() || c == '_' || c == '-';
    let mut from = 0;
    while let Some(i) = text[from..].find(needle) {
        let at = from + i;
        let before = text[..at].chars().next_back();
        let after = text[at + needle.len()..].chars().next();
        let whole = (first || at >= EDGE) && (last || at + needle.len() + EDGE <= text.len());
        // 后面要么是 /，要么是名字的结尾。
        if whole && !before.is_some_and(word) && !after.is_some_and(|c| word(c) || c == '.') {
            return true;
        }
        from = at + needle.chars().next().map(char::len_utf8).unwrap_or(1);
    }
    false
}

// ---------------------------------------------------------------------------
// 解释：这个路径为什么列、为什么不列

pub fn explain(opts: &VideoOptions, path: &Path) -> Result<Vec<String>, String> {
    let home = real_home(&opts.home)?;
    let now = now_secs(opts.now);
    let (roots, _) = resolve_roots(&home, &opts.roots);
    let cancel = AtomicBool::new(false);
    let mut out = Vec::new();
    let real = path.canonicalize().map_err(|e| format!("读不到 {}：{e}", path.display()))?;
    let Some(root) = root_of(&roots, &real) else {
        return Ok(vec!["不在扫描范围里".into()]);
    };
    let Some((project, kind)) = project_above(root, &real) else {
        return Ok(vec!["不在任何视频工程里".into()]);
    };
    out.push(format!("工程：{}（{kind}）", project.display()));
    let open = open_paths(&home);
    let links = pool().install(|| find_links(root, 0, &cancel));
    let env = Env { now, open: &open, links: &links, cancel: &cancel, root, look: opts.look.unwrap_or(look::thumbs), real_look: opts.look.is_none(), focus: None, tell: None };
    let pr = pool().install(|| scan_project(&project, kind, &env)).ok_or("工程读不了")?;

    let mut c = Ctx::default();
    for comp in real.strip_prefix(&project).unwrap_or(Path::new("")).components() {
        let n = comp.as_os_str().to_string_lossy();
        c = c.enter(&n);
        out.push(format!("  {:<28} {:?}", c.rel_path(), role(&n)));
    }
    let mut hit = false;
    for g in &pr.groups {
        for i in &g.items {
            let p = Path::new(&i.path);
            if g.id == "whole" && p != real {
                continue;
            }
            if p == real || real.starts_with(p) {
                hit = true;
                out.push(format!("列在 {}：{}  {}  {}", g.id, i.path, if i.selected { "[默认勾选]" } else { "[不勾]" }, i.reason));
                if let Some(e) = &i.episode {
                    out.push(format!("  属于：{e}"));
                }
                if let Some(f) = &i.meta.finished {
                    out.push(format!("  依据的成品：{f}"));
                }
                if let Some(s) = &i.meta.suggest {
                    let tail = |t: bool, s: &str| if t { s.to_string() } else { String::new() };
                    let d = i.meta.differs.as_deref().map(|d| format!("；和保留的不同：{d}")).unwrap_or_default();
                    out.push(format!("  建议：{s}{}{d}", tail(i.meta.newest, "；最新的一版")));
                }
                if !i.meta.holds.is_empty() {
                    out.push(format!("  不勾的原因：{}", i.meta.holds.join(" ")));
                }
            }
        }
    }
    if !hit {
        out.push("没有列出。".into());
        if c.protected {
            out.push("  路径上有保护目录，下面的一概不列".into());
        } else if real.join("bundle.js").is_file() && real.join("index.html").is_file() {
            let walk = |p: &Path, name: String| {
                let md = fs::symlink_metadata(p).ok()?;
                Some(pool().install(|| walk_dir(p, name, &md, 0, &cancel)))
            };
            let name = real.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            if let (Some(tree), Some(b)) = (walk(&project, String::new()), walk(&real, name)) {
                match bundle_ok(&project, &tree, &real, &b, &c.rel) {
                    Err(e) => out.push(format!("  是 Remotion 打包副本，但不敢说能重新生成：{e}")),
                    Ok(()) => out.push("  是打包副本，应该被列出来的".into()),
                }
            }
        } else if real.is_dir() {
            if !c.output {
                out.push("  不在输出文件夹（out、build、render…）里".into());
            }
            if let Ok(n) = list_names(&real) {
                if !n.dirs.is_empty() {
                    out.push("  里面还有子文件夹，只看最里面那一层".into());
                } else if let Err(e) = frame_info(n.files.iter().map(String::as_str)) {
                    out.push(format!("  不是逐帧画面：{e}"));
                }
            }
        } else {
            let name = real.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let (stem, _) = split_ext(&name);
            let (key, m) = main_name(stem, None);
            out.push(format!("  主名「{key}」 {m:?}"));
            if is_video(&name) && is_source_video(stem) {
                out.push("  名字像原片、录屏、下载的参考或花钱生成的片段".into());
            }
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn key(s: &str) -> String {
        main_name(s, None).0
    }

    #[test]
    fn version_suffixes() {
        for (a, b) in [
            ("海边灯塔-小样540p-v2", "海边灯塔-v36-2k"),
            ("tide-loop-v8", "tide-loop"),
            ("慢慢来_final", "慢慢来 (1)"),
            ("片子 终版", "片子-草稿3"),
            ("ep3-1104-pier-v2", "ep3-pier-1108b"),
            ("小岛日记v5-全片1080p", "小岛日记-全片-手机版720p"),
            ("day2-zh-small", "day2-zh"),
            ("旧-片名-60fps", "片名-4k30"),
        ] {
            assert_eq!(key(a), key(b), "{a} / {b}");
        }
        for (a, b) in [("day2-zh", "day3-zh"), ("旧物", "新物"), ("preview-1905", "preview-1960"), ("s02-full", "s03-full"), ("cafe", "café")] {
            assert_ne!(key(a), key(b), "{a} / {b}");
        }
        // 同一个名字的两种写法
        assert_eq!(key("cafe\u{301}-v1"), key("caf\u{e9}-v2"));
        assert_eq!(key("\u{1112}\u{1161}\u{11ab}-v1"), key("한-v2"));
        assert_eq!(key("v43-终版-2K"), "");
        assert_eq!(key("v43-终版-720-小于20MB"), "");
        // 镜头编号不是日期；和文件日期对得上的才是。
        assert_eq!(main_name("sc-0100-0200", Some((12, 20))).0, "sc-0100-0200");
        assert_eq!(main_name("ep3-1104-pier-v2", Some((11, 4))).0, "ep3-pier");
        assert!(main_name("nomusic-v43-小样5", None).1.raw);
        assert!(main_name("raw60b", None).1.raw);
        assert!(!main_name("rawhide", None).1.raw);
        assert!(main_name("定稿", None).1.last && !main_name("定稿", None).1.draft);
        assert_eq!(main_name("片-4k30", None).1.height, Some(2160));
        let ver = |s: &str| main_name(s, None).1.ver;
        assert_eq!((ver("x-v3"), ver("x-v3b"), ver("x-v1.2")), (Some(300), Some(302), Some(120)));
    }

    #[test]
    fn same_film_names() {
        assert!(related("潮水退了吗", "小岛来信-第-5-期-潮水退了吗"));
        assert!(related("dance-zh", "dance-zh"));
        for (a, b) in [("mb", "take-nomb"), ("温情版", "小岛来信"), ("cine", ""), ("day2-zh", "day3-zh")] {
            assert!(!related(a, b), "{a} / {b}");
        }
    }

    #[test]
    fn frame_series() {
        let ok = |p: &str, a: usize, n: usize, ext: &str| {
            let v: Vec<String> = (a..a + n).map(|i| format!("{p}{i:05}.{ext}")).collect();
            frame_info(v.iter().map(String::as_str))
        };
        assert!(ok("f_", 1, 60, "png").unwrap().frame_like);
        assert!(ok("", 0, 300, "jpg").unwrap().frame_like);
        assert!(!ok("wall_", 0, 81, "png").unwrap().frame_like);
        assert!(ok("f_", 1, 59, "png").is_err());
        assert!(ok("IMG_", 1, 100, "jpg").is_err());
        assert!(ok("手绘", 1, 100, "png").is_err());
        assert!(ok("f_", 1, 100, "heic").is_err());
        // 隔三张一张、作品号、混进别的文件
        let sparse: Vec<String> = (0..100).map(|i| format!("f{:05}.png", i * 3)).collect();
        assert!(frame_info(sparse.iter().map(String::as_str)).is_err());
        let ids: Vec<String> = (0..100).map(|i| format!("{}.jpg", 7_701_319_230_063_821_000u64 + i)).collect();
        assert!(frame_info(ids.iter().map(String::as_str)).is_err());
        let mut mixed: Vec<String> = (0..100).map(|i| format!("f{i:05}.png")).collect();
        mixed.push(".DS_Store".into());
        assert!(frame_info(mixed.iter().map(String::as_str)).is_ok());
        mixed.push("comp.py".into());
        assert!(frame_info(mixed.iter().map(String::as_str)).is_err());
    }

    #[test]
    fn roles() {
        for p in ["素材", "参考片", "public", "assets", "src", "Ref", "ref30", "ep3ref", "reference-frames", "bak-a1b2", "4-帧", "6-片段", ".git", ".film", "_keep", "旧素材", "存档"] {
            assert_eq!(role(p), Role::Protected, "{p}");
        }
        for p in ["out", "Output", "render_v2", "build", "tmp", ".cache"] {
            assert_eq!(role(p), Role::Output, "{p}");
        }
        for p in ["frames", "draft", "v36-harbor", "S09", "源码", "refresh", "prefab"] {
            assert_eq!(role(p), Role::Neutral, "{p}");
        }
        assert_eq!(role("成片"), Role::Delivery);
        assert_eq!(role("检查记录"), Role::Review);
        assert_eq!(role("旧版"), Role::Old);
    }

    #[test]
    fn episode_tokens() {
        assert_eq!(ep_token("v36-harbor").as_deref(), Some("v36"));
        assert_eq!(ep_token("v35b-letters").as_deref(), Some("v35b"));
        assert_eq!(ep_token("v35b").as_deref(), Some("v35b"));
        assert_eq!(ep_token("ep3").as_deref(), Some("ep3"));
        assert_eq!(ep_token("v2ray"), None);
        assert_eq!(ep_token("video"), None);
        assert_eq!(ep_token("export"), None);
    }

    #[test]
    fn mention_needs_whole_name() {
        assert!(mentions("import '../v29-tide/源码/pick.py'", "v29-tide"));
        assert!(mentions("cd v29-tide", "v29-tide"));
        assert!(!mentions("v29-tide-old/x", "v29-tide"));
        assert!(!mentions("av29-tide/x", "v29-tide"));
        assert!(mentions("v29-tide2 v29-tide/", "v29-tide"));
        // 分段读时，贴着段边的留给另一段看。
        let far = "x".repeat(20);
        assert!(!mentions_in("v29-tide/a", "v29-tide", false, true) && !mentions_in("a/v29-tide", "v29-tide", true, false));
        assert!(mentions_in(&format!("{far}/v29-tide/{far}"), "v29-tide", false, false));
        assert_eq!(spellings("海 A"), ["海 a", "\\u6d77 a", "%e6%b5%b7%20a"]);
        assert_eq!(spellings("tide-2"), ["tide-2"]);
    }

    #[test]
    fn keep_note_paths() {
        let note = |s: &str| KeepNote { file: "进度.md".into(), comps: s.split('/').map(fold).collect(), master: false, line: 0 };
        let rel: Vec<String> = ["v39-window", "out", "draft_voice03", "s09"].iter().map(|s| s.to_string()).collect();
        assert!(note_hits(&note("out/draft_voice03"), &rel));
        assert!(note_hits(&note("draft_voice03"), &rel));
        assert!(!note_hits(&note("out/draft"), &rel));
        assert!(!note_hits(&note("out"), &rel));
        assert!(note_hits(&note("out/draft_*"), &rel));
        // 母带只认写出来的那个文件，文件夹、通配符、别的文件都不算。
        let master = |s: &str| KeepNote { master: true, ..note(s) };
        let rel: Vec<String> = ["out", "v36", "raw-2k.mp4"].iter().map(|s| s.to_string()).collect();
        for yes in ["out/v36/raw-2k.mp4", "raw-2k.mp4", "users/me/projects/x/out/v36/raw-2k.mp4"] {
            assert!(note_hits(&master(yes), &rel), "{yes}");
        }
        for no in ["out/v36", "out/v36/*.mp4", "out/v35/raw-2k.mp4", "out/v36/raw-540.mp4", "raw-2k"] {
            assert!(!note_hits(&master(no), &rel), "{no}");
        }
    }

    #[test]
    fn folding_without_core_foundation_agrees() {
        // 走快路的字符，结果必须和老老实实转一遍一样。
        for r in [0u32..0x250, 0x2010..0x2028, 0x3000..0xa000, 0xac00..0xd7a4, 0xff00..0xff66] {
            for c in r.filter_map(char::from_u32).filter(|c| is_plain(*c)) {
                let one = c.to_string();
                let slow = format!("{one}\u{100}"); // 带上一个不走快路的字，逼它转
                assert_eq!(fold(&slow).strip_suffix('\u{101}'), Some(fold(&one).as_str()), "{c:?}");
            }
        }
    }

    #[test]
    fn frame_sequences_in_order() {
        let mut v = ["S10", "S2", "S01", "a", "S1b"];
        v.sort_by_key(|n| natural(n));
        assert_eq!(v, ["a", "S01", "S2", "S10", "S1b"]);
        let t = |n: u8| Some(vec![n; 12]);
        assert_eq!(unlike_spots(&[t(9), t(9), t(9), t(9)], &[t(9), t(9), t(20), t(99)]), Some(1));
        assert_eq!(unlike_spots(&[t(9), t(9), None, None, None, None], &[(); 6].map(|()| t(9))), None);
        assert_eq!(unlike_spots(&[None, None, None], &[None, None, None]), None);
    }

    #[test]
    fn fd_struct_sizes() {
        // proc_info.h：proc_fileinfo 24 字节，vnode_info_path 1176 字节。
        assert_eq!(std::mem::size_of::<libc::vnode_info_path>(), 1176);
        assert_eq!(std::mem::size_of::<libc::proc_vnodepathinfo>(), 2352);
    }
}

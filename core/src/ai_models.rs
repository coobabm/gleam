//! 本地 AI 模型：Hugging Face、LM Studio、PyTorch、llama.cpp 等的下载，以及只读展示的 Ollama。
//!
//! 有几种工具把模型放在 `~/Library/Caches` 里（llama.cpp 一直如此；设了 `XDG_CACHE_HOME`、`HF_HOME`，
//! 或者用 platformdirs 的也会），和真正的缓存混在一起。它们在这里列，不算应用缓存，见 [`crate::rules::MODEL_DIRS`]。
//!
//! Hugging Face 缓存（`~/.cache/huggingface/hub`）的布局：
//!
//! ```text
//! hub/models--<作者>--<模型>/snapshots/<版本>/<文件>  → 符号链接，指到同一模型的 blobs
//! hub/models--<作者>--<模型>/blobs/<etag>             → 真正的文件，或者符号链接，指到 hub/blobs
//! hub/blobs/<前两位>/<sha256>                         → 几个模型共用的内容
//! ```
//!
//! 所以只看模型自己的文件夹会漏掉它放在 `hub/blobs` 里的大头，删掉它也不会腾出那部分。
//! 这里先把所有模型文件夹里的符号链接都读一遍，弄清楚“谁在用谁”，再决定：
//!
//! - 某份共享内容只有一个模型在用：算进这个模型的大小，删它的时候一起删；
//! - 几个模型都在用：记在 `shared_bytes` 里，删其中一个时留着，轮到最后一个才删；
//! - 别的模型直接链接到这个模型的文件夹里：这个模型只能看不能删，否则那个模型会坏；
//! - 有文件夹读不到、弄不清楚：整个目录都只能看不能删。
//!
//! 默认都不勾，删除时上面的核对会用当时的磁盘状态重新做一遍。

use crate::open_files::{process_name, OpenFiles};
use crate::reclaim::{freed_alone, measure_all, Sizes, Together};
use crate::rules::{Filter, Rule};
use crate::scan::{Item, Progress};
use crate::seen::{token_at, Detail};
use crate::util::unix_secs;
use rayon::prelude::*;
use serde::Deserialize;
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

pub const CATEGORY: &str = "ai_models";
pub const HF: &str = "huggingface";
pub const LM_STUDIO: &str = "lmstudio";
pub const TORCH: &str = "torch";
pub const LLAMA_CPP: &str = "llamacpp";
pub const WHISPER: &str = "whisper";
pub const DATALAB: &str = "datalab";
pub const OLLAMA: &str = "ollama";

const REDOWNLOAD: &str = "删了要用时得重新下载";
const LINKED: &str = "内容在 Hugging Face 的缓存里，这里只是链接，删了腾不出那部分空间";
/// `hub` 下面放共享内容的目录。
const SHARED_DIR: &str = "blobs";
/// 共享内容的锁：下载程序往 `hub/blobs` 里放东西、建链接时拿着它。
const SHARED_LOCK: &str = ".locks/.huggingface-shared-blobs.lock";

/// Hugging Face 仓库文件夹的名字：`models--作者--名字` 还原成 `作者/名字`。
/// 早期的官方模型没有作者（`models--gpt2`）。认不出来返回 None。
pub fn hf_repo_name(dir: &str) -> Option<String> {
    let rest = ["models--", "datasets--", "spaces--"].iter().find_map(|p| dir.strip_prefix(p))?;
    let parts: Vec<&str> = rest.split("--").collect();
    let ok = |p: &&str| !p.is_empty() && *p != "." && *p != ".." && !p.contains('/');
    (parts.len() <= 2 && parts.iter().all(ok)).then(|| parts.join("/"))
}

/// PyTorch、Whisper、llama.cpp 下载的权重文件，一个文件就是一个模型。
pub fn is_checkpoint(name: &str) -> bool {
    const EXTS: &[&str] = &["pth", "pt", "ckpt", "th", "bin", "safetensors", "gguf", "onnx", "npz", "zip", "tar", "gz"];
    !name.starts_with('.')
        && Path::new(name)
            .extension()
            .and_then(OsStr::to_str)
            .is_some_and(|e| EXTS.iter().any(|x| x.eq_ignore_ascii_case(e)))
}

/// 小于这么大的不当成模型：真正的权重至少几 MB，缓存里零碎的 `.pt`、`.onnx` 小文件不算。
const MODEL_FILE_MIN: u64 = 1 << 20;

/// 一眼认得出是模型权重的文件（按名字和大小）。应用缓存里有它的那一项默认不勾。
///
/// 每个被扫到的文件都要问一次，所以先比大小：缓存里绝大多数文件都不到 1 MB。
pub(crate) fn is_model_file(name: &[u8], alloc: u64) -> bool {
    if alloc < MODEL_FILE_MIN {
        return false;
    }
    let base = name.rsplit(|&b| b == b'/').next().unwrap_or(name);
    let Some(dot) = base.iter().rposition(|&b| b == b'.') else { return false };
    let (stem, ext) = (&base[..dot], &base[dot + 1..]);
    const EXTS: &[&str] = &["gguf", "ggml", "safetensors", "ckpt", "pth", "pt", "onnx", "nemo"];
    // `.bin` 什么都有，只认几种固定的叫法。
    const BIN: &[&str] = &["ggml-", "pytorch_model", "model", "consolidated"];
    EXTS.iter().any(|e| ext.eq_ignore_ascii_case(e.as_bytes()))
        || ext.eq_ignore_ascii_case(b"bin") && BIN.iter().any(|p| stem.starts_with(p.as_bytes()))
}

/// Hugging Face 缓存的仓库文件夹（`models--作者--名字`）。同上，见到它的那一项默认不勾。
pub(crate) fn is_model_dir(name: &[u8]) -> bool {
    let base = name.rsplit(|&b| b == b'/').next().unwrap_or(name);
    base.windows(3).any(|w| w == b"s--") && std::str::from_utf8(base).is_ok_and(|n| hf_repo_name(n).is_some())
}

/// 可以删的根目录。Ollama 不在里面：它的内容按清单共用，只能让 `ollama rm` 去删。
pub fn rules(home: &Path) -> Vec<Rule> {
    let rule = |group, root, filter| Rule { category: CATEGORY, group, root, filter, default_selected: false };
    let caches = home.join("Library/Caches");
    vec![
        rule(HF, home.join(".cache/huggingface/hub"), Filter::HfRepos),
        rule(LM_STUDIO, home.join(".lmstudio/models"), Filter::ModelFolders),
        rule(TORCH, home.join(".cache/torch/hub/checkpoints"), Filter::Checkpoints),
        // 下面几个目录的名字都要写进 rules::MODEL_DIRS，不然会和“应用缓存”重复。
        rule(HF, caches.join("huggingface/hub"), Filter::HfRepos),
        rule(TORCH, caches.join("torch/hub/checkpoints"), Filter::Checkpoints),
        rule(LLAMA_CPP, caches.join("llama.cpp"), Filter::Checkpoints),
        rule(WHISPER, caches.join("whisper"), Filter::Checkpoints),
        // datalab/models/<用途>/<日期>
        rule(DATALAB, caches.join("datalab/models"), Filter::ModelFolders),
    ]
}

fn ollama_root(home: &Path) -> PathBuf {
    home.join(".ollama/models")
}

/// 一个模型。
#[derive(Debug, Clone)]
struct Model {
    /// 规则给出的路径（没有解析过符号链接），返回给界面、删除时再传回来的就是它。
    path: PathBuf,
    real: PathBuf,
    label: String,
    group: &'static str,
}

/// 真实目录（不是符号链接）解析之后的路径。不存在返回 `Ok(None)`。
fn real_dir(path: &Path) -> Result<Option<PathBuf>, ErrorKind> {
    match fs::symlink_metadata(path) {
        Ok(md) if md.file_type().is_dir() => path.canonicalize().map(Some).map_err(|e| e.kind()),
        Ok(_) => Ok(None),
        Err(e) if matches!(e.raw_os_error(), Some(libc::ENOENT | libc::ENOTDIR)) => Ok(None),
        Err(e) => Err(e.kind()),
    }
}

// ---------------------------------------------------------------------------
// 谁在用谁

/// 所有模型目录里的符号链接连成的关系。
#[derive(Debug, Default)]
struct Graph {
    models: Vec<Model>,
    /// 解析过的 `hub/blobs`，每个 Hugging Face 缓存一个。
    shared_roots: Vec<PathBuf>,
    /// 共享内容（真实路径）→ 在用它的那些（模型的真实路径，或者不认识的来源）。
    shared: BTreeMap<PathBuf, BTreeSet<PathBuf>>,
    /// 有的链接指着 `hub/blobs` 里的一整个文件夹、它自己或者它的上层：(那个文件夹, 谁)。
    /// 说不清用了里面哪几个，都算用到了。
    shared_dirs: Vec<(PathBuf, PathBuf)>,
    /// 模型（真实路径）→ 链接到它里面的那些来源的名字。
    needed_by: BTreeMap<PathBuf, BTreeSet<String>>,
    /// 读不到的地方。有的话就没法断定共用关系。
    unreadable: Option<PathBuf>,
    denied: bool,
}

/// 一处会引用别人的地方：一个模型，或者根目录下别的什么东西。
struct Source {
    real: PathBuf,
    label: String,
}

/// 收集 `top` 下面的全部符号链接（不跟随），返回 (链接所在目录, 指向)。
/// 有地方读不到、或者 `stop` 要求停下时记进 `bad`，调用方就不会把关系当成完整的。
fn links_under(top: &Path, stop: &(dyn Fn() -> bool + Sync), bad: &mut Option<PathBuf>) -> Vec<(PathBuf, PathBuf)> {
    let mut out = Vec::new();
    let mut read_link = |p: &Path, bad: &mut Option<PathBuf>| match fs::read_link(p) {
        Ok(t) => out.push((p.parent().unwrap_or(Path::new("/")).to_path_buf(), t)),
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(_) => *bad = Some(p.to_path_buf()),
    };
    match fs::symlink_metadata(top) {
        Ok(md) if md.file_type().is_symlink() => read_link(top, bad),
        Ok(md) if md.file_type().is_dir() => {
            let mut stack = vec![top.to_path_buf()];
            while let Some(dir) = stack.pop() {
                if stop() {
                    *bad = Some(dir);
                    break;
                }
                let entries = match fs::read_dir(&dir) {
                    Ok(rd) => rd,
                    Err(e) if e.kind() == ErrorKind::NotFound => continue,
                    Err(_) => {
                        *bad = Some(dir);
                        continue;
                    }
                };
                for e in entries {
                    match e.and_then(|e| Ok((e.path(), e.file_type()?))) {
                        Ok((p, t)) if t.is_symlink() => read_link(&p, bad),
                        Ok((p, t)) if t.is_dir() => stack.push(p),
                        Ok(_) => {}
                        Err(_) => *bad = Some(dir.clone()),
                    }
                }
            }
        }
        Ok(_) => {}
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(_) => *bad = Some(top.to_path_buf()),
    }
    out
}

/// 相对链接是不是明显还在 `top` 里面（模型的 snapshots 几乎全是这样的）。只看字面，不碰磁盘。
///
/// `dir` 是真实路径，所以开头的 `..` 按字面往上走就是对的；后面再出现 `..` 就不猜了。
/// 路上要是经过 `top` 里别的链接也没关系：那个链接自己也会被收集到。
fn stays_inside(top: &Path, dir: &Path, link: &Path) -> bool {
    let mut at = dir.to_path_buf();
    let mut climbing = true;
    for c in link.components() {
        match c {
            Component::ParentDir if climbing => {
                at.pop();
            }
            Component::Normal(n) => {
                climbing = false;
                at.push(n);
            }
            Component::CurDir => {}
            _ => return false,
        }
    }
    at.starts_with(top) && at != top
}

/// 链接指向的位置：中间的目录都解析掉，最后一层保持原样（它自己可能也是链接，那是另一层关系）。
/// 指向的东西已经不在了返回 `Ok(None)`。
fn target_of(dir: &Path, link: &Path) -> Result<Option<PathBuf>, ()> {
    let joined = dir.join(link);
    let last_is_link = fs::symlink_metadata(&joined).is_ok_and(|m| m.file_type().is_symlink());
    let resolved = match (joined.parent(), joined.file_name()) {
        (Some(parent), Some(name)) if last_is_link => parent.canonicalize().map(|p| p.join(name)),
        // 整个解析：这样拿到的是磁盘上的原样写法，大小写不同的两个链接也会认成同一个文件。
        _ => joined.canonicalize(),
    };
    match resolved {
        Ok(p) => match fs::symlink_metadata(&p) {
            Ok(_) => Ok(Some(p)),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            Err(_) => Err(()),
        },
        Err(e) if matches!(e.raw_os_error(), Some(libc::ENOENT | libc::ENOTDIR)) => Ok(None),
        Err(_) => Err(()),
    }
}

/// 认得出布局的共享内容：`blobs/<名字>` 或 `blobs/<子目录>/<名字>`，名字是 40 位以上的十六进制，
/// 是普通文件。认不出来的不会跟着模型一起删。
fn is_shared_blob(shared_root: &Path, path: &Path) -> bool {
    let Ok(rest) = path.strip_prefix(shared_root) else { return false };
    let parts: Vec<_> = rest.components().collect();
    let hex = |n: usize, s: &OsStr| {
        s.to_str().is_some_and(|s| s.len() >= n && s.bytes().all(|b| b.is_ascii_hexdigit()))
    };
    let shape = match parts[..] {
        [Component::Normal(name)] => hex(40, name),
        [Component::Normal(sub), Component::Normal(name)] => hex(1, sub) && hex(40, name),
        _ => false,
    };
    shape && fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_file())
}

/// 放在别处的模型文件夹最多看这么多个子文件夹。再多就当没看完，不敢删。
const MAX_OUTSIDE_DIRS: usize = 20_000;

/// 从 `s` 出发能连到哪些地方，以及有没有看不到的。
///
/// `s` 可能只是一个链接，真正的模型放在别处（外接硬盘、别的文件夹），那里面的链接也是它的。
/// 所以连到 `known`（几个模型根目录，里面的东西各自都是来源）以外时，要跟过去接着看。
fn reach(s: &Source, known: &[PathBuf], stop: &(dyn Fn() -> bool + Sync)) -> (Vec<PathBuf>, Option<PathBuf>) {
    let mut bad = None;
    let mut targets = Vec::new();
    let mut seen = BTreeSet::from([s.real.clone()]);
    let mut queue = vec![s.real.clone()];
    let outside = AtomicUsize::new(0);
    while let Some(top) = queue.pop() {
        let away = top != s.real;
        let halt = || stop() || away && outside.fetch_add(1, Ordering::Relaxed) >= MAX_OUTSIDE_DIRS;
        for (dir, link) in links_under(&top, &halt, &mut bad) {
            if stays_inside(&top, &dir, &link) {
                continue;
            }
            let t = match target_of(&dir, &link) {
                Ok(Some(t)) => t,
                Ok(None) => {
                    // 外接硬盘没插上：那边用了什么现在看不到，不是没有。
                    if on_missing_volume(&dir.join(&link)) {
                        bad = Some(dir.join(link));
                    }
                    continue;
                }
                Err(()) => {
                    bad = Some(dir.join(link));
                    continue;
                }
            };
            if t.starts_with(&s.real) {
                continue;
            }
            // 链接指着的又是一个链接时，不管在哪里都再跟一步。
            let away = !known.iter().any(|k| t.starts_with(k) || k.starts_with(&t));
            if (away || t.is_symlink()) && seen.insert(t.clone()) {
                queue.push(t.clone());
            }
            targets.push(t);
        }
    }
    (targets, bad)
}

/// `/Volumes/<名字>/…`，而那个卷现在不在。
fn on_missing_volume(path: &Path) -> bool {
    let mut parts = path.components();
    let on_volume = parts.next() == Some(Component::RootDir) && parts.next() == Some(Component::Normal(OsStr::new("Volumes")));
    match parts.next() {
        Some(Component::Normal(name)) if on_volume => fs::symlink_metadata(Path::new("/Volumes").join(name)).is_err(),
        _ => false,
    }
}

/// `path` 自己是符号链接时，它所在的真实位置。
fn link_itself(path: &Path) -> Option<PathBuf> {
    fs::symlink_metadata(path).ok().filter(|m| m.file_type().is_symlink())?;
    Some(path.parent()?.canonicalize().ok()?.join(path.file_name()?))
}

impl Graph {
    fn build(home: &Path, stop: &(dyn Fn() -> bool + Sync)) -> Graph {
        let mut g = Graph::default();
        let mut sources: Vec<Source> = Vec::new();
        let mut known: Vec<PathBuf> = Vec::new();
        for rule in rules(home) {
            let root = match real_dir(&rule.root) {
                Ok(Some(r)) => r,
                Ok(None) => {
                    // 整个根目录搬到了别处：不列里面的模型，但它们用到的东西要算。
                    sources.extend(link_itself(&rule.root).map(|real| Source { real, label: rule.group.into() }));
                    continue;
                }
                Err(e) => {
                    g.denied |= e == ErrorKind::PermissionDenied;
                    g.unreadable = Some(rule.root.clone());
                    continue;
                }
            };
            if rule.group == HF {
                g.shared_roots.extend(real_dir(&rule.root.join(SHARED_DIR)).ok().flatten());
            }
            g.list(&rule, &root, &mut sources);
            known.push(root);
        }
        // Ollama 的目录也可能有链接指到别的模型里，只当来源看，自己不参与删除。
        let ollama = ollama_root(home);
        match real_dir(&ollama) {
            Ok(Some(real)) => {
                known.push(real.clone());
                sources.push(Source { real, label: "Ollama".into() });
            }
            Ok(None) => sources.extend(link_itself(&ollama).map(|real| Source { real, label: "Ollama".into() })),
            Err(_) => g.unreadable = Some(ollama),
        }

        let read: Vec<_> = sources.par_iter().map(|s| reach(s, &known, stop)).collect();

        for (s, (targets, bad)) in sources.iter().zip(read) {
            if bad.is_some() {
                g.unreadable = bad;
            }
            'targets: for t in targets {
                for r in &g.shared_roots {
                    let below = t.starts_with(r) && t != *r;
                    if below && !t.is_dir() {
                        g.shared.entry(t).or_default().insert(s.real.clone());
                        continue 'targets;
                    }
                    if below || r.starts_with(&t) {
                        g.shared_dirs.push((t.clone(), s.real.clone()));
                    }
                }
                // 指到别的模型里面，或者指到包着别的模型的目录。
                for m in &g.models {
                    if m.real != s.real && (t.starts_with(&m.real) || m.real.starts_with(&t)) {
                        g.needed_by.entry(m.real.clone()).or_default().insert(s.label.clone());
                    }
                }
            }
        }
        g
    }

    /// 列出一个根目录里的模型；不是模型的东西也记成来源，免得漏掉它们的引用。
    fn list(&mut self, rule: &Rule, root: &Path, sources: &mut Vec<Source>) {
        let mut read = |dir: &Path| -> Vec<(String, PathBuf, fs::FileType)> {
            let rd = match fs::read_dir(dir) {
                Ok(rd) => rd,
                Err(e) => {
                    self.denied |= e.kind() == ErrorKind::PermissionDenied;
                    self.unreadable = Some(dir.to_path_buf());
                    return Vec::new();
                }
            };
            let mut v = Vec::new();
            for e in rd {
                match e.and_then(|e| Ok((e.file_name(), e.path(), e.file_type()?))) {
                    // 名字不是 UTF-8 的不会是模型，但仍然当来源看。
                    Ok((n, p, t)) => v.push((n.to_string_lossy().into_owned(), p, t)),
                    Err(_) => self.unreadable = Some(dir.to_path_buf()),
                }
            }
            v
        };
        let mut models = Vec::new();
        let mut add = |rel: &Path, real: PathBuf, label: String, is_model: bool| {
            if is_model {
                models.push(Model { path: rule.root.join(rel), real: real.clone(), label: label.clone(), group: rule.group });
            }
            sources.push(Source { real, label });
        };
        for (name, real, kind) in read(root) {
            match rule.filter {
                Filter::HfRepos => {
                    if name == ".locks" {
                        continue;
                    }
                    let label = hf_repo_name(&name);
                    let is_model = kind.is_dir() && label.is_some();
                    add(Path::new(&name), real, label.unwrap_or_else(|| format!("hub/{name}")), is_model);
                }
                Filter::ModelFolders if kind.is_dir() && rule.filter.permits(&name) => {
                    for (model, real, kind) in read(&real) {
                        let is_model = kind.is_dir() && !model.starts_with('.');
                        add(&Path::new(&name).join(&model), real, format!("{name}/{model}"), is_model);
                    }
                }
                Filter::Checkpoints => {
                    let is_model = kind.is_file() && rule.filter.permits(&name);
                    add(Path::new(&name), real, name.clone(), is_model);
                }
                _ => add(Path::new(&name), real, name.clone(), false),
            }
        }
        self.models.append(&mut models);
    }

    /// 只能看不能删的原因。
    fn blocked(&self, real: &Path) -> Option<String> {
        if let Some(bad) = &self.unreadable {
            return Some(format!("有文件夹读不到（{}），没法确认有没有和别的模型共用，先不删", bad.display()));
        }
        let users = self.needed_by.get(real)?;
        let names: Vec<&str> = users.iter().take(3).map(String::as_str).collect();
        let more = if users.len() > names.len() { "等" } else { "" };
        Some(format!("{}{more}还在用它里面的文件，删了那边会坏", names.join("、")))
    }

    /// 这个模型用到的共享内容，分成“只有它在用”（可以跟着一起删）和其余的。
    ///
    /// 只有 Hugging Face 自己的模型才会带着共享内容一起删。别的软件的模型链接过来时，
    /// 内容仍归 Hugging Face 的缓存管，删模型只去掉链接。
    fn shared_of(&self, real: &Path, group: &str) -> (Vec<&Path>, Vec<&Path>) {
        let (mut own, mut others) = (Vec::new(), Vec::new());
        for (blob, users) in self.shared.iter().filter(|(_, users)| users.contains(real)) {
            let only_mine = group == HF && users.len() == 1 && self.freed_with(blob, users);
            if only_mine { &mut own } else { &mut others }.push(blob.as_path());
        }
        (own, others)
    }

    /// 在用它的模型全删掉之后，这份共享内容会不会跟着删：说得清只有 `users` 在用，而且它们和它在同一个缓存里。
    fn freed_with(&self, blob: &Path, users: &BTreeSet<PathBuf>) -> bool {
        let Some(root) = self.shared_roots.iter().find(|r| blob.starts_with(r)) else { return false };
        let hub = root.parent().unwrap_or(root);
        self.unreadable.is_none()
            && users.iter().all(|u| u.starts_with(hub))
            && !self.shared_dirs.iter().any(|(d, by)| !users.contains(by) && blob.starts_with(d))
            && is_shared_blob(root, blob)
    }

    /// 几个模型共用、它们全删掉时才会跟着删的内容。
    fn ties(&self) -> impl Iterator<Item = Together> + '_ {
        self.shared.iter().filter(|(blob, users)| users.len() > 1 && self.freed_with(blob, users)).filter_map(|(blob, users)| {
            let paths = users
                .iter()
                .map(|u| {
                    let m = self.models.iter().find(|m| m.real == *u && m.group == HF)?;
                    Some(m.path.to_string_lossy().into_owned())
                })
                .collect::<Option<_>>()?;
            let bytes = crate::util::allocated_bytes(&fs::symlink_metadata(blob).ok()?);
            Some(Together { paths, reclaimable: freed_alone(blob, bytes), bytes })
        })
    }
}

// ---------------------------------------------------------------------------
// 扫描

/// 查“有没有进程正在用”时要看的目录（真实路径）。
pub(crate) fn watched_roots(home: &Path) -> Vec<PathBuf> {
    rules(home).iter().filter_map(|r| real_dir(&r.root).ok().flatten()).collect()
}

/// [`scan`] 的结果。
pub(crate) struct Found {
    pub items: Vec<Item>,
    /// 几个模型共用的内容，它们全删掉时才腾得出来。
    pub together: Vec<Together>,
    /// 有根目录因为权限读不了。
    pub denied: bool,
}

/// 列出全部模型。
pub(crate) fn scan(home: &Path, p: &Progress, open: &OpenFiles) -> Found {
    let g = Graph::build(home, &|| p.cancelled());
    let mut items: Vec<Item> = g.models.par_iter().filter_map(|m| g.item(m, p, open)).collect();
    items.append(&mut ollama_items(home, p));
    Found { items, together: g.ties().collect(), denied: g.denied }
}

impl Graph {
    fn item(&self, m: &Model, p: &Progress, open: &OpenFiles) -> Option<Item> {
        let md = fs::symlink_metadata(&m.real).ok()?;
        let seen = token_at(&m.real, &md, Detail::Content);
        let (own, others) = self.shared_of(&m.real, m.group);
        let mut paths = vec![m.real.as_path()];
        paths.extend(&own);
        let path = m.path.to_string_lossy().into_owned();
        let sizes = measure_all(&path, &paths, md.dev(), p);
        let shared_bytes = allocated(&others);
        if sizes.bytes == 0 && shared_bytes == 0 {
            return None;
        }
        let blocked = self.blocked(&m.real);
        let user = paths.iter().find_map(|p| open.user_of(p));
        let good = if m.group != HF && shared_bytes > 0 { LINKED } else { REDOWNLOAD };
        Some(Item {
            name: m.label.clone(),
            view_only: blocked.is_some(),
            note: user.map(|_| "in_use".to_string()),
            reason: Some(blocked.or_else(|| user.map(in_use)).unwrap_or_else(|| good.into())),
            shared_bytes,
            modified: last_change(&m.real),
            seen,
            ..item(path, m.group, sizes)
        })
    }
}

fn item(path: String, group: &str, s: Sizes) -> Item {
    Item {
        path,
        group: group.to_string(),
        bytes: s.bytes,
        files: s.files,
        reclaimable: s.reclaimable,
        ..Default::default()
    }
}

fn in_use(pid: libc::pid_t) -> String {
    format!("“{}”正在使用，先退出它再删", process_name(pid))
}

fn allocated(paths: &[&Path]) -> u64 {
    paths.iter().filter_map(|p| fs::symlink_metadata(p).ok()).map(|m| crate::util::allocated_bytes(&m)).sum()
}

/// 最近一次变动。往文件夹里加东西只改那一层的时间，所以把里面第一层的几个目录也看一下。
fn last_change(real: &Path) -> Option<i64> {
    ["", "blobs", "snapshots", "refs"]
        .iter()
        .filter_map(|sub| fs::symlink_metadata(real.join(sub)).ok()?.modified().ok())
        .max()
        .map(unix_secs)
}

// ---------------------------------------------------------------------------
// Ollama（只读）

#[derive(Deserialize)]
struct Manifest {
    #[serde(default)]
    config: Option<Layer>,
    #[serde(default)]
    layers: Vec<Layer>,
}

#[derive(Deserialize)]
struct Layer {
    digest: String,
}

/// `sha256:<十六进制>` → `sha256-<十六进制>`（文件名）。格式不对的不要，免得拼出别处的路径。
fn blob_file(digest: &str) -> Option<String> {
    let (algo, hash) = digest.split_once(':')?;
    let ok = algo.bytes().all(|b| b.is_ascii_alphanumeric()) && hash.len() >= 32 && hash.bytes().all(|b| b.is_ascii_hexdigit());
    ok.then(|| format!("{algo}-{hash}"))
}

/// `registry.ollama.ai/library/llama3/8b` → `llama3:8b`，也就是 `ollama rm` 认的名字。
fn ollama_name(rel: &Path) -> Option<String> {
    let parts: Vec<&str> = rel.iter().map(|c| c.to_str()).collect::<Option<_>>()?;
    let (tag, repo) = parts.split_last()?;
    let repo = match repo {
        ["registry.ollama.ai", "library", rest @ ..] | ["registry.ollama.ai", rest @ ..] => rest,
        other => other,
    };
    (!repo.is_empty()).then(|| format!("{}:{tag}", repo.join("/")))
}

fn ollama_items(home: &Path, p: &Progress) -> Vec<Item> {
    let root = ollama_root(home);
    let Ok(Some(real)) = real_dir(&root) else { return Vec::new() };
    let Ok(dev) = fs::symlink_metadata(&real).map(|m| m.dev()) else { return Vec::new() };
    let manifests = real.join("manifests");

    let mut models: Vec<(PathBuf, String, BTreeSet<PathBuf>)> = Vec::new();
    let mut stack = vec![manifests.clone()];
    while let Some(dir) = stack.pop() {
        for e in fs::read_dir(&dir).into_iter().flatten().flatten() {
            let Ok(t) = e.file_type() else { continue };
            let path = e.path();
            if t.is_dir() {
                stack.push(path);
            } else if t.is_file() && e.metadata().is_ok_and(|m| m.len() < 1 << 20) {
                let name = path.strip_prefix(&manifests).ok().and_then(ollama_name);
                let parsed = fs::read(&path).ok().and_then(|b| serde_json::from_slice::<Manifest>(&b).ok());
                if let (Some(name), Some(m)) = (name, parsed) {
                    let layers = m.config.iter().chain(&m.layers);
                    let blobs = layers.filter_map(|l| blob_file(&l.digest)).map(|f| real.join("blobs").join(f)).collect();
                    models.push((path, name, blobs));
                }
            }
        }
    }

    if models.is_empty() {
        let sizes = measure_all(&root.to_string_lossy(), &[&real], dev, p);
        if sizes.bytes == 0 {
            return Vec::new();
        }
        return vec![Item {
            name: "Ollama".into(),
            view_only: true,
            reason: Some("由 Ollama 管理，用 ollama rm <模型名> 删除".into()),
            modified: last_change(&real),
            ..item(root.to_string_lossy().into_owned(), OLLAMA, sizes)
        }];
    }

    let mut users: BTreeMap<&Path, usize> = BTreeMap::new();
    for blob in models.iter().flat_map(|(_, _, blobs)| blobs) {
        *users.entry(blob).or_default() += 1;
    }
    models
        .iter()
        .map(|(path, name, blobs)| {
            let (own, others): (Vec<&Path>, Vec<&Path>) = blobs.iter().map(PathBuf::as_path).partition(|b| users[b] == 1);
            let path_text = path.to_string_lossy().into_owned();
            let sizes = measure_all(&path_text, &own, dev, p);
            Item {
                name: name.clone(),
                view_only: true,
                reason: Some(format!("由 Ollama 管理，用 ollama rm {name} 删除")),
                shared_bytes: allocated(&others),
                modified: last_change(path),
                ..item(path_text, OLLAMA, sizes)
            }
        })
        .collect()
}

// ---------------------------------------------------------------------------
// 删除前的核对

/// 核对通过之后，除了模型自己还要一起删的共享内容。锁拿着直到删完。
#[derive(Debug, Default)]
pub(crate) struct Removal {
    /// `hub/blobs` 里只有这个模型在用的文件，真实路径。
    pub shared: Vec<PathBuf>,
    pub lock: Option<fs::File>,
}

/// 用现在的磁盘状态重新核对一个模型能不能删。`real` 是解析过的真实路径。
pub(crate) fn check_removal(home: &Path, rule: &Rule, real: &Path) -> Result<Removal, String> {
    // 先拿锁再看关系，这样看完到删完之间不会有新的模型开始用同一份共享内容。
    let (lock, busy) = if rule.group == HF { lock_shared(&rule.root) } else { (None, false) };
    let g = Graph::build(home, &|| false);
    if !g.models.iter().any(|m| m.real == real && m.group == rule.group) {
        return Err("不是认得出来的模型".into());
    }
    if let Some(why) = g.blocked(real) {
        return Err(why);
    }
    let (own, _) = g.shared_of(real, rule.group);
    if busy && !own.is_empty() {
        return Err("Hugging Face 正在下载或整理共享内容，稍后再试".into());
    }
    let open = OpenFiles::snapshot(&watched_roots(home));
    if let Some(pid) = std::iter::once(real).chain(own.iter().copied()).find_map(|p| open.user_of(p)) {
        return Err(in_use(pid));
    }
    Ok(Removal { shared: own.into_iter().map(Path::to_path_buf).collect(), lock })
}

/// 试着拿共享内容的锁（只读打开，不改它，也不新建）。返回 (锁, 是不是正被别人拿着)。
fn lock_shared(hub: &Path) -> (Option<fs::File>, bool) {
    use std::os::fd::AsRawFd;
    let Ok(f) = fs::File::open(hub.join(SHARED_LOCK)) else { return (None, false) };
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return (Some(f), false);
    }
    let busy = std::io::Error::last_os_error().kind() == ErrorKind::WouldBlock;
    (None, busy)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repo_names() {
        assert_eq!(hf_repo_name("models--Qwen--Qwen3.5-27B").as_deref(), Some("Qwen/Qwen3.5-27B"));
        assert_eq!(hf_repo_name("models--gpt2").as_deref(), Some("gpt2"));
        assert_eq!(hf_repo_name("datasets--google--fleurs").as_deref(), Some("google/fleurs"));
        for bad in ["blobs", ".locks", "models--", "models--a--", "models--a--b--c", "models--a--..", "version.txt", "models-a"] {
            assert_eq!(hf_repo_name(bad), None, "{bad}");
        }
    }

    #[test]
    fn relative_links_inside_the_model() {
        let top = Path::new("/hub/models--a--b");
        let inside = |dir: &str, link: &str| stays_inside(top, &top.join(dir), Path::new(link));
        assert!(inside("snapshots/r", "../../blobs/x"));
        assert!(inside("snapshots/r/sub", "../../../blobs/x"));
        assert!(!inside("snapshots/r", "../../../blobs/x"));
        assert!(!inside("blobs", "../../blobs/1d/x"));
        assert!(!inside("snapshots/r", "../../blobs/../../models--c--d/x"));
        assert!(!inside("snapshots/r", "../.."));
        assert!(!inside("snapshots/r", "/hub/models--a--b/blobs/x"));
        assert!(!inside("snapshots/r", "../../../models--a--bc/x"));
    }

    #[test]
    fn ollama_names_and_digests() {
        let n = |p: &str| ollama_name(Path::new(p));
        assert_eq!(n("registry.ollama.ai/library/llama3/8b").as_deref(), Some("llama3:8b"));
        assert_eq!(n("registry.ollama.ai/someone/thing/latest").as_deref(), Some("someone/thing:latest"));
        assert_eq!(n("hf.co/a/b/Q4").as_deref(), Some("hf.co/a/b:Q4"));
        assert_eq!(n("stray"), None);
        let h = "a".repeat(64);
        assert_eq!(blob_file(&format!("sha256:{h}")), Some(format!("sha256-{h}")));
        for bad in ["sha256:../../../etc/passwd", "sha256", "../x:aaaa", "sha256:"] {
            assert_eq!(blob_file(bad), None, "{bad}");
        }
    }
}

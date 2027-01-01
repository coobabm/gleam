//! 清理规则：哪些目录下的哪些子项可以删除。
//!
//! 扫描和删除共用这一份规则。删除时会重新核对路径是否落在某条规则的根目录之下，
//! 且第一层子项的名字被该规则允许，所以界面传来的任何路径都不能越过这里。

use crate::{ai_models, temp_cache};
use std::collections::BTreeMap;
use std::fs::Metadata;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

/// 分类的展示顺序，也是扫描顺序。
/// 界面的 Catalog.order（app/Sources/Gleam/Catalog.swift）要和它一致，改这里时一起改。
/// `ai_models` 只在请求时才扫（见 `ScanOptions::include_ai_models`），放最后：它不算垃圾，默认全不勾。
pub const CATEGORY_ORDER: &[&str] = &["user_caches", "logs", "xcode", "dev_caches", "trash", ai_models::CATEGORY];

/// 本应用自己的 bundle id，扫描时跳过自己的缓存。
pub const OWN_BUNDLE_ID: &str = "dev.gleam.Gleam";

#[derive(Clone, Copy, Debug)]
pub enum Filter {
    /// 根目录下的所有子项。
    All,
    /// 只允许这些名字（忽略大小写，APFS 默认不区分大小写）。
    Allow(&'static [&'static str]),
    /// 除了以这些前缀开头或与这些名字相同（忽略大小写）的子项以外都允许。
    /// `names` 是几张名单拼起来的，这样别的规则用到的名字可以直接引用，不用手抄一份。
    Deny {
        prefixes: &'static [&'static str],
        names: &'static [&'static [&'static str]],
    },
    /// 名字完全一样的目录，只能整个删。
    WholeDirs(&'static [&'static str]),
    /// 第三方应用用 bundle id 命名的目录，只能整个删。见 [`temp_cache::is_third_party_id`]。
    AppDirs,
    /// SwiftUI 拖放留下的副本 `com.apple.SwiftUI.Drag-<UUID>`，放够一天才列，只能整个删。
    DragCopies,
    /// Hugging Face 的一个模型、数据集或空间，只能整个删。
    HfRepos,
    /// LM Studio 的 `<作者>/<模型>`，只能整个删到第二层。
    ModelFolders,
    /// 一个文件就是一个模型：PyTorch、Whisper、llama.cpp 下载的权重。
    Checkpoints,
}

impl Filter {
    pub fn permits(&self, name: &str) -> bool {
        match self {
            Filter::All => true,
            Filter::Allow(list) => list.iter().any(|n| n.eq_ignore_ascii_case(name)),
            Filter::Deny { prefixes, names } => {
                let lower = name.to_lowercase();
                !prefixes.iter().any(|p| lower.starts_with(&p.to_lowercase()))
                    && !names.iter().flat_map(|l| l.iter()).any(|n| n.eq_ignore_ascii_case(name))
            }
            Filter::WholeDirs(list) => list.contains(&name),
            Filter::AppDirs => temp_cache::is_third_party_id(name),
            Filter::DragCopies => is_drag_copy(name),
            Filter::HfRepos => ai_models::hf_repo_name(name).is_some(),
            Filter::ModelFolders => !name.starts_with('.'),
            Filter::Checkpoints => ai_models::is_checkpoint(name),
        }
    }

    /// 只能把第几层的条目整个删掉。None 表示原来那种规则：第一层放行之后，里面的任意一层都可以删。
    pub fn exact_depth(&self) -> Option<usize> {
        match self {
            Filter::All | Filter::Allow(_) | Filter::Deny { .. } => None,
            Filter::WholeDirs(_) | Filter::AppDirs | Filter::DragCopies | Filter::HfRepos | Filter::Checkpoints => Some(1),
            Filter::ModelFolders => Some(2),
        }
    }

    /// 条目应该是目录还是普通文件。None 表示不限。
    pub fn wants_dir(&self) -> Option<bool> {
        match self {
            Filter::All | Filter::Allow(_) | Filter::Deny { .. } => None,
            Filter::Checkpoints => Some(false),
            _ => Some(true),
        }
    }
}

const DRAG_PREFIX: &str = "com.apple.SwiftUI.Drag-";
/// 拖放副本放够这么久没动才当成残留，免得删掉正在拖的东西。
const DRAG_MIN_AGE: Duration = Duration::from_secs(24 * 3600);

/// `com.apple.SwiftUI.Drag-` 加一个 UUID，多一个字、少一个字都不算。
fn is_drag_copy(name: &str) -> bool {
    let Some(id) = name.strip_prefix(DRAG_PREFIX) else { return false };
    let groups: Vec<&str> = id.split('-').collect();
    groups.iter().map(|g| g.len()).eq([8, 4, 4, 4, 12]) && groups.iter().all(|g| g.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// 拖放副本是不是已经放了一天没动。看文件夹自己和里面第一层的修改时间、状态改变时间，
/// 取最新的一个；时间在未来、读不到时都按“刚动过”算。
///
/// 例外：上次放够了一天、我们自己删到一半停下的，只要那之后没有别人再动过，就还算放够了，
/// 不然刚按过停止就得等一天才能接着删。见 [`drag_copy_half_deleted`]。
pub fn drag_copy_settled(path: &Path, now: SystemTime) -> bool {
    let Some(cutoff) = drag_cutoff(now) else { return false };
    let Some(all) = drag_entries(path) else { return false };
    if all.iter().all(|md| md.mtime().max(md.ctime()) <= cutoff) {
        return true;
    }
    let half = HALF_DELETED.lock().unwrap_or_else(|e| e.into_inner());
    half.get(&(all[0].dev(), all[0].ino())).is_some_and(|stopped| newest_change(&all) <= *stopped)
}

/// 这次运行里删到一半的拖放副本：(设备, inode) → 停下时最新的一次变动（秒，纳秒）。
static HALF_DELETED: Mutex<BTreeMap<(u64, u64), (i64, i64)>> = Mutex::new(BTreeMap::new());

/// 删拖放副本停在了半路（按了停止，或者有一个删不掉）时记一笔。开始删之前它必须已经放够一天。
///
/// 删除只会让文件夹的时间变新。里面第一层要是有刚建的东西、刚写过的文件，那是别人动的，不记，
/// 还得再等一天。
pub(crate) fn drag_copy_half_deleted(path: &Path, now: SystemTime) {
    let Some(cutoff) = drag_cutoff(now) else { return };
    let Some(all) = drag_entries(path) else { return };
    let ours = all[1..].iter().all(|md| {
        let born = md.created().ok().and_then(|t| t.duration_since(SystemTime::UNIX_EPOCH).ok());
        born.is_some_and(|t| t.as_secs() as i64 <= cutoff) && (md.is_dir() || md.mtime() <= cutoff)
    });
    if ours {
        let mut half = HALF_DELETED.lock().unwrap_or_else(|e| e.into_inner());
        half.insert((all[0].dev(), all[0].ino()), newest_change(&all));
    }
}

fn drag_cutoff(now: SystemTime) -> Option<i64> {
    Some(now.duration_since(SystemTime::UNIX_EPOCH).ok()?.saturating_sub(DRAG_MIN_AGE).as_secs() as i64)
}

/// 文件夹自己（第 0 个）和里面第一层的状态。有一个读不到就是 None。
fn drag_entries(path: &Path) -> Option<Vec<Metadata>> {
    let children = std::fs::read_dir(path).ok()?;
    let mut all = vec![std::fs::symlink_metadata(path).ok()?];
    for e in children {
        all.push(std::fs::symlink_metadata(e.ok()?.path()).ok()?);
    }
    Some(all)
}

fn newest_change(all: &[Metadata]) -> (i64, i64) {
    all.iter().map(|md| (md.ctime(), md.ctime_nsec()).max((md.mtime(), md.mtime_nsec()))).max().unwrap_or_default()
}

#[derive(Clone, Debug)]
pub struct Rule {
    /// 所属分类 id，见 [`CATEGORY_ORDER`]。
    pub category: &'static str,
    /// 分类内的小组，界面用它给子项起名，例如 `derived_data`、`npm`。
    pub group: &'static str,
    /// 根目录。根目录本身永远不会被删除，只删除它下面的子项。
    pub root: PathBuf,
    pub filter: Filter,
    /// 扫描结果里是否默认勾选。
    pub default_selected: bool,
}

/// `~/Library/Caches` 里归到“开发缓存”的目录，默认勾选。
const DEV_CACHES_SELECTED: &[&str] = &[
    "Yarn",
    "pip",
    "Homebrew",
    "go-build",
    "CocoaPods",
    "node-gyp",
    "org.swift.swiftpm",
    "pnpm",
    "deno",
    "typescript",
    "electron",
    "electron-builder",
];

/// `~/Library/Caches` 里归到“开发缓存”、默认不勾选的目录（删了要重新下载很大的东西）。
/// 编译缓存（sccache、ccache）删了会让下一次构建变慢很多，也默认不勾。
const DEV_CACHES_UNSELECTED: &[&str] = &["ms-playwright", "JetBrains", "Mozilla.sccache", "ccache", "Cypress"];

/// Poetry 的目录：只有其中的下载缓存归到开发缓存（见下面的 `poetry` 规则），
/// 同一目录下的 `virtualenvs` 是各个项目的虚拟环境，不是垃圾。
const POETRY_DIR: &str = "pypoetry";

/// 用户缓存里不碰的名字：系统组件、iCloud 相关、存着登录状态的目录、本应用自己。
/// 已经归到其他分类的目录不用写在这里，规则里直接引用那几张名单。
const USER_CACHE_DENY_NAMES: &[&str] = &[
    "CloudKit",
    "FamilyCircle",
    "familycircled",
    "GeoServices",
    // 不带 com.apple. 前缀的系统组件缓存。
    "PassKit",
    "GameKit",
    "Animoji",
    // Playwright MCP 的浏览器资料目录，里面是登录状态，不是缓存。
    "ms-playwright-mcp",
    OWN_BUNDLE_ID,
];

/// `~/Library/Caches` 里放 AI 模型的目录：模型不是垃圾，由 [`ai_models::rules`] 一个个列出来，默认不勾。
/// `huggingface` 里还有登录令牌。名单之外的由扫描时看内容拦一道，见 [`crate::reclaim::Sizes::models`]。
pub(crate) const MODEL_DIRS: &[&str] = &["llama.cpp", "huggingface", "torch", "whisper", "datalab"];

/// 拖放副本的分组。
pub const DRAG_GROUP: &str = "drag_copy";

/// 家目录里固定位置的规则。临时缓存（[`temp_cache::rules`]）、AI 模型（[`ai_models::rules`]）
/// 和外接卷废纸篓（[`volume_trash_rules`]）另外加。
pub fn rules(home: &Path) -> Vec<Rule> {
    let lib = home.join("Library");
    let dev = lib.join("Developer");
    let caches = lib.join("Caches");
    let mut v = vec![
        Rule {
            category: "user_caches",
            group: "app_cache",
            root: caches.clone(),
            filter: Filter::Deny {
                // com.apple.* 交给系统自己管；以点开头的是隐藏项。
                prefixes: &["com.apple.", "."],
                // 归到开发缓存的目录也排除掉，免得同一个目录出现在两个分类里。
                names: &[USER_CACHE_DENY_NAMES, MODEL_DIRS, DEV_CACHES_SELECTED, DEV_CACHES_UNSELECTED, &[POETRY_DIR]],
            },
            default_selected: true,
        },
        // 上面排除了 com.apple.*，只把这一种放回来：它是拖放时拷出来的副本，拖完没清掉。
        Rule {
            category: "user_caches",
            group: DRAG_GROUP,
            root: caches.clone(),
            filter: Filter::DragCopies,
            default_selected: true,
        },
        Rule {
            category: "logs",
            group: "logs",
            root: lib.join("Logs"),
            filter: Filter::Deny { prefixes: &["."], names: &[] },
            default_selected: true,
        },
        Rule {
            category: "xcode",
            group: "derived_data",
            root: dev.join("Xcode/DerivedData"),
            filter: Filter::Deny { prefixes: &["."], names: &[] },
            default_selected: true,
        },
        Rule {
            category: "xcode",
            group: "simulator_cache",
            root: dev.join("CoreSimulator/Caches"),
            filter: Filter::Deny { prefixes: &["."], names: &[] },
            default_selected: true,
        },
        Rule {
            category: "xcode",
            group: "xcode_cache",
            root: caches.clone(),
            filter: Filter::Allow(&["com.apple.dt.Xcode"]),
            default_selected: true,
        },
    ];
    for platform in ["iOS", "watchOS", "tvOS", "visionOS", "macOS"] {
        v.push(Rule {
            category: "xcode",
            group: "device_support",
            root: dev.join(format!("Xcode/{platform} DeviceSupport")),
            filter: Filter::Deny { prefixes: &["."], names: &[] },
            // 重新连接设备时 Xcode 要花很久重新拷贝，默认不勾。
            default_selected: false,
        });
    }
    v.extend([
        Rule {
            category: "dev_caches",
            group: "npm",
            root: home.join(".npm"),
            filter: Filter::Allow(&["_cacache"]),
            default_selected: true,
        },
        Rule {
            category: "dev_caches",
            group: "tool_cache",
            root: caches.clone(),
            filter: Filter::Allow(DEV_CACHES_SELECTED),
            default_selected: true,
        },
        Rule {
            category: "dev_caches",
            group: "tool_cache",
            root: caches.clone(),
            filter: Filter::Allow(DEV_CACHES_UNSELECTED),
            default_selected: false,
        },
        Rule {
            category: "dev_caches",
            group: "poetry",
            root: caches.join(POETRY_DIR),
            // 不含 virtualenvs：那是各个项目的虚拟环境。
            filter: Filter::Allow(&["cache", "artifacts"]),
            default_selected: true,
        },
        Rule {
            category: "dev_caches",
            group: "cargo",
            root: home.join(".cargo/registry"),
            filter: Filter::Allow(&["cache"]),
            default_selected: true,
        },
        Rule {
            category: "dev_caches",
            group: "gradle",
            root: home.join(".gradle"),
            filter: Filter::Allow(&["caches"]),
            default_selected: false,
        },
        Rule {
            category: "dev_caches",
            group: "dot_cache",
            root: home.join(".cache"),
            filter: Filter::Allow(&["uv", "pip", "pre-commit"]),
            default_selected: true,
        },
        Rule {
            category: "dev_caches",
            group: "bun",
            root: home.join(".bun/install"),
            filter: Filter::Allow(&["cache"]),
            default_selected: true,
        },
        Rule {
            category: "trash",
            group: "trash",
            root: home.join(".Trash"),
            filter: TRASH_ITEMS,
            default_selected: true,
        },
    ]);
    v
}

/// 废纸篓里除了访达自己的 `.DS_Store` 都算：它记着「放回原处」要用的位置，每移一样东西进来它就改写一次，
/// 不是用户扔的，也腾不出什么。
const TRASH_ITEMS: Filter = Filter::Deny { prefixes: &[], names: &[&[".DS_Store"]] };

/// 其他本地卷上的废纸篓 `<卷>/.Trashes/<uid>`（外接硬盘上删掉的东西在这里）。
///
/// 只在用户主动打开时才用（`ScanOptions::include_volume_trash` / `CleanRequest::include_volume_trash`），
/// 默认不勾。只收下真实存在、不是符号链接、属于当前用户、和卷在同一个文件系统上的目录；
/// `.Trashes` 本身和别的用户的子目录永远不在规则里。
pub fn volume_trash_rules(volumes: &[PathBuf]) -> Vec<Rule> {
    let uid = unsafe { libc::getuid() };
    let real_dir = |p: &Path| std::fs::symlink_metadata(p).ok().filter(|m| m.file_type().is_dir());
    volumes
        .iter()
        .filter_map(|vol| {
            let vol_md = std::fs::metadata(vol).ok()?;
            let trashes = vol.join(".Trashes");
            real_dir(&trashes)?;
            let root = trashes.join(uid.to_string());
            let md = real_dir(&root)?;
            (md.uid() == uid && md.dev() == vol_md.dev()).then_some(Rule {
                category: "trash",
                group: "volume_trash",
                root,
                filter: TRASH_ITEMS,
                default_selected: false,
            })
        })
        .collect()
}

/// 当前挂载的、可写的本地卷（不含启动卷和 `/System/Volumes/*`）。
pub fn mounted_volumes() -> Vec<PathBuf> {
    use std::ffi::CStr;
    use std::os::unix::ffi::OsStrExt;
    unsafe {
        let n = libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT);
        if n <= 0 {
            return Vec::new();
        }
        // 多留几个位置，两次调用之间可能有新卷挂上来。
        let mut buf: Vec<libc::statfs> = vec![std::mem::zeroed(); n as usize + 4];
        let size = (buf.len() * std::mem::size_of::<libc::statfs>()) as libc::c_int;
        let n = libc::getfsstat(buf.as_mut_ptr(), size, libc::MNT_NOWAIT);
        if n <= 0 {
            return Vec::new();
        }
        buf.truncate(n as usize);
        buf.iter()
            .filter(|fs| {
                let flags = fs.f_flags as libc::c_int;
                flags & libc::MNT_LOCAL != 0 && flags & libc::MNT_RDONLY == 0
            })
            .map(|fs| PathBuf::from(std::ffi::OsStr::from_bytes(CStr::from_ptr(fs.f_mntonname.as_ptr()).to_bytes())))
            .filter(|p| p != Path::new("/") && !p.starts_with("/System/Volumes"))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 同一个根目录下的两条规则不能认领同一个名字，否则一个目录会出现在两个分类里；
    /// 嵌套在别的规则根目录里的根（如 `Caches/pypoetry`）也不能被外层规则认领。
    #[test]
    fn no_name_permitted_by_two_rules_on_same_root() {
        let all = rules(Path::new("/Users/someone"));
        for (i, a) in all.iter().enumerate() {
            for (j, b) in all.iter().enumerate() {
                if i == j {
                    continue;
                }
                if a.root == b.root {
                    if let Filter::Allow(names) = a.filter {
                        for n in names {
                            assert!(!b.filter.permits(n), "{n} 同时被 {} 和 {} 认领", a.group, b.group);
                        }
                    }
                }
                if b.root.parent() == Some(a.root.as_path()) {
                    let n = b.root.file_name().unwrap().to_string_lossy();
                    assert!(!a.filter.permits(&n), "{n} 是 {} 的根目录，不能再被 {} 认领", b.group, a.group);
                }
            }
        }
    }

    /// 只读地列一下真实的挂载表，不拿它去建规则。
    #[test]
    fn mounted_volumes_skips_boot_and_system_volumes() {
        for v in mounted_volumes() {
            assert!(v.is_absolute(), "{}", v.display());
            assert_ne!(v, Path::new("/"));
            assert!(!v.starts_with("/System/Volumes"), "{}", v.display());
        }
    }

    /// 每个分组只属于一条思路：同一个根目录下，这些名字最多被一条规则认领。
    #[test]
    fn new_rules_do_not_overlap() {
        let drag = "com.apple.SwiftUI.Drag-54351FAB-9F8A-4041-8CEF-B907B56213CD";
        let all = rules(Path::new("/Users/someone"));
        let owners = |n: &str| {
            let caches = Path::new("/Users/someone/Library/Caches");
            all.iter().filter(|r| r.root == caches && r.filter.permits(n)).map(|r| r.group).collect::<Vec<_>>()
        };
        assert_eq!(owners(drag), [DRAG_GROUP]);
        for n in [
            "com.apple.SwiftUI.Drag-",
            "com.apple.SwiftUI.Drag-54351FAB",
            "com.apple.SwiftUI.Drag-54351FAB-9F8A-4041-8CEF-B907B56213CD.x",
            "com.apple.SwiftUI.Drag-54351FAB-9F8A-4041-8CEF-B907B56213CG",
            "com.apple.SwiftUI.Drag-54351FAB9-F8A-4041-8CEF-B907B56213CD",
            "com.apple.swiftui.drag-54351FAB-9F8A-4041-8CEF-B907B56213CD",
            "com.apple.SwiftUI",
        ] {
            assert!(owners(n).is_empty(), "{n}: {:?}", owners(n));
        }
    }

    /// 放模型的目录和“应用缓存”互不重叠：两边各认领一次的话，模型会跟着默认清理一起删掉。
    #[test]
    fn model_folders_are_not_user_caches() {
        let home = Path::new("/Users/someone");
        let caches = home.join("Library/Caches");
        let all = rules(home);
        let mut inside = 0;
        for m in ai_models::rules(home) {
            let Ok(rest) = m.root.strip_prefix(&caches) else { continue };
            inside += 1;
            let top = rest.components().next().unwrap().as_os_str().to_string_lossy().into_owned();
            assert!(MODEL_DIRS.contains(&top.as_str()), "{top} 要写进 MODEL_DIRS");
            for r in all.iter().filter(|r| r.root == caches) {
                assert!(!r.filter.permits(&top) && !r.filter.permits(&top.to_uppercase()), "{top} 被 {} 认领", r.group);
            }
        }
        assert_eq!(inside, MODEL_DIRS.len(), "每个目录都要有人列出来，不然它就凭空消失了");
    }

    #[test]
    fn user_caches_skip_state_folders() {
        let all = rules(Path::new("/Users/someone"));
        let user = all.iter().find(|r| r.category == "user_caches").unwrap();
        for n in ["ms-playwright-mcp", "PassKit", "GameKit", "Animoji", "familycircled", "pypoetry", "ccache", "Cypress"] {
            assert!(!user.filter.permits(n), "{n}");
        }
        assert!(user.filter.permits("com.google.Chrome"));
    }
}

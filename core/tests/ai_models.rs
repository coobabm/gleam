//! 本地 AI 模型：共用内容算在谁头上、删一个会不会弄坏另一个。
//! 沙盒里照着 Hugging Face 缓存的真实布局造：模型自己的 blobs，以及几个模型共用的 `hub/blobs`。

mod common;

use common::*;
use gleam_core::{clean, scan};
use std::fs;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

struct Kill(Child);
impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct Hub {
    home: PathBuf,
    root: PathBuf,
}

/// 64 位十六进制的假哈希。
fn sha(seed: &str) -> String {
    seed.bytes().map(|b| format!("{b:02x}")).collect::<String>().chars().cycle().take(64).collect()
}

impl Hub {
    fn new(name: &str) -> Self {
        let home = fresh(name).join("home");
        let root = home.join(".cache/huggingface/hub");
        fs::create_dir_all(root.join(".locks")).unwrap();
        fs::write(root.join("version.txt"), "1").unwrap();
        Hub { home, root }
    }

    fn repo(&self, repo: &str) -> PathBuf {
        self.root.join(repo)
    }

    fn snapshot(&self, repo: &str, file: &str) -> PathBuf {
        self.repo(repo).join("snapshots/rev1").join(file)
    }

    fn link(&self, target: &str, at: &Path) {
        fs::create_dir_all(at.parent().unwrap()).unwrap();
        symlink(target, at).unwrap();
    }

    /// 文件存在模型自己的 blobs 里。
    fn own(&self, repo: &str, file: &str, bytes: usize) {
        let etag = sha(&format!("{repo}{file}"));
        write(&self.repo(repo).join("blobs").join(&etag), bytes);
        write(&self.repo(repo).join("refs/main"), 40);
        self.link(&format!("../../blobs/{etag}"), &self.snapshot(repo, file));
    }

    /// 文件存在 hub/blobs 里，模型的 blobs 里只有一个链接。返回共享文件的路径。
    fn shared(&self, repo: &str, file: &str, content: &str, bytes: usize) -> PathBuf {
        let hash = sha(content);
        let blob = self.root.join("blobs").join(&hash[..2]).join(&hash);
        if !blob.exists() {
            write(&blob, bytes);
        }
        let etag = sha(&format!("{repo}{file}"));
        self.link(&format!("../../blobs/{}/{hash}", &hash[..2]), &self.repo(repo).join("blobs").join(&etag));
        self.link(&format!("../../blobs/{etag}"), &self.snapshot(repo, file));
        blob
    }

    fn scan(&self) -> Vec<scan::Item> {
        let mut r = self.report();
        assert_eq!(r.categories.len(), 1);
        std::mem::take(&mut r.categories[0].items)
    }

    fn report(&self) -> scan::ScanReport {
        let opts = scan::ScanOptions {
            home: Some(s(&self.home)),
            include_ai_models: true,
            categories: Some(vec!["ai_models".into()]),
            ..Default::default()
        };
        scan::run(&opts, &AtomicBool::new(false), &|_| {})
    }

    /// 勾上这几项时，按扫描结果该说能腾出多少：各项自己的，加上几项都勾了才算的。
    fn promise(&self, paths: &[PathBuf]) -> u64 {
        let r = self.report();
        let picked = |p: &String| paths.iter().any(|x| s(x) == *p);
        let own: u64 = r.categories[0].items.iter().filter(|i| picked(&i.path)).map(|i| i.reclaimable).sum();
        own + r.together.iter().filter(|t| t.paths.iter().all(picked)).map(|t| t.reclaimable).sum::<u64>()
    }

    fn item(&self, name: &str) -> scan::Item {
        let items = self.scan();
        items.iter().find(|i| i.name == name).unwrap_or_else(|| panic!("缺 {name}：{items:?}")).clone()
    }

    fn clean(&self, paths: &[PathBuf]) -> clean::CleanReport {
        let req =
            clean::CleanRequest { home: Some(s(&self.home)), paths: paths.iter().map(|p| s(p)).collect(), ..Default::default() };
        clean::run(&req, &AtomicBool::new(false), &|_| {})
    }

    fn refuses(&self, path: &Path) -> String {
        let r = self.clean(&[path.to_path_buf()]);
        assert!(r.removed.is_empty(), "不该删掉 {}", path.display());
        r.failed[0].error.clone()
    }

    /// 模型里每个文件都还读得到。
    fn intact(&self, repo: &str) -> bool {
        let files: Vec<_> = fs::read_dir(self.repo(repo).join("snapshots/rev1")).unwrap().flatten().collect();
        !files.is_empty() && files.iter().all(|f| fs::metadata(f.path()).is_ok_and(|m| m.is_file() && m.len() > 0))
    }
}

const A: &str = "models--Org--Alpha";
const B: &str = "models--Org--Beta";

#[test]
fn off_unless_asked_and_never_preselected() {
    let h = Hub::new("v1_ai_optin");
    h.own(A, "model.bin", 50_000);
    h.own("datasets--google--fleurs", "a.parquet", 20_000);
    h.own("models--gpt2", "w", 10_000);
    let opts = scan::ScanOptions { home: Some(s(&h.home)), ..Default::default() };
    let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    assert!(!r.categories.iter().any(|c| c.id == "ai_models"));
    let opts: scan::ScanOptions = serde_json::from_str(&format!("{{\"home\": {:?}, \"include_ai_models\": true}}", s(&h.home))).unwrap();
    let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    let c = r.categories.last().unwrap();
    assert_eq!(c.id, "ai_models");
    let names: Vec<&str> = c.items.iter().map(|i| i.name.as_str()).collect();
    assert_eq!(names, ["Org/Alpha", "google/fleurs", "gpt2"]);
    for i in &c.items {
        assert!(!i.selected && !i.view_only && i.group == "huggingface", "{i:?}");
        assert!(i.reason.as_deref().unwrap().contains("重新下载"));
        assert!(i.modified.is_some());
        assert_eq!(i.bytes, du_bytes(Path::new(&i.path)));
        assert_eq!(i.reclaimable, i.bytes);
    }
}

/// 只有一个模型在用的共享内容：算进它的大小，跟着它一起删，别的模型不受影响。
#[test]
fn exclusive_shared_content_goes_with_its_model() {
    let h = Hub::new("v1_ai_exclusive");
    h.own(A, "config.json", 5_000);
    let blob = h.shared(A, "weights", "only-a", 300_000);
    let kept = h.shared(B, "weights", "only-b", 200_000);
    let a = h.item("Org/Alpha");
    assert_eq!(a.bytes, du_bytes(&h.repo(A)) + du_bytes(&blob));
    assert_eq!((a.reclaimable, a.shared_bytes), (a.bytes, 0));

    let r = h.clean(&[h.repo(A)]);
    assert_eq!(r.removed.len(), 1, "{r:?}");
    assert_eq!((r.freed_bytes, r.reclaimed_bytes), (a.bytes, a.bytes));
    assert!(!h.repo(A).exists() && !blob.exists());
    assert!(kept.exists() && h.intact(B));
}

/// 两个模型共用：删第一个时留着，删第二个时才释放。放在同一次请求里也一样。
#[test]
fn shared_content_survives_until_the_last_user() {
    for at_once in [false, true] {
        let h = Hub::new(if at_once { "v1_ai_two_once" } else { "v1_ai_two" });
        for m in [A, B] {
            h.own(m, "config.json", 5_000);
            h.shared(m, "weights", "both", 300_000);
        }
        let blob = h.root.join("blobs").join(&sha("both")[..2]).join(sha("both"));
        for n in ["Org/Alpha", "Org/Beta"] {
            let i = h.item(n);
            assert_eq!(i.shared_bytes, du_bytes(&blob), "{n}");
            assert_eq!(i.bytes, du_bytes(Path::new(&i.path)), "{n} 不该把共用的算进来");
            assert!(!i.view_only);
        }
        if at_once {
            assert_eq!(h.clean(&[h.repo(A), h.repo(B)]).removed.len(), 2);
        } else {
            let r = h.clean(&[h.repo(A)]);
            assert_eq!(r.removed.len(), 1, "{r:?}");
            assert!(!h.repo(A).exists());
            assert!(blob.exists() && h.intact(B), "删 A 不能弄坏 B");
            let b = h.item("Org/Beta");
            assert_eq!((b.shared_bytes, b.bytes), (0, du_bytes(&h.repo(B)) + du_bytes(&blob)));
            assert_eq!(h.clean(&[h.repo(B)]).removed.len(), 1);
        }
        assert!(!blob.exists() && !h.repo(B).exists());
    }
}

/// 两个链接写法不同（大小写），指的是同一份内容，也要认得出是共用。
#[test]
fn case_variants_count_as_the_same_content() {
    let h = Hub::new("v1_ai_case");
    let blob = h.shared(A, "weights", "both", 100_000);
    let upper = blob.file_name().unwrap().to_string_lossy().to_uppercase();
    assert!(blob.with_file_name(&upper).exists(), "这个卷区分大小写，测不出什么");
    h.link(&format!("../../../blobs/{}/{upper}", &upper[..2]), &h.snapshot(B, "weights"));
    assert_eq!(h.item("Org/Alpha").shared_bytes, du_bytes(&blob));
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
    assert!(h.intact(B));
}

/// 别的模型直接链接到这个模型的文件夹里：只能看，删不掉；那个模型删了之后才可以。
#[test]
fn model_used_by_another_is_view_only() {
    let h = Hub::new("v1_ai_needed");
    h.own(A, "base.bin", 80_000);
    h.own(B, "adapter.bin", 5_000);
    h.link(&format!("../../../{A}/snapshots/rev1/base.bin"), &h.snapshot(B, "base.bin"));
    // LM Studio 里的模型也可能是指到 Hugging Face 缓存的链接。
    const C: &str = "models--Org--Gamma";
    h.own(C, "g.gguf", 30_000);
    let lm = h.home.join(".lmstudio/models/org/gamma");
    h.link(&s(&h.snapshot(C, "g.gguf")), &lm.join("g.gguf"));
    // 整个模型文件夹是另一个的别名。
    const D: &str = "models--Org--Delta";
    h.own(D, "d", 30_000);
    symlink(h.repo(D), h.repo("models--Org--DeltaAlias")).unwrap();

    for (name, repo, user) in
        [("Org/Alpha", A, "Org/Beta"), ("Org/Gamma", C, "org/gamma"), ("Org/Delta", D, "Org/DeltaAlias")]
    {
        let i = h.item(name);
        assert!(i.view_only, "{name}");
        assert!(i.reason.as_deref().unwrap().contains(user), "{name}: {:?}", i.reason);
        assert!(h.refuses(&h.repo(repo)).contains(user), "{name}");
        assert!(h.intact(repo));
    }
    assert!(!h.item("Org/Beta").view_only);
    // 同一次请求里先 A 后 B：A 被拒绝，B 可以删；之后再删 A 就行了。
    let r = h.clean(&[h.repo(A), h.repo(B)]);
    assert_eq!(r.removed, [s(&h.repo(B))]);
    assert!(h.intact(A));
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
}

/// 有模型文件夹读不到时弄不清共用关系，全部只能看。
#[test]
fn unreadable_folder_blocks_everything() {
    let h = Hub::new("v1_ai_denied");
    h.shared(A, "weights", "both", 100_000);
    h.shared(B, "weights", "both", 100_000);
    let _unlock = Unlock(h.home.clone());
    let snapshots = h.repo(B).join("blobs");
    fs::set_permissions(&snapshots, fs::Permissions::from_mode(0)).unwrap();
    let a = h.item("Org/Alpha");
    assert!(a.view_only && a.reason.as_deref().unwrap().contains("读不到"), "{a:?}");
    assert!(h.refuses(&h.repo(A)).contains("读不到"));
    fs::set_permissions(&snapshots, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(!h.item("Org/Alpha").view_only);
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
    assert!(h.intact(B));
}

/// 认不出布局的共享文件留着，不跟着删。
#[test]
fn unrecognised_shared_files_stay() {
    let h = Hub::new("v1_ai_odd");
    h.own(A, "config.json", 5_000);
    let odd = h.root.join("blobs/notes.txt");
    write(&odd, 10_000);
    h.link("../../../blobs/notes.txt", &h.snapshot(A, "notes.txt"));
    // 指到缓存外面、指到根目录、已经断了的链接都不影响。
    write(&h.home.join("precious.txt"), 10_000);
    h.link(&s(&h.home.join("precious.txt")), &h.snapshot(A, "p.txt"));
    h.link("../../../..", &h.snapshot(A, "up"));
    h.link("../../blobs/missing", &h.snapshot(A, "gone"));
    assert_eq!(h.item("Org/Alpha").shared_bytes, du_bytes(&odd));
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
    assert!(odd.exists() && h.home.join("precious.txt").exists());
}

/// 只能整个删模型；共享内容、锁、别的层级、别名都删不掉。
#[test]
fn delete_refuses_everything_but_whole_models() {
    let h = Hub::new("v1_ai_refuse");
    h.own(A, "model.bin", 50_000);
    let blob = h.shared(B, "weights", "x", 60_000);
    h.link(&s(&h.repo(A)), &h.root.join("models--Org--Link"));
    write(&h.home.join(".lmstudio/models/org/one/m.gguf"), 40_000);
    write(&h.home.join(".cache/torch/hub/checkpoints/net.pth"), 30_000);
    write(&h.home.join(".cache/torch/hub/checkpoints/.hidden.pth"), 5_000);
    write(&h.home.join(".cache/torch/hub/checkpoints/dir.pt/x"), 5_000);
    write(&h.home.join(".ollama/models/blobs/sha256-aa"), 5_000);
    let etag = sha(&format!("{A}model.bin"));
    for bad in [
        h.root.clone(),
        h.root.join("blobs"),
        blob.parent().unwrap().to_path_buf(),
        blob.clone(),
        h.root.join(".locks"),
        h.root.join("version.txt"),
        h.root.join("models--Org--Link"),
        h.root.join("models--org--alpha"),
        h.repo(A).join("blobs"),
        h.repo(A).join("blobs").join(etag),
        h.snapshot(A, "model.bin"),
        h.root.join("models--Org--Missing"),
        h.home.join(".cache/huggingface"),
        h.home.join(".lmstudio/models"),
        h.home.join(".lmstudio/models/org"),
        h.home.join(".lmstudio/models/org/one/m.gguf"),
        h.home.join(".lmstudio/models/org/ONE"),
        h.home.join(".cache/torch/hub/checkpoints"),
        h.home.join(".cache/torch/hub/checkpoints/.hidden.pth"),
        h.home.join(".cache/torch/hub/checkpoints/dir.pt"),
        h.home.join(".cache/torch/hub/checkpoints/dir.pt/x"),
        h.home.join(".ollama/models"),
        h.home.join(".ollama/models/blobs/sha256-aa"),
    ] {
        h.refuses(&bad);
        assert!(clean::validate(&bad, &h.home).is_err(), "{}", bad.display());
    }
    // 别名指着 A，所以 A 也删不掉；去掉别名之后，扫描列出来的每一项都能通过核对。
    fs::remove_file(h.root.join("models--Org--Link")).unwrap();
    let items = h.scan();
    let mut names: Vec<_> = items.iter().filter(|i| !i.view_only).map(|i| i.name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, ["Org/Alpha", "Org/Beta", "net.pth", "org/one"]);
    for i in &items {
        assert_eq!(clean::validate(Path::new(&i.path), &h.home).is_ok(), !i.view_only, "{i:?}");
    }
    let all: Vec<PathBuf> = items.iter().filter(|i| !i.view_only).map(|i| PathBuf::from(&i.path)).collect();
    let r = h.clean(&all);
    assert!(r.failed.is_empty(), "{r:?}");
    assert!(!blob.exists() && h.root.join("version.txt").exists());
    assert!(h.home.join(".lmstudio/models/org").exists());
    assert!(h.home.join(".cache/torch/hub/checkpoints/.hidden.pth").exists());
}

/// 有进程正打开着（或映射着）模型文件：标出来，也删不掉。共享内容被打开着同样算。
#[test]
fn models_in_use_are_kept() {
    let h = Hub::new("v1_ai_in_use");
    h.own(A, "model.bin", 50_000);
    let blob = h.shared(B, "weights", "b", 60_000);
    // 复制一个能一直运行的程序当“映射进内存的模型文件”：它运行时没有打开的句柄，只有映射。
    const C: &str = "models--Org--Mapped";
    h.own(C, "x", 1_000);
    let exe = h.repo(C).join("blobs/mapped");
    fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();

    let tail = |p: &Path| {
        let c = Command::new("/usr/bin/tail").arg("-f").arg(p).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        Kill(c.unwrap())
    };
    let sleeper = Command::new(&exe)
        .args(["--exact", "sleep_for_the_mapping_test", "--ignored"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let running = vec![tail(&h.snapshot(A, "model.bin")), tail(&blob), Kill(sleeper)];
    for name in ["Org/Alpha", "Org/Beta", "Org/Mapped"] {
        let i = (0..50)
            .map(|_| h.item(name))
            .find(|i| i.note.is_some() || { std::thread::sleep(Duration::from_millis(100)); false })
            .unwrap_or_else(|| panic!("{name} 应当标成正在使用"));
        assert_eq!(i.note.as_deref(), Some("in_use"));
        assert!(i.reason.as_deref().unwrap().contains("正在使用"));
        assert!(h.refuses(Path::new(&i.path)).contains("正在使用"), "{name}");
    }
    drop(running);
    assert_eq!(h.clean(&[h.repo(A), h.repo(B), h.repo(C)]).removed.len(), 3);
}

#[test]
#[ignore = "只给 models_in_use_are_kept 当子进程用"]
fn sleep_for_the_mapping_test() {
    std::thread::sleep(Duration::from_secs(60));
}

/// 下载程序拿着共享内容的锁时，要动共享内容的模型先不删，只有自己文件的照常。
#[test]
fn busy_shared_lock_is_respected() {
    let h = Hub::new("v1_ai_lock");
    h.own(A, "model.bin", 50_000);
    let blob = h.shared(B, "weights", "b", 60_000);
    let path = h.root.join(".locks/.huggingface-shared-blobs.lock");
    fs::write(&path, "").unwrap();
    let lock = fs::File::open(&path).unwrap();
    assert_eq!(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    assert!(h.refuses(&h.repo(B)).contains("稍后再试"));
    assert!(blob.exists() && h.intact(B));
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
    drop(lock);
    // 同时跑的别的测试在起子进程，fork 到 exec 之间那一瞬间子进程也拿着这把锁，多试几次。
    let done = (0..50).any(|_| {
        std::thread::sleep(Duration::from_millis(20));
        h.clean(&[h.repo(B)]).removed.len() == 1
    });
    assert!(done);
    assert!(!blob.exists() && path.exists());
}

/// 删到一半停下、共享内容已经没了：剩下的模型文件夹还能接着删。
#[test]
fn half_deleted_model_can_be_removed_again() {
    let h = Hub::new("v1_ai_half");
    h.own(A, "config.json", 5_000);
    let blob = h.shared(A, "weights", "a", 60_000);
    fs::remove_file(&blob).unwrap();
    assert_eq!(h.item("Org/Alpha").bytes, du_bytes(&h.repo(A)));
    assert_eq!(h.clean(&[h.repo(A)]).removed.len(), 1);
}

#[test]
fn ollama_is_shown_but_never_deleted() {
    let h = Hub::new("v1_ai_ollama");
    let root = h.home.join(".ollama/models");
    let digest = |n: &str| sha(n);
    for (n, bytes) in [("m1", 90_000), ("m2", 70_000), ("common", 40_000)] {
        write(&root.join("blobs").join(format!("sha256-{}", digest(n))), bytes);
    }
    let manifest = |at: &str, layers: &[&str]| {
        let layers: Vec<_> = layers.iter().map(|l| serde_json::json!({ "digest": format!("sha256:{}", digest(l)), "size": 1 })).collect();
        let p = root.join("manifests").join(at);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, serde_json::json!({ "schemaVersion": 2, "layers": layers }).to_string()).unwrap();
    };
    manifest("registry.ollama.ai/library/llama3/8b", &["m1", "common"]);
    manifest("registry.ollama.ai/someone/thing/latest", &["m2", "common"]);
    fs::write(root.join("manifests/registry.ollama.ai/library/llama3/broken"), "{").unwrap();
    let items = h.scan();
    let names: Vec<_> = items.iter().map(|i| i.name.as_str()).collect();
    assert_eq!(names, ["llama3:8b", "someone/thing:latest"]);
    for i in &items {
        assert!(i.view_only && !i.selected && i.group == "ollama");
        assert!(i.reason.as_deref().unwrap().contains(&format!("ollama rm {}", i.name)));
        assert_eq!(i.shared_bytes, du_bytes(&root.join("blobs").join(format!("sha256-{}", digest("common")))));
        h.refuses(Path::new(&i.path));
    }
    // 只能看的不算进“实际约腾出”。
    let opts = scan::ScanOptions { home: Some(s(&h.home)), include_ai_models: true, ..Default::default() };
    let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    let c = r.categories.last().unwrap();
    assert!(c.bytes > 0);
    assert_eq!((c.reclaimable, r.total_reclaimable), (0, 0));
}

/// 模型放在别处（hub 里只有一个链接），它从那边用绝对路径用着共享内容：不能跟着别的模型删掉。
#[test]
fn models_stored_elsewhere_still_count_as_users() {
    // 每种接法：B 真正的内容在家目录外面，最后都用到 hub/blobs 里的同一份。
    type Lay = fn(&Hub, &Path, &Path);
    let ways: [(&str, Lay); 7] = [
        ("别名指到外面的文件夹", |h, out, blob| {
            h.link(&s(blob), &out.join("models--Org--Beta/snapshots/rev1/w.bin"));
            h.link(&s(&out.join("models--Org--Beta")), &h.repo(B));
        }),
        ("转了两手", |h, out, blob| {
            h.link(&s(blob), &out.join("real/w.bin"));
            h.link("real", &out.join("hop"));
            h.link(&s(&out.join("hop")), &h.repo(B));
        }),
        ("只有里面一个文件夹在外面", |h, out, blob| {
            h.link(&s(blob), &out.join("snap/w.bin"));
            h.link(&s(&out.join("snap")), &h.repo(B).join("snapshots/rev1"));
        }),
        ("整个 LM Studio 目录搬走了", |h, out, blob| {
            h.link(&s(blob), &out.join("models/org/m/w.gguf"));
            h.link(&s(&out.join("models")), &h.home.join(".lmstudio/models"));
        }),
        ("整个 Ollama 目录搬走了", |h, out, blob| {
            h.link(&s(blob), &out.join("ollama/blobs/x"));
            h.link(&s(&out.join("ollama")), &h.home.join(".ollama/models"));
        }),
        ("链接着整个共享文件夹", |h, out, blob| {
            h.link(&s(blob.parent().unwrap()), &out.join("m/all"));
            h.link(&s(&out.join("m")), &h.repo(B));
        }),
        ("经过共享文件夹里的另一个链接", |h, _, blob| {
            h.link(&s(blob), &h.root.join("blobs/alias"));
            h.link("../../blobs/alias", &h.repo(B).join("snapshots/w.bin"));
        }),
    ];
    for (i, (what, lay)) in ways.into_iter().enumerate() {
        let h = Hub::new(&format!("v1_ai_elsewhere_{i}"));
        let blob = h.shared(A, "w.bin", "同一份", 90_000);
        let out = h.home.parent().unwrap().join("ext");
        fs::create_dir_all(&out).unwrap();
        lay(&h, &out.canonicalize().unwrap(), &blob);
        let a = h.item("Org/Alpha");
        assert!(a.shared_bytes >= 90_000 && a.bytes < 90_000, "{what}：{a:?}");
        let r = h.clean(&[h.repo(A)]);
        assert_eq!((r.removed.len(), blob.exists()), (1, true), "{what}：{r:?}");
    }
}

/// 外面的文件夹读不到、或者在一块没插上的硬盘上：不知道它用了什么，都先不删。
#[test]
fn unseen_model_folders_block_everything() {
    let h = Hub::new("v1_ai_unseen");
    let _unlock = Unlock(h.home.parent().unwrap().to_path_buf());
    let blob = h.shared(A, "w.bin", "一份", 90_000);
    let out = h.home.parent().unwrap().join("ext/inner");
    h.link(&s(&blob), &out.join("w.bin"));
    h.link(&s(out.parent().unwrap()), &h.repo(B));
    fs::set_permissions(&out, fs::Permissions::from_mode(0o000)).unwrap();
    assert!(h.item("Org/Alpha").view_only);
    assert!(h.refuses(&h.repo(A)).contains("读不到"));
    fs::set_permissions(&out, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(!h.item("Org/Alpha").view_only);
    fs::remove_file(h.repo(B)).unwrap();
    h.link("/Volumes/没有这块硬盘-gleam-test/models--Org--Beta", &h.repo(B));
    assert!(h.item("Org/Alpha").view_only);
    assert!(h.refuses(&h.repo(A)).contains("没有这块硬盘"));
    // 平常断掉的链接不算。
    fs::remove_file(h.repo(B)).unwrap();
    h.link("../nowhere", &h.repo(B));
    assert!(!h.item("Org/Alpha").view_only);
    assert!(blob.exists());
}

/// LM Studio 的模型直接链接到 Hugging Face 的共享内容：能删，但只去掉链接，内容留在原处。
#[test]
fn lm_studio_links_leave_the_shared_file() {
    let h = Hub::new("v1_ai_lm_direct");
    let blob = h.shared(A, "w.bin", "一份", 90_000);
    fs::remove_dir_all(h.repo(A)).unwrap();
    let model = h.home.join(".lmstudio/models/org/direct");
    h.link(&s(&blob), &model.join("m.gguf"));
    write(&model.join("config.json"), 5_000);
    let i = h.item("org/direct");
    assert!(!i.view_only && i.shared_bytes >= 90_000 && i.bytes < 90_000, "{i:?}");
    assert!(i.reason.as_deref().unwrap().contains("只是链接"), "{i:?}");
    let r = h.clean(std::slice::from_ref(&model));
    assert_eq!((r.removed.len(), r.failed.len(), model.exists(), blob.exists()), (1, 0, false, true), "{r:?}");
}

fn clone(from: &Path, to: &Path) {
    fs::create_dir_all(to.parent().unwrap()).unwrap();
    let ok = Command::new("/bin/cp").arg("-c").arg(from).arg(to).status().unwrap().success();
    assert!(ok, "需要 APFS");
    unsafe { libc::sync() };
}

/// 几个模型共用的内容、Hugging Face 和 LM Studio 里互相克隆的两份：只勾一个时不算，都勾上时说的数和真腾出的一样。
#[test]
fn shared_weights_are_promised_once_every_user_is_picked() {
    let h = Hub::new("v1_ai_together");
    const C: &str = "models--Org--Gamma";
    for m in [A, B] {
        h.own(m, "config.json", 5_000);
        h.shared(m, "weights", "both", 300_000);
    }
    let odd = h.shared(C, "weights", "only-c", 40_000);
    // C 用着共用内容，但还有一个认不出来的东西也在用：全删掉也不会释放。
    h.link(&s(&odd), &h.root.join("notes-link"));
    h.own(C, "w.gguf", 2 << 20);
    let blob = h.root.join("blobs").join(&sha("both")[..2]).join(sha("both"));
    let lm = h.home.join(".lmstudio/models/Org/Gamma");
    clone(&h.snapshot(C, "w.gguf").canonicalize().unwrap(), &lm.join("w.gguf"));

    let r = h.report();
    let mut sets: Vec<_> = r.together.iter().map(|t| (t.paths.len(), t.reclaimable, t.bytes)).collect();
    sets.sort_unstable();
    assert_eq!(sets, [(2, du_bytes(&blob), du_bytes(&blob)), (2, 2 << 20, 0)], "{:?}", r.together);
    let known: Vec<&str> = r.categories[0].items.iter().map(|i| i.path.as_str()).collect();
    assert!(r.together.iter().flat_map(|t| &t.paths).all(|p| known.contains(&p.as_str())), "路径的写法要和各项一样");

    let one = h.promise(&[h.repo(A)]);
    let pair = [h.repo(A), h.repo(B)];
    let two = h.promise(&pair);
    assert_eq!(two, 2 * one + du_bytes(&blob));
    let done = h.clean(&pair);
    assert_eq!((done.removed.len(), done.reclaimed_bytes), (2, two), "{done:?}");
    let twins = [h.repo(C), lm];
    let both = h.promise(&twins);
    assert!(both > 2 << 20 && both < 4 << 20);
    assert_eq!(h.clean(&twins).reclaimed_bytes, both);
    assert!(odd.exists());
}

/// 放在 `~/Library/Caches` 里的模型：不算应用缓存，默认清理碰不到；在模型那一类里一个个列出来，能单独删。
#[test]
fn models_kept_in_library_caches_are_models() {
    let home = fresh("v1_ai_lib_caches").join("home");
    let c = home.join("Library/Caches");
    let mb = 1 << 20;
    let h = Hub { root: c.join("huggingface/hub"), home: home.clone() };
    write(&c.join("com.plain.app/cache"), 50_000);
    let gguf = c.join("llama.cpp/ggml-org_gemma-3-4b-it-GGUF_gemma-3-4b-it-Q4_K_M.gguf");
    write(&gguf, 3 * mb);
    write(&gguf.with_extension("gguf.etag"), 100);
    let dl = c.join("datalab/models/text_recognition/2025_09_23");
    write(&dl.join("model.safetensors"), 2 * mb);
    write(&c.join("whisper/large-v3.pt"), 2 * mb);
    write(&c.join("torch/hub/checkpoints/resnet50.pth"), 2 * mb);
    h.own(A, "model.bin", 50_000);
    h.shared(A, "weights", "both", 300_000);
    h.shared(B, "weights", "both", 300_000);
    write(&c.join("huggingface/token"), 50);
    // 平常位置的那个缓存里同名的模型，共用内容各归各的。
    let usual = Hub { root: home.join(".cache/huggingface/hub"), home: home.clone() };
    let usual_blob = usual.shared(A, "weights", "both", 200_000);

    let opts = scan::ScanOptions { home: Some(s(&home)), include_ai_models: true, ..Default::default() };
    let r = scan::run(&opts, &AtomicBool::new(false), &|_| {});
    let junk: Vec<_> = r.categories.iter().filter(|c| c.id != "ai_models").flat_map(|c| &c.items).collect();
    assert_eq!(junk.iter().map(|i| i.name.as_str()).collect::<Vec<_>>(), ["com.plain.app"]);
    let models = &r.categories.last().unwrap().items;
    let mut seen: Vec<_> = models.iter().map(|i| (i.group.as_str(), i.name.as_str())).collect();
    seen.sort_unstable();
    assert_eq!(
        seen,
        [
            ("datalab", "text_recognition/2025_09_23"),
            ("huggingface", "Org/Alpha"),
            ("huggingface", "Org/Alpha"),
            ("huggingface", "Org/Beta"),
            ("llamacpp", "ggml-org_gemma-3-4b-it-GGUF_gemma-3-4b-it-Q4_K_M.gguf"),
            ("torch", "resnet50.pth"),
            ("whisper", "large-v3.pt"),
        ]
    );
    assert!(models.iter().all(|i| !i.selected && !i.view_only), "{models:?}");
    // 整个文件夹、里面别的东西（登录令牌）都删不掉，只能删列出来的。
    for bad in ["llama.cpp", "huggingface", "huggingface/token", "huggingface/hub", "datalab", "datalab/models", "whisper", "torch"] {
        assert!(clean::validate(&c.join(bad), &home).is_err(), "{bad}");
    }
    let done = h.clean(&[gguf.clone(), dl.clone(), h.repo(A)]);
    assert!(done.failed.is_empty() && !gguf.exists() && !dl.exists() && !h.repo(A).exists(), "{done:?}");
    assert!(h.intact(B) && usual.intact(A), "另一个模型和另一个缓存都不受影响");
    // 平常位置那份的内容只有它自己在用，跟着它走；Library/Caches 里那份留给 Beta。
    assert_eq!(usual.clean(&[usual.repo(A)]).removed.len(), 1);
    assert!(!usual_blob.exists() && h.intact(B));
}

/// 一个缓存里的模型用绝对链接借着另一个缓存的共享内容：能删，但那份内容不归它，要留在原处。
#[test]
fn content_borrowed_from_the_other_cache_stays() {
    let home = fresh("v1_ai_borrow").join("home");
    let usual = Hub { root: home.join(".cache/huggingface/hub"), home: home.clone() };
    let other = Hub { root: home.join("Library/Caches/huggingface/hub"), home };
    let blob = other.shared(B, "weights", "x", 90_000);
    fs::remove_dir_all(other.repo(B)).unwrap();
    usual.own(A, "config.json", 5_000);
    usual.link(&s(&blob), &usual.snapshot(A, "weights"));
    let a = usual.item("Org/Alpha");
    assert!(!a.view_only && a.shared_bytes == du_bytes(&blob) && a.bytes < 90_000, "{a:?}");
    let r = usual.clean(&[usual.repo(A)]);
    assert_eq!((r.removed.len(), r.reclaimed_bytes, blob.exists()), (1, a.reclaimable, true), "{r:?}");
}

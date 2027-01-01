//! 移到废纸篓前的核对（`gleam_trash_check`），全部在 `CARGO_TARGET_TMPDIR` 下的假家目录里跑。
//! 只核对、从不移动；没有任何测试碰真实的家目录、应用或启动项。

#[path = "fakefs/mod.rs"]
mod fakefs;

use fakefs::*;
use gleam_core::policy::{self, CheckItem, CheckRequest, CheckResult, KeepMember, Purpose};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

struct Home {
    base: PathBuf,
    home: PathBuf,
    _c: Cleanup,
}

fn home(name: &str) -> Home {
    let base = sandbox(name);
    let home = base.join("home");
    fs::create_dir_all(home.join("Library")).unwrap();
    Home { home, _c: Cleanup(base.clone()), base }
}

fn item(p: &Path) -> CheckItem {
    let md = fs::symlink_metadata(p).unwrap_or_else(|e| panic!("{}: {e}", p.display()));
    CheckItem { path: p.to_string_lossy().into_owned(), dev: Some(md.dev() as i64), ino: Some(md.ino()), ..Default::default() }
}

fn app_item(p: &Path, id: &str) -> CheckItem {
    CheckItem { bundle_id: Some(id.into()), ..item(p) }
}

fn member(p: &Path) -> KeepMember {
    let md = fs::symlink_metadata(p).unwrap();
    KeepMember { path: p.to_string_lossy().into_owned(), dev: md.dev() as i64, ino: md.ino(), len: md.len() as i64, mtime: md.mtime() }
}

impl Home {
    fn p(&self, rel: &str) -> PathBuf {
        self.home.join(rel)
    }

    fn file(&self, rel: &str) -> PathBuf {
        let p = self.p(rel);
        write(&p, 10);
        p
    }

    fn dir(&self, rel: &str) -> PathBuf {
        let p = self.p(rel);
        write(&p.join("x"), 10);
        p
    }

    fn req(&self, purpose: Purpose, items: Vec<CheckItem>) -> CheckRequest {
        CheckRequest { home: Some(self.home.to_string_lossy().into_owned()), purpose: Some(purpose), items, ..Default::default() }
    }

    fn check(&self, purpose: Purpose, items: Vec<CheckItem>) -> CheckResult {
        policy::check(&self.req(purpose, items)).unwrap()
    }

    /// 只核对一项：通过是 "ok"，否则是拒绝代码。
    fn one(&self, purpose: Purpose, it: CheckItem) -> String {
        code(&self.check(purpose, vec![it]))
    }

    fn files(&self, p: &Path) -> String {
        self.one(Purpose::Files, item(p))
    }
}

fn code(r: &CheckResult) -> String {
    assert_eq!(r.ok.len() + r.refused.len() + r.covered.len(), 1, "{r:?}");
    r.refused.first().map(|x| x.code.to_string()).unwrap_or_else(|| "ok".into())
}

fn make_app(p: &Path) {
    write(&p.join("Contents/MacOS/Foo"), 100);
    write(&p.join("Contents/Info.plist"), 100);
}

/// 离开作用域时结束自己启动的子进程。
struct Kill(Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn sparse(p: &Path, len: u64) {
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::File::create(p).unwrap().set_len(len).unwrap();
}

// ---------------------------------------------------------------- 路径

#[test]
fn plain_file_passes_with_identity() {
    let h = home("r2_plain");
    let f = h.file("Documents/a.pdf");
    let d = h.dir("Movies/trip");
    let r = h.check(Purpose::Files, vec![item(&f), item(&d)]);
    assert_eq!(r.refused, vec![]);
    let md = fs::symlink_metadata(&f).unwrap();
    assert_eq!((r.ok[0].dev, r.ok[0].ino, r.ok[0].is_dir), (md.dev(), md.ino(), false));
    assert!(r.ok[1].is_dir);
    assert_eq!(r.ok[0].path, f.to_string_lossy());
    assert_eq!(r.ok[0].real, None, "写法一样时不给 real");
    assert!(f.exists() && d.exists(), "核对不动任何东西");
}

#[test]
fn bad_paths_refused() {
    let h = home("r2_bad_paths");
    let f = h.file("Documents/a.pdf");
    let with = |p: String| CheckItem { path: p, ..item(&f) };
    let base = h.home.to_string_lossy();
    assert_eq!(h.one(Purpose::Files, with("Documents/a.pdf".into())), "not_absolute");
    assert_eq!(h.one(Purpose::Files, with(String::new())), "not_absolute");
    assert_eq!(h.one(Purpose::Files, with(format!("{base}/Movies/../Documents/a.pdf"))), "not_absolute");
    assert_eq!(h.one(Purpose::Files, with(format!("{base}/Documents/a.pdf\0x"))), "not_absolute");
    assert_eq!(h.one(Purpose::Files, with(format!("{base}/Documents/\u{fffd}.pdf"))), "lossy_name");
    assert_eq!(h.one(Purpose::Files, with(format!("{base}/Documents/none.pdf"))), "missing");
    assert_eq!(h.one(Purpose::Files, with(format!("{base}/none/none.pdf"))), "missing");
    assert_eq!(h.one(Purpose::Files, with("/System/Library/CoreServices/Finder.app".into())), "system");
    assert_eq!(h.one(Purpose::Files, with("/Library/Fonts/x.ttf".into())), "system");
    assert_eq!(h.one(Purpose::Files, with("/Users/somebody-else/x".into())), "outside_scope");
    assert_eq!(h.one(Purpose::Files, with(base.to_string())), "standard_folder");
}

#[test]
fn changed_identity_refused() {
    let h = home("r2_changed");
    let f = h.file("Documents/a.pdf");
    let old = item(&f);
    // 换成另一个同名文件。
    let g = h.file("Documents/b.pdf");
    fs::rename(&g, &f).unwrap();
    assert_eq!(h.one(Purpose::Files, old), "changed");
    // 没有身份就没法确认：拒绝。
    assert_eq!(h.one(Purpose::Files, CheckItem { dev: None, ino: None, ..item(&f) }), "changed");
    assert_eq!(h.one(Purpose::Files, CheckItem { ino: Some(0), ..item(&f) }), "changed");
    // 给了大小和时间，就要求它们也没变。
    let md = fs::metadata(&f).unwrap();
    let full = CheckItem { len: Some(md.len() as i64), mtime: Some(md.mtime()), ..item(&f) };
    assert_eq!(h.one(Purpose::Files, full.clone()), "ok");
    fs::write(&f, b"longer than before").unwrap();
    assert_eq!(h.one(Purpose::Files, full), "changed");
}

#[test]
fn symlinks_in_the_path_refused_but_link_itself_ok() {
    let h = home("r2_symlink");
    let outside = h.base.join("outside");
    write(&outside.join("secret.txt"), 10);
    fs::create_dir_all(h.p("Documents")).unwrap();
    symlink(&outside, h.p("Documents/link")).unwrap();
    let through = h.p("Documents/link/secret.txt");
    assert_eq!(h.files(&through), "symlink_in_path");
    // 链接本身可以移走，而且只移链接。带斜杠结尾也不会跟过去。
    let r = h.check(Purpose::Files, vec![item(&h.p("Documents/link"))]);
    assert_eq!((r.ok.len(), r.ok[0].is_dir), (1, false));
    let it = CheckItem { path: format!("{}/", h.p("Documents/link").display()), ..item(&h.p("Documents/link")) };
    let r = h.check(Purpose::Files, vec![it]);
    assert_eq!((r.ok.len(), r.ok[0].is_dir), (1, false), "{r:?}");
    // 指向受保护目录的链接，同样不能借道。
    write(&h.p("Library/Keychains/login.keychain-db"), 10);
    symlink(h.p("Library/Keychains"), h.p("Documents/k")).unwrap();
    assert_eq!(h.files(&h.p("Documents/k/login.keychain-db")), "symlink_in_path");
}

#[test]
fn home_reached_through_a_symlink_is_fine() {
    let h = home("r2_home_link");
    let f = h.file("Documents/a.pdf");
    let alias = h.base.join("alias");
    symlink(&h.home, &alias).unwrap();
    let given = alias.join("Documents/a.pdf");
    let mut req = h.req(Purpose::Files, vec![item(&given)]);
    req.home = Some(alias.to_string_lossy().into_owned());
    let r = policy::check(&req).unwrap();
    assert_eq!(r.ok.len(), 1, "{r:?}");
    assert_eq!(r.ok[0].path, given.to_string_lossy(), "path 保持请求里的写法，界面靠它对回候选项");
    assert_eq!(r.ok[0].real.as_deref(), Some(&*f.to_string_lossy()));
}

#[test]
fn case_and_unicode_aliases_hit_the_same_rules() {
    let h = home("r2_alias");
    h.file("Library/Keychains/login.keychain-db");
    h.file("Library/Preferences/com.apple.finder.plist");
    h.file(".ssh/id_ed25519");
    for alias in [
        "library/KEYCHAINS/login.keychain-db",
        "Library/Keychain\u{17f}/login.keychain-db",      // ſ → s
        "Library/\u{212a}eychains/login.keychain-db",      // K（开尔文符号）→ k
        "Library/Preference\u{17f}/com.apple.finder.plist",
    ] {
        let p = h.p(alias);
        // 卷区分大小写或不折叠这个字符时，文件不存在，也不会放行。
        if fs::symlink_metadata(&p).is_ok() {
            assert_eq!(h.files(&p), "protected", "{alias}");
        }
    }
    let p = h.p(".s\u{17f}h/id_ed25519");
    if fs::symlink_metadata(&p).is_ok() {
        assert_eq!(h.files(&p), "credentials");
    }
    // 大小写不同但指向同一个普通文件：放行，另给磁盘上的写法。
    let f = h.file("Documents/Report.pdf");
    let odd = h.p("documents/REPORT.pdf");
    if fs::symlink_metadata(&odd).is_ok() {
        let r = h.check(Purpose::Files, vec![item(&odd)]);
        assert_eq!(r.ok[0].real.as_deref(), Some(&*f.to_string_lossy()), "{r:?}");
    }
}

// ---------------------------------------------------------------- 受保护的位置

#[test]
fn protected_places_refused() {
    let h = home("r2_protected");
    for (rel, want) in [
        ("Documents/x", "ok"),
        ("Library/Mail/V10/x", "protected"),
        ("Library/Containers/com.apple.Notes/x", "protected"),
        ("Library/Application Support/dev.gleam.Gleam/trash-journal.jsonl", "protected"),
        ("Library/CloudStorage/Dropbox/a", "protected"),
        (".aws/credentials", "credentials"),
        ("Pictures/Photos Library.photoslibrary/database/x", "managed_library"),
        ("Apps/Foo.app/Contents/Info.plist", "in_package"),
        (".Trash/old.txt", "in_trash"),
        ("Library/LaunchAgents/com.example.x.plist", "outside_scope"),
    ] {
        let p = h.file(rel);
        assert_eq!(h.files(&p), want, "{rel}");
    }
    for (rel, want) in [
        ("Documents", "standard_folder"),
        ("Library", "standard_folder"),
        ("Library/Containers", "standard_folder"),
        ("Pictures/Photos Library.photoslibrary", "managed_library"),
        ("Apps/Foo.app", "ok"),
    ] {
        assert_eq!(h.files(&h.p(rel)), want, "{rel}");
    }
}

/// 第三方工具直接建在资源库第一层的文件夹能整个移，会提醒；不认得的不动。
#[test]
fn tool_folders_in_library_can_be_moved() {
    let h = home("r2_guests");
    let r = h.check(Purpose::Files, vec![item(&h.dir("Library/pnpm")), item(&h.dir("Library/com.tencent.meeting")), item(&h.dir("Library/SomethingNew"))]);
    assert_eq!(r.ok.iter().map(|x| x.warn.clone()).collect::<Vec<_>>(), [["tool_home"], ["tool_home"]]);
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["protected"]);
}

#[test]
fn folder_holding_credentials_or_photo_library_refused() {
    let h = home("r2_contents");
    h.file(".config/nvim/init.lua");
    assert_eq!(h.files(&h.p(".config")), "ok");
    h.file(".config/gcloud/credentials.db");
    assert_eq!(h.files(&h.p(".config")), "credentials");
    assert_eq!(h.files(&h.p(".config/nvim")), "ok");
    h.file("Pictures/Old/Photos Library.photoslibrary/x");
    assert_eq!(h.files(&h.p("Pictures/Old")), "managed_library");
    // 藏得深一点也看得到；包里面不看（整个包一起处理）。
    h.file("Backup/2019/Pictures/Trip.photoslibrary/x");
    assert_eq!(h.files(&h.p("Backup")), "managed_library");
    h.file("深/一/二/三/四/五/家庭.photoslibrary/x");
    assert_eq!(h.files(&h.p("深")), "managed_library");
    h.file("Work/Project.fcpbundle/Music.musiclibrary/x");
    assert_eq!(h.files(&h.p("Work")), "ok");
}

#[test]
fn unknown_uuid_container_is_left_alone() {
    let h = home("r2_uuid");
    let id = "0A1B2C3D-0000-1111-2222-333344445555";
    let f = h.file(&format!("Library/Containers/{id}/Data/Documents/film.mp4"));
    assert_eq!(h.files(&h.p(&format!("Library/Containers/{id}"))), "protected");
    assert_eq!(h.files(&h.p(&format!("Library/Containers/{id}/Data"))), "protected");
    assert_eq!(h.files(&f), "ok", "里面的大文件照样能移");
    h.dir(&format!("Library/Group Containers/{id}"));
    assert_eq!(h.files(&h.p(&format!("Library/Group Containers/{id}"))), "protected");
}

#[test]
fn bundle_bit_makes_a_package() {
    let h = home("r2_bundle_bit");
    let inner = h.file("Documents/Plain/x");
    assert_eq!(h.files(&inner), "ok");
    if set_has_bundle(&h.p("Documents/Plain")) {
        assert_eq!(h.files(&inner), "in_package");
        assert_eq!(h.files(&h.p("Documents/Plain")), "ok");
    }
}

#[test]
fn locks_and_permissions() {
    let h = home("r2_locks");
    let f = h.file("Documents/locked.txt");
    let c = CString::new(f.as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::chflags(c.as_ptr(), libc::UF_IMMUTABLE) }, 0);
    assert_eq!(h.files(&f), "locked");
    // 上锁的文件夹里面的东西也移不走。
    let g = h.file("Documents/sealed/x");
    let d = CString::new(h.p("Documents/sealed").as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::chflags(d.as_ptr(), libc::UF_IMMUTABLE) }, 0);
    assert_eq!(h.files(&g), "locked");
    let ro = h.file("Documents/ro/x");
    fs::set_permissions(h.p("Documents/ro"), fs::Permissions::from_mode(0o555)).unwrap();
    assert_eq!(h.files(&ro), "denied");
}

#[test]
fn mounts_refused_from_both_sides() {
    let h = home("r2_mount");
    let f = h.file("Disks/ext/a");
    let mut req = h.req(Purpose::Files, vec![item(&h.p("Disks/ext")), item(&h.p("Disks"))]);
    req.fake_mounts = vec![h.p("Disks/ext").to_string_lossy().into_owned()];
    let r = policy::check(&req).unwrap();
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["mount", "mount"]);
    assert_eq!(h.files(&f), "ok", "没有挂载时放行");
}

// ---------------------------------------------------------------- 运行中、占用

#[test]
fn running_apps_and_self_refused() {
    let h = home("r2_running");
    make_app(&h.p("Tools/Foo.app"));
    make_app(&h.p("Tools2/Me.app"));
    let c = h.dir("Library/Containers/com.example.Foo");
    let with = |its: Vec<&Path>, paths: Vec<PathBuf>, ids: Vec<&str>, me: Option<PathBuf>| {
        let mut r = h.req(Purpose::Files, its.into_iter().map(item).collect());
        r.running_bundle_paths = Some(paths.iter().map(|p| p.to_string_lossy().into_owned()).collect());
        r.running_bundle_ids = Some(ids.iter().map(|s| s.to_string()).collect());
        r.self_bundle = me.map(|p| p.to_string_lossy().into_owned());
        policy::check(&r).unwrap()
    };
    let (app, dir) = (h.p("Tools/Foo.app"), h.p("Tools"));
    let r = with(vec![&app, &dir], vec![app.clone()], vec![], None);
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["running", "running"], "装着正在运行的应用的文件夹也不行");
    assert_eq!(r.refused[0].by.as_deref(), Some("Foo"));
    assert_eq!(r.refused.iter().map(|x| x.reason.as_str()).collect::<Vec<_>>(), ["应用正在运行，请先退出", "里面的 Foo 正在运行，请先退出它；也可以点进去，单独移别的"]);
    let r = with(vec![&c, &c.join("x")], vec![], vec!["COM.example.foo"], None);
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["running", "running"]);
    // 不只是沙盒容器：运行中的应用放在别处的数据也不动；别的应用的照常。
    let (sup, pref, other) = (h.dir("Library/Application Support/com.example.Foo"), h.file("Library/Preferences/com.example.Foo.plist"), h.dir("Library/Application Support/com.example.FooBar"));
    let r = with(vec![&sup.join("x"), &pref, &other], vec![], vec!["com.example.Foo"], None);
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["running", "running"]);
    assert_eq!(r.ok.len(), 1);
    let r = with(vec![&h.p("Tools2/Me.app"), &h.p("Tools2")], vec![], vec![], Some(h.p("Tools2/Me.app")));
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["self", "self"]);
    assert_eq!(with(vec![&app], vec![PathBuf::from("/")], vec![], None).ok.len(), 1, "空的或根目录的运行路径不算数");
}

/// 应用开着时：影片这类内容和缓存里的东西可以单独移，数据库、设置和应用自己的整个文件夹不行；开着的文件再小也不行。
#[test]
fn content_of_an_open_app_can_be_picked() {
    let h = home("r2_open_app");
    let base = "Library/Containers/com.example.Chat";
    let (clip, thumb) = (h.file(&format!("{base}/Data/Documents/msg/video/2026-10/a.mp4")), h.file(&format!("{base}/Data/Documents/msg/video/2026-10/a.jpg")));
    let db = h.file(&format!("{base}/Data/Documents/db/message.db"));
    let mixed = h.file(&format!("{base}/Data/Documents/mixed/b.mp4"));
    h.file(&format!("{base}/Data/Documents/mixed/index.sqlite"));
    let zip = h.file("Library/Caches/com.example.Chat/pending/update.zip");
    let pref = h.file("Library/Preferences/com.example.Chat.plist");
    let check = |p: &Path, purpose| {
        let mut r = h.req(purpose, vec![item(p)]);
        r.running_bundle_ids = Some(vec!["com.example.Chat".into()]);
        policy::check(&r).unwrap()
    };
    let files = |p: &Path| code(&check(p, Purpose::Files));
    for p in [&clip, &thumb, &mixed, &h.p(&format!("{base}/Data/Documents/msg")), &zip, &h.p("Library/Caches/com.example.Chat/pending")] {
        assert_eq!(files(p), "ok", "{}", p.display());
    }
    assert_eq!(check(&clip, Purpose::Files).ok[0].warn, ["app_open"]);
    for p in [&db, &pref, mixed.parent().unwrap(), &h.p(base), &h.p(&format!("{base}/Data")), &h.p("Library/Caches/com.example.Chat")] {
        assert_eq!(files(p), "running", "{}", p.display());
    }
    assert_eq!(code(&check(&h.p(base), Purpose::Leftovers)), "running", "卸载和重置照旧要先退出");
    let _k = Kill(Command::new("/bin/sleep").arg("60").stdin(Stdio::from(fs::File::open(&clip).unwrap())).spawn().unwrap());
    wait_until("影片开着", || files(&clip) == "in_use");
    assert_eq!(files(&h.p(&format!("{base}/Data/Documents/msg"))), "in_use", "里面有开着的，整个文件夹也不行");
    assert_eq!(files(&thumb), "ok");
}

/// 忘在系统文件夹里的屏幕录制能移；还在录的、旁边的数据库、文件夹本身不行。
#[test]
fn forgotten_screen_recording_can_be_moved() {
    let h = home("r2_replay");
    let dir = "Library/Application Support/com.apple.replayd";
    let f = h.file(&format!("{dir}/RPReplay_Final1.mp4"));
    let db = h.file(&format!("{dir}/state.db"));
    assert_eq!(h.files(&f), "ok");
    assert_eq!(h.files(&db), "protected");
    assert_eq!(h.files(&h.p(dir)), "protected");
    for p in [Purpose::Leftovers, Purpose::Orphans, Purpose::Video] {
        assert_ne!(h.one(p, item(&f)), "ok");
    }
    let w = fs::OpenOptions::new().append(true).open(&f).unwrap();
    let _k = Kill(Command::new("/bin/sleep").arg("60").stdout(Stdio::from(w)).spawn().unwrap());
    wait_until("还在录", || h.files(&f) == "in_use");
}

#[test]
fn executable_running_inside_is_noticed_without_being_told() {
    let h = home("r2_running_exec");
    let exe = h.p("Projects/tool/bin/worker");
    fs::create_dir_all(exe.parent().unwrap()).unwrap();
    fs::copy("/bin/sleep", &exe).unwrap();
    let _k = Kill(Command::new(&exe).arg("60").spawn().unwrap());
    wait_until("worker 在运行", || h.files(&h.p("Projects/tool")) == "running");
    let r = h.check(Purpose::Files, vec![item(&h.p("Projects/tool"))]);
    assert_eq!(code(&r), "running");
    assert_eq!(r.refused[0].by.as_deref(), Some("worker"));
    assert_eq!(r.refused[0].reason, "里面的 worker 正在运行，请先退出它；也可以点进去，单独移别的");
    assert_eq!(h.check(Purpose::Files, vec![item(&exe)]).refused[0].reason, "应用正在运行，请先退出");
}

#[test]
fn big_open_file_is_in_use() {
    let h = home("r2_in_use");
    let big = h.p("VMs/disk.img");
    sparse(&big, 65 << 20);
    let small = h.p("VMs2/small.img");
    sparse(&small, 1 << 20);
    let open = |p: &Path| Kill(Command::new("/bin/sleep").arg("60").stdin(Stdio::from(fs::File::open(p).unwrap())).spawn().unwrap());
    assert_eq!(h.files(&big), "ok");
    let _a = open(&big);
    let _b = open(&small);
    wait_until("大文件开着", || h.files(&big) == "in_use");
    let r = h.check(Purpose::Files, vec![item(&big)]);
    assert_eq!(code(&r), "in_use");
    assert_eq!(r.refused[0].reason, "正在被 sleep 使用，请先退出它");
    assert_eq!(h.files(&h.p("VMs")), "in_use", "里面有大文件开着的文件夹也不行");
    assert_eq!(h.files(&small), "ok", "小文件不查");
    assert_eq!(h.files(&h.p("VMs2")), "ok");
}

/// 子进程用：映射一个文件、关掉描述符，然后睡着。平时什么也不做。
#[test]
#[ignore]
fn child_maps_file() {
    let Ok(p) = std::env::var("GLEAM_TEST_MAP") else { return };
    use std::os::fd::AsRawFd;
    let f = fs::File::open(p).unwrap();
    let len = f.metadata().unwrap().len() as usize;
    let a = unsafe { libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, f.as_raw_fd(), 0) };
    assert_ne!(a, libc::MAP_FAILED);
    drop(f);
    println!("mapped");
    std::thread::sleep(std::time::Duration::from_secs(60));
}

#[test]
fn mapped_file_without_descriptor_is_in_use() {
    use std::io::BufRead;
    let h = home("r2_mapped");
    let big = h.p("Models/weights.gguf");
    sparse(&big, 65 << 20);
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["child_maps_file", "--exact", "--ignored", "--nocapture"])
        .env("GLEAM_TEST_MAP", &big)
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let out = std::io::BufReader::new(child.stdout.take().unwrap());
    let _k = Kill(child);
    assert!(out.lines().map_while(Result::ok).any(|l| l.contains("mapped")));
    assert_eq!(h.files(&big), "in_use");
}

/// 从文件夹里启动、但程序本身在别处的（`node server.js`）：没有可执行文件在里面，也没有打开着的大文件。
#[test]
fn folder_someone_works_in_is_in_use() {
    let h = home("ca_cwd");
    h.file("Projects/site/src/server.js");
    h.file("Projects/site/out/film.mp4");
    let src = h.p("Projects/site/src");
    let run = |c: &mut Command| Kill(c.current_dir(&src).stdin(Stdio::piped()).stdout(Stdio::null()).spawn().unwrap());
    for purpose in [Purpose::Files, Purpose::Video] {
        // 终端停在里面不算。
        let shell = run(Command::new("/bin/zsh").args(["-f", "-c", "read x"]));
        std::thread::sleep(std::time::Duration::from_millis(200)); // 要证明的是“不会”，只能等一会儿
        assert_eq!(h.one(purpose, item(&src)), "ok");
        drop(shell);
        let _k = run(&mut Command::new("/bin/cat"));
        wait_until("cat 停在里面", || h.one(purpose, item(&src)) == "in_use");
        let r = h.check(purpose, vec![item(&src)]);
        assert_eq!(code(&r), "in_use");
        assert_eq!(r.refused[0].reason, "正在被 cat 使用，请先退出它");
        assert_eq!(h.one(purpose, item(&h.p("Projects/site"))), "in_use");
        assert_eq!(h.one(purpose, item(&h.p("Projects/site/out"))), "ok", "旁边的输出文件夹照常");
        assert_eq!(h.one(purpose, item(&src.join("server.js"))), "ok", "只有整个文件夹才这样算");
    }
    assert_eq!(h.files(&src), "ok");
}

// ---------------------------------------------------------------- 视频工程

/// 一个 Remotion 工程的样子。返回应当放行的那些：逐帧文件夹、单个旧视频、打包副本、依赖、一期、整个工程。
fn film(h: &Home, at: &str) -> Vec<PathBuf> {
    for i in 0..60 {
        h.file(&format!("{at}/out/v1/frames/f_{i:05}.png"));
    }
    for f in ["package.json", "remotion.config.ts", "src/index.ts", "public/bgm.wav", "v1-灯塔/立项单.md", "v1-灯塔/成片/灯塔-终版.mp4",
        "v1-灯塔/成片/灯塔-小样.mp4", "out/v1/bundle/bundle.js", "out/v1/.bundle/bundle.js", "node_modules/remotion/index.js",
        "node_modules/.cache/webpack/0.pack", ".venv/pyvenv.cfg", ".git/HEAD", ".git/objects/pack/a.pack"] {
        h.file(&format!("{at}/{f}"));
    }
    ["out/v1/frames", "v1-灯塔/成片/灯塔-小样.mp4", "out/v1/bundle", "out/v1/.bundle", "node_modules", "node_modules/.cache", ".venv", "v1-灯塔", ""]
        .iter()
        .map(|r| h.p(at).join(r))
        .collect()
}

/// 五个默认位置里，视频模块列得出来的东西都放行，`files` 和 `video` 两种用途一样。
#[test]
fn video_outputs_pass() {
    let h = home("ca_video_ok");
    // 每样单独选、一起核对：五个位置各一份，互不包含。
    let all: Vec<Vec<PathBuf>> = gleam_core::video::DEFAULT_ROOTS.iter().map(|root| film(&h, &format!("{root}/小岛日记"))).collect();
    for i in 0..all[0].len() {
        let paths: Vec<PathBuf> = all.iter().map(|l| PathBuf::from(l[i].to_string_lossy().trim_end_matches('/'))).collect();
        for purpose in [Purpose::Files, Purpose::Video] {
            let r = h.check(purpose, paths.iter().map(|p| item(p)).collect());
            assert_eq!((r.refused, r.covered), (vec![], vec![]), "{purpose:?}");
            for (ok, p) in r.ok.iter().zip(&paths) {
                assert_eq!((ok.is_dir, &ok.warn), (p.is_dir(), &vec![]), "{}", p.display());
            }
        }
    }
    // 一次选了几样：在另一样里面的跟着外层走。
    let (whole, frames) = (h.p("Projects/小岛日记"), h.p("Projects/小岛日记/out/v1/frames"));
    let r = h.check(Purpose::Video, vec![item(&frames), item(&whole)]);
    assert_eq!((r.ok.len(), r.covered.len()), (1, 1));
    assert_eq!(r.ok[0].path, whole.to_string_lossy());
}

/// 就在旁边、但不能动的。
#[test]
fn video_neighbours_refused() {
    let h = home("ca_video_no");
    film(&h, "Projects/film");
    film(&h, "视频/片子");
    h.file("Movies/x/a.mp4");
    h.file("raw.mp4");
    h.file("Library/Caches/com.example.Foo/x");
    for (rel, files, video) in [
        ("Projects", "projects_folder", "projects_folder"),
        ("视频", "projects_folder", "projects_folder"),
        ("Movies", "standard_folder", "standard_folder"),
        ("Projects/film/.git", "repo_data", "repo_data"),
        ("Projects/film/.git/objects/pack/a.pack", "repo_data", "repo_data"),
        ("raw.mp4", "ok", "outside_scope"),
        ("Library/Caches/com.example.Foo", "ok", "outside_scope"),
    ] {
        assert_eq!(h.files(&h.p(rel)), files, "files {rel}");
        assert_eq!(h.one(Purpose::Video, item(&h.p(rel))), video, "video {rel}");
    }
    let r = h.check(Purpose::Video, vec![item(&h.p("Projects")), item(&h.p("Projects/film/.git"))]);
    assert_eq!(r.refused[0].reason, "这是放工程的总文件夹，只能移动里面的东西");
    assert_eq!(r.refused[1].reason, "这是代码仓库的历史记录，不能单独移走");
    // 工作树里的 .git 是个文件，一样。
    h.file("Projects/tree/.git");
    assert_eq!(h.one(Purpose::Video, item(&h.p("Projects/tree/.git"))), "repo_data");

    // 正在运行的应用的源码文件夹：程序就在里面，或者在里面装着的 .app 里。
    let exe = h.p("Projects/film/src/bin/preview");
    fs::create_dir_all(exe.parent().unwrap()).unwrap();
    fs::copy("/bin/sleep", &exe).unwrap();
    let k = Kill(Command::new(&exe).arg("60").current_dir("/").spawn().unwrap());
    wait_until("preview 在运行", || h.files(&h.p("Projects/film/src")) == "running");
    for purpose in [Purpose::Files, Purpose::Video] {
        for rel in ["Projects/film/src", "Projects/film"] {
            let r = h.check(purpose, vec![item(&h.p(rel))]);
            assert_eq!(code(&r), "running", "{rel}");
            let more = if purpose == Purpose::Files { "；也可以点进去，单独移别的" } else { "" };
            assert_eq!(r.refused[0].reason, format!("里面的 preview 正在运行，请先退出它{more}"));
        }
        assert_eq!(h.one(purpose, item(&h.p("Projects/film/out/v1/frames"))), "ok", "输出文件夹照常");
    }
    drop(k);
    make_app(&h.p("Projects/film/build/Film.app"));
    let mut r = h.req(Purpose::Video, vec![item(&h.p("Projects/film")), item(&h.p("Projects/film/build")), item(&h.p("Projects/film/out/v1/frames"))]);
    r.running_bundle_paths = Some(vec![h.p("Projects/film/build/Film.app").to_string_lossy().into_owned()]);
    let r = policy::check(&r).unwrap();
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["running", "running"]);
    assert_eq!(r.ok.len(), 1);

    // 原有的保护一条不少：里面有照片图库、经过符号链接、上了锁、扫描后换过、正开着的大文件。
    h.file("视频/片子/素材/旅行.photoslibrary/x");
    assert_eq!(h.one(Purpose::Video, item(&h.p("视频/片子"))), "managed_library");
    symlink(h.p("Projects/film/out"), h.p("视频/out")).unwrap();
    assert_eq!(h.one(Purpose::Video, item(&h.p("视频/out/v1/frames"))), "symlink_in_path");
    let old = CheckItem { ino: Some(7), ..item(&h.p("Projects/film/node_modules")) };
    assert_eq!(h.one(Purpose::Video, old), "changed");
    let lock = CString::new(h.p("Projects/film/node_modules").as_os_str().as_bytes()).unwrap();
    assert_eq!(unsafe { libc::chflags(lock.as_ptr(), libc::UF_IMMUTABLE) }, 0);
    assert_eq!(h.one(Purpose::Video, item(&h.p("Projects/film/node_modules"))), "locked");
    let big = h.p("Movies/x/raw.mov");
    sparse(&big, 65 << 20);
    let _k = Kill(Command::new("/bin/sleep").arg("60").stdin(Stdio::from(fs::File::open(&big).unwrap())).spawn().unwrap());
    wait_until("大文件开着", || h.one(Purpose::Video, item(&h.p("Movies/x"))) == "in_use");
}

// ---------------------------------------------------------------- 卸载

fn uninstall_req(h: &Home, items: Vec<CheckItem>) -> CheckRequest {
    let mut r = h.req(Purpose::Uninstall, items);
    r.app_roots = Some(vec![h.p("Applications").to_string_lossy().into_owned()]);
    r
}

fn uninstall(h: &Home, it: CheckItem) -> String {
    code(&policy::check(&uninstall_req(h, vec![it])).unwrap())
}

#[test]
fn uninstall_refuses_apple_system_self_running_nested_symlink() {
    let h = home("r2_uninstall");
    let app = h.p("Applications/Foo.app");
    make_app(&app);
    assert_eq!(uninstall(&h, app_item(&app, "com.example.Foo")), "ok");
    make_app(&h.p("Applications/Suite/Bar.app"));
    assert_eq!(uninstall(&h, app_item(&h.p("Applications/Suite/Bar.app"), "com.example.Bar")), "ok");

    assert_eq!(uninstall(&h, app_item(&app, "com.apple.Foo")), "apple_app");
    assert_eq!(uninstall(&h, app_item(Path::new("/System/Applications/Calculator.app"), "com.apple.calculator")), "system");
    assert_eq!(uninstall(&h, app_item(&app, "dev.gleam.Gleam")), "self");
    assert_eq!(uninstall(&h, item(&app)), "no_bundle_id");
    assert_eq!(uninstall(&h, app_item(&app, "com.crowdstrike.falcon.App")), "vendor_uninstaller");

    let mut r = uninstall_req(&h, vec![app_item(&app, "com.example.Foo")]);
    r.self_bundle = Some(app.to_string_lossy().into_owned());
    assert_eq!(code(&policy::check(&r).unwrap()), "self");
    let mut r = uninstall_req(&h, vec![app_item(&app, "com.example.Foo")]);
    r.running_bundle_paths = Some(vec![app.to_string_lossy().into_owned()]);
    assert_eq!(code(&policy::check(&r).unwrap()), "running");
    let mut r = uninstall_req(&h, vec![app_item(&app, "com.example.Foo")]);
    r.running_bundle_ids = Some(vec!["com.example.foo".into()]);
    assert_eq!(code(&policy::check(&r).unwrap()), "running");

    let nested = app.join("Contents/Library/Helper.app");
    make_app(&nested);
    assert_eq!(uninstall(&h, app_item(&nested, "com.example.Foo.Helper")), "in_package");
    symlink(&app, h.p("Applications/Link.app")).unwrap();
    assert_eq!(uninstall(&h, app_item(&h.p("Applications/Link.app"), "com.example.Foo")), "outside_scope");
    write(&h.p("Applications/Fake.app"), 10);
    assert_eq!(uninstall(&h, app_item(&h.p("Applications/Fake.app"), "com.example.Fake")), "outside_scope");
}

#[test]
fn uninstall_read_only_parent_needs_admin() {
    let h = home("r2_needs_admin");
    let app = h.p("Applications/Foo.app");
    make_app(&app);
    fs::set_permissions(h.p("Applications"), fs::Permissions::from_mode(0o555)).unwrap();
    assert_eq!(uninstall(&h, app_item(&app, "com.example.Foo")), "needs_admin");
    fs::set_permissions(h.p("Applications"), fs::Permissions::from_mode(0o755)).unwrap();
    fs::set_permissions(&app, fs::Permissions::from_mode(0o555)).unwrap();
    assert_eq!(uninstall(&h, app_item(&app, "com.example.Foo")), "needs_admin");
}

#[test]
fn uninstall_outside_app_roots_refused() {
    let h = home("r2_app_roots");
    let app = h.p("Downloads/Foo.app");
    make_app(&app);
    assert_eq!(uninstall(&h, app_item(&app, "com.example.Foo")), "outside_scope");
    // 假家目录下不放行真正的 /Applications，传进来也不行。
    for roots in [None, Some(vec!["/Applications".to_string()]), Some(vec!["/".to_string()]), Some(vec!["/System/Applications".to_string()])] {
        let it = CheckItem { path: "/Applications/Whatever.app".into(), dev: Some(1), ino: Some(1), bundle_id: Some("com.example.Foo".into()), ..Default::default() };
        let mut r = h.req(Purpose::Uninstall, vec![it]);
        r.app_roots = roots;
        assert_eq!(code(&policy::check(&r).unwrap()), "outside_scope");
    }
    // 不给应用目录时用假家目录自己的 Applications。
    make_app(&h.p("Applications/Bar.app"));
    assert_eq!(h.one(Purpose::Uninstall, app_item(&h.p("Applications/Bar.app"), "com.example.Bar")), "ok");
}

#[test]
fn uninstall_notices_background_helper() {
    let h = home("r2_uninstall_helper");
    let app = h.p("Applications/Foo.app");
    make_app(&app);
    let helper = app.join("Contents/Library/LoginItems/Agent");
    fs::create_dir_all(helper.parent().unwrap()).unwrap();
    fs::copy("/bin/sleep", &helper).unwrap();
    // 助手还开着包里的一个大文件：停掉它之后就不算占用了。
    sparse(&app.join("Contents/Resources/model.bin"), 65 << 20);
    let big = fs::File::open(app.join("Contents/Resources/model.bin")).unwrap();
    let _k = Kill(Command::new(&helper).arg("60").stdin(Stdio::from(big)).spawn().unwrap());
    let check = || policy::check(&uninstall_req(&h, vec![app_item(&app, "com.example.Foo")])).unwrap();
    wait_until("Agent 在运行", || check().refused.first().is_some_and(|x| x.code == "running"));
    let r = check();
    assert_eq!(code(&r), "running");
    assert_eq!((r.refused[0].by.as_deref(), r.refused[0].reason.as_str()), (Some("Agent"), "它的后台程序 Agent 还在运行，请先退出"));
    // 它是启动项、卸载流程接着就会停掉它：放行。只在卸载里有效，而且只认这一个程序。
    let ask = |purpose: Purpose, stopping: &Path| {
        let mut r = uninstall_req(&h, vec![app_item(&app, "com.example.Foo")]);
        r.purpose = Some(purpose);
        r.stopping_programs = Some(vec![stopping.to_string_lossy().into_owned()]);
        code(&policy::check(&r).unwrap())
    };
    assert_eq!(ask(Purpose::Uninstall, &helper), "ok");
    assert_eq!(ask(Purpose::Files, &helper), "running");
    assert_eq!(ask(Purpose::Uninstall, &app.join("Contents/MacOS/Foo")), "running");
}

// ---------------------------------------------------------------- 残留、重置、启动项

#[test]
fn reset_refuses_bundle_and_agents() {
    let h = home("r2_reset");
    let app = h.p("Applications/Foo.app");
    make_app(&app);
    let agent = h.file("Library/LaunchAgents/com.example.Foo.plist");
    let cache = h.dir("Library/Caches/com.example.Foo");
    let prefs = h.file("Library/Preferences/com.example.Foo.plist");
    let of = |p: &Path| app_item(p, "com.example.Foo");
    assert_eq!(h.one(Purpose::Reset, of(&app)), "outside_scope");
    assert_eq!(h.one(Purpose::Reset, of(&agent)), "outside_scope");
    assert_eq!(h.one(Purpose::Reset, of(&cache)), "ok");
    assert_eq!(h.one(Purpose::Reset, of(&prefs)), "ok");
    // 应用在运行时，它的数据一样都不动。
    let mut r = h.req(Purpose::Reset, vec![of(&cache), of(&prefs)]);
    r.running_bundle_ids = Some(vec!["com.example.Foo".into()]);
    assert_eq!(policy::check(&r).unwrap().refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["running", "running"]);
}

#[test]
fn leftovers_only_in_listed_places() {
    let h = home("r2_leftover_scope");
    for (rel, want) in [
        ("Library/Application Support/com.example.Foo", "ok"),
        ("Library/Application Support/Google/Chrome", "ok"),
        ("Library/Cookies/com.example.Foo.binarycookies", "ok"),
        ("Library/LaunchAgents/com.example.Foo.plist", "ok"),
        ("Library/Cookies/Cookies.binarycookies", "outside_scope"),
        ("Library/Containers/com.example.Foo/Data", "outside_scope"),
        ("Library/Developer/com.example.Foo", "outside_scope"),
        ("Library/Preferences/com.apple.dock.plist", "protected"),
        ("Documents/com.example.Foo", "outside_scope"),
    ] {
        let p = if rel.ends_with(".plist") || rel.ends_with("cookies") { h.file(rel) } else { h.dir(rel) };
        assert_eq!(h.one(Purpose::Leftovers, app_item(&p, "com.example.Foo")), want, "{rel}");
    }
}

#[test]
fn orphans_and_agents_scope() {
    let h = home("r2_orphan_scope");
    let gone = h.dir("Library/Application Support/com.example.Gone");
    let cache = h.dir("Library/Caches/com.example.Gone");
    let named = h.dir("Library/Application Support/Gone");
    assert_eq!(h.one(Purpose::Orphans, item(&gone)), "ok");
    assert_eq!(h.one(Purpose::Orphans, item(&cache)), "outside_scope");
    assert_eq!(h.one(Purpose::Orphans, item(&named)), "outside_scope");
    let plist = h.file("Library/LaunchAgents/com.example.gone.plist");
    let other = h.file("Library/LaunchAgents/readme.txt");
    let mut r = h.req(Purpose::Agents, vec![item(&plist), item(&other), item(&gone)]);
    r.running_bundle_ids = Some(vec!["com.example.gone".into()]);
    let r = policy::check(&r).unwrap();
    assert_eq!(r.ok.len(), 1);
    assert_eq!(r.refused.iter().map(|x| x.code).collect::<Vec<_>>(), ["outside_scope", "outside_scope"]);
}

// ---------------------------------------------------------------- 重影、嵌套、警告

fn run_groups(h: &Home, items: Vec<CheckItem>, groups: Vec<Vec<KeepMember>>) -> CheckResult {
    let mut r = h.req(Purpose::Files, items);
    r.keep_groups = Some(groups);
    policy::check(&r).unwrap()
}

fn codes(r: &CheckResult) -> Vec<&'static str> {
    r.refused.iter().map(|x| x.code).collect()
}

#[test]
fn keep_one_refuses_whole_group() {
    let h = home("r2_keep");
    let (a, b, c) = (h.file("Documents/a.mov"), h.file("Downloads/b.mov"), h.file("Movies/set/c.mov"));
    let run = |items, groups| run_groups(&h, items, groups);
    let g = || vec![member(&a), member(&b), member(&c)];
    assert_eq!(run(vec![item(&b), item(&c)], vec![g()]).ok.len(), 2);
    let r = run(vec![item(&a), item(&b), item(&c)], vec![g()]);
    assert_eq!((r.ok.len(), codes(&r)), (0, vec!["keep_one"; 3]));
    // 留下的那份在另一个要移走的文件夹里面，等于没留。
    let r = run(vec![item(&a), item(&b), item(&h.p("Movies/set"))], vec![g()]);
    assert_eq!(codes(&r), ["keep_one", "keep_one"]);
    assert_eq!(r.ok.len(), 1, "文件夹本身不在组里，照常放行");
    // 换个大小写写法骗不过去。
    let odd = h.p("documents/A.mov");
    if fs::symlink_metadata(&odd).is_ok() {
        assert_eq!(codes(&run(vec![item(&odd), item(&b), item(&c)], vec![g()])), vec!["keep_one"; 3]);
    }
    // 一组出问题不连累另一组。
    let (d, e) = (h.file("Documents/d.mov"), h.file("Documents/e.mov"));
    let r = run(vec![item(&a), item(&b), item(&c), item(&d)], vec![g(), vec![member(&d), member(&e)]]);
    assert_eq!((r.ok.len(), codes(&r)), (1, vec!["keep_one"; 3]));
    // 留在废纸篓里的不算留下。
    let t = h.file(".Trash/t.mov");
    assert_eq!(codes(&run(vec![item(&d)], vec![vec![member(&d), member(&t)]])), ["keep_one"]);
}

#[test]
fn keeper_changed_refuses_group() {
    let h = home("r2_keeper");
    let (a, b, c) = (h.file("Documents/a.mov"), h.file("Downloads/b.mov"), h.file("Movies/c.mov"));
    let run = |items, groups| run_groups(&h, items, groups);
    let g = || vec![member(&a), member(&b), member(&c)];
    // 留下的那份内容变过，不再是同一份。
    let mut stale = g();
    stale[0].len += 1;
    assert_eq!(codes(&run(vec![item(&b), item(&c)], vec![stale])), ["keep_one", "keep_one"]);
    let mut gone = g();
    gone[0].path = h.p("Documents/none.mov").to_string_lossy().into_owned();
    assert_eq!(codes(&run(vec![item(&b), item(&c)], vec![gone])), ["keep_one", "keep_one"]);
    // 要移走的那份自己内容变过：它可能是新内容的唯一一份。
    let mut edited = g();
    edited[1].mtime -= 5;
    assert_eq!(codes(&run(vec![item(&b)], vec![edited])), ["changed"]);
}

#[test]
fn nested_selection_is_covered_once() {
    let h = home("r2_nested");
    let inner = h.file("Movies/trip/day1/a.mov");
    let top = h.p("Movies/trip");
    let r = h.check(Purpose::Files, vec![item(&inner), item(&top), item(&h.p("Movies/trip/day1")), item(&top)]);
    assert_eq!(r.ok.iter().map(|x| x.path.clone()).collect::<Vec<_>>(), [top.to_string_lossy()]);
    assert_eq!(r.covered.len(), 3);
    assert!(r.covered.iter().all(|c| c.by == top.to_string_lossy()));
    assert_eq!(r.refused, vec![]);
    // 上一级被拒绝时，里面的项自己算。
    let r = h.check(Purpose::Files, vec![item(&h.p("Movies")), item(&inner)]);
    assert_eq!((r.ok.len(), r.refused[0].code), (1, "standard_folder"));
}

#[test]
fn warnings_do_not_refuse() {
    let h = home("r2_warn");
    let cloud = h.file("Library/Mobile Documents/com~apple~CloudDocs/a.pdf");
    let data = h.dir("Library/Containers/com.example.Foo");
    let group = h.dir("Library/Group Containers/group.com.example.foo");
    let link = h.file("Documents/one.bin");
    fs::hard_link(&link, h.p("Documents/two.bin")).unwrap();
    let huge = CheckItem { files: Some(10_001), ..item(&h.dir("Projects/huge")) };
    let heavy = CheckItem { bytes: Some(50_000_000_001), ..item(&h.dir("Projects/heavy")) };
    let plain = h.file("Documents/plain.txt");
    let r = h.check(Purpose::Files, vec![item(&cloud), item(&data), item(&group), item(&link), huge, heavy, item(&plain)]);
    assert_eq!(r.refused, vec![]);
    let warns: Vec<_> = r.ok.iter().map(|x| x.warn.clone()).collect();
    assert_eq!(warns, [vec!["icloud"], vec!["app_data"], vec!["app_data"], vec!["hardlinked"], vec!["large_tree"], vec!["large_tree"], vec![]]);
}

#[test]
fn clones_of_the_keeper_are_flagged() {
    let h = home("r2_clone");
    let keep = h.p("Documents/keep.bin");
    write_seeded(&keep, 1 << 20, 1);
    let copy = h.p("Documents/copy.bin");
    if !Command::new("cp").arg("-c").arg(&keep).arg(&copy).status().unwrap().success() {
        return; // 卷不支持克隆
    }
    let real = h.p("Documents/real.bin");
    write_seeded(&real, 1 << 20, 1);
    let mut r = h.req(Purpose::Files, vec![item(&copy), item(&real)]);
    r.keep_groups = Some(vec![vec![member(&keep), member(&copy), member(&real)]]);
    let r = policy::check(&r).unwrap();
    assert_eq!(r.ok.iter().map(|x| x.warn.clone()).collect::<Vec<_>>(), [vec!["clone_shared"], vec![]]);
}

/// 两个一模一样的应用包也能只留一个。留下的那个里面变过、不见了，或者两个都选了，就都不动。
#[test]
fn package_groups_keep_one() {
    let h = home("ca_packages");
    let (a, b) = (h.p("Tools/Foo.app"), h.p("Downloads/Foo.app"));
    make_app(&a);
    make_app(&b);
    symlink("Contents/MacOS/Foo", a.join("link")).unwrap();
    symlink("Contents/MacOS/Foo", b.join("link")).unwrap();
    let group = || {
        let m = |p: &Path| KeepMember { len: 200, ..member(p) };
        vec![m(&a), m(&b)]
    };
    let ask = |items: Vec<CheckItem>, g: Vec<KeepMember>| {
        let mut r = h.req(Purpose::Files, items);
        r.keep_groups = Some(vec![g]);
        let r = policy::check(&r).unwrap();
        r.refused.first().map_or("ok", |x| x.code)
    };
    assert_eq!(ask(vec![item(&b)], group()), "ok");
    assert_eq!(ask(vec![item(&a), item(&b)], group()), "keep_one");
    let was = group();
    write(&a.join("Contents/MacOS/Foo"), 90);
    assert_eq!(ask(vec![item(&b)], was.clone()), "keep_one", "留下的那个里面变过，不能再当成一样的");
    write(&a.join("Contents/MacOS/Foo"), 100);
    assert_eq!(ask(vec![item(&b)], was.clone()), "ok");
    write(&b.join("Contents/Info.plist"), 1);
    assert_eq!(ask(vec![item(&b)], was.clone()), "changed", "要移的那个里面变过");
    fs::rename(&a, h.p("Tools/Bar.app")).unwrap();
    assert_eq!(ask(vec![item(&b)], was), "keep_one");
    // 普通文件夹不是一个整体，不能当成留下的那一份。
    let (c, d) = (h.dir("Documents/one"), h.dir("Documents/two"));
    assert_eq!(ask(vec![item(&d)], vec![KeepMember { len: 10, ..member(&c) }, KeepMember { len: 10, ..member(&d) }]), "keep_one");
}

// ---------------------------------------------------------------- 接口

extern "C" {
    fn gleam_trash_check(json: *const c_char) -> *mut c_char;
    fn gleam_string_free(s: *mut c_char);
}

fn call(v: &Value) -> Value {
    let c = CString::new(v.to_string()).unwrap();
    unsafe {
        let p = gleam_trash_check(c.as_ptr());
        let s = CStr::from_ptr(p).to_str().unwrap().to_string();
        gleam_string_free(p);
        serde_json::from_str(&s).unwrap()
    }
}

#[test]
fn json_round_trip_and_errors() {
    let h = home("r2_ffi");
    let f = h.file("Documents/a.pdf");
    let md = fs::metadata(&f).unwrap();
    let base = h.home.to_string_lossy().into_owned();
    // 和 Swift 端发来的一样：可选字段可能是 null，也可能没有。
    let out = call(&json!({"home": base, "purpose": "files", "keep_groups": null, "app_roots": null, "self_bundle": "/Applications/Gleam.app",
        "running_bundle_paths": [], "running_bundle_ids": [],
        "items": [{"path": f, "dev": md.dev(), "ino": md.ino(), "bytes": 4096, "files": null, "bundle_id": null},
                  {"path": format!("{base}/Library"), "dev": 1, "ino": 1}]}));
    assert_eq!(out["ok"][0]["path"], f.to_string_lossy().as_ref());
    assert_eq!(out["ok"][0]["warn"], json!([]));
    assert_eq!(out["refused"][0], json!({"path": format!("{base}/Library"), "code": "standard_folder", "reason": "这是系统自带的文件夹，只能移动里面的东西"}));
    assert_eq!(out["covered"], json!([]));
    assert!(call(&json!({"home": base, "items": []}))["error"].is_string(), "没有 purpose");
    assert!(call(&json!({"home": base, "purpose": "delete"}))["error"].is_string());
    assert!(call(&json!({"home": "/", "purpose": "files"}))["error"].is_string(), "家目录不属于当前用户");
}

/// 几千项放在一起核对要够快：确认表单是点了按钮之后才弹的。
#[test]
fn thousands_of_items_are_quick() {
    let h = home("r2_many");
    zero_files(&h.p("Documents/many"), 3000);
    let items: Vec<CheckItem> = (0..3000).map(|i| item(&h.p(&format!("Documents/many/f{i:05}")))).collect();
    let t = std::time::Instant::now();
    let r = h.check(Purpose::Files, items);
    let took = t.elapsed();
    assert_eq!(r.ok.len(), 3000);
    check_speed("核对 3000 项", took, 3000);
}

/// 空间树给每个节点算一次 actionable 位（十几万个节点）。
/// `cargo test --release --test policy -- --ignored --nocapture static_verdict_bench`
#[test]
#[ignore]
fn static_verdict_bench() {
    let home = b"/Users/demo";
    let paths: Vec<Vec<u8>> = (0..150_000)
        .map(|i| match i % 5 {
            0 => format!("/Users/demo/Projects/app-{}/node_modules/lib{i}/dist/index.js", i % 90),
            1 => format!("/Users/demo/Library/Application Support/Some App {}/data/{i}.db", i % 200),
            2 => format!("/Users/demo/Library/Containers/com.example.app{}/Data/Library/Caches/{i}", i % 300),
            3 => format!("/Users/demo/Movies/2024/trip {i}.mov"),
            _ => format!("/System/Volumes/Data/Users/demo/Documents/a/b/c/d/e/{i}.pdf"),
        })
        .map(String::into_bytes)
        .collect();
    for _ in 0..3 {
        let t = std::time::Instant::now();
        let n = paths.iter().filter(|p| policy::static_verdict(home, p)).count();
        println!("{n} of {} in {:.1} ms on one thread", paths.len(), t.elapsed().as_secs_f64() * 1000.0);
    }
}

// ---------------------------------------------------------------- 给 Swift 用的样例

const FIXTURE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/trash_check.json");

/// 各种用途的请求和结果，路径换成 /Users/demo，不带这台机器的信息。
fn fixture() -> Value {
    let h = home("r2_fixture_check");
    let it = |rel: &str, more: Value| {
        let p = h.p(rel);
        let md = fs::symlink_metadata(&p).ok();
        let mut v = json!({"path": p, "dev": md.as_ref().map_or(1, |m| m.dev()), "ino": md.as_ref().map_or(1, |m| m.ino())});
        v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        v
    };
    let none = json!({});
    h.file("Movies/Trip.mov");
    h.file("Movies/set/a.mov");
    h.dir("Projects/big");
    h.file("Library/Mobile Documents/com~apple~CloudDocs/计划.pdf");
    h.dir("Library/Containers/com.example.Demo");
    h.file(".ssh/id_ed25519");
    h.file("Pictures/Photos Library.photoslibrary/database/x");
    h.dir("Library/Containers/com.example.Running");
    make_app(&h.p("Applications/Demo.app"));
    make_app(&h.p("Applications/Running.app"));
    h.dir("Library/Caches/com.example.Demo");
    h.file("Library/Preferences/com.example.Demo.plist");
    h.file("Library/LaunchAgents/com.example.Demo.helper.plist");
    for n in ["a", "b", "c"] {
        h.file(&format!("Downloads/{n}.dmg"));
    }
    for f in ["out/frames/f_00001.png", "成片/片子-小样.mp4", "node_modules/remotion/index.js", ".git/HEAD"] {
        h.file(&format!("Projects/film/{f}"));
    }
    let running = json!({"running_bundle_paths": [h.p("Applications/Running.app")], "running_bundle_ids": ["com.example.Running"], "self_bundle": "/Applications/Gleam.app"});
    let ask = |purpose: &str, items: Vec<Value>, more: Value| {
        let mut req = json!({"home": h.home, "purpose": purpose, "items": items});
        req.as_object_mut().unwrap().extend(running.as_object().unwrap().clone());
        req.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        let out = call(&req);
        json!({"request": req, "result": out})
    };
    let demo = json!({"bundle_id": "com.example.Demo"});
    let group: Vec<Value> = ["a", "b", "c"].iter().map(|n| {
        let m = member(&h.p(&format!("Downloads/{n}.dmg")));
        json!({"path": m.path, "dev": m.dev, "ino": m.ino, "len": m.len, "mtime": m.mtime})
    }).collect();
    let dmg = |n: &str| it(&format!("Downloads/{n}.dmg"), none.clone());
    let roots = json!({"app_roots": [h.p("Applications")]});
    let mut v = json!({
        "files": ask("files", vec![
            it("Movies/Trip.mov", json!({"bytes": 4096})),
            it("Movies/set", none.clone()), it("Movies/set/a.mov", none.clone()),
            it("Projects/big", json!({"bytes": 60_000_000_000i64, "files": 250_000})),
            it("Library/Mobile Documents/com~apple~CloudDocs/计划.pdf", none.clone()),
            it("Library/Containers/com.example.Demo", none.clone()),
            it("Downloads", none.clone()), it("Documents/gone.pdf", none.clone()), it("Library/Caches", none.clone()), it(".ssh", none.clone()),
            it("Pictures/Photos Library.photoslibrary", none.clone()), it("Applications/Demo.app/Contents/MacOS", none.clone()),
            it("Library/Containers/com.example.Running", none.clone()),
        ], none.clone()),
        "uninstall": ask("uninstall", vec![it("Applications/Demo.app", demo.clone()), it("Applications/Running.app", json!({"bundle_id": "com.example.Running"}))], roots),
        "leftovers": ask("leftovers", vec![it("Library/Caches/com.example.Demo", demo.clone()), it("Library/Preferences/com.example.Demo.plist", demo.clone()),
            it("Library/LaunchAgents/com.example.Demo.helper.plist", demo.clone())], none.clone()),
        "reset": ask("reset", vec![it("Library/Caches/com.example.Demo", demo.clone()), it("Library/LaunchAgents/com.example.Demo.helper.plist", demo.clone())], none.clone()),
        "video": ask("video", vec![
            it("Projects/film/out/frames", json!({"files": 960, "bytes": 1_400_000_000i64})), it("Projects/film/成片/片子-小样.mp4", none.clone()),
            it("Projects/film/node_modules", none.clone()), it("Projects/film/.git", none.clone()), it("Projects", none.clone()),
            it("Library/Caches/com.example.Demo", none.clone()),
        ], none.clone()),
        "keep_groups_ok": ask("files", vec![dmg("b"), dmg("c")], json!({"keep_groups": [group.clone()]})),
        "keep_one": ask("files", vec![dmg("a"), dmg("b"), dmg("c")], json!({"keep_groups": [group]})),
        "reasons": policy::Refusal::ALL.iter().map(|r| (r.code().to_string(), json!(r.text(None)))).collect::<serde_json::Map<_, _>>(),
    });
    // 路径、设备号、inode 换成固定的样子。
    let s = v.to_string().replace(&*h.home.to_string_lossy(), "/Users/demo");
    v = serde_json::from_str(&s).unwrap();
    let mut seen: Vec<u64> = Vec::new();
    fn scrub(v: &mut Value, seen: &mut Vec<u64>) {
        match v {
            Value::Object(m) => {
                for (k, x) in m.iter_mut() {
                    match k.as_str() {
                        "dev" if x.as_u64() != Some(1) => *x = json!(16_777_234u64),
                        "ino" if x.as_u64() != Some(1) => {
                            let i = x.as_u64().unwrap();
                            let at = seen.iter().position(|&s| s == i).unwrap_or_else(|| {
                                seen.push(i);
                                seen.len() - 1
                            });
                            *x = json!(1000 + at);
                        }
                        "mtime" => *x = json!(1_797_900_000u64),
                        _ => scrub(x, seen),
                    }
                }
            }
            Value::Array(a) => a.iter_mut().for_each(|x| scrub(x, seen)),
            _ => {}
        }
    }
    scrub(&mut v, &mut seen);
    v
}

/// 重新生成：`cargo test --test policy --test apps -- --ignored write_fixtures`。
#[test]
#[ignore]
fn write_fixtures() {
    fs::write(FIXTURE, serde_json::to_string_pretty(&fixture()).unwrap() + "\n").unwrap();
}

/// 样例和现在的引擎说的一样，界面照着它写不会错。
#[test]
fn fixture_is_current() {
    let saved: Value = serde_json::from_str(&fs::read_to_string(FIXTURE).unwrap()).unwrap();
    let now = fixture();
    for (k, v) in now.as_object().unwrap() {
        assert_eq!(&saved[k], v, "trash_check.json 的 {k} 过期了：重新跑 write_fixtures");
    }
}

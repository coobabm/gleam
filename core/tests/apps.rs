//! 应用残留、无主残留和进程查找，全部在 `CARGO_TARGET_TMPDIR` 下的假家目录里跑。只查找，不移动。

#[path = "fakefs/mod.rs"]
mod fakefs;

use fakefs::*;
use gleam_core::apps::{self, LeftoversReport, LeftoversRequest, OrphansReport, OrphansRequest};
use gleam_core::policy::{self, CheckItem, CheckRequest, Purpose};
use gleam_core::procs;
use serde_json::{json, Value};
use std::ffi::{c_char, c_void, CStr, CString};
use std::fs;
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const UUID: &str = "0A1B2C3D-0000-1111-2222-333344445555";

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

impl Home {
    fn lib(&self, rel: &str) -> PathBuf {
        self.home.join("Library").join(rel)
    }

    /// 以 .plist / .binarycookies 结尾的造成文件，其余造成里面有一个文件的文件夹。
    fn put(&self, rel: &str) -> PathBuf {
        let p = self.lib(rel);
        if rel.ends_with(".plist") || rel.ends_with(".binarycookies") {
            write(&p, 100);
        } else {
            write(&p.join("data.bin"), 5000);
        }
        p
    }

    fn puts(&self, rels: &[&str]) {
        rels.iter().for_each(|r| {
            self.put(r);
        });
    }

    fn leftovers(&self, mut req: Value) -> LeftoversReport {
        req["home"] = json!(self.home);
        let req: LeftoversRequest = serde_json::from_value(req).unwrap();
        apps::leftovers(&req, &AtomicBool::new(false), &|_| {}).unwrap()
    }

    fn orphans(&self, mut req: Value) -> OrphansReport {
        req["home"] = json!(self.home);
        let req: OrphansRequest = serde_json::from_value(req).unwrap();
        apps::orphans(&req, &AtomicBool::new(false), &|_| {}).unwrap()
    }

    fn rel(&self, p: &str) -> String {
        p.strip_prefix(&*self.home.join("Library").to_string_lossy()).unwrap_or(p).trim_start_matches('/').to_string()
    }

    /// (相对路径, match, confidence, preselect, note)，按路径排序。
    fn rows(&self, r: &LeftoversReport, app: usize) -> Vec<(String, &'static str, &'static str, bool, String)> {
        let mut v: Vec<_> = r.apps[app]
            .items
            .iter()
            .map(|i| (self.rel(&i.path), i.matched, i.confidence, i.preselect, i.note.clone().unwrap_or_default()))
            .collect();
        v.sort();
        v
    }

    fn found(&self, r: &LeftoversReport, app: usize) -> Vec<String> {
        self.rows(r, app).into_iter().map(|x| x.0).collect()
    }

    fn groups(&self, r: &OrphansReport) -> Vec<(String, Vec<String>)> {
        let mut v: Vec<_> = r
            .orphans
            .iter()
            .map(|g| {
                let mut p: Vec<String> = g.items.iter().map(|i| self.rel(&i.path)).collect();
                p.sort();
                (g.bundle_id.clone(), p)
            })
            .collect();
        v.sort();
        v
    }
}

fn foo() -> Value {
    json!({"bundle_id": "com.example.Foo", "names": ["Foo Pro"], "path": "/Applications/Foo.app", "groups": []})
}

fn only(app: Value) -> Value {
    json!({"apps": [app.clone()], "installed": [app]})
}

fn sorted(v: &[&str]) -> Vec<String> {
    let mut v: Vec<String> = v.iter().map(|s| s.to_string()).collect();
    v.sort();
    v
}

// ---------------------------------------------------------------- 应用残留

#[test]
fn exact_and_prefix_matches() {
    let h = home("r2_apps_exact");
    let byhost = format!("Preferences/ByHost/com.example.Foo.{UUID}.plist");
    let all = [
        "Application Support/com.example.Foo",
        "Application Support/com.example.Foo.helper",
        "Caches/com.example.Foo",
        "Caches/com.example.Foo.ShipIt",
        "Containers/com.example.Foo",
        "Containers/com.example.Foo.FinderSync",
        "Preferences/com.example.Foo.plist",
        "Preferences/com.example.Foo.helper.plist",
        byhost.as_str(),
        "Saved Application State/com.example.Foo.savedState",
        "HTTPStorages/com.example.Foo",
        "HTTPStorages/com.example.Foo.binarycookies",
        "WebKit/com.example.Foo",
        "Cookies/com.example.Foo.binarycookies",
        "Logs/com.example.Foo",
        "Application Scripts/com.example.Foo",
        "LaunchAgents/com.example.Foo.helper.plist",
    ];
    h.puts(&all);
    // 启动项文件名可以随便起，认的是 label。
    h.puts(&["LaunchAgents/unrelated-name.plist", "LaunchAgents/com.other.plist"]);
    let mut req = only(foo());
    req["agents"] = json!([
        {"label": "com.example.Foo.helper", "plist": h.lib("LaunchAgents/com.example.Foo.helper.plist"), "program": "/usr/local/bin/foo-helper"},
        {"label": "example-updater", "plist": h.lib("LaunchAgents/unrelated-name.plist"), "program": "/Applications/Foo.app/Contents/MacOS/updater"},
        {"label": "com.other", "plist": h.lib("LaunchAgents/com.other.plist"), "program": "/usr/bin/true"},
    ]);
    let r = h.leftovers(req);
    let mut want = sorted(&all);
    want.push("LaunchAgents/unrelated-name.plist".into());
    want.sort();
    assert_eq!(h.found(&r, 0), want);
    for (p, m, c, pre, note) in h.rows(&r, 0) {
        assert_eq!((c, pre, note.as_str()), ("high", true, ""), "{p}");
        let expect = if p.starts_with("LaunchAgents") {
            "agent"
        } else if p.contains(".helper") || p.contains(".ShipIt") || p.contains(".FinderSync") {
            "prefix"
        } else {
            "exact"
        };
        assert_eq!(m, expect, "{p}");
    }
    let agent = r.apps[0].items.iter().find(|i| i.path.ends_with("unrelated-name.plist")).unwrap();
    assert_eq!((agent.kind, agent.label.as_deref()), ("launch_agent", Some("example-updater")));
    let md = fs::symlink_metadata(h.lib("Caches/com.example.Foo")).unwrap();
    let cache = r.apps[0].items.iter().find(|i| i.path.ends_with("Caches/com.example.Foo")).unwrap();
    assert_eq!((cache.kind, cache.dev, cache.ino, cache.files), ("cache", md.dev(), md.ino(), 1));
}

#[test]
fn boundary_not_matched() {
    let h = home("r2_apps_boundary");
    h.puts(&[
        "Caches/com.example.FooBar",
        "Caches/com.example.Foo-beta",
        "Preferences/com.example.FooBar.plist",
        "Application Support/xcom.example.Foo",
        "Application Support/com.example",
        "Saved Application State/com.example.FooBar.savedState",
        "Preferences/com.example.Foo.txt",
    ]);
    assert_eq!(h.found(&h.leftovers(only(foo())), 0), Vec::<String>::new());
}

#[test]
fn longer_installed_id_excluded() {
    let h = home("r2_apps_longer");
    h.puts(&["Caches/com.example.Foo", "Caches/com.example.Foo.pro", "Caches/com.example.Foo.pro.helper", "Caches/com.example.Foo.lite", "LaunchAgents/a.plist"]);
    let pro = json!({"bundle_id": "com.example.Foo.Pro", "names": ["Foo Plus"]});
    let agents = json!([{"label": "com.example.foo.pro.agent", "plist": h.lib("LaunchAgents/a.plist"), "program": "/usr/bin/true"}]);
    let r = h.leftovers(json!({"apps": [foo()], "installed": [foo(), pro.clone()], "agents": agents}));
    assert_eq!(h.found(&r, 0), sorted(&["Caches/com.example.Foo", "Caches/com.example.Foo.lite"]));
    // 两个一起查，各归各的。
    let r = h.leftovers(json!({"apps": [foo(), pro.clone()], "installed": [foo(), pro], "agents": agents}));
    assert_eq!(h.found(&r, 0), sorted(&["Caches/com.example.Foo", "Caches/com.example.Foo.lite"]));
    assert_eq!(h.found(&r, 1), sorted(&["Caches/com.example.Foo.pro", "Caches/com.example.Foo.pro.helper", "LaunchAgents/a.plist"]));
}

/// 同一产品的另一个版本（测试版、专业版）没装着，也可能是用户还要的：列出来，不预先勾。
#[test]
fn other_editions_are_only_a_maybe() {
    let h = home("r2_apps_editions");
    h.puts(&["Caches/com.example.Foo.beta", "Containers/com.example.Foo.Canary.helper", "Caches/com.example.Foo.helper"]);
    let r = h.leftovers(only(foo()));
    let rows: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, m, c, pre, _)| (p, m, c, pre)).collect();
    assert_eq!(
        rows,
        [
            ("Caches/com.example.Foo.beta".to_string(), "prefix", "medium", false),
            ("Caches/com.example.Foo.helper".to_string(), "prefix", "high", true),
            ("Containers/com.example.Foo.Canary.helper".to_string(), "prefix", "medium", false),
        ]
    );
}

#[test]
fn two_label_id_does_not_swallow_the_vendor() {
    let h = home("r2_apps_two_label");
    h.puts(&["Caches/md.notes", "Caches/md.notes.ShipIt", "Caches/md.notes.othertool"]);
    let r = h.leftovers(only(json!({"bundle_id": "md.notes", "names": []})));
    let rows: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, m, c, pre, _)| (p, m, c, pre)).collect();
    assert_eq!(
        rows,
        [
            ("Caches/md.notes".to_string(), "exact", "high", true),
            ("Caches/md.notes.ShipIt".to_string(), "prefix", "high", true),
            ("Caches/md.notes.othertool".to_string(), "prefix", "medium", false),
        ]
    );
}

#[test]
fn group_container_needs_entitlement_and_shared_with() {
    let h = home("r2_apps_groups");
    h.puts(&[
        "Group Containers/ABCDE12345.com.example.shared",
        "Group Containers/group.com.example.solo",
        "Group Containers/group.com.example.Foo",
        "Group Containers/group.com.apple.notes",
        "Application Scripts/ABCDE12345.com.example.shared",
        "Application Scripts/ABCDE12345.com.example.Foo.ext",
        "Application Scripts/ZZZZZ99999.com.example.Foo",
    ]);
    let mut a = foo();
    a["team_id"] = json!("ABCDE12345");
    a["groups"] = json!(["ABCDE12345.com.example.shared", "group.com.example.solo", "group.com.apple.notes"]);
    let bar = json!({"bundle_id": "com.example.Bar", "names": ["Bar"], "groups": ["ABCDE12345.com.example.shared"]});
    let r = h.leftovers(json!({"apps": [a.clone()], "installed": [a, bar]}));
    let shared = "shared_with:com.example.Bar";
    assert_eq!(
        h.rows(&r, 0),
        [
            ("Application Scripts/ABCDE12345.com.example.Foo.ext".into(), "prefix", "high", true, "".into()),
            ("Application Scripts/ABCDE12345.com.example.shared".into(), "group", "medium", false, shared.into()),
            ("Group Containers/ABCDE12345.com.example.shared".into(), "group", "medium", false, shared.into()),
            ("Group Containers/group.com.example.solo".into(), "group", "medium", false, "".into()),
        ] as [(String, &str, &str, bool, String); 4]
    );
}

#[test]
fn container_with_documents_unselected() {
    let h = home("r2_apps_docs");
    h.puts(&["Containers/com.example.Foo", "Containers/com.example.Foo.Share", "Containers/com.example.Foo.Empty", "Containers/com.example.Foo.Linked"]);
    write(&h.lib("Containers/com.example.Foo/Data/Documents/novel.txt"), 10);
    write(&h.lib("Containers/com.example.Foo.Empty/Data/Documents/.DS_Store"), 10);
    write(&h.home.join("Documents/mine.txt"), 10);
    fs::create_dir_all(h.lib("Containers/com.example.Foo.Linked/Data")).unwrap();
    symlink(h.home.join("Documents"), h.lib("Containers/com.example.Foo.Linked/Data/Documents")).unwrap();
    let r = h.leftovers(only(foo()));
    let got: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, _, _, pre, note)| (p, pre, note)).collect();
    assert_eq!(
        got,
        [
            ("Containers/com.example.Foo".to_string(), false, "has_documents".to_string()),
            ("Containers/com.example.Foo.Empty".to_string(), true, String::new()),
            ("Containers/com.example.Foo.Linked".to_string(), true, String::new()),
            ("Containers/com.example.Foo.Share".to_string(), true, String::new()),
        ]
    );
}

/// 没有沙盒的应用把用户的工程、文稿放在「应用支持」里：和容器里的「文稿」一样，不预先勾，说明原因。
#[test]
fn support_folder_with_user_work_unselected() {
    let h = home("r2_apps_work");
    let support = |id: &str, f: &str| write(&h.lib(&format!("Application Support/{id}/{f}")), 10);
    support("com.example.Foo", "Projects/我的小说.scriv/稿子.rtf");
    support("com.example.Foo.Desk", "记账.xlsx");
    support("com.example.Foo.Empty", "Documents/.DS_Store");
    support("com.example.Foo.Plain", "data.sqlite");
    support("com.example.Foo.Plain", "Cache/报告.pdf");
    support("com.example.Foo.Plain", "server.key");
    let r = h.leftovers(only(foo()));
    let got: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, _, _, pre, note)| (p, pre, note)).collect();
    let row = |p: &str, work: bool| (format!("Application Support/{p}"), !work, if work { "has_documents" } else { "" }.to_string());
    assert_eq!(got, [row("com.example.Foo", true), row("com.example.Foo.Desk", true), row("com.example.Foo.Empty", false), row("com.example.Foo.Plain", false)]);
}

#[test]
fn name_match_unselected_and_generic_ignored() {
    let h = home("r2_apps_names");
    h.puts(&[
        "Application Support/Foo Pro", "Application Support/foo pro x", "Logs/FOO PRO", "Caches/Foo Pro", "Application Support/Foo",
        "Application Support/Google/Chrome", "Application Support/Google/Chrome Beta", "Application Support/Google/GoogleUpdater",
        "Application Support/Code", "Application Support/AddressBook", "Application Support/微信",
    ]);
    let r = h.leftovers(only(foo()));
    // “Foo”只有三个字母，太短，不认。
    assert_eq!(
        h.rows(&r, 0),
        ["Application Support/Foo Pro", "Caches/Foo Pro", "Logs/FOO PRO"].map(|p| (p.to_string(), "name", "medium", false, String::new()))
    );
    let chrome = json!({"bundle_id": "com.google.Chrome", "names": ["Google Chrome", "Google"], "path": "/Applications/Google Chrome.app"});
    let r = h.leftovers(only(chrome.clone()));
    assert_eq!(h.found(&r, 0), ["Application Support/Google/Chrome"], "只要产品那一层，不要整个 Google");
    assert_eq!(h.rows(&r, 0)[0].1, "name");
    assert!(!h.rows(&r, 0)[0].3);
    // 名单里的通用名、系统名不认；登记过的特例认。
    let code = json!({"bundle_id": "com.acme.editor", "names": ["Code", "AddressBook"]});
    assert_eq!(h.found(&h.leftovers(only(code)), 0), Vec::<String>::new());
    let vscode = json!({"bundle_id": "com.microsoft.VSCode", "names": ["Code", "Visual Studio Code"]});
    assert_eq!(h.found(&h.leftovers(only(vscode)), 0), ["Application Support/Code"]);
    let wechat = json!({"bundle_id": "com.tencent.xinWeChat", "names": ["微信"]});
    assert_eq!(h.found(&h.leftovers(only(wechat)), 0), ["Application Support/微信"]);
    // 另一个装着的应用也叫这个名字：不算。
    let twin = json!({"bundle_id": "org.other.foopro", "names": ["Foo Pro"]});
    let r = h.leftovers(json!({"apps": [foo()], "installed": [foo(), twin]}));
    assert_eq!(h.found(&r, 0), Vec::<String>::new());
}

#[test]
fn second_copy_of_the_same_app_keeps_data() {
    let h = home("r2_apps_two_copies");
    h.puts(&["Caches/com.example.Foo", "Preferences/com.example.Foo.plist"]);
    let mut other = foo();
    other["path"] = json!("/Applications/Old/Foo.app");
    let r = h.leftovers(json!({"apps": [foo()], "installed": [foo(), other]}));
    assert!(h.rows(&r, 0).iter().all(|x| !x.3 && x.4 == "shared_with:com.example.Foo"), "{:?}", h.rows(&r, 0));
    // 指向同一个应用的符号链接不算另一份。
    let (real, link) = (h.home.join("Applications/Foo.app"), h.home.join("Applications/Alias.app"));
    write(&real.join("Contents/x"), 1);
    symlink(&real, &link).unwrap();
    let at = |p: &Path| json!({"bundle_id": "com.example.Foo", "names": [], "path": p});
    let r = h.leftovers(json!({"apps": [at(&real)], "installed": [at(&real), at(&link)]}));
    assert!(h.rows(&r, 0).iter().all(|x| x.3 && x.4.is_empty()), "{:?}", h.rows(&r, 0));
}

/// 应用已经被用户移走、只剩数据，但另一个文件夹里还有一份：清单里只有那一份，数据照样有人用。
#[test]
fn copy_elsewhere_keeps_data_of_a_removed_app() {
    let h = home("r2_apps_copy_elsewhere");
    h.puts(&["Caches/com.example.Foo", "Preferences/com.example.Foo.plist"]);
    let mut other = foo();
    other["path"] = json!(h.home.join("Downloads/Foo.app"));
    let r = h.leftovers(json!({"apps": [foo()], "installed": [other]}));
    assert!(h.rows(&r, 0).iter().all(|x| !x.3 && x.4 == "shared_with:com.example.Foo"), "{:?}", h.rows(&r, 0));
    // 清单里只有它自己，或者只有一条不带路径的：不算另一份。
    for own in [foo(), json!({"bundle_id": "com.example.Foo"})] {
        let r = h.leftovers(json!({"apps": [foo()], "installed": [own]}));
        assert!(h.rows(&r, 0).iter().all(|x| x.3 && x.4.is_empty()), "{:?}", h.rows(&r, 0));
    }
}

#[test]
fn embedded_helper_ids_belong_to_the_app() {
    let h = home("r2_apps_embedded");
    h.puts(&["Containers/net.acme.sync", "Caches/net.acme.shared"]);
    let mut a = foo();
    a["embedded_ids"] = json!(["net.acme.sync", "net.acme.shared"]);
    let other = json!({"bundle_id": "com.example.Bar", "embedded_ids": ["net.acme.shared"]});
    let r = h.leftovers(json!({"apps": [a.clone()], "installed": [a, other]}));
    let got: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, m, _, pre, note)| (p, m, pre, note)).collect();
    assert_eq!(got[0], ("Caches/net.acme.shared".into(), "exact", false, "shared_with:com.example.Bar".into()));
    assert_eq!(got[1], ("Containers/net.acme.sync".into(), "exact", true, "".into()));
}

#[test]
fn agent_of_another_app_is_only_a_maybe() {
    let h = home("r2_apps_agent_elsewhere");
    h.puts(&["LaunchAgents/a.plist"]);
    let mut req = only(foo());
    req["agents"] = json!([
        {"label": "com.example.Foo.bridge", "plist": h.lib("LaunchAgents/a.plist"), "program": "/Applications/Other.app/Contents/MacOS/x"},
        {"label": "com.example.Foo", "plist": "/Library/LaunchAgents/com.example.Foo.plist", "program": "/Applications/Foo.app/x"},
        {"label": "com.example.Foo.d", "plist": "/Library/LaunchDaemons/com.example.Foo.d.plist", "program": null},
        {"label": "", "plist": h.lib("LaunchAgents/none.plist")},
        {"label": "com.apple.x", "plist": h.lib("LaunchAgents/a.plist"), "program": "/Applications/Foo.app/x"},
    ]);
    let r = h.leftovers(req);
    assert_eq!(h.rows(&r, 0), [("LaunchAgents/a.plist".to_string(), "agent", "medium", false, String::new())]);
    let ro: Vec<_> = r.apps[0].readonly.iter().map(|x| (x.path.as_str(), x.reason, x.kind)).collect();
    assert_eq!(ro, [("/Library/LaunchAgents/com.example.Foo.plist", "admin", "launch_agent"), ("/Library/LaunchDaemons/com.example.Foo.d.plist", "admin", "launch_daemon")]);
}

#[test]
fn system_library_is_listed_read_only() {
    let h = home("r2_apps_system");
    let sys = h.base.join("SystemLibrary");
    for p in ["Application Support/com.example.Foo/x", "Application Support/Foo Pro/x", "Application Support/Other/x", "PrivilegedHelperTools/com.example.Foo.helper", "LaunchDaemons/com.example.Foo.helper.plist"] {
        write(&sys.join(p), 10);
    }
    let mut req = only(foo());
    req["system_library"] = json!(sys);
    let r = h.leftovers(req);
    assert!(r.apps[0].items.is_empty());
    let mut got: Vec<_> = r.apps[0].readonly.iter().map(|x| (x.path.strip_prefix(&*sys.to_string_lossy()).unwrap().to_string(), x.kind)).collect();
    got.sort();
    assert_eq!(got, [
        ("/Application Support/Foo Pro".to_string(), "support"), ("/Application Support/com.example.Foo".to_string(), "support"),
        ("/LaunchDaemons/com.example.Foo.helper.plist".to_string(), "launch_daemon"), ("/PrivilegedHelperTools/com.example.Foo.helper".to_string(), "helper_tool"),
    ]);
}

#[test]
fn never_com_apple() {
    let h = home("r2_apps_apple");
    h.puts(&["Caches/com.apple.Foo", "Preferences/com.apple.Foo.plist", "Group Containers/group.com.apple.foo", "Containers/com.apple.Foo"]);
    let apple = json!({"bundle_id": "com.apple.Foo", "names": ["Foo Thing"], "groups": ["group.com.apple.foo"]});
    let r = h.leftovers(only(apple));
    assert_eq!((r.apps.len(), r.apps[0].items.len()), (1, 0));
    // 写错的、只有一段的 id 也不会匹配到什么。
    for id in ["com", "", "com.", "*", "com.apple"] {
        assert_eq!(h.leftovers(only(json!({"bundle_id": id, "names": []}))).apps[0].items.len(), 0, "{id:?}");
    }
    let third = json!({"bundle_id": "com.example.Foo", "names": [], "groups": ["group.com.apple.foo"], "embedded_ids": ["com.apple.Foo"]});
    assert_eq!(h.leftovers(only(third)).apps[0].items.len(), 0);
}

#[test]
fn symlink_leftover_counts_link_only() {
    let h = home("r2_apps_symlink");
    let big = h.base.join("elsewhere");
    write(&big.join("big.bin"), 3 << 20);
    fs::create_dir_all(h.lib("Application Support")).unwrap();
    symlink(&big, h.lib("Application Support/com.example.Foo")).unwrap();
    let r = h.leftovers(only(foo()));
    assert_eq!(r.apps[0].items.len(), 1);
    assert!(r.apps[0].items[0].bytes < 8192, "{}", r.apps[0].items[0].bytes);
}

#[test]
fn returns_on_disk_case() {
    let h = home("r2_apps_case");
    h.puts(&["Caches/COM.Example.foo", "Preferences/com.EXAMPLE.Foo.plist"]);
    assert_eq!(h.found(&h.leftovers(only(foo())), 0), ["Caches/COM.Example.foo", "Preferences/com.EXAMPLE.Foo.plist"]);
}

#[test]
fn sizes_match_du() {
    let h = home("r2_apps_du");
    let d = h.lib("Application Support/com.example.Foo");
    for i in 0..40 {
        write_seeded(&d.join(format!("d{}/f{i}", i % 4)), 1000 + i * 7000, i as u8);
    }
    fs::hard_link(d.join("d0/f0"), d.join("d1/again")).unwrap();
    let r = h.leftovers(only(foo()));
    assert_eq!(r.apps[0].items[0].bytes, du_k(&d) * 1024);
    assert_eq!(r.apps[0].bytes, r.apps[0].items[0].bytes);
}

#[test]
fn without_full_disk_access_containers_are_not_entered() {
    let h = home("r2_apps_nofda");
    h.puts(&["Containers/com.example.Foo", "Caches/com.example.Foo"]);
    let mut req = only(foo());
    req["fda"] = json!(false);
    let r = h.leftovers(req);
    assert!(!r.fda);
    let c = r.apps[0].items.iter().find(|i| i.kind == "container").unwrap();
    assert_eq!((c.bytes, c.preselect, c.note.as_deref()), (0, false, Some("needs_fda")));
    assert!(r.apps[0].items.iter().find(|i| i.kind == "cache").unwrap().bytes > 0);
}

#[test]
fn password_vault_is_not_preselected() {
    let h = home("r2_apps_vault");
    h.puts(&["Application Support/com.example.keepassx", "Caches/com.example.keepassx"]);
    let r = h.leftovers(only(json!({"bundle_id": "com.example.keepassx", "names": []})));
    let got: Vec<_> = h.rows(&r, 0).into_iter().map(|(p, _, _, pre, note)| (p, pre, note)).collect();
    assert_eq!(got, [("Application Support/com.example.keepassx".to_string(), false, "has_secrets".to_string()), ("Caches/com.example.keepassx".to_string(), true, String::new())]);
}

/// 找出来的每一项，移动前的核对都认；位置表是同一份。
#[test]
fn everything_found_passes_the_policy() {
    let h = home("r2_apps_policy");
    let byhost = format!("Preferences/ByHost/com.example.Foo.{UUID}.plist");
    h.puts(&[
        "Application Support/com.example.Foo", "Application Support/Foo Pro", "Caches/com.example.Foo.ShipIt", "Logs/Foo Pro", &byhost,
        "Containers/com.example.Foo", "Group Containers/group.com.example.x", "Cookies/com.example.Foo.binarycookies", "LaunchAgents/com.example.Foo.plist",
        "Application Support/example/Foo Pro",
    ]);
    let mut a = foo();
    a["groups"] = json!(["group.com.example.x"]);
    let mut req = only(a);
    req["agents"] = json!([{"label": "com.example.Foo", "plist": h.lib("LaunchAgents/com.example.Foo.plist"), "program": "/Applications/Foo.app/x"}]);
    let r = h.leftovers(req);
    assert!(r.apps[0].items.len() >= 9, "{:?}", h.found(&r, 0));
    let items: Vec<CheckItem> = r.apps[0]
        .items
        .iter()
        .map(|i| CheckItem { path: i.path.clone(), dev: Some(i.dev as i64), ino: Some(i.ino), bundle_id: Some("com.example.Foo".into()), ..Default::default() })
        .collect();
    let n = items.len();
    let c = policy::check(&CheckRequest { home: Some(h.home.to_string_lossy().into_owned()), purpose: Some(Purpose::Leftovers), items, ..Default::default() }).unwrap();
    assert_eq!((c.ok.len(), c.refused), (n, vec![]));
}

// ---------------------------------------------------------------- 无主残留

fn installed() -> Value {
    json!({"installed_ids": ["com.example.Demo"], "running_ids": [], "agents": []})
}

fn age(p: &Path, days: i64) {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    fn walk(p: &Path, t: i64) {
        if fs::symlink_metadata(p).unwrap().is_dir() {
            for e in fs::read_dir(p).unwrap() {
                walk(&e.unwrap().path(), t);
            }
        }
        set_mtime(p, t);
    }
    walk(p, now - days * 86_400);
}

#[test]
fn orphans_excludes_installed_prefix_and_extension() {
    let h = home("r2_orphans_known");
    h.puts(&[
        "Preferences/com.example.Demo.plist", "Preferences/com.example.demo.helper.plist", "Preferences/com.example.Suite.plist",
        "Preferences/com.example.Running.plist", "Preferences/com.example.Tool.plist", "Preferences/com.example.Gone.plist",
        "Preferences/com.example.DemoTwo.plist",
    ]);
    let r = h.orphans(json!({
        "installed_ids": ["com.example.Demo", "com.example.Suite.Writer"],
        "running_ids": ["com.example.Running"],
        "agents": [{"label": "com.example.Tool.agent", "plist": "/x", "program": "/usr/bin/true"}],
    }));
    assert!(r.complete);
    let ids: Vec<String> = h.groups(&r).into_iter().map(|g| g.0).collect();
    assert_eq!(ids, ["com.example.DemoTwo", "com.example.Gone"]);
}

#[test]
fn orphans_ignores_non_dns_names_and_com_apple() {
    let h = home("r2_orphans_names");
    h.puts(&[
        "Application Support/Gone App", "Preferences/Gone.plist", "Preferences/com.gone.plist", "Preferences/com.apple.gone.plist",
        "Preferences/com.example.with space.plist", "Preferences/com.example.under_score.plist", "Preferences/com.example.中文.plist",
        "Application Scripts/group.com.example.gone", "Application Scripts/ABCDE12345.com.example.gone", "Preferences/dev.gleam.Gleam.plist",
        "Preferences/systemgroup.com.example.x.plist", "Application Support/0A1B2C3D-0000-1111-2222-333344445555",
    ]);
    for d in fs::read_dir(h.lib("Application Support")).unwrap() {
        write(&d.unwrap().path().join("big"), 2 << 20);
    }
    assert_eq!(h.groups(&h.orphans(installed())), vec![]);
}

#[test]
fn orphans_groups_byhost_and_savedstate_under_one_id() {
    let h = home("r2_orphans_groups");
    let byhost = format!("Preferences/ByHost/com.example.Gone.{UUID}.plist");
    let all = [
        "Application Support/com.example.Gone", "Containers/com.example.Gone", "Saved Application State/com.example.Gone.savedState",
        "Cookies/com.example.Gone.binarycookies", "HTTPStorages/com.example.gone.binarycookies", "Preferences/com.example.Gone.plist",
        "Preferences/com.example.Gone.ShipIt.plist", &byhost, "WebKit/com.example.Gone", "Application Scripts/com.example.Gone",
    ];
    h.puts(&all);
    write(&h.lib("Containers/com.example.Gone/Data/big"), 3 << 20);
    let r = h.orphans(installed());
    assert_eq!(h.groups(&r), [("com.example.Gone".to_string(), sorted(&all))]);
    let g = &r.orphans[0];
    assert_eq!(g.bytes, g.items.iter().map(|i| i.bytes).sum::<u64>());
    assert_eq!(g.items[0].kind, "container", "大的排前面");
    let md = fs::symlink_metadata(&g.items[0].path).unwrap();
    assert_eq!((g.items[0].dev, g.items[0].ino), (md.dev(), md.ino()));
}

#[test]
fn orphans_never_caches_logs_group_containers() {
    let h = home("r2_orphans_places");
    h.puts(&["Caches/com.example.Gone", "Logs/com.example.Gone", "Group Containers/com.example.gone.group", "Developer/com.example.Gone", "Keychains/com.example.Gone"]);
    for p in ["Caches/com.example.Gone", "Logs/com.example.Gone", "Group Containers/com.example.gone.group"] {
        write(&h.lib(p).join("big"), 2 << 20);
    }
    assert_eq!(h.groups(&h.orphans(installed())), vec![]);
}

#[test]
fn orphans_sdk_denylist() {
    let h = home("r2_orphans_sdk");
    h.puts(&[
        "Preferences/org.sparkle-project.Sparkle.plist", "Preferences/com.crashlytics.data.plist", "Preferences/io.sentry.x.plist",
        "Preferences/com.microsoft.autoupdate2.plist", "Preferences/com.google.Keystone.Agent.plist", "Preferences/com.adobe.crashreporter.plist",
        "Preferences/com.example.1password-helper.plist", "Preferences/net.vendor.old.plist", "Preferences/net.other.old.plist",
    ]);
    let r = h.orphans(json!({"installed_ids": ["net.vendor.new"]}));
    assert_eq!(h.groups(&r).into_iter().map(|g| g.0).collect::<Vec<_>>(), ["net.other.old"]);
    // 同一厂商还装着别的应用、像密码管理器的：不列，只报个数。
    assert_eq!((r.hidden.sdk, r.hidden.vendor, r.hidden.sensitive), (6, 1, 1));
}

#[test]
fn orphans_recent_flag() {
    let h = home("r2_orphans_recent");
    let (old, new, inner) = (h.put("Preferences/com.example.Old.plist"), h.put("Preferences/com.example.New.plist"), h.put("Application Support/com.example.Inner"));
    write(&inner.join("big"), 2 << 20);
    age(&old, 40);
    age(&new, 3);
    age(&inner, 400);
    let r = h.orphans(installed());
    let recent = |r: &OrphansReport| r.orphans.iter().map(|g| (g.bundle_id.clone(), g.recent)).collect::<std::collections::BTreeMap<_, _>>();
    assert_eq!(recent(&r), [("com.example.Inner".to_string(), false), ("com.example.New".to_string(), true), ("com.example.Old".to_string(), false)].into());
    // 文件夹自己很旧，里面有刚改过的文件：算最近用过。
    fs::write(inner.join("data.bin"), b"now").unwrap();
    age(&inner.join("big"), 400);
    set_mtime(&inner, 1_600_000_000);
    assert!(recent(&h.orphans(installed()))["com.example.Inner"]);
}

/// 真机上见过的：Unity 工程、JetBrains、测试程序留下的设置文件，名字有三段但不是应用的 id。
#[test]
fn orphans_need_a_domain_and_merge_uuid_tails() {
    let h = home("r2_orphans_domain");
    let (a, b) = (UUID, "9F9F9F9F-0000-1111-2222-333344445555");
    h.puts(&[
        "Preferences/unity.DefaultCompany.game.plist", "Preferences/jetbrains.iu.253.plist", "Preferences/GUI.for.Thing.plist",
        &format!("Preferences/auth.tests.{a}.plist"), &format!("Preferences/com.acme.tests.{a}.plist"), &format!("Preferences/com.acme.tests.{b}.plist"),
        "LaunchAgents/brew.plist",
    ]);
    // 启动项的程序确实不在了，不要求像域名。
    let r = h.orphans(json!({"installed_ids": ["com.example.Demo"],
        "agents": [{"label": "homebrew.mxcl.gone", "plist": h.lib("LaunchAgents/brew.plist"), "program": "/usr/local/nowhere/gone"}]}));
    assert_eq!(h.groups(&r), [
        ("com.acme.tests".to_string(), sorted(&[&format!("Preferences/com.acme.tests.{a}.plist"), &format!("Preferences/com.acme.tests.{b}.plist")])),
        ("homebrew.mxcl.gone".to_string(), vec!["LaunchAgents/brew.plist".to_string()]),
    ]);
    assert_eq!(r.hidden.unclear, 4);
}

#[test]
fn orphans_small_groups_hidden_unless_settings() {
    let h = home("r2_orphans_small");
    h.puts(&["WebKit/com.example.Tiny", "Preferences/com.example.Pref.plist"]);
    let r = h.orphans(installed());
    assert_eq!(h.groups(&r), [("com.example.Pref".to_string(), vec!["Preferences/com.example.Pref.plist".to_string()])]);
    assert_eq!(r.hidden.small, 1);
    // 动手之前再对照时很小的组也列：不列就会被当成「又有主人了」。
    let mut again = installed();
    again["keep_small"] = json!(true);
    let r = h.orphans(again);
    assert_eq!((r.orphans.len(), r.hidden.small), (2, 0));
}

#[test]
fn orphan_agents_only_when_program_is_really_missing() {
    let h = home("r2_orphans_agents");
    h.puts(&["LaunchAgents/gone.plist", "LaunchAgents/alive.plist", "LaunchAgents/rel.plist", "LaunchAgents/disk.plist", "LaunchAgents/none.plist",
        "Preferences/com.example.alive.plist", "Preferences/com.example.disk.plist"]);
    let a = |label: &str, f: &str, program: Value| json!({"label": label, "plist": h.lib(&format!("LaunchAgents/{f}.plist")), "program": program});
    let r = h.orphans(json!({"installed_ids": ["com.example.Demo"], "agents": [
        a("com.example.gone", "gone", json!("/usr/local/nowhere/gone")),
        a("com.example.alive", "alive", json!("/usr/bin/true")),
        a("com.example.rel", "rel", json!("python3")),
        a("com.example.disk", "disk", json!("/Volumes/NotMountedNow-r2/tool")),
        a("com.example.none", "none", Value::Null),
        {"label": "com.example.sys", "plist": "/Library/LaunchAgents/com.example.sys.plist", "program": "/usr/local/nowhere/x"},
    ]}));
    assert_eq!(h.groups(&r), [("com.example.gone".to_string(), vec!["LaunchAgents/gone.plist".to_string()])]);
    assert_eq!(r.orphans[0].items[0].label.as_deref(), Some("com.example.gone"));
}

#[test]
fn orphans_fail_closed_and_respect_access() {
    let h = home("r2_orphans_closed");
    h.puts(&["Preferences/com.example.Gone.plist", "Containers/com.example.Boxed"]);
    write(&h.lib("Containers/com.example.Boxed/big"), 2 << 20);
    for req in [json!({"installed_ids": []}), json!({"installed_ids": ["", "x"]}), json!({"installed_ids": ["com.example.Demo"], "complete": false})] {
        let r = h.orphans(req);
        assert!(!r.complete && r.orphans.is_empty() && r.reason.is_some());
    }
    let r = h.orphans(json!({"installed_ids": ["com.example.Demo"], "fda": false}));
    assert_eq!(h.groups(&r).into_iter().map(|g| g.0).collect::<Vec<_>>(), ["com.example.Gone"], "没有权限时不看沙盒容器");
    fs::set_permissions(h.lib("Containers"), fs::Permissions::from_mode(0o000)).unwrap();
    let r = h.orphans(installed());
    assert_eq!(r.denied, [h.lib("Containers").to_string_lossy()]);
    assert_eq!(r.orphans.len(), 1);
}

#[test]
fn symlinked_leftover_is_not_an_orphan() {
    let h = home("r2_orphans_link");
    let big = h.base.join("elsewhere");
    write(&big.join("big.bin"), 3 << 20);
    fs::create_dir_all(h.lib("Application Support")).unwrap();
    symlink(&big, h.lib("Application Support/com.example.Gone")).unwrap();
    assert_eq!(h.groups(&h.orphans(installed())), vec![]);
}

/// 有大扫描在跑的时候，看一个应用的残留、弹确认表单都不能跟着等：
/// `cargo test --release --test apps -- --ignored --nocapture not_starved`
#[test]
#[ignore]
fn not_starved_by_a_running_scan() {
    use std::sync::atomic::Ordering;
    use std::time::Instant;
    let tree = tree_200k();
    let h = home("r2_apps_starve");
    h.puts(&["Caches/com.example.Foo", "Application Support/com.example.Foo"]);
    let file = h.home.join("Documents/a");
    write(&file, 10);
    let stop = AtomicBool::new(false);
    let ask = |label: &str| {
        for _ in 0..3 {
            let t = Instant::now();
            assert_eq!(h.leftovers(only(foo())).apps[0].items.len(), 2);
            let a = t.elapsed();
            let t = Instant::now();
            let md = fs::metadata(&file).unwrap();
            let items = vec![CheckItem { path: file.to_string_lossy().into(), dev: Some(md.dev() as i64), ino: Some(md.ino()), ..Default::default() },
                CheckItem { path: h.home.join("Documents").to_string_lossy().into(), dev: Some(1), ino: Some(1), ..Default::default() }];
            policy::check(&CheckRequest { home: Some(h.home.to_string_lossy().into()), purpose: Some(Purpose::Files), items, ..Default::default() }).unwrap();
            println!("{label}: leftovers {:.1} ms, check {:.1} ms", a.as_secs_f64() * 1000.0, t.elapsed().as_secs_f64() * 1000.0);
        }
    };
    ask("idle");
    std::thread::scope(|s| {
        s.spawn(|| {
            let paths = vec![tree.clone()];
            while !stop.load(Ordering::Relaxed) {
                gleam_core::walk::measure(&paths, &stop, &|_, _| {});
            }
        });
        std::thread::sleep(Duration::from_millis(100));
        ask("scanning");
        stop.store(true, Ordering::Relaxed);
    });
}

// ---------------------------------------------------------------- 进程

struct Kill(Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn procs_finds_exec_under_bundle() {
    let h = home("r2_procs");
    let exe = h.base.join("Apps/Foo.app/Contents/MacOS/Foo");
    fs::create_dir_all(exe.parent().unwrap()).unwrap();
    fs::copy("/bin/sleep", &exe).unwrap();
    fs::create_dir_all(h.base.join("Apps/Foo.app2")).unwrap();
    let file = h.base.join("open me.txt");
    write(&file, 10);
    let k = Kill(Command::new(&exe).arg("60").stdin(Stdio::from(fs::File::open(&file).unwrap())).spawn().unwrap());
    let pid = k.0.id() as i32;
    let ask = |v: Value| procs::run(&serde_json::from_value(v).unwrap()).procs;
    wait_until("Foo 在运行", || !ask(json!({"under": [h.base.join("Apps/Foo.app")]})).is_empty());

    let r = ask(json!({"under": [h.base.join("Apps/Foo.app2"), h.base.join("Apps/Foo.app")]}));
    assert_eq!(r.len(), 1, "{r:?}");
    assert_eq!((r[0].pid, r[0].name.as_str(), r[0].display.as_str()), (pid, "Foo", "Foo"));
    assert_eq!(r[0].path, exe.to_string_lossy());
    assert_eq!(r[0].matched, h.base.join("Apps/Foo.app").to_string_lossy());

    let r = ask(json!({"open": [file, h.base.join("missing")]}));
    assert_eq!(r.len(), 1, "{r:?}");
    assert_eq!((r[0].pid, r[0].file.as_deref()), (pid, Some(&*file.to_string_lossy())));
    // 文件夹：里面有文件开着就算。
    let r = ask(json!({"open": [h.base]}));
    assert!(r.iter().any(|p| p.pid == pid), "{r:?}");
    assert_eq!(ask(json!({"under": ["relative", ""], "open": null})), vec![]);
    drop(k);
    assert_eq!(ask(json!({"under": [h.base.join("Apps/Foo.app")]})), vec![]);
}

// ---------------------------------------------------------------- C 接口

type Cb = Option<extern "C" fn(*mut c_void, *const c_char)>;

extern "C" {
    fn gleam_app_leftovers(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_orphans(json: *const c_char, cb: Cb, ctx: *mut c_void) -> *mut c_char;
    fn gleam_procs(json: *const c_char) -> *mut c_char;
    fn gleam_job_begin() -> u64;
    fn gleam_job_cancel(job: u64);
    fn gleam_string_free(s: *mut c_char);
}

extern "C" fn collect(ctx: *mut c_void, json: *const c_char) {
    let v = unsafe { &*(ctx as *const Mutex<Vec<Value>>) };
    v.lock().unwrap().push(serde_json::from_str(unsafe { CStr::from_ptr(json) }.to_str().unwrap()).unwrap());
}

fn take(p: *mut c_char) -> Value {
    let v = serde_json::from_str(unsafe { CStr::from_ptr(p) }.to_str().unwrap()).unwrap();
    unsafe { gleam_string_free(p) };
    v
}

fn call(f: unsafe extern "C" fn(*const c_char, Cb, *mut c_void) -> *mut c_char, req: &Value) -> (Value, Vec<Value>) {
    let events: Mutex<Vec<Value>> = Mutex::new(Vec::new());
    let c = CString::new(req.to_string()).unwrap();
    let out = take(unsafe { f(c.as_ptr(), Some(collect), &events as *const _ as *mut c_void) });
    (out, events.into_inner().unwrap())
}

#[test]
fn c_interface_streams_per_app_and_cancels() {
    let h = home("r2_apps_ffi");
    h.puts(&["Caches/com.example.Foo", "Caches/com.example.Bar", "Preferences/com.example.Gone.plist"]);
    let bar = json!({"bundle_id": "com.example.Bar", "names": ["Bar"], "path": "/Applications/Bar.app", "team_id": null, "groups": []});
    let none = json!({"bundle_id": "com.example.None", "names": [], "path": "/Applications/None.app", "groups": []});
    let mut req = json!({"home": h.home, "job": unsafe { gleam_job_begin() }, "apps": [foo(), bar, none], "installed": [foo()], "agents": []});
    let (out, events) = call(gleam_app_leftovers, &req);
    assert_eq!(out["apps"].as_array().unwrap().len(), 3);
    assert_eq!(out["cancelled"], false);
    // 每个应用发一次，内容和最终结果一致。
    let mut idx: Vec<u64> = events.iter().filter(|e| e["type"] == "app_leftovers").map(|e| e["index"].as_u64().unwrap()).collect();
    idx.sort();
    assert_eq!(idx, [0, 1, 2]);
    for e in &events {
        assert_eq!(e["app"], out["apps"][e["index"].as_u64().unwrap() as usize]);
    }
    let job = unsafe { gleam_job_begin() };
    unsafe { gleam_job_cancel(job) };
    req["job"] = json!(job);
    let (out, events) = call(gleam_app_leftovers, &req);
    assert_eq!((out["cancelled"].as_bool(), events.len()), (Some(true), 0));

    let mut req = json!({"home": h.home, "job": unsafe { gleam_job_begin() }, "installed_ids": ["com.example.Demo"], "running_ids": [], "agents": []});
    let (out, _) = call(gleam_orphans, &req);
    assert_eq!(out["orphans"][0]["bundle_id"], "com.example.Gone");
    assert_eq!(out["complete"], true);
    req["job"] = json!(job);
    let (out, _) = call(gleam_orphans, &req);
    assert_eq!((out["cancelled"].as_bool(), out["orphans"].as_array().unwrap().len()), (Some(true), 0));

    let c = CString::new(json!({"under": [h.home]}).to_string()).unwrap();
    assert_eq!(take(unsafe { gleam_procs(c.as_ptr()) }), json!({"procs": []}));
    assert!(call(gleam_orphans, &json!({"home": "/"})).0["error"].is_string());
    assert!(call(gleam_app_leftovers, &json!({"home": h.home, "apps": 3})).0["error"].is_string());
}

// ---------------------------------------------------------------- 给 Swift 用的样例

fn fixture_path(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures").join(name)
}

/// 路径换成 /Users/demo，设备号、inode、时间和耗时换成固定的，不带这台机器的信息。
fn scrub(v: &mut Value, seen: &mut Vec<u64>) {
    match v {
        Value::Object(m) => {
            for (k, x) in m.iter_mut() {
                match k.as_str() {
                    "dev" => *x = json!(16_777_234u64),
                    "ino" => {
                        let i = x.as_u64().unwrap();
                        let at = seen.iter().position(|&s| s == i).unwrap_or_else(|| {
                            seen.push(i);
                            seen.len() - 1
                        });
                        *x = json!(1000 + at);
                    }
                    "elapsed_ms" => *x = json!(12),
                    "job" => *x = json!(1u64 << 40),
                    _ => scrub(x, seen),
                }
            }
        }
        Value::Array(a) => a.iter_mut().for_each(|x| scrub(x, seen)),
        _ => {}
    }
}

fn fixtures() -> [(&'static str, Value); 2] {
    let h = home("r2_fixture_apps");
    let all = [
        "Application Support/com.example.Demo", "Application Support/Demo Player", "Caches/com.example.Demo", "Caches/com.example.Demo.ShipIt",
        "Preferences/com.example.Demo.plist", &format!("Preferences/ByHost/com.example.Demo.{UUID}.plist"), "Containers/com.example.Demo",
        "Containers/com.example.Demo.Share", "Group Containers/ABCDE12345.com.example.shared", "Group Containers/group.com.example.solo",
        "Saved Application State/com.example.Demo.savedState", "HTTPStorages/com.example.Demo", "HTTPStorages/com.example.Demo.binarycookies",
        "WebKit/com.example.Demo", "Cookies/com.example.Demo.binarycookies", "Logs/com.example.Demo", "Logs/Demo Player",
        "Application Scripts/com.example.Demo", "LaunchAgents/com.example.Demo.helper.plist",
        // 无主的
        "Containers/com.example.Gone", "Application Support/com.example.Gone", "Preferences/com.example.Gone.plist",
        "Saved Application State/com.example.Gone.savedState", "LaunchAgents/com.example.Gone.agent.plist", "Preferences/net.oldtool.Mini.plist",
        "Preferences/org.stillused.Tool.plist",
    ];
    h.puts(&all);
    write(&h.lib("Containers/com.example.Demo/Data/Documents/笔记.txt"), 5000);
    write_seeded(&h.lib("Containers/com.example.Gone/Data/Library/store.db"), 3 << 20, 1);
    write_seeded(&h.lib("Application Support/com.example.Demo/media.bin"), 2 << 20, 2);
    let base = h.home.to_string_lossy().into_owned();
    let sys = h.base.join("SystemLibrary");
    write(&sys.join("PrivilegedHelperTools/com.example.Demo.updater"), 10);
    let agents = json!([
        {"label": "com.example.Demo.helper", "plist": h.lib("LaunchAgents/com.example.Demo.helper.plist"), "program": "/Applications/Demo.app/Contents/MacOS/DemoHelper"},
        {"label": "com.example.Gone.agent", "plist": h.lib("LaunchAgents/com.example.Gone.agent.plist"), "program": "/Applications/Gone.app/Contents/MacOS/Agent"},
    ]);
    let demo = json!({"bundle_id": "com.example.Demo", "names": ["Demo", "Demo Player"], "path": "/Applications/Demo.app", "team_id": "ABCDE12345",
        "groups": ["ABCDE12345.com.example.shared", "group.com.example.solo"]});
    let other = json!({"bundle_id": "com.example.Other", "names": ["Other"], "groups": ["ABCDE12345.com.example.shared"]});
    let left_req = json!({"home": h.home, "job": unsafe { gleam_job_begin() }, "apps": [demo.clone()], "installed": [demo, other], "agents": agents, "system_library": sys});
    // 时间固定下来：旧的 400 天前，新的一天前（以 write_fixtures 那天为准，结果里只留「旧 / 新」）。
    for e in fs::read_dir(h.home.join("Library")).unwrap() {
        age(&e.unwrap().path(), 400);
    }
    age(&h.lib("Preferences/org.stillused.Tool.plist"), 1);
    let (left, left_events) = call(gleam_app_leftovers, &left_req);
    let orph_req = json!({"home": h.home, "job": unsafe { gleam_job_begin() }, "installed_ids": ["com.example.Demo", "com.example.Other"], "running_ids": ["com.example.Demo"], "agents": agents});
    let (orph, _) = call(gleam_orphans, &orph_req);
    let mut out = [
        ("leftovers.json", json!({"request": left_req, "events": left_events, "result": left})),
        ("orphans.json", json!({"request": orph_req, "events": [{"type": "orphan_progress", "done": 3, "total": 6, "files": 5, "bytes": 3_170_304}], "result": orph})),
    ];
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
    for (_, v) in &mut out {
        let s = v.to_string().replace(&*sys.to_string_lossy(), "/Library").replace(&base, "/Users/demo");
        *v = serde_json::from_str(&s).unwrap();
        v["request"].as_object_mut().unwrap().remove("system_library");
        scrub(v, &mut Vec::new());
        fix_times(v, now);
    }
    out
}

fn fix_times(v: &mut Value, now: i64) {
    match v {
        Value::Object(m) => {
            for (k, x) in m.iter_mut() {
                if k == "mtime" {
                    *x = json!(if x.as_i64().unwrap() < now - 30 * 86_400 { 1_763_000_000 } else { 1_797_800_000 });
                } else {
                    fix_times(x, now);
                }
            }
        }
        Value::Array(a) => a.iter_mut().for_each(|x| fix_times(x, now)),
        _ => {}
    }
}

/// 重新生成：`cargo test --test policy --test apps -- --ignored write_fixtures`。
#[test]
#[ignore]
fn write_fixtures() {
    for (name, v) in fixtures() {
        fs::write(fixture_path(name), serde_json::to_string_pretty(&v).unwrap() + "\n").unwrap();
    }
}

/// 样例和现在的引擎说的一样，界面照着它写不会错。
#[test]
fn fixtures_are_current() {
    for (name, now) in fixtures() {
        let saved: Value = serde_json::from_str(&fs::read_to_string(fixture_path(name)).unwrap()).unwrap();
        assert_eq!(saved, now, "{name} 过期了：重新跑 write_fixtures");
    }
}

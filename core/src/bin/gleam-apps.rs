//! 应用残留、无主残留、进程和核对的命令行版本，全部只读：不移动、不删除、不停任何东西。
//!
//!   gleam-apps leftovers <bundle-id>... | --all  [--name 名字] [--groups] [--json]
//!   gleam-apps orphans [--json]
//!   gleam-apps procs [--open] <路径>...
//!   gleam-apps check <files|video|uninstall|leftovers|reset|orphans|agents> <路径>... [--id bundle-id] [--json]
//!   gleam-apps installed
//!
//! 通用选项：--home 目录（演示用的假家目录；这时应用只从它的 Applications 里找）。
//!
//! 引擎自己不解析 plist（界面里由 Swift 读好传进来）。这里只是为了在终端里检查，借 /usr/bin/plutil 读；
//! `--groups` 再借 codesign 读共享容器授权，应用多的时候要十几秒。

use gleam_core::{apps, policy, procs, util, walk};
use rayon::prelude::*;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::AtomicBool;
use std::time::Instant;

fn human(bytes: u64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"];
    let mut v = bytes as f64;
    let mut i = 0;
    while v >= 1000.0 && i < units.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if i == 0 {
        format!("{bytes} B")
    } else {
        format!("{v:.1} {}", units[i])
    }
}

fn die(msg: &str) -> ! {
    eprintln!("{msg}");
    std::process::exit(2)
}

struct Args {
    pos: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

impl Args {
    fn parse() -> Args {
        const WITH_VALUE: &[&str] = &["--home", "--name", "--id"];
        let (mut pos, mut flags) = (Vec::new(), Vec::new());
        let mut it = std::env::args().skip(1);
        while let Some(a) = it.next() {
            if a.starts_with("--") {
                let v = if WITH_VALUE.contains(&a.as_str()) { it.next() } else { None };
                flags.push((a, v));
            } else {
                pos.push(a);
            }
        }
        Args { pos, flags }
    }
    fn has(&self, f: &str) -> bool {
        self.flags.iter().any(|(k, _)| k == f)
    }
    fn val(&self, f: &str) -> Option<&str> {
        self.flags.iter().find(|(k, _)| k == f).and_then(|(_, v)| v.as_deref())
    }
}

/// `plutil -convert xml1` 的输出里，顶层键缩进一个制表符。返回 (键, 值里的第一个字符串)。
fn plist(path: &Path) -> Vec<(String, String)> {
    let Ok(o) = Command::new("/usr/bin/plutil").args(["-convert", "xml1", "-o", "-", "--"]).arg(path).output() else { return Vec::new() };
    let text = String::from_utf8_lossy(&o.stdout).into_owned();
    let mut out: Vec<(String, String)> = Vec::new();
    let mut key: Option<String> = None;
    for line in text.lines() {
        if let Some(k) = line.strip_prefix("\t<key>").and_then(|l| l.strip_suffix("</key>")) {
            key = Some(k.to_string());
        } else if let Some(v) = line.trim_start().strip_prefix("<string>").and_then(|l| l.strip_suffix("</string>")) {
            if let Some(k) = key.take() {
                out.push((k, v.replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")));
            }
        }
    }
    out
}

fn get(p: &[(String, String)], k: &str) -> Option<String> {
    p.iter().find(|(x, _)| x == k).map(|(_, v)| v.clone())
}

fn has_ext(p: &Path, list: &[&str]) -> bool {
    p.extension().is_some_and(|e| list.iter().any(|x| e.eq_ignore_ascii_case(x)))
}

fn children(dir: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).collect();
    v.sort();
    v
}

/// 一个应用：id、名字、包里的助手和扩展的 id。
fn read_app(path: &Path, groups: bool) -> Value {
    let info = plist(&path.join("Contents/Info.plist"));
    let names: BTreeSet<String> = ["CFBundleName", "CFBundleDisplayName"].iter().filter_map(|k| get(&info, k)).collect();
    let embedded: BTreeSet<String> = ["PlugIns", "XPCServices", "Extensions", "Helpers", "Frameworks", "Library/LoginItems", "Library/SystemExtensions"]
        .iter()
        .flat_map(|d| children(&path.join("Contents").join(d)))
        .filter(|p| has_ext(p, &["app", "appex", "xpc", "systemextension"]))
        .filter_map(|p| get(&plist(&p.join("Contents/Info.plist")), "CFBundleIdentifier"))
        .collect();
    let (mut team, mut list) = (None, Vec::new());
    if groups {
        if let Ok(o) = Command::new("/usr/bin/codesign").args(["-d", "--verbose=2", "--entitlements", "-", "--xml"]).arg(path).output() {
            team = String::from_utf8_lossy(&o.stderr).lines().find_map(|l| l.strip_prefix("TeamIdentifier=").map(str::to_string)).filter(|t| t != "not set");
            let x = String::from_utf8_lossy(&o.stdout).into_owned();
            if let Some(arr) = x.split("<key>com.apple.security.application-groups</key>").nth(1).and_then(|r| r.split("</array>").next()) {
                list = arr.split("<string>").skip(1).filter_map(|s| s.split("</string>").next()).map(str::to_string).collect();
            }
        }
    }
    json!({"bundle_id": get(&info, "CFBundleIdentifier"), "names": names, "path": path, "team_id": team, "groups": list, "embedded_ids": embedded})
}

fn find_apps(home: &Path, real: bool, groups: bool) -> Vec<Value> {
    fn dig(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
        for p in children(dir) {
            let Ok(md) = std::fs::symlink_metadata(&p) else { continue };
            if !md.is_dir() {
                continue;
            }
            if has_ext(&p, &["app"]) {
                out.push(p);
            } else if depth > 1 {
                dig(&p, depth - 1, out);
            }
        }
    }
    let mut paths = Vec::new();
    if real {
        dig(Path::new("/Applications"), 3, &mut paths);
        dig(Path::new("/System/Applications"), 2, &mut paths);
    }
    dig(&home.join("Applications"), 3, &mut paths);
    paths.par_iter().map(|p| read_app(p, groups)).collect()
}

fn find_agents(home: &Path, real: bool) -> Vec<Value> {
    let mut dirs = vec![home.join("Library/LaunchAgents")];
    if real {
        dirs.extend(["/Library/LaunchAgents", "/Library/LaunchDaemons"].map(PathBuf::from));
    }
    let files: Vec<PathBuf> = dirs.iter().flat_map(|d| children(d)).filter(|p| has_ext(p, &["plist"])).collect();
    files
        .par_iter()
        .map(|p| {
            let x = plist(p);
            json!({"label": get(&x, "Label"), "plist": p, "program": get(&x, "Program").or_else(|| get(&x, "ProgramArguments"))})
        })
        .collect()
}

fn ids(apps: &[Value]) -> Vec<String> {
    let mut v: BTreeSet<String> = apps.iter().filter_map(|a| a["bundle_id"].as_str().map(str::to_string)).collect();
    v.extend(apps.iter().flat_map(|a| a["embedded_ids"].as_array().into_iter().flatten()).filter_map(|x| x.as_str().map(str::to_string)));
    v.into_iter().collect()
}

fn from<T: serde::de::DeserializeOwned>(v: Value) -> T {
    serde_json::from_value(v).unwrap_or_else(|e| die(&e.to_string()))
}

fn print_json(v: &impl serde::Serialize) {
    println!("{}", serde_json::to_string_pretty(v).unwrap());
}

fn main() {
    let a = Args::parse();
    let home = a.val("--home").map(PathBuf::from).unwrap_or_else(util::home_dir);
    util::check_home(&home).unwrap_or_else(|e| die(&e));
    let home = home.canonicalize().unwrap_or_else(|e| die(&e.to_string()));
    let real = a.val("--home").is_none();
    let never = AtomicBool::new(false);
    match a.pos.first().map(String::as_str) {
        Some("installed") => {
            for x in find_apps(&home, real, a.has("--groups")) {
                println!("{:<48} {}", x["bundle_id"].as_str().unwrap_or("（没有 id）"), x["path"].as_str().unwrap_or(""));
            }
        }
        Some("leftovers") => {
            let t = Instant::now();
            let installed = find_apps(&home, real, a.has("--groups"));
            let inventory = t.elapsed();
            let want: Vec<Value> = if a.has("--all") {
                installed.iter().filter(|x| x["bundle_id"].as_str().is_some_and(|i| !policy::is_apple_id(i))).cloned().collect()
            } else {
                if a.pos.len() < 2 {
                    die("用法：gleam-apps leftovers <bundle-id>... | --all");
                }
                a.pos[1..]
                    .iter()
                    .map(|id| {
                        let known = installed.iter().find(|x| x["bundle_id"].as_str().is_some_and(|i| i.eq_ignore_ascii_case(id))).cloned();
                        let mut x = known.unwrap_or_else(|| json!({"bundle_id": id, "names": []}));
                        if let Some(n) = a.val("--name") {
                            x["names"].as_array_mut().unwrap().push(json!(n));
                        }
                        x
                    })
                    .collect()
            };
            let agents = find_agents(&home, real);
            let r = apps::leftovers(&from(json!({"home": home, "apps": want, "installed": installed, "agents": agents})), &never, &|_| {}).unwrap_or_else(|e| die(&e));
            if a.has("--json") {
                return print_json(&r);
            }
            let (mut items, mut pre, mut bytes, mut pre_bytes) = (0, 0, 0, 0);
            for app in &r.apps {
                if a.has("--all") && app.items.is_empty() && app.readonly.is_empty() {
                    continue;
                }
                println!("{}  {}", app.bundle_id, human(app.bytes));
                for i in &app.items {
                    items += 1;
                    bytes += i.bytes;
                    if i.preselect {
                        pre += 1;
                        pre_bytes += i.bytes;
                    }
                    println!("  {} {:>10}  {:<6} {:<16} {}{}", if i.preselect { "●" } else { "○" }, human(i.bytes), i.matched, i.kind, i.path, i.note.as_ref().map(|n| format!("  〔{n}〕")).unwrap_or_default());
                }
                for x in &app.readonly {
                    println!("  ⊘ {:>10}  {:<6} {:<16} {}", "", x.reason, x.kind, x.path);
                }
            }
            println!("{} 个应用，{items} 项（默认勾选 {pre} 项 {}），共 {}；清单 {:.0} ms，查找和量大小 {} ms{}", r.apps.len(), human(pre_bytes), human(bytes), inventory.as_secs_f64() * 1000.0, r.elapsed_ms, if r.fda { "" } else { "；没有完全磁盘访问权限" });
        }
        Some("orphans") => {
            let installed = find_apps(&home, real, false);
            let running: Vec<Value> = Vec::new();
            let req = json!({"home": home, "installed_ids": ids(&installed), "running_ids": running, "agents": find_agents(&home, real)});
            let r = apps::orphans(&from(req), &never, &|_| {}).unwrap_or_else(|e| die(&e));
            if a.has("--json") {
                return print_json(&r);
            }
            for g in &r.orphans {
                println!("{:>10}  {}{}", human(g.bytes), g.bundle_id, if g.recent { "  （最近还在用）" } else { "" });
                for i in &g.items {
                    println!("            {:>10}  {:<16} {}", human(i.bytes), i.kind, i.path);
                }
            }
            let old: Vec<_> = r.orphans.iter().filter(|g| !g.recent).collect();
            println!(
                "{} 组，共 {}；其中 30 天没动过的 {} 组，{}。没列出：同厂商 {}，SDK {}，敏感 {}，不像应用 {}，太小 {}。{} ms",
                r.orphans.len(),
                human(r.orphans.iter().map(|g| g.bytes).sum()),
                old.len(),
                human(old.iter().map(|g| g.bytes).sum()),
                r.hidden.vendor,
                r.hidden.sdk,
                r.hidden.sensitive,
                r.hidden.unclear,
                r.hidden.small,
                r.elapsed_ms
            );
            if let Some(x) = r.reason {
                println!("{x}");
            }
        }
        Some("procs") => {
            let paths = &a.pos[1..];
            let t = Instant::now();
            let r = procs::run(&from(if a.has("--open") { json!({"open": paths}) } else { json!({"under": paths}) }));
            for p in &r.procs {
                println!("{:>7}  {:<24} {}{}", p.pid, p.display, p.path, p.file.as_ref().map(|f| format!("  ← {f}")).unwrap_or_default());
            }
            println!("{} 个进程，{:.1} ms", r.procs.len(), t.elapsed().as_secs_f64() * 1000.0);
        }
        Some("check") => {
            let purpose = a.pos.get(1).unwrap_or_else(|| die("用法：gleam-apps check <purpose> <路径>..."));
            let items: Vec<Value> = a.pos[2..]
                .iter()
                .map(|p| {
                    use std::os::unix::fs::MetadataExt;
                    let md = std::fs::symlink_metadata(p).ok();
                    json!({"path": p, "dev": md.as_ref().map(|m| m.dev()), "ino": md.as_ref().map(|m| m.ino()), "bundle_id": a.val("--id")})
                })
                .collect();
            let t = Instant::now();
            let r = policy::check(&from(json!({"home": home, "purpose": purpose, "items": items}))).unwrap_or_else(|e| die(&e));
            let ms = t.elapsed().as_secs_f64() * 1000.0;
            if a.has("--json") {
                return print_json(&r);
            }
            for x in &r.ok {
                println!("可以    {}  {}", x.path, x.warn.join(" "));
            }
            for x in &r.covered {
                println!("已包含  {}  （在 {} 里）", x.path, x.by);
            }
            for x in &r.refused {
                println!("拒绝    {}  {}：{}", x.path, x.code, x.reason);
            }
            println!("只核对，没有移动任何东西。{ms:.1} ms，进程内存 {}", human(walk::footprint()));
        }
        _ => die("用法：gleam-apps leftovers|orphans|procs|check|installed …（全部只读）"),
    }
}

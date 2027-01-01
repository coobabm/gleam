//! 空间树的命令行版本，全部只读。
//!
//!   gleam-space scan <root> [--json] [--bench N] [--mode home|disk|folder] [--threads N] [--keep-min BYTES] [--budget N]
//!   gleam-space view <root> <subpath> [--depth N] [--rows N]
//!   gleam-space files <root> [--min BYTES] [--limit N] [--include-library] [--before UNIX秒]
//!   gleam-space find <root> <query>
//!   gleam-space measure [--reclaim] <path>...
//!
//! 打印节点数、字节数、耗时、每秒条目数、树的内存、进程峰值 RSS 和最大的几个子项。

use gleam_core::index::{self, build::BuildRequest, node, slice};
use gleam_core::walk::{self, Mode};
use serde_json::Value;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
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

struct Args {
    pos: Vec<String>,
    flags: Vec<(String, Option<String>)>,
}

impl Args {
    fn parse() -> Args {
        let mut pos = Vec::new();
        let mut flags = Vec::new();
        let mut it = std::env::args().skip(1).peekable();
        const WITH_VALUE: &[&str] = &["--bench", "--mode", "--threads", "--keep-min", "--budget", "--depth", "--rows", "--min", "--limit", "--before", "--top"];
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
    fn val<T: std::str::FromStr>(&self, f: &str) -> Option<T> {
        self.flags.iter().find(|(k, _)| k == f).and_then(|(_, v)| v.as_ref()?.parse().ok())
    }
}

fn die(msg: &str) -> ! {
    eprintln!("{msg}");
    std::process::exit(2)
}

struct Built {
    out: Value,
    events: u64,
    max_gap_ms: u64,
    first_event_ms: u64,
}

fn build(a: &Args, root: &str) -> Built {
    let home = walk_home();
    let mode = match a.val::<String>("--mode").as_deref() {
        Some("disk") => Mode::Disk,
        Some("folder") => Mode::Folder,
        Some("home") => Mode::Home,
        Some(m) => die(&format!("不认识的模式：{m}")),
        None => {
            if PathBuf::from(root).canonicalize().ok() == home.canonicalize().ok() {
                Mode::Home
            } else {
                Mode::Folder
            }
        }
    };
    let req = BuildRequest {
        root: Some(root.to_string()),
        home: Some(home.to_string_lossy().into_owned()),
        mode: Some(mode),
        keep_file_min: a.val("--keep-min"),
        node_budget: a.val("--budget"),
        threads: a.val("--threads"),
        ..Default::default()
    };
    let cancel = AtomicBool::new(false);
    let t0 = Instant::now();
    let events = AtomicU64::new(0);
    let last = Mutex::new((0u64, 0u64, 0u64)); // (上一个事件 ms, 最大间隔, 第一个事件 ms)
    let emit = |v: Value| {
        if v["type"] == "index_progress" {
            let n = events.fetch_add(1, Ordering::Relaxed);
            let now = t0.elapsed().as_millis() as u64;
            let mut l = last.lock().unwrap();
            if n == 0 {
                l.2 = now;
            } else {
                l.1 = l.1.max(now - l.0);
            }
            l.0 = now;
        }
    };
    let out = index::build::run(&req, &cancel, &emit).unwrap_or_else(|e| die(&e));
    let l = *last.lock().unwrap();
    Built { out, events: events.load(Ordering::Relaxed), max_gap_ms: l.1, first_event_ms: l.2 }
}

fn walk_home() -> PathBuf {
    gleam_core::util::home_dir()
}

fn handle(out: &Value) -> u64 {
    out["handle"].as_u64().unwrap_or_else(|| die("没有拿到句柄（扫描被取消？）"))
}

fn print_top(h: u64, top: usize) {
    let p = slice::SliceParams { node: 0, depth: 1, min_fraction: 0.0, max_children: top as u32, max_rows: top as u32 + 2 };
    index::with(h, |t| {
        let s = slice::slice(t, &p).expect("slice");
        for r in s.rows.iter().skip(1) {
            let name = if r.kind == node::KIND_REST {
                format!("（其余 {} 项）", r.rest)
            } else if r.kind == node::KIND_SMALL {
                format!("（{} 个小文件）", r.files)
            } else {
                String::from_utf8_lossy(s.name(r)).into_owned()
            };
            println!("  {:>10}  {:>9} 个文件  {:<7} {}", human(r.bytes), r.files, node::kind_name(r.kind), name);
        }
    });
}

fn scan(a: &Args) {
    let root = a.pos.get(1).cloned().unwrap_or_else(|| die("用法：gleam-space scan <root>"));
    let runs: usize = a.val("--bench").unwrap_or(1).max(1);
    let json = a.has("--json");
    let mut walls = Vec::new();
    let mut last_handle = None;
    for run in 0..runs {
        if let Some(h) = last_handle.take() {
            index::free(h);
        }
        let t0 = Instant::now();
        let b = build(a, &root);
        let wall = t0.elapsed().as_secs_f64();
        walls.push(wall);
        let o = &b.out;
        let h = handle(o);
        last_handle = Some(h);
        if json && runs == 1 {
            println!("{}", serde_json::to_string_pretty(o).unwrap());
            return;
        }
        let entries = o["entries"].as_u64().unwrap_or(0);
        println!(
            "第 {} 次：{:.2} s（遍历 {} ms，收尾 {} ms），{} 个条目，{:.0} 条/秒，{} 个文件，{} 个目录，{}",
            run + 1,
            wall,
            o["walk_ms"],
            o["finalize_ms"],
            entries,
            entries as f64 / o["walk_ms"].as_f64().unwrap_or(1.0).max(1.0) * 1000.0,
            o["files"],
            o["dirs"],
            human(o["bytes"].as_u64().unwrap_or(0)),
        );
        println!(
            "  节点 {}，树内存 {}，门槛 {}，无权限 {}，需要授权 {}，云端占位 {}，挂载点 {}，错误 {}，截断 {}，线程 {}",
            o["nodes"],
            human(o["memory_bytes"].as_u64().unwrap_or(0)),
            human(o["floor"].as_u64().unwrap_or(0)),
            o["denied"],
            o["locked"].as_array().map(|v| v.len()).unwrap_or(0),
            o["dataless"],
            o["mounts"],
            o["errors"],
            o["truncated"],
            o["threads"],
        );
        println!(
            "  进度事件 {} 个，第一个在 {} ms，最大间隔 {} ms；进程峰值 RSS {}，当前 footprint {}",
            b.events,
            b.first_event_ms,
            b.max_gap_ms,
            human(walk::peak_rss()),
            human(walk::footprint()),
        );
    }
    if runs > 1 {
        let mut s = walls.clone();
        s.sort_by(|a, b| a.partial_cmp(b).unwrap());
        println!("{} 次：最快 {:.2} s，中位 {:.2} s，最慢 {:.2} s", runs, s[0], s[s.len() / 2], s[s.len() - 1]);
    }
    if let Some(h) = last_handle {
        let top: usize = a.val("--top").unwrap_or(12);
        println!("最大的子项：");
        print_top(h, top);
    }
}

fn view(a: &Args) {
    let (Some(root), Some(sub)) = (a.pos.get(1), a.pos.get(2)) else { die("用法：gleam-space view <root> <subpath>") };
    let b = build(a, root);
    let h = handle(&b.out);
    let depth: u8 = a.val("--depth").unwrap_or(2);
    let rows: u32 = a.val("--rows").unwrap_or(60);
    index::with(h, |t| {
        let id = t.lookup(sub).unwrap_or_else(|| die(&format!("树里没有 {sub}（可能被并进了小文件汇总）")));
        let p = slice::SliceParams { node: id, depth, max_rows: rows, ..Default::default() };
        let t0 = Instant::now();
        let s = slice::slice(t, &p).expect("slice");
        let us = t0.elapsed().as_micros();
        println!("{} 行，{} µs，generation {}", s.rows.len(), us, s.generation);
        for r in &s.rows {
            let name = match r.kind {
                node::KIND_REST => format!("（其余 {} 项）", r.rest),
                node::KIND_SMALL => format!("（{} 个小文件，{} 个小文件夹）", r.files, r.rest),
                _ => String::from_utf8_lossy(s.name(r)).into_owned(),
            };
            let more = if r.flags & slice::SLICE_HAS_MORE_DEPTH != 0 { " …" } else { "" };
            let act = if r.flags & slice::SLICE_ACTIONABLE != 0 { "" } else { " ⊘" };
            println!("{}{:>10}  {}{}{}", "  ".repeat(r.depth as usize), human(r.bytes), name, more, act);
        }
    });
}

fn files(a: &Args) {
    let root = a.pos.get(1).cloned().unwrap_or_else(|| die("用法：gleam-space files <root>"));
    let b = build(a, &root);
    let h = handle(&b.out);
    let mut q = serde_json::json!({"handle": h, "q": "files", "min_bytes": a.val::<u64>("--min").unwrap_or(50 << 20), "limit": a.val::<usize>("--limit").unwrap_or(30), "include_library": a.has("--include-library")});
    if let Some(tb) = a.val::<i64>("--before") {
        q["touched_before"] = tb.into();
    }
    let req: index::query::QueryRequest = serde_json::from_value(q).unwrap();
    let t0 = Instant::now();
    let out = index::query::run(&req).unwrap_or_else(|e| die(&e));
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let v: Value = serde_json::from_str(&out).unwrap();
    if a.has("--json") {
        println!("{}", serde_json::to_string_pretty(&v).unwrap());
        return;
    }
    println!("{} 项，共 {}（查询 {:.1} ms）", v["matched"], human(v["matched_bytes"].as_u64().unwrap_or(0)), ms);
    for it in v["items"].as_array().unwrap() {
        println!("  {:>10}  {:<9} {}", human(it["bytes"].as_u64().unwrap_or(0)), it["kind"].as_str().unwrap_or(""), it["path"].as_str().unwrap_or(""));
    }
}

fn find(a: &Args) {
    let (Some(root), Some(query)) = (a.pos.get(1), a.pos.get(2)) else { die("用法：gleam-space find <root> <query>") };
    let b = build(a, root);
    let h = handle(&b.out);
    let req: index::query::QueryRequest = serde_json::from_value(serde_json::json!({"handle": h, "q": "find", "query": query, "limit": 20})).unwrap();
    let t0 = Instant::now();
    let out = index::query::run(&req).unwrap_or_else(|e| die(&e));
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let v: Value = serde_json::from_str(&out).unwrap();
    println!("查找 {:.1} ms，在 {} 个节点里", ms, b.out["nodes"]);
    for it in v.as_array().unwrap() {
        println!("  {:>10}  {}", human(it["bytes"].as_u64().unwrap_or(0)), it["path"].as_str().unwrap_or(""));
    }
}

fn measure(a: &Args) {
    let paths: Vec<PathBuf> = a.pos.iter().skip(1).map(PathBuf::from).collect();
    if paths.is_empty() {
        die("用法：gleam-space measure [--reclaim] <path>...");
    }
    let cancel = AtomicBool::new(false);
    let opts = walk::MeasureOptions { reclaim: a.has("--reclaim"), threads: a.val("--threads"), ..Default::default() };
    let r = walk::measure_with(&paths, &opts, &cancel, &|_, _| {}, None);
    if a.has("--json") {
        println!("{}", serde_json::to_string_pretty(&r).unwrap());
        return;
    }
    for m in &r.items {
        println!("{:>10}  {:>8} 个文件  {}{}", human(m.bytes), m.files, m.path.display(), if m.missing { "（不存在）" } else { "" });
    }
    println!("合计 {}，{} ms", human(r.bytes), r.elapsed_ms);
    if let Some(rc) = &r.reclaim {
        println!("实际可释放至少 {}（已分配 {}，共用 {}{}）", human(rc.freed_at_least), human(rc.allocated), human(rc.shared), if rc.estimated { "，部分是估算" } else { "" });
    }
}

fn main() {
    let a = Args::parse();
    match a.pos.first().map(String::as_str) {
        Some("scan") => scan(&a),
        Some("view") => view(&a),
        Some("files") => files(&a),
        Some("find") => find(&a),
        Some("measure") => measure(&a),
        _ => die("用法：gleam-space scan|view|files|find|measure …（全部只读）"),
    }
}

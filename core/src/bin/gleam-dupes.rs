//! 重影文件的命令行版本，只读，不移动任何东西。
//!
//!   gleam-dupes <root> [--min BYTES] [--under 子路径] [--include-library] [--include-hidden] [--packages]
//!               [--threads N] [--bench N] [--top N] [--quiet] [--json]
//!
//! 打印每一步剩下多少文件、读了多少字节、各阶段耗时，以及能省得最多的几组。`--quiet` 不打印任何路径。

use gleam_core::dupes::{self, Options, Outcome};
use gleam_core::index::{self, build::BuildRequest};
use gleam_core::walk::{self, Mode};
use serde_json::Value;
use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::sync::Mutex;
use std::time::Instant;

fn die(msg: &str) -> ! {
    eprintln!("{msg}");
    std::process::exit(2)
}

fn human(bytes: u64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"];
    let (mut v, mut i) = (bytes as f64, 0);
    while v >= 1000.0 && i < units.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if i == 0 {
        format!("{bytes} B")
    } else {
        format!("{v:.2} {}", units[i])
    }
}

/// 事件的时间点：第一批候选、第一组核对完。
#[derive(Default)]
struct Marks {
    likely_ms: Option<u64>,
    first_group_ms: Option<u64>,
    groups: u64,
    progress: u64,
    last_ms: u64,
    max_gap_ms: u64,
}

fn main() {
    let mut root = None;
    let mut o = Options::default();
    let (mut under, mut bench, mut top, mut quiet, mut as_json) = (Vec::<String>::new(), 1usize, 10usize, false, false);
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        let mut num = |what: &str| -> u64 { it.next().and_then(|v| v.parse().ok()).unwrap_or_else(|| die(&format!("{what} 后面要一个数字"))) };
        match a.as_str() {
            "--min" => o.min_bytes = num("--min").max(1),
            "--threads" => o.threads = num("--threads").clamp(1, 64) as usize,
            "--bench" => bench = num("--bench").max(1) as usize,
            "--top" => top = num("--top") as usize,
            "--under" => under.push(it.next().unwrap_or_else(|| die("--under 后面要一个子路径"))),
            "--include-library" => o.include_library = true,
            "--include-hidden" => o.include_hidden = true,
            "--packages" => o.include_packages = true,
            "--quiet" => quiet = true,
            "--json" => as_json = true,
            x if x.starts_with("--") => die(&format!("不认识的选项：{x}")),
            _ => root = Some(a),
        }
    }
    let Some(root) = root else { die("用法：gleam-dupes <root> [--min BYTES] [--bench N] [--quiet] [--json]") };
    let home = gleam_core::util::home_dir();
    let is_home = Path::new(&root).canonicalize().ok() == home.canonicalize().ok();
    let cancel = AtomicBool::new(false);
    let build = BuildRequest {
        root: Some(root),
        home: Some(home.to_string_lossy().into_owned()),
        mode: Some(if is_home { Mode::Home } else { Mode::Folder }),
        // 树只留够大的文件；要找更小的就把树的门槛一起放低。
        keep_file_min: Some(o.min_bytes.min(1 << 20)),
        ..Default::default()
    };
    let t0 = Instant::now();
    let tree = index::build::run(&build, &cancel, &|_| {}).unwrap_or_else(|e| die(&e));
    let handle = tree["handle"].as_u64().unwrap_or_else(|| die("没有建成空间树"));
    let walk_s = t0.elapsed().as_secs_f64();
    if !as_json {
        println!("建树 {walk_s:.2} s：{} 个条目，{} 个节点，树内存 {}", tree["entries"], tree["nodes"], human(tree["memory_bytes"].as_u64().unwrap_or(0)));
    }
    o.under = under
        .iter()
        .map(|p| index::with(handle, |t| t.lookup(p)).flatten().unwrap_or_else(|| die(&format!("树里没有 {p}"))))
        .collect();

    for run in 1..=bench {
        let t = Instant::now();
        let marks = Mutex::new(Marks::default());
        let emit = |v: Value| {
            let now = t.elapsed().as_millis() as u64;
            let mut m = marks.lock().unwrap();
            m.max_gap_ms = m.max_gap_ms.max(now - m.last_ms);
            m.last_ms = now;
            match v["type"].as_str() {
                Some("dupe_likely") => m.likely_ms = Some(now),
                Some("dupe_group") => {
                    m.first_group_ms.get_or_insert(now);
                    m.groups += 1;
                }
                Some("dupe_progress") => m.progress += 1,
                _ => {}
            }
        };
        let plan = index::with(handle, |t| dupes::collect(t, &o)).unwrap_or_else(|| die("树没了"));
        let r = dupes::find(&plan, &o, &cancel, &emit);
        let wall = t.elapsed().as_secs_f64();
        if as_json {
            println!("{}", serde_json::to_string_pretty(&r).unwrap());
            continue;
        }
        print_run(run, wall, &r, &marks.into_inner().unwrap());
        if run == bench && !quiet {
            print_top(&r, top);
        }
    }
    index::free(handle);
}

fn print_run(run: usize, wall: f64, r: &Outcome, m: &Marks) {
    let c = &r.counts;
    let speed = |bytes: u64, ms: u64| bytes as f64 / 1e6 / ms.max(1) as f64;
    println!("第 {run} 次：{wall:.2} s（{} 线程；取候选 {} ms，头尾 {} ms，全文 {} ms）", r.threads, c.collect_ms, r.head_ms, r.full_ms);
    println!(
        "  候选 {}（{}）→ 大小相同 {} → 硬链接别名 {}、克隆别名 {} → 头尾相同 {} 份 / {} 组 → 核对完 {} 组",
        c.candidates,
        human(c.candidate_bytes),
        c.same_size,
        c.hard_link_aliases,
        c.clone_aliases,
        r.likely_files,
        r.likely_groups,
        r.total_groups,
    );
    let clone_only = r.groups.iter().filter(|g| g.clone_only).count();
    let naive: u64 = r.groups.iter().flat_map(|g| &g.files).filter(|f| !f.keep).map(|f| f.bytes).sum();
    if c.packages > 0 {
        let g: Vec<_> = r.groups.iter().filter(|g| g.package).collect();
        println!("  包 {} 个 → 一模一样的 {} 组 {} 份，可省 {}", c.packages, g.len(), g.iter().map(|g| g.files.len()).sum::<usize>(), human(g.iter().map(|g| g.reclaimable).sum()));
    }
    println!(
        "  头尾读 {}，全文读 {}（{:.2} GB/s）；至少可省 {}（副本占用合计 {}），其中 {} 组全是克隆",
        human(r.edge_bytes),
        human(r.hashed_bytes),
        speed(r.hashed_bytes, r.full_ms),
        human(r.reclaimable),
        human(naive),
        clone_only,
    );
    println!(
        "  跳过：云端占位 {}，云盘 {}，包里面 {}，空洞 {}，文件名无法识别 {}；读不了 {}，不见了 {}，途中变了 {}",
        c.skipped_dataless, c.skipped_cloud, c.skipped_package, r.skipped_hollow, c.skipped_lossy, r.unreadable, r.missing, r.changed_during_scan
    );
    println!(
        "  事件：候选卡片在 {} ms，第一组核对完在 {} ms，进度 {} 个，组 {} 个，最大间隔 {} ms；峰值 RSS {}，footprint {}",
        m.likely_ms.map_or("-".into(), |v| v.to_string()),
        m.first_group_ms.map_or("-".into(), |v| v.to_string()),
        m.progress,
        m.groups,
        m.max_gap_ms,
        human(walk::peak_rss()),
        human(walk::footprint()),
    );
}

fn print_top(r: &Outcome, top: usize) {
    for g in r.groups.iter().take(top) {
        let kind = if g.package { " · 包" } else { "" };
        let clones = if g.clone_only { " · 全是克隆" } else { "" };
        println!("{} 份 · 每份 {} · 可省 {}{kind}{clones}", g.files.len(), human(g.len), human(g.reclaimable));
        for f in &g.files {
            let tag = if f.keep {
                "保留"
            } else if f.clone {
                "克隆"
            } else if f.links > 1 {
                "硬链接"
            } else {
                "副本"
            };
            println!("  {tag}  {}", f.path);
        }
    }
}

//! 只读的命令行工具，用来检查「视频工程」的判断。不删除、不移动任何东西。
//!
//!   gleam-video [scan] [--home DIR] [--root DIR]... [--project DIR]... [--group ID] [--selected] [--json]
//!   gleam-video --explain PATH [--home DIR] [--root DIR]...
//!   gleam-video --check PATH... [--home DIR] [--root DIR]...
//!
//! 大小按 1 GB = 10^9 字节显示，和访达一致。

use gleam_core::video::{self, CheckRequest, VideoOptions};
use std::path::Path;
use std::sync::atomic::AtomicBool;

fn human(bytes: u64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"];
    let (mut v, mut i) = (bytes as f64, 0);
    while v >= 1000.0 && i < units.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if i == 0 { format!("{bytes} B") } else { format!("{v:.1} {}", units[i]) }
}

fn usage() -> ! {
    eprintln!("用法：gleam-video [scan] [--home DIR] [--root DIR]... [--project DIR]... [--group ID] [--selected] [--json]");
    eprintln!("      gleam-video --explain PATH");
    eprintln!("      gleam-video --check PATH...");
    std::process::exit(2);
}

fn fail(e: String) -> ! {
    eprintln!("{e}");
    std::process::exit(1);
}

fn main() {
    let (mut home, mut roots, mut projects) = (None, Vec::new(), Vec::new());
    let (mut group, mut explain, mut check) = (None, None, None::<Vec<String>>);
    let (mut json, mut selected) = (false, false);
    let mut args = std::env::args().skip(1);
    let need = |v: Option<String>| v.unwrap_or_else(|| usage());
    while let Some(a) = args.next() {
        match a.as_str() {
            "scan" => {}
            "--home" => home = Some(need(args.next())),
            "--root" => roots.push(need(args.next())),
            "--project" => projects.push(need(args.next())),
            "--group" => group = Some(need(args.next())),
            "--explain" => explain = Some(need(args.next())),
            "--check" => check = Some(Vec::new()),
            "--json" => json = true,
            "--selected" => selected = true,
            p if check.is_some() && !p.starts_with("--") => check.as_mut().unwrap().push(a),
            _ => usage(),
        }
    }
    let list = |v: Vec<String>| (!v.is_empty()).then_some(v);
    let cancel = AtomicBool::new(false);
    let roots = list(roots);

    if let Some(paths) = check {
        let r = video::check(&CheckRequest { home, roots, paths, ..Default::default() }, &cancel).unwrap_or_else(|e| fail(e));
        println!("{}", serde_json::to_string_pretty(&r).unwrap());
        return;
    }
    let opts = VideoOptions { home, roots, projects: list(projects), ..Default::default() };
    if let Some(p) = explain {
        for line in video::explain(&opts, Path::new(&p)).unwrap_or_else(|e| fail(e)) {
            println!("{line}");
        }
        return;
    }

    let r = video::scan(&opts, &cancel, &|_| {}).unwrap_or_else(|e| fail(e));
    if json {
        println!("{}", serde_json::to_string_pretty(&r).unwrap());
        return;
    }
    for root in &r.roots {
        println!("{:<8} {}", root.state, root.path);
    }
    for p in &r.projects {
        let mut tags = Vec::new();
        if p.active {
            tags.push("最近动过".to_string());
        }
        if p.in_use {
            tags.push(format!("正在使用：{}", p.used_by.join("、")));
        }
        if let Some(g) = &p.git {
            tags.push(format!("git 未提交 {} 未推送 {}{}", g.dirty.map_or("?".into(), |n| n.to_string()), g.unpushed.map_or("?".into(), |n| n.to_string()), if g.remote { "" } else { " 没有远端" }));
        }
        println!("\n{} [{}] {}  {} 期  {}", p.path, p.kind, human(p.bytes), p.episodes.len(), tags.join("  "));
        for g in &p.groups {
            if group.as_ref().is_some_and(|w| *w != g.id) {
                continue;
            }
            let on: Vec<_> = g.items.iter().filter(|i| i.selected).collect();
            println!(
                "  {:<13} {:>9}  可腾出 {:>9}  {} 项，默认勾选 {} 项 {}",
                g.id, human(g.bytes), human(g.reclaimable), g.items.len(), on.len(), human(on.iter().map(|i| i.bytes).sum())
            );
            if group.is_none() && !selected {
                continue;
            }
            for i in g.items.iter().filter(|i| !selected || i.selected) {
                let tag = i.meta.suggest.as_deref().unwrap_or(if i.selected { "勾" } else { " " });
                println!("    {tag:<6} {:>9}  {}  {}", human(i.bytes), i.path, i.reason);
            }
        }
    }
    println!("\n{} 个工程，共 {}；默认勾选 {}，实际约腾出 {}；用时 {} ms", r.projects.len(), human(r.bytes), human(r.selected_bytes), human(r.selected_reclaimable), r.elapsed_ms);
}

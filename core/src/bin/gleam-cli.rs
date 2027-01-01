//! 命令行版本，方便在终端里检查引擎。
//!
//!   gleam-cli scan [--home DIR] [--json] [--no-ai]
//!   gleam-cli clean [--home DIR] [--yes] PATH...
//!
//! `clean` 不带 `--yes` 时只核对路径、不删除。

use gleam_core::{clean, scan};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;

fn human(bytes: u64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"];
    let mut v = bytes as f64;
    let mut i = 0;
    while v >= 1000.0 && i < units.len() - 1 {
        v /= 1000.0;
        i += 1;
    }
    if i == 0 { format!("{bytes} B") } else { format!("{v:.1} {}", units[i]) }
}

/// 一项后面跟着的说明。
fn remarks(it: &scan::Item) -> String {
    let mut out = String::new();
    // 比占用少一成以上才值得说。
    if it.reclaimable < it.bytes / 10 * 9 {
        out += &format!("  [实际约腾出 {}]", human(it.reclaimable));
    }
    if it.shared_bytes > 0 {
        out += &format!("  [另有 {} 和别的模型共用]", human(it.shared_bytes));
    }
    if it.has_models {
        out += "  [有 AI 模型]";
    }
    if it.view_only {
        out += "  [只能看]";
    } else if !it.selected {
        out += "  [默认不勾]";
    }
    if let Some(why) = &it.reason {
        out += &format!("  {why}");
    }
    out
}

fn main() {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut take_flag = |name: &str| {
        args.iter().position(|a| a == name).map(|i| { args.remove(i); }).is_some()
    };
    let json = take_flag("--json");
    let yes = take_flag("--yes");
    let no_ai = take_flag("--no-ai");
    let home = args.iter().position(|a| a == "--home").map(|i| {
        args.remove(i);
        args.remove(i)
    });
    let cancel = AtomicBool::new(false);
    let quiet = |_v: serde_json::Value| {};

    // 家目录必须是当前用户自己的绝对路径（不接受 "/" 之类），见 util::check_home。
    let home_path = home.clone().map(PathBuf::from).unwrap_or_else(gleam_core::util::home_dir);
    if let Err(e) = gleam_core::util::check_home(&home_path) {
        eprintln!("{e}");
        std::process::exit(2);
    }

    match args.first().map(String::as_str) {
        Some("scan") => {
            let opts = scan::ScanOptions { home, include_ai_models: !no_ai, ..Default::default() };
            let report = scan::run(&opts, &cancel, &quiet);
            if json {
                println!("{}", serde_json::to_string_pretty(&report).unwrap());
                return;
            }
            for c in &report.categories {
                let chosen = |f: fn(&scan::Item) -> u64| c.items.iter().filter(|i| i.selected).map(f).sum::<u64>();
                println!(
                    "{:<12} {:>10}  实际约腾出 {:>10}  默认勾选 {:>10}（实际 {}）  {} 项{}",
                    c.id,
                    human(c.bytes),
                    human(c.reclaimable),
                    human(chosen(|i| i.bytes)),
                    human(chosen(|i| i.reclaimable)),
                    c.items.len(),
                    if c.denied { "  （没有权限读取，需要完全磁盘访问权限）" } else { "" }
                );
                for it in c.items.iter().take(5) {
                    println!("    {:>10}  {}{}", human(it.bytes), it.path, remarks(it));
                }
            }
            for t in &report.together {
                println!("一起删才能再腾出 {:>10}  {}", human(t.reclaimable), t.paths.join("  "));
            }
            println!(
                "合计 {}，实际约腾出 {}，{} 个文件，用时 {} ms",
                human(report.total_bytes),
                human(report.total_reclaimable),
                report.total_files,
                report.elapsed_ms
            );
        }
        Some("clean") => {
            let paths: Vec<String> = args[1..].to_vec();
            if paths.is_empty() {
                eprintln!("用法：gleam-cli clean [--home DIR] [--yes] PATH...");
                std::process::exit(2);
            }
            if !yes {
                for p in &paths {
                    match clean::validate(Path::new(p), &home_path) {
                        Ok((real, _)) => println!("可以删除  {}", real.display()),
                        Err(e) => println!("拒绝      {p}  （{e}）"),
                    }
                }
                println!("没有 --yes，只核对、不删除。");
                return;
            }
            let report = clean::run(&clean::CleanRequest { home, paths, ..Default::default() }, &cancel, &quiet);
            println!("{}", serde_json::to_string_pretty(&report).unwrap());
        }
        _ => {
            eprintln!("用法：gleam-cli scan [--home DIR] [--json] [--no-ai]\n      gleam-cli clean [--home DIR] [--yes] PATH...");
            std::process::exit(2);
        }
    }
}

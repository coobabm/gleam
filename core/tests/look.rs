//! 真的解码：同一段画面压成两种编码、两种大小，和另一套画面，能不能分清；坏文件不能弄崩整个应用。
//! 样片在 fixtures/pictures.json 里，每个 8 KB，测试时写进 CARGO_TARGET_TMPDIR。

mod common;

use common::*;
use gleam_core::look::{difference, spots, thumbs, At, SAME_PICTURE};
use gleam_core::video::{self, CheckRequest, VideoOptions};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::{Duration, SystemTime};

fn sample(name: &str) -> Vec<u8> {
    let v: serde_json::Value = serde_json::from_str(include_str!("fixtures/pictures.json")).unwrap();
    let digit = |c: u8| match c {
        b'A'..=b'Z' => c - b'A',
        b'a'..=b'z' => c - b'a' + 26,
        b'0'..=b'9' => c - b'0' + 52,
        b'+' => 62,
        _ => 63,
    } as u32;
    let text = v[name].as_str().unwrap().trim_end_matches('=').as_bytes();
    let four = |c: &[u8]| c.iter().fold(0, |a, &b| a << 6 | digit(b)) << (6 * (4 - c.len()));
    text.chunks(4).flat_map(|c| four(c).to_be_bytes()[1..c.len()].to_vec()).collect()
}

fn put(dir: &Path, name: &str, body: &[u8]) -> PathBuf {
    let p = dir.join(name);
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(&p, body).unwrap();
    p
}

const AT: [At; 4] = [At::Second(0.55), At::Second(2.05), At::Second(3.75), At::Second(5.45)];

#[test]
fn re_encodes_match_and_other_pictures_do_not() {
    let d = fresh("look-pairs");
    let get = |n: &str| thumbs(&put(&d, n, &sample(n)), &AT).into_iter().map(Option::unwrap).collect::<Vec<_>>();
    let (a, b, c) = (get("same-h264.mp4"), get("same-hevc.mp4"), get("other-h264.mp4"));
    for i in 0..AT.len() {
        let (same, other) = (difference(&a[i], &b[i]), difference(&a[i], &c[i]));
        assert!(same < SAME_PICTURE / 2.0 && other > SAME_PICTURE, "{i}: {same:.1} {other:.1}");
    }
    // 编号图片和视频里同一帧比（第 20 帧，每秒 10 帧）。
    let still = thumbs(&put(&d, "frame-020.png", &sample("frame-020.png")), &[At::Still]).pop().unwrap().unwrap();
    // 测试画面是最饱和的几种颜色，视频又没写用的哪套颜色矩阵，差得比真片子大。
    assert!(difference(&still, &a[1]) < SAME_PICTURE && difference(&still, &c[1]) > SAME_PICTURE);
    // 超出结尾的时间取不出来，不能拿最后一帧顶上。
    assert!(thumbs(&d.join("same-h264.mp4"), &[At::Second(60.0)])[0].is_none());
    // 文件头写坏时算出来的怪时间，不能崩。
    let odd = [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, -1.0, 1e300, 0.0];
    assert_eq!(thumbs(&d.join("same-h264.mp4"), &odd.map(At::Second)).len(), 6);
    for t in odd {
        assert_eq!(spots(&d.join("same-h264.mp4"), t, &[0.5, 0.9]).len(), 2);
    }
    // 挑出来的点不晚于原来的位置，还在片子里，取得出画面。
    let at = spots(&d.join("same-h264.mp4"), 6.0, &[0.1, 0.5, 0.9]);
    assert!(at.iter().zip([0.6, 3.0, 5.4]).all(|(t, q)| *t > 0.0 && *t <= q) && at.is_sorted(), "{at:?}");
    assert!(thumbs(&d.join("same-hevc.mp4"), &at.iter().map(|t| At::Second(*t)).collect::<Vec<_>>()).iter().all(Option::is_some));
}

/// 坏的、空的、不是视频的、名字带怪字符的：取不出来就是 None，不能崩。
#[test]
fn damaged_files_give_nothing() {
    let d = fresh("look-damaged");
    let good = sample("same-h264.mp4");
    let mut noise = good.clone();
    let half = noise.len() / 2;
    noise[half..].iter_mut().enumerate().for_each(|(i, b)| *b = (i * 7919 % 251) as u8);
    let mut list = vec![
        put(&d, "empty.mp4", b""),
        put(&d, "text.mp4", b"hello"),
        put(&d, "zeros.mov", &[0; 5000]),
        put(&d, "cut.mp4", &good[..700]),
        put(&d, "x.png", b"\x89PNG\r\n\x1a\nxxxxxxxx"),
        put(&d, "x.jpg", b"\xff\xd8\xff"),
        put(&d, "x.webp", b"RIFF"),
        d.join("没有这个.mp4"),
        d.clone(),
    ];
    for p in &list {
        assert!(thumbs(p, &AT).iter().chain(&thumbs(p, &[At::Still])).all(Option::is_none), "{}", p.display());
    }
    list.push(put(&d, "noise.mp4", &noise));
    for p in list.iter().rev().cycle().take(60) {
        thumbs(p, &AT);
    }
    assert!(thumbs(&put(&d, "怪 名\"字'\n%20.mp4", &good), &AT).iter().all(Option::is_some));
}

/// 从头到尾走一遍真的解码：和成品画面一样的母版默认勾选，画面不同的不勾，核对时也提醒。
#[test]
fn scan_decodes_for_real() {
    let home = fresh("look-scan").join("home");
    let p = home.join("Projects/p");
    put(&p, "remotion.config.ts", b"");
    // 后面补一块 free，凑够「值得列」的大小。
    let film = |name: &str, body: &str, days: u64| {
        let mut b = sample(body);
        let pad = (2u32 << 20) - b.len() as u32;
        b.extend(pad.to_be_bytes());
        b.extend(b"free");
        let at = put(&p, name, &b);
        let f = fs::File::options().write(true).open(&at).unwrap();
        f.set_len(2 << 20).unwrap();
        f.set_modified(SystemTime::now() - Duration::from_secs(days * 86_400)).unwrap();
        at
    };
    let old = SystemTime::now() - Duration::from_secs(40 * 86_400);
    fs::File::options().write(true).open(p.join("remotion.config.ts")).unwrap().set_modified(old).unwrap();
    let fin = film("成片/海.mp4", "same-hevc.mp4", 20);
    let same = film("out/海-raw.mp4", "same-h264.mp4", 25);
    let other = film("out/海-raw2.mp4", "other-h264.mp4", 25);
    let opts = VideoOptions { home: Some(s(&home)), ..Default::default() };
    let r = video::scan(&opts, &AtomicBool::new(false), &|_| {}).unwrap();
    let item = |p: &Path| r.projects[0].groups.iter().flat_map(|g| &g.items).find(|i| i.path == s(p)).unwrap().clone();
    let (a, b) = (item(&same), item(&other));
    assert!(a.selected && a.meta.finished == Some(s(&fin)), "{a:?}");
    assert!(!b.selected && b.reason.contains("画面和成品不一样") && b.meta.finished.is_none(), "{b:?}");
    let req = CheckRequest { home: Some(s(&home)), paths: vec![s(&same), s(&other)], ..Default::default() };
    let c = video::check(&req, &AtomicBool::new(false)).unwrap();
    assert!(c.ok[0].warn.is_empty(), "{c:?}");
    assert_eq!(c.ok[1].warn, ["different_cut"]);
}

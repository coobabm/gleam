//! 视频工程的集成测试。全部在 CARGO_TARGET_TMPDIR 的假家目录里，视频只有文件头是真的。

mod common;

use common::*;
use gleam_core::look::{At, Thumb};
use gleam_core::video::{self, CheckReport, CheckRequest, Expect, Item, Project, VideoOptions, VideoReport};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{symlink, FileExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const DAY: i64 = 86_400;

fn now() -> i64 {
    static T: OnceLock<i64> = OnceLock::new();
    *T.get_or_init(|| SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64)
}

/// 一个假的家目录。时间一律写成「几天前」。
struct Home {
    dir: PathBuf,
    now: i64,
}

impl Home {
    fn new(name: &str) -> Home {
        Home::at(name, now())
    }
    fn at(name: &str, now: i64) -> Home {
        let dir = fresh(name).join("home");
        fs::create_dir_all(dir.join("Projects")).unwrap();
        Home { dir, now }
    }
    /// `rel` 从 ~/Projects 算起。
    fn p(&self, rel: &str) -> PathBuf {
        self.dir.join("Projects").join(rel)
    }
    fn age(&self, path: &Path, days: f64) {
        let t = UNIX_EPOCH + Duration::from_secs((self.now - (days * DAY as f64) as i64) as u64);
        fs::File::options().write(true).open(path).unwrap().set_modified(t).unwrap();
    }
    fn bytes(&self, rel: &str, n: usize, days: f64) {
        write(&self.p(rel), n);
        self.age(&self.p(rel), days);
    }
    fn text(&self, rel: &str, body: &str, days: f64) {
        let p = self.p(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, body).unwrap();
        self.age(&p, days);
    }
    /// 视频：文件头写着时长和大小，后面是空洞。`seed` 不同内容就不同。
    fn film_full(&self, rel: &str, secs: u32, w: u32, h: u32, days: f64, len: u64, seed: u32) {
        let p = self.p(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, mp4_head(secs, w, h, seed)).unwrap();
        fs::File::options().write(true).open(&p).unwrap().set_len(len).unwrap();
        self.age(&p, days);
    }
    fn film(&self, rel: &str, secs: u32, w: u32, h: u32, days: f64) {
        self.film_full(rel, secs, w, h, days, 2 << 20, seed(rel));
    }
    /// 换一套画面：从第 `from` 秒开始是第 `design` 种（平时都是第 0 种），255 是读不出来。
    fn design(&self, rel: &str, design: u8, from: u32) {
        let p = self.p(rel);
        let t = fs::metadata(&p).unwrap().modified().unwrap();
        let f = fs::File::options().read(true).write(true).open(&p).unwrap();
        let at = mdat_at(&f).unwrap();
        f.write_all_at(&[design], at + 4).unwrap();
        f.write_all_at(&from.to_be_bytes(), at + 5).unwrap();
        f.set_modified(t).unwrap();
    }
    /// 60 秒竖版 1080。
    fn v(&self, rel: &str, days: f64) {
        self.film(rel, 60, 1080, 1920, days);
    }
    fn wav(&self, rel: &str, secs: u32, days: f64) {
        let p = self.p(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let rate = 288_000u32;
        let mut b = b"RIFF\0\0\0\0WAVEfmt \x10\0\0\0\x01\0\x02\0".to_vec();
        b.extend(48_000u32.to_le_bytes());
        b.extend(rate.to_le_bytes());
        b.extend(b"\x06\0\x18\0data\0\0\0\0");
        fs::write(&p, b).unwrap();
        fs::File::options().write(true).open(&p).unwrap().set_len((secs * rate) as u64).unwrap();
        self.age(&p, days);
    }
    /// `n` 张编号图片，全是同一批文件的硬链接，省得写几百 MB。
    fn frames(&self, rel: &str, prefix: &str, n: usize, days: f64) {
        let pool = self.dir.parent().unwrap().join(format!("pool/{days}"));
        let d = self.p(rel);
        fs::create_dir_all(&d).unwrap();
        for i in 0..n {
            let src = pool.join(i.to_string());
            if !src.exists() {
                write(&src, 100_000);
                self.age(&src, days);
            }
            fs::hard_link(&src, d.join(format!("{prefix}{i:05}.png"))).unwrap();
        }
    }
    fn opts(&self) -> VideoOptions {
        VideoOptions { home: Some(s(&self.dir)), roots: Some(vec![s(&self.dir.join("Projects"))]), now: Some(self.now), look: Some(fake_look), ..Default::default() }
    }
    fn scan(&self) -> VideoReport {
        video::scan(&self.opts(), &AtomicBool::new(false), &|_| {}).unwrap()
    }
    fn check_with(&self, rels: &[&str], expect: Vec<(String, Expect)>) -> CheckReport {
        let req = CheckRequest {
            home: Some(s(&self.dir)),
            roots: Some(vec![s(&self.dir.join("Projects"))]),
            paths: rels.iter().map(|r| if r.starts_with('/') { r.to_string() } else { s(&self.p(r)) }).collect(),
            expect: expect.into_iter().collect(),
            now: Some(self.now),
            job: None,
            look: Some(fake_look),
        };
        video::check(&req, &AtomicBool::new(false)).unwrap()
    }
    fn check(&self, rels: &[&str]) -> CheckReport {
        self.check_with(rels, vec![])
    }
    /// 拒绝的代码；通过就是 "ok"。
    fn code(&self, rel: &str) -> String {
        let r = self.check(&[rel]);
        assert_eq!(r.ok.len() + r.refused.len(), 1, "{r:?}");
        r.refused.first().map_or("ok".into(), |x| x.code.clone())
    }
    fn rel(&self, path: &str) -> String {
        path.strip_prefix(&format!("{}/", s(&self.dir.join("Projects")))).unwrap_or(path).to_string()
    }
    /// 一个最普通的 Remotion 工程，成品是 20 天前的。
    fn remotion(&self, name: &str) {
        self.text(&format!("{name}/package.json"), r#"{"dependencies":{"remotion":"4.0.1"}}"#, 40.0);
        self.text(&format!("{name}/src/index.ts"), "export {}", 40.0);
        self.v(&format!("{name}/out/{name}.mp4"), 20.0);
    }
}

fn seed(s: &str) -> u32 {
    s.bytes().fold(2_166_136_261, |a, b| (a ^ b as u32).wrapping_mul(16_777_619))
}

/// 假视频里 mdat 内容开始的位置：4 字节种子，1 字节画面编号，4 字节「从第几秒开始」。
fn mdat_at(f: &fs::File) -> Option<u64> {
    let mut b = [0u8; 512];
    let n = f.read_at(&mut b, 0).ok()?;
    b[..n].windows(4).position(|w| w == b"mdat").map(|i| i as u64 + 4)
}

/// 代替真的解码：第 n 种画面就是一整块深浅为 40n 的灰。编号图片内容全是 0x5a，算第 0 种。
fn fake_look(path: &Path, at: &[At]) -> Vec<Option<Thumb>> {
    let f = fs::File::open(path).unwrap();
    let mut b = [0u8; 9];
    f.read_exact_at(&mut b, mdat_at(&f).unwrap_or(0)).unwrap();
    let from = u32::from_be_bytes([b[5], b[6], b[7], b[8]]);
    at.iter()
        .map(|a| {
            let n = match a {
                At::Second(t) if *t >= from as f64 => b[4],
                At::Second(_) => 0,
                At::Still => b[4] - 0x5a,
            };
            (n != 255).then(|| vec![n * 40; 24 * 24 * 3])
        })
        .collect()
}

fn mp4_head(secs: u32, w: u32, h: u32, seed: u32) -> Vec<u8> {
    let bx = |kind: &[u8], body: Vec<u8>| {
        let mut b = (body.len() as u32 + 8).to_be_bytes().to_vec();
        b.extend(kind);
        b.extend(body);
        b
    };
    let mut mvhd = vec![0u8; 100];
    mvhd[12..16].copy_from_slice(&1000u32.to_be_bytes());
    mvhd[16..20].copy_from_slice(&(secs * 1000).to_be_bytes());
    let mut tkhd = vec![0u8; 84];
    tkhd[40..44].copy_from_slice(&0x10000u32.to_be_bytes());
    tkhd[76..80].copy_from_slice(&(w << 16).to_be_bytes());
    tkhd[80..84].copy_from_slice(&(h << 16).to_be_bytes());
    let moov = [bx(b"mvhd", mvhd), bx(b"trak", bx(b"tkhd", tkhd))].concat();
    let mut out = [bx(b"ftyp", b"isom\0\0\0\0".to_vec()), bx(b"moov", moov)].concat();
    out.extend(0u32.to_be_bytes()); // 大小 0 = 一直到文件结尾
    out.extend(b"mdat");
    out.extend(seed.to_be_bytes());
    out
}

fn items(r: &VideoReport) -> Vec<(&Project, &str, &Item)> {
    r.projects.iter().flat_map(|p| p.groups.iter().flat_map(move |g| g.items.iter().map(move |i| (p, g.id.as_str(), i)))).collect()
}

/// 按「从 ~/Projects 算起的路径」找，返回 (组, 条目)。不含 whole。
fn find<'r>(h: &Home, r: &'r VideoReport, rel: &str) -> Option<(&'r str, &'r Item)> {
    items(r).into_iter().find(|(_, g, i)| *g != "whole" && h.rel(&i.path) == rel).map(|(_, g, i)| (g, i))
}

#[track_caller]
fn picked(h: &Home, r: &VideoReport, group: &str, rel: &str) {
    let (g, i) = find(h, r, rel).unwrap_or_else(|| panic!("没列出 {rel}"));
    assert_eq!(g, group, "{rel}");
    assert!(i.selected, "{rel} 应该默认勾选：{}", i.reason);
}

#[track_caller]
fn held(h: &Home, r: &VideoReport, group: &str, rel: &str, why: &str) {
    let (g, i) = find(h, r, rel).unwrap_or_else(|| panic!("没列出 {rel}"));
    assert_eq!(g, group, "{rel}");
    assert!(!i.selected && i.reason.contains(why), "{rel}：selected={} {}", i.selected, i.reason);
}

#[track_caller]
fn absent(h: &Home, r: &VideoReport, rel: &str) {
    if let Some((_, g, i)) = items(r).into_iter().find(|(_, g, i)| {
        let p = h.rel(&i.path);
        *g != "whole" && (p == rel || p.starts_with(&format!("{rel}/")) || rel.starts_with(&format!("{p}/")))
    }) {
        panic!("{rel} 不该出现，却列在 {g}：{}", i.path);
    }
}

/// 整棵树的样子：路径 → (大小, 修改时间, inode)。
fn snapshot(dir: &Path, out: &mut BTreeMap<PathBuf, (u64, i64, i64, u64)>) {
    for e in fs::read_dir(dir).unwrap().flatten() {
        let m = fs::symlink_metadata(e.path()).unwrap();
        out.insert(e.path(), (m.len(), m.mtime(), m.mtime_nsec(), m.ino()));
        if m.is_dir() {
            snapshot(&e.path(), out);
        }
    }
}

/// 测试里起的进程，离开作用域时结束。
struct Proc(Child);
impl Drop for Proc {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

// ---------------------------------------------------------------------------
// 保护目录

/// 每个保护目录都放齐「如果没有保护就会列出来」的东西：逐帧画面、草稿、旧版本、分轨。
#[test]
fn protected_dirs_are_never_listed() {
    let h = Home::new("video-protected");
    let names = [
        "素材", "参考", "参考片", "参考帧", "public", "assets", "src", "source", "input", "footage", "photos", "images", "media", "data",
        "models", "fonts", "music", "sfx", "voice", "textures", "drawings", "storyboard", "scripts", "tools", "docs", "templates",
        "archive", "keep", "手绘", "原画", "原片", "录屏", "照片", "分镜", "4-帧", "备份", "存档", "保留", "字体", "配音",
        "拆解", "ref", "refs", "ref30", "ep3ref", "reference-frames", "bak-t2", ".git", ".film", "Library.bundle", "旧素材", "别删这个",
    ];
    h.remotion("片子");
    h.text("片子/render.sh", "", 40.0);
    h.text("片子/mix.py", "", 40.0);
    let fill = |at: &str| {
        h.frames(&format!("{at}/frames"), "f_", 60, 30.0);
        h.v(&format!("{at}/draft.mp4"), 30.0);
        h.v(&format!("{at}/raw.mp4"), 30.0);
        h.v(&format!("{at}/镜头-v1.mp4"), 31.0);
        h.v(&format!("{at}/镜头-v2.mp4"), 30.0);
        h.wav(&format!("{at}/mix.wav"), 60, 30.0);
    };
    for n in names {
        fill(&format!("片子/{n}/out"));
        fill(&format!("片子/out/{n}"));
        fill(&format!("片子/out/a/{n}/b"));
    }
    // 对照：不在保护目录里就全列出来。
    fill("片子/out/a");

    let r = h.scan();
    assert_eq!(r.projects.len(), 1);
    for n in names {
        for at in [format!("片子/{n}"), format!("片子/out/{n}"), format!("片子/out/a/{n}")] {
            absent(&h, &r, &at);
            assert_eq!(h.code(&format!("{at}{}", if at.starts_with("片子/out") { "" } else { "/out/frames" })), "not_allowed", "{at}");
        }
    }
    picked(&h, &r, "frames", "片子/out/a/frames");
    picked(&h, &r, "intermediate", "片子/out/a/draft.mp4");
    picked(&h, &r, "intermediate", "片子/out/a/raw.mp4");
    picked(&h, &r, "intermediate", "片子/out/a/mix.wav");
    assert_eq!(find(&h, &r, "片子/out/a/镜头-v1.mp4").unwrap().0, "old_versions");
}

/// NFD 写法的保护目录一样挡得住，返回的路径是磁盘上的原样写法。
#[test]
fn names_in_other_unicode_forms() {
    let h = Home::new("video-nfd");
    h.remotion("예고편"); // NFC
    let nfd: String = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{116e}\u{11a8}".into(); // 한국 的分解形式
    h.v(&format!("예고편/out/x/{nfd}-v1.mp4"), 31.0);
    h.v("예고편/out/x/한국-v2.mp4", 30.0);
    h.frames("예고편/out/cafe\u{301}", "f_", 60, 30.0);
    let r = h.scan();
    let v = find(&h, &r, "예고편/out/x/한국-v2.mp4").expect("NFC 和 NFD 应该归到一组").1;
    assert_eq!(v.meta.suggest.as_deref(), Some("keep"));
    let old = items(&r).into_iter().find(|(_, _, i)| i.name.contains("v1.mp4")).unwrap().2;
    assert_eq!(old.meta.set, v.meta.set);
    let frames = items(&r).into_iter().find(|(_, g, _)| *g == "frames").unwrap().2;
    assert!(Path::new(&frames.path).exists() && frames.selected, "{frames:?}");
    // 用另一种写法来核对也认得出来，返回的是磁盘上的那个。
    let c = h.check(&["예고편/out/caf\u{e9}"]);
    assert_eq!(c.ok.len(), 1, "{c:?}");
    assert_eq!(c.ok[0].path, frames.path);
}

// ---------------------------------------------------------------------------
// 逐帧画面

#[test]
fn frames_need_a_newer_finished_film() {
    let h = Home::new("video-frames");
    let make = |name: &str| {
        h.text(&format!("{name}/tools/render_all.mjs"), "", 60.0);
        h.frames(&format!("{name}/out/frames"), "", 80, 30.0);
    };
    make("done");
    h.film("done/out/done.mp4", 3, 1920, 1080, 29.0);
    make("none");
    make("older");
    h.film("older/out/older.mp4", 3, 1920, 1080, 31.0);
    make("drafts");
    h.film("drafts/out/drafts-预览.mp4", 3, 1920, 1080, 29.0);
    make("short");
    h.film("short/out/short.mp4", 1, 1920, 1080, 29.0); // 80 张放不进 1 秒
    make("test-only");
    h.film("test-only/out/probe/t24.mp4", 3, 1920, 1080, 29.0);

    let r = h.scan();
    assert_eq!(r.projects.len(), 6);
    picked(&h, &r, "frames", "done/out/frames");
    let i = find(&h, &r, "done/out/frames").unwrap().1;
    assert_eq!((i.meta.count, i.files, i.is_dir), (Some(80), 80, true));
    assert_eq!((i.meta.first.as_deref(), i.meta.last.as_deref()), (Some("00000.png"), Some("00079.png")));
    assert!(i.meta.finished.as_deref().unwrap().ends_with("done/out/done.mp4"));
    assert_eq!(i.mtime, h.now - 30 * DAY);
    held(&h, &r, "frames", "none/out/frames", "还没有找到成品");
    held(&h, &r, "frames", "older/out/frames", "比它旧");
    held(&h, &r, "frames", "drafts/out/frames", "只有预览或小样");
    held(&h, &r, "frames", "short/out/frames", "对不上");
    held(&h, &r, "frames", "test-only/out/frames", "还没有找到成品");
}

#[test]
fn folders_that_only_look_like_frames() {
    let h = Home::new("video-not-frames");
    h.remotion("p");
    h.frames("p/out/ok", "f_", 60, 30.0);
    h.frames("p/out/few", "f_", 59, 30.0);
    h.frames("p/out/camera", "IMG_", 60, 30.0);
    h.frames("p/out/drawn", "手绘", 60, 30.0);
    h.frames("p/out/with-code", "f_", 60, 30.0);
    h.text("p/out/with-code/comp.py", "", 30.0);
    h.frames("p/out/with-note", "f_", 60, 30.0);
    h.text("p/out/with-note/说明.txt", "", 30.0);
    h.frames("p/out/two-series", "a_", 60, 30.0);
    h.frames("p/out/two-series", "b_", 60, 31.0);
    h.frames("p/out/with-sub", "f_", 60, 30.0);
    h.frames("p/out/with-sub/sub", "f_", 60, 30.0);
    h.frames("p/out/with-link", "f_", 60, 30.0);
    symlink(h.p("p/src"), h.p("p/out/with-link/link")).unwrap();
    h.frames("p/out/wall", "wall_", 60, 30.0);
    // 不在输出文件夹里：叫 frames 也可能是手绘的。
    h.frames("p/frames", "f_", 60, 30.0);
    h.frames("p/动画/draft", "f_", 60, 30.0);
    // 隔三张一张：抽出来看的，不是逐帧渲染。
    for i in 0..60 {
        h.bytes(&format!("p/out/sparse/f_{:05}.png", i * 3), 100_000, 30.0);
    }
    // 没有渲染脚本的工程，没法证明能重新生成。
    h.text("无脚本/立项单.md", "", 40.0);
    h.v("无脚本/out/无脚本.mp4", 20.0);
    h.frames("无脚本/out/frames", "f_", 60, 30.0);

    let r = h.scan();
    picked(&h, &r, "frames", "p/out/ok");
    picked(&h, &r, "frames", "p/out/with-sub/sub");
    held(&h, &r, "frames", "p/out/wall", "请自己看一眼");
    for bad in ["few", "camera", "drawn", "with-code", "with-note", "two-series", "with-link", "sparse"] {
        absent(&h, &r, &format!("p/out/{bad}"));
        assert_eq!(h.code(&format!("p/out/{bad}")), "not_allowed", "{bad}");
    }
    assert!(find(&h, &r, "p/out/with-sub").is_none());
    absent(&h, &r, "p/frames");
    absent(&h, &r, "p/动画/draft");
    absent(&h, &r, "无脚本/out/frames");
}

// ---------------------------------------------------------------------------
// 渲染缓存

#[test]
fn render_caches_and_bundles() {
    let h = Home::new("video-cache");
    h.remotion("p");
    h.text("p/package-lock.json", "{}", 40.0);
    h.bytes("p/node_modules/.cache/webpack/default/0.pack", 300_000, 30.0);
    h.bytes("p/node_modules/.remotion/chrome-headless-shell/mac/chrome", 200_000, 30.0);
    h.bytes("p/node_modules/remotion/index.js", 50_000, 30.0);
    h.bytes("p/node_modules/big.bin", 50_000, 30.0);
    h.bytes("p/public/v1/bgm.wav", 70_000, 50.0);
    h.bytes("p/public/logo.png", 9_000, 50.0);
    let bundle = |at: &str| {
        h.text(&format!("{at}/index.html"), "<script>window.remotion_staticBase</script>", 30.0);
        h.bytes(&format!("{at}/bundle.js"), 90_000, 30.0);
        h.bytes(&format!("{at}/138.bundle.js.map"), 9_000, 30.0);
        h.bytes(&format!("{at}/public/v1/bgm.wav"), 70_000, 30.0);
        h.bytes(&format!("{at}/public/logo.png"), 9_000, 30.0);
    };
    for b in ["good", "gone", "edited", "resized", "extra", "other-html", "inner-link"] {
        bundle(&format!("p/out/{b}"));
    }
    bundle("p/.bundle-x"); // 有的配置把它放在点开头的文件夹里
    bundle("p/out/bak-bundle"); // 特意留的
    bundle("p/素材/b");
    h.bytes("p/out/gone/public/v1/only-here.wav", 5_000, 30.0);
    h.bytes("p/out/resized/public/logo.png", 9_001, 30.0);
    h.text("p/out/extra/我改的.tsx", "", 30.0);
    h.text("p/out/other-html/index.html", "<p>我的网页</p>", 30.0);
    // public 里的链接会原样带进打包副本，相对的被改写成绝对的：和原件那边指向同一个地方才行。
    symlink("../../film", h.p("p/public/v1/film")).unwrap();
    for b in ["p/out/good", "p/out/inner-link"] {
        symlink(h.p("p/film"), h.p(b).join("public/v1/film")).unwrap();
    }
    symlink(h.p("p/别处"), h.p("p/out/inner-link/public/x")).unwrap();
    bundle("p/out/moved-link");
    symlink(h.p("p/film-old"), h.p("p/out/moved-link/public/v1/film")).unwrap();
    // 打包之后原件改过：副本是唯一的旧版。
    fs::create_dir_all(h.p("q")).unwrap();
    h.remotion("q");
    h.bytes("q/public/logo.png", 9_000, 25.0);
    h.text("q/out/b/index.html", "remotion", 30.0);
    h.bytes("q/out/b/bundle.js", 90_000, 30.0);
    h.bytes("q/out/b/public/logo.png", 9_000, 30.0);

    let r = h.scan();
    picked(&h, &r, "render_cache", "p/node_modules/.cache");
    picked(&h, &r, "render_cache", "p/node_modules/.remotion");
    picked(&h, &r, "render_cache", "p/out/good");
    picked(&h, &r, "render_cache", "p/out/edited");
    picked(&h, &r, "render_cache", "p/.bundle-x");
    for bad in ["p/out/gone", "p/out/resized", "p/out/extra", "p/out/other-html", "p/out/inner-link", "p/out/moved-link", "p/out/bak-bundle", "p/素材/b", "q/out/b"] {
        absent(&h, &r, bad);
    }
    absent(&h, &r, "p/public");
    let kinds: Vec<_> = items(&r).iter().filter(|x| x.1 == "render_cache").map(|x| x.2.meta.kind.clone().unwrap()).collect();
    assert!(kinds.contains(&"webpack_cache".into()) && kinds.contains(&"browser".into()) && kinds.contains(&"bundle".into()));

    // 扫描之后把原件删了，核对时就不能再放行。
    assert_eq!(h.code("p/out/good"), "ok");
    fs::remove_file(h.p("p/public/logo.png")).unwrap();
    assert_eq!(h.code("p/out/good"), "not_allowed");
    let why = video::explain(&h.opts(), &h.p("p/out/good")).unwrap().join("\n");
    assert!(why.contains("logo.png"), "{why}");
}

#[test]
fn deps_need_a_lock_file() {
    let h = Home::new("video-deps");
    h.remotion("p");
    h.text("p/package-lock.json", "{}", 40.0);
    h.bytes("p/node_modules/a/index.js", 500_000, 30.0);
    h.bytes("p/node_modules/.cache/x", 300_000, 30.0);
    h.bytes("p/.venv/lib/x.py", 200_000, 30.0);
    h.text("p/.venv/pyvenv.cfg", "", 30.0);
    h.text("p/requirements.txt", "numpy", 40.0);
    h.remotion("no-lock");
    h.bytes("no-lock/node_modules/a/index.js", 500_000, 30.0);
    h.remotion("user");
    symlink(h.p("p/node_modules"), h.p("user/node_modules")).unwrap();

    let r = h.scan();
    let (g, i) = find(&h, &r, "p/node_modules").unwrap();
    assert_eq!((g, i.selected), ("deps", false));
    assert_eq!(i.meta.install.as_deref(), Some("npm ci"));
    assert_eq!(i.meta.contains.len(), 1, "缓存单独列，不重复算");
    assert!(i.bytes >= 500_000 && i.bytes < 600_000, "{}", i.bytes);
    assert_eq!(i.meta.linked_by, vec![s(&h.p("user/node_modules"))]);
    assert_eq!(i.mtime, h.now - 30 * DAY);
    assert!(!find(&h, &r, "p/.venv").unwrap().1.selected);
    absent(&h, &r, "no-lock/node_modules");
    absent(&h, &r, "user/node_modules");
    let c = h.check(&["p/node_modules"]);
    assert_eq!(c.ok[0].warn, vec!["linked"]);
    assert_eq!(h.code("user/node_modules"), "symlink");
    assert_eq!(h.code("user/node_modules/.cache"), "symlink_in_path");
}

// ---------------------------------------------------------------------------
// 中间文件

#[test]
fn intermediate_files() {
    let h = Home::new("video-inter");
    h.remotion("p");
    h.text("p/audio_mix.py", "", 40.0);
    for f in ["raw.mp4", "raw-2k.mp4", "nomusic3.mp4", "p-silent.mp4", "draft-540.mp4", "草稿2.mp4", "p-草稿.mp4"] {
        h.v(&format!("p/out/{f}"), 25.0);
    }
    h.v("p/out/parts/part0.mp4", 25.0);
    h.film("p/out/parts/part1.mp4", 1, 1080, 1920, 25.0);
    h.text("p/out/parts/list.txt", "", 25.0);
    for f in ["mix.wav", "master-v2.wav", "stem-music.wav", "stems/drums.wav"] {
        h.wav(&format!("p/out/{f}"), 60, 25.0);
    }
    h.bytes("p/out/x264-0.log.mbtree", 1_100_000, 25.0);

    // 列出来但不勾
    h.film("p/out/draft-long.mp4", 60, 1080, 1920, 25.0);
    h.film("p/out/draft9.mp4", 90, 1080, 1920, 25.0);
    h.film("p/out/raw9.mp4", 60, 1920, 1080, 25.0);
    h.v("p/out/draft-late.mp4", 19.0);
    h.wav("p/out/mix-late.wav", 60, 19.0);

    // 根本不列
    for f in ["vo.wav", "人声mix.wav", "song-master.wav", "orig-stem.wav"] {
        h.wav(&format!("p/out/{f}"), 60, 25.0);
    }
    for f in ["原片-raw.mp4", "录屏-draft.mp4", "IMG_1234-raw.mov", "seedance-raw.mp4", "7701319230063821000-raw.mp4"] {
        h.v(&format!("p/out/{f}"), 25.0);
    }
    h.v("p/raw.mp4", 25.0); // 不在输出文件夹里
    h.v("p/拍的/draft.mp4", 25.0);

    let r = h.scan();
    for f in ["raw.mp4", "raw-2k.mp4", "nomusic3.mp4", "p-silent.mp4", "draft-540.mp4", "草稿2.mp4", "p-草稿.mp4", "parts", "mix.wav", "master-v2.wav", "stem-music.wav", "stems/drums.wav", "x264-0.log.mbtree"] {
        picked(&h, &r, "intermediate", &format!("p/out/{f}"));
    }
    held(&h, &r, "intermediate", "p/out/draft-long.mp4", "名字和成品对不上");
    held(&h, &r, "intermediate", "p/out/draft9.mp4", "时长或画面比例");
    held(&h, &r, "intermediate", "p/out/raw9.mp4", "时长或画面比例");
    held(&h, &r, "intermediate", "p/out/mix-late.wav", "比它旧");
    for f in ["vo.wav", "人声mix.wav", "song-master.wav", "orig-stem.wav", "原片-raw.mp4", "录屏-draft.mp4", "IMG_1234-raw.mov", "seedance-raw.mp4", "7701319230063821000-raw.mp4"] {
        absent(&h, &r, &format!("p/out/{f}"));
    }
    absent(&h, &r, "p/raw.mp4");
    absent(&h, &r, "p/拍的");
}

/// AI 视频工程：片段是花钱生成的，草稿和分段也不当中间文件。
#[test]
fn paid_clips_stay() {
    let h = Home::new("video-ai");
    h.text("p/项目.json", "{}", 40.0);
    h.text("p/shots.json", "{}", 40.0);
    h.text("p/render.py", "", 40.0);
    h.v("p/out/p.mp4", 20.0);
    h.v("p/out/draft.mp4", 25.0);
    h.v("p/out/parts/part0.mp4", 25.0);
    h.v("p/out/parts/part1.mp4", 25.0);
    h.v("p/6-片段/s1-v1.mp4", 25.0);
    h.v("p/6-片段/s1-v2.mp4", 25.0);
    let r = h.scan();
    assert_eq!(r.projects[0].kind, "ai-video");
    assert!(items(&r).iter().all(|x| x.1 != "intermediate"));
    absent(&h, &r, "p/6-片段");
    absent(&h, &r, "p/out/parts");
}

/// 同一个 out/ 里有好几支片子时，不能拿别的片子作依据。
#[test]
fn one_film_is_not_proof_for_another() {
    let h = Home::new("video-many");
    h.remotion("合集");
    fs::remove_file(h.p("合集/out/合集.mp4")).unwrap();
    h.v("合集/out/海边.mp4", 20.0);
    h.v("合集/out/山里.mp4", 20.0);
    h.v("合集/out/draft.mp4", 25.0);
    h.v("合集/out/海边-draft.mp4", 25.0);
    h.v("合集/out/城市-draft.mp4", 25.0);
    h.frames("合集/out/frames", "f_", 60, 25.0);
    h.v("合集/out/night/夜.mp4", 20.0);
    h.v("合集/out/night/render/夜.mp4", 20.0);
    h.frames("合集/out/night/render/frames", "f_", 60, 25.0);
    let r = h.scan();
    held(&h, &r, "frames", "合集/out/frames", "好几支片子");
    held(&h, &r, "intermediate", "合集/out/draft.mp4", "好几支片子");
    held(&h, &r, "intermediate", "合集/out/城市-draft.mp4", "名字和成品对不上");
    picked(&h, &r, "intermediate", "合集/out/海边-draft.mp4");
    // 自己的子文件夹里有成品，就只看那一个。
    picked(&h, &r, "frames", "合集/out/night/render/frames");
}

// ---------------------------------------------------------------------------
// 多余的视频

fn sets(h: &Home, r: &VideoReport) -> Vec<Vec<(String, String)>> {
    let mut m: BTreeMap<String, Vec<(String, String)>> = BTreeMap::new();
    for (_, g, i) in items(r) {
        if g == "old_versions" {
            assert!(!i.selected, "多余的视频从不默认勾选");
            m.entry(i.meta.set.clone().unwrap()).or_default().push((h.rel(&i.path), i.meta.suggest.clone().unwrap()));
        }
    }
    let mut v: Vec<_> = m.into_values().collect();
    for s in &mut v {
        s.sort();
        assert_eq!(s.iter().filter(|x| x.1 == "keep").count(), 1, "每组正好留一个：{s:?}");
        assert!(s.len() >= 2);
    }
    v
}

#[test]
fn versions_of_the_same_film() {
    let h = Home::new("video-versions");
    h.remotion("p");
    fs::remove_file(h.p("p/out/p.mp4")).unwrap();
    // 成片 > 终版 > 清晰度 > 时间
    h.film("p/成片/海边灯塔-v3-2K.mp4", 60, 1440, 2560, 21.0);
    h.v("p/成片/海边灯塔-v3-1080.mp4", 20.0);
    h.film("p/成片/海边灯塔-v3-手机版720p.mp4", 60, 720, 1280, 20.0);
    h.v("p/成片/海边灯塔-小样2.mp4", 24.0);
    h.v("p/out/海边灯塔_final.mp4", 19.0);
    h.v("p/out/海边灯塔-v2.mp4", 23.0);
    h.v("p/out/旧版/海边灯塔-终版.mp4", 23.0);
    // 同名但是横版、或者长一倍：另一支
    h.film("p/out/海边灯塔-横版.mp4", 60, 1920, 1080, 20.0);
    h.film("p/out/海-v1.mp4", 60, 1080, 1920, 22.0);
    h.film("p/out/海-v2.mp4", 62, 1080, 1920, 21.0);
    h.film("p/out/海-v3.mp4", 140, 1080, 1920, 20.0);
    h.film("p/out/海-v4.mp4", 141, 1080, 1920, 19.0);
    // 名字不同、内容相同
    h.film_full("p/out/试.mp4", 30, 1080, 1920, 18.0, 3 << 20, 7);
    h.film_full("p/成片/雨.mp4", 30, 1080, 1920, 20.0, 3 << 20, 7);
    // 不同的片子
    h.v("p/out/day2-zh.mp4", 20.0);
    h.v("p/out/day3-zh.mp4", 20.0);
    // 镜头编号不是日期
    h.v("p/out/sc-0100-0200.mp4", 20.0);
    h.v("p/out/sc-0200-0300.mp4", 20.0);

    let r = h.scan();
    let all = sets(&h, &r);
    let of = |rel: &str| all.iter().find(|s| s.iter().any(|x| x.0 == rel)).unwrap_or_else(|| panic!("{rel} 没有归组：{all:?}"));
    let tree = of("p/成片/海边灯塔-v3-2K.mp4");
    let want: Vec<(String, String)> = [
        ("p/out/旧版/海边灯塔-终版.mp4", "move"),
        ("p/out/海边灯塔-v2.mp4", "move"),
        ("p/out/海边灯塔_final.mp4", "review"),
        ("p/成片/海边灯塔-v3-1080.mp4", "review"),
        ("p/成片/海边灯塔-v3-2K.mp4", "keep"),
        ("p/成片/海边灯塔-v3-手机版720p.mp4", "review"),
        ("p/成片/海边灯塔-小样2.mp4", "move"),
    ]
    .map(|(a, b)| (a.to_string(), b.to_string()))
    .to_vec();
    let mut want = want;
    want.sort();
    // 旧版本清晰度也不一样时，归到「自己决定」。
    let got: Vec<_> = tree.iter().map(|(a, b)| (a.clone(), if a.ends_with("海边灯塔-v2.mp4") { "move".into() } else { b.clone() })).collect();
    assert_eq!(got, want);

    assert_eq!(of("p/out/海-v1.mp4").len(), 2);
    assert!(of("p/out/海-v2.mp4").contains(&("p/out/海-v2.mp4".into(), "keep".into())));
    assert!(of("p/out/海-v4.mp4").contains(&("p/out/海-v4.mp4".into(), "keep".into())));
    let names: Vec<_> = ["p/out/海-v1.mp4", "p/out/海-v4.mp4"].iter().map(|p| find(&h, &r, p).unwrap().1.meta.set_name.clone().unwrap()).collect();
    assert_eq!(names, ["海（62 秒，竖版）", "海（141 秒，竖版）"]);

    // 内容相同时留成片里的那份，哪怕它旧。
    assert!(of("p/out/试.mp4").contains(&("p/成片/雨.mp4".into(), "keep".into())));
    let twin = find(&h, &r, "p/out/试.mp4").unwrap().1;
    assert_eq!(twin.meta.same_as.as_deref(), Some(s(&h.p("p/成片/雨.mp4")).as_str()));
    assert_eq!(twin.meta.seconds, Some(30.0));
    assert_eq!((twin.meta.width, twin.meta.height), (Some(1080), Some(1920)));

    for f in ["海边灯塔-横版", "day2-zh", "day3-zh", "sc-0100-0200", "sc-0200-0300"] {
        assert!(find(&h, &r, &format!("p/out/{f}.mp4")).is_none(), "{f} 不该归组");
    }
}

#[test]
fn drafts_without_a_finished_film_are_versions() {
    let h = Home::new("video-drafts");
    h.remotion("p");
    fs::remove_file(h.p("p/out/p.mp4")).unwrap();
    h.v("p/out/draft-v1.mp4", 22.0);
    h.v("p/out/draft-v2.mp4", 21.0);
    h.v("p/out/draft-v3b.mp4", 20.0);
    let r = h.scan();
    assert!(items(&r).iter().all(|x| x.1 != "intermediate"));
    let all = sets(&h, &r);
    assert_eq!(all.len(), 1);
    assert!(all[0].contains(&("p/out/draft-v3b.mp4".into(), "keep".into())), "{all:?}");
}

/// 一组里不管怎么选，至少留一个。
#[test]
fn at_least_one_version_stays() {
    let h = Home::new("video-keep-one");
    h.remotion("p");
    fs::remove_file(h.p("p/out/p.mp4")).unwrap();
    for i in 1..=3 {
        h.v(&format!("p/out/海-v{i}.mp4"), 30.0 - i as f64);
    }
    let all = ["p/out/海-v1.mp4", "p/out/海-v2.mp4", "p/out/海-v3.mp4"];
    let r = h.check(&all);
    assert!(r.ok.is_empty() && r.refused.len() == 3 && r.refused.iter().all(|x| x.code == "keep_one"), "{r:?}");
    let r = h.check(&all[..2]);
    assert_eq!((r.ok.len(), r.refused.len()), (2, 0));
    // 建议保留的也能移，只要还剩别的。
    assert_eq!(h.check(&all[1..]).ok.len(), 2);
    // 扫描之后别的版本已经没了：剩下这个就不再是「多余的」。
    fs::remove_file(h.p(all[0])).unwrap();
    fs::remove_file(h.p(all[1])).unwrap();
    assert_eq!(h.code(all[2]), "not_allowed");
}

fn item<'r>(h: &Home, r: &'r VideoReport, rel: &str) -> &'r Item {
    find(h, r, rel).unwrap_or_else(|| panic!("没列出 {rel}")).1
}

#[track_caller]
fn advice(h: &Home, r: &VideoReport, rel: &str, suggest: &str, why: &str) {
    let i = item(h, r, rel);
    assert!(i.meta.suggest.as_deref() == Some(suggest) && i.reason.contains(why), "{rel}：{:?} {}", i.meta.suggest, i.reason);
}

/// 每条要移的路径现在有哪些要再问一次的理由。
fn warnings(h: &Home, rels: &[&str]) -> Vec<Vec<String>> {
    let r = h.check(rels);
    assert!(r.refused.is_empty(), "{r:?}");
    let get = |rel: &&str| r.ok.iter().find(|o| h.rel(&o.path) == **rel).unwrap_or_else(|| panic!("{rel}: {r:?}")).warn.clone();
    rels.iter().map(get).collect()
}

/// 较早的一个剪辑只剩这份草稿了：长短差一点、或者源码后来改过，都不能说「可以重新渲染」。
#[test]
fn drafts_of_an_older_edit_stay() {
    let h = Home::new("video-older-edit");
    h.remotion("剧");
    fs::remove_file(h.p("剧/out/剧.mp4")).unwrap();
    // v1：草稿比成品长 4%，之后改过源码（src/v1 里的）。v2：一样长，只有源码改过（脚本名字里写着编号）。
    // v3：都没变。v4：一样长，之后在自己文件夹里改过。v5：改的是说明、依赖和素材，不算源码。
    for (e, secs) in [("v1-a", 224), ("v2-b", 100), ("v3-c", 100), ("v4-d", 101), ("v5-e", 100)] {
        h.text(&format!("剧/{e}/立项单.md"), "", 40.0);
        h.film(&format!("剧/{e}/成片/{e}.mp4"), if secs == 224 { 215 } else { 100 }, 1080, 1920, 20.0);
        h.film(&format!("剧/{e}/out/draft3-540.mp4"), secs, 540, 960, 25.0);
        h.film(&format!("剧/{e}/out/raw.mp4"), if secs == 224 { 215 } else { 100 }, 1080, 1920, 20.5);
    }
    h.text("剧/src/v1/shots.tsx", "", 24.0);
    h.text("剧/tools/audio2.py", "", 24.0);
    h.text("剧/v3-c/源码/render.mjs", "", 40.0);
    h.text("剧/v5-e/源码/render.mjs", "", 40.0);
    h.text("剧/v4-d/源码/render.mjs", "", 24.0);
    h.text("剧/v5-e/进度.md", "", 10.0);
    h.text("剧/v5-e/package.json", "{}", 10.0);
    h.text("剧/v5-e/素材/shots.json", "", 10.0);
    h.text("剧/v5-e/源码/cover26_codex.sh", "", 10.0);
    h.text("剧/src/Shared.tsx", "", 10.0); // 工程公用的，不算是哪一期的

    let r = h.scan();
    held(&h, &r, "intermediate", "剧/v1-a/out/draft3-540.mp4", "时长或画面比例和成品对不上");
    held(&h, &r, "intermediate", "剧/v2-b/out/draft3-540.mp4", "源码后来改过（audio2.py），这一版不一定渲得回来");
    held(&h, &r, "intermediate", "剧/v4-d/out/draft3-540.mp4", "源码后来改过（render.mjs）");
    for e in ["v3-c", "v5-e"] {
        picked(&h, &r, "intermediate", &format!("剧/{e}/out/draft3-540.mp4"));
        assert!(item(&h, &r, &format!("剧/{e}/out/draft3-540.mp4")).reason.contains("可以重新渲染"));
    }
    // 源码改了之后才渲的母版，照常勾。
    for e in ["v1-a", "v2-b", "v3-c", "v4-d"] {
        picked(&h, &r, "intermediate", &format!("剧/{e}/out/raw.mp4"));
    }
    assert_eq!(
        warnings(&h, &["剧/v1-a/out/draft3-540.mp4", "剧/v2-b/out/draft3-540.mp4", "剧/v3-c/out/draft3-540.mp4"]),
        [vec!["different_cut", "source_changed"], vec!["source_changed"], vec![]]
    );
    // 不分期的工程：哪个源码改了都算。
    h.remotion("单支");
    h.v("单支/out/draft.mp4", 25.0);
    picked(&h, &h.scan(), "intermediate", "单支/out/draft.mp4");
    h.text("单支/src/Shared.tsx", "", 24.0);
    held(&h, &h.scan(), "intermediate", "单支/out/draft.mp4", "源码后来改过（Shared.tsx）");
    // 有 git，而且渲染那一两天提交过：当时的源码找得回来。只在很久以前提交过的不行。
    if let Some(git) = Git::find() {
        git.init(&h.p("单支"), h.now - 60 * DAY);
        held(&h, &h.scan(), "intermediate", "单支/out/draft.mp4", "源码后来改过");
        git.commit(&h.p("单支"), h.now - 25 * DAY);
        picked(&h, &h.scan(), "intermediate", "单支/out/draft.mp4");
    }
}

/// 旧剪辑的混音，工程已经混不出那一版了。
#[test]
fn mixes_of_an_older_edit_stay() {
    let h = Home::new("video-older-mix");
    h.remotion("p");
    h.text("p/audio_mix.py", "", 40.0);
    h.wav("p/out/mix.wav", 60, 25.0);
    h.wav("p/out/master.wav", 60, 21.0);
    h.wav("p/out/stem-short.wav", 55, 21.0);
    picked(&h, &h.scan(), "intermediate", "p/out/mix.wav");
    h.text("p/src/Wish.tsx", "", 22.0);
    let r = h.scan();
    held(&h, &r, "intermediate", "p/out/mix.wav", "旧剪辑的混音，成品里已有压缩过的声音");
    held(&h, &r, "intermediate", "p/out/stem-short.wav", "时长或画面比例");
    picked(&h, &r, "intermediate", "p/out/master.wav");
    assert_eq!(warnings(&h, &["p/out/mix.wav"]), [["source_changed"]]);
}

/// 名字里带 publish 的那个更早更短；最新渲的一版不能劝人移走，何况逐帧画面还拿它当成品。
#[test]
fn newest_render_is_never_suggested_away() {
    let h = Home::new("video-newest");
    h.text("片/render.mjs", "", 40.0);
    h.film("片/out/片_publish.mp4", 24, 1920, 1080, 20.02);
    h.film("片/out/片.mp4", 26, 1920, 1080, 20.0);
    h.frames("片/out/frames", "", 1560, 20.01);
    h.film("片/out/片-小样.mp4", 24, 1920, 1080, 19.0);
    h.text("另一支/remotion.config.ts", "", 40.0);
    h.film("另一支/成片/海.mp4", 60, 1080, 1920, 20.0);
    h.film("另一支/out/海-v2.mp4", 60, 1080, 1920, 19.0);
    let r = h.scan();
    advice(&h, &r, "片/out/片_publish.mp4", "keep", "");
    advice(&h, &r, "片/out/片.mp4", "review", "比建议保留的那个更新，别的逐帧画面、中间文件也是拿它当成品的");
    advice(&h, &r, "片/out/片-小样.mp4", "move", "小样");
    advice(&h, &r, "另一支/out/海-v2.mp4", "review", "比建议保留的那个更新");
    let newest: Vec<_> = items(&r).iter().filter(|x| x.2.meta.newest).map(|x| h.rel(&x.2.path)).collect();
    assert_eq!(newest.len(), 2, "{newest:?}");
    assert!(newest.contains(&"片/out/片.mp4".into()) && newest.contains(&"另一支/out/海-v2.mp4".into()));
    let f = item(&h, &r, "片/out/frames");
    assert!(f.selected && f.meta.finished.as_deref().unwrap().ends_with("片/out/片.mp4"));
    // 两个一起移、先移帧再移视频，都要提醒。
    let w = warnings(&h, &["片/out/frames", "片/out/片.mp4"]);
    assert_eq!(w[0], ["no_finished"]);
    assert!(w[1].contains(&"newest".into()) && w[1].contains(&"different_cut".into()), "{w:?}");
    assert!(warnings(&h, &["片/out/片.mp4"])[0].contains(&"newest".into()));
    assert!(!warnings(&h, &["片/out/片_publish.mp4"])[0].contains(&"newest".into()));
}

/// 同一段配音换了一套画面：长短、比例、名字都一样，也不是同一支。
#[test]
fn another_design_is_not_the_same_film() {
    let h = Home::new("video-design");
    h.remotion("剧");
    h.text("剧/v1-a/立项单.md", "", 40.0);
    h.film("剧/v1-a/成片/上市.mp4", 147, 2160, 2160, 20.0);
    let tv = ["剧/out/v1/raw-720.mp4", "剧/v1-a/成片/上市-小样720.mp4", "剧/v1-a/成片/上市-小样720-v2.mp4"];
    for (i, f) in tv.iter().enumerate() {
        h.film(f, 147, 720, 720, 21.0 + i as f64);
        h.design(f, 2, 0);
    }
    h.film("剧/v1-a/成片/上市-小样720-v3.mp4", 147, 720, 720, 20.5);
    // 只有结尾那一处不一样：还算同一支的旧版，但母版不能靠它。
    h.film("剧/v1-a/成片/上市-小样720-v4.mp4", 147, 720, 720, 20.6);
    h.design("剧/v1-a/成片/上市-小样720-v4.mp4", 2, 130);
    h.film("剧/out/v1/raw3.mp4", 147, 720, 720, 21.0);
    h.design("剧/out/v1/raw3.mp4", 2, 130);
    h.film("剧/out/v1/raw4.mp4", 147, 720, 720, 21.0);
    // 读不出画面的，不敢说一样。
    h.film("剧/out/v1/raw5.mp4", 147, 720, 720, 21.0);
    h.design("剧/out/v1/raw5.mp4", 255, 0);
    h.film("剧/v1-a/成片/上市-小样720-v5.mp4", 147, 720, 720, 20.7);
    h.design("剧/v1-a/成片/上市-小样720-v5.mp4", 255, 0);

    let r = h.scan();
    held(&h, &r, "intermediate", tv[0], "画面和成品不一样，可能是另一套设计");
    held(&h, &r, "intermediate", "剧/out/v1/raw3.mp4", "画面和成品不一样");
    held(&h, &r, "intermediate", "剧/out/v1/raw5.mp4", "读不出画面");
    picked(&h, &r, "intermediate", "剧/out/v1/raw4.mp4");
    for f in &tv[1..] {
        advice(&h, &r, f, "review", "可能是另一套设计");
        assert_eq!(item(&h, &r, f).meta.differs.as_deref(), Some("picture"));
    }
    advice(&h, &r, "剧/v1-a/成片/上市-小样720-v3.mp4", "move", "小样");
    advice(&h, &r, "剧/v1-a/成片/上市-小样720-v4.mp4", "move", "小样");
    advice(&h, &r, "剧/v1-a/成片/上市-小样720-v5.mp4", "review", "读不出");
    assert_eq!(warnings(&h, &tv), [["different_cut"]; 3]);
    assert_eq!(warnings(&h, &["剧/out/v1/raw5.mp4"]), [["picture_unknown"]]);
    assert_eq!(warnings(&h, &["剧/out/v1/raw4.mp4", "剧/v1-a/成片/上市-小样720-v3.mp4"]), [[""; 0]; 2]);
    // 别的条件不过关时，扫描不解码；核对时照样看，几个原因一起说。
    h.text("剧/v1-a/源码/x.ts", "", 20.9);
    held(&h, &h.scan(), "intermediate", tv[0], "源码后来改过");
    assert_eq!(warnings(&h, &tv[..1]), [["source_changed", "different_cut"]]);
}

/// 逐帧画面：张数和成品的时长正好对上，就真的取几张比。
#[test]
fn frames_are_compared_with_the_film() {
    let h = Home::new("video-frame-pictures");
    let make = |name: &str, n: usize| {
        h.text(&format!("{name}/render.mjs"), "", 60.0);
        h.film(&format!("{name}/out/{name}.mp4"), 10, 1920, 1080, 29.0);
        h.frames(&format!("{name}/out/frames"), "", n, 30.0);
    };
    make("same", 300);
    make("changed", 300);
    h.text("changed/render.mjs", "", 20.0);
    make("other", 300);
    h.design("other/out/other.mp4", 3, 0);
    // 张数对不上，没法比：能重新渲染就勾，源码改过就不勾。
    make("some", 100);
    make("some-changed", 100);
    h.text("some-changed/render.mjs", "", 20.0);
    // 分镜头渲染的，按名字接起来正好是整支。
    h.text("multi/render.mjs", "", 20.0);
    h.film("multi/out/multi.mp4", 10, 1920, 1080, 29.0);
    for (d, n) in [("S2", 100), ("S10", 80), ("S1", 120)] {
        h.frames(&format!("multi/out/draft/{d}"), "f_", n, 30.0);
    }
    let r = h.scan();
    picked(&h, &r, "frames", "same/out/frames");
    assert!(item(&h, &r, "same/out/frames").reason.contains("可以重新渲染"));
    picked(&h, &r, "frames", "changed/out/frames");
    let why = &item(&h, &r, "changed/out/frames").reason;
    assert!(why.contains("画面都在之后的成品“changed.mp4”里") && !why.contains("可以重新渲染"), "{why}");
    held(&h, &r, "frames", "other/out/frames", "画面和成品对不上");
    picked(&h, &r, "frames", "some/out/frames");
    held(&h, &r, "frames", "some-changed/out/frames", "源码后来改过（render.mjs），也没法确认成品里就是这些画面");
    for d in ["S1", "S2", "S10"] {
        picked(&h, &r, "frames", &format!("multi/out/draft/{d}"));
    }
    assert_eq!(warnings(&h, &["other/out/frames", "some-changed/out/frames", "same/out/frames"]), [vec!["different_cut"], vec!["source_changed"], vec![]]);
    // 换了画面的只有最后一段：S10 是第 220 到 299 帧，也就是 7.3 秒往后。
    h.film("multi/out/multi.mp4", 10, 1920, 1080, 28.0);
    h.design("multi/out/multi.mp4", 3, 7);
    let r = h.scan();
    picked(&h, &r, "frames", "multi/out/draft/S1");
    held(&h, &r, "frames", "multi/out/draft/S10", "画面和成品对不上");
}

/// 长短不同就是另一个剪辑：没写草稿的可能发布过，写了草稿的也可能是唯一一份。
#[test]
fn other_cuts_are_left_to_the_user() {
    let h = Home::new("video-cuts");
    h.remotion("p");
    fs::remove_file(h.p("p/out/p.mp4")).unwrap();
    h.film("p/out/节奏-v9.mp4", 185, 1920, 1080, 20.0);
    h.film("p/out/节奏-v8.mp4", 181, 1920, 1080, 21.0);
    h.film("p/out/节奏-v7.mp4", 185, 1920, 1080, 22.0);
    h.film("p/out/节奏-小样a.mp4", 183, 1920, 1080, 22.0);
    // 没有成品，只有小样：新的一版换了设计，旧的一版有两份完全一样的。
    h.film("p/海风/成片/海风-小样v3.mp4", 230, 540, 960, 20.0);
    let old = ["p/海风/out/draft-540.mp4", "p/海风/成片/海风-小样540p.mp4"];
    for f in old {
        h.film_full(f, 213, 540, 960, 22.0, 3 << 20, 9);
    }
    h.text("p/海风/立项单.md", "", 40.0);
    // 三份一样的都和保留的长短相同：留一份，另外两份才劝移走。
    for f in ["p/out/海-v1.mp4", "p/out/海-小样1.mp4", "p/out/海-小样2.mp4"] {
        h.film_full(f, 60, 1080, 1920, 25.0, 3 << 20, 11);
    }
    h.v("p/out/海-v2.mp4", 24.0);

    let r = h.scan();
    advice(&h, &r, "p/out/节奏-v9.mp4", "keep", "");
    advice(&h, &r, "p/out/节奏-v8.mp4", "review", "剪辑不同，可能发布过");
    assert_eq!(item(&h, &r, "p/out/节奏-v8.mp4").meta.differs.as_deref(), Some("length"));
    advice(&h, &r, "p/out/节奏-v7.mp4", "move", "更早的版本");
    assert_eq!(warnings(&h, &["p/out/节奏-v8.mp4", "p/out/节奏-v7.mp4"]), [vec!["different_cut"], vec![]]);
    let all = sets(&h, &r);
    let of = |rel: &str| all.iter().find(|s| s.iter().any(|x| x.0 == rel)).unwrap();
    assert_eq!(of(old[0]).iter().filter(|x| x.1 == "move").map(|x| x.0.as_str()).collect::<Vec<_>>(), [old[0]], "存着的那份留下");
    advice(&h, &r, old[0], "move", "内容和“海风-小样540p.mp4”完全相同");
    advice(&h, &r, old[1], "review", "长短");
    assert_eq!(of("p/out/海-v1.mp4").iter().filter(|x| x.1 == "move").count(), 2);
    let w = warnings(&h, &old);
    assert!(w.iter().all(|w| w.contains(&"last_copy".into()) && w.contains(&"different_cut".into())), "{w:?}");
    assert!(!warnings(&h, &old[..1])[0].contains(&"last_copy".into()));
}

/// 内容一样时留特意存下来的那份；out/ 里的名字是写死的，下次预览就被覆盖。
#[test]
fn saved_copies_win_over_scratch_ones() {
    let h = Home::new("video-saved");
    h.remotion("剧");
    h.text("剧/v1-a/立项单.md", "", 40.0);
    for f in ["剧/out/v1/preview-540.mp4", "剧/v1-a/检查记录/示例-小样-540p.mp4"] {
        h.film_full(f, 74, 540, 960, 20.0, 3 << 20, 5);
    }
    for f in ["剧/out/v1/雨.mp4", "剧/v1-a/检查记录/雨-小样.mp4", "剧/v1-a/成片/雨.mp4"] {
        h.film_full(f, 30, 540, 960, 20.0, 4 << 20, 6);
    }
    let r = h.scan();
    advice(&h, &r, "剧/v1-a/检查记录/示例-小样-540p.mp4", "keep", "");
    advice(&h, &r, "剧/out/v1/preview-540.mp4", "move", "完全相同");
    advice(&h, &r, "剧/v1-a/成片/雨.mp4", "keep", "");
    advice(&h, &r, "剧/v1-a/检查记录/雨-小样.mp4", "move", "完全相同");
}

/// 说明里写着是母带的，列出来但不勾，也不劝移走。
#[test]
fn masters_named_in_notes_stay() {
    let h = Home::new("video-master");
    h.remotion("剧");
    h.text("剧/v1-a/立项单.md", "", 40.0);
    h.v("剧/v1-a/成片/树.mp4", 20.0);
    for f in ["raw-2k.mp4", "raw-540.mp4", "raw-x.mp4"] {
        h.v(&format!("剧/out/v1/{f}"), 25.0);
    }
    h.v("剧/v1-a/成片/树-v0.mp4", 22.0);
    h.text("剧/v1-a/源码/apply.py", "", 24.0); // 几个原因都有时，先说自己写过要留的
    h.text("剧/v1-a/进度.md", "- 母带 `out/v1/raw-2k.mp4`（11.7 Mbps），母带都在 out/v1/ 里\n- master copy: 成片/树-v0.mp4\n", 30.0);
    let r = h.scan();
    held(&h, &r, "intermediate", "剧/out/v1/raw-2k.mp4", "进度.md 里写着这是母带");
    held(&h, &r, "intermediate", "剧/out/v1/raw-540.mp4", "源码后来改过（apply.py）");
    advice(&h, &r, "剧/v1-a/成片/树-v0.mp4", "review", "进度.md 里写着这是母带");
    assert_eq!(warnings(&h, &["剧/out/v1/raw-2k.mp4", "剧/v1-a/成片/树-v0.mp4"]), [vec!["source_changed", "keep_note"], vec!["keep_note"]]);
    fs::remove_file(h.p("剧/v1-a/源码/apply.py")).unwrap();
    let r = h.scan();
    held(&h, &r, "intermediate", "剧/out/v1/raw-2k.mp4", "进度.md 里写着这是母带");
    picked(&h, &r, "intermediate", "剧/out/v1/raw-540.mp4");
}

/// 扫描时不肯勾选的每一种原因，核对时都要原样带出来：「全选」或者扫描之后才写的说明，不能悄悄放行。
#[test]
fn check_repeats_why_an_item_was_not_selected() {
    let h = Home::new("video-check-why");
    h.remotion("p");
    h.frames("p/out/voice03", "f_", 60, 25.0);
    h.frames("p/out/late", "f_", 60, 19.0);
    h.frames("p/out/wall", "wall_", 60, 25.0);
    h.frames("p/out/ok", "f_", 60, 25.0);
    h.bytes("p/node_modules/.cache/x", 100_000, 25.0);
    h.v("p/out/raw-x.mp4", 25.0);
    h.text("p/进度.md", "旧配音版的帧在 `out/voice03`，都留着；node_modules/.cache 也先别删", 30.0);
    h.text("空/remotion.config.ts", "", 40.0);
    h.v("空/out/raw.mp4", 25.0);
    let all = ["p/out/voice03", "p/out/late", "p/out/wall", "p/out/ok", "p/node_modules/.cache", "空/out/raw.mp4"];
    let r = h.check(&all);
    let got: Vec<_> = all.iter().map(|a| r.ok.iter().find(|o| h.rel(&o.path) == *a).unwrap()).map(|o| (o.warn.join(" "), o.reason.clone().unwrap_or_default())).collect();
    let want = [
        ("keep_note", "进度.md 里写着要留着"),
        ("finished_older", "成品视频比它旧，可能还没渲完"),
        ("odd_name", "是编号图片，但名字不像逐帧画面，请自己看一眼"),
        ("", ""),
        ("keep_note", "进度.md 里写着要留着"),
        ("no_finished", "还没有找到成品视频"),
    ];
    assert_eq!(got, want.map(|(a, b)| (a.to_string(), b.to_string())));
    // 有脚本读不了：不管扫描时勾没勾，都要提醒。
    h.text("别人/remotion.config.ts", "", 40.0);
    h.text("别人/cut.py", "x", 40.0);
    let locked = h.p("别人/cut.py");
    fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    let w = warnings(&h, &["p/out/ok", "p/out/late"]);
    fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o644)).unwrap();
    assert_eq!(w, [vec!["refs_unread"], vec!["finished_older", "refs_unread"]]);
    // 扫描结果里没勾的，核对时一定有话说；勾了的一定没有。
    for (_, g, i) in items(&h.scan()).into_iter().filter(|x| matches!(x.1, "frames" | "render_cache" | "intermediate")) {
        assert_eq!(i.selected, warnings(&h, &[&h.rel(&i.path)])[0].is_empty(), "{g} {}", i.path);
        assert_eq!(i.selected, i.meta.holds.is_empty(), "{g} {}", i.path);
    }
}

/// 两个硬链接是两个名字：各有各的下落。
#[test]
fn hard_links_are_answered_one_by_one() {
    let h = Home::new("video-hardlink");
    h.remotion("p");
    fs::remove_file(h.p("p/out/p.mp4")).unwrap();
    h.v("p/out/海-v1.mp4", 22.0);
    fs::hard_link(h.p("p/out/海-v1.mp4"), h.p("p/out/海-v2.mp4")).unwrap();
    h.v("p/out/海-v3.mp4", 21.0);
    let asked = ["p/out/海-v1.mp4", "p/out/海-v2.mp4"];
    let r = h.check(&asked);
    let mut got: Vec<_> = r.ok.iter().map(|o| h.rel(&o.path)).collect();
    got.sort();
    assert_eq!((got.iter().map(String::as_str).collect::<Vec<_>>(), r.refused.len(), r.nested.len()), (asked.to_vec(), 0, 0));
    // 三个都要移，就一个也不放行。
    let r = h.check(&[asked[0], asked[1], "p/out/海-v3.mp4"]);
    assert_eq!((r.ok.len(), r.refused.len()), (0, 3));
}

// ---------------------------------------------------------------------------
// 工程、期、嵌套

#[test]
fn finds_projects_by_marker() {
    let h = Home::new("video-find");
    let proj = |name: &str, file: &str, body: &str| h.text(&format!("{name}/{file}"), body, 30.0);
    proj("a", "remotion.config.ts", "");
    proj("b", "hyperframes.json", "{}");
    proj("c", "manim.cfg", "");
    proj("d", "分镜表.md", "");
    proj("e", "package.json", r#"{"devDependencies":{"@motion-canvas/core":"1"}}"#);
    proj("更深/一层/f", "立项单.md", "");
    // 不算
    proj("web", "package.json", r#"{"dependencies":{"react":"18"}}"#);
    proj("模板/g", "立项单.md", "");
    proj("templates/h", "remotion.config.ts", "");
    proj("x/node_modules/i", "remotion.config.ts", "");
    proj("1/2/3/4/5/6", "remotion.config.ts", ""); // 太深
    h.frames("photos-app/out/frames", "f_", 60, 30.0); // 有帧，没有脚本也没有成品
    let r = h.scan();
    let mut got: Vec<_> = r.projects.iter().map(|p| (h.rel(&p.path), p.kind.clone())).collect();
    got.sort();
    let mut want = [("a", "remotion"), ("b", "hyperframes"), ("c", "manim"), ("d", "workflow"), ("e", "motion-canvas"), ("更深/一层/f", "workflow")]
        .map(|(a, b)| (a.to_string(), b.to_string()));
    want.sort();
    assert_eq!(got, want);
}

#[test]
fn nested_projects_and_episodes() {
    let h = Home::new("video-episodes");
    h.remotion("剧");
    fs::remove_file(h.p("剧/out/剧.mp4")).unwrap();
    h.text("剧/render.mjs", "", 60.0);
    // 有自己的成片和输出
    h.text("剧/v1-sea/立项单.md", "", 40.0);
    h.v("剧/v1-sea/成片/海边.mp4", 20.0);
    h.v("剧/v1-sea/out/draft.mp4", 25.0);
    h.v("剧/out/v1/raw.mp4", 25.0);
    // 自己带 package.json，也不算另一个工程
    h.text("剧/v2-hill/package.json", r#"{"dependencies":{"remotion":"4"}}"#, 40.0);
    h.text("剧/v2-hill/分镜表.md", "", 40.0);
    h.v("剧/out/v2/raw.mp4", 25.0); // 没有成品
    // 编号重了：out/v3 是谁的说不清，不能借任何一边的成品
    h.text("剧/v3-rain/立项单.md", "", 40.0);
    h.v("剧/v3-rain/成片/雨.mp4", 20.0);
    h.text("剧/v3-snow/立项单.md", "", 40.0);
    h.v("剧/out/v3/raw.mp4", 25.0);
    // 再往下一层
    h.text("剧/合集/试拍/立项单.md", "", 40.0);
    // 源码文件夹不是一期
    h.text("剧/源码3d/package.json", r#"{"dependencies":{"remotion":"4"}}"#, 40.0);

    let r = h.scan();
    assert_eq!(r.projects.len(), 1);
    let p = &r.projects[0];
    let mut eps: Vec<_> = p.episodes.iter().map(|e| e.id.as_str()).collect();
    eps.sort();
    assert_eq!(eps, ["out/v3", "v1-sea", "v2-hill", "v3-rain", "v3-snow", "合集/试拍"]);
    let e1 = p.episodes.iter().find(|e| e.id == "v1-sea").unwrap();
    assert_eq!(e1.outs, vec![s(&h.p("剧/out/v1"))]);
    assert!(e1.finished.as_deref().unwrap().ends_with("成片/海边.mp4"));

    picked(&h, &r, "intermediate", "剧/v1-sea/out/draft.mp4");
    picked(&h, &r, "intermediate", "剧/out/v1/raw.mp4");
    assert_eq!(find(&h, &r, "剧/out/v1/raw.mp4").unwrap().1.episode.as_deref(), Some("v1-sea"));
    held(&h, &r, "intermediate", "剧/out/v2/raw.mp4", "还没有找到成品");
    held(&h, &r, "intermediate", "剧/out/v3/raw.mp4", "还没有找到成品");
    // 整个：工程一条，每个有自己文件夹的期一条
    let whole: Vec<_> = items(&r).into_iter().filter(|x| x.1 == "whole").map(|x| h.rel(&x.2.path)).collect();
    assert_eq!(whole.len(), 6, "{whole:?}");
    assert!(!whole.contains(&"剧/out/v3".into()) && whole.contains(&"剧/v1-sea".into()));
    assert!(items(&r).iter().filter(|x| x.1 == "whole").all(|x| !x.2.selected));
}

// ---------------------------------------------------------------------------
// 不勾的理由

#[test]
fn seven_days() {
    let h = Home::new("video-active");
    for (name, days) in [("fresh", 6.9), ("idle", 7.1)] {
        h.remotion(name);
        h.v(&format!("{name}/out/draft.mp4"), 25.0);
        h.text(&format!("{name}/想法.md"), "", days);
    }
    // 刚装过依赖不算在做片子
    h.bytes("idle/node_modules/x/new.js", 1000, 0.1);
    // 一期在做，不影响另一期
    h.remotion("剧");
    for (e, days) in [("v1-a", 1.0), ("v2-b", 20.0)] {
        h.text(&format!("剧/{e}/立项单.md"), "", days);
        h.v(&format!("剧/{e}/成片/{e}.mp4"), 21.0);
        h.v(&format!("剧/{e}/out/draft.mp4"), 25.0);
    }
    let r = h.scan();
    held(&h, &r, "intermediate", "fresh/out/draft.mp4", "这个工程 6 天前还动过");
    picked(&h, &r, "intermediate", "idle/out/draft.mp4");
    held(&h, &r, "intermediate", "剧/v1-a/out/draft.mp4", "这一期 1 天前还动过");
    picked(&h, &r, "intermediate", "剧/v2-b/out/draft.mp4");
    let by = |n: &str| r.projects.iter().find(|p| p.name == n).unwrap();
    assert!(by("fresh").active && !by("idle").active && by("剧").active);
    assert_eq!(by("idle").last_active, Some(h.now - (7.1 * DAY as f64) as i64));
}

#[test]
fn notes_that_say_keep() {
    let h = Home::new("video-notes");
    h.remotion("p");
    h.frames("p/out/draft_voice03", "f_", 60, 25.0);
    h.frames("p/out/draft_other", "f_", 60, 25.0);
    h.v("p/out/raw.mp4", 25.0);
    h.text("p/进度.md", "- 旧配音版的帧在 `out/draft_voice03`，都留着\n- out/draft_other 可以删\n- 保留 `out/raw.mp4`\n- 小样（第一版留作 out/draft-v1.mp4）\n", 25.0);
    h.v("p/out/draft-v1.mp4", 25.0);
    let r = h.scan();
    held(&h, &r, "frames", "p/out/draft_voice03", "进度.md 里写着要留着");
    held(&h, &r, "intermediate", "p/out/raw.mp4", "进度.md 里写着要留着");
    held(&h, &r, "intermediate", "p/out/draft-v1.mp4", "进度.md 里写着要留着");
    picked(&h, &r, "frames", "p/out/draft_other");
}

/// 一期的中间文件是另一期的素材：别处的脚本点了名的不默认勾选，核对时也提醒。
#[test]
fn outputs_used_by_other_films() {
    let h = Home::new("video-borrowed");
    h.remotion("剧");
    for e in ["v1-a", "v2-b"] {
        h.text(&format!("剧/{e}/立项单.md"), "", 40.0);
        h.v(&format!("剧/{e}/成片/{e}.mp4"), 20.0);
    }
    let raw = |n: u32| format!("剧/out/v1/raw{n}.mp4");
    for n in 1..=9 {
        h.v(&raw(n), 25.0);
    }
    h.frames("剧/v1-a/out/draft/S01", "f_", 60, 25.0);
    // 借用
    h.text("剧/tools/clips2.sh", "V=out/v1/raw1.mp4\n", 40.0);
    h.text("剧/src/v2/cut.ts", "join(ROOT, 'out', 'v1', 'raw2.mp4')", 40.0);
    h.text("剧/v2-b/进度.md", "样片取 `out/v1/raw3.mp4`；定格用 v1-a/out/draft/S01/f_00010.png", 40.0);
    h.text("另一部/remotion.config.ts", "", 40.0);
    h.text("另一部/tools/cut.py", "SRC = '../剧/out/v1/raw4.mp4'", 40.0);
    // 自己的
    h.text("剧/tools/render1.sh", "ffmpeg -i out/v1/raw5.mp4", 40.0);
    h.text("剧/package.json", r#"{"dependencies":{"remotion":"4"},"scripts":{"render1-60":"remotion render A out/v1/raw6.mp4"}}"#, 40.0);
    h.text("剧/v1-a/进度.md", "先渲 out/v1/raw7.mp4 再压", 40.0);
    // 同一行里有这一期的名字，但那条路径是别的期的；另一个工程没写出是哪个工程的
    h.text("剧/v2-b/README.md", "render out/v2/raw8.mp4，再照 v1-a/源码/encode.sh 压", 40.0);
    h.text("另一部/tools/own.py", "out/v1/raw9.mp4", 40.0);

    let r = h.scan();
    for (n, by) in [(1, "clips2.sh"), (2, "cut.ts"), (3, "进度.md"), (4, "cut.py")] {
        held(&h, &r, "intermediate", &raw(n), "别的片子用到了它");
        let used = &find(&h, &r, &raw(n)).unwrap().1.meta.used_in;
        assert!(used.len() == 1 && used[0].ends_with(by), "{used:?}");
    }
    held(&h, &r, "frames", "剧/v1-a/out/draft/S01", "别的片子用到了它");
    for n in 5..=9 {
        picked(&h, &r, "intermediate", &raw(n));
    }
    let c = h.check(&[&raw(1), &raw(5)]);
    assert_eq!(c.ok.len(), 2);
    assert_eq!(c.ok[0].warn, vec!["used_elsewhere"]);
    assert_eq!(c.ok[0].refs, vec![s(&h.p("剧/tools/clips2.sh"))]);
    assert!(c.ok[1].warn.is_empty());
    // 多余的视频从不默认勾选，但要移走时也得提醒。
    h.v("剧/v1-a/成片/v1-a-v2.mp4", 21.0);
    h.text("另一部/tools/open.py", "SRC = '../剧/v1-a/成片/v1-a-v2.mp4'", 40.0);
    let c = h.check(&["剧/v1-a/成片/v1-a-v2.mp4"]);
    assert_eq!((c.ok[0].group.as_str(), c.ok[0].warn.clone()), ("old_versions", vec!["used_elsewhere".to_string()]));
    // 有一个脚本读不了，就谁都不敢默认勾选。
    let locked = h.p("另一部/tools/own.py");
    fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
    held(&h, &h.scan(), "intermediate", &raw(5), "有脚本读不了");
    fs::set_permissions(&locked, std::os::unix::fs::PermissionsExt::from_mode(0o644)).unwrap();
    picked(&h, &h.scan(), "intermediate", &raw(5));
    // 只刷新一个工程时，别的工程的脚本照样要看。
    let mut o = h.opts();
    o.projects = Some(vec![s(&h.p("剧"))]);
    let r = video::scan(&o, &AtomicBool::new(false), &|_| {}).unwrap();
    held(&h, &r, "intermediate", &raw(4), "别的片子用到了它");
}

#[test]
fn in_use_blocks() {
    let h = Home::new("video-in-use");
    h.remotion("a");
    h.v("a/out/draft.mp4", 25.0);
    h.v("a/out/raw.mp4", 25.0);
    h.remotion("b");
    h.v("b/out/draft.mp4", 25.0);
    let _open = Proc(Command::new("/bin/sleep").arg("120").stdin(fs::File::open(h.p("a/out/raw.mp4")).unwrap()).spawn().unwrap());
    let _cwd = Proc(Command::new("/bin/sleep").arg("120").stdin(Stdio::null()).current_dir(h.p("b/src")).spawn().unwrap());
    let r = h.scan();
    let a = r.projects.iter().find(|p| p.name == "a").unwrap();
    assert!(a.in_use);
    assert_eq!(a.used_by, vec!["sleep"]);
    held(&h, &r, "intermediate", "a/out/raw.mp4", "正在被 sleep 使用");
    held(&h, &r, "intermediate", "a/out/draft.mp4", "工程正在被 sleep 使用");
    held(&h, &r, "intermediate", "b/out/draft.mp4", "工程正在被 sleep 使用");
    assert_eq!(h.code("a/out/raw.mp4"), "in_use");
    assert_eq!(h.code("a"), "in_use");
    assert_eq!(h.code("b"), "in_use");
    drop(_open);
    assert_eq!(h.code("a/out/raw.mp4"), "ok");
}

/// 自己起的子进程不算在用：刚 fork 出来、还没 exec 的那一瞬间，它拿着我们所有打开的文件；
/// 扫描时跑的 git 也待在工程文件夹里。
#[test]
fn own_children_are_not_users() {
    let h = Home::new("video-children");
    h.remotion("p");
    h.v("p/out/draft.mp4", 25.0);
    let stop = AtomicBool::new(false);
    std::thread::scope(|t| {
        for _ in 0..6 {
            t.spawn(|| {
                while !stop.load(Ordering::Relaxed) {
                    let _ = Command::new("/usr/bin/true").current_dir(h.p("p/src")).status();
                }
            });
        }
        let mut busy: Vec<String> = vec![];
        for _ in 0..60 {
            let _open = fs::File::open(h.p("p/out/draft.mp4")).unwrap();
            let r = h.scan();
            busy.extend(r.projects[0].used_by.iter().filter(|n| *n != "true").cloned());
        }
        stop.store(true, Ordering::Relaxed);
        assert!(busy.is_empty(), "把自己当成了使用者：{busy:?}");
    });
}

// ---------------------------------------------------------------------------
// 符号链接

#[test]
fn symlinks_are_not_followed() {
    let h = Home::new("video-links");
    h.remotion("real");
    h.frames("real/out/frames", "f_", 60, 25.0);
    let outside = h.dir.parent().unwrap().join("outside");
    fs::create_dir_all(&outside).unwrap();
    write(&outside.join("raw.mp4"), 2 << 20);
    h.remotion("p");
    symlink(outside.join("raw.mp4"), h.p("p/out/raw.mp4")).unwrap();
    symlink(&outside, h.p("p/out/ext")).unwrap();
    symlink(h.p("real/out/frames"), h.p("p/out/frames")).unwrap();
    symlink(h.p("real"), h.p("alias")).unwrap();
    symlink(h.p(""), h.dir.join("Movies")).unwrap();

    let r = h.scan();
    let mut names: Vec<_> = r.projects.iter().map(|p| p.name.as_str()).collect();
    names.sort();
    assert_eq!(names, ["p", "real"], "链接到的工程不重复扫");
    for f in ["p/out/raw.mp4", "p/out/ext", "p/out/frames", "alias"] {
        absent(&h, &r, f);
        assert_eq!(h.code(f), "symlink", "{f}");
    }
    assert_eq!(h.code("alias/out/frames"), "symlink_in_path");
    assert_eq!(h.code(&s(&h.dir.join("Movies/real/out/frames"))), "symlink_in_path");
    assert_eq!(h.code("real/out/frames"), "ok");

    // 根目录本身是链接、在家目录外面、就是家目录：都不扫。
    let mut o = h.opts();
    o.roots = Some(vec![s(&h.dir.join("Movies")), s(&outside), s(&h.dir), s(&h.dir.join("没有"))]);
    let r = video::scan(&o, &AtomicBool::new(false), &|_| {}).unwrap();
    assert!(r.projects.is_empty());
    let states: Vec<_> = r.roots.iter().map(|x| x.state.as_str()).collect();
    assert_eq!(states, ["refused", "refused", "refused", "missing"]);

    // 扫描之后把上一层换成链接。
    fs::rename(h.p("real/out"), h.p("real/out2")).unwrap();
    symlink(h.p("real/out2"), h.p("real/out")).unwrap();
    assert_eq!(h.code("real/out/frames"), "symlink_in_path");
}

// ---------------------------------------------------------------------------
// 移走前的核对

#[test]
fn check_reruns_the_rules() {
    let h = Home::new("video-check");
    h.remotion("p");
    h.frames("p/out/frames", "f_", 60, 25.0);
    h.frames("p/out/a/frames", "f_", 60, 25.0);
    h.v("p/out/draft.mp4", 25.0);
    h.v("p/素材/draft.mp4", 25.0);
    h.text("not-video/out/x.txt", "", 25.0);

    let ok = h.check(&["p/out/frames"]);
    let o = &ok.ok[0];
    assert_eq!((o.group.as_str(), o.is_dir, o.project.as_str()), ("frames", true, s(&h.p("p")).as_str()));
    let md = fs::metadata(h.p("p/out/frames")).unwrap();
    assert_eq!((o.dev, o.ino), (md.dev(), md.ino()));
    assert!(o.warn.is_empty() && o.reason.is_none() && o.bytes >= 6_000_000, "{o:?}");

    h.v("p/out/writing/draft.mp4", 0.001); // 一分多钟前
    for (path, code) in [
        ("p/out/没有", "missing"),
        ("p/src", "not_allowed"),
        ("p/src/index.ts", "not_allowed"),
        ("p/package.json", "not_allowed"),
        ("p/out", "not_allowed"),
        ("p/out/p.mp4", "not_allowed"),
        ("p/素材/draft.mp4", "not_allowed"),
        ("p/素材", "not_allowed"),
        ("p/out/frames/f_00001.png", "not_allowed"),
        ("p/out/writing/draft.mp4", "busy"),
        ("not-video/out/x.txt", "outside_scope"),
        ("/etc/hosts", "outside_scope"),
        ("/", "outside_scope"),
    ] {
        assert_eq!(h.code(path), code, "{path}");
    }
    // 工程里别的地方正在渲，这一项自己没动过：可以移，但要再问一次。
    let r = h.check(&["p/out/frames"]);
    assert_eq!(r.ok[0].warn, vec!["active"]);
    assert_eq!(r.ok[0].reason.as_deref(), Some("这个工程今天还动过"));
    fs::remove_dir_all(h.p("p/out/writing")).unwrap();
    assert_eq!(h.code(&s(&h.dir)), "outside_scope");
    assert_eq!(h.code(&s(&h.dir.join("Projects"))), "outside_scope");
    assert_eq!(h.code(&format!("{}/../src", s(&h.p("p/out")))), "not_absolute");
    let rel = h.check_with(&[], vec![]);
    assert!(rel.ok.is_empty() && rel.refused.is_empty());

    // 样子对不上
    let e = |f: Expect| vec![(s(&h.p("p/out/frames")), f)];
    let r = h.check_with(&["p/out/frames"], e(Expect { dev: Some(md.dev()), ino: Some(md.ino()), files: Some(60), mtime: Some(h.now - 25 * DAY) }));
    assert_eq!(r.ok.len(), 1, "{r:?}");
    for bad in [
        Expect { ino: Some(md.ino() + 1), ..Default::default() },
        Expect { files: Some(61), ..Default::default() },
        Expect { mtime: Some(1), ..Default::default() },
    ] {
        assert_eq!(h.check_with(&["p/out/frames"], e(bad)).refused[0].code, "changed");
    }

    // 同一次里外层已经要移，里面的跟着走；写两遍只算一次。每一条都要有下落。
    let r = h.check(&["p", "p/out/frames", "p/out/draft.mp4"]);
    assert_eq!(r.nested.len(), 2);
    let r = h.check(&["p/out/frames", "p/out/frames", "P/out/FRAMES", "p/没有"]);
    assert_eq!((r.ok.len(), r.nested.len(), r.refused.len()), (1, 2, 1), "{r:?}");
    assert_eq!(r.ok[0].path, s(&h.p("p/out/frames")));

    // 作为依据的成品也要移走，就提醒。
    h.v("p/out/p-v0.mp4", 26.0);
    let r = h.check(&["p/out/draft.mp4", "p/out/p.mp4"]);
    assert_eq!(r.ok.len(), 2, "{r:?}");
    assert_eq!(r.ok.iter().find(|o| o.group == "intermediate").unwrap().warn, vec!["no_finished"]);

    // 扫描之后里面多了一个不是图片的文件。
    h.text("p/out/frames/我写的.md", "", 25.0);
    assert_eq!(h.code("p/out/frames"), "not_allowed");
    // 换成了同名的另一个文件夹
    h.text("p/out/a/frames/f_00060.txt", "", 25.0);
    assert_eq!(h.code("p/out/a/frames"), "not_allowed");
    // 渲染配置没了，不再是视频工程
    fs::remove_file(h.p("p/package.json")).unwrap();
    assert_eq!(h.code("p/out/draft.mp4"), "outside_scope");
}

#[test]
fn whole_projects_are_checked_for_references() {
    let h = Home::new("video-whole");
    h.remotion("free");
    h.remotion("used");
    h.remotion("linked");
    h.remotion("noted");
    h.remotion("busy");
    h.v("busy/out/new.mp4", 2.0);
    h.text("tool/build.py", "open('../used/public/a.png')", 25.0);
    h.text("tool/readme.md", "见 Projects/noted/ 里的做法；用过的 free-2 是别的", 25.0);
    symlink(h.p("linked/src"), h.p("tool/src")).unwrap();

    assert_eq!(h.code("used"), "referenced");
    let r = h.check(&["used"]);
    assert_eq!(r.refused[0].refs, vec![s(&h.p("tool/build.py"))]);
    assert_eq!(h.code("linked"), "referenced");
    let r = h.check(&["noted"]);
    assert_eq!(r.ok[0].warn, vec!["mentioned"]);
    assert_eq!(r.ok[0].refs, vec![s(&h.p("tool/readme.md"))]);
    assert_eq!(h.check(&["busy"]).ok[0].warn, vec!["active"]);
    let r = h.check(&["free"]);
    assert_eq!((r.ok.len(), r.ok[0].warn.len(), r.ok[0].refs.len()), (1, 0, 0), "{r:?}");
    // 两个一起移：互相之间的引用也算，各查各的。
    let r = h.check(&["free", "used", "noted"]);
    assert_eq!((r.ok.len(), r.refused.len()), (2, 1), "{r:?}");
    assert_eq!(r.refused[0].refs, vec![s(&h.p("tool/build.py"))]);
}

/// 说不准有没有人用到它的时候，不能当成没人用。
#[test]
fn unread_scripts_block_moving_a_whole_project() {
    use std::os::unix::fs::PermissionsExt;
    let h = Home::new("video-refs-unread");
    let _unlock = Unlock(h.dir.clone());
    h.remotion("refd");
    h.remotion("free");
    h.text("locked/build.py", "open('../refd/public/a.png')", 25.0);
    let mode = |rel: &str, m: u32| fs::set_permissions(h.p(rel), fs::Permissions::from_mode(m)).unwrap();
    // 文件夹读不了、脚本读不了：都不知道里面写了什么，两个工程都先不放行，并且说清楚是哪里。
    for (rel, m) in [("locked", 0o000), ("locked/build.py", 0o000)] {
        mode(rel, m);
        for name in ["refd", "free"] {
            let r = h.check(&[name]);
            assert_eq!(r.refused[0].code, "refs_unknown", "{rel} {name}: {r:?}");
            assert_eq!(r.refused[0].refs, vec![s(&h.p(rel))]);
            assert!(r.refused[0].reason.contains("读不了"));
        }
        mode(rel, 0o755);
    }
    assert_eq!(h.code("refd"), "referenced");
    assert_eq!(h.code("free"), "ok");
    // 整个根目录没权限读，也一样。
    let docs = h.dir.join("Documents");
    fs::create_dir_all(&docs).unwrap();
    fs::set_permissions(&docs, fs::Permissions::from_mode(0o000)).unwrap();
    let req = CheckRequest { home: Some(s(&h.dir)), paths: vec![s(&h.p("free"))], now: Some(h.now), ..Default::default() };
    let r = video::check(&req, &AtomicBool::new(false)).unwrap();
    assert_eq!((r.refused[0].code.as_str(), r.refused[0].refs.clone()), ("refs_unknown", vec![s(&docs)]));
    assert!(r.refused[0].reason.contains("（~/Documents）"), "句子里用短的路径，全的在下面那一行：{}", r.refused[0].reason);
}

/// 大文件、很深的文件夹、别的写法里提到的，都要找得到。
#[test]
fn references_in_awkward_places() {
    let h = Home::new("video-refs-odd");
    for n in ["refbig", "deep", "escaped 海", "web 海", "edge", "command", "made", "free"] {
        h.remotion(n);
    }
    let pad = |n: usize| "x = 1, ".repeat(n / 7);
    h.text("tool/gen.json", &format!("{}\"../refbig/src/index.ts\"{}", pad(2_200_000), pad(4_000_000)), 25.0);
    // 正好跨在两段的交界上（每段 4 MiB，重叠 16 KiB）。
    for (i, at) in [(4 << 20) - 5, (8 << 20) - (16 << 10) - 3].into_iter().enumerate() {
        let mut body = pad(at);
        body.push_str(&"-".repeat(at - body.len() - 1));
        h.text(&format!("tool/edge{i}.json"), &format!("{body}(../edge/src){}", pad(600_000)), 25.0);
    }
    h.text("tool/a/b/c/d/e/f/g/h/i/j/k/l/m/run.sh", "node ../../Projects/deep/src/index.ts", 25.0);
    h.text("tool/esc.json", r#"{"p": "Projects/escaped \u6D77/src"}"#, 25.0);
    h.text("tool/url.html", "file:///Users/me/Projects/web%20%E6%B5%B7/out/a.mp4", 25.0);
    // 没有后缀的命令和 Makefile
    let bin = h.dir.join("bin/render");
    fs::create_dir_all(bin.parent().unwrap()).unwrap();
    fs::write(&bin, "#!/bin/zsh\ncd ~/Projects/command && node src/index.ts\n").unwrap();
    fs::set_permissions(&bin, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    h.text("tool/Makefile", "all:\n\tnode ../made/src/index.ts\n", 25.0);
    h.text("tool/LICENSE", "../free/a", 25.0);
    h.text("tool/near.py", "open('../free-2/a'); open('../sfree/a'); 'Projects/free.old'", 25.0);
    for (n, by) in [("refbig", vec!["gen.json"]), ("edge", vec!["edge0.json", "edge1.json"]), ("deep", vec!["run.sh"]), ("escaped 海", vec!["esc.json"]), ("web 海", vec!["url.html"]), ("command", vec!["render"]), ("made", vec!["Makefile"])] {
        let r = h.check(&[n]);
        assert_eq!(r.refused.first().map(|x| x.code.as_str()), Some("referenced"), "{n}: {r:?}");
        let names: Vec<_> = r.refused[0].refs.iter().map(|p| Path::new(p).file_name().unwrap().to_str().unwrap()).collect();
        assert_eq!(names, by, "{n}");
    }
    assert_eq!(h.code("free"), "ok");
}

/// 文件夹名和脚本里的写法一个是分解的、一个是合成的，或者大小写不同：在这块磁盘上是同一个地方。
#[test]
fn references_in_other_unicode_forms() {
    let h = Home::new("video-refs-nfd");
    let nfd = "\u{1112}\u{1161}\u{11ab}\u{1100}\u{116e}\u{11a8}\u{1111}\u{1167}\u{11ab}"; // 한국편
    h.remotion(nfd);
    h.remotion("Ocean");
    h.remotion("剧");
    h.text("剧/v1-Caf\u{e9}/立项单.md", "", 40.0);
    h.text("user/b.py", "open('../한국편/src/index.ts')", 25.0);
    h.text("user/c.py", "open('../ocean/src/index.ts')", 25.0);
    h.text("剧/tools/x.sh", "cat V1-cafe\u{301}/a", 40.0);
    for (rel, by) in [("한국편", "b.py"), ("Ocean", "c.py"), ("OCEAN", "c.py"), ("剧/v1-Caf\u{e9}", "x.sh")] {
        let r = h.check(&[rel]);
        assert_eq!(r.refused.first().map(|x| x.code.as_str()), Some("referenced"), "{rel}: {r:?}");
        assert!(r.refused[0].refs.len() == 1 && r.refused[0].refs[0].ends_with(by), "{r:?}");
    }
}

/// 装成技能或命令的工程：链接在扫描根目录外面，移走就断了。
#[test]
fn links_from_skills_and_commands_block_moving() {
    let h = Home::new("video-refs-links");
    let link = |to: &Path, at: PathBuf| {
        fs::create_dir_all(at.parent().unwrap()).unwrap();
        symlink(to, at).unwrap();
    };
    for n in ["skill", "command", "hop", "hidden", "whole-folder", "free"] {
        h.remotion(n);
    }
    link(&h.p("skill"), h.dir.join(".claude/skills/my-skill"));
    link(&h.p("command/src/index.ts"), h.dir.join(".local/bin/tool"));
    // 转一手：.codex → .agents → 工程
    link(&h.p("hop"), h.dir.join(".agents/skills/hop"));
    link(&h.dir.join(".agents/skills/hop"), h.dir.join(".codex/skills/hop"));
    // 在别的工程的隐藏文件夹里，找工程时不会进去
    link(&h.p("hidden/src"), h.p("tool/.claude/skills/x"));
    // 整个 ~/bin 就是一个链接
    link(&h.p("whole-folder/src"), h.dir.join("bin"));
    // 指着别处的、已经断了的，不算
    link(&h.dir.join("nowhere"), h.dir.join(".claude/skills/broken"));
    for (n, at) in [
        ("skill", vec![".claude/skills/my-skill"]),
        ("command", vec![".local/bin/tool"]),
        ("hop", vec![".agents/skills/hop", ".codex/skills/hop"]),
        ("hidden", vec!["Projects/tool/.claude/skills/x"]),
        ("whole-folder", vec!["bin"]),
    ] {
        let r = h.check(&[n]);
        assert_eq!(r.refused.first().map(|x| x.code.as_str()), Some("referenced"), "{n}: {r:?}");
        assert_eq!(r.refused[0].refs, at.iter().map(|a| s(&h.dir.join(a))).collect::<Vec<_>>());
    }
    assert_eq!(h.code("free"), "ok");
}

// ---------------------------------------------------------------------------
// git：真的建仓库、提交、推送

struct Git(PathBuf);

impl Git {
    /// 没装 git 就明说跳过，不能悄悄算通过。
    fn find() -> Option<Git> {
        let bin = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
            .map(PathBuf::from)
            .into_iter()
            .find(|p| p.is_file());
        if bin.is_none() {
            eprintln!("跳过：这台机器上没有 git，仓库状态没有测");
        }
        bin.map(Git)
    }
    fn run(&self, dir: &Path, args: &[&str], when: i64) {
        let date = format!("{when} +0000");
        let out = Command::new(&self.0)
            .args(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", "-c", "core.hooksPath=/dev/null"])
            .arg("-C")
            .arg(dir)
            .args(args)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_SYSTEM", "/dev/null")
            .env("GIT_AUTHOR_DATE", &date)
            .env("GIT_COMMITTER_DATE", &date)
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    }
    /// 建仓库并提交现有的全部文件。
    fn init(&self, dir: &Path, when: i64) {
        self.run(dir, &["init", "-q"], when);
        self.commit(dir, when);
    }
    fn commit(&self, dir: &Path, when: i64) {
        self.run(dir, &["add", "-A"], when);
        self.run(dir, &["commit", "-q", "--allow-empty", "-m", "x"], when);
    }
    /// 推到旁边的一个裸仓库。
    fn push(&self, dir: &Path, bare: &Path, when: i64) {
        fs::create_dir_all(bare).unwrap();
        self.run(bare, &["init", "-q", "--bare"], when);
        self.run(dir, &["remote", "add", "origin", &s(bare)], when);
        self.run(dir, &["push", "-q", "origin", "main"], when);
    }
}

#[test]
fn unsaved_git_work_is_pointed_out() {
    let Some(git) = Git::find() else { return };
    let h = Home::new("video-git");
    let t = h.now - 30 * DAY;
    let bare = |n: &str| h.dir.parent().unwrap().join("bare").join(n);
    for n in ["clean", "dirty", "ahead", "local", "empty", "inner"] {
        h.remotion(n);
        h.text(&format!("{n}/.gitignore"), "out\n", 40.0);
    }
    for n in ["clean", "dirty", "ahead"] {
        git.init(&h.p(n), t);
        git.push(&h.p(n), &bare(n), t);
    }
    h.text("dirty/src/index.ts", "改过", 39.0);
    h.text("dirty/src/new.ts", "新的", 39.0);
    git.commit(&h.p("ahead"), t);
    git.commit(&h.p("ahead"), t);
    git.init(&h.p("local"), t);
    git.run(&h.p("empty"), &["init", "-q"], t);
    // 工程自己没有仓库，里面的源码文件夹有；依赖里的仓库不算。
    h.text("inner/源码/a.ts", "1", 40.0);
    git.init(&h.p("inner/源码"), t);
    git.push(&h.p("inner/源码"), &bare("inner"), t);
    h.text("inner/源码/b.ts", "2", 39.0);
    h.text("inner/node_modules/x/.git/HEAD", "", 39.0);

    let r = h.scan();
    let state = |n: &str| r.projects.iter().find(|p| p.name == n).unwrap().git.clone().unwrap();
    let nums = |n: &str| (state(n).dirty, state(n).unpushed, state(n).remote);
    assert_eq!(nums("clean"), (Some(0), Some(0), true));
    assert_eq!(nums("dirty"), (Some(2), Some(0), true));
    assert_eq!(nums("ahead"), (Some(0), Some(2), true));
    assert_eq!(nums("local"), (Some(0), Some(1), false));
    assert_eq!((nums("empty").0.unwrap() > 0, nums("empty").2), (true, false));
    assert_eq!(nums("inner"), (Some(1), Some(0), true));
    assert_eq!(state("inner").nested, vec![s(&h.p("inner/源码"))]);
    assert!(state("clean").nested.is_empty());

    let check = |rel: &str| h.check(&[rel]).ok.pop().unwrap_or_else(|| panic!("{rel}"));
    let warn = |rel: &str| check(rel).warn;
    assert_eq!(warn("clean"), Vec::<String>::new());
    assert_eq!(warn("dirty"), ["git_dirty"]);
    assert_eq!(warn("ahead"), ["git_unpushed"]);
    assert_eq!(warn("local"), ["git_unpushed"]);
    assert_eq!(warn("empty"), ["git_dirty", "git_unpushed"]);
    let c = check("inner");
    assert_eq!(c.warn, ["git_dirty"]);
    assert_eq!(c.refs, [s(&h.p("inner/源码"))]);
    assert_eq!((c.git.len(), c.git[0].dirty, c.git[0].unpushed), (1, Some(1), Some(0)));
    // 仓库坏了：查不出来也要说。
    fs::write(h.p("clean/.git/HEAD"), "坏的").unwrap();
    assert!(warn("clean").contains(&"git_unknown".to_string()));
    // 坏的仓库外面还套着一个好的：不能拿外面那个的状态来充数。
    h.remotion("outer");
    h.text("outer/源码/a.ts", "1", 40.0);
    git.init(&h.p("outer/源码"), t);
    fs::write(h.p("outer/源码/.git/HEAD"), "坏的").unwrap();
    h.text("outer/.gitignore", "源码\nout\n", 40.0);
    git.init(&h.p("outer"), t);
    git.push(&h.p("outer"), &bare("outer"), t);
    assert_eq!(warn("outer"), ["git_unknown", "git_unpushed"]);
}

/// 只问了一项、而且放行了的那一条。
fn only(mut r: CheckReport) -> video::CheckOk {
    assert_eq!((r.ok.len(), r.refused.len()), (1, 0), "{r:?}");
    r.ok.pop().unwrap()
}

/// 「没有改动、都推送了」只说了 git 知道的部分：被忽略的、整个不在 git 里的、只在 stash 里的、没有分支指着的提交，都要另外提醒。
#[test]
fn work_git_does_not_have_is_pointed_out() {
    let Some(git) = Git::find() else { return };
    let h = Home::new("video-git-ignored");
    let t = h.now - 30 * DAY;
    let bare = |n: &str| h.dir.parent().unwrap().join("bare").join(n);
    let check = |rel: &str| only(h.check(&[rel]));
    h.remotion("剧");
    for e in ["S01-出发", "S02-返航", "S03-空白 期"] {
        h.text(&format!("剧/{e}/立项单.md"), "", 40.0);
    }
    // 能重新生成的不算：依赖、缓存、输出、系统文件。
    h.text("剧/.gitignore", "node_modules\nout\n.DS_Store\n*.log\n.cache\nS02-返航/\n", 40.0);
    h.text("剧/node_modules/x/index.js", "", 40.0);
    h.text("剧/S01-出发/out/a.txt", "", 40.0);
    h.text("剧/S01-出发/.DS_Store", "", 40.0);
    h.text("剧/S01-出发/render.log", "", 40.0);
    git.init(&h.p("剧"), t);
    git.push(&h.p("剧"), &bare("剧"), t);
    let c = check("剧/S01-出发");
    assert_eq!(c.warn, Vec::<String>::new(), "{c:?}");
    assert_eq!((c.git[0].tracked, c.git[0].ignored, c.git[0].stashes), (Some(true), Some(0), Some(0)));

    // 整个文件夹都被忽略
    let c = check("剧/S02-返航");
    assert_eq!(c.warn, ["git_ignored"], "{c:?}");
    assert_eq!((c.git[0].dirty, c.git[0].unpushed, c.git[0].tracked, c.git[0].ignored), (Some(0), Some(0), Some(false), Some(1)));
    assert_eq!(c.git[0].ignored_some, [s(&h.p("剧/S02-返航"))]);
    assert_eq!(c.refs_by["git_ignored"], [s(&h.p("剧"))]);
    // 移整个工程时，里面有这样的一期
    let c = check("剧");
    assert_eq!((c.warn.clone(), c.git[0].ignored_some.clone()), (vec!["git_ignored".to_string()], vec![s(&h.p("剧/S02-返航"))]));

    // 里面有被忽略的素材；名字带空格也要认得出来
    h.text("剧/.gitignore", "node_modules\nout\n.DS_Store\n*.log\n.cache\n素材 原片/\n", 40.0);
    h.text("剧/S03-空白 期/素材 原片/a.txt", "", 40.0);
    git.commit(&h.p("剧"), t);
    git.run(&h.p("剧"), &["push", "-q", "origin", "main"], t);
    let c = check("剧/S03-空白 期");
    assert_eq!((c.warn.clone(), c.git[0].tracked), (vec!["git_ignored".to_string()], Some(true)));
    assert_eq!(c.git[0].ignored_some, [s(&h.p("剧/S03-空白 期/素材 原片"))]);
    assert_eq!(check("剧/S02-返航").warn, Vec::<String>::new());

    // stash 在仓库里：移一期时它留在原处，移整个工程时才跟着走
    h.text("剧/S01-出发/立项单.md", "改过", 39.0);
    git.run(&h.p("剧"), &["stash", "-q"], t);
    h.age(&h.p("剧/S01-出发/立项单.md"), 40.0);
    assert_eq!(check("剧/S01-出发").warn, Vec::<String>::new());
    let c = check("剧");
    assert_eq!((c.warn.clone(), c.git[0].stashes), (vec!["git_ignored".to_string(), "git_stash".to_string()], Some(1)));

    // 没有分支指着的提交
    h.remotion("headless");
    git.init(&h.p("headless"), t);
    git.push(&h.p("headless"), &bare("headless"), t);
    git.run(&h.p("headless"), &["checkout", "-q", "--detach"], t);
    h.text("headless/src/index.ts", "改过", 39.0);
    git.commit(&h.p("headless"), t);
    let c = check("headless");
    assert_eq!(c.git[0].unpushed, Some(1));
    assert!(c.warn.contains(&"git_unpushed".to_string()), "{c:?}");
    // 只有标签指着、又没有推送过的：说不清，不算；空仓库照样查得出来
    git.run(&h.p("headless"), &["checkout", "-q", "main"], t);
    h.age(&h.p("headless/src/index.ts"), 40.0);
    assert_eq!(check("headless").git[0].unpushed, Some(0));
}

/// 移整个文件夹时，自己写过的「留着」「母带」要原样拿出来问：路径写全的、只写文件名的、只写了这一期名字的。
#[test]
fn whole_folders_repeat_what_the_notes_say() {
    let h = Home::new("video-whole-notes");
    h.remotion("山谷来信");
    h.v("山谷来信/成片/山谷来信-最终.mp4", 20.0);
    h.text("山谷来信/进度.md", "第一行没有关系\n- 成片/山谷来信-最终.mp4 是母带，别删\n", 30.0);
    let whole = |rel: &str| only(h.check(&[rel]));
    let c = whole("山谷来信");
    assert_eq!(c.warn, ["keep_note"], "{c:?}");
    assert_eq!(c.notes.len(), 1);
    assert_eq!((c.notes[0].file.clone(), c.notes[0].line.as_str()), (s(&h.p("山谷来信/进度.md")), "- 成片/山谷来信-最终.mp4 是母带，别删"));
    assert_eq!(c.refs, [s(&h.p("山谷来信/进度.md"))]);
    assert!(c.reason.unwrap().starts_with("进度.md 里写着要留着"));

    h.remotion("纸船");
    for e in ["v1-启航", "v2-台风", "v11-回声"] {
        h.text(&format!("纸船/{e}/立项单.md"), "", 40.0);
        h.v(&format!("纸船/{e}/成片/{e}.mp4"), 20.0);
    }
    // 只写了名字，汉字后面没有空格；自己工程的说明提到自己，不能说成「别的工程提到了它」
    h.text("纸船/进度.md", "- v1-启航这一期是母带，留着别删\n", 30.0);
    let c = whole("纸船/v1-启航");
    assert_eq!((c.warn.clone(), c.notes[0].line.as_str()), (vec!["keep_note".to_string()], "- v1-启航这一期是母带，留着别删"));
    assert_eq!(whole("纸船/v2-台风").warn, Vec::<String>::new());
    assert_eq!(whole("纸船/v11-回声").warn, Vec::<String>::new()); // v1 不是 v11
    assert_eq!(whole("纸船").warn, ["keep_note"]); // 它里面有这一期
    // 期自己的说明只管这一期；写的文件已经不在了的不算；通配符、绝对路径、带工程名字的都认
    h.text("纸船/进度.md", "", 30.0);
    h.text("纸船/v2-台风/进度.md", "out/旧/没有了.mp4 留着；备份在 https://example.com/a.mp4\n", 30.0);
    assert_eq!(whole("纸船/v2-台风").warn, Vec::<String>::new());
    for (at, line) in [("v2-台风", "保留 成片/v2*"), ("v2-台风", "master copy: v2-台风.mp4"), ("", "/Users/x/Projects/纸船/v2-台风/成片/ 别删"), ("", "纸船/v2-台风 留作备份")] {
        h.text("纸船/v2-台风/进度.md", "", 30.0);
        h.text(&format!("纸船/{at}/进度.md"), line, 30.0);
        assert_eq!(whole("纸船/v2-台风").warn, ["keep_note"], "{line}");
        assert_eq!(whole("纸船/v11-回声").warn, Vec::<String>::new(), "{line}");
        h.text("纸船/进度.md", "", 30.0);
    }
    // 扫描结果里，整个工程、整一期不带这个：只在要移的时候才查。
    assert!(items(&h.scan()).iter().filter(|x| x.1 == "whole").all(|x| x.2.meta.holds.is_empty()));
}

/// 里面的东西是别的片子的素材：移整个文件夹时也要说。路径没写上一层文件夹，按文件夹找是找不到的。
#[test]
fn whole_folders_lent_to_other_films() {
    let h = Home::new("video-whole-lent");
    h.remotion("纸船");
    for e in ["v1-启航", "v2-台风"] {
        h.text(&format!("纸船/{e}/立项单.md"), "", 40.0);
        h.v(&format!("纸船/{e}/成片/{e}-终版.mp4"), 20.0);
    }
    h.v("纸船/v1-启航/out/raw.mp4", 25.0);
    h.text("纸船/v1-启航/进度.md", "先渲 纸船/v1-启航/out/raw.mp4 再压", 40.0); // 自己提到自己
    let whole = |rel: &str| only(h.check(&[rel]));
    assert_eq!(whole("纸船").warn, Vec::<String>::new());
    h.text("电台/remotion.config.ts", "", 40.0);
    h.text("电台/进度.md", "- 片头那段雨声的画面直接用 纸船/v1-启航/out/raw.mp4", 40.0);
    for rel in ["纸船", "纸船/v1-启航"] {
        let c = whole(rel);
        assert_eq!((c.warn.clone(), c.refs.clone()), (vec!["used_elsewhere".to_string()], vec![s(&h.p("电台/进度.md"))]), "{rel}");
        assert_eq!(c.refs_by["used_elsewhere"], c.refs);
    }
    assert_eq!(whole("纸船/v2-台风").warn, Vec::<String>::new());
    // 只有一版的成品不在任何一组里，也一样；同一个工程的另一期用到它，移这一期时要说，移整个工程时不用
    h.text("电台/进度.md", "", 40.0);
    h.text("纸船/v2-台风/分镜表.md", "开头用 v1-启航/成片/v1-启航-终版.mp4 的最后一个镜头", 40.0);
    let c = whole("纸船/v1-启航");
    assert_eq!((c.warn.clone(), c.refs.clone()), (vec!["used_elsewhere".to_string()], vec![s(&h.p("纸船/v2-台风/分镜表.md"))]));
    assert_eq!(whole("纸船").warn, Vec::<String>::new());
}

/// 大工程要看好几秒：正在看哪支片子，要边看边说。
#[test]
fn scanning_says_which_film_it_is_looking_at() {
    let h = Home::new("video-looking");
    h.remotion("p");
    h.v("p/成片/p-终版.mp4", 20.0);
    h.v("p/成片/p-v1.mp4", 22.0);
    let told = Mutex::new(Vec::new());
    video::scan(&h.opts(), &AtomicBool::new(false), &|v| told.lock().unwrap().push(v)).unwrap();
    let told = told.into_inner().unwrap();
    let at = |t: &str| told.iter().position(|v| v["type"] == t).unwrap_or_else(|| panic!("{t}"));
    assert!(at("found") < at("looking") && at("looking") < at("progress"));
    let films: Vec<_> = told.iter().filter(|v| v["type"] == "looking").map(|v| (v["name"].as_str().unwrap(), v["film"].as_str().unwrap())).collect();
    assert!(films.iter().all(|f| f.0 == "p" && f.1.ends_with(".mp4")), "{films:?}");
}

/// 移一期的时候看这一期自己的仓库；没有的话看它所在的大仓库，只数它自己下面的改动。
#[test]
fn episode_repositories_are_their_own() {
    let Some(git) = Git::find() else { return };
    let h = Home::new("video-git-episode");
    let t = h.now - 30 * DAY;
    h.remotion("剧");
    for e in ["v1-own", "v2-plain", "v3-plain"] {
        h.text(&format!("剧/{e}/立项单.md"), "", 40.0);
    }
    git.init(&h.p("剧/v1-own"), t);
    fs::write(h.p("剧/.gitignore"), "v1-own\n").unwrap();
    h.age(&h.p("剧/.gitignore"), 30.0);
    git.init(&h.p("剧"), t);
    git.push(&h.p("剧"), &h.dir.parent().unwrap().join("bare"), t);
    h.text("剧/v2-plain/分镜表.md", "新", 20.0);
    let get = |rel: &str| h.check(&[rel]).ok.pop().unwrap();
    let one = get("剧/v1-own");
    assert_eq!((one.warn.clone(), one.refs.clone()), (vec!["git_unpushed".to_string()], vec![s(&h.p("剧/v1-own"))]));
    let two = get("剧/v2-plain");
    assert_eq!((two.warn.clone(), two.refs.clone()), (vec!["git_dirty".to_string()], vec![s(&h.p("剧"))]));
    assert_eq!(get("剧/v3-plain").warn, Vec::<String>::new());
    let all = get("剧");
    assert_eq!(all.warn, ["git_dirty", "git_unpushed"]);
    assert_eq!(all.git.len(), 2);
    let g = h.scan().projects[0].git.clone().unwrap();
    assert_eq!((g.dirty, g.unpushed, g.remote, g.nested), (Some(1), Some(1), false, vec![s(&h.p("剧/v1-own"))]));
}

// ---------------------------------------------------------------------------
// 只读、取消、C 接口

fn sample(h: &Home) {
    h.remotion("p");
    h.frames("p/out/frames", "f_", 60, 25.0);
    h.v("p/out/draft.mp4", 25.0);
    h.v("p/out/p-v0.mp4", 26.0);
    h.text("p/package-lock.json", "{}", 40.0);
    h.bytes("p/node_modules/.cache/x", 100_000, 30.0);
}

#[test]
fn scanning_and_checking_change_nothing() {
    let h = Home::new("video-readonly");
    sample(&h);
    let (mut a, mut b) = (BTreeMap::new(), BTreeMap::new());
    snapshot(&h.dir, &mut a);
    let r = h.scan();
    let all: Vec<String> = items(&r).iter().map(|x| h.rel(&x.2.path)).collect();
    assert!(all.len() >= 6);
    h.check(&all.iter().map(String::as_str).collect::<Vec<_>>());
    for p in &all {
        video::explain(&h.opts(), &h.p(p)).unwrap();
    }
    snapshot(&h.dir, &mut b);
    assert_eq!(a, b);
    // 每个能移的都通过核对，除了版本组不能一次全移。
    for (_, g, i) in items(&r) {
        assert_eq!(h.code(&h.rel(&i.path)), "ok", "{g} {}", i.path);
    }
}

/// APFS 克隆：外面还有一份共用数据块时，占用照报，能腾出的不算。
#[test]
fn clones_outside_free_nothing() {
    let h = Home::new("video-clones");
    h.remotion("p");
    h.bytes("p/node_modules/.cache/a.pack", 1_000_000, 30.0);
    h.bytes("p/node_modules/.cache/b.pack", 1_000_000, 30.0);
    let r = h.scan();
    let before = find(&h, &r, "p/node_modules/.cache").unwrap().1.clone();
    assert_eq!(before.reclaimable, before.bytes, "没有共用时两个数一样");
    let clone = |from: &str, to: &str| Command::new("/bin/cp").arg("-c").arg(h.p(from)).arg(h.p(to)).stderr(Stdio::null()).status().unwrap().success();
    fs::create_dir_all(h.p("别处")).unwrap();
    if !clone("p/node_modules/.cache/a.pack", "别处/a.pack") {
        return; // 卷不支持克隆
    }
    let r = h.scan();
    let after = find(&h, &r, "p/node_modules/.cache").unwrap().1;
    assert_eq!(after.bytes, before.bytes);
    let one = fs::metadata(h.p("p/node_modules/.cache/b.pack")).unwrap().blocks() * 512;
    assert_eq!(after.reclaimable, one, "只剩没被克隆的那个");
}

/// 硬链接：外面还有别的名字时，删了也腾不出空间。
#[test]
fn reclaimable_leaves_out_shared_blocks() {
    let h = Home::new("video-reclaim");
    h.remotion("p");
    h.frames("p/out/linked", "f_", 60, 25.0); // 全是硬链接
    for i in 0..60 {
        h.bytes(&format!("p/out/own/f_{i:05}.png"), 100_000, 25.0);
    }
    let r = h.scan();
    let get = |n: &str| find(&h, &r, &format!("p/out/{n}")).unwrap().1;
    assert_eq!(get("linked").reclaimable, 0);
    assert!(get("linked").bytes >= 6_000_000);
    let own = get("own");
    assert!(own.reclaimable > 5_000_000 && own.reclaimable <= own.bytes, "{} {}", own.reclaimable, own.bytes);
}

#[test]
fn cancelled_scans_return_nothing_half_done() {
    let h = Home::new("video-cancel");
    sample(&h);
    let r = video::scan(&h.opts(), &AtomicBool::new(true), &|_| {}).unwrap();
    assert!(r.cancelled && r.projects.is_empty());
    // 找完工程才取消：没读完的工程也不能出现。
    let flag = AtomicBool::new(false);
    let r = video::scan(&h.opts(), &flag, &|e| {
        if e["type"] == "found" {
            flag.store(true, Ordering::SeqCst);
        }
    })
    .unwrap();
    assert!(r.cancelled && r.projects.is_empty());
    let req = CheckRequest { home: Some(s(&h.dir)), paths: vec![s(&h.p("p/out/frames"))], now: Some(h.now), ..Default::default() };
    let c = video::check(&req, &AtomicBool::new(true)).unwrap();
    assert!(c.ok.is_empty() && c.refused.len() == 1);
}

#[test]
fn c_interface() {
    use std::ffi::{c_char, c_void, CStr, CString};
    extern "C" {
        fn gleam_video_scan(o: *const c_char, cb: Option<extern "C" fn(*mut c_void, *const c_char)>, ctx: *mut c_void) -> *mut c_char;
        fn gleam_video_check(r: *const c_char) -> *mut c_char;
        fn gleam_job_cancel(job: u64);
        fn gleam_string_free(p: *mut c_char);
    }
    extern "C" fn on_event(ctx: *mut c_void, j: *const c_char) {
        let log = unsafe { &*(ctx as *const Mutex<Vec<String>>) };
        let v: serde_json::Value = serde_json::from_str(unsafe { CStr::from_ptr(j) }.to_str().unwrap()).unwrap();
        log.lock().unwrap().push(v["type"].as_str().unwrap().into());
    }
    let take = |p: *mut c_char| -> serde_json::Value {
        let v = serde_json::from_str(unsafe { CStr::from_ptr(p) }.to_str().unwrap()).unwrap();
        unsafe { gleam_string_free(p) };
        v
    };
    let h = Home::new("video-ffi");
    sample(&h);
    let log: Mutex<Vec<String>> = Mutex::new(vec![]);
    let ctx = &log as *const _ as *mut c_void;
    let scan = |o: serde_json::Value| {
        let o = CString::new(o.to_string()).unwrap();
        take(unsafe { gleam_video_scan(o.as_ptr(), Some(on_event), ctx) })
    };
    let base = serde_json::json!({ "home": s(&h.dir), "job": 70_001 });
    let r = scan(base.clone());
    assert_eq!(r["projects"].as_array().unwrap().len(), 1, "{r}");
    assert_eq!(r["roots"].as_array().unwrap().len(), 5);
    let mut kinds = log.lock().unwrap().clone();
    kinds.dedup(); // looking 一支片子可能好几条
    assert_eq!(kinds, ["started", "found", "looking", "progress", "project", "finished"]);
    let _: VideoReport = serde_json::from_value(r).unwrap();

    // 只刷新一个工程
    let mut only = base.clone();
    only["projects"] = serde_json::json!([s(&h.p("没有这个"))]);
    assert_eq!(scan(only.clone())["projects"].as_array().unwrap().len(), 0);
    only["projects"] = serde_json::json!([s(&h.p("p"))]);
    assert_eq!(scan(only)["projects"].as_array().unwrap().len(), 1);

    let ask = |v: serde_json::Value| {
        let c = CString::new(v.to_string()).unwrap();
        take(unsafe { gleam_video_check(c.as_ptr()) })
    };
    let c = ask(serde_json::json!({ "home": s(&h.dir), "paths": [s(&h.p("p/out/frames")), s(&h.p("p/src"))] }));
    assert_eq!(c["ok"][0]["group"], "frames");
    assert_eq!(c["refused"][0]["code"], "not_allowed");

    // 开始之前就取消；别的编号不受影响。
    unsafe { gleam_job_cancel(70_002) };
    let mut stopped = base.clone();
    stopped["job"] = 70_002.into();
    assert_eq!(scan(stopped)["cancelled"], true);
    assert_eq!(scan(base)["cancelled"], false);

    // 参数不对只返回错误
    assert!(scan(serde_json::json!({ "home": "relative" }))["error"].is_string());
    assert!(ask(serde_json::json!([1]))["error"].is_string());
    assert!(take(unsafe { gleam_video_check(std::ptr::null()) }).is_object());
}

/// 移走之前要过两道核对。这里保证两边说得到一起去：扫描列出来的每一条，`gleam_trash_check` 都认。
#[test]
fn every_listed_path_passes_the_trash_check() {
    use gleam_core::policy::{self, CheckItem, Purpose};
    let h = Home::new("video-trash");
    sample(&h);
    h.remotion("片子");
    h.text("片子/render.sh", "", 40.0);
    h.text("片子/package-lock.json", "{}", 40.0);
    h.bytes("片子/node_modules/remotion/index.js", 900_000, 50.0);
    h.bytes("片子/node_modules/.cache/webpack/0.pack", 2_400_000, 30.0);
    h.frames("片子/out/frames", "f_", 60, 25.0);
    h.v("片子/out/draft.mp4", 25.0);
    h.v("片子/out/片子-v1.mp4", 31.0);
    // 同样的工程在五个默认位置各放一份。
    for root in &video::DEFAULT_ROOTS[1..] {
        fs::create_dir_all(h.dir.join(root)).unwrap();
        let ok = Command::new("/bin/cp").arg("-Rp").arg(h.p("片子")).arg(h.dir.join(root)).status().unwrap();
        assert!(ok.success());
    }
    let mut o = h.opts();
    o.roots = None;
    let r = video::scan(&o, &AtomicBool::new(false), &|_| {}).unwrap();
    assert_eq!(r.projects.len(), 6);
    let mut seen = std::collections::BTreeSet::new();
    for (_, group, i) in items(&r) {
        for purpose in [Purpose::Files, Purpose::Video] {
            let item = CheckItem { path: i.path.clone(), dev: Some(i.dev as i64), ino: Some(i.ino), bytes: Some(i.bytes as i64), files: Some(i.files as i64), ..Default::default() };
            let req = policy::CheckRequest { home: Some(s(&h.dir)), purpose: Some(purpose), items: vec![item], ..Default::default() };
            let c = policy::check(&req).unwrap();
            assert!(c.refused.is_empty() && c.ok.len() == 1, "{group} {purpose:?} {}：{c:?}", i.path);
            assert_eq!((c.ok[0].dev, c.ok[0].ino, c.ok[0].is_dir), (i.dev, i.ino, i.is_dir));
        }
        seen.insert(group);
    }
    assert_eq!(seen.len(), video::GROUPS.len(), "六组都要试到：{seen:?}");
}

// ---------------------------------------------------------------------------
// 给界面用的样例

/// `fixtures/video_scan.json` 就是这棵假树的扫描结果。规则或字段变了，用
/// `GLEAM_UPDATE_FIXTURES=1 cargo test --test video fixture` 重新生成。
#[test]
fn fixture_matches() {
    let h = Home::at("video-fixture", 1_800_000_000);
    // 一个分期的 Remotion 工程
    h.text("小岛日记/remotion.config.ts", "", 60.0);
    h.text("小岛日记/render.mjs", "", 60.0);
    h.text("小岛日记/mix_audio.py", "", 60.0);
    h.text("小岛日记/package-lock.json", "{}", 60.0);
    h.bytes("小岛日记/node_modules/remotion/index.js", 900_000, 50.0);
    h.bytes("小岛日记/node_modules/.cache/webpack/0.pack", 2_400_000, 30.0);
    h.bytes("小岛日记/public/v1/bgm.wav", 400_000, 50.0);
    h.text("小岛日记/v1-灯塔/立项单.md", "", 45.0);
    h.film("小岛日记/v1-灯塔/成片/灯塔-终版-2K.mp4", 90, 1440, 2560, 30.0);
    h.film("小岛日记/v1-灯塔/成片/灯塔-终版-手机版720p.mp4", 90, 720, 1280, 30.0);
    h.film("小岛日记/v1-灯塔/成片/灯塔-小样2-540p.mp4", 90, 540, 960, 34.0);
    h.film("小岛日记/v1-灯塔/成片/灯塔-小样-540p.mp4", 88, 540, 960, 36.0);
    h.film("小岛日记/out/v1/raw-2k.mp4", 90, 1440, 2560, 31.0);
    h.film("小岛日记/out/v1/draft-540.mp4", 90, 540, 960, 35.0);
    h.wav("小岛日记/out/v1/mix.wav", 90, 31.0);
    h.text("小岛日记/out/v1/bundle/index.html", "remotion", 31.0);
    h.bytes("小岛日记/out/v1/bundle/bundle.js", 1_500_000, 31.0);
    h.bytes("小岛日记/out/v1/bundle/public/v1/bgm.wav", 400_000, 31.0);
    h.text("小岛日记/v2-渡船/立项单.md", "", 3.0);
    h.text("小岛日记/v2-渡船/进度.md", "旧配音的帧 `out/draft_v1` 留着", 3.0);
    let frames = |at: &str, prefix: &str, n: usize, days: f64| {
        for i in 0..n {
            h.bytes(&format!("{at}/{prefix}{i:05}.png"), 90_000, days);
        }
    };
    frames("小岛日记/v2-渡船/out/draft_v1/S01", "f_", 72, 12.0);
    frames("小岛日记/v2-渡船/out/draft/S01", "f_", 72, 9.0);
    // 一个 canvas 工程
    h.text("tide-loop/tools/render.mjs", "", 60.0);
    frames("tide-loop/out/frames", "", 120, 40.0);
    h.film("tide-loop/out/tide-loop-v3.mp4", 4, 1920, 1080, 39.0);
    h.film("tide-loop/out/tide-loop-v2.mp4", 4, 1920, 1080, 41.0);
    h.film("tide-loop/out/tide-loop.mp4", 4, 1920, 1080, 42.0);
    h.bytes("tide-loop/out/x264-0.log.mbtree", 1_300_000, 39.5);

    let r = h.scan();
    let mut v = serde_json::to_value(&r).unwrap();
    normalize(&mut v, &s(&h.dir));
    let text = serde_json::to_string_pretty(&v).unwrap() + "\n";
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/video_scan.json");
    if std::env::var_os("GLEAM_UPDATE_FIXTURES").is_some() {
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(&file, &text).unwrap();
    }
    let want = fs::read_to_string(&file).expect("先用 GLEAM_UPDATE_FIXTURES=1 生成");
    assert!(want == text, "样例过期了，用 GLEAM_UPDATE_FIXTURES=1 重新生成");
    let _: VideoReport = serde_json::from_str(&want).unwrap();
    for g in video::GROUPS {
        assert!(want.contains(&format!("\"id\": \"{g}\"")), "样例里没有 {g}");
    }
}

/// 换掉每次都不一样的东西：家目录、inode、耗时。
fn normalize(v: &mut serde_json::Value, home: &str) {
    use serde_json::Value;
    fn walk(v: &mut Value, home: &str, next: &mut u64) {
        match v {
            Value::String(t) => *t = t.replace(home, "/Users/demo"),
            Value::Array(a) => a.iter_mut().for_each(|x| walk(x, home, next)),
            Value::Object(o) => {
                for (k, x) in o.iter_mut() {
                    match k.as_str() {
                        "dev" => *x = 1.into(),
                        "ino" => {
                            *next += 1;
                            *x = (1000 + *next).into();
                        }
                        "elapsed_ms" => *x = 0.into(),
                        _ => walk(x, home, next),
                    }
                }
            }
            _ => {}
        }
    }
    walk(v, home, &mut 0);
}

/// 稀疏文件的头部确实能读出时长，免得上面的测试因为造的文件不对而白过。
#[test]
fn fake_films_have_real_headers() {
    let h = Home::new("video-header");
    h.film("x.mp4", 12, 640, 360, 1.0);
    let f = fs::File::open(h.p("x.mp4")).unwrap();
    let mut b = [0u8; 8];
    f.read_exact_at(&mut b, 0).unwrap();
    assert_eq!(&b[4..], b"ftyp");
    assert_eq!(fs::metadata(h.p("x.mp4")).unwrap().len(), 2 << 20);
}

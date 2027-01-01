//! 重影的包：两份内容完全相同的应用、录音工程、剪辑资料库…… 包是一个整体，只作为一项出现，从不拆开列。
//!
//! 1. **候选**：范围里最外层的包（照片图库这类受管资料库除外），文件数和别的包相同的才往下看；
//! 2. **清单**：现场列出包里的每一项（相对路径、类型、大小、可执行位、链接指向），清单一样的才值得读内容；
//! 3. **内容**：按清单顺序逐个文件比。几个包在同一位置本来就共用一份数据（同一个 inode 或克隆编号）的不用读，
//!    其余每份数据只读一次；
//! 4. **复查**：算完再列一遍清单，期间有任何增删改就不算。

use super::*;
use crate::walk::{list_children, measure_with, MeasureOptions, MeasureReport};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

/// 几个包在这个位置是同一份数据，不用读。
const SAME: u32 = u32::MAX;

/// 包里的一个非空文件。
#[derive(Clone, Debug, PartialEq, Eq)]
struct Part {
    path: CString,
    snap: Snap,
    key: DataKey,
}

/// 一个包此刻的样子。
#[derive(Debug)]
pub(super) struct Manifest {
    /// 包这个文件夹本身。
    dir: Stat,
    /// 名字、类型、大小、可执行位、链接指向的指纹，不含文件内容。
    pub(super) digest: Digest,
    parts: Vec<Part>,
    /// 文件个数，含空文件。
    files: u32,
    pub(super) logical: u64,
    /// 占用的空间，同一个 inode 只算一次。
    pub(super) alloc: u64,
}

pub(super) struct Read {
    pub(super) path: CString,
    pub(super) snap: Snap,
    /// 属于哪个包（`plan.packs` 的下标），给进度显示用。
    pub(super) pack: u32,
}

/// 清单相同的几个包。
pub(super) struct PackSet {
    /// (`plan.packs` 的下标, 清单)。
    pub(super) packs: Vec<(u32, Manifest)>,
    pub(super) reads: Vec<Read>,
    /// `source[包][第几个文件]` = 内容在 `reads` 的哪一项，或者 [`SAME`]。
    source: Vec<Vec<u32>>,
}

/// 正在算的一组包。
pub(super) struct PackRun<'p> {
    pub(super) set: &'p PackSet,
    pub(super) blobs: Vec<Blob<'p>>,
    pub(super) left: AtomicU32,
}

impl PackSet {
    fn new(packs: Vec<(u32, Manifest)>) -> PackSet {
        let mut reads: Vec<Read> = Vec::new();
        let mut seen: HashMap<(DataKey, u64), u32> = HashMap::new();
        let n = packs[0].1.parts.len();
        let mut source = vec![Vec::with_capacity(n); packs.len()];
        for i in 0..n {
            let first = packs[0].1.parts[i].key;
            let same = packs.iter().all(|(_, m)| m.parts[i].key == first);
            for (out, (pack, m)) in source.iter_mut().zip(&packs) {
                let x = &m.parts[i];
                out.push(if same {
                    SAME
                } else {
                    *seen.entry((x.key, x.snap.len)).or_insert_with(|| {
                        reads.push(Read { path: x.path.clone(), snap: x.snap, pack: *pack });
                        reads.len() as u32 - 1
                    })
                });
            }
        }
        PackSet { packs, reads, source }
    }
}

/// 从树里挑出文件数和别的包相同的包。只读树。
pub(super) fn candidates(t: &Index, min_bytes: u64, in_scope: &dyn Fn(u32) -> bool, plan: &mut Plan) {
    const SKIP: u16 = F_INSIDE_PACKAGE
        | F_IN_TRASH
        | F_MANAGED_LIBRARY
        | F_REMOVED
        | F_CLOUD
        | F_DATALESS
        | F_LOSSY_NAME
        | F_HAS_DENIED
        | F_TOO_DEEP
        | F_TRUNCATED_HERE;
    let mut found: Vec<(u32, u32)> = (0..t.node_count() as u32)
        .filter(|&id| t.kind(id) == KIND_PACKAGE && t.flags(id) & SKIP == 0 && t.bytes(id) >= min_bytes && in_scope(id))
        .map(|id| (t.files(id), id))
        .collect();
    plan.counts.packages = found.len() as u64;
    found.sort_unstable();
    for run in found.chunk_by(|a, b| a.0 == b.0).filter(|r| r.len() >= 2) {
        let first = plan.packs.len() as u32;
        plan.packs.extend(run.iter().map(|&(_, id)| FileRef {
            id,
            ino: t.ino(id),
            path: CString::new(t.path_bytes(id)).unwrap_or_default(),
        }));
        plan.pack_runs.push((first, plan.packs.len() as u32, run[0].0));
    }
}

fn dir_stat(path: &CStr) -> Result<Stat, Miss> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::lstat(path.as_ptr(), &mut st) } != 0 {
        return Err(last_miss());
    }
    if st.st_mode & libc::S_IFMT != libc::S_IFDIR {
        return Err(Miss::Changed);
    }
    if st.st_flags & SF_DATALESS != 0 {
        return Err(Miss::Dataless);
    }
    // 文件夹的 st_nlink 是子项个数，不是硬链接。
    Ok(Stat { nlink: 1, ..raw_stat(&st) })
}

fn os(p: &[u8]) -> &Path {
    Path::new(OsStr::from_bytes(p))
}

/// 列出一个包里的每一项。取消时返回 `Ok(None)`；有一项读不了、不在本机或者是别的卷，整个包就不比。
fn manifest(p: &FileRef, files: u32, cancel: &AtomicBool) -> Result<Option<Manifest>, Miss> {
    let dir = dir_stat(&p.path)?;
    if dir.snap.ino != p.ino {
        return Err(Miss::Changed);
    }
    let io = |e: std::io::Error| miss_of(e.raw_os_error().unwrap_or(0));
    let mut m = Manifest { dir, digest: [0; 32], parts: Vec::new(), files: 0, logical: 0, alloc: 0 };
    let mut h = Sha::new();
    let mut linked: HashSet<u64> = HashSet::new();
    let root = p.path.as_bytes();
    let mut stack: Vec<Vec<u8>> = vec![root.to_vec()];
    while let Some(at) = stack.pop() {
        if cancel.load(Relaxed) {
            return Ok(None);
        }
        let mut kids = list_children(os(&at)).map_err(io)?;
        kids.sort_unstable_by(|a, b| a.name.cmp(&b.name));
        let mut dirs: Vec<Vec<u8>> = Vec::new();
        for k in kids {
            let mut path = at.clone();
            path.push(b'/');
            path.extend_from_slice(&k.name);
            let rel = &path[root.len() + 1..];
            let mut line = |tag: u8, extra: &[u8]| {
                h.update(&[tag]);
                h.update(&(rel.len() as u64).to_le_bytes());
                h.update(rel);
                h.update(&(extra.len() as u64).to_le_bytes());
                h.update(extra);
            };
            match k.kind {
                KIND_DIR | KIND_PACKAGE => {
                    line(b'd', &[]);
                    dirs.push(path);
                }
                KIND_SYMLINK => {
                    let to = std::fs::read_link(os(&path)).map_err(io)?;
                    line(b'l', to.as_os_str().as_bytes());
                }
                KIND_FILE => {
                    let path = CString::new(path.clone()).map_err(|_| Miss::Unreadable)?;
                    let st = lstat(&path)?;
                    if st.snap.ino != k.ino {
                        return Err(Miss::Changed);
                    }
                    let mut extra = st.snap.len.to_le_bytes().to_vec();
                    extra.push(st.exec as u8);
                    line(b'f', &extra);
                    m.files += 1;
                    m.logical += st.snap.len;
                    if st.nlink <= 1 || linked.insert(st.snap.ino) {
                        m.alloc += st.alloc;
                    }
                    if st.snap.len > 0 {
                        let share = Share { clone_id: k.clone_id, ext: k.ext_flags, private: None, refs: 0 };
                        m.parts.push(Part { path, snap: st.snap, key: share.key(k.ino) });
                    }
                }
                KIND_CLOUD => return Err(Miss::Dataless),
                _ => return Err(Miss::Unreadable), // 挂载点、管道、套接字
            }
        }
        stack.extend(dirs.into_iter().rev());
    }
    // 和扫描时的文件数对不上：之后增删过，或者有哪一项的属性没读出来。
    if m.files != files {
        return Err(Miss::Changed);
    }
    m.digest = h.finish();
    Ok(Some(m))
}

impl Job<'_> {
    fn miss_pack(&self, pack: u32, why: Miss) {
        self.miss(self.plan.files.len() as u32 + pack, why);
    }

    /// 列清单，清单相同的归到一起。
    pub(super) fn list_packs(&self) -> Vec<PackSet> {
        let p = self.plan;
        let todo: Vec<(u32, u32)> = p.pack_runs.iter().flat_map(|&(a, b, files)| (a..b).map(move |i| (i, files))).collect();
        if todo.is_empty() || self.stop() {
            return Vec::new();
        }
        let next = AtomicUsize::new(0);
        let found = workers(self.opts.threads.min(todo.len()), || {
            let mut mine = Vec::new();
            while let Some(&(i, files)) = todo.get(next.fetch_add(1, Relaxed)) {
                match manifest(&p.packs[i as usize], files, self.cancel) {
                    Ok(Some(m)) => mine.push((i, m)),
                    Ok(None) => return Vec::new(),
                    Err(why) => self.miss_pack(i, why),
                }
            }
            mine
        });
        let mut same: BTreeMap<Digest, Vec<(u32, Manifest)>> = BTreeMap::new();
        for (i, m) in found.into_iter().flatten() {
            same.entry(m.digest).or_default().push((i, m));
        }
        same.into_values()
            .filter(|v| v.len() >= 2)
            .map(|mut v| {
                v.sort_unstable_by_key(|x| x.0);
                PackSet::new(v)
            })
            .collect()
    }

    /// 一组包的内容都算完了：按内容拆开，两份以上的复查一遍再发出去。
    pub(super) fn settle_packs(&self, r: &PackRun) {
        let mut same: BTreeMap<Digest, Vec<usize>> = BTreeMap::new();
        'pack: for (k, (pack, m)) in r.set.packs.iter().enumerate() {
            let mut h = Sha::new();
            h.update(b"gleam-package/1");
            h.update(&m.digest);
            for &src in &r.set.source[k] {
                if src == SAME {
                    h.update(&[0; 32]);
                    continue;
                }
                let b = &r.blobs[src as usize];
                let Some(d) = b.out.get() else {
                    self.miss_pack(*pack, b.bad.get().copied().unwrap_or(Miss::Changed));
                    continue 'pack;
                };
                h.update(d);
            }
            same.entry(h.finish()).or_default().push(k);
        }
        let likely = hex16(&r.set.packs[0].1.digest);
        let mut any = false;
        for (digest, ks) in same.iter().filter(|(_, ks)| ks.len() >= 2) {
            let mut live: Vec<(u32, &Manifest)> = Vec::new();
            for &k in ks {
                let (pack, m) = &r.set.packs[k];
                match manifest(&self.plan.packs[*pack as usize], m.files, self.cancel) {
                    Ok(Some(now)) if now.unchanged(m) => live.push((*pack, m)),
                    Ok(Some(_)) => self.miss_pack(*pack, Miss::Changed),
                    Ok(None) => return,
                    Err(why) => self.miss_pack(*pack, why),
                }
            }
            if live.len() < 2 {
                continue;
            }
            let Some(g) = self.pack_group(live) else { return };
            self.announce(DupeGroup { hash: hex16(digest), likely: Some(likely.clone()), ..g });
            any = true;
        }
        if !any {
            (self.emit)(json!({ "type": "dupe_dissolved", "likely": likely }));
        }
    }

    /// 占用和「至少能腾出」都交给确认表单用的同一套测量。取消时返回 None。
    fn weigh(&self, paths: &[PathBuf]) -> Option<MeasureReport> {
        let o = MeasureOptions { reclaim: true, ..Default::default() };
        let r = measure_with(paths, &o, self.cancel, &|_, _| {}, None);
        (!r.cancelled).then_some(r)
    }

    fn pack_group(&self, live: Vec<(u32, &Manifest)>) -> Option<DupeGroup> {
        let plan = self.plan;
        let path = |i: u32| plan.packs[i as usize].path.as_bytes();
        let stems: HashSet<String> = live.iter().map(|&(i, _)| stem(file_name(path(i))).to_lowercase()).collect();
        let mut list: Vec<(KeepRank, u32, &Manifest)> =
            live.into_iter().map(|(i, m)| (keep_rank(&plan.home, path(i), &m.dir, &stems), i, m)).collect();
        list.sort_by(|a, b| a.0.cmp(&b.0));

        let family = families(&list.iter().map(|x| x.2).collect::<Vec<_>>());
        let paths: Vec<PathBuf> = list.iter().map(|x| os(path(x.1)).to_path_buf()).collect();
        let mut files: Vec<DupeFile> = Vec::with_capacity(list.len());
        for (i, (_, pack, m)) in list.iter().enumerate() {
            let w = self.weigh(&paths[i..=i])?;
            let r = w.reclaim.unwrap_or_default();
            files.push(DupeFile {
                id: plan.packs[*pack as usize].id,
                path: lossy(path(*pack)),
                bytes: w.bytes,
                mtime: m.dir.snap.mtime.0,
                private_bytes: r.freed_at_least,
                // 包里常有一小部分共用、大部分独立的，只有基本腾不出空间的才叫克隆。
                clone: i > 0 && family[i] == 0 && r.freed_at_least < w.bytes / 10,
                clone_unknown: r.estimated,
                keep: i == 0,
                dev: m.dir.snap.dev,
                ino: m.dir.snap.ino,
                links: 1,
                family: family[i],
                link_paths: Vec::new(),
            });
        }
        let mut family_bytes = vec![0; family.iter().max().map_or(0, |&f| f as usize + 1)];
        for (f, out) in family_bytes.iter_mut().enumerate() {
            let who: Vec<usize> = (0..files.len()).filter(|&i| family[i] as usize == f).collect();
            if who.len() >= 2 {
                let all: Vec<PathBuf> = who.iter().map(|&i| paths[i].clone()).collect();
                let single: u64 = who.iter().map(|&i| files[i].private_bytes).sum();
                *out = self.weigh(&all)?.reclaim.unwrap_or_default().freed_at_least.saturating_sub(single);
            }
        }
        let mut g = DupeGroup {
            len: list[0].2.logical,
            hash: String::new(),
            reclaimable: 0,
            package: true,
            clone_only: files[1..].iter().all(|f| f.clone),
            family_bytes,
            likely: None,
            files,
        };
        g.reclaimable = g.smart_savings();
        Some(g)
    }
}

impl Manifest {
    fn unchanged(&self, was: &Manifest) -> bool {
        self.digest == was.digest && self.dir.snap == was.dir.snap && self.parts == was.parts
    }
}

/// 有任何一个文件共用数据块（或者就是同一个 inode）的包归为一家，编号按出场顺序。
fn families(packs: &[&Manifest]) -> Vec<u32> {
    fn root(up: &mut [usize], mut i: usize) -> usize {
        while up[i] != i {
            up[i] = up[up[i]];
            i = up[i];
        }
        i
    }
    let mut up: Vec<usize> = (0..packs.len()).collect();
    let mut owner: HashMap<DataKey, usize> = HashMap::new();
    for (i, m) in packs.iter().enumerate() {
        for x in &m.parts {
            let first = *owner.entry(x.key).or_insert(i);
            let (a, b) = (root(&mut up, first), root(&mut up, i));
            up[a.max(b)] = a.min(b);
        }
    }
    let mut ids: HashMap<usize, u32> = HashMap::new();
    (0..packs.len())
        .map(|i| {
            let r = root(&mut up, i);
            let n = ids.len() as u32;
            *ids.entry(r).or_insert(n)
        })
        .collect()
}

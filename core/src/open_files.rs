//! 当前用户的进程正打开着哪些文件（只读地问系统，不碰任何进程）。
//!
//! 除了打开的句柄，还看内存映射：模型文件通常映射进内存之后就把句柄关了，只查句柄会漏掉。
//! 别的用户（包括 root）的进程看不到，所以“没查到”不等于一定没人用，只用来多拦一道。

use crate::procs;
use rayon::prelude::*;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

/// 关心的几个目录下，被别的进程打开着的文件。
#[derive(Debug, Default)]
pub struct OpenFiles {
    /// 按路径排好序。
    files: Vec<(PathBuf, libc::pid_t)>,
}

impl OpenFiles {
    /// 查一遍。`roots` 要是解析过符号链接的真实路径，不在它们下面的文件不记。
    pub fn snapshot(roots: &[PathBuf]) -> Self {
        if roots.is_empty() {
            return Self::default();
        }
        // 自己不算：扫描线程这时正打开着这些目录。自己起的子进程也不算，见 [`procs::is_own_helper`]；
        // 系统的索引和缩略图也不算，见 [`procs::is_indexer`]。
        let me = std::process::id() as libc::pid_t;
        let mut files: Vec<_> = procs::all_pids()
            .into_par_iter()
            .filter(|&pid| pid != me)
            .flat_map_iter(|pid| {
                let mut found = Vec::new();
                let mut keep = |vi: &libc::vnode_info_path| {
                    let path = Path::new(OsStr::from_bytes(procs::vnode_path(vi)));
                    if roots.iter().any(|r| path.starts_with(r)) {
                        found.push((path.to_path_buf(), pid));
                    }
                };
                procs::each_open_file(pid, &mut |vi, _| keep(vi));
                procs::each_mapped_file(pid, &mut |r| keep(&r.prp_vip));
                if !found.is_empty() && (procs::is_own_helper(pid) || procs::is_indexer(pid)) {
                    found.clear();
                }
                found
            })
            .collect();
        files.sort_unstable();
        files.dedup();
        Self { files }
    }

    /// 哪个进程正打开着 `path` 或它里面的文件。`path` 要是真实路径。
    pub fn user_of(&self, path: &Path) -> Option<libc::pid_t> {
        let at = self.files.partition_point(|(p, _)| p.as_path() < path);
        self.files.get(at).filter(|(p, _)| p.starts_with(path)).map(|(_, pid)| *pid)
    }
}

/// 进程名，给人看的。
pub fn process_name(pid: libc::pid_t) -> String {
    match procs::proc_name(pid) {
        n if n.is_empty() => format!("进程 {pid}"),
        n => n,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prefix_lookup() {
        let mut files = vec![
            (PathBuf::from("/a/models--x/blobs/1"), 7),
            (PathBuf::from("/a/models--x-large/blobs/1"), 8),
            (PathBuf::from("/a/z"), 9),
        ];
        files.sort_unstable();
        let o = OpenFiles { files };
        assert_eq!(o.user_of(Path::new("/a/models--x")), Some(7));
        assert_eq!(o.user_of(Path::new("/a/models--x-large")), Some(8));
        assert_eq!(o.user_of(Path::new("/a/models--")), None);
        assert_eq!(o.user_of(Path::new("/a/z")), Some(9));
        assert_eq!(o.user_of(Path::new("/b")), None);
    }
}

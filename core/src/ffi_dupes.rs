//! `gleam_dupes` 的 C 接口。见 include/gleam_tools.h；算法在 dupes.rs。

use std::ffi::{c_char, c_void};
use std::sync::Mutex;

use crate::jobs::JobToken;
use crate::{dupes, guarded, read_json, Emitter, EventCallback};

/// 在一棵建好的空间树上找内容相同的文件。阻塞调用，放在后台线程；只读，不移动任何东西。
///
/// 输入 `{"handle","job","min_bytes","under"?,"include_library"?,"include_hidden"?,"include_packages"?,"exclude_dir_names"?,"max_groups"?}`。
/// 事件：
/// - `dupe_progress {stage: size|head|full, done_files, total_files, done_bytes, total_bytes, groups, reclaimable, path?}`，约 15 Hz；
/// - `dupe_likely {groups:[{likely,len,count,package,reclaimable_max,files:[{id,path}]}], total_groups, total_files, reclaimable_max}`，
///   头尾比完后发一次：很可能重复、还没逐字节核对；
/// - `dupe_group {group}`：核对完一组发一次，`group.likely` 对应上面的编号；
/// - `dupe_dissolved {likely}`：核对下来并不相同。
///
/// 输出 `{groups, total_groups, limited, reclaimable, candidates, hashed_bytes, changed_during_scan, skipped_dataless, …, cancelled}`。
/// 取消时照样返回已经核对完的组。
#[no_mangle]
pub extern "C" fn gleam_dupes(json: *const c_char, cb: EventCallback, ctx: *mut c_void) -> *mut c_char {
    let emitter = Emitter { cb, ctx, lock: Mutex::new(()) };
    guarded(|| {
        let req: dupes::DupesRequest = read_json(json)?;
        let token = JobToken::register(req.job);
        let out = dupes::run(&req, token.flag(), &|v| emitter.emit(v))?;
        Ok(out.to_string())
    })
}

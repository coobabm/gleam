// Gleam 工具模块的 C 接口。约定同 gleam_core.h：返回 UTF-8 JSON（出错时 {"error"}），用 gleam_string_free 释放；
// 回调可能来自任意线程，但同一次调用里不并发进入，调用返回后不再回调。
#ifndef GLEAM_TOOLS_H
#define GLEAM_TOOLS_H

#include "gleam_core.h"

#ifdef __cplusplus
extern "C" {
#endif

// 编号给所有带 "job" 字段的调用用，包括 gleam_video.h 里的扫描和核对。
uint64_t gleam_job_begin(void);            // 与 gleam_begin 独立；gleam_cancel() 不影响 job
void     gleam_job_cancel(uint64_t job);   // 开始前调用也有效

// 空间树
char *gleam_index_build(const char *json, gleam_event_cb cb, void *ctx);
// {"handle","q":"info|paths|files|find|peek|relocate|trash_sweep|evicted|stats", ...}
//   relocate：东西换了地方，树跟着改。"items":[{"from"?,"to"?,"ino"?,"bytes"?,"files"?,"dir"?}]，按路径认：
//     移到废纸篓 from 原处 to 废纸篓里（家目录的废纸篓也在树上，所以根的大小不变）；放回反过来；清理、清倒只有 from。
//     → {"root_bytes","trash_bytes","unsure","generation"}。unsure：删掉的里面有小的硬链接，数字不一定准。
//   files：大文件。结果里的 "unreadable_count"、"unreadable":[最多 20 个路径]、"unreadable_ids" 是没有权限进去的文件夹，里面有什么不知道。
//   trash_sweep：对照废纸篓里还剩什么，没了的从树上去掉。→ 同上，再加 "gone":[路径]、"readable"。
char *gleam_index_query(const char *json);
void  gleam_index_free(uint64_t handle);

typedef struct {
  uint32_t id;        // 节点 id；伪节点（其余 N 项）为 UINT32_MAX
  uint32_t parent;    // 父行在本 slice 里的下标；焦点行为 UINT32_MAX
  uint64_t bytes;
  uint32_t files;
  uint32_t mtime;     // unix 秒
  uint32_t name_off;  // 在 names 里的偏移
  uint32_t rest;      // kind==9 时：合并了多少项
  uint16_t name_len;
  uint16_t flags;     // 节点 flags 的低 14 位 | 0x4000 actionable | 0x8000 has_more_depth
  uint8_t  depth;     // 0 = 焦点
  uint8_t  kind;
  uint8_t  type_class;
  uint8_t  dom_type;
} gleam_slice_row;    // 40 字节，Rust 侧 const assert + 偏移测试
_Static_assert(sizeof(gleam_slice_row) == 40, "gleam_slice_row");

typedef struct {
  const gleam_slice_row *rows; uint32_t count;
  const uint8_t *names; uint32_t names_len;
  uint32_t generation; uint64_t focus_bytes;
  void *owner;        // Rust 私有，勿动
} gleam_slice;

// 0 成功；-1 JSON 错；-2 句柄不存在；-3 节点不存在；-4 内部错误。成功后必须 gleam_slice_free。
int32_t gleam_index_slice(const char *json, gleam_slice *out); // {"handle","node","depth":4,"min_fraction":0.0012,"max_children":300,"max_rows":4000}
void    gleam_slice_free(gleam_slice *s);

// {"paths":[...],"job","reclaim"?:true,"since"?:unix 纳秒,"trashed"?:[...]}。"trashed" 是已经在废纸篓里的东西：
// 估算能腾出多少时当作会一起清倒（几份克隆分几次移走，最后一份移走时共用的那份也算得上）。停下时没量完的项带 "partial":true（数只会偏小）。给了 since 时每一项的 "touched" 是那之后改过的条目数
// （文件改了内容，文件夹里多了、少了东西；访达自己写的 .DS_Store 不算）。
// 文件夹里面有照片图库这类资料库时，"library" 是第一个找到的路径：它不能跟着外面的文件夹一起移走。
char *gleam_measure(const char *json, gleam_event_cb cb, void *ctx);

// 能不能移到废纸篓。只读，从不移动。{"home","purpose","items":[{"path","dev","ino","bytes"?,"files"?,"bundle_id"?,"len"?,"mtime"?}],
//  "keep_groups"?,"running_bundle_paths"?,"running_bundle_ids"?,"self_bundle"?,"stopping_programs"?,"app_roots"?}
// purpose：files 家目录里的个人文件 | video 视频工程列出来的东西 | uninstall | leftovers | reset | orphans | agents
//   视频工程的东西 files 也放行；video 的范围更窄：不进资源库和点开头的文件夹，至少在家目录下第二层。
//   移走之前还要过 gleam_video_check，它判断的是「现在还算不算可以清理的东西」。
// → {"ok":[{"path","dev","ino","is_dir","warn":[...],"real"?}],"refused":[{"path","code","reason","by"?}],"covered":[{"path","by"}]}
// code 和对应的中文都在 core/tests/fixtures/trash_check.json 的 "reasons" 里；不认识的代码直接显示 reason。
//   projects_folder：~/Projects、~/视频 本身。repo_data：.git 本身和里面的东西（跟着整个工程一起移可以）。
//   in_use：里面有 64 MB 以上的文件正开着，或者有程序停在这个文件夹里干活（终端不算）。
//   changed：不是那一个了（dev、ino），或者普通文件的 "len"（字节）、"mtime"（unix 秒）和给的不一样。
char *gleam_trash_check(const char *json);
// 只按路径说明为什么不能加入移走篮：{"home","path"} → {"code","reason"}，能移时是 {}。不碰文件系统，主线程上也能调用。
char *gleam_refusal(const char *json);
char *gleam_procs(const char *json);
// {"handle","job","min_bytes","under"?,"include_library"?,"include_hidden"?,"include_packages"?,"exclude_dir_names"?}
char *gleam_dupes(const char *json, gleam_event_cb cb, void *ctx);
char *gleam_app_leftovers(const char *json, gleam_event_cb cb, void *ctx);
// "installed" 里带上 "path"：同一个 id 在别的位置还有一份时，残留一律不预先勾选（note 是 shared_with:<id>）。
// gleam_orphans 的 "keep_small": true 连很小的组也列：动手之前重新对照「现在还有没有主人」时用。
char *gleam_orphans(const char *json, gleam_event_cb cb, void *ctx);

#ifdef __cplusplus
}
#endif

#endif

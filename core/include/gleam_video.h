// 「视频工程」模块的 C 接口（实现见 core/src/ffi_video.rs）。约定同 gleam_core.h：
// 返回 UTF-8 JSON（出错时 {"error"}），用 gleam_string_free 释放；
// 回调可能来自任意线程，但同一次调用里不并发进入，调用返回后不再回调。
// 这里的函数全是只读的：不删除、不移动、不写任何文件。真正的移动走 TrashService。
#ifndef GLEAM_VIDEO_H
#define GLEAM_VIDEO_H

#include "gleam_core.h"

#ifdef __cplusplus
extern "C" {
#endif

/// 扫描。options_json 的字段都可以省略：
///   "home": string        家目录，默认当前用户的。必须是绝对路径、属于当前用户。
///   "roots": [string]     从哪些目录往下找，默认 ~/Projects ~/Movies ~/Documents ~/Desktop ~/视频。必须在家目录里。
///   "projects": [string]  只重扫这些工程（填上次结果里的 path），移走东西之后刷新用。
///   "job": number         gleam_job_begin() 预留的编号，配合 gleam_job_cancel。
///
/// 事件：{"type":"started","roots":[{"path","state"}]}
///       {"type":"found","count","names":[…]}
///       {"type":"looking","name","film"}      正在给哪个工程的哪支片子取画面；取过的不再发，一次扫描几百条以内
///       {"type":"progress","done","total","name"}   每扫完一个工程发一次；最后一个发完以后还要互相核对一两秒
///       {"type":"project","project":{…}}      全部扫完、互相核对过以后逐个发，和最终结果里的一样
///       {"type":"finished","bytes","selected_bytes","cancelled"}
///
/// 返回 {"projects":[{id,path,name,kind,bytes,files,last_active,active,in_use,used_by,git:{dirty,unpushed,remote,nested:[…]},
///         editor_files,denied,
///         episodes:[{id,name,path,outs,bytes,last_active,active,in_use,finished}],
///         groups:[{id,bytes,reclaimable,items:[{path,name,episode,bytes,reclaimable,files,mtime,selected,reason,
///                                               is_dir,dev,ino,meta:{…}}]}]}],
///       "roots","bytes","selected_bytes","selected_reclaimable","elapsed_ms","cancelled"}
/// git：工程所在的仓库和工程里面的仓库合在一起算；nested 是里面那些的路径，没有就不出现。
/// 扫描会给视频取几张画面来比（硬件解码，只读），这台机器上头一次多花十秒左右；同一次运行里再扫就不用重取了。
/// 组 id：frames render_cache intermediate old_versions deps whole。空的组不出现。
/// meta 只放这一组用得到的字段，其余不出现：
///   frames        count first last finished
///   render_cache  kind（webpack_cache / browser / bundle）
///   intermediate  kind（raw / draft / parts / stems / pass_log） finished seconds
///   old_versions  set set_name suggest（keep / move / review） same_as seconds width height
///                 newest（true = 这一组里最新渲染的）
///                 differs（和建议保留的不是同一个剪辑：length 长短不同 / picture 画面不同 / unknown 读不出来）
///   holds         前三组和 old_versions 里：不默认勾选（不劝移走）的全部原因，代码同下面的 warn；reason 只说第一个。
///                 前三组里 selected 为 true 就一定没有 holds，反过来也一样。
///   deps          install lock linked_by contains
///   whole         kind（project / episode） linked_by estimate
///   used_in       frames、intermediate 里：别的期或别的工程的哪些脚本、说明提到了它（最多 5 个），有它就不默认勾选。
///                 old_versions 扫描时不填（反正不勾），核对时照样会用 used_elsewhere 提醒
/// seconds / width / height 从 mp4、mov 文件头读出来；mkv、webm 没有，要用 AVFoundation 补。
/// old_versions 和 deps、whole 从不默认勾选。
/// root.state：ok / missing / denied（没有权限，界面应提示授权）/ refused。
char *gleam_video_scan(const char *options_json, gleam_event_cb cb, void *ctx);

/// 移到废纸篓之前再核对。会把涉及的工程重新扫一遍，用同一套规则。
/// request_json: {"paths":[…]}，可选 "home"、"roots"（和扫描时一致）、"job"、
///   "expect": {"<path>": {"dev","ino","files","mtime"}}   扫描时看到的样子，对不上就拒绝
/// 返回 {"ok":[{path,group,project,is_dir,dev,ino,bytes,reclaimable,reason,warn:[…],refs:[…],refs_by:{<代码>:[…]},
///               cloud_count,notes:[{file,line}],git:[…]}],
///       "refused":[{path,code,reason,refs:[…]}], "nested":[path], "elapsed_ms"}
/// code：not_absolute missing symlink symlink_in_path outside_scope not_allowed changed in_use busy
///       keep_one referenced refs_unknown cancelled
/// paths 里的每一条都会在 ok / refused / nested 里出现一次；同一个路径写了两遍、或者在别的一条里面，算 nested。
/// reason：这一项现在的说明，扫描不会默认勾选它时才有。
/// refs：提醒的出处，不重复；refs_by 是同样的内容，按 warn 的代码分开。
/// 下面三项移整个工程或一期时才有：
/// git：涉及的每个仓库 {path,dirty,unpushed,remote,tracked,ignored,ignored_some,stashes}，数字为 null 是没查出来。
///   dirty、unpushed 说的只是 git 知道的部分。tracked = 要移的文件夹里有没有东西在这个仓库里；ignored = 里面有几样
///   被 .gitignore 忽略、仓库里没有的（ignored_some 举几个；依赖、缓存、输出文件夹不算）；stashes = 会跟着一起移走的 stash。
///   界面只有在 dirty、unpushed、ignored、stashes 都是 0，tracked、remote 都是 true 时才能说「都提交并推送了」。
/// notes：说明里要留着它、或者要留着它里面某样东西的原话（最多 5 行）。
/// cloud_count：只在 iCloud 上、没有查的脚本和说明一共几个。
/// warn：空的才可以不再问。有的话界面要把它、reason 和 refs 说清楚，再问一次。不认识的代码也要问，直接用 reason。
///   active           最近 7 天动过（它自己，或者它所在的工程）
///   project_in_use   工程正在被别的程序用；in_use 是它自己正在被用
///   keep_note        工程的说明里写着要留、是母带；移整个文件夹时，里面有这样的东西也算（见 notes）
///   no_finished      没有成品视频，或者依据的成品也在这次要移走的里面
///   finished_older   成品比它旧，可能还没渲完
///   finished_unclear 分不清哪个成品是它的
///   different_cut    长短、画面和成品（建议保留的那个）对不上，可能是唯一一份
///   picture_unknown  读不出时长或画面，没法比
///   source_changed   源码后来改过，这一版不一定渲得回来
///   odd_name         编号图片，但名字不像逐帧画面
///   newest           这一组里最新渲染的一版，移走就没有这一版了
///   last_copy        内容一样的几份全在这次要移走的里面
///   suggested_keep   它就是建议保留的那个
///   used_elsewhere   别的期、别的工程的脚本或说明提到了它（refs）；移整个文件夹时，提到的是里面的输出或成品
///   refs_unread      有脚本读不了，没法确认别处有没有用到它
///   refs_cloud       有脚本只在 iCloud 上、没下载，没查（refs 里举几个，一共 cloud_count 个）
///   linked mentioned 有链接指着它；别的工程的说明文字提到它（refs）
///   git_dirty git_unpushed git_unknown   有没提交的、没推送（或没有远端）的、查不出来的（refs 是仓库路径）
///   git_ignored      有东西被 .gitignore 忽略了，或者整个文件夹都不在 git 里：这台电脑上可能是唯一一份
///   git_stash        仓库里有 stash，会跟着一起移走
///   editor_files     里面有剪辑软件的工程文件
///   not_suggested    别的原因，看 reason
/// referenced：别的工程的代码按路径用到它，或者有链接指着它（包括 ~/.claude/skills、~/.local/bin 这些地方）。
/// refs_unknown：有文件夹或脚本读不了（refs 是哪些），或者没查完，不能说没人用到它。
/// 调用方移动时要核对 dev / ino 还是返回的这一对。
char *gleam_video_check(const char *request_json);

#ifdef __cplusplus
}
#endif

#endif

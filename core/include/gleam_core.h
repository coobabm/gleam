// Gleam 引擎的 C 接口（实现见 core/src/lib.rs）。所有数据都是 UTF-8 JSON 字符串。
#ifndef GLEAM_CORE_H
#define GLEAM_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 进度回调。json 只在回调期间有效。可能来自任意线程，但同一次调用里不会并发进入。
/// 调用返回之后不会再有回调，ctx 此时就可以释放
/// （cb is never invoked after gleam_scan/gleam_clean returns）。
typedef void (*gleam_event_cb)(void *ctx, const char *json);

/// 阻塞扫描。返回 ScanReport JSON（出错时是 {"error": "..."}），用 gleam_string_free 释放。
/// options_json 的字段都可以省略：
///   "home": string                  家目录，默认当前用户的。必须是绝对路径、属于当前用户，否则返回 error。
///   "running_bundle_ids": [string]  正在运行的应用，它们的缓存默认不勾，note 为 "running"。
///   "categories": [string]          只扫这些分类。
///   "op": number                    gleam_begin() 预留的编号，见下。
///   "summary_only": bool            为 true 时返回的报告里 items 为空数组（子项已随 category_done 事件发过）。
///   "include_volume_trash": bool    同时扫其他本地卷上的废纸篓（分组 "volume_trash"，默认不勾）。默认 false。
///   "include_ai_models": bool       同时列出本地 AI 模型（分类 "ai_models"，排在最后）。默认 false；
///                                   在 "categories" 里点名 "ai_models" 也可以。模型不是垃圾，默认全不勾，
///                                   界面不要把这一类算进“找到多少垃圾”的总数。
///   "only": {path: seen}            只重新看这几项，值是上次扫描给它的 "seen"。别的都和平时一样现算；和上次说的对不上的
///                                   （换了东西、废纸篓的文件夹里又放进了东西、里面多了模型、应用打开了）带 "changed"。
///                                   打开清理确认框之前用。已经不在了的不会出现在结果里。
///
/// ScanReport：categories, total_bytes, total_files, elapsed_ms, cancelled，
///   total_reclaimable（各分类 reclaimable 之和），以及
///   "together": [{"paths": [string], "reclaimable": number, "bytes"?: number}]
///                                   可省略。几项互相共用的内容（APFS 克隆、硬链接、模型共用的 hub/blobs）：paths 里的
///                                   每一项都删掉时，在各项的 reclaimable 之外还能多腾出 reclaimable 这么多；
///                                   bytes 是其中没算进任何一项 bytes 的占用。所以“勾上的能腾出多少” =
///                                   勾上各项的 reclaimable 之和 + paths 全都勾上的那几组的 reclaimable 之和。
///                                   只在这一次调用扫到的项之间找，垃圾和模型分两次扫时，两边之间共用的不在里面。
/// 每个分类：id, bytes, files, items, denied，reclaimable（各项之和，不含 view_only 的项）。
/// 每一项：path, name, group, bytes, files, selected, note?, modified?，以及
///   "reclaimable": number           删掉它实际约能腾出的字节数，不大于 bytes。APFS 克隆、硬链接还和这一项
///                                   之外共用的部分不算。每次都有。几项之间互相共用时各自都不算，
///                                   要加上报告里的 "together" 才是一起删时能腾出的。
///   "shared_bytes": number          可省略。它还用着、但别的模型也在用的共享内容，不算在 bytes 里，删它时会留着。
///   "view_only": true               可省略。只能看，gleam_clean 一定会拒绝。界面不要给勾选框，显示 reason。
///   "has_models": true              可省略。应用缓存里混着下载来的 AI 模型（.gguf、.safetensors 等大文件，或者
///                                   Hugging Face 的仓库文件夹），默认不勾。界面要写明，“全部选中”不要带上它。
///   "reason": string                可省略。给人看的一句话：为什么不勾、为什么不能删、删了会怎样。
///   "seen": string                  扫描时看到的是哪一个东西（设备、inode 等，废纸篓里的还有放进来的时间）。
///                                   不用看懂，删除时原样带回来。能删的每一项都有。
///   "changed": string               只在请求带 "only" 时有。给人看的一句话：扫描之后变了什么。
/// note 的取值："running" 正在运行或正被打开；"shader_cache" 着色器缓存，默认不勾；
///   "in_use" 模型正被某个进程使用，用完之前删不掉。以后可能增加，不认识的忽略。
/// progress 事件：category, bytes, files, path，以及 "reclaimable"：到现在为止已经确定腾得出来的字节数，
///   只增不减，和各项的 reclaimable 同口径，所以边扫边显示的数字和扫完的总数对得上。
/// 临时缓存（分组 "temp_cache"）和拖放副本（分组 "drag_copy"）在分类 "user_caches" 里。
/// 临时缓存只在家目录就是当前登录用户自己的家目录时才扫、才能删。
/// 模型的分组："huggingface"、"lmstudio"、"torch"、"llamacpp"、"whisper"、"datalab"、"ollama"（只能看）；
/// name 已经是 作者/模型，一个文件就是一个模型的那几种是文件名。~/Library/Caches 里的 llama.cpp、huggingface、
/// torch、whisper、datalab 也按模型列，不算应用缓存。
char *gleam_scan(const char *options_json, gleam_event_cb cb, void *ctx);

/// 阻塞删除。返回 CleanReport JSON（出错时是 {"error": "..."}），用 gleam_string_free 释放。
/// request_json: {"paths": [...], "seen": [...]}。seen 和 paths 一一对应，是扫描给这一项的 "seen"。
/// 扫描之后那个路径上换成了别的东西（包括放回原处又重新移进废纸篓的）就不删，写进 failed；缓存文件夹只是里面的
/// 内容变了不算。扫描时没有说过、现在才有的也不删：里面多了 AI 模型，应用打开了，废纸篓的文件夹里又放进、改过东西。缺标记的（null、数目对不上）也不删；有 paths 却整个没有 seen 时返回 error。可选字段：
///   "home": string                  同 gleam_scan。
///   "op": number                    gleam_begin() 预留的编号。
///   "running_bundle_ids": [string]  现在正在运行的应用，同 gleam_scan。扫描之后才打开的，它的缓存不删。
///   "include_volume_trash": bool    允许删除其他本地卷废纸篓里的东西，要和扫描时一致。默认 false。
/// CleanReport 的字段：
///   "freed_bytes": number           一共释放了多少字节，包括没删干净的那些项里已经删掉的部分。和 bytes 同口径。
///   "reclaimed_bytes": number       实际腾出的字节，和 reclaimable 同口径，“腾出了多少”用这个。
///   "removed": [string]             整项删掉了的路径，写法和请求里的一样。
///   "failed": [{"path", "error", "freed", "reclaimed", "seen"?}]
///                                   没删干净的路径。error 是第一个错误（按停止时正在删的那一项是“已取消”）；
///                                   freed 是这一项里已经删掉的字节数，其余的还在原处；
///                                   reclaimed 是其中实际腾出的，和 reclaimable 同口径；
///                                   seen 只在删掉了一部分时有：接着删剩下的，用它代替扫描时的那个。
///   "cancelled": bool               中途被 gleam_cancel() 停下。没轮到的路径不在 removed 也不在 failed 里。
/// clean_tick、clean_progress、clean_finished 事件里也多了 "reclaimed"。
///
/// 临时缓存、拖放副本、AI 模型只能传扫描给出的那一整项，传里面的路径会被拒绝。删模型之前会重新核对：
/// 别的模型还在用它、有文件夹读不到、正被进程打开、Hugging Face 正拿着共享内容的锁时都拒绝。
/// 只有它自己在用的共享内容（hub/blobs）跟着一起删，路径不会出现在 removed 里。
char *gleam_clean(const char *request_json, gleam_event_cb cb, void *ctx);

/// 预留一个操作编号，放进下一次 gleam_scan / gleam_clean 的 "op" 字段。
/// 在发起调用的线程上同步调用它：这样调用真正开始之前按下的停止也会生效。不传 "op" 时引擎自己取一个。
uint64_t gleam_begin(void);

/// 停止：取消所有正在进行的调用，以及所有已经用 gleam_begin() 预留了编号、但还没开始的调用。
/// 之后新开始的调用不受影响，也不会把已经取消的调用重新放行。
void gleam_cancel(void);

void gleam_string_free(char *s);

/// 静态字符串，不要释放。
const char *gleam_version(void);

#ifdef __cplusplus
}
#endif

#endif

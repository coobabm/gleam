//! 工具模块自己的取消注册表，和 `gleam_begin` / `gleam_cancel` 互不相干：
//! 智能清理的「停止」停不到新模块，新模块的停止也碰不到智能清理。
//!
//! 用法：Swift 在发起调用的线程上同步调用 `gleam_job_begin()` 拿一个编号，放进 JSON 的 `"job"` 字段；
//! Rust 侧用 [`JobToken::register`] 登记；`gleam_job_cancel(job)` 只置这一个编号的标记，
//! 编号还没开始就记进 `precancelled`，开始时标记一开始就是「已取消」。

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// 编号从 2^40 起，和 `gleam_begin()` 的编号（从 1 起）永远不重叠。
pub const FIRST_JOB: u64 = 1 << 40;
/// 最多记住这么多个「开始前就取消了」的编号。
const PRECANCEL_CAP: usize = 256;

static NEXT_JOB: AtomicU64 = AtomicU64::new(FIRST_JOB);
static NEXT_SERIAL: AtomicU64 = AtomicU64::new(1);

static JOBS: Mutex<JobRegistry> = Mutex::new(JobRegistry { live: None, precancelled: VecDeque::new() });

struct JobRegistry {
    /// job → (登记序号, 标记)。同一个 job 可以有好几个调用同时登记（例如测量和建树共用一个编号）。
    live: Option<HashMap<u64, Vec<(u64, Arc<AtomicBool>)>>>,
    precancelled: VecDeque<u64>,
}

fn jobs() -> MutexGuard<'static, JobRegistry> {
    JOBS.lock().unwrap_or_else(|e| e.into_inner())
}

/// 一次工具调用的取消标记。离开作用域（包括出错和 panic）时自动注销。
pub struct JobToken {
    job: u64,
    serial: u64,
    flag: Arc<AtomicBool>,
}

impl JobToken {
    /// 登记 `job`；没给编号时现取一个（这样的调用只能靠 drop 结束，外面取消不了）。
    /// 编号已经被 `gleam_job_cancel` 取消过时，标记一开始就是已取消。
    pub fn register(job: Option<u64>) -> JobToken {
        let job = job.unwrap_or_else(|| gleam_job_begin());
        let serial = NEXT_SERIAL.fetch_add(1, Ordering::Relaxed);
        let mut reg = jobs();
        let flag = Arc::new(AtomicBool::new(reg.precancelled.contains(&job)));
        reg.live.get_or_insert_with(HashMap::new).entry(job).or_default().push((serial, flag.clone()));
        JobToken { job, serial, flag }
    }

    pub fn job(&self) -> u64 {
        self.job
    }

    pub fn flag(&self) -> &AtomicBool {
        &self.flag
    }

    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::Relaxed)
    }
}

impl Drop for JobToken {
    fn drop(&mut self) {
        let mut reg = jobs();
        if let Some(live) = reg.live.as_mut() {
            if let Some(v) = live.get_mut(&self.job) {
                v.retain(|(s, _)| *s != self.serial);
                if v.is_empty() {
                    live.remove(&self.job);
                }
            }
        }
    }
}

/// 当前登记着的工具调用数，测试用。
#[doc(hidden)]
pub fn live_jobs() -> usize {
    jobs().live.as_ref().map(|m| m.values().map(Vec::len).sum()).unwrap_or(0)
}

/// 预留一个 job 编号，放进工具调用 JSON 的 `"job"` 字段。在发起调用的线程上同步调用。
#[no_mangle]
pub extern "C" fn gleam_job_begin() -> u64 {
    NEXT_JOB.fetch_add(1, Ordering::SeqCst)
}

/// 取消一个 job：只置这一个编号的标记。在它开始之前调用也有效。`gleam_cancel()` 永远不碰这里。
#[no_mangle]
pub extern "C" fn gleam_job_cancel(job: u64) {
    let mut reg = jobs();
    if let Some(v) = reg.live.as_ref().and_then(|m| m.get(&job)) {
        for (_, f) in v {
            f.store(true, Ordering::SeqCst);
        }
    }
    // 不论是否正在跑都记下：同一个编号之后再开始的调用也应当是已取消的。
    if !reg.precancelled.contains(&job) {
        if reg.precancelled.len() >= PRECANCEL_CAP {
            reg.precancelled.pop_front();
        }
        reg.precancelled.push_back(job);
    }
}

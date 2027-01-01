//! libc 0.2.192 里没有的常量和函数，按本机 MacOSX.sdk 的头文件自己声明（数值都核对过）。
//! libc 已经提供的（`getattrlistbulk`、`attrlist`、`ATTR_CMN_*` 的大部分、`ATTR_CMNEXT_CLONEID` /
//! `ATTR_CMNEXT_EXT_FLAGS`、`FSOPT_ATTR_CMN_EXTENDED`、`renameatx_np`、`proc_listallpids`、`proc_pidpath`）
//! 直接用 libc 的，测试里核对它们的数值没变。

use std::ffi::{c_char, c_int, c_uint, c_void};

// ---- <sys/stat.h> 文件标志 ----
/// 云端占位（iCloud、文件提供程序）：内容不在本机。
pub const SF_DATALESS: u32 = 0x4000_0000;
/// firmlink（只在系统卷和数据卷之间出现）。
pub const SF_FIRMLINK: u32 = 0x0080_0000;
pub const SF_RESTRICTED: u32 = 0x0008_0000;
pub const SF_NOUNLINK: u32 = 0x0010_0000;
pub const SF_IMMUTABLE: u32 = 0x0002_0000;
pub const SF_APPEND: u32 = 0x0004_0000;
pub const UF_IMMUTABLE: u32 = 0x0000_0002;
pub const UF_APPEND: u32 = 0x0000_0004;
pub const UF_COMPRESSED: u32 = 0x0000_0020;

// ---- <sys/stat.h> 扩展标志（ATTR_CMNEXT_EXT_FLAGS） ----
pub const EF_MAY_SHARE_BLOCKS: u64 = 0x01;
pub const EF_IS_PURGEABLE: u64 = 0x08;
pub const EF_IS_SPARSE: u64 = 0x10;
pub const EF_SHARES_ALL_BLOCKS: u64 = 0x40;

// ---- <sys/attr.h> ----
pub const ATTR_BIT_MAP_COUNT: u16 = 5;
pub const FSOPT_NOFOLLOW: u64 = 0x1;
pub const FSOPT_PACK_INVAL_ATTRS: u64 = 0x8;
pub const FSOPT_ATTR_CMN_EXTENDED: u64 = 0x20;

pub const ATTR_CMN_NAME: u32 = 0x0000_0001;
pub const ATTR_CMN_DEVID: u32 = 0x0000_0002;
pub const ATTR_CMN_OBJTYPE: u32 = 0x0000_0008;
pub const ATTR_CMN_MODTIME: u32 = 0x0000_0400;
pub const ATTR_CMN_FNDRINFO: u32 = 0x0000_4000;
pub const ATTR_CMN_FLAGS: u32 = 0x0004_0000;
pub const ATTR_CMN_FILEID: u32 = 0x0200_0000;
pub const ATTR_CMN_ADDEDTIME: u32 = 0x1000_0000;
pub const ATTR_CMN_ERROR: u32 = 0x2000_0000;
pub const ATTR_CMN_RETURNED_ATTRS: u32 = 0x8000_0000;

pub const ATTR_DIR_MOUNTSTATUS: u32 = 0x0000_0004;
pub const ATTR_DIR_ALLOCSIZE: u32 = 0x0000_0008;
pub const DIR_MNTSTATUS_MNTPOINT: u32 = 0x0000_0001;
pub const DIR_MNTSTATUS_TRIGGER: u32 = 0x0000_0002;

pub const ATTR_FILE_LINKCOUNT: u32 = 0x0000_0001;
pub const ATTR_FILE_ALLOCSIZE: u32 = 0x0000_0004;
pub const ATTR_FILE_DATALENGTH: u32 = 0x0000_0200;

pub const ATTR_CMNEXT_PRIVATESIZE: u32 = 0x0000_0008;
pub const ATTR_CMNEXT_CLONEID: u32 = 0x0000_0100;
pub const ATTR_CMNEXT_EXT_FLAGS: u32 = 0x0000_0200;
pub const ATTR_CMNEXT_CLONE_REFCNT: u32 = 0x0000_1000;

// <sys/vnode.h> enum vtype
pub const VREG: u32 = 1;
pub const VDIR: u32 = 2;
pub const VLNK: u32 = 5;

/// FinderInfo 里的 kHasBundle（CarbonCore/Finder.h）。FinderInfo 是大端序，
/// 文件和文件夹的 finderFlags 都在第 8–9 字节。
pub const K_HAS_BUNDLE: u16 = 0x2000;

// ---- <sys/resource.h> I/O 策略 ----
pub const IOPOL_TYPE_DISK: c_int = 0;
pub const IOPOL_TYPE_VFS_ATIME_UPDATES: c_int = 2;
pub const IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES: c_int = 3;
pub const IOPOL_TYPE_VFS_TRIGGER_RESOLVE: c_int = 5;
pub const IOPOL_SCOPE_THREAD: c_int = 1;
pub const IOPOL_UTILITY: c_int = 4;
pub const IOPOL_ATIME_UPDATES_OFF: c_int = 1;
pub const IOPOL_MATERIALIZE_DATALESS_FILES_OFF: c_int = 1;
pub const IOPOL_VFS_TRIGGER_RESOLVE_OFF: c_int = 1;

// ---- <sys/qos.h> ----
pub const QOS_CLASS_USER_INITIATED: c_uint = 0x19;

// ---- <libproc.h> / <sys/proc_info.h> ----
pub const PROC_ALL_PIDS: u32 = 1;
pub const PROC_LISTPIDSPATH_EXCLUDE_EVTONLY: u32 = 2;

/// `com.apple.lastuseddate#PS`：访达和启动服务记下的「上次打开」时间，16 字节 timespec。
pub const XATTR_LAST_USED: &[u8] = b"com.apple.lastuseddate#PS\0";

extern "C" {
    pub fn setiopolicy_np(iotype: c_int, scope: c_int, policy: c_int) -> c_int;
    pub fn getiopolicy_np(iotype: c_int, scope: c_int) -> c_int;
    pub fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) -> c_int;
    pub fn proc_listpidspath(
        r#type: u32,
        typeinfo: u32,
        path: *const c_char,
        pathflags: u32,
        buffer: *mut c_void,
        buffersize: c_int,
    ) -> c_int;
}

/// 给当前线程设好只读遍历需要的三条 I/O 策略和 QoS：
/// 碰到云端占位文件得到 EDEADLK 而不是下载；读目录不改访问时间；不触发 autofs 之类的挂载。
/// 只按线程设，不影响界面线程。
pub fn harden_current_thread(qos: c_uint) {
    unsafe {
        pthread_set_qos_class_self_np(qos, 0);
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
        setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF);
        setiopolicy_np(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_THREAD, IOPOL_VFS_TRIGGER_RESOLVE_OFF);
    }
}

/// `sysctlbyname` 读一个整数，读不到返回 None。
pub fn sysctl_u32(name: &str) -> Option<u32> {
    let cname = std::ffi::CString::new(name).ok()?;
    let mut v: u32 = 0;
    let mut len = std::mem::size_of::<u32>();
    let rc = unsafe { libc::sysctlbyname(cname.as_ptr(), &mut v as *mut u32 as *mut c_void, &mut len, std::ptr::null_mut(), 0) };
    (rc == 0 && len == std::mem::size_of::<u32>()).then_some(v)
}

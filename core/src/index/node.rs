//! 空间树的节点布局、kind 和 flags 常量。

/// 空 id（没有父节点、伪节点）。
pub const NONE: u32 = u32::MAX;

// ---- kind ----
pub const KIND_DIR: u8 = 0;
pub const KIND_FILE: u8 = 1;
/// 小文件汇总：所在目录里小于 `keep_file_min` 的文件、符号链接，以及被并掉的小文件夹。
/// 这种节点的 `first` 字段记「并进来的文件夹个数」（见 [`crate::index::Index::folded_dirs`]）。
pub const KIND_SMALL: u8 = 2;
pub const KIND_DENIED: u8 = 3;
pub const KIND_MOUNT: u8 = 4;
/// 云端占位（SF_DATALESS 目录、EDEADLK），或者 `skip_cloud` 时跳过的云盘根（带 CLOUD、不带 DATALESS）。
pub const KIND_CLOUD: u8 = 5;
/// 需要授权（`locked_roots`），没有打开。
pub const KIND_LOCKED: u8 = 6;
/// 包（照样进入计算大小）。
pub const KIND_PACKAGE: u8 = 7;
/// 符号链接：只在汇总里计数，不单独成节点。
pub const KIND_SYMLINK: u8 = 8;
/// 「其余 N 项」伪节点，只出现在 slice 里。
pub const KIND_REST: u8 = 9;

// ---- flags ----
pub const F_PACKAGE: u16 = 1;
pub const F_INSIDE_PACKAGE: u16 = 2;
pub const F_MULTI_LINK: u16 = 4;
pub const F_HARDLINK_DUP: u16 = 8;
pub const F_LOSSY_NAME: u16 = 16;
pub const F_HAS_DENIED: u16 = 32;
pub const F_REMOVED: u16 = 64;
pub const F_CLOUD: u16 = 128;
pub const F_DATALESS: u16 = 256;
pub const F_MANAGED_LIBRARY: u16 = 512;
pub const F_SMART_ROOT: u16 = 1024;
pub const F_IN_TRASH: u16 = 2048;
pub const F_TOO_DEEP: u16 = 4096;
/// 这里没扫完：节点数到了上限，或者扫描被取消（`keep_partial`）。
pub const F_TRUNCATED_HERE: u16 = 8192;

/// 往子孙节点继承的 flags。
pub const INHERITED: u16 = F_INSIDE_PACKAGE | F_CLOUD | F_IN_TRASH | F_MANAGED_LIBRARY;

/// `aux` 位：按路径规则（不做 I/O）判断可以加入移走篮。
pub const AUX_ACTIONABLE: u8 = 1;

/// 40 字节的节点。子节点是 `child_ids[first..first+count]`，按 bytes 从大到小排；
/// id 是按名字排序的 BFS 编号，父节点 id 一定小于子节点。
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Node {
    /// 整棵子树，按已分配块计（硬链接只算一次）。
    pub bytes: u64,
    /// 文件数，饱和计数。
    pub files: u32,
    pub parent: u32,
    pub first: u32,
    pub count: u32,
    pub name_off: u32,
    /// unix 秒；目录取子树里最新的。
    pub mtime: u32,
    pub name_len: u16,
    pub flags: u16,
    pub kind: u8,
    pub type_class: u8,
    /// 目录里按字节数占多数的类型。
    pub dom_type: u8,
    /// 内部用：`AUX_ACTIONABLE` 等。
    pub aux: u8,
}

const _: () = assert!(std::mem::size_of::<Node>() == 40);

/// 单独成节点的文件的额外信息，按 node 排好（二分查找）。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct FileExtra {
    pub node: u32,
    /// 放进所在文件夹的时间（ATTR_CMN_ADDEDTIME），unix 秒，0 = 未知。
    pub added: u32,
    /// 逻辑大小（st_size）。
    pub len: u64,
    /// APFS 克隆编号（没共享时等于自己的 inode；只能比相等）。0 = 未知。
    pub clone_id: u64,
    /// st_flags（UF_COMPRESSED、SF_DATALESS 等）。
    pub st_flags: u32,
    /// ATTR_CMNEXT_EXT_FLAGS 的低 32 位（EF_MAY_SHARE_BLOCKS、EF_IS_PURGEABLE、EF_IS_SPARSE、EF_SHARES_ALL_BLOCKS）。
    pub ext_flags: u32,
}

/// 可读的 kind 名字，给 JSON 和命令行用。
pub fn kind_name(kind: u8) -> &'static str {
    match kind {
        KIND_DIR => "dir",
        KIND_FILE => "file",
        KIND_SMALL => "small",
        KIND_DENIED => "denied",
        KIND_MOUNT => "mount",
        KIND_CLOUD => "cloud",
        KIND_LOCKED => "locked",
        KIND_PACKAGE => "package",
        KIND_SYMLINK => "symlink",
        KIND_REST => "rest",
        _ => "?",
    }
}

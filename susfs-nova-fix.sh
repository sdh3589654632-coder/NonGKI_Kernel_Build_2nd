#!/bin/bash
#
# susfs-nova-fix.sh —— SukiSU Nova (builtin-new) 版:在 CI 构建时修补 SUSFS 的两个缺陷
#   (BakaSU 版仍用原来的 susfs-death-fix.sh,两者互不影响)
#
# 用法（在 workflow 里）：
#   cd $GITHUB_WORKSPACE/device_kernel
#   bash $GITHUB_WORKSPACE/susfs-nova-fix.sh .
#
# 修复内容：
#   1. susfs_run_sus_path_loop(): 把 kern_path() 移出 SRCU 临界区。
#      原实现持 susfs_srcu_sus_path_loop 调 kern_path()，kern_path 会睡眠，
#      SRCU reader 睡眠导致 workqueue worker 长时间忙，PM freezer 在
#      suspend 时等它 → 睡死。
#   2. susfs_extra_works 未初始化竞态：setuid/umount hook 可能在
#      susfs_init() 的 INIT_WORK() 之前 schedule_work()，提交 func=NULL 的
#      work → 早期启动崩溃（卡第二屏 / 随机重启）。
#
# 脚本对每个修改都做存在性检查，改不动会以非 0 退出，不会静默放过。

set -e

KROOT="${1:-.}"
cd "$KROOT" || exit 1

SUSFS=fs/susfs.c

log() { echo "[susfs-fix] $*"; }
die() { echo "[susfs-fix] ERROR: $*" >&2; exit 1; }

[ -f "$SUSFS" ] || die "$SUSFS 不存在"

##############################################################################
# 修复 1: susfs_run_sus_path_loop
##############################################################################

log "修补 susfs_run_sus_path_loop..."

python3 - "$SUSFS" <<'PY'
import re, sys

path = sys.argv[1]
src = open(path).read()

# 已经修过就跳过
if 'susfs_reflag_sus_path_one' in src:
    print("[susfs-fix] susfs_run_sus_path_loop 已是修复版，跳过")
    sys.exit(0)

# 定位原函数（从 static void susfs_run_sus_path_loop 到匹配的右花括号）
m = re.search(r'static void susfs_run_sus_path_loop\(void\)\s*\{', src)
if not m:
    print("[susfs-fix] ERROR: 找不到 susfs_run_sus_path_loop 定义", file=sys.stderr)
    sys.exit(1)

start = m.start()
i = src.index('{', start)
depth = 0
end = i
while end < len(src):
    if src[end] == '{':
        depth += 1
    elif src[end] == '}':
        depth -= 1
        if depth == 0:
            break
    end += 1
if depth != 0:
    print("[susfs-fix] ERROR: 花括号不平衡", file=sys.stderr)
    sys.exit(1)
end += 1  # 包含右花括号

old_func = src[start:end]

if 'kern_path' not in old_func:
    print("[susfs-fix] ERROR: 原函数里没有 kern_path，源码结构异常", file=sys.stderr)
    sys.exit(1)

new_func = r'''/*
 * Re-flag one sus_path entry. Must be called with no SRCU/RCU lock held:
 * kern_path() performs path lookups and may sleep on I/O, and holding
 * susfs_srcu_sus_path_loop across such a sleep keeps the workqueue worker
 * busy for an unbounded time. The PM freezer waits on that worker during
 * suspend, which surfaces as a sleep of death on affected devices.
 */
static void susfs_reflag_sus_path_one(const char *target_pathname)
{
	struct path path;
	struct inode *inode;
	struct fuse_inode *fi = NULL;

	if (kern_path(target_pathname, 0, &path))
		return;

	inode = d_backing_inode(path.dentry);
	if (!inode || !inode->i_mapping) {
		SUSFS_LOGE("inode || inode->i_mapping is NULL\n");
		path_put(&path);
		return;
	}

	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (!fi || !fi->inode.i_mapping) {
			SUSFS_LOGE("fi || fi->inode.i_mapping is NULL\n");
			path_put(&path);
			return;
		}
		set_bit(AS_FLAGS_SUS_PATH, &fi->inode.i_mapping->flags);
		set_bit(AS_FLAGS_SUS_PATH, &inode->i_mapping->flags);
		SUSFS_LOGI("re-flag AS_FLAGS_SUS_PATH on path '%s', fi->inode.i_ino: '%lu', fi->inode.i_mapping->flags: 0x%lx\n",
				target_pathname, fi->inode.i_ino, fi->inode.i_mapping->flags);
	} else {
		susfs_flag_sdcardfs_lower_inode(inode, target_pathname);
		set_bit(AS_FLAGS_SUS_PATH, &inode->i_mapping->flags);
		SUSFS_LOGI("re-flag AS_FLAGS_SUS_PATH on path '%s', inode->i_ino: '%lu', inode->i_mapping->flags: 0x%lx\n",
				target_pathname, inode->i_ino, inode->i_mapping->flags);
	}
	path_put(&path);
}

/*
 * Snapshot the sus_path list under SRCU, release the lock, then walk the
 * snapshot with no lock held. Allocation happens before taking the lock so
 * that nothing which can sleep runs inside the SRCU read section.
 */
static void susfs_run_sus_path_loop(void) {
	struct st_susfs_sus_path_list *cursor = NULL;
	const struct cred *saved;
	char *names = NULL;
	int count = 0, capacity = 0, i;
	int srcu_idx;

	rcu_read_lock();
	list_for_each_entry_rcu(cursor, &LH_SUS_PATH_LOOP, list)
		capacity++;
	rcu_read_unlock();

	if (!capacity)
		return;

	names = kvmalloc(capacity * SUSFS_MAX_LEN_PATHNAME, GFP_KERNEL | __GFP_ZERO);
	if (!names) {
		SUSFS_LOGE("failed to allocate sus_path snapshot\n");
		return;
	}

	saved = override_creds(ksu_cred);

	srcu_idx = srcu_read_lock(&susfs_srcu_sus_path_loop);
	i = 0;
	list_for_each_entry_rcu(cursor, &LH_SUS_PATH_LOOP, list) {
		if (i >= capacity)
			break;
		strscpy(names + (size_t)i * SUSFS_MAX_LEN_PATHNAME,
			cursor->target_pathname, SUSFS_MAX_LEN_PATHNAME - 1);
		i++;
	}
	count = i;
	srcu_read_unlock(&susfs_srcu_sus_path_loop, srcu_idx);

	for (i = 0; i < count; i++)
		susfs_reflag_sus_path_one(names + (size_t)i * SUSFS_MAX_LEN_PATHNAME);

	revert_creds(saved);
	kvfree(names);
}'''

src = src[:start] + new_func + src[end:]
open(path, 'w').write(src)
print("[susfs-fix] susfs_run_sus_path_loop 已重写")
PY

##############################################################################
# 修复 2: susfs_extra_works 初始化竞态
##############################################################################

log "修补 susfs_extra_works 竞态..."

python3 - "$SUSFS" <<'PY'
import sys
path = sys.argv[1]
src = open(path).read()

if 'susfs_extra_works_ready' in src:
    print("[susfs-fix] 竞态修复已存在，跳过")
    sys.exit(0)

# 在 struct work_struct susfs_extra_works; 后面加标志
needle = 'struct work_struct susfs_extra_works;'
if src.count(needle) != 1:
    print(f"[susfs-fix] ERROR: susfs_extra_works 声明出现 {src.count(needle)} 次", file=sys.stderr)
    sys.exit(1)

src = src.replace(needle,
'''struct work_struct susfs_extra_works;
/* Set once susfs_extra_works has been INIT_WORK()'d. The setuid and umount
 * hooks are registered before ksu_hook_init() -> susfs_init() runs, so they
 * must not queue an uninitialised work_struct (func == NULL). */
bool susfs_extra_works_ready;''', 1)

# 在 INIT_WORK(&susfs_extra_works, ...) 之后置位
needle2 = 'INIT_WORK(&susfs_extra_works, susfs_run_extra_works);'
if src.count(needle2) != 1:
    print(f"[susfs-fix] ERROR: INIT_WORK 出现 {src.count(needle2)} 次", file=sys.stderr)
    sys.exit(1)

src = src.replace(needle2,
'''INIT_WORK(&susfs_extra_works, susfs_run_extra_works);
	smp_store_release(&susfs_extra_works_ready, true);''', 1)

open(path, 'w').write(src)
print("[susfs-fix] susfs.c 竞态标志已添加")
PY

# setuid / umount 等 hook 侧的守卫
#
# 不再写死 setuid_hook.c / kernel_umount.c 的某一种写法(Nova 的代码格式与旧版不同,
# 单行 `if (!work_pending(...)) schedule_work(...)` 之类会匹配不上),
# 而是在 KernelSU 与内核源码里找所有 schedule_work(&susfs_extra_works) 调用点,
# 统一改成 (susfs_extra_works_ready && schedule_work(...)),并补 extern 声明。
log "修补 hook 侧对 susfs_extra_works 的调度点..."
python3 - <<'PY'
import os, re, sys

CALL = re.compile(r'schedule_work\s*\(\s*&\s*susfs_extra_works\s*\)')
NEW = '(smp_load_acquire(&susfs_extra_works_ready) && schedule_work(&susfs_extra_works))'
EXT = 'extern bool susfs_extra_works_ready;'
ROOTS = ['KernelSU/kernel', 'kernel', 'fs', 'security', 'include', 'drivers']
SKIP = {os.path.normpath('fs/susfs.c')}

patched, mentioned_only = [], []
for root in ROOTS:
    for d, dirs, files in os.walk(root, followlinks=False):   # 不跟随 drivers/kernelsu 软链,避免重复
        for fn in files:
            if not fn.endswith(('.c', '.h')):
                continue
            p = os.path.normpath(os.path.join(d, fn))
            if p in SKIP:
                continue
            try:
                s = open(p, encoding='utf-8', errors='surrogateescape').read()
            except OSError:
                continue
            if 'susfs_extra_works' not in s:
                continue
            if 'susfs_extra_works_ready' in s:
                print(f"[susfs-fix] {p} 已修补,跳过")
                continue
            if CALL.search(s):
                s2, n = CALL.subn(NEW, s)
                incs = list(re.finditer(r'^[ \t]*#[ \t]*include[^\n]*\n', s2, re.M))
                if incs:
                    k = incs[-1].end()
                    s2 = s2[:k] + EXT + '\n' + s2[k:]
                else:
                    s2 = EXT + '\n' + s2
                open(p, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
                patched.append((p, n))
            else:
                mentioned_only.append(p)

for p, n in patched:
    print(f"[susfs-fix] {p}: 已给 {n} 处 schedule_work 加守卫")
if not patched:
    print("[susfs-fix] 提示: 没有找到 schedule_work(&susfs_extra_works) 调用点,"
          "hook 侧可能不直接调度它(Nova 的写法不同),无需修补")
for p in mentioned_only:
    print(f"[susfs-fix] 注意: {p} 引用了 susfs_extra_works 但不是 schedule_work 形式,请人工确认:")
    for ln, line in enumerate(open(p, encoding='utf-8', errors='replace'), 1):
        if 'susfs_extra_works' in line:
            print(f"    {p}:{ln}: {line.rstrip()}")
PY

##############################################################################
# 验证
##############################################################################

log "验证修改结果..."
grep -q 'susfs_reflag_sus_path_one' "$SUSFS" || die "susfs_reflag_sus_path_one 未写入"
grep -q 'susfs_extra_works_ready' "$SUSFS" || die "susfs_extra_works_ready 未写入"

# 列出所有对 susfs_extra_works 的调度点及其是否带守卫(只读,不会让脚本失败)
log "susfs_extra_works 在 hook 侧的使用情况:"
grep -rn "schedule_work.*susfs_extra_works\|susfs_extra_works_ready" KernelSU/kernel kernel fs security 2>/dev/null \
    | grep -v '^fs/susfs.c' | head -20 || true

log "全部修复完成"

#define _GNU_SOURCE
#include "CosetPlatform.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>

// Swift Foundation on Linux may return the inode change time as a creation
// date. Only accept the kernel's explicit, immutable birth timestamp.
int coset_directory_stamp(const char *path, uint64_t device, uint64_t inode, uint64_t *birth) {
    struct statx s = {0};
    *birth = 0;
    if (statx(AT_FDCWD, path, AT_SYMLINK_NOFOLLOW, STATX_BASIC_STATS | STATX_BTIME, &s))
        return errno == ENOSYS || errno == EOPNOTSUPP ? 0 : -1;
    if (!S_ISDIR(s.stx_mode) || s.stx_ino != inode || makedev(s.stx_dev_major, s.stx_dev_minor) != device)
        return -1;
    if ((s.stx_mask & STATX_BTIME) && s.stx_btime.tv_sec >= 0)
        *birth = (uint64_t)s.stx_btime.tv_sec * 1000000000 + s.stx_btime.tv_nsec;
    return 0;
}

// A separate existence check would race another writer to the destination.
int coset_place_new(const char *source, const char *destination) {
    return renameat2(AT_FDCWD, source, AT_FDCWD, destination, RENAME_NOREPLACE);
}

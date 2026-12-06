/* SPDX-License-Identifier: MIT */
#include "config.h"
#include "DeskEngine.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <pthread.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#ifdef __APPLE__
#include <sys/mount.h>
#endif
#include "ntfs-3g/volume.h"
#include "ntfs-3g/device.h"
#include "ntfs-3g/device_io.h"
#include "ntfs-3g/cache.h"
#include "ntfs-3g/dir.h"
#include "ntfs-3g/attrib.h"
#include "ntfs-3g/unistr.h"
#include "ntfs-3g/ntfstime.h"
#include "ntfs-3g/logfile.h"
#ifndef EUCLEAN
#define EUCLEAN EIO
#endif

struct DeskEngine {
    ntfs_volume *vol;
    int device_fd;
    struct ntfs_device_operations device_ops;
    pthread_mutex_t mutex;
    int readonly, tainted;
    le16 original_flags;
#ifdef BENCHMARK_TRACE
    DeskTraceCounters trace;
#endif
};
static pthread_mutex_t global_mutex = PTHREAD_MUTEX_INITIALIZER;
static int session_active;

#ifdef BENCHMARK_TRACE
DeskTraceCounters desk_trace_counters(DeskEngine *e) {
    pthread_mutex_lock(&e->mutex);
    DeskTraceCounters snapshot = e->trace;
    pthread_mutex_unlock(&e->mutex);
    return snapshot;
}
/* All index probes below already hold the engine mutex. Include misses. */
static uint64_t lookup_component(DeskEngine *e, ntfs_inode *dir, const ntfschar *name, int length) {
    e->trace.component_lookups++;
    return ntfs_inode_lookup_by_name(dir, name, length);
}
#else
#define lookup_component(engine, dir, name, length) ntfs_inode_lookup_by_name(dir, name, length)
#endif

static int fail(int error) {
    errno = error;
    return -1;
}
static int isdir(ntfs_inode *ni) {
    return !!(ni->mrec->flags & MFT_RECORD_IS_DIRECTORY);
}
static int inode_ok(ntfs_inode *ni) {
    if (ni->mft_no == FILE_root) return 0;
    if (ni->mft_no < FILE_first_user || (ni->flags & FILE_ATTR_SYSTEM)) return fail(EPERM);
    if (ni->flags & (FILE_ATTR_REPARSE_POINT | FILE_ATTR_ENCRYPTED)) return fail(EOPNOTSUPP);
    return 0;
}
static int mutable_inode(ntfs_inode *ni) {
    if (inode_ok(ni)) return -1;
    return (ni->flags & FILE_ATTR_READONLY) ? fail(EACCES) : 0;
}
static int close_inode(DeskEngine *e, ntfs_inode *ni, int result) {
    int saved = result < 0 ? errno : 0;
    if (ni && ntfs_inode_close(ni)) {
        e->tainted = 1;
        if (!saved) saved = errno ? errno : EIO;
    }
    return saved ? fail(saved) : result;
}
static int valid_path(const char *path) {
    if (!path || path[0] != '/' || strlen(path) > 32767) return fail(EINVAL);
    if (!strcmp(path, "/")) return 0;
    const char *part = path + 1;
    for (const char *p = part;; p++) {
        if (*p == ':' || *p == '\\') return fail(EINVAL);
        if (*p == '/' || !*p) {
            size_t n = p - part;
            if (!n || (n == 1 && part[0] == '.') ||
                (n == 2 && part[0] == '.' && part[1] == '.')) return fail(EINVAL);
            if (!*p) break;
            part = p + 1;
        }
    }
    return 0;
}
/* Walk every component; never let pathname resolution traverse a reparse point. */
static ntfs_inode *lookup_avoiding(DeskEngine *e, const char *path, uint64_t forbidden) {
    if (valid_path(path)) return NULL;
    ntfs_inode *ni = ntfs_inode_open(e->vol, FILE_root);
    if (!ni || !strcmp(path, "/")) return ni;
    char *copy = strdup(path + 1), *state = NULL;
    if (!copy) { close_inode(e, ni, -1); return NULL; }
    for (char *part = strtok_r(copy, "/", &state); part; part = strtok_r(NULL, "/", &state)) {
        if (!isdir(ni)) { errno = ENOTDIR; goto bad; }
        // Consult the directory index directly. libntfs's multibyte-name cache
        // retains misses across a subsequent low-level link under that name.
        ntfschar *name = NULL;
        int length = ntfs_mbstoucs(part, &name);
        if (length < 0) goto bad;
        uint64_t ref = lookup_component(e, ni, name, length);
        free(name);
        if (ref == UINT64_MAX) goto bad;
        if (close_inode(e, ni, 0)) { ni = NULL; goto bad; }
        ni = ntfs_inode_open(e->vol, ref);
        if (!ni || inode_ok(ni)) goto bad;
        if (ni->mft_no == forbidden) { errno = EINVAL; goto bad; }
    }
    free(copy);
    return ni;
bad: {
        int saved = errno;
        close_inode(e, ni, -1);
        free(copy);
        errno = saved;
        return NULL;
    }
}
static ntfs_inode *lookup(DeskEngine *e, const char *path) {
    return lookup_avoiding(e, path, UINT64_MAX);
}
static int split(DeskEngine *e, const char *path, ntfs_inode **parent, ntfschar **name, int *length) {
    if (valid_path(path)) return -1;
    if (!strcmp(path, "/")) return fail(EPERM);
    char *copy = strdup(path);
    if (!copy) return -1;
    char *slash = strrchr(copy, '/');
    *length = ntfs_mbstoucs(slash + 1, name);
    if (*length < 1 || *length > 255) {
        free(copy); free(*name); *name = NULL;
        return fail(*length > 255 ? ENAMETOOLONG : EILSEQ);
    }
    if (ntfs_forbidden_names(e->vol, *name, *length, TRUE)) {
        free(copy); free(*name); *name = NULL;
        return fail(EINVAL);
    }
    if (slash == copy) slash[1] = 0; else *slash = 0;
    *parent = lookup(e, copy);
    free(copy);
    if (!*parent) return -1;
    if (!isdir(*parent)) return fail(ENOTDIR);
    return mutable_inode(*parent);
}
static void fill_stat(ntfs_inode *ni, DeskStat *out) {
    memset(out, 0, sizeof(*out));
    out->inode = ni->mft_no;
    out->size = isdir(ni) ? 0 : ni->data_size;
    out->mode = (isdir(ni) ? S_IFDIR : S_IFREG) | ((ni->flags & FILE_ATTR_READONLY) ? 0444 : 0644);
    if (isdir(ni)) out->mode |= 0111;
    out->mtime = ntfs2timespec(ni->last_data_change_time).tv_sec;
    out->ctime = ntfs2timespec(ni->creation_time).tv_sec;
}
static int mounted(const char *path, const struct stat *target) {
#ifdef __APPLE__
    struct statfs *mounts = NULL;
    int n = getmntinfo(&mounts, MNT_NOWAIT);
    if (n <= 0) return fail(EIO);
    for (int i = 0; i < n; i++) {
        struct stat st;
        if (!strcmp(mounts[i].f_mntfromname, path)) return fail(EBUSY);
        if (S_ISBLK(target->st_mode) && !stat(mounts[i].f_mntfromname, &st) &&
            S_ISBLK(st.st_mode) && st.st_rdev == target->st_rdev) return fail(EBUSY);
    }
#else
    (void)target;
    unsigned long flags = 0;
    if (ntfs_check_if_mounted(path, &flags)) return -1;
    if (flags & NTFS_MF_MOUNTED) return fail(EBUSY);
#endif
    return 0;
}
static int clean_volume(ntfs_volume *v) {
    if (v->flags & VOLUME_IS_DIRTY) return fail(EUCLEAN);
    if (ntfs_volume_check_hiberfile(v, 0)) return -1;
    ntfs_inode *ni = ntfs_inode_open(v, FILE_LogFile);
    if (!ni) return -1;
    ntfs_attr *na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    RESTART_PAGE_HEADER *rp = NULL;
    int saved = 0;
    if (!na) saved = errno;
    else if (!ntfs_check_logfile(na, &rp) || !ntfs_is_logfile_clean(na, rp)) saved = EUCLEAN;
    if (rp && rp->major_ver == const_cpu_to_le16(2) && rp->minor_ver == 0) saved = EPERM;
    free(rp);
    if (na) ntfs_attr_close(na);
    if (ntfs_inode_close(ni) && !saved) saved = errno;
    return saved ? fail(saved) : 0;
}
int desk_receive_device_fd(int socket_fd) {
    char byte;
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control;
    struct iovec iov = { &byte, 1 };
    struct msghdr msg = {0};
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.bytes;
    msg.msg_controllen = sizeof(control.bytes);
    ssize_t n;
    do { n = recvmsg(socket_fd, &msg, 0); } while (n < 0 && errno == EINTR);
    if (n < 0) return -1;
    int fd = -1, count = 0;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = CMSG_NXTHDR(&msg, h)) {
        if (h->cmsg_level != SOL_SOCKET || h->cmsg_type != SCM_RIGHTS || h->cmsg_len < CMSG_LEN(0)) continue;
        size_t len = h->cmsg_len - CMSG_LEN(0);
        for (size_t off = 0; off + sizeof(int) <= len; off += sizeof(int)) {
            int next;
            memcpy(&next, CMSG_DATA(h) + off, sizeof(next));
            if (count++ == 0) fd = next; else close(next);
        }
    }
    if (n == 0 || count != 1 || (msg.msg_flags & MSG_CTRUNC)) {
        if (fd >= 0) close(fd);
        return fail(EPROTO);
    }
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        int saved = errno; close(fd); return fail(saved);
    }
    return fd;
}

/* The pinned Unix backend takes its fd from an int at d_private. Keep its
 * seek, I/O, ioctl and durability operations. Only the open/close ownership
 * changes: the app already holds the authorized descriptor and disk claim. */
static int open_claimed(struct ntfs_device *dev, int flags) {
    int fd = *(int *)dev->d_private, mode = fcntl(fd, F_GETFL);
    if (mode < 0) return -1;
    if ((mode & O_ACCMODE) != (flags & O_ACCMODE) || NDevOpen(dev)) return fail(EINVAL);
    struct flock lock = { .l_type = (flags & O_RDWR) ? F_WRLCK : F_RDLCK, .l_whence = SEEK_SET };
    if (fcntl(fd, F_SETLK, &lock) < 0) return -1;
    NDevSetBlock(dev);
    if (!(flags & O_RDWR)) NDevSetReadOnly(dev);
    NDevSetOpen(dev);
    return 0;
}
static int close_claimed(struct ntfs_device *dev) {
    int result = NDevDirty(dev) ? dev->d_ops->sync(dev) : 0;
    NDevClearOpen(dev);
    return result; /* Closing the owned fd releases the record lock. */
}
static ntfs_volume *mount_claimed(DeskEngine *e, const char *path, ntfs_mount_flags flags) {
    e->device_ops = ntfs_device_default_io_ops;
    e->device_ops.open = open_claimed;
    e->device_ops.close = close_claimed;
    struct ntfs_device *dev = ntfs_device_alloc(path, 0, &e->device_ops, &e->device_fd);
    if (!dev) return NULL;
    ntfs_volume *vol = ntfs_device_mount(dev, flags);
    if (vol) ntfs_create_lru_caches(vol);
    else {
        int saved = errno;
        ntfs_device_free(dev);
        errno = saved;
    }
    return vol;
}
static DeskEngine *open_engine(const char *path, int ro, int fd, int *error) {
    int saved = 0;
    struct stat st;
    DeskEngine *e = NULL;
    pthread_mutex_lock(&global_mutex);
    if (session_active) { saved = EBUSY; goto done; }
    if (!path || lstat(path, &st)) { saved = path ? errno : EINVAL; goto done; }
    if (!(S_ISREG(st.st_mode) || S_ISBLK(st.st_mode))) { saved = EINVAL; goto done; }
    if (fd >= 0) {
        struct stat opened;
        int mode = fcntl(fd, F_GETFL);
        if (mode < 0 || fstat(fd, &opened) || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) { saved = errno; goto done; }
        if (!S_ISBLK(st.st_mode) || !S_ISBLK(opened.st_mode) || st.st_rdev != opened.st_rdev ||
            (mode & O_ACCMODE) != (ro ? O_RDONLY : O_RDWR) || (mode & O_APPEND)) { saved = EINVAL; goto done; }
    }
    if (mounted(path, &st)) { saved = errno; goto done; }
    e = calloc(1, sizeof(*e));
    if (!e) { saved = errno; goto done; }
    e->device_fd = fd;
    ntfs_set_char_encoding("UTF-8");
    /* FORENSIC skips mount-time repair, while leaving an authorised RW handle RW. */
    ntfs_mount_flags flags = NTFS_MNT_FORENSIC | NTFS_MNT_EXCLUSIVE | (ro ? NTFS_MNT_RDONLY : 0);
    e->vol = fd < 0 ? ntfs_mount(path, flags) : mount_claimed(e, path, flags);
    if (!e->vol) { saved = errno; goto failed; }
    NVolClearCaseSensitive(e->vol);
    if (clean_volume(e->vol)) { saved = errno; goto failed; }
    if (!ro && NVolReadOnly(e->vol)) { saved = EROFS; goto failed; }
    e->original_flags = e->vol->flags;
    e->readonly = ro;
    if (!ro && (ntfs_volume_write_flags(e->vol, e->original_flags | VOLUME_IS_DIRTY) ||
                ntfs_device_sync(e->vol->dev))) { saved = errno; goto failed; }
    pthread_mutex_init(&e->mutex, NULL);
    session_active = 1;
    goto done;
failed:
    if (e->vol) ntfs_umount(e->vol, FALSE);
    free(e);
    e = NULL;
done:
    if (!e && fd >= 0) close(fd);
    pthread_mutex_unlock(&global_mutex);
    if (error) *error = saved;
    errno = saved;
    return e;
}
DeskEngine *desk_open(const char *path, int *error) { return open_engine(path, 0, -1, error); }
DeskEngine *desk_open_readonly(const char *path, int *error) { return open_engine(path, 1, -1, error); }
DeskEngine *desk_open_device(const char *path, int fd, int ro, int *error) {
    if (fd < 0) { if (error) *error = EBADF; errno = EBADF; return NULL; }
    return open_engine(path, ro, fd, error);
}
int desk_close(DeskEngine *e) {
    if (!e) return fail(EINVAL);
    pthread_mutex_lock(&e->mutex);
    int saved = 0;
    if (!e->readonly) {
        if (e->tainted) saved = EIO;
        if (e->vol->lcnbmp_ni && ntfs_inode_sync(e->vol->lcnbmp_ni)) saved = errno;
        if (e->vol->mft_ni && ntfs_inode_sync(e->vol->mft_ni)) saved = errno;
        if (e->vol->mftmirr_ni && ntfs_inode_sync(e->vol->mftmirr_ni)) saved = errno;
        if (ntfs_device_sync(e->vol->dev)) saved = errno;
        if (!saved && ntfs_volume_write_flags(e->vol, e->original_flags)) saved = errno;
        if (ntfs_device_sync(e->vol->dev)) saved = errno;
        if (saved && !(e->vol->flags & VOLUME_IS_DIRTY)) {
            /* The clean flag may already be on disk when the final sync fails.
             * Restore the dirty flag while the device is still ours. A device
             * that is gone may reject this too; always return the close error. */
            ntfs_volume_write_flags(e->vol, e->original_flags | VOLUME_IS_DIRTY);
            ntfs_device_sync(e->vol->dev);
        }
    }
    /* Upstream frees its volume even on close failure, contrary to its old comment. */
    if (ntfs_umount(e->vol, FALSE) && !saved) saved = errno;
    if (e->device_fd >= 0 && close(e->device_fd) < 0 && !saved) saved = errno;
    pthread_mutex_unlock(&e->mutex);
    pthread_mutex_destroy(&e->mutex);
    free(e);
    pthread_mutex_lock(&global_mutex);
    session_active = 0;
    pthread_mutex_unlock(&global_mutex);
    return saved ? fail(saved) : 0;
}
static int lock_engine(DeskEngine *e, int write) {
    if (!e) return fail(EINVAL);
    pthread_mutex_lock(&e->mutex);
    if (write && e->readonly) { pthread_mutex_unlock(&e->mutex); return fail(EROFS); }
    return 0;
}
static int unlock(DeskEngine *e, int result) {
    int saved = errno;
    pthread_mutex_unlock(&e->mutex);
    errno = saved;
    return result;
}
int desk_volume_details(DeskEngine *e, DeskVolumeDetails *out) {
    if (!out) return fail(EINVAL);
    if (lock_engine(e, 0)) return -1;
    ntfs_volume *vol = e->vol;
    const char *label = vol->vol_name ? vol->vol_name : "";
    if (strlen(label) >= sizeof(out->label)) return unlock(e, fail(ENAMETOOLONG));
    if (!vol->cluster_size || vol->nr_clusters < 0 ||
        vol->nr_clusters > INT64_MAX / vol->cluster_size) {
        return unlock(e, fail(EOVERFLOW));
    }
    memset(out, 0, sizeof(*out));
    strcpy(out->label, label);
    out->bytes = vol->nr_clusters * vol->cluster_size;
    out->free_bytes = -1;
    /* A failed scan must not expose an earlier cached count as current. */
    if (!ntfs_volume_get_free_space(vol) && vol->free_clusters >= 0 &&
        vol->free_clusters <= vol->nr_clusters) {
        out->free_bytes = vol->free_clusters * vol->cluster_size;
    }
    return unlock(e, 0);
}

int desk_rename_volume(DeskEngine *e, const char *label) {
    if (!label) return fail(EINVAL);
    if (lock_engine(e, 1)) return -1;
    ntfschar *name = NULL;
    int length = ntfs_mbstoucs(label, &name);
    if (length < 0) return unlock(e, -1);
    if (length > 32) {
        free(name);
        return unlock(e, fail(ENAMETOOLONG));
    }
    int result = ntfs_volume_rename(e->vol, name, length);
    free(name);
    if (!result) result = ntfs_inode_sync(e->vol->vol_ni);
    if (!result) result = ntfs_device_sync(e->vol->dev);
    if (result) e->tainted = 1;
    return unlock(e, result);
}

int desk_stat(DeskEngine *e, const char *path, DeskStat *out) {
    if (!out) return fail(EINVAL);
    if (lock_engine(e, 0)) return -1;
    ntfs_inode *ni = lookup(e, path);
    int result = -1;
    if (ni) { fill_stat(ni, out); result = close_inode(e, ni, 0); }
    return unlock(e, result);
}
struct Listing { DeskEngine *e; DeskListCallback cb; void *context; int error; };
static int entry_cb(void *ctx, const ntfschar *name, int len, int type, s64 pos, MFT_REF ref, unsigned dt) {
    (void)pos; (void)dt;
    struct Listing *l = ctx;
    if (type == FILE_NAME_DOS) return 0;
    if ((len == 1 && name[0] == const_cpu_to_le16('.')) ||
        (len == 2 && name[0] == const_cpu_to_le16('.') && name[1] == const_cpu_to_le16('.'))) return 0;
    ntfs_inode *ni = ntfs_inode_open(l->e->vol, ref);
    if (!ni) { l->error = errno; return -1; }
    if (inode_ok(ni)) {
        int reason = errno;
        if (close_inode(l->e, ni, 0)) { l->error = errno; return -1; }
        if (reason == EPERM || reason == EOPNOTSUPP) return 0;
        l->error = reason;
        return -1;
    }
    DeskStat st;
    fill_stat(ni, &st);
    if (close_inode(l->e, ni, 0)) { l->error = errno; return -1; }
    char *utf8 = NULL;
    if (ntfs_ucstombs(name, len, &utf8, 0) < 0) { l->error = errno; return -1; }
    int stop = l->cb(l->context, utf8, &st);
    free(utf8);
    if (stop) { l->error = ECANCELED; return -1; }
    return 0;
}
int desk_list(DeskEngine *e, const char *path, DeskListCallback cb, void *ctx) {
    if (!cb) return fail(EINVAL);
    if (lock_engine(e, 0)) return -1;
    ntfs_inode *ni = lookup(e, path);
    int result = -1;
    if (ni) {
        if (!isdir(ni)) errno = ENOTDIR;
        else {
            s64 pos = 0;
            struct Listing listing = { e, cb, ctx, 0 };
            result = ntfs_readdir(ni, &pos, &listing, entry_cb);
            if (listing.error) result = fail(listing.error);
        }
        result = close_inode(e, ni, result);
    }
    return unlock(e, result);
}
static int create_entry(DeskEngine *e, const char *path, mode_t kind) {
    if (lock_engine(e, 1)) return -1;
    ntfs_inode *parent = NULL, *ni = NULL;
    ntfschar *name = NULL;
    int len = 0, result = -1;
    if (!split(e, path, &parent, &name, &len)) {
        uint64_t existing = lookup_component(e, parent, name, len);
        if (existing != UINT64_MAX) errno = EEXIST;
        else if (errno == ENOENT) {
            ni = ntfs_create(parent, const_cpu_to_le32(0), name, len, kind);
            if (ni) { ntfs_inode_update_times(parent, NTFS_UPDATE_MCTIME); result = 0; }
            else e->tainted = 1;
        }
    }
    result = close_inode(e, ni, result);
    result = close_inode(e, parent, result);
    free(name);
    return unlock(e, result);
}
int desk_mkdir(DeskEngine *e, const char *path) { return create_entry(e, path, S_IFDIR); }
int desk_create(DeskEngine *e, const char *path) { return create_entry(e, path, S_IFREG); }
static int unlink_entry(DeskEngine *e, const char *path, int directory) {
    ntfs_inode *ni = lookup(e, path), *parent = NULL;
    ntfschar *name = NULL;
    int len = 0, result = -1;
    if (!ni) return -1;
    if (ni->mft_no == FILE_root) { errno = EPERM; goto done; }
    if (mutable_inode(ni)) goto done;
    if (isdir(ni) != !!directory) { errno = directory ? ENOTDIR : EISDIR; goto done; }
    if (split(e, path, &parent, &name, &len)) goto done;
    result = ntfs_delete(e->vol, path, ni, parent, name, len);
    ni = parent = NULL; /* Upstream consumes both even on error. */
    if (result && errno != ENOTEMPTY) e->tainted = 1;
done:
    result = close_inode(e, ni, result);
    result = close_inode(e, parent, result);
    free(name);
    return result;
}
int desk_unlink(DeskEngine *e, const char *path, int directory) {
    if (lock_engine(e, 1)) return -1;
    return unlock(e, unlink_entry(e, path, directory));
}
int desk_rename(DeskEngine *e, const char *from, const char *to) {
    if (lock_engine(e, 1)) return -1;
    ntfs_inode *ni = lookup(e, from), *parent = NULL;
    ntfschar *name = NULL;
    int len = 0, result = -1, directory = 0;
    if (!ni) goto done;
    if (ni->mft_no == FILE_root) { errno = EPERM; goto done; }
    if (mutable_inode(ni)) goto done;
    directory = isdir(ni);
    /* Validate source parent before creating a destination link. */
    ntfs_inode *source_parent = NULL;
    ntfschar *source_name = NULL;
    int source_length = 0;
    int source_result = split(e, from, &source_parent, &source_name, &source_length);
    source_result = close_inode(e, source_parent, source_result);
    free(source_name);
    if (source_result) goto done;
    if (valid_path(to)) goto done;
    if (directory) {
        char *copy = strdup(to);
        if (!copy) goto done;
        char *slash = strrchr(copy, '/');
        if (slash == copy) slash[1] = 0; else *slash = 0;
        ntfs_inode *check = lookup_avoiding(e, copy, ni->mft_no);
        free(copy);
        if (!check) goto done;
        if (close_inode(e, check, 0)) goto done;
    }
    if (split(e, to, &parent, &name, &len)) goto done;
    if (lookup_component(e, parent, name, len) != UINT64_MAX) { errno = EEXIST; goto done; }
    if (errno != ENOENT) goto done;
    if (ntfs_link(ni, parent, name, len)) { e->tainted = 1; goto done; }
    ntfs_inode_update_times(ni, NTFS_UPDATE_CTIME);
    ntfs_inode_update_times(parent, NTFS_UPDATE_MCTIME);
    result = close_inode(e, parent, 0); parent = NULL;
    result = close_inode(e, ni, result); ni = NULL;
    if (result) goto done;
    /* Link first preserves both names if source removal fails. This is not crash-atomic. */
    result = unlink_entry(e, from, directory);
done:
    result = close_inode(e, parent, result);
    result = close_inode(e, ni, result);
    free(name);
    return unlock(e, result);
}
static int regular_file(ntfs_inode *ni, int write) {
    if (inode_ok(ni)) return -1;
    if (isdir(ni)) return fail(EISDIR);
    if (write && mutable_inode(ni)) return -1;
    if (write && (ni->flags & FILE_ATTR_COMPRESSED)) return fail(EOPNOTSUPP);
    return 0;
}
static ssize_t io_entry(DeskEngine *e, const char *path, void *buffer, size_t count, int64_t offset, int write) {
    if (offset < 0 || count > (size_t)SSIZE_MAX || count > (size_t)(INT64_MAX - offset) ||
        (!buffer && count)) return fail(EINVAL);
    if (lock_engine(e, write)) return -1;
    ntfs_inode *ni = lookup(e, path);
    ntfs_attr *na = NULL;
    ssize_t result = -1;
    if (!ni || regular_file(ni, write)) goto done;
    na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) goto done;
    result = write ? ntfs_attr_pwrite(na, offset, count, buffer) : ntfs_attr_pread(na, offset, count, buffer);
#ifdef BENCHMARK_TRACE
    if (result > 0) {
        if (write) e->trace.logical_write_bytes += (uint64_t)result;
        else e->trace.logical_read_bytes += (uint64_t)result;
    }
#endif
    if (write) {
        if (result < 0) e->tainted = 1;
        else { ni->flags |= FILE_ATTR_ARCHIVE; ntfs_inode_update_times(ni, NTFS_UPDATE_MCTIME); }
    }
done:
    if (na) ntfs_attr_close(na);
    if (close_inode(e, ni, result < 0 ? -1 : 0)) result = -1;
    int saved = errno;
    pthread_mutex_unlock(&e->mutex);
    errno = saved;
    return result;
}
ssize_t desk_read(DeskEngine *e, const char *path, void *buffer, size_t count, int64_t offset) {
    return io_entry(e, path, buffer, count, offset, 0);
}
ssize_t desk_write(DeskEngine *e, const char *path, const void *buffer, size_t count, int64_t offset) {
    return io_entry(e, path, (void *)buffer, count, offset, 1);
}
int desk_truncate(DeskEngine *e, const char *path, int64_t size) {
    if (size < 0) return fail(EINVAL);
    if (lock_engine(e, 1)) return -1;
    ntfs_inode *ni = lookup(e, path);
    ntfs_attr *na = NULL;
    int result = -1;
    if (!ni || regular_file(ni, 1)) goto done;
    na = ntfs_attr_open(ni, AT_DATA, AT_UNNAMED, 0);
    if (!na) goto done;
    result = ntfs_attr_truncate(na, size);
    if (result) e->tainted = 1;
    else ntfs_inode_update_times(ni, NTFS_UPDATE_MCTIME);
done:
    if (na) ntfs_attr_close(na);
    result = close_inode(e, ni, result);
    return unlock(e, result);
}

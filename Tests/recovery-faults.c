// Test-only wrappers at the Swift/engine boundary. Linked only by recovery.sh.
#include "../Engine/DeskEngine.h"
#include <errno.h>
#include <string.h>

ssize_t real_desk_write(DeskEngine *, const char *, const void *, size_t, int64_t);
struct ntfs_device;
int ntfs_device_sync(struct ntfs_device *);
int real_desk_rename(DeskEngine *, const char *, const char *);
int real_desk_unlink(DeskEngine *, const char *, int);

static const char *armed;
static int sync_count;
void arm_desk_fault(const char *mode) {
    static char name[32];
    strlcpy(name, mode, sizeof(name));
    armed = name;
    sync_count = 0;
}

static int consume(const char *mode) {
    if (!armed || strcmp(armed, mode)) return 0;
    armed = NULL;
    errno = EIO;
    return 1;
}

ssize_t desk_write(DeskEngine *e, const char *path, const void *data, size_t count, int64_t offset) {
    if (consume("short-write") && count > 1) count /= 2;
    if (consume("zero-write")) return 0;
    return real_desk_write(e, path, data, count, offset);
}

int desk_rename(DeskEngine *e, const char *from, const char *to) {
    if (strstr(to, "/.ntfsdesk-previous-") && consume("backup")) return -1;
    if (strstr(from, "/.ntfsdesk-upload-") && consume("promotion")) return -1;
    return real_desk_rename(e, from, to);
}

int desk_unlink(DeskEngine *e, const char *path, int directory) {
    if (strstr(path, "/.ntfsdesk-previous-") && consume("cleanup")) return -1;
    return real_desk_unlink(e, path, directory);
}

int test_device_sync(struct ntfs_device *device) {
    sync_count++;
    if (consume("first-sync") || (sync_count == 2 && consume("last-sync"))) return -1;
    return ntfs_device_sync(device);
}

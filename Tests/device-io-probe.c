/* SPDX-License-Identifier: MIT */
/* Test executable only: observe the pinned NTFS-3G device-operation table.
 * No production code or archive is changed. Single-threaded, one private image.
 */
#include "config.h"
#include "../Engine/DeskEngine.h"
#include "ntfs-3g/device.h"
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

enum { OPEN, IMPORT, CLOSE, PHASES, BUCKETS = 8, CHUNK = 256 * 1024 };
static const char *phase_names[] = {"open", "import", "close"};
static const char *op_names[] = {"read", "pread", "write", "pwrite"};
static const uint64_t limits[] = {512, 4096, 16384, 65536, 131072, 262144, 1048576, UINT64_MAX};
typedef struct { uint64_t calls, requested, completed, shorts, errors; } Counts;
static struct {
    Counts io[4][BUCKETS];
    uint64_t sync_calls, sync_errors, close_calls, close_errors;
    double seconds;
} totals[PHASES];
static int phase;
static struct ntfs_device_operations original;
static struct stat expected;

static double now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) exit(1);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void record(int op, s64 count, s64 result) {
    unsigned bucket = 0;
    uint64_t request = count > 0 ? (uint64_t)count : 0;
    while (bucket + 1 < BUCKETS && request > limits[bucket]) bucket++;
    Counts *c = &totals[phase].io[op][bucket];
    c->calls++;
    c->requested += request;
    if (result < 0) c->errors++;
    else {
        c->completed += (uint64_t)result;
        if (result < count) c->shorts++;
    }
}

/* Reject symlinks/devices before the original open; validate its actual fd too.
 * The orchestrator owns a fresh 0700 directory, so no path is user-selectable.
 */
static int observed_open(struct ntfs_device *dev, int flags) {
    struct stat before, after;
    if (strcmp(dev->d_name, "volume.img") || lstat(dev->d_name, &before) ||
        !S_ISREG(before.st_mode) || before.st_nlink != 1 ||
        before.st_dev != expected.st_dev || before.st_ino != expected.st_ino) {
        errno = EPERM;
        return -1;
    }
    int result = original.open(dev, flags), saved = errno;
    if (!result && (fstat(*(int *)dev->d_private, &after) ||
        !S_ISREG(after.st_mode) || after.st_dev != expected.st_dev ||
        after.st_ino != expected.st_ino)) {
        original.close(dev);
        errno = EPERM;
        return -1;
    }
    errno = saved;
    return result;
}

#define OBSERVE_IO(name, op, qualifier) \
static s64 observed_##name(struct ntfs_device *dev, qualifier void *buf, s64 count) { \
    s64 result = original.name(dev, buf, count); int saved = errno; \
    record(op, count, result); errno = saved; return result; \
}
#define OBSERVE_POSITIONED(name, op, qualifier) \
static s64 observed_##name(struct ntfs_device *dev, qualifier void *buf, s64 count, s64 offset) { \
    s64 result = original.name(dev, buf, count, offset); int saved = errno; \
    record(op, count, result); errno = saved; return result; \
}
OBSERVE_IO(read, 0, )
OBSERVE_POSITIONED(pread, 1, )
OBSERVE_IO(write, 2, const)
OBSERVE_POSITIONED(pwrite, 3, const)

static int observed_sync(struct ntfs_device *dev) {
    int result = original.sync(dev), saved = errno;
    totals[phase].sync_calls++;
    if (result) totals[phase].sync_errors++;
    errno = saved;
    return result;
}
static int observed_close(struct ntfs_device *dev) {
    int result = original.close(dev), saved = errno;
    totals[phase].close_calls++;
    if (result) totals[phase].close_errors++;
    errno = saved;
    return result;
}

static void report(uint64_t payload, uint64_t calls) {
    printf("{\"schema\":1,\"payload_bytes\":%" PRIu64 ",\"desk_write_calls\":%" PRIu64
           ",\"input_chunk_bytes\":%d,\"phases\":{", payload, calls, CHUNK);
    for (int p = 0; p < PHASES; p++) {
        uint64_t short_results = 0, io_errors = 0;
        for (int op = 0; op < 4; op++)
            for (int b = 0; b < BUCKETS; b++) {
                short_results += totals[p].io[op][b].shorts;
                io_errors += totals[p].io[op][b].errors;
            }
        printf("%s\"%s\":{\"seconds\":%.9f,\"sync_calls\":%" PRIu64
               ",\"sync_errors\":%" PRIu64 ",\"close_calls\":%" PRIu64
               ",\"close_errors\":%" PRIu64 ",\"short_results\":%" PRIu64
               ",\"io_errors\":%" PRIu64 ",\"io\":{", p ? "," : "",
               phase_names[p], totals[p].seconds, totals[p].sync_calls,
               totals[p].sync_errors, totals[p].close_calls, totals[p].close_errors,
               short_results, io_errors);
        for (int op = 0; op < 4; op++) {
            printf("%s\"%s\":[", op ? "," : "", op_names[op]);
            for (int b = 0; b < BUCKETS; b++) {
                Counts *c = &totals[p].io[op][b];
                printf("%s{\"max_request_bytes\":%" PRIu64 ",\"calls\":%" PRIu64
                       ",\"requested_bytes\":%" PRIu64 ",\"completed_bytes\":%" PRIu64
                       ",\"shorts\":%" PRIu64 ",\"errors\":%" PRIu64 "}",
                       b ? "," : "", limits[b], c->calls, c->requested,
                       c->completed, c->shorts, c->errors);
            }
            printf("]");
        }
        printf("}}");
    }
    puts("}}");
}

int main(int argc, char **argv) {
    char *end = NULL;
    int attached = argc == 5 && !strcmp(argv[2], "--attached-block");
    unsigned long mib = (argc == 2 || attached) ? strtoul(argv[1], &end, 10) : 0;
    struct stat directory;
    if (!mib || mib > 4096 || !end || *end || stat(".", &directory) ||
        directory.st_uid != getuid() || (directory.st_mode & 0777) != 0700 ||
        lstat("volume.img", &expected) || !S_ISREG(expected.st_mode) ||
        expected.st_nlink != 1 || expected.st_uid != getuid()) {
        fputs("Use benchmark-device-io.py to create a private regular image.\n", stderr);
        return 2;
    }
    int fd = -1;
    if (attached) {
        /* Private orchestrator protocol, not a target-selection interface.
         * Python has verified the generated image's hdiutil/diskutil identity.
         * Recheck the inherited descriptor against its exact block node here;
         * desk_open_device independently checks mode, mounts and ownership.
         */
        char *fd_end = NULL;
        long value = strtol(argv[4], &fd_end, 10);
        struct stat node, opened;
        const char *digits = argv[3] + (strlen(argv[3]) >= 9 ? 9 : 0);
        int node_name = !strncmp(argv[3], "/dev/disk", 9) && *digits;
        for (const char *p = digits; *p; p++)
            if (*p < '0' || *p > '9') node_name = 0;
        if (!node_name || !fd_end || *fd_end || value < 3 || value > INT_MAX ||
            lstat(argv[3], &node) || !S_ISBLK(node.st_mode) ||
            fstat((int)value, &opened) || !S_ISBLK(opened.st_mode) ||
            node.st_rdev != opened.st_rdev || getuid() == 0 || geteuid() != getuid()) {
            fputs("Invalid inherited private attachment descriptor.\n", stderr);
            return 2;
        }
        fd = (int)value;
    }
    original = ntfs_device_default_io_ops;
    ntfs_device_default_io_ops.open = observed_open;
    ntfs_device_default_io_ops.read = observed_read;
    ntfs_device_default_io_ops.pread = observed_pread;
    ntfs_device_default_io_ops.write = observed_write;
    ntfs_device_default_io_ops.pwrite = observed_pwrite;
    ntfs_device_default_io_ops.sync = observed_sync;
    ntfs_device_default_io_ops.close = observed_close;
    int error = 0;
    double started = now();
    DeskEngine *engine = attached ? desk_open_device(argv[3], fd, 0, &error)
                                  : desk_open("volume.img", &error);
    totals[OPEN].seconds = now() - started;
    if (!engine) {
        fprintf(stderr, "Engine open failed (errno %d).\n", error);
        report((uint64_t)mib * 1024 * 1024, 0);
        return 1;
    }
    unsigned char buffer[CHUNK];
    for (size_t i = 0; i < sizeof(buffer); i++) buffer[i] = i % 251;
    uint64_t size = (uint64_t)mib * 1024 * 1024, calls = 0;
    phase = IMPORT;
    started = now();
    int failed = desk_create(engine, "/payload.bin");
    for (uint64_t offset = 0; !failed && offset < size; offset += CHUNK) {
        size_t done = 0;
        while (done < CHUNK) {
            size_t remaining = CHUNK - done;
            calls++;
            ssize_t count = desk_write(engine, "/payload.bin", buffer + done, remaining, offset + done);
            if (count <= 0 || (size_t)count > remaining) {
                fprintf(stderr, "Payload write failed (errno %d).\n", count < 0 ? errno : EIO);
                failed = 1;
                break;
            }
            done += (size_t)count;
        }
    }
    totals[IMPORT].seconds = now() - started;
    phase = CLOSE;
    started = now();
    if (desk_close(engine)) {
        fprintf(stderr, "Engine close failed (errno %d).\n", errno);
        failed = 1;
    }
    totals[CLOSE].seconds = now() - started;
    ntfs_device_default_io_ops = original;
    report(size, calls);
    return failed ? 1 : 0;
}

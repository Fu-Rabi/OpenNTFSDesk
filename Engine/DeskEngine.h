#ifndef DESK_ENGINE_H
#define DESK_ENGINE_H
#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct DeskEngine DeskEngine;
typedef struct DeskStat { int64_t size, mtime, ctime; uint64_t inode; uint32_t mode; } DeskStat;
typedef struct DeskVolumeDetails {
    int64_t bytes;
    int64_t free_bytes; /* -1 when the allocation bitmap scan fails. */
    char label[513]; /* UTF-8, NUL terminated; never silently truncated. */
} DeskVolumeDetails;
typedef int (*DeskListCallback)(void *context, const char *name, const DeskStat *entry);
/* Absolute UTF-8 volume paths; no ., .., streams (:), reparse traversal or metadata access.
 * All calls serialised internally. No callback may re-enter this session.
 * On failure return -1 (NULL for open), with errno. error receives open errno.
 * Callbacks return 0 to continue, nonzero to cancel (ECANCELED).
 * close always destroys the session, including when flush/close fails. */
DeskEngine *desk_open(const char *image_or_device, int *error);
DeskEngine *desk_open_readonly(const char *image_or_device, int *error);
/* Takes ownership of fd, including on failure. The path must name the same
 * unmounted block device as fd, opened with exactly the requested mode. */
DeskEngine *desk_open_device(const char *device, int fd, int readonly, int *error);
/* Receive a single close-on-exec descriptor from macOS authopen. */
int desk_receive_device_fd(int socket_fd);
int desk_close(DeskEngine *engine);
#ifdef BENCHMARK_TRACE
typedef struct DeskTraceCounters {
    uint64_t component_lookups, logical_read_bytes, logical_write_bytes;
} DeskTraceCounters;
DeskTraceCounters desk_trace_counters(DeskEngine *engine);
#endif
int desk_volume_details(DeskEngine *engine, DeskVolumeDetails *result);
/* UTF-8 label, at most 32 UTF-16 code units. Requires a read-write session. */
int desk_rename_volume(DeskEngine *engine, const char *label);
int desk_stat(DeskEngine *engine, const char *path, DeskStat *result);
int desk_list(DeskEngine *engine, const char *path, DeskListCallback callback, void *context);
int desk_mkdir(DeskEngine *engine, const char *path);
int desk_create(DeskEngine *engine, const char *path);
/* Rename refuses existing destination, including case-only collisions. Not crash-atomic. */
int desk_rename(DeskEngine *engine, const char *source, const char *destination);
int desk_unlink(DeskEngine *engine, const char *path, int directory);
ssize_t desk_read(DeskEngine *engine, const char *path, void *buffer, size_t count, int64_t offset);
ssize_t desk_write(DeskEngine *engine, const char *path, const void *buffer, size_t count, int64_t offset);
int desk_truncate(DeskEngine *engine, const char *path, int64_t size);
#ifdef __cplusplus
}
#endif
#endif

/* The owner lock the disk engines share. One Loam process holds this
 * advisory lock for the entire open lifetime of a store directory; each
 * engine serializes its own write transactions. Keep the lock file after
 * close: unlinking it races with a new owner and permits locks on different
 * inodes at the same path. Uses BSD flock(), available on macOS and Linux. */
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <stdint.h>
#include <unistd.h>

int loam_owner_lock_canonical_path(const char *path, char *result, size_t capacity) {
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return errno;
    size_t length = strlen(resolved);
    if (length >= capacity) return ENAMETOOLONG;
    memcpy(result, resolved, length + 1);
    return 0;
}

/* The bytes an unprivileged writer can still add to the filesystem that
 * holds the directory. */
int loam_owner_lock_room(int directory, uint64_t *bytes) {
    struct statvfs stat;
    if (fstatvfs(directory, &stat) < 0) return -1;
    /* A filesystem that reports no blocks at all does not say what it has. */
    if (stat.f_blocks == 0) {
        *bytes = UINT64_MAX;
        return 0;
    }
    /* Room past what a count can hold is all the room a store can ask for. */
    if (__builtin_mul_overflow((uint64_t)stat.f_bavail, (uint64_t)stat.f_frsize, bytes)) *bytes = UINT64_MAX;
    return 0;
}

/* Return 1 for an absent file, 0 for a measurement, -1 on failure. */
int loam_owner_lock_file_bytes(int directory, const char *name, uint64_t *bytes) {
    struct stat stat;
    if (fstatat(directory, name, &stat, AT_SYMLINK_NOFOLLOW) < 0) return errno == ENOENT ? 1 : -1;
    if (!S_ISREG(stat.st_mode) || stat.st_size < 0) return -1;
    *bytes = (uint64_t)stat.st_size;
    return 0;
}

int loam_owner_lock_directory(const char *path) {
    return open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

int loam_owner_lock_acquire(int directory) {
    int fd = openat(directory, "loam-owner.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (flock(fd, LOCK_EX | LOCK_NB) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int loam_owner_lock_release(int fd) {
    /* close alone leaves a flock held by a child between fork and exec. */
    while (flock(fd, LOCK_UN) < 0) {
        if (errno != EINTR) return errno;
    }
    return 0;
}

void loam_owner_lock_close_fd(int fd) {
    close(fd);
}

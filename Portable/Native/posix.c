#ifndef _WIN32
#define _GNU_SOURCE
#include "CDiskLens.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <poll.h>

int dl_stop_requested(void) {
    struct pollfd input = { .fd = STDIN_FILENO, .events = POLLIN };
    return poll(&input, 1, 0) > 0 && (input.revents & POLLIN);
}

struct DLDirectory { DIR *stream; };

void dl_free(char *path) { free(path); }

char *dl_absolute(const char *path) {
    if (!path || !*path) return NULL;
    char *full = NULL;
    if (*path == '/') {
        full = strdup(path);
    } else {
        char *cwd = getcwd(NULL, 0);
        if (!cwd) return NULL;
        size_t n = strlen(cwd);
        full = malloc(n + strlen(path) + 2);
        if (full) {
            memcpy(full, cwd, n);
            if (n > 1) full[n++] = '/';
            strcpy(full + n, path);
        }
        free(cwd);
    }
    if (!full) return NULL;
    size_t len = strlen(full);
    while (len > 1 && full[len - 1] == '/') full[--len] = 0;
    // Reject a selected symlink before resolving '.' and '..' in its parent.
    struct stat st;
    char *result = lstat(full, &st) == 0 && S_ISDIR(st.st_mode) ? realpath(full, NULL) : NULL;
    free(full);
    return result;
}

static int metadata(int fd, const char *name, DLInfo *out) {
    memset(out, 0, sizeof(*out));
#if defined(__linux__) && defined(STATX_MNT_ID)
    struct statx sx;
    int flags = AT_NO_AUTOMOUNT | AT_SYMLINK_NOFOLLOW | (name ? 0 : AT_EMPTY_PATH);
    if (statx(fd, name ? name : "", flags, STATX_BASIC_STATS | STATX_MNT_ID | STATX_BTIME, &sx) == 0) {
        if (sx.stx_mask & STATX_BTIME)
            out->created = (uint64_t)sx.stx_btime.tv_sec * 1000000000ULL + sx.stx_btime.tv_nsec;
        out->device = ((uint64_t)sx.stx_dev_major << 32) | sx.stx_dev_minor;
        out->file_low = sx.stx_ino;
        out->mount_id = sx.stx_mnt_id;
        out->links = sx.stx_nlink;
        out->directory = S_ISDIR(sx.stx_mode);
        out->symlink = S_ISLNK(sx.stx_mode);
        out->special = !out->directory && !out->symlink && !S_ISREG(sx.stx_mode);
        out->change = (uint64_t)sx.stx_ctime.tv_sec * 1000000000ULL + sx.stx_ctime.tv_nsec;
        out->size = out->directory ? 0 : (int64_t)sx.stx_size;
        out->allocated = (int64_t)sx.stx_blocks * 512;
        out->modified = sx.stx_mtime.tv_sec;
        return 1;
    }
    if (errno != ENOSYS && errno != EINVAL) return 0;
#endif
    struct stat st;
    if ((name ? fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) : fstat(fd, &st)) != 0) return 0;
    out->device = st.st_dev;
    out->file_low = st.st_ino;
    out->links = st.st_nlink;
    out->directory = S_ISDIR(st.st_mode);
    out->symlink = S_ISLNK(st.st_mode);
    out->special = !out->directory && !out->symlink && !S_ISREG(st.st_mode);
#ifdef __APPLE__
    out->change = (uint64_t)st.st_ctimespec.tv_sec * 1000000000ULL + st.st_ctimespec.tv_nsec;
#else
    out->change = (uint64_t)st.st_ctim.tv_sec * 1000000000ULL + st.st_ctim.tv_nsec;
#endif
    out->size = out->directory ? 0 : st.st_size;
    out->allocated = (int64_t)st.st_blocks * 512;
    out->modified = st.st_mtime;
#ifdef __APPLE__
    out->created = (uint64_t)st.st_birthtimespec.tv_sec * 1000000000ULL + st.st_birthtimespec.tv_nsec;
    out->hidden = !!(st.st_flags & UF_HIDDEN);
    out->skipped = !!(st.st_flags & SF_DATALESS);
#endif
    return 1;
}

int dl_inspect(const char *path, DLInfo *info) {
    return metadata(AT_FDCWD, path, info);
}

DLDirectory *dl_scan_open(const char *path, DLInfo *info, int read_cloud) {
    (void)read_cloud;
    return dl_open(path, info);
}

DLDirectory *dl_open(const char *path, DLInfo *info) {
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd == -1) return NULL;
    if (!metadata(fd, NULL, info) || info->skipped) { close(fd); return NULL; }
    DLDirectory *dir = malloc(sizeof(*dir));
    if (!dir || !(dir->stream = fdopendir(fd))) { free(dir); close(fd); return NULL; }
    return dir;
}

int dl_next(DLDirectory *dir, DLInfo *info, const char **name) {
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir->stream);
        if (!entry) return errno ? -1 : 0;
        *name = entry->d_name;
        if (!strcmp(*name, ".") || !strcmp(*name, "..")) continue;
        if (!metadata(dirfd(dir->stream), *name, info)) return 2;
        if (**name == '.') info->hidden = 1;
        return 1;
    }
}

void dl_close(DLDirectory *dir) {
    closedir(dir->stream);
    free(dir);
}
#endif

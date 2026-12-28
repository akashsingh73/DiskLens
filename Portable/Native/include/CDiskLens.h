#ifndef C_DISKLENS_H
#define C_DISKLENS_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct DLDirectory DLDirectory;
typedef struct {
    uint64_t device, file_low, file_high, mount_id;
    uint64_t created;
    int64_t size, allocated, modified;
    uint32_t links;
    uint8_t directory, hidden, skipped, symlink;
} DLInfo;

// All paths are UTF-8. Absolute paths use '/' internally, including on Windows.
char *dl_absolute(const char *path);
void dl_free(char *path);
int dl_inspect(const char *path, DLInfo *info);
DLDirectory *dl_open(const char *path, DLInfo *info);
// 1 entry, 0 end, 2 metadata unavailable (continue), -1 enumeration failed.
// The name remains valid until the next call or dl_close.
int dl_next(DLDirectory *dir, DLInfo *info, const char **name);
void dl_close(DLDirectory *dir);
#ifdef __cplusplus
}
#endif
#endif

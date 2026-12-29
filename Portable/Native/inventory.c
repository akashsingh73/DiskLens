#include "CDiskLens.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#include <wchar.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif

// Never open an existing file. The desktop owns the private temporary directory
// and only consumes the stream after a completed scan with an intact trailer.
struct DLInventory {
    FILE *stream;
    size_t root_length;
    int failed;
};

DLInventory *dl_inventory_open(const char *root) {
#ifdef _WIN32
    const wchar_t *path = _wgetenv(L"DISKLENS_SCAN_STAGE");
    if (!path || !*path) return NULL;
    int fd = _wopen(path, _O_WRONLY | _O_CREAT | _O_EXCL | _O_NOINHERIT | _O_BINARY,
                    _S_IREAD | _S_IWRITE);
    if (fd < 0) return NULL;
    FILE *stream = _fdopen(fd, "wb");
    if (!stream) _close(fd);
#else
    const char *path = getenv("DISKLENS_SCAN_STAGE");
    if (!path || !*path) return NULL;
    int fd = open(path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) return NULL;
    FILE *stream = fdopen(fd, "wb");
    if (!stream) close(fd);
#endif
    if (!stream) return NULL;
    DLInventory *out = calloc(1, sizeof(*out));
    if (!out) { fclose(stream); return NULL; }
    out->stream = stream;
    out->root_length = strlen(root);
    setvbuf(stream, NULL, _IOFBF, 128 * 1024);
    return out;
}

void dl_inventory_write(DLInventory *out, const char *directory, const char *name, const DLInfo *entry) {
    if (!out || out->failed || entry->special) return;
    if (strlen(directory) < out->root_length) { out->failed = 1; return; }
    const char *relative = directory + out->root_length;
    if (*relative == '/') ++relative;
    size_t n = strlen(relative), m = strlen(name);
    uint32_t length = (uint32_t)(n + (n > 0) + m);
    FILE *file = out->stream;
    if (fwrite(&length, sizeof(length), 1, file) != 1 ||
        fwrite(entry, sizeof(*entry), 1, file) != 1 ||
        (n && (fwrite(relative, 1, n, file) != n || fputc('/', file) == EOF)) ||
        fwrite(name, 1, m, file) != m) out->failed = 1;
}

void dl_inventory_close(DLInventory *out) {
    if (!out) return;
    uint32_t end = UINT32_MAX;
    if (!out->failed && !ferror(out->stream)) fwrite(&end, sizeof(end), 1, out->stream);
    fclose(out->stream);
    free(out);
}

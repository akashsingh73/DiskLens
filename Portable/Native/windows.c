#ifdef _WIN32
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "CDiskLens.h"
#include <windows.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

struct DLDirectory {
    HANDLE search;
    WIN32_FIND_DATAW entry;
    int first, scanning;
    wchar_t *path;
    size_t prefix;
    char name[4 * MAX_PATH];
};

int dl_stop_requested(void) {
    DWORD bytes = 0;
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    return input && PeekNamedPipe(input, NULL, 0, NULL, &bytes, NULL) && bytes > 0;
}

static wchar_t *wide(const char *input) {
    int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input, -1, NULL, 0);
    if (!count) return NULL;
    wchar_t *result = malloc(count * sizeof(wchar_t));
    if (!result) return NULL;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input, -1, result, count)) {
        free(result);
        return NULL;
    }
    for (wchar_t *p = result; *p; p++) if (*p == L'/') *p = L'\\';
    return result;
}

void dl_free(char *path) { free(path); }

char *dl_absolute(const char *path) {
    if (!path || !*path) return NULL;
    wchar_t *input = wide(path);
    if (!input) return NULL;
    DWORD capacity = GetFullPathNameW(input, 0, NULL, NULL);
    wchar_t *full = capacity ? malloc((size_t)capacity * sizeof(wchar_t)) : NULL;
    DWORD n = full ? GetFullPathNameW(input, capacity, full, NULL) : 0;
    free(input);
    if (!n || n >= capacity || !wcsncmp(full, L"\\\\.\\", 4)) { free(full); return NULL; }
    while (n > 3 && full[n - 1] == L'\\' && full[n - 2] != L':') full[--n] = 0;
    for (DWORD i = 0; i < n; i++) if (full[i] == L'\\') full[i] = L'/';
    int bytes = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, full, -1, NULL, 0, NULL, NULL);
    char *result = bytes ? malloc(bytes) : NULL;
    if (result && !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, full, -1, result, bytes, NULL, NULL)) {
        free(result);
        result = NULL;
    }
    free(full);
    return result;
}

// Windows can disguise Cloud Files as ordinary files, hiding their reparse
// tags even on a no-follow handle. Expose them only during a reader call,
// including the checks that reject reparse points before file operations.
typedef CHAR (NTAPI *SetPlaceholderMode)(CHAR);
static SetPlaceholderMode setPlaceholderMode;

static BOOL CALLBACK resolvePlaceholderMode(PINIT_ONCE once, PVOID param, PVOID *context) {
    (void)once;
    (void)param;
    (void)context;
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    if (ntdll) {
        FARPROC proc = GetProcAddress(ntdll, "RtlSetThreadPlaceholderCompatibilityMode");
        memcpy(&setPlaceholderMode, &proc, sizeof(proc));
    }
    return TRUE;
}

static int exposePlaceholders(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    InitOnceExecuteOnce(&once, resolvePlaceholderMode, NULL, NULL);
    // PHCM_EXPOSE_PLACEHOLDERS, available since Windows 10 version 1709.
    return setPlaceholderMode ? setPlaceholderMode(2) : -1;
}

static void restoreMode(int previous) {
    if (previous >= 0) {
        DWORD error = GetLastError();
        setPlaceholderMode((CHAR)previous);
        SetLastError(error);
    }
}

static int needsRecall(DWORD attrs) {
    const DWORD recallOnOpen = 0x00040000, recallOnData = 0x00400000;
    return !!(attrs & (FILE_ATTRIBUTE_OFFLINE | recallOnOpen | recallOnData));
}

static int skip(DWORD attrs) {
    return (attrs & FILE_ATTRIBUTE_REPARSE_POINT) || needsRecall(attrs);
}

static int metadata(const wchar_t *path, DWORD attrs, DLInfo *info, int scanning) {
    memset(info, 0, sizeof(*info));
    if (attrs == INVALID_FILE_ATTRIBUTES) return 0;
    info->directory = !!(attrs & FILE_ATTRIBUTE_DIRECTORY);
    info->hidden = !!(attrs & FILE_ATTRIBUTE_HIDDEN);
    if (skip(attrs) && (!scanning || !(attrs & FILE_ATTRIBUTE_REPARSE_POINT))) { info->skipped = 1; return 1; }

    HANDLE handle = CreateFileW(path, FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_OPEN_NO_RECALL, NULL);
    if (handle == INVALID_HANDLE_VALUE) return 0;
    FILE_STANDARD_INFO standard;
    BY_HANDLE_FILE_INFORMATION file;
    FILE_ID_INFO id;
    int ok = GetFileInformationByHandle(handle, &file) &&
             GetFileInformationByHandleEx(handle, FileStandardInfo, &standard, sizeof(standard));
    if (ok) {
        info->skipped = skip(file.dwFileAttributes);
        if (scanning && (file.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
            // Validate the tag on the handle opened without following it.
            // IO_REPARSE_TAG_CLOUD and CLOUD_1 ... CLOUD_F differ only in bits 12-15.
            FILE_ATTRIBUTE_TAG_INFO tag;
            if (GetFileInformationByHandleEx(handle, FileAttributeTagInfo, &tag, sizeof(tag)) &&
                (tag.ReparseTag & ~0x0000F000u) == 0x9000001Au) {
                // Sync roots and fully populated folders carry Cloud Files
                // tags too. Only defer listings that could recall content.
                info->cloud = needsRecall(attrs | tag.FileAttributes);
                info->skipped = 0;
            }
        }
        info->directory = standard.Directory;
        info->size = standard.Directory ? 0 : standard.EndOfFile.QuadPart;
        info->allocated = standard.AllocationSize.QuadPart;
        info->links = standard.NumberOfLinks;
        info->created = ((uint64_t)file.ftCreationTime.dwHighDateTime << 32) | file.ftCreationTime.dwLowDateTime;
        uint64_t ticks = ((uint64_t)file.ftLastWriteTime.dwHighDateTime << 32) | file.ftLastWriteTime.dwLowDateTime;
        info->modified = (int64_t)(ticks / 10000000) - 11644473600LL;
        info->change = ticks;
        info->device = file.dwVolumeSerialNumber;
        // ReFS has 128-bit IDs. Keep both halves and use the same volume
        // serial even on file systems with only legacy 64-bit file indexes.
        if (GetFileInformationByHandleEx(handle, FileIdInfo, &id, sizeof(id))) {
            memcpy(&info->file_low, id.FileId.Identifier, 8);
            memcpy(&info->file_high, id.FileId.Identifier + 8, 8);
        } else {
            info->file_low = ((uint64_t)file.nFileIndexHigh << 32) | file.nFileIndexLow;
        }
    }
    CloseHandle(handle);
    return ok;
}

int dl_inspect(const char *path, DLInfo *info) {
    wchar_t *input = wide(path);
    if (!input) return 0;
    int previous = exposePlaceholders();
    int ok = metadata(input, GetFileAttributesW(input), info, 0);
    restoreMode(previous);
    free(input);
    return ok;
}

static DLDirectory *open_dir_impl(const char *path, DLInfo *info, int scanning, int read_cloud) {
    wchar_t *input = wide(path);
    if (!input) return NULL;
    DLDirectory *dir = calloc(1, sizeof(*dir));
    if (!dir) { free(input); return NULL; }
    dir->search = INVALID_HANDLE_VALUE;
    dir->scanning = scanning;
    dir->path = malloc((wcslen(input) + MAX_PATH + 12) * sizeof(wchar_t));
    if (!dir->path) { free(input); free(dir); return NULL; }

    if (!wcsncmp(input, L"\\\\?\\", 4)) wcscpy(dir->path, input);
    else if (!wcsncmp(input, L"\\\\", 2)) {
        wcscpy(dir->path, L"\\\\?\\UNC\\");
        wcscat(dir->path, input + 2);
    } else {
        wcscpy(dir->path, L"\\\\?\\");
        wcscat(dir->path, input);
    }
    free(input);
    if (!metadata(dir->path, GetFileAttributesW(dir->path), info, scanning) || !info->directory || info->skipped) {
        dl_close(dir);
        return NULL;
    }
    if (info->cloud && !read_cloud) return dir;
    dir->prefix = wcslen(dir->path);
    if (dir->path[dir->prefix - 1] != L'\\') dir->path[dir->prefix++] = L'\\';
    wcscpy(dir->path + dir->prefix, L"*");
    dir->search = FindFirstFileW(dir->path, &dir->entry);
    if (dir->search == INVALID_HANDLE_VALUE && GetLastError() != ERROR_FILE_NOT_FOUND) {
        dl_close(dir);
        return NULL;
    }
    dir->first = 1;
    return dir;
}

static DLDirectory *open_dir(const char *path, DLInfo *info, int scanning, int read_cloud) {
    int previous = exposePlaceholders();
    DLDirectory *dir = open_dir_impl(path, info, scanning, read_cloud);
    restoreMode(previous);
    return dir;
}

DLDirectory *dl_open(const char *path, DLInfo *info) {
    return open_dir(path, info, 0, 0);
}

DLDirectory *dl_scan_open(const char *path, DLInfo *info, int read_cloud) {
    return open_dir(path, info, 1, read_cloud);
}

static int next_entry(DLDirectory *dir, DLInfo *info, const char **name) {
    if (dir->search == INVALID_HANDLE_VALUE) return 0;
    for (;;) {
        if (!dir->first && !FindNextFileW(dir->search, &dir->entry))
            return GetLastError() == ERROR_NO_MORE_FILES ? 0 : -1;
        dir->first = 0;
        const wchar_t *file = dir->entry.cFileName;
        if (!wcscmp(file, L".") || !wcscmp(file, L"..")) continue;
        if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, file, -1, dir->name,
                                 sizeof(dir->name), NULL, NULL)) return 2;
        *name = dir->name;
        wcscpy(dir->path + dir->prefix, file);
        return metadata(dir->path, dir->entry.dwFileAttributes, info, dir->scanning) ? 1 : 2;
    }
}

int dl_next(DLDirectory *dir, DLInfo *info, const char **name) {
    int previous = exposePlaceholders();
    int result = next_entry(dir, info, name);
    restoreMode(previous);
    return result;
}

void dl_close(DLDirectory *dir) {
    if (dir->search != INVALID_HANDLE_VALUE) FindClose(dir->search);
    free(dir->path);
    free(dir);
}
#endif

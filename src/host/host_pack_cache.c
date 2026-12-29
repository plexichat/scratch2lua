#include "host_pack_cache.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include "host_posix.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_zip.h"

static int path_is_file(const char *path)
{
#if defined(_WIN32)
    DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
#else
    return host_path_is_file(path);
#endif
}

static void join_path(char *out, size_t cap, const char *a, const char *b)
{
#if defined(_WIN32)
    snprintf(out, cap, "%s\\%s", a, b);
#else
    host_path_join(out, cap, a, b);
#endif
}

int host_pack_dir_is_complete(const char *dir)
{
    char marker[1200];
    char project[1200];
    join_path(marker, sizeof(marker), dir, ".complete");
    join_path(project, sizeof(project), dir, "project.lua");
    return path_is_file(marker) && path_is_file(project);
}

int host_pack_write_complete_marker(const char *dir)
{
    char marker[1200];
    join_path(marker, sizeof(marker), dir, ".complete");
    FILE *file = fopen(marker, "wb");
    if (file == NULL) {
        return -1;
    }
    fputs("ok\n", file);
    fclose(file);
    return 0;
}

void host_pack_remove_tree(const char *dir)
{
#if defined(_WIN32)
    char pattern[1200];
    snprintf(pattern, sizeof(pattern), "%s\\*", dir);
    WIN32_FIND_DATAA entry;
    HANDLE find = FindFirstFileA(pattern, &entry);
    if (find != INVALID_HANDLE_VALUE) {
        do {
            if (strcmp(entry.cFileName, ".") == 0 || strcmp(entry.cFileName, "..") == 0) {
                continue;
            }
            char path[1200];
            snprintf(path, sizeof(path), "%s\\%s", dir, entry.cFileName);
            if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                host_pack_remove_tree(path);
            } else {
                DeleteFileA(path);
            }
        } while (FindNextFileA(find, &entry));
        FindClose(find);
    }
    RemoveDirectoryA(dir);
#else
    host_dir *handle = host_dir_open(dir);
    if (handle != NULL) {
        char name[1024];
        int is_dir = 0;
        while (host_dir_next(handle, name, sizeof(name), &is_dir, NULL, NULL) == 1) {
            char path[1200];
            host_path_join(path, sizeof(path), dir, name);
            if (is_dir) {
                host_pack_remove_tree(path);
            } else {
                host_unlink(path);
            }
        }
        host_dir_close(handle);
    }
    host_rmdir(dir);
#endif
}

/* Drop cached payload trees left behind by earlier builds and runs. Every
 * cache folder is named s2lhost-<hash> and a build of a different project (or
 * the same project after an edit) gets a new hash, so without this the temp
 * directory accumulates one full project tree per build. Only untouched
 * folders older than a week go, which no live launch can still be using. */
void host_pack_prune_stale_caches(const char *temp, const char *keep)
{
    enum { STALE_DAYS = 7 };
#if defined(_WIN32)
    char pattern[300];
    snprintf(pattern, sizeof(pattern), "%ss2lhost-*", temp);
    WIN32_FIND_DATAA entry;
    HANDLE find = FindFirstFileA(pattern, &entry);
    if (find == INVALID_HANDLE_VALUE) {
        return;
    }
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    ULARGE_INTEGER cutoff;
    cutoff.LowPart = now.dwLowDateTime;
    cutoff.HighPart = now.dwHighDateTime;
    cutoff.QuadPart -= (ULONGLONG)STALE_DAYS * 24ull * 60ull * 60ull * 10000000ull;
    do {
        if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            continue;
        }
        if (strcmp(entry.cFileName, ".") == 0 || strcmp(entry.cFileName, "..") == 0 ||
            entry.cFileName[0] == '\0') {
            continue;
        }
        ULARGE_INTEGER written;
        written.LowPart = entry.ftLastWriteTime.dwLowDateTime;
        written.HighPart = entry.ftLastWriteTime.dwHighDateTime;
        if (written.QuadPart > cutoff.QuadPart) {
            continue;
        }
        char path[1200];
        snprintf(path, sizeof(path), "%s%s", temp, entry.cFileName);
        if (keep != NULL && strcmp(path, keep) == 0) {
            continue;
        }
        host_pack_remove_tree(path);
    } while (FindNextFileA(find, &entry));
    FindClose(find);
#else
    host_dir *handle = host_dir_open(temp);
    if (handle == NULL) {
        return;
    }
    double cutoff = host_wall_seconds() - (double)STALE_DAYS * 24.0 * 60.0 * 60.0;
    char name[1024];
    int is_dir = 0;
    long long mtime = 0;
    while (host_dir_next(handle, name, sizeof(name), &is_dir, NULL, &mtime) == 1) {
        if (!is_dir || strncmp(name, "s2lhost-", 8) != 0) {
            continue;
        }
        if ((double)mtime > cutoff) {
            continue;
        }
        char path[1200];
        host_path_join(path, sizeof(path), temp, name);
        if (keep != NULL && strcmp(path, keep) == 0) {
            continue;
        }
        host_pack_remove_tree(path);
    }
    host_dir_close(handle);
#endif
}

/* Extract a payload zip whose entries live under "project/" into dir. */
int host_pack_extract(const uint8_t *data, size_t len, const char *dir, char *err, size_t errlen)
{
    host_zip *zip = host_zip_open_memory(data, len, err, errlen);
    if (zip == NULL) {
        return -1;
    }
    int rc = 0;
    for (int i = 0; i < host_zip_count(zip); i++) {
        const char *name = host_zip_name(zip, i);
        if (name == NULL || strncmp(name, "project/", 8) != 0 || name[8] == '\0') {
            continue;
        }
        char path[1200];
#if defined(_WIN32)
        snprintf(path, sizeof(path), "%s\\%s", dir, name + 8);
        for (char *s = path; *s != '\0'; s++) {
            if (*s == '/') {
                *s = '\\';
            }
        }
        /* create parent directories */
        for (char *s = path + strlen(dir) + 1; *s != '\0'; s++) {
            if (*s == '\\') {
                *s = '\0';
                CreateDirectoryA(path, NULL);
                *s = '\\';
            }
        }
#else
        snprintf(path, sizeof(path), "%s/%s", dir, name + 8);
        for (char *s = path + strlen(dir) + 1; *s != '\0'; s++) {
            if (*s == '/') {
                *s = '\0';
                host_mkdir(path);
                *s = '/';
            }
        }
#endif
        uint8_t *blob = NULL;
        size_t blob_len = 0;
        if (host_zip_read(zip, i, &blob, &blob_len, err, errlen) != 0) {
            rc = -1;
            break;
        }
        FILE *out = fopen(path, "wb");
        if (out == NULL) {
            free(blob);
            snprintf(err, errlen, "cannot write %s", path);
            rc = -1;
            break;
        }
        fwrite(blob, 1, blob_len, out);
        fclose(out);
        free(blob);
    }
    host_zip_close(zip);
    return rc;
}

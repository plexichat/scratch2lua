#include "host_pack.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "host_zip.h"

#define PACK_MAGIC "S2LHOST1"
#define PACK_MAGIC2 "S2LHOST2"
#define PACK_FOOTER 16
#define PACK_FOOTER2 40

static void put16(uint8_t *p, unsigned v)
{
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static void put32(uint8_t *p, unsigned long v)
{
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void put64(uint8_t *p, unsigned long long v)
{
    for (int i = 0; i < 8; i++) {
        p[i] = (uint8_t)((v >> (8 * i)) & 0xFF);
    }
}

static unsigned long long get64(const uint8_t *p)
{
    unsigned long long v = 0;
    for (int i = 0; i < 8; i++) {
        v |= (unsigned long long)p[i] << (8 * i);
    }
    return v;
}

static int read_whole_file(const char *path, uint8_t **out, size_t *out_len, char *err,
                           size_t errlen)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        snprintf(err, errlen, "cannot open %s", path);
        return -1;
    }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    if (size <= 0) {
        fclose(file);
        snprintf(err, errlen, "%s is empty", path);
        return -1;
    }
    uint8_t *data = (uint8_t *)malloc((size_t)size);
    if (data == NULL) {
        fclose(file);
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    if (fread(data, 1, (size_t)size, file) != (size_t)size) {
        fclose(file);
        free(data);
        snprintf(err, errlen, "short read on %s", path);
        return -1;
    }
    fclose(file);
    *out = data;
    *out_len = (size_t)size;
    return 0;
}

/* Build a stored (uncompressed) zip from named buffers. */
typedef struct zip_entry_in {
    const char *name;
    const uint8_t *data;
    size_t len;
} zip_entry_in;

static int build_zip(const zip_entry_in *entries, int count, uint8_t **out, size_t *out_len,
                     char *err, size_t errlen)
{
    size_t total = 0;
    for (int i = 0; i < count; i++) {
        total += 30 + strlen(entries[i].name) + entries[i].len;
    }
    size_t central = 0;
    for (int i = 0; i < count; i++) {
        central += 46 + strlen(entries[i].name);
    }
    total += central + 22;
    uint8_t *buffer = (uint8_t *)calloc(total, 1);
    if (buffer == NULL) {
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    size_t offset = 0;
    size_t *offsets = (size_t *)calloc((size_t)count, sizeof(size_t));
    if (offsets == NULL) {
        free(buffer);
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    for (int i = 0; i < count; i++) {
        size_t name_len = strlen(entries[i].name);
        offsets[i] = offset;
        uint8_t *p = buffer + offset;
        put32(p, 0x04034b50u);
        put16(p + 4, 20);
        put16(p + 6, 0);
        put16(p + 8, 0);          /* stored */
        put16(p + 10, 0);
        put16(p + 12, 0);
        put32(p + 14, 0);         /* crc: not checked by our reader */
        put32(p + 18, (unsigned long)entries[i].len);
        put32(p + 22, (unsigned long)entries[i].len);
        put16(p + 26, (unsigned)name_len);
        put16(p + 28, 0);
        memcpy(p + 30, entries[i].name, name_len);
        memcpy(p + 30 + name_len, entries[i].data, entries[i].len);
        offset += 30 + name_len + entries[i].len;
    }
    size_t central_start = offset;
    for (int i = 0; i < count; i++) {
        size_t name_len = strlen(entries[i].name);
        uint8_t *p = buffer + offset;
        put32(p, 0x02014b50u);
        put16(p + 4, 20);
        put16(p + 6, 20);
        put16(p + 8, 0);
        put16(p + 10, 0);         /* stored */
        put16(p + 12, 0);
        put16(p + 14, 0);
        put32(p + 16, 0);
        put32(p + 20, (unsigned long)entries[i].len);
        put32(p + 24, (unsigned long)entries[i].len);
        put16(p + 28, (unsigned)name_len);
        put16(p + 30, 0);
        put16(p + 32, 0);
        put16(p + 34, 0);
        put16(p + 36, 0);
        put32(p + 38, 0);
        put32(p + 42, (unsigned long)offsets[i]);
        memcpy(p + 46, entries[i].name, name_len);
        offset += 46 + name_len;
    }
    uint8_t *eocd = buffer + offset;
    put32(eocd, 0x06054b50u);
    put16(eocd + 4, 0);
    put16(eocd + 6, 0);
    put16(eocd + 8, (unsigned)count);
    put16(eocd + 10, (unsigned)count);
    put32(eocd + 12, (unsigned long)(offset - central_start));
    put32(eocd + 16, (unsigned long)central_start);
    put16(eocd + 20, 0);
    offset += 22;
    free(offsets);
    *out = buffer;
    *out_len = offset;
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Directory payloads                                                        */
/* ------------------------------------------------------------------------- */

static int path_is_dir(const char *path)
{
    DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

/* Locate the runtime stdlib next to the host executable: the embedded
 * engine resolves require("scratch") relative to the project directory
 * and the executable, so a live payload must carry stdlib/scratch.lua.
 * Skipped when the project already bundles its own copy. */
static int find_runtime_stdlib(const char *host_exe, const char *project_dir,
                               uint8_t **out, size_t *out_len, char *err, size_t errlen)
{
    char own[1200];
    snprintf(own, sizeof(own), "%s\\stdlib\\scratch.lua", project_dir);
    if (GetFileAttributesA(own) != INVALID_FILE_ATTRIBUTES) {
        *out = NULL;
        *out_len = 0;
        return 0;
    }
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", host_exe);
    char *slash = strrchr(dir, '/');
    char *bslash = strrchr(dir, '\\');
    char *cut = slash > bslash ? slash : bslash;
    if (cut != NULL) {
        *cut = '\0';
    } else {
        snprintf(dir, sizeof(dir), ".");
    }
    static const char *suffixes[] = {
        "\\..\\..\\stdlib\\scratch.lua",
        "\\..\\stdlib\\scratch.lua",
        "\\stdlib\\scratch.lua",
    };
    for (int i = 0; i < 3; i++) {
        char path[1200];
        snprintf(path, sizeof(path), "%s%s", dir, suffixes[i]);
        *out = NULL;
        *out_len = 0;
        err[0] = '\0';
        if (read_whole_file(path, out, out_len, err, errlen) == 0) {
            return 0;
        }
    }
    snprintf(err, errlen, "cannot find stdlib/scratch.lua next to %s", host_exe);
    return -1;
}

typedef struct dir_file {
    char *zip_name;
    char *disk_path;
    size_t size;
} dir_file;

static int collect_dir(const char *root, const char *prefix, dir_file **out, int *count,
                       int *cap, char *err, size_t errlen)
{
    char pattern[1024];
    snprintf(pattern, sizeof(pattern), "%s/*", root);
    WIN32_FIND_DATAA found;
    HANDLE handle = FindFirstFileA(pattern, &found);
    if (handle == INVALID_HANDLE_VALUE) {
        return 0;
    }
    do {
        if (strcmp(found.cFileName, ".") == 0 || strcmp(found.cFileName, "..") == 0) {
            continue;
        }
        char sub[1024];
        snprintf(sub, sizeof(sub), "%s/%s", root, found.cFileName);
        char zip_path[1024];
        if (prefix[0] == '\0') {
            snprintf(zip_path, sizeof(zip_path), "%s", found.cFileName);
        } else {
            snprintf(zip_path, sizeof(zip_path), "%s/%s", prefix, found.cFileName);
        }
        if (found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            if (collect_dir(sub, zip_path, out, count, cap, err, errlen) != 0) {
                FindClose(handle);
                return -1;
            }
            continue;
        }
        if (*count == *cap) {
            *cap = *cap > 0 ? *cap * 2 : 32;
            dir_file *grown = (dir_file *)realloc(*out, sizeof(dir_file) * (size_t)*cap);
            if (grown == NULL) {
                FindClose(handle);
                snprintf(err, errlen, "out of memory");
                return -1;
            }
            *out = grown;
        }
        dir_file *file = &(*out)[(*count)++];
        file->zip_name = strdup(zip_path);
        file->disk_path = strdup(sub);
        file->size = (size_t)found.nFileSizeLow | ((size_t)found.nFileSizeHigh << 32);
    } while (FindNextFileA(handle, &found));
    FindClose(handle);
    return 0;
}

static void free_dir_files(dir_file *files, int count)
{
    for (int i = 0; i < count; i++) {
        free(files[i].zip_name);
        free(files[i].disk_path);
    }
    free(files);
}

static int read_one(const char *path, uint8_t **out, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return -1;
    }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    uint8_t *data = (uint8_t *)malloc(size > 0 ? (size_t)size : 1);
    if (data == NULL) {
        fclose(file);
        return -1;
    }
    if (fread(data, 1, (size_t)size, file) != (size_t)size) {
        fclose(file);
        free(data);
        return -1;
    }
    fclose(file);
    *out = data;
    *out_len = (size_t)size;
    return 0;
}

/* Zip a whole directory tree (project.lua, assets/, stdlib/, ...) as
 * "project/..." so the embedded loader can extract it. extra_* appends one
 * more entry, used to bundle the runtime stdlib into live payloads. */
static int zip_directory(const char *root, const char *extra_name,
                         const uint8_t *extra_data, size_t extra_len,
                         uint8_t **out, size_t *out_len, char *err,
                         size_t errlen)
{
    dir_file *files = NULL;
    int count = 0;
    int cap = 0;
    if (collect_dir(root, "", &files, &count, &cap, err, errlen) != 0) {
        free_dir_files(files, count);
        return -1;
    }
    if (count == 0) {
        free_dir_files(files, count);
        snprintf(err, errlen, "%s has no files", root);
        return -1;
    }
    /* Load all files, then build one zip with an extra "project/" prefix. */
    uint8_t **blobs = (uint8_t **)calloc((size_t)count, sizeof(uint8_t *));
    size_t *sizes = (size_t *)calloc((size_t)count, sizeof(size_t));
    zip_entry_in *entries = (zip_entry_in *)calloc((size_t)count + 1, sizeof(zip_entry_in));
    char *prefixed = (char *)calloc((size_t)count, 1200);
    int ok = blobs != NULL && sizes != NULL && entries != NULL && prefixed != NULL;
    size_t cursor = 0;
    for (int i = 0; ok && i < count; i++) {
        if (read_one(files[i].disk_path, &blobs[i], &sizes[i]) != 0) {
            snprintf(err, errlen, "cannot read %s", files[i].disk_path);
            ok = 0;
            break;
        }
        {
            uint8_t *bytecode = NULL;
            size_t bytecode_len = 0;
            if (host_pack_bytecode_compile(files[i].zip_name, blobs[i], sizes[i], &bytecode,
                                           &bytecode_len) == 0 &&
                bytecode != NULL) {
                free(blobs[i]);
                blobs[i] = bytecode;
                sizes[i] = bytecode_len;
            }
        }
        cursor += (size_t)snprintf(prefixed + cursor, 1200 - 1, "project/%s", files[i].zip_name) + 1;
        entries[i].name = prefixed + (i == 0 ? 0 : 0);
        /* names must be stable pointers; rebuild below instead */
    }
    /* Simpler and correct: build entries with their own strdup'd names. */
    for (int i = 0; ok && i < count; i++) {
        char full[1200];
        snprintf(full, sizeof(full), "project/%s", files[i].zip_name);
        char *name = strdup(full);
        if (name == NULL) {
            ok = 0;
            break;
        }
        entries[i].name = name;
        entries[i].data = blobs[i];
        entries[i].len = sizes[i];
    }
    int rc = -1;
    int total = count;
    if (ok && extra_data != NULL && extra_name != NULL) {
        char *name = strdup(extra_name);
        if (name != NULL) {
            entries[count].name = name;
            entries[count].data = (uint8_t *)extra_data;
            entries[count].len = extra_len;
            total = count + 1;
        } else {
            ok = 0;
        }
    }
    if (ok) {
        rc = build_zip(entries, total, out, out_len, err, errlen);
    }
    for (int i = 0; i < count; i++) {
        free(blobs ? blobs[i] : NULL);
    }
    for (int i = 0; i < total; i++) {
        free((void *)entries[i].name);
    }
    free(blobs);
    free(sizes);
    free(entries);
    free(prefixed);
    free_dir_files(files, count);
    return rc;
}

static unsigned long long payload_hash(const uint8_t *data, size_t len)
{
    unsigned long long hash = 1469598103934665603ULL;
    for (size_t i = 0; i < len; i++) {
        hash ^= (unsigned long long)data[i];
        hash *= 1099511628211ULL;
    }
    return hash;
}

static int path_is_file(const char *path)
{
    DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static int dir_is_complete(const char *dir)
{
    char marker[1200];
    char project[1200];
    snprintf(marker, sizeof(marker), "%s\\.complete", dir);
    snprintf(project, sizeof(project), "%s\\project.lua", dir);
    return path_is_file(marker) && path_is_file(project);
}

static int write_complete_marker(const char *dir)
{
    char marker[1200];
    snprintf(marker, sizeof(marker), "%s\\.complete", dir);
    FILE *file = fopen(marker, "wb");
    if (file == NULL) {
        return -1;
    }
    fputs("ok\n", file);
    fclose(file);
    return 0;
}

static void remove_tree(const char *dir)
{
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
                remove_tree(path);
            } else {
                DeleteFileA(path);
            }
        } while (FindNextFileA(find, &entry));
        FindClose(find);
    }
    RemoveDirectoryA(dir);
}

/* Drop cached payload trees left behind by earlier builds and runs. Every
 * cache folder is named s2lhost-<hash> and a build of a different project (or
 * the same project after an edit) gets a new hash, so without this the temp
 * directory accumulates one full project tree per build. Only untouched
 * folders older than a week go, which no live launch can still be using. */
static void prune_stale_caches(const char *temp, const char *keep)
{
    enum { STALE_DAYS = 7 };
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
        remove_tree(path);
    } while (FindNextFileA(find, &entry));
    FindClose(find);
}

/* Extract a payload zip whose entries live under "project/" into dir. */
static int extract_payload(const uint8_t *data, size_t len, const char *dir, char *err,
                           size_t errlen)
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

/* The host is a console build so `scratchhost` can be driven from a shell;
 * the packaged game must not open a console window, so the copy that carries
 * the payload is marked as a Windows GUI image. The Subsystem field sits at
 * e_lfanew + 0x5C in both PE32 and PE32+. */
static void mark_windows_gui(uint8_t *bytes, size_t len)
{
    if (len < 0x40 || bytes[0] != 'M' || bytes[1] != 'Z') {
        return;
    }
    unsigned long pe = (unsigned long)bytes[0x3C] | ((unsigned long)bytes[0x3D] << 8) |
                       ((unsigned long)bytes[0x3E] << 16) | ((unsigned long)bytes[0x3F] << 24);
    if (pe + 0x5E > len || memcmp(bytes + pe, "PE\0\0", 4) != 0) {
        return;
    }
    bytes[pe + 0x5C] = 2;
    bytes[pe + 0x5D] = 0;
}

int host_pack_embed(const char *host_exe, const char *sb3_path, const char *trace_path,
                    const char *settings_path, const char *output_exe, char *err, size_t errlen)
{
    uint8_t *host_bytes = NULL;
    size_t host_len = 0;
    uint8_t *sb3 = NULL;
    size_t sb3_len = 0;
    uint8_t *trace = NULL;
    size_t trace_len = 0;
    uint8_t *settings = NULL;
    size_t settings_len = 0;
    int is_dir = 0;
    if (read_whole_file(host_exe, &host_bytes, &host_len, err, errlen) != 0) {
        return -1;
    }
    if (path_is_dir(sb3_path)) {
        uint8_t *stdlib_data = NULL;
        size_t stdlib_len = 0;
        if (find_runtime_stdlib(host_exe, sb3_path, &stdlib_data, &stdlib_len,
                                err, errlen) != 0) {
            free(host_bytes);
            return -1;
        }
        if (zip_directory(sb3_path, stdlib_data != NULL ? "project/stdlib/scratch.lua" : NULL,
                          stdlib_data, stdlib_len, &sb3, &sb3_len, err, errlen) != 0) {
            free(stdlib_data);
            free(host_bytes);
            return -1;
        }
        free(stdlib_data);
        is_dir = 1;
    } else if (read_whole_file(sb3_path, &sb3, &sb3_len, err, errlen) != 0) {
        free(host_bytes);
        return -1;
    }
    if (trace_path != NULL) {
        if (read_whole_file(trace_path, &trace, &trace_len, err, errlen) != 0) {
            free(host_bytes);
            free(sb3);
            return -1;
        }
    }
    if (settings_path != NULL) {
        if (read_whole_file(settings_path, &settings, &settings_len, err, errlen) != 0) {
            free(host_bytes);
            free(sb3);
            free(trace);
            return -1;
        }
    }
    char manifest[512];
    snprintf(manifest, sizeof(manifest),
             "{\"format\":\"s2l-host-payload\",\"version\":1,\"mode\":\"%s\",\"fps\":30,"
             "\"frames\":0,\"layout\":\"%s\"}",
             trace != NULL ? "trace" : "live", is_dir ? "directory" : "archive");
    zip_entry_in entries[4];
    int count = 0;
    entries[count].name = "project.sb3";
    entries[count].data = sb3;
    entries[count].len = sb3_len;
    count++;
    if (trace != NULL) {
        entries[count].name = "trace.jsonl";
        entries[count].data = trace;
        entries[count].len = trace_len;
        count++;
    }
    if (settings != NULL) {
        entries[count].name = "tw.json";
        entries[count].data = settings;
        entries[count].len = settings_len;
        count++;
    }
    entries[count].name = "manifest.json";
    entries[count].data = (const uint8_t *)manifest;
    entries[count].len = strlen(manifest);
    count++;
    uint8_t *payload = NULL;
    size_t payload_len = 0;
    if (build_zip(entries, count, &payload, &payload_len, err, errlen) != 0) {
        free(host_bytes);
        free(sb3);
        free(trace);
        free(settings);
        return -1;
    }
    FILE *out = fopen(output_exe, "wb");
    if (out == NULL) {
        snprintf(err, errlen, "cannot write %s", output_exe);
        free(host_bytes);
        free(sb3);
        free(trace);
        free(settings);
        free(payload);
        return -1;
    }
    mark_windows_gui(host_bytes, host_len);
    fwrite(host_bytes, 1, host_len, out);
    fwrite(payload, 1, payload_len, out);
    if (settings != NULL && settings_len > 0) {
        fwrite(settings, 1, settings_len, out);
    }
    uint8_t footer[PACK_FOOTER2];
    put64(footer, (unsigned long long)payload_len);
    put64(footer + 8, payload_hash(sb3, sb3_len));
    put64(footer + 16, (unsigned long long)(settings != NULL ? settings_len : 0));
    put64(footer + 24, is_dir ? 1ULL : 0ULL);
    memcpy(footer + 32, PACK_MAGIC2, 8);
    fwrite(footer, 1, sizeof(footer), out);
    fclose(out);
    free(host_bytes);
    free(sb3);
    free(trace);
    free(settings);
    free(payload);
    return 0;
}

typedef struct self_payload_footer {
    long size;
    long payload_offset;
    long settings_offset;
    unsigned long long payload_len;
    unsigned long long payload_hash;
    unsigned long long settings_len;
    unsigned long long flags;
    int has_hash;
    int is_directory;
} self_payload_footer;

static int read_self_footer(FILE *file, long size, self_payload_footer *info, char *err,
                            size_t errlen)
{
    memset(info, 0, sizeof(*info));
    info->size = size;
    if (size < PACK_FOOTER) {
        return 0;
    }
    uint8_t tail[PACK_FOOTER];
    if (fseek(file, size - PACK_FOOTER, SEEK_SET) != 0 ||
        fread(tail, 1, sizeof(tail), file) != sizeof(tail)) {
        return 0;
    }
    if (memcmp(tail + 8, PACK_MAGIC, 8) == 0) {
        unsigned long long payload_len = get64(tail);
        if (payload_len == 0 || (long)payload_len + PACK_FOOTER > size) {
            snprintf(err, errlen, "packed executable has a corrupt payload footer");
            return -1;
        }
        info->payload_len = payload_len;
        info->payload_offset = size - PACK_FOOTER - (long)payload_len;
        return 1;
    }
    if (memcmp(tail + 8, PACK_MAGIC2, 8) == 0) {
        if (size < PACK_FOOTER2) {
            snprintf(err, errlen, "packed executable has a corrupt payload footer");
            return -1;
        }
        uint8_t footer[PACK_FOOTER2];
        if (fseek(file, size - PACK_FOOTER2, SEEK_SET) != 0 ||
            fread(footer, 1, sizeof(footer), file) != sizeof(footer)) {
            return 0;
        }
        unsigned long long payload_len = get64(footer);
        unsigned long long settings_len = get64(footer + 16);
        unsigned long long flags = get64(footer + 24);
        if (payload_len == 0 || payload_len > (unsigned long long)size ||
            settings_len > (unsigned long long)size ||
            payload_len + settings_len + PACK_FOOTER2 > (unsigned long long)size) {
            snprintf(err, errlen, "packed executable has a corrupt payload footer");
            return -1;
        }
        info->payload_len = payload_len;
        info->payload_hash = get64(footer + 8);
        info->settings_len = settings_len;
        info->flags = flags;
        info->has_hash = 1;
        info->is_directory = (flags & 1ULL) != 0;
        info->payload_offset = size - PACK_FOOTER2 - (long)settings_len - (long)payload_len;
        info->settings_offset = size - PACK_FOOTER2 - (long)settings_len;
        return 1;
    }
    return 0;
}

int host_payload_present(void)
{
    char path[MAX_PATH];
    DWORD got = GetModuleFileNameA(NULL, path, MAX_PATH);
    if (got == 0 || got >= MAX_PATH) {
        return 0;
    }
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return 0;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        return 0;
    }
    long size = ftell(file);
    if (size < PACK_FOOTER) {
        fclose(file);
        return 0;
    }
    uint8_t footer[PACK_FOOTER];
    int ok = fseek(file, size - PACK_FOOTER, SEEK_SET) == 0 &&
             fread(footer, 1, sizeof(footer), file) == sizeof(footer) &&
             (memcmp(footer + 8, PACK_MAGIC, 8) == 0 ||
              memcmp(footer + 8, PACK_MAGIC2, 8) == 0);
    fclose(file);
    return ok;
}

int host_payload_load_self(host_payload *payload, char *err, size_t errlen)
{
    memset(payload, 0, sizeof(*payload));
    char self_path[MAX_PATH];
    DWORD got = GetModuleFileNameA(NULL, self_path, MAX_PATH);
    if (got == 0 || got >= MAX_PATH) {
        return 0;
    }
    FILE *self = fopen(self_path, "rb");
    if (self == NULL) {
        return 0;
    }
    if (fseek(self, 0, SEEK_END) != 0) {
        fclose(self);
        return 0;
    }
    long self_size = ftell(self);
    self_payload_footer footer;
    int found = read_self_footer(self, self_size, &footer, err, errlen);
    if (found <= 0) {
        fclose(self);
        return found;
    }
    int pruned = 0;
    if (footer.has_hash && footer.is_directory) {
        char temp[240];
        UINT written = GetTempPathA(sizeof(temp), temp);
        if (written == 0 || written >= sizeof(temp) - 64) {
            fclose(self);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        char cache[sizeof(payload->extract_dir)];
        if (snprintf(cache, sizeof(cache), "%ss2lhost-%016llx", temp, footer.payload_hash) >=
            (int)sizeof(cache)) {
            fclose(self);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        prune_stale_caches(temp, cache);
        pruned = 1;
        if (dir_is_complete(cache)) {
            payload->is_directory = 1;
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            if (footer.settings_len > 0) {
                uint8_t *text = (uint8_t *)malloc((size_t)footer.settings_len + 1);
                if (text == NULL) {
                    fclose(self);
                    host_payload_free(payload);
                    snprintf(err, errlen, "out of memory");
                    return -1;
                }
                if (fseek(self, footer.settings_offset, SEEK_SET) != 0 ||
                    fread(text, 1, (size_t)footer.settings_len, self) !=
                        (size_t)footer.settings_len) {
                    free(text);
                    fclose(self);
                    host_payload_free(payload);
                    snprintf(err, errlen, "cannot read the embedded payload");
                    return -1;
                }
                text[footer.settings_len] = '\0';
                payload->settings_json = (char *)text;
                payload->settings_len = (size_t)footer.settings_len;
            }
            fclose(self);
            return 1;
        }
    }
    uint8_t *data = (uint8_t *)malloc((size_t)footer.payload_len);
    if (data == NULL) {
        fclose(self);
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    if (fseek(self, footer.payload_offset, SEEK_SET) != 0 ||
        fread(data, 1, (size_t)footer.payload_len, self) != (size_t)footer.payload_len) {
        free(data);
        fclose(self);
        snprintf(err, errlen, "cannot read the embedded payload");
        return -1;
    }
    fclose(self);
    size_t len = (size_t)footer.payload_len;
    host_zip *zip = host_zip_open_memory(data, len, err, errlen);
    if (zip == NULL) {
        free(data);
        return -1;
    }
    int sb3_index = host_zip_find(zip, "project.sb3");
    int trace_index = host_zip_find(zip, "trace.jsonl");
    int manifest_index = host_zip_find(zip, "manifest.json");
    int settings_index = host_zip_find(zip, "tw.json");
    if (sb3_index < 0) {
        host_zip_close(zip);
        free(data);
        snprintf(err, errlen, "embedded payload has no project.sb3");
        return -1;
    }
    if (host_zip_read(zip, sb3_index, &payload->sb3, &payload->sb3_len, err, errlen) != 0) {
        host_zip_close(zip);
        free(data);
        return -1;
    }
    if (trace_index >= 0) {
        if (host_zip_read(zip, trace_index, &payload->trace, &payload->trace_len, err, errlen) !=
            0) {
            host_zip_close(zip);
            free(data);
            host_payload_free(payload);
            return -1;
        }
    }
    if (manifest_index >= 0) {
        uint8_t *text = NULL;
        size_t text_len = 0;
        if (host_zip_read(zip, manifest_index, &text, &text_len, err, errlen) == 0) {
            hj_value *root = hj_parse((const char *)text, text_len, err, errlen);
            if (root != NULL) {
                snprintf(payload->name, sizeof(payload->name), "%s",
                         hj_str(hj_get(root, "name"), "project"));
                payload->fps = (int)hj_num(hj_get(root, "fps"), 30.0);
                payload->frames = (int)hj_num(hj_get(root, "frames"), 0.0);
                snprintf(payload->mode, sizeof(payload->mode), "%s",
                         hj_str(hj_get(root, "mode"), "trace"));
                const char *layout = hj_str(hj_get(root, "layout"), "archive");
                payload->is_directory = strcmp(layout, "directory") == 0;
                hj_free(root);
            }
            free(text);
        }
    }
    if (settings_index >= 0) {
        uint8_t *text = NULL;
        size_t text_len = 0;
        if (host_zip_read(zip, settings_index, &text, &text_len, err, errlen) != 0) {
            host_zip_close(zip);
            free(data);
            host_payload_free(payload);
            return -1;
        }
        payload->settings_json = (char *)text;
        payload->settings_len = text_len;
    }
    host_zip_close(zip);
    free(data);
    if (payload->is_directory) {
        char temp[240];
        UINT written = GetTempPathA(sizeof(temp), temp);
        if (written == 0 || written >= sizeof(temp) - 64) {
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        /* Cache the extracted project under a hash of the payload so repeat
         * launches skip the extraction; a marker written last says the tree
         * is complete. Extract into a per-process staging folder and rename
         * it into place so a second instance never sees a half-written tree. */
        unsigned long long hash = footer.has_hash ? footer.payload_hash
                                                  : payload_hash(payload->sb3, payload->sb3_len);
        char cache[sizeof(payload->extract_dir)];
        if (snprintf(cache, sizeof(cache), "%ss2lhost-%016llx", temp, hash) >=
            (int)sizeof(cache)) {
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        if (!pruned) {
            prune_stale_caches(temp, cache);
        }
        if (dir_is_complete(cache)) {
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        char staging[sizeof(payload->extract_dir)];
        if (snprintf(staging, sizeof(staging), "%ss2lhost-%016llx-%lu", temp, hash,
                     (unsigned long)GetCurrentProcessId()) >= (int)sizeof(staging)) {
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        remove_tree(staging);
        CreateDirectoryA(staging, NULL);
        if (extract_payload(payload->sb3, payload->sb3_len, staging, err, errlen) != 0 ||
            write_complete_marker(staging) != 0) {
            remove_tree(staging);
            host_payload_free(payload);
            if (err[0] == '\0') {
                snprintf(err, errlen, "cannot finish extracting the embedded project");
            }
            return -1;
        }
        if (MoveFileExA(staging, cache, 0)) {
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        if (dir_is_complete(cache)) {
            remove_tree(staging);
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        remove_tree(cache);
        if (MoveFileExA(staging, cache, 0)) {
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", staging);
    }
    return 1;
}

void host_payload_free(host_payload *payload)
{
    if (payload == NULL) {
        return;
    }
    free(payload->sb3);
    free(payload->trace);
    free(payload->settings_json);
    memset(payload, 0, sizeof(*payload));
}

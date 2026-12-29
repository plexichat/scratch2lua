#include "host_pack.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include "host_posix.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "host_pack_cache.h"
#include "host_pack_internal.h"
#include "host_zip.h"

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
#if defined(_WIN32)
    DWORD attrs = GetFileAttributesA(path);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0;
#else
    return host_path_is_dir(path);
#endif
}

/* Locate the runtime stdlib directory next to the host executable: the
 * embedded engine resolves require("scratch") relative to the project
 * directory and the executable, so a live payload must carry the whole
 * stdlib/ tree (scratch.lua requires scratch/* modules). Returns 1 when
 * the project already bundles its own copy (nothing to embed), 0 with
 * out_dir set to the located stdlib directory, and -1 on error. */
static int find_runtime_stdlib_dir(const char *host_exe, const char *project_dir, char *out_dir,
                                   size_t out_cap, char *err, size_t errlen)
{
    char own[1200];
#if defined(_WIN32)
    snprintf(own, sizeof(own), "%s\\stdlib\\scratch.lua", project_dir);
    if (GetFileAttributesA(own) != INVALID_FILE_ATTRIBUTES) {
        return 1;
    }
#else
    host_path_join(own, sizeof(own), project_dir, "stdlib/scratch.lua");
    if (host_path_is_file(own)) {
        return 1;
    }
#endif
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
#if defined(_WIN32)
        "\\..\\..\\stdlib",
        "\\..\\stdlib",
        "\\stdlib",
#else
        "/../../stdlib",
        "/../stdlib",
        "/stdlib",
#endif
    };
    for (int i = 0; i < 3; i++) {
        char stdlib_dir[1200];
        snprintf(stdlib_dir, sizeof(stdlib_dir), "%s%s", dir, suffixes[i]);
        char probe[1200];
#if defined(_WIN32)
        snprintf(probe, sizeof(probe), "%s\\scratch.lua", stdlib_dir);
        if (GetFileAttributesA(probe) != INVALID_FILE_ATTRIBUTES) {
            snprintf(out_dir, out_cap, "%s", stdlib_dir);
            return 0;
        }
#else
        host_path_join(probe, sizeof(probe), stdlib_dir, "scratch.lua");
        if (host_path_is_file(probe)) {
            snprintf(out_dir, out_cap, "%s", stdlib_dir);
            return 0;
        }
#endif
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
#if defined(_WIN32)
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
#else
    host_dir *handle = host_dir_open(root);
    if (handle == NULL) {
        return 0;
    }
    char name[1024];
    int is_dir = 0;
    unsigned long long size = 0;
    while (host_dir_next(handle, name, sizeof(name), &is_dir, &size, NULL) == 1) {
        char sub[1024];
        host_path_join(sub, sizeof(sub), root, name);
        char zip_path[1024];
        if (prefix[0] == '\0') {
            snprintf(zip_path, sizeof(zip_path), "%s", name);
        } else {
            snprintf(zip_path, sizeof(zip_path), "%s/%s", prefix, name);
        }
        if (is_dir) {
            if (collect_dir(sub, zip_path, out, count, cap, err, errlen) != 0) {
                host_dir_close(handle);
                return -1;
            }
            continue;
        }
        if (*count == *cap) {
            *cap = *cap > 0 ? *cap * 2 : 32;
            dir_file *grown = (dir_file *)realloc(*out, sizeof(dir_file) * (size_t)*cap);
            if (grown == NULL) {
                host_dir_close(handle);
                snprintf(err, errlen, "out of memory");
                return -1;
            }
            *out = grown;
        }
        dir_file *file = &(*out)[(*count)++];
        file->zip_name = strdup(zip_path);
        file->disk_path = strdup(sub);
        file->size = (size_t)size;
    }
    host_dir_close(handle);
    return 0;
#endif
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
 * "project/..." so the embedded loader can extract it. extra_dir, when
 * not NULL, adds a runtime stdlib tree under "project/stdlib/". */
static int zip_directory(const char *root, const char *extra_dir,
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
    if (extra_dir != NULL && collect_dir(extra_dir, "stdlib", &files, &count, &cap, err, errlen) != 0) {
        free_dir_files(files, count);
        return -1;
    }
    if (count == 0) {
        free_dir_files(files, count);
        snprintf(err, errlen, "%s has no files", root);
        return -1;
    }
    /* Load all files, then build one zip with a "project/" prefix. */
    uint8_t **blobs = (uint8_t **)calloc((size_t)count, sizeof(uint8_t *));
    size_t *sizes = (size_t *)calloc((size_t)count, sizeof(size_t));
    zip_entry_in *entries = (zip_entry_in *)calloc((size_t)count, sizeof(zip_entry_in));
    int ok = blobs != NULL && sizes != NULL && entries != NULL;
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
    }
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
    if (ok) {
        rc = build_zip(entries, total, out, out_len, err, errlen);
    }
    for (int i = 0; i < count; i++) {
        free(blobs != NULL ? blobs[i] : NULL);
    }
    for (int i = 0; i < total; i++) {
        free((void *)entries[i].name);
    }
    free(blobs);
    free(sizes);
    free(entries);
    free_dir_files(files, count);
    return rc;
}

/* The host is a console build so `scratchhost` can be driven from a shell;
 * the packaged game must not open a console window, so the copy that carries
 * the payload is marked as a Windows GUI image. The Subsystem field sits at
 * e_lfanew + 0x5C in both PE32 and PE32+. */
static void mark_windows_gui(uint8_t *bytes, size_t len)
{
#if defined(_WIN32)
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
#else
    (void)bytes;
    (void)len;
#endif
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
        char stdlib_dir[1200];
        stdlib_dir[0] = '\0';
        int have_stdlib = find_runtime_stdlib_dir(host_exe, sb3_path, stdlib_dir,
                                                  sizeof(stdlib_dir), err, errlen);
        if (have_stdlib < 0) {
            free(host_bytes);
            return -1;
        }
        if (zip_directory(sb3_path, have_stdlib == 0 ? stdlib_dir : NULL, &sb3, &sb3_len, err,
                          errlen) != 0) {
            free(host_bytes);
            return -1;
        }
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
    put64(footer + 8, host_pack_hash(sb3, sb3_len));
    put64(footer + 16, (unsigned long long)(settings != NULL ? settings_len : 0));
    put64(footer + 24, is_dir ? 1ULL : 0ULL);
    memcpy(footer + 32, PACK_MAGIC2, 8);
    fwrite(footer, 1, sizeof(footer), out);
    fclose(out);
#if !defined(_WIN32)
    host_chmod_exec(output_exe);
#endif
    free(host_bytes);
    free(sb3);
    free(trace);
    free(settings);
    free(payload);
    return 0;
}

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

static unsigned long long get64(const uint8_t *p)
{
    unsigned long long v = 0;
    for (int i = 0; i < 8; i++) {
        v |= (unsigned long long)p[i] << (8 * i);
    }
    return v;
}

static int copy_temp_dir(char *temp, size_t cap)
{
#if defined(_WIN32)
    UINT written = GetTempPathA((DWORD)cap, temp);
    return (written == 0 || written >= cap - 64) ? -1 : 0;
#else
    const char *tmp = host_tmp_dir();
    if (strlen(tmp) + 64 >= cap) {
        return -1;
    }
    snprintf(temp, cap, "%s", tmp);
    return 0;
#endif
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
#if defined(_WIN32)
    DWORD got = GetModuleFileNameA(NULL, path, MAX_PATH);
    if (got == 0 || got >= MAX_PATH) {
        return 0;
    }
#else
    if (host_self_path(path, sizeof(path)) != 0) {
        return 0;
    }
#endif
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
#if defined(_WIN32)
    DWORD got = GetModuleFileNameA(NULL, self_path, MAX_PATH);
    if (got == 0 || got >= MAX_PATH) {
        return 0;
    }
#else
    if (host_self_path(self_path, sizeof(self_path)) != 0) {
        return 0;
    }
#endif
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
        if (copy_temp_dir(temp, sizeof(temp)) != 0) {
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
        host_pack_prune_stale_caches(temp, cache);
        pruned = 1;
        if (host_pack_dir_is_complete(cache)) {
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
        if (copy_temp_dir(temp, sizeof(temp)) != 0) {
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        /* Cache the extracted project under a hash of the payload so repeat
         * launches skip the extraction; a marker written last says the tree
         * is complete. Extract into a per-process staging folder and rename
         * it into place so a second instance never sees a half-written tree. */
        unsigned long long hash = footer.has_hash ? footer.payload_hash
                                                  : host_pack_hash(payload->sb3, payload->sb3_len);
        char cache[sizeof(payload->extract_dir)];
        if (snprintf(cache, sizeof(cache), "%ss2lhost-%016llx", temp, hash) >=
            (int)sizeof(cache)) {
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        if (!pruned) {
            host_pack_prune_stale_caches(temp, cache);
        }
        if (host_pack_dir_is_complete(cache)) {
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        char staging[sizeof(payload->extract_dir)];
#if defined(_WIN32)
        if (snprintf(staging, sizeof(staging), "%ss2lhost-%016llx-%lu", temp, hash,
                     (unsigned long)GetCurrentProcessId()) >= (int)sizeof(staging)) {
#else
        if (snprintf(staging, sizeof(staging), "%ss2lhost-%016llx-%lu", temp, hash,
                     (unsigned long)host_pid()) >= (int)sizeof(staging)) {
#endif
            host_payload_free(payload);
            snprintf(err, errlen, "cannot locate the temp directory");
            return -1;
        }
        host_pack_remove_tree(staging);
#if defined(_WIN32)
        CreateDirectoryA(staging, NULL);
#else
        host_mkdir(staging);
#endif
        if (host_pack_extract(payload->sb3, payload->sb3_len, staging, err, errlen) != 0 ||
            host_pack_write_complete_marker(staging) != 0) {
            host_pack_remove_tree(staging);
            host_payload_free(payload);
            if (err[0] == '\0') {
                snprintf(err, errlen, "cannot finish extracting the embedded project");
            }
            return -1;
        }
#if defined(_WIN32)
        int moved = MoveFileExA(staging, cache, 0) != 0;
#else
        int moved = host_rename_replace(staging, cache) == 0;
#endif
        if (moved) {
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        if (host_pack_dir_is_complete(cache)) {
            host_pack_remove_tree(staging);
            snprintf(payload->extract_dir, sizeof(payload->extract_dir), "%s", cache);
            return 1;
        }
        host_pack_remove_tree(cache);
#if defined(_WIN32)
        moved = MoveFileExA(staging, cache, 0) != 0;
#else
        moved = host_rename_replace(staging, cache) == 0;
#endif
        if (moved) {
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

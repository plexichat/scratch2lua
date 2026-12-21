#include "host_pack.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "host_zip.h"

#define PACK_MAGIC "S2LHOST1"
#define PACK_FOOTER 16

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

int host_pack_embed(const char *host_exe, const char *sb3_path, const char *trace_path,
                    const char *output_exe, char *err, size_t errlen)
{
    uint8_t *host_bytes = NULL;
    size_t host_len = 0;
    uint8_t *sb3 = NULL;
    size_t sb3_len = 0;
    uint8_t *trace = NULL;
    size_t trace_len = 0;
    if (read_whole_file(host_exe, &host_bytes, &host_len, err, errlen) != 0) {
        return -1;
    }
    if (read_whole_file(sb3_path, &sb3, &sb3_len, err, errlen) != 0) {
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
    char manifest[512];
    snprintf(manifest, sizeof(manifest),
             "{\"format\":\"s2l-host-payload\",\"version\":1,\"mode\":\"%s\",\"fps\":30,"
             "\"frames\":0}",
             trace != NULL ? "trace" : "project");
    zip_entry_in entries[3];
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
        return -1;
    }
    FILE *out = fopen(output_exe, "wb");
    if (out == NULL) {
        snprintf(err, errlen, "cannot write %s", output_exe);
        free(host_bytes);
        free(sb3);
        free(trace);
        free(payload);
        return -1;
    }
    fwrite(host_bytes, 1, host_len, out);
    fwrite(payload, 1, payload_len, out);
    uint8_t footer[PACK_FOOTER];
    put64(footer, (unsigned long long)payload_len);
    memcpy(footer + 8, PACK_MAGIC, 8);
    fwrite(footer, 1, sizeof(footer), out);
    fclose(out);
    free(host_bytes);
    free(sb3);
    free(trace);
    free(payload);
    return 0;
}

static int read_self_payload(uint8_t **out, size_t *out_len, char *err, size_t errlen)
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
    if (fseek(file, size - PACK_FOOTER, SEEK_SET) != 0 ||
        fread(footer, 1, sizeof(footer), file) != sizeof(footer)) {
        fclose(file);
        return 0;
    }
    if (memcmp(footer + 8, PACK_MAGIC, 8) != 0) {
        fclose(file);
        return 0;
    }
    unsigned long long payload_len = 0;
    for (int i = 0; i < 8; i++) {
        payload_len |= (unsigned long long)footer[i] << (8 * i);
    }
    if (payload_len == 0 || (long)payload_len + PACK_FOOTER > size) {
        fclose(file);
        snprintf(err, errlen, "packed executable has a corrupt payload footer");
        return -1;
    }
    uint8_t *data = (uint8_t *)malloc((size_t)payload_len);
    if (data == NULL) {
        fclose(file);
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    if (fseek(file, size - PACK_FOOTER - (long)payload_len, SEEK_SET) != 0 ||
        fread(data, 1, (size_t)payload_len, file) != (size_t)payload_len) {
        fclose(file);
        free(data);
        snprintf(err, errlen, "cannot read the embedded payload");
        return -1;
    }
    fclose(file);
    *out = data;
    *out_len = (size_t)payload_len;
    return 1;
}

int host_payload_load_self(host_payload *payload, char *err, size_t errlen)
{
    memset(payload, 0, sizeof(*payload));
    uint8_t *data = NULL;
    size_t len = 0;
    int found = read_self_payload(&data, &len, err, errlen);
    if (found <= 0) {
        return found;
    }
    host_zip *zip = host_zip_open_memory(data, len, err, errlen);
    if (zip == NULL) {
        free(data);
        return -1;
    }
    int sb3_index = host_zip_find(zip, "project.sb3");
    int trace_index = host_zip_find(zip, "trace.jsonl");
    int manifest_index = host_zip_find(zip, "manifest.json");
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
                hj_free(root);
            }
            free(text);
        }
    }
    host_zip_close(zip);
    free(data);
    return 1;
}

void host_payload_free(host_payload *payload)
{
    if (payload == NULL) {
        return;
    }
    free(payload->sb3);
    free(payload->trace);
    memset(payload, 0, sizeof(*payload));
}

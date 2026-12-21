#include "host_zip.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vendor/puff.h"

typedef struct host_zip_entry {
    char *name;
    uint16_t method;
    uint16_t flags;
    uint32_t crc;
    uint32_t comp_size;
    uint32_t uncomp_size;
    uint32_t local_offset;
} host_zip_entry;

struct host_zip {
    const uint8_t *data;
    size_t len;
    host_zip_entry *entries;
    int count;
};

static uint16_t rd16(const uint8_t *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

static uint32_t rd32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void fail(char *err, size_t errlen, const char *msg)
{
    if (err != NULL && errlen > 0) {
        snprintf(err, errlen, "%s", msg);
    }
}

host_zip *host_zip_open_memory(const uint8_t *data, size_t len, char *err, size_t errlen)
{
    if (data == NULL || len < 22) {
        fail(err, errlen, "not a zip file (too small)");
        return NULL;
    }
    size_t scan_start = len > 0xFFFF + 22 ? len - (0xFFFF + 22) : 0;
    long eocd = -1;
    for (size_t i = len - 22;; i--) {
        if (rd32(data + i) == 0x06054b50u) {
            eocd = (long)i;
            break;
        }
        if (i == scan_start) {
            break;
        }
    }
    if (eocd < 0) {
        fail(err, errlen, "no zip end-of-central-directory record");
        return NULL;
    }
    const uint8_t *e = data + eocd;
    int total = rd16(e + 10);
    uint32_t cd_size = rd32(e + 12);
    uint32_t cd_offset = rd32(e + 16);
    if (total == 0xFFFF || cd_size == 0xFFFFFFFFu || cd_offset == 0xFFFFFFFFu) {
        fail(err, errlen, "zip64 archives are not supported");
        return NULL;
    }
    if ((size_t)cd_offset + cd_size > len) {
        fail(err, errlen, "zip central directory is out of range");
        return NULL;
    }
    host_zip *zip = (host_zip *)calloc(1, sizeof(host_zip));
    if (zip == NULL) {
        fail(err, errlen, "out of memory");
        return NULL;
    }
    zip->data = data;
    zip->len = len;
    zip->entries = (host_zip_entry *)calloc((size_t)(total > 0 ? total : 1), sizeof(host_zip_entry));
    if (zip->entries == NULL) {
        free(zip);
        fail(err, errlen, "out of memory");
        return NULL;
    }
    size_t pos = cd_offset;
    int made = 0;
    while (made < total && pos + 46 <= len && rd32(data + pos) == 0x02014b50u) {
        const uint8_t *p = data + pos;
        host_zip_entry *entry = &zip->entries[made];
        entry->flags = rd16(p + 8);
        entry->method = rd16(p + 10);
        entry->crc = rd32(p + 16);
        entry->comp_size = rd32(p + 20);
        entry->uncomp_size = rd32(p + 24);
        int name_len = rd16(p + 28);
        int extra_len = rd16(p + 30);
        int comment_len = rd16(p + 32);
        entry->local_offset = rd32(p + 42);
        if (pos + 46 + (size_t)name_len > len) {
            break;
        }
        entry->name = (char *)malloc((size_t)name_len + 1);
        if (entry->name == NULL) {
            break;
        }
        memcpy(entry->name, p + 46, (size_t)name_len);
        entry->name[name_len] = '\0';
        if (entry->comp_size == 0xFFFFFFFFu || entry->uncomp_size == 0xFFFFFFFFu) {
            fail(err, errlen, "zip64 entries are not supported");
            made = 0;
            break;
        }
        pos += 46 + (size_t)name_len + (size_t)extra_len + (size_t)comment_len;
        made++;
    }
    zip->count = made;
    if (made == 0) {
        free(zip->entries);
        free(zip);
        fail(err, errlen, "zip central directory is empty or malformed");
        return NULL;
    }
    return zip;
}

void host_zip_close(host_zip *zip)
{
    if (zip == NULL) {
        return;
    }
    for (int i = 0; i < zip->count; i++) {
        free(zip->entries[i].name);
    }
    free(zip->entries);
    free(zip);
}

int host_zip_count(const host_zip *zip)
{
    return zip != NULL ? zip->count : 0;
}

const char *host_zip_name(const host_zip *zip, int index)
{
    if (zip == NULL || index < 0 || index >= zip->count) {
        return NULL;
    }
    return zip->entries[index].name;
}

size_t host_zip_uncompressed_size(const host_zip *zip, int index)
{
    if (zip == NULL || index < 0 || index >= zip->count) {
        return 0;
    }
    return zip->entries[index].uncomp_size;
}

static int name_matches(const char *a, const char *b)
{
    while (*a != '\0' && *b != '\0') {
        char ca = *a == '\\' ? '/' : *a;
        char cb = *b == '\\' ? '/' : *b;
        if ((ca >= 'A' && ca <= 'Z') != (cb >= 'A' && cb <= 'Z')) {
            return 0;
        }
        if (*a != *b && ca == cb) {
            /* case-insensitive match on the normalised form */
            if (!(((ca >= 'a' && ca <= 'z') && (cb == ca - 32)) ||
                  ((cb >= 'a' && cb <= 'z') && (ca == cb - 32)))) {
                return 0;
            }
        } else if (*a != *b) {
            return 0;
        }
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

int host_zip_find(const host_zip *zip, const char *name)
{
    if (zip == NULL || name == NULL) {
        return -1;
    }
    for (int i = 0; i < zip->count; i++) {
        if (name_matches(zip->entries[i].name, name)) {
            return i;
        }
    }
    return -1;
}

int host_zip_read(const host_zip *zip, int index, uint8_t **out, size_t *out_len,
                  char *err, size_t errlen)
{
    if (zip == NULL || index < 0 || index >= zip->count) {
        fail(err, errlen, "no such zip entry");
        return -1;
    }
    const host_zip_entry *entry = &zip->entries[index];
    if (entry->method != 0 && entry->method != 8) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s: unsupported compression method %u", entry->name,
                     (unsigned)entry->method);
        }
        return -1;
    }
    if ((size_t)entry->local_offset + 30 > zip->len ||
        rd32(zip->data + entry->local_offset) != 0x04034b50u) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s: bad local file header", entry->name);
        }
        return -1;
    }
    const uint8_t *local = zip->data + entry->local_offset;
    int name_len = rd16(local + 26);
    int extra_len = rd16(local + 28);
    size_t data_off = (size_t)entry->local_offset + 30 + (size_t)name_len + (size_t)extra_len;
    if (data_off + entry->comp_size > zip->len) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s: compressed data out of range", entry->name);
        }
        return -1;
    }
    uint8_t *buffer = (uint8_t *)malloc((size_t)entry->uncomp_size + 1);
    if (buffer == NULL) {
        fail(err, errlen, "out of memory");
        return -1;
    }
    if (entry->method == 0) {
        if (entry->comp_size != entry->uncomp_size) {
            free(buffer);
            if (err != NULL && errlen > 0) {
                snprintf(err, errlen, "%s: stored entry size mismatch", entry->name);
            }
            return -1;
        }
        memcpy(buffer, zip->data + data_off, entry->comp_size);
    } else {
        unsigned long dest_len = entry->uncomp_size;
        unsigned long src_len = entry->comp_size;
        int rc = puff(buffer, &dest_len, zip->data + data_off, &src_len);
        if (rc != 0 || dest_len != entry->uncomp_size) {
            free(buffer);
            if (err != NULL && errlen > 0) {
                snprintf(err, errlen, "%s: inflate failed (%d)", entry->name, rc);
            }
            return -1;
        }
    }
    buffer[entry->uncomp_size] = 0;
    *out = buffer;
    if (out_len != NULL) {
        *out_len = entry->uncomp_size;
    }
    return 0;
}

int host_zip_read_name(const host_zip *zip, const char *name, uint8_t **out, size_t *out_len,
                       char *err, size_t errlen)
{
    int index = host_zip_find(zip, name);
    if (index < 0) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "%s: not found in archive", name);
        }
        return -1;
    }
    return host_zip_read(zip, index, out, out_len, err, errlen);
}

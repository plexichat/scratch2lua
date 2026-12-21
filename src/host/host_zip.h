#ifndef HOST_ZIP_H
#define HOST_ZIP_H

#include <stddef.h>
#include <stdint.h>

/* Read-only ZIP reader for .sb3 archives and packed executables. The archive
 * bytes are borrowed, not copied, and must outlive the reader. */
typedef struct host_zip host_zip;

host_zip *host_zip_open_memory(const uint8_t *data, size_t len, char *err, size_t errlen);
void host_zip_close(host_zip *zip);

int host_zip_count(const host_zip *zip);
const char *host_zip_name(const host_zip *zip, int index);
size_t host_zip_uncompressed_size(const host_zip *zip, int index);
int host_zip_find(const host_zip *zip, const char *name);

/* Extract entry into a malloc'd buffer. Returns 0 on success. */
int host_zip_read(const host_zip *zip, int index, uint8_t **out, size_t *out_len,
                  char *err, size_t errlen);
int host_zip_read_name(const host_zip *zip, const char *name, uint8_t **out, size_t *out_len,
                       char *err, size_t errlen);

#endif

#ifndef HOST_PACK_CACHE_H
#define HOST_PACK_CACHE_H

#include <stddef.h>
#include <stdint.h>

/* Extracted-payload cache: a directory payload is unpacked once under a hash
 * of its contents and reused by later launches. */

int host_pack_dir_is_complete(const char *dir);
int host_pack_write_complete_marker(const char *dir);
void host_pack_remove_tree(const char *dir);
void host_pack_prune_stale_caches(const char *temp, const char *keep);
int host_pack_extract(const uint8_t *data, size_t len, const char *dir, char *err,
                      size_t errlen);

#endif

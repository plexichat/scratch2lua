#ifndef HOST_PACK_INTERNAL_H
#define HOST_PACK_INTERNAL_H

#include <stddef.h>
#include <stdint.h>

/* Payload footer format shared by the packager (host_pack.c) and the runtime
 * loader (host_pack_load.c):
 *
 *   [host binary][payload zip][settings bytes][footer]
 *
 * The footer is either the original 16-byte form (payload length + magic
 * "S2LHOST1") or the 40-byte form (payload length, hash, settings length,
 * flags + magic "S2LHOST2"). */

#define PACK_MAGIC "S2LHOST1"
#define PACK_MAGIC2 "S2LHOST2"
#define PACK_FOOTER 16
#define PACK_FOOTER2 40

static inline unsigned long long host_pack_hash(const uint8_t *data, size_t len)
{
    unsigned long long hash = 1469598103934665603ULL;
    for (size_t i = 0; i < len; i++) {
        hash ^= (unsigned long long)data[i];
        hash *= 1099511628211ULL;
    }
    return hash;
}

#endif

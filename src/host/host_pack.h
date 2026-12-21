#ifndef HOST_PACK_H
#define HOST_PACK_H

#include <stddef.h>
#include <stdint.h>

/* One-project executables: the host binary with a payload appended after it.
 *
 *   [host .exe][payload zip][uint64 payload length][8 byte magic "S2LHOST1"]
 *
 * The payload zip holds the project archive, an optional recorded frame source
 * and a manifest. The executable reads its own file at startup, so it runs from
 * any directory with no sibling files. */

typedef struct host_payload {
    uint8_t *sb3;
    size_t sb3_len;
    uint8_t *trace;
    size_t trace_len;
    char name[256];
    int fps;
    int frames;
    char mode[32];      /* "trace" for a recorded frame source */
} host_payload;

/* Append a payload to a copy of `host_exe`, writing `output_exe`.
 * Returns 0 on success. */
int host_pack_embed(const char *host_exe, const char *sb3_path, const char *trace_path,
                    const char *output_exe, char *err, size_t errlen);

/* Read the payload of the running executable. Returns 1 when a payload was
 * found, 0 when the executable is a plain host, -1 on a corrupt payload. */
int host_payload_load_self(host_payload *payload, char *err, size_t errlen);

void host_payload_free(host_payload *payload);

#endif

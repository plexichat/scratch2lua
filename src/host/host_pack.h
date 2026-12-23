#ifndef HOST_PACK_H
#define HOST_PACK_H

#include <stddef.h>
#include <stdint.h>

/* One-project executables: the host binary with a payload appended after it.
 *
 *   [host .exe][payload zip][uint64 payload length][8 byte magic "S2LHOST1"]
 *
 * The payload zip holds the project archive (or a zipped decompiled project
 * directory), an optional recorded frame source and a manifest. The executable
 * reads its own file at startup, so it runs from any directory with no sibling
 * files. A directory payload is extracted to a temp folder at startup, which
 * keeps "no sibling files next to the .exe" true. */

typedef struct host_payload {
    uint8_t *sb3;
    size_t sb3_len;
    uint8_t *trace;
    size_t trace_len;
    char name[256];
    int fps;
    int frames;
    char mode[32];      /* "trace" for a recorded frame source */
    int is_directory;   /* payload holds a decompiled project directory */
    char extract_dir[260]; /* filled when is_directory, owned by the OS temp */
    /* TurboWarp settings baked in at build time, as the JSON text the packager
     * was given. NULL when the executable was built without --config, in which
     * case the host runs with TurboWarp's defaults. */
    char *settings_json;
    size_t settings_len;
} host_payload;

/* Append a payload to a copy of `host_exe`, writing `output_exe`.
 * `project_path` may be an .sb3 archive or a decompiled project directory.
 * `settings_path` is an optional JSON settings file (the same format `run`
 * accepts with --config); its bytes are embedded verbatim so the packaged
 * executable starts with those options and needs no sibling files.
 * Returns 0 on success. */
int host_pack_embed(const char *host_exe, const char *project_path, const char *trace_path,
                    const char *settings_path, const char *output_exe, char *err, size_t errlen);

/* Optional package-time bytecode compiler. When set, eligible Lua modules
 * (stdlib, data and sprite submodules) are stored as bytecode in the payload
 * so the engine skips parsing them on every launch. Returns 0 on success. */
typedef int (*host_pack_bytecode_fn)(const char *rel, const uint8_t *src, size_t len,
                                     uint8_t **out, size_t *out_len);
void host_pack_set_bytecode_compiler(host_pack_bytecode_fn fn);
int host_pack_bytecode_compile(const char *rel, const uint8_t *src, size_t len, uint8_t **out,
                               size_t *out_len);

/* Read the payload of the running executable. Returns 1 when a payload was
 * found, 0 when the executable is a plain host, -1 on a corrupt payload. */
int host_payload_load_self(host_payload *payload, char *err, size_t errlen);

/* Cheap check of the running executable's footer: 1 when a payload is
 * appended, 0 otherwise. Lets startup work begin before the payload is read. */
int host_payload_present(void);

void host_payload_free(host_payload *payload);

#endif

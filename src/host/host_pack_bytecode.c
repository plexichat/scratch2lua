#include "host_pack.h"

#include <string.h>

static host_pack_bytecode_fn g_pack_bytecode;

void host_pack_set_bytecode_compiler(host_pack_bytecode_fn fn)
{
    g_pack_bytecode = fn;
}

static int pack_is_lua(const char *rel)
{
    size_t n = strlen(rel);
    return n >= 4 && rel[n - 4] == '.' && rel[n - 3] == 'l' && rel[n - 2] == 'u' &&
           rel[n - 1] == 'a';
}

/* project.lua, stage.lua and sprites/<Name>.lua stay source because the host
 * project loader parses them as text; everything the engine only requires at
 * runtime can ship as bytecode. */
static int pack_bytecode_eligible(const char *rel)
{
    if (!pack_is_lua(rel)) {
        return 0;
    }
    if (strncmp(rel, "stdlib/", 7) == 0 || strncmp(rel, "data/", 5) == 0) {
        return 1;
    }
    if (strncmp(rel, "sprites/", 8) == 0) {
        return strchr(rel + 8, '/') != NULL;
    }
    return 0;
}

int host_pack_bytecode_compile(const char *rel, const uint8_t *src, size_t len, uint8_t **out,
                               size_t *out_len)
{
    if (g_pack_bytecode == NULL || !pack_bytecode_eligible(rel)) {
        return -1;
    }
    return g_pack_bytecode(rel, src, len, out, out_len);
}

/* stdlib: open the engine on a fixture project whose stage requires every
 * module in stdlib/, so the whole tree is parsed and run by the backend this
 * build selected. LuaJIT rejects Lua 5.3 syntax (floor division, bitwise
 * operators) that stock Lua 5.4 accepts, so without this gate a `//` in the
 * stdlib builds green here and then fails in the first packaged exe, which is
 * exactly what happened once. argv[1] is the prepared fixture directory. */

#include <stdio.h>
#include <string.h>

#include "host_engine.h"

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: test_stdlib <fixture-dir>\n");
        return 2;
    }
    s2l_engine_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.fps = 30;
    cfg.project_dir = argv[1];
    cfg.fencing = 1;
    cfg.max_clones = 300;
    cfg.stage_width = 480;
    cfg.stage_height = 360;
    char err[512] = {0};
    s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
    if (engine == NULL) {
        fprintf(stderr, "stdlib: %s\n", err[0] != '\0' ? err : "engine did not open");
        return 1;
    }
    /* One step proves the runtime modules execute, not merely parse. */
    if (s2l_engine_step(engine) < 0) {
        const char *e = s2l_engine_error(engine);
        fprintf(stderr, "stdlib: %s\n", e != NULL ? e : "first frame failed");
        s2l_engine_close(engine);
        return 1;
    }
    s2l_engine_close(engine);
    printf("stdlib: every module under stdlib/ loads on this backend\n");
    return 0;
}

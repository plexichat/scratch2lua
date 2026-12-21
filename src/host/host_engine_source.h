#ifndef HOST_ENGINE_SOURCE_H
#define HOST_ENGINE_SOURCE_H

#include <stddef.h>

#include "host_engine.h"
#include "host_frame.h"

/* Live frame source backed by the C Lua engine. Compiled only when the engine
 * library is linked (S2L_HAVE_ENGINE). */
typedef struct engine_source {
    S2LEngine *engine;
    int live_threads;
    int finished;
} engine_source;

int engine_source_open(engine_source *source, const char *project_dir, int fps, unsigned seed,
                       char *err, size_t errlen);
int engine_source_step(engine_source *source, host_frame *frame, char *err, size_t errlen);
void engine_source_input(engine_source *source, const S2LInput *input);
void engine_source_close(engine_source *source);

#endif

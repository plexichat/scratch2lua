#ifndef HOST_ENGINE_SOURCE_H
#define HOST_ENGINE_SOURCE_H

#include <stddef.h>

#include "host_engine.h"
#include "host_frame.h"
#include "tw/tw_settings.h"

/* Live frame source backed by the C Lua engine. Compiled only when the engine
 * library is linked (S2L_HAVE_ENGINE). */
typedef struct engine_source {
    s2l_engine *engine;
    int live_threads;
    int finished;
} engine_source;

int engine_source_open(engine_source *source, const char *project_dir, int fps, unsigned seed,
                       int trace_lists, const tw_settings *tw, char *err, size_t errlen);
/* Fills frame with the next engine step; frame must already be initialized
 * with host_frame_init (its previous contents are freed). */
int engine_source_step(engine_source *source, host_frame *frame, char *err, size_t errlen);
void engine_source_input(engine_source *source, const s2l_input *input);
void engine_source_close(engine_source *source);

#endif

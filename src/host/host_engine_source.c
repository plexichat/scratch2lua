#include "host_engine_source.h"

#include <stdio.h>
#include <string.h>

#ifdef S2L_HAVE_ENGINE

int engine_source_open(engine_source *source, const char *project_dir, int fps, unsigned seed,
                       char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    S2LEngineConfig config;
    memset(&config, 0, sizeof(config));
    config.fps = fps > 0 ? fps : 30;
    config.seed = seed;
    config.project_dir = project_dir;
    config.trace_pen = 1;
    source->engine = s2l_engine_open(&config, err, errlen);
    return source->engine != NULL ? 0 : -1;
}

int engine_source_step(engine_source *source, host_frame *frame, char *err, size_t errlen)
{
    if (source->engine == NULL) {
        snprintf(err, errlen, "engine is not open");
        return -1;
    }
    int live = s2l_engine_step(source->engine);
    if (live < 0) {
        const char *message = s2l_engine_error(source->engine);
        snprintf(err, errlen, "%s", message != NULL ? message : "engine error");
        return -1;
    }
    source->live_threads = live;
    source->finished = live == 0;
    const char *json = NULL;
    size_t len = 0;
    if (s2l_host_snapshot(source->engine, &json, &len) != 0 || json == NULL) {
        snprintf(err, errlen, "engine returned no snapshot");
        return -1;
    }
    if (host_trace_parse(json, len, frame, err, errlen) != 0) {
        return -1;
    }
    return 1;
}

void engine_source_input(engine_source *source, const S2LInput *input)
{
    if (source->engine != NULL) {
        s2l_host_input(source->engine, input);
    }
}

void engine_source_close(engine_source *source)
{
    if (source->engine != NULL) {
        s2l_engine_close(source->engine);
        source->engine = NULL;
    }
}

#else

int engine_source_open(engine_source *source, const char *project_dir, int fps, unsigned seed,
                       char *err, size_t errlen)
{
    (void)source;
    (void)project_dir;
    (void)fps;
    (void)seed;
    snprintf(err, errlen, "this build has no engine linked in");
    return -1;
}

int engine_source_step(engine_source *source, host_frame *frame, char *err, size_t errlen)
{
    (void)source;
    (void)frame;
    snprintf(err, errlen, "this build has no engine linked in");
    return -1;
}

void engine_source_input(engine_source *source, const S2LInput *input)
{
    (void)source;
    (void)input;
}

void engine_source_close(engine_source *source)
{
    (void)source;
}

#endif

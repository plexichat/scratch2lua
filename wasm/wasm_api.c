/*
 * Thin C surface exported to JavaScript.  Everything here forwards to the
 * engine's public host contract (c/src/host_engine.h); no engine behaviour
 * lives in this file.
 */

#include "host_engine.h"

#include <stddef.h>
#include <string.h>

s2l_engine *s2lw_open(const char *project_dir, int fps, unsigned seed, int trace_pen,
                      int trace_lists, int fencing, int misc_limits, int max_clones,
                      int turbo, int stage_width, int stage_height, int interpolation,
                      double work_time, char *err, int errlen) {
  s2l_engine_config cfg;
  memset(&cfg, 0, sizeof(cfg));
  cfg.fps = fps;
  cfg.seed = seed;
  cfg.project_dir = project_dir;
  cfg.main_lua = NULL;
  cfg.trace_pen = trace_pen;
  cfg.trace_lists = trace_lists;
  cfg.fencing = fencing;
  cfg.misc_limits = misc_limits;
  cfg.max_clones = max_clones;
  cfg.turbo = turbo;
  cfg.stage_width = stage_width;
  cfg.stage_height = stage_height;
  cfg.interpolation = interpolation;
  cfg.work_time = work_time;
  return s2l_engine_open(&cfg, err, (size_t)(errlen > 0 ? errlen : 0));
}

void s2lw_close(s2l_engine *engine) {
  s2l_engine_close(engine);
}

int s2lw_step(s2l_engine *engine) {
  return s2l_engine_step(engine);
}

const char *s2lw_error(s2l_engine *engine) {
  return s2l_engine_error(engine);
}

int s2lw_snapshot(s2l_engine *engine, const char **json, int *len) {
  size_t n = 0;
  const char *p = NULL;
  if (s2l_host_snapshot(engine, &p, &n) != 0) {
    return -1;
  }
  if (json != NULL) *json = p;
  if (len != NULL) *len = (int)n;
  return 0;
}

void s2lw_input(s2l_engine *engine, const char *keys_down, int click, int mouse_down,
                double mouse_x, double mouse_y, const char *answer, const char *username) {
  s2l_input input;
  memset(&input, 0, sizeof(input));
  input.keys_down = keys_down;
  input.click = click;
  input.mouse_down = mouse_down;
  input.mouse_x = mouse_x;
  input.mouse_y = mouse_y;
  input.answer = answer;
  input.username = username;
  s2l_host_input(engine, &input);
}

/* wasi-libc's startup object references main even with --no-entry. */
int main(void) {
  return 0;
}

/* Linear memory the engine has grown to, for profiling. */
unsigned s2lw_memory_kb(void) {
  return (unsigned)__builtin_wasm_memory_size(0) * 64u;
}

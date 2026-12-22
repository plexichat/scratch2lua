/*
 * Native parity driver: runs the same C engine (c/src/host_engine.c) on a
 * decompiled project directory and writes one s2l_host_snapshot JSON object
 * per frame, exactly as the wasm runtime does.  Built on demand by
 * wasm/smoke.mjs; not part of the native product build.
 *
 * usage: native_trace <project_dir> <frames> <out.jsonl>
 *        [fps seed trace_pen trace_lists fencing misc_limits max_clones
 *         turbo stage_width stage_height interpolation work_time]
 */

#include "host_engine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
  if (argc < 4) {
    fprintf(stderr, "usage: %s <project_dir> <frames> <out.jsonl> [config...]\n", argv[0]);
    return 2;
  }
  const char *project_dir = argv[1];
  int frames = atoi(argv[2]);
  const char *out_path = argv[3];

  s2l_engine_config cfg;
  memset(&cfg, 0, sizeof(cfg));
  cfg.fps = 30;
  cfg.seed = 0;
  cfg.project_dir = project_dir;
  cfg.main_lua = NULL;
  cfg.trace_pen = 1;
  cfg.trace_lists = 1;
  cfg.fencing = 1;
  cfg.misc_limits = 1;
  cfg.max_clones = 300;
  cfg.turbo = 0;
  cfg.stage_width = 480;
  cfg.stage_height = 360;
  cfg.interpolation = 0;
  cfg.work_time = 0.0;

  if (argc > 4) cfg.fps = atoi(argv[4]);
  if (argc > 5) cfg.seed = (unsigned)strtoul(argv[5], NULL, 10);
  if (argc > 6) cfg.trace_pen = atoi(argv[6]);
  if (argc > 7) cfg.trace_lists = atoi(argv[7]);
  if (argc > 8) cfg.fencing = atoi(argv[8]);
  if (argc > 9) cfg.misc_limits = atoi(argv[9]);
  if (argc > 10) cfg.max_clones = atoi(argv[10]);
  if (argc > 11) cfg.turbo = atoi(argv[11]);
  if (argc > 12) cfg.stage_width = atoi(argv[12]);
  if (argc > 13) cfg.stage_height = atoi(argv[13]);
  if (argc > 14) cfg.interpolation = atoi(argv[14]);
  if (argc > 15) cfg.work_time = strtod(argv[15], NULL);

  char err[1024];
  err[0] = '\0';
  s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
  if (engine == NULL) {
    fprintf(stderr, "native_trace: open failed: %s\n", err);
    return 1;
  }
  FILE *out = fopen(out_path, "wb");
  if (out == NULL) {
    fprintf(stderr, "native_trace: cannot write %s\n", out_path);
    s2l_engine_close(engine);
    return 1;
  }
  for (int i = 0; i < frames; i++) {
    int live = s2l_engine_step(engine);
    if (live < 0) {
      fprintf(stderr, "native_trace: step %d failed: %s\n", i, s2l_engine_error(engine));
      fclose(out);
      s2l_engine_close(engine);
      return 1;
    }
    const char *json = NULL;
    size_t len = 0;
    if (s2l_host_snapshot(engine, &json, &len) != 0) {
      fprintf(stderr, "native_trace: snapshot %d failed\n", i);
      fclose(out);
      s2l_engine_close(engine);
      return 1;
    }
    fwrite(json, 1, len, out);
    fputc('\n', out);
  }
  fclose(out);
  s2l_engine_close(engine);
  return 0;
}

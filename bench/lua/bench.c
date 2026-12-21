/* bench/lua/bench.c - run the Lua benchmark suite under two engines and report ratios.
 *
 * Each benchmark script self-times its workload with os.clock() and prints
 *   TIME <seconds>
 *   RESULT <checksum>
 * The driver runs every script under both engines, takes the best of N runs,
 * checks that the checksums agree, and prints a ratio table.
 *
 * Usage:
 *   bench [--ours "<cmd prefix>"] [--ref "<cmd prefix>"] [--runs N]
 *         [--only name[,name...]] [--list] [--scale name=N] [--quiet]
 *
 * The command prefix is everything before the script path, e.g.
 *   --ours "c/bin/slc.exe exec"   --ref "C:/lua/lua.exe"
 */
#define _CRT_SECURE_NO_WARNINGS
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#ifdef _WIN32
#include <windows.h>
#define popen _popen
#define pclose _pclose
#endif

typedef struct {
  const char *name;
  const char *file;
  const char *scale;
} Bench;

static Bench benches[] = {
  { "fib",           "fib.lua",           "32" },
  { "nbody",         "nbody.lua",         "150000" },
  { "spectral-norm", "spectral_norm.lua", "400" },
  { "binary-trees",  "binary_trees.lua",  "13" },
  { "mandelbrot",    "mandelbrot.lua",    "400" },
  { "strings",       "strings.lua",       "60000" },
  { "tables",        "tables.lua",        "8000" },
  { "coroutines",    "coroutines.lua",    "150000" },
};
#define NBENCH ((int)(sizeof(benches) / sizeof(benches[0])))

static const char *script_dir = ".";

/* cmd.exe cannot resolve an executable given as "c/bin/x.exe" (it reads the
 * slash as a switch), and it does not understand git-bash "/c/Users" paths.
 * Normalize both so the driver works from either shell. */
static void norm_path(const char *in, char *out, size_t n) {
#ifdef _WIN32
  size_t i = 0, o = 0;
  if (in[0] == '/' && in[1] && in[2] == '/' && (in[1] >= 'a' && in[1] <= 'z')) {
    out[o++] = (char)(in[1] - 'a' + 'A');
    out[o++] = ':';
    i = 2;
  }
  for (; in[i] && o + 1 < n; i++) out[o++] = in[i] == '/' ? '\\' : in[i];
  out[o] = 0;
#else
  snprintf(out, n, "%s", in);
#endif
}

typedef struct {
  double time;
  char result[128];
  int ok;
} RunResult;

/* Run one command line, capture stdout, parse TIME and RESULT. */
static RunResult run_capture(const char *cmd) {
  RunResult r;
  r.time = -1;
  r.result[0] = 0;
  r.ok = 0;
  FILE *p = popen(cmd, "r");
  if (!p) return r;
  char line[512];
  while (fgets(line, sizeof line, p)) {
    if (strncmp(line, "TIME ", 5) == 0) {
      r.time = atof(line + 5);
    } else if (strncmp(line, "RESULT ", 7) == 0) {
      size_t n = strlen(line + 7);
      while (n && (line[7 + n - 1] == '\n' || line[7 + n - 1] == '\r')) n--;
      if (n >= sizeof r.result) n = sizeof r.result - 1;
      memcpy(r.result, line + 7, n);
      r.result[n] = 0;
      r.ok = 1;
    }
  }
  int rc = pclose(p);
  if (rc != 0) r.ok = 0;
  return r;
}

static int wants(const char *only, const char *name) {
  if (!only || !*only) return 1;
  const char *p = only;
  size_t nl = strlen(name);
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    if (len == nl && strncmp(p, name, nl) == 0) return 1;
    if (!comma) break;
    p = comma + 1;
  }
  return 0;
}

static const char *scale_for(const char *name, const char *override) {
  for (int i = 0; i < NBENCH; i++)
    if (strcmp(benches[i].name, name) == 0) return benches[i].scale;
  return override;
}

static void machine_info(void) {
#ifdef _WIN32
  printf("machine: Windows %s\n", sizeof(void *) == 8 ? "x86_64" : "x86");
  const char *cpu = getenv("PROCESSOR_IDENTIFIER");
  if (cpu) printf("cpu:     %s\n", cpu);
#else
  printf("machine: %s\n", sizeof(void *) == 8 ? "x86_64" : "x86");
  FILE *f = fopen("/proc/cpuinfo", "r");
  if (f) {
    char line[512];
    while (fgets(line, sizeof line, f)) {
      if (strncmp(line, "model name", 10) == 0) {
        char *c = strchr(line, ':');
        if (c) printf("cpu:    %s", c + 2);
        break;
      }
    }
    fclose(f);
  }
#endif
  printf("driver:  gcc %s\n", __VERSION__);
#ifdef __OPTIMIZE__
  printf("flags:   optimized build (see Makefile BENCH_CFLAGS)\n");
#else
  printf("flags:   unoptimized driver build\n");
#endif
}

int main(int argc, char **argv) {
  const char *ours = "c/bin/slc.exe exec";
  const char *ref = "lua";
  int runs = 3;
  const char *only = NULL;
  int quiet = 0;
  const char *scale_override = NULL;
  const char *scale_name = NULL;

  /* Default the script directory to the directory holding this executable so
   * the suite runs from any working directory. */
  static char selfdir[1024];
  {
    const char *a0 = argc > 0 ? argv[0] : "bench";
    const char *slash = strrchr(a0, '/');
    const char *bslash = strrchr(a0, '\\');
    if (bslash && (!slash || bslash > slash)) slash = bslash;
    if (slash) {
      size_t n = (size_t)(slash - a0);
      if (n >= sizeof selfdir) n = sizeof selfdir - 1;
      memcpy(selfdir, a0, n);
      selfdir[n] = 0;
      script_dir = selfdir;
    }
  }

  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--ours") == 0 && i + 1 < argc) ours = argv[++i];
    else if (strcmp(argv[i], "--ref") == 0 && i + 1 < argc) ref = argv[++i];
    else if (strcmp(argv[i], "--runs") == 0 && i + 1 < argc) runs = atoi(argv[++i]);
    else if (strcmp(argv[i], "--only") == 0 && i + 1 < argc) only = argv[++i];
    else if (strcmp(argv[i], "--scale") == 0 && i + 1 < argc) {
      char *eq = strchr(argv[i + 1], '=');
      if (eq) { *eq = 0; scale_name = argv[i + 1]; scale_override = eq + 1; }
      i++;
    } else if (strcmp(argv[i], "--dir") == 0 && i + 1 < argc) script_dir = argv[++i];
    else if (strcmp(argv[i], "--quiet") == 0) quiet = 1;
    else if (strcmp(argv[i], "--list") == 0) {
      for (int b = 0; b < NBENCH; b++) printf("%s\n", benches[b].name);
      return 0;
    } else {
      fprintf(stderr, "unknown argument: %s\n", argv[i]);
      return 2;
    }
  }
  if (runs < 1) runs = 1;

  static char ours_n[1024], ref_n[1024], dir_n[1024];
  norm_path(ours, ours_n, sizeof ours_n);
  norm_path(ref, ref_n, sizeof ref_n);
  norm_path(script_dir, dir_n, sizeof dir_n);
  ours = ours_n;
  ref = ref_n;
  script_dir = dir_n;

  machine_info();
  printf("ours:    %s\n", ours);
  printf("ref:     %s\n", ref);
  printf("runs:    %d (best of)\n\n", runs);

  printf("%-14s %10s %10s %10s  %s\n", "benchmark", "ours(s)", "lua5.4(s)", "ratio", "result");
  printf("%-14s %10s %10s %10s  %s\n", "--------------", "----------", "----------", "----------", "------");

  double logsum = 0;
  int counted = 0, within = 0, faster = 0, failed = 0;

  for (int b = 0; b < NBENCH; b++) {
    if (!wants(only, benches[b].name)) continue;
    const char *scale = benches[b].scale;
    if (scale_name && strcmp(scale_name, benches[b].name) == 0) scale = scale_override;

    char cmd[2048];
    double best_ours = -1, best_ref = -1;
    char res_ours[128] = "", res_ref[128] = "";

    for (int k = 0; k < runs; k++) {
      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ours, script_dir, benches[b].file, scale);
      RunResult r = run_capture(cmd);
      if (!r.ok) { fprintf(stderr, "ours failed: %s\n", cmd); failed++; best_ours = -1; break; }
      if (best_ours < 0 || r.time < best_ours) best_ours = r.time;
      strcpy(res_ours, r.result);

      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ref, script_dir, benches[b].file, scale);
      r = run_capture(cmd);
      if (!r.ok) { fprintf(stderr, "ref failed: %s\n", cmd); failed++; best_ref = -1; break; }
      if (best_ref < 0 || r.time < best_ref) best_ref = r.time;
      strcpy(res_ref, r.result);
    }

    if (best_ours < 0 || best_ref < 0) {
      printf("%-14s %10s %10s %10s  FAILED\n", benches[b].name, "-", "-", "-");
      continue;
    }

    int match = strcmp(res_ours, res_ref) == 0;
    double ratio = best_ours / best_ref;
    printf("%-14s %10.3f %10.3f %9.2fx  %s%s\n", benches[b].name, best_ours, best_ref, ratio,
           match ? "ok" : "MISMATCH", match ? "" : "");
    if (!match) {
      printf("  ours RESULT %s\n  ref  RESULT %s\n", res_ours, res_ref);
      failed++;
    }
    if (ratio <= 1.5) within++;
    if (ratio < 1.0) faster++;
    logsum += log(ratio);
    counted++;
  }

  if (counted) {
    double geo = exp(logsum / counted);
    printf("\ngeomean ratio (ours/lua5.4): %.2fx\n", geo);
    printf("within 1.5x: %d/%d   faster than lua5.4: %d/%d\n", within, counted, faster, counted);
  }
  if (failed) printf("%d benchmark(s) failed or mismatched\n", failed);
  return failed ? 1 : 0;
}

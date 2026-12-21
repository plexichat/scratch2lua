/* bench/lua/bench.c - run the Lua benchmark suite under two engines and report ratios.
 *
 * Each benchmark script self-times its workload with os.clock() and prints
 *   TIME <seconds>
 *   RESULT <checksum>
 * The driver runs every script under both engines, discards a warmup run,
 * takes the best and the median of the measured runs, checks that the
 * checksums agree, and prints a ratio table (or JSON lines with --json).
 *
 * Usage:
 *   bench [--ours "<cmd prefix>"] [--ref "<cmd prefix>"] [--runs N]
 *         [--warmup N] [--filter REGEX] [--only name[,name...]] [--list]
 *         [--scale name=N] [--json] [--quiet] [--verbose] [--dir DIR]
 *
 * The command prefix is everything before the script path, e.g.
 *   --ours "c/bin/slc.exe exec"   --ref "C:/lua/lua.exe"
 *
 * Scripts read their scale from arg[1], so the driver appends it to the
 * command line. A script that ignores the argument falls back to its own
 * default, which is the same number the driver passes.
 */
#define _CRT_SECURE_NO_WARNINGS
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

#ifdef _WIN32
#include <windows.h>
#define popen _popen
#define pclose _pclose
#else
#include <unistd.h>
#endif

#if defined(__x86_64__) || defined(__i386__)
#include <cpuid.h>
#define HAVE_CPUID 1
#endif

#ifndef BENCH_CFLAGS
#define BENCH_CFLAGS ""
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
  { "hash",          "hash.lua",          "400000" },
  { "closures",      "closures.lua",      "1000000" },
  { "methods",       "methods.lua",       "1200000" },
  { "varargs",       "varargs.lua",       "600000" },
  { "format",        "format.lua",        "100000" },
  { "sort",          "sort.lua",          "150000" },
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

/* ---------------- tiny regex ----------------
 * POSIX-ish subset: literals, '.', '*', '+', '?', '[...]' with ranges and
 * negation, '^', '$', '|', '()' and backslash escapes. Parsed to an AST,
 * emitted as a Thompson program, and run with backtracking. Enough for
 * --filter. */

enum {
  RX_CHAR = 1, RX_ANY, RX_CLASS, RX_BOL, RX_EOL, RX_EMPTY,
  RX_CAT, RX_ALT, RX_STAR, RX_PLUS, RX_OPT,
  RX_SPLIT, RX_JMP, RX_MATCH
};

typedef struct RxNode RxNode;
struct RxNode {
  int op;
  int ch;
  unsigned char cls[32];
  RxNode *a, *b;
};

typedef struct {
  int op, ch, x, y;
  unsigned char cls[32];
} RxIns;

typedef struct {
  RxIns *ins;
  int n, cap;
} RxProg;

typedef struct {
  const char *p;
  RxNode *nodes;
  int nnodes, capnodes;
  int err;
} RxParse;

static void *xrealloc(void *p, size_t n) {
  void *q = realloc(p, n);
  if (!q) {
    fprintf(stderr, "bench: out of memory\n");
    exit(2);
  }
  return q;
}

static RxNode *rx_node(RxParse *P, int op) {
  if (P->nnodes >= P->capnodes) {
    P->capnodes = P->capnodes ? P->capnodes * 2 : 32;
    P->nodes = (RxNode *)xrealloc(P->nodes, (size_t)P->capnodes * sizeof(RxNode));
  }
  RxNode *n = &P->nodes[P->nnodes++];
  memset(n, 0, sizeof *n);
  n->op = op;
  return n;
}

static int rx_emit(RxProg *p, int op, int ch, int x, int y) {
  if (p->n >= p->cap) {
    p->cap = p->cap ? p->cap * 2 : 32;
    p->ins = (RxIns *)xrealloc(p->ins, (size_t)p->cap * sizeof(RxIns));
  }
  RxIns *i = &p->ins[p->n];
  memset(i, 0, sizeof *i);
  i->op = op;
  i->ch = ch;
  i->x = x;
  i->y = y;
  return p->n++;
}

static void rx_emit_node(RxProg *p, RxNode *n) {
  switch (n->op) {
    case RX_CHAR:
      rx_emit(p, RX_CHAR, n->ch, 0, 0);
      break;
    case RX_ANY:
      rx_emit(p, RX_ANY, 0, 0, 0);
      break;
    case RX_CLASS: {
      int pc = rx_emit(p, RX_CLASS, 0, 0, 0);
      memcpy(p->ins[pc].cls, n->cls, 32);
      break;
    }
    case RX_BOL:
      rx_emit(p, RX_BOL, 0, 0, 0);
      break;
    case RX_EOL:
      rx_emit(p, RX_EOL, 0, 0, 0);
      break;
    case RX_EMPTY:
      break;
    case RX_CAT:
      rx_emit_node(p, n->a);
      rx_emit_node(p, n->b);
      break;
    case RX_ALT: {
      int s = rx_emit(p, RX_SPLIT, 0, 0, 0);
      p->ins[s].x = p->n;
      rx_emit_node(p, n->a);
      int j = rx_emit(p, RX_JMP, 0, 0, 0);
      p->ins[s].y = p->n;
      rx_emit_node(p, n->b);
      p->ins[j].x = p->n;
      break;
    }
    case RX_STAR: {
      int s = rx_emit(p, RX_SPLIT, 0, 0, 0);
      p->ins[s].x = p->n;
      rx_emit_node(p, n->a);
      rx_emit(p, RX_JMP, 0, s, 0);
      p->ins[s].y = p->n;
      break;
    }
    case RX_PLUS: {
      int start = p->n;
      rx_emit_node(p, n->a);
      int s = rx_emit(p, RX_SPLIT, 0, start, 0);
      p->ins[s].y = p->n;
      break;
    }
    case RX_OPT: {
      int s = rx_emit(p, RX_SPLIT, 0, 0, 0);
      p->ins[s].x = p->n;
      rx_emit_node(p, n->a);
      p->ins[s].y = p->n;
      break;
    }
    default:
      break;
  }
}

static int rx_escape(RxParse *P) {
  int c = (unsigned char)*P->p;
  if (!c) return '\\';
  P->p++;
  switch (c) {
    case 'n': return '\n';
    case 't': return '\t';
    case 'r': return '\r';
    default: return c;
  }
}

static RxNode *rx_parse_alt(RxParse *P);

static RxNode *rx_parse_atom(RxParse *P) {
  int c = (unsigned char)*P->p;
  switch (c) {
    case 0:
    case ')':
    case '|':
      return rx_node(P, RX_EMPTY); /* empty: matches nothing */
    case '(': {
      P->p++;
      RxNode *n = rx_parse_alt(P);
      if (*P->p == ')') P->p++;
      else P->err = 1;
      return n;
    }
    case '.':
      P->p++;
      return rx_node(P, RX_ANY);
    case '^':
      P->p++;
      return rx_node(P, RX_BOL);
    case '$':
      P->p++;
      return rx_node(P, RX_EOL);
    case '[': {
      unsigned char cls[32];
      memset(cls, 0, sizeof cls);
      int neg = 0;
      P->p++;
      if (*P->p == '^') {
        neg = 1;
        P->p++;
      }
      int first = 1;
      while (*P->p && (*P->p != ']' || first)) {
        first = 0;
        int lo = (unsigned char)*P->p++;
        if (lo == '\\' && *P->p) lo = rx_escape(P);
        if (*P->p == '-' && P->p[1] && P->p[1] != ']') {
          P->p++;
          int hi = (unsigned char)*P->p++;
          if (hi == '\\' && *P->p) hi = rx_escape(P);
          for (int k = lo; k <= hi; k++) cls[k >> 3] |= (unsigned char)(1u << (k & 7));
        } else {
          cls[lo >> 3] |= (unsigned char)(1u << (lo & 7));
        }
      }
      if (*P->p == ']') P->p++;
      else P->err = 1;
      if (neg)
        for (int k = 0; k < 32; k++) cls[k] = (unsigned char)~cls[k];
      RxNode *n = rx_node(P, RX_CLASS);
      memcpy(n->cls, cls, 32);
      return n;
    }
    case '\\':
      P->p++;
      {
        RxNode *n = rx_node(P, RX_CHAR);
        n->ch = rx_escape(P);
        return n;
      }
    default: {
      RxNode *n = rx_node(P, RX_CHAR);
      n->ch = c;
      P->p++;
      return n;
    }
  }
}

static RxNode *rx_parse_rep(RxParse *P) {
  RxNode *n = rx_parse_atom(P);
  for (;;) {
    int c = (unsigned char)*P->p;
    if (c == '*') {
      P->p++;
      RxNode *s = rx_node(P, RX_STAR);
      s->a = n;
      n = s;
    } else if (c == '+') {
      P->p++;
      RxNode *s = rx_node(P, RX_PLUS);
      s->a = n;
      n = s;
    } else if (c == '?') {
      P->p++;
      RxNode *s = rx_node(P, RX_OPT);
      s->a = n;
      n = s;
    } else {
      return n;
    }
  }
}

static RxNode *rx_parse_cat(RxParse *P) {
  RxNode *n = rx_parse_rep(P);
  for (;;) {
    int c = (unsigned char)*P->p;
    if (!c || c == ')' || c == '|') return n;
    RxNode *g = rx_parse_rep(P);
    RxNode *cat = rx_node(P, RX_CAT);
    cat->a = n;
    cat->b = g;
    n = cat;
  }
}

static RxNode *rx_parse_alt(RxParse *P) {
  RxNode *n = rx_parse_cat(P);
  while (*P->p == '|') {
    P->p++;
    RxNode *g = rx_parse_cat(P);
    RxNode *alt = rx_node(P, RX_ALT);
    alt->a = n;
    alt->b = g;
    n = alt;
  }
  return n;
}

static int rx_run(const RxProg *p, int pc, const char *s, const char *start) {
  for (;;) {
    const RxIns *i = &p->ins[pc];
    switch (i->op) {
      case RX_CHAR:
        if (*s != (char)i->ch) return 0;
        s++;
        pc++;
        break;
      case RX_ANY:
        if (!*s) return 0;
        s++;
        pc++;
        break;
      case RX_CLASS: {
        unsigned char c = (unsigned char)*s;
        if (!c || !(i->cls[c >> 3] & (1u << (c & 7)))) return 0;
        s++;
        pc++;
        break;
      }
      case RX_BOL:
        if (s != start) return 0;
        pc++;
        break;
      case RX_EOL:
        if (*s) return 0;
        pc++;
        break;
      case RX_JMP:
        pc = i->x;
        break;
      case RX_SPLIT:
        if (rx_run(p, i->x, s, start)) return 1;
        pc = i->y;
        break;
      case RX_MATCH:
        return 1;
      default:
        return 0;
    }
  }
}

static int rx_match(const RxProg *p, const char *text) {
  for (const char *s = text;; s++) {
    if (rx_run(p, 0, s, text)) return 1;
    if (!*s) return 0;
  }
}

static int rx_compile(const char *pattern, RxProg *p) {
  RxParse P;
  memset(&P, 0, sizeof P);
  memset(p, 0, sizeof *p);
  P.p = pattern;
  RxNode *root = rx_parse_alt(&P);
  int ok = !P.err && *P.p == 0;
  if (ok) {
    rx_emit_node(p, root);
    rx_emit(p, RX_MATCH, 0, 0, 0);
  } else {
    free(p->ins);
    memset(p, 0, sizeof *p);
  }
  free(P.nodes);
  return ok;
}

/* ---------------- process capture ---------------- */

typedef struct {
  double time;
  char result[128];
  int ok;
  char diag[256];
} RunResult;

/* Run one command line, capture stdout+stderr, parse TIME and RESULT. */
static RunResult run_capture(const char *cmd) {
  RunResult r;
  memset(&r, 0, sizeof r);
  r.time = -1;

  char full[4600];
  snprintf(full, sizeof full, "%s 2>&1", cmd);
  FILE *p = popen(full, "r");
  if (!p) return r;

  char line[1024];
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
    } else {
      size_t n = strlen(line);
      while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
      if (n) {
        size_t used = strlen(r.diag);
        size_t keep = sizeof r.diag - used - 2;
        if (n > keep) n = keep;
        if (n) {
          if (used) r.diag[used++] = ' ';
          memcpy(r.diag + used, line, n);
          r.diag[used + n] = 0;
        }
      }
    }
  }
  int rc = pclose(p);
  if (rc != 0) {
    r.ok = 0;
    if (!r.diag[0]) snprintf(r.diag, sizeof r.diag, "exit status %d", rc);
  }
  return r;
}

/* ---------------- case selection ---------------- */

/* --only takes a comma-separated list of exact names. */
static int wants_name(const char *only, const char *name) {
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

/* ---------------- stats ---------------- */

static int cmp_double(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return (x < y) ? -1 : (x > y) ? 1 : 0;
}

static double samples_best(const double *v, int n) {
  double best = v[0];
  for (int i = 1; i < n; i++)
    if (v[i] < best) best = v[i];
  return best;
}

static double samples_median(const double *v, int n) {
  double *tmp = (double *)xrealloc(NULL, (size_t)n * sizeof(double));
  memcpy(tmp, v, (size_t)n * sizeof(double));
  qsort(tmp, (size_t)n, sizeof(double), cmp_double);
  double m = (n & 1) ? tmp[n / 2] : 0.5 * (tmp[n / 2 - 1] + tmp[n / 2]);
  free(tmp);
  return m;
}

/* ---------------- machine info ---------------- */

static void cpu_brand(char *out, size_t n) {
  out[0] = 0;
#ifdef HAVE_CPUID
  unsigned int eax, ebx, ecx, edx;
  if (__get_cpuid(0x80000000u, &eax, &ebx, &ecx, &edx) && eax >= 0x80000004u) {
    unsigned int r[12];
    for (int i = 0; i < 3; i++)
      __get_cpuid(0x80000002u + (unsigned)i, &r[i * 4], &r[i * 4 + 1], &r[i * 4 + 2], &r[i * 4 + 3]);
    char buf[49];
    memcpy(buf, r, 48);
    buf[48] = 0;
    const char *s = buf;
    while (*s == ' ') s++;
    snprintf(out, n, "%s", s);
    size_t len = strlen(out);
    while (len && out[len - 1] == ' ') out[--len] = 0;
    if (out[0]) return;
  }
#endif
  const char *id = getenv("PROCESSOR_IDENTIFIER");
  snprintf(out, n, "%s", id ? id : "unknown");
}

static int logical_cpus(void) {
#ifdef _WIN32
  SYSTEM_INFO si;
  GetSystemInfo(&si);
  return (int)si.dwNumberOfProcessors;
#else
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  return n > 0 ? (int)n : 1;
#endif
}

static const char *compiler_name(void) {
#ifdef __clang__
  return "clang " __clang_version__;
#elif defined(__GNUC__)
  return "gcc " __VERSION__;
#else
  return "unknown compiler";
#endif
}

/* ---------------- output helpers ---------------- */

static void json_string(const char *s) {
  putchar('"');
  for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
    switch (*p) {
      case '"': fputs("\\\"", stdout); break;
      case '\\': fputs("\\\\", stdout); break;
      case '\n': fputs("\\n", stdout); break;
      case '\r': fputs("\\r", stdout); break;
      case '\t': fputs("\\t", stdout); break;
      default:
        if (*p < 0x20) printf("\\u%04x", *p);
        else putchar(*p);
    }
  }
  putchar('"');
}

static void json_key(const char *k) {
  json_string(k);
  putchar(':');
}

static void json_num(double v) {
  if (!isfinite(v)) {
    fputs("null", stdout);
    return;
  }
  printf("%.6f", v);
}

/* ---------------- main ---------------- */

int main(int argc, char **argv) {
  const char *ours = "c/bin/slc.exe exec";
  const char *ref = "lua";
  int runs = 3;
  int warmup = 1;
  const char *only = NULL;
  const char *filter = NULL;
  int quiet = 0, verbose = 0, json = 0;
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
    else if (strcmp(argv[i], "--warmup") == 0 && i + 1 < argc) warmup = atoi(argv[++i]);
    else if (strcmp(argv[i], "--only") == 0 && i + 1 < argc) only = argv[++i];
    else if (strcmp(argv[i], "--filter") == 0 && i + 1 < argc) filter = argv[++i];
    else if (strcmp(argv[i], "--scale") == 0 && i + 1 < argc) {
      char *eq = strchr(argv[i + 1], '=');
      if (eq) {
        *eq = 0;
        scale_name = argv[i + 1];
        scale_override = eq + 1;
      }
      i++;
    } else if (strcmp(argv[i], "--dir") == 0 && i + 1 < argc) script_dir = argv[++i];
    else if (strcmp(argv[i], "--quiet") == 0) quiet = 1;
    else if (strcmp(argv[i], "--verbose") == 0) verbose = 1;
    else if (strcmp(argv[i], "--json") == 0) json = 1;
    else if (strcmp(argv[i], "--list") == 0) {
      for (int b = 0; b < NBENCH; b++) printf("%s\n", benches[b].name);
      return 0;
    } else {
      fprintf(stderr, "unknown argument: %s\n", argv[i]);
      return 2;
    }
  }
  if (runs < 1) runs = 1;
  if (warmup < 0) warmup = 0;

  RxProg rx;
  int have_filter = 0;
  if (filter) {
    if (!rx_compile(filter, &rx)) {
      fprintf(stderr, "bad --filter regex: %s\n", filter);
      return 2;
    }
    have_filter = 1;
  }

  static char ours_n[1024], ref_n[1024], dir_n[1024];
  norm_path(ours, ours_n, sizeof ours_n);
  norm_path(ref, ref_n, sizeof ref_n);
  norm_path(script_dir, dir_n, sizeof dir_n);
  ours = ours_n;
  ref = ref_n;
  script_dir = dir_n;

  char ours_cmd[4096], ref_cmd[4096];
  snprintf(ours_cmd, sizeof ours_cmd, "%s \"%s/<case>.lua\" <scale>", ours, script_dir);
  snprintf(ref_cmd, sizeof ref_cmd, "%s \"%s/<case>.lua\" <scale>", ref, script_dir);

  char cpu[128];
  cpu_brand(cpu, sizeof cpu);

  if (json) {
    fputs("{\"type\":\"header\",", stdout);
    json_key("machine");
    char machine[64];
    snprintf(machine, sizeof machine, "%s %s, %d logical CPUs",
#ifdef _WIN32
             "Windows",
#else
             "Unix",
#endif
             sizeof(void *) == 8 ? "x86_64" : "x86", logical_cpus());
    json_string(machine);
    putchar(',');
    json_key("cpu");
    json_string(cpu);
    putchar(',');
    json_key("driver");
    json_string(compiler_name());
    putchar(',');
    json_key("driver_flags");
    json_string(BENCH_CFLAGS);
    putchar(',');
    json_key("ours_cmd");
    json_string(ours_cmd);
    putchar(',');
    json_key("ref_cmd");
    json_string(ref_cmd);
    putchar(',');
    json_key("runs");
    printf("%d,", runs);
    json_key("warmup");
    printf("%d,", warmup);
    json_key("filter");
    if (filter) json_string(filter);
    else fputs("null", stdout);
    fputs("}\n", stdout);
  } else if (!quiet) {
    printf("machine:  %s %s, %d logical CPUs\n",
#ifdef _WIN32
           "Windows",
#else
           "Unix",
#endif
           sizeof(void *) == 8 ? "x86_64" : "x86", logical_cpus());
    printf("cpu:      %s\n", cpu);
    printf("driver:   %s\n", compiler_name());
    if (BENCH_CFLAGS[0]) printf("flags:    %s\n", BENCH_CFLAGS);
    printf("ours cmd: %s\n", ours_cmd);
    printf("ref  cmd: %s\n", ref_cmd);
    printf("runs:     %d measured, %d warmup (discarded); best and median\n", runs, warmup);
    if (filter) printf("filter:   %s\n", filter);
    printf("\n");
  }

  if (!json && !quiet) {
    printf("%-14s %10s %10s %8s | %10s %10s %8s | %s\n",
           "benchmark", "ours(best)", "ref(best)", "ratio",
           "ours(med)", "ref(med)", "ratio", "result");
    printf("%-14s %10s %10s %8s | %10s %10s %8s | %s\n",
           "--------------", "----------", "----------", "--------",
           "----------", "----------", "--------", "------");
  }

  double logsum = 0;
  int counted = 0, within = 0, faster = 0, failed = 0, selected = 0;

  for (int b = 0; b < NBENCH; b++) {
    if (only && !wants_name(only, benches[b].name)) continue;
    if (have_filter && !rx_match(&rx, benches[b].name)) continue;
    selected++;

    const char *scale = benches[b].scale;
    if (scale_name && strcmp(scale_name, benches[b].name) == 0) scale = scale_override;

    char cmd[4096];
    double *t_ours = (double *)xrealloc(NULL, (size_t)runs * sizeof(double));
    double *t_ref = (double *)xrealloc(NULL, (size_t)runs * sizeof(double));
    int n_ours = 0, n_ref = 0;
    char res_ours[128] = "", res_ref[128] = "";
    int stable_ours = 1, stable_ref = 1;
    int case_failed = 0;
    char diag[256] = "";

    /* Warmup: run both engines once and throw the numbers away. */
    for (int w = 0; w < warmup && !case_failed; w++) {
      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ours, script_dir, benches[b].file, scale);
      if (verbose) printf("# %s\n", cmd);
      RunResult r = run_capture(cmd);
      if (!r.ok) {
        case_failed = 1;
        snprintf(diag, sizeof diag, "%s", r.diag);
        break;
      }
      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ref, script_dir, benches[b].file, scale);
      if (verbose) printf("# %s\n", cmd);
      r = run_capture(cmd);
      if (!r.ok) {
        case_failed = 1;
        snprintf(diag, sizeof diag, "%s", r.diag);
        break;
      }
    }

    for (int k = 0; k < runs && !case_failed; k++) {
      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ours, script_dir, benches[b].file, scale);
      if (verbose) printf("# %s\n", cmd);
      RunResult r = run_capture(cmd);
      if (!r.ok) {
        case_failed = 1;
        snprintf(diag, sizeof diag, "%s", r.diag);
        break;
      }
      if (n_ours == 0) strcpy(res_ours, r.result);
      else if (strcmp(res_ours, r.result) != 0) stable_ours = 0;
      t_ours[n_ours++] = r.time;

      snprintf(cmd, sizeof cmd, "%s \"%s/%s\" %s", ref, script_dir, benches[b].file, scale);
      if (verbose) printf("# %s\n", cmd);
      r = run_capture(cmd);
      if (!r.ok) {
        case_failed = 1;
        snprintf(diag, sizeof diag, "%s", r.diag);
        break;
      }
      if (n_ref == 0) strcpy(res_ref, r.result);
      else if (strcmp(res_ref, r.result) != 0) stable_ref = 0;
      t_ref[n_ref++] = r.time;
    }

    if (case_failed || n_ours == 0 || n_ref == 0) {
      failed++;
      if (json) {
        fputs("{\"type\":\"case\",", stdout);
        json_key("name");
        json_string(benches[b].name);
        putchar(',');
        json_key("scale");
        json_string(scale);
        putchar(',');
        json_key("ok");
        fputs("false,", stdout);
        json_key("error");
        json_string(diag[0] ? diag : "engine failed");
        fputs("}\n", stdout);
      } else {
        printf("%-14s %10s %10s %8s | %10s %10s %8s | FAILED\n",
               benches[b].name, "-", "-", "-", "-", "-", "-");
        if (diag[0]) printf("  %s\n", diag);
      }
      free(t_ours);
      free(t_ref);
      continue;
    }

    double best_ours = samples_best(t_ours, n_ours);
    double best_ref = samples_best(t_ref, n_ref);
    double med_ours = samples_median(t_ours, n_ours);
    double med_ref = samples_median(t_ref, n_ref);
    double ratio = best_ref > 0 ? best_ours / best_ref : 0;
    double ratio_med = med_ref > 0 ? med_ours / med_ref : 0;
    int ratio_valid = best_ref > 0 && med_ref > 0;
    int match = strcmp(res_ours, res_ref) == 0;
    int ok = match && stable_ours && stable_ref;

    if (!ok) failed++;
    if (ratio_valid && ratio <= 1.5) within++;
    if (ratio_valid && ratio < 1.0) faster++;
    if (ratio_valid) {
      logsum += log(ratio);
      counted++;
    }

    if (json) {
      fputs("{\"type\":\"case\",", stdout);
      json_key("name");
      json_string(benches[b].name);
      putchar(',');
      json_key("scale");
      json_string(scale);
      putchar(',');
      json_key("ours");
      json_num(best_ours);
      putchar(',');
      json_key("ref");
      json_num(best_ref);
      putchar(',');
      json_key("ratio");
      if (ratio_valid) json_num(ratio);
      else fputs("null", stdout);
      putchar(',');
      json_key("ours_median");
      json_num(med_ours);
      putchar(',');
      json_key("ref_median");
      json_num(med_ref);
      putchar(',');
      json_key("ratio_median");
      if (ratio_valid) json_num(ratio_med);
      else fputs("null", stdout);
      putchar(',');
      json_key("checksum");
      json_string(res_ours);
      putchar(',');
      json_key("checksum_match");
      fputs(match ? "true," : "false,", stdout);
      json_key("stable");
      fputs((stable_ours && stable_ref) ? "true," : "false,", stdout);
      json_key("ok");
      fputs(ok ? "true" : "false", stdout);
      fputs("}\n", stdout);
    } else {
      char rb[16], rm[16];
      if (ratio_valid) {
        snprintf(rb, sizeof rb, "%7.2fx", ratio);
        snprintf(rm, sizeof rm, "%7.2fx", ratio_med);
      } else {
        snprintf(rb, sizeof rb, "%8s", "-");
        snprintf(rm, sizeof rm, "%8s", "-");
      }
      printf("%-14s %10.3f %10.3f %s | %10.3f %10.3f %s | %s%s\n",
             benches[b].name, best_ours, best_ref, rb, med_ours, med_ref, rm,
             match ? "ok" : "MISMATCH",
             (stable_ours && stable_ref) ? "" : " (unstable)");
      if (!match) {
        printf("  ours RESULT %s\n  ref  RESULT %s\n", res_ours, res_ref);
      }
    }
    free(t_ours);
    free(t_ref);
  }

  if (selected == 0) {
    fprintf(stderr, "no benchmarks matched\n");
    if (have_filter) free(rx.ins);
    return 2;
  }

  double geo = counted ? exp(logsum / counted) : 0;
  if (json) {
    fputs("{\"type\":\"summary\",", stdout);
    json_key("cases");
    printf("%d,", selected);
    json_key("ok");
    printf("%d,", selected - failed);
    json_key("failed");
    printf("%d,", failed);
    json_key("geomean_ratio");
    if (counted) json_num(geo);
    else fputs("null", stdout);
    putchar(',');
    json_key("within_1_5x");
    printf("%d,", within);
    json_key("faster");
    printf("%d", faster);
    fputs("}\n", stdout);
  } else {
    if (counted) {
      printf("\ngeomean ratio (ours/lua5.4): %.2fx\n", geo);
      printf("within 1.5x: %d/%d   faster than lua5.4: %d/%d\n", within, counted, faster, counted);
    }
    if (failed) printf("%d of %d benchmark(s) failed or mismatched\n", failed, selected);
  }

  if (have_filter) free(rx.ins);
  return failed ? 1 : 0;
}

#include "lua.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <unistd.h>
#endif

typedef struct Cli {
  VM *vm;
  int argc;
  char **argv;
  const char *command;
  const char *script;
  int script_index;
  char **script_args;
  int nscript_args;
  char *extra_path;
  const char *frames;
  const char *seed;
  const char *trace;
  int realtime;
  int quiet;
  int keep;
} Cli;

static void append_path(char **dst, const char *dir) {
  size_t dlen = strlen(dir);
  char *piece = (char *)malloc(dlen * 2 + 16);
  if (!piece) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  snprintf(piece, dlen * 2 + 16, "%s/?.lua;%s/?/init.lua;", dir, dir);
  if (*dst) {
    size_t a = strlen(*dst);
    size_t b = strlen(piece);
    char *n = (char *)realloc(*dst, a + b + 1);
    if (!n) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    memcpy(n + a, piece, b + 1);
    *dst = n;
  } else {
    *dst = piece;
    return;
  }
  free(piece);
}

static void find_exepath(VM *vm) {
  char buf[4096];
#ifdef _WIN32
  DWORD n = GetModuleFileNameA(NULL, buf, sizeof(buf));
  if (n == 0 || n >= sizeof(buf)) return;
#else
  ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (n <= 0) return;
  buf[n] = '\0';
#endif
  vm->exepath = (char *)malloc(strlen(buf) + 1);
  if (!vm->exepath) return;
  strcpy(vm->exepath, buf);
}

static void make_arg_table(lua_State *L, const char *script, char **args, int nargs) {
  Table *t = table_new(L->vm);
  if (script) table_set(L, t, tv_int(0), tv_str(ts_newz(L->vm, script)));
  for (int i = 0; i < nargs; i++)
    table_set(L, t, tv_int(i + 1), tv_str(ts_newz(L->vm, args[i])));
  table_setstr(L->vm, L->vm->globals, "arg", tv_table(t));
}

int slc_run_script(lua_State *L, const char *path, char **args, int nargs) {
  TValue fn;
  char err[1024];
  if (strcmp(path, "-") == 0) {
    Buf b;
    buf_init(&b, L->vm);
    char tmp[4096];
    size_t n;
    while ((n = fread(tmp, 1, sizeof(tmp), stdin)) > 0) buf_add(&b, tmp, n);
    int r = luaL_loadbufferx(L, b.b, b.len, "=stdin", &fn, err, sizeof(err));
    buf_free(&b);
    if (r != 0) {
      fprintf(stderr, "slc: %s\n", err);
      return 1;
    }
  } else {
    if (luaL_loadfilex(L, path, &fn, err, sizeof(err)) != 0) {
      fprintf(stderr, "slc: %s\n", err);
      return 1;
    }
  }
  make_arg_table(L, path, args, nargs);
  int base = L->tstop;
  for (int i = 0; i < nargs; i++) lua_ts_push(L, tv_str(ts_newz(L->vm, args[i])));
  int r = lua_protected_call(L, fn, L->ts + base, nargs, base);
  if (r != 0) {
    TValue e = L->errval;
    if (e.tt == TV_STR) fprintf(stderr, "slc: %s\n", vstr(e)->data);
    else fprintf(stderr, "slc: (error object is a %s value)\n", v_typename(e));
    return 1;
  }
  return 0;
}

static int check_script(lua_State *L, const char *path) {
  TValue fn;
  char err[1024];
  if (luaL_loadfilex(L, path, &fn, err, sizeof(err)) != 0) {
    fprintf(stderr, "slc: %s\n", err);
    return 1;
  }
  return 0;
}

static void print_results(lua_State *L, int base, int n) {
  for (int i = 0; i < n; i++) {
    TValue v = L->ts[base + i];
    TString *s;
    int save = L->tstop;
    s = v_tostring(L, v);
    L->tstop = save;
    if (i) fputc('\t', stdout);
    fwrite(s->data, 1, s->len, stdout);
  }
  if (n > 0) fputc('\n', stdout);
  fflush(stdout);
}

static char *read_stdin_line(void) {
  size_t cap = 256, len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) return NULL;
  for (;;) {
    if (!fgets(buf + len, (int)(cap - len), stdin)) {
      if (len == 0) { free(buf); return NULL; }
      break;
    }
    len += strlen(buf + len);
    if (len > 0 && buf[len - 1] == '\n') break;
    if (len + 1 < cap) continue;
    cap *= 2;
    char *nb = (char *)realloc(buf, cap);
    if (!nb) { free(buf); return NULL; }
    buf = nb;
  }
  return buf;
}

static int repl(lua_State *L) {
  Buf source;
  buf_init(&source, L->vm);
  fprintf(stderr, "slc %s (Lua 5.4)  type Lua statements, Ctrl-D to exit\n", SLC_VERSION);
  for (;;) {
    char *line = read_stdin_line();
    if (!line) break;
    size_t n = strlen(line);
    buf_add(&source, line, n);
    free(line);
    TValue fn;
    char err[1024];
    if (luaL_loadbufferx(L, source.b, source.len, "=stdin", &fn, err, sizeof(err)) != 0) {
      if (strstr(err, "<eof>")) continue;
      fprintf(stderr, "slc: %s\n", err);
      source.len = 0;
      continue;
    }
    int base = L->tstop;
    int r = lua_protected_call(L, fn, NULL, 0, base);
    if (r != 0) {
      TValue e = L->errval;
      if (e.tt == TV_STR) fprintf(stderr, "slc: %s\n", vstr(e)->data);
      else fprintf(stderr, "slc: (error object is a %s value)\n", v_typename(e));
    } else {
      print_results(L, base, L->tstop - base);
      lua_pop_to(L, base);
    }
    source.len = 0;
  }
  buf_free(&source);
  return 0;
}
static int cli_entry(void *arg) {
  Cli *cli = (Cli *)arg;
  lua_State *L = cli->vm->mainthread;
  if (strcmp(cli->command, "version") == 0) {
    printf("slc %s (Lua 5.4)\n", SLC_VERSION);
    return 0;
  }
  if (strcmp(cli->command, "check") == 0) {
    if (!cli->script) {
      fprintf(stderr, "slc: check: missing file\n");
      return 1;
    }
    return check_script(L, cli->script);
  }
  if (strcmp(cli->command, "repl") == 0) return repl(L);
  if (strcmp(cli->command, "exec") == 0 || strcmp(cli->command, "run") == 0) {
    if (!cli->script) {
      fprintf(stderr, "slc: %s: missing file\n", cli->command);
      return 1;
    }
    if (strcmp(cli->command, "run") == 0) {
      if (cli->frames) slc_setenv("S2L_FRAMES", cli->frames);
      if (cli->seed) slc_setenv("S2L_SEED", cli->seed);
      if (cli->trace) {
        slc_setenv("S2L_TRACE", "1");
        if (freopen(cli->trace, "wb", stdout) == NULL) {
          fprintf(stderr, "slc: cannot write trace file %s\n", cli->trace);
          return 1;
        }
      }
      if (cli->realtime) slc_setenv("S2L_REALTIME", "1");
      if (cli->quiet) slc_setenv("S2L_QUIET", "1");
      if (slc_is_sb3(cli->script))
        return slc_run_sb3(cli->vm, cli->script, cli->script_args, cli->nscript_args, cli->keep);
    }
    return slc_run_script(L, cli->script, cli->script_args, cli->nscript_args);
  }
  fprintf(stderr, "slc: unknown command '%s'\n", cli->command);
  return 1;
}

static void usage(void) {
  fprintf(stderr,
          "usage: slc <command> [options]\n"
          "  slc exec file.lua [args...]\n"
          "  slc run main.lua [--frames N] [--seed S] [--trace FILE] [--realtime] [--quiet]\n"
          "  slc check file.lua\n"
          "  slc repl\n"
          "  slc version\n"
          "  -I dir    add a module search directory\n");
}

static const char *opt_value(int *i, int argc, char **argv, const char *arg, const char *name) {
  size_t nl = strlen(name);
  if (strncmp(arg, name, nl) == 0 && arg[nl] == '=') return arg + nl + 1;
  if (strcmp(arg, name) == 0) {
    if (*i + 1 >= argc) return NULL;
    return argv[++(*i)];
  }
  return NULL;
}

int main(int argc, char **argv) {
  Cli cli;
  memset(&cli, 0, sizeof(cli));
  int i = 1;
  while (i < argc) {
    if (strcmp(argv[i], "-I") == 0) {
      if (i + 1 >= argc) { usage(); return 1; }
      append_path(&cli.extra_path, argv[i + 1]);
      i += 2;
    } else if (strncmp(argv[i], "-I", 2) == 0 && argv[i][2]) {
      append_path(&cli.extra_path, argv[i] + 2);
      i++;
    } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
      usage();
      return 0;
    } else {
      break;
    }
  }
  if (i >= argc) {
    usage();
    return 1;
  }
  cli.command = argv[i++];
  if (strcmp(cli.command, "version") == 0) {
    printf("slc %s (Lua 5.4)\n", SLC_VERSION);
    return 0;
  }
  if (strcmp(cli.command, "repl") == 0) {
    /* handled after VM setup */
  } else {
    if (i >= argc) {
      fprintf(stderr, "slc: %s: missing file\n", cli.command);
      return 1;
    }
    cli.script = argv[i++];
    cli.script_index = i;
  }
  if (strcmp(cli.command, "run") == 0) {
    int j = i;
    while (j < argc) {
      const char *v;
      if ((v = opt_value(&j, argc, argv, argv[j], "--frames")) != NULL) cli.frames = v;
      else if ((v = opt_value(&j, argc, argv, argv[j], "--seed")) != NULL) cli.seed = v;
      else if ((v = opt_value(&j, argc, argv, argv[j], "--trace")) != NULL) cli.trace = v;
      else if (strcmp(argv[j], "--realtime") == 0) cli.realtime = 1;
      else if (strcmp(argv[j], "--quiet") == 0) cli.quiet = 1;
      else if (strcmp(argv[j], "--keep") == 0) cli.keep = 1;
      else break;
      j++;
    }
    cli.script_args = argv + j;
    cli.nscript_args = argc - j;
  } else if (strcmp(cli.command, "exec") == 0) {
    cli.script_args = argv + i;
    cli.nscript_args = argc - i;
  }

  VM *vm = vm_new(argc, argv);
  vm->extra_path = cli.extra_path;
  find_exepath(vm);
  lua_State *L = vm->mainthread;
  lua_open_base(L);
  lua_open_string(L);
  lua_open_table(L);
  lua_open_math(L);
  lua_open_os(L);
  lua_open_io(L);
  lua_open_coroutine(L);
  lua_open_package(L);
  cli.vm = vm;
  lua_set_main_entry(vm, cli_entry, &cli);
  int code = lua_run_main(vm);
  fflush(stdout);
  fflush(stderr);
  vm_free(vm);
  return code;
}

/* Standalone test host for the Lua compiler module.
 *
 * The production `s2l` host is src/main.c; this binary exists so the compiler
 * can be exercised while its `compile` command is being wired into that host.
 */
#include "lua.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int s2l_register_ast_export(lua_State *L);
int s2l_register_sb3_writer(lua_State *L);

/* ------------------------------------------------------------------------- */
/* Host entry                                                                */
/* ------------------------------------------------------------------------- */
typedef struct Host {
  lua_State *L;
  const char *translator;
  char **args;
  int nargs;
} Host;
static int host_run_script(lua_State *L, const char *path, char **args, int nargs) {
  TValue fn;
  char err[2048];
  if (luaL_loadfilex(L, path, &fn, err, sizeof(err)) != 0) {
    fprintf(stderr, "s2l: %s\n", err);
    return 1;
  }
  Table *argt = table_new(L->vm);
  table_set(L, argt, tv_int(0), tv_str(ts_newz(L->vm, path)));
  for (int i = 0; i < nargs; i++)
    table_set(L, argt, tv_int(i + 1), tv_str(ts_newz(L->vm, args[i])));
  table_setstr(L->vm, L->vm->globals, "arg", tv_table(argt));
  int base = L->tstop;
  for (int i = 0; i < nargs; i++)
    lua_ts_push(L, tv_str(ts_newz(L->vm, args[i])));
  int r = lua_protected_call(L, fn, L->ts + base, nargs, base);
  if (r != 0) {
    TValue e = L->errval;
    if (e.tt == TV_STR) fprintf(stderr, "s2l: %s\n", vstr(e)->data);
    else fprintf(stderr, "s2l: (error object is a %s value)\n", v_typename(e));
    return 1;
  }
  return 0;
}
static int host_entry(void *arg) {
  Host *host = (Host *)arg;
  return host_run_script(host->L, host->translator, host->args, host->nargs);
}
static int file_exists(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return 0;
  fclose(f);
  return 1;
}
static const char *default_translator(void) {
  const char *env = getenv("S2L_TRANSLATOR");
  if (env && *env) return env;
  static const char *candidates[] = {
      "src/lua/compile.lua",
      "../src/lua/compile.lua",
      "c/../src/lua/compile.lua",
  };
  for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++)
    if (file_exists(candidates[i])) return candidates[i];
  return "src/lua/compile.lua";
}
static void usage(void) {
  fprintf(stderr,
          "usage: s2l INPUT.lua -o OUTPUT.sb3 [--assets DIR] "
          "[--translator PATH] [--stats]\n");
}
int main(int argc, char **argv) {
  const char *input = NULL;
  const char *output = NULL;
  const char *assets = NULL;
  const char *translator = NULL;
  int stats = 0;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
      usage();
      return 0;
    } else if (strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "--output") == 0) {
      if (++i >= argc) { usage(); return 2; }
      output = argv[i];
    } else if (strcmp(argv[i], "--assets") == 0) {
      if (++i >= argc) { usage(); return 2; }
      assets = argv[i];
    } else if (strcmp(argv[i], "--translator") == 0) {
      if (++i >= argc) { usage(); return 2; }
      translator = argv[i];
    } else if (strcmp(argv[i], "--stats") == 0) {
      stats = 1;
    } else if (argv[i][0] == '-') {
      fprintf(stderr, "s2l: unknown option '%s'\n", argv[i]);
      usage();
      return 2;
    } else if (!input) {
      input = argv[i];
    } else {
      fprintf(stderr, "s2l: unexpected argument '%s'\n", argv[i]);
      usage();
      return 2;
    }
  }
  if (!input || !output) {
    usage();
    return 2;
  }
  char *script_args[4];
  int nargs = 0;
  script_args[nargs++] = (char *)input;
  script_args[nargs++] = (char *)output;
  if (assets) script_args[nargs++] = (char *)assets;
  if (stats) script_args[nargs++] = "--stats";
  VM *vm = vm_new(argc, argv);
  lua_State *L = vm->mainthread;
  lua_open_base(L);
  lua_open_string(L);
  lua_open_table(L);
  lua_open_math(L);
  lua_open_os(L);
  lua_open_io(L);
  lua_open_coroutine(L);
  lua_open_package(L);
  s2l_register_ast_export(L);
  s2l_register_sb3_writer(L);
  Host host;
  memset(&host, 0, sizeof(host));
  host.L = L;
  host.translator = translator ? translator : default_translator();
  host.args = script_args;
  host.nargs = nargs;
  lua_set_main_entry(vm, host_entry, &host);
  int code = lua_run_main(vm);
  fflush(stdout);
  fflush(stderr);
  vm_free(vm);
  return code;
}

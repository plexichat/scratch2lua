/* s2l -- C command-line entry point for the Scratch <-> Lua toolchain.
 *
 * The translators are being ported from the Python oracle.  This binary
 * provides the shared .sb3 reader, `sb3info`, and the C/Lua `compile`
 * translator; `decompile` and `run` are wired as their C translators land.
 */
#include "common/cJSON.h"
#include "common/miniz.h"
#include "lua.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void usage(FILE *out) {
  fprintf(out,
          "usage: s2l <command> [options]\n"
          "  s2l version\n"
          "  s2l sb3info project.sb3\n"
          "  s2l decompile project.sb3 -o DIR\n"
          "  s2l compile project.lua -o project.sb3\n"
          "  s2l run project.lua|project.sb3 [--frames N] [--trace]\n");
}

static int read_zip_entry(const char *path, const char *entry, char **out,
                          size_t *out_size) {
  mz_zip_archive zip;
  memset(&zip, 0, sizeof(zip));
  if (!mz_zip_reader_init_file(&zip, path, 0)) {
    fprintf(stderr, "s2l: cannot open %s\n", path);
    return 0;
  }
  int index = mz_zip_reader_locate_file(&zip, entry, NULL, 0);
  if (index < 0) {
    fprintf(stderr, "s2l: %s has no %s\n", path, entry);
    mz_zip_reader_end(&zip);
    return 0;
  }
  size_t size = 0;
  void *data = mz_zip_reader_extract_to_heap(&zip, (mz_uint)index, &size, 0);
  mz_zip_reader_end(&zip);
  if (data == NULL) {
    fprintf(stderr, "s2l: cannot extract %s\n", entry);
    return 0;
  }
  *out = (char *)data;
  *out_size = size;
  return 1;
}

static int cmd_sb3info(const char *path) {
  char *json = NULL;
  size_t size = 0;
  if (!read_zip_entry(path, "project.json", &json, &size)) return 1;
  cJSON *root = cJSON_ParseWithLength(json, size);
  free(json);
  if (root == NULL) {
    fprintf(stderr, "s2l: project.json is not valid JSON\n");
    return 1;
  }
  cJSON *targets = cJSON_GetObjectItemCaseSensitive(root, "targets");
  int count = cJSON_GetArraySize(targets);
  printf("{\"targets\":%d,\"names\":[", count);
  for (int i = 0; i < count; i++) {
    cJSON *target = cJSON_GetArrayItem(targets, i);
    cJSON *name = cJSON_GetObjectItemCaseSensitive(target, "name");
    if (i) printf(",");
    printf("%s", cJSON_IsString(name) ? cJSON_GetStringValue(name) : "");
  }
  printf("]}\n");
  cJSON_Delete(root);
  return 0;
}

/* ------------------------------------------------------------------------- */
/* compile: run the Lua translator on the embedded C Lua engine              */
/* ------------------------------------------------------------------------- */
int s2l_register_ast_export(lua_State *L);
int s2l_register_sb3_writer(lua_State *L);

typedef struct CompileHost {
  lua_State *L;
  const char *translator;
  char **args;
  int nargs;
} CompileHost;

static int compile_run_script(lua_State *L, const char *path, char **args, int nargs) {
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

static int compile_entry(void *arg) {
  CompileHost *host = (CompileHost *)arg;
  return compile_run_script(host->L, host->translator, host->args, host->nargs);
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
  };
  for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++)
    if (file_exists(candidates[i])) return candidates[i];
  return "src/lua/compile.lua";
}

static int cmd_compile(int argc, char **argv, const char *input, const char *output,
                       const char *assets, int stats) {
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

  CompileHost host;
  memset(&host, 0, sizeof(host));
  host.L = L;
  host.translator = default_translator();
  host.args = script_args;
  host.nargs = nargs;
  lua_set_main_entry(vm, compile_entry, &host);
  int code = lua_run_main(vm);
  fflush(stdout);
  fflush(stderr);
  vm_free(vm);
  return code;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    usage(stderr);
    return 2;
  }
  const char *command = argv[1];
  if (strcmp(command, "version") == 0) {
    printf("s2l 0.1.0 (C)\n");
    return 0;
  }
  if (strcmp(command, "sb3info") == 0) {
    if (argc < 3) {
      usage(stderr);
      return 2;
    }
    return cmd_sb3info(argv[2]);
  }
  if (strcmp(command, "compile") == 0) {
    const char *input = NULL;
    const char *output = NULL;
    const char *assets = NULL;
    int stats = 0;
    for (int i = 2; i < argc; i++) {
      if (strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "--output") == 0) {
        if (++i >= argc) { usage(stderr); return 2; }
        output = argv[i];
      } else if (strcmp(argv[i], "--assets") == 0) {
        if (++i >= argc) { usage(stderr); return 2; }
        assets = argv[i];
      } else if (strcmp(argv[i], "--stats") == 0) {
        stats = 1;
      } else if (argv[i][0] == '-') {
        fprintf(stderr, "s2l: unknown option '%s'\n", argv[i]);
        return 2;
      } else if (!input) {
        input = argv[i];
      } else {
        fprintf(stderr, "s2l: unexpected argument '%s'\n", argv[i]);
        return 2;
      }
    }
    if (!input || !output) { usage(stderr); return 2; }
    return cmd_compile(argc, argv, input, output, assets, stats);
  }
  if (strcmp(command, "decompile") == 0 || strcmp(command, "run") == 0) {
    fprintf(stderr,
            "s2l: the C %s translator is not linked yet; the Python oracle is "
            "still the reference during the port\n",
            command);
    return 3;
  }
  usage(stderr);
  return 2;
}

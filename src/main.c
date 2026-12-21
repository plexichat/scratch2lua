/* s2l -- C command-line host for the Scratch <-> Lua toolchain.
 *
 * `s2l decompile` reads an .sb3 with the vendored miniz/cJSON code, converts
 * project.json into Lua tables, and runs the Lua translator in src/lua/ on
 * the in-tree C Lua engine (c/src).  No Python is invoked at runtime.
 */
#include "common/cJSON.h"
#include "common/miniz.h"
#include "lua.h"

#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <direct.h>
#include <windows.h>
#define s2l_mkdir_one(path) _mkdir(path)
#else
#include <unistd.h>
#define s2l_mkdir_one(path) mkdir(path, 0777)
#endif

typedef struct Host {
  VM *vm;
  const char *input;
  const char *out_dir;
  int fps;
  int opt;
  int vectorize;
  int stats;
} Host;

static void usage(FILE *out) {
  fprintf(out,
          "usage: s2l <command> [options]\n"
          "  s2l version\n"
          "  s2l sb3info project.sb3\n"
          "  s2l decompile project.sb3 -o DIR [-O 0..3] [--fps 30|60]\n"
          "                 [--vectorize] [--stats]\n"
          "  s2l compile project.lua -o project.sb3\n"
          "  s2l run project.lua|project.sb3 [--frames N] [--trace]\n");
}

static int path_exists(const char *path) {
  struct stat st;
  return stat(path, &st) == 0;
}

static const char *path_basename(const char *path) {
  const char *slash = strrchr(path, '/');
  const char *back = strrchr(path, '\\');
  if (back > slash) slash = back;
  return slash ? slash + 1 : path;
}

static char *path_copy(const char *path) {
  size_t n = strlen(path);
  char *copy = (char *)malloc(n + 1);
  if (!copy) {
    fprintf(stderr, "s2l: out of memory\n");
    exit(1);
  }
  memcpy(copy, path, n + 1);
  return copy;
}

static void ensure_dirs(const char *path) {
  char *tmp = path_copy(path);
  for (char *p = tmp + 1; *p; p++) {
    if (*p == '/' || *p == '\\') {
      char sep = *p;
      *p = '\0';
      if (tmp[0] && !(strlen(tmp) == 2 && tmp[1] == ':')) s2l_mkdir_one(tmp);
      *p = sep;
    }
  }
  if (tmp[0]) s2l_mkdir_one(tmp);
  free(tmp);
}

static void ensure_parent_dirs(const char *path) {
  char *tmp = path_copy(path);
  char *slash = strrchr(tmp, '/');
  char *back = strrchr(tmp, '\\');
  if (back > slash) slash = back;
  if (slash) {
    *slash = '\0';
    if (tmp[0]) ensure_dirs(tmp);
  }
  free(tmp);
}

static int l_write_file(lua_State *L, TValue *args, int nargs) {
  size_t path_len = 0;
  size_t data_len = 0;
  const char *path = lua_checklstring(L, args, nargs, 1, &path_len);
  const char *data = lua_checklstring(L, args, nargs, 2, &data_len);
  (void)path_len;
  ensure_parent_dirs(path);
  if (slc_writefile(path, data, data_len) != 0) {
    lua_ts_push(L, tv_bool(0));
    lua_ts_push(L, tv_str(ts_newz(L->vm, "could not write file")));
    return 2;
  }
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int l_mkdir(lua_State *L, TValue *args, int nargs) {
  size_t len = 0;
  const char *path = lua_checklstring(L, args, nargs, 1, &len);
  (void)len;
  char *copy = path_copy(path);
  ensure_dirs(copy);
  free(copy);
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static TValue json_to_lua(lua_State *L, cJSON *item, Table *order_map) {
  if (item == NULL) return tv_nil();
  switch (item->type) {
    case cJSON_False:
      return tv_bool(0);
    case cJSON_True:
      return tv_bool(1);
    case cJSON_NULL:
      return tv_nil();
    case cJSON_Number: {
      double d = item->valuedouble;
      if (isfinite(d) && d >= (double)INT64_MIN && d <= (double)INT64_MAX &&
          d == trunc(d)) {
        return tv_int((int64_t)d);
      }
      return tv_num(d);
    }
    case cJSON_String:
      return tv_str(ts_new(L->vm, item->valuestring, strlen(item->valuestring)));
    case cJSON_Raw:
      return tv_str(ts_new(L->vm, item->valuestring, strlen(item->valuestring)));
    case cJSON_Array: {
      Table *table = table_new(L->vm);
      int index = 1;
      for (cJSON *child = item->child; child; child = child->next) {
        table_set(L, table, tv_int(index++), json_to_lua(L, child, order_map));
      }
      return tv_table(table);
    }
    case cJSON_Object: {
      Table *table = table_new(L->vm);
      Table *order = table_new(L->vm);
      int index = 1;
      for (cJSON *child = item->child; child; child = child->next) {
        if (!child->string) continue;
        TString *key = ts_newz(L->vm, child->string);
        TValue key_value = tv_str(key);
        TValue value = json_to_lua(L, child, order_map);
        if (!ttisnil(value)) table_set(L, table, key_value, value);
        table_set(L, order, tv_int(index++), key_value);
      }
      table_set(L, order_map, tv_table(table), tv_table(order));
      return tv_table(table);
    }
    default:
      return tv_nil();
  }
}

static int l_gc_stop(lua_State *L, TValue *args, int nargs) {
  (void)args;
  (void)nargs;
  L->vm->threshold = (size_t)-1;
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int l_json_decode(lua_State *L, TValue *args, int nargs) {
  size_t len = 0;
  const char *text = lua_checklstring(L, args, nargs, 1, &len);
  (void)len;
  cJSON *root = cJSON_Parse(text);
  if (root == NULL) {
    lua_ts_push(L, tv_nil());
    return 1;
  }
  Table *order = table_new(L->vm);
  TValue value = json_to_lua(L, root, order);
  cJSON_Delete(root);
  lua_ts_push(L, value);
  return 1;
}

static int read_project_json(lua_State *L, const char *path, Table *order_map) {
  mz_zip_archive zip;
  memset(&zip, 0, sizeof(zip));
  if (!mz_zip_reader_init_file(&zip, path, 0)) {
    fprintf(stderr, "s2l: cannot open %s\n", path);
    return 0;
  }
  char *json = NULL;
  size_t json_size = 0;
  Table *assets = table_new(L->vm);
  Table *names = table_new(L->vm);
  int name_index = 1;
  mz_uint count = mz_zip_reader_get_num_files(&zip);
  for (mz_uint i = 0; i < count; i++) {
    char member[1024];
    if (mz_zip_reader_get_filename(&zip, i, member, sizeof(member)) == 0) continue;
    if (member[0] == '\0' || member[strlen(member) - 1] == '/') continue;
    size_t size = 0;
    void *data = mz_zip_reader_extract_to_heap(&zip, i, &size, 0);
    if (!data) continue;
    if (strcmp(member, "project.json") == 0) {
      json = (char *)data;
      json_size = size;
      continue;
    }
    char normalized[1024];
    size_t n = 0;
    while (member[n] && n + 1 < sizeof(normalized)) {
      normalized[n] = member[n] == '\\' ? '/' : member[n];
      n++;
    }
    normalized[n] = '\0';
    TString *value = ts_new(L->vm, (const char *)data, size);
    table_set(L, assets, tv_str(ts_newz(L->vm, normalized)),
              tv_str(value));
    const char *base = path_basename(normalized);
    if (strcmp(base, normalized) != 0) {
      table_set(L, assets, tv_str(ts_newz(L->vm, base)), tv_str(value));
    }
    table_set(L, names, tv_int(name_index++), tv_str(ts_newz(L->vm, normalized)));
    mz_free(data);
  }
  mz_zip_reader_end(&zip);
  if (json == NULL) {
    fprintf(stderr, "s2l: %s has no project.json\n", path);
    return 0;
  }
  cJSON *root = cJSON_ParseWithLength(json, json_size);
  free(json);
  if (root == NULL) {
    fprintf(stderr, "s2l: %s/project.json is not valid JSON\n", path);
    return 0;
  }
  TValue project = json_to_lua(L, root, order_map);
  cJSON_Delete(root);
  lua_set_global(L, "S2L_PROJECT", project);
  lua_set_global(L, "S2L_ASSETS", tv_table(assets));
  lua_set_global(L, "S2L_ASSET_NAMES", tv_table(names));
  return 1;
}

static char *find_translator(char *out, size_t out_size) {
  const char *env = getenv("S2L_TRANSLATOR");
  if (env && *env && path_exists(env)) {
    snprintf(out, out_size, "%s", env);
    return out;
  }
  if (path_exists("src/lua/s2l.lua")) {
    snprintf(out, out_size, "src/lua/s2l.lua");
    return out;
  }
  char exe[4096];
  exe[0] = '\0';
#ifdef _WIN32
  DWORD n = GetModuleFileNameA(NULL, exe, sizeof(exe));
  if (n == 0 || n >= sizeof(exe)) exe[0] = '\0';
#else
  ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
  if (n > 0) exe[n] = '\0';
  else exe[0] = '\0';
#endif
  if (!exe[0]) snprintf(exe, sizeof(exe), "s2l");
  char *slash = strrchr(exe, '/');
  char *back = strrchr(exe, '\\');
  if (back > slash) slash = back;
  if (slash) {
    *slash = '\0';
    const char *suffixes[] = {"/../src/lua/s2l.lua", "/src/lua/s2l.lua"};
    for (size_t i = 0; i < sizeof(suffixes) / sizeof(suffixes[0]); i++) {
      char candidate[4096];
      snprintf(candidate, sizeof(candidate), "%s%s", exe, suffixes[i]);
      if (path_exists(candidate)) {
        snprintf(out, out_size, "%s", candidate);
        return out;
      }
    }
  }
  return NULL;
}

static int run_lua_file(lua_State *L, const char *path) {
  TValue fn;
  char err[1024];
  if (luaL_loadfilex(L, path, &fn, err, sizeof(err)) != 0) {
    fprintf(stderr, "s2l: %s\n", err);
    return 1;
  }
  int base = L->tstop;
  int result = lua_protected_call(L, fn, NULL, 0, base);
  if (result != 0) {
    TValue e = L->errval;
    if (e.tt == TV_STR) fprintf(stderr, "s2l: %s\n", vstr(e)->data);
    else fprintf(stderr, "s2l: (error object is a %s value)\n", v_typename(e));
    return 1;
  }
  return 0;
}

static int host_entry(void *arg) {
  Host *host = (Host *)arg;
  VM *vm = host->vm;
  lua_State *L = vm->mainthread;
  lua_open_base(L);
  lua_open_string(L);
  lua_open_table(L);
  lua_open_math(L);
  lua_open_os(L);
  lua_open_io(L);
  lua_open_coroutine(L);
  lua_open_package(L);

  Table *module = table_new(vm);
  lua_register_field(vm, module, "write_file", l_write_file);
  lua_register_field(vm, module, "mkdir", l_mkdir);
  lua_register_field(vm, module, "json_decode", l_json_decode);
  lua_register_field(vm, module, "gc_stop", l_gc_stop);
  lua_set_global(L, "s2l", tv_table(module));

  Table *order_map = table_new(vm);
  lua_set_global(L, "s2l_order", tv_table(order_map));

  if (!read_project_json(L, host->input, order_map)) return 1;

  lua_set_global(L, "S2L_INPUT",
                 tv_str(ts_newz(vm, host->input)));
  lua_set_global(L, "S2L_OUT_DIR", tv_str(ts_newz(vm, host->out_dir)));
  const char *base = path_basename(host->input);
  char stem[1024];
  snprintf(stem, sizeof(stem), "%s", base);
  char *dot = strrchr(stem, '.');
  if (dot) *dot = '\0';
  lua_set_global(L, "S2L_SOURCE_STEM", tv_str(ts_newz(vm, stem)));
  lua_set_global(L, "S2L_SOURCE_FILE", tv_str(ts_newz(vm, base)));
  lua_set_global(L, "S2L_FPS", tv_int(host->fps));
  lua_set_global(L, "S2L_OPT", tv_int(host->opt));
  lua_set_global(L, "S2L_VECTORIZE", tv_bool(host->vectorize));
  lua_set_global(L, "S2L_STATS", tv_bool(host->stats));

  char translator[4096];
  if (!find_translator(translator, sizeof(translator))) {
    fprintf(stderr, "s2l: cannot find src/lua/s2l.lua (set S2L_TRANSLATOR)\n");
    return 1;
  }
  return run_lua_file(L, translator);
}

static int cmd_sb3info(const char *path) {
  mz_zip_archive zip;
  memset(&zip, 0, sizeof(zip));
  if (!mz_zip_reader_init_file(&zip, path, 0)) {
    fprintf(stderr, "s2l: cannot open %s\n", path);
    return 1;
  }
  char *json = NULL;
  size_t size = 0;
  int index = mz_zip_reader_locate_file(&zip, "project.json", NULL, 0);
  if (index >= 0) {
    json = (char *)mz_zip_reader_extract_to_heap(&zip, (mz_uint)index, &size, 0);
  }
  mz_zip_reader_end(&zip);
  if (!json) {
    fprintf(stderr, "s2l: %s has no project.json\n", path);
    return 1;
  }
  cJSON *root = cJSON_ParseWithLength(json, size);
  free(json);
  if (!root) {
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
  if (strcmp(command, "decompile") == 0) {
    Host host;
    memset(&host, 0, sizeof(host));
    host.fps = 30;
    host.opt = 3;
    for (int i = 2; i < argc; i++) {
      if (strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "--out-dir") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.out_dir = argv[++i];
      } else if (strcmp(argv[i], "-O") == 0 || strcmp(argv[i], "--opt") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.opt = atoi(argv[++i]);
      } else if (strcmp(argv[i], "--fps") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.fps = atoi(argv[++i]);
      } else if (strcmp(argv[i], "--vectorize") == 0) {
        host.vectorize = 1;
      } else if (strcmp(argv[i], "--stats") == 0) {
        host.stats = 1;
      } else if (argv[i][0] == '-') {
        fprintf(stderr, "s2l: unknown option %s\n", argv[i]);
        return 2;
      } else if (!host.input) {
        host.input = argv[i];
      } else {
        fprintf(stderr, "s2l: unexpected argument %s\n", argv[i]);
        return 2;
      }
    }
    if (!host.input || !host.out_dir) {
      usage(stderr);
      return 2;
    }
    if (host.fps != 30 && host.fps != 60) {
      fprintf(stderr, "s2l: --fps must be 30 or 60\n");
      return 2;
    }
    if (host.opt < 0 || host.opt > 3) {
      fprintf(stderr, "s2l: -O must be between 0 and 3\n");
      return 2;
    }
    VM *vm = vm_new(argc, argv);
    host.vm = vm;
    lua_set_main_entry(vm, host_entry, &host);
    int code = lua_run_main(vm);
    fflush(stdout);
    fflush(stderr);
    vm_free(vm);
    return code;
  }
  if (strcmp(command, "compile") == 0 || strcmp(command, "run") == 0) {
    fprintf(stderr, "s2l: the C %s translator is not linked yet\n", command);
    return 3;
  }
  usage(stderr);
  return 2;
}

/* s2l -- C command-line host for the Scratch <-> Lua toolchain.
 *
 * `s2l decompile` reads an .sb3 with the vendored miniz/cJSON code, converts
 * project.json into Lua tables, and runs the Lua translator in src/lua/ on
 * the in-tree C Lua engine (c/src).  No Python is invoked at runtime.
 */
#include "common/cJSON.h"
#include "common/miniz.h"
#include "lua.h"

int s2l_register_ast_export(lua_State *L);
int s2l_register_sb3_writer(lua_State *L);
static int run_project_script(lua_State *L, const char *path, char **args,
                              int nargs);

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
#include <dirent.h>
#include <unistd.h>
#define s2l_mkdir_one(path) mkdir(path, 0777)
#endif

typedef struct Host {
  VM *vm;
  const char *input;
  const char *out_dir;
  const char *assets;
  const char *root;
  const char *description;
  const char *credits;
  char **extra;
  int nextra;
  int fps;
  int opt;
  int vectorize;
  int stats;
  int no_stdlib;
} Host;

static void usage(FILE *out) {
  fprintf(out,
          "usage: s2l <command> [options]\n"
          "  s2l version\n"
          "  s2l sb3info project.sb3\n"
          "  s2l decompile project.sb3 -o DIR [-O 0..3] [--fps 30|60]\n"
          "                 [--vectorize] [--stats] [--no-stdlib]\n"
          "                 [--description TEXT] [--credits TEXT]\n"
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

/* Reads a whole file; returns nil when it cannot be opened, which is how the
 * decompiler probes for an optional sidecar. */
static int l_read_file(lua_State *L, TValue *args, int nargs) {
  size_t len = 0;
  const char *path = lua_checklstring(L, args, nargs, 1, &len);
  (void)len;
  FILE *f = fopen(path, "rb");
  if (!f) {
    lua_ts_push(L, tv_nil());
    return 1;
  }
  Buf b;
  buf_init(&b, L->vm);
  char chunk[8192];
  size_t n;
  while ((n = fread(chunk, 1, sizeof(chunk), f)) > 0) buf_add(&b, chunk, n);
  fclose(f);
  lua_ts_push(L, tv_str(buf_str(&b)));
  buf_free(&b);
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
  lua_register_field(vm, module, "read_file", l_read_file);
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
  lua_set_global(L, "S2L_VERSION", tv_str(ts_newz(vm, SLC_VERSION)));
  if (host->description)
    lua_set_global(L, "S2L_DESCRIPTION", tv_str(ts_newz(vm, host->description)));
  if (host->credits)
    lua_set_global(L, "S2L_CREDITS", tv_str(ts_newz(vm, host->credits)));

  char translator[4096];
  if (!find_translator(translator, sizeof(translator))) {
    fprintf(stderr, "s2l: cannot find src/lua/s2l.lua (set S2L_TRANSLATOR)\n");
    return 1;
  }
  return run_lua_file(L, translator);
}

/* Compiler discovery mirrors find_translator for the reverse direction. */
static char *find_compile_translator(char *out, size_t out_size) {
  const char *env = getenv("S2L_COMPILER");
  if (env && *env && path_exists(env)) {
    snprintf(out, out_size, "%s", env);
    return out;
  }
  if (path_exists("src/lua/compile.lua")) {
    snprintf(out, out_size, "src/lua/compile.lua");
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
    const char *suffixes[] = {"/../src/lua/compile.lua", "/src/lua/compile.lua"};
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

/* The compiler script is CLI-shaped: it reads the arg[] table. */
static int compile_entry(void *arg) {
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

  char translator[4096];
  if (!find_compile_translator(translator, sizeof(translator))) {
    fprintf(stderr, "s2l: cannot find src/lua/compile.lua (set S2L_COMPILER)\n");
    return 1;
  }

  Table *argt = table_new(vm);
  table_set(L, argt, tv_int(0), tv_str(ts_newz(vm, translator)));
  table_set(L, argt, tv_int(1), tv_str(ts_newz(vm, host->input)));
  table_set(L, argt, tv_int(2), tv_str(ts_newz(vm, host->out_dir)));
  int next = 3;
  if (host->assets && *host->assets) {
    table_set(L, argt, tv_int(next++), tv_str(ts_newz(vm, host->assets)));
  }
  if (host->stats) {
    table_set(L, argt, tv_int(next++), tv_str(ts_newz(vm, "--stats")));
  }
  lua_set_global(L, "arg", tv_table(argt));

  s2l_register_ast_export(L);
  s2l_register_sb3_writer(L);
  return run_lua_file(L, translator);
}

static int make_temp_workspace(char *out, size_t n, const char *tag) {
#ifdef _WIN32
  char base[MAX_PATH];
  DWORD k = GetTempPathA(MAX_PATH, base);
  if (k == 0 || k >= sizeof(base)) return 0;
  snprintf(out, n, "%ss2l-%s-%lu", base, tag, (unsigned long)GetCurrentProcessId());
  CreateDirectoryA(out, NULL);
  return 1;
#else
  snprintf(out, n, "/tmp/s2l-%s-%d", tag, (int)getpid());
  s2l_mkdir_one(out);
  return 1;
#endif
}

static void remove_tree_local(const char *path) {
#ifdef _WIN32
  char pattern[1200];
  WIN32_FIND_DATAA fd;
  HANDLE h;
  snprintf(pattern, sizeof(pattern), "%s\\*", path);
  h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) {
    RemoveDirectoryA(path);
    return;
  }
  do {
    if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
    char sub[1200];
    snprintf(sub, sizeof(sub), "%s\\%s", path, fd.cFileName);
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) remove_tree_local(sub);
    else DeleteFileA(sub);
  } while (FindNextFileA(h, &fd));
  FindClose(h);
  RemoveDirectoryA(path);
#else
  DIR *dir = opendir(path);
  if (dir) {
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
      if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
      char sub[1200];
      snprintf(sub, sizeof(sub), "%s/%s", path, entry->d_name);
      struct stat st;
      if (stat(sub, &st) == 0 && S_ISDIR(st.st_mode)) remove_tree_local(sub);
      else unlink(sub);
    }
    closedir(dir);
  }
  rmdir(path);
#endif
}

static int copy_file_local(const char *src, const char *dst) {
  FILE *in = fopen(src, "rb");
  if (!in) return 0;
  FILE *out = fopen(dst, "wb");
  if (!out) {
    fclose(in);
    return 0;
  }
  char buf[16384];
  size_t got;
  int ok = 1;
  while ((got = fread(buf, 1, sizeof(buf), in)) > 0) {
    if (fwrite(buf, 1, got, out) != got) {
      ok = 0;
      break;
    }
  }
  fclose(in);
  if (fclose(out) != 0) ok = 0;
  return ok;
}

static int copy_tree_local(const char *src, const char *dst) {
  s2l_mkdir_one(dst);
#ifdef _WIN32
  char pattern[1200];
  WIN32_FIND_DATAA fd;
  snprintf(pattern, sizeof(pattern), "%s\\*", src);
  HANDLE h = FindFirstFileA(pattern, &fd);
  if (h == INVALID_HANDLE_VALUE) return 0;
  do {
    if (strcmp(fd.cFileName, ".") == 0 || strcmp(fd.cFileName, "..") == 0) continue;
    char from[1200], to[1200];
    snprintf(from, sizeof(from), "%s\\%s", src, fd.cFileName);
    snprintf(to, sizeof(to), "%s\\%s", dst, fd.cFileName);
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) copy_tree_local(from, to);
    else copy_file_local(from, to);
  } while (FindNextFileA(h, &fd));
  FindClose(h);
  return 1;
#else
  DIR *dir = opendir(src);
  if (!dir) return 0;
  struct dirent *entry;
  while ((entry = readdir(dir)) != NULL) {
    if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) continue;
    char from[1200], to[1200];
    snprintf(from, sizeof(from), "%s/%s", src, entry->d_name);
    snprintf(to, sizeof(to), "%s/%s", dst, entry->d_name);
    struct stat st;
    if (stat(from, &st) == 0 && S_ISDIR(st.st_mode)) copy_tree_local(from, to);
    else copy_file_local(from, to);
  }
  closedir(dir);
  return 1;
#endif
}

static int find_root_from_local(const char *start, char *out, size_t n);

static int locate_root(char *out, size_t n, int argc, char **argv) {
  char cwd[1024];
  if (getcwd(cwd, sizeof(cwd)) && find_root_from_local(cwd, out, n)) return 1;
  char exe[4096];
  exe[0] = '\0';
#ifdef _WIN32
  DWORD k = GetModuleFileNameA(NULL, exe, sizeof(exe));
  if (k == 0 || k >= sizeof(exe)) exe[0] = '\0';
#else
  ssize_t k = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
  if (k > 0) exe[k] = '\0';
  else exe[0] = '\0';
#endif
  if (exe[0]) {
    char *slash = strrchr(exe, '/');
    char *back = strrchr(exe, '\\');
    if (back > slash) slash = back;
    if (slash) {
      *slash = '\0';
      if (find_root_from_local(exe, out, n)) return 1;
    }
  }
  (void)argc;
  (void)argv;
  return 0;
}

static void copy_stdlib_into(const char *out_dir, int argc, char **argv) {
  if (!out_dir || !*out_dir) return;
  char root[1024];
  if (!locate_root(root, sizeof(root), argc, argv)) {
    fprintf(stderr, "s2l: warning: could not locate stdlib/ to copy\n");
    return;
  }
  char src[1200], dst[1200];
  snprintf(src, sizeof(src), "%s/stdlib", root);
  snprintf(dst, sizeof(dst), "%s/stdlib", out_dir);
  if (!path_exists(src)) {
    fprintf(stderr, "s2l: warning: %s not found, output needs stdlib/ to run\n", src);
    return;
  }
  if (!copy_tree_local(src, dst)) fprintf(stderr, "s2l: warning: failed to copy stdlib/ into %s\n", out_dir);
}

static int find_root_from_local(const char *start, char *out, size_t n) {
  char cur[1024];
  snprintf(cur, sizeof(cur), "%s", start);
  for (int i = 0; i < 12; i++) {
    char probe[1200];
    snprintf(probe, sizeof(probe), "%s/src/lua/s2l.lua", cur);
    if (path_exists(probe)) {
      snprintf(out, n, "%s", cur);
      return 1;
    }
    char *slash = strrchr(cur, '/');
    char *bs = strrchr(cur, '\\');
    if (bs > slash) slash = bs;
    if (!slash) break;
    *slash = '\0';
  }
  return 0;
}

static void prepend_stdlib_path(lua_State *L, const char *root) {
  TValue pkg = lua_get_global(L, "package");
  if (!ttistable(pkg)) return;
  TValue pv = table_getstr(L->vm, vtable(pkg), "path");
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "%s/stdlib/?.lua;%s/stdlib/?/init.lua;", root, root);
  if (ttisstring(pv)) buf_add(&b, vstr(pv)->data, vstr(pv)->len);
  table_setstr(L->vm, vtable(pkg), "path", tv_str(buf_str(&b)));
  buf_free(&b);
}

static int run_project_script(lua_State *L, const char *path, char **args,
                              int nargs);

/* Runs the generated main.lua as the VM's entry point; lua_run_main owns the
 * call frame and GC setup, so the project cannot be run outside it. */
static int project_entry(void *arg) {
  Host *host = (Host *)arg;
  lua_State *L = host->vm->mainthread;
  lua_open_base(L);
  lua_open_string(L);
  lua_open_table(L);
  lua_open_math(L);
  lua_open_os(L);
  lua_open_io(L);
  lua_open_coroutine(L);
  lua_open_package(L);
  if (host->root) prepend_stdlib_path(L, host->root);
  return run_project_script(L, host->input, host->extra, host->nextra);
}

/* `s2l run input.lua`: compile to a temporary .sb3, decompile it with the
 * in-process host, and run the generated project under the embedded engine. */
static int cmd_run(int argc, char **argv, const char *input, char **extra,
                   int nextra) {
  char work[1024];
  char sb3[1200];
  char srcdir[1024];
  char mainlua[1200];
  if (!make_temp_workspace(work, sizeof(work), "run")) {
    fprintf(stderr, "s2l: cannot create temporary directory\n");
    return 1;
  }
  snprintf(sb3, sizeof(sb3), "%s/out.sb3", work);
  snprintf(srcdir, sizeof(srcdir), "%s/src", work);

  /* Assets sit next to the project source in a decompiled tree. */
  char assets[1024];
  assets[0] = '\0';
  const char *slash = strrchr(input, '/');
  const char *back = strrchr(input, '\\');
  if (back > slash) slash = back;
  if (slash) {
    int dir_len = (int)(slash - input);
    snprintf(assets, sizeof(assets), "%.*s/assets", dir_len, input);
    if (!path_exists(assets)) assets[0] = '\0';
  }

  Host host;
  memset(&host, 0, sizeof(host));
  host.input = input;
  host.out_dir = sb3;
  host.assets = assets;
  VM *vm = vm_new(argc, argv);
  host.vm = vm;
  lua_set_main_entry(vm, compile_entry, &host);
  int rc = lua_run_main(vm);
  vm_free(vm);
  if (rc != 0) {
    remove_tree_local(work);
    return rc;
  }
  if (!path_exists(sb3)) {
    fprintf(stderr, "s2l: compiler did not produce %s\n", sb3);
    remove_tree_local(work);
    return 1;
  }

  Host host2;
  memset(&host2, 0, sizeof(host2));
  host2.input = sb3;
  host2.out_dir = srcdir;
  host2.fps = 30;
  host2.opt = 3;
  VM *vm2 = vm_new(argc, argv);
  host2.vm = vm2;
  lua_set_main_entry(vm2, host_entry, &host2);
  rc = lua_run_main(vm2);
  vm_free(vm2);
  if (rc != 0) {
    remove_tree_local(work);
    return rc;
  }
  snprintf(mainlua, sizeof(mainlua), "%s/main.lua", srcdir);
  if (!path_exists(mainlua)) {
    fprintf(stderr, "s2l: decompiler did not produce %s\n", mainlua);
    remove_tree_local(work);
    return 1;
  }

  char root[1024];
  int have_root = 0;
  char cwd[1024];
  if (getcwd(cwd, sizeof(cwd)) && find_root_from_local(cwd, root, sizeof(root))) {
    have_root = 1;
  }
  if (!have_root) {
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
    if (exe[0]) {
      char *slash = strrchr(exe, '/');
      char *back = strrchr(exe, '\\');
      if (back > slash) slash = back;
      if (slash) {
        *slash = '\0';
        have_root = find_root_from_local(exe, root, sizeof(root));
      }
    }
  }

  Host run3;
  memset(&run3, 0, sizeof(run3));
  run3.input = mainlua;
  run3.root = have_root ? root : NULL;
  run3.extra = extra;
  run3.nextra = nextra;
  VM *vm3 = vm_new(argc, argv);
  run3.vm = vm3;
  lua_set_main_entry(vm3, project_entry, &run3);
  int code = lua_run_main(vm3);
  vm_free(vm3);
  remove_tree_local(work);
  return code;
}

/* Run a generated project entry script with an arg[] table (mirrors the
 * standalone compile host; slc_run_script itself lives in c/src/main.c,
 * which the s2l link excludes). */
static int run_project_script(lua_State *L, const char *path, char **args,
                              int nargs) {
  TValue fn;
  char err[2048];
  if (luaL_loadfilex(L, path, &fn, err, sizeof(err)) != 0) {
    fprintf(stderr, "s2l: %s\n", err);
    return 1;
  }
  Table *argt = table_new(L->vm);
  table_set(L, argt, tv_int(0), tv_str(ts_newz(L->vm, path)));
  for (int i = 0; i < nargs; i++) {
    table_set(L, argt, tv_int(i + 1), tv_str(ts_newz(L->vm, args[i])));
  }
  table_setstr(L->vm, L->vm->globals, "arg", tv_table(argt));
  int base = L->tstop;
  for (int i = 0; i < nargs; i++) {
    lua_ts_push(L, tv_str(ts_newz(L->vm, args[i])));
  }
  int r = lua_protected_call(L, fn, L->ts + base, nargs, base);
  if (r != 0) {
    TValue e = L->errval;
    if (e.tt == TV_STR) fprintf(stderr, "s2l: %s\n", vstr(e)->data);
    else fprintf(stderr, "s2l: (error object is a %s value)\n", v_typename(e));
    return 1;
  }
  return 0;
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
      } else if (strcmp(argv[i], "--description") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.description = argv[++i];
      } else if (strcmp(argv[i], "--credits") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.credits = argv[++i];
      } else if (strcmp(argv[i], "--stats") == 0) {
        host.stats = 1;
      } else if (strcmp(argv[i], "--no-stdlib") == 0) {
        host.no_stdlib = 1;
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
    if (code == 0 && !host.no_stdlib) copy_stdlib_into(host.out_dir, argc, argv);
    return code;
  }
  if (strcmp(command, "compile") == 0) {
    Host host;
    memset(&host, 0, sizeof(host));
    const char *input = NULL;
    for (int i = 2; i < argc; i++) {
      if (strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "--out-dir") == 0) {
        if (i + 1 >= argc) { usage(stderr); return 2; }
        host.out_dir = argv[++i];
      } else if (strcmp(argv[i], "--stats") == 0) {
        host.stats = 1;
      } else if (argv[i][0] == '-') {
        fprintf(stderr, "s2l: unknown option %s\n", argv[i]);
        return 2;
      } else if (!input) {
        input = argv[i];
      } else if (!host.assets) {
        host.assets = argv[i];
      } else {
        fprintf(stderr, "s2l: unexpected argument %s\n", argv[i]);
        return 2;
      }
    }
    if (!input) {
      usage(stderr);
      return 2;
    }
    if (!host.out_dir) host.out_dir = "out.sb3";
    VM *vm = vm_new(argc, argv);
    host.vm = vm;
    host.input = input;
    lua_set_main_entry(vm, compile_entry, &host);
    int code = lua_run_main(vm);
    fflush(stdout);
    fflush(stderr);
    vm_free(vm);
    return code;
  }
  if (strcmp(command, "run") == 0) {
    const char *input = NULL;
    char **extra = (char **)malloc(sizeof(char *) * (size_t)(argc > 2 ? argc : 2));
    int nextra = 0;
    if (!extra) return 2;
    for (int i = 2; i < argc; i++) {
      if (argv[i][0] == '-') {
        fprintf(stderr, "s2l: unknown option %s\n", argv[i]);
        free(extra);
        return 2;
      }
      if (!input) input = argv[i];
      else extra[nextra++] = argv[i];
    }
    if (!input) {
      usage(stderr);
      free(extra);
      return 2;
    }
    int code = cmd_run(argc, argv, input, extra, nextra);
    free(extra);
    return code;
  }
  usage(stderr);
  return 2;
}

#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <sys/stat.h>

#ifdef _WIN32
#include <windows.h>
#include <direct.h>
#define getcwd _getcwd
#else
#include <unistd.h>
#endif

int slc_is_sb3(const char *path) {
  size_t n = strlen(path);
  if (n < 4) return 0;
  const char *s = path + n - 4;
  return s[0] == '.' && tolower((unsigned char)s[1]) == 's' &&
         tolower((unsigned char)s[2]) == 'b' && s[3] == '3';
}

static int path_exists(const char *p) {
  struct stat st;
  return stat(p, &st) == 0;
}

static int has_s2l(const char *dir) {
  char probe[1200];
  snprintf(probe, sizeof(probe), "%s/src/lua/s2l.lua", dir);
  if (path_exists(probe)) return 1;
  snprintf(probe, sizeof(probe), "%s\\src\\lua\\s2l.lua", dir);
  return path_exists(probe);
}

static int find_s2l_exe(const char *root, char *out, size_t n) {
  const char *env = getenv("S2L_EXE");
  if (env && *env && path_exists(env)) {
    snprintf(out, n, "%s", env);
    return 1;
  }
  char probe[1200];
#ifdef _WIN32
  snprintf(probe, sizeof(probe), "%s\\bin\\s2l.exe", root);
#else
  snprintf(probe, sizeof(probe), "%s/bin/s2l", root);
#endif
  if (path_exists(probe)) {
    snprintf(out, n, "%s", probe);
    return 1;
  }
  return 0;
}

static int find_root_from(const char *start, char *out, size_t n) {
  char cur[1024];
  snprintf(cur, sizeof(cur), "%s", start);
  for (int i = 0; i < 12; i++) {
    if (has_s2l(cur)) { snprintf(out, n, "%s", cur); return 1; }
    char *slash = strrchr(cur, '/');
    char *bs = strrchr(cur, '\\');
    if (bs > slash) slash = bs;
    if (!slash) break;
    *slash = '\0';
  }
  return 0;
}

static int find_repo_root(VM *vm, char *out, size_t n) {
  const char *env = getenv("S2L_ROOT");
  if (env && *env && has_s2l(env)) { snprintf(out, n, "%s", env); return 1; }
  char cwd[1024];
  if (getcwd(cwd, sizeof(cwd)) && find_root_from(cwd, out, n)) return 1;
  if (vm->exepath && find_root_from(vm->exepath, out, n)) return 1;
  return 0;
}

static int make_temp_dir(char *out, size_t n) {
#ifdef _WIN32
  char tmp[MAX_PATH];
  char file[MAX_PATH];
  if (!GetTempPathA(MAX_PATH, tmp)) return 0;
  if (!GetTempFileNameA(tmp, "slc", 0, file)) return 0;
  DeleteFileA(file);
  if (!CreateDirectoryA(file, NULL)) return 0;
  snprintf(out, n, "%s", file);
  return 1;
#else
  char tmpl[] = "/tmp/slcXXXXXX";
  char *d = mkdtemp(tmpl);
  if (!d) return 0;
  snprintf(out, n, "%s", d);
  return 1;
#endif
}

static void remove_tree(const char *path, int keep) {
  if (keep) {
    fprintf(stderr, "slc: kept decompiled project in %s\n", path);
    return;
  }
  char cmd[2048];
#ifdef _WIN32
  snprintf(cmd, sizeof(cmd), "rmdir /s /q \"%s\"", path);
#else
  snprintf(cmd, sizeof(cmd), "rm -rf \"%s\"", path);
#endif
  if (system(cmd) != 0) {
    /* best effort */
  }
}

static void absolute_path(const char *in, char *out, size_t n) {
#ifdef _WIN32
  if (_fullpath(out, in, n) == NULL) snprintf(out, n, "%s", in);
#else
  char cwd[1024];
  if (in[0] == '/') snprintf(out, n, "%s", in);
  else if (getcwd(cwd, sizeof(cwd))) snprintf(out, n, "%s/%s", cwd, in);
  else snprintf(out, n, "%s", in);
#endif
}

static void prepend_package_path(lua_State *L, const char *root) {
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

int slc_run_sb3(VM *vm, const char *path, char **args, int nargs, int keep) {
  char root[1024];
  if (!find_repo_root(vm, root, sizeof(root))) {
    fprintf(stderr, "slc: cannot find repository root (set S2L_ROOT)\n");
    return 1;
  }
  char temp[1024];
  if (!make_temp_dir(temp, sizeof(temp))) {
    fprintf(stderr, "slc: cannot create temporary directory\n");
    return 1;
  }
  char sb3[1024];
  absolute_path(path, sb3, sizeof(sb3));
  char exe[1200];
  if (!find_s2l_exe(root, exe, sizeof(exe))) {
    fprintf(stderr,
            "slc: C decompiler not found (build bin/s2l or set S2L_EXE)\n");
    remove_tree(temp, keep);
    return 1;
  }
  char cmd[8192];
#ifdef _WIN32
  snprintf(cmd, sizeof(cmd), "cd /d \"%s\" && \"%s\" decompile \"%s\" -o \"%s\" -O 3",
           root, exe, sb3, temp);
#else
  snprintf(cmd, sizeof(cmd), "cd \"%s\" && \"%s\" decompile \"%s\" -o \"%s\" -O 3",
           root, exe, sb3, temp);
#endif
  int rc = system(cmd);
  if (rc != 0) {
    fprintf(stderr, "slc: sb3 decompile failed (exit %d)\n", rc);
    remove_tree(temp, keep);
    return 1;
  }
  char mainlua[1200];
  snprintf(mainlua, sizeof(mainlua), "%s/main.lua", temp);
  if (!path_exists(mainlua)) {
    fprintf(stderr, "slc: decompiler did not produce %s\n", mainlua);
    remove_tree(temp, keep);
    return 1;
  }
  prepend_package_path(vm->mainthread, root);
  int code = slc_run_script(vm->mainthread, mainlua, args, nargs);
  remove_tree(temp, keep);
  return code;
}

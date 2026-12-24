#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>

static const char *default_path_basic = "./?.lua;./?/init.lua;stdlib/?.lua;stdlib/?/init.lua";

static int file_exists(const char *path) {
  FILE *f = fopen(path, "rb");
  if (!f) return 0;
  fclose(f);
  return 1;
}

static char *path_for_module(VM *vm, const char *name, const char *sep, const char *rep) {
  (void)vm;
  Buf b;
  buf_init(&b, vm);
  size_t seplen = strlen(sep);
  size_t namelen = strlen(name);
  for (size_t i = 0; i < namelen; i++) {
    if (seplen && i + seplen <= namelen && memcmp(name + i, sep, seplen) == 0) {
      buf_addz(&b, rep);
      i += seplen - 1;
    } else {
      buf_addc(&b, name[i]);
    }
  }
  char *r = (char *)malloc(b.len + 1);
  if (!r) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  memcpy(r, b.b, b.len);
  r[b.len] = '\0';
  buf_free(&b);
  return r;
}

static char *search_path(VM *vm, const char *name, const char *path, const char *sep, const char *rep, Buf *errs) {
  char *mod = path_for_module(vm, name, sep, rep);
  const char *p = path;
  while (*p) {
    const char *semi = strchr(p, ';');
    size_t n = semi ? (size_t)(semi - p) : strlen(p);
    if (n > 0) {
      Buf candidate;
      buf_init(&candidate, vm);
      for (size_t i = 0; i < n; i++) {
        if (p[i] == '?') buf_addz(&candidate, mod);
        else buf_addc(&candidate, p[i]);
      }
      char *fname = (char *)malloc(candidate.len + 1);
      if (!fname) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
      memcpy(fname, candidate.b, candidate.len);
      fname[candidate.len] = '\0';
      if (file_exists(fname)) {
        buf_free(&candidate);
        free(mod);
        return fname;
      }
      if (errs) {
        buf_addz(errs, "\n\tno file '");
        buf_addz(errs, fname);
        buf_addz(errs, "'");
      }
      free(fname);
      buf_free(&candidate);
    }
    if (!semi) break;
    p = semi + 1;
  }
  free(mod);
  return NULL;
}

static TValue package_table(lua_State *L) {
  return lua_get_global(L, "package");
}

static void set_loaded(lua_State *L, const char *name) {
  TValue pkg = package_table(L);
  if (!ttistable(pkg)) return;
  TValue loaded = table_getstr(L->vm, vtable(pkg), "loaded");
  TValue g = lua_get_global(L, name);
  if (ttistable(loaded) && !ttisnil(g)) table_setstr(L->vm, vtable(loaded), name, g);
}

static int pkg_searchpath(lua_State *L, TValue *args, int nargs) {
  const char *name = lua_checklstring(L, args, nargs, 1, NULL);
  const char *path = lua_checklstring(L, args, nargs, 2, NULL);
  const char *sep = lua_optlstring(L, args, nargs, 3, ".", NULL);
  const char *rep = lua_optlstring(L, args, nargs, 4, "/", NULL);
  Buf errs;
  buf_init(&errs, L->vm);
  char *f = search_path(L->vm, name, path, sep, rep, &errs);
  if (f) {
    lua_ts_push(L, tv_str(ts_newz(L->vm, f)));
    free(f);
    buf_free(&errs);
    return 1;
  }
  lua_ts_push(L, tv_nil());
  lua_ts_push(L, tv_str(buf_str(&errs)));
  buf_free(&errs);
  return 2;
}

static int pkg_loadlib(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_ts_push(L, tv_nil());
  lua_ts_push(L, tv_str(ts_newz(L->vm, "dynamic libraries are not supported")));
  lua_ts_push(L, tv_str(ts_newz(L->vm, "absent")));
  return 3;
}

static int base_require(lua_State *L, TValue *args, int nargs) {
  const char *name = lua_checklstring(L, args, nargs, 1, NULL);
  TValue pkg = package_table(L);
  if (!ttistable(pkg)) lua_runerror(L, "package library not initialized");
  Table *pt = vtable(pkg);
  TValue loaded = table_getstr(L->vm, pt, "loaded");
  Table *lt = ttistable(loaded) ? vtable(loaded) : NULL;
  if (lt) {
    TValue mod = table_getstr(L->vm, lt, name);
    if (truthy(mod)) { lua_ts_push(L, mod); return 1; }
  }
  TValue preload = table_getstr(L->vm, pt, "preload");
  if (ttistable(preload)) {
    TValue pf = table_getstr(L->vm, vtable(preload), name);
    if (ttisfunction(pf)) {
      lua_ts_push(L, pf);
      int abase = L->tstop;
      lua_ts_push(L, tv_str(ts_newz(L->vm, name)));
      lua_call_at(L, pf, abase, 1);
      TValue r = L->tstop > abase ? L->ts[abase] : tv_nil();
      if (!ttisnil(r)) {
        if (lt) table_setstr(L->vm, lt, name, r);
        lua_ts_push(L, r);
        return 1;
      }
      if (lt) {
        TValue cur = table_getstr(L->vm, lt, name);
        if (!truthy(cur)) table_setstr(L->vm, lt, name, tv_bool(1));
        lua_ts_push(L, table_getstr(L->vm, lt, name));
      } else {
        lua_ts_push(L, tv_bool(1));
      }
      return 1;
    }
  }
  TValue pathv = table_getstr(L->vm, pt, "path");
  const char *path = ttisstring(pathv) ? vstr(pathv)->data : default_path_basic;
  Buf errs;
  buf_init(&errs, L->vm);
  char *file = search_path(L->vm, name, path, ".", "/", &errs);
  if (!file) {
    Buf msg;
    buf_init(&msg, L->vm);
    buf_addf(&msg, "module '%s' not found:", name);
    if (ttistable(preload) && !ttisnil(table_getstr(L->vm, vtable(preload), name)))
      buf_addf(&msg, "\n\tno field package.preload['%s']", name);
    else
      buf_addf(&msg, "\n\tno field package.preload['%s']", name);
    buf_add(&msg, errs.b, errs.len);
    lua_error_msg(L, buf_cstr(&msg));
  }
  char err[1024];
  TValue fn;
  if (luaL_loadfilex(L, file, &fn, err, sizeof(err)) != 0) {
    free(file);
    lua_error_msg(L, err);
  }
  lua_ts_push(L, fn);
  int abase = L->tstop;
  lua_ts_push(L, tv_str(ts_newz(L->vm, name)));
  lua_ts_push(L, tv_str(ts_newz(L->vm, file)));
  lua_call_at(L, fn, abase, 2);
  TValue r = L->tstop > abase ? L->ts[abase] : tv_nil();
  free(file);
  if (lt) {
    if (!ttisnil(r)) table_setstr(L->vm, lt, name, r);
    TValue cur = table_getstr(L->vm, lt, name);
    if (!truthy(cur)) {
      lua_ts_push(L, tv_bool(1));
      table_setstr(L->vm, lt, name, tv_bool(1));
      return 1;
    }
    lua_ts_push(L, cur);
    return 1;
  }
  lua_ts_push(L, r);
  return 1;
}

void lua_open_package(lua_State *L) {
  VM *vm = L->vm;
  Table *pkg = table_new(vm);
  table_setstr(vm, vm->globals, "package", tv_table(pkg));
  Table *loaded = table_new(vm);
  Table *preload = table_new(vm);
  table_setstr(vm, pkg, "loaded", tv_table(loaded));
  table_setstr(vm, pkg, "preload", tv_table(preload));
  table_setstr(vm, pkg, "config", tv_str(ts_newz(vm, "/\n;\n?\n!\n-\n")));
  table_setstr(vm, pkg, "cpath", tv_str(ts_newz(vm, "")));

  Buf path;
  buf_init(&path, vm);
  if (vm->extra_path && *vm->extra_path) {
    buf_addz(&path, vm->extra_path);
    buf_addc(&path, ';');
  }
  const char *envpath = getenv("LUA_PATH_5_4");
  if (!envpath || !*envpath) envpath = getenv("LUA_PATH");
  if (envpath && *envpath) {
    const char *dftmark = strstr(envpath, ";;");
    if (dftmark == NULL) {
      buf_addz(&path, envpath);
    } else {
      size_t len = strlen(envpath);
      if (dftmark > envpath) {
        buf_add(&path, envpath, (size_t)(dftmark - envpath));
        buf_addc(&path, ';');
      }
      buf_addz(&path, default_path_basic);
      if (dftmark + 2 < envpath + len) {
        buf_addc(&path, ';');
        buf_add(&path, dftmark + 2, (size_t)((envpath + len) - (dftmark + 2)));
      }
    }
  } else {
    buf_addz(&path, default_path_basic);
  }
  if (vm->exepath && *vm->exepath) {
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", vm->exepath);
    char *slash = strrchr(dir, '/');
    char *bslash = strrchr(dir, '\\');
    if (bslash > slash) slash = bslash;
    if (slash) {
      *slash = '\0';
      buf_addf(&path, ";%s/../../stdlib/?.lua;%s/../../stdlib/?/init.lua", dir, dir);
      buf_addf(&path, ";%s/../stdlib/?.lua;%s/stdlib/?.lua", dir, dir);
    }
  }
  table_setstr(vm, pkg, "path", tv_str(buf_str(&path)));
  buf_free(&path);

  lua_register_global(vm, "require", base_require);
  lua_register_field(vm, pkg, "searchpath", pkg_searchpath);
  lua_register_field(vm, pkg, "loadlib", pkg_loadlib);
  Table *searchers = table_new(vm);
  table_setstr(vm, pkg, "searchers", tv_table(searchers));

  table_setstr(vm, loaded, "_G", tv_table(vm->globals));
  table_setstr(vm, loaded, "package", tv_table(pkg));
  const char *libs[] = {"string", "table", "math", "os", "io", "coroutine", "utf8", NULL};
  for (int i = 0; libs[i]; i++) {
    TValue g = lua_get_global(L, libs[i]);
    if (!ttisnil(g)) table_setstr(vm, loaded, libs[i], g);
  }
  (void)set_loaded;
}

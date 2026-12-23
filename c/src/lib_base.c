#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <math.h>

static Table *new_lib(lua_State *L, const char *name) {
  Table *t = table_new(L->vm);
  if (name) table_setstr(L->vm, L->vm->globals, name, tv_table(t));
  return t;
}

static int base_print(lua_State *L, TValue *args, int nargs) {
  for (int i = 0; i < nargs; i++) {
    if (i) fputc('\t', stdout);
    TString *s = v_tostring(L, args[i]);
    fwrite(s->data, 1, s->len, stdout);
  }
  fputc('\n', stdout);
  return 0;
}

static int base_tostring(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  lua_ts_push(L, tv_str(v_tostring(L, *v)));
  return 1;
}

static int tonumber_base(lua_State *L, const char *s, size_t len, int base, TValue *out) {
  (void)L;
  size_t i = 0;
  while (i < len && isspace((unsigned char)s[i])) i++;
  int neg = 0;
  if (i < len && (s[i] == '+' || s[i] == '-')) { neg = (s[i] == '-'); i++; }
  if (i >= len) return 0;
  uint64_t acc = 0;
  int any = 0;
  for (; i < len; i++) {
    int c = (unsigned char)s[i];
    int d;
    if (c >= '0' && c <= '9') d = c - '0';
    else if (c >= 'a' && c <= 'z') d = c - 'a' + 10;
    else if (c >= 'A' && c <= 'Z') d = c - 'A' + 10;
    else if (isspace(c)) break;
    else return 0;
    if (d >= base) return 0;
    acc = acc * (uint64_t)base + (uint64_t)d;
    any = 1;
  }
  while (i < len && isspace((unsigned char)s[i])) i++;
  if (i != len || !any) return 0;
  if (neg) acc = (uint64_t)0 - acc;
  out->tt = TV_INT;
  out->u.i = (int64_t)acc;
  return 1;
}

static int base_tonumber(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1 || ttisnil(args[0])) { lua_ts_push(L, tv_nil()); return 1; }
  if (nargs >= 2 && !ttisnil(args[1])) {
    int64_t b = lua_checkinteger(L, args, nargs, 2);
    if (b < 2 || b > 36) lua_argerror(L, 2, "base out of range");
    size_t len;
    const char *s = lua_checklstring(L, args, nargs, 1, &len);
    TValue v;
    if (tonumber_base(L, s, len, (int)b, &v)) { lua_ts_push(L, v); return 1; }
    return 0;
  }
  if (args[0].tt == TV_INT || args[0].tt == TV_NUM) { lua_ts_push(L, args[0]); return 1; }
  if (args[0].tt == TV_STR) {
    TValue v;
    if (lua_str2num(vstr(args[0])->data, vstr(args[0])->len, &v)) {
      lua_ts_push(L, v);
      return 1;
    }
    return 0;
  }
  (void)L;
  return 0;
}

static int base_type(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  int tt = v->tt;
  int slot = tt <= TV_USERDATA ? tt : 10;
  TString *name = L->vm->type_names[slot];
  if (name == NULL) {
    name = ts_newz(L->vm, v_typename(*v));
    L->vm->type_names[slot] = name;
  }
  lua_ts_push(L, tv_str(name));
  return 1;
}

static int base_next(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  TValue key = nargs >= 2 ? args[1] : tv_nil();
  TValue k, v;
  if (table_next(L, t, key, &k, &v)) {
    lua_ts_push(L, k);
    lua_ts_push(L, v);
    return 2;
  }
  return 0;
}

static int base_pairs(lua_State *L, TValue *args, int nargs) {
  TValue *tv = lua_checkany(L, args, nargs, 1);
  TValue mm = v_metamethod(L, *tv, "__pairs");
  if (ttisfunction(mm)) {
    int base = L->tstop;
    lua_ts_push(L, *tv);
    lua_call_at(L, mm, base, 1);
    return L->tstop - base;
  }
  Table *pt = lua_checktable(L, args, nargs, 1);
  (void)pt;
  TValue nf = lua_get_global(L, "next");
  lua_ts_push(L, nf);
  lua_ts_push(L, *tv);
  lua_ts_push(L, tv_nil());
  return 3;
}

static int ipairs_iter(lua_State *L, TValue *args, int nargs) {
  (void)nargs;
  if (args[0].tt != TV_TABLE) lua_argerror(L, 1, "table expected");
  int64_t i = lua_checkinteger(L, args, nargs, 2) + 1;
  TValue v = v_getindex(L, args[0], tv_int(i), "table");
  if (ttisnil(v)) return 0;
  lua_ts_push(L, tv_int(i));
  lua_ts_push(L, v);
  return 2;
}

static int base_ipairs(lua_State *L, TValue *args, int nargs) {
  TValue *tv = lua_checkany(L, args, nargs, 1);
  if (tv->tt != TV_TABLE) lua_argerror(L, 1, "table expected");
  CClosure *it = lua_new_cclosure(L->vm, ipairs_iter, "ipairs_iterator", 0);
  lua_ts_push(L, tv_cclosure(it));
  lua_ts_push(L, *tv);
  lua_ts_push(L, tv_int(0));
  return 3;
}

static int base_select(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) lua_argerror(L, 1, "index expected");
  if (args[0].tt == TV_STR && vstr(args[0])->len == 1 && vstr(args[0])->data[0] == '#') {
    lua_ts_push(L, tv_int(nargs - 1));
    return 1;
  }
  int64_t n = lua_checkinteger(L, args, nargs, 1);
  if (n < 0) n = nargs + n;
  else if (n > nargs) n = nargs;
  if (n < 1) lua_argerror(L, 1, "index out of range");
  int start = (int)n;
  for (int i = start; i < nargs; i++) lua_ts_push(L, args[i]);
  return nargs - start;
}

static int base_rawget(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  TValue key = nargs >= 2 ? args[1] : tv_nil();
  lua_ts_push(L, table_get(t, key));
  return 1;
}

static int base_rawset(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  if (nargs < 2) lua_argerror(L, 2, "value expected");
  TValue key = args[1];
  TValue val = nargs >= 3 ? args[2] : tv_nil();
  table_set(L, t, key, val);
  lua_ts_push(L, args[0]);
  return 1;
}

static int base_rawequal(lua_State *L, TValue *args, int nargs) {
  if (nargs < 2) lua_argerror(L, 2, "value expected");
  lua_ts_push(L, tv_bool(raw_equal(args[0], args[1])));
  return 1;
}

static int base_rawlen(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  if (v->tt == TV_STR) { lua_ts_push(L, tv_int((int64_t)vstr(*v)->len)); return 1; }
  if (v->tt == TV_TABLE) { lua_ts_push(L, tv_int(table_len(vtable(*v)))); return 1; }
  lua_argerror(L, 1, "table or string expected");
}

static int base_getmetatable(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  TValue mt = v_getmetatable(L, *v);
  if (ttistable(mt)) {
    TValue prot = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__metatable")));
    if (!ttisnil(prot)) { lua_ts_push(L, prot); return 1; }
  }
  lua_ts_push(L, mt);
  return 1;
}

static int base_setmetatable(lua_State *L, TValue *args, int nargs) {
  Table *t = lua_checktable(L, args, nargs, 1);
  if (nargs < 2) lua_argerror(L, 2, "nil or table expected");
  TValue mt = args[1];
  if (!(ttisnil(mt) || ttistable(mt))) lua_argerror(L, 2, "nil or table expected");
  if (ttistable(t->meta)) {
    TValue prot = table_get(vtable(t->meta), tv_str(ts_newz(L->vm, "__metatable")));
    if (!ttisnil(prot)) lua_runerror(L, "cannot change a protected metatable");
  }
  t->meta = mt;
  lua_ts_push(L, args[0]);
  return 1;
}

static int base_pcall(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) lua_argerror(L, 1, "value expected");
  TValue fn = args[0];
  int inner = L->tstop;
  /* Leave the slot at `inner` for the status boolean so the results do not
   * have to be shifted up after the call returns. */
  int r = lua_protected_call(L, fn, nargs > 1 ? args + 1 : NULL, nargs > 1 ? nargs - 1 : 0,
                             inner + 1);
  if (r == 0) {
    int nres = L->tstop - inner - 1;
    L->ts[inner] = tv_bool(1);
    return nres + 1;
  }
  L->tstop = inner;
  lua_ts_push(L, tv_bool(0));
  lua_ts_push(L, L->errval);
  return 2;
}

/* debug.traceback([message [, level]]): the message, then one line per frame.
 * A message handler runs after the failing frames are unwound, so the frames
 * captured when the error was raised are used when no Lua frame is active. */
static int base_traceback(lua_State *L, TValue *args, int nargs) {
  Buf b;
  buf_init(&b, L->vm);
  int level = 1;
  if (nargs >= 2) level = (int)lua_checkinteger(L, args, nargs, 2);
  if (nargs >= 1 && !ttisnil(args[0])) {
    TString *s = v_tostring(L, args[0]);
    buf_add(&b, s->data, s->len);
  }
  if (L->trace_n > 0) {
    buf_add(&b, "\nstack traceback:", strlen("\nstack traceback:"));
    for (int i = level - 1; i < L->trace_n; i++) {
      const char *chunk = L->trace[i].chunk;
      int line = L->trace[i].line;
      if (L->trace[i].func)
        buf_addf(&b, "\n\t%s:%d: in function '%s'", chunk, line, L->trace[i].func);
      else if (i == L->trace_n - 1)
        buf_addf(&b, "\n\t%s:%d: in main chunk", chunk, line);
      else
        buf_addf(&b, "\n\t%s:%d: in function <%s:%d>", chunk, line, chunk, L->trace[i].defined);
    }
    buf_add(&b, "\n\t[C]: in ?", strlen("\n\t[C]: in ?"));
    /* One handler call consumes the capture: a later traceback describes the
     * frames that are live then, not the ones that already unwound. */
    L->trace_n = 0;
  } else {
    int i = 0;
    int any = 0;
    for (VMFrame *f = L->vmframe; f; f = f->prev, i++) {
      if (i < level - 1) continue;
      if (!any) { buf_add(&b, "\nstack traceback:", strlen("\nstack traceback:")); any = 1; }
      const char *chunk = (f->chunk && f->chunk->name) ? f->chunk->name : "?";
      int line = 0;
      if (f->proto && f->proto->lines) {
        int pc = (int)(f->pc - f->proto->code);
        if (pc >= 0 && pc < f->proto->ncode) line = f->proto->lines[pc];
      }
      if (f->proto && f->proto->name && f->proto->name->len)
        buf_addf(&b, "\n\t%s:%d: in function '%s'", chunk, line, f->proto->name->data);
      else if (!f->prev)
        buf_addf(&b, "\n\t%s:%d: in main chunk", chunk, line);
      else
        buf_addf(&b, "\n\t%s:%d: in function <%s:%d>", chunk, line, chunk, f->proto ? f->proto->line : 0);
    }
    if (any) buf_add(&b, "\n\t[C]: in ?", strlen("\n\t[C]: in ?"));
  }
  lua_ts_push(L, tv_str(buf_str(&b)));
  buf_free(&b);
  return 1;
}

static int base_xpcall(lua_State *L, TValue *args, int nargs) {
  TValue fn = nargs >= 1 ? args[0] : tv_nil();
  if (nargs < 2) lua_argerror(L, 2, "value expected");
  TValue handler = args[1];
  int inner = L->tstop;
  int r = lua_protected_call(L, fn, nargs > 2 ? args + 2 : NULL, nargs > 2 ? nargs - 2 : 0, inner);
  if (r == 0) {
    int nres = L->tstop - inner;
    lua_ts_reserve(L, 1);
    memmove(L->ts + inner + 1, L->ts + inner, (size_t)nres * sizeof(TValue));
    L->ts[inner] = tv_bool(1);
    L->tstop = inner + nres + 1;
    return nres + 1;
  }
  TValue err = L->errval;
  lua_pop_to(L, inner);
  int hbase = L->tstop;
  lua_ts_push(L, err);
  int hr = lua_protected_call(L, handler, L->ts + hbase, 1, hbase);
  if (hr == 0) {
    int nres = L->tstop - hbase;
    /* Lua keeps only the handler's first result. */
    if (nres > 1) nres = 1;
    lua_ts_reserve(L, 1);
    memmove(L->ts + hbase + 1, L->ts + hbase, (size_t)nres * sizeof(TValue));
    L->ts[hbase] = tv_bool(0);
    L->tstop = hbase + nres + 1;
    return nres + 1;
  }
  lua_pop_to(L, inner);
  lua_ts_push(L, tv_bool(0));
  lua_ts_push(L, L->errval);
  return 2;
}

static int base_error(lua_State *L, TValue *args, int nargs) {
  TValue msg = nargs >= 1 ? args[0] : tv_nil();
  int64_t level = nargs >= 2 ? lua_checkinteger(L, args, nargs, 2) : 1;
  /* Level 0 means "no position". Level 1 blames the caller of error, which is
   * a C function when error is reached through assert, and Lua adds no
   * position for those. */
  if (msg.tt == TV_STR && level > 0 && (L->cstate & 3) != 3) {
    /* A level past the live frames lands on a C boundary, which has none. */
    int lvl = level > 1000 ? 1000 : (int)level;
    const char *chunk = lua_chunkname_at(L, lvl);
    int line = lua_callline_at(L, lvl);
    if (chunk && line > 0) {
      Buf b;
      buf_init(&b, L->vm);
      buf_addf(&b, "%s:%d: ", chunk, line);
      buf_add(&b, vstr(msg)->data, vstr(msg)->len);
      TString *s = buf_str(&b);
      buf_free(&b);
      lua_throw(L, tv_str(s));
    }
  }
  lua_throw(L, msg);
}

static int base_assert(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) lua_argerror(L, 1, "value expected");
  if (truthy(args[0])) {
    for (int i = 0; i < nargs; i++) lua_ts_push(L, args[i]);
    return nargs;
  }
  if (nargs >= 2) lua_throw(L, args[1]);
  lua_runerror(L, "assertion failed!");
}

static int base_collectgarbage(lua_State *L, TValue *args, int nargs) {
  const char *opt = lua_optlstring(L, args, nargs, 1, "collect", NULL);
  if (strcmp(opt, "count") == 0) {
    gc_maybe(L->vm);
    lua_ts_push(L, tv_num((double)L->vm->bytes / 1024.0));
    return 1;
  }
  if (strcmp(opt, "collect") == 0) { gc_full(L->vm); lua_ts_push(L, tv_int(0)); return 1; }
  if (strcmp(opt, "step") == 0) { gc_full(L->vm); lua_ts_push(L, tv_bool(1)); return 1; }
  if (strcmp(opt, "stop") == 0 || strcmp(opt, "restart") == 0 ||
      strcmp(opt, "incremental") == 0 || strcmp(opt, "generational") == 0) {
    lua_ts_push(L, tv_int(0));
    return 1;
  }
  if (strcmp(opt, "isrunning") == 0) { lua_ts_push(L, tv_bool(1)); return 1; }
  lua_argerror(L, 1, "invalid option");
}

/* ------------- load / loadfile / dofile ------------- */

static int base_load(lua_State *L, TValue *args, int nargs) {
  char *buf = NULL;
  size_t len = 0;
  const char *chunkname = "=(load)";
  if (nargs >= 1 && args[0].tt == TV_STR) {
    buf = (char *)malloc(vstr(args[0])->len + 1);
    if (!buf) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    memcpy(buf, vstr(args[0])->data, vstr(args[0])->len);
    len = vstr(args[0])->len;
    buf[len] = '\0';
  } else if (nargs >= 1 && ttisfunction(args[0])) {
    Buf b;
    buf_init(&b, L->vm);
    for (;;) {
      int base = L->tstop;
      lua_ts_push(L, args[0]);
      lua_call_at(L, args[0], base, 0);
      if (L->tstop <= base || ttisnil(L->ts[base])) { lua_pop_to(L, base); break; }
      TValue r = L->ts[base];
      if (r.tt != TV_STR) { lua_pop_to(L, base); lua_runerror(L, "reader function must return a string"); }
      buf_add(&b, vstr(r)->data, vstr(r)->len);
      lua_pop_to(L, base);
    }
    len = b.len;
    buf = (char *)malloc(len + 1);
    if (!buf) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    if (len) memcpy(buf, b.b, len);
    buf[len] = '\0';
    buf_free(&b);
  } else {
    lua_argerror(L, 1, "string or function expected");
  }
  if (nargs >= 2 && !ttisnil(args[1])) chunkname = lua_checklstring(L, args, nargs, 2, NULL);
  if (nargs >= 3) {
    const char *mode = lua_checklstring(L, args, nargs, 3, NULL);
    if (mode[0] == 'b' && mode[1] == '\0') {
      free(buf);
      lua_ts_push(L, tv_nil());
      lua_ts_push(L, tv_str(ts_newz(L->vm, "binary chunks are not supported")));
      return 2;
    }
  }
  TValue fn;
  char err[512];
  if (luaL_loadbufferx(L, buf, len, chunkname, &fn, err, sizeof(err)) != 0) {
    free(buf);
    lua_ts_push(L, tv_nil());
    lua_ts_push(L, tv_str(ts_newz(L->vm, err)));
    return 2;
  }
  free(buf);
  if (nargs >= 4) {
    Closure *cl = vcl(fn);
    cl->env = args[3];
  }
  lua_ts_push(L, fn);
  return 1;
}

static int base_loadfile(lua_State *L, TValue *args, int nargs) {
  char err[1024];
  TValue fn;
  const char *filename = NULL;
  if (nargs >= 1 && !ttisnil(args[0])) filename = lua_checklstring(L, args, nargs, 1, NULL);
  if (!filename) {
    Buf b;
    buf_init(&b, L->vm);
    char tmp[4096];
    size_t n;
    while ((n = fread(tmp, 1, sizeof(tmp), stdin)) > 0) buf_add(&b, tmp, n);
    char name[64];
    snprintf(name, sizeof(name), "=stdin");
    int r = luaL_loadbufferx(L, b.b, b.len, name, &fn, err, sizeof(err));
    buf_free(&b);
    if (r != 0) {
      lua_ts_push(L, tv_nil());
      lua_ts_push(L, tv_str(ts_newz(L->vm, err)));
      return 2;
    }
  } else {
    if (luaL_loadfilex(L, filename, &fn, err, sizeof(err)) != 0) {
      lua_ts_push(L, tv_nil());
      lua_ts_push(L, tv_str(ts_newz(L->vm, err)));
      return 2;
    }
  }
  if (nargs >= 3) vcl(fn)->env = args[2];
  lua_ts_push(L, fn);
  return 1;
}

static int base_dofile(lua_State *L, TValue *args, int nargs) {
  const char *filename = NULL;
  if (nargs >= 1 && !ttisnil(args[0])) filename = lua_checklstring(L, args, nargs, 1, NULL);
  char err[1024];
  TValue fn;
  if (!filename) lua_runerror(L, "dofile with no filename is not supported");
  if (luaL_loadfilex(L, filename, &fn, err, sizeof(err)) != 0)
    lua_error_msg(L, err);
  int base = L->tstop;
  lua_ts_push(L, fn);
  lua_call_at(L, fn, base, 0);
  return L->tstop - base;
}

void lua_open_base(lua_State *L) {
  VM *vm = L->vm;
  Table *g = vm->globals;
  lua_register_global(vm, "print", base_print);
  lua_register_global(vm, "tostring", base_tostring);
  lua_register_global(vm, "tonumber", base_tonumber);
  lua_register_global(vm, "type", base_type);
  vccl(table_getstr(vm, g, "tonumber"))->intrinsic = INTR_TONUMBER;
  vccl(table_getstr(vm, g, "type"))->intrinsic = INTR_TYPE;
  lua_register_global(vm, "next", base_next);
  lua_register_global(vm, "pairs", base_pairs);
  lua_register_global(vm, "ipairs", base_ipairs);
  lua_register_global(vm, "select", base_select);
  vccl(table_getstr(vm, g, "select"))->intrinsic = INTR_SELECT;
  lua_register_global(vm, "rawget", base_rawget);
  lua_register_global(vm, "rawset", base_rawset);
  lua_register_global(vm, "rawequal", base_rawequal);
  lua_register_global(vm, "rawlen", base_rawlen);
  lua_register_global(vm, "getmetatable", base_getmetatable);
  lua_register_global(vm, "setmetatable", base_setmetatable);
  lua_register_global(vm, "pcall", base_pcall);
  lua_register_global(vm, "xpcall", base_xpcall);
  lua_register_global(vm, "error", base_error);
  lua_register_global(vm, "assert", base_assert);
  lua_register_global(vm, "collectgarbage", base_collectgarbage);
  lua_register_global(vm, "load", base_load);
  lua_register_global(vm, "loadfile", base_loadfile);
  lua_register_global(vm, "dofile", base_dofile);

  table_setstr(vm, g, "_G", tv_table(g));
  table_setstr(vm, g, "_VERSION", tv_str(ts_newz(vm, "Lua 5.4")));

  Table *debug = table_new(vm);
  table_setstr(vm, g, "debug", tv_table(debug));
  lua_register_field(vm, debug, "traceback", base_traceback);
  lua_open_fast(L);
  (void)new_lib;
}

#include "lua.h"

#include <stdlib.h>
#include <string.h>

static void set_xfer(lua_State *L, TValue *vals, int n) {
  if (n > L->xfercap) {
    int nc = L->xfercap ? L->xfercap * 2 : 8;
    while (nc < n) nc *= 2;
    TValue *nv = (TValue *)realloc(L->xfer, (size_t)nc * sizeof(TValue));
    if (!nv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    L->xfer = nv;
    L->xfercap = nc;
  }
  if (n) memcpy(L->xfer, vals, (size_t)n * sizeof(TValue));
  L->nxfer = n;
}

static int resume_prepare(lua_State *L, lua_State *co, TValue *args, int nargs) {
  if (co->status == CO_DEAD) {
    lua_ts_push(L, tv_bool(0));
    lua_ts_push(L, tv_str(ts_newz(L->vm, "cannot resume dead coroutine")));
    return 0;
  }
  if (co->status == CO_RUNNING || co->status == CO_NORMAL) {
    lua_ts_push(L, tv_bool(0));
    lua_ts_push(L, tv_str(ts_newz(L->vm, "cannot resume non-suspended coroutine")));
    return 0;
  }
  if (!co->started) {
    if (!lua_start_thread(co)) {
      lua_ts_push(L, tv_bool(0));
      lua_ts_push(L, tv_str(ts_newz(L->vm, "not enough memory")));
      return 0;
    }
  }
  co->caller = L;
  L->status = CO_NORMAL;
  co->status = CO_RUNNING;
  L->vm->current = co;
  set_xfer(co, args, nargs);
  lua_switch(L, co);
  L->vm->current = L;
  L->status = CO_RUNNING;
  return 1;
}

static int co_resume(lua_State *L, TValue *args, int nargs) {
  lua_State *co = lua_checkthread(L, args, nargs, 1);
  if (!resume_prepare(L, co, nargs > 1 ? args + 1 : NULL, nargs > 1 ? nargs - 1 : 0))
    return 2;
  if (co->failed) {
    lua_ts_push(L, tv_bool(0));
    lua_ts_push(L, co->errval);
    return 2;
  }
  lua_ts_push(L, tv_bool(1));
  for (int i = 0; i < co->nxfer; i++) lua_ts_push(L, co->xfer[i]);
  return co->nxfer + 1;
}

static int co_yield(lua_State *L, TValue *args, int nargs) {
  if (L->ismain) lua_runerror(L, "attempt to yield from outside a coroutine");
  lua_State *caller = L->caller;
  if (!caller) lua_runerror(L, "attempt to yield from outside a coroutine");
  set_xfer(L, args, nargs);
  L->status = CO_SUSPENDED;
  caller->status = CO_RUNNING;
  L->vm->current = caller;
  lua_switch(L, caller);
  L->status = CO_RUNNING;
  L->vm->current = L;
  for (int i = 0; i < L->nxfer; i++) lua_ts_push(L, L->xfer[i]);
  return L->nxfer;
}

static int co_create(lua_State *L, TValue *args, int nargs) {
  TValue *f = lua_checkany(L, args, nargs, 1);
  if (!ttisfunction(*f)) lua_argerror(L, 1, "function expected");
  lua_State *co = lua_newthread(L->vm);
  co->startfn = *f;
  lua_ts_push(L, tv_thread(co));
  return 1;
}

static const char *const status_text[4] = {"running", "dead", "normal", "suspended"};

static int co_status(lua_State *L, TValue *args, int nargs) {
  lua_State *co = lua_checkthread(L, args, nargs, 1);
  int slot;
  if (co == L->vm->current) slot = 0;
  else if (co->status == CO_DEAD) slot = 1;
  else if (co->status == CO_NORMAL) slot = 2;
  else slot = 3;
  TString *s = L->vm->status_names[slot];
  if (s == NULL) {
    s = ts_newz(L->vm, status_text[slot]);
    L->vm->status_names[slot] = s;
  }
  lua_ts_push(L, tv_str(s));
  return 1;
}

static int co_running(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_ts_push(L, tv_thread(L->vm->current));
  lua_ts_push(L, tv_bool(L->vm->current->ismain));
  return 2;
}

static int co_isyieldable(lua_State *L, TValue *args, int nargs) {
  lua_State *co = L->vm->current;
  if (nargs >= 1 && !ttisnil(args[0])) co = lua_checkthread(L, args, nargs, 1);
  lua_ts_push(L, tv_bool(!co->ismain && co->status != CO_DEAD));
  return 1;
}

static int co_wrap_call(lua_State *L, TValue *args, int nargs) {
  if (!L->cfunc || L->cfunc->nup < 1) lua_runerror(L, "bad coroutine wrapper");
  lua_State *co = vthread(L->cfunc->up[0]);
  if (!resume_prepare(L, co, args, nargs)) {
    TValue err = L->ts[L->tstop - 1];
    lua_throw(L, err);
  }
  if (co->failed) lua_throw(L, co->errval);
  int n = co->nxfer;
  for (int i = 0; i < n; i++) lua_ts_push(L, co->xfer[i]);
  return n;
}

static int co_wrap(lua_State *L, TValue *args, int nargs) {
  TValue *f = lua_checkany(L, args, nargs, 1);
  if (!ttisfunction(*f)) lua_argerror(L, 1, "function expected");
  lua_State *co = lua_newthread(L->vm);
  co->startfn = *f;
  CClosure *cl = lua_new_cclosure(L->vm, co_wrap_call, "wrap", 1);
  cl->up[0] = tv_thread(co);
  lua_ts_push(L, tv_cclosure(cl));
  return 1;
}

static int co_close(lua_State *L, TValue *args, int nargs) {
  lua_State *co = lua_checkthread(L, args, nargs, 1);
  if (co == L->vm->current) lua_runerror(L, "cannot close a running coroutine");
  if (co->status == CO_NORMAL) lua_runerror(L, "cannot close a normal coroutine");
  if (co->status == CO_DEAD) { lua_ts_push(L, tv_bool(1)); return 1; }
  co->status = CO_DEAD;
  co->failed = 0;
  lua_ts_push(L, tv_bool(1));
  return 1;
}

void lua_open_coroutine(lua_State *L) {
  VM *vm = L->vm;
  Table *t = table_new(vm);
  table_setstr(vm, vm->globals, "coroutine", tv_table(t));
  lua_register_field(vm, t, "create", co_create);
  lua_register_field(vm, t, "resume", co_resume);
  lua_register_field(vm, t, "yield", co_yield);
  lua_register_field(vm, t, "status", co_status);
  lua_register_field(vm, t, "running", co_running);
  lua_register_field(vm, t, "isyieldable", co_isyieldable);
  lua_register_field(vm, t, "wrap", co_wrap);
  lua_register_field(vm, t, "close", co_close);
}

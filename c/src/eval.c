#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdarg.h>

struct Eval {
  lua_State *L;
  Frame *frame;
  Chunk *chunk;
  int line;
  Eval *prev;
};

enum { XR_NORMAL = 0, XR_BREAK = 1, XR_RETURN = 2 };

/* C calls with at most this many arguments copy them to the stack instead of
 * asking the allocator for a block. */
enum { CALL_ARGS_INLINE = 32 };

static void eval_expr(Eval *E, Expr *e, TValue *out);
static int exec_block(Eval *E, Stmt *s);
static int eval_call(Eval *E, Expr *e);

/* ---------------- frames / cells ---------------- */

Cell *cell_new(VM *vm, TValue v) {
  Cell *c = (Cell *)gc_alloc(vm, sizeof(Cell), GC_CELL);
  c->v = v;
  return c;
}

Frame *frame_new(VM *vm, Chunk *c, Closure *cl) {
  Frame *f = (Frame *)gc_alloc(vm, sizeof(Frame), GC_FRAME);
  f->chunk = c;
  f->cl = cl;
  f->nslots = cl && cl->proto ? cl->proto->maxslots : 0;
  f->slots = f->nslots ? (Cell **)calloc((size_t)f->nslots, sizeof(Cell *)) : NULL;
  if (f->nslots && !f->slots) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  f->varargs = NULL;
  f->nvarargs = f->varargcap = 0;
  f->rets = NULL;
  f->nrets = f->retcap = 0;
  return f;
}

void frame_gc_mark(VM *vm, Frame *f) {
  if (f->chunk) gc_mark_obj(vm, (GCObject *)f->chunk);
  if (f->cl) gc_mark_obj(vm, (GCObject *)f->cl);
  for (int i = 0; i < f->nslots; i++)
    if (f->slots[i]) gc_mark_obj(vm, (GCObject *)f->slots[i]);
  for (int i = 0; i < f->nvarargs; i++) gc_mark_value(vm, f->varargs[i]);
  for (int i = 0; i < f->nrets; i++) gc_mark_value(vm, f->rets[i]);
}

static void frame_addret(Frame *f, TValue v) {
  if (f->nrets >= f->retcap) {
    int nc = f->retcap ? f->retcap * 2 : 4;
    TValue *nr = (TValue *)realloc(f->rets, (size_t)nc * sizeof(TValue));
    if (!nr) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    f->rets = nr;
    f->retcap = nc;
  }
  f->rets[f->nrets++] = v;
}

static void frame_addvararg(Frame *f, TValue v) {
  if (f->nvarargs >= f->varargcap) {
    int nc = f->varargcap ? f->varargcap * 2 : 4;
    TValue *nv = (TValue *)realloc(f->varargs, (size_t)nc * sizeof(TValue));
    if (!nv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    f->varargs = nv;
    f->varargcap = nc;
  }
  f->varargs[f->nvarargs++] = v;
}

/* ---------------- eval context ---------------- */

int lua_get_callline(lua_State *L) {
  if (L->vmframe && L->vmframe->proto && L->vmframe->proto->lines) {
    int pc = (int)(L->vmframe->pc - L->vmframe->proto->code);
    if (pc >= 0 && pc < L->vmframe->proto->ncode) return L->vmframe->proto->lines[pc];
  }
  return L->eval ? L->eval->line : 0;
}

const char *lua_current_chunkname(lua_State *L) {
  if (L->vmframe && L->vmframe->chunk) return L->vmframe->chunk->name;
  if (L->eval && L->eval->chunk) return L->eval->chunk->name;
  return NULL;
}

/* The frame `level` steps out from the innermost one, for error(msg, level).
 * Level 1 is the function that raised the error; a level past the last Lua
 * frame lands on a C boundary, which Lua reports without a position. */
VMFrame *lua_frame_at(lua_State *L, int level) {
  VMFrame *f = L->vmframe;
  int remaining = level - 1;
  while (f && remaining > 0) {
    VMFrame *prev = f->prev;
    int c_frames = prev ? f->c_calls - prev->c_calls : 0;
    if (c_frames < 0) c_frames = 0;
    /* The frame above `f` is one level, and every C function called between
     * the two Lua frames counts as another: landing on one has no position. */
    if (remaining <= c_frames) return NULL;
    remaining -= c_frames + 1;
    f = prev;
  }
  return remaining == 0 ? f : NULL;
}

int lua_callline_at(lua_State *L, int level) {
  VMFrame *f = lua_frame_at(L, level);
  if (f && f->proto && f->proto->lines) {
    int pc = (int)(f->pc - f->proto->code);
    if (pc >= 0 && pc < f->proto->ncode) return f->proto->lines[pc];
  }
  return 0;
}

const char *lua_chunkname_at(lua_State *L, int level) {
  VMFrame *f = lua_frame_at(L, level);
  if (f && f->chunk) return f->chunk->name;
  return NULL;
}

static const char *expr_desc(Eval *E, Expr *e, char *buf, size_t n) {
  (void)E;
  if (!e) return "";
  if (e->kind == E_NAME) {
    NameRef *nr = &e->u.name.ref;
    VarRef *r = &nr->ref;
    switch (r->kind) {
      case VR_LOCAL: snprintf(buf, n, "local '%s'", r->name->data); return buf;
      case VR_UPVAL: snprintf(buf, n, "upvalue '%s'", r->name->data); return buf;
      case VR_GLOBAL: snprintf(buf, n, "global '%s'", r->name->data); return buf;
      case VR_ENV: return "upvalue '_ENV'";
    }
  } else if (e->kind == E_INDEX) {
    Expr *k = e->u.index.key;
    if (k && k->kind == E_STR) {
      snprintf(buf, n, "field '%s'", k->u.s.s->data);
      return buf;
    }
  }
  return "";
}

TValue lua_getvar(lua_State *L, Frame *f, NameRef *ref, const char *what) {
  (void)what;
  switch (ref->ref.kind) {
    case VR_LOCAL: {
      Cell *c = f->slots[ref->ref.idx];
      return c ? c->v : tv_nil();
    }
    case VR_UPVAL: {
      Upval *u = f->cl->upvals[ref->ref.idx];
      return u ? *u->v : tv_nil();
    }
    case VR_ENV:
      return f->cl ? f->cl->env : tv_nil();
    case VR_GLOBAL: {
      TValue env;
      if (ref->has_env) env = lua_getvar(L, f, &(NameRef){ .ref = ref->env }, NULL);
      else env = f->cl ? f->cl->env : tv_table(L->vm->globals);
      if (env.tt != TV_TABLE) {
        TValue mm = v_getmetatable(L, env);
        if (!ttistable(mm)) lua_typeerror(L, env, "index", "upvalue '_ENV'");
      }
      return v_getindex(L, env, tv_str(ref->ref.name), "upvalue '_ENV'");
    }
  }
  return tv_nil();
}

void lua_setvar(lua_State *L, Frame *f, NameRef *ref, TValue v) {
  switch (ref->ref.kind) {
    case VR_LOCAL: {
      Cell *c = f->slots[ref->ref.idx];
      if (!c) { c = cell_new(L->vm, v); f->slots[ref->ref.idx] = c; }
      else c->v = v;
      return;
    }
    case VR_UPVAL: {
      Upval *u = f->cl->upvals[ref->ref.idx];
      if (u) *u->v = v;
      return;
    }
    case VR_ENV:
      if (f->cl) f->cl->env = v;
      return;
    case VR_GLOBAL: {
      TValue env;
      if (ref->has_env) env = lua_getvar(L, f, &(NameRef){ .ref = ref->env }, NULL);
      else env = f->cl ? f->cl->env : tv_table(L->vm->globals);
      v_setindex(L, env, tv_str(ref->ref.name), v, "upvalue '_ENV'");
      return;
    }
  }
}

/* ---------------- calls ---------------- */

static void check_stack(lua_State *L) {
#if defined(_WIN32) || defined(__wasm__)
  if (!L->stack_high) return;
  char *high = L->stack_high;
#else
  if (!L->stack_low || !L->stack_size) return;
  char *high = L->stack_low + L->stack_size;
#endif
  volatile char marker = 0;
  size_t used = (size_t)(high - (char *)&marker);
  if (used + 256 * 1024 > L->stack_size)
    lua_runerror(L, "stack overflow");
}

void call_cfunction(lua_State *L, CClosure *c, int base, int nargs) {
  const char *oldname = L->cfuncname;
  CClosure *oldcfunc = L->cfunc;
  VMFrame *oldframe = L->cfuncframe;
  int oldinc = L->incfunc;
  int oldfromc = L->cfromc;
  L->cfuncname = c->name ? c->name->data : "?";
  L->cfunc = c;
  L->cfuncframe = L->vmframe;
  /* Whether the immediate caller is a C function decides whether an error
   * raised here gets a position: `assert` calls `error`, so `error`'s caller
   * is C and the message stays bare, while `pcall` called from Lua reports the
   * line that called it. */
  L->cfromc = oldinc;
  L->incfunc = 1;
  TValue *stackargs = L->ts + base;
  /* Most C calls take a handful of arguments, and this ran on every one of
   * them; a stack buffer keeps the common case off the allocator. */
  TValue small[CALL_ARGS_INLINE];
  TValue *args = nargs <= CALL_ARGS_INLINE
                     ? small
                     : (TValue *)malloc((size_t)nargs * sizeof(TValue));
  if (!args) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  for (int i = 0; i < nargs; i++) args[i] = stackargs[i];
  int n = c->fn(L, args, nargs);
  if (args != small) free(args);
  if (n < 0) n = 0;
  int from = L->tstop - n;
  if (from < base) from = base;
  lua_move_results(L, from, n, base);
  L->cfuncname = oldname;
  L->cfunc = oldcfunc;
  L->cfuncframe = oldframe;
  L->incfunc = oldinc;
  L->cfromc = oldfromc;
}

int lua_exec_closure(lua_State *L, Closure *cl, TValue *args, int nargs, int base) {
  check_stack(L);
  static int tree_mode = -1;
  if (tree_mode < 0) tree_mode = getenv("SLC_TREE") != NULL;
  if (cl->proto && cl->proto->code && !tree_mode) {
    return vm_run_closure(L, cl, args, nargs, base);
  }
  L->nCcalls++;
  if (L->nCcalls > 1000000) lua_runerror(L, "stack overflow");
  Proto *p = cl->proto;
  Frame *f = frame_new(L->vm, p->chunk, cl);
  for (int i = 0; i < p->nparams; i++)
    f->slots[i] = cell_new(L->vm, i < nargs ? args[i] : tv_nil());
  if (p->is_vararg) {
    for (int i = p->nparams; i < nargs; i++) frame_addvararg(f, args[i]);
  }
  L->tstop = base;

  Eval E;
  E.L = L;
  E.frame = f;
  E.chunk = p->chunk;
  E.line = p->line;
  E.prev = L->eval;
  L->eval = &E;

  int nret = 0;
  if (exec_block(&E, p->body) == XR_RETURN) nret = f->nrets;

  L->eval = E.prev;
  L->nCcalls--;
  lua_ts_reserve(L, nret);
  for (int i = 0; i < nret; i++) L->ts[L->tstop++] = f->rets[i];
  return nret;
}

void lua_call_at(lua_State *L, TValue fn, int base, int nargs) {
  if (fn.tt == TV_LCLOSURE) {
    lua_exec_closure(L, vcl(fn), L->ts + base, nargs, base);
  } else if (fn.tt == TV_CCLOSURE) {
    call_cfunction(L, vccl(fn), base, nargs);
  } else {
    v_call(L, fn, L->ts + base, nargs, base, NULL);
  }
}

int lua_exec_chunk(lua_State *L, Chunk *c, TValue env, int base) {
  L->vm->compiling = c;
  Closure *cl = (Closure *)gc_alloc(L->vm, sizeof(Closure), GC_LCLOSURE);
  cl->proto = c->root;
  cl->nupvals = 0;
  cl->upvals = NULL;
  cl->env = env;
  int n = lua_exec_closure(L, cl, NULL, 0, base);
  L->vm->compiling = NULL;
  return n;
}

/* ---------------- expression lists ---------------- */

static int eval_multi_push(Eval *E, Expr *e) {
  lua_State *L = E->L;
  if (e->kind == E_VARARG) {
    Frame *f = E->frame;
    for (int i = 0; i < f->nvarargs; i++) lua_ts_push(L, f->varargs[i]);
    return f->nvarargs;
  }
  if (e->kind == E_CALL || e->kind == E_METHODCALL) return eval_call(E, e);
  TValue v;
  eval_expr(E, e, &v);
  lua_ts_push(L, v);
  return 1;
}

static int eval_exprlist(Eval *E, Expr **es, int n, int expandlast) {
  lua_State *L = E->L;
  if (!n) return 0;
  int base = L->tstop;
  for (int i = 0; i < n; i++) {
    if (i == n - 1 && expandlast) {
      eval_multi_push(E, es[i]);
    } else {
      TValue v;
      eval_expr(E, es[i], &v);
      lua_ts_push(L, v);
    }
  }
  return L->tstop - base;
}

/* ---------------- expressions ---------------- */

static int eval_call(Eval *E, Expr *e) {
  lua_State *L = E->L;
  int rbase = L->tstop;
  TValue fn;
  int firstarg = 0;
  if (e->kind == E_CALL) {
    char dbuf[128];
    const char *d = expr_desc(E, e->u.call.fn, dbuf, sizeof(dbuf));
    eval_expr(E, e->u.call.fn, &fn);
    int base = L->tstop;
    int n = eval_exprlist(E, e->u.call.args, e->u.call.nargs, 1);
    v_call(L, fn, L->ts + base, n, base, d);
    (void)firstarg;
    int nres = L->tstop - base;
    if (base != rbase) lua_move_results(L, base, nres, rbase);
    return nres;
  }
  char dbuf[128];
  TValue obj;
  eval_expr(E, e->u.mcall.obj, &obj);
  TString *name = e->u.mcall.name;
  TValue method = v_getindex(L, obj, tv_str(name), expr_desc(E, e->u.mcall.obj, dbuf, sizeof(dbuf)));
  int base = L->tstop;
  lua_ts_push(L, obj);
  int n = eval_exprlist(E, e->u.mcall.args, e->u.mcall.nargs, 1);
  v_call(L, method, L->ts + base, n + 1, base, "method");
  int nres = L->tstop - base;
  if (base != rbase) lua_move_results(L, base, nres, rbase);
  return nres;
}

static void eval_binop(Eval *E, Expr *e, TValue *out) {
  lua_State *L = E->L;
  int op = e->u.bin.op;
  if (op == B_AND || op == B_OR) {
    TValue a;
    eval_expr(E, e->u.bin.a, &a);
    if (op == B_AND) {
      if (!truthy(a)) { *out = a; return; }
    } else {
      if (truthy(a)) { *out = a; return; }
    }
    eval_expr(E, e->u.bin.b, out);
    return;
  }
  char da[128], db[128];
  TValue a, b;
  eval_expr(E, e->u.bin.a, &a);
  eval_expr(E, e->u.bin.b, &b);
  const char *sa = expr_desc(E, e->u.bin.a, da, sizeof(da));
  const char *sb = expr_desc(E, e->u.bin.b, db, sizeof(db));
  switch (op) {
    case B_ADD: *out = v_arith(L, AR_ADD, a, b, sa, sb); return;
    case B_SUB: *out = v_arith(L, AR_SUB, a, b, sa, sb); return;
    case B_MUL: *out = v_arith(L, AR_MUL, a, b, sa, sb); return;
    case B_DIV: *out = v_arith(L, AR_DIV, a, b, sa, sb); return;
    case B_IDIV: *out = v_arith(L, AR_IDIV, a, b, sa, sb); return;
    case B_MOD: *out = v_arith(L, AR_MOD, a, b, sa, sb); return;
    case B_POW: *out = v_arith(L, AR_POW, a, b, sa, sb); return;
    case B_BAND: *out = v_arith(L, AR_BAND, a, b, sa, sb); return;
    case B_BOR: *out = v_arith(L, AR_BOR, a, b, sa, sb); return;
    case B_BXOR: *out = v_arith(L, AR_BXOR, a, b, sa, sb); return;
    case B_SHL: *out = v_arith(L, AR_SHL, a, b, sa, sb); return;
    case B_SHR: *out = v_arith(L, AR_SHR, a, b, sa, sb); return;
    case B_CONCAT: *out = v_concat(L, a, b, sa, sb); return;
    case B_EQ: *out = tv_bool(v_equal(L, a, b)); return;
    case B_NE: *out = tv_bool(!v_equal(L, a, b)); return;
    case B_LT: *out = tv_bool(v_lessthan(L, a, b, 0, sa, sb)); return;
    case B_LE: *out = tv_bool(v_lessthan(L, a, b, 1, sa, sb)); return;
    case B_GT: *out = tv_bool(v_lessthan(L, b, a, 0, sb, sa)); return;
    case B_GE: *out = tv_bool(v_lessthan(L, b, a, 1, sb, sa)); return;
  }
  *out = tv_nil();
}

static void eval_table(Eval *E, Expr *e, TValue *out) {
  lua_State *L = E->L;
  int mark = L->tstop;
  Table *t = table_new(L->vm);
  lua_ts_push(L, tv_table(t));
  int idx = 1;
  for (int i = 0; i < e->u.table.nfields; i++) {
    TableField *f = &e->u.table.fields[i];
    if (f->kind == 1) {
      TValue key, val;
      eval_expr(E, f->key, &key);
      eval_expr(E, f->value, &val);
      table_set(L, t, key, val);
    } else {
      if (i == e->u.table.nfields - 1) {
        int n = eval_multi_push(E, f->value);
        for (int k = 0; k < n; k++) {
          table_set(L, t, tv_int(idx++), L->ts[L->tstop - n + k]);
        }
        lua_pop_to(L, L->tstop - n);
      } else {
        TValue val;
        eval_expr(E, f->value, &val);
        table_set(L, t, tv_int(idx++), val);
      }
    }
  }
  *out = tv_table(t);
  lua_pop_to(L, mark);
}

static void eval_expr(Eval *E, Expr *e, TValue *out) {
  lua_State *L = E->L;
  E->line = e->line;
  switch (e->kind) {
    case E_NIL: *out = tv_nil(); return;
    case E_TRUE: *out = tv_bool(1); return;
    case E_FALSE: *out = tv_bool(0); return;
    case E_INT: *out = tv_int(e->u.i.v); return;
    case E_NUM: *out = tv_num(e->u.n.v); return;
    case E_STR: *out = tv_str(e->u.s.s); return;
    case E_VARARG: {
      Frame *f = E->frame;
      *out = f->nvarargs ? f->varargs[0] : tv_nil();
      return;
    }
    case E_PAREN: eval_expr(E, e->u.paren.e, out); return;
    case E_NAME:
      *out = lua_getvar(L, E->frame, &e->u.name.ref, NULL);
      return;
    case E_INDEX: {
      char dbuf[128];
      TValue obj, key;
      eval_expr(E, e->u.index.obj, &obj);
      eval_expr(E, e->u.index.key, &key);
      *out = v_getindex(L, obj, key, expr_desc(E, e->u.index.obj, dbuf, sizeof(dbuf)));
      return;
    }
    case E_CALL: case E_METHODCALL: {
      int base = L->tstop;
      int n = eval_call(E, e);
      *out = n > 0 ? L->ts[base] : tv_nil();
      lua_pop_to(L, base);
      return;
    }
    case E_FUNCTION: {
      Proto *p = e->u.func.proto;
      Closure *cl = (Closure *)gc_alloc(L->vm, sizeof(Closure), GC_LCLOSURE);
      cl->proto = p;
      cl->nupvals = p->nupvals;
      cl->upvals = p->nupvals ? (Upval **)calloc((size_t)p->nupvals, sizeof(Upval *)) : NULL;
      /* the closure lives only in this C frame until it is stored below, and
       * cell_new inside the loop can trigger a collection */
      gc_protect_push(L->vm, cl);
      for (int i = 0; i < p->nupvals; i++) {
        if (p->upvals[i].instack) {
          Cell *c = E->frame->slots[p->upvals[i].idx];
          if (!c) { c = cell_new(L->vm, tv_nil()); E->frame->slots[p->upvals[i].idx] = c; }
          Upval *uv = (Upval *)gc_alloc(L->vm, sizeof(Upval), GC_UPVAL);
          uv->v = &c->v;
          uv->value = tv_nil();
          uv->nextopen = NULL;
          cl->upvals[i] = uv;
        } else {
          cl->upvals[i] = E->frame->cl->upvals[p->upvals[i].idx];
        }
      }
      cl->env = E->frame->cl ? E->frame->cl->env : tv_table(L->vm->globals);
      *out = tv_lclosure(cl);
      gc_protect_pop(L->vm);
      return;
    }
    case E_TABLE: eval_table(E, e, out); return;
    case E_BINOP: eval_binop(E, e, out); return;
    case E_UNOP: {
      char da[128];
      TValue a;
      eval_expr(E, e->u.un.a, &a);
      const char *sa = expr_desc(E, e->u.un.a, da, sizeof(da));
      switch (e->u.un.op) {
        case U_NEG: *out = v_unm(L, a, sa); return;
        case U_NOT: *out = tv_bool(!truthy(a)); return;
        case U_LEN: *out = v_len(L, a, sa); return;
        case U_BNOT: *out = v_bnot(L, a, sa); return;
      }
      *out = tv_nil();
      return;
    }
  }
  *out = tv_nil();
}

/* ---------------- statements ---------------- */

static void exec_local(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  int base = L->tstop;
  int n = eval_exprlist(E, s->rhs, s->nrhs, 1);
  for (int i = 0; i < s->nnames; i++) {
    TValue v = i < n ? L->ts[base + i] : tv_nil();
    E->frame->slots[s->slots[i]] = cell_new(L->vm, v);
  }
  lua_pop_to(L, base);
}

static void exec_assignment(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  int base = L->tstop;
  int *offs = (int *)malloc((size_t)(s->nlhs ? s->nlhs : 1) * sizeof(int));
  if (!offs) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  for (int i = 0; i < s->nlhs; i++) {
    Expr *lhs = s->lhs[i];
    offs[i] = -1;
    if (lhs->kind == E_INDEX) {
      TValue obj, key;
      eval_expr(E, lhs->u.index.obj, &obj);
      eval_expr(E, lhs->u.index.key, &key);
      offs[i] = L->tstop - base;
      lua_ts_push(L, obj);
      lua_ts_push(L, key);
    }
  }
  int rbase = L->tstop;
  int n = eval_exprlist(E, s->rhs, s->nrhs, 1);
  for (int i = n; i < s->nlhs; i++) lua_ts_push(L, tv_nil());
  if (n > s->nlhs) L->tstop = rbase + s->nlhs;
  for (int i = 0; i < s->nlhs; i++) {
    TValue v = L->ts[rbase + i];
    Expr *lhs = s->lhs[i];
    if (lhs->kind == E_NAME) {
      lua_setvar(L, E->frame, &lhs->u.name.ref, v);
    } else {
      TValue obj = L->ts[base + offs[i]];
      TValue key = L->ts[base + offs[i] + 1];
      char dbuf[128];
      v_setindex(L, obj, key, v, expr_desc(E, lhs->u.index.obj, dbuf, sizeof(dbuf)));
    }
  }
  free(offs);
  lua_pop_to(L, base);
}

static void exec_return(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  int base = L->tstop;
  int n = eval_exprlist(E, s->rhs, s->nrhs, 1);
  E->frame->nrets = 0;
  for (int i = 0; i < n; i++) frame_addret(E->frame, L->ts[base + i]);
  lua_pop_to(L, base);
}

static int for_number(lua_State *L, TValue v, const char *what, int64_t *i, double *d, int *isint) {
  if (v_tointeger(v, i)) {
    *isint = 1;
    *d = (double)*i;
    return 1;
  }
  TValue n;
  if (v_tonumber(v, &n)) {
    *d = (n.tt == TV_INT) ? (double)n.u.i : n.u.n;
    *isint = 0;
    return 1;
  }
  lua_runerror(L, "'for' %s must be a number", what);
  return 0;
}

static int exec_numfor(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  TValue sv, lv, pv;
  eval_expr(E, s->start, &sv);
  eval_expr(E, s->limit, &lv);
  if (s->step) eval_expr(E, s->step, &pv); else pv = tv_int(1);
  int64_t istart, ilimit, istep;
  double dstart, dlimit, dstep;
  int si = 0, li = 0, pi = 0;
  for_number(L, sv, "initial value", &istart, &dstart, &si);
  for_number(L, lv, "limit", &ilimit, &dlimit, &li);
  for_number(L, pv, "step", &istep, &dstep, &pi);
  int intloop = (sv.tt == TV_INT && pv.tt == TV_INT && li);
  if (intloop && lv.tt != TV_INT) {
    double dl = (lv.tt == TV_NUM) ? lv.u.n : dlimit;
    double lim = (istep > 0) ? floor(dl) : ceil(dl);
    if (!(lim >= -9223372036854775808.0 && lim < 9223372036854775808.0))
      intloop = 0;
    else {
      ilimit = (int64_t)lim;
      li = 1;
    }
  }
  int64_t slot = s->slots[0];
  int control = XR_NORMAL;
  if (intloop && si && li && pi) {
    if (istep == 0) lua_runerror(L, "'for' step is zero");
    uint64_t count;
    if (istep > 0) {
      if (istart > ilimit) return XR_NORMAL;
      count = ((uint64_t)ilimit - (uint64_t)istart) / (uint64_t)istep;
    } else {
      if (istart < ilimit) return XR_NORMAL;
      uint64_t mag = (uint64_t)0 - (uint64_t)istep;
      count = ((uint64_t)istart - (uint64_t)ilimit) / mag;
    }
    for (uint64_t k = 0; k <= count; k++) {
      int64_t v = (int64_t)((uint64_t)istart + (uint64_t)(k * (uint64_t)istep));
      E->frame->slots[slot] = cell_new(L->vm, tv_int(v));
      int r = exec_block(E, s->body);
      if (r == XR_BREAK) break;
      if (r == XR_RETURN) return r;
    }
  } else {
    if (dstep == 0 || (dstep != dstep)) {
      if (dstep == 0) lua_runerror(L, "'for' step is zero");
    }
    if ((dstep > 0 && dstart > dlimit) || (dstep < 0 && dstart < dlimit)) return XR_NORMAL;
    for (double v = dstart; (dstep > 0) ? (v <= dlimit) : (v >= dlimit); v += dstep) {
      E->frame->slots[slot] = cell_new(L->vm, tv_num(v));
      int r = exec_block(E, s->body);
      if (r == XR_BREAK) break;
      if (r == XR_RETURN) return r;
    }
  }
  (void)control;
  return XR_NORMAL;
}

static int exec_genfor(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  int base = L->tstop;
  int n = eval_exprlist(E, s->exprs, s->nexprs, 1);
  for (int i = n; i < 3; i++) lua_ts_push(L, tv_nil());
  if (L->tstop - base > 3) L->tstop = base + 3;
  TValue iter = L->ts[base];
  TValue state = L->ts[base + 1];
  TValue control = L->ts[base + 2];
  for (;;) {
    int cbase = L->tstop;
    lua_ts_push(L, state);
    lua_ts_push(L, control);
    lua_call_at(L, iter, cbase, 2);
    int nres = L->tstop - cbase;
    if (nres == 0 || ttisnil(L->ts[cbase])) {
      lua_pop_to(L, base);
      break;
    }
    for (int i = 0; i < s->nvars; i++) {
      TValue v = i < nres ? L->ts[cbase + i] : tv_nil();
      E->frame->slots[s->slots[i]] = cell_new(L->vm, v);
    }
    control = L->ts[cbase];
    lua_pop_to(L, cbase);
    int r = exec_block(E, s->body);
    if (r == XR_BREAK) { lua_pop_to(L, base); break; }
    if (r == XR_RETURN) return r;
  }
  return XR_NORMAL;
}

static int exec_stmt(Eval *E, Stmt *s) {
  lua_State *L = E->L;
  E->line = s->line;
  switch (s->kind) {
    case S_EMPTY: return XR_NORMAL;
    case S_EXPR: {
      int base = L->tstop;
      if (s->e->kind == E_CALL || s->e->kind == E_METHODCALL) eval_call(E, s->e);
      else { TValue v; eval_expr(E, s->e, &v); }
      lua_pop_to(L, base);
      return XR_NORMAL;
    }
    case S_ASSIGN: exec_assignment(E, s); return XR_NORMAL;
    case S_LOCAL: exec_local(E, s); return XR_NORMAL;
    case S_LOCALFUNC: {
      TValue nil = tv_nil();
      Cell *c = cell_new(L->vm, nil);
      E->frame->slots[s->slots[0]] = c;
      Proto *p = s->proto;
      Closure *cl = (Closure *)gc_alloc(L->vm, sizeof(Closure), GC_LCLOSURE);
      cl->proto = p;
      cl->nupvals = p->nupvals;
      cl->upvals = p->nupvals ? (Upval **)calloc((size_t)p->nupvals, sizeof(Upval *)) : NULL;
      /* same pinning as E_FUNCTION: cell_new inside the loop can collect */
      gc_protect_push(L->vm, cl);
      for (int i = 0; i < p->nupvals; i++) {
        if (p->upvals[i].instack) {
          Cell *cc = E->frame->slots[p->upvals[i].idx];
          if (!cc) { cc = cell_new(L->vm, tv_nil()); E->frame->slots[p->upvals[i].idx] = cc; }
          Upval *uv = (Upval *)gc_alloc(L->vm, sizeof(Upval), GC_UPVAL);
          uv->v = &cc->v;
          uv->value = tv_nil();
          uv->nextopen = NULL;
          cl->upvals[i] = uv;
        } else {
          cl->upvals[i] = E->frame->cl->upvals[p->upvals[i].idx];
        }
      }
      cl->env = E->frame->cl ? E->frame->cl->env : tv_table(L->vm->globals);
      c->v = tv_lclosure(cl);
      gc_protect_pop(L->vm);
      return XR_NORMAL;
    }
    case S_DO: return exec_block(E, s->body);
    case S_WHILE: {
      for (;;) {
        TValue cond;
        eval_expr(E, s->e, &cond);
        if (!truthy(cond)) break;
        int r = exec_block(E, s->body);
        if (r == XR_BREAK) break;
        if (r == XR_RETURN) return r;
      }
      return XR_NORMAL;
    }
    case S_REPEAT: {
      for (;;) {
        int r = exec_block(E, s->body);
        if (r == XR_BREAK) break;
        if (r == XR_RETURN) return r;
        TValue v;
        eval_expr(E, s->e, &v);
        if (truthy(v)) break;
      }
      return XR_NORMAL;
    }
    case S_IF: {
      for (int i = 0; i < s->nclauses; i++) {
        TValue v;
        eval_expr(E, s->conds[i], &v);
        if (truthy(v)) return exec_block(E, s->blocks[i]);
      }
      if (s->elsebody) return exec_block(E, s->elsebody);
      return XR_NORMAL;
    }
    case S_NUMFOR: return exec_numfor(E, s);
    case S_GENFOR: return exec_genfor(E, s);
    case S_RETURN: exec_return(E, s); return XR_RETURN;
    case S_BREAK: return XR_BREAK;
  }
  return XR_NORMAL;
}

static int exec_block(Eval *E, Stmt *s) {
  while (s) {
    int r = exec_stmt(E, s);
    if (r != XR_NORMAL) return r;
    s = s->next;
  }
  return XR_NORMAL;
}

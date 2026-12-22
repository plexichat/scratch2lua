/* vm.c - register bytecode interpreter with computed-goto dispatch.
 *
 * Registers live on a per-thread stack (`L->stack`) so a call never depends on
 * the C stack for its frame; that keeps deep Lua recursion cheap and lets the
 * GC mark registers precisely through the VMFrame chain. `L->stack` may be
 * reallocated by a nested call, so `reg` is recomputed from `base` after every
 * call that can grow it.
 */
#include "vm_internal.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdio.h>

#define VM_MAXDEPTH 200000

/* ---------------- helpers ---------------- */

/* Dense array index for an integer or an integral float key. */
SLC_INLINE int array_index_of(TValue k, int asize, int64_t *out) {
  if (k.tt == TV_INT) {
    int64_t i = k.u.i;
    if (i >= 1 && i <= asize) { *out = i; return 1; }
    return 0;
  }
  if (k.tt == TV_NUM) {
    double d = k.u.n;
    if (d >= 1.0 && d <= (double)asize) {
      int64_t i = (int64_t)d;
      if ((double)i == d) { *out = i; return 1; }
    }
  }
  return 0;
}

static __attribute__((noinline)) TValue getindex_slow(lua_State *L, TValue t, TValue k) {
  return v_getindex(L, t, k, "");
}

SLC_INLINE TValue getindex_fast(lua_State *L, TValue t, TValue k) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      TableNode *n = table_find_node(tb, k, ts_hash_fast(vstr(k)));
      if (n) {
        TValue v = n->value;
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else if (tb->meta.tt == TV_NIL) {
        return tv_nil();
      }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        TValue v = tb->array[i - 1];
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else {
        TValue v = table_get(tb, k);
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      }
    }
  }
  return getindex_slow(L, t, k);
}

static __attribute__((noinline)) void setindex_slow(lua_State *L, TValue t, TValue k, TValue v) {
  v_setindex(L, t, k, v, "");
}

SLC_INLINE void setindex_fast(lua_State *L, TValue t, TValue k, TValue v) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      TableNode *n = table_find_node(tb, k, ts_hash_fast(vstr(k)));
      if (n && !ttisnil(n->value)) {
        n->value = v;
        if (v.tt >= TV_STR) tb->gc.pad |= TABLE_GC_HASH;
        return;
      }
      if (tb->meta.tt == TV_NIL) { table_set(L, tb, k, v); return; }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        if (tb->meta.tt == TV_NIL || !ttisnil(tb->array[i - 1])) {
          tb->array[i - 1] = v;
          if (v.tt >= TV_STR) tb->gc.pad |= TABLE_GC_ARRAY;
          return;
        }
      } else if (tb->meta.tt == TV_NIL) {
        table_set(L, tb, k, v);
        return;
      } else if (table_set_if_present(tb, k, v)) {
        return;
      }
    }
  }
  setindex_slow(L, t, k, v);
}

/* v_getindex with the descriptor resolved only when the lookup fails. A raw
 * hit is the answer even when the table has a metatable: __index only runs
 * for a missing key. Target objects carry a metatable for computed properties
 * and methods, yet every stable field (n, vars, lists, methods) is a raw
 * field, so this keeps the hot self.n / self:method reads off the slow path. */
static __attribute__((noinline)) TValue getindex_r_slow(lua_State *L, TValue t, TValue k,
                                                       VMFrame *f, int reg) {
  char buf[96];
  return v_getindex(L, t, k, vm_reg_desc_internal(f, reg, buf, sizeof(buf)));
}

/* Kept out of the VM loop so its 96-byte descriptor buffer does not enlarge
 * every frame's stack allocation. */
static __attribute__((noinline)) TValue bnot_slow(lua_State *L, TValue b, VMFrame *f, int reg) {
  char d[96];
  return v_bnot(L, b, vm_reg_desc_internal(f, reg, d, sizeof(d)));
}

SLC_INLINE TValue getindex_r(lua_State *L, TValue t, TValue k, VMFrame *f, int reg) {
  if (t.tt == TV_TABLE) {
    Table *tb = vtable(t);
    if (k.tt == TV_STR) {
      TableNode *n = table_find_node(tb, k, ts_hash_fast(vstr(k)));
      if (n) {
        TValue v = n->value;
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else if (tb->meta.tt == TV_NIL) {
        return tv_nil();
      }
    } else {
      int64_t i;
      if (array_index_of(k, tb->asize, &i)) {
        TValue v = tb->array[i - 1];
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      } else {
        TValue v = table_get(tb, k);
        if (!ttisnil(v) || tb->meta.tt == TV_NIL) return v;
      }
    }
    /* A raw miss on a table whose metatable's __index is itself a table is
     * the common method/property lookup (Vec.__index = Vec). Resolve it here
     * instead of redoing the raw lookup inside v_getindex. */
    if (tb->meta.tt == TV_TABLE) {
      Table *mt = vtable(tb->meta);
      TValue idx = table_get(mt, tv_str(L->vm->mm_index));
      if (idx.tt == TV_TABLE) {
        Table *it = vtable(idx);
        TValue v = table_get(it, k);
        if (!ttisnil(v) || it->meta.tt == TV_NIL) return v;
      }
    }
  }
  return getindex_r_slow(L, t, k, f, reg);
}

static inline int truthy_v(TValue v) { return !(v.tt == TV_NIL || (v.tt == TV_BOOL && !v.u.b)); }

static inline int64_t wrap_add(int64_t a, int64_t b) { return (int64_t)((uint64_t)a + (uint64_t)b); }
static inline int64_t wrap_sub(int64_t a, int64_t b) { return (int64_t)((uint64_t)a - (uint64_t)b); }
static inline int64_t wrap_mul(int64_t a, int64_t b) { return (int64_t)((uint64_t)a * (uint64_t)b); }

static inline int64_t int_idiv(lua_State *L, int64_t x, int64_t y) {
  if (y == 0) lua_runerror(L, "attempt to divide by zero");
  if (y == -1) return (int64_t)((uint64_t)0 - (uint64_t)x);
  int64_t q = x / y;
  int64_t r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) q--;
  return q;
}

static inline int64_t int_mod(lua_State *L, int64_t x, int64_t y) {
  if (y == 0) lua_runerror(L, "attempt to perform 'n%%0'");
  if (y == -1) return 0;
  int64_t r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) r += y;
  return r;
}

static inline int64_t shift_left(int64_t x, int64_t sh) {
  uint64_t u = (uint64_t)x;
  if (sh < 0) { if (sh <= -64) return 0; return (int64_t)(u >> (unsigned)(-sh)); }
  if (sh >= 64) return 0;
  return (int64_t)(u << (unsigned)sh);
}

static inline int64_t shift_right(int64_t x, int64_t sh) {
  uint64_t u = (uint64_t)x;
  if (sh < 0) { if (sh <= -64) return 0; return (int64_t)(u << (unsigned)(-sh)); }
  if (sh >= 64) return 0;
  return (int64_t)(u >> (unsigned)sh);
}

/* The failing arithmetic opcode names its operand registers, so the error can
 * say "(upvalue 'a')" or "(field 'size')" the way Lua does. */
/* The registers the running arithmetic opcode reads, so an error can name
 * them. Recorded (not formatted) on the way in, in case the operation fails. */
static void note_arith_regs(lua_State *L) {
  L->arith_ra = -1;
  L->arith_rb = -1;
  VMFrame *f = L->vmframe;
  if (!f || !f->pc) return;
  const Instr *ins = f->pc;
  switch (ins->op) {
    case OP_ADD: case OP_SUB: case OP_MUL: case OP_DIV: case OP_IDIV:
    case OP_MOD: case OP_POW: case OP_BAND: case OP_BOR: case OP_BXOR:
    case OP_SHL: case OP_SHR:
      L->arith_ra = ins->b;
      L->arith_rb = ins->c;
      break;
    case OP_ADDK: case OP_SUBK: case OP_MULK: case OP_DIVK:
    case OP_ADDI: case OP_SUBI: case OP_MULI:
    case OP_UNM: case OP_BNOT:
      L->arith_ra = ins->b;
      break;
    default:
      break;
  }
}

/* Exact numeric ordering for the comparison opcodes. Returns 1 when the
 * comparison is settled and stores the result in *out; returns 0 when an
 * integer operand is too large to convert to double exactly (or an operand is
 * not numeric), so the caller must use v_lessthan. */
SLC_INLINE int num_cmp_fast(TValue a, TValue b, int eq, int *out) {
  if (a.tt == TV_INT && b.tt == TV_INT) {
    *out = eq ? a.u.i <= b.u.i : a.u.i < b.u.i;
    return 1;
  }
  if (a.tt == TV_NUM && b.tt == TV_NUM) {
    *out = eq ? a.u.n <= b.u.n : a.u.n < b.u.n;
    return 1;
  }
  if (a.tt == TV_INT && b.tt == TV_NUM) {
    int64_t i = a.u.i;
    if (i < -9007199254740992LL || i > 9007199254740992LL) return 0;
    double d = (double)i;
    *out = eq ? d <= b.u.n : d < b.u.n;
    return 1;
  }
  if (a.tt == TV_NUM && b.tt == TV_INT) {
    int64_t i = b.u.i;
    if (i < -9007199254740992LL || i > 9007199254740992LL) return 0;
    double d = (double)i;
    *out = eq ? a.u.n <= d : a.u.n < d;
    return 1;
  }
  return 0;
}

static inline TValue arith_fast(lua_State *L, int op, TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) {
    int64_t x = a.u.i, y = b.u.i;
    switch (op) {
      case OP_ADD: return tv_int(wrap_add(x, y));
      case OP_SUB: return tv_int(wrap_sub(x, y));
      case OP_MUL: return tv_int(wrap_mul(x, y));
      case OP_IDIV: return tv_int(int_idiv(L, x, y));
      case OP_MOD: return tv_int(int_mod(L, x, y));
      case OP_BAND: return tv_int(x & y);
      case OP_BOR: return tv_int(x | y);
      case OP_BXOR: return tv_int(x ^ y);
      case OP_SHL: return tv_int(shift_left(x, y));
      case OP_SHR: return tv_int(shift_right(x, y));
      default: break;
    }
  }
  if ((a.tt == TV_INT || a.tt == TV_NUM) && (b.tt == TV_INT || b.tt == TV_NUM)) {
    double x = a.tt == TV_INT ? (double)a.u.i : a.u.n;
    double y = b.tt == TV_INT ? (double)b.u.i : b.u.n;
    switch (op) {
      case OP_ADD: return tv_num(x + y);
      case OP_SUB: return tv_num(x - y);
      case OP_MUL: return tv_num(x * y);
      case OP_DIV: return tv_num(x / y);
      case OP_POW: return tv_num(pow(x, y));
      case OP_IDIV: return tv_num(floor(x / y));
      case OP_MOD: {
        double m = fmod(x, y);
        if (m != 0 && ((m < 0) != (y < 0))) m += y;
        return tv_num(m);
      }
      default: break;
    }
  }
  note_arith_regs(L);
  return v_arith(L, op, a, b, "", "");
}

/* ---------------- calls ---------------- */

enum { VM_CALL_ARGS_INLINE = 32 };

/* Call a C closure straight from the VM loop. The generic path copies the
 * arguments into the temp stack, then into a local buffer, moves the results
 * back to the temp stack, copies them onto the register stack and finally
 * copies them to the destination. Here the arguments are copied once into a
 * local buffer and the results go straight from the temp stack to `out`. */
SLC_INLINE int vm_call_c_body(lua_State *L, CClosure *c, TValue *cargs, int nargs, TValue *out,
                              int want, int outoff) {
  int tsbase = L->tstop;
  const char *oldname = L->cfuncname;
  int oldcstate = L->cstate;
  CClosure *oldcfunc = NULL;
  L->cfuncname = c->name ? c->name->data : "?";
  if (c->nup) {
    oldcfunc = L->cfunc;
    L->cfunc = c;
  }
  L->cstate = 1 | ((oldcstate & 1) << 1);
  L->cframes++;
  int nres = c->fn(L, cargs, nargs);
  L->cframes--;
  if (nres < 0) nres = 0;
  int from = L->tstop - nres;
  if (from < tsbase) from = tsbase;
  int k = want < 0 ? nres : want;
  if (outoff >= 0) out = L->stack + outoff;
  if (k == 1) {
    out[0] = nres > 0 ? L->ts[from] : tv_nil();
  } else if (k > 1) {
    TValue nilv = tv_nil();
    for (int i = 0; i < k; i++) out[i] = i < nres ? L->ts[from + i] : nilv;
  }
  L->tstop = tsbase;
  L->cfuncname = oldname;
  if (c->nup) L->cfunc = oldcfunc;
  L->cstate = oldcstate;
  return k;
}

static __attribute__((noinline)) int vm_call_c_many(lua_State *L, CClosure *c, TValue *args,
                                                    int nargs, TValue *out, int want,
                                                    int outoff) {
  TValue *cargs = (TValue *)malloc((size_t)nargs * sizeof(TValue));
  if (!cargs) {
    fprintf(stderr, "slc: out of memory\n");
    exit(1);
  }
  for (int i = 0; i < nargs; i++) cargs[i] = args[i];
  int r = vm_call_c_body(L, c, cargs, nargs, out, want, outoff);
  free(cargs);
  return r;
}

static __attribute__((noinline)) int vm_call_c(lua_State *L, CClosure *c, TValue *args,
                                               int nargs, TValue *out, int want, int outoff) {
  if (nargs > VM_CALL_ARGS_INLINE)
    return vm_call_c_many(L, c, args, nargs, out, want, outoff);
  TValue small[VM_CALL_ARGS_INLINE];
  for (int i = 0; i < nargs; i++) small[i] = args[i];
  return vm_call_c_body(L, c, small, nargs, out, want, outoff);
}

/* Evaluate a builtin whose call shape is the plain one (see the INTR_ ids in
 * lua.h) without entering the C call machinery. Returns the number of results
 * written, or -1 when the call must take the ordinary C path. Only cases that
 * cannot raise an error are handled here, so the caller's frame bookkeeping
 * and error position stay untouched. */
SLC_INLINE int vm_try_intrinsic(lua_State *L, CClosure *c, TValue *args, int nargs, TValue *out,
                                int want) {
  int id = c->intrinsic;
  if (id == INTR_NONE) return -1;
  TValue res = tv_nil();
  int nres = 1;
  if (id == INTR_TONUMBER) {
    if (nargs == 0) {
      res = tv_nil();
    } else if (nargs == 1) {
      TValue a = args[0];
      if (a.tt == TV_INT || a.tt == TV_NUM) res = a;
      else if (a.tt == TV_NIL) res = tv_nil();
      else if (a.tt == TV_STR) {
        if (!lua_str2num(vstr(a)->data, vstr(a)->len, &res)) nres = 0;
      } else nres = 0;
    } else {
      return -1;
    }
  } else if (id == INTR_TYPE) {
    if (nargs != 1) return -1;
    TValue a = args[0];
    int tt = a.tt;
    int slot = tt <= TV_USERDATA ? tt : 10;
    TString *name = L->vm->type_names[slot];
    if (name == NULL) {
      name = ts_newz(L->vm, v_typename(a));
      L->vm->type_names[slot] = name;
    }
    res = tv_str(name);
  } else if (id == INTR_FLOOR || id == INTR_CEIL) {
    if (nargs != 1) return -1;
    TValue a = args[0];
    if (a.tt == TV_INT) {
      res = a;
    } else if (a.tt == TV_NUM) {
      double r = id == INTR_FLOOR ? floor(a.u.n) : ceil(a.u.n);
      if (r >= -9223372036854775808.0 && r < 9223372036854775808.0) {
        int64_t i = (int64_t)r;
        res = (double)i == r ? tv_int(i) : tv_num(r);
      } else {
        res = tv_num(r);
      }
    } else {
      return -1;
    }
  } else if (id == INTR_ABS) {
    if (nargs != 1) return -1;
    TValue a = args[0];
    if (a.tt == TV_INT) {
      int64_t i = a.u.i;
      if (i < 0) i = (int64_t)((uint64_t)0 - (uint64_t)i);
      res = tv_int(i);
    } else if (a.tt == TV_NUM) {
      res = tv_num(fabs(a.u.n));
    } else {
      return -1;
    }
  } else if (id == INTR_SELECT) {
    if (nargs < 1) return -1;
    TValue a0 = args[0];
    if (a0.tt == TV_STR && vstr(a0)->len == 1 && vstr(a0)->data[0] == '#') {
      res = tv_int(nargs - 1);
    } else if (a0.tt == TV_INT) {
      int64_t n = a0.u.i;
      if (n < 0) n = nargs + n;
      else if (n > nargs) n = nargs;
      if (n < 1) return -1;
      int start = (int)n;
      int nr = nargs - start;
      if (want == 0) return 0;
      if (want < 0) {
        for (int i = 0; i < nr; i++) out[i] = args[start + i];
        return nr;
      }
      for (int i = 0; i < want; i++) out[i] = i < nr ? args[start + i] : tv_nil();
      return want;
    } else {
      return -1;
    }
  } else if (id == INTR_SQRT || id == INTR_SIN || id == INTR_COS || id == INTR_TAN) {
    if (nargs != 1) return -1;
    TValue a = args[0];
    double d;
    if (a.tt == TV_NUM) d = a.u.n;
    else if (a.tt == TV_INT) d = (double)a.u.i;
    else return -1;
    double r;
    if (id == INTR_SQRT) r = sqrt(d);
    else if (id == INTR_SIN) r = sin(d);
    else if (id == INTR_COS) r = cos(d);
    else r = tan(d);
    res = tv_num(r);
  } else {
    return -1;
  }
  if (want == 0) return 0;
  if (want < 0) {
    if (nres > 0) out[0] = res;
    return nres;
  }
  out[0] = nres > 0 ? res : tv_nil();
  for (int i = 1; i < want; i++) out[i] = tv_nil();
  return want;
}

/* Call `fn` with `nargs` values from `args`, writing `want` results (or all of
 * them when want < 0) to `out`. Returns the number written. */
static int vm_call(lua_State *L, TValue fn, TValue *args, int nargs, TValue *out, int want) {
  int base = L->stacktop;
  int outoff = (out && out >= L->stack && out < L->stack + L->stacksize)
                   ? (int)(out - L->stack) : -1;
  int n;
  if (fn.tt == TV_LCLOSURE) {
    n = vm_exec(L, vcl(fn), args, nargs, -1, -1);
  } else if (fn.tt == TV_CCLOSURE) {
    int k = vm_call_c(L, vccl(fn), args, nargs, out, want, outoff);
    L->stacktop = base;
    return k;
  } else {
    TValue mt = v_getmetatable(L, fn);
    if (ttistable(mt)) {
      TValue mm = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__call")));
      if (ttisfunction(mm)) {
        int tsbase = L->tstop;
        lua_ts_reserve(L, nargs + 1);
        L->ts[tsbase] = fn;
        for (int i = 0; i < nargs; i++) L->ts[tsbase + 1 + i] = args[i];
        L->tstop = tsbase + nargs + 1;
        n = vm_call(L, mm, L->ts + tsbase, nargs + 1, out, want);
        L->tstop = tsbase;
        return n;
      }
    }
    {
      char dbuf[96];
      VMFrame *f = L->vmframe;
      int reg = (f && f->pc) ? f->pc->a : -1;
      lua_typeerror(L, fn, "call", vm_reg_desc_internal(f, reg, dbuf, sizeof(dbuf)));
    }
    return 0;
  }
  TValue *res = L->stack + base;
  if (outoff >= 0) out = L->stack + outoff;
  int k = want < 0 ? n : want;
  for (int i = 0; i < k; i++) out[i] = i < n ? res[i] : tv_nil();
  L->stacktop = base;
  return k;
}

/* ---------------- main loop ---------------- */

/* Backward jumps call this; the deadline is zero unless a host asked for a
 * time slice, so the common case is one load and a branch inlined here. */
static inline void vm_work_check(lua_State *L) {
  VM *vm = L->vm;
  if (vm->work_deadline_ms <= 0.0) return;
  if (--vm->work_ticks > 0) return;
  vm_work_check_slow(L);
}

int vm_exec(lua_State *L, Closure *cl, TValue *args, int nargs, int out_idx, int want) {
  int base = L->stacktop;
  Proto *p;
  TValue *reg;
  int nvar = 0;
  TValue *varargs = NULL;
  VMFrame frame;
  int top = 0;
  int oldcstate = L->cstate;

  L->cstate = oldcstate & ~1;
  if (++L->nCcalls > VM_MAXDEPTH) lua_runerror(L, "stack overflow");

restart:
  p = cl->proto;
  nvar = (p->is_vararg && nargs > p->nparams) ? nargs - p->nparams : 0;
  {
    int need = base + p->nregs + 2 * nvar;
    if (need > L->stacksize) {
      TValue *old = L->stack;
      int oldsize = L->stacksize;
      vm_stack_grow(L, need);
      args = vm_rebase(L, args, old, oldsize);
    }
  }
  reg = L->stack + base;
  L->stacktop = base + p->nregs + 2 * nvar;
  {
    int ncopy = nargs < p->nparams ? nargs : p->nparams;
    for (int i = 0; i < ncopy; i++) reg[i] = args[i];
    /* A nil TValue is all zero bytes, so the unfilled registers can be
     * cleared with a block store instead of a per-register struct copy. */
    if (ncopy < p->nregs)
      memset(reg + ncopy, 0, (size_t)(p->nregs - ncopy) * sizeof(TValue));
  }
  varargs = reg + p->nregs + nvar;
  if (nvar) memcpy(varargs, args + p->nparams, (size_t)nvar * sizeof(TValue));
  top = p->nregs;

  frame.prev = L->vmframe;
  frame.proto = p;
  frame.pc = p->code;
  frame.chunk = p->chunk;
  frame.reg = reg;
  frame.nreg = p->nregs + 2 * nvar;
  frame.c_calls = L->cframes;
  frame.call_reg = -1;
  frame.call_method = 0;
  frame.openup = NULL;
  L->vmframe = &frame;
  L->trace_n = 0;

  {
    Instr *pc = p->code;
    TValue *k = p->k;

#define R(i) (reg[i])
#define K(i) (k[i])
#define REBASE() do { reg = L->stack + base; frame.reg = reg; } while (0)
    /* Computed-goto dispatch: one indirect jump per instruction, with no
     * bounds check and no switch-table lookup. The table is in opcode order. */
    static void *const dispatch[] = {
      &&op_move, &&op_loadk, &&op_loadnil, &&op_loadbool, &&op_loadint,
      &&op_getupval, &&op_setupval, &&op_getenv, &&op_setenv,
      &&op_getglobal, &&op_setglobal, &&op_gettabup, &&op_settabup,
      &&op_gettable, &&op_getfield, &&op_getidx,
      &&op_settable, &&op_setfield, &&op_setidx, &&op_self, &&op_selfk,
      &&op_newtable, &&op_setlist,
      &&op_add, &&op_sub, &&op_mul, &&op_div, &&op_idiv, &&op_mod, &&op_pow,
      &&op_band, &&op_bor, &&op_bxor, &&op_shl, &&op_shr,
      &&op_addk, &&op_subk, &&op_mulk, &&op_divk,
      &&op_addi, &&op_subi, &&op_muli,
      &&op_unm, &&op_bnot, &&op_not, &&op_len, &&op_concat,
      &&op_eq, &&op_ne, &&op_lt, &&op_le, &&op_gt, &&op_ge,
      &&op_eqk, &&op_nek, &&op_ltk, &&op_lek, &&op_gtk, &&op_gek,
      &&op_eqi, &&op_nei, &&op_lti, &&op_lei, &&op_gti, &&op_gei,
      &&op_jmp, &&op_jmpif, &&op_jmpifnot,
      &&op_call, &&op_tailcall, &&op_return, &&op_vararg,
      &&op_closure, &&op_close, &&op_forprep, &&op_forloop,
      &&op_tforcall, &&op_tforloop, &&op_nop
    };
    Instr *ins;
#define NEXT() do { ins = pc++; frame.pc = pc - 1; goto *dispatch[ins->op]; } while (0)

    NEXT();

  op_move:
          R(ins->a) = R(ins->b);
          NEXT();
  op_loadk:
          R(ins->a) = K(ins->d);
          NEXT();
  op_loadnil:
          for (int i = 0; i <= ins->b; i++) R(ins->a + i) = tv_nil();
          NEXT();
  op_loadbool:
          R(ins->a) = tv_bool(ins->b);
          NEXT();
  op_loadint:
          R(ins->a) = tv_int(ins->d);
          NEXT();
  op_getupval:
          R(ins->a) = *cl->upvals[ins->b]->v;
          NEXT();
  op_setupval:
          *cl->upvals[ins->b]->v = R(ins->a);
          NEXT();
  op_getenv:
          R(ins->a) = cl->env;
          NEXT();
  op_setenv:
          cl->env = R(ins->a);
          NEXT();
  op_getglobal:
          R(ins->a) = getindex_fast(L, cl->env, K(ins->d));
          NEXT();
  op_setglobal:
          setindex_fast(L, cl->env, K(ins->d), R(ins->a));
          NEXT();
  op_gettabup:
          R(ins->a) = getindex_fast(L, *cl->upvals[ins->b]->v, K(ins->c));
          NEXT();
  op_settabup:
          setindex_fast(L, *cl->upvals[ins->b]->v, K(ins->c), R(ins->a));
          NEXT();
  op_gettable:
          R(ins->a) = getindex_r(L, R(ins->b), R(ins->c), &frame, ins->b);
          NEXT();
  op_getfield:
          R(ins->a) = getindex_r(L, R(ins->b), K(ins->d), &frame, ins->b);
          NEXT();
  op_getidx:
          R(ins->a) = getindex_r(L, R(ins->b), tv_int(ins->d), &frame, ins->b);
          NEXT();
  op_settable:
          setindex_fast(L, R(ins->a), R(ins->b), R(ins->c));
          NEXT();
  op_setfield:
          setindex_fast(L, R(ins->a), K(ins->d), R(ins->b));
          NEXT();
  op_setidx:
          setindex_fast(L, R(ins->a), tv_int(ins->d), R(ins->b));
          NEXT();
  op_self:
          {
          TValue obj = R(ins->b);
          R(ins->a + 1) = obj;
          R(ins->a) = getindex_r(L, obj, R(ins->c), &frame, ins->b);
          NEXT();
        }
  op_selfk:
          {
          TValue obj = R(ins->b);
          R(ins->a + 1) = obj;
          R(ins->a) = getindex_r(L, obj, K(ins->d), &frame, ins->b);
          NEXT();
        }
  op_newtable:
          {
          Table *t = table_new_hint(L->vm, ins->b, ins->c);
          R(ins->a) = tv_table(t);
          NEXT();
        }
  op_setlist:
          {
          Table *t = vtable(R(ins->a));
          int n = ins->b;
          int start = ins->d;
          if (n == 0) n = top - ins->a - 1;
          for (int i = 1; i <= n; i++)
            table_set(L, t, tv_int(start + i - 1), R(ins->a + i));
          NEXT();
        }
  op_add:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_add(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n + y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) +
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_ADD, x, y);
          }
          NEXT();
  op_sub:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_sub(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n - y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) -
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_SUB, x, y);
          }
          NEXT();
  op_mul:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_mul(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n * y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) *
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_MUL, x, y);
          }
          NEXT();
  op_div:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) /
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_DIV, x, y);
          }
          NEXT();
  op_idiv:
          R(ins->a) = arith_fast(L, AR_IDIV, R(ins->b), R(ins->c));
          NEXT();
  op_mod:
          R(ins->a) = arith_fast(L, AR_MOD, R(ins->b), R(ins->c));
          NEXT();
  op_pow:
          R(ins->a) = arith_fast(L, AR_POW, R(ins->b), R(ins->c));
          NEXT();
  op_band:
          R(ins->a) = arith_fast(L, AR_BAND, R(ins->b), R(ins->c));
          NEXT();
  op_bor:
          R(ins->a) = arith_fast(L, AR_BOR, R(ins->b), R(ins->c));
          NEXT();
  op_bxor:
          R(ins->a) = arith_fast(L, AR_BXOR, R(ins->b), R(ins->c));
          NEXT();
  op_shl:
          R(ins->a) = arith_fast(L, AR_SHL, R(ins->b), R(ins->c));
          NEXT();
  op_shr:
          R(ins->a) = arith_fast(L, AR_SHR, R(ins->b), R(ins->c));
          NEXT();
  op_addk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_add(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n + y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) +
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_ADD, x, y);
          }
          NEXT();
  op_subk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_sub(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n - y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) -
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_SUB, x, y);
          }
          NEXT();
  op_mulk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_mul(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n * y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) *
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_MUL, x, y);
          }
          NEXT();
  op_divk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) /
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else R(ins->a) = arith_fast(L, AR_DIV, x, y);
          }
          NEXT();
  op_addi:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_add(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n + (double)ins->d);
          else R(ins->a) = arith_fast(L, AR_ADD, b, tv_int(ins->d));
          NEXT();
        }
  op_subi:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_sub(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n - (double)ins->d);
          else R(ins->a) = arith_fast(L, AR_SUB, b, tv_int(ins->d));
          NEXT();
        }
  op_muli:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_mul(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n * (double)ins->d);
          else R(ins->a) = arith_fast(L, AR_MUL, b, tv_int(ins->d));
          NEXT();
        }
  op_unm:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int((int64_t)((uint64_t)0 - (uint64_t)b.u.i));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(-b.u.n);
          else R(ins->a) = v_unm(L, b, "");
          NEXT();
        }
  op_bnot:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(~b.u.i);
          else R(ins->a) = bnot_slow(L, b, &frame, ins->b);
          NEXT();
        }
  op_not:
          R(ins->a) = tv_bool(!truthy_v(R(ins->b)));
          NEXT();
  op_len:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_STR) R(ins->a) = tv_int((int64_t)vstr(b)->len);
            else if (b.tt == TV_TABLE && vtable(b)->meta.tt == TV_NIL)
              R(ins->a) = tv_int(table_len(vtable(b)));
            else R(ins->a) = v_len(L, b, "");
          }
          NEXT();
  op_concat:
          {
          TValue acc = R(ins->b);
          for (int i = ins->b + 1; i <= ins->c; i++) {
            TValue y = R(i);
            if (acc.tt == TV_STR && y.tt == TV_STR) acc = tv_str(ts_cat(L->vm, vstr(acc), vstr(y)));
            else acc = v_concat(L, acc, y, "", "");
          }
          R(ins->a) = acc;
          NEXT();
        }
  op_eq:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == y.tt) {
              if (x.tt == TV_INT) R(ins->a) = tv_bool(x.u.i == y.u.i);
              else if (x.tt == TV_NUM) R(ins->a) = tv_bool(x.u.n == y.u.n);
              else if (x.tt == TV_STR) R(ins->a) = tv_bool(x.u.gc == y.u.gc || raw_equal(x, y));
              else if (x.tt == TV_BOOL) R(ins->a) = tv_bool(x.u.b == y.u.b);
              else if (x.tt == TV_NIL) R(ins->a) = tv_bool(1);
              else if (x.u.gc == y.u.gc) R(ins->a) = tv_bool(1);
              else R(ins->a) = tv_bool(v_equal(L, x, y));   /* __eq may apply */
            } else {
              R(ins->a) = tv_bool(key_equal_fast(x, y));
            }
          }
          NEXT();
  op_ne:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == y.tt) {
              if (x.tt == TV_INT) R(ins->a) = tv_bool(x.u.i != y.u.i);
              else if (x.tt == TV_NUM) R(ins->a) = tv_bool(x.u.n != y.u.n);
              else if (x.tt == TV_STR) R(ins->a) = tv_bool(!(x.u.gc == y.u.gc || raw_equal(x, y)));
              else if (x.tt == TV_BOOL) R(ins->a) = tv_bool(x.u.b != y.u.b);
              else if (x.tt == TV_NIL) R(ins->a) = tv_bool(0);
              else if (x.u.gc == y.u.gc) R(ins->a) = tv_bool(0);
              else R(ins->a) = tv_bool(!v_equal(L, x, y));   /* __eq may apply */
            } else {
              R(ins->a) = tv_bool(!key_equal_fast(x, y));
            }
          }
          NEXT();
  op_lt:
          {
            TValue x = R(ins->b), y = R(ins->c);
            int r;
            if (num_cmp_fast(x, y, 0, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, x, y, 0, "", ""));
          }
          NEXT();
  op_le:
          {
            TValue x = R(ins->b), y = R(ins->c);
            int r;
            if (num_cmp_fast(x, y, 1, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, x, y, 1, "", ""));
          }
          NEXT();
  op_gt:
          {
            TValue x = R(ins->c), y = R(ins->b);
            int r;
            if (num_cmp_fast(x, y, 0, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, x, y, 0, "", ""));
          }
          NEXT();
  op_ge:
          {
            TValue x = R(ins->c), y = R(ins->b);
            int r;
            if (num_cmp_fast(x, y, 1, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, x, y, 1, "", ""));
          }
          NEXT();
  op_eqk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int eq;
            if (b.tt == kk.tt) {
              if (b.tt == TV_INT) eq = b.u.i == kk.u.i;
              else if (b.tt == TV_NUM) eq = b.u.n == kk.u.n;
              else if (b.tt == TV_STR) eq = b.u.gc == kk.u.gc || raw_equal(b, kk);
              else if (b.tt == TV_BOOL) eq = b.u.b == kk.u.b;
              else if (b.tt == TV_NIL) eq = 1;
              else if (b.u.gc == kk.u.gc) eq = 1;
              else eq = v_equal(L, b, kk);
            } else eq = key_equal_fast(b, kk);
            R(ins->a) = tv_bool(eq);
          }
          NEXT();
  op_nek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int eq;
            if (b.tt == kk.tt) {
              if (b.tt == TV_INT) eq = b.u.i == kk.u.i;
              else if (b.tt == TV_NUM) eq = b.u.n == kk.u.n;
              else if (b.tt == TV_STR) eq = b.u.gc == kk.u.gc || raw_equal(b, kk);
              else if (b.tt == TV_BOOL) eq = b.u.b == kk.u.b;
              else if (b.tt == TV_NIL) eq = 1;
              else if (b.u.gc == kk.u.gc) eq = 1;
              else eq = v_equal(L, b, kk);
            } else eq = key_equal_fast(b, kk);
            R(ins->a) = tv_bool(!eq);
          }
          NEXT();
  op_ltk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(b, kk, 0, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, b, kk, 0, "", ""));
          }
          NEXT();
  op_lek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(b, kk, 1, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, b, kk, 1, "", ""));
          }
          NEXT();
  op_gtk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(kk, b, 0, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, kk, b, 0, "", ""));
          }
          NEXT();
  op_gek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(kk, b, 1, &r)) R(ins->a) = tv_bool(r);
            else R(ins->a) = tv_bool(v_lessthan(L, kk, b, 1, "", ""));
          }
          NEXT();
  op_eqi:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i == ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n == (double)ins->d);
            else R(ins->a) = tv_bool(0);
          }
          NEXT();
  op_nei:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i != ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n != (double)ins->d);
            else R(ins->a) = tv_bool(1);
          }
          NEXT();
  op_lti:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i < ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n < (double)ins->d);
            else R(ins->a) = tv_bool(v_lessthan(L, b, tv_int(ins->d), 0, "", ""));
          }
          NEXT();
  op_lei:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i <= ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n <= (double)ins->d);
            else R(ins->a) = tv_bool(v_lessthan(L, b, tv_int(ins->d), 1, "", ""));
          }
          NEXT();
  op_gti:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i > ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n > (double)ins->d);
            else R(ins->a) = tv_bool(v_lessthan(L, tv_int(ins->d), b, 0, "", ""));
          }
          NEXT();
  op_gei:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i >= ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n >= (double)ins->d);
            else R(ins->a) = tv_bool(v_lessthan(L, tv_int(ins->d), b, 1, "", ""));
          }
          NEXT();
  op_jmp:
          pc += ins->d;
          if (ins->d < 0) vm_work_check(L);
          NEXT();
  op_jmpif:
          if (truthy_v(R(ins->a))) {
            pc += ins->d;
            if (ins->d < 0) vm_work_check(L);
          }
          NEXT();
  op_jmpifnot:
          if (!truthy_v(R(ins->a))) {
            pc += ins->d;
            if (ins->d < 0) vm_work_check(L);
          }
          NEXT();
  op_call:
          {
          int a = ins->a;
          int nargs2 = ins->b ? ins->b - 1 : top - a - 1;
          int want = ins->c ? ins->c - 1 : -1;
          TValue fn = R(a);
          int n;
          if (fn.tt == TV_LCLOSURE) {
            /* The method flag only feeds argument-error text in C functions;
             * a Lua callee sets it itself when it calls one. Inline the call
             * so the common Lua-to-Lua call skips vm_call, and let op_return
             * write the results straight to R[a]. */
            int outoff = (int)(reg + a - L->stack);
            n = vm_exec(L, vcl(fn), reg + a + 1, nargs2, outoff, want);
            REBASE();
            if (ins->c == 0) top = a + n;
            NEXT();
          }
          if (fn.tt == TV_CCLOSURE) {
            CClosure *cc = vccl(fn);
            if (cc->intrinsic) {
              int k = vm_try_intrinsic(L, cc, reg + a + 1, nargs2, reg + a, want);
              if (k >= 0) {
                if (ins->c == 0) top = a + k;
                NEXT();
              }
            }
            frame.call_method = -1;
            frame.call_reg = a;
            n = vm_call_c(L, cc, reg + a + 1, nargs2, reg + a, want,
                          (int)(reg + a - L->stack));
            REBASE();
            if (ins->c == 0) top = a + n;
            NEXT();
          }
          frame.call_method = -1;
          frame.call_reg = a;
          n = vm_call(L, fn, reg + a + 1, nargs2, reg + a, want);
          REBASE();
          if (ins->c == 0) top = a + n;
          NEXT();
        }
  op_tailcall:
          {
          int a = ins->a;
          int nargs2 = ins->b ? ins->b - 1 : top - a - 1;
          TValue fn = R(a);
          if (fn.tt == TV_LCLOSURE) {
            vm_close_upvals(L, reg);
            memmove(reg, reg + a + 1, (size_t)nargs2 * sizeof(TValue));
            L->vmframe = frame.prev;
            cl = vcl(fn);
            args = reg;
            nargs = nargs2;
            goto restart;
          }
          {
            frame.call_method = -1;
            frame.call_reg = a;
            int n = vm_call(L, fn, reg + a + 1, nargs2, reg, -1);
            REBASE();
            vm_close_upvals(L, reg);
            L->vmframe = frame.prev;
            L->stacktop = base;
            L->nCcalls--;
            L->cstate = oldcstate;
            if (out_idx >= 0) {
              TValue *dst = L->stack + out_idx;
              int k = want < 0 ? n : want;
              TValue nilv = tv_nil();
              for (int i = 0; i < k; i++) dst[i] = i < n ? reg[i] : nilv;
            }
            return n;
          }
        }
    NEXT();
  op_return:
          {
          int a = ins->a;
          int n = ins->b ? ins->b - 1 : top - a;
          /* Close upvalues before moving the results down: a captured local
           * may live in reg[0], which the move overwrites. */
          if (frame.openup) vm_close_upvals(L, reg);
          if (out_idx >= 0) {
            TValue *dst = L->stack + out_idx;
            int k = want < 0 ? n : want;
            TValue nilv = tv_nil();
            for (int i = 0; i < k; i++) dst[i] = i < n ? reg[a + i] : nilv;
          } else if (n > 0) {
            memmove(reg, reg + a, (size_t)n * sizeof(TValue));
          }
          L->vmframe = frame.prev;
          L->stacktop = base;
          L->nCcalls--;
          L->cstate = oldcstate;
          return n;
        }
    NEXT();
  op_vararg:
          {
          int a = ins->a;
          int want = ins->b ? ins->b - 1 : nvar;
          for (int i = 0; i < want; i++) R(a + i) = i < nvar ? varargs[i] : tv_nil();
          if (ins->b == 0) top = a + want;
          NEXT();
        }
  op_closure:
          {
          Proto *np = p->protos[ins->d];
          Closure *nc = (Closure *)gc_alloc(L->vm, sizeof(Closure), GC_LCLOSURE);
          nc->proto = np;
          nc->nupvals = 0;
          nc->upvals = NULL;
          nc->env = cl->env;
          /* Publish the closure before building its upvalues: vm_find_upval
           * allocates, and a collection there would free an unreachable one. */
          R(ins->a) = tv_lclosure(nc);
          if (np->nupvals) {
            if (np->nupvals <= 2) {
              nc->upvals = nc->upvals_inline;
            } else {
              nc->upvals = (Upval **)calloc((size_t)np->nupvals, sizeof(Upval *));
              if (!nc->upvals) vm_oom();
            }
            for (int i = 0; i < np->nupvals; i++) {
              if (np->upvals[i].instack) nc->upvals[i] = vm_find_upval(L, reg + np->upvals[i].idx);
              else nc->upvals[i] = cl->upvals[np->upvals[i].idx];
            }
            nc->nupvals = np->nupvals;
          }
          NEXT();
        }
  op_close:
          vm_close_upvals(L, reg + ins->a);
          NEXT();
  op_forprep:
          {
          if (!vm_for_prep(L, reg, ins->a, ins->b)) pc += ins->d;
          NEXT();
        }
  op_forloop:
          {
          if (R(ins->a).tt == TV_INT) {
            int64_t count = R(ins->a).u.i;
            if (count > 0) {
              int64_t step = R(ins->a + 2).u.i;
              int64_t val = wrap_add(R(ins->a + 1).u.i, step);
              R(ins->a) = tv_int(count - 1);
              R(ins->a + 1) = tv_int(val);
              R(ins->b) = tv_int(val);
              pc += ins->d;
              if (ins->d < 0) vm_work_check(L);
            }
          } else {
            double step = R(ins->a + 2).u.n;
            double val = R(ins->a).u.n + step;
            double lim = R(ins->a + 1).u.n;
            if (step > 0 ? val <= lim : val >= lim) {
              R(ins->a) = tv_num(val);
              R(ins->b) = tv_num(val);
              pc += ins->d;
              if (ins->d < 0) vm_work_check(L);
            }
          }
          NEXT();
        }
  op_tforcall:
          {
          int a = ins->a;
          int nres = ins->b;
          TValue fn = R(a);
          TValue st = R(a + 1);
          TValue ctl = R(a + 2);
          TValue argv[2] = { st, ctl };
          int n = vm_call(L, fn, argv, 2, reg + a + 3, nres);
          REBASE();
          (void)n;
          NEXT();
        }
  op_tforloop:
          {
          if (R(ins->a + 3).tt != TV_NIL) {
            R(ins->a + 2) = R(ins->a + 3);
            pc += ins->d;
            if (ins->d < 0) vm_work_check(L);
          }
          NEXT();
        }
  op_nop:
    NEXT();

#undef R
#undef K
#undef REBASE
#undef RET
  }
}

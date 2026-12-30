/* vm.c - register bytecode interpreter with computed-goto dispatch.
 *
 * Registers live on a per-thread stack (`L->stack`) so a call never depends on
 * the C stack for its frame; that keeps deep Lua recursion cheap and lets the
 * GC mark registers precisely through the VMFrame chain. `L->stack` may be
 * reallocated by a nested call, so `reg` is recomputed from `base` after every
 * call that can grow it.
 */
#include "vm_internal.h"
#include "lib_fast.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdio.h>

#define VM_MAXDEPTH 200000

/* ---------------- helpers ---------------- */

#include "vm_index.h"

/* ---------------- calls ---------------- */

enum { VM_CALL_ARGS_INLINE = 32 };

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
  if (id >= INTR_FAST_NUM) {
    if (id == INTR_FAST_NUM) {
      res = fast_num_value(nargs > 0 ? args[0] : tv_nil());
    } else if (id == INTR_FAST_CMP) {
      TValue a = nargs > 0 ? args[0] : tv_nil();
      TValue b = nargs > 1 ? args[1] : tv_nil();
      if (!fast_cmp_value(a, b, (int)c->up[0].u.i, &res)) return -1;
    } else if (id == INTR_FAST_FLOOR) {
      TValue a = nargs > 0 ? args[0] : tv_nil();
      res = a.tt == TV_INT ? a : fast_floor_value(to_number_lua(a));
    } else if (id == INTR_FAST_CEIL) {
      TValue a = nargs > 0 ? args[0] : tv_nil();
      res = a.tt == TV_INT ? a : fast_ceil_value(to_number_lua(a));
    } else if (id == INTR_FAST_BOOL) {
      res = tv_bool(fast_bool_value(nargs > 0 ? args[0] : tv_nil()));
    } else if (id >= INTR_FAST_NAN_ZERO) {
      if (!fast_helper_value(id, nargs > 0 ? args[0] : tv_nil(),
                             nargs > 1 ? args[1] : tv_nil(), nargs, &res)) return -1;
    } else if (!fast_intrinsic_value(L, c, args, nargs, &res)) {
      return -1;
    }
    goto write_result;
  }
  if (id == INTR_SELECT) {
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
  }
  if (!fast_builtin_value(L, id, args, nargs, &res, &nres)) return -1;
write_result:
  if (want == 1) {
    out[0] = nres > 0 ? res : tv_nil();
    return 1;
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
  int k = want < 0 ? n : want;
  if (outoff >= 0 && outoff + k > L->stacksize) vm_stack_grow(L, outoff + k);
  TValue *res = L->stack + base;
  if (outoff >= 0) out = L->stack + outoff;
  for (int i = 0; i < k; i++) out[i] = i < n ? res[i] : tv_nil();
  L->stacktop = base;
  return k;
}

/* ---------------- main loop ---------------- */

/* Backward jumps call this; the deadline is zero unless a host asked for a
 * time slice, so the common case is one load and a branch inlined here. */
static inline void vm_work_check(lua_State *L) {
  VM *vm = L->vm;
  if (vm->work_deadline_ms <= 0.0 && vm->warp_deadline_ms <= 0.0) return;
  VMFrame *f = L->vmframe;
  if (f != NULL && f->chunk != NULL && f->chunk->is_stdlib) return;
  if (--vm->work_ticks > 0) return;
  vm_work_check_slow(L);
}

int vm_exec(lua_State *L, Closure *cl, TValue *args, int nargs, int out_idx, int want) {
  int base = L->stacktop;
  Proto *p;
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
  frame.reg = L->stack + base;
  L->stacktop = base + p->nregs + 2 * nvar;
  {
    int ncopy = nargs < p->nparams ? nargs : p->nparams;
    for (int i = 0; i < ncopy; i++) frame.reg[i] = args[i];
    /* A nil TValue is all zero bytes, so the unfilled registers can be
     * cleared with a block store instead of a per-register struct copy. */
    if (ncopy < p->nregs)
      memset(frame.reg + ncopy, 0, (size_t)(p->nregs - ncopy) * sizeof(TValue));
  }
  varargs = frame.reg + p->nregs + nvar;
  if (nvar) memcpy(varargs, args + p->nparams, (size_t)nvar * sizeof(TValue));
  top = p->nregs;

  frame.prev = L->vmframe;
  frame.proto = p;
  frame.pc = p->code;
  frame.chunk = p->chunk;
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

#define R(i) (frame.reg[i])
#define K(i) (k[i])
#define SETR(i, expr) do { TValue _rv = (expr); frame.reg = L->stack + base; frame.reg[i] = _rv; } while (0)
#define REBASE() do { frame.reg = L->stack + base; } while (0)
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
      &&op_tforcall, &&op_tforloop, &&op_nanzero, &&op_nop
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
          SETR(ins->a, getindex_fast(L, cl->env, K(ins->d)));
          NEXT();
  op_setglobal:
          setindex_fast(L, cl->env, K(ins->d), R(ins->a));
          REBASE();
          NEXT();
  op_gettabup:
          SETR(ins->a, getindex_fast(L, *cl->upvals[ins->b]->v, K(ins->c)));
          NEXT();
  op_settabup:
          setindex_fast(L, *cl->upvals[ins->b]->v, K(ins->c), R(ins->a));
          REBASE();
          NEXT();
  op_gettable:
          SETR(ins->a, getindex_r(L, R(ins->b), R(ins->c), &frame, ins->b));
          NEXT();
  op_getfield:
          SETR(ins->a, getindex_r(L, R(ins->b), K(ins->d), &frame, ins->b));
          NEXT();
  op_getidx:
          SETR(ins->a, getindex_r(L, R(ins->b), tv_int(ins->d), &frame, ins->b));
          NEXT();
  op_settable:
          setindex_fast(L, R(ins->a), R(ins->b), R(ins->c));
          REBASE();
          NEXT();
  op_setfield:
          setindex_fast(L, R(ins->a), K(ins->d), R(ins->b));
          REBASE();
          NEXT();
  op_setidx:
          setindex_fast(L, R(ins->a), tv_int(ins->d), R(ins->b));
          REBASE();
          NEXT();
  op_self:
          {
          TValue obj = R(ins->b);
          R(ins->a + 1) = obj;
          SETR(ins->a, getindex_r(L, obj, R(ins->c), &frame, ins->b));
          NEXT();
        }
  op_selfk:
          {
          TValue obj = R(ins->b);
          R(ins->a + 1) = obj;
          SETR(ins->a, getindex_r(L, obj, K(ins->d), &frame, ins->b));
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
            else SETR(ins->a, arith_fast(L, AR_ADD, x, y));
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
            else SETR(ins->a, arith_fast(L, AR_SUB, x, y));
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
            else SETR(ins->a, arith_fast(L, AR_MUL, x, y));
          }
          NEXT();
  op_div:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) /
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else SETR(ins->a, arith_fast(L, AR_DIV, x, y));
          }
          NEXT();
  op_idiv:
          SETR(ins->a, arith_fast(L, AR_IDIV, R(ins->b), R(ins->c)));
          NEXT();
  op_mod:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == TV_INT && y.tt == TV_INT) {
              if (y.u.i == 0) SETR(ins->a, arith_fast(L, AR_MOD, x, y));
              else if (y.u.i == -1) R(ins->a) = tv_int(0);
              else {
                int64_t r = x.u.i % y.u.i;
                if (r != 0 && ((r < 0) != (y.u.i < 0))) r += y.u.i;
                R(ins->a) = tv_int(r);
              }
            } else if ((x.tt == TV_INT || x.tt == TV_NUM) &&
                       (y.tt == TV_INT || y.tt == TV_NUM)) {
              double xd = x.tt == TV_INT ? (double)x.u.i : x.u.n;
              double yd = y.tt == TV_INT ? (double)y.u.i : y.u.n;
              if (yd == 1.0) {
                double m = xd - floor(xd);
                if (m == 0.0) m = copysign(0.0, xd);
                R(ins->a) = tv_num(m);
              } else {
                double m = fmod(xd, yd);
                if (m != 0 && ((m < 0) != (yd < 0))) m += yd;
                R(ins->a) = tv_num(m);
              }
            } else SETR(ins->a, arith_fast(L, AR_MOD, x, y));
          }
          NEXT();
  op_pow:
          SETR(ins->a, arith_fast(L, AR_POW, R(ins->b), R(ins->c)));
          NEXT();
  op_band:
          SETR(ins->a, arith_fast(L, AR_BAND, R(ins->b), R(ins->c)));
          NEXT();
  op_bor:
          SETR(ins->a, arith_fast(L, AR_BOR, R(ins->b), R(ins->c)));
          NEXT();
  op_bxor:
          SETR(ins->a, arith_fast(L, AR_BXOR, R(ins->b), R(ins->c)));
          NEXT();
  op_shl:
          SETR(ins->a, arith_fast(L, AR_SHL, R(ins->b), R(ins->c)));
          NEXT();
  op_shr:
          SETR(ins->a, arith_fast(L, AR_SHR, R(ins->b), R(ins->c)));
          NEXT();
  op_addk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if (x.tt == TV_INT && y.tt == TV_INT) R(ins->a) = tv_int(wrap_add(x.u.i, y.u.i));
            else if (x.tt == TV_NUM && y.tt == TV_NUM) R(ins->a) = tv_num(x.u.n + y.u.n);
            else if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) +
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else SETR(ins->a, arith_fast(L, AR_ADD, x, y));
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
            else SETR(ins->a, arith_fast(L, AR_SUB, x, y));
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
            else SETR(ins->a, arith_fast(L, AR_MUL, x, y));
          }
          NEXT();
  op_divk:
          {
            TValue x = R(ins->b), y = K(ins->d);
            if ((x.tt == TV_INT || x.tt == TV_NUM) && (y.tt == TV_INT || y.tt == TV_NUM))
              R(ins->a) = tv_num((x.tt == TV_INT ? (double)x.u.i : x.u.n) /
                                 (y.tt == TV_INT ? (double)y.u.i : y.u.n));
            else SETR(ins->a, arith_fast(L, AR_DIV, x, y));
          }
          NEXT();
  op_addi:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_add(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n + (double)ins->d);
          else SETR(ins->a, arith_fast(L, AR_ADD, b, tv_int(ins->d)));
          NEXT();
        }
  op_subi:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_sub(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n - (double)ins->d);
          else SETR(ins->a, arith_fast(L, AR_SUB, b, tv_int(ins->d)));
          NEXT();
        }
  op_muli:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(wrap_mul(b.u.i, ins->d));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(b.u.n * (double)ins->d);
          else SETR(ins->a, arith_fast(L, AR_MUL, b, tv_int(ins->d)));
          NEXT();
        }
  op_unm:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int((int64_t)((uint64_t)0 - (uint64_t)b.u.i));
          else if (b.tt == TV_NUM) R(ins->a) = tv_num(-b.u.n);
          else SETR(ins->a, v_unm(L, b, ""));
          NEXT();
        }
  op_bnot:
          {
          TValue b = R(ins->b);
          if (b.tt == TV_INT) R(ins->a) = tv_int(~b.u.i);
          else SETR(ins->a, bnot_slow(L, b, &frame, ins->b));
          NEXT();
        }
  op_not:
          R(ins->a) = tv_bool(!truthy_v(R(ins->b)));
          NEXT();
  op_len:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_STR) R(ins->a) = tv_int((int64_t)vstr(b)->len);
            else if (b.tt == TV_TABLE && vtable(b)->meta.tt == TV_NIL) {
              Table *t = vtable(b);
              int j = t->asize;
              if (t->nused == 0 && (j == 0 || !ttisnil(t->array[j - 1])))
                R(ins->a) = tv_int(j);
              else if (j > 0 && !ttisnil(t->array[j - 1]) &&
                       ttisnil(table_get(t, tv_int(j + 1))))
                R(ins->a) = tv_int(j);
              else
                R(ins->a) = tv_int(table_len(t));
            } else SETR(ins->a, v_len(L, b, ""));
          }
          NEXT();
  op_nanzero:
          {
            TValue b = R(ins->b);
            R(ins->a) = is_nan(b) ? tv_int(0) : b;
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
          SETR(ins->a, acc);
          NEXT();
        }
  op_eq:
          {
            TValue x = R(ins->b), y = R(ins->c);
            if (x.tt == y.tt) {
              if (x.tt == TV_INT) R(ins->a) = tv_bool(x.u.i == y.u.i);
              else if (x.tt == TV_NUM) R(ins->a) = tv_bool(x.u.n == y.u.n);
              else if (x.tt == TV_STR) R(ins->a) = tv_bool(key_equal_fast(x, y));
              else if (x.tt == TV_BOOL) R(ins->a) = tv_bool(x.u.b == y.u.b);
              else if (x.tt == TV_NIL) R(ins->a) = tv_bool(1);
              else if (x.u.gc == y.u.gc) R(ins->a) = tv_bool(1);
              else SETR(ins->a, tv_bool(v_equal(L, x, y)));   /* __eq may apply */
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
              else if (x.tt == TV_STR) R(ins->a) = tv_bool(!key_equal_fast(x, y));
              else if (x.tt == TV_BOOL) R(ins->a) = tv_bool(x.u.b != y.u.b);
              else if (x.tt == TV_NIL) R(ins->a) = tv_bool(0);
              else if (x.u.gc == y.u.gc) R(ins->a) = tv_bool(0);
              else SETR(ins->a, tv_bool(!v_equal(L, x, y)));   /* __eq may apply */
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
            else SETR(ins->a, tv_bool(v_lessthan(L, x, y, 0, "", "")));
          }
          NEXT();
  op_le:
          {
            TValue x = R(ins->b), y = R(ins->c);
            int r;
            if (num_cmp_fast(x, y, 1, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, x, y, 1, "", "")));
          }
          NEXT();
  op_gt:
          {
            TValue x = R(ins->c), y = R(ins->b);
            int r;
            if (num_cmp_fast(x, y, 0, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, x, y, 0, "", "")));
          }
          NEXT();
  op_ge:
          {
            TValue x = R(ins->c), y = R(ins->b);
            int r;
            if (num_cmp_fast(x, y, 1, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, x, y, 1, "", "")));
          }
          NEXT();
  op_eqk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int eq;
            if (b.tt == kk.tt) {
              if (b.tt == TV_INT) eq = b.u.i == kk.u.i;
              else if (b.tt == TV_NUM) eq = b.u.n == kk.u.n;
              else if (b.tt == TV_STR) eq = key_equal_fast(b, kk);
              else if (b.tt == TV_BOOL) eq = b.u.b == kk.u.b;
              else if (b.tt == TV_NIL) eq = 1;
              else if (b.u.gc == kk.u.gc) eq = 1;
              else eq = v_equal(L, b, kk);
            } else eq = key_equal_fast(b, kk);
            SETR(ins->a, tv_bool(eq));
          }
          NEXT();
  op_nek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int eq;
            if (b.tt == kk.tt) {
              if (b.tt == TV_INT) eq = b.u.i == kk.u.i;
              else if (b.tt == TV_NUM) eq = b.u.n == kk.u.n;
              else if (b.tt == TV_STR) eq = key_equal_fast(b, kk);
              else if (b.tt == TV_BOOL) eq = b.u.b == kk.u.b;
              else if (b.tt == TV_NIL) eq = 1;
              else if (b.u.gc == kk.u.gc) eq = 1;
              else eq = v_equal(L, b, kk);
            } else eq = key_equal_fast(b, kk);
            SETR(ins->a, tv_bool(!eq));
          }
          NEXT();
  op_ltk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(b, kk, 0, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, b, kk, 0, "", "")));
          }
          NEXT();
  op_lek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(b, kk, 1, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, b, kk, 1, "", "")));
          }
          NEXT();
  op_gtk:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(kk, b, 0, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, kk, b, 0, "", "")));
          }
          NEXT();
  op_gek:
          {
            TValue b = R(ins->b), kk = K(ins->d);
            int r;
            if (num_cmp_fast(kk, b, 1, &r)) R(ins->a) = tv_bool(r);
            else SETR(ins->a, tv_bool(v_lessthan(L, kk, b, 1, "", "")));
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
            else SETR(ins->a, tv_bool(v_lessthan(L, b, tv_int(ins->d), 0, "", "")));
          }
          NEXT();
  op_lei:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i <= ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n <= (double)ins->d);
            else SETR(ins->a, tv_bool(v_lessthan(L, b, tv_int(ins->d), 1, "", "")));
          }
          NEXT();
  op_gti:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i > ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n > (double)ins->d);
            else SETR(ins->a, tv_bool(v_lessthan(L, tv_int(ins->d), b, 0, "", "")));
          }
          NEXT();
  op_gei:
          {
            TValue b = R(ins->b);
            if (b.tt == TV_INT) R(ins->a) = tv_bool(b.u.i >= ins->d);
            else if (b.tt == TV_NUM) R(ins->a) = tv_bool(b.u.n >= (double)ins->d);
            else SETR(ins->a, tv_bool(v_lessthan(L, tv_int(ins->d), b, 1, "", "")));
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
            int outoff = base + a;
            n = vm_exec(L, vcl(fn), frame.reg + a + 1, nargs2, outoff, want);
            REBASE();
            if (ins->c == 0) top = a + n;
            NEXT();
          }
          if (fn.tt == TV_CCLOSURE) {
            CClosure *cc = vccl(fn);
            if (cc->intrinsic) {
              int k = vm_try_intrinsic(L, cc, frame.reg + a + 1, nargs2, frame.reg + a, want);
              if (k >= 0) {
                if (ins->c == 0) top = a + k;
                NEXT();
              }
            }
            if (cc->fastcall != 2) {
              frame.call_method = -1;
              frame.call_reg = a;
            }
            if (cc->fastcall && nargs2 <= VM_CALL_ARGS_INLINE) {
              if (cc->fastcall == 2) {
                if (want == 0) {
                  n = vm_call_c_target(L, cc, frame.reg + a + 1, nargs2, NULL, 0, -1);
                } else {
                  int outoff = base + a;
                  n = vm_call_c_target(L, cc, frame.reg + a + 1, nargs2, frame.reg + a,
                                       want, outoff);
                }
              } else if (want == 0) {
                vm_call_c_void(L, cc, frame.reg + a + 1, nargs2);
                n = 0;
              } else {
                int outoff = base + a;
                n = vm_call_c_body(L, cc, frame.reg + a + 1, nargs2, frame.reg + a, want, outoff);
              }
            } else {
              int outoff = base + a;
              n = vm_call_c(L, cc, frame.reg + a + 1, nargs2, frame.reg + a, want, outoff);
            }
            REBASE();
            if (ins->c == 0) top = a + n;
            NEXT();
          }
          frame.call_method = -1;
          frame.call_reg = a;
          n = vm_call(L, fn, frame.reg + a + 1, nargs2, frame.reg + a, want);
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
            vm_close_upvals(L, frame.reg);
            memmove(frame.reg, frame.reg + a + 1, (size_t)nargs2 * sizeof(TValue));
            L->vmframe = frame.prev;
            cl = vcl(fn);
            args = frame.reg;
            nargs = nargs2;
            goto restart;
          }
          {
            frame.call_method = -1;
            frame.call_reg = a;
            int n = vm_call(L, fn, frame.reg + a + 1, nargs2, frame.reg, -1);
            REBASE();
            if (out_idx >= 0) {
              int k = want < 0 ? n : want;
              if (out_idx + k > L->stacksize) {
                vm_stack_grow(L, out_idx + k);
                REBASE();
              }
            }
            vm_close_upvals(L, frame.reg);
            L->vmframe = frame.prev;
            L->stacktop = base;
            L->nCcalls--;
            L->cstate = oldcstate;
            if (out_idx >= 0) {
              TValue *dst = L->stack + out_idx;
              int k = want < 0 ? n : want;
              TValue nilv = tv_nil();
              for (int i = 0; i < k; i++) dst[i] = i < n ? frame.reg[i] : nilv;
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
          if (frame.openup) vm_close_upvals(L, frame.reg);
          if (out_idx >= 0) {
            int k = want < 0 ? n : want;
            if (out_idx + k > L->stacksize) vm_stack_grow(L, out_idx + k);
            TValue *dst = L->stack + out_idx;
            if (k == 1) {
              dst[0] = n > 0 ? frame.reg[a] : tv_nil();
            } else if (k > 0) {
              TValue *src = frame.reg + a;
              int copy = k < n ? k : n;
              if (copy > 0) {
                if (out_idx + copy <= base)
                  memcpy(dst, src, (size_t)copy * sizeof(TValue));
                else
                  for (int i = 0; i < copy; i++) dst[i] = src[i];
              }
              if (copy < k) memset(dst + copy, 0, (size_t)(k - copy) * sizeof(TValue));
            }
          } else if (n > 0 && a > 0) {
            memmove(frame.reg, frame.reg + a, (size_t)n * sizeof(TValue));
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
              if (np->upvals[i].instack) nc->upvals[i] = vm_find_upval(L, frame.reg + np->upvals[i].idx);
              else nc->upvals[i] = cl->upvals[np->upvals[i].idx];
            }
            nc->nupvals = np->nupvals;
          }
          NEXT();
        }
  op_close:
          vm_close_upvals(L, frame.reg + ins->a);
          NEXT();
  op_forprep:
          {
          if (!vm_for_prep(L, frame.reg, ins->a, ins->b)) pc += ins->d;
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
          int n = vm_call(L, fn, argv, 2, frame.reg + a + 3, nres);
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

#ifndef SLC_VM_INTERNAL_H
#define SLC_VM_INTERNAL_H

#include "lua.h"

#include <math.h>

int vm_exec(lua_State *L, Closure *cl, TValue *args, int nargs, int out_idx, int want);
void vm_oom(void);
void vm_stack_grow(lua_State *L, int need);
TValue *vm_rebase(lua_State *L, TValue *p, TValue *old, int oldsize);
const char *vm_reg_desc_internal(VMFrame *f, int reg, char *buf, size_t n);
void vm_work_check_slow(lua_State *L);

/* Set up a numeric for. Integer loops keep a remaining-iteration count in
 * R[a] and the current value in R[a+1]; float loops keep the current value in
 * R[a] and the limit in R[a+1]. R[a+2] is the step in both, and the loop
 * variable lives in R[uservar]. Inline because the dispatch loop runs it on
 * every loop entry. */
static inline int vm_for_prep(lua_State *L, TValue *reg, int a, int uservar) {
  TValue sv = reg[a], lv = reg[a + 1], pv = reg[a + 2];
  int64_t istart, ilimit, istep;
  /* The loop is an integer loop only when the initial value and the step are
   * integers; a float limit is floored. `for i = 1.0, 2` stays a float loop,
   * so the loop variable keeps its float subtype. */
  int si = sv.tt == TV_INT ? (istart = sv.u.i, 1) : 0;
  int pi = pv.tt == TV_INT ? (istep = pv.u.i, 1) : 0;
  int li = v_tointeger(lv, &ilimit);
  if (si && pi && li) {
    if (istep == 0) lua_runerror(L, "'for' step is zero");
    uint64_t count;
    if (istep > 0) {
      if (istart > ilimit) return 0;
      count = ((uint64_t)ilimit - (uint64_t)istart) / (uint64_t)istep;
    } else {
      if (istart < ilimit) return 0;
      uint64_t mag = (uint64_t)0 - (uint64_t)istep;
      count = ((uint64_t)istart - (uint64_t)ilimit) / mag;
    }
    reg[a] = tv_int((int64_t)count);
    reg[a + 1] = tv_int(istart);
    reg[a + 2] = tv_int(istep);
    reg[uservar] = tv_int(istart);
    return 1;
  }
  /* Float loop. */
  TValue ns, nl, np;
  if (!v_tonumber(sv, &ns)) lua_runerror(L, "'for' initial value must be a number");
  if (!v_tonumber(lv, &nl)) lua_runerror(L, "'for' limit must be a number");
  if (!v_tonumber(pv, &np)) lua_runerror(L, "'for' step must be a number");
  double dstart = ns.tt == TV_INT ? (double)ns.u.i : ns.u.n;
  double dlimit = nl.tt == TV_INT ? (double)nl.u.i : nl.u.n;
  double dstep = np.tt == TV_INT ? (double)np.u.i : np.u.n;
  if (dstep == 0) lua_runerror(L, "'for' step is zero");
  if ((dstep > 0 && dstart > dlimit) || (dstep < 0 && dstart < dlimit)) return 0;
  reg[a] = tv_num(dstart);
  reg[a + 1] = tv_num(dlimit);
  reg[a + 2] = tv_num(dstep);
  reg[uservar] = tv_num(dstart);
  return 1;
}

SLC_INLINE int truthy_v(TValue v) { return !(v.tt == TV_NIL || (v.tt == TV_BOOL && !v.u.b)); }

SLC_INLINE int64_t wrap_add(int64_t a, int64_t b) { return (int64_t)((uint64_t)a + (uint64_t)b); }
SLC_INLINE int64_t wrap_sub(int64_t a, int64_t b) { return (int64_t)((uint64_t)a - (uint64_t)b); }
SLC_INLINE int64_t wrap_mul(int64_t a, int64_t b) { return (int64_t)((uint64_t)a * (uint64_t)b); }

SLC_INLINE int64_t int_idiv(lua_State *L, int64_t x, int64_t y) {
  if (y == 0) lua_runerror(L, "attempt to divide by zero");
  if (y == -1) return (int64_t)((uint64_t)0 - (uint64_t)x);
  int64_t q = x / y;
  int64_t r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) q--;
  return q;
}

SLC_INLINE int64_t int_mod(lua_State *L, int64_t x, int64_t y) {
  if (y == 0) lua_runerror(L, "attempt to perform 'n%%0'");
  if (y == -1) return 0;
  int64_t r = x % y;
  if (r != 0 && ((r < 0) != (y < 0))) r += y;
  return r;
}

SLC_INLINE int64_t shift_left(int64_t x, int64_t sh) {
  uint64_t u = (uint64_t)x;
  if (sh < 0) { if (sh <= -64) return 0; return (int64_t)(u >> (unsigned)(-sh)); }
  if (sh >= 64) return 0;
  return (int64_t)(u << (unsigned)sh);
}

SLC_INLINE int64_t shift_right(int64_t x, int64_t sh) {
  uint64_t u = (uint64_t)x;
  if (sh < 0) { if (sh <= -64) return 0; return (int64_t)(u << (unsigned)(-sh)); }
  if (sh >= 64) return 0;
  return (int64_t)(u >> (unsigned)sh);
}

/* The failing arithmetic opcode names its operand registers, so the error can
 * say "(upvalue 'a')" or "(field 'size')" the way Lua does. */
/* The registers the running arithmetic opcode reads, so an error can name
 * them. Recorded (not formatted) on the way in, in case the operation fails. */
SLC_INLINE void note_arith_regs(lua_State *L) {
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

SLC_INLINE TValue arith_fast(lua_State *L, int op, TValue a, TValue b) {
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
  int hasup = c->nup;
  CClosure *oldcfunc = NULL;
  L->cfuncname = c->name ? c->name->data : "?";
  if (hasup) {
    oldcfunc = L->cfunc;
    L->cfunc = c;
  }
  L->cstate = 1 | ((oldcstate & 1) << 1);
  L->cframes++;
  int nres = c->fn(L, cargs, nargs);
  L->cframes--;
  int k = want < 0 ? nres : want;
  if (k < 0) k = 0;
  if (k > 0) {
    if (nres < 0) nres = 0;
    int from = L->tstop - nres;
    if (from < tsbase) from = tsbase;
    if (outoff >= 0) {
      /* A multret call (table.unpack, a callee returning many values) can
       * write past the caller's static register window, so grow the register
       * stack before copying the results into it. */
      if (outoff + k > L->stacksize) vm_stack_grow(L, outoff + k);
      out = L->stack + outoff;
    }
    if (k == 1) {
      out[0] = nres > 0 ? L->ts[from] : tv_nil();
    } else {
      TValue nilv = tv_nil();
      for (int i = 0; i < k; i++) out[i] = i < nres ? L->ts[from + i] : nilv;
    }
  }
  L->tstop = tsbase;
  L->cfuncname = oldname;
  if (hasup) L->cfunc = oldcfunc;
  L->cstate = oldcstate;
  return k;
}

/* Statement-call form: no results are kept, so skip the result copy. */
SLC_INLINE void vm_call_c_void(lua_State *L, CClosure *c, TValue *cargs, int nargs) {
  int tsbase = L->tstop;
  const char *oldname = L->cfuncname;
  int oldcstate = L->cstate;
  int hasup = c->nup;
  CClosure *oldcfunc = NULL;
  L->cfuncname = c->name ? c->name->data : "?";
  if (hasup) {
    oldcfunc = L->cfunc;
    L->cfunc = c;
  }
  L->cstate = 1 | ((oldcstate & 1) << 1);
  L->cframes++;
  c->fn(L, cargs, nargs);
  L->cframes--;
  L->tstop = tsbase;
  L->cfuncname = oldname;
  if (hasup) L->cfunc = oldcfunc;
  L->cstate = oldcstate;
}

/* Target methods (fastcall == 2) never raise a Lua error from C code; their
 * only Lua work goes through fast_fallback, which installs the caller state.
 * The name and cfunc stay set for error text and profiling. */
SLC_INLINE int vm_call_c_target(lua_State *L, CClosure *c, TValue *cargs, int nargs,
                                TValue *out, int want, int outoff) {
  int tsbase = L->tstop;
  const char *oldname = L->cfuncname;
  CClosure *oldcfunc = L->cfunc;
  L->cfuncname = c->name ? c->name->data : "?";
  L->cfunc = c;
  int nres = c->fn(L, cargs, nargs);
  int k = want < 0 ? nres : want;
  if (k < 0) k = 0;
  if (k > 0) {
    if (nres < 0) nres = 0;
    int from = L->tstop - nres;
    if (from < tsbase) from = tsbase;
    if (outoff >= 0) {
      if (outoff + k > L->stacksize) vm_stack_grow(L, outoff + k);
      out = L->stack + outoff;
    }
    if (k == 1) {
      out[0] = nres > 0 ? L->ts[from] : tv_nil();
    } else {
      TValue nilv = tv_nil();
      for (int i = 0; i < k; i++) out[i] = i < nres ? L->ts[from + i] : nilv;
    }
  }
  L->tstop = tsbase;
  L->cfuncname = oldname;
  L->cfunc = oldcfunc;
  return k;
}

#endif

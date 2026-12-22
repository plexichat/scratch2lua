#ifndef SLC_VM_INTERNAL_H
#define SLC_VM_INTERNAL_H

#include "lua.h"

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

#endif

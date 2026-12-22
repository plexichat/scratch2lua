#include "vm_internal.h"

/* Entry point used by lua_exec_closure: results land on L->ts at `base`. */
int vm_run_closure(lua_State *L, Closure *cl, TValue *args, int nargs, int base) {
  int sb = L->stacktop;
  int n = vm_exec(L, cl, args, nargs, -1, -1);
  lua_ts_reserve(L, (base + n) - L->tstop);
  for (int i = 0; i < n; i++) L->ts[base + i] = L->stack[sb + i];
  L->tstop = base + n;
  return n;
}

/* Call a Lua closure from C and copy its results straight into `out`,
 * skipping the temporary-stack round trip lua_exec_closure/vm_run_closure
 * make for callers that want the values on L->ts. */
int vm_call_lua(lua_State *L, Closure *cl, TValue *args, int nargs, TValue *out, int want) {
  int base = L->stacktop;
  int n = vm_exec(L, cl, args, nargs, -1, -1);
  TValue *res = L->stack + base;
  int k = want < 0 ? n : want;
  for (int i = 0; i < k; i++) out[i] = i < n ? res[i] : tv_nil();
  return n;
}

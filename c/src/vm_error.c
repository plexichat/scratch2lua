#include "vm_internal.h"

#include <stdio.h>

/* Names the expression a register holds, for error text. The instruction that
 * last wrote the register is where the compiler leaves the global, field,
 * upvalue or method name the source used; a local variable lives in a register
 * directly, so its name is not available here. Only consulted on the way to an
 * error, so nothing is formatted on the fast path. */
const char *vm_reg_desc_internal(VMFrame *f, int reg, char *buf, size_t n) {
  if (!f || !f->proto || !f->proto->code || f->pc <= f->proto->code) return NULL;
  Proto *p = f->proto;
  const Instr *prev = NULL;
  /* The load that filled the register can sit a few instructions back, after
   * the loads of the other operands, so look back a little for its writer. */
  for (int back = 1; back <= 8; back++) {
    const Instr *cand = f->pc - back;
    if (cand < p->code) break;
    if (cand->a == reg) { prev = cand; break; }
  }
  if (!prev) return NULL;
  int kidx = -1;
  const char *kind = NULL;
  switch (prev->op) {
    case OP_GETUPVAL:
      if (prev->b < p->nupvals && p->upvals[prev->b].name) {
        snprintf(buf, n, "upvalue '%s'", p->upvals[prev->b].name->data);
        return buf;
      }
      return NULL;
    case OP_GETGLOBAL:
      kind = "global"; kidx = prev->d; break;
    case OP_GETTABUP:
      kind = "global"; kidx = prev->c; break;
    case OP_GETFIELD:
      kind = "field"; kidx = prev->d; break;
    case OP_SELF:
      kind = "method"; kidx = prev->c; break;
    case OP_SELFK:
      kind = "method"; kidx = prev->d; break;
    default:
      return NULL;
  }
  if (kidx < 0 || kidx >= p->nk || !ttisstring(p->k[kidx])) return NULL;
  snprintf(buf, n, "%s '%s'", kind, vstr(p->k[kidx])->data);
  return buf;
}

/* Exported form for the error paths in value.c. */
const char *vm_reg_desc(lua_State *L, int reg, char *buf, size_t n) {
  if (reg < 0) return NULL;
  return vm_reg_desc_internal(L->vmframe, reg, buf, n);
}

/* Whether the call in register `reg` came from `obj:method()`, which is how a
 * method's second argument is reported as its first. Only consulted when an
 * argument error is raised, so the hot call path does not scan. */
int vm_call_is_method(VMFrame *f, int reg) {
  if (!f || !f->proto || !f->pc || f->pc <= f->proto->code) return 0;
  Proto *p = f->proto;
  for (int back = 1; back <= 8; back++) {
    const Instr *cand = f->pc - back;
    if (cand < p->code) break;
    if (cand->a != reg) continue;
    return cand->op == OP_SELF || cand->op == OP_SELFK;
  }
  return 0;
}

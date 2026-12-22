#ifndef SLC_VM_INTERNAL_H
#define SLC_VM_INTERNAL_H

#include "lua.h"

int vm_exec(lua_State *L, Closure *cl, TValue *args, int nargs, int out_idx, int want);
void vm_oom(void);
void vm_stack_grow(lua_State *L, int need);
TValue *vm_rebase(lua_State *L, TValue *p, TValue *old, int oldsize);
const char *vm_reg_desc_internal(VMFrame *f, int reg, char *buf, size_t n);
int vm_for_prep(lua_State *L, TValue *reg, int a, int uservar);
void vm_work_check_slow(lua_State *L);

#endif

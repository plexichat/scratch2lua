#include "vm_internal.h"

#include <stdlib.h>
#include <stdio.h>

void vm_oom(void) {
  fprintf(stderr, "slc: not enough memory\n");
  exit(1);
}

/* Open upvalues and frame register pointers address the register stack
 * directly, so they must be rebased whenever it is reallocated. */
static void stack_fixup(lua_State *L, TValue *old, int oldsize) {
  for (VMFrame *f = L->vmframe; f; f = f->prev) {
    if (f->reg >= old && f->reg < old + oldsize)
      f->reg = L->stack + (f->reg - old);
    for (Upval *uv = f->openup; uv; uv = uv->nextopen)
      if (uv->v >= old && uv->v < old + oldsize)
        uv->v = L->stack + (uv->v - old);
  }
}

void vm_stack_grow(lua_State *L, int need) {
  if (need <= L->stacksize) return;
  int ncap = L->stacksize ? L->stacksize * 2 : 256;
  while (ncap < need) ncap *= 2;
  TValue *old = L->stack;
  int oldsize = L->stacksize;
  TValue *ns = (TValue *)realloc(L->stack, (size_t)ncap * sizeof(TValue));
  if (!ns) vm_oom();
  for (int i = oldsize; i < ncap; i++) ns[i] = tv_nil();
  L->stack = ns;
  L->stacksize = ncap;
  stack_fixup(L, old, oldsize);
}

TValue *vm_rebase(lua_State *L, TValue *p, TValue *old, int oldsize) {
  if (!p) return NULL;
  if (p >= old && p < old + oldsize) return L->stack + (p - old);
  return p;
}

/* ---------------- upvalues ---------------- */

Upval *vm_find_upval(lua_State *L, TValue *slot) {
  Upval *uv = L->vmframe ? L->vmframe->openup : NULL;
  for (; uv; uv = uv->nextopen)
    if (uv->v == slot) return uv;
  uv = (Upval *)gc_alloc(L->vm, sizeof(Upval), GC_UPVAL);
  uv->v = slot;
  uv->value = tv_nil();
  uv->nextopen = L->vmframe ? L->vmframe->openup : NULL;
  if (L->vmframe) L->vmframe->openup = uv;
  return uv;
}

void vm_close_upvals(lua_State *L, TValue *from) {
  VMFrame *f = L->vmframe;
  if (!f) return;
  Upval **pp = &f->openup;
  while (*pp) {
    Upval *uv = *pp;
    if (uv->v >= from) {
      uv->value = *uv->v;
      uv->v = &uv->value;
      *pp = uv->nextopen;
    } else {
      pp = &uv->nextopen;
    }
  }
}

/* Close every upvalue held by frames above `stop`. A longjmp out of the VM
 * abandons those frames without running their epilogues, and an upvalue left
 * pointing into the register stack would later be read as a live TValue after
 * the slot has been reused. */
void vm_abandon_frames(lua_State *L, VMFrame *stop) {
  for (VMFrame *f = L->vmframe; f && f != stop; f = f->prev) {
    Upval *uv = f->openup;
    while (uv) {
      Upval *next = uv->nextopen;
      uv->value = *uv->v;
      uv->v = &uv->value;
      uv = next;
    }
    f->openup = NULL;
  }
}

/* Mark a thread's live frames. A frame abandoned by a longjmp can leave an
 * upvalue pointing at a register slot that has since been reused, so an
 * upvalue is only followed when it is closed or points into this thread's
 * register stack. */
void vm_frame_gc_mark(VM *vm, lua_State *L, VMFrame *f) {
  TValue *lo = L->stack;
  TValue *hi = L->stack + L->stacksize;
  for (; f; f = f->prev) {
    if (f->reg >= lo && f->reg + f->nreg <= hi)
      for (int i = 0; i < f->nreg; i++) gc_mark_value(vm, f->reg[i]);
    for (Upval *uv = f->openup; uv; uv = uv->nextopen) {
      gc_mark_obj(vm, (GCObject *)uv);
      if (uv->v == &uv->value) gc_mark_value(vm, uv->value);
      else if (uv->v >= lo && uv->v < hi) gc_mark_value(vm, *uv->v);
    }
  }
}

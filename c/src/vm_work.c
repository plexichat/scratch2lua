#include "vm_internal.h"

/* ---------------- work-time budget ---------------- */

/* Opt-in work-time budget: when the stdlib arms a deadline, a coroutine that
 * keeps looping past it yields back to the sequencer at a loop back-edge, the
 * way TurboWarp's sequencer stops a thread when its work time is up. Only
 * project chunks are interrupted: suspending a stdlib loop halfway through
 * walking runtime.threads or a target list would let another thread mutate the
 * table underneath it when the frame's pass continues. */
static int vm_chunk_is_stdlib(const char *name) {
  if (name == NULL) return 0;
  return strstr(name, "/stdlib/") != NULL ||
         strstr(name, "\\stdlib\\") != NULL ||
         strncmp(name, "stdlib/", 7) == 0 ||
         strncmp(name, "stdlib\\", 7) == 0;
}

void vm_work_check_slow(lua_State *L) {
  VM *vm = L->vm;
  vm->work_ticks = 64;
  VMFrame *f = L->vmframe;
  if (f != NULL && f->chunk != NULL && vm_chunk_is_stdlib(f->chunk->name)) return;
  double now = lua_clock_seconds() * 1000.0;
  int work_due = vm->work_deadline_ms > 0.0 && now >= vm->work_deadline_ms;
  int warp_due = vm->warp_deadline_ms > 0.0 && now >= vm->warp_deadline_ms;
  if (!work_due && !warp_due) return;
  if (L->ismain || L->caller == NULL) return;
  L->nxfer = 0;
  L->status = CO_SUSPENDED;
  L->caller->status = CO_RUNNING;
  vm->current = L->caller;
  lua_switch(L, L->caller);
  L->status = CO_RUNNING;
  vm->current = L;
}

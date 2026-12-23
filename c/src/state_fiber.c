#include "state_internal.h"

#include <stdlib.h>
#include <string.h>

static char *approx_sp(void) {
#if defined(__GNUC__) && defined(__x86_64__)
  char *sp;
  __asm__ volatile("movq %%rsp, %0" : "=r"(sp));
  return sp;
#elif defined(__GNUC__) && defined(__i386__)
  char *sp;
  __asm__ volatile("movl %%esp, %0" : "=r"(sp));
  return sp;
#elif defined(__GNUC__) && defined(__aarch64__)
  char *sp;
  __asm__ volatile("mov %0, sp" : "=r"(sp));
  return sp;
#else
  return (char *)__builtin_frame_address(0) - 2048;
#endif
}

#ifdef SLC_CUSTOM_CTX
extern void slc_ctx_switch(void **save_sp, void *new_sp, void *new_high, void *new_low);
extern void slc_ctx_entry(void);
void slc_ctx_entry_c(void *p);
__asm__(
  ".text\n"
  ".p2align 4\n"
  ".globl slc_ctx_switch\n"
  ".def slc_ctx_switch; .scl 2; .type 32; .endef\n"
  "slc_ctx_switch:\n"
  "  push %rbx\n"
  "  push %rbp\n"
  "  push %rdi\n"
  "  push %rsi\n"
  "  push %r12\n"
  "  push %r13\n"
  "  push %r14\n"
  "  push %r15\n"
  "  sub $160, %rsp\n"
  "  movdqu %xmm6, 0(%rsp)\n"
  "  movdqu %xmm7, 16(%rsp)\n"
  "  movdqu %xmm8, 32(%rsp)\n"
  "  movdqu %xmm9, 48(%rsp)\n"
  "  movdqu %xmm10, 64(%rsp)\n"
  "  movdqu %xmm11, 80(%rsp)\n"
  "  movdqu %xmm12, 96(%rsp)\n"
  "  movdqu %xmm13, 112(%rsp)\n"
  "  movdqu %xmm14, 128(%rsp)\n"
  "  movdqu %xmm15, 144(%rsp)\n"
  "  movq %rsp, (%rcx)\n"
  /* Swap the TEB stack bounds so SEH-based setjmp/longjmp (the parser) and
   * stack probes see the stack we are switching to. */
  "  movq %gs:0x30, %rax\n"
  "  movq %r8, 0x08(%rax)\n"
  "  movq %r9, 0x10(%rax)\n"
  "  movq %rdx, %rsp\n"
  "  movdqu 0(%rsp), %xmm6\n"
  "  movdqu 16(%rsp), %xmm7\n"
  "  movdqu 32(%rsp), %xmm8\n"
  "  movdqu 48(%rsp), %xmm9\n"
  "  movdqu 64(%rsp), %xmm10\n"
  "  movdqu 80(%rsp), %xmm11\n"
  "  movdqu 96(%rsp), %xmm12\n"
  "  movdqu 112(%rsp), %xmm13\n"
  "  movdqu 128(%rsp), %xmm14\n"
  "  movdqu 144(%rsp), %xmm15\n"
  "  add $160, %rsp\n"
  "  pop %r15\n"
  "  pop %r14\n"
  "  pop %r13\n"
  "  pop %r12\n"
  "  pop %rsi\n"
  "  pop %rdi\n"
  "  pop %rbp\n"
  "  pop %rbx\n"
  "  ret\n"
  ".globl slc_ctx_entry\n"
  ".def slc_ctx_entry; .scl 2; .type 32; .endef\n"
  "slc_ctx_entry:\n"
  "  mov %rbx, %rcx\n"
  "  sub $40, %rsp\n"
  "  call slc_ctx_entry_c\n"
  "  ud2\n"
);

/* Build the initial switch frame at the top of a fresh stack: the saved
 * register block slc_ctx_switch restores, with rbx carrying the lua_State and
 * the return address pointing at the entry trampoline. */
static void *ctx_init_stack(void *mem, size_t size, void *arg) {
  uintptr_t top = ((uintptr_t)mem + size) & ~(uintptr_t)15;
  uintptr_t frame = (top - 232) & ~(uintptr_t)15;
  uint64_t *f = (uint64_t *)frame;
  memset(f, 0, 29 * sizeof(uint64_t));
  f[27] = (uint64_t)(uintptr_t)arg;
  f[28] = (uint64_t)(uintptr_t)slc_ctx_entry;
  return (void *)f;
}

static void ctx_read_teb_stack(void **base, void **limit) {
  void *teb;
  __asm__ volatile("movq %%gs:0x30, %0" : "=r"(teb));
  *base = *(void **)((char *)teb + 0x08);
  *limit = *(void **)((char *)teb + 0x10);
}
#endif

/* ---------------- fibers ---------------- */

static void main_trampoline(lua_State *L);
static void co_run(lua_State *L);

#ifdef SLC_CUSTOM_CTX
static void set_stack_bounds(lua_State *L) { (void)L; }

void slc_ctx_entry_c(void *p) {
  lua_State *L = (lua_State *)p;
  if (L->ismain) main_trampoline(L);
  else co_run(L);
  for (;;) {
  }
}
#elif defined(_WIN32)
static void set_stack_bounds(lua_State *L) {
  volatile char marker = 0;
  MEMORY_BASIC_INFORMATION mbi;
  if (VirtualQuery((LPCVOID)&marker, &mbi, sizeof(mbi)) == sizeof(mbi)) {
    L->stack_low = (char *)mbi.AllocationBase;
    if (L->stack_size == 0) L->stack_size = mbi.RegionSize;
    uintptr_t m = (uintptr_t)&marker;
    L->stack_high = (char *)((m | 0xFFFu) + 1u);
    if (L->stack_high > L->stack_low + L->stack_size)
      L->stack_high = L->stack_low + L->stack_size;
  } else {
    uintptr_t m = (uintptr_t)&marker;
    L->stack_low = (char *)(m - 1024 * 1024);
    L->stack_high = (char *)(m + 1024 * 1024);
    L->stack_size = 2 * 1024 * 1024;
  }
}

static VOID CALLBACK main_fiber_proc(PVOID p) {
  main_trampoline((lua_State *)p);
  ExitThread(0);
}
#elif defined(__wasm__)
static void set_stack_bounds(lua_State *L) {
  volatile char marker = 0;
  uintptr_t m = (uintptr_t)&marker;
  size_t mem_bytes = (size_t)__builtin_wasm_memory_size(0) * 65536u;
  uintptr_t high = m + 4096u;
  if (high > mem_bytes) high = mem_bytes;
  L->stack_high = (char *)high;
  L->stack_size = CO_STACK_SIZE;
  L->stack_low = (char *)(high > L->stack_size ? high - L->stack_size : 0);
}
#else
static void set_stack_bounds(lua_State *L) {
  (void)L;
}

static void main_context_proc(uintptr_t p) {
  main_trampoline((lua_State *)p);
  for (;;) pause();
}
#endif

static void switch_to_creator(VM *vm) {
  lua_State *L = vm->mainthread;
  volatile char marker = 0;
  L->sp_at_switch = (char *)&marker;
#ifdef SLC_CUSTOM_CTX
  slc_ctx_switch(&L->fiber, vm->creator_sp, vm->creator_stack_base, vm->creator_stack_limit);
#elif defined(_WIN32)
  SwitchToFiber(vm->os_fiber);
#elif !defined(__wasm__)
  swapcontext(&L->ctx, &vm->creator_ctx);
#else
  (void)marker;
#endif
}

static void main_trampoline(lua_State *L) {
  VM *vm = L->vm;
  vm->current = L;
  L->status = CO_RUNNING;
  L->started = 1;
  set_stack_bounds(L);
  ErrJmp ej;
  ej.prev = NULL;
  L->errjmp = &ej;
  if (slc_setjmp(ej.buf) == 0) {
    vm->main_result = vm->main_entry ? vm->main_entry(vm->main_arg) : 0;
  } else {
    state_fallback_error_value(L, L->errval);
    vm->main_result = 1;
  }
  L->errjmp = NULL;
  L->status = CO_DEAD;
  vm->main_done = 1;
  switch_to_creator(vm);
}

static __attribute__((noinline)) void co_run_body(lua_State *L) {
  TValue fn = L->startfn;
  int base = L->tstop;
  for (int i = 0; i < L->nxfer; i++) lua_ts_push(L, L->xfer[i]);
  lua_call_at(L, fn, base, L->nxfer);
  int n = L->tstop - base;
  state_xfer_set(L, L->ts + base, n);
  L->failed = 0;
}

static void co_run(lua_State *L) {
  L->status = CO_RUNNING;
  L->started = 1;
  ErrJmp ej;
  ej.prev = NULL;
  L->errjmp = &ej;
  if (slc_setjmp(ej.buf) == 0) {
    co_run_body(L);
  } else {
    state_xfer_set(L, &L->errval, 1);
    L->failed = 1;
    /* The longjmp skipped the VM epilogue: the frame chain points into this
     * fiber's stack and the register top is stale. Clear both, or the GC will
     * walk a dead frame when it collects the coroutine. */
    L->vmframe = NULL;
    L->stacktop = 0;
  }
  L->errjmp = NULL;
  L->status = CO_DEAD;
#ifdef _WIN32
  if (L->slot) ((FiberSlot *)L->slot)->clean = 1;
#endif
#ifdef __wasm__
  if (L->caller) {
    L->sp_at_switch = approx_sp();
    s2l_wasm_fiber_finish(L, L->caller);
  }
#else
  if (L->caller) lua_switch(L, L->caller);
#endif
}

#if !defined(_WIN32) && !defined(__wasm__)
static void co_context_proc(uintptr_t p) {
  lua_State *L = (lua_State *)p;
  co_run(L);
  for (;;) pause();
}
#endif

#ifdef __wasm__
__attribute__((export_name("s2l_wasm_co_entry")))
void s2l_wasm_co_entry(lua_State *L) {
  set_stack_bounds(L);
  co_run(L);
}
#endif

#if defined(_WIN32) && !defined(SLC_CUSTOM_CTX)
static VOID CALLBACK fiber_proc(PVOID p) {
  FiberSlot *slot = (FiberSlot *)p;
  VM *vm = slot->vm;
  for (;;) {
    lua_State *L = slot->L;
    if (!L) {
      SwitchToFiber(vm->os_fiber);
      continue;
    }
    if (!slot->low) {
      volatile char marker = 0;
      MEMORY_BASIC_INFORMATION mbi;
      if (VirtualQuery((LPCVOID)&marker, &mbi, sizeof(mbi)) == sizeof(mbi)) {
        slot->low = (char *)mbi.AllocationBase;
        slot->size = CO_STACK_SIZE;
        uintptr_t m = (uintptr_t)&marker;
        slot->high = (char *)((m | 0xFFFu) + 1u);
        if (slot->high > slot->low + slot->size) slot->high = slot->low + slot->size;
      } else {
        uintptr_t m = (uintptr_t)&marker;
        slot->low = (char *)(m - 1024 * 1024);
        slot->high = (char *)(m + 1024 * 1024);
        slot->size = 2 * 1024 * 1024;
      }
    }
    L->stack_low = slot->low;
    L->stack_high = slot->high;
    L->stack_size = slot->size;
    slot->clean = 0;
    co_run(L);
    /* returned here after this fiber was recycled for a new lua_State */
  }
}
#endif

static int create_coroutine_fiber(lua_State *L) {
  if (L->fiber) return 1;
#ifdef __wasm__
  /* The host runtime owns the stack, so a coroutine holds no fiber memory
   * here; its saved-stack copy is charged when it is written. Charging a
   * stack per thread inflates the GC threshold by 64 KB per live thread, and
   * clone-heavy projects run thousands of threads. */
  L->fiber = (void *)1;
#elif defined(_WIN32)
  VM *vm = L->vm;
  FiberSlot *slot = (FiberSlot *)vm->fiber_pool;
  if (slot) {
    vm->fiber_pool = slot->next;
    slot->next = NULL;
  } else {
    slot = (FiberSlot *)calloc(1, sizeof(FiberSlot));
    if (!slot) return 0;
    slot->vm = vm;
#ifdef SLC_CUSTOM_CTX
    slot->mem = VirtualAlloc(NULL, CO_STACK_SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!slot->mem) { free(slot); return 0; }
    slot->low = (char *)slot->mem;
    slot->high = slot->low + CO_STACK_SIZE;
    slot->size = CO_STACK_SIZE;
#else
    slot->handle = CreateFiber(CO_STACK_SIZE, (LPFIBER_START_ROUTINE)fiber_proc, slot);
    if (!slot->handle) { free(slot); return 0; }
#endif
  }
  slot->L = L;
  slot->clean = 0;
  L->slot = slot;
#ifdef SLC_CUSTOM_CTX
  L->fiber = ctx_init_stack(slot->mem, slot->size, L);
#else
  L->fiber = slot->handle;
#endif
  L->stack_low = slot->low;
  L->stack_high = slot->high;
  L->stack_size = slot->size ? slot->size : CO_STACK_SIZE;
  vm->fiber_bytes += FIBER_GC_BYTES;
#else
  size_t sz = CO_STACK_SIZE;
  void *mem = mmap(NULL, sz, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (mem == MAP_FAILED) return 0;
  L->stack_low = (char *)mem;
  L->stack_size = sz;
  if (getcontext(&L->ctx) != 0) {
    munmap(mem, sz);
    L->stack_low = NULL;
    return 0;
  }
  L->ctx.uc_stack.ss_sp = mem;
  L->ctx.uc_stack.ss_size = sz;
  L->ctx.uc_link = NULL;
  makecontext(&L->ctx, (void (*)(void))co_context_proc, 1, (uintptr_t)L);
  L->fiber = (void *)1;
  L->vm->fiber_bytes += FIBER_GC_BYTES;
#endif
  return 1;
}

int lua_start_thread(lua_State *L) {
  return create_coroutine_fiber(L);
}

#ifdef __wasm__
/* The host runtime gives a new WebAssembly stack the same linear-memory region
 * as a suspended one, so a suspended coroutine's C frames would be overwritten
 * by the next coroutine to run.  Copying the live part of the stack out at
 * every suspension and back in on resume makes suspension exact: the frames a
 * thread resumes into are byte-identical to the ones it left. */
static void wasm_stack_copy_out(lua_State *L, char *sp) {
  if (L->stack_high == NULL || sp == NULL || sp >= L->stack_high) {
    L->wasm_stack_save_len = 0;
    return;
  }
  size_t len = (size_t)(L->stack_high - sp);
  if (len > L->wasm_stack_save_cap) {
    char *grown = (char *)realloc(L->wasm_stack_save, len);
    if (grown == NULL) {
      L->wasm_stack_save_len = 0;
      return;
    }
    L->wasm_stack_save = grown;
    L->wasm_stack_save_cap = len;
  }
  if (L->wasm_stack_save != NULL) {
    memcpy(L->wasm_stack_save, sp, len);
  }
  L->wasm_stack_save_len = len;
}

static void wasm_stack_copy_in(lua_State *L, char *sp) {
  size_t len = L->wasm_stack_save_len;
  if (L->wasm_stack_save == NULL || len == 0 || sp == NULL || sp >= L->stack_high) {
    return;
  }
  if ((size_t)(L->stack_high - sp) < len) {
    len = (size_t)(L->stack_high - sp);
  }
  memcpy(sp, L->wasm_stack_save, len);
}
#endif

void lua_switch(lua_State *L, lua_State *to) {
#ifdef SLC_CUSTOM_CTX
  /* The switch frame lives just below the caller's rsp; leave a margin so the
   * collector's conservative scan covers the saved registers. */
  L->sp_at_switch = approx_sp() - 320;
  slc_ctx_switch(&L->fiber, to->fiber, to->stack_high, to->stack_low);
#else
  L->sp_at_switch = approx_sp();
#ifdef __wasm__
  /* The fiber is still running on its own stack here, so its VM frame chain is
   * valid; record the line before control leaves it. */
  for (VMFrame *f = L->vmframe; f != NULL; f = f->prev) {
    if (f->chunk == NULL || f->chunk->name == NULL) continue;
    if (strstr(f->chunk->name, "scratch.lua") != NULL) continue;
    if (f->proto != NULL && f->proto->lines != NULL && f->proto->code != NULL) {
      int pc = (int)(f->pc - f->proto->code);
      if (pc >= 0 && pc < f->proto->ncode && f->proto->lines[pc] > 0) {
        L->switch_line = f->proto->lines[pc];
      }
    }
    break;
  }
  wasm_stack_copy_out(L, L->sp_at_switch);
  s2l_wasm_fiber_switch(L, to);
  wasm_stack_copy_in(L, approx_sp());
#elif defined(_WIN32)
  SwitchToFiber(to->fiber);
#else
  swapcontext(&L->ctx, &to->ctx);
#endif
#endif
}

#if defined(SLC_CUSTOM_CTX) && defined(_WIN32)
/* Commit the main stack, stepping down to smaller stacks when the full size
 * cannot be committed under memory pressure: a run that only needs a few
 * megabytes of stack should not fail because a 64 MB block was refused.
 * Reserved but uncommitted pages fault on touch, so the stack has to be
 * committed up front; the OS error is reported when even the smallest size
 * fails. */
static void *slc_reserve_main_stack(size_t *out_size) {
  size_t size = MAIN_STACK_SIZE;
  while (size >= 1024u * 1024u) {
    void *mem = VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (mem) { *out_size = size; return mem; }
    size /= 2;
  }
  return NULL;
}
#endif

int lua_run_main(VM *vm) {
  lua_State *L = vm->mainthread;
  vm->main_done = 0;
#ifdef __wasm__
  s2l_wasm_fiber_begin_main(L);
  main_trampoline(L);
#elif defined(SLC_CUSTOM_CTX)
  size_t stack_size = 0;
  void *mem = slc_reserve_main_stack(&stack_size);
  if (!mem) {
    fprintf(stderr, "slc: cannot allocate main stack (%lu bytes requested, error %lu)\n",
            (unsigned long)MAIN_STACK_SIZE, (unsigned long)GetLastError());
    return 1;
  }
  L->stack_low = (char *)mem;
  L->stack_size = stack_size;
  L->stack_high = L->stack_low + stack_size;
  L->fiber = ctx_init_stack(mem, stack_size, L);
  ctx_read_teb_stack(&vm->creator_stack_base, &vm->creator_stack_limit);
  slc_ctx_switch(&vm->creator_sp, L->fiber, L->stack_high, L->stack_low);
  VirtualFree(mem, 0, MEM_RELEASE);
  L->stack_low = NULL;
  L->stack_high = NULL;
  L->fiber = NULL;
#elif defined(_WIN32)
  vm->os_fiber = ConvertThreadToFiber(NULL);
  if (!vm->os_fiber) {
    fprintf(stderr, "slc: cannot convert thread to fiber\n");
    return 1;
  }
  L->fiber = CreateFiber(MAIN_STACK_SIZE, (LPFIBER_START_ROUTINE)main_fiber_proc, L);
  if (!L->fiber) {
    fprintf(stderr, "slc: cannot allocate main fiber stack\n");
    ConvertFiberToThread();
    return 1;
  }
  L->stack_size = MAIN_STACK_SIZE;
  SwitchToFiber(L->fiber);
  DeleteFiber(L->fiber);
  L->fiber = NULL;
  ConvertFiberToThread();
#else
  size_t sz = MAIN_STACK_SIZE;
  void *mem = mmap(NULL, sz, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (mem == MAP_FAILED) {
    fprintf(stderr, "slc: cannot allocate main stack\n");
    return 1;
  }
  L->stack_low = (char *)mem;
  L->stack_size = sz;
  if (getcontext(&L->ctx) != 0) {
    munmap(mem, sz);
    return 1;
  }
  L->ctx.uc_stack.ss_sp = mem;
  L->ctx.uc_stack.ss_size = sz;
  L->ctx.uc_link = NULL;
  makecontext(&L->ctx, (void (*)(void))main_context_proc, 1, (uintptr_t)L);
  swapcontext(&vm->creator_ctx, &L->ctx);
  munmap(mem, sz);
  L->stack_low = NULL;
#endif
  return vm->main_result;
}

void lua_set_main_entry(VM *vm, int (*entry)(void *), void *arg) {
  vm->main_entry = entry;
  vm->main_arg = arg;
}

/* Release the pooled fiber stacks when the VM shuts down. */
void lua_free_fibers(VM *vm) {
#ifdef _WIN32
  FiberSlot *slot = (FiberSlot *)vm->fiber_pool;
  while (slot) {
    FiberSlot *next = slot->next;
#ifdef SLC_CUSTOM_CTX
    if (slot->mem) VirtualFree(slot->mem, 0, MEM_RELEASE);
#else
    if (slot->handle) DeleteFiber(slot->handle);
#endif
    free(slot);
    slot = next;
  }
  vm->fiber_pool = NULL;
#else
  (void)vm;
#endif
}

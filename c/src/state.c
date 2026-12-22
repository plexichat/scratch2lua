#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <ctype.h>
#include <math.h>

/* Each fiber reserves an 8 MB stack, but almost none of it is committed.
 * Charging the full reservation against the GC threshold let a few dozen
 * coroutines push the trigger into the hundreds of megabytes, so the heap
 * accumulated large garbage piles before every collection. A small fixed
 * charge keeps fibers visible to the collector without dominating it. */
#define FIBER_GC_BYTES (64u * 1024u)
#ifdef _WIN32
#define MAIN_STACK_SIZE (64u * 1024u * 1024u)
#define CO_STACK_SIZE (8u * 1024u * 1024u)
#if defined(__x86_64__)
/* A hand-written context switch replaces SwitchToFiber: it saves only the
 * callee-saved registers and xmm6-15, and the stacks are plain VirtualAlloc
 * regions, so a resume/yield pair costs a few dozen instructions instead of
 * the kernel fiber switch. */
#define SLC_CUSTOM_CTX 1
#endif
#elif defined(__wasm__)
#define MAIN_STACK_SIZE (64u * 1024u * 1024u)
#define CO_STACK_SIZE (8u * 1024u * 1024u)
__attribute__((import_module("env"), import_name("s2l_fiber_switch")))
extern void s2l_wasm_fiber_switch(lua_State *from, lua_State *to);
__attribute__((import_module("env"), import_name("s2l_fiber_finish")))
extern void s2l_wasm_fiber_finish(lua_State *from, lua_State *to);
__attribute__((import_module("env"), import_name("s2l_fiber_begin_main")))
extern void s2l_wasm_fiber_begin_main(lua_State *L);
__attribute__((import_module("env"), import_name("s2l_fiber_drop")))
extern void s2l_wasm_fiber_drop(lua_State *L);
#else
#include <sys/mman.h>
#include <unistd.h>
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif
#ifndef MAP_NORESERVE
#define MAP_NORESERVE 0
#endif
#define MAIN_STACK_SIZE (64u * 1024u * 1024u)
#define CO_STACK_SIZE (8u * 1024u * 1024u)
#endif

#ifdef _WIN32
typedef struct FiberSlot {
  struct FiberSlot *next;
#ifdef SLC_CUSTOM_CTX
  void *mem;
#else
  void *handle;
#endif
  lua_State *L;
  VM *vm;
  char *low;
  char *high;
  size_t size;
  int clean;
} FiberSlot;
#endif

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

/* ---------------- temp stack ---------------- */

void lua_ts_reserve(lua_State *L, int extra) {
  if (L->tstop + extra <= L->tscap) return;
  int ncap = L->tscap ? L->tscap * 2 : 32;
  while (ncap < L->tstop + extra) ncap *= 2;
  TValue *nt = (TValue *)realloc(L->ts, (size_t)ncap * sizeof(TValue));
  if (!nt) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  L->ts = nt;
  L->tscap = ncap;
}

void lua_ts_push_slow(lua_State *L, TValue v) {
  lua_ts_reserve(L, 1);
  L->ts[L->tstop++] = v;
}

int lua_ts_top(lua_State *L) { return L->tstop; }

void lua_pop_to(lua_State *L, int top) {
  if (top < 0) top = 0;
  if (top < L->tstop) L->tstop = top;
}

void lua_move_results(lua_State *L, int from, int n, int to) {
  if (n <= 0) { L->tstop = to; return; }
  lua_ts_reserve(L, (to + n) - L->tstop);
  memmove(L->ts + to, L->ts + from, (size_t)n * sizeof(TValue));
  L->tstop = to + n;
}

static void xfer_set(lua_State *L, TValue *vals, int n) {
  if (n > L->xfercap) {
    int ncap = L->xfercap ? L->xfercap * 2 : 8;
    while (ncap < n) ncap *= 2;
    TValue *nv = (TValue *)realloc(L->xfer, (size_t)ncap * sizeof(TValue));
    if (!nv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    L->xfer = nv;
    L->xfercap = ncap;
  }
  if (n > 0) memcpy(L->xfer, vals, (size_t)n * sizeof(TValue));
  L->nxfer = n;
}

/* ---------------- error handling ---------------- */

static void fallback_error_value(lua_State *L, TValue err) {
  Buf b;
  buf_init(&b, L->vm);
  if (err.tt == TV_STR) buf_add(&b, vstr(err)->data, vstr(err)->len);
  else buf_addf(&b, "(error object is a %s value)", v_typename(err));
  fprintf(stderr, "slc: %s\n", buf_cstr(&b));
  buf_free(&b);
}

/* A message handler such as debug.traceback runs after the failing frames have
 * been unwound, so the chain is recorded as the error is raised and any later
 * Lua call discards it. */
void lua_capture_trace(lua_State *L) {
  int n = 0;
  for (VMFrame *f = L->vmframe; f && n < LUA_TRACE_FRAMES; f = f->prev) {
    int line = 0;
    if (f->proto && f->proto->lines) {
      int pc = (int)(f->pc - f->proto->code);
      if (pc >= 0 && pc < f->proto->ncode) line = f->proto->lines[pc];
    }
    L->trace[n].chunk = (f->chunk && f->chunk->name) ? f->chunk->name : "?";
    L->trace[n].line = line;
    L->trace[n].func = (f->proto && f->proto->name && f->proto->name->len)
                           ? f->proto->name->data : NULL;
    L->trace[n].defined = f->proto ? f->proto->line : 0;
    n++;
  }
  L->trace_n = n;
}

l_noret lua_throw(lua_State *L, TValue err) {
  L->errval = err;
  lua_capture_trace(L);
  if (!L->errjmp) {
    fallback_error_value(L, err);
    exit(1);
  }
  slc_longjmp(L->errjmp->buf, 1);
}

l_noret lua_error_msg(lua_State *L, const char *msg) {
  const char *chunk = lua_current_chunkname(L);
  int line = lua_get_callline(L);
  TString *s;
  /* A C function is the innermost frame when the error is raised from it, and
   * Lua adds no position for those: `assert(false)` reports "assertion failed!"
   * rather than the line that called assert. */
  int from_c = (L->cstate & 3) == 3;
  if (!from_c && chunk && line > 0) {
    Buf b;
    buf_init(&b, L->vm);
    buf_addf(&b, "%s:%d: %s", chunk, line, msg);
    s = buf_str(&b);
    buf_free(&b);
  } else {
    s = ts_newz(L->vm, msg);
  }
  lua_throw(L, tv_str(s));
}

l_noret lua_runerror(lua_State *L, const char *fmt, ...) {
  char tmp[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(tmp, sizeof(tmp), fmt, ap);
  va_end(ap);
  lua_error_msg(L, tmp);
}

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
    fallback_error_value(L, L->errval);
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
  xfer_set(L, L->ts + base, n);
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
    xfer_set(L, &L->errval, 1);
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

int lua_run_main(VM *vm) {
  lua_State *L = vm->mainthread;
  vm->main_done = 0;
#ifdef __wasm__
  s2l_wasm_fiber_begin_main(L);
  main_trampoline(L);
#elif defined(SLC_CUSTOM_CTX)
  void *mem = VirtualAlloc(NULL, MAIN_STACK_SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
  if (!mem) {
    fprintf(stderr, "slc: cannot allocate main stack\n");
    return 1;
  }
  L->stack_low = (char *)mem;
  L->stack_size = MAIN_STACK_SIZE;
  L->stack_high = L->stack_low + MAIN_STACK_SIZE;
  L->fiber = ctx_init_stack(mem, MAIN_STACK_SIZE, L);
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

/* ---------------- threads ---------------- */

lua_State *lua_newthread(VM *vm) {
  lua_State *L = (lua_State *)gc_alloc(vm, sizeof(lua_State), GC_THREAD);
  L->vm = vm;
  L->caller = NULL;
  L->status = CO_SUSPENDED;
  L->ismain = 0;
  L->failed = 0;
  L->started = 0;
  L->fiber = NULL;
  L->stack_low = NULL;
#ifdef __wasm__
  L->stack_high = NULL;
#endif
  L->stack_size = 0;
  L->sp_at_switch = NULL;
#ifdef __wasm__
  L->switch_line = -1;
#endif
  L->xfer = NULL;
  L->nxfer = L->xfercap = 0;
  L->startfn = tv_nil();
  L->slot = NULL;
  L->ts = NULL;
  L->tstop = L->tscap = 0;
  L->errjmp = NULL;
  L->errval = tv_nil();
  L->errcode = 0;
  L->nCcalls = 0;
  L->cfuncname = NULL;
  L->cfunc = NULL;
  L->eval = NULL;
  L->next = vm->threads;
  vm->threads = L;
  return L;
}

void lua_free_thread(VM *vm, lua_State *L) {
  (void)vm;
  free(L->xfer);
  free(L->ts);
  free(L->stack);
#ifdef __wasm__
  free(L->wasm_stack_save);
  L->wasm_stack_save = NULL;
  L->wasm_stack_save_len = 0;
  L->wasm_stack_save_cap = 0;
#endif
  if (!L->ismain) {
#ifdef __wasm__
    if (L->fiber) {
      s2l_wasm_fiber_drop(L);
      L->fiber = NULL;
    }
#elif defined(_WIN32)
    FiberSlot *slot = (FiberSlot *)L->slot;
    if (slot) {
      slot->L = NULL;
      if (slot->clean) {
        slot->next = (FiberSlot *)vm->fiber_pool;
        vm->fiber_pool = slot;
      } else {
        /* The coroutine was abandoned while suspended, so its fiber is not
         * on the pool and would otherwise leak its stack for the life of the
         * process. It is not the running fiber, so deleting it is safe. */
#ifdef SLC_CUSTOM_CTX
        if (slot->mem) VirtualFree(slot->mem, 0, MEM_RELEASE);
#else
        if (slot->handle) DeleteFiber(slot->handle);
#endif
        free(slot);
      }
      vm->fiber_bytes -= FIBER_GC_BYTES;
      L->slot = NULL;
    }
#else
    if (L->fiber && L->stack_low) {
      munmap(L->stack_low, L->stack_size);
      vm->fiber_bytes -= FIBER_GC_BYTES;
    }
#endif
  }
  free(L);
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

const char *lua_current_chunkname(lua_State *L);

/* ---------------- protected calls ---------------- */

/* Both bodies live outside the setjmp wrappers: see the note on the unwind
 * records below. GCC 16.1 otherwise spills xmm6/xmm7 into the setjmp frame
 * with UWOP_SAVE_XMM128 recorded relative to rsp, which RtlVirtualUnwind2
 * resolves from the establisher frame and faults on a fiber stack. */
static __attribute__((noinline)) TValue *protected_push_args(lua_State *L, TValue fn, TValue *args,
                                                             int nargs, int base) {
  /* A Lua closure takes its arguments from the pointer directly, so the copy
   * onto the temp stack is only needed for a C callee (which reads them from
   * L->ts). */
  if (fn.tt == TV_LCLOSURE) {
    return args;
  }
  long off = -1;
  if (L->ts && args >= L->ts && args < L->ts + L->tstop) off = (long)(args - L->ts);
  L->tstop = base;
  lua_ts_reserve(L, nargs);
  if (off >= 0) args = L->ts + off;
  for (int i = 0; i < nargs; i++) lua_ts_push(L, args[i]);
  return args;
}

static __attribute__((noinline)) void protected_invoke(lua_State *L, TValue fn, TValue *args,
                                                       int nargs, int base) {
  if (fn.tt == TV_LCLOSURE) {
    lua_exec_closure(L, vcl(fn), args, nargs, base);
  } else {
    lua_call_at(L, fn, base, nargs);
  }
}

int lua_protected_call(lua_State *L, TValue fn, TValue *args, int nargs, int base) {
  if (base < 0) base = L->tstop;
  args = protected_push_args(L, fn, args, nargs, base);
  Eval *volatile oldeval = L->eval;
  int volatile oldccalls = L->nCcalls;
  int volatile vbase = base;
  lua_State *volatile Lv = L;
  /* A longjmp out of the VM skips its epilogue, so the frame chain and the
   * register stack top have to be restored here or the next call walks a dead
   * frame. */
  VMFrame *volatile oldframe = L->vmframe;
  int volatile oldstacktop = L->stacktop;
  int volatile oldcstate = L->cstate;
  CClosure *volatile oldcfunc = L->cfunc;
  const char *volatile oldcfuncname = L->cfuncname;
  ErrJmp ej;
  ErrJmp *volatile prev = L->errjmp;
  ej.prev = prev;
  L->errjmp = &ej;
  if (slc_setjmp(ej.buf) == 0) {
    protected_invoke(L, fn, args, nargs, base);
    Lv->errjmp = prev;
    return 0;
  }
  Lv->errjmp = prev;
  Lv->eval = oldeval;
  Lv->nCcalls = oldccalls;
  Lv->cstate = oldcstate;
  /* call_cfunction's epilogue is skipped by the longjmp, so its bookkeeping
   * has to be undone here: a stale L->cfunc points at a CClosure the collector
   * may already have freed, and luaL_argerror reads L->cfuncname. */
  Lv->cfunc = oldcfunc;
  Lv->cfuncname = oldcfuncname;
  vm_abandon_frames(Lv, oldframe);
  Lv->vmframe = oldframe;
  Lv->stacktop = oldstacktop;
  Lv->tstop = vbase;
  return -1;
}

/* ---------------- globals / registration ---------------- */

void lua_set_global(lua_State *L, const char *name, TValue v) {
  table_setstr(L->vm, L->vm->globals, name, v);
}

TValue lua_get_global(lua_State *L, const char *name) {
  return table_getstr(L->vm, L->vm->globals, name);
}

CClosure *lua_new_cclosure(VM *vm, CFunc fn, const char *name, int nup) {
  size_t sz = sizeof(CClosure) + (size_t)(nup > 0 ? nup - 1 : 0) * sizeof(TValue);
  CClosure *c = (CClosure *)gc_alloc(vm, sz, GC_CCLOSURE);
  c->fn = fn;
  c->name = name ? ts_newz(vm, name) : NULL;
  c->nup = nup;
  for (int i = 0; i < nup; i++) c->up[i] = tv_nil();
  return c;
}

void lua_new_cfunction(lua_State *L, Table *t, const char *name, CFunc fn) {
  CClosure *c = lua_new_cclosure(L->vm, fn, name, 0);
  table_setstr(L->vm, t, name, tv_cclosure(c));
}

void lua_register_global(VM *vm, const char *name, CFunc fn) {
  CClosure *c = lua_new_cclosure(vm, fn, name, 0);
  table_setstr(vm, vm->globals, name, tv_cclosure(c));
}

void lua_register_field(VM *vm, Table *t, const char *name, CFunc fn) {
  CClosure *c = lua_new_cclosure(vm, fn, name, 0);
  table_setstr(vm, t, name, tv_cclosure(c));
}

/* ---------------- argument helpers ---------------- */

l_noret lua_argerror(lua_State *L, int i, const char *msg) {
  Buf b;
  buf_init(&b, L->vm);
  /* A method call passes its receiver first, and Lua reports the user-visible
   * argument number without it. The call site is only inspected here, on the
   * error path, instead of scanning the caller's bytecode on every call. */
  VMFrame *f = L->vmframe;
  int is_method = f ? f->call_method : 0;
  if (is_method < 0) is_method = vm_call_is_method(f, f->call_reg);
  int shown = (is_method && i > 1) ? i - 1 : i;
  buf_addf(&b, "bad argument #%d to '%s' (%s)", shown, L->cfuncname ? L->cfuncname : "?", msg);
  lua_error_msg(L, buf_cstr(&b));
}

static const char *argtypename(TValue *args, int nargs, int i) {
  if (i > nargs || i < 1) return "no value";
  return v_typename(args[i - 1]);
}

const char *lua_checklstring(lua_State *L, TValue *args, int nargs, int i, size_t *len) {
  if (i > nargs)
    lua_argerror(L, i, "string expected, got no value");
  TValue v = args[i - 1];
  if (v.tt == TV_STR) {
    if (len) *len = vstr(v)->len;
    return vstr(v)->data;
  }
  if (v.tt == TV_INT || v.tt == TV_NUM) {
    TString *s = v_num2str(L->vm, v);
    args[i - 1] = tv_str(s);
    lua_ts_push(L, tv_str(s));
    if (len) *len = s->len;
    return s->data;
  }
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "string expected, got %s", argtypename(args, nargs, i));
  lua_argerror(L, i, buf_cstr(&b));
}

const char *lua_optlstring(lua_State *L, TValue *args, int nargs, int i, const char *def, size_t *len) {
  if (i > nargs || ttisnil(args[i - 1])) {
    if (len) *len = def ? strlen(def) : 0;
    return def;
  }
  return lua_checklstring(L, args, nargs, i, len);
}

int64_t lua_checkinteger(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs)
    lua_argerror(L, i, "number expected, got no value");
  TValue v = args[i - 1];
  if (v.tt == TV_INT) return v.u.i;
  int64_t r;
  if (v.tt == TV_NUM) {
    double d = v.u.n;
    if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
      int64_t di = (int64_t)d;
      if ((double)di == d) return di;
    }
    lua_argerror(L, i, "number has no integer representation");
  }
  if (v_tointeger(v, &r)) return r;
  if (v_tonumber(v, &(TValue){0})) {
    lua_argerror(L, i, "number has no integer representation");
  }
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "number expected, got %s", argtypename(args, nargs, i));
  lua_argerror(L, i, buf_cstr(&b));
}

double lua_checknumber(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs)
    lua_argerror(L, i, "number expected, got no value");
  TValue v = args[i - 1];
  if (v.tt == TV_NUM) return v.u.n;
  if (v.tt == TV_INT) return (double)v.u.i;
  TValue n;
  if (v_tonumber(v, &n)) {
    if (n.tt == TV_INT) return (double)n.u.i;
    return n.u.n;
  }
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "number expected, got %s", argtypename(args, nargs, i));
  lua_argerror(L, i, buf_cstr(&b));
}

Table *lua_checktable(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs || args[i - 1].tt != TV_TABLE) {
    Buf b;
    buf_init(&b, L->vm);
    buf_addf(&b, "table expected, got %s", argtypename(args, nargs, i));
    lua_argerror(L, i, buf_cstr(&b));
  }
  return vtable(args[i - 1]);
}

lua_State *lua_checkthread(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs || args[i - 1].tt != TV_THREAD) {
    Buf b;
    buf_init(&b, L->vm);
    buf_addf(&b, "thread expected, got %s", argtypename(args, nargs, i));
    lua_argerror(L, i, buf_cstr(&b));
  }
  return vthread(args[i - 1]);
}

int lua_checktype(lua_State *L, TValue *args, int nargs, int i, int type) {
  if (i <= nargs && args[i - 1].tt == type) return 1;
  if (type == TV_LCLOSURE && i <= nargs && args[i - 1].tt == TV_CCLOSURE) return 1;
  Buf b;
  buf_init(&b, L->vm);
  const char *want = "value";
  switch (type) {
    case TV_NIL: want = "nil"; break;
    case TV_BOOL: want = "boolean"; break;
    case TV_INT: case TV_NUM: want = "number"; break;
    case TV_STR: want = "string"; break;
    case TV_TABLE: want = "table"; break;
    case TV_LCLOSURE: case TV_CCLOSURE: want = "function"; break;
    case TV_THREAD: want = "thread"; break;
    case TV_USERDATA: want = "userdata"; break;
  }
  buf_addf(&b, "%s expected, got %s", want, argtypename(args, nargs, i));
  lua_argerror(L, i, buf_cstr(&b));
}

int64_t lua_optinteger(lua_State *L, TValue *args, int nargs, int i, int64_t def) {
  if (i > nargs || ttisnil(args[i - 1])) return def;
  return lua_checkinteger(L, args, nargs, i);
}

/* ---------------- loading ---------------- */

int luaL_loadbufferx(lua_State *L, const char *buf, size_t len, const char *name, TValue *out, char *err, size_t errlen) {
  VM *vm = L->vm;
  Chunk *c = lua_parse(vm, buf, len, name, err, errlen);
  if (!c) return -1;
  vm->compiling = c;
  Closure *cl = (Closure *)gc_alloc(vm, sizeof(Closure), GC_LCLOSURE);
  cl->proto = c->root;
  cl->nupvals = c->root->nupvals;
  cl->upvals = NULL;
  if (cl->nupvals) {
    cl->upvals = (Upval **)calloc((size_t)cl->nupvals, sizeof(Upval *));
    if (!cl->upvals) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  }
  cl->env = tv_table(vm->globals);
  vm->compiling = NULL;
  *out = tv_lclosure(cl);
  return 0;
}

int luaL_loadfilex(lua_State *L, const char *filename, TValue *out, char *err, size_t errlen) {
  size_t len = 0;
  char *data = slc_readfile(filename, &len);
  if (!data) {
    snprintf(err, errlen, "cannot open %s", filename);
    return -1;
  }
  char name[1024];
  snprintf(name, sizeof(name), "%s", filename);
  int r = luaL_loadbufferx(L, data, len, name, out, err, errlen);
  free(data);
  return r;
}

/* ---------------- utils ---------------- */

char *slc_readfile(const char *path, size_t *len) {
  FILE *f = fopen(path, "rb");
  if (!f) return NULL;
  if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
  long sz = ftell(f);
  if (sz < 0) { fclose(f); return NULL; }
  rewind(f);
  char *buf = (char *)malloc((size_t)sz + 1);
  if (!buf) { fclose(f); return NULL; }
  size_t got = fread(buf, 1, (size_t)sz, f);
  fclose(f);
  buf[got] = '\0';
  if (len) *len = got;
  return buf;
}

int slc_writefile(const char *path, const char *data, size_t len) {
  FILE *f = fopen(path, "wb");
  if (!f) return -1;
  size_t w = fwrite(data, 1, len, f);
  fclose(f);
  return w == len ? 0 : -1;
}

int slc_setenv(const char *name, const char *value) {
#ifdef _WIN32
  return _putenv_s(name, value) == 0 ? 0 : -1;
#else
  return setenv(name, value, 1) == 0 ? 0 : -1;
#endif
}

char *slc_getenv(const char *name) {
  return getenv(name);
}

void slc_utf8_encode(Buf *b, uint32_t cp) {
  if (cp < 0x80) {
    buf_addc(b, (char)cp);
  } else if (cp < 0x800) {
    buf_addc(b, (char)(0xC0 | (cp >> 6)));
    buf_addc(b, (char)(0x80 | (cp & 0x3F)));
  } else if (cp < 0x10000) {
    buf_addc(b, (char)(0xE0 | (cp >> 12)));
    buf_addc(b, (char)(0x80 | ((cp >> 6) & 0x3F)));
    buf_addc(b, (char)(0x80 | (cp & 0x3F)));
  } else {
    buf_addc(b, (char)(0xF0 | (cp >> 18)));
    buf_addc(b, (char)(0x80 | ((cp >> 12) & 0x3F)));
    buf_addc(b, (char)(0x80 | ((cp >> 6) & 0x3F)));
    buf_addc(b, (char)(0x80 | (cp & 0x3F)));
  }
}

int slc_utf8_decode(const char *s, size_t len, size_t *pos, uint32_t *cp) {
  size_t i = *pos;
  if (i >= len) return 0;
  unsigned char c = (unsigned char)s[i];
  if (c < 0x80) { *cp = c; *pos = i + 1; return 1; }
  int n;
  uint32_t v;
  if ((c & 0xE0) == 0xC0) { n = 1; v = c & 0x1F; }
  else if ((c & 0xF0) == 0xE0) { n = 2; v = c & 0x0F; }
  else if ((c & 0xF8) == 0xF0) { n = 3; v = c & 0x07; }
  else return 0;
  if (i + (size_t)n >= len) return 0;
  for (int k = 1; k <= n; k++) {
    unsigned char cc = (unsigned char)s[i + (size_t)k];
    if ((cc & 0xC0) != 0x80) return 0;
    v = (v << 6) | (cc & 0x3F);
  }
  *cp = v;
  *pos = i + (size_t)n + 1;
  return 1;
}

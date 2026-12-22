#ifndef SLC_STATE_INTERNAL_H
#define SLC_STATE_INTERNAL_H

#include "lua.h"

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

void state_fallback_error_value(lua_State *L, TValue err);
void state_xfer_set(lua_State *L, TValue *vals, int n);

#endif

/*
 * setjmp/longjmp runtime hooks for the WebAssembly exception-handling
 * lowering (-mllvm -wasm-enable-sjlj).
 *
 * Adapted from wasi-libc's libc-top-half/musl/src/setjmp/wasm32/rt.c
 * (MIT licensed), which implements the ABI documented in
 * WebAssembly/tool-conventions SetjmpLongjmp.md.  Older Zig wasm32-wasi libc
 * ships the setjmp.h declarations but not this runtime, so the wasm build
 * links it here; newer Zig ships the same runtime in libc, and the weak
 * definitions below let libc's strong ones win when both are present.
 */

#include <stddef.h>
#include <stdint.h>

void __wasm_setjmp(void *env, uint32_t label, void *func_invocation_id);
uint32_t __wasm_setjmp_test(void *env, void *func_invocation_id);
void __wasm_longjmp(void *env, int val);

struct jmp_buf_impl {
  void *func_invocation_id;
  uint32_t label;
  struct arg {
    void *env;
    int val;
  } arg;
};

__attribute__((weak)) void __wasm_setjmp(void *env, uint32_t label, void *func_invocation_id) {
  struct jmp_buf_impl *jb = env;
  if (label == 0) __builtin_trap();
  if (func_invocation_id == NULL) __builtin_trap();
  jb->func_invocation_id = func_invocation_id;
  jb->label = label;
}

__attribute__((weak)) uint32_t __wasm_setjmp_test(void *env, void *func_invocation_id) {
  struct jmp_buf_impl *jb = env;
  if (jb->label == 0) __builtin_trap();
  if (func_invocation_id == NULL) __builtin_trap();
  if (jb->func_invocation_id == func_invocation_id) return jb->label;
  return 0;
}

__attribute__((weak)) void __wasm_longjmp(void *env, int val) {
  struct jmp_buf_impl *jb = env;
  struct arg *arg = &jb->arg;
  if (val == 0) val = 1;
  arg->env = env;
  arg->val = val;
  __builtin_wasm_throw(1, arg);
}

#include "gc_internal.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>

/* ---------- marking ---------- */

static void mark_push(VM *vm, GCObject *o) {
  if (vm->marktop >= vm->markcap) {
    size_t nc = vm->markcap * 2;
    GCObject **ns = (GCObject **)realloc(vm->markstack, nc * sizeof(GCObject *));
    if (!ns) gc_oom();
    vm->markstack = ns;
    vm->markcap = nc;
  }
  vm->markstack[vm->marktop++] = o;
}

void gc_mark_obj(VM *vm, GCObject *o) {
  if (!o || o == (GCObject *)1 || o->marked) return;
  if (o->gctype < GC_STRING || o->gctype > GC_UPVAL) return;
  o->marked = 1;
  /* Strings are leaves: marking them is enough, no need to queue them. */
  if (o->gctype == GC_STRING) return;
  mark_push(vm, o);
  if (o->gctype == GC_THREAD) {
    if (vm->nscan >= vm->capscan) {
      size_t nc = vm->capscan ? vm->capscan * 2 : 8;
      lua_State **ns = (lua_State **)realloc(vm->scanstates, nc * sizeof(lua_State *));
      if (!ns) gc_oom();
      vm->scanstates = ns;
      vm->capscan = nc;
    }
    vm->scanstates[vm->nscan++] = (lua_State *)o;
  }
}

static void mark_table(VM *vm, Table *t) {
  gc_mark_value(vm, t->meta);
  uint16_t flags = t->gc.pad;
  if (flags & TABLE_GC_ARRAY) {
    int any = 0;
    TValue *arr = t->array;
    for (int i = 0; i < t->asize; i++) {
      TValue v = arr[i];
      if (v.tt >= TV_STR) { gc_mark_value(vm, v); any = 1; }
    }
    if (!any) t->gc.pad &= (uint16_t)~TABLE_GC_ARRAY;
  }
  if (flags & TABLE_GC_HASH) {
    int any = 0;
    TableNode *nd = t->node;
    for (int i = 0; i < t->nnode; i++) {
      TValue k = nd[i].key;
      if (k.tt >= TV_STR) { gc_mark_value(vm, k); any = 1; }
      TValue v = nd[i].value;
      if (v.tt >= TV_STR) { gc_mark_value(vm, v); any = 1; }
    }
    if (!any) t->gc.pad &= (uint16_t)~TABLE_GC_HASH;
  }
}

#ifdef __wasm__
/* A suspended thread's WebAssembly stack is not ours to read: the host runtime
 * hands the same linear-memory region to the next coroutine, and the copy taken
 * when the thread switched away (c/src/state.c) is the only accurate view of
 * its C frames.  Translate a pointer into that copy, or NULL when it is outside
 * it. */
static char *wasm_saved_stack_ptr(lua_State *L, const void *p) {
  if (p == NULL || L->wasm_stack_save == NULL || L->sp_at_switch == NULL) {
    return NULL;
  }
  if ((const char *)p < L->sp_at_switch) {
    return NULL;
  }
  size_t off = (size_t)((const char *)p - L->sp_at_switch);
  if (off >= L->wasm_stack_save_len) {
    return NULL;
  }
  return L->wasm_stack_save + off;
}

/* vm_frame_gc_mark over the saved copy: the frame structs are read from the
 * copy, their register and upvalue pointers are untouched by the switch. */
static void mark_saved_frames(VM *vm, lua_State *L) {
  TValue *lo = L->stack;
  TValue *hi = L->stack + L->stacksize;
  VMFrame *f = L->vmframe;
  while (f != NULL) {
    VMFrame *view = (VMFrame *)wasm_saved_stack_ptr(L, f);
    if (view == NULL || wasm_saved_stack_ptr(L, (char *)view + sizeof(VMFrame) - 1) == NULL) {
      return;
    }
    if (view->reg >= lo && view->reg + view->nreg <= hi) {
      for (int i = 0; i < view->nreg; i++) gc_mark_value(vm, view->reg[i]);
    }
    for (Upval *uv = view->openup; uv != NULL; uv = uv->nextopen) {
      gc_mark_obj(vm, (GCObject *)uv);
      if (uv->v == &uv->value) gc_mark_value(vm, uv->value);
      else if (uv->v >= lo && uv->v < hi) gc_mark_value(vm, *uv->v);
    }
    f = view->prev;
  }
}
#endif

static void mark_thread(VM *vm, lua_State *L) {
  for (int i = 0; i < L->nxfer; i++) gc_mark_value(vm, L->xfer[i]);
  for (int i = 0; i < L->tstop; i++) gc_mark_value(vm, L->ts[i]);
  for (int i = 0; i < L->stacktop; i++) gc_mark_value(vm, L->stack[i]);
#ifdef __wasm__
  if (L->vmframe) {
    if (L == vm->current) vm_frame_gc_mark(vm, L, L->vmframe);
    else mark_saved_frames(vm, L);
  }
#else
  if (L->vmframe) vm_frame_gc_mark(vm, L, L->vmframe);
#endif
  gc_mark_value(vm, L->errval);
  gc_mark_value(vm, L->startfn);
  if (L->caller) gc_mark_obj(vm, (GCObject *)L->caller);
}

static void process_marks(VM *vm) {
  while (vm->marktop) {
    GCObject *o = vm->markstack[--vm->marktop];
    switch (o->gctype) {
      case GC_TABLE:
        mark_table(vm, (Table *)o);
        break;
      case GC_CELL:
        gc_mark_value(vm, ((Cell *)o)->v);
        break;
      case GC_UPVAL: {
        Upval *uv = (Upval *)o;
        /* An upvalue is protected while it is being allocated, so the
         * collector can see it before vm_find_upval points it at a slot. */
        if (uv->v) gc_mark_value(vm, *uv->v);
        break;
      }
      case GC_LCLOSURE: {
        Closure *c = (Closure *)o;
        /* A closure is protected while it is being built, so the collector can
         * see it before its proto is attached. */
        if (c->proto) gc_mark_obj(vm, (GCObject *)c->proto->chunk);
        for (int i = 0; i < c->nupvals; i++)
          gc_mark_obj(vm, (GCObject *)c->upvals[i]);
        gc_mark_value(vm, c->env);
        break;
      }
      case GC_CCLOSURE: {
        CClosure *c = (CClosure *)o;
        if (c->name && !c->name->gc.marked) c->name->gc.marked = 1;
        for (int i = 0; i < c->nup; i++) gc_mark_value(vm, c->up[i]);
        break;
      }
      case GC_THREAD:
        mark_thread(vm, (lua_State *)o);
        break;
      case GC_FRAME:
        frame_gc_mark(vm, (Frame *)o);
        break;
      case GC_CHUNK: {
        Chunk *c = (Chunk *)o;
        /* strings are all roots while the chunk lives */
        for (int i = 0; i < c->nstrs; i++) {
          GCObject *s = (GCObject *)c->strs[i];
          if (!s->marked) s->marked = 1;
        }
        break;
      }
      case GC_USERDATA: {
        Userdata *u = (Userdata *)o;
        gc_mark_value(vm, u->meta);
        break;
      }
      default:
        break;
    }
  }
}

static char *current_sp(void) {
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

#ifdef _WIN32
static int page_readable(void *p) {
  MEMORY_BASIC_INFORMATION mbi;
  if (VirtualQuery(p, &mbi, sizeof(mbi)) != sizeof(mbi)) return 0;
  if (!(mbi.State & MEM_COMMIT)) return 0;
  if (mbi.Protect & PAGE_GUARD) return 0;
  if (mbi.Protect & PAGE_NOACCESS) return 0;
  return (mbi.Protect & (PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY |
                         PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE |
                         PAGE_EXECUTE_WRITECOPY)) != 0;
}
#else
static int page_readable(void *p) { (void)p; return 1; }
#endif

static void scan_stack(VM *vm, lua_State *L, char *low, char *high) {
  (void)L;
  if (!low || !high || low >= high) return;
#if UINTPTR_MAX > 0xffffffffu
  uintptr_t step = sizeof(void *);
#else
  uintptr_t step = sizeof(void *);
#endif
  uintptr_t lo = ((uintptr_t)low + step - 1) & ~(step - 1);
  uintptr_t hi = (uintptr_t)high & ~(step - 1);
  for (uintptr_t p = lo; p + sizeof(void *) <= hi; p += step) {
#ifdef _WIN32
    if ((p & 0xFFFu) == 0 || p == lo) {
      if (!page_readable((void *)p)) {
        p = (p | 0xFFFu) + 1u - step;
        continue;
      }
    }
#endif
    void *cand = *(void **)p;
    uintptr_t a = (uintptr_t)cand;
    if (a < g_addr_lo || a > g_addr_hi || (a & (sizeof(void *) - 1))) continue;
    if (objset_has(vm, cand)) gc_mark_obj(vm, (GCObject *)cand);
  }
}

static void mark_all_stacks(VM *vm) {
  size_t i = 0;
  while (i < vm->nscan) {
    lua_State *L = vm->scanstates[i++];
    if (!L->stack_low) continue;
#if defined(_WIN32) || defined(__wasm__)
    char *high = L->stack_high;
    size_t ssz = L->stack_size;
#else
    char *high = L->stack_low + L->stack_size;
    size_t ssz = L->stack_size;
#endif
    char *low;
    if (L == vm->current) {
      low = current_sp();
    } else {
      low = L->sp_at_switch;
      if (!low) continue;
#ifdef __wasm__
      /* The live region belongs to whichever coroutine ran last; the copy is
       * this thread's own stack. */
      if (L->wasm_stack_save != NULL && L->wasm_stack_save_len > 0) {
        scan_stack(vm, L, L->wasm_stack_save, L->wasm_stack_save + L->wasm_stack_save_len);
        process_marks(vm);
        continue;
      }
#endif
    }
    if (low < L->stack_low) low = L->stack_low;
    if (low >= high) continue;
    (void)ssz;
    scan_stack(vm, L, low, high);
    process_marks(vm);
  }
}

/* ---------- collection ---------- */

static void unlink_thread(VM *vm, lua_State *L) {
  lua_State **pp = &vm->threads;
  while (*pp) {
    if (*pp == L) {
      *pp = L->next;
      return;
    }
    pp = &(*pp)->next;
  }
}

void gc_full(VM *vm) {
  if (vm->gc_running) return;
  vm->gc_running = 1;
  vm->nscan = 0;
  int dbg = getenv("SLC_GCDEBUG") != NULL;
  double dbg_t0 = dbg ? lua_clock_seconds() : 0.0;

  /* Capture the callee-saved registers. Live GC pointers can sit in
   * callee-saved registers of the C frames above this call (the compiler
   * keeps values that span calls there, spilling nothing to the stack), and
   * the conservative stack scan below never sees registers. setjmp stores
   * that register set in a local buffer, and since this frame lies inside
   * the [current_sp, stack_high] scan range, the scan picks it up like any
   * other root memory. */
  jmp_buf regbuf;
  setjmp(regbuf);

  gc_mark_obj(vm, (GCObject *)vm->globals);
  gc_mark_obj(vm, (GCObject *)vm->registry);
  gc_mark_obj(vm, (GCObject *)vm->stringmeta);
  gc_mark_obj(vm, (GCObject *)vm->packagelib);
  gc_mark_obj(vm, (GCObject *)vm->mm_index);
  gc_mark_obj(vm, (GCObject *)vm->mm_newindex);
  if (vm->empty_str) gc_mark_obj(vm, (GCObject *)vm->empty_str);
  for (int i = 0; i < 256; i++)
    if (vm->char_str[i]) gc_mark_obj(vm, (GCObject *)vm->char_str[i]);
  for (int i = 0; i < 11; i++)
    if (vm->type_names[i]) gc_mark_obj(vm, (GCObject *)vm->type_names[i]);
  for (int i = 0; i < 4; i++)
    if (vm->status_names[i]) gc_mark_obj(vm, (GCObject *)vm->status_names[i]);
  gc_mark_obj(vm, (GCObject *)vm->mainthread);
  if (vm->current) gc_mark_obj(vm, (GCObject *)vm->current);
  if (vm->compiling) gc_mark_obj(vm, (GCObject *)vm->compiling);
  for (int i = 0; i < vm->nprotect; i++)
    if (!vm->protostack[i]->marked) vm->protostack[i]->marked = 1;
  for (unsigned i = 0; i < GC_RECENT_MAX; i++)
    if (g_recent[i]) gc_mark_obj(vm, g_recent[i]);

  process_marks(vm);
  double dbg_t1 = dbg ? lua_clock_seconds() : 0.0;
  mark_all_stacks(vm);
  double dbg_t2 = dbg ? lua_clock_seconds() : 0.0;

  size_t freed_bytes = 0;
  size_t live_before = 0, dead_before = 0, bytes_before = vm->bytes;
  for (GCObject *q = vm->all; q; q = q->gcnext) {
    if (q->marked) live_before++;
    else dead_before++;
  }
  /* Removing a handful of dead objects from the address set is far cheaper
   * than rebuilding it from every survivor; when most of the heap died, a
   * reset and re-insert avoids the backward-shift scans instead. */
  int rebuild_objset = dead_before * 8 >= live_before;
  if (rebuild_objset) objset_reset(vm);
  GCObject **pp = &vm->all;
  while (*pp) {
    GCObject *o = *pp;
    if (o->marked) {
      o->marked = 0;
      if (rebuild_objset) objset_insert(vm, o);
      pp = &o->gcnext;
      continue;
    }
    *pp = o->gcnext;
    freed_bytes += o->size;
    if (!rebuild_objset) objset_remove(vm, o);
    if (o->gctype == GC_STRING) intern_remove(vm, (TString *)o);
    else if (o->gctype == GC_THREAD) unlink_thread(vm, (lua_State *)o);
    free_object(vm, o);
  }
  vm->bytes = vm->bytes > freed_bytes ? vm->bytes - freed_bytes : 0;
  vm->threshold = (vm->bytes + vm->fiber_bytes) * 2 + 4 * 1024 * 1024;
  if (dbg)
    fprintf(stderr,
            "[gc] before=%zuB live=%zu dead=%zu freed=%zuB after=%zuB nscan=%zu ms=%.2f "
            "mark=%.2f stack=%.2f sweep=%.2f\n",
            bytes_before, live_before, dead_before, freed_bytes, vm->bytes, vm->nscan,
            (lua_clock_seconds() - dbg_t0) * 1000.0, (dbg_t1 - dbg_t0) * 1000.0,
            (dbg_t2 - dbg_t1) * 1000.0, (lua_clock_seconds() - dbg_t2) * 1000.0);
  vm->nscan = 0;
  vm->gc_running = 0;
}

void gc_free_obj(VM *vm, GCObject *o) {
  objset_remove(vm, o);
  GCObject **pp = &vm->all;
  while (*pp) {
    if (*pp == o) {
      *pp = o->gcnext;
      break;
    }
    pp = &(*pp)->gcnext;
  }
  if (o->gctype == GC_STRING) intern_remove(vm, (TString *)o);
  else if (o->gctype == GC_THREAD) unlink_thread(vm, (lua_State *)o);
  free_object(vm, o);
}

VM *vm_new(int argc, char **argv) {
  VM *vm = (VM *)calloc(1, sizeof(VM));
  if (!vm) gc_oom();
  vm->argc = argc;
  vm->argv = argv;
  gc_init(vm);
  vm->globals = table_new(vm);
  vm->registry = table_new(vm);
  vm->mm_index = ts_newz(vm, "__index");
  vm->mm_newindex = ts_newz(vm, "__newindex");
  vm->mainthread = lua_newthread(vm);
  vm->mainthread->ismain = 1;
  vm->mainthread->status = CO_RUNNING;
  vm->current = vm->mainthread;
  return vm;
}

void vm_free(VM *vm) {
  if (!vm) return;
  gc_shutdown(vm);
  lua_free_fibers(vm);
  free(vm->exepath);
  free(vm->extra_path);
  free(vm);
}

void vm_collect(VM *vm) {
  gc_full(vm);
}

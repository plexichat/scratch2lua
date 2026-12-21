#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <math.h>

static void oom(void) {
  fprintf(stderr, "slc: not enough memory\n");
  exit(1);
}

static size_t ptr_hash(void *p) {
  uint64_t x = (uint64_t)(uintptr_t)p;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdULL;
  x ^= x >> 33;
  return (size_t)x;
}

static void objset_grow(VM *vm, size_t newsize) {
  void **old = vm->objset;
  size_t oldsize = vm->objset_size;
  void **nw = (void **)calloc(newsize, sizeof(void *));
  if (!nw) oom();
  vm->objset = nw;
  vm->objset_size = newsize;
  vm->objset_used = 0;
  vm->objset_dead = 0;
  for (size_t i = 0; i < oldsize; i++) {
    void *k = old[i];
    if (k && k != (void *)1) {
      size_t h = ptr_hash(k) & (newsize - 1);
      while (nw[h]) h = (h + 1) & (newsize - 1);
      nw[h] = k;
      vm->objset_used++;
    }
  }
  free(old);
}

static void objset_insert(VM *vm, void *p) {
  if ((vm->objset_used + 1) * 4 >= vm->objset_size * 3)
    objset_grow(vm, vm->objset_size * 2);
  size_t h = ptr_hash(p) & (vm->objset_size - 1);
  while (vm->objset[h] && vm->objset[h] != (void *)1)
    h = (h + 1) & (vm->objset_size - 1);
  if (!vm->objset[h]) vm->objset_used++;
  else vm->objset_dead--;
  vm->objset[h] = p;
}

static int objset_has(VM *vm, void *p) {
  if (!vm->objset_size || p == (void *)1) return 0;
  size_t h = ptr_hash(p) & (vm->objset_size - 1);
  size_t start = h;
  while (vm->objset[h]) {
    if (vm->objset[h] == p) return 1;
    h = (h + 1) & (vm->objset_size - 1);
    if (h == start) break;
  }
  return 0;
}

static void objset_remove(VM *vm, void *p) {
  if (!vm->objset_size) return;
  size_t mask = vm->objset_size - 1;
  size_t h = ptr_hash(p) & mask;
  size_t start = h;
  while (vm->objset[h]) {
    if (vm->objset[h] == p) break;
    h = (h + 1) & mask;
    if (h == start) return;
  }
  if (!vm->objset[h]) return;
  /* Backward-shift deletion: pull later entries of the probe run into the hole
   * instead of leaving a tombstone. Tombstones used to be cleared only by
   * objset_grow, so the set doubled roughly once per collection and asked
   * calloc for gigabytes after ~20 of them. */
  size_t hole = h;
  size_t j = (hole + 1) & mask;
  while (vm->objset[j]) {
    size_t k = ptr_hash(vm->objset[j]) & mask;
    int movable = (j > hole) ? (k <= hole || k > j) : (k <= hole && k > j);
    if (movable) {
      vm->objset[hole] = vm->objset[j];
      hole = j;
    }
    j = (j + 1) & mask;
  }
  vm->objset[hole] = NULL;
  vm->objset_used--;
}

void gc_init(VM *vm) {
  vm->objset_size = 1024;
  vm->objset = (void **)calloc(vm->objset_size, sizeof(void *));
  vm->intern_size = 256;
  vm->intern = (TString **)calloc(vm->intern_size, sizeof(TString *));
  vm->markcap = 256;
  vm->markstack = (GCObject **)malloc(vm->markcap * sizeof(GCObject *));
  vm->capproprotect = 8;
  vm->protostack = (GCObject **)malloc(vm->capproprotect * sizeof(GCObject *));
  vm->threshold = 4 * 1024 * 1024;
  if (!vm->objset || !vm->intern || !vm->markstack || !vm->protostack) oom();
}

static void free_object(VM *vm, GCObject *o);

void gc_shutdown(VM *vm) {
  GCObject *o = vm->all;
  while (o) {
    GCObject *nxt = o->gcnext;
    free_object(vm, o);
    o = nxt;
  }
  vm->all = NULL;
  free(vm->objset);
  free(vm->intern);
  free(vm->markstack);
  free(vm->scanstates);
  free(vm->protostack);
  vm->objset = NULL;
  vm->intern = NULL;
  vm->markstack = NULL;
  vm->scanstates = NULL;
  vm->protostack = NULL;
}

static void free_object(VM *vm, GCObject *o) {
  switch (o->gctype) {
    case GC_STRING: {
      TString *s = (TString *)o;
      free(s);
      break;
    }
    case GC_TABLE: {
      Table *t = (Table *)o;
      free(t->array);
      TableEntry *e = t->head;
      while (e) {
        TableEntry *n = e->onext;
        free(e);
        e = n;
      }
      free(t->buckets);
      free(t);
      break;
    }
    case GC_CELL:
      free(o);
      break;
    case GC_UPVAL:
      free(o);
      break;
    case GC_LCLOSURE: {
      Closure *c = (Closure *)o;
      free(c->upvals);
      free(c);
      break;
    }
    case GC_CCLOSURE:
      free(o);
      break;
    case GC_THREAD: {
      lua_State *L = (lua_State *)o;
      lua_free_thread(vm, L);
      break;
    }
    case GC_FRAME: {
      Frame *f = (Frame *)o;
      free(f->slots);
      free(f->varargs);
      free(f->rets);
      free(f);
      break;
    }
    case GC_CHUNK:
      chunk_free((Chunk *)o);
      break;
    case GC_USERDATA: {
      Userdata *u = (Userdata *)o;
      if (u->final) u->final(u);
      free(u);
      break;
    }
    default:
      free(o);
      break;
  }
}

/* Allocate without zeroing. Callers must initialise every field; used for
 * strings, where zeroing a multi-kilobyte buffer just to overwrite it doubles
 * the memory traffic of every concatenation. */
void *gc_alloc_raw(VM *vm, size_t sz, int gctype) {
  GCObject *o = (GCObject *)malloc(sz);
  if (!o) oom();
  o->gctype = (uint8_t)gctype;
  o->size = sz;
  o->marked = 0;
  o->pad = 0;
  o->gcnext = vm->all;
  vm->all = o;
  vm->bytes += sz;
  objset_insert(vm, o);
  if (vm->bytes > vm->threshold && !vm->gc_running) {
    gc_protect_push(vm, o);
    gc_full(vm);
    gc_protect_pop(vm);
    if (vm->threshold < 4 * 1024 * 1024) vm->threshold = 4 * 1024 * 1024;
  }
  return o;
}

void *gc_alloc(VM *vm, size_t sz, int gctype) {
  GCObject *o = (GCObject *)calloc(1, sz);
  if (!o) oom();
  o->gctype = (uint8_t)gctype;
  o->size = sz;
  o->marked = 0;
  o->gcnext = vm->all;
  vm->all = o;
  vm->bytes += sz;
  objset_insert(vm, o);

  if (vm->bytes > vm->threshold && !vm->gc_running) {
    gc_protect_push(vm, o);
    gc_full(vm);
    gc_protect_pop(vm);
    if (vm->threshold < 4 * 1024 * 1024) vm->threshold = 4 * 1024 * 1024;
  }
  return o;
}

void gc_maybe(VM *vm) {
  if (vm->bytes > vm->threshold && !vm->gc_running) gc_full(vm);
}

/* Objects held only by C code in the middle of being built (a Closure whose
 * upvalue array is still being filled, an Upval whose target slot is not yet
 * assigned) are not reachable from any root. Pushing them here keeps them
 * alive across the collections triggered by the allocations that complete
 * their initialisation. At collection time the entries are only flagged
 * alive, never walked: a half-built object's child pointers may still be
 * zero, and the mark walk must not dereference them. */
void gc_protect_push(VM *vm, void *p) {
  if (vm->nprotect >= vm->capproprotect) {
    int nc = vm->capproprotect * 2;
    GCObject **ns = (GCObject **)realloc(vm->protostack, (size_t)nc * sizeof(GCObject *));
    if (!ns) oom();
    vm->protostack = ns;
    vm->capproprotect = nc;
  }
  vm->protostack[vm->nprotect++] = (GCObject *)p;
}

void gc_protect_pop(VM *vm) {
  if (vm->nprotect > 0) vm->nprotect--;
}

/* ---------- strings ---------- */

static uint32_t str_hash(const char *s, size_t len) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < len; i++) {
    h ^= (unsigned char)s[i];
    h *= 16777619u;
  }
  return h;
}

static void intern_grow(VM *vm) {
  size_t newsize = vm->intern_size * 2;
  TString **nw = (TString **)calloc(newsize, sizeof(TString *));
  if (!nw) oom();
  for (size_t i = 0; i < vm->intern_size; i++) {
    TString *s = vm->intern[i];
    while (s) {
      TString *nx = s->hnext;
      size_t h = s->hash & (newsize - 1);
      s->hnext = nw[h];
      nw[h] = s;
      s = nx;
    }
  }
  free(vm->intern);
  vm->intern = nw;
  vm->intern_size = newsize;
}

/* Only short strings are interned. Long strings are compared by content in
 * raw_equal, and hashing every byte of a growing buffer on each concatenation
 * turns string building into O(n^2) work for no benefit. */
#define SHORT_STRING_MAX 40

uint32_t ts_hash(TString *s) {
  if (s->hash == 0 && s->len > 0) s->hash = str_hash(s->data, s->len);
  return s->hash;
}

TString *ts_new(VM *vm, const char *s, size_t len) {
  if (len > SHORT_STRING_MAX) {
    TString *ts = (TString *)gc_alloc_raw(vm, sizeof(TString) + len + 1, GC_STRING);
    ts->hash = 0;   /* computed on demand if the string is ever a table key */
    ts->len = len;
    if (len) memcpy(ts->data, s, len);
    ts->data[len] = 0;
    ts->hnext = NULL;
    return ts;
  }
  uint32_t h = str_hash(s, len);
  size_t bi = h & (vm->intern_size - 1);
  for (TString *p = vm->intern[bi]; p; p = p->hnext) {
    if (p->hash == h && p->len == len && memcmp(p->data, s, len) == 0)
      return p;
  }
  TString *ts = (TString *)gc_alloc(vm, sizeof(TString) + len + 1, GC_STRING);
  ts->hash = h;
  ts->len = len;
  if (len) memcpy(ts->data, s, len);
  ts->data[len] = '\0';
  ts->hnext = vm->intern[bi];
  vm->intern[bi] = ts;
  vm->intern_count++;
  if (vm->intern_count > vm->intern_size * 3 / 4) intern_grow(vm);
  return ts;
}

TString *ts_newz(VM *vm, const char *s) {
  return ts_new(vm, s, strlen(s));
}

TString *ts_cat(VM *vm, TString *a, TString *b) {
  size_t n = a->len + b->len;
  if (n <= SHORT_STRING_MAX) {
    char tmp[SHORT_STRING_MAX + 1];
    if (a->len) memcpy(tmp, a->data, a->len);
    if (b->len) memcpy(tmp + a->len, b->data, b->len);
    return ts_new(vm, tmp, n);
  }
  /* Long results are never interned, so build the object directly instead of
   * copying through a temporary buffer. */
  TString *r = (TString *)gc_alloc_raw(vm, sizeof(TString) + n + 1, GC_STRING);
  if (a->len) memcpy(r->data, a->data, a->len);
  if (b->len) memcpy(r->data + a->len, b->data, b->len);
  r->data[n] = 0;
  r->len = n;
  r->hash = 0;
  r->hnext = NULL;
  return r;
}

/* ---------- buffers ---------- */

void buf_init(Buf *b, VM *vm) {
  b->b = b->init;
  b->len = 0;
  b->cap = sizeof(b->init);
  b->vm = vm;
  b->init[0] = '\0';
}

static void buf_grow(Buf *b, size_t need) {
  if (b->len + need + 1 <= b->cap) return;
  size_t ncap = b->cap * 2;
  while (ncap < b->len + need + 1) ncap *= 2;
  char *nb;
  if (b->b == b->init) {
    nb = (char *)malloc(ncap);
    if (!nb) oom();
    memcpy(nb, b->b, b->len);
  } else {
    nb = (char *)realloc(b->b, ncap);
    if (!nb) oom();
  }
  b->b = nb;
  b->cap = ncap;
}

void buf_add(Buf *b, const char *s, size_t len) {
  if (!len) return;
  buf_grow(b, len);
  memcpy(b->b + b->len, s, len);
  b->len += len;
  b->b[b->len] = '\0';
}

void buf_addz(Buf *b, const char *s) {
  buf_add(b, s, strlen(s));
}

void buf_addc(Buf *b, char c) {
  buf_grow(b, 1);
  b->b[b->len++] = c;
  b->b[b->len] = '\0';
}

void buf_addf(Buf *b, const char *fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
  va_end(ap);
  if (n < 0) return;
  if ((size_t)n < sizeof(tmp)) {
    buf_add(b, tmp, (size_t)n);
  } else {
    char *big = (char *)malloc((size_t)n + 1);
    if (!big) oom();
    va_start(ap, fmt);
    vsnprintf(big, (size_t)n + 1, fmt, ap);
    va_end(ap);
    buf_add(b, big, (size_t)n);
    free(big);
  }
}

TString *buf_str(Buf *b) {
  return ts_new(b->vm, b->b, b->len);
}

char *buf_cstr(Buf *b) {
  buf_grow(b, 0);
  b->b[b->len] = '\0';
  return b->b;
}

void buf_free(Buf *b) {
  if (b->b != b->init) free(b->b);
  b->b = b->init;
  b->len = 0;
  b->cap = sizeof(b->init);
}

/* ---------- marking ---------- */

static void mark_push(VM *vm, GCObject *o) {
  if (vm->marktop >= vm->markcap) {
    size_t nc = vm->markcap * 2;
    GCObject **ns = (GCObject **)realloc(vm->markstack, nc * sizeof(GCObject *));
    if (!ns) oom();
    vm->markstack = ns;
    vm->markcap = nc;
  }
  vm->markstack[vm->marktop++] = o;
}

void gc_mark_obj(VM *vm, GCObject *o) {
  if (!o || o == (GCObject *)1 || o->marked) return;
  if (o->gctype < GC_STRING || o->gctype > GC_UPVAL) return;
  o->marked = 1;
  mark_push(vm, o);
  if (o->gctype == GC_THREAD) {
    if (vm->nscan >= vm->capscan) {
      size_t nc = vm->capscan ? vm->capscan * 2 : 8;
      lua_State **ns = (lua_State **)realloc(vm->scanstates, nc * sizeof(lua_State *));
      if (!ns) oom();
      vm->scanstates = ns;
      vm->capscan = nc;
    }
    vm->scanstates[vm->nscan++] = (lua_State *)o;
  }
}

void gc_mark_value(VM *vm, TValue v) {
  if (iscollectable(v)) gc_mark_obj(vm, v.u.gc);
}

static void mark_table(VM *vm, Table *t) {
  gc_mark_value(vm, t->meta);
  for (int i = 0; i < t->asize; i++) gc_mark_value(vm, t->array[i]);
  for (TableEntry *e = t->head; e; e = e->onext) {
    gc_mark_value(vm, e->key);
    gc_mark_value(vm, e->value);
  }
}

static void mark_thread(VM *vm, lua_State *L) {
  for (int i = 0; i < L->nxfer; i++) gc_mark_value(vm, L->xfer[i]);
  for (int i = 0; i < L->tstop; i++) gc_mark_value(vm, L->ts[i]);
  for (int i = 0; i < L->stacktop; i++) gc_mark_value(vm, L->stack[i]);
  if (L->vmframe) vm_frame_gc_mark(vm, L->vmframe);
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
        gc_mark_value(vm, *uv->v);
        break;
      }
      case GC_LCLOSURE: {
        Closure *c = (Closure *)o;
        gc_mark_obj(vm, (GCObject *)c->proto->chunk);
        for (int i = 0; i < c->nupvals; i++)
          gc_mark_obj(vm, (GCObject *)c->upvals[i]);
        gc_mark_value(vm, c->env);
        break;
      }
      case GC_CCLOSURE: {
        CClosure *c = (CClosure *)o;
        gc_mark_obj(vm, (GCObject *)c->name);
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
        for (int i = 0; i < c->nstrs; i++)
          gc_mark_obj(vm, (GCObject *)c->strs[i]);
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
    if (cand && cand != (void *)1 && objset_has(vm, cand)) gc_mark_obj(vm, (GCObject *)cand);
  }
}

static void mark_all_stacks(VM *vm) {
  size_t i = 0;
  while (i < vm->nscan) {
    lua_State *L = vm->scanstates[i++];
    if (!L->stack_low) continue;
#ifdef _WIN32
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
    }
    if (low < L->stack_low) low = L->stack_low;
    if (low >= high) continue;
    (void)ssz;
    scan_stack(vm, L, low, high);
    process_marks(vm);
  }
}

/* ---------- collection ---------- */

static void intern_remove(VM *vm, TString *s) {
  if (s->len > SHORT_STRING_MAX) return;
  size_t bi = s->hash & (vm->intern_size - 1);
  TString **pp = &vm->intern[bi];
  while (*pp) {
    if (*pp == s) {
      *pp = s->hnext;
      vm->intern_count--;
      return;
    }
    pp = &(*pp)->hnext;
  }
}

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
  gc_mark_obj(vm, (GCObject *)vm->mainthread);
  if (vm->current) gc_mark_obj(vm, (GCObject *)vm->current);
  if (vm->compiling) gc_mark_obj(vm, (GCObject *)vm->compiling);
  for (int i = 0; i < vm->nprotect; i++)
    if (!vm->protostack[i]->marked) vm->protostack[i]->marked = 1;

  process_marks(vm);
  mark_all_stacks(vm);

  size_t freed_bytes = 0;
  int dbg = getenv("SLC_GCDEBUG") != NULL;
  size_t live_before = 0, dead_before = 0, bytes_before = vm->bytes;
  if (dbg)
    for (GCObject *q = vm->all; q; q = q->gcnext) { if (q->marked) live_before++; else dead_before++; }
  GCObject **pp = &vm->all;
  while (*pp) {
    GCObject *o = *pp;
    if (o->marked) {
      o->marked = 0;
      pp = &o->gcnext;
      continue;
    }
    *pp = o->gcnext;
    objset_remove(vm, o);
    freed_bytes += o->size;
    if (o->gctype == GC_STRING) intern_remove(vm, (TString *)o);
    else if (o->gctype == GC_THREAD) unlink_thread(vm, (lua_State *)o);
    free_object(vm, o);
  }
  vm->bytes = vm->bytes > freed_bytes ? vm->bytes - freed_bytes : 0;
  vm->threshold = vm->bytes * 2 + 4 * 1024 * 1024;
  if (dbg)
    fprintf(stderr, "[gc] before=%zuB live=%zu dead=%zu freed=%zuB after=%zuB nscan=%zu\n",
            bytes_before, live_before, dead_before, freed_bytes, vm->bytes, vm->nscan);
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
  if (!vm) oom();
  vm->argc = argc;
  vm->argv = argv;
  gc_init(vm);
  vm->globals = table_new(vm);
  vm->registry = table_new(vm);
  vm->mainthread = lua_newthread(vm);
  vm->mainthread->ismain = 1;
  vm->mainthread->status = CO_RUNNING;
  vm->current = vm->mainthread;
  return vm;
}

void vm_free(VM *vm) {
  if (!vm) return;
  gc_shutdown(vm);
  free(vm->exepath);
  free(vm->extra_path);
  free(vm);
}

void vm_collect(VM *vm) {
  gc_full(vm);
}

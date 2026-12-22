#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <math.h>

static void oom(void) {
  fprintf(stderr, "slc: not enough memory\n");
  exit(1);
}

/* ---------- size-class free lists ---------- */

/* Every GC object used to be its own calloc/free pair. Most of them are small
 * and short-lived, so the allocator round trip dominated the cost of building
 * one: a table, a closure, an upvalue and a cell all fit in a few dozen bytes
 * and are recycled within a cycle. Blocks are carved from runs and returned to
 * a per-size-class free list instead of to the CRT heap.
 *
 * The pool holds at most the peak number of simultaneously live blocks per
 * class, because a block is only ever carved when the free list is empty, so
 * its footprint is bounded by what the program itself had live at once.
 *
 * Short strings live in these classes too; strings larger than a class go
 * through the large-block pool below. */
#define GC_CLASS_UNIT 16
#define GC_NCLASS 32
#define GC_SMALL_MAX (GC_NCLASS * GC_CLASS_UNIT)
#define GC_RUN_BLOCKS 64

typedef struct FreeBlk { struct FreeBlk *next; } FreeBlk;
typedef struct GCRun { struct GCRun *next; } GCRun;

static FreeBlk *g_free[GC_NCLASS];
static GCRun *g_runs;

static int gc_class(size_t sz) {
  if (sz == 0) sz = 1;
  return (int)((sz + GC_CLASS_UNIT - 1) / GC_CLASS_UNIT) - 1;
}

static void *gc_small_alloc(size_t sz) {
  int c = gc_class(sz);
  FreeBlk *b = g_free[c];
  if (b) {
    g_free[c] = b->next;
    return b;
  }
  size_t blk = (size_t)(c + 1) * GC_CLASS_UNIT;
  GCRun *run = (GCRun *)malloc(sizeof(GCRun) + blk * GC_RUN_BLOCKS);
  if (!run) oom();
  run->next = g_runs;
  g_runs = run;
  char *base = (char *)run + sizeof(GCRun);
  for (size_t i = 1; i < GC_RUN_BLOCKS; i++) {
    FreeBlk *nb = (FreeBlk *)(base + i * blk);
    nb->next = g_free[c];
    g_free[c] = nb;
  }
  return base;
}

static void gc_small_release(void *p, size_t sz) {
  int c = gc_class(sz);
  FreeBlk *b = (FreeBlk *)p;
  b->next = g_free[c];
  g_free[c] = b;
}

/* Return a GC object block to its size class, or to the CRT heap when it is
 * too big to pool. `sz` must be the size the block was allocated with. */
static void gc_release(void *p, size_t sz) {
  if (!p) return;
  if (sz > GC_SMALL_MAX) free(p);
  else gc_small_release(p, sz);
}

/* Pooled allocator for table array and hash blocks, which are recycled
 * through the same size classes so a table literal does not churn the CRT
 * heap on every frame. */
void *gc_block_alloc(size_t sz) {
  if (sz == 0) return NULL;
  if (sz <= GC_SMALL_MAX) return gc_small_alloc(sz);
  void *p = malloc(sz);
  if (!p) oom();
  return p;
}

void gc_block_free(void *p, size_t sz) {
  if (!p) return;
  if (sz <= GC_SMALL_MAX) gc_small_release(p, sz);
  else free(p);
}

/* Large string blocks are pooled by power-of-two size class. A project that
 * builds a long string by appending in a loop allocates and drops thousands
 * of large strings per frame; handing every block back to the CRT heap made
 * the sweep spend tens of milliseconds in free() (the Windows heap
 * decommits large freed blocks), and the next frame faulted the pages back
 * in. Recycling the blocks keeps the memory resident and the sweep cheap.
 * The cache is capped so a one-off spike cannot pin memory forever. */
#define GC_LARGE_MIN 1024u
#define GC_LARGE_NCLASS 14
#define GC_LARGE_MAX (GC_LARGE_MIN << (GC_LARGE_NCLASS - 1))
#define GC_LARGE_CACHE_MAX (64u * 1024u * 1024u)

typedef struct LargeBlk { struct LargeBlk *next; } LargeBlk;
static LargeBlk *g_large[GC_LARGE_NCLASS];
static size_t g_large_cached;

static int gc_large_class(size_t sz) {
  int c = 0;
  size_t cap = GC_LARGE_MIN;
  while (cap < sz && c < GC_LARGE_NCLASS - 1) { cap <<= 1; c++; }
  return c;
}

static void *gc_large_alloc(size_t sz) {
  if (sz > GC_LARGE_MAX) {
    void *p = malloc(sz);
    if (!p) oom();
    return p;
  }
  int c = gc_large_class(sz);
  size_t cap = (size_t)GC_LARGE_MIN << c;
  LargeBlk *b = g_large[c];
  if (b) {
    g_large[c] = b->next;
    g_large_cached -= cap;
    return b;
  }
  void *p = malloc(cap);
  if (!p) oom();
  return p;
}

static void gc_large_free(void *p, size_t sz) {
  if (!p) return;
  if (sz > GC_LARGE_MAX) { free(p); return; }
  int c = gc_large_class(sz);
  size_t cap = (size_t)GC_LARGE_MIN << c;
  if (g_large_cached + cap > GC_LARGE_CACHE_MAX) { free(p); return; }
  LargeBlk *b = (LargeBlk *)p;
  b->next = g_large[c];
  g_large[c] = b;
  g_large_cached += cap;
}

/* Only kinds whose block is released here may be pooled. lua_free_thread()
 * and chunk_free() free their own block, so those must keep coming from the
 * CRT heap. */
static int gc_poolable(int gctype, size_t sz) {
  if (sz > GC_SMALL_MAX) return 0;
  switch (gctype) {
    case GC_STRING:
    case GC_TABLE:
    case GC_CELL:
    case GC_UPVAL:
    case GC_LCLOSURE:
    case GC_CCLOSURE:
    case GC_FRAME:
    case GC_USERDATA:
      return 1;
    default:
      return 0;
  }
}

/* The most recent allocations are extra roots. A C function that allocates an
 * object and then allocates again before publishing it (op_closure allocates a
 * Closure, then an Upval per captured local, then stores the closure in a
 * register) holds the first object only in a C local. At -O2 that local lives
 * in a callee-saved register, so neither the precise frame marking nor the
 * conservative stack scan can see it, and the next allocation's collection
 * would sweep it.
 *
 * Only small objects are kept. A window that also held large ones pinned the
 * most recent strings of a string builder, which cost 40% on the strings
 * benchmark: those blocks are large, they are never reused while pinned, and a
 * large object is published by the call that allocates it (ts_cat returns the
 * new string straight to its caller) rather than held across the next
 * allocation. */
#define GC_RECENT_MAX 16
static GCObject *g_recent[GC_RECENT_MAX];
static unsigned g_recent_next;

static void recent_push(GCObject *o) {
  if (o->size > GC_SMALL_MAX) return;
  g_recent[g_recent_next] = o;
  if (++g_recent_next == GC_RECENT_MAX) g_recent_next = 0;
}

static size_t ptr_hash(void *p) {
  uint64_t x = (uint64_t)(uintptr_t)p;
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdULL;
  x ^= x >> 33;
  return (size_t)x;
}

/* Bounds of every address ever handed out for a GC object. The conservative
 * stack scan sees mostly small integers, return addresses and saved frame
 * pointers; rejecting those with two compares before the hash lookup removes
 * most of its cost, which is a cache miss per stack word. The bounds only ever
 * grow, so a live object is always inside them. */
static uintptr_t g_addr_lo = UINTPTR_MAX;
static uintptr_t g_addr_hi = 0;

static void addr_note(void *p) {
  uintptr_t a = (uintptr_t)p;
  if (a < g_addr_lo) g_addr_lo = a;
  if (a > g_addr_hi) g_addr_hi = a;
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

/* The set only has to be complete while a collection is marking, because that
 * is the only time the conservative stack scan asks whether a word is an
 * object. Deleting each dead object individually cost a probe plus a
 * backward-shift scan per object, which is the bulk of the sweep for an
 * allocation-heavy script. Instead, empty the set when the sweep starts and
 * re-insert the survivors as the sweep walks them: the sweep already touches
 * every object, and there are far fewer survivors than dead objects. */
static void objset_reset(VM *vm) {
  if (!vm->objset) return;
  memset(vm->objset, 0, vm->objset_size * sizeof(void *));
  vm->objset_used = 0;
  vm->objset_dead = 0;
}

void gc_init(VM *vm) {
  memset(g_recent, 0, sizeof(g_recent));
  g_recent_next = 0;
  g_addr_lo = UINTPTR_MAX;
  g_addr_hi = 0;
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
  for (GCRun *r = g_runs; r;) {
    GCRun *n = r->next;
    free(r);
    r = n;
  }
  g_runs = NULL;
  memset(g_free, 0, sizeof(g_free));
  for (int i = 0; i < GC_LARGE_NCLASS; i++) {
    LargeBlk *b = g_large[i];
    while (b) {
      LargeBlk *n = b->next;
      free(b);
      b = n;
    }
    g_large[i] = NULL;
  }
  g_large_cached = 0;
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
      if (o->size > GC_SMALL_MAX) gc_large_free(s, o->size);
      else gc_release(s, o->size);
      break;
    }
    case GC_TABLE: {
      Table *t = (Table *)o;
      gc_block_free(t->array, (size_t)t->acap * sizeof(TValue));
      gc_block_free(t->node, (size_t)t->nnode * sizeof(TableNode));
      gc_release(t, o->size);
      break;
    }
    case GC_CELL:
      gc_release(o, o->size);
      break;
    case GC_UPVAL:
      gc_release(o, o->size);
      break;
    case GC_LCLOSURE: {
      Closure *c = (Closure *)o;
      /* The upvalue array is calloc'd at its exact size, which can be smaller
       * than the size class it would round up to, so it cannot go back into a
       * class free list. */
      free(c->upvals);
      gc_release(c, o->size);
      break;
    }
    case GC_CCLOSURE:
      gc_release(o, o->size);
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
      gc_release(f, o->size);
      break;
    }
    case GC_CHUNK:
      chunk_free((Chunk *)o);
      break;
    case GC_USERDATA: {
      Userdata *u = (Userdata *)o;
      if (u->final) u->final(u);
      gc_release(u, o->size);
      break;
    }
    default:
      free(o);
      break;
  }
}

/* ---------- allocation ---------- */

/* Collect *before* the new object exists. Collecting after the allocation made
 * the half-initialised object a root (through vm->protect) while its fields
 * were still zero, so process_marks dereferenced NULL for a fresh Upval
 * (`*uv->v`) and a fresh Closure (`c->proto->chunk`). */
static void gc_step(VM *vm) {
  if (vm->bytes + vm->fiber_bytes > vm->threshold && !vm->gc_running) gc_full(vm);
}

/* Most objects are small; an inlined store loop beats a call to memset for
 * the few dozen bytes a table or closure needs. */
static inline void zero_block(void *p, size_t n) {
  uint64_t *q = (uint64_t *)p;
  while (n >= 8) { *q++ = 0; n -= 8; }
  if (n) {
    char *c = (char *)q;
    while (n--) *c++ = 0;
  }
}

/* Allocate without zeroing. Callers must initialise every field; used for
 * strings, where zeroing a multi-kilobyte buffer just to overwrite it doubles
 * the memory traffic of every concatenation. */
void *gc_alloc_raw(VM *vm, size_t sz, int gctype) {
  gc_step(vm);
  GCObject *o;
  if (gc_poolable(gctype, sz)) {
    o = (GCObject *)gc_small_alloc(sz);
  } else if (gctype == GC_STRING && sz > GC_SMALL_MAX) {
    o = (GCObject *)gc_large_alloc(sz);
  } else {
    o = (GCObject *)malloc(sz);
    if (!o) oom();
  }
  o->gctype = (uint8_t)gctype;
  o->size = sz;
  o->marked = 0;
  o->pad = 0;
  o->gcnext = vm->all;
  vm->all = o;
  vm->bytes += sz;
  addr_note(o);
  objset_insert(vm, o);
  recent_push(o);
  return o;
}

void *gc_alloc(VM *vm, size_t sz, int gctype) {
  gc_step(vm);
  GCObject *o;
  if (gc_poolable(gctype, sz)) {
    o = (GCObject *)gc_small_alloc(sz);
    zero_block(o, sz);
  } else if (gctype == GC_STRING && sz > GC_SMALL_MAX) {
    o = (GCObject *)gc_large_alloc(sz);
    memset(o, 0, sz);
  } else {
    o = (GCObject *)calloc(1, sz);
    if (!o) oom();
  }
  o->gctype = (uint8_t)gctype;
  o->size = sz;
  o->marked = 0;
  o->gcnext = vm->all;
  vm->all = o;
  vm->bytes += sz;
  addr_note(o);
  objset_insert(vm, o);
  recent_push(o);
  return o;
}

void gc_maybe(VM *vm) {
  if (vm->bytes + vm->fiber_bytes > vm->threshold && !vm->gc_running) gc_full(vm);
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
  /* Strings are leaves: marking them is enough, no need to queue them. */
  if (o->gctype == GC_STRING) return;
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
#ifdef __wasm__
  /* A linear-memory heap cannot give pages back, so a collection that leaves
   * only a few megabytes behind would run again almost immediately; the floor
   * keeps the collector out of the way of the project's own work. Mast 3D's
   * load frame measured 8.2 s steady 88 ms at a 4 MiB floor, 5.0 s / 68 ms at
   * 16 MiB and 4.2 s / 63 ms at 32 MiB (68 MB and 85 MB of memory), so 16 MiB
   * is the knee. */
  vm->threshold = (vm->bytes + vm->fiber_bytes) * 2 + 16 * 1024 * 1024;
#else
  vm->threshold = (vm->bytes + vm->fiber_bytes) * 2 + 4 * 1024 * 1024;
#endif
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
  if (!vm) oom();
  vm->argc = argc;
  vm->argv = argv;
  gc_init(vm);
  vm->globals = table_new(vm);
  vm->registry = table_new(vm);
  vm->mm_index = ts_newz(vm, "__index");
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

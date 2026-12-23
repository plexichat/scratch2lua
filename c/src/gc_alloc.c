#include "gc_internal.h"

#include <stdlib.h>
#include <string.h>

void gc_oom(void) {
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
  if (!run) gc_oom();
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
  if (!p) gc_oom();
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
    if (!p) gc_oom();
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
  if (!p) gc_oom();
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
GCObject *g_recent[GC_RECENT_MAX];
unsigned g_recent_next;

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
uintptr_t g_addr_lo = UINTPTR_MAX;
uintptr_t g_addr_hi = 0;

static void addr_note(void *p) {
  uintptr_t a = (uintptr_t)p;
  if (a < g_addr_lo) g_addr_lo = a;
  if (a > g_addr_hi) g_addr_hi = a;
}

static void objset_grow(VM *vm, size_t newsize) {
  void **old = vm->objset;
  size_t oldsize = vm->objset_size;
  void **nw = (void **)calloc(newsize, sizeof(void *));
  if (!nw) gc_oom();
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

void objset_insert(VM *vm, void *p) {
  if ((vm->objset_used + 1) * 4 >= vm->objset_size * 3)
    objset_grow(vm, vm->objset_size * 2);
  size_t h = ptr_hash(p) & (vm->objset_size - 1);
  while (vm->objset[h] && vm->objset[h] != (void *)1)
    h = (h + 1) & (vm->objset_size - 1);
  if (!vm->objset[h]) vm->objset_used++;
  else vm->objset_dead--;
  vm->objset[h] = p;
}

int objset_has(VM *vm, void *p) {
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

void objset_remove(VM *vm, void *p) {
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
void objset_reset(VM *vm) {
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
  if (!vm->objset || !vm->intern || !vm->markstack || !vm->protostack) gc_oom();
}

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

void free_object(VM *vm, GCObject *o) {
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
      /* Small upvalue arrays live inside the closure; larger ones are
       * calloc'd at their exact size, which can be smaller than the size
       * class they would round up to, so they cannot go back into a class
       * free list. */
      if (c->upvals != c->upvals_inline) free(c->upvals);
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
    if (!o) gc_oom();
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
    if (!o) gc_oom();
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
    if (!ns) gc_oom();
    vm->protostack = ns;
    vm->capproprotect = nc;
  }
  vm->protostack[vm->nprotect++] = (GCObject *)p;
}

void gc_protect_pop(VM *vm) {
  if (vm->nprotect > 0) vm->nprotect--;
}

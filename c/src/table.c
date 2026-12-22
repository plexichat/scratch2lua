#include "value_internal.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>

static void normalize_key(TValue *k) {
  if (k->tt == TV_NUM) {
    int64_t i;
    if (flt_to_int(k->u.n, &i)) {
      k->tt = TV_INT;
      k->u.i = i;
    }
  }
}

static uint32_t hash_i64(int64_t i) {
  uint64_t x = (uint64_t)i;
  return (uint32_t)(x ^ (x >> 32));
}

static uint32_t key_hash(TValue k) {
  switch (k.tt) {
    case TV_INT: return hash_i64(k.u.i);
    case TV_NUM: {
      uint64_t bits;
      memcpy(&bits, &k.u.n, sizeof(bits));
      bits ^= bits >> 33;
      bits *= 0xff51afd7ed558ccdULL;
      bits ^= bits >> 33;
      return (uint32_t)bits;
    }
    case TV_STR: return ts_hash_fast(vstr(k));
    case TV_BOOL: return k.u.b ? 0x9e3779b9u : 0x85ebca6bu;
    default: {
      uint64_t p = (uint64_t)(uintptr_t)k.u.gc;
      return (uint32_t)(p ^ (p >> 32));
    }
  }
}

/* ---------------- table ---------------- */

/* Dense integer keys 1..asize live in `array`; every other key lives in one
 * contiguous open-addressed node array.  The node at `hash & (nnode-1)` is
 * the head of its bucket chain, so a lookup touches the node array once.  A
 * node is free when its key is nil.  Assigning nil to a key leaves the node
 * in place with a nil value, so a traversal that started before the
 * assignment can still find its position; the next rebuild drops those dead
 * nodes. */

#define MAXABITS 30
#define MAXASIZE ((int64_t)1 << MAXABITS)

static void *table_mem(size_t n) {
  return gc_block_alloc(n);
}

static unsigned int ceillog2(uint64_t k) {
  unsigned int i = 0;
  uint64_t v = k - 1;
  while (v) { v >>= 1; i++; }
  return i;
}

/* Count `key` into the power-of-two bucket it would occupy in an array part,
 * and report whether it is an integer key an array part could hold. */
static int countint(TValue key, unsigned int *nums) {
  if (key.tt != TV_INT) return 0;
  uint64_t k = (uint64_t)key.u.i;
  if (k < 1 || k > (uint64_t)MAXASIZE) return 0;
  nums[ceillog2(k)]++;
  return 1;
}

/* Pick the array size that keeps more than half of its slots used, and report
 * how many keys end up in it. */
static int computesizes(unsigned int *nums, int *pna) {
  int i;
  unsigned int twotoi;
  unsigned int a = 0;
  unsigned int na = 0;
  unsigned int n = 0;
  for (i = 0, twotoi = 1; twotoi > 0 && (unsigned int)*pna > twotoi / 2; i++, twotoi *= 2) {
    if (nums[i] > 0) {
      a += nums[i];
      if (a > twotoi / 2) {
        n = twotoi;
        na = a;
      }
    }
    if (a == (unsigned int)*pna) break;
  }
  *pna = (int)na;
  return (int)n;
}

Table *table_new(VM *vm) {
  Table *t = (Table *)gc_alloc(vm, sizeof(Table), GC_TABLE);
  t->meta = tv_nil();
  t->array = NULL;
  t->asize = t->acap = 0;
  t->node = NULL;
  t->nnode = 0;
  t->nused = 0;
  t->lastfree = 0;
  t->lastnext = -1;
  return t;
}

/* Create a table with room for the array and hash fields a constructor
 * literal is about to fill, so the first inserts do not rehash. */
Table *table_new_hint(VM *vm, int ahint, int hhint) {
  Table *t = table_new(vm);
  if (ahint > 0) {
    t->array = (TValue *)table_mem((size_t)ahint * sizeof(TValue));
    for (int i = 0; i < ahint; i++) t->array[i] = tv_nil();
    t->asize = t->acap = ahint;
  }
  if (hhint > 0) {
    int nn = 1;
    while (nn < hhint) nn *= 2;
    t->node = (TableNode *)table_mem((size_t)nn * sizeof(TableNode));
    for (int i = 0; i < nn; i++) {
      t->node[i].key = tv_nil();
      t->node[i].value = tv_nil();
      t->node[i].next = -1;
    }
    t->nnode = nn;
    t->lastfree = nn;
  }
  return t;
}

/* Integer keys hash to themselves, so a table indexed by consecutive ids
 * keeps its nodes in address order; the odd modulus spreads keys that are all
 * multiples of a power of two instead of piling them into one bucket. */
static inline uint32_t mainpos_of(Table *t, TValue key, uint32_t h) {
  if (key.tt == TV_INT) return h % (uint32_t)((t->nnode - 1) | 1);
  return h & (uint32_t)(t->nnode - 1);
}

static inline TableNode *getnode(Table *t, TValue key, uint32_t h) {
  return table_find_node(t, key, h);
}

static int getfreepos(Table *t) {
  while (t->lastfree > 0) {
    t->lastfree--;
    if (ttisnil(t->node[t->lastfree].key)) return t->lastfree;
  }
  return -1;
}

/* Insert a key that is not in the table yet.  Requires a free node slot. */
static void insert_node(Table *t, TValue key, TValue val, uint32_t h) {
  int32_t mpi = (int32_t)mainpos_of(t, key, h);
  TableNode *mp = &t->node[mpi];
  if (ttisnil(mp->key)) {
    mp->key = key;
    mp->value = val;
    mp->next = -1;
    t->nused++;
    return;
  }
  int32_t f = getfreepos(t);
  TableNode *fn = &t->node[f];
  int32_t otheri = (int32_t)mainpos_of(t, mp->key, key_hash(mp->key));
  if (otheri != mpi) {
    /* the node in the main position belongs to another chain: move it to the
     * free slot and let the new key take the main position */
    TableNode *prev = &t->node[otheri];
    while (prev->next != mpi) prev = &t->node[prev->next];
    prev->next = f;
    *fn = *mp;
    mp->next = -1;
    mp->key = key;
    mp->value = val;
  } else {
    fn->next = mp->next;
    mp->next = f;
    fn->key = key;
    fn->value = val;
  }
  t->nused++;
}

/* Rebuild the table with `newasize` array slots and room for `nhash` keys in
 * the hash part, moving keys between the two parts as needed. */
static void rebuild(Table *t, int newasize, int nhash) {
  TValue *oldarray = t->array;
  int oldasize = t->asize;
  int oldacap = t->acap;
  TableNode *oldnode = t->node;
  int oldnnode = t->nnode;

  int newnnode = 0;
  while (newnnode < nhash) newnnode = newnnode ? newnnode * 2 : 1;

  t->array = NULL;
  t->asize = newasize;
  t->acap = newasize;
  if (newasize > 0) {
    t->array = (TValue *)table_mem((size_t)newasize * sizeof(TValue));
    for (int i = 0; i < newasize; i++) t->array[i] = tv_nil();
  }
  t->node = NULL;
  t->nnode = newnnode;
  t->nused = 0;
  t->lastfree = newnnode;
  t->lastnext = -1;
  if (newnnode > 0) {
    t->node = (TableNode *)table_mem((size_t)newnnode * sizeof(TableNode));
    for (int i = 0; i < newnnode; i++) {
      t->node[i].key = tv_nil();
      t->node[i].value = tv_nil();
      t->node[i].next = -1;
    }
  }

  int keep = oldasize < newasize ? oldasize : newasize;
  t->gc.pad &= (uint16_t)~(TABLE_GC_ARRAY | TABLE_GC_HASH);
  for (int i = 0; i < keep; i++) {
    t->array[i] = oldarray[i];
    if (oldarray[i].tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
  }
  for (int i = newasize; i < oldasize; i++) {
    if (!ttisnil(oldarray[i])) {
      TValue k = tv_int(i + 1);
      if (oldarray[i].tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
      insert_node(t, k, oldarray[i], key_hash(k));
    }
  }
  for (int i = 0; i < oldnnode; i++) {
    TableNode *n = &oldnode[i];
    if (ttisnil(n->key)) continue;
    if (n->key.tt == TV_INT && n->key.u.i >= 1 && n->key.u.i <= newasize) {
      if (!ttisnil(n->value)) {
        t->array[n->key.u.i - 1] = n->value;
        if (n->value.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
      }
      continue;
    }
    if (ttisnil(n->value)) continue;
    if (n->key.tt >= TV_STR || n->value.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
    insert_node(t, n->key, n->value, key_hash(n->key));
  }
  gc_block_free(oldarray, (size_t)oldacap * sizeof(TValue));
  gc_block_free(oldnode, (size_t)oldnnode * sizeof(TableNode));
}

/* Number of keys that would land in the hash part of a table rebuilt with
 * `newasize` array slots. */
static int hash_count(Table *t, int newasize) {
  int n = 0;
  for (int i = newasize; i < t->asize; i++)
    if (!ttisnil(t->array[i])) n++;
  for (int i = 0; i < t->nnode; i++) {
    TableNode *nd = &t->node[i];
    if (ttisnil(nd->key) || ttisnil(nd->value)) continue;
    if (nd->key.tt == TV_INT && nd->key.u.i >= 1 && nd->key.u.i <= newasize) continue;
    n++;
  }
  return n;
}

/* Number of keys that would land in the array part of a table rebuilt with
 * `newasize` array slots. */
static int count_fitting(Table *t, int newasize, TValue extra) {
  int na = 0;
  for (int i = 0; i < t->asize; i++)
    if (!ttisnil(t->array[i])) na++;
  for (int i = 0; i < t->nnode; i++) {
    TableNode *n = &t->node[i];
    if (ttisnil(n->key)) continue;
    if (n->key.tt == TV_INT && n->key.u.i >= 1 && n->key.u.i <= newasize) na++;
  }
  if (!ttisnil(extra) && extra.tt == TV_INT && extra.u.i >= 1 && extra.u.i <= newasize) na++;
  return na;
}

static void rehash_table(Table *t, TValue extra) {
  unsigned int nums[MAXABITS + 1];
  int na = 0;
  int totaluse = 0;
  memset(nums, 0, sizeof(nums));
  for (int i = 0; i < t->asize; i++)
    if (!ttisnil(t->array[i])) { totaluse++; na += countint(tv_int(i + 1), nums); }
  for (int i = 0; i < t->nnode; i++) {
    TableNode *n = &t->node[i];
    if (!ttisnil(n->key)) { totaluse++; na += countint(n->key, nums); }
  }
  if (!ttisnil(extra)) { totaluse++; na += countint(extra, nums); }
  int newasize = computesizes(nums, &na);
  /* the array part only ever grows, so a table that was once dense keeps its
   * slots instead of moving its keys back into the hash part */
  if (newasize < t->asize) newasize = t->asize;
  na = count_fitting(t, newasize, extra);
  rebuild(t, newasize, totaluse - na);
}

static void array_grow(Table *t, int need) {
  if (need <= t->acap) return;
  int ncap = t->acap ? t->acap : 4;
  while (ncap < need) ncap *= 2;
  TValue *na = (TValue *)table_mem((size_t)ncap * sizeof(TValue));
  int oldcap = t->acap;
  if (oldcap) memcpy(na, t->array, (size_t)oldcap * sizeof(TValue));
  for (int i = oldcap; i < ncap; i++) na[i] = tv_nil();
  gc_block_free(t->array, (size_t)oldcap * sizeof(TValue));
  t->array = na;
  t->acap = ncap;
}

void table_ensure_array(Table *t, int n) {
  if (n <= t->asize) return;
  rebuild(t, n, hash_count(t, n));
}

static void newkey(Table *t, TValue key, TValue val, uint32_t h) {
  if (t->nused >= t->nnode) {
    rehash_table(t, key);
    if (key.tt == TV_INT && key.u.i >= 1 && key.u.i <= t->asize) {
      t->array[key.u.i - 1] = val;
      if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
      return;
    }
    h = key_hash(key);
  }
  if (key.tt >= TV_STR || val.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
  insert_node(t, key, val, h);
}

/* Store a value under an already-normalized key. */
static void raw_set(Table *t, TValue key, TValue val) {
  if (key.tt == TV_INT) {
    int64_t k = key.u.i;
    if (k >= 1 && k <= t->asize) {
      t->array[k - 1] = val;
      if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
      return;
    }
    if (k == (int64_t)t->asize + 1 && k <= MAXASIZE && !ttisnil(val)) {
      if (t->nused == 0 || !getnode(t, key, key_hash(key))) {
        array_grow(t, (int)k);
        t->asize = (int)k;
        t->array[k - 1] = val;
        if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
        return;
      }
      /* the key was stored in the hash part before the array reached it:
         grow through a rebuild so the node moves into the array part */
      table_ensure_array(t, (int)k);
      t->array[k - 1] = val;
      if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
      return;
    }
  }
  uint32_t h = key_hash(key);
  TableNode *n = getnode(t, key, h);
  if (n) {
    n->value = val;
    if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
    return;
  }
  if (ttisnil(val)) return;
  newkey(t, key, val, h);
}

TValue table_get(Table *t, TValue key) {
  normalize_key(&key);
  if (key.tt == TV_INT) {
    int64_t k = key.u.i;
    if (k >= 1 && k <= t->asize) return t->array[k - 1];
  }
  TableNode *n = getnode(t, key, key_hash(key));
  return n ? n->value : tv_nil();
}

TValue table_getstr(VM *vm, Table *t, const char *key) {
  TString *s = ts_new(vm, key, strlen(key));
  return table_get(t, tv_str(s));
}

void table_set(lua_State *L, Table *t, TValue key, TValue val) {
  normalize_key(&key);
  if (ttisnil(key)) lua_runerror(L, "table index is nil");
  if (key.tt == TV_NUM && isnan(key.u.n)) lua_runerror(L, "table index is NaN");
  raw_set(t, key, val);
}

/* Assign to a key that already has a raw value, without a second lookup.
 * Returns 0 when the key is absent (or invalid), so the caller can fall back
 * to the metatable path. */
int table_set_if_present(Table *t, TValue key, TValue val) {
  normalize_key(&key);
  if (ttisnil(key)) return 0;
  if (key.tt == TV_NUM && isnan(key.u.n)) return 0;
  if (key.tt == TV_INT) {
    int64_t k = key.u.i;
    if (k >= 1 && k <= t->asize) {
      if (ttisnil(t->array[k - 1])) return 0;
      t->array[k - 1] = val;
      if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_ARRAY;
      return 1;
    }
  }
  TableNode *n = getnode(t, key, key_hash(key));
  if (!n || ttisnil(n->value)) return 0;
  n->value = val;
  if (val.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
  return 1;
}

void table_setstr(VM *vm, Table *t, const char *key, TValue val) {
  TString *s = ts_new(vm, key, strlen(key));
  raw_set(t, tv_str(s), val);
}

int table_next(lua_State *L, Table *t, TValue key, TValue *outkey, TValue *outval) {
  normalize_key(&key);
  int i = 0;
  if (!ttisnil(key)) {
    if (key.tt == TV_INT && key.u.i >= 1 && key.u.i <= t->asize) {
      i = (int)key.u.i;
    } else {
      /* a traversal passes back the key it was just given, so the node is
       * usually the one the previous call returned; check that first and
       * only walk the bucket chain when it does not match */
      int idx = -1;
      if (t->lastnext >= 0 && t->lastnext < t->nnode &&
          raw_equal(t->node[t->lastnext].key, key)) {
        idx = t->lastnext;
      } else {
        TableNode *n = getnode(t, key, key_hash(key));
        if (!n) lua_runerror(L, "invalid key to 'next'");
        idx = (int)(n - t->node);
      }
      i = t->asize + idx + 1;
    }
  }
  for (; i < t->asize; i++) {
    if (!ttisnil(t->array[i])) {
      *outkey = tv_int(i + 1);
      *outval = t->array[i];
      return 1;
    }
  }
  for (int j = i - t->asize; j < t->nnode; j++) {
    TableNode *n = &t->node[j];
    if (!ttisnil(n->value)) {
      t->lastnext = j;
      *outkey = n->key;
      *outval = n->value;
      return 1;
    }
  }
  t->lastnext = -1;
  return 0;
}

int table_len(Table *t) {
  int j = t->asize;
  if (j > 0 && ttisnil(t->array[j - 1])) {
    /* there is a border inside the array part: binary search for it */
    int i = 0;
    while (j - i > 1) {
      int m = (i + j) / 2;
      if (ttisnil(t->array[m - 1])) j = m; else i = m;
    }
    return i;
  }
  /* the array part is full (or empty), so the border is at or past it */
  if (t->nused == 0 || j >= INT32_MAX) return j;
  if (ttisnil(table_get(t, tv_int(j + 1)))) return j;
  /* keys continue past the array part: exponential then binary search */
  int i = j + 1;
  int hi = j + 2;
  while (!ttisnil(table_get(t, tv_int(hi)))) {
    i = hi;
    if (hi > INT32_MAX / 2) {
      while (!ttisnil(table_get(t, tv_int(hi)))) hi++;
      return hi - 1;
    }
    hi *= 2;
  }
  while (hi - i > 1) {
    int m = (i + hi) / 2;
    if (ttisnil(table_get(t, tv_int(m)))) hi = m; else i = m;
  }
  return i;
}

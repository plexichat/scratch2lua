#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <ctype.h>
#include <stdarg.h>

#define INT64_MAX_V ((int64_t)0x7fffffffffffffffLL)
#define INT64_MIN_V ((int64_t)(-0x7fffffffffffffffLL - 1))

static int flt_to_int(double d, int64_t *out) {
  if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
    int64_t i = (int64_t)d;
    if ((double)i == d) {
      *out = i;
      return 1;
    }
  }
  return 0;
}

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

int raw_equal(TValue a, TValue b) { return key_equal_fast(a, b); }

int value_rawequal(TValue a, TValue b) { return raw_equal(a, b); }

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

/* ---------------- type names ---------------- */

const char *v_typename(TValue v) {
  switch (v.tt) {
    case TV_NIL: return "nil";
    case TV_BOOL: return "boolean";
    case TV_INT: case TV_NUM: return "number";
    case TV_STR: return "string";
    case TV_TABLE: return "table";
    case TV_LCLOSURE: case TV_CCLOSURE: return "function";
    case TV_THREAD: return "thread";
    case TV_USERDATA: return "userdata";
    default: return "?";
  }
}

const char *v_typename_full(TValue v) { return v_typename(v); }

/* ---------------- number parsing ---------------- */

static int is_space_byte(char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f';
}

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

int lua_str2num(const char *s, size_t len, TValue *out) {
  size_t i = 0;
  while (i < len && is_space_byte(s[i])) i++;
  size_t j = len;
  while (j > i && is_space_byte(s[j - 1])) j--;
  if (i >= j) return 0;
  int neg = 0;
  if (s[i] == '+' || s[i] == '-') {
    neg = (s[i] == '-');
    i++;
    if (i >= j) return 0;
  }
  if (i + 2 <= j && s[i] == '0' && (s[i + 1] == 'x' || s[i + 1] == 'X')) {
    i += 2;
    size_t start = i;
    int any = 0, isfloat = 0;
    uint64_t iv = 0;
    while (i < j) {
      int hv = hexval(s[i]);
      if (hv < 0) break;
      iv = iv * 16u + (uint64_t)hv;
      any = 1;
      i++;
    }
    if (i < j && s[i] == '.') {
      isfloat = 1;
      i++;
      while (i < j && hexval(s[i]) >= 0) { any = 1; i++; }
    }
    if (!any) return 0;
    int exp = 0;
    if (i < j && (s[i] == 'p' || s[i] == 'P')) {
      isfloat = 1;
      i++;
      int esign = 1;
      if (i < j && (s[i] == '+' || s[i] == '-')) { if (s[i] == '-') esign = -1; i++; }
      if (i >= j || !isdigit((unsigned char)s[i])) return 0;
      while (i < j && isdigit((unsigned char)s[i])) { exp = exp * 10 + (s[i] - '0'); if (exp > 100000) exp = 100000; i++; }
      exp *= esign;
    }
    if (i != j) return 0;
    if (!isfloat) {
      if (neg) iv = (uint64_t)0 - iv;
      out->tt = TV_INT;
      out->u.i = (int64_t)iv;
      return 1;
    }
    /* parse hex float manually */
    i = start;
    double mant = 0.0;
    while (i < j && hexval(s[i]) >= 0) { mant = mant * 16.0 + hexval(s[i]); i++; }
    if (i < j && s[i] == '.') {
      i++;
      double scale = 1.0 / 16.0;
      while (i < j && hexval(s[i]) >= 0) { mant += hexval(s[i]) * scale; scale /= 16.0; i++; }
    }
    if (i < j && (s[i] == 'p' || s[i] == 'P')) {
      i++;
      int esign = 1;
      if (i < j && (s[i] == '+' || s[i] == '-')) { if (s[i] == '-') esign = -1; i++; }
      while (i < j && isdigit((unsigned char)s[i])) i++;
      (void)esign;
    }
    double v = mant * pow(2.0, (double)exp);
    out->tt = TV_NUM;
    out->u.n = neg ? -v : v;
    return 1;
  }
  /* decimal */
  size_t k = i;
  int digits = 0;
  while (k < j && isdigit((unsigned char)s[k])) { k++; digits++; }
  int isfloat = 0;
  if (k < j && s[k] == '.') {
    isfloat = 1;
    k++;
    while (k < j && isdigit((unsigned char)s[k])) { k++; digits++; }
  }
  if (!digits) return 0;
  (void)digits;
  if (k < j && (s[k] == 'e' || s[k] == 'E')) {
    isfloat = 1;
    k++;
    if (k < j && (s[k] == '+' || s[k] == '-')) k++;
    if (k >= j || !isdigit((unsigned char)s[k])) return 0;
    while (k < j && isdigit((unsigned char)s[k])) k++;
  }
  if (k != j) return 0;
  if (!isfloat) {
    uint64_t acc = 0;
    int overflow = 0;
    for (size_t p = i; p < j; p++) {
      unsigned d = (unsigned)(s[p] - '0');
      if (acc > (UINT64_MAX - d) / 10u) { overflow = 1; break; }
      acc = acc * 10u + d;
    }
    if (!overflow) {
      if (!neg && acc <= (uint64_t)INT64_MAX_V) {
        out->tt = TV_INT;
        out->u.i = (int64_t)acc;
        return 1;
      }
      if (neg && acc <= (uint64_t)INT64_MAX_V + 1u) {
        out->tt = TV_INT;
        out->u.i = (acc == (uint64_t)INT64_MAX_V + 1u) ? INT64_MIN_V : -(int64_t)acc;
        return 1;
      }
    }
  }
  /* Fast path for a plain decimal with at most 15 fractional digits and a
   * mantissa below 2^53: both operands of the division are exact doubles, so
   * the IEEE quotient is the correctly rounded value. This is the shape of
   * nearly every number a Scratch project stores in a list or variable, and
   * it avoids the CRT's strtod, which costs about a microsecond per call. */
  {
    uint64_t mant = 0;
    int frac = 0;
    int seen_dot = 0;
    int ok = 1;
    for (size_t p = i; p < j; p++) {
      char ch = s[p];
      if (ch == '.') { seen_dot = 1; continue; }
      if (ch == 'e' || ch == 'E') { ok = 0; break; }
      unsigned d = (unsigned)(ch - '0');
      if (mant > (UINT64_MAX - d) / 10u) { ok = 0; break; }
      mant = mant * 10u + d;
      if (seen_dot) frac++;
    }
    if (ok && frac <= 15 && mant <= 9007199254740992ULL) {
      static const double pow10[16] = {
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15
      };
      double v = (double)mant / pow10[frac];
      out->tt = TV_NUM;
      out->u.n = neg ? -v : v;
      return 1;
    }
  }
  {
    char stackbuf[128];
    char *tmp = len < sizeof(stackbuf) ? stackbuf : (char *)malloc(len + 1);
    if (!tmp) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    memcpy(tmp, s, len);
    tmp[len] = '\0';
    char *end = NULL;
    double d = strtod(tmp + i - (neg ? 1 : 0), &end);
    /* adjust: we passed the sign in tmp[i-1] */
    if (tmp != stackbuf) free(tmp);
    (void)end;
    out->tt = TV_NUM;
    out->u.n = d;
    return 1;
  }
}

int v_tonumber(TValue v, TValue *out) {
  if (v.tt == TV_INT || v.tt == TV_NUM) { *out = v; return 1; }
  if (v.tt == TV_STR) return lua_str2num(vstr(v)->data, vstr(v)->len, out);
  return 0;
}

int v_tointeger(TValue v, int64_t *out) {
  if (v.tt == TV_INT) { *out = v.u.i; return 1; }
  if (v.tt == TV_NUM) return flt_to_int(v.u.n, out);
  if (v.tt == TV_STR) {
    TValue n;
    if (!lua_str2num(vstr(v)->data, vstr(v)->len, &n)) return 0;
    return v_tointeger(n, out);
  }
  return 0;
}

double v_tonum_force(TValue v) {
  if (v.tt == TV_INT) return (double)v.u.i;
  if (v.tt == TV_NUM) return v.u.n;
  return 0.0;
}

/* ---------------- number formatting ---------------- */

TString *v_num2str(VM *vm, TValue v) {
  char buf[64];
  if (v.tt == TV_INT) {
    snprintf(buf, sizeof(buf), "%lld", (long long)v.u.i);
  } else {
    double d = v.u.n;
    /* NaN goes through the same conversion as every other float: the sign of a
     * NaN is visible in printf, and reference Lua prints it the same way. */
    if (isinf(d)) {
      snprintf(buf, sizeof(buf), "%s", d < 0 ? "-inf" : "inf");
    } else {
      snprintf(buf, sizeof(buf), "%.14g", d);
      if (isfinite(d)) {
        int hasdot = 0;
        for (char *p = buf; *p; p++)
          if (*p == '.' || *p == 'e' || *p == 'E') { hasdot = 1; break; }
        if (!hasdot) strcat(buf, ".0");
      }
    }
  }
  return ts_newz(vm, buf);
}

TString *v_num2str_raw(VM *vm, TValue v) {
  char buf[64];
  if (v.tt == TV_INT) {
    snprintf(buf, sizeof(buf), "%lld", (long long)v.u.i);
  } else {
    double d = v.u.n;
    if (isinf(d)) snprintf(buf, sizeof(buf), "%s", d < 0 ? "-inf" : "inf");
    else snprintf(buf, sizeof(buf), "%.14g", d);
  }
  return ts_newz(vm, buf);
}

/* ---------------- metatables ---------------- */

TValue v_getmetatable(lua_State *L, TValue v) {
  if (v.tt == TV_TABLE) return vtable(v)->meta;
  if (v.tt == TV_USERDATA) return ((Userdata *)v.u.gc)->meta;
  if (v.tt == TV_STR) return L->vm->stringmeta ? tv_table(L->vm->stringmeta) : tv_nil();
  return tv_nil();
}

TValue v_metamethod(lua_State *L, TValue v, const char *name) {
  TValue mt = v_getmetatable(L, v);
  if (!ttistable(mt)) return tv_nil();
  TString *s = ts_newz(L->vm, name);
  return table_get(vtable(mt), tv_str(s));
}

Table *v_metatable_table(lua_State *L, TValue v) {
  TValue mt = v_getmetatable(L, v);
  return ttistable(mt) ? vtable(mt) : NULL;
}

/* ---------------- errors ---------------- */

l_noret lua_typeerror(lua_State *L, TValue v, const char *op, const char *desc) {
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "attempt to %s a %s value", op, v_typename(v));
  if (desc && *desc) buf_addf(&b, " (%s)", desc);
  lua_error_msg(L, buf_cstr(&b));
}

/* ---------------- indexing ---------------- */

static TValue call_meta1(lua_State *L, TValue fn, TValue a, TValue b, int nargs) {
  if (fn.tt == TV_LCLOSURE) {
    TValue args[2] = {a, b};
    TValue r;
    vm_call_lua(L, vcl(fn), args, nargs, &r, 1);
    return r;
  }
  int base = L->tstop;
  lua_ts_push(L, a);
  if (nargs > 1) lua_ts_push(L, b);
  lua_call_at(L, fn, base, nargs);
  TValue r = (L->tstop > base) ? L->ts[base] : tv_nil();
  lua_pop_to(L, base);
  return r;
}

TValue v_getindex(lua_State *L, TValue t, TValue key, const char *desc) {
  for (int loop = 0; loop < 200; loop++) {
    if (t.tt == TV_TABLE) {
      TValue raw = table_get(vtable(t), key);
      if (!ttisnil(raw)) return raw;
      TValue mt = vtable(t)->meta;
      if (!ttistable(mt)) return tv_nil();
      TValue idx = table_get(vtable(mt), tv_str(L->vm->mm_index));
      if (ttisnil(idx)) return tv_nil();
      if (ttisfunction(idx)) return call_meta1(L, idx, t, key, 2);
      t = idx;
    } else {
      TValue mt = v_getmetatable(L, t);
      if (!ttistable(mt)) lua_typeerror(L, t, "index", desc);
      TValue idx = table_get(vtable(mt), tv_str(L->vm->mm_index));
      if (ttisnil(idx)) {
        if (t.tt == TV_STR) return tv_nil();
        lua_typeerror(L, t, "index", desc);
      }
      if (ttisfunction(idx)) return call_meta1(L, idx, t, key, 2);
      t = idx;
    }
  }
  lua_runerror(L, "'__index' chain too long; possible loop");
}

void v_setindex(lua_State *L, TValue t, TValue key, TValue val, const char *desc) {
  for (int loop = 0; loop < 200; loop++) {
    if (t.tt == TV_TABLE) {
      Table *tab = vtable(t);
      TValue raw = table_get(tab, key);
      TValue mt = tab->meta;
      if (ttisnil(raw) && ttistable(mt)) {
        TValue idx = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__newindex")));
        if (!ttisnil(idx)) {
          if (ttisfunction(idx)) {
            int base = L->tstop;
            lua_ts_push(L, t);
            lua_ts_push(L, key);
            lua_ts_push(L, val);
            lua_call_at(L, idx, base, 3);
            lua_pop_to(L, base);
            return;
          }
          t = idx;
          continue;
        }
      }
      table_set(L, tab, key, val);
      return;
    }
    TValue mt = v_getmetatable(L, t);
    if (!ttistable(mt)) lua_typeerror(L, t, "index", desc);
    TValue idx = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__newindex")));
    if (ttisnil(idx)) lua_typeerror(L, t, "index", desc);
    if (ttisfunction(idx)) {
      int base = L->tstop;
      lua_ts_push(L, t);
      lua_ts_push(L, key);
      lua_ts_push(L, val);
      lua_call_at(L, idx, base, 3);
      lua_pop_to(L, base);
      return;
    }
    t = idx;
  }
  lua_runerror(L, "'__newindex' chain too long; possible loop");
}

TValue v_getfield(lua_State *L, TValue t, const char *field, const char *desc) {
  TString *s = ts_newz(L->vm, field);
  return v_getindex(L, t, tv_str(s), desc);
}

void v_setfield(lua_State *L, TValue t, const char *field, TValue val) {
  TString *s = ts_newz(L->vm, field);
  v_setindex(L, t, tv_str(s), val, NULL);
}

/* ---------------- calls ---------------- */

void v_call(lua_State *L, TValue fn, TValue *args, int nargs, int base, const char *desc) {
  (void)args;
  if (ttisfunction(fn)) {
    lua_call_at(L, fn, base, nargs);
    return;
  }
  TValue mt = v_getmetatable(L, fn);
  if (ttistable(mt)) {
    TValue mm = table_get(vtable(mt), tv_str(ts_newz(L->vm, "__call")));
    if (ttisfunction(mm)) {
      lua_ts_reserve(L, 1);
      memmove(L->ts + base + 1, L->ts + base, (size_t)nargs * sizeof(TValue));
      L->ts[base] = fn;
      L->tstop = base + nargs + 1;
      lua_call_at(L, mm, base, nargs + 1);
      return;
    }
  }
  Buf b;
  buf_init(&b, L->vm);
  buf_addf(&b, "attempt to call a %s value", v_typename(fn));
  if (desc && *desc) buf_addf(&b, " (%s)", desc);
  lua_error_msg(L, buf_cstr(&b));
}

/* ---------------- arithmetic ---------------- */

static int64_t wrap_add(int64_t a, int64_t b) { return (int64_t)((uint64_t)a + (uint64_t)b); }
static int64_t wrap_sub(int64_t a, int64_t b) { return (int64_t)((uint64_t)a - (uint64_t)b); }
static int64_t wrap_mul(int64_t a, int64_t b) { return (int64_t)((uint64_t)a * (uint64_t)b); }

static int to_int64_arith(TValue v, int64_t *out) {
  TValue n;
  if (!v_tonumber(v, &n)) return 0;
  if (n.tt == TV_INT) { *out = n.u.i; return 1; }
  return flt_to_int(n.u.n, out);
}

/* The name Lua uses for an arithmetic operator in its messages. */
static const char *arith_opname(int op) {
  switch (op) {
    case AR_ADD: return "add";
    case AR_SUB: return "sub";
    case AR_MUL: return "mul";
    case AR_DIV: return "div";
    case AR_IDIV: return "idiv";
    case AR_MOD: return "mod";
    case AR_POW: return "pow";
    default: return NULL;
  }
}

/* Raised when both operands are numbers but one is a float without an integer
 * representation, which is what a bitwise operator needs. */
static l_noret lua_intrepr_error(lua_State *L, TValue v, const char *desc) {
  Buf b;
  buf_init(&b, L->vm);
  int has = desc && *desc;
  buf_addf(&b, "number%s%s%s has no integer representation",
           has ? " (" : "", has ? desc : "", has ? ")" : "");
  lua_error_msg(L, buf_cstr(&b));
}

static const char *metaname(int op) {
  switch (op) {
    case AR_ADD: return "__add";
    case AR_SUB: return "__sub";
    case AR_MUL: return "__mul";
    case AR_DIV: return "__div";
    case AR_IDIV: return "__idiv";
    case AR_MOD: return "__mod";
    case AR_POW: return "__pow";
    case AR_UNM: return "__unm";
    case AR_BAND: return "__band";
    case AR_BOR: return "__bor";
    case AR_BXOR: return "__bxor";
    case AR_SHL: return "__shl";
    case AR_SHR: return "__shr";
    case AR_BNOT: return "__bnot";
  }
  return "?";
}

static TValue try_arith_meta(lua_State *L, int op, TValue a, TValue b, int unary) {
  TValue mm = v_metamethod(L, a, metaname(op));
  if (ttisnil(mm)) mm = v_metamethod(L, b, metaname(op));
  if (ttisfunction(mm)) {
    if (unary) return call_meta1(L, mm, a, b, 1);
    return call_meta1(L, mm, a, b, 2);
  }
  return tv_nil();
}

static int has_meta(lua_State *L, TValue a, TValue b, const char *name) {
  if (!ttisnil(v_metamethod(L, a, name))) return 1;
  if (!ttisnil(v_metamethod(L, b, name))) return 1;
  return 0;
}

TValue v_unm(lua_State *L, TValue a, const char *da) {
  TValue n;
  if (v_tonumber(a, &n)) {
    if (n.tt == TV_INT) return tv_int((int64_t)((uint64_t)0 - (uint64_t)n.u.i));
    return tv_num(-n.u.n);
  }
  if (has_meta(L, a, a, "__unm")) return try_arith_meta(L, AR_UNM, a, a, 1);
  lua_typeerror(L, a, "perform arithmetic on", da);
}

TValue v_bnot(lua_State *L, TValue a, const char *da) {
  int64_t i;
  if (to_int64_arith(a, &i)) return tv_int(~i);
  if (has_meta(L, a, a, "__bnot")) return try_arith_meta(L, AR_BNOT, a, a, 1);
  if (a.tt == TV_NUM || a.tt == TV_INT) lua_intrepr_error(L, a, da);
  lua_typeerror(L, a, "perform bitwise operation on", da);
}

TValue v_arith(lua_State *L, int op, TValue a, TValue b, const char *da, const char *db) {
  TValue na, nb;
  int an = v_tonumber(a, &na);
  int bn = v_tonumber(b, &nb);

  if (op == AR_BAND || op == AR_BOR || op == AR_BXOR || op == AR_SHL || op == AR_SHR) {
    int64_t ia = 0, ib = 0;
    int ba = 0, bb = 0;
    if (a.tt == TV_INT) { ia = a.u.i; ba = 1; }
    else if (a.tt == TV_NUM) ba = flt_to_int(a.u.n, &ia);
    if (b.tt == TV_INT) { ib = b.u.i; bb = 1; }
    else if (b.tt == TV_NUM) bb = flt_to_int(b.u.n, &ib);
    if (ba && bb) {
      switch (op) {
        case AR_BAND: return tv_int(ia & ib);
        case AR_BOR: return tv_int(ia | ib);
        case AR_BXOR: return tv_int(ia ^ ib);
        case AR_SHL: {
          uint64_t x = (uint64_t)ia;
          int64_t sh = ib;
          if (sh < 0) {
            if (sh <= -64) return tv_int(0);
            return tv_int((int64_t)(x >> (unsigned)(-sh)));
          }
          if (sh >= 64) return tv_int(0);
          return tv_int((int64_t)(x << (unsigned)sh));
        }
        case AR_SHR: {
          uint64_t x = (uint64_t)ia;
          int64_t sh = ib;
          if (sh < 0) {
            if (sh <= -64) return tv_int(0);
            return tv_int((int64_t)(x << (unsigned)(-sh)));
          }
          if (sh >= 64) return tv_int(0);
          return tv_int((int64_t)(x >> (unsigned)sh));
        }
      }
    }
    if (has_meta(L, a, b, metaname(op)))
      return try_arith_meta(L, op, a, b, 0);
    /* Report the operand that is not an integer, not the one that is not a
     * number: a string coerces to a number but never to a bitwise operand. A
     * float operand is a number that has no integer representation. */
    TValue bad = ba ? b : a;
    char desc[96];
    const char *bd = ba ? vm_reg_desc(L, L->arith_rb, desc, sizeof(desc))
                        : vm_reg_desc(L, L->arith_ra, desc, sizeof(desc));
    if (bad.tt == TV_NUM || bad.tt == TV_INT) lua_intrepr_error(L, bad, bd);
    lua_typeerror(L, bad, "perform bitwise operation on", bd);
  }

  if (an && bn) {
    if (na.tt == TV_INT && nb.tt == TV_INT && op != AR_DIV && op != AR_POW) {
      int64_t x = na.u.i, y = nb.u.i;
      switch (op) {
        case AR_ADD: return tv_int(wrap_add(x, y));
        case AR_SUB: return tv_int(wrap_sub(x, y));
        case AR_MUL: return tv_int(wrap_mul(x, y));
        case AR_IDIV:
          if (y == 0) lua_runerror(L, "attempt to divide by zero");
          if (y == -1) return tv_int((int64_t)((uint64_t)0 - (uint64_t)x));
          else {
            int64_t q = x / y;
            int64_t r = x % y;
            if (r != 0 && ((r < 0) != (y < 0))) q--;
            return tv_int(q);
          }
        case AR_MOD:
          if (y == 0) lua_runerror(L, "attempt to perform 'n%%0'");
          if (y == -1) return tv_int(0);
          else {
            int64_t r = x % y;
            if (r != 0 && ((r < 0) != (y < 0))) r += y;
            return tv_int(r);
          }
      }
    }
    double x = (na.tt == TV_INT) ? (double)na.u.i : na.u.n;
    double y = (nb.tt == TV_INT) ? (double)nb.u.i : nb.u.n;
    switch (op) {
      case AR_ADD: return tv_num(x + y);
      case AR_SUB: return tv_num(x - y);
      case AR_MUL: return tv_num(x * y);
      case AR_DIV: return tv_num(x / y);
      case AR_POW: return tv_num(pow(x, y));
      case AR_IDIV: return tv_num(floor(x / y));
      case AR_MOD: {
        double m = fmod(x, y);
        if (m != 0 && ((m < 0) != (y < 0))) m += y;
        return tv_num(m);
      }
    }
  }
  if (has_meta(L, a, b, metaname(op)))
    return try_arith_meta(L, op, a, b, 0);
  /* A string operand reaches this point only when it is not a number, which is
   * the case Lua's string library reports by naming both operand types. */
  if (a.tt == TV_STR || b.tt == TV_STR) {
    const char *opname = arith_opname(op);
    if (opname) lua_runerror(L, "attempt to %s a '%s' with a '%s'", opname,
                             v_typename(a), v_typename(b));
  }
  TValue bad = an ? b : a;
  char desc[96];
  const char *bd = an ? vm_reg_desc(L, L->arith_rb, desc, sizeof(desc))
                      : vm_reg_desc(L, L->arith_ra, desc, sizeof(desc));
  lua_typeerror(L, bad, "perform arithmetic on", bd);
}

/* ---------------- concat ---------------- */

TValue v_concat(lua_State *L, TValue a, TValue b, const char *da, const char *db) {
  int astr = (a.tt == TV_STR || a.tt == TV_INT || a.tt == TV_NUM);
  int bstr = (b.tt == TV_STR || b.tt == TV_INT || b.tt == TV_NUM);
  if (astr && bstr) {
    TString *sa = (a.tt == TV_STR) ? vstr(a) : v_num2str(L->vm, a);
    TString *sb = (b.tt == TV_STR) ? vstr(b) : v_num2str(L->vm, b);
    return tv_str(ts_cat(L->vm, sa, sb));
  }
  TValue mm = v_metamethod(L, a, "__concat");
  if (ttisnil(mm)) mm = v_metamethod(L, b, "__concat");
  if (ttisfunction(mm)) return call_meta1(L, mm, a, b, 2);
  TValue bad = astr ? b : a;
  const char *bd = astr ? db : da;
  lua_typeerror(L, bad, "concatenate", bd);
}

/* ---------------- comparison ---------------- */

static int cmp_int_float(int64_t i, double f, int *eq) {
  /* returns -1,0,1 for i <=> f; *eq set if equal */
  *eq = 0;
  if (isnan(f)) return 0;
  if (f >= 9223372036854775808.0) return -1;
  if (f < -9223372036854775808.0) return 1;
  int64_t fi = (int64_t)f;
  if (i < fi) return -1;
  if (i > fi) return 1;
  double di = (double)i;
  if (di < f) return -1;
  if (di > f) return 1;
  *eq = 1;
  return 0;
}

static int num_lt(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i < b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n < b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return cmp_int_float(a.u.i, b.u.n, &eq) < 0;
  }
  int eq;
  return cmp_int_float(b.u.i, a.u.n, &eq) > 0;
}

static int num_le(TValue a, TValue b) {
  if (a.tt == TV_INT && b.tt == TV_INT) return a.u.i <= b.u.i;
  if (a.tt == TV_NUM && b.tt == TV_NUM) return a.u.n <= b.u.n;
  if (a.tt == TV_INT) {
    int eq;
    return cmp_int_float(a.u.i, b.u.n, &eq) <= 0;
  }
  int eq;
  return cmp_int_float(b.u.i, a.u.n, &eq) >= 0;
}

static int str_cmp(TString *a, TString *b) {
  size_t n = a->len < b->len ? a->len : b->len;
  int c = n ? memcmp(a->data, b->data, n) : 0;
  if (c) return c < 0 ? -1 : 1;
  if (a->len == b->len) return 0;
  return a->len < b->len ? -1 : 1;
}

static l_noret compare_error(lua_State *L, TValue a, TValue b) {
  Buf buf;
  buf_init(&buf, L->vm);
  if (a.tt == b.tt)
    buf_addf(&buf, "attempt to compare two %s values", v_typename(a));
  else
    buf_addf(&buf, "attempt to compare %s with %s", v_typename(a), v_typename(b));
  lua_error_msg(L, buf_cstr(&buf));
}

int v_lessthan(lua_State *L, TValue a, TValue b, int eq, const char *da, const char *db) {
  (void)da; (void)db;
  if (a.tt == TV_INT || a.tt == TV_NUM) {
    if (b.tt == TV_INT || b.tt == TV_NUM)
      return eq ? num_le(a, b) : num_lt(a, b);
    compare_error(L, a, b);
  }
  if (a.tt == TV_STR && b.tt == TV_STR) {
    int c = str_cmp(vstr(a), vstr(b));
    return eq ? c <= 0 : c < 0;
  }
  const char *name = eq ? "__le" : "__lt";
  TValue mm = v_metamethod(L, a, name);
  if (ttisnil(mm)) mm = v_metamethod(L, b, name);
  if (ttisfunction(mm)) {
    TValue r = call_meta1(L, mm, a, b, 2);
    return truthy(r);
  }
  if (eq) {
    TValue lm = v_metamethod(L, b, "__lt");
    if (ttisnil(lm)) lm = v_metamethod(L, a, "__lt");
    if (ttisfunction(lm)) {
      TValue r = call_meta1(L, lm, b, a, 2);
      return !truthy(r);
    }
  }
  compare_error(L, a, b);
}

int v_equal(lua_State *L, TValue a, TValue b) {
  if (raw_equal(a, b)) return 1;
  int both_tables = (a.tt == TV_TABLE && b.tt == TV_TABLE);
  int both_ud = (a.tt == TV_USERDATA && b.tt == TV_USERDATA);
  if (!both_tables && !both_ud) return 0;
  TValue mm = v_metamethod(L, a, "__eq");
  if (ttisnil(mm)) mm = v_metamethod(L, b, "__eq");
  if (!ttisfunction(mm)) return 0;
  TValue r = call_meta1(L, mm, a, b, 2);
  return truthy(r);
}

/* ---------------- length / tostring ---------------- */

TValue v_len(lua_State *L, TValue v, const char *desc) {
  if (v.tt == TV_STR) return tv_int((int64_t)vstr(v)->len);
  if (v.tt == TV_TABLE) {
    TValue mm = v_metamethod(L, v, "__len");
    if (!ttisnil(mm)) {
      if (!ttisfunction(mm)) lua_runerror(L, "attempt to get length of a %s value", v_typename(v));
      return call_meta1(L, mm, v, tv_nil(), 1);
    }
    return tv_int(table_len(vtable(v)));
  }
  TValue mm = v_metamethod(L, v, "__len");
  if (ttisfunction(mm)) return call_meta1(L, mm, v, tv_nil(), 1);
  lua_typeerror(L, v, "get length of", desc);
}

TString *v_tostring(lua_State *L, TValue v) {
  switch (v.tt) {
    case TV_NIL: return ts_newz(L->vm, "nil");
    case TV_BOOL: return ts_newz(L->vm, v.u.b ? "true" : "false");
    case TV_INT: case TV_NUM: return v_num2str(L->vm, v);
    case TV_STR: return vstr(v);
    default: break;
  }
  TValue mm = v_metamethod(L, v, "__tostring");
  if (!ttisnil(mm)) {
    if (!ttisfunction(mm)) lua_runerror(L, "'__tostring' must return a string");
    TValue r = call_meta1(L, mm, v, tv_nil(), 1);
    if (r.tt != TV_STR) lua_runerror(L, "'__tostring' must return a string");
    return vstr(r);
  }
  char buf[64];
  snprintf(buf, sizeof(buf), "%s: %p", v_typename(v), v.u.gc);
  return ts_newz(L->vm, buf);
}

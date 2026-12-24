/* lib_fast_target.c - native fast paths for the scratch target methods.
 *
 * The stdlib is plain Lua and runs unchanged on stock Lua 5.4.  When it runs
 * on this engine, lua_open_base installs a `__s2l_fast` table of C closures
 * and scratch.lua binds them over the Lua implementations.  The C versions
 * must produce exactly the same values as the Lua ones: the trace oracle
 * compares frames byte for byte.
 */
#include "lib_fast.h"

#include <stdlib.h>

/* Field slots for the per-table node cache.  Each table kind keeps its own
 * cache, so a slot only has to be unique within the table it is used on. */
enum {
  SLOT_STATE = 0,
  SLOT_X, SLOT_Y, SLOT_PEN, SLOT_RUNTIME, SLOT_IS_STAGE, SLOT_PEN_DOWN,
  SLOT_FENCE_VERSION, SLOT_APPEARANCE_VERSION, SLOT_FENCE_SW, SLOT_FENCE_SH,
  SLOT_FENCE_A, SLOT_FENCE_B, SLOT_FENCE_C, SLOT_FENCE_D,
  SLOT_PEN_FX_X, SLOT_PEN_FX, SLOT_PEN_FY_Y, SLOT_PEN_FY,
  SLOT_PEN_TRACE, SLOT_PEN_STORE, SLOT_PEN_COUNT, SLOT_PEN_HASH,
  SLOT_PEN_FLAT, SLOT_PEN_N, SLOT_PEN_SEGMENTS,
  SLOT_DOWN, SLOT_DOWN_X, SLOT_DOWN_Y, SLOT_DECIMAL, SLOT_SIZE, SLOT_TRANSPARENCY,
  SLOT_COLOR, SLOT_SATURATION, SLOT_BRIGHTNESS, SLOT_SHADE, SLOT_R, SLOT_G, SLOT_B,
  SLOT_LAST_COLOR, SLOT_FAST_CACHE, SLOT_FAST_CACHE_COUNT,
  SLOT_FENCING, SLOT_STAGE_WIDTH, SLOT_STAGE_HEIGHT,
  SLOT_COUNT
};

typedef struct fast_fields {
  Table *table;
  TableNode *nodes;
  int32_t nnode;
  int32_t nused;
  int32_t lastfree;
  TableNode *slot[SLOT_COUNT];
} fast_fields;

enum { FF_OBJ = 0, FF_STATE, FF_CONFIG, FF_RUNTIME, FF_PEN, FF_COUNT };

/* Resolve `k` in `t` through the cache.  The table's node array is checked
 * for a rebuild, and the cached node for its key because inserting another
 * key can move a node inside the same array. */
static __attribute__((noinline)) void ff_reset(fast_fields *ff, Table *t) {
  ff->table = t;
  ff->nodes = t->node;
  ff->nnode = t->nnode;
  ff->nused = t->nused;
  ff->lastfree = t->lastfree;
  memset(ff->slot, 0, sizeof(ff->slot));
}

static __attribute__((noinline)) TableNode *ff_lookup(fast_fields *ff, Table *t, TString *k,
                                                      int slot) {
  TableNode *n = table_find_node(t, tv_str(k), ts_hash_fast(k));
  ff->slot[slot] = n;
  return n;
}

SLC_INLINE TableNode *ff_node(fast_fields *ff, Table *t, TString *k, int slot) {
  if (__builtin_expect(ff->table != t || ff->nodes != t->node || ff->nnode != t->nnode ||
                       ff->nused != t->nused || ff->lastfree != t->lastfree, 0))
    ff_reset(ff, t);
  TableNode *n = ff->slot[slot];
  if (__builtin_expect(n != NULL && n->key.tt == TV_STR && (TString *)n->key.u.gc == k, 1))
    return n;
  return ff_lookup(ff, t, k, slot);
}

SLC_INLINE TValue ff_get(fast_fields *ff, Table *t, TString *k, int slot) {
  TableNode *n = ff_node(ff, t, k, slot);
  return n != NULL ? n->value : tv_nil();
}

static __attribute__((noinline)) void ff_insert(lua_State *L, fast_fields *ff, Table *t,
                                                TString *k, TValue v) {
  ff->table = NULL;
  table_set(L, t, tv_str(k), v);
}

SLC_INLINE void ff_set(lua_State *L, fast_fields *ff, Table *t, TString *k, int slot,
                       TValue v) {
  TableNode *n = ff_node(ff, t, k, slot);
  if (__builtin_expect(n != NULL && !ttisnil(n->value), 1)) {
    n->value = v;
    if (v.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
    return;
  }
  ff_insert(L, ff, t, k, v);
}

/* The helpers below skip the per-field cache metadata check when the caller
 * has already verified `t` and no operation since could have rebuilt its node
 * array or moved a node.  Inserting a key changes nused/lastfree, so a ready
 * cache's slot pointers stay valid and need no per-field key check. */
SLC_INLINE int ff_ready(const fast_fields *ff, const Table *t) {
  return ff->table == t && ff->nodes == t->node && ff->nnode == t->nnode &&
         ff->nused == t->nused && ff->lastfree == t->lastfree;
}

SLC_INLINE TableNode *ff_hit(const fast_fields *ff, int slot) {
  return ff->slot[slot];
}

static __attribute__((noinline)) TValue ff_get_slow(fast_fields *ff, Table *t, TString *k,
                                                    int slot) {
  return ff_get(ff, t, k, slot);
}

static __attribute__((noinline)) void ff_set_slow(lua_State *L, fast_fields *ff, Table *t,
                                                  TString *k, int slot, TValue v) {
  ff_set(L, ff, t, k, slot, v);
}

SLC_INLINE TValue ff_get_r(fast_fields *ff, Table *t, TString *k, int slot, int ready) {
  if (__builtin_expect(ready, 1)) {
    TableNode *n = ff_hit(ff, slot);
    if (__builtin_expect(n != NULL, 1)) return n->value;
  }
  return ff_get_slow(ff, t, k, slot);
}

SLC_INLINE void ff_set_r(lua_State *L, fast_fields *ff, Table *t, TString *k, int slot,
                         TValue v, int *ready) {
  if (__builtin_expect(*ready, 1)) {
    TableNode *n = ff_hit(ff, slot);
    if (__builtin_expect(n != NULL && !ttisnil(n->value), 1)) {
      n->value = v;
      if (v.tt >= TV_STR) t->gc.pad |= TABLE_GC_HASH;
      return;
    }
  }
  ff_set_slow(L, ff, t, k, slot, v);
  *ready = 0;
}

typedef struct fast_state {
  TString *k_state, *k_x, *k_y, *k_pen, *k_pen_down, *k_is_stage, *k_runtime;
  TString *k_pen_count, *k_pen_hash, *k_pen_flat, *k_pen_n, *k_pen_segments;
  TString *k_pen_store, *k_pen_trace;
  TString *k_down, *k_color, *k_saturation, *k_brightness, *k_transparency;
  TString *k_shade, *k_size, *k_r, *k_g, *k_b, *k_decimal, *k_last_color;
  TString *k_fast_cache, *k_fast_cache_count, *k_down_x, *k_down_y;
  TString *k_fence_version, *k_appearance_version, *k_fence_sw, *k_fence_sh;
  TString *k_fence_a, *k_fence_b, *k_fence_c, *k_fence_d;
  TString *k_pen_fx_x, *k_pen_fx, *k_pen_fy_y, *k_pen_fy;
  TString *k_fencing, *k_stage_width, *k_stage_height;
  TString *pen_keys[10];
  Table *fence_state;
  TValue fence_version, fence_sw, fence_sh;
  double fence_a, fence_b, fence_c, fence_d;
  fast_fields ff[FF_COUNT];
} fast_state;

static void fast_state_finalizer(Userdata *ud) {
  free(ud->data);
  ud->data = NULL;
}

static fast_state *fast_state_new(VM *vm) {
  fast_state *fs = (fast_state *)calloc(1, sizeof(fast_state));
  if (fs == NULL) return NULL;
#define KEY(field, name) fs->field = ts_newz(vm, name)
  KEY(k_state, "__state");
  KEY(k_x, "x");
  KEY(k_y, "y");
  KEY(k_pen, "pen");
  KEY(k_pen_down, "_pen_down");
  KEY(k_is_stage, "is_stage");
  KEY(k_runtime, "__runtime");
  KEY(k_pen_count, "pen_count");
  KEY(k_pen_hash, "pen_hash");
  KEY(k_pen_flat, "pen_flat");
  KEY(k_pen_n, "pen_n");
  KEY(k_pen_segments, "pen_segments");
  KEY(k_pen_store, "pen_store");
  KEY(k_pen_trace, "pen_trace");
  KEY(k_down, "down");
  KEY(k_color, "color");
  KEY(k_saturation, "saturation");
  KEY(k_brightness, "brightness");
  KEY(k_transparency, "transparency");
  KEY(k_shade, "shade");
  KEY(k_size, "size");
  KEY(k_r, "r");
  KEY(k_g, "g");
  KEY(k_b, "b");
  KEY(k_decimal, "_decimal");
  KEY(k_last_color, "_last_color");
  KEY(k_fast_cache, "_fast_cache");
  KEY(k_fast_cache_count, "_fast_cache_count");
  KEY(k_down_x, "down_x");
  KEY(k_down_y, "down_y");
  KEY(k_fence_version, "_fence_version");
  KEY(k_appearance_version, "_appearance_version");
  KEY(k_fence_sw, "_fence_sw");
  KEY(k_fence_sh, "_fence_sh");
  KEY(k_fence_a, "_fence_a");
  KEY(k_fence_b, "_fence_b");
  KEY(k_fence_c, "_fence_c");
  KEY(k_fence_d, "_fence_d");
  KEY(k_pen_fx_x, "_pen_fx_x");
  KEY(k_pen_fx, "_pen_fx");
  KEY(k_pen_fy_y, "_pen_fy_y");
  KEY(k_pen_fy, "_pen_fy");
  KEY(k_fencing, "fencing");
  KEY(k_stage_width, "stage_width");
  KEY(k_stage_height, "stage_height");
#undef KEY
  fs->pen_keys[0] = fs->k_color;
  fs->pen_keys[1] = fs->k_saturation;
  fs->pen_keys[2] = fs->k_brightness;
  fs->pen_keys[3] = fs->k_transparency;
  fs->pen_keys[4] = fs->k_shade;
  fs->pen_keys[5] = fs->k_r;
  fs->pen_keys[6] = fs->k_g;
  fs->pen_keys[7] = fs->k_b;
  fs->pen_keys[8] = fs->k_decimal;
  fs->pen_keys[9] = fs->k_last_color;
  return fs;
}

static fast_state *fast_state_of(CClosure *c) {
  return (fast_state *)((Userdata *)c->up[1].u.gc)->data;
}

SLC_INLINE Table *fast_state_obj(fast_state *fs, TValue obj) {
  if (obj.tt != TV_TABLE) return NULL;
  Table *t = vtable(obj);
  fast_fields *of = &fs->ff[FF_OBJ];
  TValue st = ff_get_r(of, t, fs->k_state, SLOT_STATE, ff_ready(of, t));
  return st.tt == TV_TABLE ? vtable(st) : NULL;
}

static __attribute__((noinline)) int fast_fallback(lua_State *L, CClosure *c, TValue *args,
                                                   int nargs) {
  TValue fb = c->up[2];
  int base = L->tstop;
  int oldcstate = L->cstate;
  L->cstate = 1 | ((oldcstate & 1) << 1);
  L->cframes++;
  lua_ts_reserve(L, nargs);
  for (int i = 0; i < nargs; i++) L->ts[base + i] = args[i];
  L->tstop = base + nargs;
  lua_call_at(L, fb, base, nargs);
  L->cframes--;
  L->cstate = oldcstate;
  return L->tstop - base;
}

static __attribute__((noinline)) void fence_cache_fill(fast_state *fs, Table *state, TValue ver,
                                                       TValue sw, TValue sh, int sready,
                                                       double *fa, double *fb, double *fc,
                                                       double *fd) {
  fast_fields *sf = &fs->ff[FF_STATE];
  *fa = tv_double(ff_get_r(sf, state, fs->k_fence_a, SLOT_FENCE_A, sready));
  *fb = tv_double(ff_get_r(sf, state, fs->k_fence_b, SLOT_FENCE_B, sready));
  *fc = tv_double(ff_get_r(sf, state, fs->k_fence_c, SLOT_FENCE_C, sready));
  *fd = tv_double(ff_get_r(sf, state, fs->k_fence_d, SLOT_FENCE_D, sready));
  fs->fence_state = state;
  fs->fence_version = ver;
  fs->fence_sw = sw;
  fs->fence_sh = sh;
  fs->fence_a = *fa;
  fs->fence_b = *fb;
  fs->fence_c = *fc;
  fs->fence_d = *fd;
}

SLC_INLINE int fence_cache_valid(fast_state *fs, Table *config, Table *state, int *fenced,
                                 double *fa, double *fb, double *fc, double *fd, int sready) {
  fast_fields *cf = &fs->ff[FF_CONFIG];
  fast_fields *sf = &fs->ff[FF_STATE];
  int cready = ff_ready(cf, config);
  if (!truthy(ff_get_r(cf, config, fs->k_fencing, SLOT_FENCING, cready))) {
    *fenced = 0;
    *fa = *fb = *fc = *fd = 0.0;
    return 1;
  }
  TValue sw = ff_get_r(cf, config, fs->k_stage_width, SLOT_STAGE_WIDTH, cready);
  TValue sh = ff_get_r(cf, config, fs->k_stage_height, SLOT_STAGE_HEIGHT, cready);
  TValue ver = ff_get_r(sf, state, fs->k_fence_version, SLOT_FENCE_VERSION, sready);
  if (!key_equal_fast(ver, ff_get_r(sf, state, fs->k_appearance_version,
                                     SLOT_APPEARANCE_VERSION, sready)) ||
      !key_equal_fast(ff_get_r(sf, state, fs->k_fence_sw, SLOT_FENCE_SW, sready), sw) ||
      !key_equal_fast(ff_get_r(sf, state, fs->k_fence_sh, SLOT_FENCE_SH, sready), sh))
    return 0;
  *fenced = 1;
  if (fs->fence_state == state && key_equal_fast(fs->fence_version, ver) &&
      key_equal_fast(fs->fence_sw, sw) && key_equal_fast(fs->fence_sh, sh)) {
    *fa = fs->fence_a;
    *fb = fs->fence_b;
    *fc = fs->fence_c;
    *fd = fs->fence_d;
    return 1;
  }
  fence_cache_fill(fs, state, ver, sw, sh, sready, fa, fb, fc, fd);
  return 1;
}

/* Store eight consecutive pen slots starting at n.  The normal flat array
 * has no hash keys, so one capacity reservation matches the repeated
 * table_set growth and writes the slots directly. */
static int pen_flat_put(Table *flat, int64_t n, const TValue *vals) {
  const int64_t max_key = (int64_t)1 << 30;
  if (n < 0 || n > max_key - 8) return 0;
  for (int i = 0; i < 8; i++)
    if (ttisnil(vals[i])) return 0;
  if (n + 8 <= flat->asize) {
    TValue *a = flat->array + n;
    for (int i = 0; i < 8; i++) a[i] = vals[i];
  } else if (flat->asize >= n && flat->nused == 0) {
    int oldcap = flat->acap;
    int need = (int)(n + 8);
    if (need > oldcap) {
      int ncap = oldcap ? oldcap : 4;
      while (ncap < need) ncap *= 2;
      TValue *na = (TValue *)gc_block_alloc((size_t)ncap * sizeof(TValue));
      if (oldcap) memcpy(na, flat->array, (size_t)oldcap * sizeof(TValue));
      for (int i = oldcap; i < ncap; i++) na[i] = tv_nil();
      gc_block_free(flat->array, (size_t)oldcap * sizeof(TValue));
      flat->array = na;
      flat->acap = ncap;
    }
    flat->asize = need;
    TValue *a = flat->array + n;
    for (int i = 0; i < 8; i++) a[i] = vals[i];
  } else {
    return 0;
  }
  for (int i = 0; i < 8; i++) {
    if (vals[i].tt >= TV_STR) {
      flat->gc.pad |= TABLE_GC_ARRAY;
      break;
    }
  }
  return 1;
}

static __attribute__((noinline)) void pen_set_fields_slow(lua_State *L, fast_state *fs,
                                                          Table *pen, const TValue *v9,
                                                          TValue last) {
  fast_fields *pf = &fs->ff[FF_PEN];
  static const int8_t slots[10] = {
    SLOT_COLOR, SLOT_SATURATION, SLOT_BRIGHTNESS, SLOT_TRANSPARENCY, SLOT_SHADE,
    SLOT_R, SLOT_G, SLOT_B, SLOT_DECIMAL, SLOT_LAST_COLOR
  };
  for (int i = 0; i < 9; i++) ff_set(L, pf, pen, fs->pen_keys[i], slots[i], v9[i]);
  ff_set(L, pf, pen, fs->pen_keys[9], slots[9], last);
}

/* Write the nine colour fields and _last_color in one cache validation. */
SLC_INLINE void pen_set_fields(lua_State *L, fast_state *fs, Table *pen, const TValue *v9,
                               TValue last) {
  fast_fields *pf = &fs->ff[FF_PEN];
  static const int8_t slots[10] = {
    SLOT_COLOR, SLOT_SATURATION, SLOT_BRIGHTNESS, SLOT_TRANSPARENCY, SLOT_SHADE,
    SLOT_R, SLOT_G, SLOT_B, SLOT_DECIMAL, SLOT_LAST_COLOR
  };
  if (__builtin_expect(ff_ready(pf, pen), 1)) {
    TableNode *nodes[10];
    int ok = 1;
    for (int i = 0; i < 10; i++) {
      nodes[i] = ff_hit(pf, slots[i]);
      if (__builtin_expect(nodes[i] == NULL, 0)) { ok = 0; break; }
    }
    if (__builtin_expect(ok, 1)) {
      for (int i = 0; i < 9; i++) nodes[i]->value = v9[i];
      nodes[9]->value = last;
      int gc = last.tt >= TV_STR;
      for (int i = 0; i < 9 && !gc; i++) gc = v9[i].tt >= TV_STR;
      if (gc) pen->gc.pad |= TABLE_GC_HASH;
      return;
    }
  }
  pen_set_fields_slow(L, fs, pen, v9, last);
}

static __attribute__((noinline)) void fast_pen_record(lua_State *L, fast_state *fs, Table *state,
                                                      Table *runtime,
                            Table *pen, TValue old_xv, TValue old_yv,
                            TValue new_xv, TValue new_yv, TValue colorv,
                            int sready, int rready, int pready) {
  fast_fields *sf = &fs->ff[FF_STATE];
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  fast_fields *pf = &fs->ff[FF_PEN];
  double old_x = tv_double(old_xv);
  double old_y = tv_double(old_yv);
  double x = tv_double(new_xv);
  double y = tv_double(new_yv);
  ff_set_r(L, rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT,
           num_add(ff_get_r(rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT, rready), tv_int(1)),
           &rready);
  TValue old_fx, old_fy;
  if (key_equal_fast(ff_get_r(sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, sready), old_xv)) {
    old_fx = ff_get_r(sf, state, fs->k_pen_fx, SLOT_PEN_FX, sready);
  } else {
    old_fx = tv_int((int64_t)floor(old_x * 1000.0));
    ff_set_r(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, old_xv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, old_fx, &sready);
  }
  if (key_equal_fast(ff_get_r(sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, sready), old_yv)) {
    old_fy = ff_get_r(sf, state, fs->k_pen_fy, SLOT_PEN_FY, sready);
  } else {
    old_fy = tv_int((int64_t)floor(old_y * 1000.0));
    ff_set_r(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, old_yv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, old_fy, &sready);
  }
  TValue new_fx, new_fy;
  if (key_equal_fast(new_xv, old_xv)) {
    new_fx = old_fx;
  } else {
    new_fx = tv_int((int64_t)floor(x * 1000.0));
    ff_set_r(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, new_xv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, new_fx, &sready);
  }
  if (key_equal_fast(new_yv, old_yv)) {
    new_fy = old_fy;
  } else {
    new_fy = tv_int((int64_t)floor(y * 1000.0));
    ff_set_r(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, new_yv, &sready);
    ff_set_r(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, new_fy, &sready);
  }
  TValue sizev = ff_get_r(pf, pen, fs->k_size, SLOT_SIZE, pready);
  TValue hash;
  if (old_fx.tt == TV_INT && old_fy.tt == TV_INT && new_fx.tt == TV_INT &&
      new_fy.tt == TV_INT && colorv.tt == TV_INT && sizev.tt == TV_INT) {
    int64_t h = (int64_t)((uint64_t)old_fx.u.i + (uint64_t)old_fy.u.i * 7 +
                          (uint64_t)new_fx.u.i * 13 + (uint64_t)new_fy.u.i * 31 +
                          (uint64_t)colorv.u.i * 37 + (uint64_t)sizev.u.i * 101);
    hash = tv_int(h);
  } else {
    double h = tv_double(old_fx) + tv_double(old_fy) * 7.0 + tv_double(new_fx) * 13.0 +
               tv_double(new_fy) * 31.0 + tv_double(colorv) * 37.0 + tv_double(sizev) * 101.0;
    hash = tv_num(h);
  }
  TValue hmod;
  if (hash.tt == TV_INT) {
    int64_t m = hash.u.i % 2147483647LL;
    if (m < 0) m += 2147483647LL;
    hmod = tv_int(m);
  } else {
    double m = fmod(hash.u.n, 2147483647.0);
    if (m != 0 && m < 0) m += 2147483647.0;
    hmod = tv_num(m);
  }
  TValue sum = num_add(ff_get_r(rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH, rready), hmod);
  if (tv_double(sum) >= 2147483647.0) {
    if (sum.tt == TV_INT) sum = tv_int(sum.u.i - 2147483647LL);
    else sum = tv_num(sum.u.n - 2147483647.0);
  }
  ff_set_r(L, rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH, sum, &rready);
  if (truthy(ff_get_r(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE, rready))) {
    TValue flatv = ff_get_r(rf, runtime, fs->k_pen_flat, SLOT_PEN_FLAT, rready);
    if (flatv.tt == TV_TABLE) {
      Table *flat = vtable(flatv);
      TValue segv = ff_get_r(rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS, rready);
      int64_t segments = segv.tt == TV_INT ? segv.u.i :
                         (segv.tt == TV_NUM ? (int64_t)tv_double(segv) : 0);
      if (segments < 200000) {
        TValue nv = ff_get_r(rf, runtime, fs->k_pen_n, SLOT_PEN_N, rready);
        int64_t n = nv.tt == TV_INT ? nv.u.i :
                    (nv.tt == TV_NUM ? (int64_t)tv_double(nv) : 0);
        double td = tv_double(ff_get_r(pf, pen, fs->k_transparency, SLOT_TRANSPARENCY, pready));
        ff_set_r(L, rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS, tv_int(segments + 1),
                 &rready);
        TValue vals[8] = {tv_int(1), old_xv, old_yv, new_xv, new_yv, colorv, sizev,
                          tv_num((100.0 - td) / 100.0)};
        if (!pen_flat_put(flat, n, vals)) {
          for (int i = 0; i < 8; i++) table_set(L, flat, tv_int(n + 1 + i), vals[i]);
          sready = 0;
          rready = 0;
          pready = 0;
        }
        ff_set_r(L, rf, runtime, fs->k_pen_n, SLOT_PEN_N, tv_int(n + 8), &rready);
      }
    }
  }
}

static __attribute__((noinline)) TValue fast_to_number_slow(TValue v) {
  return to_number_lua(v);
}

static int fast_set_xy(lua_State *L, fast_state *fs, Table *state,
                       TValue xv, TValue yv, int numeric, int known_sprite,
                       int fenced, double fa, double fb, double fc, double fd,
                       int sready) {
  fast_fields *sf = &fs->ff[FF_STATE];
  if (!known_sprite && truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready)))
    return 0;
  if (!numeric) {
    if (xv.tt != TV_INT && xv.tt != TV_NUM) xv = fast_to_number_slow(xv);
    else if (xv.tt == TV_NUM && xv.u.n != xv.u.n) xv = tv_int(0);
    if (yv.tt != TV_INT && yv.tt != TV_NUM) yv = fast_to_number_slow(yv);
    else if (yv.tt == TV_NUM && yv.u.n != yv.u.n) yv = tv_int(0);
  } else {
    if (xv.tt == TV_NUM && xv.u.n != xv.u.n) xv = tv_int(0);
    if (yv.tt == TV_NUM && yv.u.n != yv.u.n) yv = tv_int(0);
  }
  if (fenced) {
    double xd = tv_double(xv);
    double yd = tv_double(yv);
    if (xd < -fa) xv = tv_int((int64_t)ceil(-fa));
    else if (xd > fb) xv = tv_int((int64_t)floor(fb));
    if (yd < -fc) yv = tv_int((int64_t)ceil(-fc));
    else if (yd > fd) yv = tv_int((int64_t)floor(fd));
  }
  if (!truthy(ff_get_r(sf, state, fs->k_pen_down, SLOT_PEN_DOWN, sready))) {
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  TValue rtv = ff_get_r(sf, state, fs->k_runtime, SLOT_RUNTIME, sready);
  if (rtv.tt != TV_TABLE) {
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  Table *runtime = vtable(rtv);
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  int rready = ff_ready(rf, runtime);
  if (!truthy(ff_get_r(rf, runtime, fs->k_pen_trace, SLOT_PEN_TRACE, rready)) &&
      !truthy(ff_get_r(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE, rready))) {
    ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
    ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
    return 0;
  }
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return 0;
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  TValue colorv = ff_get_r(pf, pen, fs->k_decimal, SLOT_DECIMAL, pready);
  if (colorv.tt == TV_NIL) return 1;
  TValue old_xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  TValue old_yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  if (key_equal_fast(old_xv, xv) && key_equal_fast(old_yv, yv)) return 0;
  ff_set_r(L, sf, state, fs->k_x, SLOT_X, xv, &sready);
  ff_set_r(L, sf, state, fs->k_y, SLOT_Y, yv, &sready);
  fast_pen_record(L, fs, state, runtime, pen, old_xv, old_yv, xv, yv, colorv,
                  sready, rready, pready);
  return 0;
}

static int fast_goto_xy(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  int fenced;
  double fa, fb, fc, fd;
  if (!fence_cache_valid(fs, config, state, &fenced, &fa, &fb, &fc, &fd, sready))
    return fast_fallback(L, c, args, nargs);
  TValue x = nargs > 1 ? args[1] : tv_nil();
  TValue y = nargs > 2 ? args[2] : tv_nil();
  if (fast_set_xy(L, fs, state, x, y, 0, 1, fenced, fa, fb, fc, fd, sready))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_change_x(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  int fenced;
  double fa, fb, fc, fd;
  if (!fence_cache_valid(fs, config, state, &fenced, &fa, &fb, &fc, &fd, sready))
    return fast_fallback(L, c, args, nargs);
  TValue step = nargs > 1 ? args[1] : tv_nil();
  if (step.tt != TV_INT && step.tt != TV_NUM) step = fast_to_number_slow(step);
  else if (step.tt == TV_NUM && step.u.n != step.u.n) step = tv_int(0);
  TValue nx = num_add(ff_get_r(sf, state, fs->k_x, SLOT_X, sready), step);
  TValue ny = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  if (fast_set_xy(L, fs, state, nx, ny, 1, 1, fenced, fa, fb, fc, fd, sready))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_pen_down(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  TValue xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  TValue yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  ff_set_r(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(1), &pready);
  ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(1), &sready);
  ff_set_r(L, pf, pen, fs->k_down_x, SLOT_DOWN_X, xv, &pready);
  ff_set_r(L, pf, pen, fs->k_down_y, SLOT_DOWN_Y, yv, &pready);
  return 0;
}

static int fast_pen_up(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  if (!truthy(ff_get_r(pf, pen, fs->k_down, SLOT_DOWN, pready))) {
    ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0), &sready);
    return 0;
  }
  TValue xv = ff_get_r(sf, state, fs->k_x, SLOT_X, sready);
  TValue yv = ff_get_r(sf, state, fs->k_y, SLOT_Y, sready);
  TValue dxv = ff_get_r(pf, pen, fs->k_down_x, SLOT_DOWN_X, pready);
  TValue dyv = ff_get_r(pf, pen, fs->k_down_y, SLOT_DOWN_Y, pready);
  if (key_equal_fast(xv, dxv) && key_equal_fast(yv, dyv)) {
    TValue rtv = ff_get_r(sf, state, fs->k_runtime, SLOT_RUNTIME, sready);
    if (rtv.tt == TV_TABLE) {
      Table *runtime = vtable(rtv);
      fast_fields *rf = &fs->ff[FF_RUNTIME];
      int rready = ff_ready(rf, runtime);
      if (truthy(ff_get_r(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE, rready)))
        return fast_fallback(L, c, args, nargs);
    }
  }
  ff_set_r(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(0), &pready);
  ff_set_r(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0), &sready);
  return 0;
}

static __attribute__((noinline)) int fast_pen_color_slow(lua_State *L, fast_state *fs, Table *pen,
                                                         TValue color, Table *cache,
                                                         int cache_lookup) {
  fast_fields *pf = &fs->ff[FF_PEN];
  TValue num;
  if (!fast_tonumber(color, &num)) return 0;
  int cacheable = !is_nan(num);
  if (cache_lookup && cacheable && cache == NULL) {
    cache = table_new_hint(L->vm, 0, 16);
    ff_set(L, pf, pen, fs->k_fast_cache, SLOT_FAST_CACHE, tv_table(cache));
    ff_set(L, pf, pen, fs->k_fast_cache_count, SLOT_FAST_CACHE_COUNT, tv_int(0));
  }
  double number = tv_double(num);
  if (number != number) number = 0;
  double value = fmod(number, 4294967296.0);
  if (value < 0) value += 4294967296.0;
  double alpha = floor(value / 16777216.0);
  double r = fmod(floor(value / 65536.0), 256.0);
  double g = fmod(floor(value / 256.0), 256.0);
  double b = fmod(value, 256.0);
  double a = alpha > 0 ? alpha : 255;
  double rn = r / 255.0, gn = g / 255.0, bn = b / 255.0;
  double x = rn;
  if (gn < x) x = gn;
  if (bn < x) x = bn;
  double v = rn;
  if (gn > v) v = gn;
  if (bn > v) v = bn;
  double h = 0, s = 0;
  if (x != v) {
    double f;
    int i;
    if (rn == x) {
      f = gn - bn;
      i = 3;
    } else if (gn == x) {
      f = bn - rn;
      i = 5;
    } else {
      f = rn - gn;
      i = 1;
    }
    h = fmod((i - (f / (v - x))) * 60.0, 360.0);
    if (h < 0) h += 360.0;
    s = (v - x) / v;
  }
  double pen_color = (h / 360.0) * 100.0;
  double pen_sat = s * 100.0;
  double pen_bright = v * 100.0;
  double pen_transp = (a == 255) ? 0.0 : 100.0 * (1.0 - (a / 255.0));
  double pen_shade = pen_bright / 2.0;
  double ph = fmod((pen_color * 360.0) / 100.0, 360.0);
  if (ph < 0) ph += 360.0;
  double ps = pen_sat / 100.0;
  if (ps < 0) ps = 0;
  else if (ps > 1) ps = 1;
  double pv = pen_bright / 100.0;
  if (pv < 0) pv = 0;
  else if (pv > 1) pv = 1;
  double h60 = ph / 60.0;
  double ii = floor(h60);
  double ff = h60 - ii;
  double p = pv * (1.0 - ps);
  double q = pv * (1.0 - (ps * ff));
  double t = pv * (1.0 - (ps * (1.0 - ff)));
  double rr, gg, bb;
  if (ii == 0) {
    rr = pv; gg = t; bb = p;
  } else if (ii == 1) {
    rr = q; gg = pv; bb = p;
  } else if (ii == 2) {
    rr = p; gg = pv; bb = t;
  } else if (ii == 3) {
    rr = p; gg = q; bb = pv;
  } else if (ii == 4) {
    rr = t; gg = p; bb = pv;
  } else {
    rr = pv; gg = p; bb = q;
  }
  int64_t pr = (int64_t)floor(rr * 255.0);
  int64_t pg = (int64_t)floor(gg * 255.0);
  int64_t pb = (int64_t)floor(bb * 255.0);
  int64_t dec = pr * 65536 + pg * 256 + pb;
  TValue vals[9];
  vals[0] = tv_num(pen_color);
  vals[1] = tv_num(pen_sat);
  vals[2] = tv_num(pen_bright);
  vals[3] = tv_num(pen_transp);
  vals[4] = tv_num(pen_shade);
  vals[5] = tv_int(pr);
  vals[6] = tv_int(pg);
  vals[7] = tv_int(pb);
  vals[8] = tv_int(dec);
  pen_set_fields(L, fs, pen, vals, color);
  if (cache != NULL) {
    int ready = ff_ready(pf, pen);
    TValue cntv = ff_get_r(pf, pen, fs->k_fast_cache_count, SLOT_FAST_CACHE_COUNT, ready);
    int64_t cnt = cntv.tt == TV_INT ? cntv.u.i : (int64_t)tv_double(cntv);
    if (cnt >= 8192) {
      cache = table_new_hint(L->vm, 0, 16);
      ff_set_r(L, pf, pen, fs->k_fast_cache, SLOT_FAST_CACHE, tv_table(cache), &ready);
      cnt = 0;
    }
    ff_set_r(L, pf, pen, fs->k_fast_cache_count, SLOT_FAST_CACHE_COUNT, tv_int(cnt + 1), &ready);
    Table *e = table_new_hint(L->vm, 9, 0);
    for (int i = 0; i < 9; i++) e->array[i] = vals[i];
    table_set(L, cache, color, tv_table(e));
  }
  return 1;
}

static int fast_set_pen_color(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  int sready = ff_ready(sf, state);
  if (truthy(ff_get_r(sf, state, fs->k_is_stage, SLOT_IS_STAGE, sready))) return 0;
  TValue penv = ff_get_r(sf, state, fs->k_pen, SLOT_PEN, sready);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  int pready = ff_ready(pf, pen);
  TValue color = nargs > 1 ? args[1] : tv_nil();
  if (color.tt != TV_NIL &&
      key_equal_fast(ff_get_r(pf, pen, fs->k_last_color, SLOT_LAST_COLOR, pready), color))
    return 0;
  Table *cache = NULL;
  int cache_lookup = color.tt != TV_NIL &&
                     !(color.tt == TV_NUM && color.u.n != color.u.n);
  if (cache_lookup) {
    TValue cv = ff_get_r(pf, pen, fs->k_fast_cache, SLOT_FAST_CACHE, pready);
    if (cv.tt == TV_TABLE) {
      cache = vtable(cv);
      TValue ev = table_get(cache, color);
      if (ev.tt == TV_TABLE) {
        Table *e = vtable(ev);
        if (e->asize >= 9) {
          pen_set_fields(L, fs, pen, e->array, color);
          return 0;
        }
      }
    }
  }
  if (!fast_pen_color_slow(L, fs, pen, color, cache, cache_lookup))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_set_pen_size(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  if (truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  TValue penv = ff_get(sf, state, fs->k_pen, SLOT_PEN);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  TValue value = to_number_lua(nargs > 1 ? args[1] : tv_nil());
  TValue out;
  if (value.tt == TV_INT) {
    int64_t iv = value.u.i;
    if (iv < 1) iv = 1;
    else if (iv > 1200) iv = 1200;
    out = tv_int(iv);
  } else {
    double dv = value.u.n;
    if (dv < 1) out = tv_int(1);
    else if (dv > 1200) out = tv_int(1200);
    else out = tv_num(dv);
  }
  ff_set(L, &fs->ff[FF_PEN], vtable(penv), fs->k_size, SLOT_SIZE, out);
  return 0;
}

static CClosure *make_method(lua_State *L, Table *config, TValue fsud, TValue fallback,
                             CFunc fn, const char *name) {
  CClosure *c = lua_new_cclosure(L->vm, fn, name, 3);
  c->up[0] = tv_table(config);
  c->up[1] = fsud;
  c->up[2] = fallback;
  c->fastcall = 2;
  return c;
}

static int fast_methods(lua_State *L, TValue *args, int nargs) {
  if (nargs < 2 || args[0].tt != TV_TABLE || args[1].tt != TV_TABLE)
    lua_argerror(L, 1, "table expected");
  Table *config = vtable(args[0]);
  Table *methods = vtable(args[1]);
  fast_state *fs = fast_state_new(L->vm);
  if (fs == NULL) lua_runerror(L, "out of memory");
  Userdata *ud = (Userdata *)gc_alloc(L->vm, sizeof(Userdata), GC_USERDATA);
  ud->data = fs;
  ud->meta = tv_nil();
  ud->final = fast_state_finalizer;
  TValue fsud = tv_userdata(ud);
  Table *out = table_new_hint(L->vm, 0, 8);
  struct { const char *name; CFunc fn; } defs[] = {
    {"goto_xy", fast_goto_xy},
    {"change_x", fast_change_x},
    {"pen_down", fast_pen_down},
    {"pen_up", fast_pen_up},
    {"set_pen_color", fast_set_pen_color},
    {"set_pen_size", fast_set_pen_size},
  };
  for (size_t i = 0; i < sizeof(defs) / sizeof(defs[0]); i++) {
    TValue fb = table_getstr(L->vm, methods, defs[i].name);
    if (!ttisfunction(fb)) continue;
    CClosure *c = make_method(L, config, fsud, fb, defs[i].fn, defs[i].name);
    table_setstr(L->vm, out, defs[i].name, tv_cclosure(c));
  }
  lua_ts_push(L, tv_table(out));
  return 1;
}

void lua_open_fast_targets(lua_State *L, Table *fast) {
  lua_register_field(L->vm, fast, "methods", fast_methods);
}

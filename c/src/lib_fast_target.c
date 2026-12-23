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
  memset(ff->slot, 0, sizeof(ff->slot));
}

static __attribute__((noinline)) TableNode *ff_lookup(fast_fields *ff, Table *t, TString *k,
                                                      int slot) {
  TableNode *n = table_find_node(t, tv_str(k), ts_hash_fast(k));
  ff->slot[slot] = n;
  return n;
}

SLC_INLINE TableNode *ff_node(fast_fields *ff, Table *t, TString *k, int slot) {
  if (__builtin_expect(ff->table != t || ff->nodes != t->node || ff->nnode != t->nnode, 0))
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
  return fs;
}

static fast_state *fast_state_of(CClosure *c) {
  return (fast_state *)((Userdata *)c->up[1].u.gc)->data;
}

static Table *fast_state_obj(fast_state *fs, TValue obj) {
  if (obj.tt != TV_TABLE) return NULL;
  TValue st = ff_get(&fs->ff[FF_OBJ], vtable(obj), fs->k_state, SLOT_STATE);
  return st.tt == TV_TABLE ? vtable(st) : NULL;
}

static int fast_fallback(lua_State *L, CClosure *c, TValue *args, int nargs) {
  TValue fb = c->up[2];
  int base = L->tstop;
  lua_ts_reserve(L, nargs);
  for (int i = 0; i < nargs; i++) L->ts[base + i] = args[i];
  L->tstop = base + nargs;
  lua_call_at(L, fb, base, nargs);
  return L->tstop - base;
}

static int fence_cache_valid(fast_state *fs, Table *config, Table *state, int *fenced,
                             double *fa, double *fb, double *fc, double *fd) {
  fast_fields *cf = &fs->ff[FF_CONFIG];
  fast_fields *sf = &fs->ff[FF_STATE];
  if (!truthy(ff_get(cf, config, fs->k_fencing, SLOT_FENCING))) {
    *fenced = 0;
    return 1;
  }
  TValue sw = ff_get(cf, config, fs->k_stage_width, SLOT_STAGE_WIDTH);
  TValue sh = ff_get(cf, config, fs->k_stage_height, SLOT_STAGE_HEIGHT);
  if (!key_equal_fast(ff_get(sf, state, fs->k_fence_version, SLOT_FENCE_VERSION),
                 ff_get(sf, state, fs->k_appearance_version, SLOT_APPEARANCE_VERSION)) ||
      !key_equal_fast(ff_get(sf, state, fs->k_fence_sw, SLOT_FENCE_SW), sw) ||
      !key_equal_fast(ff_get(sf, state, fs->k_fence_sh, SLOT_FENCE_SH), sh))
    return 0;
  *fenced = 1;
  *fa = tv_double(ff_get(sf, state, fs->k_fence_a, SLOT_FENCE_A));
  *fb = tv_double(ff_get(sf, state, fs->k_fence_b, SLOT_FENCE_B));
  *fc = tv_double(ff_get(sf, state, fs->k_fence_c, SLOT_FENCE_C));
  *fd = tv_double(ff_get(sf, state, fs->k_fence_d, SLOT_FENCE_D));
  return 1;
}

static void fast_pen_record(lua_State *L, fast_state *fs, Table *state, Table *runtime,
                            Table *pen, TValue old_xv, TValue old_yv,
                            TValue new_xv, TValue new_yv, TValue colorv) {
  fast_fields *sf = &fs->ff[FF_STATE];
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  fast_fields *pf = &fs->ff[FF_PEN];
  double old_x = tv_double(old_xv);
  double old_y = tv_double(old_yv);
  double x = tv_double(new_xv);
  double y = tv_double(new_yv);
  ff_set(L, rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT,
         num_add(ff_get(rf, runtime, fs->k_pen_count, SLOT_PEN_COUNT), tv_int(1)));
  TValue old_fx, old_fy;
  if (key_equal_fast(ff_get(sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X), old_xv)) {
    old_fx = ff_get(sf, state, fs->k_pen_fx, SLOT_PEN_FX);
  } else {
    old_fx = tv_int((int64_t)floor(old_x * 1000.0));
    ff_set(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, old_xv);
    ff_set(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, old_fx);
  }
  if (key_equal_fast(ff_get(sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y), old_yv)) {
    old_fy = ff_get(sf, state, fs->k_pen_fy, SLOT_PEN_FY);
  } else {
    old_fy = tv_int((int64_t)floor(old_y * 1000.0));
    ff_set(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, old_yv);
    ff_set(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, old_fy);
  }
  TValue new_fx, new_fy;
  if (key_equal_fast(new_xv, old_xv)) {
    new_fx = old_fx;
  } else {
    new_fx = tv_int((int64_t)floor(x * 1000.0));
    ff_set(L, sf, state, fs->k_pen_fx_x, SLOT_PEN_FX_X, new_xv);
    ff_set(L, sf, state, fs->k_pen_fx, SLOT_PEN_FX, new_fx);
  }
  if (key_equal_fast(new_yv, old_yv)) {
    new_fy = old_fy;
  } else {
    new_fy = tv_int((int64_t)floor(y * 1000.0));
    ff_set(L, sf, state, fs->k_pen_fy_y, SLOT_PEN_FY_Y, new_yv);
    ff_set(L, sf, state, fs->k_pen_fy, SLOT_PEN_FY, new_fy);
  }
  TValue sizev = ff_get(pf, pen, fs->k_size, SLOT_SIZE);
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
  TValue sum = num_add(ff_get(rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH), hmod);
  if (tv_double(sum) >= 2147483647.0) {
    if (sum.tt == TV_INT) sum = tv_int(sum.u.i - 2147483647LL);
    else sum = tv_num(sum.u.n - 2147483647.0);
  }
  ff_set(L, rf, runtime, fs->k_pen_hash, SLOT_PEN_HASH, sum);
  if (truthy(ff_get(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE))) {
    TValue flatv = ff_get(rf, runtime, fs->k_pen_flat, SLOT_PEN_FLAT);
    if (flatv.tt == TV_TABLE) {
      Table *flat = vtable(flatv);
      TValue segv = ff_get(rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS);
      int64_t segments = segv.tt == TV_INT ? segv.u.i :
                         (segv.tt == TV_NUM ? (int64_t)tv_double(segv) : 0);
      if (segments < 200000) {
        TValue nv = ff_get(rf, runtime, fs->k_pen_n, SLOT_PEN_N);
        int64_t n = nv.tt == TV_INT ? nv.u.i :
                    (nv.tt == TV_NUM ? (int64_t)tv_double(nv) : 0);
        ff_set(L, rf, runtime, fs->k_pen_segments, SLOT_PEN_SEGMENTS, tv_int(segments + 1));
        table_set(L, flat, tv_int(n + 1), tv_int(1));
        table_set(L, flat, tv_int(n + 2), old_xv);
        table_set(L, flat, tv_int(n + 3), old_yv);
        table_set(L, flat, tv_int(n + 4), new_xv);
        table_set(L, flat, tv_int(n + 5), new_yv);
        table_set(L, flat, tv_int(n + 6), colorv);
        table_set(L, flat, tv_int(n + 7), sizev);
        double td = tv_double(ff_get(pf, pen, fs->k_transparency, SLOT_TRANSPARENCY));
        table_set(L, flat, tv_int(n + 8), tv_num((100.0 - td) / 100.0));
        ff_set(L, rf, runtime, fs->k_pen_n, SLOT_PEN_N, tv_int(n + 8));
      }
    }
  }
}

static int fast_set_xy(lua_State *L, fast_state *fs, Table *state,
                       TValue xv, TValue yv, int numeric, int known_sprite,
                       int fenced, double fa, double fb, double fc, double fd) {
  fast_fields *sf = &fs->ff[FF_STATE];
  if (!known_sprite && truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  if (!numeric) {
    xv = to_number_lua(xv);
    yv = to_number_lua(yv);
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
  if (!truthy(ff_get(sf, state, fs->k_pen_down, SLOT_PEN_DOWN))) {
    ff_set(L, sf, state, fs->k_x, SLOT_X, xv);
    ff_set(L, sf, state, fs->k_y, SLOT_Y, yv);
    return 0;
  }
  TValue rtv = ff_get(sf, state, fs->k_runtime, SLOT_RUNTIME);
  if (rtv.tt != TV_TABLE) {
    ff_set(L, sf, state, fs->k_x, SLOT_X, xv);
    ff_set(L, sf, state, fs->k_y, SLOT_Y, yv);
    return 0;
  }
  Table *runtime = vtable(rtv);
  fast_fields *rf = &fs->ff[FF_RUNTIME];
  if (!truthy(ff_get(rf, runtime, fs->k_pen_trace, SLOT_PEN_TRACE)) &&
      !truthy(ff_get(rf, runtime, fs->k_pen_store, SLOT_PEN_STORE))) {
    ff_set(L, sf, state, fs->k_x, SLOT_X, xv);
    ff_set(L, sf, state, fs->k_y, SLOT_Y, yv);
    return 0;
  }
  TValue penv = ff_get(sf, state, fs->k_pen, SLOT_PEN);
  if (penv.tt != TV_TABLE) return 0;
  Table *pen = vtable(penv);
  TValue colorv = ff_get(&fs->ff[FF_PEN], pen, fs->k_decimal, SLOT_DECIMAL);
  if (colorv.tt == TV_NIL) return 1;
  TValue old_xv = ff_get(sf, state, fs->k_x, SLOT_X);
  TValue old_yv = ff_get(sf, state, fs->k_y, SLOT_Y);
  if (key_equal_fast(old_xv, xv) && key_equal_fast(old_yv, yv)) return 0;
  ff_set(L, sf, state, fs->k_x, SLOT_X, xv);
  ff_set(L, sf, state, fs->k_y, SLOT_Y, yv);
  fast_pen_record(L, fs, state, runtime, pen, old_xv, old_yv, xv, yv, colorv);
  return 0;
}

static int fast_goto_xy(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *config = vtable(c->up[0]);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  if (truthy(ff_get(&fs->ff[FF_STATE], state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  int fenced;
  double fa, fb, fc, fd;
  if (!fence_cache_valid(fs, config, state, &fenced, &fa, &fb, &fc, &fd))
    return fast_fallback(L, c, args, nargs);
  TValue x = nargs > 1 ? args[1] : tv_nil();
  TValue y = nargs > 2 ? args[2] : tv_nil();
  if (fast_set_xy(L, fs, state, x, y, 0, 1, fenced, fa, fb, fc, fd))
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
  if (truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  int fenced;
  double fa, fb, fc, fd;
  if (!fence_cache_valid(fs, config, state, &fenced, &fa, &fb, &fc, &fd))
    return fast_fallback(L, c, args, nargs);
  TValue step = to_number_lua(nargs > 1 ? args[1] : tv_nil());
  TValue nx = num_add(ff_get(sf, state, fs->k_x, SLOT_X), step);
  if (fast_set_xy(L, fs, state, nx, ff_get(sf, state, fs->k_y, SLOT_Y), 1, 1, fenced, fa, fb, fc, fd))
    return fast_fallback(L, c, args, nargs);
  return 0;
}

static int fast_pen_down(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  if (truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  TValue penv = ff_get(sf, state, fs->k_pen, SLOT_PEN);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  ff_set(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(1));
  ff_set(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(1));
  TValue rtv = ff_get(sf, state, fs->k_runtime, SLOT_RUNTIME);
  if (rtv.tt == TV_TABLE) {
    Table *runtime = vtable(rtv);
    if (truthy(ff_get(&fs->ff[FF_RUNTIME], runtime, fs->k_pen_store, SLOT_PEN_STORE))) {
      ff_set(L, pf, pen, fs->k_down_x, SLOT_DOWN_X, ff_get(sf, state, fs->k_x, SLOT_X));
      ff_set(L, pf, pen, fs->k_down_y, SLOT_DOWN_Y, ff_get(sf, state, fs->k_y, SLOT_Y));
    }
  }
  return 0;
}

static int fast_pen_up(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  if (truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  TValue penv = ff_get(sf, state, fs->k_pen, SLOT_PEN);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  if (!truthy(ff_get(pf, pen, fs->k_down, SLOT_DOWN))) {
    ff_set(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0));
    return 0;
  }
  TValue rtv = ff_get(sf, state, fs->k_runtime, SLOT_RUNTIME);
  if (rtv.tt == TV_TABLE) {
    Table *runtime = vtable(rtv);
    if (truthy(ff_get(&fs->ff[FF_RUNTIME], runtime, fs->k_pen_store, SLOT_PEN_STORE)) &&
        key_equal_fast(ff_get(sf, state, fs->k_x, SLOT_X),
                  ff_get(pf, pen, fs->k_down_x, SLOT_DOWN_X)) &&
        key_equal_fast(ff_get(sf, state, fs->k_y, SLOT_Y),
                  ff_get(pf, pen, fs->k_down_y, SLOT_DOWN_Y))) {
      return fast_fallback(L, c, args, nargs);
    }
  }
  ff_set(L, pf, pen, fs->k_down, SLOT_DOWN, tv_bool(0));
  ff_set(L, sf, state, fs->k_pen_down, SLOT_PEN_DOWN, tv_bool(0));
  return 0;
}

static int fast_set_pen_color(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  fast_state *fs = fast_state_of(c);
  Table *state = fast_state_obj(fs, nargs > 0 ? args[0] : tv_nil());
  if (state == NULL) return fast_fallback(L, c, args, nargs);
  fast_fields *sf = &fs->ff[FF_STATE];
  if (truthy(ff_get(sf, state, fs->k_is_stage, SLOT_IS_STAGE))) return 0;
  TValue penv = ff_get(sf, state, fs->k_pen, SLOT_PEN);
  if (penv.tt != TV_TABLE) return fast_fallback(L, c, args, nargs);
  Table *pen = vtable(penv);
  fast_fields *pf = &fs->ff[FF_PEN];
  TValue color = nargs > 1 ? args[1] : tv_nil();
  if (color.tt != TV_NIL && key_equal_fast(ff_get(pf, pen, fs->k_last_color, SLOT_LAST_COLOR), color))
    return 0;
  Table *cache = NULL;
  if (color.tt != TV_NIL) {
    TValue cv = ff_get(pf, pen, fs->k_fast_cache, SLOT_FAST_CACHE);
    if (cv.tt == TV_TABLE) {
      cache = vtable(cv);
      TValue ev = table_get(cache, color);
      if (ev.tt == TV_TABLE) {
        Table *e = vtable(ev);
        if (e->asize >= 9) {
          ff_set(L, pf, pen, fs->k_color, SLOT_COLOR, e->array[0]);
          ff_set(L, pf, pen, fs->k_saturation, SLOT_SATURATION, e->array[1]);
          ff_set(L, pf, pen, fs->k_brightness, SLOT_BRIGHTNESS, e->array[2]);
          ff_set(L, pf, pen, fs->k_transparency, SLOT_TRANSPARENCY, e->array[3]);
          ff_set(L, pf, pen, fs->k_shade, SLOT_SHADE, e->array[4]);
          ff_set(L, pf, pen, fs->k_r, SLOT_R, e->array[5]);
          ff_set(L, pf, pen, fs->k_g, SLOT_G, e->array[6]);
          ff_set(L, pf, pen, fs->k_b, SLOT_B, e->array[7]);
          ff_set(L, pf, pen, fs->k_decimal, SLOT_DECIMAL, e->array[8]);
          ff_set(L, pf, pen, fs->k_last_color, SLOT_LAST_COLOR, color);
          return 0;
        }
      }
    }
  }
  TValue num;
  if (!fast_tonumber(color, &num)) return fast_fallback(L, c, args, nargs);
  int cacheable = !is_nan(num);
  if (cacheable && cache == NULL) {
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
  ff_set(L, pf, pen, fs->k_color, SLOT_COLOR, tv_num(pen_color));
  ff_set(L, pf, pen, fs->k_saturation, SLOT_SATURATION, tv_num(pen_sat));
  ff_set(L, pf, pen, fs->k_brightness, SLOT_BRIGHTNESS, tv_num(pen_bright));
  ff_set(L, pf, pen, fs->k_transparency, SLOT_TRANSPARENCY, tv_num(pen_transp));
  ff_set(L, pf, pen, fs->k_shade, SLOT_SHADE, tv_num(pen_shade));
  ff_set(L, pf, pen, fs->k_r, SLOT_R, tv_int(pr));
  ff_set(L, pf, pen, fs->k_g, SLOT_G, tv_int(pg));
  ff_set(L, pf, pen, fs->k_b, SLOT_B, tv_int(pb));
  ff_set(L, pf, pen, fs->k_decimal, SLOT_DECIMAL, tv_int(dec));
  ff_set(L, pf, pen, fs->k_last_color, SLOT_LAST_COLOR, color);
  if (cache != NULL) {
    TValue cntv = ff_get(pf, pen, fs->k_fast_cache_count, SLOT_FAST_CACHE_COUNT);
    int64_t cnt = cntv.tt == TV_INT ? cntv.u.i : (int64_t)tv_double(cntv);
    if (cnt >= 8192) {
      cache = table_new_hint(L->vm, 0, 16);
      ff_set(L, pf, pen, fs->k_fast_cache, SLOT_FAST_CACHE, tv_table(cache));
      cnt = 0;
    }
    ff_set(L, pf, pen, fs->k_fast_cache_count, SLOT_FAST_CACHE_COUNT, tv_int(cnt + 1));
    Table *e = table_new_hint(L->vm, 9, 0);
    e->array[0] = tv_num(pen_color);
    e->array[1] = tv_num(pen_sat);
    e->array[2] = tv_num(pen_bright);
    e->array[3] = tv_num(pen_transp);
    e->array[4] = tv_num(pen_shade);
    e->array[5] = tv_int(pr);
    e->array[6] = tv_int(pg);
    e->array[7] = tv_int(pb);
    e->array[8] = tv_int(dec);
    table_set(L, cache, color, tv_table(e));
  }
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
  c->fastcall = 1;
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

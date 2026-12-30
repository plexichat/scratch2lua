/* lib_fast_pen.h - pen color parsing and cache lookup helpers. */
#ifndef S2L_LIB_FAST_PEN_H
#define S2L_LIB_FAST_PEN_H

#include "lua.h"

#include <string.h>

int fast_pen_is_infinity_str(TString *s);
int fast_pen_parse_hex_color(TString *s, double *r, double *g, double *b);

SLC_INLINE uint32_t fast_pen_color_key_hash(TValue k) {
  if (k.tt == TV_INT) { uint64_t x = (uint64_t)k.u.i; return (uint32_t)(x ^ (x >> 32)); }
  if (k.tt == TV_NUM) {
    uint64_t bits;
    memcpy(&bits, &k.u.n, sizeof(bits));
    bits ^= bits >> 33; bits *= 0xff51afd7ed558ccdULL; bits ^= bits >> 33;
    return (uint32_t)bits;
  }
  if (k.tt == TV_STR) return ts_hash_fast(vstr(k));
  if (k.tt == TV_BOOL) return k.u.b ? 0x9e3779b9u : 0x85ebca6bu;
  uint64_t p = (uint64_t)(uintptr_t)k.u.gc;
  return (uint32_t)(p ^ (p >> 32));
}

SLC_INLINE TValue fast_pen_color_cache_get(Table *cache, TValue key) {
  TValue k = key;
  if (k.tt == TV_NUM && k.u.n >= -9223372036854775808.0 &&
      k.u.n < 9223372036854775808.0) {
    int64_t i = (int64_t)k.u.n;
    if ((double)i == k.u.n) { k.tt = TV_INT; k.u.i = i; }
  }
  TableNode *n = table_find_node(cache, k, fast_pen_color_key_hash(k));
  return n != NULL ? n->value : tv_nil();
}

#endif

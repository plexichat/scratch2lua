/* lib_fast_pen.h - pen color parsing and cache lookup helpers. */
#ifndef S2L_LIB_FAST_PEN_H
#define S2L_LIB_FAST_PEN_H

#include "lua.h"

int fast_pen_is_infinity_str(TString *s);
int fast_pen_parse_hex_color(TString *s, double *r, double *g, double *b);
uint32_t fast_pen_color_key_hash(TValue k);
TValue fast_pen_color_cache_get(Table *cache, TValue key);

#endif

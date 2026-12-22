#ifndef SLC_VALUE_INTERNAL_H
#define SLC_VALUE_INTERNAL_H

#include "lua.h"

static inline int flt_to_int(double d, int64_t *out) {
  if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
    int64_t i = (int64_t)d;
    if ((double)i == d) {
      *out = i;
      return 1;
    }
  }
  return 0;
}

TValue value_call_meta1(lua_State *L, TValue fn, TValue a, TValue b, int nargs);

#endif

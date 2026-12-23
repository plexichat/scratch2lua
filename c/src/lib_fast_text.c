/* lib_fast_text.c - native fast paths for scratch text helpers. */
#include "lib_fast.h"

/* S.letter_of(index, text) with the Lua implementation as the fallback for
 * non-numeric indices or non-string text. */
static int fast_letter_of(lua_State *L, TValue *args, int nargs) {
  CClosure *c = L->cfunc;
  TValue index = nargs > 0 ? args[0] : tv_nil();
  TValue text = nargs > 1 ? args[1] : tv_nil();
  if ((index.tt == TV_INT || index.tt == TV_NUM) && text.tt == TV_STR) {
    double number = index.tt == TV_INT ? (double)index.u.i : index.u.n;
    if (number >= 1.0 && number < 9007199254740992.0) {
      double floored = floor(number);
      if (floored >= 1.0) {
        size_t pos = (size_t)floored;
        TString *s = vstr(text);
        if (pos <= s->len) {
          lua_ts_push(L, tv_str(ts_new(L->vm, s->data + pos - 1, 1)));
          return 1;
        }
      }
    }
    lua_ts_push(L, tv_str(ts_newz(L->vm, "")));
    return 1;
  }
  TValue fb = c->up[0];
  int base = L->tstop;
  lua_ts_reserve(L, 2);
  L->ts[base] = index;
  L->ts[base + 1] = text;
  L->tstop = base + 2;
  lua_call_at(L, fb, base, 2);
  TValue res = L->tstop > base ? L->ts[base] : tv_nil();
  L->tstop = base;
  lua_ts_push(L, res);
  return 1;
}

static int fast_letter_of_factory(lua_State *L, TValue *args, int nargs) {
  CClosure *c = lua_new_cclosure(L->vm, fast_letter_of, "letter_of", 1);
  c->up[0] = nargs > 0 ? args[0] : tv_nil();
  c->intrinsic = INTR_FAST_LETTER_OF;
  c->fastcall = 1;
  lua_ts_push(L, tv_cclosure(c));
  return 1;
}

void lua_open_fast_text(lua_State *L, Table *fast) {
  lua_register_field(L->vm, fast, "letter_of", fast_letter_of_factory);
}

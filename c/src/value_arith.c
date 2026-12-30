#include "value_internal.h"

#include <math.h>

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
    if (unary) return value_call_meta1(L, mm, a, b, 1);
    return value_call_meta1(L, mm, a, b, 2);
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
        if (y == 1.0) {
          double m = x - floor(x);
          if (m == 0.0) m = copysign(0.0, x);
          return tv_num(m);
        }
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

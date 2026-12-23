#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>

static uint64_t rotl64(uint64_t x, int n) {
  return (x << n) | (x >> (64 - n));
}

static uint64_t nextrand(VM *vm) {
  uint64_t s0 = vm->rng[0];
  uint64_t s1 = vm->rng[1];
  uint64_t s2 = vm->rng[2] ^ s0;
  uint64_t s3 = vm->rng[3] ^ s1;
  uint64_t res = rotl64(s1 * 5, 7) * 9;
  vm->rng[0] = s0 ^ s3;
  vm->rng[1] = s1 ^ s2;
  vm->rng[2] = s2 ^ (s1 << 17);
  vm->rng[3] = rotl64(s3, 45);
  return res;
}

static void setseed(VM *vm, uint64_t n1, uint64_t n2) {
  vm->rng[0] = n1;
  vm->rng[1] = 0xff;
  vm->rng[2] = n2;
  vm->rng[3] = 0;
  for (int i = 0; i < 16; i++) nextrand(vm);
  vm->rng_seeded = 1;
}

static void ensure_seed(VM *vm) {
  if (!vm->rng_seeded) setseed(vm, (uint64_t)time(NULL) ^ 0x9e3779b97f4a7c15ULL, 0);
}

static uint64_t project(VM *vm, uint64_t ran, uint64_t n) {
  if ((n & (n + 1)) == 0) return ran & n;
  uint64_t lim = n;
  lim |= lim >> 1;
  lim |= lim >> 2;
  lim |= lim >> 4;
  lim |= lim >> 8;
  lim |= lim >> 16;
  lim |= lim >> 32;
  while ((ran &= lim) > n) ran = nextrand(vm);
  return ran;
}

static int math_random(lua_State *L, TValue *args, int nargs) {
  ensure_seed(L->vm);
  uint64_t rv = nextrand(L->vm);
  int64_t low = 1, up;
  switch (nargs) {
    case 0:
      lua_ts_push(L, tv_num((double)rv * 0x1.0p-64));
      return 1;
    case 1:
      up = lua_checkinteger(L, args, nargs, 1);
      if (up == 0) {
        lua_ts_push(L, tv_int((int64_t)rv));
        return 1;
      }
      break;
    case 2:
      low = lua_checkinteger(L, args, nargs, 1);
      up = lua_checkinteger(L, args, nargs, 2);
      break;
    default:
      lua_runerror(L, "wrong number of arguments");
  }
  if (low > up) lua_argerror(L, 1, "interval is empty");
  uint64_t p = project(L->vm, rv, (uint64_t)up - (uint64_t)low);
  lua_ts_push(L, tv_int((int64_t)(p + (uint64_t)low)));
  return 1;
}

static int math_randomseed(lua_State *L, TValue *args, int nargs) {
  uint64_t n1 = (uint64_t)lua_optinteger(L, args, nargs, 1, (int64_t)time(NULL));
  uint64_t n2 = (uint64_t)lua_optinteger(L, args, nargs, 2, 0);
  setseed(L->vm, n1, n2);
  lua_ts_push(L, tv_int((int64_t)n1));
  lua_ts_push(L, tv_int((int64_t)n2));
  return 2;
}

static int math_abs(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  if (v->tt == TV_INT) {
    int64_t i = v->u.i;
    if (i < 0) i = (int64_t)((uint64_t)0 - (uint64_t)i);
    lua_ts_push(L, tv_int(i));
    return 1;
  }
  double d = lua_checknumber(L, args, nargs, 1);
  lua_ts_push(L, tv_num(fabs(d)));
  return 1;
}

static int push_floor_ceil(lua_State *L, TValue *args, int nargs, int isceil) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  if (v->tt == TV_INT) { lua_ts_push(L, *v); return 1; }
  double d = lua_checknumber(L, args, nargs, 1);
  double r = isceil ? ceil(d) : floor(d);
  if (r >= -9223372036854775808.0 && r < 9223372036854775808.0) {
    int64_t i = (int64_t)r;
    if ((double)i == r) { lua_ts_push(L, tv_int(i)); return 1; }
  }
  lua_ts_push(L, tv_num(r));
  return 1;
}

static int math_floor(lua_State *L, TValue *args, int nargs) {
  return push_floor_ceil(L, args, nargs, 0);
}

static int math_ceil(lua_State *L, TValue *args, int nargs) {
  return push_floor_ceil(L, args, nargs, 1);
}

static int math_sqrt(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(sqrt(lua_checknumber(L, args, nargs, 1))));
  return 1;
}

static int math_rad(lua_State *L, TValue *args, int nargs) {
  double x = lua_checknumber(L, args, nargs, 1);
  lua_ts_push(L, tv_num(x * (3.141592653589793238462643383279502884 / 180.0)));
  return 1;
}
static int math_deg(lua_State *L, TValue *args, int nargs) {
  double x = lua_checknumber(L, args, nargs, 1);
  lua_ts_push(L, tv_num(x * (180.0 / 3.141592653589793238462643383279502884)));
  return 1;
}
static int math_sin(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(sin(lua_checknumber(L, args, nargs, 1))));
  return 1;
}
static int math_cos(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(cos(lua_checknumber(L, args, nargs, 1))));
  return 1;
}
static int math_tan(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(tan(lua_checknumber(L, args, nargs, 1))));
  return 1;
}
static int math_asin(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(asin(lua_checknumber(L, args, nargs, 1))));
  return 1;
}
static int math_acos(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(acos(lua_checknumber(L, args, nargs, 1))));
  return 1;
}
static int math_atan(lua_State *L, TValue *args, int nargs) {
  double y = lua_checknumber(L, args, nargs, 1);
  if (nargs >= 2 && !ttisnil(args[1])) {
    double x = lua_checknumber(L, args, nargs, 2);
    lua_ts_push(L, tv_num(atan2(y, x)));
  } else {
    lua_ts_push(L, tv_num(atan(y)));
  }
  return 1;
}
static int math_exp(lua_State *L, TValue *args, int nargs) {
  lua_ts_push(L, tv_num(exp(lua_checknumber(L, args, nargs, 1))));
  return 1;
}

static int math_log(lua_State *L, TValue *args, int nargs) {
  double x = lua_checknumber(L, args, nargs, 1);
  if (nargs >= 2 && !ttisnil(args[1])) {
    double b = lua_checknumber(L, args, nargs, 2);
    if (b == 2.0) lua_ts_push(L, tv_num(log2(x)));
    else if (b == 10.0) lua_ts_push(L, tv_num(log10(x)));
    else lua_ts_push(L, tv_num(log(x) / log(b)));
  } else {
    lua_ts_push(L, tv_num(log(x)));
  }
  return 1;
}

static int math_fmod(lua_State *L, TValue *args, int nargs) {
  if (nargs >= 2 && args[0].tt == TV_INT && args[1].tt == TV_INT) {
    int64_t d = args[1].u.i;
    if (d == 0) lua_argerror(L, 2, "zero");
    if (d == -1) { lua_ts_push(L, tv_int(0)); return 1; }
    lua_ts_push(L, tv_int(args[0].u.i % d));
    return 1;
  }
  double x = lua_checknumber(L, args, nargs, 1);
  double y = lua_checknumber(L, args, nargs, 2);
  lua_ts_push(L, tv_num(fmod(x, y)));
  return 1;
}

static int math_modf(lua_State *L, TValue *args, int nargs) {
  if (nargs >= 1 && args[0].tt == TV_INT) {
    lua_ts_push(L, args[0]);
    lua_ts_push(L, tv_num(0.0));
    return 2;
  }
  double n = lua_checknumber(L, args, nargs, 1);
  double ip = (n < 0) ? ceil(n) : floor(n);
  if (ip >= -9223372036854775808.0 && ip < 9223372036854775808.0)
    lua_ts_push(L, tv_int((int64_t)ip));
  else
    lua_ts_push(L, tv_num(ip));
  lua_ts_push(L, tv_num(n == ip ? 0.0 : n - ip));
  return 2;
}

static int math_max(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) lua_argerror(L, 1, "value expected");
  TValue best = args[0];
  for (int i = 1; i < nargs; i++) {
    if (v_lessthan(L, best, args[i], 0, NULL, NULL)) best = args[i];
  }
  lua_ts_push(L, best);
  return 1;
}

static int math_min(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) lua_argerror(L, 1, "value expected");
  TValue best = args[0];
  for (int i = 1; i < nargs; i++) {
    if (v_lessthan(L, args[i], best, 0, NULL, NULL)) best = args[i];
  }
  lua_ts_push(L, best);
  return 1;
}

static int math_tointeger(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1) { lua_ts_push(L, tv_nil()); return 1; }
  int64_t i;
  if (v_tointeger(args[0], &i)) { lua_ts_push(L, tv_int(i)); return 1; }
  lua_ts_push(L, tv_nil());
  return 1;
}

static int math_type(lua_State *L, TValue *args, int nargs) {
  TValue *v = lua_checkany(L, args, nargs, 1);
  if (v->tt == TV_INT) lua_ts_push(L, tv_str(ts_newz(L->vm, "integer")));
  else if (v->tt == TV_NUM) lua_ts_push(L, tv_str(ts_newz(L->vm, "float")));
  else lua_ts_push(L, tv_nil());
  return 1;
}

static int math_ult(lua_State *L, TValue *args, int nargs) {
  int64_t a = lua_checkinteger(L, args, nargs, 1);
  int64_t b = lua_checkinteger(L, args, nargs, 2);
  lua_ts_push(L, tv_bool((uint64_t)a < (uint64_t)b));
  return 1;
}

static void math_register(lua_State *L, Table *t, const char *name, CFunc fn) {
  lua_register_field(L->vm, t, name, fn);
}

static void math_intrinsic(VM *vm, Table *t, const char *name, int id) {
  vccl(table_getstr(vm, t, name))->intrinsic = (uint8_t)id;
}

void lua_open_math(lua_State *L) {
  VM *vm = L->vm;
  Table *t = table_new(vm);
  table_setstr(vm, vm->globals, "math", tv_table(t));
  math_register(L, t, "abs", math_abs);
  math_register(L, t, "ceil", math_ceil);
  math_register(L, t, "floor", math_floor);
  math_register(L, t, "sqrt", math_sqrt);
  math_register(L, t, "rad", math_rad);
  math_register(L, t, "deg", math_deg);
  math_register(L, t, "sin", math_sin);
  math_register(L, t, "cos", math_cos);
  math_register(L, t, "tan", math_tan);
  math_intrinsic(vm, t, "floor", INTR_FLOOR);
  math_intrinsic(vm, t, "ceil", INTR_CEIL);
  math_intrinsic(vm, t, "abs", INTR_ABS);
  math_intrinsic(vm, t, "sqrt", INTR_SQRT);
  math_intrinsic(vm, t, "sin", INTR_SIN);
  math_intrinsic(vm, t, "cos", INTR_COS);
  math_intrinsic(vm, t, "tan", INTR_TAN);
  math_register(L, t, "asin", math_asin);
  math_register(L, t, "acos", math_acos);
  math_register(L, t, "atan", math_atan);
  math_register(L, t, "exp", math_exp);
  math_register(L, t, "log", math_log);
  math_register(L, t, "fmod", math_fmod);
  math_register(L, t, "modf", math_modf);
  math_register(L, t, "max", math_max);
  math_register(L, t, "min", math_min);
  math_register(L, t, "random", math_random);
  math_register(L, t, "randomseed", math_randomseed);
  math_register(L, t, "tointeger", math_tointeger);
  math_register(L, t, "type", math_type);
  math_register(L, t, "ult", math_ult);
  table_setstr(vm, t, "pi", tv_num(3.141592653589793238462643383279502884));
  table_setstr(vm, t, "huge", tv_num(HUGE_VAL));
  table_setstr(vm, t, "maxinteger", tv_int(INT64_MAX));
  table_setstr(vm, t, "mininteger", tv_int(INT64_MIN));
  ensure_seed(vm);
}

#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <ctype.h>
#ifdef _WIN32
#include <windows.h>
#endif

/* Wall-clock seconds since process start. On Windows this uses the
 * high-resolution performance counter (QueryPerformanceCounter) so the
 * work-time budget has sub-millisecond resolution; plain clock() there ticks
 * only about every 15 ms. */
double lua_clock_seconds(void) {
#ifdef _WIN32
  static LARGE_INTEGER freq;
  static int have_freq = 0;
  if (!have_freq) {
    if (!QueryPerformanceFrequency(&freq) || freq.QuadPart == 0) {
      return (double)clock() / (double)CLOCKS_PER_SEC;
    }
    have_freq = 1;
  }
  LARGE_INTEGER now;
  QueryPerformanceCounter(&now);
  return (double)now.QuadPart / (double)freq.QuadPart;
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
  }
  return (double)clock() / (double)CLOCKS_PER_SEC;
#endif
}

static int os_time(lua_State *L, TValue *args, int nargs) {
  if (nargs >= 1 && !ttisnil(args[0])) {
    Table *t = lua_checktable(L, args, nargs, 1);
    struct tm tmv;
    memset(&tmv, 0, sizeof(tmv));
    TValue y = table_getstr(L->vm, t, "year");
    TValue mo = table_getstr(L->vm, t, "month");
    TValue d = table_getstr(L->vm, t, "day");
    if (ttisnil(y) || ttisnil(mo) || ttisnil(d))
      lua_runerror(L, "field 'year', 'month', or 'day' missing in date table");
    tmv.tm_year = (int)lua_checkinteger(L, &y, 1, 1) - 1900;
    tmv.tm_mon = (int)lua_checkinteger(L, &mo, 1, 1) - 1;
    tmv.tm_mday = (int)lua_checkinteger(L, &d, 1, 1);
    TValue h = table_getstr(L->vm, t, "hour");
    TValue mi = table_getstr(L->vm, t, "min");
    TValue s = table_getstr(L->vm, t, "sec");
    tmv.tm_hour = ttisnil(h) ? 12 : (int)lua_checkinteger(L, &h, 1, 1);
    tmv.tm_min = ttisnil(mi) ? 0 : (int)lua_checkinteger(L, &mi, 1, 1);
    tmv.tm_sec = ttisnil(s) ? 0 : (int)lua_checkinteger(L, &s, 1, 1);
    TValue isdst = table_getstr(L->vm, t, "isdst");
    tmv.tm_isdst = ttisnil(isdst) ? -1 : (truthy(isdst) ? 1 : 0);
    time_t tt = mktime(&tmv);
    if (tt == (time_t)-1) { lua_ts_push(L, tv_nil()); return 1; }
    lua_ts_push(L, tv_int((int64_t)tt));
    return 1;
  }
  lua_ts_push(L, tv_int((int64_t)time(NULL)));
  return 1;
}

static void set_date_field(VM *vm, Table *t, const char *name, int64_t v) {
  table_setstr(vm, t, name, tv_int(v));
}

static int os_date(lua_State *L, TValue *args, int nargs) {
  const char *fmt = lua_optlstring(L, args, nargs, 1, "%c", NULL);
  int64_t tt = nargs >= 2 && !ttisnil(args[1]) ? lua_checkinteger(L, args, nargs, 2) : (int64_t)time(NULL);
  time_t t = (time_t)tt;
  int utc = 0;
  if (fmt[0] == '!') { utc = 1; fmt++; }
  struct tm tmv;
  if (utc) {
    struct tm *p = gmtime(&t);
    if (!p) lua_runerror(L, "date result cannot be represented");
    tmv = *p;
  } else {
    struct tm *p = localtime(&t);
    if (!p) lua_runerror(L, "date result cannot be represented");
    tmv = *p;
  }
  if (strcmp(fmt, "*t") == 0) {
    Table *tab = table_new(L->vm);
    set_date_field(L->vm, tab, "year", tmv.tm_year + 1900);
    set_date_field(L->vm, tab, "month", tmv.tm_mon + 1);
    set_date_field(L->vm, tab, "day", tmv.tm_mday);
    set_date_field(L->vm, tab, "hour", tmv.tm_hour);
    set_date_field(L->vm, tab, "min", tmv.tm_min);
    set_date_field(L->vm, tab, "sec", tmv.tm_sec);
    set_date_field(L->vm, tab, "wday", tmv.tm_wday + 1);
    set_date_field(L->vm, tab, "yday", tmv.tm_yday + 1);
    table_setstr(L->vm, tab, "isdst", tv_bool(tmv.tm_isdst > 0));
    lua_ts_push(L, tv_table(tab));
    return 1;
  }
  char buf[256];
  size_t n = strftime(buf, sizeof(buf), fmt, &tmv);
  if (n == 0 && fmt[0] != '\0') {
    /* possibly the result was empty or the buffer too small */
    char *big = (char *)malloc(65536);
    if (!big) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    n = strftime(big, 65536, fmt, &tmv);
    TString *s = ts_new(L->vm, big, n);
    free(big);
    lua_ts_push(L, tv_str(s));
    return 1;
  }
  lua_ts_push(L, tv_str(ts_new(L->vm, buf, n)));
  return 1;
}

static int os_clock(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_ts_push(L, tv_num(lua_clock_seconds()));
  return 1;
}

/* Arm or clear the VM's work-time deadline (absolute ms on the os.clock()
 * scale; 0 disables). The stdlib calls this when its work-time budget is on
 * so a coroutine stuck in a long loop can yield at a loop back-edge. */
static int os_set_work_deadline(lua_State *L, TValue *args, int nargs) {
  double ms = 0.0;
  if (nargs >= 1 && (args[0].tt == TV_NUM || args[0].tt == TV_INT)) {
    ms = args[0].tt == TV_INT ? (double)args[0].u.i : args[0].u.n;
  }
  L->vm->work_deadline_ms = ms > 0.0 ? ms : 0.0;
  L->vm->work_ticks = 0;
  return 0;
}

/* Arm or clear the VM's warp-timer deadline (absolute ms on the os.clock()
 * scale; 0 disables). The stdlib arms it while a warp ("run without screen
 * refresh") procedure is running so a long warp loop yields at a loop
 * back-edge after the 500 ms warp timer, the way scratch-vm's sequencer
 * does, instead of freezing the host window until the loop finishes. */
static int os_set_warp_deadline(lua_State *L, TValue *args, int nargs) {
  double ms = 0.0;
  if (nargs >= 1 && (args[0].tt == TV_NUM || args[0].tt == TV_INT)) {
    ms = args[0].tt == TV_INT ? (double)args[0].u.i : args[0].u.n;
  }
  L->vm->warp_deadline_ms = ms > 0.0 ? ms : 0.0;
  L->vm->work_ticks = 0;
  return 0;
}

static int os_getenv(lua_State *L, TValue *args, int nargs) {
  const char *name = lua_checklstring(L, args, nargs, 1, NULL);
  const char *v = getenv(name);
  if (!v) { lua_ts_push(L, tv_nil()); return 1; }
  lua_ts_push(L, tv_str(ts_newz(L->vm, v)));
  return 1;
}

static int os_setenv(lua_State *L, TValue *args, int nargs) {
  const char *name = lua_checklstring(L, args, nargs, 1, NULL);
  const char *value = lua_checklstring(L, args, nargs, 2, NULL);
  slc_setenv(name, value);
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int os_exit(lua_State *L, TValue *args, int nargs) {
  int code = 0;
  if (nargs >= 1 && !ttisnil(args[0])) {
    if (args[0].tt == TV_BOOL) code = args[0].u.b ? 0 : 1;
    else code = (int)lua_checkinteger(L, args, nargs, 1);
  }
  fflush(stdout);
  exit(code);
}

static int os_difftime(lua_State *L, TValue *args, int nargs) {
  int64_t a = lua_checkinteger(L, args, nargs, 1);
  int64_t b = nargs >= 2 && !ttisnil(args[1]) ? lua_checkinteger(L, args, nargs, 2) : 0;
  lua_ts_push(L, tv_num(difftime((time_t)a, (time_t)b)));
  return 1;
}

static int os_remove(lua_State *L, TValue *args, int nargs) {
  const char *path = lua_checklstring(L, args, nargs, 1, NULL);
  if (remove(path) != 0) {
    lua_ts_push(L, tv_nil());
    lua_ts_push(L, tv_str(ts_newz(L->vm, "cannot remove file")));
    lua_ts_push(L, tv_int(1));
    return 3;
  }
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int os_rename(lua_State *L, TValue *args, int nargs) {
  const char *from = lua_checklstring(L, args, nargs, 1, NULL);
  const char *to = lua_checklstring(L, args, nargs, 2, NULL);
  if (rename(from, to) != 0) {
    lua_ts_push(L, tv_nil());
    lua_ts_push(L, tv_str(ts_newz(L->vm, "cannot rename file")));
    lua_ts_push(L, tv_int(1));
    return 3;
  }
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int os_tmpname(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  char buf[256];
  snprintf(buf, sizeof(buf), "/tmp/slc_%ld_%d", (long)time(NULL), (int)rand());
  lua_ts_push(L, tv_str(ts_newz(L->vm, buf)));
  return 1;
}

void lua_open_os(lua_State *L) {
  VM *vm = L->vm;
  Table *t = table_new(vm);
  table_setstr(vm, vm->globals, "os", tv_table(t));
  lua_register_field(vm, t, "time", os_time);
  lua_register_field(vm, t, "date", os_date);
  lua_register_field(vm, t, "clock", os_clock);
  lua_register_field(vm, t, "set_work_deadline", os_set_work_deadline);
  lua_register_field(vm, t, "set_warp_deadline", os_set_warp_deadline);
  lua_register_field(vm, t, "getenv", os_getenv);
  lua_register_field(vm, t, "setenv", os_setenv);
  lua_register_field(vm, t, "exit", os_exit);
  lua_register_field(vm, t, "difftime", os_difftime);
  lua_register_field(vm, t, "remove", os_remove);
  lua_register_field(vm, t, "rename", os_rename);
  lua_register_field(vm, t, "tmpname", os_tmpname);
}

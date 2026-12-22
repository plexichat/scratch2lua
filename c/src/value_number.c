#include "value_internal.h"

#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <ctype.h>

#define INT64_MAX_V ((int64_t)0x7fffffffffffffffLL)
#define INT64_MIN_V ((int64_t)(-0x7fffffffffffffffLL - 1))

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

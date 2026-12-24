/* lib_fast_pen.c - pen color string parsing and cache lookup helpers. */
#include "lib_fast.h"
#include "lib_fast_pen.h"

int fast_pen_is_infinity_str(TString *s) {
  size_t a = 0, b = s->len;
  while (a < b && is_space_byte((unsigned char)s->data[a])) a++;
  while (b > a && is_space_byte((unsigned char)s->data[b - 1])) b--;
  size_t tlen = b - a;
  return (tlen == 8 && memcmp(s->data + a, "Infinity", 8) == 0) ||
         (tlen == 9 && (memcmp(s->data + a, "+Infinity", 9) == 0 ||
                        memcmp(s->data + a, "-Infinity", 9) == 0));
}

static int hex_digit(unsigned char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

static int parse_hex_pair(const char *p, size_t len, int *out) {
  size_t i = 0;
  while (i < len && is_space_byte((unsigned char)p[i])) i++;
  int neg = 0;
  if (i < len && (p[i] == '+' || p[i] == '-')) {
    neg = p[i] == '-';
    i++;
  }
  int digits = 0;
  int value = 0;
  while (i < len) {
    int d = hex_digit((unsigned char)p[i]);
    if (d < 0) break;
    value = value * 16 + d;
    digits++;
    i++;
  }
  if (digits == 0) return 0;
  while (i < len && is_space_byte((unsigned char)p[i])) i++;
  if (i != len) return 0;
  *out = neg ? -value : value;
  return 1;
}

int fast_pen_parse_hex_color(TString *s, double *r, double *g, double *b) {
  const char *p = s->data + 1;
  size_t len = s->len - 1;
  int rv, gv, bv;
  if (len == 3) {
    char pair[2];
    pair[0] = p[0]; pair[1] = p[0];
    if (!parse_hex_pair(pair, 2, &rv)) return 0;
    pair[0] = p[1]; pair[1] = p[1];
    if (!parse_hex_pair(pair, 2, &gv)) return 0;
    pair[0] = p[2]; pair[1] = p[2];
    if (!parse_hex_pair(pair, 2, &bv)) return 0;
  } else if (len == 6) {
    if (!parse_hex_pair(p, 2, &rv)) return 0;
    if (!parse_hex_pair(p + 2, 2, &gv)) return 0;
    if (!parse_hex_pair(p + 4, 2, &bv)) return 0;
  } else {
    return 0;
  }
  *r = rv; *g = gv; *b = bv;
  return 1;
}

uint32_t fast_pen_color_key_hash(TValue k) {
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

TValue fast_pen_color_cache_get(Table *cache, TValue key) {
  TValue k = key;
  if (k.tt == TV_NUM && k.u.n >= -9223372036854775808.0 &&
      k.u.n < 9223372036854775808.0) {
    int64_t i = (int64_t)k.u.n;
    if ((double)i == k.u.n) { k.tt = TV_INT; k.u.i = i; }
  }
  TableNode *n = table_find_node(cache, k, fast_pen_color_key_hash(k));
  return n != NULL ? n->value : tv_nil();
}

#include "gc_internal.h"

#include <stdlib.h>
#include <string.h>
#include <stdarg.h>

/* ---------- strings ---------- */

static uint32_t str_hash(const char *s, size_t len) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < len; i++) {
    h ^= (unsigned char)s[i];
    h *= 16777619u;
  }
  return h;
}

static void intern_grow(VM *vm) {
  size_t newsize = vm->intern_size * 2;
  TString **nw = (TString **)calloc(newsize, sizeof(TString *));
  if (!nw) gc_oom();
  for (size_t i = 0; i < vm->intern_size; i++) {
    TString *s = vm->intern[i];
    while (s) {
      TString *nx = s->hnext;
      size_t h = s->hash & (newsize - 1);
      s->hnext = nw[h];
      nw[h] = s;
      s = nx;
    }
  }
  free(vm->intern);
  vm->intern = nw;
  vm->intern_size = newsize;
}

/* Only short strings are interned. Long strings are compared by content in
 * raw_equal, and hashing every byte of a growing buffer on each concatenation
 * turns string building into O(n^2) work for no benefit. */
uint32_t ts_hash(TString *s) {
  if (s->hash == 0 && s->len > 0) s->hash = str_hash(s->data, s->len);
  return s->hash;
}

static TString *intern_short(VM *vm, const char *s, size_t len) {
  uint32_t h = str_hash(s, len);
  size_t bi = h & (vm->intern_size - 1);
  for (TString *p = vm->intern[bi]; p; p = p->hnext) {
    if (p->hash == h && p->len == len && memcmp(p->data, s, len) == 0)
      return p;
  }
  TString *ts = (TString *)gc_alloc(vm, sizeof(TString) + len + 1, GC_STRING);
  ts->hash = h;
  ts->len = len;
  if (len) memcpy(ts->data, s, len);
  ts->data[len] = '\0';
  ts->hnext = vm->intern[bi];
  vm->intern[bi] = ts;
  vm->intern_count++;
  if (vm->intern_count > vm->intern_size * 3 / 4) intern_grow(vm);
  return ts;
}

TString *ts_new(VM *vm, const char *s, size_t len) {
  if (len <= 1) {
    TString **slot = len == 0 ? &vm->empty_str : &vm->char_str[(unsigned char)s[0]];
    TString *ts = *slot;
    if (ts != NULL) return ts;
    ts = intern_short(vm, s, len);
    *slot = ts;
    return ts;
  }
  if (len > SHORT_STRING_MAX) {
    TString *ts = (TString *)gc_alloc_raw(vm, sizeof(TString) + len + 1, GC_STRING);
    ts->hash = 0;   /* computed on demand if the string is ever a table key */
    ts->len = len;
    if (len) memcpy(ts->data, s, len);
    ts->data[len] = 0;
    ts->hnext = NULL;
    return ts;
  }
  return intern_short(vm, s, len);
}

TString *ts_newz(VM *vm, const char *s) {
  return ts_new(vm, s, strlen(s));
}

TString *ts_cat(VM *vm, TString *a, TString *b) {
  size_t n = a->len + b->len;
  if (n <= SHORT_STRING_MAX) {
    char tmp[SHORT_STRING_MAX + 1];
    if (a->len) memcpy(tmp, a->data, a->len);
    if (b->len) memcpy(tmp + a->len, b->data, b->len);
    return ts_new(vm, tmp, n);
  }
  /* Long results are never interned, so build the object directly instead of
   * copying through a temporary buffer. */
  TString *r = (TString *)gc_alloc_raw(vm, sizeof(TString) + n + 1, GC_STRING);
  if (a->len) memcpy(r->data, a->data, a->len);
  if (b->len) memcpy(r->data + a->len, b->data, b->len);
  r->data[n] = 0;
  r->len = n;
  r->hash = 0;
  r->hnext = NULL;
  return r;
}

void intern_remove(VM *vm, TString *s) {
  if (s->len > SHORT_STRING_MAX) return;
  if (s->len == 0) {
    if (vm->empty_str == s) vm->empty_str = NULL;
  } else if (s->len == 1) {
    unsigned char c = (unsigned char)s->data[0];
    if (vm->char_str[c] == s) vm->char_str[c] = NULL;
  }
  size_t bi = s->hash & (vm->intern_size - 1);
  TString **pp = &vm->intern[bi];
  while (*pp) {
    if (*pp == s) {
      *pp = s->hnext;
      vm->intern_count--;
      return;
    }
    pp = &(*pp)->hnext;
  }
}

/* ---------- buffers ---------- */

void buf_init(Buf *b, VM *vm) {
  b->b = b->init;
  b->len = 0;
  b->cap = sizeof(b->init);
  b->vm = vm;
  b->init[0] = '\0';
}

static void buf_grow(Buf *b, size_t need) {
  if (b->len + need + 1 <= b->cap) return;
  size_t ncap = b->cap * 2;
  while (ncap < b->len + need + 1) ncap *= 2;
  char *nb;
  if (b->b == b->init) {
    nb = (char *)malloc(ncap);
    if (!nb) gc_oom();
    memcpy(nb, b->b, b->len);
  } else {
    nb = (char *)realloc(b->b, ncap);
    if (!nb) gc_oom();
  }
  b->b = nb;
  b->cap = ncap;
}

void buf_add(Buf *b, const char *s, size_t len) {
  if (!len) return;
  buf_grow(b, len);
  memcpy(b->b + b->len, s, len);
  b->len += len;
  b->b[b->len] = '\0';
}

void buf_addz(Buf *b, const char *s) {
  buf_add(b, s, strlen(s));
}

void buf_addc(Buf *b, char c) {
  buf_grow(b, 1);
  b->b[b->len++] = c;
  b->b[b->len] = '\0';
}

void buf_addf(Buf *b, const char *fmt, ...) {
  char tmp[512];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
  va_end(ap);
  if (n < 0) return;
  if ((size_t)n < sizeof(tmp)) {
    buf_add(b, tmp, (size_t)n);
  } else {
    char *big = (char *)malloc((size_t)n + 1);
    if (!big) gc_oom();
    va_start(ap, fmt);
    vsnprintf(big, (size_t)n + 1, fmt, ap);
    va_end(ap);
    buf_add(b, big, (size_t)n);
    free(big);
  }
}

TString *buf_str(Buf *b) {
  return ts_new(b->vm, b->b, b->len);
}

char *buf_cstr(Buf *b) {
  buf_grow(b, 0);
  b->b[b->len] = '\0';
  return b->b;
}

void buf_free(Buf *b) {
  if (b->b != b->init) free(b->b);
  b->b = b->init;
  b->len = 0;
  b->cap = sizeof(b->init);
}

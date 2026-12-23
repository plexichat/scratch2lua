#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stdarg.h>
#include <math.h>

#define MAXCAPTURES 32
#define MAXPATDEPTH 200

typedef struct Capture {
  const char *init;
  ptrdiff_t len;
} Capture;

typedef struct MatchState {
  lua_State *L;
  const char *src_init;
  const char *src_end;
  const char *p_end;
  int matchdepth;
  int level;
  Capture capture[MAXCAPTURES];
} MatchState;

static const char *match(MatchState *ms, const char *s, const char *p);

static l_noret pat_error(MatchState *ms, const char *msg) {
  lua_error_msg(ms->L, msg);
}

static int check_capture(MatchState *ms, int l) {
  l -= '1';
  if (l < 0 || l >= ms->level || ms->capture[l].len == -1)
    lua_runerror(ms->L, "invalid capture index %%%d", l + 1);
  return l;
}

static int capture_to_close(MatchState *ms) {
  int level = ms->level;
  for (level--; level >= 0; level--)
    if (ms->capture[level].len == -1) return level;
  lua_runerror(ms->L, "invalid pattern capture");
}

static const char *classend(MatchState *ms, const char *p) {
  switch (*p++) {
    case '%':
      if (p == ms->p_end) pat_error(ms, "malformed pattern (ends with '%')");
      return p + 1;
    case '[': {
      if (*p == '^') p++;
      do {
        if (p == ms->p_end) pat_error(ms, "malformed pattern (missing ']')");
        if (*(p++) == '%' && p < ms->p_end) p++;
      } while (*p != ']');
      return p + 1;
    }
    default:
      return p;
  }
}

static int match_class(int c, int cl) {
  int res;
  switch (tolower(cl)) {
    case 'a': res = isalpha(c); break;
    case 'c': res = iscntrl(c); break;
    case 'd': res = isdigit(c); break;
    case 'g': res = isgraph(c); break;
    case 'l': res = islower(c); break;
    case 'p': res = ispunct(c); break;
    case 's': res = isspace(c); break;
    case 'u': res = isupper(c); break;
    case 'w': res = isalnum(c); break;
    case 'x': res = isxdigit(c); break;
    case 'z': res = (c == 0); break;
    default: return (cl == c);
  }
  if (isupper(cl)) res = !res;
  return res;
}

static int matchbracketclass(int c, const char *p, const char *ec) {
  int sig = 1;
  if (*(p + 1) == '^') { sig = 0; p++; }
  while (++p < ec) {
    if (*p == '%') {
      p++;
      if (match_class(c, (unsigned char)*p)) return sig;
    } else if (*(p + 1) == '-' && p + 2 < ec) {
      p += 2;
      if ((unsigned char)*(p - 2) <= c && c <= (unsigned char)*p) return sig;
    } else if ((unsigned char)*p == c) {
      return sig;
    }
  }
  return !sig;
}

static int singlematch(MatchState *ms, const char *s, const char *p, const char *ep) {
  if (s >= ms->src_end) return 0;
  int c = (unsigned char)*s;
  switch (*p) {
    case '.': return 1;
    case '%': return match_class(c, (unsigned char)ep[-1]);
    case '[': return matchbracketclass(c, p, ep - 1);
    default: return (unsigned char)*p == c;
  }
}

static const char *matchbalance(MatchState *ms, const char *s, const char *p) {
  if (p + 1 >= ms->p_end) pat_error(ms, "malformed pattern (missing arguments to '%b')");
  if (s >= ms->src_end || *s != *p) return NULL;
  int b = *p, e = *(p + 1);
  int cont = 1;
  while (++s < ms->src_end) {
    if (*s == e) {
      if (--cont == 0) return s + 1;
    } else if (*s == b) cont++;
  }
  return NULL;
}

static const char *max_expand(MatchState *ms, const char *s, const char *p, const char *ep) {
  ptrdiff_t i = 0;
  while (singlematch(ms, s + i, p, ep)) i++;
  while (i >= 0) {
    const char *res = match(ms, s + i, ep + 1);
    if (res) return res;
    i--;
  }
  return NULL;
}

static const char *min_expand(MatchState *ms, const char *s, const char *p, const char *ep) {
  for (;;) {
    const char *res = match(ms, s, ep + 1);
    if (res != NULL) return res;
    if (singlematch(ms, s, p, ep)) s++;
    else return NULL;
  }
}

static const char *start_capture(MatchState *ms, const char *s, const char *p, int what) {
  if (ms->level >= MAXCAPTURES) lua_runerror(ms->L, "too many captures");
  ms->capture[ms->level].init = s;
  ms->capture[ms->level].len = what;
  ms->level++;
  const char *res = match(ms, s, p);
  if (!res) ms->level--;
  return res;
}

static const char *end_capture(MatchState *ms, const char *s, const char *p) {
  int l = capture_to_close(ms);
  ms->capture[l].len = s - ms->capture[l].init;
  const char *res = match(ms, s, p);
  if (!res) ms->capture[l].len = -1;
  return res;
}

static const char *match_capture(MatchState *ms, const char *s, int l) {
  l = check_capture(ms, l);
  size_t len = (size_t)ms->capture[l].len;
  if ((size_t)(ms->src_end - s) >= len &&
      memcmp(ms->capture[l].init, s, len) == 0)
    return s + len;
  return NULL;
}

static const char *match(MatchState *ms, const char *s, const char *p) {
  if (ms->matchdepth-- == 0) pat_error(ms, "pattern too complex");
  while (p != ms->p_end) {
    switch (*p) {
      case '(':
        if (p + 1 < ms->p_end && *(p + 1) == ')')
          s = start_capture(ms, s, p + 2, -2);
        else
          s = start_capture(ms, s, p + 1, -1);
        ms->matchdepth++;
        return s;
      case ')':
        s = end_capture(ms, s, p + 1);
        ms->matchdepth++;
        return s;
      case '$':
        if (p + 1 == ms->p_end) {
          ms->matchdepth++;
          return (s == ms->src_end) ? s : NULL;
        }
        goto dflt;
      case '%': {
        switch (*(p + 1)) {
          case 'b':
            s = matchbalance(ms, s, p + 2);
            if (!s) { ms->matchdepth++; return NULL; }
            p += 4;
            continue;
          case 'f': {
            p += 2;
            if (*p != '[') pat_error(ms, "missing '[' after '%f' in pattern");
            const char *ep = classend(ms, p);
            int previous = (s == ms->src_init) ? 0 : (unsigned char)*(s - 1);
            int current = (s < ms->src_end) ? (unsigned char)*s : 0;
            if (!matchbracketclass(previous, p, ep - 1) &&
                matchbracketclass(current, p, ep - 1)) {
              p = ep;
              continue;
            }
            ms->matchdepth++;
            return NULL;
          }
          case '0': case '1': case '2': case '3': case '4':
          case '5': case '6': case '7': case '8': case '9': {
            const char *res = match_capture(ms, s, (unsigned char)*(p + 1));
            if (!res) { ms->matchdepth++; return NULL; }
            s = res;
            p += 2;
            continue;
          }
          default:
            goto dflt;
        }
      }
      default:
      dflt: {
        const char *ep = classend(ms, p);
        if (!singlematch(ms, s, p, ep)) {
          if (*ep == '*' || *ep == '?' || *ep == '-') {
            p = ep + 1;
            continue;
          }
          ms->matchdepth++;
          return NULL;
        }
        switch (*ep) {
          case '?': {
            const char *res = match(ms, s + 1, ep + 1);
            if (res) { ms->matchdepth++; return res; }
            p = ep + 1;
            continue;
          }
          case '+':
            s = max_expand(ms, s + 1, p, ep);
            break;
          case '*':
            s = max_expand(ms, s, p, ep);
            break;
          case '-':
            s = min_expand(ms, s, p, ep);
            break;
          default:
            s++;
            p = ep;
            continue;
        }
        ms->matchdepth++;
        return s;
      }
    }
    if (!s) { ms->matchdepth++; return NULL; }
  }
  ms->matchdepth++;
  return s;
}

static void push_captures(MatchState *ms, const char *s, const char *e, int whole_if_none) {
  lua_State *L = ms->L;
  int n = (ms->level == 0 && whole_if_none) ? 1 : ms->level;
  for (int i = 0; i < n; i++) {
    if (ms->level == 0) {
      lua_ts_push(L, tv_str(ts_new(L->vm, s, (size_t)(e - s))));
    } else {
      Capture *c = &ms->capture[i];
      if (c->len == -1) lua_runerror(L, "unfinished capture");
      if (c->len == -2) lua_ts_push(L, tv_int((int64_t)(c->init - ms->src_init) + 1));
      else lua_ts_push(L, tv_str(ts_new(L->vm, c->init, (size_t)c->len)));
    }
  }
}

static int has_specials(const char *p, size_t len) {
  const char *specials = "^$*+?.([%-";
  for (size_t i = 0; i < len; i++)
    if (strchr(specials, p[i])) return 1;
  return 0;
}

static void init_ms(MatchState *ms, lua_State *L, TString *s, TString *p) {
  ms->L = L;
  ms->src_init = s->data;
  ms->src_end = s->data + s->len;
  ms->p_end = p->data + p->len;
  ms->matchdepth = MAXPATDEPTH;
  ms->level = 0;
}

static int str_find_aux(lua_State *L, TValue *args, int nargs, int find) {
  size_t slen, plen;
  const char *s = lua_checklstring(L, args, nargs, 1, &slen);
  const char *p = lua_checklstring(L, args, nargs, 2, &plen);
  int64_t init = lua_optinteger(L, args, nargs, 3, 1);
  if (init < 0) init = (int64_t)slen + init + 1;
  if (init < 1) init = 1;
  if (init > (int64_t)slen + 1) { lua_ts_push(L, tv_nil()); return 1; }
  int plain = find && nargs >= 4 && truthy(args[3]);
  if (find && (plain || !has_specials(p, plen))) {
    size_t start = (size_t)init - 1;
    if (plen == 0) {
      lua_ts_push(L, tv_int(init));
      lua_ts_push(L, tv_int(init - 1));
      return 2;
    }
    for (size_t i = start; i + plen <= slen; i++) {
      if (memcmp(s + i, p, plen) == 0) {
        lua_ts_push(L, tv_int((int64_t)i + 1));
        lua_ts_push(L, tv_int((int64_t)(i + plen)));
        return 2;
      }
    }
    lua_ts_push(L, tv_nil());
    return 1;
  }
  TString *ts = ts_new(L->vm, s, slen);
  TString *tp = ts_new(L->vm, p, plen);
  MatchState ms;
  init_ms(&ms, L, ts, tp);
  const char *pp = tp->data;
  int anchor = (*pp == '^');
  if (anchor) pp++;
  const char *s1 = ts->data + init - 1;
  do {
    ms.level = 0;
    ms.matchdepth = MAXPATDEPTH;
    const char *e = match(&ms, s1, pp);
    if (e) {
      if (find) {
        lua_ts_push(L, tv_int((int64_t)(s1 - ts->data) + 1));
        lua_ts_push(L, tv_int((int64_t)(e - ts->data)));
        push_captures(&ms, NULL, NULL, 0);
        return 2 + (ms.level > 0 ? ms.level : 0);
      }
      push_captures(&ms, s1, e, 1);
      return ms.level > 0 ? ms.level : 1;
    }
  } while (s1++ < ms.src_end && !anchor);
  lua_ts_push(L, tv_nil());
  return 1;
}

static int str_find(lua_State *L, TValue *args, int nargs) { return str_find_aux(L, args, nargs, 1); }
static int str_match(lua_State *L, TValue *args, int nargs) { return str_find_aux(L, args, nargs, 0); }

static int gmatch_aux(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  if (!L->cfunc || L->cfunc->nup < 3) lua_runerror(L, "bad gmatch iterator");
  TValue sv = L->cfunc->up[0];
  TValue pv = L->cfunc->up[1];
  int64_t pos = L->cfunc->up[2].u.i;
  if (sv.tt != TV_STR || pv.tt != TV_STR) return 0;
  TString *s = vstr(sv);
  TString *p = vstr(pv);
  if (pos < 0) pos = 0;
  if ((size_t)pos > s->len) return 0;
  const char *src = s->data + pos;
  while (src <= s->data + s->len) {
    MatchState ms;
    init_ms(&ms, L, s, p);
    const char *e = match(&ms, src, p->data);
    if (e) {
      int64_t newpos = (int64_t)(e - s->data);
      if (e == src) newpos++;
      L->cfunc->up[2] = tv_int(newpos);
      push_captures(&ms, src, e, 1);
      return ms.level > 0 ? ms.level : 1;
    }
    src++;
  }
  return 0;
}

static int str_gmatch(lua_State *L, TValue *args, int nargs) {
  size_t slen, plen;
  const char *s = lua_checklstring(L, args, nargs, 1, &slen);
  const char *p = lua_checklstring(L, args, nargs, 2, &plen);
  int64_t init = lua_optinteger(L, args, nargs, 3, 1);
  if (init < 0) init = (int64_t)slen + init + 1;
  if (init < 1) init = 1;
  if (init > (int64_t)slen + 1) init = (int64_t)slen + 1;
  CClosure *cl = lua_new_cclosure(L->vm, gmatch_aux, "gmatch", 3);
  cl->up[0] = tv_str(ts_new(L->vm, s, slen));
  cl->up[1] = tv_str(ts_new(L->vm, p, plen));
  cl->up[2] = tv_int(init - 1);
  lua_ts_push(L, tv_cclosure(cl));
  return 1;
}

static void add_replacement(lua_State *L, Buf *b, TValue repl, MatchState *ms,
                            const char *src, const char *e) {
  if (repl.tt == TV_STR || repl.tt == TV_INT || repl.tt == TV_NUM) {
    TString *r = (repl.tt == TV_STR) ? vstr(repl) : v_num2str(L->vm, repl);
    for (size_t i = 0; i < r->len; i++) {
      char c = r->data[i];
      if (c != '%') { buf_addc(b, c); continue; }
      i++;
      if (i >= r->len) lua_runerror(L, "invalid use of '%' in replacement string");
      char d = r->data[i];
      if (d == '%') { buf_addc(b, '%'); continue; }
      if (d == '0') { buf_add(b, src, (size_t)(e - src)); continue; }
      if (d >= '1' && d <= '9') {
        int l = check_capture(ms, d);
        if (ms->capture[l].len < 0) lua_runerror(L, "invalid capture index %%%c", d);
        buf_add(b, ms->capture[l].init, (size_t)ms->capture[l].len);
        continue;
      }
      lua_runerror(L, "invalid use of '%' in replacement string");
    }
    return;
  }
  TValue res;
  if (ttistable(repl)) {
    TValue key;
    if (ms->level == 0) key = tv_str(ts_new(L->vm, src, (size_t)(e - src)));
    else {
      Capture *c = &ms->capture[0];
      if (c->len == -2) key = tv_int((int64_t)(c->init - ms->src_init) + 1);
      else if (c->len < 0) lua_runerror(L, "unfinished capture");
      else key = tv_str(ts_new(L->vm, c->init, (size_t)c->len));
    }
    res = v_getindex(L, repl, key, "table");
  } else if (ttisfunction(repl)) {
    int base = L->tstop;
    lua_ts_push(L, repl);
    int abase = L->tstop;
    push_captures(ms, src, e, 1);
    int nargs = L->tstop - abase;
    lua_call_at(L, repl, abase, nargs);
    res = L->tstop > abase ? L->ts[abase] : tv_nil();
    lua_pop_to(L, base);
  } else {
    lua_runerror(L, "invalid replacement value (a %s)", v_typename(repl));
  }
  if (ttisnil(res) || (res.tt == TV_BOOL && !res.u.b)) {
    buf_add(b, src, (size_t)(e - src));
  } else if (res.tt == TV_STR) {
    buf_add(b, vstr(res)->data, vstr(res)->len);
  } else if (res.tt == TV_INT || res.tt == TV_NUM) {
    TString *s = v_num2str(L->vm, res);
    buf_add(b, s->data, s->len);
  } else {
    lua_runerror(L, "invalid replacement value (a %s)", v_typename(res));
  }
}

static int str_gsub(lua_State *L, TValue *args, int nargs) {
  size_t slen, plen;
  const char *s = lua_checklstring(L, args, nargs, 1, &slen);
  const char *p = lua_checklstring(L, args, nargs, 2, &plen);
  if (nargs < 3) lua_argerror(L, 3, "value expected");
  TValue repl = args[2];
  if (!(repl.tt == TV_STR || repl.tt == TV_INT || repl.tt == TV_NUM ||
        ttistable(repl) || ttisfunction(repl)))
    lua_argerror(L, 3, "string/function/table expected");
  int64_t maxn = lua_optinteger(L, args, nargs, 4, (int64_t)slen + 1);
  if (maxn < 0) maxn = 0;
  TString *ts = ts_new(L->vm, s, slen);
  TString *tp = ts_new(L->vm, p, plen);
  MatchState ms;
  init_ms(&ms, L, ts, tp);
  const char *pp = tp->data;
  int anchor = (*pp == '^');
  if (anchor) pp++;
  const char *src = ts->data;
  const char *lastmatch = NULL;
  int64_t n = 0;
  Buf b;
  buf_init(&b, L->vm);
  while (n < maxn) {
    ms.level = 0;
    ms.matchdepth = MAXPATDEPTH;
    const char *e = match(&ms, src, pp);
    if (e && e != lastmatch) {
      n++;
      add_replacement(L, &b, repl, &ms, src, e);
      src = lastmatch = e;
    } else if (src < ms.src_end) {
      buf_addc(&b, *src++);
    } else {
      break;
    }
    if (anchor) break;
  }
  if (src < ms.src_end) buf_add(&b, src, (size_t)(ms.src_end - src));
  TString *r = buf_str(&b);
  buf_free(&b);
  lua_ts_push(L, tv_str(r));
  lua_ts_push(L, tv_int(n));
  return 2;
}

/* ---------------- basic string functions ---------------- */

static int str_len(lua_State *L, TValue *args, int nargs) {
  size_t len;
  lua_checklstring(L, args, nargs, 1, &len);
  lua_ts_push(L, tv_int((int64_t)len));
  return 1;
}

static int str_sub(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  int64_t i = lua_optinteger(L, args, nargs, 2, 1);
  int64_t j = lua_optinteger(L, args, nargs, 3, -1);
  if (i < 0) i = (int64_t)len + i + 1; else if (i == 0) i = 1;
  if (j < 0) j = (int64_t)len + j + 1;
  if (i < 1) i = 1;
  if (j > (int64_t)len) j = (int64_t)len;
  if (i > j) { lua_ts_push(L, tv_str(ts_newz(L->vm, ""))); return 1; }
  lua_ts_push(L, tv_str(ts_new(L->vm, s + i - 1, (size_t)(j - i + 1))));
  return 1;
}

static int str_byte(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  int64_t i = lua_optinteger(L, args, nargs, 2, 1);
  int64_t j = lua_optinteger(L, args, nargs, 3, i);
  if (i < 0) i = (int64_t)len + i + 1;
  if (j < 0) j = (int64_t)len + j + 1;
  if (i < 1) i = 1;
  if (j > (int64_t)len) j = (int64_t)len;
  int n = 0;
  for (int64_t k = i; k <= j; k++) {
    lua_ts_push(L, tv_int((unsigned char)s[k - 1]));
    n++;
  }
  return n;
}

static int str_char(lua_State *L, TValue *args, int nargs) {
  Buf b;
  buf_init(&b, L->vm);
  for (int i = 0; i < nargs; i++) {
    int64_t c = lua_checkinteger(L, args, nargs, i + 1);
    if (c < 0 || c > 255) lua_argerror(L, i + 1, "value out of range");
    buf_addc(&b, (char)c);
  }
  TString *s = buf_str(&b);
  buf_free(&b);
  lua_ts_push(L, tv_str(s));
  return 1;
}

static int str_rep(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  int64_t n = lua_checkinteger(L, args, nargs, 2);
  size_t seplen = 0;
  const char *sep = lua_optlstring(L, args, nargs, 3, "", &seplen);
  if (n <= 0) { lua_ts_push(L, tv_str(ts_newz(L->vm, ""))); return 1; }
  if ((uint64_t)n > (uint64_t)(~(size_t)0) / (len + seplen + 1))
    lua_runerror(L, "resulting string too large");
  Buf b;
  buf_init(&b, L->vm);
  for (int64_t i = 0; i < n; i++) {
    if (i) buf_add(&b, sep, seplen);
    buf_add(&b, s, len);
  }
  TString *r = buf_str(&b);
  buf_free(&b);
  lua_ts_push(L, tv_str(r));
  return 1;
}

static int str_lower(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  char stackbuf[128];
  char *tmp = len <= sizeof(stackbuf) ? stackbuf : (char *)malloc(len + 1);
  if (!tmp) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    tmp[i] = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : (char)tolower(c);
  }
  TString *r = ts_new(L->vm, tmp, len);
  if (tmp != stackbuf) free(tmp);
  lua_ts_push(L, tv_str(r));
  return 1;
}

static int str_upper(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  char stackbuf[128];
  char *tmp = len <= sizeof(stackbuf) ? stackbuf : (char *)malloc(len + 1);
  if (!tmp) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  for (size_t i = 0; i < len; i++) {
    unsigned char c = (unsigned char)s[i];
    tmp[i] = (c >= 'a' && c <= 'z') ? (char)(c - 32) : (char)toupper(c);
  }
  TString *r = ts_new(L->vm, tmp, len);
  if (tmp != stackbuf) free(tmp);
  lua_ts_push(L, tv_str(r));
  return 1;
}

static int str_reverse(lua_State *L, TValue *args, int nargs) {
  size_t len;
  const char *s = lua_checklstring(L, args, nargs, 1, &len);
  char stackbuf[128];
  char *tmp = len <= sizeof(stackbuf) ? stackbuf : (char *)malloc(len + 1);
  if (!tmp) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  for (size_t i = 0; i < len; i++) tmp[i] = s[len - i - 1];
  TString *r = ts_new(L->vm, tmp, len);
  if (tmp != stackbuf) free(tmp);
  lua_ts_push(L, tv_str(r));
  return 1;
}

/* ---------------- format ---------------- */

static void add_quoted(Buf *b, TString *s) {
  buf_addc(b, '"');
  for (size_t i = 0; i < s->len; i++) {
    unsigned char c = (unsigned char)s->data[i];
    switch (c) {
      case '"': case '\\': buf_addc(b, '\\'); buf_addc(b, (char)c); break;
      case '\n': buf_addc(b, '\\'); buf_addc(b, '\n'); break;
      case '\r': buf_addz(b, "\\r"); break;
      case '\0': buf_addz(b, "\\0"); break;
      default:
        if (iscntrl(c)) {
          if (i + 1 < s->len && isdigit((unsigned char)s->data[i + 1]))
            buf_addf(b, "\\%03d", (int)c);
          else
            buf_addf(b, "\\%d", (int)c);
        } else {
          buf_addc(b, (char)c);
        }
    }
  }
  buf_addc(b, '"');
}

static int get_format_arg(lua_State *L, TValue *args, int nargs, int *argi) {
  (void)args;
  if (*argi > nargs)
    lua_argerror(L, *argi, "no value");
  return (*argi)++;
}

static int fmt_int64(char *out, int64_t v) {
  char *p = out;
  uint64_t u;
  if (v < 0) { *p++ = '-'; u = (uint64_t)0 - (uint64_t)v; }
  else u = (uint64_t)v;
  char tmp[20];
  int n = 0;
  do { tmp[n++] = (char)('0' + (int)(u % 10)); u /= 10; } while (u);
  while (n) *p++ = tmp[--n];
  return (int)(p - out);
}

static int fmt_u64(char *out, uint64_t u) {
  char tmp[20];
  int n = 0;
  do { tmp[n++] = (char)('0' + (int)(u % 10)); u /= 10; } while (u);
  for (int i = 0; i < n; i++) out[i] = tmp[n - 1 - i];
  return n;
}

static int fmt_hex64(char *out, uint64_t v, int upper) {
  const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef";
  char tmp[16];
  int n = 0;
  do { tmp[n++] = digits[v & 15]; v >>= 4; } while (v);
  for (int i = 0; i < n; i++) out[i] = tmp[n - 1 - i];
  return n;
}

static int str_format(lua_State *L, TValue *args, int nargs) {
  size_t flen;
  const char *fmt = lua_checklstring(L, args, nargs, 1, &flen);
  /* Fast path for a format that is exactly one simple conversion, the shape
   * of the hot calls in generated code ("%.10f", "%d", "%s"). */
  if (flen >= 2 && fmt[0] == '%' && nargs >= 2) {
    size_t k = 1;
    int prec = -1;
    if (fmt[k] == '.') {
      k++;
      size_t ds = k;
      prec = 0;
      while (k < flen && isdigit((unsigned char)fmt[k])) {
        prec = prec * 10 + (fmt[k] - '0');
        k++;
      }
      if (k == ds) prec = -1;
    }
    if (k == flen - 1 && prec <= 99) {
      char conv = fmt[k];
      TValue av = args[1];
      if (conv == 'f' && prec >= 0 && (av.tt == TV_NUM || av.tt == TV_INT)) {
        double v = av.tt == TV_NUM ? av.u.n : (double)av.u.i;
        char tmp[512];
        int n = snprintf(tmp, sizeof(tmp), "%.*f", prec, v);
        if (n > 0) {
          size_t len = (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1;
          lua_ts_push(L, tv_str(ts_new(L->vm, tmp, len)));
          return 1;
        }
      } else if (conv == 'd' && prec < 0 && av.tt == TV_INT) {
        char tmp[24];
        int n = fmt_int64(tmp, av.u.i);
        lua_ts_push(L, tv_str(ts_new(L->vm, tmp, (size_t)n)));
        return 1;
      } else if (conv == 's' && prec < 0 && av.tt == TV_STR) {
        lua_ts_push(L, av);
        return 1;
      }
    }
  }
  Buf b;
  buf_init(&b, L->vm);
  int argi = 2;
  static const char spaces[100] =
      "                                                                                                    ";
  for (size_t i = 0; i < flen; i++) {
    if (fmt[i] != '%') {
      size_t start = i;
      while (i < flen && fmt[i] != '%') i++;
      buf_add(&b, fmt + start, i - start);
      if (i >= flen) break;
    }
    i++;
    if (i < flen && fmt[i] == '%') { buf_addc(&b, '%'); continue; }
    size_t spec_start = i;
    while (i < flen && strchr("-+ #0", fmt[i])) i++;
    int simple = i == spec_start;
    int width = 0;
    while (i < flen && isdigit((unsigned char)fmt[i])) {
      width = width * 10 + (fmt[i] - '0');
      i++;
    }
    if (width) simple = 0;
    int prec = -1;
    if (i < flen && fmt[i] == '.') {
      i++;
      prec = 0;
      while (i < flen && isdigit((unsigned char)fmt[i])) {
        prec = prec * 10 + (fmt[i] - '0');
        i++;
      }
    }
    if (i >= flen) { buf_free(&b); lua_argerror(L, argi, "no value"); }
    char conv = fmt[i];
    if (width > 99 || prec > 99) { buf_free(&b); lua_runerror(L, "format width or precision too long"); }
    switch (conv) {
      case 'd': case 'i': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue av = args[ai - 1];
        if (simple && av.tt == TV_INT) {
          char tmp[24];
          int n = fmt_int64(tmp, av.u.i);
          buf_add(&b, tmp, (size_t)n);
          break;
        }
        int64_t v = lua_checkinteger(L, args, nargs, ai);
        char spec[64];
        int sp = 0;
        spec[sp++] = '%';
        for (size_t k = spec_start; k < i; k++) spec[sp++] = fmt[k];
        spec[sp++] = 'l'; spec[sp++] = 'l'; spec[sp++] = 'd'; spec[sp] = 0;
        char tmp[512];
        int n = snprintf(tmp, sizeof(tmp), spec, (long long)v);
        if (n > 0) buf_add(&b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
        break;
      }
      case 'u': case 'o': case 'x': case 'X': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue av = args[ai - 1];
        if (simple && av.tt == TV_INT) {
          char tmp[24];
          int n;
          if (conv == 'x' || conv == 'X') n = fmt_hex64(tmp, (uint64_t)av.u.i, conv == 'X');
          else if (conv == 'u') n = fmt_u64(tmp, (uint64_t)av.u.i);
          else n = snprintf(tmp, sizeof(tmp), "%llo", (unsigned long long)(uint64_t)av.u.i);
          if (n > 0) buf_add(&b, tmp, (size_t)n);
          break;
        }
        int64_t v = lua_checkinteger(L, args, nargs, ai);
        char spec[64];
        int sp = 0;
        spec[sp++] = '%';
        for (size_t k = spec_start; k < i; k++) spec[sp++] = fmt[k];
        spec[sp++] = 'l'; spec[sp++] = 'l'; spec[sp++] = conv; spec[sp] = 0;
        char tmp[512];
        int n = snprintf(tmp, sizeof(tmp), spec, (unsigned long long)(uint64_t)v);
        if (n > 0) buf_add(&b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
        break;
      }
      case 'c': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue av = args[ai - 1];
        if (simple && av.tt == TV_INT) {
          buf_addc(&b, (char)(int)av.u.i);
          break;
        }
        int64_t v = lua_checkinteger(L, args, nargs, ai);
        char spec[64];
        int sp = 0;
        spec[sp++] = '%';
        for (size_t k = spec_start; k < i; k++) spec[sp++] = fmt[k];
        spec[sp++] = 'c'; spec[sp] = 0;
        char tmp[512];
        int n = snprintf(tmp, sizeof(tmp), spec, (int)v);
        if (n > 0) buf_add(&b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
        break;
      }
      case 'f': case 'e': case 'E': case 'g': case 'G':
      case 'a': case 'A': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue av = args[ai - 1];
        if (simple && (av.tt == TV_NUM || av.tt == TV_INT)) {
          double v = av.tt == TV_NUM ? av.u.n : (double)av.u.i;
          const char *fs;
          switch (conv) {
            case 'f': fs = "%.*f"; break;
            case 'e': fs = "%.*e"; break;
            case 'E': fs = "%.*E"; break;
            case 'g': fs = "%.*g"; break;
            case 'G': fs = "%.*G"; break;
            case 'a': fs = "%.*a"; break;
            default: fs = "%.*A"; break;
          }
          char tmp[512];
          int n = snprintf(tmp, sizeof(tmp), fs, prec, v);
          if (n > 0) buf_add(&b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
          break;
        }
        double v = lua_checknumber(L, args, nargs, ai);
        char spec[64];
        int sp = 0;
        spec[sp++] = '%';
        for (size_t k = spec_start; k < i; k++) spec[sp++] = fmt[k];
        spec[sp++] = conv; spec[sp] = 0;
        char tmp[512];
        int n = snprintf(tmp, sizeof(tmp), spec, v);
        if (n > 0) buf_add(&b, tmp, (size_t)n < sizeof(tmp) ? (size_t)n : sizeof(tmp) - 1);
        break;
      }
      case 'q': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue v = args[ai - 1];
        if (v.tt != TV_STR) lua_argerror(L, ai, "string expected");
        add_quoted(&b, vstr(v));
        break;
      }
      case 's': {
        int ai = get_format_arg(L, args, nargs, &argi);
        TValue av = args[ai - 1];
        if (simple && av.tt == TV_STR) {
          TString *s = vstr(av);
          size_t n = s->len;
          if (prec >= 0 && (size_t)prec < n) n = (size_t)prec;
          buf_add(&b, s->data, n);
          break;
        }
        TString *s = v_tostring(L, av);
        size_t n = s->len;
        if (prec >= 0 && (size_t)prec < n) n = (size_t)prec;
        int left = 0;
        for (size_t k = spec_start; k < i; k++) if (fmt[k] == '-') left = 1;
        int pad = width > (int)n ? width - (int)n : 0;
        if (!left && pad > 0) buf_add(&b, spaces, (size_t)pad);
        buf_add(&b, s->data, n);
        if (left && pad > 0) buf_add(&b, spaces, (size_t)pad);
        break;
      }
      default:
        buf_free(&b);
        lua_runerror(L, "invalid conversion '%.*s' to 'format'",
                     (int)(i - spec_start + 2), fmt + spec_start - 1);
    }
  }
  TString *r = buf_str(&b);
  buf_free(&b);
  lua_ts_push(L, tv_str(r));
  return 1;
}

static int str_dump(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_runerror(L, "string.dump is not supported by the C interpreter");
}

static int str_pack(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_runerror(L, "string.pack is not supported by the C interpreter");
}
static int str_unpack(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_runerror(L, "string.unpack is not supported by the C interpreter");
}
static int str_packsize(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  lua_runerror(L, "string.packsize is not supported by the C interpreter");
}

void lua_open_string(lua_State *L) {
  VM *vm = L->vm;
  Table *s = table_new(vm);
  table_setstr(vm, vm->globals, "string", tv_table(s));
  lua_register_field(vm, s, "len", str_len);
  lua_register_field(vm, s, "sub", str_sub);
  lua_register_field(vm, s, "byte", str_byte);
  lua_register_field(vm, s, "char", str_char);
  lua_register_field(vm, s, "rep", str_rep);
  lua_register_field(vm, s, "lower", str_lower);
  lua_register_field(vm, s, "upper", str_upper);
  lua_register_field(vm, s, "reverse", str_reverse);
  lua_register_field(vm, s, "format", str_format);
  lua_register_field(vm, s, "find", str_find);
  lua_register_field(vm, s, "match", str_match);
  lua_register_field(vm, s, "gmatch", str_gmatch);
  lua_register_field(vm, s, "gsub", str_gsub);
  lua_register_field(vm, s, "dump", str_dump);
  lua_register_field(vm, s, "pack", str_pack);
  lua_register_field(vm, s, "unpack", str_unpack);
  lua_register_field(vm, s, "packsize", str_packsize);
  Table *meta = table_new(vm);
  table_setstr(vm, meta, "__index", tv_table(s));
  table_setstr(vm, meta, "__metatable", tv_str(ts_newz(vm, "string")));
  vm->stringmeta = meta;
}

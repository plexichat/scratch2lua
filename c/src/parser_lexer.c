#include "lua.h"
#include "parser_internal.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stdio.h>

/* ---------------- chunk memory ---------------- */

void *chunk_alloc(Chunk *c, size_t sz) {
  sz = (sz + 15u) & ~(size_t)15u;
  ArenaBlock *b = c->arena;
  if (!b || b->used + sz > b->cap) {
    size_t cap = 8192;
    if (cap < sz) cap = sz;
    ArenaBlock *nb = (ArenaBlock *)malloc(sizeof(ArenaBlock) + cap);
    if (!nb) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    nb->next = c->arena;
    nb->used = 0;
    nb->cap = cap;
    c->arena = nb;
    b = nb;
  }
  void *p = b->data + b->used;
  b->used += sz;
  memset(p, 0, sz);
  return p;
}

TString *parser_intern(Parser *P, const char *s, size_t len) {
  Chunk *c = P->chunk;
  /* Only short strings are interned by the VM, but the parser resolves names by
   * pointer identity, so a long identifier must still map to one TString per
   * chunk.  Long strings are rare as names, and matching them by content here
   * keeps `local function` names longer than SHORT_STRING_MAX resolvable. */
  if (len > SHORT_STRING_MAX) {
    for (int i = 0; i < c->nstrs; i++) {
      TString *t = c->strs[i];
      if (t->len == len && memcmp(t->data, s, len) == 0) return t;
    }
  }
  TString *ts = ts_new(P->vm, s, len);
  if (c->nstrs >= c->capstrs) {
    int nc = c->capstrs ? c->capstrs * 2 : 64;
    TString **ns = (TString **)realloc(c->strs, (size_t)nc * sizeof(TString *));
    if (!ns) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    c->strs = ns;
    c->capstrs = nc;
  }
  c->strs[c->nstrs++] = ts;
  return ts;
}

void chunk_free(Chunk *c) {
  ArenaBlock *b = c->arena;
  while (b) {
    ArenaBlock *n = b->next;
    free(b);
    b = n;
  }
  free(c->strs);
  free(c->name);
  free(c);
}

/* ---------------- lexer ---------------- */

static int lx_cur(Lexer *lx) {
  if (lx->pos >= lx->len) return 0;
  return (unsigned char)lx->src[lx->pos];
}

static int lx_at(Lexer *lx, size_t off) {
  if (lx->pos + off >= lx->len) return 0;
  return (unsigned char)lx->src[lx->pos + off];
}

static void lx_newline(Lexer *lx) {
  int c = lx_cur(lx);
  lx->pos++;
  if (lx->pos < lx->len) {
    int c2 = lx_cur(lx);
    if ((c == '\r' && c2 == '\n') || (c == '\n' && c2 == '\r')) lx->pos++;
  }
  lx->line++;
}

static int long_bracket_level(Lexer *lx) {
  if (lx_cur(lx) != '[') return -1;
  size_t p = lx->pos + 1;
  int level = 0;
  while (p < lx->len && lx->src[p] == '=') { level++; p++; }
  if (p < lx->len && lx->src[p] == '[') return level;
  return -1;
}

static void read_long_string(Lexer *lx, Buf *b, int level, int keep) {
  lx->pos += (size_t)level + 2;
  if (lx_cur(lx) == '\n' || lx_cur(lx) == '\r') lx_newline(lx);
  for (;;) {
    if (lx->pos >= lx->len)
      parser_error(lx->P, "unfinished long string (starting at line %d)", lx->line);
    int c = lx_cur(lx);
    if (c == ']') {
      size_t p = lx->pos + 1;
      int lv = 0;
      while (p < lx->len && lx->src[p] == '=') { lv++; p++; }
      if (lv == level && p < lx->len && lx->src[p] == ']') {
        lx->pos = p + 1;
        return;
      }
      if (keep) buf_addc(b, (char)c);
      lx->pos++;
    } else if (c == '\n' || c == '\r') {
      lx_newline(lx);
      if (keep) buf_addc(b, '\n');
    } else {
      if (keep) buf_addc(b, (char)c);
      lx->pos++;
    }
  }
}

static void skip_space(Lexer *lx) {
  for (;;) {
    int c = lx_cur(lx);
    if (c == '\n' || c == '\r') { lx_newline(lx); continue; }
    if (c == ' ' || c == '\t' || c == '\v' || c == '\f') { lx->pos++; continue; }
    if (c == '-' && lx_at(lx, 1) == '-') {
      lx->pos += 2;
      int lv = long_bracket_level(lx);
      if (lv >= 0) {
        read_long_string(lx, NULL, lv, 0);
      } else {
        while (lx->pos < lx->len && lx_cur(lx) != '\n' && lx_cur(lx) != '\r') lx->pos++;
      }
      continue;
    }
    break;
  }
}

static int keyword_type(TString *s) {
  static const struct { const char *name; int type; } kw[] = {
    {"and", TK_AND}, {"break", TK_BREAK}, {"do", TK_DO}, {"else", TK_ELSE},
    {"elseif", TK_ELSEIF}, {"end", TK_END}, {"false", TK_FALSE}, {"for", TK_FOR},
    {"function", TK_FUNCTION}, {"goto", TK_GOTO}, {"if", TK_IF}, {"in", TK_IN},
    {"local", TK_LOCAL}, {"nil", TK_NIL}, {"not", TK_NOT}, {"or", TK_OR},
    {"repeat", TK_REPEAT}, {"return", TK_RETURN}, {"then", TK_THEN},
    {"true", TK_TRUE}, {"until", TK_UNTIL}, {"while", TK_WHILE}
  };
  for (size_t i = 0; i < sizeof(kw) / sizeof(kw[0]); i++) {
    size_t n = strlen(kw[i].name);
    if (s->len == n && memcmp(s->data, kw[i].name, n) == 0) return kw[i].type;
  }
  return TK_NAME;
}

static void read_short_string(Lexer *lx, int quote, Token *t) {
  Buf b;
  buf_init(&b, lx->vm);
  lx->pos++;
  for (;;) {
    if (lx->pos >= lx->len)
      parser_error(lx->P, "unfinished string (starting at line %d)", t->line);
    int c = lx_cur(lx);
    if (c == quote) { lx->pos++; break; }
    if (c == '\n' || c == '\r')
      parser_error(lx->P, "unfinished string (starting at line %d)", t->line);
    if (c == '\\') {
      lx->pos++;
      if (lx->pos >= lx->len) parser_error(lx->P, "unfinished string");
      int e = lx_cur(lx);
      switch (e) {
        case 'a': buf_addc(&b, '\a'); lx->pos++; break;
        case 'b': buf_addc(&b, '\b'); lx->pos++; break;
        case 'f': buf_addc(&b, '\f'); lx->pos++; break;
        case 'n': buf_addc(&b, '\n'); lx->pos++; break;
        case 'r': buf_addc(&b, '\r'); lx->pos++; break;
        case 't': buf_addc(&b, '\t'); lx->pos++; break;
        case 'v': buf_addc(&b, '\v'); lx->pos++; break;
        case '\\': buf_addc(&b, '\\'); lx->pos++; break;
        case '"': buf_addc(&b, '"'); lx->pos++; break;
        case '\'': buf_addc(&b, '\''); lx->pos++; break;
        case '\n': case '\r': lx_newline(lx); buf_addc(&b, '\n'); break;
        case 'z': {
          lx->pos++;
          for (;;) {
            int ec = lx_cur(lx);
            if (ec == '\n' || ec == '\r') { lx_newline(lx); continue; }
            if (ec == ' ' || ec == '\t' || ec == '\v' || ec == '\f') { lx->pos++; continue; }
            break;
          }
          break;
        }
        case 'x': {
          lx->pos++;
          int h1 = 0, h2 = 0;
          int c1 = lx_cur(lx);
          if (c1 >= '0' && c1 <= '9') h1 = c1 - '0';
          else if (c1 >= 'a' && c1 <= 'f') h1 = c1 - 'a' + 10;
          else if (c1 >= 'A' && c1 <= 'F') h1 = c1 - 'A' + 10;
          else parser_error(lx->P, "hexadecimal digit expected");
          lx->pos++;
          int c2 = lx_cur(lx);
          if (c2 >= '0' && c2 <= '9') h2 = c2 - '0';
          else if (c2 >= 'a' && c2 <= 'f') h2 = c2 - 'a' + 10;
          else if (c2 >= 'A' && c2 <= 'F') h2 = c2 - 'A' + 10;
          else parser_error(lx->P, "hexadecimal digit expected");
          lx->pos++;
          buf_addc(&b, (char)((h1 << 4) | h2));
          break;
        }
        case 'u': {
          lx->pos++;
          if (lx_cur(lx) != '{') parser_error(lx->P, "missing '{' in UTF-8 escape");
          lx->pos++;
          uint32_t cp = 0;
          int nd = 0;
          for (;;) {
            int h = lx_cur(lx);
            int hv = -1;
            if (h >= '0' && h <= '9') hv = h - '0';
            else if (h >= 'a' && h <= 'f') hv = h - 'a' + 10;
            else if (h >= 'A' && h <= 'F') hv = h - 'A' + 10;
            else break;
            cp = cp * 16u + (uint32_t)hv;
            if (cp > 0x7FFFFFFFu) parser_error(lx->P, "UTF-8 value too large");
            nd++;
            lx->pos++;
          }
          if (nd == 0 || lx_cur(lx) != '}') parser_error(lx->P, "missing '}' in UTF-8 escape");
          lx->pos++;
          if (cp <= 0x7FFFFFFFu) slc_utf8_encode(&b, cp);
          break;
        }
        default: {
          if (e >= '0' && e <= '9') {
            int v = 0, n = 0;
            while (n < 3 && lx_cur(lx) >= '0' && lx_cur(lx) <= '9') {
              v = v * 10 + (lx_cur(lx) - '0');
              lx->pos++;
              n++;
            }
            if (v > 255) parser_error(lx->P, "decimal escape too large");
            buf_addc(&b, (char)v);
          } else {
            parser_error(lx->P, "invalid escape sequence '\\%c'", e);
          }
        }
      }
    } else {
      buf_addc(&b, (char)c);
      lx->pos++;
    }
  }
  t->s = parser_intern(lx->P, b.b, b.len);
  t->type = TK_STRING;
  buf_free(&b);
}

static void read_number(Lexer *lx, Token *t) {
  size_t start = lx->pos;
  int prev = 0;
  for (;;) {
    int c = lx_cur(lx);
    if (isalnum(c) || c == '.') {
      prev = c;
      lx->pos++;
    } else if ((c == '+' || c == '-') && (prev == 'e' || prev == 'E' || prev == 'p' || prev == 'P')) {
      prev = c;
      lx->pos++;
    } else {
      break;
    }
  }
  size_t n = lx->pos - start;
  TValue v;
  if (!lua_str2num(lx->src + start, n, &v)) {
    char tmp[80];
    size_t cn = n < sizeof(tmp) - 1 ? n : sizeof(tmp) - 1;
    memcpy(tmp, lx->src + start, cn);
    tmp[cn] = '\0';
    parser_error(lx->P, "malformed number near '%s'", tmp);
  }
  t->type = TK_NUMBER;
  t->tv = v;
}

void lex_next(Lexer *lx, Token *t) {
  skip_space(lx);
  t->line = lx->line;
  t->s = NULL;
  t->tv = tv_nil();
  if (lx->pos >= lx->len) { t->type = TK_EOF; return; }
  int c = lx_cur(lx);
  if (isalpha(c) || c == '_') {
    size_t start = lx->pos;
    while (lx->pos < lx->len) {
      int d = lx_cur(lx);
      if (!(isalnum(d) || d == '_')) break;
      lx->pos++;
    }
    TString *s = parser_intern(lx->P, lx->src + start, lx->pos - start);
    int kw = keyword_type(s);
    t->type = kw;
    t->s = s;
    return;
  }
  if (isdigit(c) || (c == '.' && isdigit(lx_at(lx, 1)))) {
    read_number(lx, t);
    return;
  }
  lx->pos++;
  switch (c) {
    case '"': case '\'':
      lx->pos--;
      read_short_string(lx, c, t);
      return;
    case '[': {
      lx->pos--;
      int lv = long_bracket_level(lx);
      if (lv >= 0) {
        Buf b;
        buf_init(&b, lx->vm);
        read_long_string(lx, &b, lv, 1);
        t->s = parser_intern(lx->P, b.b, b.len);
        t->type = TK_STRING;
        buf_free(&b);
        return;
      }
      lx->pos++;
      t->type = '[';
      return;
    }
    case '/':
      if (lx_cur(lx) == '/') { lx->pos++; t->type = TK_IDIV; return; }
      t->type = '/';
      return;
    case '~':
      if (lx_cur(lx) == '=') { lx->pos++; t->type = TK_NE; return; }
      t->type = '~';
      return;
    case '=':
      if (lx_cur(lx) == '=') { lx->pos++; t->type = TK_EQ; return; }
      t->type = '=';
      return;
    case '<':
      if (lx_cur(lx) == '=') { lx->pos++; t->type = TK_LE; return; }
      if (lx_cur(lx) == '<') { lx->pos++; t->type = TK_SHL; return; }
      t->type = '<';
      return;
    case '>':
      if (lx_cur(lx) == '=') { lx->pos++; t->type = TK_GE; return; }
      if (lx_cur(lx) == '>') { lx->pos++; t->type = TK_SHR; return; }
      t->type = '>';
      return;
    case '.':
      if (lx_cur(lx) == '.') {
        lx->pos++;
        if (lx_cur(lx) == '.') { lx->pos++; t->type = TK_DOTS; return; }
        t->type = TK_CONCAT;
        return;
      }
      t->type = '.';
      return;
    case ':':
      if (lx_cur(lx) == ':') { lx->pos++; t->type = TK_DBCOLON; return; }
      t->type = ':';
      return;
    default:
      t->type = c;
      return;
  }
}

const char *tok_name(int t) {
  static char buf[32];
  switch (t) {
    case TK_EOF: return "<eof>";
    case TK_NAME: return "<name>";
    case TK_NUMBER: return "<number>";
    case TK_STRING: return "<string>";
    case TK_AND: return "and";
    case TK_BREAK: return "break";
    case TK_DO: return "do";
    case TK_ELSE: return "else";
    case TK_ELSEIF: return "elseif";
    case TK_END: return "end";
    case TK_FALSE: return "false";
    case TK_FOR: return "for";
    case TK_FUNCTION: return "function";
    case TK_GOTO: return "goto";
    case TK_IF: return "if";
    case TK_IN: return "in";
    case TK_LOCAL: return "local";
    case TK_NIL: return "nil";
    case TK_NOT: return "not";
    case TK_OR: return "or";
    case TK_REPEAT: return "repeat";
    case TK_RETURN: return "return";
    case TK_THEN: return "then";
    case TK_TRUE: return "true";
    case TK_UNTIL: return "until";
    case TK_WHILE: return "while";
    case TK_IDIV: return "//";
    case TK_CONCAT: return "..";
    case TK_DOTS: return "...";
    case TK_EQ: return "==";
    case TK_GE: return ">=";
    case TK_LE: return "<=";
    case TK_NE: return "~=";
    case TK_SHL: return "<<";
    case TK_SHR: return ">>";
    case TK_DBCOLON: return "::";
    default:
      snprintf(buf, sizeof(buf), "'%c'", t);
      return buf;
  }
}

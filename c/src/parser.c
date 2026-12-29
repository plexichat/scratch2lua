#include "lua.h"
#include "parser_internal.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>

/* ---------------- parser helpers ---------------- */

static void nexttok(Parser *P) {
  if (P->has_ahead) {
    P->cur = P->ahead;
    P->has_ahead = 0;
  } else {
    lex_next(&P->lx, &P->cur);
  }
}

static Token *peektok(Parser *P) {
  if (!P->has_ahead) {
    lex_next(&P->lx, &P->ahead);
    P->has_ahead = 1;
  }
  return &P->ahead;
}

static int check(Parser *P, int t) { return P->cur.type == t; }

static int accept_tok(Parser *P, int t) {
  if (check(P, t)) { nexttok(P); return 1; }
  return 0;
}

static int check_member_name(Parser *P) {
  return check(P, TK_NAME) || check(P, TK_GOTO);
}

void parser_error(Parser *P, const char *fmt, ...) {
  char msg[1024];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  int line = P->cur.line ? P->cur.line : P->lx.line;
  snprintf(P->err, P->errlen, "%s:%d: %s", P->chunk->name, line, msg);
  vm_collect(P->vm);
  longjmp(P->jmp, 1);
}

static void expect_tok(Parser *P, int t) {
  if (!accept_tok(P, t))
    parser_error(P, "%s expected near '%s'", tok_name(t),
                 P->cur.type == TK_NAME ? P->cur.s->data :
                 P->cur.type == TK_STRING ? P->cur.s->data : tok_name(P->cur.type));
}

static Expr *new_expr(Parser *P, int kind, int line) {
  Expr *e = (Expr *)chunk_alloc(P->chunk, sizeof(Expr));
  e->kind = (uint8_t)kind;
  e->line = line;
  return e;
}

static Stmt *new_stmt(Parser *P, int kind, int line) {
  Stmt *s = (Stmt *)chunk_alloc(P->chunk, sizeof(Stmt));
  s->kind = (uint8_t)kind;
  s->line = line;
  return s;
}

static TString *str_const(Parser *P, const char *s) {
  return parser_intern(P, s, strlen(s));
}

/* ---------------- variable resolution ---------------- */

static int find_local(FuncState *fs, TString *name, int *slot) {
  for (int i = fs->nactive - 1; i >= 0; i--) {
    TString *local = fs->locals[i].name;
    if (local == name ||
        (local->len == name->len && memcmp(local->data, name->data, name->len) == 0)) {
      *slot = fs->locals[i].slot;
      return 1;
    }
  }
  return 0;
}

static int add_upval(Parser *P, FuncState *fs, int instack, int idx, TString *name) {
  for (int i = 0; i < fs->p->nupvals; i++) {
    if (fs->p->upvals[i].instack == instack && fs->p->upvals[i].idx == idx)
      return i;
  }
  if (fs->p->nupvals >= 255) parser_error(P, "too many upvalues");
  int i = fs->p->nupvals++;
  fs->p->upvals[i].instack = instack;
  fs->p->upvals[i].idx = idx;
  fs->p->upvals[i].name = name;
  return i;
}

static int find_upval(Parser *P, FuncState *fs, TString *name, int *idx) {
  if (!fs->prev) return 0;
  int slot;
  if (find_local(fs->prev, name, &slot)) {
    *idx = add_upval(P, fs, 1, slot, name);
    return 1;
  }
  int pidx;
  if (find_upval(P, fs->prev, name, &pidx)) {
    *idx = add_upval(P, fs, 0, pidx, name);
    return 1;
  }
  return 0;
}

static int add_local(Parser *P, FuncState *fs, TString *name) {
  if (fs->nactive >= 200) parser_error(P, "too many local variables");
  int slot = fs->maxslots++;
  if (fs->maxslots > fs->maxslotseen) fs->maxslotseen = fs->maxslots;
  fs->locals[fs->nactive].name = name;
  fs->locals[fs->nactive].slot = slot;
  fs->nactive++;
  return slot;
}

static void resolve_name(Parser *P, TString *name, NameRef *out) {
  FuncState *fs = P->fs;
  int slot, idx;
  if (find_local(fs, name, &slot)) {
    out->ref.kind = VR_LOCAL;
    out->ref.idx = slot;
    out->ref.name = name;
    out->has_env = 0;
    return;
  }
  if (find_upval(P, fs, name, &idx)) {
    out->ref.kind = VR_UPVAL;
    out->ref.idx = idx;
    out->ref.name = name;
    out->has_env = 0;
    return;
  }
  if (name->len == 4 && memcmp(name->data, "_ENV", 4) == 0) {
    out->ref.kind = VR_ENV;
    out->ref.idx = 0;
    out->ref.name = name;
    out->has_env = 0;
    return;
  }
  out->ref.kind = VR_GLOBAL;
  out->ref.idx = 0;
  out->ref.name = name;
  out->has_env = 0;
  TString *envname = str_const(P, "_ENV");
  if (find_local(fs, envname, &slot)) {
    out->env.kind = VR_LOCAL;
    out->env.idx = slot;
    out->env.name = envname;
    out->has_env = 1;
  } else if (find_upval(P, fs, envname, &idx)) {
    out->env.kind = VR_UPVAL;
    out->env.idx = idx;
    out->env.name = envname;
    out->has_env = 1;
  }
}

/* ---------------- expression lists ---------------- */

typedef struct ExprVec {
  Expr **v;
  int n, cap;
} ExprVec;

static void ev_push(ExprVec *v, Expr *e) {
  if (v->n >= v->cap) {
    int nc = v->cap ? v->cap * 2 : 8;
    Expr **nv = (Expr **)realloc(v->v, (size_t)nc * sizeof(Expr *));
    if (!nv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    v->v = nv;
    v->cap = nc;
  }
  v->v[v->n++] = e;
}

static Expr **ev_final(Parser *P, ExprVec *v, int *n) {
  *n = v->n;
  if (!v->n) { free(v->v); v->v = NULL; return NULL; }
  Expr **r = (Expr **)chunk_alloc(P->chunk, (size_t)v->n * sizeof(Expr *));
  memcpy(r, v->v, (size_t)v->n * sizeof(Expr *));
  free(v->v);
  v->v = NULL;
  return r;
}

static Expr *parse_expr(Parser *P, int limit);
static Stmt *parse_block(Parser *P);
static Proto *parse_funcbody(Parser *P, int ismethod, TString *name);

static Expr *parse_simple(Parser *P) {
  int line = P->cur.line;
  switch (P->cur.type) {
    case TK_NIL: { nexttok(P); return new_expr(P, E_NIL, line); }
    case TK_TRUE: { nexttok(P); return new_expr(P, E_TRUE, line); }
    case TK_FALSE: { nexttok(P); return new_expr(P, E_FALSE, line); }
    case TK_NUMBER: {
      Token t = P->cur;
      nexttok(P);
      Expr *e;
      if (t.tv.tt == TV_INT) {
        e = new_expr(P, E_INT, line);
        e->u.i.v = t.tv.u.i;
      } else {
        e = new_expr(P, E_NUM, line);
        e->u.n.v = t.tv.u.n;
      }
      return e;
    }
    case TK_STRING: {
      TString *s = P->cur.s;
      nexttok(P);
      Expr *e = new_expr(P, E_STR, line);
      e->u.s.s = s;
      return e;
    }
    case TK_DOTS: {
      if (!P->fs->p->is_vararg)
        parser_error(P, "cannot use '...' outside a vararg function");
      nexttok(P);
      return new_expr(P, E_VARARG, line);
    }
    case TK_FUNCTION: {
      nexttok(P);
      Proto *p = parse_funcbody(P, 0, NULL);
      Expr *e = new_expr(P, E_FUNCTION, line);
      e->u.func.proto = p;
      return e;
    }
    case '{': {
      nexttok(P);
      typedef struct { TableField *v; int n, cap; } FVec;
      FVec fv = {NULL, 0, 0};
      while (!check(P, '}')) {
        TableField f;
        memset(&f, 0, sizeof(f));
        if (check(P, '[')) {
          nexttok(P);
          f.kind = 1;
          f.key = parse_expr(P, 0);
          expect_tok(P, ']');
          expect_tok(P, '=');
          f.value = parse_expr(P, 0);
        } else if (check(P, TK_NAME) && peektok(P)->type == '=') {
          TString *name = P->cur.s;
          nexttok(P);
          nexttok(P);
          f.kind = 1;
          Expr *k = new_expr(P, E_STR, line);
          k->u.s.s = name;
          f.key = k;
          f.value = parse_expr(P, 0);
        } else {
          f.kind = 0;
          f.value = parse_expr(P, 0);
        }
        if (fv.n >= fv.cap) {
          int nc = fv.cap ? fv.cap * 2 : 8;
          TableField *nv = (TableField *)realloc(fv.v, (size_t)nc * sizeof(TableField));
          if (!nv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
          fv.v = nv;
          fv.cap = nc;
        }
        fv.v[fv.n++] = f;
        if (!accept_tok(P, ',') && !accept_tok(P, ';')) break;
      }
      expect_tok(P, '}');
      Expr *e = new_expr(P, E_TABLE, line);
      e->u.table.nfields = fv.n;
      if (fv.n) {
        TableField *fields = (TableField *)chunk_alloc(P->chunk, (size_t)fv.n * sizeof(TableField));
        memcpy(fields, fv.v, (size_t)fv.n * sizeof(TableField));
        e->u.table.fields = fields;
      }
      free(fv.v);
      return e;
    }
    default: {
      Expr *e = NULL;
      if (check(P, TK_NAME)) {
        e = new_expr(P, E_NAME, line);
        resolve_name(P, P->cur.s, &e->u.name.ref);
        nexttok(P);
      } else if (check(P, '(')) {
        nexttok(P);
        Expr *inner = parse_expr(P, 0);
        expect_tok(P, ')');
        e = new_expr(P, E_PAREN, line);
        e->u.paren.e = inner;
      } else {
        parser_error(P, "unexpected symbol near '%s'", tok_name(P->cur.type));
      }
      for (;;) {
        if (check(P, '[')) {
          nexttok(P);
          Expr *key = parse_expr(P, 0);
          expect_tok(P, ']');
          Expr *ix = new_expr(P, E_INDEX, line);
          ix->u.index.obj = e;
          ix->u.index.key = key;
          e = ix;
        } else if (check(P, '.')) {
          nexttok(P);
          if (!check_member_name(P)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
          Expr *key = new_expr(P, E_STR, P->cur.line);
          key->u.s.s = P->cur.s;
          nexttok(P);
          Expr *ix = new_expr(P, E_INDEX, line);
          ix->u.index.obj = e;
          ix->u.index.key = key;
          e = ix;
        } else if (check(P, ':')) {
          nexttok(P);
          if (!check_member_name(P)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
          TString *name = P->cur.s;
          nexttok(P);
          ExprVec av = {NULL, 0, 0};
          if (check(P, '(')) {
            nexttok(P);
            if (!check(P, ')')) {
              for (;;) {
                ev_push(&av, parse_expr(P, 0));
                if (!accept_tok(P, ',')) break;
              }
            }
            expect_tok(P, ')');
          } else if (check(P, '{') || check(P, TK_STRING)) {
            ev_push(&av, parse_simple(P));
          } else {
            parser_error(P, "function arguments expected");
          }
          Expr *call = new_expr(P, E_METHODCALL, line);
          call->u.mcall.obj = e;
          call->u.mcall.name = name;
          call->u.mcall.nargs = av.n;
          call->u.mcall.args = ev_final(P, &av, &call->u.mcall.nargs);
          e = call;
        } else if (check(P, '(') || check(P, '{') || check(P, TK_STRING)) {
          ExprVec av = {NULL, 0, 0};
          if (check(P, '(')) {
            nexttok(P);
            if (!check(P, ')')) {
              for (;;) {
                ev_push(&av, parse_expr(P, 0));
                if (!accept_tok(P, ',')) break;
              }
            }
            expect_tok(P, ')');
          } else {
            ev_push(&av, parse_simple(P));
          }
          Expr *call = new_expr(P, E_CALL, line);
          call->u.call.fn = e;
          call->u.call.nargs = av.n;
          call->u.call.args = ev_final(P, &av, &call->u.call.nargs);
          e = call;
        } else {
          break;
        }
      }
      return e;
    }
  }
}

static int binop_prio(int t, int *right) {
  *right = 0;
  switch (t) {
    case TK_OR: return 1;
    case TK_AND: return 2;
    case '<': case '>': case TK_LE: case TK_GE: case TK_NE: case TK_EQ: return 3;
    case '|': return 4;
    case '~': return 5;
    case '&': return 6;
    case TK_SHL: case TK_SHR: return 7;
    case TK_CONCAT: *right = 1; return 8;
    case '+': case '-': return 9;
    case '*': case '/': case TK_IDIV: case '%': return 10;
    case '^': *right = 1; return 12;
    default: return 0;
  }
}

static int binop_code(int t) {
  switch (t) {
    case '+': return B_ADD;
    case '-': return B_SUB;
    case '*': return B_MUL;
    case '/': return B_DIV;
    case TK_IDIV: return B_IDIV;
    case '%': return B_MOD;
    case '^': return B_POW;
    case TK_CONCAT: return B_CONCAT;
    case TK_EQ: return B_EQ;
    case TK_NE: return B_NE;
    case '<': return B_LT;
    case TK_LE: return B_LE;
    case '>': return B_GT;
    case TK_GE: return B_GE;
    case '&': return B_BAND;
    case '|': return B_BOR;
    case '~': return B_BXOR;
    case TK_SHL: return B_SHL;
    case TK_SHR: return B_SHR;
    case TK_AND: return B_AND;
    case TK_OR: return B_OR;
  }
  return 0;
}

static Expr *parse_expr(Parser *P, int limit) {
  Expr *e;
  int line = P->cur.line;
  if (check(P, '-') || check(P, TK_NOT) || check(P, '#') || check(P, '~')) {
    int op = P->cur.type;
    nexttok(P);
    Expr *a = parse_expr(P, 11);
    e = new_expr(P, E_UNOP, line);
    e->u.un.a = a;
    e->u.un.op = (op == '-') ? U_NEG : (op == TK_NOT) ? U_NOT : (op == '#') ? U_LEN : U_BNOT;
  } else {
    e = parse_simple(P);
  }
  for (;;) {
    int right;
    int prio = binop_prio(P->cur.type, &right);
    if (prio == 0 || prio <= limit) break;
    int op = P->cur.type;
    nexttok(P);
    Expr *b = parse_expr(P, right ? prio - 1 : prio);
    Expr *n = new_expr(P, E_BINOP, line);
    n->u.bin.op = binop_code(op);
    n->u.bin.a = e;
    n->u.bin.b = b;
    e = n;
  }
  return e;
}

/* ---------------- statements ---------------- */

static int block_follow(Parser *P) {
  switch (P->cur.type) {
    case TK_EOF: case TK_END: case TK_ELSE: case TK_ELSEIF: case TK_UNTIL:
      return 1;
    default: return 0;
  }
}

static Proto *parse_funcbody(Parser *P, int ismethod, TString *name) {
  Proto *p = (Proto *)chunk_alloc(P->chunk, sizeof(Proto));
  p->chunk = P->chunk;
  p->name = name;
  p->line = P->cur.line;
  p->nparams = 0;
  p->paramnames = (TString **)chunk_alloc(P->chunk, 255 * sizeof(TString *));
  p->is_vararg = 0;
  p->maxslots = 0;
  p->nupvals = 0;

  FuncState nfs;
  memset(&nfs, 0, sizeof(nfs));
  nfs.prev = P->fs;
  nfs.p = p;
  P->fs = &nfs;

  if (ismethod) {
    TString *selfname = str_const(P, "self");
    add_local(P, P->fs, selfname);
    p->paramnames[p->nparams++] = selfname;
  }
  expect_tok(P, '(');
  if (!check(P, ')')) {
    for (;;) {
      if (check(P, TK_DOTS)) {
        nexttok(P);
        p->is_vararg = 1;
        break;
      }
      if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
      TString *pn = P->cur.s;
      nexttok(P);
      add_local(P, P->fs, pn);
      p->paramnames[p->nparams++] = pn;
      if (!accept_tok(P, ',')) break;
    }
  }
  expect_tok(P, ')');
  p->body = parse_block(P);
  expect_tok(P, TK_END);
  p->maxslots = nfs.maxslotseen;
  P->fs = nfs.prev;
  return p;
}

static void parse_funcname(Parser *P, Expr **target, int *ismethod, TString **name) {
  if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
  int line = P->cur.line;
  *target = new_expr(P, E_NAME, line);
  resolve_name(P, P->cur.s, &(*target)->u.name.ref);
  nexttok(P);
  *ismethod = 0;
  *name = NULL;
  for (;;) {
    if (check(P, '.')) {
      nexttok(P);
      if (!check_member_name(P)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
      TString *field = P->cur.s;
      nexttok(P);
      Expr *key = new_expr(P, E_STR, line);
      key->u.s.s = field;
      Expr *ix = new_expr(P, E_INDEX, line);
      ix->u.index.obj = *target;
      ix->u.index.key = key;
      *target = ix;
      *name = field;
    } else if (check(P, ':')) {
      nexttok(P);
      if (!check_member_name(P)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
      TString *field = P->cur.s;
      nexttok(P);
      Expr *key = new_expr(P, E_STR, line);
      key->u.s.s = field;
      Expr *ix = new_expr(P, E_INDEX, line);
      ix->u.index.obj = *target;
      ix->u.index.key = key;
      *target = ix;
      *name = field;
      *ismethod = 1;
      break;
    } else {
      break;
    }
  }
  if (!*name) {
    /* simple name: use the name itself */
    if ((*target)->kind == E_NAME) *name = (*target)->u.name.ref.ref.name;
  }
}

static Stmt *parse_if(Parser *P) {
  int line = P->cur.line;
  nexttok(P);
  typedef struct { Expr *cond; Stmt *body; } Clause;
  Clause *cl = NULL;
  int n = 0, cap = 0;
  for (;;) {
    Expr *cond = parse_expr(P, 0);
    expect_tok(P, TK_THEN);
    Stmt *body = parse_block(P);
    if (n >= cap) {
      int nc = cap ? cap * 2 : 4;
      Clause *ncv = (Clause *)realloc(cl, (size_t)nc * sizeof(Clause));
      if (!ncv) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
      cl = ncv;
      cap = nc;
    }
    cl[n].cond = cond;
    cl[n].body = body;
    n++;
    if (accept_tok(P, TK_ELSEIF)) continue;
    break;
  }
  Stmt *elsebody = NULL;
  if (accept_tok(P, TK_ELSE)) elsebody = parse_block(P);
  expect_tok(P, TK_END);
  Stmt *s = new_stmt(P, S_IF, line);
  s->nclauses = n;
  s->conds = (Expr **)chunk_alloc(P->chunk, (size_t)n * sizeof(Expr *));
  s->blocks = (Stmt **)chunk_alloc(P->chunk, (size_t)n * sizeof(Stmt *));
  for (int i = 0; i < n; i++) { s->conds[i] = cl[i].cond; s->blocks[i] = cl[i].body; }
  s->elsebody = elsebody;
  free(cl);
  return s;
}

static Stmt *parse_for(Parser *P) {
  int line = P->cur.line;
  nexttok(P);
  if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
  TString *first = P->cur.s;
  nexttok(P);
  if (check(P, '=')) {
    nexttok(P);
    Expr *start = parse_expr(P, 0);
    expect_tok(P, ',');
    Expr *limit = parse_expr(P, 0);
    Expr *step = NULL;
    if (accept_tok(P, ',')) step = parse_expr(P, 0);
    expect_tok(P, TK_DO);
    FuncState *fs = P->fs;
    int base = fs->nactive;
    int base_slots = fs->maxslots;
    int slot = add_local(P, fs, first);
    fs->loopdepth++;
    Stmt *body = parse_block(P);
    fs->loopdepth--;
    fs->nactive = base;
    fs->maxslots = base_slots;
    expect_tok(P, TK_END);
    Stmt *s = new_stmt(P, S_NUMFOR, line);
    s->var = first;
    s->start = start;
    s->limit = limit;
    s->step = step;
    s->body = body;
    s->slots = (int *)chunk_alloc(P->chunk, sizeof(int));
    s->slots[0] = slot;
    s->nslots = 1;
    return s;
  }
  typedef struct { TString *name; int slot; } NameSlot;
  NameSlot names[200];
  int nn = 0;
  names[nn].name = first;
  nn++;
  while (accept_tok(P, ',')) {
    if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
    names[nn++].name = P->cur.s;
    nexttok(P);
  }
  expect_tok(P, TK_IN);
  ExprVec ev = {NULL, 0, 0};
  for (;;) {
    ev_push(&ev, parse_expr(P, 0));
    if (!accept_tok(P, ',')) break;
  }
  expect_tok(P, TK_DO);
  FuncState *fs = P->fs;
  int base = fs->nactive;
  int base_slots = fs->maxslots;
  Stmt *s = new_stmt(P, S_GENFOR, line);
  s->nslots = nn;
  s->slots = (int *)chunk_alloc(P->chunk, (size_t)nn * sizeof(int));
  s->names = (TString **)chunk_alloc(P->chunk, (size_t)nn * sizeof(TString *));
  s->nvars = nn;
  for (int i = 0; i < nn; i++) {
    s->names[i] = names[i].name;
    s->slots[i] = add_local(P, fs, names[i].name);
  }
  fs->loopdepth++;
  Stmt *body = parse_block(P);
  fs->loopdepth--;
  fs->nactive = base;
  fs->maxslots = base_slots;
  expect_tok(P, TK_END);
  s->exprs = ev_final(P, &ev, &s->nexprs);
  s->body = body;
  return s;
}

static Stmt *parse_stmt(Parser *P) {
  int line = P->cur.line;
  switch (P->cur.type) {
    case ';': nexttok(P); return NULL;
    case TK_IF: return parse_if(P);
    case TK_WHILE: {
      nexttok(P);
      Expr *cond = parse_expr(P, 0);
      expect_tok(P, TK_DO);
      P->fs->loopdepth++;
      Stmt *body = parse_block(P);
      P->fs->loopdepth--;
      expect_tok(P, TK_END);
      Stmt *s = new_stmt(P, S_WHILE, line);
      s->e = cond;
      s->body = body;
      return s;
    }
    case TK_REPEAT: {
      nexttok(P);
      FuncState *fs = P->fs;
      int base = fs->nactive;
      int base_slots = fs->maxslots;
      fs->loopdepth++;
      Stmt *body = parse_block(P);
      expect_tok(P, TK_UNTIL);
      Expr *cond = parse_expr(P, 0);
      fs->loopdepth--;
      fs->nactive = base;
      fs->maxslots = base_slots;
      Stmt *s = new_stmt(P, S_REPEAT, line);
      s->e = cond;
      s->body = body;
      return s;
    }
    case TK_DO: {
      nexttok(P);
      Stmt *body = parse_block(P);
      expect_tok(P, TK_END);
      Stmt *s = new_stmt(P, S_DO, line);
      s->body = body;
      return s;
    }
    case TK_FOR: return parse_for(P);
    case TK_FUNCTION: {
      nexttok(P);
      Expr *target;
      int ismethod;
      TString *fname;
      parse_funcname(P, &target, &ismethod, &fname);
      Proto *proto = parse_funcbody(P, ismethod, fname);
      Expr *fn = new_expr(P, E_FUNCTION, line);
      fn->u.func.proto = proto;
      Stmt *s = new_stmt(P, S_ASSIGN, line);
      s->nlhs = 1;
      s->lhs = (Expr **)chunk_alloc(P->chunk, sizeof(Expr *));
      s->lhs[0] = target;
      s->nrhs = 1;
      s->rhs = (Expr **)chunk_alloc(P->chunk, sizeof(Expr *));
      s->rhs[0] = fn;
      return s;
    }
    case TK_LOCAL: {
      nexttok(P);
      if (accept_tok(P, TK_FUNCTION)) {
        if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
        TString *name = P->cur.s;
        nexttok(P);
        int slot = add_local(P, P->fs, name);
        Proto *proto = parse_funcbody(P, 0, name);
        Stmt *s = new_stmt(P, S_LOCALFUNC, line);
        s->names = (TString **)chunk_alloc(P->chunk, sizeof(TString *));
        s->names[0] = name;
        s->nnames = 1;
        s->slots = (int *)chunk_alloc(P->chunk, sizeof(int));
        s->slots[0] = slot;
        s->nslots = 1;
        s->proto = proto;
        return s;
      }
      typedef struct { TString *name; } NameOnly;
      NameOnly names[200];
      int nn = 0;
      for (;;) {
        if (!check(P, TK_NAME)) parser_error(P, "<name> expected near '%s'", tok_name(P->cur.type));
        if (nn >= 200) parser_error(P, "too many local variables");
        names[nn++].name = P->cur.s;
        nexttok(P);
        if (!accept_tok(P, ',')) break;
      }
      ExprVec ev = {NULL, 0, 0};
      if (accept_tok(P, '=')) {
        for (;;) {
          ev_push(&ev, parse_expr(P, 0));
          if (!accept_tok(P, ',')) break;
        }
      }
      Stmt *s = new_stmt(P, S_LOCAL, line);
      s->nnames = nn;
      s->names = (TString **)chunk_alloc(P->chunk, (size_t)nn * sizeof(TString *));
      s->slots = (int *)chunk_alloc(P->chunk, (size_t)nn * sizeof(int));
      s->nslots = nn;
      for (int i = 0; i < nn; i++) {
        s->names[i] = names[i].name;
        s->slots[i] = add_local(P, P->fs, names[i].name);
      }
      s->rhs = ev_final(P, &ev, &s->nrhs);
      return s;
    }
    case TK_RETURN: {
      nexttok(P);
      ExprVec ev = {NULL, 0, 0};
      if (!block_follow(P) && !check(P, ';')) {
        for (;;) {
          ev_push(&ev, parse_expr(P, 0));
          if (!accept_tok(P, ',')) break;
        }
      }
      accept_tok(P, ';');
      Stmt *s = new_stmt(P, S_RETURN, line);
      s->rhs = ev_final(P, &ev, &s->nrhs);
      if (!block_follow(P))
        parser_error(P, "'end' expected near '%s'", tok_name(P->cur.type));
      return s;
    }
    case TK_BREAK: {
      nexttok(P);
      if (P->fs->loopdepth <= 0) parser_error(P, "break outside a loop");
      return new_stmt(P, S_BREAK, line);
    }
    case TK_GOTO:
      parser_error(P, "'goto' is not supported by the C interpreter");
      return NULL;
    case TK_DBCOLON:
      parser_error(P, "labels are not supported by the C interpreter");
      return NULL;
    default: break;
  }

  /* expression statement or assignment */
  Expr *first = parse_simple(P);
  if (check(P, '=') || check(P, ',')) {
    ExprVec lhs = {NULL, 0, 0};
    ev_push(&lhs, first);
    while (accept_tok(P, ',')) ev_push(&lhs, parse_simple(P));
    expect_tok(P, '=');
    ExprVec rhs = {NULL, 0, 0};
    for (;;) {
      ev_push(&rhs, parse_expr(P, 0));
      if (!accept_tok(P, ',')) break;
    }
    for (int i = 0; i < lhs.n; i++) {
      if (lhs.v[i]->kind != E_NAME && lhs.v[i]->kind != E_INDEX)
        parser_error(P, "syntax error near '='");
    }
    Stmt *s = new_stmt(P, S_ASSIGN, line);
    s->lhs = ev_final(P, &lhs, &s->nlhs);
    s->rhs = ev_final(P, &rhs, &s->nrhs);
    return s;
  }
  if (first->kind != E_CALL && first->kind != E_METHODCALL)
    parser_error(P, "syntax error near '%s'", tok_name(P->cur.type));
  Stmt *s = new_stmt(P, S_EXPR, line);
  s->e = first;
  return s;
}

static Stmt *parse_block(Parser *P) {
  FuncState *fs = P->fs;
  int base = fs->nactive;
  int base_slots = fs->maxslots;
  Stmt *head = NULL, **tail = &head;
  while (!block_follow(P)) {
    if (check(P, TK_RETURN) || check(P, TK_BREAK)) {
      Stmt *s = parse_stmt(P);
      if (s) { *tail = s; tail = &s->next; }
      break;
    }
    Stmt *s = parse_stmt(P);
    if (s) { *tail = s; tail = &s->next; }
  }
  fs->nactive = base;
  fs->maxslots = base_slots;
  return head;
}

/* ---------------- entry ---------------- */

Chunk *lua_parse(VM *vm, const char *src, size_t len, const char *chunkname, char *err, size_t errlen) {
  Chunk *c = (Chunk *)gc_alloc(vm, sizeof(Chunk), GC_CHUNK);
  c->root = NULL;
  c->strs = NULL;
  c->nstrs = c->capstrs = 0;
  c->arena = NULL;
  const char *name = chunkname;
  if (name && (name[0] == '@' || name[0] == '=')) name++;
  if (!name || !*name) name = "?";
  c->name = (char *)malloc(strlen(name) + 1);
  if (!c->name) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  strcpy(c->name, name);
  c->is_stdlib = strstr(name, "/stdlib/") != NULL ||
                 strstr(name, "\\stdlib\\") != NULL ||
                 strncmp(name, "stdlib/", 7) == 0 ||
                 strncmp(name, "stdlib\\", 7) == 0;

  if (len >= 3 && (unsigned char)src[0] == 0xEF && (unsigned char)src[1] == 0xBB && (unsigned char)src[2] == 0xBF) {
    src += 3;
    len -= 3;
  }
  size_t start = 0;
  int startline = 1;
  if (len > 0 && src[0] == '#') {
    while (start < len && src[start] != '\n' && src[start] != '\r') start++;
    startline = 2;
  }

  Parser P;
  memset(&P, 0, sizeof(P));
  P.vm = vm;
  P.chunk = c;
  P.err = err;
  P.errlen = errlen;
  P.lx.src = src;
  P.lx.len = len;
  P.lx.pos = start;
  P.lx.line = startline;
  P.lx.vm = vm;
  P.lx.chunk = c;
  P.lx.P = &P;
  if (setjmp(P.jmp) != 0) {
    vm->compiling = NULL;
    if (err && errlen) {
      /* err already filled */
    }
    return NULL;
  }

  vm->compiling = c;
  nexttok(&P);

  Proto *root = (Proto *)chunk_alloc(c, sizeof(Proto));
  root->chunk = c;
  root->name = NULL;
  root->line = 1;
  root->nparams = 0;
  root->paramnames = NULL;
  root->is_vararg = 1;
  root->maxslots = 0;
  root->nupvals = 0;

  FuncState fs;
  memset(&fs, 0, sizeof(fs));
  fs.prev = NULL;
  fs.p = root;
  P.fs = &fs;
  root->body = parse_block(&P);
  if (!check(&P, TK_EOF))
    parser_error(&P, "<eof> expected near '%s'", tok_name(P.cur.type));
  root->maxslots = fs.maxslotseen;
  c->root = root;
  codegen_proto(vm, root);
  vm->compiling = NULL;
  return c;
}

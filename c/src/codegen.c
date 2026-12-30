/* codegen.c - compile the parser's AST into register bytecode.
 *
 * The parser already resolves every name to a local slot, an upvalue index or
 * a global lookup, so codegen is a post-order walk. Locals own registers
 * 0..proto->maxslots-1; temporaries are allocated above that and released as
 * soon as they are consumed.
 *
 * Multi-value expressions follow the PUC convention: a call is told exactly
 * how many results the consumer wants (c-1 in OP_CALL), or c == 0 for "all of
 * them", in which case the VM publishes the count in `top`.
 */
#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#define MAXREG 255

typedef struct BreakPatch {
  int *pcs;
  int n, cap;
  struct BreakPatch *prev;
} BreakPatch;

typedef struct CG {
  VM *vm;
  Chunk *chunk;
  Proto *p;
  Instr *code;
  int *lines;
  int ncode, capcode;
  TValue *k;
  int nk, capk;
  int *khash;      /* open-addressed constant index + 1, 0 when empty */
  int khash_size;
  Proto **protos;
  int nprotos, capprotos;
  int freereg;
  int maxreg;
  int line;
  BreakPatch *breaks;
} CG;

static void gen_block(CG *g, Stmt *s);
static void expr_to(CG *g, Expr *e, int reg);
static int expr_any(CG *g, Expr *e);
static void expr_multi(CG *g, Expr *e, int want);
static void cond_jump_false(CG *g, Expr *e, BreakPatch *out);
static void cond_jump_true(CG *g, Expr *e, BreakPatch *out);

static void oom(void) {
  fprintf(stderr, "slc: out of memory\n");
  exit(1);
}

static int emit(CG *g, int op, int a, int b, int c, int d) {
  if (g->ncode >= g->capcode) {
    int nc = g->capcode ? g->capcode * 2 : 64;
    Instr *ni = (Instr *)realloc(g->code, (size_t)nc * sizeof(Instr));
    int *nl = (int *)realloc(g->lines, (size_t)nc * sizeof(int));
    if (!ni || !nl) oom();
    g->code = ni;
    g->lines = nl;
    g->capcode = nc;
  }
  Instr *i = &g->code[g->ncode];
  i->op = (uint8_t)op;
  i->a = (uint8_t)a;
  i->b = (uint8_t)b;
  i->c = (uint8_t)c;
  i->d = d;
  g->lines[g->ncode] = g->line;
  return g->ncode++;
}

static int here(CG *g) { return g->ncode; }

/* Jump offsets are relative to the instruction after the jump, because the VM
 * has already advanced pc when it applies them. */
static void jump_to(CG *g, int pc, int target) { g->code[pc].d = target - pc - 1; }

static void patch_here(CG *g, int pc) { jump_to(g, pc, g->ncode); }

static uint32_t kconst_mix(uint64_t x) {
  x ^= x >> 33;
  x *= 0xff51afd7ed558ccdULL;
  x ^= x >> 33;
  x *= 0xc4ceb9fe1a85ec53ULL;
  x ^= x >> 33;
  return (uint32_t)x;
}

/* Hash a constant so that values raw_equal considers equal land in the same
 * bucket: an integer that fits a double hashes as that double, so 1 and 1.0
 * still share a slot, and short strings hash by their interned pointer. */
static uint32_t kconst_hash(TValue v) {
  switch (v.tt) {
    case TV_NIL: return 0x9e3779b9u;
    case TV_BOOL: return v.u.b ? 0x85ebca6bu : 0xc2b2ae35u;
    case TV_INT: {
      int64_t i = v.u.i;
      if (i >= -(int64_t)9007199254740992LL && i <= (int64_t)9007199254740992LL) {
        double d = (double)i;
        uint64_t bits;
        memcpy(&bits, &d, sizeof bits);
        return kconst_mix(bits);
      }
      return kconst_mix((uint64_t)i ^ 0x5bd1e995u);
    }
    case TV_NUM: {
      double d = v.u.n;
      if (d == 0.0) d = 0.0;
      uint64_t bits;
      memcpy(&bits, &d, sizeof bits);
      return kconst_mix(bits);
    }
    case TV_STR: {
      TString *s = vstr(v);
      if (s->len <= SHORT_STRING_MAX) return kconst_mix((uint64_t)(uintptr_t)s);
      return ts_hash(s);
    }
    default: return kconst_mix((uint64_t)(uintptr_t)v.u.gc);
  }
}

static void kconst_grow(CG *g) {
  int nsize = g->khash_size ? g->khash_size * 2 : 64;
  int *nw = (int *)calloc((size_t)nsize, sizeof(int));
  if (!nw) oom();
  uint32_t mask = (uint32_t)(nsize - 1);
  for (int i = 0; i < g->nk; i++) {
    uint32_t h = kconst_hash(g->k[i]) & mask;
    while (nw[h]) h = (h + 1) & mask;
    nw[h] = i + 1;
  }
  free(g->khash);
  g->khash = nw;
  g->khash_size = nsize;
}

static int addk(CG *g, TValue v) {
  if (g->khash_size == 0) kconst_grow(g);
  uint32_t mask = (uint32_t)(g->khash_size - 1);
  uint32_t h = kconst_hash(v) & mask;
  while (g->khash[h]) {
    int idx = g->khash[h] - 1;
    if (key_equal_fast(g->k[idx], v)) return idx;
    h = (h + 1) & mask;
  }
  if (g->nk >= g->capk) {
    int nc = g->capk ? g->capk * 2 : 32;
    TValue *nk = (TValue *)realloc(g->k, (size_t)nc * sizeof(TValue));
    if (!nk) oom();
    g->k = nk;
    g->capk = nc;
  }
  int idx = g->nk++;
  g->k[idx] = v;
  g->khash[h] = idx + 1;
  if (g->nk * 4 >= g->khash_size * 3) kconst_grow(g);
  return idx;
}

static int reserve(CG *g, int n) {
  int r = g->freereg;
  g->freereg += n;
  if (g->freereg > g->maxreg) g->maxreg = g->freereg;
  if (g->maxreg > MAXREG) {
    fprintf(stderr, "slc: function needs too many registers\n");
    exit(1);
  }
  return r;
}

/* Move the free-register cursor to `n`, growing the frame high-water mark. */
static void freereg_to(CG *g, int n) {
  if (n > g->maxreg) g->maxreg = n;
  g->freereg = n;
}

static int proto_index(CG *g, Proto *p) {
  for (int i = 0; i < g->nprotos; i++)
    if (g->protos[i] == p) return i;
  codegen_proto(g->vm, p);
  if (g->nprotos >= g->capprotos) {
    int nc = g->capprotos ? g->capprotos * 2 : 8;
    Proto **np = (Proto **)realloc(g->protos, (size_t)nc * sizeof(Proto *));
    if (!np) oom();
    g->protos = np;
    g->capprotos = nc;
  }
  g->protos[g->nprotos] = p;
  return g->nprotos++;
}

/* ---------------- break patching ---------------- */

static void break_push(CG *g, int pc) {
  BreakPatch *b = g->breaks;
  if (!b) return;
  if (b->n >= b->cap) {
    int nc = b->cap ? b->cap * 2 : 4;
    int *np = (int *)realloc(b->pcs, (size_t)nc * sizeof(int));
    if (!np) oom();
    b->pcs = np;
    b->cap = nc;
  }
  b->pcs[b->n++] = pc;
}

static void break_patch(CG *g, BreakPatch *b) {
  for (int i = 0; i < b->n; i++) patch_here(g, b->pcs[i]);
  free(b->pcs);
}

/* ---------------- expressions ---------------- */

static int fits_int32(int64_t v) { return v >= -2147483647LL - 1 && v <= 2147483647LL; }

static int is_multi(Expr *e) {
  return e->kind == E_CALL || e->kind == E_METHODCALL || e->kind == E_VARARG;
}

static int cmp_opcode(int op) {
  switch (op) {
    case B_EQ: return OP_EQ;
    case B_NE: return OP_NE;
    case B_LT: return OP_LT;
    case B_LE: return OP_LE;
    case B_GT: return OP_GT;
    case B_GE: return OP_GE;
  }
  return -1;
}

static int is_cmp(int op) {
  return op == B_EQ || op == B_NE || op == B_LT || op == B_LE || op == B_GT || op == B_GE;
}

/* Emit a comparison of R[a] against `eb` into R[t]. A literal right operand
 * uses the immediate or constant opcode, so it needs no register. */
static void emit_cmp(CG *g, int op, int t, int a, Expr *eb) {
  if (eb->kind == E_INT && fits_int32(eb->u.i.v)) {
    static const int imap[] = { OP_EQI, OP_NEI, OP_LTI, OP_LEI, OP_GTI, OP_GEI };
    emit(g, imap[op - B_EQ], t, a, 0, (int32_t)eb->u.i.v);
    return;
  }
  if (eb->kind == E_INT || eb->kind == E_NUM || eb->kind == E_STR) {
    TValue kv = eb->kind == E_INT ? tv_int(eb->u.i.v)
               : eb->kind == E_NUM ? tv_num(eb->u.n.v)
                                   : tv_str(eb->u.s.s);
    static const int kmap[] = { OP_EQK, OP_NEK, OP_LTK, OP_LEK, OP_GTK, OP_GEK };
    emit(g, kmap[op - B_EQ], t, a, 0, addk(g, kv));
    return;
  }
  int b = expr_any(g, eb);
  emit(g, cmp_opcode(op), t, a, b, 0);
}

/* Emit a call expression whose results land at the current top of the register
 * stack. `want` is the exact number of results wanted, or -1 for all. */
static void emit_call_multi(CG *g, Expr *e, int want) {
  int f = reserve(g, 1);
  int nfixed = 0, expand = 0;
  if (e->kind == E_CALL) {
    expr_to(g, e->u.call.fn, f);
    for (int i = 0; i < e->u.call.nargs; i++) {
      Expr *a = e->u.call.args[i];
      int last = (i == e->u.call.nargs - 1);
      if (last && is_multi(a)) {
        expr_multi(g, a, -1);
        expand = 1;
      } else {
        expr_to(g, a, reserve(g, 1));
        nfixed++;
      }
    }
    emit(g, OP_CALL, f, expand ? 0 : nfixed + 1, want < 0 ? 0 : want + 1, 0);
  } else {
    int o = expr_any(g, e->u.mcall.obj);
    emit(g, OP_SELFK, f, o, 0, addk(g, tv_str(e->u.mcall.name)));
    freereg_to(g, f + 2);   /* R[f+1] holds the receiver; arguments start at f+2 */
    for (int i = 0; i < e->u.mcall.nargs; i++) {
      Expr *a = e->u.mcall.args[i];
      int last = (i == e->u.mcall.nargs - 1);
      if (last && is_multi(a)) {
        expr_multi(g, a, -1);
        expand = 1;
      } else {
        expr_to(g, a, reserve(g, 1));
        nfixed++;
      }
    }
    emit(g, OP_CALL, f, expand ? 0 : nfixed + 2, want < 0 ? 0 : want + 1, 0);
  }
}

/* Evaluate a multi-value expression so its results start at the current
 * freereg. `want` is the exact count, or -1 for all. */
static void expr_multi(CG *g, Expr *e, int want) {
  g->line = e->line;
  if (e->kind == E_VARARG) {
    emit(g, OP_VARARG, g->freereg, want < 0 ? 0 : want + 1, 0, 0);
    return;
  }
  if (e->kind == E_CALL || e->kind == E_METHODCALL) {
    emit_call_multi(g, e, want);
    return;
  }
  expr_to(g, e, reserve(g, 1));
}

static Expr *strip_paren(Expr *e) {
  while (e != NULL && e->kind == E_PAREN) e = e->u.paren.e;
  return e;
}

static int same_local_name(Expr *a, Expr *b) {
  a = strip_paren(a);
  b = strip_paren(b);
  return a != NULL && b != NULL && a->kind == E_NAME && b->kind == E_NAME &&
         a->u.name.ref.ref.kind == b->u.name.ref.ref.kind &&
         a->u.name.ref.ref.idx == b->u.name.ref.ref.idx &&
         a->u.name.ref.ref.name == b->u.name.ref.ref.name;
}

/* Match the NaN-to-zero guard emitted around numeric operands:
 * `x ~= x and 0 or x`, with x a local or upvalue so reading it twice is
 * side-effect free. */
static Expr *nan_guard_operand(Expr *e) {
  e = strip_paren(e);
  if (e == NULL || e->kind != E_BINOP || e->u.bin.op != B_OR) return NULL;
  Expr *left = strip_paren(e->u.bin.a);
  if (left == NULL || left->kind != E_BINOP || left->u.bin.op != B_AND) return NULL;
  Expr *cmp = strip_paren(left->u.bin.a);
  Expr *zero = strip_paren(left->u.bin.b);
  if (cmp == NULL || cmp->kind != E_BINOP || cmp->u.bin.op != B_NE) return NULL;
  if (zero == NULL || zero->kind != E_INT || zero->u.i.v != 0) return NULL;
  Expr *x = strip_paren(cmp->u.bin.a);
  if (x == NULL || x->kind != E_NAME) return NULL;
  int kind = x->u.name.ref.ref.kind;
  if (kind != VR_LOCAL && kind != VR_UPVAL) return NULL;
  if (!same_local_name(cmp->u.bin.a, cmp->u.bin.b)) return NULL;
  if (!same_local_name(x, e->u.bin.b)) return NULL;
  return x;
}

static int nan_zero_if_local(Stmt *s) {
  if (s->nclauses != 1 || s->elsebody != NULL) return -1;
  Expr *cond = strip_paren(s->conds[0]);
  if (cond == NULL || cond->kind != E_BINOP || cond->u.bin.op != B_NE) return -1;
  if (!same_local_name(cond->u.bin.a, cond->u.bin.b)) return -1;
  Expr *x = strip_paren(cond->u.bin.a);
  if (x == NULL || x->kind != E_NAME || x->u.name.ref.ref.kind != VR_LOCAL) return -1;
  Stmt *b = s->blocks[0];
  if (b == NULL || b->next != NULL || b->kind != S_ASSIGN ||
      b->nlhs != 1 || b->nrhs != 1) return -1;
  if (!same_local_name(b->lhs[0], x)) return -1;
  Expr *zero = strip_paren(b->rhs[0]);
  if (zero == NULL || zero->kind != E_INT || zero->u.i.v != 0) return -1;
  return x->u.name.ref.ref.idx;
}

/* Evaluate `e` into `reg`. */
static void expr_to(CG *g, Expr *e, int reg) {
  g->line = e->line;
  Expr *ng = nan_guard_operand(e);
  if (ng != NULL) {
    int save = g->freereg;
    int src = expr_any(g, ng);
    emit(g, OP_NANZERO, reg, src, 0, 0);
    g->freereg = save;
    return;
  }
  switch (e->kind) {
    case E_NIL: emit(g, OP_LOADNIL, reg, 0, 0, 0); return;
    case E_TRUE: emit(g, OP_LOADBOOL, reg, 1, 0, 0); return;
    case E_FALSE: emit(g, OP_LOADBOOL, reg, 0, 0, 0); return;
    case E_INT:
      if (fits_int32(e->u.i.v)) emit(g, OP_LOADINT, reg, 0, 0, (int32_t)e->u.i.v);
      else emit(g, OP_LOADK, reg, 0, 0, addk(g, tv_int(e->u.i.v)));
      return;
    case E_NUM: emit(g, OP_LOADK, reg, 0, 0, addk(g, tv_num(e->u.n.v))); return;
    case E_STR: emit(g, OP_LOADK, reg, 0, 0, addk(g, tv_str(e->u.s.s))); return;
    case E_VARARG: emit(g, OP_VARARG, reg, 2, 0, 0); return;
    case E_PAREN: expr_to(g, e->u.paren.e, reg); return;
    case E_NAME: {
      NameRef *nr = &e->u.name.ref;
      switch (nr->ref.kind) {
        case VR_LOCAL:
          if (reg != nr->ref.idx) emit(g, OP_MOVE, reg, nr->ref.idx, 0, 0);
          return;
        case VR_UPVAL: emit(g, OP_GETUPVAL, reg, nr->ref.idx, 0, 0); return;
        case VR_ENV: emit(g, OP_GETENV, reg, 0, 0, 0); return;
        case VR_GLOBAL: {
          int k = addk(g, tv_str(nr->ref.name));
          if (nr->has_env && nr->env.kind == VR_LOCAL)
            emit(g, OP_GETFIELD, reg, nr->env.idx, 0, k);
          else if (nr->has_env && nr->env.kind == VR_UPVAL)
            emit(g, OP_GETTABUP, reg, nr->env.idx, 0, k);
          else
            emit(g, OP_GETGLOBAL, reg, 0, 0, k);
          return;
        }
      }
      return;
    }
    case E_INDEX: {
      int save = g->freereg;
      Expr *key = e->u.index.key;
      int o = expr_any(g, e->u.index.obj);
      if (key->kind == E_STR) {
        emit(g, OP_GETFIELD, reg, o, 0, addk(g, tv_str(key->u.s.s)));
      } else if (key->kind == E_INT && fits_int32(key->u.i.v)) {
        emit(g, OP_GETIDX, reg, o, 0, (int32_t)key->u.i.v);
      } else {
        int k = expr_any(g, key);
        emit(g, OP_GETTABLE, reg, o, k, 0);
      }
      g->freereg = save;
      return;
    }
    case E_CALL: case E_METHODCALL: {
      int save = g->freereg;
      int f = g->freereg;
      emit_call_multi(g, e, 1);
      if (reg != f) emit(g, OP_MOVE, reg, f, 0, 0);
      g->freereg = save;
      return;
    }
    case E_FUNCTION: {
      int idx = proto_index(g, e->u.func.proto);
      emit(g, OP_CLOSURE, reg, 0, 0, idx);
      return;
    }
    case E_TABLE: {
      int save = g->freereg;
      int t = reserve(g, 1);
      int narr = 0, nhash = 0;
      for (int i = 0; i < e->u.table.nfields; i++) {
        if (e->u.table.fields[i].kind == 0) narr++;
        else nhash++;
      }
      emit(g, OP_NEWTABLE, t, narr > 255 ? 255 : narr, nhash > 255 ? 255 : nhash, 0);
      int idx = 1;
      int pending = 0;
      int vbase = g->freereg;
      for (int i = 0; i < e->u.table.nfields; i++) {
        TableField *f = &e->u.table.fields[i];
        if (f->kind == 1) {
          if (pending) {
            emit(g, OP_SETLIST, t, pending, 0, idx - pending);
            pending = 0;
            g->freereg = vbase;
          }
          int ksave = g->freereg;
          int k = expr_any(g, f->key);
          int v = expr_any(g, f->value);
          emit(g, OP_SETTABLE, t, k, v, 0);
          g->freereg = ksave;
        } else {
          int last = (i == e->u.table.nfields - 1);
          if (last && is_multi(f->value)) {
            if (pending) {
              emit(g, OP_SETLIST, t, pending, 0, idx - pending);
              pending = 0;
              g->freereg = vbase;
            }
            expr_multi(g, f->value, -1);
            emit(g, OP_SETLIST, t, 0, 0, idx);
            break;
          }
          expr_to(g, f->value, reserve(g, 1));
          pending++;
          idx++;
          if (pending == 32) {
            emit(g, OP_SETLIST, t, pending, 0, idx - pending);
            pending = 0;
            g->freereg = vbase;
          }
        }
      }
      if (pending) emit(g, OP_SETLIST, t, pending, 0, idx - pending);
      g->freereg = save;
      if (reg != t) emit(g, OP_MOVE, reg, t, 0, 0);
      return;
    }
    case E_BINOP: {
      int op = e->u.bin.op;
      if (op == B_AND || op == B_OR) {
        /* Evaluate the chain in a scratch register above every local. The
         * destination itself may be one of the chain's operands (a
         * self-referential assignment such as `ident = cond and ident`),
         * and materialising a comparison into the destination register
         * would clobber that operand before the chain reads it. */
        int save = g->freereg;
        int t = reserve(g, 1);
        expr_to(g, e->u.bin.a, t);
        int j = emit(g, op == B_AND ? OP_JMPIFNOT : OP_JMPIF, t, 0, 0, 0);
        expr_to(g, e->u.bin.b, t);
        patch_here(g, j);
        if (t != reg) emit(g, OP_MOVE, reg, t, 0, 0);
        g->freereg = save;
        return;
      }
      int save = g->freereg;
      Expr *ea = e->u.bin.a, *eb = e->u.bin.b;
      if (op == B_CONCAT) {
        /* OP_CONCAT consumes a contiguous register range, so both operands
         * must be materialised next to each other. */
        int ra = reserve(g, 1);
        expr_to(g, ea, ra);
        int rb = reserve(g, 1);
        expr_to(g, eb, rb);
        emit(g, OP_CONCAT, reg, ra, rb, 0);
        g->freereg = save;
        return;
      }
      int a = expr_any(g, ea);
      if (op >= B_EQ && op <= B_GE) {
        emit_cmp(g, op, reg, a, eb);
        g->freereg = save;
        return;
      }
      if (eb->kind == E_INT && fits_int32(eb->u.i.v) && op >= B_ADD && op <= B_MUL) {
        static const int imap[] = { OP_ADDI, OP_SUBI, OP_MULI };
        emit(g, imap[op - B_ADD], reg, a, 0, (int32_t)eb->u.i.v);
        g->freereg = save;
        return;
      }
      if ((eb->kind == E_INT || eb->kind == E_NUM || eb->kind == E_STR) &&
          op >= B_ADD && op <= B_DIV) {
        TValue kv = eb->kind == E_INT ? tv_int(eb->u.i.v)
                   : eb->kind == E_NUM ? tv_num(eb->u.n.v)
                                       : tv_str(eb->u.s.s);
        static const int kmap[] = { OP_ADDK, OP_SUBK, OP_MULK, OP_DIVK };
        emit(g, kmap[op - B_ADD], reg, a, 0, addk(g, kv));
        g->freereg = save;
        return;
      }
      int b = expr_any(g, eb);
      switch (op) {
        case B_ADD: emit(g, OP_ADD, reg, a, b, 0); break;
        case B_SUB: emit(g, OP_SUB, reg, a, b, 0); break;
        case B_MUL: emit(g, OP_MUL, reg, a, b, 0); break;
        case B_DIV: emit(g, OP_DIV, reg, a, b, 0); break;
        case B_IDIV: emit(g, OP_IDIV, reg, a, b, 0); break;
        case B_MOD: emit(g, OP_MOD, reg, a, b, 0); break;
        case B_POW: emit(g, OP_POW, reg, a, b, 0); break;
        case B_BAND: emit(g, OP_BAND, reg, a, b, 0); break;
        case B_BOR: emit(g, OP_BOR, reg, a, b, 0); break;
        case B_BXOR: emit(g, OP_BXOR, reg, a, b, 0); break;
        case B_SHL: emit(g, OP_SHL, reg, a, b, 0); break;
        case B_SHR: emit(g, OP_SHR, reg, a, b, 0); break;
        case B_CONCAT: emit(g, OP_CONCAT, reg, a, b, 0); break;
        case B_EQ: emit(g, OP_EQ, reg, a, b, 0); break;
        case B_NE: emit(g, OP_NE, reg, a, b, 0); break;
        case B_LT: emit(g, OP_LT, reg, a, b, 0); break;
        case B_LE: emit(g, OP_LE, reg, a, b, 0); break;
        case B_GT: emit(g, OP_GT, reg, a, b, 0); break;
        case B_GE: emit(g, OP_GE, reg, a, b, 0); break;
        default: emit(g, OP_LOADNIL, reg, 0, 0, 0); break;
      }
      g->freereg = save;
      return;
    }
    case E_UNOP: {
      int save = g->freereg;
      int a = expr_any(g, e->u.un.a);
      switch (e->u.un.op) {
        case U_NEG: emit(g, OP_UNM, reg, a, 0, 0); break;
        case U_NOT: emit(g, OP_NOT, reg, a, 0, 0); break;
        case U_LEN: emit(g, OP_LEN, reg, a, 0, 0); break;
        case U_BNOT: emit(g, OP_BNOT, reg, a, 0, 0); break;
      }
      g->freereg = save;
      return;
    }
  }
  emit(g, OP_LOADNIL, reg, 0, 0, 0);
}

/* Evaluate `e` into a register the caller can read. For a local this is the
 * local's own slot, so callers must not write to the result. */
static int expr_any(CG *g, Expr *e) {
  if (e->kind == E_NAME && e->u.name.ref.ref.kind == VR_LOCAL)
    return e->u.name.ref.ref.idx;
  int r = reserve(g, 1);
  expr_to(g, e, r);
  return r;
}

/* ---------------- conditions ---------------- */

static void bp_add(BreakPatch *b, int pc) {
  if (b->n >= b->cap) {
    int nc = b->cap ? b->cap * 2 : 4;
    int *np = (int *)realloc(b->pcs, (size_t)nc * sizeof(int));
    if (!np) oom();
    b->pcs = np;
    b->cap = nc;
  }
  b->pcs[b->n++] = pc;
}

static void bp_patch_to(CG *g, BreakPatch *b, int target) {
  for (int i = 0; i < b->n; i++) jump_to(g, b->pcs[i], target);
  free(b->pcs);
  b->pcs = NULL;
  b->n = b->cap = 0;
}

static void bp_patch(CG *g, BreakPatch *b) { bp_patch_to(g, b, g->ncode); }

/* Emit a jump taken when `e` is false; the pcs are appended to `out` so the
 * caller can patch them once the target is known. */
static void cond_jump_false(CG *g, Expr *e, BreakPatch *out) {
  g->line = e->line;
  if (e->kind == E_BINOP) {
    int op = e->u.bin.op;
    if (op == B_AND) {
      cond_jump_false(g, e->u.bin.a, out);
      cond_jump_false(g, e->u.bin.b, out);
      return;
    }
    if (op == B_OR) {
      BreakPatch skip = { NULL, 0, 0, NULL };
      cond_jump_true(g, e->u.bin.a, &skip);
      cond_jump_false(g, e->u.bin.b, out);
      bp_patch(g, &skip);
      return;
    }
    if (is_cmp(op)) {
      int save = g->freereg;
      int a = expr_any(g, e->u.bin.a);
      int t = reserve(g, 1);
      emit_cmp(g, op, t, a, e->u.bin.b);
      int j = emit(g, OP_JMPIFNOT, t, 0, 0, 0);
      g->freereg = save;
      bp_add(out, j);
      return;
    }
  }
  int save = g->freereg;
  int r = expr_any(g, e);
  int j = emit(g, OP_JMPIFNOT, r, 0, 0, 0);
  g->freereg = save;
  bp_add(out, j);
}

/* Emit a jump taken when `e` is true; the pcs are appended to `out`. */
static void cond_jump_true(CG *g, Expr *e, BreakPatch *out) {
  g->line = e->line;
  if (e->kind == E_BINOP) {
    int op = e->u.bin.op;
    if (op == B_OR) {
      cond_jump_true(g, e->u.bin.a, out);
      cond_jump_true(g, e->u.bin.b, out);
      return;
    }
    if (op == B_AND) {
      BreakPatch skip = { NULL, 0, 0, NULL };
      cond_jump_false(g, e->u.bin.a, &skip);
      cond_jump_true(g, e->u.bin.b, out);
      bp_patch(g, &skip);
      return;
    }
    if (is_cmp(op)) {
      int save = g->freereg;
      int a = expr_any(g, e->u.bin.a);
      int t = reserve(g, 1);
      emit_cmp(g, op, t, a, e->u.bin.b);
      int j = emit(g, OP_JMPIF, t, 0, 0, 0);
      g->freereg = save;
      bp_add(out, j);
      return;
    }
  }
  int save = g->freereg;
  int r = expr_any(g, e);
  int j = emit(g, OP_JMPIF, r, 0, 0, 0);
  g->freereg = save;
  bp_add(out, j);
}

/* ---------------- statements ---------------- */

/* Evaluate an expression list into consecutive registers starting at freereg.
 * `want` is the number of values the consumer needs from an expanding last
 * expression (-1 for all). Returns the number of values placed. */
static int gen_exprlist(CG *g, Expr **es, int n, int want) {
  int placed = 0;
  for (int i = 0; i < n; i++) {
    Expr *e = es[i];
    int last = (i == n - 1);
    if (last && is_multi(e)) {
      int w = want < 0 ? -1 : (want - placed);
      if (w < 0) w = 0;
      expr_multi(g, e, w);
      placed += (w < 0) ? 0 : w;
    } else {
      expr_to(g, e, reserve(g, 1));
      placed++;
    }
  }
  return placed;
}

static void gen_local(CG *g, Stmt *s) {
  int save = g->freereg;
  /* `local x = e` writes straight into x's slot instead of a temporary. */
  if (s->nnames == 1 && s->nrhs == 1 && !is_multi(s->rhs[0])) {
    expr_to(g, s->rhs[0], s->slots[0]);
    g->freereg = save;
    return;
  }
  int nvals = 0;
  if (s->nrhs) nvals = gen_exprlist(g, s->rhs, s->nrhs, s->nnames);
  for (int i = 0; i < s->nnames; i++) {
    if (i < nvals) emit(g, OP_MOVE, s->slots[i], save + i, 0, 0);
    else emit(g, OP_LOADNIL, s->slots[i], 0, 0, 0);
  }
  g->freereg = save;
}

typedef struct LHSKey {
  int obj;
  int key;
  int kconst;
  int iidx;
  int isint;
} LHSKey;

static void gen_assign(CG *g, Stmt *s) {
  int save = g->freereg;
  /* `x = e` with a plain local target computes straight into x's slot. */
  if (s->nlhs == 1 && s->nrhs == 1 && s->lhs[0]->kind == E_NAME &&
      s->lhs[0]->u.name.ref.ref.kind == VR_LOCAL && !is_multi(s->rhs[0])) {
    expr_to(g, s->rhs[0], s->lhs[0]->u.name.ref.ref.idx);
    g->freereg = save;
    return;
  }
  LHSKey *ks = NULL;
  if (s->nlhs) {
    ks = (LHSKey *)calloc((size_t)s->nlhs, sizeof(LHSKey));
    if (!ks) oom();
  }
  for (int i = 0; i < s->nlhs; i++) {
    ks[i].obj = ks[i].key = ks[i].kconst = -1;
    Expr *lhs = s->lhs[i];
    if (lhs->kind == E_INDEX) {
      ks[i].obj = expr_any(g, lhs->u.index.obj);
      Expr *k = lhs->u.index.key;
      if (k->kind == E_STR) ks[i].kconst = addk(g, tv_str(k->u.s.s));
      else if (k->kind == E_INT && fits_int32(k->u.i.v)) {
        ks[i].isint = 1;
        ks[i].iidx = (int)k->u.i.v;
      } else ks[i].key = expr_any(g, k);
    }
  }
  int rbase = g->freereg;
  int nvals = 0;
  if (s->nrhs) nvals = gen_exprlist(g, s->rhs, s->nrhs, s->nlhs);
  for (int i = 0; i < s->nlhs; i++) {
    Expr *lhs = s->lhs[i];
    int vreg = i < nvals ? rbase + i : -1;
    if (lhs->kind == E_NAME) {
      NameRef *nr = &lhs->u.name.ref;
      if (vreg < 0) {
        int t = reserve(g, 1);
        emit(g, OP_LOADNIL, t, 0, 0, 0);
        vreg = t;
      }
      switch (nr->ref.kind) {
        case VR_LOCAL:
          if (vreg != nr->ref.idx) emit(g, OP_MOVE, nr->ref.idx, vreg, 0, 0);
          break;
        case VR_UPVAL: emit(g, OP_SETUPVAL, vreg, nr->ref.idx, 0, 0); break;
        case VR_ENV: emit(g, OP_SETENV, vreg, 0, 0, 0); break;
        case VR_GLOBAL: {
          int k = addk(g, tv_str(nr->ref.name));
          if (nr->has_env && nr->env.kind == VR_LOCAL)
            emit(g, OP_SETFIELD, nr->env.idx, vreg, 0, k);
          else if (nr->has_env && nr->env.kind == VR_UPVAL)
            emit(g, OP_SETTABUP, vreg, nr->env.idx, 0, k);
          else
            emit(g, OP_SETGLOBAL, vreg, 0, 0, k);
          break;
        }
      }
    } else {
      if (vreg < 0) {
        int t = reserve(g, 1);
        emit(g, OP_LOADNIL, t, 0, 0, 0);
        vreg = t;
      }
      if (ks[i].kconst >= 0) emit(g, OP_SETFIELD, ks[i].obj, vreg, 0, ks[i].kconst);
      else if (ks[i].isint) emit(g, OP_SETIDX, ks[i].obj, vreg, 0, ks[i].iidx);
      else emit(g, OP_SETTABLE, ks[i].obj, ks[i].key, vreg, 0);
    }
  }
  free(ks);
  g->freereg = save;
}

static void gen_numfor(CG *g, Stmt *s) {
  int save = g->freereg;
  int a = reserve(g, 3);
  expr_to(g, s->start, a);
  expr_to(g, s->limit, a + 1);
  if (s->step) expr_to(g, s->step, a + 2);
  else emit(g, OP_LOADINT, a + 2, 0, 0, 1);
  int prep = emit(g, OP_FORPREP, a, s->slots[0], 0, 0);
  BreakPatch bp = { NULL, 0, 0, g->breaks };
  g->breaks = &bp;
  gen_block(g, s->body);
  g->breaks = bp.prev;
  /* Each iteration gets a fresh loop variable: close any upvalue that captured
   * it so a closure made in the body keeps that iteration's value. */
  emit(g, OP_CLOSE, s->slots[0], 0, 0, 0);
  int loop = emit(g, OP_FORLOOP, a, s->slots[0], 0, 0);
  jump_to(g, loop, prep + 1);
  patch_here(g, prep);
  break_patch(g, &bp);
  g->freereg = save;
}

static void gen_genfor(CG *g, Stmt *s) {
  int save = g->freereg;
  int a = reserve(g, 3);
  /* Evaluate the iterator expressions straight into the three control
   * registers: copying them afterwards would overwrite a source slot when the
   * destination overlaps it. */
  g->freereg = a;
  int nfixed = gen_exprlist(g, s->exprs, s->nexprs, 3);
  for (int i = nfixed; i < 3; i++) emit(g, OP_LOADNIL, a + i, 0, 0, 0);
  g->freereg = a + 3;
  int vars = reserve(g, s->nvars);
  int jmp = emit(g, OP_JMP, 0, 0, 0, 0);
  int body = here(g);
  for (int i = 0; i < s->nvars; i++) emit(g, OP_MOVE, s->slots[i], vars + i, 0, 0);
  BreakPatch bp = { NULL, 0, 0, g->breaks };
  g->breaks = &bp;
  gen_block(g, s->body);
  g->breaks = bp.prev;
  int test = here(g);
  jump_to(g, jmp, test);
  emit(g, OP_CLOSE, s->slots[0], 0, 0, 0);
  emit(g, OP_TFORCALL, a, s->nvars, 0, 0);
  int loop = emit(g, OP_TFORLOOP, a, 0, 0, 0);
  jump_to(g, loop, body);
  break_patch(g, &bp);
  g->freereg = save;
}

static void gen_stmt(CG *g, Stmt *s) {
  g->line = s->line;
  switch (s->kind) {
    case S_EMPTY: return;
    case S_EXPR: {
      int save = g->freereg;
      if (is_multi(s->e)) expr_multi(g, s->e, 0);
      else expr_to(g, s->e, reserve(g, 1));
      g->freereg = save;
      return;
    }
    case S_ASSIGN: gen_assign(g, s); return;
    case S_LOCAL: gen_local(g, s); return;
    case S_LOCALFUNC: {
      int idx = proto_index(g, s->proto);
      emit(g, OP_CLOSURE, s->slots[0], 0, 0, idx);
      return;
    }
    case S_DO: gen_block(g, s->body); return;
    case S_WHILE: {
      int start = here(g);
      BreakPatch exitbp = { NULL, 0, 0, NULL };
      cond_jump_false(g, s->e, &exitbp);
      BreakPatch bp = { NULL, 0, 0, g->breaks };
      g->breaks = &bp;
      gen_block(g, s->body);
      g->breaks = bp.prev;
      int back = emit(g, OP_JMP, 0, 0, 0, 0);
      jump_to(g, back, start);
      bp_patch(g, &exitbp);
      break_patch(g, &bp);
      return;
    }
    case S_REPEAT: {
      int start = here(g);
      BreakPatch bp = { NULL, 0, 0, g->breaks };
      g->breaks = &bp;
      gen_block(g, s->body);
      g->breaks = bp.prev;
      BreakPatch backbp = { NULL, 0, 0, NULL };
      cond_jump_false(g, s->e, &backbp);
      bp_patch_to(g, &backbp, start);
      break_patch(g, &bp);
      return;
    }
    case S_IF: {
      int nz = nan_zero_if_local(s);
      if (nz >= 0) {
        emit(g, OP_NANZERO, nz, nz, 0, 0);
        return;
      }
      int *ends = (int *)malloc((size_t)(s->nclauses ? s->nclauses : 1) * sizeof(int));
      if (!ends) oom();
      int nends = 0;
      for (int i = 0; i < s->nclauses; i++) {
        BreakPatch next = { NULL, 0, 0, NULL };
        cond_jump_false(g, s->conds[i], &next);
        gen_block(g, s->blocks[i]);
        ends[nends++] = emit(g, OP_JMP, 0, 0, 0, 0);
        bp_patch(g, &next);
      }
      if (s->elsebody) gen_block(g, s->elsebody);
      for (int i = 0; i < nends; i++) patch_here(g, ends[i]);
      free(ends);
      return;
    }
    case S_NUMFOR: gen_numfor(g, s); return;
    case S_GENFOR: gen_genfor(g, s); return;
    case S_RETURN: {
      int save = g->freereg;
      if (s->nrhs == 1 && s->rhs[0]->kind == E_NAME &&
          s->rhs[0]->u.name.ref.ref.kind == VR_LOCAL) {
        emit(g, OP_RETURN, s->rhs[0]->u.name.ref.ref.idx, 2, 0, 0);
        g->freereg = save;
        return;
      }
      int n = 0, expand = 0;
      for (int i = 0; i < s->nrhs; i++) {
        Expr *e = s->rhs[i];
        int last = (i == s->nrhs - 1);
        if (last && is_multi(e)) { expr_multi(g, e, -1); expand = 1; }
        else { expr_to(g, e, reserve(g, 1)); n++; }
      }
      emit(g, OP_RETURN, save, expand ? 0 : n + 1, 0, 0);
      g->freereg = save;
      return;
    }
    case S_BREAK: {
      int j = emit(g, OP_JMP, 0, 0, 0, 0);
      break_push(g, j);
      return;
    }
  }
}

static void gen_block(CG *g, Stmt *s) {
  for (; s; s = s->next) gen_stmt(g, s);
}

void codegen_proto(VM *vm, Proto *p) {
  if (p->code) return;
  CG g;
  memset(&g, 0, sizeof g);
  g.vm = vm;
  g.chunk = p->chunk;
  g.p = p;
  g.freereg = p->maxslots;
  g.maxreg = p->maxslots;
  g.line = p->line;
  gen_block(&g, p->body);
  emit(&g, OP_RETURN, 0, 1, 0, 0);
  p->code = g.code;
  p->lines = g.lines;
  p->ncode = g.ncode;
  p->k = g.k;
  p->nk = g.nk;
  free(g.khash);
  p->protos = g.protos;
  p->nprotos = g.nprotos;
  p->nregs = g.maxreg;
  if (p->nregs < 1) p->nregs = 1;
  if (getenv("SLC_DUMP")) {
    static const char *names[] = {
      "MOVE","LOADK","LOADNIL","LOADBOOL","LOADINT","GETUPVAL","SETUPVAL","GETENV","SETENV",
      "GETGLOBAL","SETGLOBAL","GETTABUP","SETTABUP","GETTABLE","GETFIELD","GETIDX",
      "SETTABLE","SETFIELD","SETIDX","SELF","SELFK","NEWTABLE","SETLIST",
      "ADD","SUB","MUL","DIV","IDIV","MOD","POW","BAND","BOR","BXOR","SHL","SHR",
      "ADDK","SUBK","MULK","DIVK","ADDI","SUBI","MULI","UNM","BNOT","NOT","LEN","CONCAT",
      "EQ","NE","LT","LE","GT","GE","EQK","NEK","LTK","LEK","GTK","GEK",
      "EQI","NEI","LTI","LEI","GTI","GEI","JMP","JMPIF","JMPIFNOT",
      "CALL","TAILCALL","RETURN","VARARG","CLOSURE","CLOSE","FORPREP","FORLOOP",
      "TFORCALL","TFORLOOP","NOP"
    };
    fprintf(stderr, "== proto %s nregs=%d nk=%d\n", p->name ? p->name->data : "main", p->nregs, p->nk);
    for (int i = 0; i < p->ncode; i++) {
      Instr *in = &p->code[i];
      fprintf(stderr, "  %3d %-9s a=%d b=%d c=%d d=%d\n", i,
              in->op < sizeof(names)/sizeof(names[0]) ? names[in->op] : "?",
              in->a, in->b, in->c, in->d);
    }
  }
}

#include "lua.h"
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int s2l_export_ast(lua_State *L, const char *path, char *err, size_t errlen);
int s2l_register_ast_export(lua_State *L);
/* ------------------------------------------------------------------------- */
/* AST export                                                                */
/* ------------------------------------------------------------------------- */
static const char *expr_kinds[] = {
    "?", "nil", "true", "false", "int", "num", "str", "vararg",
    "function", "table", "name", "index", "call", "methodcall",
    "binop", "unop", "paren"
};
static const char *binop_names[] = {
    "+", "-", "*", "/", "//", "%", "^", "..",
    "==", "~=", "<", "<=", ">", ">=",
    "&", "|", "~", "<<", ">>", "and", "or"
};
static const char *unop_names[] = {"-", "not", "#", "~"};
static const char *stmt_kinds[] = {
    "?", "empty", "expr", "assign", "local", "localfunc", "do", "while",
    "repeat", "if", "numfor", "genfor", "function", "return", "break"
};
#define N_EXPR_KINDS (sizeof(expr_kinds) / sizeof(expr_kinds[0]))
#define N_BINOP_NAMES (sizeof(binop_names) / sizeof(binop_names[0]))
#define N_UNOP_NAMES (sizeof(unop_names) / sizeof(unop_names[0]))
#define N_STMT_KINDS (sizeof(stmt_kinds) / sizeof(stmt_kinds[0]))

typedef struct AstCtx {
  lua_State *L;
  VM *vm;
  TValue k_kind, k_line, k_e, k_lhs, k_rhs, k_names, k_proto, k_body,
      k_conds, k_blocks, k_elsebody, k_var, k_start, k_limit, k_step,
      k_vars, k_exprs, k_value, k_name, k_refkind, k_refidx, k_obj, k_key,
      k_fn, k_args, k_params, k_nparams, k_is_vararg, k_fkind, k_fields, k_op, k_a, k_b;
  TValue unknown, empty_str;
  TValue ekind[N_EXPR_KINDS];
  TValue skind[N_STMT_KINDS];
  TValue bop[N_BINOP_NAMES];
  TValue uop[N_UNOP_NAMES];
} AstCtx;

static TValue str_value(lua_State *L, const char *s) {
  return tv_str(ts_newz(L->vm, s));
}

static void ctx_init(AstCtx *c, lua_State *L) {
  c->L = L;
  c->vm = L->vm;
  c->k_kind = str_value(L, "kind");
  c->k_line = str_value(L, "line");
  c->k_e = str_value(L, "e");
  c->k_lhs = str_value(L, "lhs");
  c->k_rhs = str_value(L, "rhs");
  c->k_names = str_value(L, "names");
  c->k_proto = str_value(L, "proto");
  c->k_body = str_value(L, "body");
  c->k_conds = str_value(L, "conds");
  c->k_blocks = str_value(L, "blocks");
  c->k_elsebody = str_value(L, "elsebody");
  c->k_var = str_value(L, "var");
  c->k_start = str_value(L, "start");
  c->k_limit = str_value(L, "limit");
  c->k_step = str_value(L, "step");
  c->k_vars = str_value(L, "vars");
  c->k_exprs = str_value(L, "exprs");
  c->k_value = str_value(L, "value");
  c->k_name = str_value(L, "name");
  c->k_refkind = str_value(L, "refkind");
  c->k_refidx = str_value(L, "refidx");
  c->k_obj = str_value(L, "obj");
  c->k_key = str_value(L, "key");
  c->k_fn = str_value(L, "fn");
  c->k_args = str_value(L, "args");
  c->k_params = str_value(L, "params");
  c->k_nparams = str_value(L, "nparams");
  c->k_is_vararg = str_value(L, "is_vararg");
  c->k_fkind = str_value(L, "fkind");
  c->k_fields = str_value(L, "fields");
  c->k_op = str_value(L, "op");
  c->k_a = str_value(L, "a");
  c->k_b = str_value(L, "b");
  c->unknown = str_value(L, "?");
  c->empty_str = str_value(L, "");
  for (size_t i = 0; i < N_EXPR_KINDS; i++) c->ekind[i] = str_value(L, expr_kinds[i]);
  for (size_t i = 0; i < N_STMT_KINDS; i++) c->skind[i] = str_value(L, stmt_kinds[i]);
  for (size_t i = 0; i < N_BINOP_NAMES; i++) c->bop[i] = str_value(L, binop_names[i]);
  for (size_t i = 0; i < N_UNOP_NAMES; i++) c->uop[i] = str_value(L, unop_names[i]);
}

static inline void set(AstCtx *c, Table *t, TValue key, TValue value) {
  table_set(c->L, t, key, value);
}

static TValue copy_ts(AstCtx *c, TString *s) {
  if (!s) return c->empty_str;
  return tv_str(ts_new(c->vm, s->data, s->len));
}

static Table *new_object(AstCtx *c, TValue kind) {
  Table *t = table_new_hint(c->vm, 0, 4);
  set(c, t, c->k_kind, kind);
  return t;
}

static inline void arr_set(Table *arr, int index, TValue value) {
  arr->array[index - 1] = value;
  if (value.tt >= TV_STR) arr->gc.pad |= TABLE_GC_ARRAY;
}

static Table *ast_expr(AstCtx *c, Expr *e);
static Table *ast_proto(AstCtx *c, Proto *p);
static Table *ast_stmt_array(AstCtx *c, Stmt *s);
static Table *ast_expr_array(AstCtx *c, Expr **items, int n);

static Table *ast_stmt(AstCtx *c, Stmt *s) {
  if (!s) return NULL;
  TValue kind = c->unknown;
  if (s->kind >= 0 && s->kind < (int)N_STMT_KINDS) kind = c->skind[s->kind];
  Table *t = new_object(c, kind);
  set(c, t, c->k_line, tv_int(s->line));
  if (s->kind == S_EXPR) {
    Table *e = ast_expr(c, s->e);
    if (e) set(c, t, c->k_e, tv_table(e));
  } else if (s->kind == S_ASSIGN) {
    Table *lhs = ast_expr_array(c, s->lhs, s->nlhs);
    Table *rhs = ast_expr_array(c, s->rhs, s->nrhs);
    set(c, t, c->k_lhs, tv_table(lhs));
    set(c, t, c->k_rhs, tv_table(rhs));
  } else if (s->kind == S_LOCAL) {
    Table *names = table_new_hint(c->vm, s->nnames, 0);
    for (int i = 0; i < s->nnames; i++)
      arr_set(names, i + 1, copy_ts(c, s->names[i]));
    Table *rhs = ast_expr_array(c, s->rhs, s->nrhs);
    set(c, t, c->k_names, tv_table(names));
    set(c, t, c->k_rhs, tv_table(rhs));
  } else if (s->kind == S_LOCALFUNC || s->kind == S_FUNCTION) {
    Table *names = table_new_hint(c->vm, s->nnames, 0);
    for (int i = 0; i < s->nnames; i++)
      arr_set(names, i + 1, copy_ts(c, s->names[i]));
    set(c, t, c->k_names, tv_table(names));
    if (s->proto) set(c, t, c->k_proto, tv_table(ast_proto(c, s->proto)));
  } else if (s->kind == S_DO) {
    set(c, t, c->k_body, tv_table(ast_stmt_array(c, s->body)));
  } else if (s->kind == S_WHILE || s->kind == S_REPEAT) {
    Table *e = ast_expr(c, s->e);
    if (e) set(c, t, c->k_e, tv_table(e));
    set(c, t, c->k_body, tv_table(ast_stmt_array(c, s->body)));
  } else if (s->kind == S_IF) {
    Table *conds = table_new_hint(c->vm, s->nclauses, 0);
    Table *blocks = table_new_hint(c->vm, s->nclauses, 0);
    int ci = 0, bi = 0;
    for (int i = 0; i < s->nclauses; i++) {
      Table *e = ast_expr(c, s->conds[i]);
      if (e) arr_set(conds, ++ci, tv_table(e));
      Table *b = ast_stmt_array(c, s->blocks[i]);
      arr_set(blocks, ++bi, tv_table(b));
    }
    set(c, t, c->k_conds, tv_table(conds));
    set(c, t, c->k_blocks, tv_table(blocks));
    set(c, t, c->k_elsebody, tv_table(ast_stmt_array(c, s->elsebody)));
  } else if (s->kind == S_NUMFOR) {
    if (s->var) set(c, t, c->k_var, copy_ts(c, s->var));
    Table *start = ast_expr(c, s->start);
    Table *limit = ast_expr(c, s->limit);
    Table *step = ast_expr(c, s->step);
    if (start) set(c, t, c->k_start, tv_table(start));
    if (limit) set(c, t, c->k_limit, tv_table(limit));
    if (step) set(c, t, c->k_step, tv_table(step));
    set(c, t, c->k_body, tv_table(ast_stmt_array(c, s->body)));
  } else if (s->kind == S_GENFOR) {
    Table *vars = table_new_hint(c->vm, s->nvars, 0);
    for (int i = 0; i < s->nvars; i++)
      arr_set(vars, i + 1, copy_ts(c, s->names[i]));
    set(c, t, c->k_vars, tv_table(vars));
    set(c, t, c->k_exprs, tv_table(ast_expr_array(c, s->exprs, s->nexprs)));
    set(c, t, c->k_body, tv_table(ast_stmt_array(c, s->body)));
  } else if (s->kind == S_RETURN) {
    set(c, t, c->k_rhs, tv_table(ast_expr_array(c, s->rhs, s->nrhs)));
  }
  return t;
}

static Table *ast_stmt_array(AstCtx *c, Stmt *s) {
  int count = 0;
  for (Stmt *it = s; it; it = it->next) count++;
  Table *arr = table_new_hint(c->vm, count, 0);
  int index = 1;
  for (Stmt *it = s; it; it = it->next) {
    Table *child = ast_stmt(c, it);
    if (child) arr_set(arr, index++, tv_table(child));
  }
  return arr;
}

static Table *ast_expr_array(AstCtx *c, Expr **items, int n) {
  Table *arr = table_new_hint(c->vm, n, 0);
  int index = 1;
  for (int i = 0; i < n; i++) {
    Table *child = ast_expr(c, items[i]);
    if (child) arr_set(arr, index++, tv_table(child));
  }
  return arr;
}

static Table *ast_expr(AstCtx *c, Expr *e) {
  if (!e) return NULL;
  TValue kind = c->unknown;
  if (e->kind >= 0 && e->kind < (int)N_EXPR_KINDS) kind = c->ekind[e->kind];
  Table *t = new_object(c, kind);
  set(c, t, c->k_line, tv_int(e->line));
  switch (e->kind) {
    case E_NIL:
    case E_TRUE:
    case E_FALSE:
    case E_VARARG:
      break;
    case E_INT:
      set(c, t, c->k_value, tv_int(e->u.i.v));
      break;
    case E_NUM:
      set(c, t, c->k_value, tv_num(e->u.n.v));
      break;
    case E_STR:
      set(c, t, c->k_value, copy_ts(c, e->u.s.s));
      break;
    case E_NAME:
      if (e->u.name.ref.ref.name)
        set(c, t, c->k_name, copy_ts(c, e->u.name.ref.ref.name));
      set(c, t, c->k_refkind, tv_int(e->u.name.ref.ref.kind));
      set(c, t, c->k_refidx, tv_int(e->u.name.ref.ref.idx));
      break;
    case E_INDEX: {
      Table *obj = ast_expr(c, e->u.index.obj);
      Table *key = ast_expr(c, e->u.index.key);
      if (obj) set(c, t, c->k_obj, tv_table(obj));
      if (key) set(c, t, c->k_key, tv_table(key));
      break;
    }
    case E_CALL: {
      Table *fn = ast_expr(c, e->u.call.fn);
      if (fn) set(c, t, c->k_fn, tv_table(fn));
      set(c, t, c->k_args,
          tv_table(ast_expr_array(c, e->u.call.args, e->u.call.nargs)));
      break;
    }
    case E_METHODCALL: {
      Table *obj = ast_expr(c, e->u.mcall.obj);
      if (obj) set(c, t, c->k_obj, tv_table(obj));
      if (e->u.mcall.name) set(c, t, c->k_name, copy_ts(c, e->u.mcall.name));
      set(c, t, c->k_args,
          tv_table(ast_expr_array(c, e->u.mcall.args, e->u.mcall.nargs)));
      break;
    }
    case E_FUNCTION:
      if (e->u.func.proto)
        set(c, t, c->k_proto, tv_table(ast_proto(c, e->u.func.proto)));
      break;
    case E_TABLE: {
      int nfields = e->u.table.nfields;
      Table *fields = table_new_hint(c->vm, nfields, 0);
      for (int i = 0; i < nfields; i++) {
        TableField *f = &e->u.table.fields[i];
        Table *ft = table_new_hint(c->vm, 0, 4);
        set(c, ft, c->k_fkind, tv_int(f->kind));
        Table *key = ast_expr(c, f->key);
        Table *value = ast_expr(c, f->value);
        if (key) set(c, ft, c->k_key, tv_table(key));
        if (value) set(c, ft, c->k_value, tv_table(value));
        arr_set(fields, i + 1, tv_table(ft));
      }
      set(c, t, c->k_fields, tv_table(fields));
      break;
    }
    case E_BINOP: {
      int op = e->u.bin.op;
      set(c, t, c->k_op,
          (op >= 0 && op < (int)N_BINOP_NAMES) ? c->bop[op] : c->unknown);
      Table *a = ast_expr(c, e->u.bin.a);
      Table *b = ast_expr(c, e->u.bin.b);
      if (a) set(c, t, c->k_a, tv_table(a));
      if (b) set(c, t, c->k_b, tv_table(b));
      break;
    }
    case E_UNOP: {
      int op = e->u.un.op;
      set(c, t, c->k_op,
          (op >= 0 && op < (int)N_UNOP_NAMES) ? c->uop[op] : c->unknown);
      Table *a = ast_expr(c, e->u.un.a);
      if (a) set(c, t, c->k_a, tv_table(a));
      break;
    }
    case E_PAREN: {
      Table *inner = ast_expr(c, e->u.paren.e);
      if (inner) set(c, t, c->k_e, tv_table(inner));
      break;
    }
    default:
      break;
  }
  return t;
}

static Table *ast_proto(AstCtx *c, Proto *p) {
  Table *t = table_new_hint(c->vm, 0, 8);
  set(c, t, c->k_line, tv_int(p->line));
  set(c, t, c->k_nparams, tv_int(p->nparams));
  Table *params = table_new_hint(c->vm, p->nparams, 0);
  for (int i = 0; i < p->nparams; i++)
    arr_set(params, i + 1, copy_ts(c, p->paramnames[i]));
  set(c, t, c->k_params, tv_table(params));
  set(c, t, c->k_is_vararg, tv_bool(p->is_vararg));
  set(c, t, c->k_body, tv_table(ast_stmt_array(c, p->body)));
  return t;
}
/* ------------------------------------------------------------------------- */
/* File helpers                                                              */
/* ------------------------------------------------------------------------- */
static char *read_file(const char *path, size_t *len_out) {
  FILE *f = fopen(path, "rb");
  if (!f) return NULL;
  if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
  long n = ftell(f);
  if (n < 0) { fclose(f); return NULL; }
  rewind(f);
  char *buf = (char *)malloc((size_t)n + 1);
  if (!buf) { fclose(f); return NULL; }
  size_t got = fread(buf, 1, (size_t)n, f);
  fclose(f);
  if (got != (size_t)n) { free(buf); return NULL; }
  buf[n] = '\0';
  *len_out = (size_t)n;
  return buf;
}
/* ------------------------------------------------------------------------- */
/* s2l.parse(path) -> AST table                                               */
/* ------------------------------------------------------------------------- */
/* Export a Lua source file's AST as a Lua table.
 *
 * On success, pushes one table on L's stack and returns 0. On failure, fills
 * err (when provided) and returns non-zero without pushing anything.
 * The chunk is left for the VM's garbage collector: chunk_free() invalidates
 * string identities still reachable from the exported table in this engine.
 */
int s2l_export_ast(lua_State *L, const char *path, char *err, size_t errlen) {
  size_t len = 0;
  char *source = read_file(path, &len);
  if (!source) {
    if (err && errlen)
      snprintf(err, errlen, "cannot read %s: %s", path, strerror(errno));
    return 1;
  }
  char parse_err[2048];
  Chunk *chunk = lua_parse(L->vm, source, len, path, parse_err, sizeof(parse_err));
  free(source);
  if (!chunk) {
    if (err && errlen) snprintf(err, errlen, "%s", parse_err);
    return 1;
  }

  AstCtx ctx;
  ctx_init(&ctx, L);
  Table *root = table_new_hint(L->vm, 0, 4);
  lua_ts_push(L, tv_table(root));
  set(&ctx, root, ctx.k_body, tv_table(ast_stmt_array(&ctx, chunk->root->body)));
  set(&ctx, root, ctx.k_line, tv_int(chunk->root->line));
  return 0;
}

/* Lua-facing wrapper used by the standalone test host. */
static int l_s2l_parse(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1 || args[0].tt != TV_STR)
    lua_error_msg(L, "s2l.parse: expected a file path");
  char err[2048];
  if (s2l_export_ast(L, vstr(args[0])->data, err, sizeof(err)) != 0)
    lua_error_msg(L, err);
  return 1;
}

int s2l_register_ast_export(lua_State *L) {
  /* The compiler is a short-lived, allocation-heavy pass.  Keep the
   * conservative collector out of it: the AST and block graph are large
   * enough that a collection mid-compile can see only part of the live
   * compiler state and stall. */
  L->vm->threshold = (size_t)-1;
  lua_register_global(L->vm, "s2l_parse", l_s2l_parse);
  return 0;
}

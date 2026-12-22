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
static void set_str(lua_State *L, Table *t, const char *key, const char *value) {
  table_setstr(L->vm, t, key, tv_str(ts_newz(L->vm, value)));
}
static void set_int(lua_State *L, Table *t, const char *key, int64_t value) {
  table_setstr(L->vm, t, key, tv_int(value));
}
static void set_bool(lua_State *L, Table *t, const char *key, int value) {
  table_setstr(L->vm, t, key, tv_bool(value));
}
static void set_value(lua_State *L, Table *t, const char *key, TValue value) {
  table_setstr(L->vm, t, key, value);
}
static TValue copy_ts(lua_State *L, TString *s) {
  if (!s) return tv_str(ts_newz(L->vm, ""));
  return tv_str(ts_new(L->vm, s->data, s->len));
}

static void arr_push(lua_State *L, Table *arr, TValue value) {
  int n = table_len(arr);
  table_set(L, arr, tv_int(n + 1), value);
}
static Table *new_object(lua_State *L, const char *kind) {
  Table *t = table_new(L->vm);
  set_str(L, t, "kind", kind);
  return t;
}
static Table *ast_expr(lua_State *L, Expr *e);
static Table *ast_proto(lua_State *L, Proto *p);
static Table *ast_stmt_array(lua_State *L, Stmt *s);
static Table *ast_expr_array(lua_State *L, Expr **items, int n);
static Table *ast_stmt(lua_State *L, Stmt *s) {
  if (!s) return NULL;
  const char *name = (s->kind < sizeof(stmt_kinds) / sizeof(stmt_kinds[0]))
                         ? stmt_kinds[s->kind]
                         : "?";
  Table *t = new_object(L, name);
  set_int(L, t, "line", s->line);
  if (s->kind == S_EXPR) {
    Table *e = ast_expr(L, s->e);
    if (e) set_value(L, t, "e", tv_table(e));
  } else if (s->kind == S_ASSIGN) {
    Table *lhs = ast_expr_array(L, s->lhs, s->nlhs);
    Table *rhs = ast_expr_array(L, s->rhs, s->nrhs);
    set_value(L, t, "lhs", tv_table(lhs));
    set_value(L, t, "rhs", tv_table(rhs));
  } else if (s->kind == S_LOCAL) {
    Table *names = table_new(L->vm);
    for (int i = 0; i < s->nnames; i++)
      arr_push(L, names, copy_ts(L, s->names[i]));
    Table *rhs = ast_expr_array(L, s->rhs, s->nrhs);
    set_value(L, t, "names", tv_table(names));
    set_value(L, t, "rhs", tv_table(rhs));
  } else if (s->kind == S_LOCALFUNC || s->kind == S_FUNCTION) {
    Table *names = table_new(L->vm);
    for (int i = 0; i < s->nnames; i++)
      arr_push(L, names, copy_ts(L, s->names[i]));
    set_value(L, t, "names", tv_table(names));
    if (s->proto) set_value(L, t, "proto", tv_table(ast_proto(L, s->proto)));
  } else if (s->kind == S_DO) {
    set_value(L, t, "body", tv_table(ast_stmt_array(L, s->body)));
  } else if (s->kind == S_WHILE || s->kind == S_REPEAT) {
    Table *e = ast_expr(L, s->e);
    if (e) set_value(L, t, "e", tv_table(e));
    set_value(L, t, "body", tv_table(ast_stmt_array(L, s->body)));
  } else if (s->kind == S_IF) {
    Table *conds = table_new(L->vm);
    Table *blocks = table_new(L->vm);
    for (int i = 0; i < s->nclauses; i++) {
      Table *e = ast_expr(L, s->conds[i]);
      if (e) arr_push(L, conds, tv_table(e));
      Table *b = ast_stmt_array(L, s->blocks[i]);
      arr_push(L, blocks, tv_table(b));
    }
    set_value(L, t, "conds", tv_table(conds));
    set_value(L, t, "blocks", tv_table(blocks));
    set_value(L, t, "elsebody", tv_table(ast_stmt_array(L, s->elsebody)));
  } else if (s->kind == S_NUMFOR) {
    if (s->var) set_value(L, t, "var", copy_ts(L, s->var));
    Table *start = ast_expr(L, s->start);
    Table *limit = ast_expr(L, s->limit);
    Table *step = ast_expr(L, s->step);
    if (start) set_value(L, t, "start", tv_table(start));
    if (limit) set_value(L, t, "limit", tv_table(limit));
    if (step) set_value(L, t, "step", tv_table(step));
    set_value(L, t, "body", tv_table(ast_stmt_array(L, s->body)));
  } else if (s->kind == S_GENFOR) {
    Table *vars = table_new(L->vm);
    for (int i = 0; i < s->nvars; i++)
      arr_push(L, vars, copy_ts(L, s->names[i]));
    set_value(L, t, "vars", tv_table(vars));
    set_value(L, t, "exprs", tv_table(ast_expr_array(L, s->exprs, s->nexprs)));
    set_value(L, t, "body", tv_table(ast_stmt_array(L, s->body)));
  } else if (s->kind == S_RETURN) {
    set_value(L, t, "rhs", tv_table(ast_expr_array(L, s->rhs, s->nrhs)));
  }
  return t;
}
static Table *ast_stmt_array(lua_State *L, Stmt *s) {
  Table *arr = table_new(L->vm);
  for (; s; s = s->next) {
    Table *child = ast_stmt(L, s);
    if (child) arr_push(L, arr, tv_table(child));
  }
  return arr;
}
static Table *ast_expr_array(lua_State *L, Expr **items, int n) {
  Table *arr = table_new(L->vm);
  for (int i = 0; i < n; i++) {
    Table *child = ast_expr(L, items[i]);
    if (child) arr_push(L, arr, tv_table(child));
  }
  return arr;
}
static Table *ast_expr(lua_State *L, Expr *e) {
  if (!e) return NULL;
  const char *name = (e->kind < sizeof(expr_kinds) / sizeof(expr_kinds[0]))
                         ? expr_kinds[e->kind]
                         : "?";
  Table *t = new_object(L, name);
  set_int(L, t, "line", e->line);
  switch (e->kind) {
    case E_NIL:
    case E_TRUE:
    case E_FALSE:
    case E_VARARG:
      break;
    case E_INT:
      set_int(L, t, "value", e->u.i.v);
      break;
    case E_NUM:
      set_value(L, t, "value", tv_num(e->u.n.v));
      break;
    case E_STR:
      set_value(L, t, "value", copy_ts(L, e->u.s.s));
      break;
    case E_NAME:
      if (e->u.name.ref.ref.name)
        set_value(L, t, "name", copy_ts(L, e->u.name.ref.ref.name));
      set_int(L, t, "refkind", e->u.name.ref.ref.kind);
      set_int(L, t, "refidx", e->u.name.ref.ref.idx);
      break;
    case E_INDEX: {
      Table *obj = ast_expr(L, e->u.index.obj);
      Table *key = ast_expr(L, e->u.index.key);
      if (obj) set_value(L, t, "obj", tv_table(obj));
      if (key) set_value(L, t, "key", tv_table(key));
      break;
    }
    case E_CALL: {
      Table *fn = ast_expr(L, e->u.call.fn);
      if (fn) set_value(L, t, "fn", tv_table(fn));
      set_value(L, t, "args", tv_table(ast_expr_array(L, e->u.call.args,
                                                      e->u.call.nargs)));
      break;
    }
    case E_METHODCALL: {
      Table *obj = ast_expr(L, e->u.mcall.obj);
      if (obj) set_value(L, t, "obj", tv_table(obj));
      if (e->u.mcall.name) set_value(L, t, "name", copy_ts(L, e->u.mcall.name));
      set_value(L, t, "args", tv_table(ast_expr_array(L, e->u.mcall.args,
                                                      e->u.mcall.nargs)));
      break;
    }
    case E_FUNCTION:
      if (e->u.func.proto)
        set_value(L, t, "proto", tv_table(ast_proto(L, e->u.func.proto)));
      break;
    case E_TABLE: {
      Table *fields = table_new(L->vm);
      for (int i = 0; i < e->u.table.nfields; i++) {
        TableField *f = &e->u.table.fields[i];
        Table *ft = table_new(L->vm);
        set_int(L, ft, "fkind", f->kind);
        Table *key = ast_expr(L, f->key);
        Table *value = ast_expr(L, f->value);
        if (key) set_value(L, ft, "key", tv_table(key));
        if (value) set_value(L, ft, "value", tv_table(value));
        arr_push(L, fields, tv_table(ft));
      }
      set_value(L, t, "fields", tv_table(fields));
      break;
    }
    case E_BINOP: {
      int op = e->u.bin.op;
      set_str(L, t, "op",
              (op >= 0 && op < (int)(sizeof(binop_names) / sizeof(binop_names[0])))
                  ? binop_names[op]
                  : "?");
      Table *a = ast_expr(L, e->u.bin.a);
      Table *b = ast_expr(L, e->u.bin.b);
      if (a) set_value(L, t, "a", tv_table(a));
      if (b) set_value(L, t, "b", tv_table(b));
      break;
    }
    case E_UNOP: {
      int op = e->u.un.op;
      set_str(L, t, "op",
              (op >= 0 && op < (int)(sizeof(unop_names) / sizeof(unop_names[0])))
                  ? unop_names[op]
                  : "?");
      Table *a = ast_expr(L, e->u.un.a);
      if (a) set_value(L, t, "a", tv_table(a));
      break;
    }
    case E_PAREN: {
      Table *inner = ast_expr(L, e->u.paren.e);
      if (inner) set_value(L, t, "e", tv_table(inner));
      break;
    }
    default:
      break;
  }
  return t;
}
static Table *ast_proto(lua_State *L, Proto *p) {
  Table *t = table_new(L->vm);
  set_int(L, t, "line", p->line);
  set_int(L, t, "nparams", p->nparams);
  Table *params = table_new(L->vm);
  for (int i = 0; i < p->nparams; i++)
    arr_push(L, params, copy_ts(L, p->paramnames[i]));
  set_value(L, t, "params", tv_table(params));
  set_bool(L, t, "is_vararg", p->is_vararg);
  set_value(L, t, "body", tv_table(ast_stmt_array(L, p->body)));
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

  Table *root = table_new(L->vm);
  lua_ts_push(L, tv_table(root));
  set_value(L, root, "body", tv_table(ast_stmt_array(L, chunk->root->body)));
  set_int(L, root, "line", chunk->root->line);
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

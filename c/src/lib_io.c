#include "lua.h"

#include <stdlib.h>
#include <string.h>
#include <ctype.h>

typedef struct FileHandle {
  FILE *f;
  int closed;
  int closeable;
  char *name;
} FileHandle;

static TValue file_meta_value(lua_State *L) {
  return table_getstr(L->vm, L->vm->registry, "__file_meta");
}

static FileHandle *check_file(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs || args[i - 1].tt != TV_USERDATA)
    lua_argerror(L, i, "FILE* expected");
  Userdata *ud = (Userdata *)args[i - 1].u.gc;
  TValue fm = file_meta_value(L);
  if (!ttistable(ud->meta) || !ttistable(fm) || vtable(ud->meta) != vtable(fm))
    lua_argerror(L, i, "FILE* expected");
  FileHandle *fh = (FileHandle *)ud->data;
  if (!fh) lua_argerror(L, i, "FILE* expected");
  return fh;
}

static void file_finalizer(Userdata *ud) {
  FileHandle *fh = (FileHandle *)ud->data;
  if (fh) {
    if (fh->f && fh->closeable && !fh->closed) fclose(fh->f);
    free(fh->name);
    free(fh);
  }
}

static TValue push_file(lua_State *L, FILE *f, int closeable, const char *name) {
  TValue fm = file_meta_value(L);
  Userdata *ud = (Userdata *)gc_alloc(L->vm, sizeof(Userdata), GC_USERDATA);
  FileHandle *fh = (FileHandle *)calloc(1, sizeof(FileHandle));
  if (!fh) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
  fh->f = f;
  fh->closed = 0;
  fh->closeable = closeable;
  fh->name = NULL;
  if (name) {
    size_t n = strlen(name);
    fh->name = (char *)malloc(n + 1);
    if (!fh->name) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
    memcpy(fh->name, name, n + 1);
  }
  ud->data = fh;
  ud->meta = fm;
  ud->final = file_finalizer;
  return tv_userdata(ud);
}

static int file_write(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  if (fh->closed) lua_runerror(L, "attempt to use a closed file");
  for (int i = 1; i < nargs; i++) {
    TValue v = args[i];
    if (v.tt == TV_STR) {
      if (vstr(v)->len && fwrite(vstr(v)->data, 1, vstr(v)->len, fh->f) != vstr(v)->len)
        lua_runerror(L, "write error");
    } else if (v.tt == TV_INT || v.tt == TV_NUM) {
      TString *s = v_num2str(L->vm, v);
      if (s->len && fwrite(s->data, 1, s->len, fh->f) != s->len) lua_runerror(L, "write error");
    } else {
      lua_argerror(L, i + 1, "string expected");
    }
  }
  lua_ts_push(L, args[0]);
  return 1;
}

static int read_line(lua_State *L, FILE *f, int keep_newline, TValue *out) {
  Buf b;
  buf_init(&b, L->vm);
  int c;
  int any = 0;
  while ((c = fgetc(f)) != EOF) {
    any = 1;
    if (c == '\n') {
      if (keep_newline) buf_addc(&b, '\n');
      break;
    }
    buf_addc(&b, (char)c);
  }
  if (!any && c == EOF) { buf_free(&b); return 0; }
  if (!keep_newline && b.len > 0 && b.b[b.len - 1] == '\r') b.len--;
  *out = tv_str(ts_new(L->vm, b.b, b.len));
  buf_free(&b);
  return 1;
}

static int read_all(lua_State *L, FILE *f, TValue *out) {
  Buf b;
  buf_init(&b, L->vm);
  char tmp[4096];
  size_t n;
  while ((n = fread(tmp, 1, sizeof(tmp), f)) > 0) buf_add(&b, tmp, n);
  *out = tv_str(buf_str(&b));
  buf_free(&b);
  return 1;
}

static int read_number(lua_State *L, FILE *f, TValue *out) {
  Buf b;
  buf_init(&b, L->vm);
  int c;
  while ((c = fgetc(f)) != EOF && isspace((unsigned char)c)) {}
  if (c == EOF) { buf_free(&b); return 0; }
  while (c != EOF) {
    if (isalnum((unsigned char)c) || c == '.' || c == '+' || c == '-' || c == 'x' || c == 'X') {
      buf_addc(&b, (char)c);
      c = fgetc(f);
    } else {
      ungetc(c, f);
      break;
    }
  }
  TValue v;
  if (!lua_str2num(b.b, b.len, &v)) { buf_free(&b); return 0; }
  *out = v;
  buf_free(&b);
  return 1;
}

static int read_one(lua_State *L, FILE *f, const char *fmt, TValue *out) {
  if (strcmp(fmt, "l") == 0 || strcmp(fmt, "*l") == 0) return read_line(L, f, 0, out);
  if (strcmp(fmt, "L") == 0 || strcmp(fmt, "*L") == 0) return read_line(L, f, 1, out);
  if (strcmp(fmt, "a") == 0 || strcmp(fmt, "*a") == 0) return read_all(L, f, out);
  if (strcmp(fmt, "n") == 0 || strcmp(fmt, "*n") == 0) return read_number(L, f, out);
  return -1;
}

static int file_read(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  if (fh->closed) lua_runerror(L, "attempt to use a closed file");
  int nres = 0;
  if (nargs <= 1) {
    TValue v;
    if (read_line(L, fh->f, 0, &v)) { lua_ts_push(L, v); return 1; }
    return 0;
  }
  for (int i = 1; i < nargs; i++) {
    TValue v;
    if (args[i].tt == TV_INT || args[i].tt == TV_NUM) {
      int64_t n = lua_checkinteger(L, args, nargs, i + 1);
      if (n < 0) lua_argerror(L, i + 1, "invalid format");
      char *buf = (char *)malloc((size_t)n + 1);
      if (!buf) { fprintf(stderr, "slc: out of memory\n"); exit(1); }
      size_t got = fread(buf, 1, (size_t)n, fh->f);
      if (got == 0 && n > 0) { free(buf); break; }
      lua_ts_push(L, tv_str(ts_new(L->vm, buf, got)));
      free(buf);
      nres++;
    } else {
      const char *fmt = lua_checklstring(L, args, nargs, i + 1, NULL);
      int r = read_one(L, fh->f, fmt, &v);
      if (r < 0) lua_argerror(L, i + 1, "invalid format");
      if (r == 0) break;
      lua_ts_push(L, v);
      nres++;
    }
  }
  return nres;
}

static int file_close(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  if (fh->closed) { lua_ts_push(L, tv_bool(1)); return 1; }
  fh->closed = 1;
  if (fh->closeable && fh->f) {
    if (fclose(fh->f) != 0) {
      lua_ts_push(L, tv_nil());
      lua_ts_push(L, tv_str(ts_newz(L->vm, "close failed")));
      return 2;
    }
  }
  fh->f = NULL;
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int lines_iter(lua_State *L, TValue *args, int nargs) {
  (void)args; (void)nargs;
  if (!L->cfunc || L->cfunc->nup < 2) lua_runerror(L, "bad line iterator");
  TValue fv = L->cfunc->up[0];
  if (fv.tt != TV_USERDATA) return 0;
  Userdata *ud = (Userdata *)fv.u.gc;
  FileHandle *fh = (FileHandle *)ud->data;
  if (!fh || fh->closed || !fh->f) return 0;
  TValue v;
  if (read_line(L, fh->f, 0, &v)) { lua_ts_push(L, v); return 1; }
  if (truthy(L->cfunc->up[1])) {
    if (fh->closeable && fh->f) fclose(fh->f);
    fh->f = NULL;
    fh->closed = 1;
  }
  return 0;
}

static TValue make_lines_iter(lua_State *L, TValue fv, int close) {
  CClosure *cl = lua_new_cclosure(L->vm, lines_iter, "lines", 2);
  cl->up[0] = fv;
  cl->up[1] = tv_bool(close);
  return tv_cclosure(cl);
}

static int file_lines(lua_State *L, TValue *args, int nargs) {
  check_file(L, args, nargs, 1);
  lua_ts_push(L, make_lines_iter(L, args[0], 0));
  return 1;
}

static int file_seek(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  if (fh->closed) lua_runerror(L, "attempt to use a closed file");
  const char *whence = lua_optlstring(L, args, nargs, 2, "cur", NULL);
  int64_t off = lua_optinteger(L, args, nargs, 3, 0);
  int w = SEEK_SET;
  if (strcmp(whence, "cur") == 0) w = SEEK_CUR;
  else if (strcmp(whence, "end") == 0) w = SEEK_END;
  else if (strcmp(whence, "set") != 0) lua_argerror(L, 2, "invalid option");
  if (fseek(fh->f, (long)off, w) != 0) {
    lua_ts_push(L, tv_nil());
    lua_ts_push(L, tv_str(ts_newz(L->vm, "seek failed")));
    return 2;
  }
  long pos = ftell(fh->f);
  lua_ts_push(L, tv_int((int64_t)pos));
  return 1;
}

static int file_flush(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  if (fh->closed) lua_runerror(L, "attempt to use a closed file");
  fflush(fh->f);
  lua_ts_push(L, tv_bool(1));
  return 1;
}

static int file_tostring(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = check_file(L, args, nargs, 1);
  Buf b;
  buf_init(&b, L->vm);
  if (fh->closed) buf_addz(&b, "file (closed)");
  else if (fh->name) buf_addf(&b, "file (%s)", fh->name);
  else buf_addz(&b, "file (0x0)");
  lua_ts_push(L, tv_str(buf_str(&b)));
  buf_free(&b);
  return 1;
}

static int io_open(lua_State *L, TValue *args, int nargs) {
  const char *path = lua_checklstring(L, args, nargs, 1, NULL);
  const char *mode = lua_optlstring(L, args, nargs, 2, "r", NULL);
  char m[16];
  snprintf(m, sizeof(m), "%s", mode);
  if (!strchr(m, 'b')) strncat(m, "b", sizeof(m) - strlen(m) - 1);
  FILE *f = fopen(path, m);
  if (!f) {
    lua_ts_push(L, tv_nil());
    lua_ts_push(L, tv_str(ts_newz(L->vm, "cannot open file")));
    lua_ts_push(L, tv_int(1));
    return 3;
  }
  lua_ts_push(L, push_file(L, f, 1, path));
  return 1;
}

static int io_close(lua_State *L, TValue *args, int nargs) {
  if (nargs >= 1) return file_close(L, args, nargs);
  TValue out = lua_get_global(L, "io");
  (void)out;
  return 0;
}

static int io_write(lua_State *L, TValue *args, int nargs) {
  FileHandle *fh = NULL;
  TValue out = lua_get_global(L, "io");
  if (ttistable(out)) {
    TValue f = table_getstr(L->vm, vtable(out), "stdout");
    if (ttisfulluserdata(f)) fh = (FileHandle *)((Userdata *)f.u.gc)->data;
  }
  if (!fh) lua_runerror(L, "io.stdout not available");
  for (int i = 0; i < nargs; i++) {
    TValue v = args[i];
    if (v.tt == TV_STR) fwrite(vstr(v)->data, 1, vstr(v)->len, fh->f);
    else if (v.tt == TV_INT || v.tt == TV_NUM) {
      TString *s = v_num2str_raw(L->vm, v);
      fwrite(s->data, 1, s->len, fh->f);
    } else lua_argerror(L, i + 1, "string expected");
  }
  return 0;
}

static int io_read(lua_State *L, TValue *args, int nargs) {
  TValue out = lua_get_global(L, "io");
  if (!ttistable(out)) return 0;
  TValue f = table_getstr(L->vm, vtable(out), "stdin");
  if (!ttisfulluserdata(f)) return 0;
  TValue pargs[8];
  pargs[0] = f;
  int n = nargs < 7 ? nargs : 7;
  for (int i = 0; i < n; i++) pargs[i + 1] = args[i];
  return file_read(L, pargs, n + 1);
}

static int io_lines(lua_State *L, TValue *args, int nargs) {
  if (nargs >= 1 && !ttisnil(args[0])) {
    const char *path = lua_checklstring(L, args, nargs, 1, NULL);
    FILE *f = fopen(path, "rb");
    if (!f) lua_runerror(L, "cannot open file '%s'", path);
    TValue fv = push_file(L, f, 1, path);
    lua_ts_push(L, make_lines_iter(L, fv, 1));
    return 1;
  }
  TValue out = lua_get_global(L, "io");
  if (!ttistable(out)) return 0;
  TValue f = table_getstr(L->vm, vtable(out), "stdin");
  lua_ts_push(L, make_lines_iter(L, f, 0));
  return 1;
}

static int io_type(lua_State *L, TValue *args, int nargs) {
  if (nargs < 1 || args[0].tt != TV_USERDATA) { lua_ts_push(L, tv_nil()); return 1; }
  Userdata *ud = (Userdata *)args[0].u.gc;
  TValue fm = file_meta_value(L);
  if (!ttistable(ud->meta) || !ttistable(fm) || vtable(ud->meta) != vtable(fm)) {
    lua_ts_push(L, tv_nil());
    return 1;
  }
  FileHandle *fh = (FileHandle *)ud->data;
  lua_ts_push(L, tv_str(ts_newz(L->vm, (fh && fh->closed) ? "closed file" : "file")));
  return 1;
}

void lua_open_io(lua_State *L) {
  VM *vm = L->vm;
  Table *meta = table_new(vm);
  table_setstr(vm, vm->registry, "__file_meta", tv_table(meta));
  Table *methods = meta;
  lua_register_field(vm, methods, "read", file_read);
  lua_register_field(vm, methods, "write", file_write);
  lua_register_field(vm, methods, "close", file_close);
  lua_register_field(vm, methods, "lines", file_lines);
  lua_register_field(vm, methods, "seek", file_seek);
  lua_register_field(vm, methods, "flush", file_flush);
  table_setstr(vm, meta, "__index", tv_table(meta));
  CClosure *tostr = lua_new_cclosure(vm, file_tostring, "__tostring", 0);
  table_setstr(vm, meta, "__tostring", tv_cclosure(tostr));

  Table *io = table_new(vm);
  table_setstr(vm, vm->globals, "io", tv_table(io));
  lua_register_field(vm, io, "open", io_open);
  lua_register_field(vm, io, "close", io_close);
  lua_register_field(vm, io, "write", io_write);
  lua_register_field(vm, io, "read", io_read);
  lua_register_field(vm, io, "lines", io_lines);
  lua_register_field(vm, io, "type", io_type);
  table_setstr(vm, io, "stdout", push_file(L, stdout, 0, "stdout"));
  table_setstr(vm, io, "stderr", push_file(L, stderr, 0, "stderr"));
  table_setstr(vm, io, "stdin", push_file(L, stdin, 0, "stdin"));
}

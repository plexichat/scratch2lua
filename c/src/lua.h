#ifndef SLC_LUA_H
#define SLC_LUA_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <setjmp.h>

#ifdef _WIN32
#include <windows.h>
#elif !defined(__wasm__)
#include <ucontext.h>
#endif

#define l_noret __attribute__((noreturn)) void

#define SLC_VERSION "0.1.0"
#define LUA_COMPAT_VERSION "Lua 5.4"
#define LUA_TRACE_FRAMES 36

typedef struct VM VM;
typedef struct lua_State lua_State;
typedef struct GCObject GCObject;
typedef struct TString TString;
typedef struct Table Table;
typedef struct Closure Closure;
typedef struct CClosure CClosure;
typedef struct Cell Cell;
typedef struct Upval Upval;
typedef struct VMFrame VMFrame;
typedef struct Chunk Chunk;
typedef struct Frame Frame;
typedef struct Userdata Userdata;
typedef struct Proto Proto;
typedef struct Stmt Stmt;
typedef struct Expr Expr;
typedef struct Eval Eval;

enum {
  TV_NIL = 0,
  TV_BOOL,
  TV_INT,
  TV_NUM,
  TV_STR,
  TV_TABLE,
  TV_LCLOSURE,
  TV_CCLOSURE,
  TV_THREAD,
  TV_USERDATA
};

typedef struct TValue {
  uint8_t tt;
  union {
    int b;
    int64_t i;
    double n;
    void *p;
    GCObject *gc;
  } u;
} TValue;

/* GC object kinds */
enum {
  GC_STRING = 1,
  GC_TABLE,
  GC_CELL,
  GC_LCLOSURE,
  GC_CCLOSURE,
  GC_THREAD,
  GC_FRAME,
  GC_CHUNK,
  GC_USERDATA,
  GC_UPVAL
};

struct GCObject {
  GCObject *gcnext;
  uint8_t gctype;
  uint8_t marked;
  uint16_t pad;
  size_t size;
};

struct TString {
  GCObject gc;
  uint32_t hash;
  uint32_t pad;
  size_t len;
  TString *hnext;
  char data[];
};

struct Cell {
  GCObject gc;
  TValue v;
};

/* An upvalue: while open, `v` points at a live register slot; once closed it
 * points at `value`. Closures hold Upval* so a captured local can be shared by
 * several closures without copying. */
struct Upval {
  GCObject gc;
  TValue *v;
  TValue value;
  struct Upval *nextopen;
};

struct Closure {
  GCObject gc;
  Proto *proto;
  Upval **upvals;
  int nupvals;
  TValue env;
  Upval *upvals_inline[2];
};

typedef int (*CFunc)(lua_State *L, TValue *args, int nargs);

/* Builtins the VM loop evaluates inline when the call shape is the plain one
 * (see vm_try_intrinsic). Zero means an ordinary C function. */
enum {
  INTR_NONE = 0,
  INTR_TONUMBER,
  INTR_TYPE,
  INTR_FLOOR,
  INTR_CEIL,
  INTR_ABS,
  INTR_SQRT,
  INTR_SIN,
  INTR_COS,
  INTR_TAN,
  INTR_SELECT,
  /* Native scratch fast paths (lib_fast.c) evaluated by fast_intrinsic_value. */
  INTR_FAST_NUM,
  INTR_FAST_ROUND,
  INTR_FAST_BOOL,
  INTR_FAST_CMP,
  INTR_FAST_SIN,
  INTR_FAST_COS,
  INTR_FAST_TAN,
  INTR_FAST_ABS,
  INTR_FAST_FLOOR,
  INTR_FAST_CEIL,
  INTR_FAST_SQRT,
  INTR_FAST_LETTER_OF,
  INTR_FAST_NAN_ZERO,
  INTR_FAST_TO_NUMBER,
  INTR_FAST_EQ,
  INTR_FAST_GT_NUM,
  INTR_FAST_GT,
  INTR_FAST_LT
};

struct CClosure {
  GCObject gc;
  CFunc fn;
  TString *name;
  int nup;
  uint8_t intrinsic;
  /* The function reads its arguments before anything that can grow L->stack,
   * so op_call may pass the register stack directly instead of copying them
   * into a local buffer. */
  uint8_t fastcall;
  TValue up[1];
};

struct Userdata {
  GCObject gc;
  void *data;
  TValue meta;
  void (*final)(Userdata *ud);
};

/* One slot of a table's hash part.  `next` is the index of the next node in
 * the same bucket chain, or -1 at the end of a chain.  A node is free when
 * its key is nil; a node whose value is nil is a key that was deleted but is
 * kept so an in-progress traversal can still find its position. */
typedef struct TableNode {
  TValue key;
  TValue value;
  int32_t next;
} TableNode;

struct Table {
  GCObject gc;
  TValue meta;
  TValue *array;      /* dense part: keys 1..asize */
  int asize;
  int acap;
  TableNode *node;    /* hash part: one contiguous node array */
  int nnode;          /* node slots, a power of two (0 when empty) */
  int nused;          /* nodes holding a key, deleted ones included */
  int lastfree;       /* highest node index not handed out yet */
  int lastnext;       /* node last returned by table_next, -1 when unknown */
};

/* Bits in Table.gc.pad: which parts may hold collectable values, so the
 * marker can skip numeric-only arrays and hash parts. Set on every store of
 * a collectable and cleared by the marker when a scan finds none. */
#define TABLE_GC_ARRAY 1u
#define TABLE_GC_HASH 2u

#if defined(__GNUC__) && !defined(__clang__)
/* GCC's builtin setjmp/longjmp skip the SEH frame registration that MinGW's
 * setjmp does on Windows x64, and unwind without RtlUnwind, which is both
 * cheaper per protected call and safe across a fiber stack. */
typedef void *slc_jmpbuf[8];
#define slc_setjmp(b) __builtin_setjmp(b)
#define slc_longjmp(b, v) __builtin_longjmp(b, v)
#else
typedef jmp_buf slc_jmpbuf;
#define slc_setjmp(b) setjmp(b)
#define slc_longjmp(b, v) longjmp(b, v)
#endif

typedef struct ErrJmp {
  slc_jmpbuf buf;
  struct ErrJmp *prev;
} ErrJmp;

struct lua_State {
  GCObject gc;
  VM *vm;
  struct lua_State *next;   /* all threads */
  struct lua_State *caller;
  int status;               /* 0 suspended, 1 running, 2 normal, 3 dead */
  int ismain;
  int failed;
  int started;

#if defined(_WIN32) || defined(__wasm__)
  void *fiber;
  char *stack_low;
  char *stack_high;
  size_t stack_size;
#else
  ucontext_t ctx;
  /* Non-NULL once the context exists; the shared scheduler code tests it. */
  void *fiber;
  char *stack_low;
  size_t stack_size;
#endif
  char *sp_at_switch;
#ifdef __wasm__
  /* The project line this thread was suspended on.  On wasm a suspended
   * thread's C stack is owned by the host runtime, so a debugger reads this
   * recorded value instead of walking another fiber's VM frames. */
  int switch_line;
  /* The live part of this thread's WebAssembly stack, copied out at every
   * suspension.  The host runtime hands a new stack the same linear-memory
   * region as a suspended one, so the copy is what makes a suspended
   * coroutine's C frames survive another coroutine running. */
  char *wasm_stack_save;
  size_t wasm_stack_save_len;
  size_t wasm_stack_save_cap;
#endif

  TValue *xfer;             /* resume/yield transfer values */
  int nxfer;
  int xfercap;
  TValue startfn;
  void *slot;

  TValue *ts;               /* temporary/result stack, GC-visible */
  int tstop;
  int tscap;

  TValue *stack;            /* register stack for the bytecode VM */
  int stacksize;
  int stacktop;

  ErrJmp *errjmp;
  TValue errval;
  int errcode;

  int nCcalls;
  int cframes;   /* nesting depth of C functions, for error levels and traces */
  const char *cfuncname;
  int arith_ra;      /* registers the running arithmetic opcode read, for
                        naming operands in an error */
  int arith_rb;
  /* Frames as they were when the last error was raised, for debug.traceback in
   * a message handler; cleared as soon as another Lua function starts. */
  struct { const char *chunk; const char *func; int line; int defined; }
      trace[36];
  int trace_n;
  CClosure *cfunc;
  /* bit 0: a C function is running; bit 1: that C function was called from
   * C code (which decides whether an error message gets a source position). */
  int cstate;
  Eval *eval;
  VMFrame *vmframe;
};

enum { CO_SUSPENDED = 0, CO_RUNNING = 1, CO_NORMAL = 2, CO_DEAD = 3 };

/* ---- parser AST ---- */
enum {
  E_NIL = 1, E_TRUE, E_FALSE, E_INT, E_NUM, E_STR, E_VARARG,
  E_FUNCTION, E_TABLE, E_NAME, E_INDEX, E_CALL, E_METHODCALL,
  E_BINOP, E_UNOP, E_PAREN
};

enum {
  VR_LOCAL = 1, VR_UPVAL, VR_GLOBAL, VR_ENV
};

typedef struct VarRef {
  int kind;
  int idx;
  TString *name;
} VarRef;

typedef struct NameRef {
  VarRef ref;
  VarRef env;
  int has_env;
} NameRef;

enum {
  B_ADD, B_SUB, B_MUL, B_DIV, B_IDIV, B_MOD, B_POW, B_CONCAT,
  B_EQ, B_NE, B_LT, B_LE, B_GT, B_GE,
  B_BAND, B_BOR, B_BXOR, B_SHL, B_SHR,
  B_AND, B_OR
};

enum { U_NEG, U_NOT, U_LEN, U_BNOT };

typedef struct TableField {
  int kind; /* 0 list, 1 keyed, 2 namekey */
  Expr *key;
  Expr *value;
} TableField;

struct Expr {
  uint8_t kind;
  int line;
  union {
    struct { int64_t v; } i;
    struct { double v; } n;
    struct { TString *s; } s;
    struct { NameRef ref; } name;
    struct { Expr *obj; Expr *key; } index;
    struct { Expr *fn; Expr **args; int nargs; } call;
    struct { Expr *obj; TString *name; Expr **args; int nargs; } mcall;
    struct { Proto *proto; } func;
    struct { TableField *fields; int nfields; } table;
    struct { int op; Expr *a; Expr *b; } bin;
    struct { int op; Expr *a; } un;
    struct { Expr *e; } paren;
  } u;
};

typedef struct UpvalDesc {
  int instack;
  int idx;
  TString *name;
} UpvalDesc;

enum {
  S_EMPTY = 1, S_EXPR, S_ASSIGN, S_LOCAL, S_LOCALFUNC, S_DO, S_WHILE,
  S_REPEAT, S_IF, S_NUMFOR, S_GENFOR, S_FUNCTION, S_RETURN, S_BREAK
};

struct Stmt {
  uint8_t kind;
  int line;
  Stmt *next;

  Expr *e;                  /* expr stmt, while/repeat condition */
  Expr **lhs; int nlhs;     /* assignment targets */
  Expr **rhs; int nrhs;     /* assignment/return expressions */
  TString **names; int nnames; /* locals */
  int *slots; int nslots;     /* local slots */
  Stmt *body;
  Stmt *elsebody;

  /* if clauses */
  Expr **conds; Stmt **blocks; int nclauses;

  /* numeric for */
  TString *var;
  Expr *start, *limit, *step;

  /* generic for */
  TString **vars; int nvars;
  Expr **exprs; int nexprs;

  Proto *proto;
};

/* ---- bytecode ---- */

/* One instruction, 8 bytes: opcode, three register/operand bytes, and a 32-bit
 * field for constants, jump offsets and immediates. */
typedef struct Instr {
  uint8_t op;
  uint8_t a;
  uint8_t b;
  uint8_t c;
  int32_t d;
} Instr;

enum {
  /* loads and moves */
  OP_MOVE,       /* A b     R[A] = R[b] */
  OP_LOADK,      /* A d     R[A] = K[d] */
  OP_LOADNIL,    /* A b     R[A..A+b] = nil */
  OP_LOADBOOL,   /* A b     R[A] = (b != 0) */
  OP_LOADINT,    /* A d     R[A] = integer d */
  OP_GETUPVAL,   /* A b     R[A] = *up[b] */
  OP_SETUPVAL,   /* a b     *up[b] = R[a] */
  OP_GETENV,     /* A       R[A] = closure environment */
  OP_SETENV,     /* a       closure environment = R[a] */
  OP_GETGLOBAL,  /* A d     R[A] = env[K[d]] */
  OP_SETGLOBAL,  /* a d     env[K[d]] = R[a] */
  OP_GETTABUP,   /* A b c   R[A] = *up[b][K[c]] */
  OP_SETTABUP,   /* a b c   *up[b][K[c]] = R[a] */
  /* tables */
  OP_GETTABLE,   /* A b c   R[A] = R[b][R[c]] */
  OP_GETFIELD,   /* A b d   R[A] = R[b][K[d]] */
  OP_GETIDX,     /* A b d   R[A] = R[b][integer d] */
  OP_SETTABLE,   /* a b c   R[a][R[b]] = R[c] */
  OP_SETFIELD,   /* a b d   R[a][K[d]] = R[b] */
  OP_SETIDX,     /* a b d   R[a][integer d] = R[b] */
  OP_SELF,       /* A b c   R[A+1] = R[b]; R[A] = R[b][R[c]] */
  OP_SELFK,      /* A b d   R[A+1] = R[b]; R[A] = R[b][K[d]] */
  OP_NEWTABLE,   /* A b c   R[A] = {} (array hint b, hash hint c) */
  OP_SETLIST,    /* A b c   R[A][c+i] = R[A+i] for i = 1..b */
  /* arithmetic */
  OP_ADD, OP_SUB, OP_MUL, OP_DIV, OP_IDIV, OP_MOD, OP_POW,
  OP_BAND, OP_BOR, OP_BXOR, OP_SHL, OP_SHR,
  OP_ADDK, OP_SUBK, OP_MULK, OP_DIVK,   /* A b d  R[A] = R[b] op K[d] */
  OP_ADDI, OP_SUBI, OP_MULI,            /* A b d  R[A] = R[b] op integer d */
  OP_UNM, OP_BNOT, OP_NOT, OP_LEN,      /* A b */
  OP_CONCAT,     /* A b c   R[A] = R[b] .. ... .. R[c] */
  /* comparisons, result is a boolean in R[A] */
  OP_EQ, OP_NE, OP_LT, OP_LE, OP_GT, OP_GE,          /* A b c */
  OP_EQK, OP_NEK, OP_LTK, OP_LEK, OP_GTK, OP_GEK,    /* A b d */
  OP_EQI, OP_NEI, OP_LTI, OP_LEI, OP_GTI, OP_GEI,    /* A b d */
  /* control */
  OP_JMP,        /* d */
  OP_JMPIF,      /* a d     if truthy(R[a]) pc += d */
  OP_JMPIFNOT,   /* a d     if !truthy(R[a]) pc += d */
  /* calls and closures */
  OP_CALL,       /* A b c   R[A] = fn, b-1 args, c-1 results */
  OP_TAILCALL,   /* A b     return R[A](R[A+1..A+b-1]) */
  OP_RETURN,     /* A b     return R[A..A+b-2] */
  OP_VARARG,     /* A b     R[A..A+b-2] = varargs (b == 0: all) */
  OP_CLOSURE,    /* A d     R[A] = closure of Proto[d] */
  OP_CLOSE,      /* a       close open upvalues >= R[a] */
  /* loops */
  OP_FORPREP,    /* A d     numeric for setup, jump to exit if empty */
  OP_FORLOOP,    /* A d     numeric for step, jump back to body */
  OP_TFORCALL,   /* A c     call iterator, c results into R[A+3..] */
  OP_TFORLOOP,   /* A d     if R[A+3] ~= nil then R[A+2] = R[A+3]; pc += d */
  OP_NANZERO,    /* A b     R[A] = NaN(R[b]) and 0 or R[b] */
  OP_NOP
};

struct Proto {
  Chunk *chunk;
  TString *name;
  int nparams;
  TString **paramnames;
  int is_vararg;
  int maxslots;
  int line;
  UpvalDesc upvals[255];
  int nupvals;
  Stmt *body;

  /* Bytecode produced from `body` by codegen.c. `lines` runs parallel to
   * `code` and gives the source line of each instruction. */
  Instr *code;
  int *lines;
  int ncode;
  TValue *k;
  int nk;
  Proto **protos;
  int nprotos;
  int nregs;
};

/* One active bytecode frame. The GC walks this chain to mark registers and
 * open upvalues precisely, so a frame's registers do not depend on the
 * conservative C-stack scan. */
typedef struct VMFrame {
  struct VMFrame *prev;
  Proto *proto;
  Instr *pc;
  Chunk *chunk;
  TValue *reg;
  int nreg;
  int c_calls;   /* L->nCcalls when the frame started: C frames sit in the gaps */
  int call_reg;  /* register holding the function of the C call in progress */
  int call_method; /* 1 when that call came from `obj:method()`, -1 unresolved */
  Upval *openup;
} VMFrame;

typedef struct ArenaBlock {
  struct ArenaBlock *next;
  size_t used, cap;
  char data[];
} ArenaBlock;

struct Chunk {
  GCObject gc;
  char *name;
  int is_stdlib;
  Proto *root;
  TString **strs;
  int nstrs, capstrs;
  ArenaBlock *arena;
};

struct Frame {
  GCObject gc;
  Chunk *chunk;
  Closure *cl;
  Cell **slots;
  int nslots;
  TValue *varargs;
  int nvarargs, varargcap;
  TValue *rets;
  int nrets, retcap;
};

/* operation codes for v_arith */
enum {
  AR_ADD, AR_SUB, AR_MUL, AR_DIV, AR_IDIV, AR_MOD, AR_POW,
  AR_UNM, AR_BAND, AR_BOR, AR_BXOR, AR_SHL, AR_SHR, AR_BNOT
};

struct VM {
  GCObject *all;
  size_t bytes;
  size_t threshold;
  /* Stack memory held by coroutine fibers, which lives outside the GC heap
   * but still has to drive when the collector runs. */
  size_t fiber_bytes;
  GCObject **protostack;
  int nprotect, capproprotect;
  int gc_running;

  Table *globals;
  Table *registry;
  Table *stringmeta;
  Table *packagelib;
  TString *mm_index;
  TString *mm_newindex;

  lua_State *mainthread;
  lua_State *current;
  lua_State *threads;

  TString **intern;
  size_t intern_size;
  size_t intern_count;
  /* Direct slots for the interned one-byte strings and the empty string, the
   * two shortest results generated code creates per character. Cleared by
   * intern_remove and marked as roots so they stay alive. */
  TString *char_str[256];
  TString *empty_str;

  void **objset;
  size_t objset_size;
  size_t objset_used;
  size_t objset_dead;

  GCObject **markstack;
  size_t marktop;
  size_t markcap;

  lua_State **scanstates;
  size_t nscan;
  size_t capscan;

  Chunk *compiling;

  int argc;
  char **argv;
  int exitcode;
  int quiet;

  int (*main_entry)(void *);
  void *main_arg;
  int main_result;
  int main_done;

  uint64_t rng[4];
  int rng_seeded;

#ifdef _WIN32
  void *creator_fiber;
  void *os_fiber;
  void *creator_sp;
  void *creator_stack_base;
  void *creator_stack_limit;
#elif !defined(__wasm__)
  ucontext_t creator_ctx;
#endif
  char *exepath;
  char *extra_path;
  void *fiber_pool;
  /* Interned type-name strings, one per TValue tag (plus a "?" fallback), so
   * type() does not hash and intern a literal on every call. */
  TString *type_names[11];
  /* coroutine.status results, in the order used by co_status. */
  TString *status_names[4];

  double work_deadline_ms;
  double warp_deadline_ms;
  int work_ticks;
};

/* ---- inline value constructors ---- */
static inline TValue tv_nil(void) { TValue v; v.tt = TV_NIL; v.u.i = 0; return v; }
static inline TValue tv_bool(int b) { TValue v; v.tt = TV_BOOL; v.u.b = b != 0; return v; }
static inline TValue tv_int(int64_t i) { TValue v; v.tt = TV_INT; v.u.i = i; return v; }
static inline TValue tv_num(double n) { TValue v; v.tt = TV_NUM; v.u.n = n; return v; }
static inline TValue tv_str(TString *s) { TValue v; v.tt = TV_STR; v.u.gc = (GCObject *)s; return v; }
static inline TValue tv_table(Table *t) { TValue v; v.tt = TV_TABLE; v.u.gc = (GCObject *)t; return v; }
static inline TValue tv_lclosure(Closure *f) { TValue v; v.tt = TV_LCLOSURE; v.u.gc = (GCObject *)f; return v; }
static inline TValue tv_cclosure(CClosure *f) { TValue v; v.tt = TV_CCLOSURE; v.u.gc = (GCObject *)f; return v; }
static inline TValue tv_thread(lua_State *t) { TValue v; v.tt = TV_THREAD; v.u.gc = (GCObject *)t; return v; }
static inline TValue tv_userdata(Userdata *u) { TValue v; v.tt = TV_USERDATA; v.u.gc = (GCObject *)u; return v; }

static inline int ttisnil(TValue v) { return v.tt == TV_NIL; }
static inline int ttisbool(TValue v) { return v.tt == TV_BOOL; }
static inline int ttisint(TValue v) { return v.tt == TV_INT; }
static inline int ttisnum(TValue v) { return v.tt == TV_NUM; }
static inline int ttisstring(TValue v) { return v.tt == TV_STR; }
static inline int ttistable(TValue v) { return v.tt == TV_TABLE; }
static inline int ttisfunction(TValue v) { return v.tt == TV_LCLOSURE || v.tt == TV_CCLOSURE; }
static inline int ttisclosure(TValue v) { return v.tt == TV_LCLOSURE; }
static inline int ttisCclosure(TValue v) { return v.tt == TV_CCLOSURE; }
static inline int ttisthread(TValue v) { return v.tt == TV_THREAD; }
static inline int ttisfulluserdata(TValue v) { return v.tt == TV_USERDATA; }
static inline int iscollectable(TValue v) { return v.tt >= TV_STR; }
static inline int truthy(TValue v) { return !(v.tt == TV_NIL || (v.tt == TV_BOOL && !v.u.b)); }

static inline TString *vstr(TValue v) { return (TString *)v.u.gc; }
static inline Table *vtable(TValue v) { return (Table *)v.u.gc; }
static inline Closure *vcl(TValue v) { return (Closure *)v.u.gc; }
static inline CClosure *vccl(TValue v) { return (CClosure *)v.u.gc; }
static inline lua_State *vthread(TValue v) { return (lua_State *)v.u.gc; }
static inline Userdata *vud(Userdata *v) { return v; }

/* Only short strings are interned; long strings compare by content. */
#define SHORT_STRING_MAX 40
#define SLC_INLINE static inline __attribute__((always_inline))

/* ---- string / GC ---- */
TString *ts_new(VM *vm, const char *s, size_t len);
TString *ts_newz(VM *vm, const char *s);
TString *ts_cat(VM *vm, TString *a, TString *b);
void *gc_alloc(VM *vm, size_t sz, int gctype);
void *gc_alloc_raw(VM *vm, size_t sz, int gctype);
void *gc_block_alloc(size_t sz);
void gc_block_free(void *p, size_t sz);
uint32_t ts_hash(TString *s);
SLC_INLINE uint32_t ts_hash_fast(TString *s) {
  uint32_t h = s->hash;
  return h ? h : ts_hash(s);
}

/* Equality of two table keys. Short strings are interned, so two distinct
 * short strings are never equal and pointer equality settles the common case
 * without a call. */
SLC_INLINE int key_equal_fast(TValue a, TValue b) {
  if (a.tt == b.tt) {
    switch (a.tt) {
      case TV_STR: {
        if (a.u.gc == b.u.gc) return 1;
        TString *sa = vstr(a), *sb = vstr(b);
        if (sa->len <= SHORT_STRING_MAX) return 0;
        return sa->len == sb->len && memcmp(sa->data, sb->data, sa->len) == 0;
      }
      case TV_INT: return a.u.i == b.u.i;
      case TV_NUM: return a.u.n == b.u.n;
      case TV_BOOL: return a.u.b == b.u.b;
      case TV_NIL: return 1;
      default: return a.u.gc == b.u.gc;
    }
  }
  if ((a.tt == TV_INT && b.tt == TV_NUM) || (a.tt == TV_NUM && b.tt == TV_INT)) {
    int64_t i;
    double d;
    if (a.tt == TV_INT) { i = a.u.i; d = b.u.n; }
    else { i = b.u.i; d = a.u.n; }
    if (d >= -9223372036854775808.0 && d < 9223372036854775808.0) {
      int64_t di = (int64_t)d;
      return (double)di == d && di == i;
    }
    return 0;
  }
  return 0;
}

/* Find the node holding `key` in a table's hash part. Integer keys use an odd
 * modulus so consecutive ids stay in address order; every other key masks. */
SLC_INLINE TableNode *table_find_node(Table *t, TValue key, uint32_t h) {
  if (!t->nnode) return NULL;
  int32_t i = key.tt == TV_INT
                  ? (int32_t)(h % (uint32_t)((t->nnode - 1) | 1))
                  : (int32_t)(h & (uint32_t)(t->nnode - 1));
  TableNode *n = &t->node[i];
  if (ttisnil(n->key)) return NULL;
  for (;;) {
    if (key_equal_fast(n->key, key)) return n;
    i = n->next;
    if (i < 0) return NULL;
    n = &t->node[i];
  }
}
void gc_mark_obj(VM *vm, GCObject *o);
static inline void gc_mark_value(VM *vm, TValue v) {
  if (v.tt >= TV_STR) {
    GCObject *o = v.u.gc;
    if (o->marked) return;
    if (o->gctype == GC_STRING) {
      o->marked = 1;
      return;
    }
    gc_mark_obj(vm, o);
  }
}
void gc_full(VM *vm);
void gc_maybe(VM *vm);
void gc_protect_push(VM *vm, void *o);
void gc_protect_pop(VM *vm);
void gc_free_obj(VM *vm, GCObject *o);
void gc_init(VM *vm);
void gc_shutdown(VM *vm);
VM *vm_new(int argc, char **argv);
void vm_free(VM *vm);
void vm_collect(VM *vm);

typedef struct Buf {
  char *b;
  size_t len, cap;
  VM *vm;
  char init[64];
} Buf;

void buf_init(Buf *b, VM *vm);
void buf_add(Buf *b, const char *s, size_t len);
void buf_addz(Buf *b, const char *s);
void buf_addc(Buf *b, char c);
void buf_addf(Buf *b, const char *fmt, ...);
TString *buf_str(Buf *b);
char *buf_cstr(Buf *b);
void buf_free(Buf *b);

/* ---- tables / values ---- */
Table *table_new(VM *vm);
Table *table_new_hint(VM *vm, int ahint, int hhint);
TValue table_get(Table *t, TValue key);
TValue table_getstr(VM *vm, Table *t, const char *key);
void table_set(lua_State *L, Table *t, TValue key, TValue val);
int table_set_if_present(Table *t, TValue key, TValue val);
void table_setstr(VM *vm, Table *t, const char *key, TValue val);
int table_next(lua_State *L, Table *t, TValue key, TValue *outkey, TValue *outval);
int table_len(Table *t);
int raw_equal(TValue a, TValue b);
int value_rawequal(TValue a, TValue b);

TValue v_getindex(lua_State *L, TValue t, TValue key, const char *desc);
void v_setindex(lua_State *L, TValue t, TValue key, TValue val, const char *desc);
TValue v_getfield(lua_State *L, TValue t, const char *field, const char *desc);
void v_setfield(lua_State *L, TValue t, const char *field, TValue val);
void v_call(lua_State *L, TValue fn, TValue *args, int nargs, int base, const char *desc);
TValue v_arith(lua_State *L, int op, TValue a, TValue b, const char *da, const char *db);
TValue v_unm(lua_State *L, TValue a, const char *da);
TValue v_bnot(lua_State *L, TValue a, const char *da);
TValue v_concat(lua_State *L, TValue a, TValue b, const char *da, const char *db);
int v_lessthan(lua_State *L, TValue a, TValue b, int eq, const char *da, const char *db);
int v_equal(lua_State *L, TValue a, TValue b);
TValue v_len(lua_State *L, TValue v, const char *desc);
int v_tonumber(TValue v, TValue *out);
int lua_str2num(const char *s, size_t len, TValue *out);
int v_tointeger(TValue v, int64_t *out);
double v_tonum_force(TValue v);
TString *v_tostring(lua_State *L, TValue v);
const char *v_typename(TValue v);
const char *v_typename_full(TValue v);
TValue v_getmetatable(lua_State *L, TValue v);
TValue v_metamethod(lua_State *L, TValue v, const char *name);
Table *v_metatable_table(lua_State *L, TValue v);
TString *v_num2str(VM *vm, TValue v);
TString *v_num2str_raw(VM *vm, TValue v);
void table_ensure_array(Table *t, int n);

/* ---- state / errors ---- */
lua_State *lua_newthread(VM *vm);
int lua_start_thread(lua_State *L);
void lua_free_thread(VM *vm, lua_State *L);
void lua_free_fibers(VM *vm);
void lua_set_main_entry(VM *vm, int (*entry)(void *), void *arg);
int lua_run_main(VM *vm);
void lua_switch(lua_State *L, lua_State *to);
double lua_clock_seconds(void);
l_noret lua_throw(lua_State *L, TValue err);
l_noret lua_runerror(lua_State *L, const char *fmt, ...);
l_noret lua_error_msg(lua_State *L, const char *msg);
l_noret lua_typeerror(lua_State *L, TValue v, const char *op, const char *desc);
void lua_set_global(lua_State *L, const char *name, TValue v);
TValue lua_get_global(lua_State *L, const char *name);
void lua_new_cfunction(lua_State *L, Table *t, const char *name, CFunc fn);
CClosure *lua_new_cclosure(VM *vm, CFunc fn, const char *name, int nup);
void lua_register_global(VM *vm, const char *name, CFunc fn);
void lua_register_field(VM *vm, Table *t, const char *name, CFunc fn);
int lua_protected_call(lua_State *L, TValue fn, TValue *args, int nargs, int base);
void lua_move_results(lua_State *L, int from, int n, int to);
void lua_pop_to(lua_State *L, int top);
void lua_ts_reserve(lua_State *L, int extra);
void lua_ts_push_slow(lua_State *L, TValue v);
static inline void lua_ts_push(lua_State *L, TValue v) {
  if (L->tstop < L->tscap) {
    L->ts[L->tstop++] = v;
    return;
  }
  lua_ts_push_slow(L, v);
}
int lua_ts_top(lua_State *L);

/* arg helpers */
l_noret lua_argerror(lua_State *L, int i, const char *msg);
static inline TValue *lua_checkany(lua_State *L, TValue *args, int nargs, int i) {
  if (i > nargs) lua_argerror(L, i, "value expected");
  return &args[i - 1];
}
const char *lua_checklstring(lua_State *L, TValue *args, int nargs, int i, size_t *len);
int64_t lua_checkinteger(lua_State *L, TValue *args, int nargs, int i);
double lua_checknumber(lua_State *L, TValue *args, int nargs, int i);
Table *lua_checktable(lua_State *L, TValue *args, int nargs, int i);
lua_State *lua_checkthread(lua_State *L, TValue *args, int nargs, int i);
int lua_checktype(lua_State *L, TValue *args, int nargs, int i, int type);
int64_t lua_optinteger(lua_State *L, TValue *args, int nargs, int i, int64_t def);
const char *lua_optlstring(lua_State *L, TValue *args, int nargs, int i, const char *def, size_t *len);
l_noret lua_argerror(lua_State *L, int i, const char *msg);

/* parser */
Chunk *lua_parse(VM *vm, const char *src, size_t len, const char *chunkname, char *err, size_t errlen);
void chunk_free(Chunk *c);
void *chunk_alloc(Chunk *c, size_t sz);

/* eval */
int lua_exec_chunk(lua_State *L, Chunk *c, TValue env, int base);
int lua_exec_closure(lua_State *L, Closure *cl, TValue *args, int nargs, int base);
void lua_call_at(lua_State *L, TValue fn, int base, int nargs);
TValue lua_getvar(lua_State *L, Frame *f, NameRef *ref, const char *what);
void lua_setvar(lua_State *L, Frame *f, NameRef *ref, TValue v);
Cell *cell_new(VM *vm, TValue v);
Frame *frame_new(VM *vm, Chunk *c, Closure *cl);
void frame_gc_mark(VM *vm, Frame *f);
int lua_get_callline(lua_State *L);
const char *lua_current_chunkname(lua_State *L);
VMFrame *lua_frame_at(lua_State *L, int level);
const char *vm_reg_desc(lua_State *L, int reg, char *buf, size_t n);
int vm_call_is_method(VMFrame *f, int reg);
int lua_callline_at(lua_State *L, int level);
const char *lua_chunkname_at(lua_State *L, int level);

/* codegen / bytecode VM */
void codegen_proto(VM *vm, Proto *p);
int vm_run_closure(lua_State *L, Closure *cl, TValue *args, int nargs, int base);
int vm_call_lua(lua_State *L, Closure *cl, TValue *args, int nargs, TValue *out, int want);
void call_cfunction(lua_State *L, CClosure *c, int base, int nargs);
Upval *vm_find_upval(lua_State *L, TValue *slot);
void vm_close_upvals(lua_State *L, TValue *from);
void vm_abandon_frames(lua_State *L, VMFrame *stop);
void vm_frame_gc_mark(VM *vm, lua_State *L, VMFrame *f);

/* libraries */
void lua_open_base(lua_State *L);
void lua_open_fast(lua_State *L);
void lua_open_string(lua_State *L);
void lua_open_table(lua_State *L);
void lua_open_math(lua_State *L);
void lua_open_os(lua_State *L);
void lua_open_io(lua_State *L);
void lua_open_coroutine(lua_State *L);
void lua_open_package(lua_State *L);

int luaL_loadfilex(lua_State *L, const char *filename, TValue *out, char *err, size_t errlen);
int slc_run_script(lua_State *L, const char *path, char **args, int nargs);
int slc_is_sb3(const char *path);
int slc_run_sb3(VM *vm, const char *path, char **args, int nargs, int keep);
int luaL_loadbufferx(lua_State *L, const char *buf, size_t len, const char *name, TValue *out, char *err, size_t errlen);

/* utility */
char *slc_readfile(const char *path, size_t *len);
int slc_writefile(const char *path, const char *data, size_t len);
int slc_setenv(const char *name, const char *value);
char *slc_getenv(const char *name);
void slc_utf8_encode(Buf *b, uint32_t cp);
int slc_utf8_decode(const char *s, size_t len, size_t *pos, uint32_t *cp);
extern const char *const slc_lua_path_default;

#define SLC_MAX_TEMP 1000000

#endif

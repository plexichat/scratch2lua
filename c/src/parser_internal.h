#ifndef SLC_PARSER_INTERNAL_H
#define SLC_PARSER_INTERNAL_H

#include "lua.h"

#include <setjmp.h>

enum {
  TK_EOF = 0,
  TK_NAME = 256,
  TK_NUMBER,
  TK_STRING,
  TK_AND, TK_BREAK, TK_DO, TK_ELSE, TK_ELSEIF, TK_END, TK_FALSE,
  TK_FOR, TK_FUNCTION, TK_GOTO, TK_IF, TK_IN, TK_LOCAL, TK_NIL,
  TK_NOT, TK_OR, TK_REPEAT, TK_RETURN, TK_THEN, TK_TRUE, TK_UNTIL,
  TK_WHILE,
  TK_IDIV, TK_CONCAT, TK_DOTS, TK_EQ, TK_GE, TK_LE, TK_NE,
  TK_SHL, TK_SHR, TK_DBCOLON
};

typedef struct Token {
  int type;
  int line;
  TString *s;
  TValue tv;
} Token;

typedef struct Lexer {
  const char *src;
  size_t len;
  size_t pos;
  int line;
  VM *vm;
  Chunk *chunk;
  struct Parser *P;
} Lexer;

typedef struct Binding {
  TString *name;
  int slot;
} Binding;

typedef struct FuncState {
  struct FuncState *prev;
  Proto *p;
  Binding locals[260];
  int nactive;
  int maxslots;
  int maxslotseen;
  int loopdepth;
} FuncState;

typedef struct Parser {
  VM *vm;
  Chunk *chunk;
  Lexer lx;
  Token cur;
  Token ahead;
  int has_ahead;
  FuncState *fs;
  char *err;
  size_t errlen;
  jmp_buf jmp;
  int func_level;
} Parser;

TString *parser_intern(Parser *P, const char *s, size_t len);
void lex_next(Lexer *lx, Token *t);
const char *tok_name(int t);
void parser_error(Parser *P, const char *fmt, ...);

#endif

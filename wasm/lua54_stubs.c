/* WASI has no tmpfile() or system(); stock Lua's io and os libraries reference
 * both.  The Scratch runtime never calls either, so the wasm build links these
 * stubs for the lua54 backend. */

#include <stdio.h>
#include <stdlib.h>

FILE *tmpfile(void) {
  return NULL;
}

int system(const char *command) {
  (void)command;
  return -1;
}

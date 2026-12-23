/* WASI has no tmpfile() or system(); stock Lua's io and os libraries reference
 * both.  The Scratch runtime never calls either, so the wasm build links these
 * stubs for the lua54 backend. */

#include <stdio.h>
#include <stdlib.h>

#include "host_engine_lua54.h"

FILE *tmpfile(void) {
  return NULL;
}

int system(const char *command) {
  (void)command;
  return -1;
}

/* Render-only snapshot: the browser player draws targets and pen ops and
 * never reads variables, lists, sounds or threads. */
void s2lw_set_lean_snapshot(s2l_engine *engine, int on) {
  s2l_l54_set_lean_snapshot(engine, on);
}

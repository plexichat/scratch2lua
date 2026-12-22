#ifndef HOST_FRAME_TOKENS_H
#define HOST_FRAME_TOKENS_H

#include <stddef.h>

/* jsmn is header-only with external linkage by default; host_json.c already
 * emits it, so each frame-parsing translation unit keeps its own static copy.
 *
 * JSMN_PARENT_LINKS is not optional here. Without it jsmn finds the enclosing
 * container after every close by scanning backwards over the token array, so a
 * frame with 41,732 pen ops costs O(ops^2): 18 s on a live Mast 3D frame
 * against 52 ms for the same line's counting pass. With parent links the close
 * is a walk up the parent chain. */
#define JSMN_STATIC
#define JSMN_PARENT_LINKS
#include "vendor/jsmn.h"

typedef struct trace_tokens {
    const char *text;
    jsmntok_t *toks;
    int count;
    int cap;
    /* ends[i] is one past the last token of the subtree rooted at i. Computed
     * once per line in a backward pass so that skipping a subtree is a lookup
     * rather than a walk: the reader skips the same large arrays from several
     * places (once per target, once per top-level key), and walking them each
     * time was most of the conversion cost. */
    int *ends;
    int ends_cap;
} trace_tokens;

int tokens_build(trace_tokens *tt, const char *text, size_t len, char *err, size_t errlen);
int tok_end(const jsmntok_t *t, int i);
int tok_key_is(const char *text, const jsmntok_t *t, int i, const char *key);
int tok_get(const char *text, const jsmntok_t *t, int i, const char *key);
double tok_num(const char *text, const jsmntok_t *t, int i, double fallback);
int tok_bool(const char *text, const jsmntok_t *t, int i, int fallback);
char *tok_str_dup(const char *text, const jsmntok_t *t, int i);
char *dup_text(const char *text);
char *dup_range(const char *text, int start, int end);

/* Same test with the key length known at compile time. The pen array is the
 * hot loop — a live Mast 3D frame carries 41,732 ops and each one compares
 * thirteen keys — and a runtime strlen per comparison was most of the cost. */
#define TOK_KEY_IS(text, t, i, literal)                                                       \
    ((t)[i].type == JSMN_STRING && (t)[i].end - (t)[i].start == (int)(sizeof(literal) - 1) &&  \
     memcmp((text) + (t)[i].start, (literal), sizeof(literal) - 1) == 0)

#endif

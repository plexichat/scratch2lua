#ifndef HOST_JSON_H
#define HOST_JSON_H

#include <stddef.h>

/* A minimal JSON DOM over vendor/jsmn.h. Objects keep insertion order so the
 * target inspector can list variables in a stable order. */

typedef enum hj_kind {
    HJ_NULL = 0,
    HJ_BOOL,
    HJ_NUM,
    HJ_STR,
    HJ_ARR,
    HJ_OBJ
} hj_kind;

typedef struct hj_value hj_value;

struct hj_value {
    hj_kind kind;
    int boolean;
    double num;
    char *str;          /* owned UTF-8 for HJ_STR */
    char **keys;        /* owned, HJ_OBJ only */
    hj_value **items;   /* owned, HJ_ARR and HJ_OBJ */
    int count;
    int cap;
    struct hj_arena *arena; /* set on the root only; owns every node above */
};

hj_value *hj_parse(const char *text, size_t len, char *err, size_t errlen);
void hj_free(hj_value *value);

/* S2L_PROFILE counters: cumulative milliseconds in the jsmn scan and in the DOM
 * build, and the number of heap allocations the DOM made. */
void hj_profile(double *jsmn_ms, double *dom_ms, long *allocs);

const hj_value *hj_get(const hj_value *object, const char *key);
const hj_value *hj_at(const hj_value *array, int index);
int hj_count(const hj_value *value);

double hj_num(const hj_value *value, double fallback);
const char *hj_str(const hj_value *value, const char *fallback);
int hj_bool(const hj_value *value, int fallback);

/* Convert any scalar to text as Scratch would print it (numbers without a
 * trailing .0, booleans as true/false). Writes into buf and returns it. */
const char *hj_scalar_text(const hj_value *value, char *buf, size_t buflen);

#endif

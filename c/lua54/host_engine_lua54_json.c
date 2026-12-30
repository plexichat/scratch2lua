/* Arena and snapshot JSON rendering for the stock Lua 5.4 engine backend.
 *
 * The payload structs and the JSON shape are the host contract in
 * c/src/host_engine.h; this file renders the same bytes as the custom VM
 * backend's snapshot path. */

#include "host_engine_lua54.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------ */
/* Arena                                                               */
/* ------------------------------------------------------------------ */

void s2l_l54_arena_reset(s2l_engine *e)
{
    for (arena_chunk *c = e->arena; c != NULL; c = c->next) {
        c->used = 0;
    }
    e->arena_cur = e->arena;
}

char *s2l_l54_arena_put(s2l_engine *e, const char *s, size_t n)
{
    size_t need = n + 1;
    arena_chunk *c = e->arena_cur;
    if (c == NULL || c->cap - c->used < need) {
        if (c != NULL && c->next != NULL && c->next->cap - c->next->used >= need) {
            c = c->next;
            e->arena_cur = c;
        } else {
            size_t cap = 65536;
            if (cap < need) {
                cap = need;
            }
            arena_chunk *fresh = (arena_chunk *)malloc(sizeof(arena_chunk) + cap);
            if (fresh == NULL) {
                return NULL;
            }
            fresh->next = c != NULL ? c->next : NULL;
            fresh->used = 0;
            fresh->cap = cap;
            if (c != NULL) {
                c->next = fresh;
            } else {
                e->arena = fresh;
            }
            c = fresh;
            e->arena_cur = c;
        }
    }
    char *p = c->data + c->used;
    if (n > 0) {
        memcpy(p, s, n);
    }
    p[n] = '\0';
    c->used += need;
    return p;
}

char *s2l_l54_arena_str(s2l_engine *e, const char *s)
{
    return s2l_l54_arena_put(e, s, strlen(s));
}

void s2l_l54_arena_free(s2l_engine *e)
{
    arena_chunk *c = e->arena;
    while (c != NULL) {
        arena_chunk *next = c->next;
        free(c);
        c = next;
    }
    e->arena = NULL;
    e->arena_cur = NULL;
}

/* ------------------------------------------------------------------ */
/* JSON writer                                                         */
/* ------------------------------------------------------------------ */

static void jw_reserve(s2l_engine *e, size_t extra)
{
    if (e->json_len + extra + 1 <= e->json_cap) {
        return;
    }
    size_t cap = e->json_cap ? e->json_cap : 8192;
    while (cap < e->json_len + extra + 1) {
        cap *= 2;
    }
    char *grown = (char *)realloc(e->json, cap);
    if (grown == NULL) {
        return;
    }
    e->json = grown;
    e->json_cap = cap;
}

static void jw_put(s2l_engine *e, const char *s, size_t n)
{
    jw_reserve(e, n);
    if (e->json == NULL) {
        return;
    }
    memcpy(e->json + e->json_len, s, n);
    e->json_len += n;
    e->json[e->json_len] = '\0';
}

static void jw_cstr(s2l_engine *e, const char *s)
{
    jw_put(e, s, strlen(s));
}

static void jw_char(s2l_engine *e, char c)
{
    jw_put(e, &c, 1);
}

static void jw_escaped(s2l_engine *e, const char *s)
{
    if (s == NULL) {
        jw_put(e, "null", 4);
        return;
    }
    jw_char(e, '"');
    const unsigned char *run = (const unsigned char *)s;
    for (const unsigned char *p = run; ; p++) {
        unsigned char c = *p;
        if (c == '\0' || c == '"' || c == '\\' || c < 0x20) {
            if (p > run) {
                jw_put(e, (const char *)run, (size_t)(p - run));
            }
            if (c == '\0') {
                break;
            }
            switch (c) {
            case '"':
                jw_put(e, "\\\"", 2);
                break;
            case '\\':
                jw_put(e, "\\\\", 2);
                break;
            case '\b':
                jw_put(e, "\\b", 2);
                break;
            case '\f':
                jw_put(e, "\\f", 2);
                break;
            case '\n':
                jw_put(e, "\\n", 2);
                break;
            case '\r':
                jw_put(e, "\\r", 2);
                break;
            case '\t':
                jw_put(e, "\\t", 2);
                break;
            default: {
                char buf[8];
                snprintf(buf, sizeof(buf), "\\u%04x", (unsigned)c);
                jw_put(e, buf, 6);
                break;
            }
            }
            run = p + 1;
        }
    }
    jw_char(e, '"');
}

/* Decimal digits of a u64, most significant first; returns the digit count. */
static int u64_decimal(uint64_t v, char *out)
{
    char tmp[24];
    int i = 0;
    do {
        tmp[i++] = (char)('0' + (int)(v % 10));
        v /= 10;
    } while (v != 0);
    for (int j = 0; j < i; j++) {
        out[j] = tmp[i - 1 - j];
    }
    return i;
}

/* Copy a completed number into the caller's buffer with an optional sign. */
static void number_emit(char *out, size_t cap, int negative, const char *text)
{
    size_t n = strlen(text);
    size_t at = 0;
    if (cap == 0) {
        return;
    }
    if (negative && at + 1 < cap) {
        out[at++] = '-';
    }
    if (n > cap - 1 - at) {
        n = cap - 1 - at;
    }
    memcpy(out + at, text, n);
    out[at + n] = '\0';
}

/* Bit width of a 128-bit value; 0 for zero. */
static int bits128(unsigned __int128 v)
{
    uint64_t hi = (uint64_t)(v >> 64);
    uint64_t lo = (uint64_t)v;
    if (hi != 0) {
        return 64 + (64 - __builtin_clzll(hi));
    }
    if (lo != 0) {
        return 64 - __builtin_clzll(lo);
    }
    return 0;
}

/* Sign of a*2^shift - b; a product that would overflow 128 bits still has a
 * determined sign, so the comparison stays exact. */
static int cmp_shifted(unsigned __int128 a, int shift, unsigned __int128 b)
{
    if (a == 0) {
        return b == 0 ? 0 : -1;
    }
    if (shift >= 0) {
        if (shift > 127 || bits128(a) + shift > 128) {
            return 1;
        }
        unsigned __int128 lhs = a << shift;
        return lhs < b ? -1 : (lhs > b ? 1 : 0);
    }
    int down = -shift;
    if (b == 0) {
        return 1;
    }
    if (down > 127 || bits128(b) + down > 128) {
        return -1;
    }
    unsigned __int128 rhs = b << down;
    return a < rhs ? -1 : (a > rhs ? 1 : 0);
}

/* Does the decimal string s (as printed by %g) read back as exactly this
 * binary64?  Decided on the rounding interval with integer arithmetic so the
 * shortest round-trip search does not call musl's strtod: on wasm32 its
 * __floatscan runs on long double (f128) software helpers and costs more than
 * formatting the digits.  Returns 1 for yes, 0 for no and -1 when the value
 * is outside the range this integer test covers (the caller then uses
 * strtod). */
static int dec_matches_double(const char *s, double target)
{
    static const unsigned __int128 pow5[28] = {
        1ULL, 5ULL, 25ULL, 125ULL, 625ULL, 3125ULL, 15625ULL, 78125ULL, 390625ULL,
        1953125ULL, 9765625ULL, 48828125ULL, 244140625ULL, 1220703125ULL, 6103515625ULL,
        30517578125ULL, 152587890625ULL, 762939453125ULL, 3814697265625ULL, 19073486328125ULL,
        95367431640625ULL, 476837158203125ULL, 2384185791015625ULL, 11920928955078125ULL,
        59604644775390625ULL, 298023223876953125ULL, 1490116119384765625ULL,
        7450580596923828125ULL
    };
    uint64_t m = 0;
    int after_dot = 0;
    int dropped = 0;
    int exp10 = 0;
    int seen_dot = 0;
    const char *p = s;
    if (target < 0) {
        target = -target;
    }
    for (; *p != '\0'; p++) {
        if (*p >= '0' && *p <= '9') {
            if (seen_dot) {
                after_dot++;
            }
            if (m == 0 && *p == '0') {
                continue;
            }
            if (dropped == 0 && m < 100000000000000000ULL) {
                m = m * 10 + (uint64_t)(*p - '0');
            } else {
                dropped++;
                if (seen_dot) {
                    after_dot--;
                }
            }
        } else if (*p == '.') {
            seen_dot = 1;
        } else if (*p == 'e' || *p == 'E') {
            p++;
            int eneg = 0;
            if (*p == '+') {
                p++;
            } else if (*p == '-') {
                eneg = 1;
                p++;
            }
            int value = 0;
            for (; *p >= '0' && *p <= '9'; p++) {
                if (value < 100000) {
                    value = value * 10 + (*p - '0');
                }
            }
            exp10 += eneg ? -value : value;
            break;
        } else {
            return -1;
        }
    }
    exp10 += dropped - after_dot;
    if (m == 0) {
        return 0;
    }
    int ex = 0;
    double mant = frexp(target, &ex);
    if (mant == 0.0 || ex <= -1021 || ex > 1024) {
        return -1;
    }
    uint64_t M = (uint64_t)(mant * 9007199254740992.0);
    int E = ex - 53;
    /* target's neighbours are (M-1) and (M+1) scaled by 2^E, so the midpoints
     * of its rounding interval are (2M-1) and (2M+1) scaled by 2^(E-1).
     * The decimal reads back as target when it lies inside, with a midpoint
     * itself rounding in only if target's mantissa is even. */
    unsigned __int128 mid_lo = (unsigned __int128)M * 2 - 1;
    unsigned __int128 mid_hi = (unsigned __int128)M * 2 + 1;
    int even = (M & 1ULL) == 0;
    int c_lo, c_hi;
    if (exp10 >= 0) {
        if (exp10 > 27) {
            return -1;
        }
        /* d = m*10^e = (m*5^e)*2^e, midpoints are scaled by 2^(E-1) */
        unsigned __int128 m5 = (unsigned __int128)m * pow5[exp10];
        int shift = exp10 - E + 1;
        c_lo = cmp_shifted(m5, shift, mid_lo);
        c_hi = cmp_shifted(m5, shift, mid_hi);
    } else {
        int k = -exp10;
        if (k > 27) {
            return -1;
        }
        /* m vs (2M±1)*2^(E-1+k)*5^k */
        int shift = E - 1 + k;
        c_lo = -cmp_shifted(mid_lo * pow5[k], shift, m);
        c_hi = -cmp_shifted(mid_hi * pow5[k], shift, m);
    }
    if (c_lo < 0 || (c_lo == 0 && !even)) {
        return 0;
    }
    if (c_hi > 0 || (c_hi == 0 && !even)) {
        return 0;
    }
    return 1;
}

/* Does printing this candidate back to a binary64 give the same value? */
static int round_trips(const char *candidate, double magnitude)
{
    int verdict = dec_matches_double(candidate, magnitude);
    if (verdict >= 0) {
        return verdict;
    }
    return strtod(candidate, NULL) == magnitude;
}

/* JavaScript's Number#toString, which is what the runtime's trace encoder
 * uses.  Matching it keeps live snapshots byte-comparable with recorded
 * traces. */
static void number_format(char *out, size_t cap, double value)
{
    if (isnan(value) || isinf(value)) {
        number_emit(out, cap, 0, "null");
        return;
    }
    if (value == 0) {
        number_emit(out, cap, 0, "0");
        return;
    }
    int negative = value < 0;
    double magnitude = fabs(value);
    char text[128];

    if (magnitude < 1e21 && magnitude == floor(magnitude)) {
        if (magnitude < 18446744073709551616.0) {
            int ndigits = u64_decimal((uint64_t)magnitude, text);
            text[ndigits] = '\0';
            number_emit(out, cap, negative, text);
            return;
        }
        snprintf(text, sizeof(text), "%.0f", magnitude);
    } else {
        /* Shortest round-trip precision.  Round-trip holds monotonically in
         * the digit count and 17 digits always suffice for a binary64, so
         * check 16 first: computed coordinates usually need 17 and skip the
         * search, while shorter values binary-search the smallest precision. */
        char candidate[64];
        int precision = 17;
        snprintf(candidate, sizeof(candidate), "%.16g", magnitude);
        if (round_trips(candidate, magnitude)) {
            int lo = 1;
            int hi = 16;
            while (lo < hi) {
                int p = (lo + hi) / 2;
                snprintf(candidate, sizeof(candidate), "%.*g", p, magnitude);
                if (round_trips(candidate, magnitude)) {
                    hi = p;
                } else {
                    lo = p + 1;
                }
            }
            precision = lo;
        }
        snprintf(text, sizeof(text), "%.*g", precision, magnitude);
        char *ep = strchr(text, 'e');
        if (ep == NULL) {
            ep = strchr(text, 'E');
        }
        if (ep != NULL) {
            char mantissa[64];
            size_t mlen = (size_t)(ep - text);
            if (mlen >= sizeof(mantissa)) {
                mlen = sizeof(mantissa) - 1;
            }
            memcpy(mantissa, text, mlen);
            mantissa[mlen] = '\0';
            int exponent = atoi(ep + 1);
            if (exponent >= -6 && exponent <= 20) {
                char digits[64];
                int di = 0;
                int intlen = 0;
                int seen_dot = 0;
                for (const char *p = mantissa; *p != '\0' && di < (int)sizeof(digits) - 1; p++) {
                    if (*p == '.') {
                        seen_dot = 1;
                        continue;
                    }
                    if (!seen_dot) {
                        intlen++;
                    }
                    digits[di++] = *p;
                }
                digits[di] = '\0';
                int point = intlen + exponent;
                char expanded[160];
                if (point <= 0) {
                    int zeros = -point;
                    if (zeros > 40) {
                        zeros = 40;
                    }
                    snprintf(expanded, sizeof(expanded), "0.%0*d%s", zeros, 0, digits);
                } else if (point >= di) {
                    int zeros = point - di;
                    if (zeros > 40) {
                        zeros = 40;
                    }
                    snprintf(expanded, sizeof(expanded), "%s%0*d", digits, zeros, 0);
                } else {
                    snprintf(expanded, sizeof(expanded), "%.*s.%s", point, digits, digits + point);
                }
                char *dot = strchr(expanded, '.');
                if (dot != NULL) {
                    char *end = expanded + strlen(expanded);
                    while (end > dot + 1 && end[-1] == '0') {
                        end--;
                    }
                    if (end == dot + 1) {
                        end = dot;
                    }
                    *end = '\0';
                }
                snprintf(text, sizeof(text), "%s", expanded);
            } else {
                char suffix[32];
                snprintf(suffix, sizeof(suffix), "e%c%d", exponent >= 0 ? '+' : '-',
                         abs(exponent));
                snprintf(text, sizeof(text), "%s%s", mantissa, suffix);
            }
        }
    }
    number_emit(out, cap, negative, text);
}

/* Snapshot numbers repeat heavily frame to frame (the same sprite positions
 * and pen coordinates), and formatting one costs a printf and a round-trip
 * search, so remember the last formatted text for a value. */
#define NUMBER_CACHE_SIZE 4096
typedef struct {
    uint64_t bits;
    char text[32];
} number_cache_entry;
static number_cache_entry number_cache[NUMBER_CACHE_SIZE];
static unsigned char number_cache_len[NUMBER_CACHE_SIZE];

static const char *number_text(double value, uint64_t bits, size_t *out_len)
{
    uint32_t slot = (uint32_t)(((bits ^ (bits >> 32)) * 2654435761ULL) >> 20) & (NUMBER_CACHE_SIZE - 1);
    number_cache_entry *entry = &number_cache[slot];
    if (entry->bits != bits) {
        number_format(entry->text, sizeof(entry->text), value);
        entry->bits = bits;
        number_cache_len[slot] = (unsigned char)strlen(entry->text);
    }
    *out_len = number_cache_len[slot];
    return entry->text;
}

void s2l_l54_js_number(char *out, size_t cap, double value)
{
    uint64_t bits;
    memcpy(&bits, &value, sizeof bits);
    if ((bits & 0x7fffffffffffffffULL) == 0) {
        number_emit(out, cap, 0, "0");
        return;
    }
    if (((bits >> 52) & 0x7ff) == 0x7ff) {
        number_emit(out, cap, 0, "null");
        return;
    }
    size_t n = 0;
    const char *text = number_text(value, bits, &n);
    if (cap == 0) {
        return;
    }
    if (n > cap - 1) {
        n = cap - 1;
    }
    memcpy(out, text, n);
    out[n] = '\0';
}

static void jw_number(s2l_engine *e, double value)
{
    uint64_t bits;
    memcpy(&bits, &value, sizeof bits);
    if ((bits & 0x7fffffffffffffffULL) == 0) {
        jw_put(e, "0", 1);
        return;
    }
    if (((bits >> 52) & 0x7ff) == 0x7ff) {
        jw_put(e, "null", 4);
        return;
    }
    size_t n = 0;
    const char *text = number_text(value, bits, &n);
    jw_reserve(e, n);
    if (e->json == NULL) {
        return;
    }
    memcpy(e->json + e->json_len, text, n);
    e->json_len += n;
    e->json[e->json_len] = '\0';
}

static void jw_bool(s2l_engine *e, int value)
{
    if (value) {
        jw_put(e, "true", 4);
    } else {
        jw_put(e, "false", 5);
    }
}

void s2l_l54_build_json(s2l_engine *e)
{
    e->json_len = 0;
    jw_reserve(e, 256);
    if (e->json == NULL) {
        return;
    }
    e->json[0] = '\0';

    jw_cstr(e, "{\"frame\":");
    jw_number(e, (double)e->frame.frame);
    jw_cstr(e, ",\"targets\":[");
    for (int i = 0; i < e->frame.target_count; i++) {
        s2l_target *t = &e->targets[i];
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"name\":");
        jw_escaped(e, t->name);
        jw_cstr(e, ",\"clone\":");
        jw_bool(e, t->is_clone);
        jw_cstr(e, ",\"x\":");
        jw_number(e, t->x);
        jw_cstr(e, ",\"y\":");
        jw_number(e, t->y);
        jw_cstr(e, ",\"direction\":");
        jw_number(e, t->direction);
        jw_cstr(e, ",\"size\":");
        jw_number(e, t->size);
        jw_cstr(e, ",\"visible\":");
        jw_bool(e, t->visible);
        jw_cstr(e, ",\"costume\":");
        jw_number(e, (double)t->costume);
        jw_cstr(e, ",\"volume\":");
        jw_number(e, (double)t->volume);
        jw_cstr(e, ",\"effects\":{");
        int first = 1;
        if (t->ghost != 0) {
            jw_cstr(e, "\"ghost\":");
            jw_number(e, t->ghost);
            first = 0;
        }
        if (t->brightness != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"brightness\":");
            jw_number(e, t->brightness);
            first = 0;
        }
        if (t->hue != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"color\":");
            jw_number(e, t->hue);
            first = 0;
        }
        if (t->fisheye != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"fisheye\":");
            jw_number(e, t->fisheye);
            first = 0;
        }
        if (t->whirl != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"whirl\":");
            jw_number(e, t->whirl);
            first = 0;
        }
        if (t->mosaic != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"mosaic\":");
            jw_number(e, t->mosaic);
            first = 0;
        }
        if (t->pixelate != 0) {
            if (!first) jw_char(e, ',');
            jw_cstr(e, "\"pixelate\":");
            jw_number(e, t->pixelate);
        }
        if (e->snapshot_lean) {
            jw_char(e, '}');
        } else {
            jw_cstr(e, "},\"variables\":{");
            for (int v = 0; v < t->var_count; v++) {
                if (v > 0) {
                    jw_char(e, ',');
                }
                jw_escaped(e, t->vars[v].name);
                jw_char(e, ':');
                if (t->vars[v].is_number) {
                    jw_number(e, t->vars[v].number);
                } else {
                    jw_escaped(e, t->vars[v].string);
                }
            }
            jw_cstr(e, "}");
        }
        if (e->trace_lists) {
            jw_cstr(e, ",\"lists\":{");
            for (int l = 0; l < t->list_count; l++) {
                if (l > 0) {
                    jw_char(e, ',');
                }
                jw_escaped(e, t->lists[l].name);
                jw_char(e, ':');
                jw_escaped(e, t->lists[l].string);
            }
            jw_cstr(e, "}");
        }
        jw_cstr(e, ",\"say\":");
        jw_escaped(e, t->say);
        jw_cstr(e, ",\"say_kind\":");
        jw_escaped(e, t->say_kind == S2L_SAY_THINK ? "think"
                      : (t->say_kind == S2L_SAY_SAY ? "say" : "none"));
        jw_cstr(e, ",\"pen_down\":");
        jw_bool(e, t->pen_down);
        jw_char(e, '}');
    }
    jw_cstr(e, "],\"timer\":");
    jw_number(e, e->frame.timer);
    jw_cstr(e, ",\"answer\":");
    jw_escaped(e, e->frame.answer);
    jw_cstr(e, ",\"mouse\":{\"x\":");
    jw_number(e, e->frame.mouse_x);
    jw_cstr(e, ",\"y\":");
    jw_number(e, e->frame.mouse_y);
    jw_cstr(e, ",\"down\":");
    jw_bool(e, e->frame.mouse_down);
    jw_cstr(e, "},\"clones\":");
    jw_number(e, (double)e->frame.clone_count);
    jw_cstr(e, ",\"pen_count\":");
    jw_number(e, (double)e->frame.pen_count);
    jw_cstr(e, ",\"pen_hash\":");
    jw_number(e, e->frame.pen_hash);
    if (e->trace_pen) {
        jw_cstr(e, ",\"pen\":[");
        for (int i = 0; i < e->frame.pen_op_count; i++) {
            s2l_pen_op *op = &e->pen_ops[i];
            if (i > 0) {
                jw_char(e, ',');
            }
            switch (op->op) {
            case S2L_PEN_LINE:
                jw_cstr(e, "{\"op\":\"line\",\"x1\":");
                jw_number(e, op->x1);
                jw_cstr(e, ",\"y1\":");
                jw_number(e, op->y1);
                jw_cstr(e, ",\"x2\":");
                jw_number(e, op->x2);
                jw_cstr(e, ",\"y2\":");
                jw_number(e, op->y2);
                jw_cstr(e, ",\"color\":");
                jw_number(e, (double)op->color);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_DOT:
                jw_cstr(e, "{\"op\":\"dot\",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"color\":");
                jw_number(e, (double)op->color);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_STAMP:
                jw_cstr(e, "{\"op\":\"stamp\",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"direction\":");
                jw_number(e, op->direction);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"costume\":");
                jw_number(e, (double)op->costume);
                jw_cstr(e, ",\"target\":");
                jw_number(e, (double)op->target);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_TEXT:
                jw_cstr(e, "{\"op\":\"text\",\"text\":");
                jw_escaped(e, op->text);
                jw_cstr(e, ",\"x\":");
                jw_number(e, op->x);
                jw_cstr(e, ",\"y\":");
                jw_number(e, op->y);
                jw_cstr(e, ",\"size\":");
                jw_number(e, op->size);
                jw_cstr(e, ",\"a\":");
                jw_number(e, op->a);
                jw_char(e, '}');
                break;
            case S2L_PEN_CLEAR:
            default:
                jw_cstr(e, "{\"op\":\"clear\"}");
                break;
            }
        }
        jw_char(e, ']');
    }
    if (e->snapshot_lean) {
        jw_cstr(e, "}");
        return;
    }
    jw_cstr(e, ",\"sounds\":[");
    for (int i = 0; i < e->frame.sound_count; i++) {
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"asset\":");
        jw_escaped(e, e->sounds[i].asset);
        jw_cstr(e, ",\"volume\":");
        jw_number(e, e->sounds[i].volume);
        jw_cstr(e, ",\"loops\":");
        jw_number(e, (double)e->sounds[i].loops);
        jw_cstr(e, ",\"target\":");
        jw_number(e, (double)e->sounds[i].target);
        jw_char(e, '}');
    }
    jw_cstr(e, "],\"threads\":[");
    for (int i = 0; i < e->frame.thread_count; i++) {
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"target\":");
        if (e->threads[i].target >= 0 && e->threads[i].target < e->frame.target_count) {
            jw_escaped(e, e->targets[e->threads[i].target].name);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"script\":");
        jw_escaped(e, e->threads[i].script);
        jw_cstr(e, ",\"state\":");
        jw_escaped(e, e->threads[i].state == S2L_THREAD_WAITING ? "waiting"
                      : (e->threads[i].state == S2L_THREAD_DONE ? "done" : "running"));
        jw_cstr(e, ",\"line\":");
        jw_number(e, (double)e->threads[i].line);
        jw_char(e, '}');
    }
    jw_cstr(e, "],\"monitors\":[");
    for (int i = 0; i < e->frame.monitor_count; i++) {
        s2l_monitor *m = &e->monitors[i];
        if (i > 0) {
            jw_char(e, ',');
        }
        jw_cstr(e, "{\"id\":");
        jw_escaped(e, m->id);
        jw_cstr(e, ",\"opcode\":");
        jw_escaped(e, m->opcode);
        jw_cstr(e, ",\"label\":");
        jw_escaped(e, m->label);
        jw_cstr(e, ",\"sprite_name\":");
        jw_escaped(e, m->sprite_name);
        jw_cstr(e, ",\"mode\":");
        jw_escaped(e, m->mode);
        jw_cstr(e, ",\"category\":");
        jw_number(e, (double)m->category);
        jw_cstr(e, ",\"x\":");
        if (m->has_position) {
            jw_number(e, m->x);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"y\":");
        if (m->has_position) {
            jw_number(e, m->y);
        } else {
            jw_cstr(e, "null");
        }
        jw_cstr(e, ",\"has_position\":");
        jw_bool(e, m->has_position);
        jw_cstr(e, ",\"visible\":");
        jw_bool(e, m->visible);
        jw_cstr(e, ",\"width\":");
        jw_number(e, m->width);
        jw_cstr(e, ",\"height\":");
        jw_number(e, m->height);
        jw_cstr(e, ",\"slider_min\":");
        jw_number(e, m->slider_min);
        jw_cstr(e, ",\"slider_max\":");
        jw_number(e, m->slider_max);
        jw_cstr(e, ",\"is_discrete\":");
        jw_bool(e, m->is_discrete);
        jw_cstr(e, ",\"value\":");
        jw_escaped(e, m->value);
        jw_cstr(e, ",\"items\":[");
        for (int k = 0; k < m->item_count; k++) {
            if (k > 0) {
                jw_char(e, ',');
            }
            jw_escaped(e, m->items[k]);
        }
        jw_cstr(e, "]}");
    }
    jw_cstr(e, "],\"question\":");
    jw_escaped(e, e->frame.question);
    jw_cstr(e, ",\"question_in_bubble\":");
    jw_bool(e, e->frame.question_in_bubble);
    jw_cstr(e, "}");
}

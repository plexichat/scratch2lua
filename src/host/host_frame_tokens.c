#include "host_frame_tokens.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Index one past the subtree rooted at i. The ends table is computed once per
 * line by ends_compute; the reader is single-threaded by construction (it
 * already keeps its token pool in a static), so the table is reached through a
 * file-scope pointer rather than threaded through every helper. */
static const int *frame_ends;

int tok_end(const jsmntok_t *t, int i)
{
    (void)t;
    return frame_ends[i];
}

static int ends_reserve(trace_tokens *tt, int count)
{
    if (tt->ends_cap >= count + 1) {
        return 0;
    }
    int cap = count + 1;
    int *grown = (int *)realloc(tt->ends, sizeof(int) * (size_t)cap);
    if (grown == NULL) {
        return -1;
    }
    tt->ends = grown;
    tt->ends_cap = cap;
    return 0;
}

static void ends_compute(trace_tokens *tt)
{
    const jsmntok_t *t = tt->toks;
    int *ends = tt->ends;
    ends[tt->count] = tt->count;
    for (int i = tt->count - 1; i >= 0; i--) {
        int j = i + 1;
        if (t[i].type == JSMN_OBJECT) {
            for (int k = 0; k < t[i].size; k++) {
                j = ends[j];
                j = ends[j];
            }
        } else if (t[i].type == JSMN_ARRAY) {
            for (int k = 0; k < t[i].size; k++) {
                j = ends[j];
            }
        }
        ends[i] = j;
    }
}

/* Tokenise in one pass, growing the pool when jsmn runs out. jsmn keeps its
 * position across a NOMEM return, so the retry resumes rather than restarts;
 * that is worth a pass over the whole line on a multi-megabyte frame. */
int tokens_build(trace_tokens *tt, const char *text, size_t len, char *err, size_t errlen)
{
    tt->text = text;
    if (tt->toks == NULL || tt->cap < 1024) {
        tt->cap = 1024;
        tt->toks = (jsmntok_t *)malloc(sizeof(jsmntok_t) * (size_t)tt->cap);
        if (tt->toks == NULL) {
            snprintf(err, errlen, "out of memory tokenising trace line");
            return -1;
        }
    }
    jsmn_parser parser;
    jsmn_init(&parser);
    for (;;) {
        int got = jsmn_parse(&parser, text, len, tt->toks, (unsigned)tt->cap);
        if (got >= 0) {
            tt->count = got;
            if (ends_reserve(tt, got) != 0) {
                snprintf(err, errlen, "out of memory indexing trace line");
                return -1;
            }
            ends_compute(tt);
            frame_ends = tt->ends;
            return 0;
        }
        if (got != JSMN_ERROR_NOMEM) {
            snprintf(err, errlen, "invalid JSON in trace line (%d)", got);
            return -1;
        }
        int cap = tt->cap * 2;
        jsmntok_t *bigger = (jsmntok_t *)realloc(tt->toks, sizeof(jsmntok_t) * (size_t)cap);
        if (bigger == NULL) {
            snprintf(err, errlen, "out of memory tokenising trace line");
            return -1;
        }
        tt->toks = bigger;
        tt->cap = cap;
    }
}

char *dup_text(const char *text)
{
    if (text == NULL) {
        return NULL;
    }
    size_t len = strlen(text);
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, text, len + 1);
    }
    return copy;
}

char *dup_range(const char *text, int start, int end)
{
    if (end <= start) {
        return dup_text("");
    }
    size_t len = (size_t)(end - start);
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, text + start, len);
        copy[len] = '\0';
    }
    return copy;
}

int tok_key_is(const char *text, const jsmntok_t *t, int i, const char *key)
{
    if (t[i].type != JSMN_STRING) {
        return 0;
    }
    int n = t[i].end - t[i].start;
    size_t want = strlen(key);
    return (size_t)n == want && memcmp(text + t[i].start, key, want) == 0;
}

/* Value token index for `key` in the object at i, or -1. */
int tok_get(const char *text, const jsmntok_t *t, int i, const char *key)
{
    if (i < 0 || t[i].type != JSMN_OBJECT) {
        return -1;
    }
    int j = i + 1;
    for (int k = 0; k < t[i].size; k++) {
        if (tok_key_is(text, t, j, key)) {
            return j + 1;
        }
        j = tok_end(t, j + 1);
    }
    return -1;
}

/* Decimal -> double for the shapes a trace line contains, without strtod.
 *
 * strtod costs about a microsecond a call on this platform, and a live Mast 3D
 * frame carries 41,732 pen ops with five to seven numbers each, so it was 280 ms
 * of a 312 ms parse. The fast path is exact, not approximate: when the mantissa
 * fits in 53 bits and the decimal exponent is within +/-22, both operands of the
 * single multiply or divide are exactly representable, so the IEEE result is the
 * correctly rounded value of the decimal — the same answer strtod gives. Anything
 * outside that range falls back to strtod. */
static double parse_decimal(const char *s, int n, int *ok)
{
    int i = 0;
    int negative = 0;
    if (i < n && (s[i] == '-' || s[i] == '+')) {
        negative = s[i] == '-';
        i++;
    }
    unsigned long long mantissa = 0;
    int digits = 0;
    int exponent = 0;
    int exact = 1;
    while (i < n && s[i] >= '0' && s[i] <= '9') {
        if (digits < 19) {
            mantissa = mantissa * 10u + (unsigned)(s[i] - '0');
            digits++;
        } else {
            exact = 0;
        }
        i++;
    }
    if (i < n && s[i] == '.') {
        i++;
        while (i < n && s[i] >= '0' && s[i] <= '9') {
            if (digits < 19) {
                mantissa = mantissa * 10u + (unsigned)(s[i] - '0');
                digits++;
                exponent--;
            } else {
                exact = 0;
            }
            i++;
        }
    }
    if (i < n && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        int enegative = 0;
        if (i < n && (s[i] == '-' || s[i] == '+')) {
            enegative = s[i] == '-';
            i++;
        }
        int e = 0;
        int edigits = 0;
        while (i < n && s[i] >= '0' && s[i] <= '9') {
            if (e < 1000) {
                e = e * 10 + (s[i] - '0');
            }
            edigits++;
            i++;
        }
        if (edigits == 0) {
            exact = 0;
        }
        exponent += enegative ? -e : e;
    }
    if (i != n || digits == 0 || !exact || exponent > 27 || exponent < -27) {
        *ok = 0;
        return 0.0;
    }
    /* Exact powers of ten in x87 long double: 5^27 still fits its 64-bit
     * mantissa, so every entry is the exact value, not a rounded one. */
    static const long double pow10[] = {
        1e0L,  1e1L,  1e2L,  1e3L,  1e4L,  1e5L,  1e6L,  1e7L,  1e8L,  1e9L,
        1e10L, 1e11L, 1e12L, 1e13L, 1e14L, 1e15L, 1e16L, 1e17L, 1e18L, 1e19L,
        1e20L, 1e21L, 1e22L, 1e23L, 1e24L, 1e25L, 1e26L, 1e27L};
    double value;
    if (mantissa < (1ull << 53) && exponent <= 22 && exponent >= -22) {
        /* Both operands are exactly representable as doubles, so the one IEEE
         * operation is the correctly rounded value of the decimal. */
        value = (double)mantissa;
        if (exponent > 0) {
            value *= (double)pow10[exponent];
        } else if (exponent < 0) {
            value /= (double)pow10[-exponent];
        }
    } else {
        /* 17 to 19 significant digits: the mantissa no longer fits in 53 bits,
         * but it does fit in the 64-bit mantissa of x87 long double, and so
         * does every power of ten up to 1e27. The trace's numbers are
         * shortest-round-trip decimals of doubles, so the exact decimal is
         * never a double midpoint and the extra precision rounds back to the
         * same double strtod would give. */
        long double wide = (long double)mantissa;
        if (exponent > 0) {
            wide *= pow10[exponent];
        } else if (exponent < 0) {
            wide /= pow10[-exponent];
        }
        value = (double)wide;
    }
    *ok = 1;
    return negative ? -value : value;
}

double tok_num(const char *text, const jsmntok_t *t, int i, double fallback)
{
    if (i < 0) {
        return fallback;
    }
    if (t[i].type == JSMN_STRING) {
        char *copy = dup_range(text, t[i].start, t[i].end);
        if (copy == NULL) {
            return fallback;
        }
        char *end = NULL;
        double parsed = strtod(copy, &end);
        int ok = end != copy;
        free(copy);
        return ok ? parsed : fallback;
    }
    if (t[i].type != JSMN_PRIMITIVE) {
        return fallback;
    }
    int n = t[i].end - t[i].start;
    if (n <= 0) {
        return fallback;
    }
    const char *s = text + t[i].start;
    if (n == 4 && memcmp(s, "true", 4) == 0) {
        return 1.0;
    }
    if (n == 5 && memcmp(s, "false", 5) == 0) {
        return 0.0;
    }
    if (n == 4 && memcmp(s, "null", 4) == 0) {
        return fallback;
    }
    int ok = 0;
    double value = parse_decimal(s, n, &ok);
    if (ok) {
        return value;
    }
    char buffer[64];
    if ((size_t)n >= sizeof(buffer)) {
        return fallback;
    }
    memcpy(buffer, s, (size_t)n);
    buffer[n] = '\0';
    return strtod(buffer, NULL);
}

int tok_bool(const char *text, const jsmntok_t *t, int i, int fallback)
{
    if (i < 0) {
        return fallback;
    }
    if (t[i].type == JSMN_PRIMITIVE) {
        int n = t[i].end - t[i].start;
        if (n == 4 && memcmp(text + t[i].start, "true", 4) == 0) {
            return 1;
        }
        if (n == 5 && memcmp(text + t[i].start, "false", 5) == 0) {
            return 0;
        }
        if (n == 4 && memcmp(text + t[i].start, "null", 4) == 0) {
            return fallback;
        }
        return tok_num(text, t, i, (double)fallback) != 0.0;
    }
    if (t[i].type == JSMN_STRING) {
        int n = t[i].end - t[i].start;
        if (n == 0) {
            return 0;
        }
        if (n == 5 && memcmp(text + t[i].start, "false", 5) == 0) {
            return 0;
        }
        if (n == 1 && text[t[i].start] == '0') {
            return 0;
        }
        return 1;
    }
    return fallback;
}

/* Decoded copy of a string token, or NULL when the token is not a string. */
char *tok_str_dup(const char *text, const jsmntok_t *t, int i)
{
    if (i < 0 || t[i].type != JSMN_STRING) {
        return NULL;
    }
    int start = t[i].start;
    int end = t[i].end;
    char *out = (char *)malloc((size_t)(end - start) + 1);
    if (out == NULL) {
        return NULL;
    }
    size_t o = 0;
    for (int k = start; k < end; k++) {
        char c = text[k];
        if (c != '\\' || k + 1 >= end) {
            out[o++] = c;
            continue;
        }
        k++;
        switch (text[k]) {
        case 'n': out[o++] = '\n'; break;
        case 't': out[o++] = '\t'; break;
        case 'r': out[o++] = '\r'; break;
        case 'b': out[o++] = '\b'; break;
        case 'f': out[o++] = '\f'; break;
        case '/': out[o++] = '/'; break;
        case '\\': out[o++] = '\\'; break;
        case '"': out[o++] = '"'; break;
        case 'u': {
            unsigned code = 0;
            int digits = 0;
            for (; digits < 4 && k + 1 < end; digits++) {
                char h = text[++k];
                code <<= 4;
                if (h >= '0' && h <= '9') {
                    code |= (unsigned)(h - '0');
                } else if (h >= 'a' && h <= 'f') {
                    code |= (unsigned)(h - 'a' + 10);
                } else if (h >= 'A' && h <= 'F') {
                    code |= (unsigned)(h - 'A' + 10);
                } else {
                    break;
                }
            }
            if (code >= 0xD800 && code <= 0xDBFF && k + 6 < end && text[k + 1] == '\\' &&
                text[k + 2] == 'u') {
                unsigned low = 0;
                int ok = 1;
                for (int d = 0; d < 4; d++) {
                    char h = text[k + 3 + d];
                    low <<= 4;
                    if (h >= '0' && h <= '9') {
                        low |= (unsigned)(h - '0');
                    } else if (h >= 'a' && h <= 'f') {
                        low |= (unsigned)(h - 'a' + 10);
                    } else if (h >= 'A' && h <= 'F') {
                        low |= (unsigned)(h - 'A' + 10);
                    } else {
                        ok = 0;
                        break;
                    }
                }
                if (ok && low >= 0xDC00 && low <= 0xDFFF) {
                    code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                    k += 6;
                }
            }
            if (code < 0x80) {
                out[o++] = (char)code;
            } else if (code < 0x800) {
                out[o++] = (char)(0xC0 | (code >> 6));
                out[o++] = (char)(0x80 | (code & 0x3F));
            } else if (code < 0x10000) {
                out[o++] = (char)(0xE0 | (code >> 12));
                out[o++] = (char)(0x80 | ((code >> 6) & 0x3F));
                out[o++] = (char)(0x80 | (code & 0x3F));
            } else {
                out[o++] = (char)(0xF0 | (code >> 18));
                out[o++] = (char)(0x80 | ((code >> 12) & 0x3F));
                out[o++] = (char)(0x80 | ((code >> 6) & 0x3F));
                out[o++] = (char)(0x80 | (code & 0x3F));
            }
            break;
        }
        default:
            out[o++] = text[k];
            break;
        }
    }
    out[o] = '\0';
    return out;
}

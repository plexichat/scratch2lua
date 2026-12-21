#include "host_json.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_win32.h"
#include "vendor/jsmn.h"

/* S2L_PROFILE splits hj_parse into the jsmn scan and the DOM build, and counts
 * the heap traffic the DOM costs. Read by host_trace_parse's profile line. */
static double hj_prof_jsmn_ms;
static double hj_prof_dom_ms;
static long hj_prof_allocs;

void hj_profile(double *jsmn_ms, double *dom_ms, long *allocs)
{
    if (jsmn_ms != NULL) {
        *jsmn_ms = hj_prof_jsmn_ms;
    }
    if (dom_ms != NULL) {
        *dom_ms = hj_prof_dom_ms;
    }
    if (allocs != NULL) {
        *allocs = hj_prof_allocs;
    }
}

typedef struct build_ctx {
    const char *text;
    const jsmntok_t *tokens;
    int token_count;
    int next;
    char *err;
    size_t errlen;
    int failed;
    struct hj_arena *arena;
} build_ctx;

/* The DOM is built, converted into host_frame and thrown away once per trace
 * line. Allocating every node and string separately made that ~106k malloc and
 * free pairs per Mast 3D frame, which cost more than scanning the JSON. The
 * arena hands out the whole DOM from a few blocks and frees them in one go. */
typedef struct hj_block {
    struct hj_block *next;
    size_t used;
    size_t cap;
    /* payload follows, aligned to 16 */
} hj_block;

typedef struct hj_arena {
    hj_block *head;
    size_t next_cap;
} hj_arena;

#define HJ_ARENA_ALIGN 16u

static void *arena_alloc(hj_arena *arena, size_t size)
{
    size = (size + (HJ_ARENA_ALIGN - 1)) & ~(size_t)(HJ_ARENA_ALIGN - 1);
    hj_block *block = arena->head;
    if (block == NULL || block->cap - block->used < size) {
        size_t cap = arena->next_cap;
        if (cap < size) {
            cap = size;
        }
        hj_block *fresh = (hj_block *)malloc(sizeof(hj_block) + cap);
        if (fresh == NULL) {
            return NULL;
        }
        fresh->next = arena->head;
        fresh->used = 0;
        fresh->cap = cap;
        arena->head = fresh;
        arena->next_cap = cap * 2;
        block = fresh;
    }
    void *out = (char *)(block + 1) + block->used;
    block->used += size;
    return out;
}

static void arena_destroy(hj_arena *arena)
{
    if (arena == NULL) {
        return;
    }
    hj_block *block = arena->head;
    while (block != NULL) {
        hj_block *next = block->next;
        free(block);
        block = next;
    }
    free(arena);
}

static void set_err(build_ctx *ctx, const char *fmt, const char *arg)
{
    if (ctx->failed) {
        return;
    }
    ctx->failed = 1;
    if (ctx->err != NULL && ctx->errlen > 0) {
        if (arg != NULL) {
            snprintf(ctx->err, ctx->errlen, fmt, arg);
        } else {
            snprintf(ctx->err, ctx->errlen, "%s", fmt);
        }
    }
}

static size_t put_utf8(char *out, unsigned code)
{
    if (code < 0x80) {
        out[0] = (char)code;
        return 1;
    }
    if (code < 0x800) {
        out[0] = (char)(0xC0 | (code >> 6));
        out[1] = (char)(0x80 | (code & 0x3F));
        return 2;
    }
    if (code < 0x10000) {
        out[0] = (char)(0xE0 | (code >> 12));
        out[1] = (char)(0x80 | ((code >> 6) & 0x3F));
        out[2] = (char)(0x80 | (code & 0x3F));
        return 3;
    }
    out[0] = (char)(0xF0 | (code >> 18));
    out[1] = (char)(0x80 | ((code >> 12) & 0x3F));
    out[2] = (char)(0x80 | ((code >> 6) & 0x3F));
    out[3] = (char)(0x80 | (code & 0x3F));
    return 4;
}

static char *unescape(build_ctx *ctx, const jsmntok_t *token)
{
    const char *text = ctx->text;
    int start = token->start;
    int end = token->end;
    char *out = (char *)arena_alloc(ctx->arena, (size_t)(end - start) + 1);
    size_t o = 0;
    if (out == NULL) {
        return NULL;
    }
    hj_prof_allocs++;
    for (int i = start; i < end; i++) {
        char c = text[i];
        if (c != '\\' || i + 1 >= end) {
            out[o++] = c;
            continue;
        }
        i++;
        char e = text[i];
        switch (e) {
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
            for (; digits < 4 && i + 1 < end; digits++) {
                char h = text[++i];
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
            if (code >= 0xD800 && code <= 0xDBFF && i + 6 < end && text[i + 1] == '\\' &&
                text[i + 2] == 'u') {
                unsigned low = 0;
                int ok = 1;
                for (int d = 0; d < 4; d++) {
                    char h = text[i + 3 + d];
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
                    i += 6;
                }
            }
            o += put_utf8(out + o, code);
            break;
        }
        default:
            out[o++] = e;
            break;
        }
    }
    out[o] = '\0';
    return out;
}

static hj_value *parse_value(build_ctx *ctx, int depth);

static hj_value *new_value(build_ctx *ctx, hj_kind kind)
{
    hj_value *v = (hj_value *)arena_alloc(ctx->arena, sizeof(hj_value));
    if (v != NULL) {
        memset(v, 0, sizeof(*v));
        v->kind = kind;
        hj_prof_allocs++;
    }
    return v;
}

static hj_value *parse_container(build_ctx *ctx, int depth, hj_kind kind)
{
    hj_value *v = new_value(ctx, kind);
    if (v == NULL) {
        return NULL;
    }
    const jsmntok_t *token = &ctx->tokens[ctx->next];
    int children = token->size;
    ctx->next++;
    if (children > 0) {
        v->items = (hj_value **)arena_alloc(ctx->arena, sizeof(hj_value *) * (size_t)children);
        if (kind == HJ_OBJ) {
            v->keys = (char **)arena_alloc(ctx->arena, sizeof(char *) * (size_t)children);
        }
        if (v->items == NULL || (kind == HJ_OBJ && v->keys == NULL)) {
            set_err(ctx, "out of memory", NULL);
            return NULL;
        }
        v->cap = children;
    }
    for (int i = 0; i < children; i++) {
        if (ctx->next >= ctx->token_count) {
            set_err(ctx, "unexpected end of JSON", NULL);
            return NULL;
        }
        if (kind == HJ_OBJ) {
            const jsmntok_t *key = &ctx->tokens[ctx->next];
            if (key->type != JSMN_STRING) {
                set_err(ctx, "object key is not a string", NULL);
                return NULL;
            }
            char *name = unescape(ctx, key);
            ctx->next++;
            hj_value *child = parse_value(ctx, depth + 1);
            if (child == NULL || name == NULL) {
                return NULL;
            }
            v->keys[v->count] = name;
            v->items[v->count] = child;
            v->count++;
        } else {
            hj_value *child = parse_value(ctx, depth + 1);
            if (child == NULL) {
                return NULL;
            }
            v->items[v->count] = child;
            v->count++;
        }
    }
    return v;
}

static hj_value *parse_value(build_ctx *ctx, int depth)
{
    if (depth > 64) {
        set_err(ctx, "JSON nested too deeply", NULL);
        return NULL;
    }
    if (ctx->next >= ctx->token_count) {
        set_err(ctx, "unexpected end of JSON", NULL);
        return NULL;
    }
    const jsmntok_t *token = &ctx->tokens[ctx->next];
    switch (token->type) {
    case JSMN_OBJECT:
        return parse_container(ctx, depth, HJ_OBJ);
    case JSMN_ARRAY:
        return parse_container(ctx, depth, HJ_ARR);
    case JSMN_STRING: {
        char *text = unescape(ctx, token);
        ctx->next++;
        if (text == NULL) {
            set_err(ctx, "out of memory", NULL);
            return NULL;
        }
        hj_value *v = new_value(ctx, HJ_STR);
        if (v == NULL) {
            return NULL;
        }
        v->str = text;
        return v;
    }
    case JSMN_PRIMITIVE: {
        char buffer[64];
        int n = token->end - token->start;
        if (n <= 0 || (size_t)n >= sizeof(buffer)) {
            set_err(ctx, "bad JSON primitive", NULL);
            return NULL;
        }
        memcpy(buffer, ctx->text + token->start, (size_t)n);
        buffer[n] = '\0';
        ctx->next++;
        if (strcmp(buffer, "null") == 0) {
            return new_value(ctx, HJ_NULL);
        }
        if (strcmp(buffer, "true") == 0) {
            hj_value *v = new_value(ctx, HJ_BOOL);
            if (v != NULL) {
                v->boolean = 1;
            }
            return v;
        }
        if (strcmp(buffer, "false") == 0) {
            return new_value(ctx, HJ_BOOL);
        }
        hj_value *v = new_value(ctx, HJ_NUM);
        if (v != NULL) {
            v->num = strtod(buffer, NULL);
        }
        return v;
    }
    default:
        set_err(ctx, "unsupported JSON token", NULL);
        return NULL;
    }
}

hj_value *hj_parse(const char *text, size_t len, char *err, size_t errlen)
{
    static int prof_on = -1;
    if (prof_on < 0) {
        prof_on = getenv("S2L_PROFILE") != NULL;
    }
    double prof_start = prof_on ? host_window_seconds() : 0.0;
    /* jsmn needs a token array up front, and the usual two-pass call scans the
     * whole document twice. Size the array from the input instead and only
     * rescan when the estimate is short. */
    size_t cap = len / 6 + 64;
    jsmntok_t *tokens = NULL;
    int got = JSMN_ERROR_NOMEM;
    for (int attempt = 0; attempt < 8; attempt++) {
        jsmntok_t *grown = (jsmntok_t *)realloc(tokens, sizeof(jsmntok_t) * cap);
        if (grown == NULL) {
            free(tokens);
            if (err != NULL && errlen > 0) {
                snprintf(err, errlen, "out of memory");
            }
            return NULL;
        }
        tokens = grown;
        jsmn_parser parser;
        jsmn_init(&parser);
        got = jsmn_parse(&parser, text, len, tokens, (unsigned)cap);
        if (got != JSMN_ERROR_NOMEM) {
            break;
        }
        cap *= 2;
    }
    if (got < 0) {
        free(tokens);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "invalid JSON (%d)", got);
        }
        return NULL;
    }
    if (prof_on) {
        hj_prof_jsmn_ms += (host_window_seconds() - prof_start) * 1000.0;
        prof_start = host_window_seconds();
    }
    hj_arena *arena = (hj_arena *)calloc(1, sizeof(hj_arena));
    if (arena == NULL) {
        free(tokens);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory");
        }
        return NULL;
    }
    /* One node per token plus one string per token is the worst case; the
     * arena grows past it if a document needs more. */
    arena->next_cap = (size_t)got * 64 + len / 4 + 4096;
    build_ctx ctx;
    ctx.text = text;
    ctx.tokens = tokens;
    ctx.token_count = got;
    ctx.next = 0;
    ctx.err = err;
    ctx.errlen = errlen;
    ctx.failed = 0;
    ctx.arena = arena;
    hj_value *root = (got > 0) ? parse_value(&ctx, 0) : NULL;
    free(tokens);
    if (prof_on) {
        hj_prof_dom_ms += (host_window_seconds() - prof_start) * 1000.0;
    }
    if (root == NULL) {
        arena_destroy(arena);
        if (err != NULL && errlen > 0 && !ctx.failed) {
            snprintf(err, errlen, "empty JSON document");
        }
        return NULL;
    }
    root->arena = arena;
    return root;
}

void hj_free(hj_value *value)
{
    if (value == NULL) {
        return;
    }
    /* The whole DOM lives in one arena, so only the root has anything to free.
     * Read the pointer out first: the root itself is inside the arena. */
    hj_arena *arena = value->arena;
    if (arena != NULL) {
        arena_destroy(arena);
    }
}

const hj_value *hj_get(const hj_value *object, const char *key)
{
    if (object == NULL || object->kind != HJ_OBJ || key == NULL) {
        return NULL;
    }
    for (int i = 0; i < object->count; i++) {
        if (strcmp(object->keys[i], key) == 0) {
            return object->items[i];
        }
    }
    return NULL;
}

const hj_value *hj_at(const hj_value *array, int index)
{
    if (array == NULL || array->kind != HJ_ARR || index < 0 || index >= array->count) {
        return NULL;
    }
    return array->items[index];
}

int hj_count(const hj_value *value)
{
    if (value == NULL) {
        return 0;
    }
    if (value->kind != HJ_ARR && value->kind != HJ_OBJ) {
        return 0;
    }
    return value->count;
}

double hj_num(const hj_value *value, double fallback)
{
    if (value == NULL) {
        return fallback;
    }
    if (value->kind == HJ_NUM) {
        return value->num;
    }
    if (value->kind == HJ_BOOL) {
        return value->boolean ? 1.0 : 0.0;
    }
    if (value->kind == HJ_STR) {
        char *end = NULL;
        double parsed = strtod(value->str, &end);
        if (end != value->str) {
            return parsed;
        }
    }
    return fallback;
}

const char *hj_str(const hj_value *value, const char *fallback)
{
    if (value != NULL && value->kind == HJ_STR) {
        return value->str;
    }
    return fallback;
}

int hj_bool(const hj_value *value, int fallback)
{
    if (value == NULL) {
        return fallback;
    }
    if (value->kind == HJ_BOOL) {
        return value->boolean;
    }
    if (value->kind == HJ_NUM) {
        return value->num != 0.0;
    }
    if (value->kind == HJ_STR) {
        return value->str[0] != '\0' && strcmp(value->str, "false") != 0 && strcmp(value->str, "0") != 0;
    }
    return fallback;
}

const char *hj_scalar_text(const hj_value *value, char *buf, size_t buflen)
{
    if (value == NULL || value->kind == HJ_NULL) {
        snprintf(buf, buflen, "");
        return buf;
    }
    switch (value->kind) {
    case HJ_BOOL:
        snprintf(buf, buflen, "%s", value->boolean ? "true" : "false");
        break;
    case HJ_NUM: {
        double v = value->num;
        if (v == floor(v) && fabs(v) < 1e15) {
            snprintf(buf, buflen, "%.0f", v);
        } else {
            snprintf(buf, buflen, "%.6g", v);
        }
        break;
    }
    case HJ_STR:
        snprintf(buf, buflen, "%s", value->str);
        break;
    default:
        snprintf(buf, buflen, "");
        break;
    }
    return buf;
}

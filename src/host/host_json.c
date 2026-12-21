#include "host_json.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "vendor/jsmn.h"

typedef struct build_ctx {
    const char *text;
    const jsmntok_t *tokens;
    int token_count;
    int next;
    char *err;
    size_t errlen;
    int failed;
} build_ctx;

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

static char *unescape(const char *text, const jsmntok_t *token)
{
    int start = token->start;
    int end = token->end;
    char *out = (char *)malloc((size_t)(end - start) + 1);
    size_t o = 0;
    if (out == NULL) {
        return NULL;
    }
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

static hj_value *new_value(hj_kind kind)
{
    hj_value *v = (hj_value *)calloc(1, sizeof(hj_value));
    if (v != NULL) {
        v->kind = kind;
    }
    return v;
}

static int reserve_items(hj_value *v)
{
    if (v->count < v->cap) {
        return 1;
    }
    int cap = v->cap > 0 ? v->cap * 2 : 8;
    hj_value **items = (hj_value **)realloc(v->items, sizeof(hj_value *) * (size_t)cap);
    if (items == NULL) {
        return 0;
    }
    v->items = items;
    if (v->kind == HJ_OBJ) {
        char **keys = (char **)realloc(v->keys, sizeof(char *) * (size_t)cap);
        if (keys == NULL) {
            return 0;
        }
        v->keys = keys;
    }
    v->cap = cap;
    return 1;
}

static hj_value *parse_container(build_ctx *ctx, int depth, hj_kind kind)
{
    hj_value *v = new_value(kind);
    if (v == NULL) {
        return NULL;
    }
    const jsmntok_t *token = &ctx->tokens[ctx->next];
    int children = token->size;
    ctx->next++;
    for (int i = 0; i < children; i++) {
        if (ctx->next >= ctx->token_count) {
            set_err(ctx, "unexpected end of JSON", NULL);
            hj_free(v);
            return NULL;
        }
        if (kind == HJ_OBJ) {
            const jsmntok_t *key = &ctx->tokens[ctx->next];
            if (key->type != JSMN_STRING) {
                set_err(ctx, "object key is not a string", NULL);
                hj_free(v);
                return NULL;
            }
            char *name = unescape(ctx->text, key);
            ctx->next++;
            hj_value *child = parse_value(ctx, depth + 1);
            if (child == NULL || name == NULL) {
                free(name);
                hj_free(child);
                hj_free(v);
                return NULL;
            }
            if (!reserve_items(v)) {
                free(name);
                hj_free(child);
                hj_free(v);
                return NULL;
            }
            v->keys[v->count] = name;
            v->items[v->count] = child;
            v->count++;
        } else {
            hj_value *child = parse_value(ctx, depth + 1);
            if (child == NULL) {
                hj_free(v);
                return NULL;
            }
            if (!reserve_items(v)) {
                hj_free(child);
                hj_free(v);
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
        char *text = unescape(ctx->text, token);
        ctx->next++;
        if (text == NULL) {
            set_err(ctx, "out of memory", NULL);
            return NULL;
        }
        hj_value *v = new_value(HJ_STR);
        if (v == NULL) {
            free(text);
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
            return new_value(HJ_NULL);
        }
        if (strcmp(buffer, "true") == 0) {
            hj_value *v = new_value(HJ_BOOL);
            if (v != NULL) {
                v->boolean = 1;
            }
            return v;
        }
        if (strcmp(buffer, "false") == 0) {
            return new_value(HJ_BOOL);
        }
        hj_value *v = new_value(HJ_NUM);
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
    jsmn_parser parser;
    jsmn_init(&parser);
    int needed = jsmn_parse(&parser, text, len, NULL, 0);
    if (needed < 0) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "invalid JSON (%d)", needed);
        }
        return NULL;
    }
    jsmntok_t *tokens = (jsmntok_t *)malloc(sizeof(jsmntok_t) * (size_t)(needed == 0 ? 1 : needed));
    if (tokens == NULL) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "out of memory");
        }
        return NULL;
    }
    jsmn_init(&parser);
    int got = jsmn_parse(&parser, text, len, tokens, (unsigned)needed);
    if (got < 0) {
        free(tokens);
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "invalid JSON (%d)", got);
        }
        return NULL;
    }
    build_ctx ctx;
    ctx.text = text;
    ctx.tokens = tokens;
    ctx.token_count = got;
    ctx.next = 0;
    ctx.err = err;
    ctx.errlen = errlen;
    ctx.failed = 0;
    hj_value *root = (got > 0) ? parse_value(&ctx, 0) : NULL;
    free(tokens);
    if (root == NULL && err != NULL && errlen > 0 && !ctx.failed) {
        snprintf(err, errlen, "empty JSON document");
    }
    return root;
}

void hj_free(hj_value *value)
{
    if (value == NULL) {
        return;
    }
    for (int i = 0; i < value->count; i++) {
        hj_free(value->items[i]);
    }
    if (value->keys != NULL) {
        for (int i = 0; i < value->count; i++) {
            free(value->keys[i]);
        }
        free(value->keys);
    }
    free(value->items);
    free(value->str);
    free(value);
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

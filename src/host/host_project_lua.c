#include "host_project_internal.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Lua project scanner (decompiled project directories)                       */
/* ------------------------------------------------------------------------- */

typedef struct lua_cursor {
    const char *p;
    const char *end;
} lua_cursor;

typedef enum lua_tok_kind {
    LT_EOF = 0,
    LT_IDENT,
    LT_STRING,
    LT_NUMBER,
    LT_PUNCT
} lua_tok_kind;

typedef struct lua_tok {
    lua_tok_kind kind;
    const char *start;
    const char *end;
    const char *next;   /* where the cursor resumes once this token is consumed */
    double number;
} lua_tok;

static int lua_peek(lua_cursor *c, lua_tok *tok)
{
    const char *p = c->p;
    if (p != NULL && p < c->end) {
        while (p < c->end) {
            if (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
                p++;
                continue;
            }
            if (p + 1 < c->end && p[0] == '-' && p[1] == '-') {
                p += 2;
                if (p + 1 < c->end && p[0] == '[' && p[1] == '[') {
                    p += 2;
                    while (p + 1 < c->end && !(p[0] == ']' && p[1] == ']')) {
                        p++;
                    }
                    p += 2;
                    continue;
                }
                while (p < c->end && *p != '\n') {
                    p++;
                }
                continue;
            }
            break;
        }
    } else {
        p = c->end;
    }
    tok->start = p;
    tok->end = p;
    tok->kind = LT_EOF;
    tok->number = 0.0;
    if (p >= c->end) {
        return 0;
    }
    unsigned char ch = (unsigned char)*p;
    if (isalpha(ch) || ch == '_') {
        while (p < c->end && (isalnum((unsigned char)*p) || *p == '_')) {
            p++;
        }
        tok->kind = LT_IDENT;
    } else if (isdigit(ch) || (ch == '.' && p + 1 < c->end && isdigit((unsigned char)p[1])) ||
               (ch == '-' && p + 1 < c->end &&
                (isdigit((unsigned char)p[1]) ||
                 (p[1] == '.' && p + 2 < c->end && isdigit((unsigned char)p[2]))))) {
        char buffer[64];
        int n = 0;
        if (p[0] == '0' && p + 1 < c->end && (p[1] == 'x' || p[1] == 'X')) {
            p += 2;
            while (p < c->end && isxdigit((unsigned char)*p)) {
                p++;
            }
        } else {
            if (*p == '-') {
                p++;
            }
            while (p < c->end) {
                if (isdigit((unsigned char)*p) || *p == '.') {
                    p++;
                } else if ((*p == 'e' || *p == 'E') && p + 1 < c->end) {
                    p++;
                    if (p < c->end && (*p == '+' || *p == '-')) {
                        p++;
                    }
                } else {
                    break;
                }
            }
        }
        n = (int)(p - tok->start);
        if (n >= (int)sizeof(buffer)) {
            n = (int)sizeof(buffer) - 1;
        }
        memcpy(buffer, tok->start, (size_t)n);
        buffer[n] = '\0';
        tok->number = strtod(buffer, NULL);
        tok->kind = LT_NUMBER;
    } else if (ch == '"' || ch == '\'') {
        char quote = (char)ch;
        p++;
        while (p < c->end) {
            if (*p == '\\' && p + 1 < c->end) {
                p += 2;
                continue;
            }
            if (*p == quote) {
                p++;
                break;
            }
            p++;
        }
        tok->kind = LT_STRING;
        tok->start = tok->start + 1;
        tok->end = p - 1;
        tok->next = p;
        return 1;
    } else if (p + 1 < c->end && ((p[0] == '[' && p[1] == '[') || (p[0] == '[' && p[1] == '='))) {
        p += 2;
        while (p < c->end) {
            if (p[0] == ']' && p + 1 < c->end && p[1] == ']') {
                p += 2;
                break;
            }
            p++;
        }
        tok->kind = LT_STRING;
        tok->start = tok->start + 2;
        tok->end = p - 2;
        tok->next = p;
        return 1;
    } else {
        p++;
        tok->kind = LT_PUNCT;
    }
    tok->end = p;
    tok->next = p;
    return 1;
}

/* lua_peek inspects the next token without consuming it; lua_advance consumes
 * it. Both fill the token, so callers can look ahead and then advance. */
static int lua_advance(lua_cursor *c, lua_tok *tok)
{
    int ok = lua_peek(c, tok);
    if (ok) {
        c->p = tok->next;
    }
    return ok;
}

static int tok_is(lua_tok *tok, const char *punct)
{
    size_t len = strlen(punct);
    return tok->kind == LT_PUNCT && (size_t)(tok->end - tok->start) == len &&
           memcmp(tok->start, punct, len) == 0;
}

static int tok_is_word(lua_tok *tok, const char *word)
{
    size_t len = strlen(word);
    return tok->kind == LT_IDENT && (size_t)(tok->end - tok->start) == len &&
           memcmp(tok->start, word, len) == 0;
}

static void tok_string(lua_tok *tok, char *buf, size_t buflen)
{
    size_t o = 0;
    if (buflen == 0) {
        return;
    }
    for (const char *p = tok->start; p < tok->end && o + 1 < buflen; p++) {
        if (*p == '\\' && p + 1 < tok->end) {
            p++;
            switch (*p) {
            case 'n': buf[o++] = '\n'; break;
            case 't': buf[o++] = '\t'; break;
            case 'r': buf[o++] = '\r'; break;
            default: buf[o++] = *p; break;
            }
        } else {
            buf[o++] = *p;
        }
    }
    buf[o] = '\0';
}

/* Skip a balanced brace group starting at '{'. */
static void lua_skip_table(lua_cursor *c)
{
    lua_tok tok;
    int depth = 0;
    while (lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            depth++;
        } else if (tok_is(&tok, "}")) {
            depth--;
            if (depth <= 0) {
                return;
            }
        }
    }
}

/* Skip a value: a table, or tokens up to the next ',' or '}' at depth 0. */
static void lua_skip_value(lua_cursor *c)
{
    lua_tok tok;
    int depth = 0;
    if (!lua_peek(c, &tok)) {
        return;
    }
    if (tok_is(&tok, "{")) {
        lua_advance(c, &tok);
        depth = 1;
        while (depth > 0 && lua_advance(c, &tok)) {
            if (tok_is(&tok, "{")) {
                depth++;
            } else if (tok_is(&tok, "}")) {
                depth--;
            }
        }
        return;
    }
    while (lua_advance(c, &tok)) {
        if (tok_is(&tok, "{") || tok_is(&tok, "(") || tok_is(&tok, "[")) {
            depth++;
        } else if (tok_is(&tok, "}")) {
            if (depth == 0) {
                c->p = tok.start;
                return;
            }
            depth--;
        } else if (tok_is(&tok, ")") || tok_is(&tok, "]")) {
            if (depth > 0) {
                depth--;
            }
        } else if (tok_is(&tok, ",") && depth == 0) {
            return;
        }
    }
}

static int lua_read_costume(lua_cursor *c, host_costume *slot)
{
    lua_tok tok;
    int depth = 1;
    memset(slot, 0, sizeof(*slot));
    slot->resolution = 1;
    slot->asset_index = -1;
    while (depth > 0 && lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            depth++;
            continue;
        }
        if (tok_is(&tok, "}")) {
            depth--;
            if (depth == 0) {
                break;
            }
            continue;
        }
        if (tok.kind != LT_IDENT) {
            continue;
        }
        char key[64];
        tok_string(&tok, key, sizeof(key));
        lua_tok eq;
        if (!lua_peek(c, &eq) || !tok_is(&eq, "=")) {
            continue;
        }
        lua_advance(c, &eq);
        lua_tok value;
        if (!lua_peek(c, &value)) {
            break;
        }
        if (strcmp(key, "name") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            tok_string(&value, slot->name, sizeof(slot->name));
        } else if (strcmp(key, "asset") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            tok_string(&value, slot->asset, sizeof(slot->asset));
        } else if (strcmp(key, "resolution") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            slot->resolution = (int)(value.number + 0.5);
        } else if (strcmp(key, "cx") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            slot->cx = (float)value.number;
        } else if (strcmp(key, "cy") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            slot->cy = (float)value.number;
        } else if (strcmp(key, "w") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            slot->w = (float)value.number;
        } else if (strcmp(key, "h") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            slot->h = (float)value.number;
        } else {
            lua_skip_value(c);
        }
    }
    if (slot->resolution <= 0) {
        slot->resolution = 1;
    }
    return slot->name[0] != '\0';
}

static int lua_read_sound(lua_cursor *c, host_sound *slot)
{
    lua_tok tok;
    int depth = 1;
    double rate = 48000.0;
    int samples = 0;
    double duration = -1.0;
    memset(slot, 0, sizeof(*slot));
    slot->asset_index = -1;
    while (depth > 0 && lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            depth++;
            continue;
        }
        if (tok_is(&tok, "}")) {
            depth--;
            if (depth == 0) {
                break;
            }
            continue;
        }
        if (tok.kind != LT_IDENT) {
            continue;
        }
        char key[64];
        tok_string(&tok, key, sizeof(key));
        lua_tok eq;
        if (!lua_peek(c, &eq) || !tok_is(&eq, "=")) {
            continue;
        }
        lua_advance(c, &eq);
        lua_tok value;
        if (!lua_peek(c, &value)) {
            break;
        }
        if (strcmp(key, "name") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            tok_string(&value, slot->name, sizeof(slot->name));
        } else if (strcmp(key, "asset") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            tok_string(&value, slot->asset, sizeof(slot->asset));
        } else if (strcmp(key, "rate") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            rate = value.number;
        } else if ((strcmp(key, "samples") == 0 || strcmp(key, "sample_count") == 0) &&
                   value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            samples = (int)value.number;
        } else if (strcmp(key, "duration") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            duration = value.number;
        } else {
            lua_skip_value(c);
        }
    }
    slot->rate = rate > 0 ? rate : 48000.0;
    slot->sample_count = samples;
    slot->duration = duration > 0 ? duration : (double)samples / slot->rate;
    return slot->name[0] != '\0';
}

/* Read either a costumes or a sounds table starting at the '{' of the value. */
static int lua_read_costume_list(lua_cursor *c, host_target_def *target)
{
    lua_tok tok;
    int depth = 1;
    int cap = 0;
    while (depth > 0 && lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            host_costume slot;
            if (target->costume_count == cap) {
                cap = cap > 0 ? cap * 2 : 8;
                host_costume *grown =
                    (host_costume *)realloc(target->costumes, sizeof(host_costume) * (size_t)cap);
                if (grown == NULL) {
                    return -1;
                }
                target->costumes = grown;
            }
            if (!lua_read_costume(c, &slot)) {
                continue;
            }
            target->costumes[target->costume_count++] = slot;
        } else if (tok_is(&tok, "}")) {
            depth--;
        }
    }
    return 0;
}

static int lua_read_sound_list(lua_cursor *c, host_target_def *target)
{
    lua_tok tok;
    int depth = 1;
    int cap = 0;
    while (depth > 0 && lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            host_sound slot;
            if (target->sound_count == cap) {
                cap = cap > 0 ? cap * 2 : 8;
                host_sound *grown =
                    (host_sound *)realloc(target->sounds, sizeof(host_sound) * (size_t)cap);
                if (grown == NULL) {
                    return -1;
                }
                target->sounds = grown;
            }
            if (!lua_read_sound(c, &slot)) {
                continue;
            }
            target->sounds[target->sound_count++] = slot;
        } else if (tok_is(&tok, "}")) {
            depth--;
        }
    }
    return 0;
}

/* Read the key/value pairs of one target table starting just after its '{'. */
static int lua_read_target(lua_cursor *c, host_target_def *target, int is_stage)
{
    lua_tok tok;
    int depth = 1;
    target->is_stage = is_stage;
    target->visible = 1;
    target->size = 100.0;
    target->direction = 90.0;
    target->volume = 100.0;
    while (depth > 0 && lua_advance(c, &tok)) {
        if (tok_is(&tok, "{")) {
            depth++;
            continue;
        }
        if (tok_is(&tok, "}")) {
            depth--;
            if (depth == 0) {
                break;
            }
            continue;
        }
        if (tok.kind != LT_IDENT) {
            continue;
        }
        char key[64];
        tok_string(&tok, key, sizeof(key));
        lua_tok eq;
        if (!lua_peek(c, &eq)) {
            break;
        }
        if (tok_is(&eq, "[")) {
            lua_skip_value(c);
            continue;
        }
        if (!tok_is(&eq, "=")) {
            continue;
        }
        lua_advance(c, &eq);
        lua_tok value;
        if (!lua_peek(c, &value)) {
            break;
        }
        if (strcmp(key, "name") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            tok_string(&value, target->name, sizeof(target->name));
        } else if (strcmp(key, "x") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->x = value.number;
        } else if (strcmp(key, "y") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->y = value.number;
        } else if (strcmp(key, "direction") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->direction = value.number;
        } else if (strcmp(key, "size") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->size = value.number;
        } else if (strcmp(key, "visible") == 0) {
            lua_advance(c, &value);
            target->visible = tok_is_word(&value, "true");
        } else if (strcmp(key, "layer_order") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->layer = (int)value.number;
        } else if (strcmp(key, "current_costume") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->current_costume = (int)value.number;
        } else if (strcmp(key, "volume") == 0 && value.kind == LT_NUMBER) {
            lua_advance(c, &value);
            target->volume = value.number;
        } else if (strcmp(key, "rotation_style") == 0 && value.kind == LT_STRING) {
            lua_advance(c, &value);
            char style[64];
            tok_string(&value, style, sizeof(style));
            if (strcmp(style, "left-right") == 0) {
                target->rotation_style = 1;
            } else if (strcmp(style, "don't rotate") == 0 || strcmp(style, "dont rotate") == 0) {
                target->rotation_style = 2;
            } else {
                target->rotation_style = 0;
            }
        } else if (strcmp(key, "costumes") == 0 && tok_is(&value, "{")) {
            lua_advance(c, &value);
            if (lua_read_costume_list(c, target) != 0) {
                return -1;
            }
        } else if (strcmp(key, "sounds") == 0 && tok_is(&value, "{")) {
            lua_advance(c, &value);
            if (lua_read_sound_list(c, target) != 0) {
                return -1;
            }
        } else if (strcmp(key, "scripts") == 0 && tok_is(&value, "{")) {
            lua_skip_table(c);
        } else {
            lua_skip_value(c);
        }
    }
    return 0;
}

/* A target value is either an inline table or a `require("module")` call.
 * Returns 1 and fills `module` when it was a module reference. */
static int lua_read_module_ref(lua_cursor *c, char *module, size_t module_size)
{
    lua_tok tok;
    if (!lua_peek(c, &tok)) {
        return 0;
    }
    if (tok_is(&tok, "(")) {
        lua_advance(c, &tok);
        int rc = lua_read_module_ref(c, module, module_size);
        if (lua_peek(c, &tok) && tok_is(&tok, ")")) {
            lua_advance(c, &tok);
        }
        return rc;
    }
    if (!tok_is_word(&tok, "require")) {
        return 0;
    }
    lua_advance(c, &tok);
    if (!lua_peek(c, &tok) || !tok_is(&tok, "(")) {
        return 0;
    }
    lua_advance(c, &tok);
    if (!lua_peek(c, &tok) || tok.kind != LT_STRING) {
        return 0;
    }
    lua_advance(c, &tok);
    tok_string(&tok, module, module_size);
    if (lua_peek(c, &tok) && tok_is(&tok, ")")) {
        lua_advance(c, &tok);
    }
    return 1;
}

/* "sprites.Cat" next to `<dir>/project.lua` is `<dir>/sprites/Cat.lua`. */
static void module_path(const char *dir, const char *name, char *out, size_t out_size)
{
    char rel[512];
    size_t n = 0;
    for (const char *p = name; *p != '\0' && n + 1 < sizeof(rel); p++) {
        rel[n++] = (*p == '.') ? '/' : *p;
    }
    rel[n] = '\0';
    snprintf(out, out_size, "%s/%s.lua", dir, rel);
}

/* Parse `return { ... }` from a target module and fill `target`. */
static int load_target_module(const char *path, host_target_def *target, int is_stage,
                              char *err, size_t errlen)
{
    uint8_t *text = NULL;
    size_t len = 0;
    if (project_read_file(path, &text, &len, err, errlen) != 0) {
        return -1;
    }
    lua_cursor c;
    c.p = (const char *)text;
    c.end = (const char *)text + len;
    lua_tok tok;
    int found = 0;
    while (lua_advance(&c, &tok)) {
        if (tok_is_word(&tok, "return")) {
            lua_tok brace;
            if (lua_peek(&c, &brace) && tok_is(&brace, "{")) {
                lua_advance(&c, &brace);
                found = 1;
                break;
            }
        }
    }
    if (!found) {
        free(text);
        project_set_err(err, errlen, "%s: no return table", path, NULL);
        return -1;
    }
    int rc = lua_read_target(&c, target, is_stage);
    free(text);
    if (rc != 0) {
        project_set_err(err, errlen, "%s: out of memory", path, NULL);
        return -1;
    }
    return 0;
}

int load_project_lua(const char *path, host_project *project, char *err, size_t errlen)
{
    uint8_t *text = NULL;
    size_t len = 0;
    if (project_read_file(path, &text, &len, err, errlen) != 0) {
        return -1;
    }
    char dir[1024];
    snprintf(dir, sizeof(dir), "%s", path);
    char *slash = strrchr(dir, '/');
    char *back = strrchr(dir, '\\');
    if (back > slash) {
        slash = back;
    }
    if (slash != NULL) {
        *slash = '\0';
    } else {
        snprintf(dir, sizeof(dir), ".");
    }
    lua_cursor c;
    c.p = (const char *)text;
    c.end = (const char *)text + len;
    lua_tok tok;
    int saw_project = 0;
    int cap = 0;
    project->fps = 30;
    project->stage_w = 480;
    project->stage_h = 360;
    while (lua_advance(&c, &tok)) {
        int is_project = tok_is_word(&tok, "project");
        if (!is_project && tok_is_word(&tok, "return")) {
            lua_tok next;
            if (lua_peek(&c, &next) && tok_is(&next, "{")) {
                is_project = 1;
            }
        }
        if (is_project && !saw_project) {
            lua_tok brace;
            if (!lua_peek(&c, &brace) || !tok_is(&brace, "{")) {
                continue;
            }
            lua_advance(&c, &brace);
            saw_project = 1;
            int depth = 1;
            while (depth > 0 && lua_advance(&c, &tok)) {
                if (tok_is(&tok, "{")) {
                    depth++;
                    continue;
                }
                if (tok_is(&tok, "}")) {
                    depth--;
                    continue;
                }
                if (tok.kind != LT_IDENT || depth != 1) {
                    continue;
                }
                char key[64];
                tok_string(&tok, key, sizeof(key));
                lua_tok eq;
                if (!lua_peek(&c, &eq) || !tok_is(&eq, "=")) {
                    continue;
                }
                lua_advance(&c, &eq);
                lua_tok value;
                if (!lua_peek(&c, &value)) {
                    break;
                }
                if (strcmp(key, "name") == 0 && value.kind == LT_STRING) {
                    lua_advance(&c, &value);
                    tok_string(&value, project->name, sizeof(project->name));
                } else if (strcmp(key, "fps") == 0 && value.kind == LT_NUMBER) {
                    lua_advance(&c, &value);
                    project->fps = (int)value.number;
                } else if (strcmp(key, "stage") == 0) {
                    if (project->target_count == cap) {
                        cap = cap > 0 ? cap * 2 : 8;
                        host_target_def *grown = (host_target_def *)realloc(
                            project->targets, sizeof(host_target_def) * (size_t)cap);
                        if (grown == NULL) {
                            free(text);
                            return -1;
                        }
                        project->targets = grown;
                    }
                    host_target_def *stage = &project->targets[project->target_count];
                    memset(stage, 0, sizeof(*stage));
                    project_copy_str(stage->name, sizeof(stage->name), "Stage");
                    char module[256];
                    if (tok_is(&value, "{")) {
                        lua_advance(&c, &value);
                        if (lua_read_target(&c, stage, 1) != 0) {
                            free(text);
                            return -1;
                        }
                    } else if (lua_read_module_ref(&c, module, sizeof(module))) {
                        char module_file[1024];
                        module_path(dir, module, module_file, sizeof(module_file));
                        if (load_target_module(module_file, stage, 1, err, errlen) != 0) {
                            free(text);
                            return -1;
                        }
                    } else {
                        lua_skip_value(&c);
                        continue;
                    }
                    project->target_count++;
                } else if (strcmp(key, "sprites") == 0 && tok_is(&value, "{")) {
                    lua_advance(&c, &value);
                    int depth2 = 1;
                    while (depth2 > 0 && lua_advance(&c, &tok)) {
                        int is_table = tok_is(&tok, "{");
                        int is_module = !is_table &&
                            (tok_is(&tok, "(") || tok_is_word(&tok, "require"));
                        if (!is_table && !is_module) {
                            if (tok_is(&tok, "}")) {
                                depth2--;
                            }
                            continue;
                        }
                        if (project->target_count == cap) {
                            cap = cap > 0 ? cap * 2 : 8;
                            host_target_def *grown = (host_target_def *)realloc(
                                project->targets,
                                sizeof(host_target_def) * (size_t)cap);
                            if (grown == NULL) {
                                free(text);
                                return -1;
                            }
                            project->targets = grown;
                        }
                        host_target_def *sprite = &project->targets[project->target_count];
                        memset(sprite, 0, sizeof(*sprite));
                        if (is_table) {
                            if (lua_read_target(&c, sprite, 0) != 0) {
                                free(text);
                                return -1;
                            }
                        } else {
                            c.p = tok.start;
                            char module[256];
                            if (!lua_read_module_ref(&c, module, sizeof(module))) {
                                continue;
                            }
                            char module_file[1024];
                            module_path(dir, module, module_file, sizeof(module_file));
                            if (load_target_module(module_file, sprite, 0, err, errlen) != 0) {
                                free(text);
                                return -1;
                            }
                        }
                        project->target_count++;
                    }
                    depth = 0;
                } else {
                    lua_skip_value(&c);
                }
            }
            break;
        }
    }
    free(text);
    if (!saw_project) {
        project_set_err(err, errlen, "%s: no scratch.project table found", path, NULL);
        return -1;
    }
    if (project->target_count == 0) {
        project_set_err(err, errlen, "%s: scratch.project has no stage or sprites", path, NULL);
        return -1;
    }
    if (project->fps <= 0) {
        project->fps = 30;
    }
    if (project->name[0] == '\0') {
        project_copy_str(project->name, sizeof(project->name), "project");
    }
    return 0;
}

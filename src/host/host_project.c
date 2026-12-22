#include "host_project.h"

#include <ctype.h>
#include <dirent.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "host_json.h"
#include "host_zip.h"

/* ------------------------------------------------------------------------- */
/* Small helpers                                                              */
/* ------------------------------------------------------------------------- */

static void set_err(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err == NULL || errlen == 0) {
        return;
    }
    if (a == NULL) {
        snprintf(err, errlen, "%s", fmt);
    } else if (b == NULL) {
        snprintf(err, errlen, fmt, a);
    } else {
        snprintf(err, errlen, fmt, a, b);
    }
}

static int file_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) == 0;
}

static int dir_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) != 0;
}

static int read_file(const char *path, uint8_t **out, size_t *out_len, char *err, size_t errlen)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        set_err(err, errlen, "cannot open %s", path, NULL);
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        set_err(err, errlen, "cannot seek %s", path, NULL);
        return -1;
    }
    long size = ftell(file);
    if (size < 0) {
        fclose(file);
        set_err(err, errlen, "cannot size %s", path, NULL);
        return -1;
    }
    rewind(file);
    uint8_t *data = (uint8_t *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        set_err(err, errlen, "out of memory reading %s", path, NULL);
        return -1;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    if (got != (size_t)size) {
        free(data);
        set_err(err, errlen, "short read on %s", path, NULL);
        return -1;
    }
    data[size] = 0;
    *out = data;
    if (out_len != NULL) {
        *out_len = (size_t)size;
    }
    return 0;
}

static const char *asset_extension(const char *name)
{
    const char *dot = strrchr(name, '.');
    if (dot == NULL) {
        return NULL;
    }
    static const char *known[] = {".svg", ".png", ".jpg", ".jpeg", ".gif", ".wav", ".mp3", NULL};
    for (int i = 0; known[i] != NULL; i++) {
        if (strcasecmp(dot, known[i]) == 0) {
            return dot + 1;
        }
    }
    return NULL;
}

static void copy_str(char *dst, size_t cap, const char *src)
{
    if (cap == 0) {
        return;
    }
    snprintf(dst, cap, "%s", src != NULL ? src : "");
}

/* ------------------------------------------------------------------------- */
/* Asset table                                                                */
/* ------------------------------------------------------------------------- */

static int asset_add(host_project *project, const char *name, const uint8_t *data, size_t len)
{
    if (project->asset_count > 0 && (project->asset_count % 32) == 0) {
        int cap = project->asset_count + 32;
        host_asset *grown = (host_asset *)realloc(project->assets, sizeof(host_asset) * (size_t)cap);
        if (grown == NULL) {
            return -1;
        }
        project->assets = grown;
    } else if (project->asset_count == 0) {
        project->assets = (host_asset *)calloc(32, sizeof(host_asset));
        if (project->assets == NULL) {
            return -1;
        }
    }
    host_asset *asset = &project->assets[project->asset_count];
    copy_str(asset->name, sizeof(asset->name), name);
    asset->data = (uint8_t *)data;
    asset->len = len;
    project->asset_count++;
    return 0;
}

static const char *asset_basename(const char *name)
{
    const char *slash = strrchr(name, '/');
    const char *back = strrchr(name, '\\');
    if (back > slash) {
        slash = back;
    }
    return slash != NULL ? slash + 1 : name;
}

const host_asset *host_project_asset(const host_project *project, const char *name)
{
    if (project == NULL || name == NULL) {
        return NULL;
    }
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(project->assets[i].name, name) == 0) {
            return &project->assets[i];
        }
    }
    const char *base = asset_basename(name);
    if (base != name) {
        for (int i = 0; i < project->asset_count; i++) {
            if (strcmp(asset_basename(project->assets[i].name), base) == 0) {
                return &project->assets[i];
            }
        }
    }
    return NULL;
}

int host_project_target_index(const host_project *project, const char *name)
{
    if (project == NULL || name == NULL) {
        return -1;
    }
    for (int i = 0; i < project->target_count; i++) {
        if (strcmp(project->targets[i].name, name) == 0) {
            return i;
        }
    }
    return -1;
}

static int asset_index_of(const host_project *project, const char *name)
{
    if (name == NULL || name[0] == '\0') {
        return -1;
    }
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(project->assets[i].name, name) == 0) {
            return i;
        }
    }
    const char *base = asset_basename(name);
    for (int i = 0; i < project->asset_count; i++) {
        if (strcmp(asset_basename(project->assets[i].name), base) == 0) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------------- */
/* project.json loader (shared by .sb3 and directory projects)                */
/* ------------------------------------------------------------------------- */

static const char *costume_md5ext(const hj_value *costume, char *buf, size_t buflen)
{
    const char *md5ext = hj_str(hj_get(costume, "md5ext"), NULL);
    if (md5ext != NULL) {
        return md5ext;
    }
    const char *asset_id = hj_str(hj_get(costume, "assetId"), NULL);
    const char *format = hj_str(hj_get(costume, "dataFormat"), "png");
    if (asset_id == NULL) {
        return NULL;
    }
    snprintf(buf, buflen, "%s.%s", asset_id, format);
    return buf;
}

static int load_sounds(const hj_value *sounds, host_target_def *target, const host_project *project,
                       char *err, size_t errlen)
{
    int count = hj_count(sounds);
    if (count <= 0) {
        return 0;
    }
    target->sounds = (host_sound *)calloc((size_t)count, sizeof(host_sound));
    if (target->sounds == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *sound = hj_at(sounds, i);
        if (sound == NULL || sound->kind != HJ_OBJ) {
            continue;
        }
        host_sound *slot = &target->sounds[made];
        const char *name = hj_str(hj_get(sound, "name"), "");
        char buffer[80];
        const char *asset = costume_md5ext(sound, buffer, sizeof(buffer));
        copy_str(slot->name, sizeof(slot->name), name);
        copy_str(slot->asset, sizeof(slot->asset), asset);
        slot->rate = hj_num(hj_get(sound, "rate"), 48000.0);
        slot->sample_count = (int)hj_num(hj_get(sound, "sampleCount"), 0.0);
        slot->duration = hj_num(hj_get(sound, "duration"), -1.0);
        if (slot->duration <= 0.0) {
            slot->duration = slot->rate > 0.0 ? (double)slot->sample_count / slot->rate : 0.0;
        }
        slot->asset_index = asset_index_of(project, slot->asset);
        made++;
    }
    target->sound_count = made;
    (void)err;
    (void)errlen;
    return 0;
}

static int load_costumes(const hj_value *costumes, host_target_def *target, const host_project *project)
{
    int count = hj_count(costumes);
    if (count <= 0) {
        return 0;
    }
    target->costumes = (host_costume *)calloc((size_t)count, sizeof(host_costume));
    if (target->costumes == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *costume = hj_at(costumes, i);
        if (costume == NULL || costume->kind != HJ_OBJ) {
            continue;
        }
        host_costume *slot = &target->costumes[made];
        char buffer[80];
        const char *asset = costume_md5ext(costume, buffer, sizeof(buffer));
        double resolution = hj_num(hj_get(costume, "bitmapResolution"), 1.0);
        if (resolution <= 0.0) {
            resolution = 1.0;
        }
        copy_str(slot->name, sizeof(slot->name), hj_str(hj_get(costume, "name"), ""));
        copy_str(slot->asset, sizeof(slot->asset), asset);
        slot->asset_index = asset_index_of(project, slot->asset);
        slot->resolution = (int)(resolution + 0.5);
        slot->cx = (float)(hj_num(hj_get(costume, "rotationCenterX"), 0.0) / resolution);
        slot->cy = (float)(hj_num(hj_get(costume, "rotationCenterY"), 0.0) / resolution);
        slot->w = (float)hj_num(hj_get(costume, "w"), 0.0);
        slot->h = (float)hj_num(hj_get(costume, "h"), 0.0);
        made++;
    }
    target->costume_count = made;
    return 0;
}

static int project_from_json(const hj_value *root, host_project *project, char *err, size_t errlen)
{
    const char *name = hj_str(hj_get(root, "name"), "project");
    copy_str(project->name, sizeof(project->name), name);
    project->fps = (int)hj_num(hj_get(root, "fps"), 30.0);
    if (project->fps <= 0) {
        project->fps = 30;
    }
    project->stage_w = 480.0;
    project->stage_h = 360.0;
    const char *stage_size = hj_str(hj_get(root, "stageSize"), NULL);
    if (stage_size != NULL) {
        double w = 0.0, h = 0.0;
        if (sscanf(stage_size, "%lfx%lf", &w, &h) == 2 && w > 0 && h > 0) {
            project->stage_w = w;
            project->stage_h = h;
        }
    }
    const hj_value *targets = hj_get(root, "targets");
    int count = hj_count(targets);
    if (count <= 0) {
        set_err(err, errlen, "project has no targets", NULL, NULL);
        return -1;
    }
    project->targets = (host_target_def *)calloc((size_t)count, sizeof(host_target_def));
    if (project->targets == NULL) {
        return -1;
    }
    int made = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *target = hj_at(targets, i);
        if (target == NULL || target->kind != HJ_OBJ) {
            continue;
        }
        host_target_def *slot = &project->targets[made];
        copy_str(slot->name, sizeof(slot->name), hj_str(hj_get(target, "name"), ""));
        slot->is_stage = hj_bool(hj_get(target, "isStage"), 0);
        slot->layer = (int)hj_num(hj_get(target, "layerOrder"), (double)made);
        slot->visible = hj_bool(hj_get(target, "visible"), 1);
        slot->x = hj_num(hj_get(target, "x"), 0.0);
        slot->y = hj_num(hj_get(target, "y"), 0.0);
        slot->direction = hj_num(hj_get(target, "direction"), 90.0);
        slot->size = hj_num(hj_get(target, "size"), 100.0);
        slot->volume = hj_num(hj_get(target, "volume"), 100.0);
        slot->current_costume = (int)hj_num(hj_get(target, "currentCostume"), 0.0);
        const char *style = hj_str(hj_get(target, "rotationStyle"), "all around");
        if (strcmp(style, "left-right") == 0) {
            slot->rotation_style = 1;
        } else if (strcmp(style, "don't rotate") == 0 || strcmp(style, "dont rotate") == 0) {
            slot->rotation_style = 2;
        } else {
            slot->rotation_style = 0;
        }
        if (load_costumes(hj_get(target, "costumes"), slot, project) != 0) {
            set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
        if (load_sounds(hj_get(target, "sounds"), slot, project, err, errlen) != 0) {
            set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
        made++;
    }
    project->target_count = made;
    return 0;
}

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
    if (read_file(path, &text, &len, err, errlen) != 0) {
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
        set_err(err, errlen, "%s: no return table", path, NULL);
        return -1;
    }
    int rc = lua_read_target(&c, target, is_stage);
    free(text);
    if (rc != 0) {
        set_err(err, errlen, "%s: out of memory", path, NULL);
        return -1;
    }
    return 0;
}

static int load_project_lua(const char *path, host_project *project, char *err, size_t errlen)
{
    uint8_t *text = NULL;
    size_t len = 0;
    if (read_file(path, &text, &len, err, errlen) != 0) {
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
        if (tok_is_word(&tok, "project") && !saw_project) {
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
                    copy_str(stage->name, sizeof(stage->name), "Stage");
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
        set_err(err, errlen, "%s: no scratch.project table found", path, NULL);
        return -1;
    }
    if (project->target_count == 0) {
        set_err(err, errlen, "%s: scratch.project has no stage or sprites", path, NULL);
        return -1;
    }
    if (project->fps <= 0) {
        project->fps = 30;
    }
    if (project->name[0] == '\0') {
        copy_str(project->name, sizeof(project->name), "project");
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Directory and archive loaders                                              */
/* ------------------------------------------------------------------------- */

static int load_assets_recursive(const char *root, const char *rel, host_project *project,
                                 char *err, size_t errlen)
{
    char dir_path[1024];
    if (rel[0] != '\0') {
        snprintf(dir_path, sizeof(dir_path), "%s/%s", root, rel);
    } else {
        snprintf(dir_path, sizeof(dir_path), "%s", root);
    }
    DIR *dir = opendir(dir_path);
    if (dir == NULL) {
        set_err(err, errlen, "cannot list asset directory %s", dir_path, NULL);
        return -1;
    }
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') {
            continue;
        }
        char child_rel[1024];
        char child_path[1024];
        if (rel[0] != '\0') {
            snprintf(child_rel, sizeof(child_rel), "%s/%s", rel, entry->d_name);
        } else {
            snprintf(child_rel, sizeof(child_rel), "%s", entry->d_name);
        }
        snprintf(child_path, sizeof(child_path), "%s/%s", dir_path, entry->d_name);
        if (dir_exists(child_path)) {
            if (load_assets_recursive(root, child_rel, project, err, errlen) != 0) {
                closedir(dir);
                return -1;
            }
            continue;
        }
        if (asset_extension(entry->d_name) == NULL) {
            continue;
        }
        if (!file_exists(child_path)) {
            continue;
        }
        uint8_t *data = NULL;
        size_t len = 0;
        if (read_file(child_path, &data, &len, err, errlen) != 0) {
            closedir(dir);
            return -1;
        }
        if (asset_add(project, child_rel, data, len) != 0) {
            free(data);
            closedir(dir);
            set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
    }
    closedir(dir);
    return 0;
}

/* Assets live under assets/<target>/, so a costume's `asset` is a path
 * relative to assets/.  A bare file name still resolves, which keeps projects
 * written before the per-target layout loadable. */
static int load_assets_from_dir(const char *assets_dir, host_project *project, char *err, size_t errlen)
{
    return load_assets_recursive(assets_dir, "", project, err, errlen);
}

static int load_from_dir(const char *path, host_project *project, char *err, size_t errlen)
{
    char buffer[1024];
    snprintf(buffer, sizeof(buffer), "%s/assets", path);
    if (!dir_exists(buffer)) {
        set_err(err, errlen, "%s: no assets/ directory next to project.lua", path, NULL);
        return -1;
    }
    if (load_assets_from_dir(buffer, project, err, errlen) != 0) {
        return -1;
    }
    snprintf(buffer, sizeof(buffer), "%s/project.json", path);
    if (file_exists(buffer)) {
        uint8_t *text = NULL;
        size_t len = 0;
        if (read_file(buffer, &text, &len, err, errlen) != 0) {
            return -1;
        }
        hj_value *root = hj_parse((const char *)text, len, err, errlen);
        free(text);
        if (root == NULL) {
            return -1;
        }
        int rc = project_from_json(root, project, err, errlen);
        hj_free(root);
        return rc;
    }
    snprintf(buffer, sizeof(buffer), "%s/project.lua", path);
    if (file_exists(buffer)) {
        if (load_project_lua(buffer, project, err, errlen) != 0) {
            return -1;
        }
        for (int t = 0; t < project->target_count; t++) {
            host_target_def *target = &project->targets[t];
            for (int c = 0; c < target->costume_count; c++) {
                target->costumes[c].asset_index =
                    asset_index_of(project, target->costumes[c].asset);
            }
            for (int s = 0; s < target->sound_count; s++) {
                target->sounds[s].asset_index =
                    asset_index_of(project, target->sounds[s].asset);
            }
        }
        return 0;
    }
    set_err(err, errlen, "%s: nothing to load (no project.lua)", path, NULL);
    return -1;
}

static int project_from_sb3_bytes(const uint8_t *bytes, size_t len, host_project *project,
                                char *err, size_t errlen)
{
    host_zip *zip = host_zip_open_memory(bytes, len, err, errlen);
    if (zip == NULL) {
        return -1;
    }
    uint8_t *json_text = NULL;
    size_t json_len = 0;
    if (host_zip_read_name(zip, "project.json", &json_text, &json_len, err, errlen) != 0) {
        host_zip_close(zip);
        return -1;
    }
    hj_value *root = hj_parse((const char *)json_text, json_len, err, errlen);
    free(json_text);
    if (root == NULL) {
        host_zip_close(zip);
        return -1;
    }
    for (int i = 0; i < host_zip_count(zip); i++) {
        const char *name = host_zip_name(zip, i);
        if (name == NULL || asset_extension(name) == NULL || strchr(name, '/') != NULL) {
            continue;
        }
        uint8_t *data = NULL;
        size_t data_len = 0;
        if (host_zip_read(zip, i, &data, &data_len, err, errlen) != 0) {
            hj_free(root);
            host_zip_close(zip);
            return -1;
        }
        if (asset_add(project, name, data, data_len) != 0) {
            free(data);
            hj_free(root);
            host_zip_close(zip);
            set_err(err, errlen, "out of memory", NULL, NULL);
            return -1;
        }
    }
    int rc = project_from_json(root, project, err, errlen);
    hj_free(root);
    host_zip_close(zip);
    return rc;
}

int host_project_load_sb3_memory(const uint8_t *bytes, size_t len, host_project *out, char *err,
                                 size_t errlen)
{
    memset(out, 0, sizeof(*out));
    copy_str(out->source_path, sizeof(out->source_path), "<embedded>");
    if (project_from_sb3_bytes(bytes, len, out, err, errlen) != 0) {
        host_project_free(out);
        return -1;
    }
    return 0;
}

static int load_from_sb3(const char *path, host_project *project, char *err, size_t errlen)
{
    uint8_t *bytes = NULL;
    size_t len = 0;
    if (read_file(path, &bytes, &len, err, errlen) != 0) {
        return -1;
    }
    int rc = project_from_sb3_bytes(bytes, len, project, err, errlen);
    free(bytes);
    return rc;
}

int host_project_load(const char *path, host_project *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    if (path == NULL) {
        set_err(err, errlen, "no project path", NULL, NULL);
        return -1;
    }
    copy_str(out->source_path, sizeof(out->source_path), path);
    int rc;
    if (dir_exists(path)) {
        rc = load_from_dir(path, out, err, errlen);
    } else if (file_exists(path)) {
        rc = load_from_sb3(path, out, err, errlen);
    } else {
        set_err(err, errlen, "%s: not found", path, NULL);
        return -1;
    }
    if (rc != 0) {
        host_project_free(out);
        return -1;
    }
    return 0;
}

void host_project_free(host_project *project)
{
    if (project == NULL) {
        return;
    }
    for (int i = 0; i < project->target_count; i++) {
        free(project->targets[i].costumes);
        free(project->targets[i].sounds);
    }
    for (int i = 0; i < project->asset_count; i++) {
        free(project->assets[i].data);
    }
    free(project->targets);
    free(project->assets);
    memset(project, 0, sizeof(*project));
}

#include "host_keymap.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <ctype.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "host_json.h"
#include "host_zip.h"

/* Fallback toggle order. The first key the project does not use becomes the
 * toggle; F-keys come first because Scratch projects rarely bind them, then
 * backtick, then the remaining F-keys. */
static const struct {
    int vk;
    const char *scratch;
    const char *label;
} TOGGLE_CANDIDATES[] = {
    { VK_F1, "f1", "F1" },
    { VK_F2, "f2", "F2" },
    { VK_F12, "f12", "F12" },
    { VK_OEM_3, "`", "`" },
    { VK_F3, "f3", "F3" },
    { VK_F4, "f4", "F4" },
    { VK_F5, "f5", "F5" },
    { VK_F6, "f6", "F6" },
    { VK_F7, "f7", "F7" },
    { VK_F8, "f8", "F8" },
    { VK_F9, "f9", "F9" },
    { VK_F10, "f10", "F10" },
    { VK_F11, "f11", "F11" },
};

static void normalize_key(const char *in, char *out, size_t cap)
{
    if (cap == 0) {
        return;
    }
    out[0] = '\0';
    if (in == NULL) {
        return;
    }
    while (*in != '\0' && isspace((unsigned char)*in)) {
        in++;
    }
    size_t len = strlen(in);
    while (len > 0 && isspace((unsigned char)in[len - 1])) {
        len--;
    }
    size_t n = 0;
    for (size_t i = 0; i < len && n + 1 < cap; i++) {
        out[n++] = (char)tolower((unsigned char)in[i]);
    }
    out[n] = '\0';
    const char *replacement = NULL;
    if (strcmp(out, " ") == 0 || strcmp(out, "spacebar") == 0 || strcmp(out, "space") == 0) {
        replacement = "space";
    } else if (strcmp(out, "arrowup") == 0 || strcmp(out, "up") == 0) {
        replacement = "up arrow";
    } else if (strcmp(out, "arrowdown") == 0 || strcmp(out, "down") == 0) {
        replacement = "down arrow";
    } else if (strcmp(out, "arrowleft") == 0 || strcmp(out, "left") == 0) {
        replacement = "left arrow";
    } else if (strcmp(out, "arrowright") == 0 || strcmp(out, "right") == 0) {
        replacement = "right arrow";
    } else if (strcmp(out, "return") == 0) {
        replacement = "enter";
    } else if (strcmp(out, "backtick") == 0 || strcmp(out, "grave") == 0) {
        replacement = "`";
    }
    if (replacement != NULL) {
        snprintf(out, cap, "%s", replacement);
    }
}

void host_keymap_init(host_keymap *keymap)
{
    if (keymap == NULL) {
        return;
    }
    memset(keymap, 0, sizeof(*keymap));
    host_keymap_choose_toggle(keymap);
}

void host_keymap_add_key(host_keymap *keymap, const char *scratch_key)
{
    if (keymap == NULL || scratch_key == NULL) {
        return;
    }
    char normalized[HOST_KEYMAP_KEY_LEN];
    normalize_key(scratch_key, normalized, sizeof(normalized));
    if (normalized[0] == '\0') {
        return;
    }
    if (strcmp(normalized, "any") == 0) {
        keymap->uses_any_key = 1;
        return;
    }
    for (int i = 0; i < keymap->key_count; i++) {
        if (strcmp(keymap->keys[i], normalized) == 0) {
            return;
        }
    }
    if (keymap->key_count < HOST_KEYMAP_MAX_KEYS) {
        snprintf(keymap->keys[keymap->key_count], HOST_KEYMAP_KEY_LEN, "%s", normalized);
        keymap->key_count++;
    }
}

int host_keymap_project_uses(const host_keymap *keymap, const char *scratch_key)
{
    if (keymap == NULL || scratch_key == NULL) {
        return 0;
    }
    if (keymap->uses_any_key) {
        return 1;
    }
    char normalized[HOST_KEYMAP_KEY_LEN];
    normalize_key(scratch_key, normalized, sizeof(normalized));
    for (int i = 0; i < keymap->key_count; i++) {
        if (strcmp(keymap->keys[i], normalized) == 0) {
            return 1;
        }
    }
    return 0;
}

void host_keymap_choose_toggle(host_keymap *keymap)
{
    if (keymap == NULL) {
        return;
    }
    for (size_t i = 0; i < sizeof(TOGGLE_CANDIDATES) / sizeof(TOGGLE_CANDIDATES[0]); i++) {
        if (!host_keymap_project_uses(keymap, TOGGLE_CANDIDATES[i].scratch)) {
            keymap->toggle_vk = TOGGLE_CANDIDATES[i].vk;
            keymap->toggle_ctrl = 0;
            snprintf(keymap->toggle_label, sizeof(keymap->toggle_label), "%s",
                     TOGGLE_CANDIDATES[i].label);
            return;
        }
    }
    /* The project uses every fallback key: make the chord unambiguous. */
    keymap->toggle_vk = VK_F1;
    keymap->toggle_ctrl = 1;
    snprintf(keymap->toggle_label, sizeof(keymap->toggle_label), "Ctrl+F1");
}

/* ------------------------------------------------------------------------- */
/* project.json scanner                                                      */
/* ------------------------------------------------------------------------- */

static void scan_key_field(const hj_value *field, host_keymap *keymap)
{
    if (field == NULL) {
        return;
    }
    if (field->kind == HJ_ARR) {
        const hj_value *value = hj_at(field, 0);
        if (value != NULL && value->kind == HJ_STR) {
            host_keymap_add_key(keymap, value->str);
        }
    } else if (field->kind == HJ_STR) {
        host_keymap_add_key(keymap, field->str);
    }
}

static void scan_block_key(const hj_value *block, const hj_value *blocks, host_keymap *keymap);

static void scan_key_input(const hj_value *input, const hj_value *blocks, host_keymap *keymap)
{
    if (input == NULL) {
        return;
    }
    if (input->kind == HJ_STR) {
        const hj_value *block = hj_get(blocks, input->str);
        if (block != NULL) {
            scan_block_key(block, blocks, keymap);
        } else {
            host_keymap_add_key(keymap, input->str);
        }
        return;
    }
    if (input->kind != HJ_ARR) {
        return;
    }
    for (int i = 0; i < hj_count(input); i++) {
        const hj_value *item = hj_at(input, i);
        if (item == NULL) {
            continue;
        }
        if (item->kind == HJ_STR) {
            const hj_value *block = hj_get(blocks, item->str);
            if (block != NULL) {
                scan_block_key(block, blocks, keymap);
            }
        } else if (item->kind == HJ_ARR) {
            const hj_value *value = hj_at(item, 1);
            if (value != NULL && value->kind == HJ_STR) {
                host_keymap_add_key(keymap, value->str);
            }
        }
    }
}

static void scan_block_key(const hj_value *block, const hj_value *blocks, host_keymap *keymap)
{
    if (block == NULL || block->kind != HJ_OBJ) {
        return;
    }
    const char *opcode = hj_str(hj_get(block, "opcode"), "");
    if (strcmp(opcode, "event_whenkeypressed") == 0 ||
        strcmp(opcode, "sensing_keyoptions") == 0) {
        scan_key_field(hj_get(hj_get(block, "fields"), "KEY_OPTION"), keymap);
    } else if (strcmp(opcode, "sensing_keypressed") == 0) {
        scan_key_input(hj_get(hj_get(block, "inputs"), "KEY_OPTION"), blocks, keymap);
    }
}

void host_keymap_scan_project_json_text(const char *text, size_t len, host_keymap *keymap)
{
    if (text == NULL || keymap == NULL) {
        return;
    }
    char err[128] = {0};
    hj_value *root = hj_parse(text, len, err, sizeof(err));
    if (root == NULL) {
        return;
    }
    const hj_value *targets = hj_get(root, "targets");
    int target_count = hj_count(targets);
    for (int i = 0; i < target_count; i++) {
        const hj_value *target = hj_at(targets, i);
        const hj_value *blocks = hj_get(target, "blocks");
        if (blocks == NULL) {
            continue;
        }
        if (blocks->kind == HJ_OBJ) {
            for (int b = 0; b < blocks->count; b++) {
                scan_block_key(blocks->items[b], blocks, keymap);
            }
        } else if (blocks->kind == HJ_ARR) {
            for (int b = 0; b < blocks->count; b++) {
                scan_block_key(hj_at(blocks, b), blocks, keymap);
            }
        }
    }
    hj_free(root);
}

/* ------------------------------------------------------------------------- */
/* Decompiled Lua scanner                                                    */
/* ------------------------------------------------------------------------- */

static int ident_start(unsigned char c)
{
    return isalpha(c) || c == '_';
}

static int ident_char(unsigned char c)
{
    return isalnum(c) || c == '_';
}

/* Skip whitespace, line comments and long comments. */
static const char *skip_space_comments(const char *p, const char *end)
{
    while (p < end) {
        if (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
            p++;
            continue;
        }
        if (p + 1 < end && p[0] == '-' && p[1] == '-') {
            p += 2;
            const char *q = p;
            int eq = 0;
            if (q < end && *q == '[') {
                q++;
                while (q < end && *q == '=') {
                    eq++;
                    q++;
                }
                if (q < end && *q == '[') {
                    q++;
                    while (q < end) {
                        if (*q == ']') {
                            const char *r = q + 1;
                            int n = 0;
                            while (r < end && *r == '=' && n < eq) {
                                r++;
                                n++;
                            }
                            if (n == eq && r < end && *r == ']') {
                                q = r + 1;
                                break;
                            }
                        }
                        q++;
                    }
                    p = q;
                    continue;
                }
            }
            while (p < end && *p != '\n') {
                p++;
            }
            continue;
        }
        break;
    }
    return p;
}

/* Parse a quoted Lua string at p. Returns the position after the closing
 * quote, or NULL when p does not hold a complete quoted string. */
static const char *parse_quoted(const char *p, const char *end, char *out, size_t cap)
{
    if (p >= end || (*p != '"' && *p != '\'')) {
        return NULL;
    }
    char quote = *p++;
    size_t n = 0;
    while (p < end && *p != quote) {
        char c = *p++;
        if (c == '\\' && p < end) {
            char escaped = *p++;
            switch (escaped) {
            case 'n': c = '\n'; break;
            case 't': c = '\t'; break;
            case 'r': c = '\r'; break;
            case '\\': c = '\\'; break;
            case '"': c = '"'; break;
            case '\'': c = '\''; break;
            default: c = escaped; break;
            }
        }
        if (n + 1 < cap) {
            out[n++] = c;
        }
    }
    if (p >= end) {
        return NULL;
    }
    p++;
    out[n] = '\0';
    return p;
}

static const char *skip_long_bracket(const char *p, const char *end)
{
    if (p >= end || *p != '[') {
        return NULL;
    }
    const char *q = p + 1;
    int eq = 0;
    while (q < end && *q == '=') {
        eq++;
        q++;
    }
    if (q >= end || *q != '[') {
        return NULL;
    }
    q++;
    while (q < end) {
        if (*q == ']') {
            const char *r = q + 1;
            int n = 0;
            while (r < end && *r == '=' && n < eq) {
                r++;
                n++;
            }
            if (n == eq && r < end && *r == ']') {
                return r + 1;
            }
        }
        q++;
    }
    return end;
}

void host_keymap_scan_lua_text(const char *text, size_t len, host_keymap *keymap)
{
    if (text == NULL || keymap == NULL) {
        return;
    }
    const char *p = text;
    const char *end = text + len;
    while (p < end) {
        const char *skipped = skip_space_comments(p, end);
        if (skipped != p) {
            p = skipped;
            continue;
        }
        if (*p == '"' || *p == '\'') {
            char scratch[8];
            const char *after = parse_quoted(p, end, scratch, sizeof(scratch));
            p = after != NULL ? after : p + 1;
            continue;
        }
        if (*p == '[') {
            const char *after = skip_long_bracket(p, end);
            if (after != NULL) {
                p = after;
                continue;
            }
        }
        if (ident_start((unsigned char)*p)) {
            const char *start = p;
            while (p < end && ident_char((unsigned char)*p)) {
                p++;
            }
            size_t id_len = (size_t)(p - start);
            int is_hat = id_len == 16 && memcmp(start, "when_key_pressed", 16) == 0;
            int is_sense = id_len == 11 && memcmp(start, "key_pressed", 11) == 0;
            int is_when = id_len == 4 && memcmp(start, "when", 4) == 0;
            if (is_when) {
                const char *r = skip_space_comments(p, end);
                if (r < end && *r == '=') {
                    r = skip_space_comments(r + 1, end);
                    char when[32];
                    const char *after = parse_quoted(r, end, when, sizeof(when));
                    if (after != NULL && strcmp(when, "key_pressed") == 0) {
                        const char *q = after;
                        while (q < end) {
                            q = skip_space_comments(q, end);
                            if (q >= end || *q == '}') {
                                break;
                            }
                            if (ident_start((unsigned char)*q)) {
                                const char *id_start = q;
                                while (q < end && ident_char((unsigned char)*q)) {
                                    q++;
                                }
                                size_t n = (size_t)(q - id_start);
                                if (n == 3 && memcmp(id_start, "run", 3) == 0) {
                                    break;
                                }
                                if (n == 3 && memcmp(id_start, "key", 3) == 0) {
                                    const char *e = skip_space_comments(q, end);
                                    if (e < end && *e == '=') {
                                        e = skip_space_comments(e + 1, end);
                                        char key[64];
                                        if (parse_quoted(e, end, key, sizeof(key)) != NULL) {
                                            host_keymap_add_key(keymap, key);
                                        }
                                    }
                                }
                                continue;
                            }
                            q++;
                        }
                        p = after;
                        continue;
                    }
                }
            }
            if (is_hat || is_sense) {
                const char *r = skip_space_comments(p, end);
                if (r < end && *r == '(') {
                    r = skip_space_comments(r + 1, end);
                    char key[64];
                    const char *after = parse_quoted(r, end, key, sizeof(key));
                    if (after != NULL) {
                        host_keymap_add_key(keymap, key);
                        p = after;
                        continue;
                    }
                }
            }
            if (id_len == 4 && memcmp(start, "when", 4) == 0) {
                const char *r = skip_space_comments(p, end);
                if (r < end && *r == '=') {
                    r = skip_space_comments(r + 1, end);
                    char event[64];
                    const char *after = parse_quoted(r, end, event, sizeof(event));
                    if (after != NULL && strcmp(event, "key_pressed") == 0) {
                        const char *q = after;
                        int depth = 0;
                        while (q < end) {
                            q = skip_space_comments(q, end);
                            if (q >= end) {
                                break;
                            }
                            if (*q == '{') {
                                depth++;
                                q++;
                                continue;
                            }
                            if (*q == '}') {
                                if (depth == 0) {
                                    break;
                                }
                                depth--;
                                q++;
                                continue;
                            }
                            if (*q == '"' || *q == '\'') {
                                char scratch[8];
                                const char *qa = parse_quoted(q, end, scratch, sizeof(scratch));
                                q = qa != NULL ? qa : q + 1;
                                continue;
                            }
                            if (ident_start((unsigned char)*q)) {
                                const char *ks = q;
                                while (q < end && ident_char((unsigned char)*q)) {
                                    q++;
                                }
                                size_t kl = (size_t)(q - ks);
                                if (kl == 3 && memcmp(ks, "key", 3) == 0) {
                                    const char *r2 = skip_space_comments(q, end);
                                    if (r2 < end && *r2 == '=') {
                                        r2 = skip_space_comments(r2 + 1, end);
                                        char key[64];
                                        const char *ka = parse_quoted(r2, end, key, sizeof(key));
                                        if (ka != NULL) {
                                            host_keymap_add_key(keymap, key);
                                            q = ka;
                                            break;
                                        }
                                    }
                                }
                                continue;
                            }
                            q++;
                        }
                        p = after;
                        continue;
                    }
                }
            }
            continue;
        }
        p++;
    }
}

/* ------------------------------------------------------------------------- */
/* Project loading                                                           */
/* ------------------------------------------------------------------------- */

static int dir_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) != 0;
}

static int file_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && (st.st_mode & S_IFDIR) == 0;
}

static uint8_t *read_file(const char *path, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return NULL;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        return NULL;
    }
    long size = ftell(file);
    if (size < 0) {
        fclose(file);
        return NULL;
    }
    rewind(file);
    uint8_t *data = (uint8_t *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        return NULL;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    if (got != (size_t)size) {
        free(data);
        return NULL;
    }
    data[size] = 0;
    if (out_len != NULL) {
        *out_len = (size_t)size;
    }
    return data;
}

static int has_lua_suffix(const char *name)
{
    size_t n = strlen(name);
    if (n < 4) {
        return 0;
    }
    const char *s = name + n - 4;
    return s[0] == '.' && tolower((unsigned char)s[1]) == 'l' &&
           tolower((unsigned char)s[2]) == 'u' && tolower((unsigned char)s[3]) == 'a';
}

static void scan_directory(const char *dir, host_keymap *keymap, int depth)
{
    if (depth > 6) {
        return;
    }
    DIR *handle = opendir(dir);
    if (handle == NULL) {
        return;
    }
    struct dirent *entry;
    while ((entry = readdir(handle)) != NULL) {
        if (entry->d_name[0] == '.') {
            continue;
        }
        char path[1200];
        snprintf(path, sizeof(path), "%s/%s", dir, entry->d_name);
        if (dir_exists(path)) {
            if (strcmp(entry->d_name, "stdlib") == 0 || strcmp(entry->d_name, "assets") == 0 ||
                strcmp(entry->d_name, "data") == 0) {
                continue;
            }
            scan_directory(path, keymap, depth + 1);
        } else if (has_lua_suffix(entry->d_name)) {
            if (strcmp(entry->d_name, "main.lua") == 0) {
                continue;
            }
            size_t len = 0;
            uint8_t *text = read_file(path, &len);
            if (text != NULL) {
                host_keymap_scan_lua_text((const char *)text, len, keymap);
                free(text);
            }
        }
    }
    closedir(handle);
}

int host_keymap_scan_sb3_memory(const uint8_t *bytes, size_t len, host_keymap *keymap)
{
    host_keymap_init(keymap);
    if (bytes == NULL || len == 0) {
        return -1;
    }
    char err[128] = {0};
    host_zip *zip = host_zip_open_memory(bytes, len, err, sizeof(err));
    if (zip == NULL) {
        host_keymap_choose_toggle(keymap);
        return -1;
    }
    uint8_t *json = NULL;
    size_t json_len = 0;
    int rc = 0;
    if (host_zip_read_name(zip, "project.json", &json, &json_len, err, sizeof(err)) == 0) {
        host_keymap_scan_project_json_text((const char *)json, json_len, keymap);
        free(json);
    } else {
        rc = -1;
    }
    host_zip_close(zip);
    host_keymap_choose_toggle(keymap);
    return rc;
}

int host_keymap_load(const host_project *project, host_keymap *keymap)
{
    host_keymap_init(keymap);
    if (project == NULL || project->source_path[0] == '\0') {
        return -1;
    }
    const char *path = project->source_path;
    int rc = 0;
    if (dir_exists(path)) {
        char json_path[1200];
        snprintf(json_path, sizeof(json_path), "%s/project.json", path);
        if (file_exists(json_path)) {
            size_t len = 0;
            uint8_t *text = read_file(json_path, &len);
            if (text != NULL) {
                host_keymap_scan_project_json_text((const char *)text, len, keymap);
                free(text);
            } else {
                rc = -1;
            }
        } else {
            scan_directory(path, keymap, 0);
        }
    } else if (file_exists(path)) {
        size_t len = 0;
        uint8_t *bytes = read_file(path, &len);
        if (bytes != NULL) {
            rc = host_keymap_scan_sb3_memory(bytes, len, keymap);
            free(bytes);
        } else {
            rc = -1;
        }
    } else {
        rc = -1;
    }
    host_keymap_choose_toggle(keymap);
    return rc;
}

int host_keymap_describe_keys(const host_keymap *keymap, char *buffer, size_t buflen)
{
    if (buffer == NULL || buflen == 0) {
        return 0;
    }
    buffer[0] = '\0';
    if (keymap == NULL) {
        snprintf(buffer, buflen, "none");
        return (int)strlen(buffer);
    }
    size_t used = 0;
    if (keymap->uses_any_key) {
        used += (size_t)snprintf(buffer + used, buflen - used, "any key (all keys)");
    }
    for (int i = 0; i < keymap->key_count; i++) {
        const char *sep = used > 0 ? ", " : "";
        size_t need = strlen(sep) + strlen(keymap->keys[i]);
        if (used + need + 4 >= buflen) {
            if (used + 4 < buflen) {
                snprintf(buffer + used, buflen - used, "...");
            }
            break;
        }
        used += (size_t)snprintf(buffer + used, buflen - used, "%s%s", sep, keymap->keys[i]);
    }
    if (used == 0) {
        snprintf(buffer, buflen, "none");
    }
    return (int)strlen(buffer);
}

/* ------------------------------------------------------------------------- */
/* Input routing                                                             */
/* ------------------------------------------------------------------------- */

static int ctrl_held(const host_window_events *events)
{
    return events->key_down[VK_CONTROL] || events->key_down[VK_LCONTROL] ||
           events->key_down[VK_RCONTROL];
}

static int toggle_pressed(const host_keymap *keymap, const host_window_events *raw)
{
    if (keymap == NULL || keymap->toggle_vk <= 0 || keymap->toggle_vk >= 256) {
        return 0;
    }
    if (!raw->key_pressed[keymap->toggle_vk]) {
        return 0;
    }
    if (keymap->toggle_ctrl && !ctrl_held(raw)) {
        return 0;
    }
    return 1;
}

int host_keymap_route(const host_keymap *keymap, int debug_layer,
                      const host_window_events *raw, host_debug_actions *actions,
                      host_window_events *project_events)
{
    memset(actions, 0, sizeof(*actions));
    *project_events = *raw;
    if (keymap == NULL) {
        return debug_layer ? 1 : 0;
    }
    int toggle = toggle_pressed(keymap, raw);
    if (!debug_layer) {
        if (toggle) {
            actions->toggle_layer = 1;
            memset(project_events->key_pressed, 0, sizeof(project_events->key_pressed));
            memset(project_events->key_down, 0, sizeof(project_events->key_down));
            return 1;
        }
        return 0;
    }
    /* Modal debug layer: the host consumes every key. */
    memset(project_events->key_pressed, 0, sizeof(project_events->key_pressed));
    memset(project_events->key_down, 0, sizeof(project_events->key_down));
    if (raw->key_pressed[VK_ESCAPE]) {
        actions->escape = 1;
        return 0;
    }
    if (toggle) {
        actions->toggle_layer = 1;
        return 0;
    }
    if (raw->key_pressed[VK_SPACE]) {
        actions->pause = 1;
    }
    if (raw->key_pressed['N'] || raw->key_pressed[VK_RIGHT]) {
        actions->step = 1;
    }
    if (raw->key_pressed['1']) {
        actions->speed = 1;
    }
    if (raw->key_pressed['2']) {
        actions->speed = 2;
    }
    if (raw->key_pressed['3']) {
        actions->speed = 3;
    }
    if (raw->key_pressed['4']) {
        actions->speed = 4;
    }
    if (raw->key_pressed['R']) {
        actions->restart = 1;
    }
    if (raw->key_pressed['O']) {
        actions->overlay = 1;
    }
    if (raw->key_pressed['I']) {
        actions->inspector = 1;
    }
    if (raw->key_pressed['T']) {
        actions->threads = 1;
    }
    if (raw->key_pressed['H'] || raw->key_pressed[VK_F1]) {
        actions->help = 1;
    }
    if (raw->key_pressed['B']) {
        actions->breakpoint = 1;
    }
    if (raw->key_pressed['V']) {
        actions->watch = 1;
    }
    if (raw->key_pressed['L']) {
        actions->clear_log = 1;
    }
    if (raw->key_pressed[VK_TAB]) {
        actions->next_target = 1;
    }
    return 1;
}

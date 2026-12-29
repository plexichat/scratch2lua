#include "tw_config.h"

#define WIN32_LEAN_AND_MEAN
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include "host_posix.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "tw_username.h"

/* ------------------------------------------------------------------------- */
/* Settings file                                                             */
/* ------------------------------------------------------------------------- */

int tw_config_load(tw_settings *settings, const char *path, char *err, size_t errlen)
{
    return tw_settings_load(settings, path, err, errlen);
}

/* ------------------------------------------------------------------------- */
/* Command line                                                              */
/* ------------------------------------------------------------------------- */

static int parse_int_strict(const char *text, int *out)
{
    if (text == NULL || text[0] == '\0') {
        return -1;
    }
    char *end = NULL;
    long value = strtol(text, &end, 10);
    if (end == text || *end != '\0') {
        return -1;
    }
    if (value < -2147483647L || value > 2147483647L) {
        return -1;
    }
    *out = (int)value;
    return 0;
}

static int parse_stage(const char *text, int *width, int *height)
{
    char *end = NULL;
    long w = strtol(text, &end, 10);
    if (end == text || (*end != 'x' && *end != 'X')) {
        return -1;
    }
    const char *rest = end + 1;
    long h = strtol(rest, &end, 10);
    if (end == rest || *end != '\0') {
        return -1;
    }
    if (w < -2147483647L || w > 2147483647L || h < -2147483647L || h > 2147483647L) {
        return -1;
    }
    *width = (int)w;
    *height = (int)h;
    return 0;
}

/* Take the value that follows option `index`, advancing it. */
static int take_value(int argc, char **argv, int *index, const char *option, const char **value,
                      char *err, size_t errlen)
{
    if (*index + 1 >= argc) {
        snprintf(err, errlen, "%s needs a value", option);
        return -1;
    }
    *index += 1;
    *value = argv[*index];
    return 0;
}

static int apply_set(tw_settings *settings, const char *text, char *err, size_t errlen)
{
    const char *equals = strchr(text, '=');
    if (equals == NULL) {
        snprintf(err, errlen, "--set needs key=value, got \"%s\"", text);
        return -1;
    }
    size_t key_len = (size_t)(equals - text);
    if (key_len == 0 || key_len >= 64) {
        snprintf(err, errlen, "--set has an empty or over-long key in \"%s\"", text);
        return -1;
    }
    char key[64];
    memcpy(key, text, key_len);
    key[key_len] = '\0';
    if (tw_settings_set(settings, key, equals + 1) != 0) {
        snprintf(err, errlen, "--set: unknown key \"%s\"", key);
        return -1;
    }
    return 0;
}

int tw_config_apply_cli(tw_settings *settings, int argc, char **argv, int *consumed, char *err,
                        size_t errlen)
{
    int used = 0;
    if (consumed != NULL) {
        *consumed = 0;
    }
    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        const char *value = NULL;
        if (strcmp(arg, "--config") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            if (tw_config_load(settings, value, err, errlen) != 0) {
                return -1;
            }
            used += 2;
        } else if (strcmp(arg, "--set") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            if (apply_set(settings, value, err, errlen) != 0) {
                return -1;
            }
            used += 2;
        } else if (strcmp(arg, "--username") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            snprintf(settings->username_template, sizeof(settings->username_template), "%s", value);
            used += 2;
        } else if (strcmp(arg, "--fps") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            if (parse_int_strict(value, &settings->fps) != 0) {
                snprintf(err, errlen, "--fps needs a number, got \"%s\"", value);
                return -1;
            }
            used += 2;
        } else if (strcmp(arg, "--max-clones") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            if (parse_int_strict(value, &settings->max_clones) != 0) {
                snprintf(err, errlen, "--max-clones needs a number, got \"%s\"", value);
                return -1;
            }
            used += 2;
        } else if (strcmp(arg, "--stage") == 0) {
            if (take_value(argc, argv, &i, arg, &value, err, errlen) != 0) {
                return -1;
            }
            if (parse_stage(value, &settings->stage_width, &settings->stage_height) != 0) {
                snprintf(err, errlen, "--stage needs WxH, got \"%s\"", value);
                return -1;
            }
            used += 2;
        } else if (strcmp(arg, "--turbo") == 0) {
            settings->turbo = 1;
            used += 1;
        } else if (strcmp(arg, "--no-turbo") == 0) {
            settings->turbo = 0;
            used += 1;
        } else if (strcmp(arg, "--interpolation") == 0) {
            settings->interpolation = 1;
            used += 1;
        } else if (strcmp(arg, "--no-interpolation") == 0) {
            settings->interpolation = 0;
            used += 1;
        } else if (strcmp(arg, "--fencing") == 0) {
            settings->fencing = 1;
            used += 1;
        } else if (strcmp(arg, "--no-fencing") == 0) {
            settings->fencing = 0;
            used += 1;
        } else if (strcmp(arg, "--misc-limits") == 0) {
            settings->misc_limits = 1;
            used += 1;
        } else if (strcmp(arg, "--no-misc-limits") == 0) {
            settings->misc_limits = 0;
            used += 1;
        } else if (strcmp(arg, "--work-time") == 0) {
            settings->work_time = 1;
            used += 1;
        } else if (strcmp(arg, "--no-work-time") == 0) {
            settings->work_time = 0;
            used += 1;
        } else if (strcmp(arg, "--pointerlock") == 0) {
            settings->pointer_lock = 1;
            used += 1;
        } else if (strcmp(arg, "--debug") == 0) {
            settings->debug = 1;
            used += 1;
        } else if (strcmp(arg, "--no-debug") == 0) {
            settings->debug = 0;
            used += 1;
        }
    }
    if (consumed != NULL) {
        *consumed = used;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Embedded defaults                                                         */
/* ------------------------------------------------------------------------- */

typedef struct writer {
    char *buffer;
    size_t cap;
    size_t used;
    int overflow;
} writer;

static void w_raw(writer *w, const char *text, size_t len)
{
    if (w->overflow) {
        return;
    }
    if (w->used + len + 1 > w->cap) {
        w->overflow = 1;
        return;
    }
    memcpy(w->buffer + w->used, text, len);
    w->used += len;
    w->buffer[w->used] = '\0';
}

static void w_text(writer *w, const char *text)
{
    w_raw(w, text, strlen(text));
}

static void w_int(writer *w, int value)
{
    char text[16];
    int len = snprintf(text, sizeof(text), "%d", value);
    w_raw(w, text, (size_t)len);
}

static void w_bool(writer *w, int value)
{
    w_text(w, value ? "true" : "false");
}

static void w_json_string(writer *w, const char *text)
{
    w_raw(w, "\"", 1);
    for (const unsigned char *p = (const unsigned char *)text; *p != '\0'; p++) {
        switch (*p) {
        case '"':
            w_raw(w, "\\\"", 2);
            break;
        case '\\':
            w_raw(w, "\\\\", 2);
            break;
        case '\b':
            w_raw(w, "\\b", 2);
            break;
        case '\f':
            w_raw(w, "\\f", 2);
            break;
        case '\n':
            w_raw(w, "\\n", 2);
            break;
        case '\r':
            w_raw(w, "\\r", 2);
            break;
        case '\t':
            w_raw(w, "\\t", 2);
            break;
        default:
            if (*p < 0x20) {
                char escape[8];
                int len = snprintf(escape, sizeof(escape), "\\u%04x", *p);
                w_raw(w, escape, (size_t)len);
            } else {
                w_raw(w, (const char *)p, 1);
            }
            break;
        }
    }
    w_raw(w, "\"", 1);
}

int tw_config_embed(const tw_settings *settings, char *buffer, size_t buflen)
{
    if (buffer == NULL || buflen == 0) {
        return -1;
    }
    buffer[0] = '\0';
    writer w = {buffer, buflen, 0, 0};
    w_text(&w, TW_CONFIG_MAGIC);
    w_text(&w, "{\"username\":");
    w_json_string(&w, settings->username_template);
    w_text(&w, ",\"framerate\":");
    w_int(&w, settings->fps);
    w_text(&w, ",\"turbo\":");
    w_bool(&w, settings->turbo);
    w_text(&w, ",\"interpolation\":");
    w_bool(&w, settings->interpolation);
    w_text(&w, ",\"fencing\":");
    w_bool(&w, settings->fencing);
    w_text(&w, ",\"miscLimits\":");
    w_bool(&w, settings->misc_limits);
    w_text(&w, ",\"maxClones\":");
    w_int(&w, settings->max_clones);
    w_text(&w, ",\"stageWidth\":");
    w_int(&w, settings->stage_width);
    w_text(&w, ",\"stageHeight\":");
    w_int(&w, settings->stage_height);
    w_text(&w, ",\"pointerlock\":");
    w_bool(&w, settings->pointer_lock);
    w_text(&w, ",\"debug\":");
    w_bool(&w, settings->debug);
    w_text(&w, ",\"highQualityPen\":");
    w_bool(&w, settings->high_quality_pen);
    w_text(&w, ",\"warpTimer\":");
    w_bool(&w, settings->warp_timer);
    w_text(&w, ",\"workTime\":");
    w_bool(&w, settings->work_time);
    w_text(&w, "}\n");
    if (w.overflow) {
        buffer[0] = '\0';
        return -1;
    }
    return (int)w.used;
}

int tw_config_embed_file(const tw_settings *settings, const char *path, char *err, size_t errlen)
{
    char blob[1024];
    int len = tw_config_embed(settings, blob, sizeof(blob));
    if (len < 0) {
        snprintf(err, errlen, "settings blob does not fit in %zu bytes", sizeof(blob));
        return -1;
    }
    FILE *file = fopen(path, "wb");
    if (file == NULL) {
        snprintf(err, errlen, "cannot write %s", path);
        return -1;
    }
    if (fwrite(blob, 1, (size_t)len, file) != (size_t)len) {
        fclose(file);
        snprintf(err, errlen, "short write on %s", path);
        return -1;
    }
    fclose(file);
    return 0;
}

/* Read the last min(size, TW_CONFIG_SCAN) bytes of `path`. */
static int read_tail(const char *path, char **out, size_t *out_len, char *err, size_t errlen)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        snprintf(err, errlen, "cannot read %s", path);
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        snprintf(err, errlen, "cannot read %s", path);
        return -1;
    }
    long size = ftell(file);
    if (size < 0) {
        fclose(file);
        snprintf(err, errlen, "cannot read %s", path);
        return -1;
    }
    size_t window = (size_t)size < TW_CONFIG_SCAN ? (size_t)size : TW_CONFIG_SCAN;
    if (window == 0) {
        fclose(file);
        *out = NULL;
        *out_len = 0;
        return 0;
    }
    char *data = (char *)malloc(window + 1);
    if (data == NULL) {
        fclose(file);
        snprintf(err, errlen, "out of memory");
        return -1;
    }
    if (fseek(file, size - (long)window, SEEK_SET) != 0 ||
        fread(data, 1, window, file) != window) {
        fclose(file);
        free(data);
        snprintf(err, errlen, "cannot read %s", path);
        return -1;
    }
    fclose(file);
    data[window] = '\0';
    *out = data;
    *out_len = window;
    return 0;
}

static const char *find_last(const char *haystack, size_t haylen, const char *needle,
                             size_t needle_len)
{
    if (haylen < needle_len) {
        return NULL;
    }
    for (size_t i = haylen - needle_len + 1; i-- > 0;) {
        if (memcmp(haystack + i, needle, needle_len) == 0) {
            return haystack + i;
        }
    }
    return NULL;
}

int tw_config_load_embedded(tw_settings *settings, const char *path, char *err, size_t errlen)
{
    char self[MAX_PATH];
    if (path == NULL) {
#if defined(_WIN32)
        DWORD got = GetModuleFileNameA(NULL, self, MAX_PATH);
        if (got == 0 || got >= MAX_PATH) {
#else
        if (host_self_path(self, sizeof(self)) != 0) {
#endif
            snprintf(err, errlen, "cannot locate the running executable");
            return -1;
        }
        path = self;
    }
    char *tail = NULL;
    size_t tail_len = 0;
    if (read_tail(path, &tail, &tail_len, err, errlen) != 0) {
        return -1;
    }
    const char *magic = find_last(tail, tail_len, TW_CONFIG_MAGIC, TW_CONFIG_MAGIC_LEN);
    if (magic == NULL) {
        free(tail);
        return 0;
    }
    const char *json = magic + TW_CONFIG_MAGIC_LEN;
    size_t rest = tail_len - (size_t)(json - tail);
    const char *newline = (const char *)memchr(json, '\n', rest);
    size_t json_len = newline != NULL ? (size_t)(newline - json) : rest;
    hj_value *root = hj_parse(json, json_len, err, errlen);
    free(tail);
    if (root == NULL) {
        return -1;
    }
    if (root->kind != HJ_OBJ) {
        hj_free(root);
        snprintf(err, errlen, "embedded config is not a JSON object");
        return -1;
    }
    for (int i = 0; i < root->count; i++) {
        char scalar[128];
        const char *text = hj_scalar_text(root->items[i], scalar, sizeof(scalar));
        /* Unknown keys are ignored so a newer packager can add options. */
        tw_settings_set(settings, root->keys[i], text);
    }
    hj_free(root);
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Finalize                                                                  */
/* ------------------------------------------------------------------------- */

void tw_config_finalize(tw_settings *settings)
{
    char template_copy[sizeof(settings->username_template)];
    tw_settings_validate(settings);
    /* tw_settings_validate truncates with snprintf, which can split a UTF-8
     * sequence; repair the cut, then resolve. */
    tw_username_copy(settings->username_template, template_copy, sizeof(template_copy));
    snprintf(settings->username_template, sizeof(settings->username_template), "%s", template_copy);
    tw_username_resolve(settings->username_template, settings->username, sizeof(settings->username));
}

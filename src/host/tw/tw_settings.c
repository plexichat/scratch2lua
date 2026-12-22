#include "tw_settings.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"

/* TurboWarp's packager defaults (TurboWarp/packager src/packager/packager.js
 * Packager.DEFAULT_OPTIONS). */
void tw_settings_defaults(tw_settings *settings)
{
    memset(settings, 0, sizeof(*settings));
    snprintf(settings->username_template, sizeof(settings->username_template), "player####");
    snprintf(settings->username, sizeof(settings->username), "player####");
    settings->fps = 30;
    settings->turbo = 0;
    settings->interpolation = 0;
    settings->fencing = 1;
    settings->misc_limits = 1;
    settings->max_clones = 300;
    settings->stage_width = 480;
    settings->stage_height = 360;
    settings->work_time = 0;
    settings->pointer_lock = 0;
    /* The debugger is a host UI feature, not a project setting: off by
     * default like the rest of the host UI, on with --debug or a settings
     * file. */
    settings->debug = 0;
    settings->high_quality_pen = 0;
    settings->warp_timer = 0;
}

void tw_settings_validate(tw_settings *settings)
{
    /* TurboWarp setFramerate: >250 is unnecessary and breaks the sequencer,
     * negative means 1, and 0 is the special "screen refresh rate" value. */
    if (settings->fps > 250) {
        settings->fps = 250;
    }
    if (settings->fps < 0) {
        settings->fps = 1;
    }
    if (settings->max_clones < 0) {
        settings->max_clones = 0;
    }
    if (settings->max_clones > 300) {
        settings->max_clones = 300;
    }
    if (settings->stage_width < 1) {
        settings->stage_width = 1;
    }
    if (settings->stage_height < 1) {
        settings->stage_height = 1;
    }
    /* The renderer and the pen layer assume an even stage so the centre sits on
     * a pixel boundary; TurboWarp's stage is 480x360 for the same reason. */
    settings->stage_width &= ~1;
    settings->stage_height &= ~1;
    if (settings->stage_width < 2) {
        settings->stage_width = 2;
    }
    if (settings->stage_height < 2) {
        settings->stage_height = 2;
    }
    if (settings->username_template[0] == '\0') {
        snprintf(settings->username_template, sizeof(settings->username_template), "player####");
    }
}

static int parse_bool(const char *text, int fallback)
{
    if (text == NULL) {
        return fallback;
    }
    if (strcmp(text, "1") == 0 || strcmp(text, "true") == 0 || strcmp(text, "yes") == 0 ||
        strcmp(text, "on") == 0) {
        return 1;
    }
    if (strcmp(text, "0") == 0 || strcmp(text, "false") == 0 || strcmp(text, "no") == 0 ||
        strcmp(text, "off") == 0) {
        return 0;
    }
    return fallback;
}

static int parse_int(const char *text, int fallback)
{
    if (text == NULL || text[0] == '\0') {
        return fallback;
    }
    char *end = NULL;
    long value = strtol(text, &end, 10);
    if (end == text) {
        return fallback;
    }
    return (int)value;
}

/* Key aliases: the packager's camelCase names and the snake_case spelling the
 * host uses. Both are accepted so a packager options file works unmodified. */
typedef struct tw_key {
    const char *name;
    int field;
} tw_key;

enum {
    TW_KEY_USERNAME = 1,
    TW_KEY_FPS,
    TW_KEY_TURBO,
    TW_KEY_INTERPOLATION,
    TW_KEY_FENCING,
    TW_KEY_MISC_LIMITS,
    TW_KEY_MAX_CLONES,
    TW_KEY_STAGE_WIDTH,
    TW_KEY_STAGE_HEIGHT,
    TW_KEY_POINTER_LOCK,
    TW_KEY_DEBUG,
    TW_KEY_HIGH_QUALITY_PEN,
    TW_KEY_WARP_TIMER,
    TW_KEY_WORK_TIME
};

static const tw_key TW_KEYS[] = {
    {"username", TW_KEY_USERNAME},
    {"framerate", TW_KEY_FPS},
    {"fps", TW_KEY_FPS},
    {"turbo", TW_KEY_TURBO},
    {"interpolation", TW_KEY_INTERPOLATION},
    {"fencing", TW_KEY_FENCING},
    {"miscLimits", TW_KEY_MISC_LIMITS},
    {"misc_limits", TW_KEY_MISC_LIMITS},
    {"maxClones", TW_KEY_MAX_CLONES},
    {"max_clones", TW_KEY_MAX_CLONES},
    {"stageWidth", TW_KEY_STAGE_WIDTH},
    {"stage_width", TW_KEY_STAGE_WIDTH},
    {"stageHeight", TW_KEY_STAGE_HEIGHT},
    {"stage_height", TW_KEY_STAGE_HEIGHT},
    {"pointerlock", TW_KEY_POINTER_LOCK},
    {"pointer_lock", TW_KEY_POINTER_LOCK},
    {"debug", TW_KEY_DEBUG},
    {"highQualityPen", TW_KEY_HIGH_QUALITY_PEN},
    {"high_quality_pen", TW_KEY_HIGH_QUALITY_PEN},
    {"warpTimer", TW_KEY_WARP_TIMER},
    {"warp_timer", TW_KEY_WARP_TIMER},
    {"workTime", TW_KEY_WORK_TIME},
    {"work_time", TW_KEY_WORK_TIME},
};

static int key_field(const char *name)
{
    for (size_t i = 0; i < sizeof(TW_KEYS) / sizeof(TW_KEYS[0]); i++) {
        if (strcmp(TW_KEYS[i].name, name) == 0) {
            return TW_KEYS[i].field;
        }
    }
    return 0;
}

static void apply_field(tw_settings *settings, int field, const char *text)
{
    switch (field) {
    case TW_KEY_USERNAME:
        snprintf(settings->username_template, sizeof(settings->username_template), "%s", text);
        break;
    case TW_KEY_FPS:
        settings->fps = parse_int(text, settings->fps);
        break;
    case TW_KEY_TURBO:
        settings->turbo = parse_bool(text, settings->turbo);
        break;
    case TW_KEY_INTERPOLATION:
        settings->interpolation = parse_bool(text, settings->interpolation);
        break;
    case TW_KEY_FENCING:
        settings->fencing = parse_bool(text, settings->fencing);
        break;
    case TW_KEY_MISC_LIMITS:
        settings->misc_limits = parse_bool(text, settings->misc_limits);
        break;
    case TW_KEY_MAX_CLONES:
        settings->max_clones = parse_int(text, settings->max_clones);
        break;
    case TW_KEY_STAGE_WIDTH:
        settings->stage_width = parse_int(text, settings->stage_width);
        break;
    case TW_KEY_STAGE_HEIGHT:
        settings->stage_height = parse_int(text, settings->stage_height);
        break;
    case TW_KEY_POINTER_LOCK:
        settings->pointer_lock = parse_bool(text, settings->pointer_lock);
        break;
    case TW_KEY_DEBUG:
        settings->debug = parse_bool(text, settings->debug);
        break;
    case TW_KEY_HIGH_QUALITY_PEN:
        settings->high_quality_pen = parse_bool(text, settings->high_quality_pen);
        break;
    case TW_KEY_WARP_TIMER:
        settings->warp_timer = parse_bool(text, settings->warp_timer);
        break;
    case TW_KEY_WORK_TIME:
        settings->work_time = parse_bool(text, settings->work_time);
        break;
    default:
        break;
    }
}

int tw_settings_set(tw_settings *settings, const char *key, const char *value)
{
    int field = key_field(key);
    if (field == 0) {
        return -1;
    }
    apply_field(settings, field, value != NULL ? value : "");
    return 0;
}

static char *read_file(const char *path, size_t *out_len)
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
    char *data = (char *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        return NULL;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    data[got] = '\0';
    *out_len = got;
    return data;
}

int tw_settings_load(tw_settings *settings, const char *path, char *err, size_t errlen)
{
    size_t len = 0;
    char *text = read_file(path, &len);
    if (text == NULL) {
        snprintf(err, errlen, "cannot read settings file %s", path);
        return -1;
    }
    int status = tw_settings_load_text(settings, text, len, path, err, errlen);
    free(text);
    return status;
}

int tw_settings_load_text(tw_settings *settings, const char *text, size_t len, const char *label,
                          char *err, size_t errlen)
{
    hj_value *root = hj_parse(text, len, err, errlen);
    if (root == NULL) {
        return -1;
    }
    if (root->kind != HJ_OBJ) {
        hj_free(root);
        snprintf(err, errlen, "%s: settings must be a JSON object", label != NULL ? label : "settings");
        return -1;
    }
    for (int i = 0; i < root->count; i++) {
        const char *key = root->keys[i];
        const hj_value *value = root->items[i];
        int field = key_field(key);
        if (field == 0) {
            continue;
        }
        char scalar[128];
        const char *text_value = hj_scalar_text(value, scalar, sizeof(scalar));
        apply_field(settings, field, text_value);
    }
    hj_free(root);
    return 0;
}

void tw_settings_describe(const tw_settings *settings, char *buffer, size_t buflen)
{
    char fps[32];
    if (settings->fps == 0) {
        snprintf(fps, sizeof(fps), "vsync");
    } else {
        snprintf(fps, sizeof(fps), "%d", settings->fps);
    }
    snprintf(buffer, buflen, "fps %s%s%s%s%s  clones %d  stage %dx%d", fps,
             settings->turbo ? "  turbo" : "", settings->interpolation ? "  interp" : "",
             settings->fencing ? "  fencing" : "  no-fence",
             settings->work_time ? "  work-time" : "", settings->max_clones,
             settings->stage_width, settings->stage_height);
}

int tw_settings_is_baseline(const tw_settings *settings)
{
    tw_settings defaults;
    tw_settings_defaults(&defaults);
    return settings->fps == defaults.fps && settings->turbo == defaults.turbo &&
           settings->interpolation == defaults.interpolation &&
           settings->fencing == defaults.fencing && settings->misc_limits == defaults.misc_limits &&
           settings->max_clones == defaults.max_clones &&
           settings->stage_width == defaults.stage_width &&
           settings->stage_height == defaults.stage_height &&
           settings->work_time == defaults.work_time &&
           settings->high_quality_pen == defaults.high_quality_pen &&
           settings->warp_timer == defaults.warp_timer;
}

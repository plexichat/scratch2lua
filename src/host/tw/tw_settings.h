#ifndef TW_SETTINGS_H
#define TW_SETTINGS_H

#include <stddef.h>

/* TurboWarp-compatible runtime settings.
 *
 * Every field mirrors an option the TurboWarp packager exposes for a packaged
 * project (TurboWarp/packager src/packager/packager.js DEFAULT_OPTIONS), so a
 * project tuned for TurboWarp behaves the same here. Defaults are TurboWarp's
 * defaults, which means "features off" is the default and a run with no
 * settings file is byte-identical to a run before this module existed.
 *
 * The settings are read once at startup and never change during a run, so the
 * simulation cannot depend on them changing mid-frame. */

typedef struct tw_settings {
    /* Identity. `username_template` is what the user configured and may hold
     * '#' placeholders; `username` is the resolved value the project sees.
     * TurboWarp's default is "player####" with each '#' a random digit. */
    char username_template[64];
    char username[64];

    /* Timing. fps 0 means "match the display refresh rate"; TurboWarp clamps
     * above 250 and turns negatives into 1. */
    int fps;
    int turbo;
    int interpolation;

    /* Limits. */
    int fencing;
    int misc_limits;
    int max_clones;
    int stage_width;
    int stage_height;
    /* TurboWarp's sequencer caps a frame at 0.75 of the step interval. Off by
     * default here because the cap reads the wall clock and breaks the
     * deterministic frame model; enable it for live play. */
    int work_time;

    /* Host features. */
    int pointer_lock;
    int debug;
    int high_quality_pen;
    int warp_timer;
} tw_settings;

/* TurboWarp packager defaults. */
void tw_settings_defaults(tw_settings *settings);

/* Clamp and repair values the way TurboWarp does (fps 0..250, clone limit
 * 0..300, stage size even and at least 1x1). Safe to call more than once. */
void tw_settings_validate(tw_settings *settings);

/* Read a settings file: a JSON object using either the packager's camelCase
 * option names or snake_case. Unknown keys are ignored so a whole packager
 * options file can be passed in. Returns 0 on success, -1 with a message. */
int tw_settings_load(tw_settings *settings, const char *path, char *err, size_t errlen);

/* The same, from JSON text already in memory (a packaged executable's
 * embedded settings). `label` names the source in error messages. */
int tw_settings_load_text(tw_settings *settings, const char *text, size_t len, const char *label,
                          char *err, size_t errlen);

/* Apply one `key=value` override, the form used by --set. Returns 0 when the
 * key is known, -1 when it is not (the caller reports it). */
int tw_settings_set(tw_settings *settings, const char *key, const char *value);

/* One-line summary for the overlay: "fps 60  turbo  interp  fencing  clones 300". */
void tw_settings_describe(const tw_settings *settings, char *buffer, size_t buflen);

/* True when every TurboWarp extra is at its default, i.e. the run must be
 * trace-identical to a host without this module. */
int tw_settings_is_baseline(const tw_settings *settings);

#endif

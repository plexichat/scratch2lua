#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include "host_posix.h"
#include <strings.h>
#define _stricmp strcasecmp
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_crash.h"
#include "host_audio.h"
#include "host_run.h"
#include "host_trace_source.h"
#include "host_pack.h"
#include "host_project.h"
#include "host_keymap.h"
#include "host_render.h"
#include "tw/tw_config.h"
#include "tw/tw_settings.h"

#if defined(S2L_ENGINE_LUAJIT) && defined(S2L_HAVE_ENGINE)
#include "lauxlib.h"
#include "lua.h"

typedef struct pack_dump_buf {
    uint8_t *data;
    size_t len;
    size_t cap;
} pack_dump_buf;

static int pack_dump_writer(lua_State *L, const void *p, size_t sz, void *ud)
{
    (void)L;
    pack_dump_buf *buf = (pack_dump_buf *)ud;
    if (buf->len + sz > buf->cap) {
        size_t cap = buf->cap > 0 ? buf->cap * 2 : 4096;
        while (cap < buf->len + sz) {
            cap *= 2;
        }
        uint8_t *grown = (uint8_t *)realloc(buf->data, cap);
        if (grown == NULL) {
            return 1;
        }
        buf->data = grown;
        buf->cap = cap;
    }
    memcpy(buf->data + buf->len, p, sz);
    buf->len += sz;
    return 0;
}

static int pack_bytecode_compile(const char *rel, const uint8_t *src, size_t len, uint8_t **out,
                                 size_t *out_len)
{
    lua_State *L = luaL_newstate();
    if (L == NULL) {
        return -1;
    }
    int rc = -1;
    if (luaL_loadbuffer(L, (const char *)src, len, rel) == 0) {
        pack_dump_buf buf;
        memset(&buf, 0, sizeof(buf));
        if (lua_dump(L, pack_dump_writer, &buf) == 0 && buf.data != NULL) {
            *out = buf.data;
            *out_len = buf.len;
            rc = 0;
        } else {
            free(buf.data);
        }
    }
    lua_close(L);
    return rc;
}
#endif

/* TurboWarp feature flags, applied through the same key/value surface the
 * settings file uses so the two can never drift apart. Returns 1 when the
 * argument was consumed, 0 when it is not a settings flag, -1 on a bad value
 * (the message is already printed). */
static int apply_settings_flag(tw_settings *settings, int argc, char **argv, int *index)
{
    const char *arg = argv[*index];
    static const struct {
        const char *flag;
        const char *key;
        const char *value;
    } FLAGS[] = {
        {"--turbo", "turbo", "1"},
        {"--no-turbo", "turbo", "0"},
        {"--interpolation", "interpolation", "1"},
        {"--no-interpolation", "interpolation", "0"},
        {"--fencing", "fencing", "1"},
        {"--no-fencing", "fencing", "0"},
        {"--misc-limits", "miscLimits", "1"},
        {"--no-misc-limits", "miscLimits", "0"},
        {"--pointerlock", "pointerlock", "1"},
        {"--no-pointerlock", "pointerlock", "0"},
        {"--debug", "debug", "1"},
        {"--no-debug", "debug", "0"},
        {"--high-quality-pen", "highQualityPen", "1"},
        {"--warp-timer", "warpTimer", "1"},
        {"--work-time", "workTime", "1"},
        {"--no-work-time", "workTime", "0"},
    };
    for (size_t i = 0; i < sizeof(FLAGS) / sizeof(FLAGS[0]); i++) {
        if (strcmp(arg, FLAGS[i].flag) == 0) {
            tw_settings_set(settings, FLAGS[i].key, FLAGS[i].value);
            return 1;
        }
    }
    static const struct {
        const char *flag;
        const char *key;
    } VALUED[] = {
        {"--username", "username"},
        {"--fps", "fps"},
        {"--max-clones", "maxClones"},
        {"--set", NULL},
    };
    for (size_t i = 0; i < sizeof(VALUED) / sizeof(VALUED[0]); i++) {
        if (strcmp(arg, VALUED[i].flag) != 0) {
            continue;
        }
        if (*index + 1 >= argc) {
            fprintf(stderr, "scratchhost: %s needs a value\n", arg);
            return -1;
        }
        const char *value = argv[++(*index)];
        if (VALUED[i].key == NULL) {
            /* --set key=value */
            const char *equals = strchr(value, '=');
            if (equals == NULL) {
                fprintf(stderr, "scratchhost: --set needs key=value, got %s\n", value);
                return -1;
            }
            char key[64];
            size_t key_len = (size_t)(equals - value);
            if (key_len >= sizeof(key)) {
                fprintf(stderr, "scratchhost: --set key is too long\n");
                return -1;
            }
            memcpy(key, value, key_len);
            key[key_len] = '\0';
            if (tw_settings_set(settings, key, equals + 1) != 0) {
                fprintf(stderr, "scratchhost: unknown setting %s\n", key);
                return -1;
            }
            return 1;
        }
        tw_settings_set(settings, VALUED[i].key, value);
        return 1;
    }
    if (strcmp(arg, "--stage") == 0) {
        if (*index + 1 >= argc) {
            fprintf(stderr, "scratchhost: --stage needs WxH\n");
            return -1;
        }
        const char *value = argv[++(*index)];
        int width = 0;
        int height = 0;
        if (sscanf(value, "%dx%d", &width, &height) != 2) {
            fprintf(stderr, "scratchhost: --stage needs WxH, got %s\n", value);
            return -1;
        }
        char text[32];
        snprintf(text, sizeof(text), "%d", width);
        tw_settings_set(settings, "stageWidth", text);
        snprintf(text, sizeof(text), "%d", height);
        tw_settings_set(settings, "stageHeight", text);
        return 1;
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Packed executable                                                         */
/* ------------------------------------------------------------------------- */

static int run_embedded(const host_payload *payload, int argc, char **argv)
{
    char err[512] = {0};
    host_project project;
    if (payload->is_directory) {
        if (host_project_load_async(payload->extract_dir, &project, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: %s\n", err);
            return 1;
        }
    } else if (host_project_load_sb3_memory(payload->sb3, payload->sb3_len, &project, err,
                                            sizeof(err)) != 0) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    startup_mark("project");
    run_options options;
    memset(&options, 0, sizeof(options));
    if (payload->is_directory) {
        host_keymap_load(&project, &options.keymap);
    } else if (payload->sb3 != NULL && payload->sb3_len > 0) {
        host_keymap_scan_sb3_memory(payload->sb3, payload->sb3_len, &options.keymap);
    } else {
        host_keymap_init(&options.keymap);
    }
    int print_settings = 0;
    tw_settings_defaults(&options.tw);
    if (payload->settings_json != NULL) {
        char settings_err[256] = {0};
        if (tw_settings_load_text(&options.tw, payload->settings_json, payload->settings_len,
                                  "<embedded settings>", settings_err,
                                  sizeof(settings_err)) != 0) {
            fprintf(stderr, "scratchhost: %s\n", settings_err);
        }
    }
    if (payload->settings_json == NULL) {
        /* No settings in the payload: a config blob appended after the
         * archive still applies, so an already-built .exe can be retuned. */
        char blob_err[256] = {0};
        if (tw_config_load_embedded(&options.tw, NULL, blob_err, sizeof(blob_err)) < 0) {
            fprintf(stderr, "scratchhost: %s\n", blob_err);
        }
    }
    tw_config_finalize(&options.tw);
    options.scale = 1;
    options.draw_pen = 1;
    options.draw_bubbles = 1;
    options.window = 1;
    options.loop = 1;
#if defined(_WIN32)
    options.renderer = 1; /* GPU with the loud no-device fallback to CPU */
#else
    options.renderer = 0; /* CPU renderer: this platform has no GPU backend */
#endif
    options.ui_overlay = 0;
    options.ui_inspector = 0;
    options.pause_at = -1;
    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--frames") == 0 && i + 1 < argc) {
            options.frames = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--start-at") == 0 && i + 1 < argc) {
            options.start_at = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--timing") == 0) {
            options.timing = 1;
        } else if (strcmp(arg, "--scale") == 0 && i + 1 < argc) {
            options.scale = parse_int(argv[++i], 1);
        } else if (strcmp(arg, "--no-window") == 0) {
            options.window = 0;
        } else if (strcmp(arg, "--hidden") == 0) {
            options.hidden = 1;
        } else if (strcmp(arg, "--no-audio") == 0) {
            options.no_audio = 1;
        } else if (strcmp(arg, "--renderer") == 0) {
            if (i + 1 >= argc) {
                fprintf(stderr, "scratchhost: --renderer needs gpu or cpu\n");
                host_project_free(&project);
                return 2;
            }
            const char *kind = argv[++i];
            if (strcmp(kind, "gpu") == 0) {
                options.renderer = 1;
            } else if (strcmp(kind, "cpu") == 0) {
                options.renderer = 0;
            } else {
                fprintf(stderr, "scratchhost: --renderer takes gpu or cpu, not %s\n", kind);
                host_project_free(&project);
                return 2;
            }
        } else if (strcmp(arg, "--keys") == 0 && i + 1 < argc) {
            options.keys = argv[++i];
        } else if (strcmp(arg, "--answer") == 0 && i + 1 < argc) {
            options.answer = argv[++i];
        } else if (strcmp(arg, "--answers") == 0 && i + 1 < argc) {
            options.answers = argv[++i];
        } else if (strcmp(arg, "--paused") == 0) {
            options.paused = 1;
        } else if (strcmp(arg, "--pause-at") == 0 && i + 1 < argc) {
            options.pause_at = parse_int(argv[++i], -1);
        } else if (strcmp(arg, "--ask-text") == 0 && i + 1 < argc) {
            options.ask_text = argv[++i];
        } else if (strcmp(arg, "--no-overlay") == 0) {
            options.ui_overlay = 0;
        } else if (strcmp(arg, "--no-inspector") == 0) {
            options.ui_inspector = 0;
        } else if (strcmp(arg, "--screenshot") == 0 && i + 1 < argc) {
            options.screenshot = argv[++i];
        } else if (strcmp(arg, "--screenshot-frame") == 0 && i + 1 < argc) {
            options.screenshot_frame = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--log") == 0 && i + 1 < argc) {
            options.log_path = argv[++i];
        } else if (strcmp(arg, "--input-log") == 0 && i + 1 < argc) {
            options.input_log = argv[++i];
        } else if (strcmp(arg, "--out") == 0 && i + 1 < argc) {
            options.out_dir = argv[++i];
        } else if (strcmp(arg, "--allow-missing") == 0) {
            options.allow_missing = 1;
        } else if (strcmp(arg, "--live") == 0) {
            options.live = 1;
        } else if (strcmp(arg, "--trace-lists") == 0) {
            options.trace_lists = 1;
        } else if (strcmp(arg, "--quiet") == 0) {
            options.quiet = 1;
        } else if (strcmp(arg, "--config") == 0 && i + 1 < argc) {
            char settings_err[256] = {0};
            if (tw_settings_load(&options.tw, argv[++i], settings_err, sizeof(settings_err)) != 0) {
                fprintf(stderr, "scratchhost: %s\n", settings_err);
                host_project_free(&project);
                return 2;
            }
            tw_settings_validate(&options.tw);
        } else if (strcmp(arg, "--print-settings") == 0) {
            print_settings = 1;
        } else {
            int consumed = apply_settings_flag(&options.tw, argc, argv, &i);
            if (consumed < 0) {
                host_project_free(&project);
                return 2;
            }
        }
    }
    tw_config_finalize(&options.tw);
    if (print_settings) {
        char settings_line[256];
        tw_settings_describe(&options.tw, settings_line, sizeof(settings_line));
        printf("settings: %s\nusername: %s\n", settings_line, options.tw.username);
        host_project_free(&project);
        return 0;
    }
    if (options.window && !options.no_audio) {
        host_audio_prefetch();
    }
    if (options.renderer) {
        host_render_prefetch_gpu();
    }
    /* A live payload carries the project and no trace: the packaged game
     * runs the decompiled Lua in the engine, exactly like `scratchhost run
     * DIR --live` does. A trace payload replays its recorded frames. */
    if (payload->trace == NULL) {
#ifdef S2L_HAVE_ENGINE
        if (!payload->is_directory && (payload->sb3 == NULL || payload->sb3_len == 0)) {
            fprintf(stderr, "scratchhost: this executable has no embedded project\n");
            host_project_free(&project);
            return 4;
        }
        /* host_payload_load_self unpacked a directory payload into
         * extract_dir; the engine needs those files on disk for stdlib/
         * and assets/. An archive payload of a plain .sb3 has no decompiled
         * Lua and cannot run live. */
        if (!payload->is_directory) {
            fprintf(stderr,
                    "scratchhost: this executable embeds a plain .sb3; build it from a "
                    "decompiled project directory to run live\n");
            host_project_free(&project);
            return 4;
        }
        trace_source source;
        if (trace_source_open_live(&source, payload->extract_dir, &project, project.fps, 0,
                                   options.trace_lists, &options.tw, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: %s\n", err);
            host_project_free(&project);
            return 2;
        }
        startup_mark("engine");
        int status = options.window ? run_window(&source, &project, &options)
                                    : run_offscreen(&source, &project, &options);
        trace_source_close(&source);
        host_project_free(&project);
        return status;
#else
        fprintf(stderr,
                "scratchhost: this executable has no recorded frames and no engine\n");
        host_project_free(&project);
        return 4;
#endif
    }
    trace_source source;
    trace_source_open_memory(&source, payload->trace, payload->trace_len, &project);
    int status = options.window ? run_window(&source, &project, &options)
                                : run_offscreen(&source, &project, &options);
    free(source.line);
    host_project_free(&project);
    return status;
}

/* ------------------------------------------------------------------------- */
/* CLI                                                                       */
/* ------------------------------------------------------------------------- */

static void usage(void)
{
    printf("scratch2lua host\n"
           "\n"
           "  scratchhost run <project.sb3|dir> [--trace FILE | --live] [--frames N]\n"
           "                 [--start-at F] [--window|--no-window|--hidden] [--scale S]\n"
           "                 [--renderer cpu|gpu] [--no-pen] [--no-bubbles] [--loop]\n"
           "                 [--live] [--trace-lists] [--overlay] [--inspector]\n"
           "                 [--keys FRAME:KEY,...] [--screenshot FILE --screenshot-frame N]\n"
           "                 [--answer TEXT] [--answers FRAME:TEXT,...] [--ask-text TEXT]\n"
           "                 [--paused] [--pause-at FRAME]\n"
           "                 [--log FILE] [--timing]\n"
           "  scratchhost render <project.sb3|dir> --trace FILE --frames N [--start-at F]\n"
           "                 --out DIR [--scale S] [--ids] [--renderer cpu|gpu]\n"
           "                 [--no-pen] [--no-bubbles] [--allow-missing]\n"
           "  scratchhost build <project.sb3|dir> -o Game.exe\n"
           "  scratchhost version\n"
           "\n"
           "A packaged executable accepts --hidden, --no-window, --renderer cpu|gpu,\n"
           "--no-overlay, --no-inspector, --log FILE, --frames N, --start-at F, --timing,\n"
           "--keys FRAME:KEY,... and the other run flags; it plays its embedded project\n"
           "with no arguments.\n"
           "--timing prints one `timing: frames N step_ms X.XXX render_ms Y.YYY\n"
           "step_render_ms Z.ZZZ` line after an offscreen run.\n"
           "--hidden keeps the windowed loop (message pump, keymap, engine) with the\n"
           "window never shown, and a script error is written to stderr and exits nonzero.\n"
           "\n"
           "Defaults: GPU renderer (loud CPU fallback), no debug UI. The project owns\n"
           "the keyboard; press the debug toggle (F1, or the first unused key) to open\n"
           "the debug layer, then O overlay, I inspector, T threads, H help, Space\n"
           "pause, N/Right step, 1-4 speed, R restart, B breakpoint, V pin, L clear log,\n"
           "Tab next target. Esc closes the debug layer; Esc again quits the window.\n"
           "--overlay/--inspector show those panels at startup; --debug opens the debug\n"
           "layer and the debugger panel.\n"
           "--answer TEXT answers the first pending ask; --answers FRAME:TEXT,... answers\n"
           "the ask on the step that produces FRAME. --ask-text TEXT pre-fills the ask box.\n"
           "--paused starts paused and --pause-at FRAME pauses when that frame is reached.\n"
           "In a window the pause/play button sits in the toolbar above the stage, is\n"
           "clickable, and Alt+X toggles pause.\n"
           "A trace file is a recorded frame source (docs/SPEC.md 4.1 plus the host\n"
           "extensions in host_engine.h). Live play needs the engine linked in.\n");
}

int main(int argc, char **argv)
{
    startup_begin();
#if defined(S2L_ENGINE_LUAJIT) && defined(S2L_HAVE_ENGINE)
    host_pack_set_bytecode_compiler(pack_bytecode_compile);
#endif
    host_crash_install();
    startup_mark("crash-install");
    int want_gpu = 1;
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--renderer") == 0 && strcmp(argv[i + 1], "cpu") == 0) {
            want_gpu = 0;
        }
    }
    if (want_gpu && host_payload_present()) {
        host_render_prefetch_gpu();
    }
    host_payload payload;
    char payload_err[512] = {0};
    int have_payload = host_payload_load_self(&payload, payload_err, sizeof(payload_err));
    startup_mark("payload");
    if (have_payload < 0) {
        fprintf(stderr, "scratchhost: %s\n", payload_err);
        return 1;
    }
    if (have_payload == 1) {
        /* A packaged executable always plays its embedded project; it has no
         * CLI of its own. */
        int status = run_embedded(&payload, argc, argv);
        host_payload_free(&payload);
        return status;
    }
    host_payload_free(&payload);
    if (argc < 2) {
        usage();
        return 2;
    }
    const char *command = argv[1];
    if (strcmp(command, "version") == 0) {
        printf("scratchhost 0.1.0\n");
        return 0;
    }
    if (strcmp(command, "run") != 0 && strcmp(command, "render") != 0 && strcmp(command, "build") != 0) {
        usage();
        return 2;
    }
    if (argc < 3) {
        usage();
        return 2;
    }
    const char *path = argv[2];
    run_options options;
    memset(&options, 0, sizeof(options));
    int print_settings = 0;
    tw_settings_defaults(&options.tw);
    options.scale = 1;
    options.draw_pen = 1;
    options.draw_bubbles = 1;
    options.window = 1;
    options.screenshot_frame = 0;
#if defined(_WIN32)
    options.renderer = 1; /* GPU with the loud no-device fallback to CPU */
#else
    options.renderer = 0; /* CPU renderer: this platform has no GPU backend */
#endif
    options.ui_overlay = 0;
    options.ui_inspector = 0;
    options.pause_at = -1;
    int window_explicit = 0;
    const char *trace_path = NULL;
    const char *out_dir = NULL;
    const char *build_output = NULL;
    const char *config_path = NULL;
    for (int i = 3; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--trace") == 0 && i + 1 < argc) {
            trace_path = argv[++i];
        } else if (strcmp(arg, "--frames") == 0 && i + 1 < argc) {
            options.frames = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--start-at") == 0 && i + 1 < argc) {
            options.start_at = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--scale") == 0 && i + 1 < argc) {
            options.scale = parse_int(argv[++i], 1);
        } else if (strcmp(arg, "--out") == 0 && i + 1 < argc) {
            out_dir = argv[++i];
        } else if (strcmp(arg, "--ids") == 0) {
            options.draw_ids = 1;
        } else if (strcmp(arg, "--no-pen") == 0) {
            options.draw_pen = 0;
        } else if (strcmp(arg, "--no-bubbles") == 0) {
            options.draw_bubbles = 0;
        } else if (strcmp(arg, "--window") == 0) {
            options.window = 1;
            window_explicit = 1;
        } else if (strcmp(arg, "--no-window") == 0) {
            options.window = 0;
        } else if (strcmp(arg, "--hidden") == 0) {
            options.window = 1;
            options.hidden = 1;
            window_explicit = 1;
        } else if (strcmp(arg, "--parked") == 0) {
            options.window = 1;
            options.park = 1;
            window_explicit = 1;
        } else if (strcmp(arg, "--overlay") == 0) {
            options.ui_overlay = 1;
        } else if (strcmp(arg, "--no-overlay") == 0) {
            options.ui_overlay = 0;
        } else if (strcmp(arg, "--inspector") == 0) {
            options.ui_inspector = 1;
        } else if (strcmp(arg, "--no-inspector") == 0) {
            options.ui_inspector = 0;
        } else if (strcmp(arg, "--renderer") == 0 && i + 1 < argc) {
            const char *kind = argv[++i];
            if (strcmp(kind, "gpu") == 0) {
                options.renderer = 1;
            } else if (strcmp(kind, "cpu") == 0) {
                options.renderer = 0;
            } else {
                fprintf(stderr, "scratchhost: --renderer takes gpu or cpu, not %s\n", kind);
                return 2;
            }
        } else if (strcmp(arg, "--no-audio") == 0) {
            options.no_audio = 1;
        } else if (strcmp(arg, "--loop") == 0) {
            options.loop = 1;
        } else if (strcmp(arg, "--allow-missing") == 0) {
            options.allow_missing = 1;
        } else if (strcmp(arg, "--keys") == 0 && i + 1 < argc) {
            options.keys = argv[++i];
        } else if (strcmp(arg, "--answer") == 0 && i + 1 < argc) {
            options.answer = argv[++i];
        } else if (strcmp(arg, "--answers") == 0 && i + 1 < argc) {
            options.answers = argv[++i];
        } else if (strcmp(arg, "--paused") == 0) {
            options.paused = 1;
        } else if (strcmp(arg, "--pause-at") == 0 && i + 1 < argc) {
            options.pause_at = parse_int(argv[++i], -1);
        } else if (strcmp(arg, "--ask-text") == 0 && i + 1 < argc) {
            options.ask_text = argv[++i];
        } else if (strcmp(arg, "--live") == 0) {
            options.live = 1;
        } else if (strcmp(arg, "--trace-lists") == 0) {
            options.trace_lists = 1;
        } else if (strcmp(arg, "--quiet") == 0) {
            options.quiet = 1;
        } else if (strcmp(arg, "--stats") == 0) {
            options.stats = 1;
            options.draw_ids = 1;
        } else if (strcmp(arg, "--timing") == 0) {
            options.timing = 1;
        } else if (strcmp(arg, "--screenshot") == 0 && i + 1 < argc) {
            options.screenshot = argv[++i];
        } else if (strcmp(arg, "--screenshot-frame") == 0 && i + 1 < argc) {
            options.screenshot_frame = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--log") == 0 && i + 1 < argc) {
            options.log_path = argv[++i];
        } else if (strcmp(arg, "--input-log") == 0 && i + 1 < argc) {
            options.input_log = argv[++i];
        } else if (strcmp(arg, "--ui-preview") == 0 && i + 1 < argc) {
            options.ui_preview = argv[++i];
        } else if (strcmp(arg, "--ui-preview-frame") == 0 && i + 1 < argc) {
            options.ui_preview_frame = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--watch") == 0 && i + 1 < argc) {
            if (options.watch_count < 16) {
                snprintf(options.watches[options.watch_count++], 128, "%s", argv[++i]);
            } else {
                i++;
            }
        } else if (strcmp(arg, "--breakpoint") == 0 && i + 1 < argc) {
            if (options.breakpoint_count < 16) {
                snprintf(options.breakpoints[options.breakpoint_count++], 256, "%s", argv[++i]);
            } else {
                i++;
            }
        } else if (strcmp(arg, "-o") == 0 && i + 1 < argc) {
            build_output = argv[++i];
        } else if (strcmp(arg, "--config") == 0 && i + 1 < argc) {
            config_path = argv[++i];
            char settings_err[256] = {0};
            if (tw_settings_load(&options.tw, config_path, settings_err, sizeof(settings_err)) != 0) {
                fprintf(stderr, "scratchhost: %s\n", settings_err);
                return 2;
            }
            tw_settings_validate(&options.tw);
        } else if (strcmp(arg, "--print-settings") == 0) {
            print_settings = 1;
        } else {
            int consumed = apply_settings_flag(&options.tw, argc, argv, &i);
            if (consumed < 0) {
                return 2;
            }
            if (consumed == 0) {
                fprintf(stderr, "scratchhost: unknown argument %s\n", arg);
                return 2;
            }
        }
    }
    /* A screenshot needs no window: without an explicit --window, take it
     * from the offscreen render so tests never open one on the desktop. */
    if (options.screenshot != NULL && !window_explicit) {
        options.window = 0;
    }
    tw_config_finalize(&options.tw);
    if (print_settings) {
        char settings_line[256];
        tw_settings_describe(&options.tw, settings_line, sizeof(settings_line));
        printf("settings: %s\nusername: %s\n", settings_line, options.tw.username);
        return 0;
    }
    if (strcmp(command, "build") == 0) {
        if (build_output == NULL) {
            fprintf(stderr, "scratchhost: build needs -o <output.exe>\n");
            return 2;
        }
#ifdef S2L_HAVE_ENGINE
        /* With the engine linked, a decompiled project directory builds a
         * live standalone game; a --trace FILE still builds a replay exe. */
        if (trace_path == NULL && !path_is_project_dir(path)) {
            fprintf(stderr,
                    "scratchhost: build takes a decompiled project directory (live game) or "
                    "--trace FILE (replay); %s is neither\n",
                    path);
            return 4;
        }
#else
        if (trace_path == NULL) {
            fprintf(stderr,
                    "scratchhost: build needs --trace FILE while no engine is linked in; the "
                    "packaged executable replays the recorded frames\n");
            return 4;
        }
#endif
        char exe_path[MAX_PATH];
#if defined(_WIN32)
        if (GetModuleFileNameA(NULL, exe_path, MAX_PATH) == 0) {
#else
        if (host_self_path(exe_path, sizeof(exe_path)) != 0) {
#endif
            fprintf(stderr, "scratchhost: cannot locate the host executable\n");
            return 1;
        }
        char pack_err[512] = {0};
        if (host_pack_embed(exe_path, path, trace_path, config_path, build_output, pack_err,
                            sizeof(pack_err)) !=
            0) {
            fprintf(stderr, "scratchhost: %s\n", pack_err);
            return 1;
        }
        printf("wrote %s\n", build_output);
        return 0;
    }
    char err[512] = {0};
    if (strcmp(command, "run") == 0 && options.window && !options.no_audio) {
        host_audio_prefetch();
    }
    if (options.renderer && strcmp(command, "build") != 0 &&
        (options.live || trace_path != NULL)) {
        host_render_prefetch_gpu();
    }
    host_project project;
    if (host_project_load_async(path, &project, err, sizeof(err)) != 0) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    startup_mark("project");
    host_keymap_load(&project, &options.keymap);
    if (strcmp(command, "render") == 0) {
        if (out_dir == NULL && options.ui_preview == NULL) {
            fprintf(stderr, "scratchhost: render needs --out DIR or --ui-preview FILE\n");
            host_project_free(&project);
            return 2;
        }
        options.window = 0;
        options.scale = options.scale > 0 ? options.scale : 1;
    }
    trace_source source;
    if (options.live) {
#ifdef S2L_HAVE_ENGINE
        const char *ext = strrchr(path, '.');
        if (ext != NULL && _stricmp(ext, ".sb3") == 0) {
            fprintf(stderr,
                    "scratchhost: --live needs a decompiled project directory (project.lua plus "
                    "stdlib/); decompile %s first\n",
                    path);
            host_project_free(&project);
            return 2;
        }
        if (trace_source_open_live(&source, path, &project, project.fps, 0, options.trace_lists,
                                   &options.tw, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: %s\n", err);
            host_project_free(&project);
            return 2;
        }
        startup_mark("engine");
#else
        fprintf(stderr,
                "scratchhost: this build has no engine linked in; --live is unavailable\n");
        host_project_free(&project);
        return 4;
#endif
    } else if (trace_path == NULL) {
        fprintf(stderr,
                "scratchhost: pass --trace FILE with recorded frames, or --live with the engine "
                "linked in\n");
        host_project_free(&project);
        return 4;
    } else {
        if (trace_source_open(&source, trace_path, &project, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: %s\n", err);
            host_project_free(&project);
            return 2;
        }
    }
    options.out_dir = out_dir;
    int status;
    if (options.window) {
        status = run_window(&source, &project, &options);
    } else {
        status = run_offscreen(&source, &project, &options);
    }
    trace_source_close(&source);
    host_project_free(&project);
    return status;
}

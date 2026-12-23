#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>

#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "host_audio.h"
#include "host_engine_source.h"
#include "host_frame.h"
#include "host_gdi.h"
#include "host_image.h"
#include "host_keymap.h"
#include "host_pack.h"
#include "host_project.h"
#include "host_render.h"
#include "host_trace_bin.h"
#include "host_ui.h"
#include "host_win32.h"

static double s_startup_t0;

static int startup_profiling(void)
{
    static int on = -1;
    if (on < 0) {
        on = getenv("S2L_PROFILE") != NULL;
    }
    return on;
}

static void startup_mark(const char *what)
{
    if (startup_profiling()) {
        fprintf(stderr, "startup: %-12s %7.1f ms\n", what,
                (host_window_seconds() - s_startup_t0) * 1000.0);
    }
}

/* ------------------------------------------------------------------------- */
/* Crash report                                                              */
/* ------------------------------------------------------------------------- */

/* The windowed player crashed silently a few times with no debugger
 * attached. SetUnhandledExceptionFilter writes the exception, the raw stack
 * and the last frame index to a fixed temp file (and to the open --log) so a
 * bare run can be diagnosed afterwards. */

static volatile long s_crash_frame = -1;
static const char *s_crash_log_path;

void host_crash_note_frame(long frame)
{
    s_crash_frame = frame;
}

typedef USHORT (WINAPI *capture_backtrace_fn)(ULONG skip, ULONG count, void **trace,
                                              ULONG *hash);
typedef BOOL (WINAPI *sym_init_fn)(void *process, const char *path, BOOL invade);
typedef BOOL (WINAPI *sym_from_addr_fn)(void *process, unsigned long long addr,
                                        unsigned long long *displacement, void *symbol);

/* Mirrors dbghelp's SYMBOL_INFO header (name follows the struct). */
typedef struct {
    unsigned long size_of_struct;
    unsigned long type_index;
    unsigned long long reserved[2];
    unsigned long index;
    unsigned long size;
    unsigned long long mod_base;
    unsigned long flags;
    unsigned long long name_addr;
    char name[1];
} sym_info_min;

static void crash_append(FILE *out, EXCEPTION_POINTERS *ep)
{
    ULONG64 address = (ULONG64)ep->ExceptionRecord->ExceptionAddress;
    fprintf(out, "exception 0x%08lX at 0x%016llX (last frame %ld)\n",
            (unsigned long)ep->ExceptionRecord->ExceptionCode,
            (unsigned long long)address, s_crash_frame);
    if (ep->ExceptionRecord->ExceptionCode == 0xC0000005 &&
        ep->ExceptionRecord->NumberParameters >= 2) {
        fprintf(out, "access %s at 0x%016llX\n",
                ep->ExceptionRecord->ExceptionInformation[0] == 0 ? "read"
                : ep->ExceptionRecord->ExceptionInformation[0] == 1 ? "write" : "?",
                (unsigned long long)ep->ExceptionRecord->ExceptionInformation[1]);
    }
    HMODULE module = NULL;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                           GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       (const char *)address, &module);
    if (module != NULL) {
        char mod_name[512] = {0};
        GetModuleFileNameA(module, mod_name, (DWORD)sizeof(mod_name));
        fprintf(out, "module 0x%016llX %s\n", (unsigned long long)(uintptr_t)module,
                mod_name);
    }
    void *trace[32] = {0};
    USHORT count = 0;
    HMODULE ntdll = GetModuleHandleA("ntdll.dll");
    capture_backtrace_fn backtrace = ntdll != NULL
        ? (capture_backtrace_fn)(void *)GetProcAddress(ntdll, "RtlCaptureStackBackTrace")
        : NULL;
    if (backtrace != NULL) {
        count = backtrace(0, 32, trace, NULL);
    }
    HMODULE dbghelp = LoadLibraryA("dbghelp.dll");
    sym_from_addr_fn sym_from_addr = NULL;
    void *process = GetCurrentProcess();
    if (dbghelp != NULL) {
        sym_init_fn sym_init =
            (sym_init_fn)(void *)GetProcAddress(dbghelp, "SymInitialize");
        sym_from_addr =
            (sym_from_addr_fn)(void *)GetProcAddress(dbghelp, "SymFromAddr");
        if (sym_init != NULL) {
            sym_init(process, NULL, TRUE);
        }
    }
    for (USHORT i = 0; i < count; i++) {
        fprintf(out, "  #%u 0x%016llX", (unsigned)i, (unsigned long long)(uintptr_t)trace[i]);
        if (sym_from_addr != NULL) {
            char buffer[sizeof(sym_info_min) + 256] = {0};
            sym_info_min *sym = (sym_info_min *)buffer;
            sym->size_of_struct = sizeof(sym_info_min) + 255;
            unsigned long long displacement = 0;
            if (sym_from_addr(process, (unsigned long long)(uintptr_t)trace[i],
                              &displacement, sym) &&
                sym->name_addr != 0) {
                fprintf(out, "  %s+0x%llx", (const char *)(uintptr_t)sym->name_addr,
                        (unsigned long long)displacement);
            }
        }
        fputc('\n', out);
    }
    fflush(out);
}

static LONG WINAPI crash_filter(EXCEPTION_POINTERS *ep)
{
    FILE *report = NULL;
    char path[1200];
    char temp[1024];
    UINT written = GetTempPathA(sizeof(temp), temp);
    if (written > 0 && written < sizeof(temp) - 32) {
        snprintf(path, sizeof(path), "%ss2l-crash-last.txt", temp);
        report = fopen(path, "w");
    }
    if (report == NULL) {
        report = stderr;
    }
    crash_append(report, ep);
    if (report != stderr) {
        fclose(report);
    }
    if (s_crash_log_path != NULL) {
        FILE *log = fopen(s_crash_log_path, "a");
        if (log != NULL) {
            crash_append(log, ep);
            fclose(log);
        }
    }
    return EXCEPTION_EXECUTE_HANDLER;
}

static void crash_install(void)
{
    SetUnhandledExceptionFilter(crash_filter);
}

#include "host_win32.h"
#include "tw/tw_config.h"
#include "tw/tw_debug.h"
#include "tw/tw_debug_ui.h"
#include "tw/tw_interpolate.h"
#include "tw/tw_mouse.h"
#include "tw/tw_settings.h"
#include "tw/tw_win32_lock.h"

/* ------------------------------------------------------------------------- */
/* Frame sources                                                             */
/* ------------------------------------------------------------------------- */

/* Input handed to the live engine before each step. */
typedef struct live_input_state {
    int valid;
    int click;
    int mouse_down;
    double mouse_x, mouse_y; /* stage coordinates */
    char keys_down[512];     /* newline separated scratch key names */
} live_input_state;

typedef struct trace_source {
    FILE *file;
    uint8_t *owned_memory;   /* whole-file trace loaded from disk */
    const uint8_t *memory;
    size_t memory_len;
    size_t memory_pos;
    int is_bin;              /* memory image is a .s2ltrace binary */
    const uint8_t *bin_start;
    s2l_bin_cursor bin;
    char *line;
    size_t capacity;
    host_project *project;
    const char *path;
    int want_lists;          /* parse per-target list contents (inspector) */
    engine_source *live;     /* set in live mode */
    live_input_state pending;
    /* live reopen parameters for rewind */
    char live_dir[1024];
    int live_fps;
    unsigned live_seed;
    int live_lists;
    tw_settings live_tw;
} trace_source;

static void trace_source_close(trace_source *source)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        engine_source_close(source->live);
        free(source->live);
        source->live = NULL;
    }
#endif
    if (source->file != NULL) {
        fclose(source->file);
        source->file = NULL;
    }
    free(source->owned_memory);
    source->owned_memory = NULL;
    free(source->line);
    source->line = NULL;
}

#ifdef S2L_HAVE_ENGINE
static int trace_source_open_live(trace_source *source, const char *project_dir, host_project *project,
                                  int fps, unsigned seed, int trace_lists, const tw_settings *tw,
                                  char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    source->project = project;
    source->path = project_dir;
    source->live = (engine_source *)calloc(1, sizeof(engine_source));
    if (source->live == NULL) {
        snprintf(err, errlen, "out of memory for the engine source");
        return -1;
    }
    snprintf(source->live_dir, sizeof(source->live_dir), "%s", project_dir);
    source->live_fps = fps;
    source->live_seed = seed;
    source->live_lists = trace_lists;
    if (tw != NULL) {
        source->live_tw = *tw;
    }
    if (engine_source_open(source->live, project_dir, fps, seed, trace_lists,
                           tw != NULL ? &source->live_tw : NULL, err, errlen) != 0) {
        free(source->live);
        source->live = NULL;
        return -1;
    }
    return 0;
}
#endif

static int trace_source_rewind_live(trace_source *source, char *err, size_t errlen)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live == NULL) {
        return 0;
    }
    engine_source_close(source->live);
    return engine_source_open(source->live, source->live_dir, source->live_fps, source->live_seed,
                              source->live_lists, &source->live_tw, err, errlen);
#else
    (void)source;
    (void)err;
    (void)errlen;
    return 0;
#endif
}

/* A decompiled project directory: project.lua plus stdlib/. */
static int path_is_project_dir(const char *path)
{
    char probe[MAX_PATH];
    snprintf(probe, sizeof(probe), "%s\\project.lua", path);
    DWORD attrs = GetFileAttributesA(probe);
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static int trace_source_open(trace_source *source, const char *path, host_project *project,
                             char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    source->file = fopen(path, "rb");
    if (source->file == NULL) {
        snprintf(err, errlen, "cannot open trace %s", path);
        return -1;
    }
    source->project = project;
    source->path = path;
    /* Read the whole trace into memory: per-frame fgets over multi-megabyte
     * capture lines costs tens of milliseconds per frame, while the in-memory
     * line reader scans once. Trace captures are bounded by the recording
     * length, so the file fits comfortably. */
    if (_fseeki64(source->file, 0, SEEK_END) == 0) {
        /* long is 32-bit on MinGW: a 2 GiB+ trace overflows ftell negative,
         * the reader starts at EOF and the run reports zero frames with no
         * error. Size the file with the 64-bit call and refuse sizes that
         * cannot be true. */
        long long size = _ftelli64(source->file);
        if (size < 0) {
            snprintf(err, errlen, "cannot size trace %s (tell returned %lld)", path, size);
            fclose(source->file);
            source->file = NULL;
            return -1;
        }
        if (size > 0 && _fseeki64(source->file, 0, SEEK_SET) == 0) {
            uint8_t *data = (uint8_t *)malloc((size_t)size);
            if (data != NULL) {
                size_t total = 0;
                while (total < (size_t)size) {
                    size_t got = fread(data + total, 1, (size_t)size - total, source->file);
                    if (got == 0) {
                        break;
                    }
                    total += got;
                }
                fclose(source->file);
                source->file = NULL;
                source->owned_memory = data;
                source->memory = data;
                source->memory_len = total;
                source->memory_pos = 0;
                /* Sniff the magic: a .s2ltrace binary decodes straight from
                 * the memory image; anything else is a JSON line trace. */
                if (total >= 8 && memcmp(data, S2L_TRACE_MAGIC, 4) == 0) {
                    s2l_bin_cursor cursor = {data, data + total};
                    s2l_trace_header header;
                    if (s2l_bin_read_header(&cursor, &header, err, errlen) == 0) {
                        source->is_bin = 1;
                        source->bin_start = cursor.p;
                        source->bin = cursor;
                    } else {
                        fprintf(stderr, "scratchhost: %s\n", err);
                    }
                }
            }
        }
    }
    return 0;
}

static int trace_source_open_memory(trace_source *source, const uint8_t *data, size_t len,
                                   host_project *project)
{
    memset(source, 0, sizeof(*source));
    source->memory = data;
    source->memory_len = len;
    source->memory_pos = 0;
    source->project = project;
    source->path = "<embedded trace>";
    return 0;
}

static void trace_source_rewind(trace_source *source)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        char err[256] = {0};
        if (trace_source_rewind_live(source, err, sizeof(err)) != 0) {
            fprintf(stderr, "scratchhost: cannot restart the engine: %s\n", err);
        }
        return;
    }
#endif
    if (source->file != NULL) {
        rewind(source->file);
    }
    if (source->is_bin) {
        source->bin.p = source->bin_start;
    }
    source->memory_pos = 0;
}

/* Read one line, growing the buffer as needed. Returns the length or -1.
 *
 * fgets is character-at-a-time on this platform's C runtime, which costs
 * ~15 ms on a multi-megabyte trace line — more than parsing it. Read in
 * blocks and find the newline with memchr instead, pushing back whatever the
 * block read past it. */
static long read_line(FILE *file, char **buffer, size_t *capacity)
{
    size_t length = 0;
    if (*buffer == NULL || *capacity == 0) {
        *capacity = 65536;
        *buffer = (char *)malloc(*capacity);
        if (*buffer == NULL) {
            return -1;
        }
    }
    for (;;) {
        if (length + 1 >= *capacity) {
            size_t grown = *capacity * 2;
            char *bigger = (char *)realloc(*buffer, grown);
            if (bigger == NULL) {
                return -1;
            }
            *buffer = bigger;
            *capacity = grown;
        }
        size_t want = *capacity - length - 1;
        size_t got = fread(*buffer + length, 1, want, file);
        if (got == 0) {
            if (length == 0) {
                return -1;
            }
            (*buffer)[length] = '\0';
            return (long)length;
        }
        char *newline = (char *)memchr(*buffer + length, '\n', got);
        length += got;
        if (newline != NULL) {
            size_t past = (size_t)((*buffer + length) - (newline + 1));
            if (past > 0) {
                fseek(file, -(long)past, SEEK_CUR);
            }
            length = (size_t)(newline - *buffer) + 1;
            (*buffer)[length] = '\0';
            return (long)length;
        }
    }
}

/* Returns 1 on a frame, 0 at end of trace, -1 on error. */
/* Read one line from an in-memory trace buffer. */
static long read_line_memory(trace_source *source)
{
    if (source->memory_pos >= source->memory_len) {
        return -1;
    }
    size_t start = source->memory_pos;
    size_t end = start;
    while (end < source->memory_len && source->memory[end] != 10) {
        end++;
    }
    size_t length = end - start;
    if (length + 1 > source->capacity) {
        size_t grown = length + 1;
        char *bigger = (char *)realloc(source->line, grown);
        if (bigger == NULL) {
            return -1;
        }
        source->line = bigger;
        source->capacity = grown;
    }
    memcpy(source->line, source->memory + start, length);
    source->line[length] = 0;
    source->memory_pos = end < source->memory_len ? end + 1 : end;
    return (long)length;
}

static int trace_source_next(trace_source *source, host_frame *frame, char *err, size_t errlen)
{
#ifdef S2L_HAVE_ENGINE
    if (source->live != NULL) {
        if (source->pending.valid) {
            s2l_input in;
            memset(&in, 0, sizeof(in));
            in.keys_down = source->pending.keys_down;
            in.click = source->pending.click;
            in.mouse_down = source->pending.mouse_down;
            in.mouse_x = source->pending.mouse_x;
            in.mouse_y = source->pending.mouse_y;
            /* sensing_username reads the run's configured username, the same
             * one the settings line reports. */
            in.username = source->live_tw.username;
            engine_source_input(source->live, &in);
            source->pending.valid = 0;
        }
        int rc = engine_source_step(source->live, frame, err, errlen);
        if (rc <= 0) {
            return rc;
        }
        host_frame_bind(frame, source->project);
        return 1;
    }
#endif
    long got;
    if (source->file == NULL && source->memory == NULL) {
        return 0;
    }
    if (source->is_bin) {
        if (source->bin.p >= source->bin.end) {
            return 0;
        }
        if (s2l_bin_read_frame(&source->bin, source->want_lists, frame, err, errlen) != 0) {
            return -1;
        }
        host_frame_bind(frame, source->project);
        return 1;
    }
    if (source->memory != NULL) {
        got = read_line_memory(source);
    } else {
        got = read_line(source->file, &source->line, &source->capacity);
    }
    if (got < 0) {
        return 0;
    }
    while (got > 0 && (source->line[got - 1] == 10 || source->line[got - 1] == 13)) {
        got--;
    }
    if (got == 0) {
        return trace_source_next(source, frame, err, errlen);
    }
    if (host_trace_parse_opts(source->line, (size_t)got, source->want_lists, frame, err,
                              errlen) != 0) {
        return -1;
    }
    host_frame_bind(frame, source->project);
    return 1;
}

/* Dispatch a frame's sound events to the mixer. Voice ids are not tracked
 * per target yet; stop_all on a restart covers the common cases. Failures
 * are logged and counted so the exit block reports them. */
static void dispatch_sounds(host_audio *audio, const host_frame *frame,
                            const host_project *project, FILE *log_file, double started,
                            int *errors)
{
    if (audio == NULL || frame->sound_count == 0) {
        return;
    }
    for (int i = 0; i < frame->sound_count; i++) {
        const host_sound_event *event = &frame->sounds[i];
        const host_asset *asset = host_project_asset(project, event->asset);
        if (asset == NULL) {
            fprintf(stderr, "scratchhost: sound asset %s not found\n", event->asset);
            if (log_file != NULL) {
                fprintf(log_file, "%8.2f s frame %d: sound %s: asset not found\n",
                        host_window_seconds() - started, frame->frame, event->asset);
                fflush(log_file);
            }
            (*errors)++;
            continue;
        }
        char err[256] = {0};
        host_clip *clip = host_clip_decode(asset->data, asset->len, event->asset, err, sizeof(err));
        if (clip == NULL) {
            fprintf(stderr, "scratchhost: %s\n", err);
            if (log_file != NULL) {
                fprintf(log_file, "%8.2f s frame %d: sound %s: %s\n",
                        host_window_seconds() - started, frame->frame, event->asset, err);
                fflush(log_file);
            }
            (*errors)++;
            continue;
        }
        char key[96];
        snprintf(key, sizeof(key), "%d:%s", event->target, event->asset);
        host_audio_play_keyed(audio, clip, event->volume, event->loops, key);
        host_clip_free(clip);
    }
}

/* ------------------------------------------------------------------------- */
/* Offscreen rendering                                                       */
/* ------------------------------------------------------------------------- */

static int parse_int(const char *text, int fallback);

typedef struct run_options {    const char *out_dir;
    const char *screenshot;
    const char *log_path;
    int screenshot_frame;
    int frames;
    int start_at;
    int scale;
    int draw_pen;
    int draw_bubbles;
    int draw_ids;
    int quiet;
    int allow_missing;
    int live;
    int trace_lists;
    int loop;
    int window;
    int ui_overlay;
    int ui_inspector;
    int stats;
    int no_audio;
    int renderer;       /* 0 = cpu (reference), 1 = gpu */
    const char *keys;   /* "frame:key,..." key taps for a live run */
    const char *clicks; /* "frame:x,y;frame:x,y" pointer clicks in stage coordinates */
    const char *pick_xy; /* "x,y" stage point: print the topmost target there */
    int hidden;         /* create the window hidden (windowed path, no display) */
    const char *presented; /* PNG of the swap chain's back buffer after present */
    const char *mouse_xy; /* "x,y" pointer position for the whole run */
    int hold_mouse;     /* mouse button held down for the whole run */
    const char *ui_preview;      /* write the window's client image here */
    int ui_preview_frame;
    char watches[16][128];
    int watch_count;
    char breakpoints[16][256];
    int breakpoint_count;
    host_keymap keymap;
    tw_settings tw;
} run_options;

/* A key plan is "frame:key,frame:key,..." and holds each key down for exactly
 * one frame. Holding it for one frame and releasing it on the next is what a
 * tap looks like to a project, so a run can dismiss a popup and pick a quality
 * level without a window. The plan applies to the live engine only: a recorded
 * trace already carries the frames it recorded. */
static int key_plan_fill(const char *plan, int index, char *out, size_t out_size)
{
    int matched = 0;
    size_t off = 0;
    const char *p = plan;
    if (out_size == 0) {
        return 0;
    }
    out[0] = '\0';
    while (*p != '\0') {
        const char *comma = strchr(p, ',');
        size_t len = comma != NULL ? (size_t)(comma - p) : strlen(p);
        char spec[128];
        if (len < sizeof(spec)) {
            memcpy(spec, p, len);
            spec[len] = '\0';
            char *colon = strchr(spec, ':');
            if (colon != NULL) {
                *colon = '\0';
                if (parse_int(spec, -1) == index) {
                    size_t key_len = strlen(colon + 1);
                    if (key_len > 0 && off + key_len + 2 < out_size) {
                        if (off > 0) {
                            out[off++] = '\n';
                        }
                        memcpy(out + off, colon + 1, key_len);
                        off += key_len;
                        out[off] = '\0';
                        matched++;
                    }
                }
            }
        }
        if (comma == NULL) {
            break;
        }
        p = comma + 1;
    }
    return matched;
}

static void apply_key_plan(trace_source *source, const run_options *options, int index)
{
    if (options->keys == NULL || source->live == NULL) {
        return;
    }
    char keys[512];
    int pressed = key_plan_fill(options->keys, index, keys, sizeof(keys));
    /* A tap is the transition, so the frame after a press still has to say the
     * key is up: send an empty set rather than leave the last one held. */
    if (pressed == 0 && key_plan_fill(options->keys, index - 1, keys, sizeof(keys)) == 0) {
        return;
    }
    snprintf(source->pending.keys_down, sizeof(source->pending.keys_down), "%s", keys);
    source->pending.valid = 1;
}

/* A click plan is "frame:x,y;frame:x,y" in stage coordinates: the frame named
 * puts the pointer there and presses, the following frame releases, so a
 * project that starts from "when this sprite clicked" gets a real click
 * without a window. Entries are separated by ';' because ',' separates the
 * coordinates. */
static int click_plan_fill(const char *plan, int index, double *x, double *y)
{
    if (plan == NULL) {
        return 0;
    }
    const char *p = plan;
    while (*p != '\0') {
        int frame = -1;
        double cx = 0.0, cy = 0.0;
        int used = 0;
        if (sscanf(p, "%d:%lf,%lf%n", &frame, &cx, &cy, &used) == 3 && used > 0) {
            if (frame == index) {
                *x = cx;
                *y = cy;
                return 1;
            }
            p += used;
        } else {
            break;
        }
        while (*p == ';' || *p == ' ') {
            p++;
        }
    }
    return 0;
}

static void apply_pointer_plan(trace_source *source, const run_options *options, int index)
{
    if (source->live == NULL) {
        return;
    }
    double x = 0.0, y = 0.0;
    int pressed = click_plan_fill(options->clicks, index, &x, &y);
    int release = 0;
    double px = x, py = y;
    if (!pressed) {
        release = click_plan_fill(options->clicks, index - 1, &px, &py);
    }
    if (options->clicks == NULL && options->mouse_xy == NULL && !options->hold_mouse) {
        return;
    }
    if (pressed || release) {
        source->pending.mouse_x = x;
        source->pending.mouse_y = y;
        source->pending.click = pressed;
        source->pending.mouse_down = pressed;
        source->pending.valid = 1;
        if (startup_profiling()) {
            fprintf(stderr, "pointer-plan: frame %d click %d at %.1f,%.1f\n", index, pressed, x, y);
        }
        return;
    }
    if (options->mouse_xy != NULL) {
        double mx = 0.0, my = 0.0;
        if (sscanf(options->mouse_xy, "%lf,%lf", &mx, &my) == 2) {
            source->pending.mouse_x = mx;
            source->pending.mouse_y = my;
            source->pending.valid = 1;
        }
    }
    if (options->hold_mouse) {
        source->pending.mouse_down = 1;
        source->pending.click = index == 1;
        source->pending.valid = 1;
    }
}

/* Create a directory and any missing parents. */
static void ensure_dir(const char *path)
{
    char copy[1024];
    snprintf(copy, sizeof(copy), "%s", path);
    size_t len = strlen(copy);
    while (len > 1 && (copy[len - 1] == '/' || copy[len - 1] == '\\')) {
        copy[--len] = '\0';
    }
    for (size_t i = 1; i <= len; i++) {
        if (copy[i] == '/' || copy[i] == '\\' || copy[i] == '\0') {
            char saved = copy[i];
            copy[i] = '\0';
            CreateDirectoryA(copy, NULL); /* already exists: harmless */
            copy[i] = saved;
        }
    }
}

static int write_png(const char *dir, const char *prefix, int index, const uint8_t *rgba, int width,
                     int height)
{
    ensure_dir(dir);
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s%04d.png", dir, prefix, index);
    if (host_image_write_png(path, rgba, width, height) != 0) {
        fprintf(stderr, "scratchhost: cannot write %s\n", path);
        return -1;
    }
    return 0;
}

static int run_offscreen(trace_source *source, const host_project *project,
                         const run_options *options)
{
    source->want_lists = options->ui_inspector;
    char err[512] = {0};
    host_render_options render_options;
    memset(&render_options, 0, sizeof(render_options));
    render_options.scale = options->scale;
    render_options.draw_pen = options->draw_pen;
    render_options.draw_bubbles = options->draw_bubbles;
    render_options.draw_ids = options->draw_ids;
    render_options.kind = options->renderer ? HOST_RENDERER_GPU : HOST_RENDERER_CPU;
    host_render *render = host_render_create(project, &render_options, err, sizeof(err));
    if (render == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    startup_mark("renderer");
    int width = host_render_width(render);
    int height = host_render_height(render);
    if (!options->quiet) {
        printf("renderer: %s\n", host_render_description(render));
    }
    uint8_t *rgba = (uint8_t *)malloc((size_t)width * (size_t)height * 4);
    if (rgba == NULL) {
        fprintf(stderr, "scratchhost: out of memory\n");
        host_render_destroy(render);
        return 1;
    }
    host_frame frame;
    host_frame_init(&frame);
    int rendered = 0;
    int status = 0;
    int seen = 0;
    tw_interp interp;
    tw_interp_init(&interp, NULL, 0);
    clock_t started = clock();
    int profiling = getenv("S2L_PROFILE") != NULL;
    double prof_parse = 0.0, prof_render = 0.0;
    double prof_ui = 0.0, prof_present = 0.0;
    /* With S2L_PROFILE the offscreen path also runs the window's present
     * pipeline — blit into a client raster, draw the debug panel, then copy
     * into a DIB and BitBlt to a memory DC — so UI and present cost are
     * measurable without opening a window. */
    int screenshot_taken = 0;
    host_present_rig *present = NULL;
    uint8_t *client = NULL;
    int client_w = 0, client_h = 0;
    int peak_targets = 0, peak_threads = 0, peak_clones = 0;
    host_ui_state ui;
    memset(&ui, 0, sizeof(ui));
    if (profiling) {
        client_w = width + host_ui_panel_width();
        client_h = height;
        client = (uint8_t *)malloc((size_t)client_w * (size_t)client_h * 4);
        present = host_present_rig_create(client_w, client_h);
        ui.show_overlay = options->ui_overlay;
        ui.show_inspector = options->ui_inspector;
        ui.show_threads = options->ui_inspector;
        ui.selected = -1;
        ui.speed = 1.0;
        ui.demo = 1;
        ui.source = source->path != NULL ? source->path : "engine";
    }
    while (1) {
        if (options->frames > 0 && rendered >= options->frames) {
            break;
        }
        double phase_start = host_window_seconds();
        apply_key_plan(source, options, seen);
        apply_pointer_plan(source, options, seen);
        int have = trace_source_next(source, &frame, err, sizeof(err));
        double prof_step = 0.0;
        if (rendered == 0) {
            startup_mark("first-frame");
        }
        if (profiling) {
            prof_step = (host_window_seconds() - phase_start) * 1000.0;
            prof_parse += prof_step;
            phase_start = host_window_seconds();
        }
        if (have < 0) {
            fprintf(stderr, "scratchhost: %s\n", err);
            status = 2;
            break;
        }
        if (have == 0) {
            break;
        }
        seen++;
        if (frame.target_count > peak_targets) {
            peak_targets = frame.target_count;
        }
        if (frame.thread_count > peak_threads) {
            peak_threads = frame.thread_count;
        }
        if (frame.clones > peak_clones) {
            peak_clones = frame.clones;
        }
        if (options->start_at > 0 && seen <= options->start_at) {
            continue;
        }
        /* --interpolation blends each frame halfway toward the next one, which
         * is what the window shows mid-step. Off by default so the pixel gates
         * keep comparing the engine's own frames. */
        int blended = 0;
        if (options->tw.interpolation) {
            blended = tw_interp_apply(&interp, &frame, project, 0.5);
        }
        int render_status = host_render_frame(render, &frame, rgba, 0, err, sizeof(err));
        if (blended) {
            tw_interp_restore(&interp, &frame);
        }
        if (options->tw.interpolation) {
            tw_interp_capture(&interp, &frame);
        }
        if (render_status != 0) {
            fprintf(stderr, "scratchhost: frame %d: %s\n", frame.frame, err);
            status = 3;
            break;
        }
        if (profiling) {
            double render_phase = (host_window_seconds() - phase_start) * 1000.0;
            prof_render += render_phase;
            /* Per-frame split, so a run can be read level by level instead of
             * as one average that the load frames dominate. */
            fprintf(stderr, "frame-profile: %d step %.2f ms render %.2f ms\n", frame.frame,
                    prof_step, render_phase);
        }
        if (profiling) {
            fprintf(stderr, "targets[%d] n=%d:", frame.frame, frame.target_count);
            for (int ti = 0; ti < frame.target_count; ti++) {
                fprintf(stderr, " %d=%s|cl%d|v%d|c%d|s%.0f|(%.0f,%.0f)",
                        ti, frame.targets[ti].name != NULL ? frame.targets[ti].name : "?",
                        frame.targets[ti].clone, frame.targets[ti].visible,
                        frame.targets[ti].costume, frame.targets[ti].size,
                        frame.targets[ti].x, frame.targets[ti].y);
            }
            fprintf(stderr, "\n");
        }
        if (profiling && client != NULL && present != NULL) {
            double ui_start = host_window_seconds();
            memset(client, 0, (size_t)client_w * (size_t)client_h * 4);
            for (int row = 0; row < height; row++) {
                memcpy(client + (size_t)row * client_w * 4, rgba + (size_t)row * width * 4,
                       (size_t)width * 4);
            }
            host_ui_draw(client, client_w, client_h, width, height, project, &frame, &ui);
            prof_ui += (host_window_seconds() - ui_start) * 1000.0;
            double present_start = host_window_seconds();
            host_present_rig_present(present, client, client_w, client_h);
            prof_present += (host_window_seconds() - present_start) * 1000.0;
        }
        if (options->screenshot != NULL && !screenshot_taken &&
            frame.frame >= options->screenshot_frame) {
            if (host_image_write_png(options->screenshot, rgba, width, height) == 0) {
                printf("screenshot: %s (frame %d)\n", options->screenshot, frame.frame);
            }
            screenshot_taken = 1;
        }
        if (options->pick_xy != NULL) {
            double sx = 0.0, sy = 0.0;
            if (sscanf(options->pick_xy, "%lf,%lf", &sx, &sy) == 2) {
                const uint8_t *ids = host_render_ids(render);
                int px = (int)lround(project->stage_w * 0.5 + sx);
                int py = (int)lround(project->stage_h * 0.5 - sy);
                int picked = host_ui_pick(ids, width, height, px, py);
                const char *picked_name = "none";
                if (picked >= 0 && picked < frame.target_count &&
                    frame.targets[picked].name != NULL) {
                    picked_name = frame.targets[picked].name;
                }
                printf("pick %s at %d,%d: %s\n", options->pick_xy, px, py, picked_name);
            }
        }
        if (options->stats) {
            const uint8_t *ids = host_render_ids(render);
            printf("frame %d:", frame.frame);
            for (int t = 0; t < frame.target_count; t++) {
                int count = 0;
                int min_x = width, min_y = height, max_x = -1, max_y = -1;
                for (int y = 0; y < height; y++) {
                    for (int x = 0; x < width; x++) {
                        if (ids[((size_t)y * width + x) * 4] == (unsigned)(t + 1)) {
                            count++;
                            if (x < min_x) min_x = x;
                            if (y < min_y) min_y = y;
                            if (x > max_x) max_x = x;
                            if (y > max_y) max_y = y;
                        }
                    }
                }
                if (count > 0) {
                    printf(" [%d]%s %dpx (%d,%d)-(%d,%d)", t, frame.targets[t].name, count, min_x,
                           min_y, max_x, max_y);
                }
            }
            printf("\n");
        }
        if (options->ui_preview != NULL && frame.frame >= options->ui_preview_frame) {
            /* Compose exactly what the window would present: the stage raster,
             * then the right-hand panel, then the overlay. No window is
             * opened, so this is safe to run on a desktop in use. */
            int panel_w = options->tw.debug ? tw_debug_ui_panel_width() : host_ui_panel_width();
            int client_w = width + panel_w;
            int client_h = height;
            uint8_t *client = (uint8_t *)calloc((size_t)client_w * (size_t)client_h, 4);
            if (client == NULL) {
                status = 2;
                break;
            }
            for (int row = 0; row < height; row++) {
                memcpy(client + (size_t)row * client_w * 4, rgba + (size_t)row * width * 4,
                       (size_t)width * 4);
            }
            host_ui_state ui;
            memset(&ui, 0, sizeof(ui));
            ui.show_overlay = 1;
            ui.show_inspector = options->tw.debug ? 0 : 1;
            ui.show_threads = ui.show_inspector;
            ui.selected = -1;
            ui.speed = 1.0;
            ui.fps = project->fps > 0 ? project->fps : 30.0;
            ui.source = source->path != NULL ? source->path : "engine";
            char settings_line[256];
            tw_settings_describe(&options->tw, settings_line, sizeof(settings_line));
            ui.username = options->tw.username;
            ui.settings = settings_line;
            /* The preview shows the values the project sees for the mouse. With
             * pointer lock on, drive the same model the window drives: a
             * headless lock accumulates a movement and tw_mouse turns it into
             * stage coordinates, exactly as it does while the cursor is
             * captured. A headless run has no cursor to capture, so the delta
             * is synthetic and fixed. */
            ui.mouse_x = frame.mouse_x;
            ui.mouse_y = frame.mouse_y;
            ui.mouse_down = frame.mouse_down;
            ui.mouse_locked = options->tw.pointer_lock;
            if (options->tw.pointer_lock) {
                tw_mouse mouse;
                tw_mouse_reset(&mouse);
                tw_mouse_end_step(&mouse, &options->tw);
                tw_mouse_move_delta(&mouse, &options->tw, 120.0, -60.0);
                ui.mouse_x = tw_mouse_scratch_x(&mouse, &options->tw);
                ui.mouse_y = tw_mouse_scratch_y(&mouse, &options->tw);
            }
            host_ui_draw(client, client_w, client_h, width, height, project, &frame, &ui);
            if (options->tw.debug) {
                tw_debug debug;
                tw_debug_init(&debug);
                for (int i = 0; i < options->watch_count; i++) {
                    tw_debug_add_watcher(&debug, options->watches[i], "", 0);
                }
                for (int i = 0; i < options->breakpoint_count; i++) {
                    char spec[256];
                    snprintf(spec, sizeof(spec), "%s", options->breakpoints[i]);
                    char *first = strchr(spec, ':');
                    char *second = first != NULL ? strchr(first + 1, ':') : NULL;
                    int line = 0;
                    if (second != NULL) {
                        *second = '\0';
                        line = parse_int(second + 1, 0);
                    }
                    if (first != NULL) {
                        *first = '\0';
                    }
                    tw_debug_add_breakpoint(&debug, spec, first != NULL ? first + 1 : "", line);
                }
                tw_debug_ui_state debug_ui;
                tw_debug_ui_state_init(&debug_ui);
                debug_ui.fps = ui.fps;
                tw_debug_after_step(&debug, &frame, NULL);
                tw_debug_ui_draw(client, client_w, client_h, width, project, &frame, &debug,
                                 &debug_ui);
            }
            if (host_image_write_png(options->ui_preview, client, client_w, client_h) == 0) {
                printf("ui-preview: %s (frame %d)\n", options->ui_preview, frame.frame);
            }
            free(client);
        }
        if (options->out_dir != NULL) {
            if (write_png(options->out_dir, "frame_", frame.frame, rgba, width, height) != 0) {
                status = 2;
                break;
            }
            if (options->draw_ids) {
                const uint8_t *ids = host_render_ids(render);
                if (ids != NULL &&
                    write_png(options->out_dir, "ids_", frame.frame, ids, width, height) != 0) {
                    status = 2;
                    break;
                }
            }
        }
        rendered++;
    }
    double seconds = (double)(clock() - started) / CLOCKS_PER_SEC;
    if (!options->quiet) {
        char settings_line[256];
        tw_settings_describe(&options->tw, settings_line, sizeof(settings_line));
        printf("%s: rendered %d frames at %dx%d in %.3f s (%.1f fps)\n", project->name, rendered,
               width, height, seconds, seconds > 0 ? rendered / seconds : 0.0);
        printf("targets: peak %d threads %d clones %d\n", peak_targets, peak_threads, peak_clones);
        printf("settings: %s  username %s\n", settings_line, options->tw.username);
    }
    if (profiling && rendered > 0) {
        if (client != NULL && present != NULL) {
            fprintf(stderr,
                    "profile: %d frames, per-frame parse %.2f ms, render %.2f ms, "
                    "ui %.2f ms, present %.2f ms (memory-dc)\n",
                    rendered, prof_parse / rendered, prof_render / rendered,
                    prof_ui / rendered, prof_present / rendered);
        } else {
            fprintf(stderr,
                    "profile: %d frames, per-frame parse %.2f ms, render %.2f ms\n",
                    rendered, prof_parse / rendered, prof_render / rendered);
        }
    }
    /* Unrasterisable assets: hard failures gate (exit 3, error: lines in
     * missing-assets.txt); costumes that decode but draw nothing visible are
     * warnings (legitimate for placeholder costumes; the pixel gates catch
     * any real difference). */
    int missing = host_render_missing_count(render);
    int hard_missing = 0;
    for (int i = 0; i < missing; i++) {
        const host_missing_asset *m = host_render_missing(render, i);
        int empty = strstr(m->reason, "decoded to no visible pixels") != NULL;
        fprintf(stderr, "%s: target \"%s\" costume \"%s\": %s\n", empty ? "empty-asset" : "missing-asset",
                m->target, m->costume, m->reason);
        if (!empty) {
            hard_missing++;
        }
    }
    if (missing > 0 && options->out_dir != NULL) {
        char report_path[1024];
        snprintf(report_path, sizeof(report_path), "%s%smissing-assets.txt", options->out_dir,
                 options->out_dir[strlen(options->out_dir) - 1] == '/' ||
                         options->out_dir[strlen(options->out_dir) - 1] == '\\'
                     ? "" : "/");
        FILE *report = fopen(report_path, "w");
        if (report != NULL) {
            for (int i = 0; i < missing; i++) {
                const host_missing_asset *m = host_render_missing(render, i);
                int empty = strstr(m->reason, "decoded to no visible pixels") != NULL;
                fprintf(report, "%s: target \"%s\" costume \"%s\": %s\n", empty ? "warning" : "error",
                        m->target, m->costume, m->reason);
            }
            fclose(report);
        }
    }
    if (hard_missing > 0 && !options->allow_missing) {
        status = 3;
    }
    host_frame_free(&frame);
    tw_interp_free(&interp);
    free(rgba);
    free(client);
    host_present_rig_destroy(present);
    free(ui.panel_cache);
    host_render_destroy(render);
    return status;
}

/* ------------------------------------------------------------------------- */
/* Windowed play                                                             */
/* ------------------------------------------------------------------------- */

static int run_window(trace_source *source, const host_project *project, const run_options *options)
{
    if (startup_profiling()) {
        fprintf(stderr, "run-window: hidden %d presented %s\n", options->hidden,
                options->presented != NULL ? options->presented : "(none)");
    }
    source->want_lists = options->ui_inspector;
    char err[512] = {0};
    double scale = options->scale < 1 ? 1.0 : (double)options->scale;
    int stage_w = (int)lround((project->stage_w > 0 ? project->stage_w : 480.0) * scale);
    int stage_h = (int)lround((project->stage_h > 0 ? project->stage_h : 360.0) * scale);
    host_ui_state ui;
    memset(&ui, 0, sizeof(ui));
    ui.show_overlay = options->ui_overlay;
    ui.show_inspector = options->ui_inspector;
    ui.show_threads = options->ui_inspector;
    ui.selected = -1;
    ui.speed = 1.0;
    ui.demo = source->live == NULL;
    ui.source = source->path != NULL ? source->path : "engine";
    char project_keys_text[256];
    host_keymap_describe_keys(&options->keymap, project_keys_text, sizeof(project_keys_text));
    int debug_layer = options->tw.debug ? 1 : 0;
    ui.debug_layer = debug_layer;
    ui.toggle_label = options->keymap.toggle_label;
    ui.project_keys = project_keys_text;
    char settings_line[256];
    tw_settings_describe(&options->tw, settings_line, sizeof(settings_line));
    char title[512];
    snprintf(title, sizeof(title), "scratch2lua - %s%s", project->name,
             source->live == NULL ? " - demo (trace replay, not playable)" : "");
    /* The debugger panel replaces the inspector panel when it is on, so the
     * window keeps one right-hand column either way. */
    int panel_w = options->tw.debug ? tw_debug_ui_panel_width() : host_ui_panel_width();
    host_window *window =
        options->hidden ? host_window_create_hidden(stage_w + panel_w, stage_h, err, sizeof(err))
                        : host_window_create(title, stage_w + panel_w, stage_h, err, sizeof(err));
    if (window == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    startup_mark("window");
    int client_w = stage_w + panel_w;
    int client_h = stage_h;
    /* Presentation layout: the stage raster is blitted with an integer zoom
     * into the window, letterboxed; the debug panel keeps its fixed width on
     * the right. Recomputed on every resize. */
    double view_scale = 1.0;
    int view_x = 0, view_y = 0;
    host_window_resize(window, client_w, client_h);
    host_window_events probe;
    host_window_poll(window, &probe);
    uint8_t *stage = (uint8_t *)malloc((size_t)stage_w * (size_t)stage_h * 4);
    uint8_t *client = (uint8_t *)malloc((size_t)client_w * (size_t)client_h * 4);
    if (stage == NULL || client == NULL) {
        fprintf(stderr, "scratchhost: out of memory\n");
        host_window_destroy(window);
        return 1;
    }
    /* Put a loading screen up before the renderer initialises: D3D11 device
     * creation and shader compilation can take a second or more, and the
     * window should not sit blank while it happens. */
    for (size_t i = 0; i < (size_t)client_w * (size_t)client_h; i++) {
        client[i * 4 + 0] = 0x1B;
        client[i * 4 + 1] = 0x1B;
        client[i * 4 + 2] = 0x21;
        client[i * 4 + 3] = 0xFF;
    }
    host_gdi_surface loading;
    if (host_gdi_attach(&loading, client, client_w, client_h) == 0) {
        host_gdi_text(&loading, 24, stage_h / 2 - 12, stage_w - 48, "Loading...", 18, 0xE9E9F2u, 1);
        host_gdi_detach(&loading, client);
    }
    host_window_present(window, client, client_w, client_h);
    UpdateWindow((HWND)host_window_hwnd(window));
    host_render_options render_options;
    memset(&render_options, 0, sizeof(render_options));
    render_options.scale = options->scale;
    render_options.draw_pen = options->draw_pen;
    render_options.draw_bubbles = options->draw_bubbles;
    render_options.draw_ids = 1;
    render_options.kind = options->renderer ? HOST_RENDERER_GPU : HOST_RENDERER_CPU;
    host_render *render = host_render_create(project, &render_options, err, sizeof(err));
    if (render == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        free(stage);
        free(client);
        host_window_destroy(window);
        return 1;
    }
    startup_mark("renderer");
    int render_w = host_render_width(render);
    int render_h = host_render_height(render);
    if (render_w != stage_w || render_h != stage_h) {
        stage_w = render_w;
        stage_h = render_h;
        client_w = stage_w + panel_w;
        client_h = stage_h;
        host_window_resize(window, client_w, client_h);
        free(stage);
        free(client);
        stage = (uint8_t *)malloc((size_t)stage_w * (size_t)stage_h * 4);
        client = (uint8_t *)malloc((size_t)client_w * (size_t)client_h * 4);
        if (stage == NULL || client == NULL) {
            fprintf(stderr, "scratchhost: out of memory\n");
            free(stage);
            free(client);
            host_window_destroy(window);
            host_render_destroy(render);
            return 1;
        }
    }
    /* Give the GPU backend a swapchain on this window. It is only used when no
     * UI layer needs the pixels; the readback path stays for the rest. The
     * chain is client-sized and the stage draws into a viewport at its own
     * corner, since the panel owns the column to its right. */
    if (host_render_attach_window(render, host_window_hwnd(window), client_w, client_h, view_x,
                                  view_y, err, sizeof(err)) != 0) {
        fprintf(stderr, "scratchhost: direct present unavailable (%s); using the readback path\n",
                err);
    }
    host_audio *audio = NULL;
    if (!options->no_audio) {
        char audio_err[256] = {0};
        audio = host_audio_create(1, audio_err, sizeof(audio_err));
        if (audio == NULL) {
            fprintf(stderr, "scratchhost: audio unavailable (%s); playing silent\n", audio_err);
        }
    }
    host_frame frame;
    host_frame_init(&frame);
    int have_frame = trace_source_next(source, &frame, err, sizeof(err));
    startup_mark("first-frame");
    if (have_frame < 0) {
        fprintf(stderr, "scratchhost: %s\n", err);
        have_frame = 0;
    }
    if (have_frame == 0) {
        fprintf(stderr, "scratchhost: the trace has no frames\n");
    }
    /* TurboWarp pointer lock: the addon requests the lock when the project
     * starts and on every click inside the canvas, and releases it on Esc. */
    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    tw_debug debug;
    tw_debug_init(&debug);
    tw_debug_ui_state debug_ui;
    tw_debug_ui_state_init(&debug_ui);
    tw_interp interp;
    tw_interp_init(&interp, NULL, 0);
    tw_lock *lock = NULL;
    if (options->tw.pointer_lock) {
        RECT stage_rect;
        stage_rect.left = view_x;
        stage_rect.top = view_y;
        stage_rect.right = view_x + stage_w * view_scale;
        stage_rect.bottom = view_y + stage_h * view_scale;
        lock = tw_lock_create((HWND)host_window_hwnd(window), &stage_rect, stage_w, stage_h, err,
                              sizeof(err));
        if (lock == NULL) {
            fprintf(stderr, "scratchhost: pointer lock unavailable (%s); playing unlocked\n", err);
        } else {
            host_window_set_mouse_hook(window, tw_lock_mouse_hook, lock);
            tw_lock_acquire(lock);
        }
    }
    double fps_target = options->tw.fps > 0 ? (double)options->tw.fps
                        : project->fps > 0  ? (double)project->fps
                                            : 30.0;
    printf("project: %s | renderer: %s | fps %.0f\n", project->name,
           host_render_description(render), fps_target);
    fflush(stdout);
    FILE *log_file = NULL;
    if (options->log_path != NULL) {
        log_file = fopen(options->log_path, "w");
        if (log_file == NULL) {
            fprintf(stderr, "scratchhost: cannot open the log file %s\n", options->log_path);
        } else {
            s_crash_log_path = options->log_path;
        }
    }
    double accumulator = 0.0;
    double started = host_window_seconds();
    double frame_ms_sum = 0.0, frame_ms_worst = 0.0;
    int peak_targets = 0, peak_threads = 0, total_errors = 0;
    int last_seen_targets = -1, last_seen_threads = -1, last_seen_missing = 0;
    double last_status = 0.0;
    double last_time = host_window_seconds();
    double fps_measured = fps_target;
    double fps_accum = 0.0;
    int fps_frames = 0;
    int frames_shown = 0;
    int running = 1;
    int status = 0;
    int screenshot_taken = 0;
    int presented_taken = 0;
    int profiling = getenv("S2L_PROFILE") != NULL;
    double prof_render = 0.0, prof_blit = 0.0, prof_ui = 0.0, prof_present = 0.0;
    while (running) {
        double frame_start = host_window_seconds();
        host_window_events events;
        if (host_window_poll(window, &events) != 0) {
            break;
        }
        host_window_events project_events;
        host_debug_actions actions;
        int layer_was_active = debug_layer;
        debug_layer = host_keymap_route(&options->keymap, debug_layer, &events, &actions,
                                        &project_events);
        ui.debug_layer = debug_layer;
        if (!layer_was_active && events.key_pressed[VK_ESCAPE]) {
            /* TurboWarp's packaged app releases the pointer lock on Esc; only
             * quit once nothing is captured. Esc closes the debug layer first
             * when it is open. */
            if (lock != NULL && tw_lock_active(lock)) {
                tw_lock_release(lock);
            } else {
                break;
            }
        }
        if (lock != NULL) {
            double dx = 0.0;
            double dy = 0.0;
            if (tw_lock_read_delta(lock, &dx, &dy)) {
                if (dx != 0.0 || dy != 0.0) {
                    tw_mouse_move_delta(&mouse, &options->tw, dx, dy);
                }
            } else {
                /* Unlocked: the cursor position is the mouse position, clamped
                 * to the stage exactly as Mouse.postData does. */
                tw_mouse_set_position(&mouse, &options->tw, events.mouse_x - view_x,
                                      events.mouse_y - view_y);
            }
            for (int button = 0; button < 3; button++) {
                if ((events.buttons_changed & (1 << button)) != 0) {
                    tw_mouse_button(&mouse, &options->tw, button,
                                    (events.buttons_down >> button) & 1);
                    /* The addon re-requests the lock on a click inside the
                     * canvas once it has been released. */
                    if (!tw_lock_active(lock) && ((events.buttons_down >> button) & 1) != 0) {
                        tw_lock_acquire(lock);
                    }
                }
            }
        }
        if (actions.overlay) {
            ui.show_overlay = !ui.show_overlay;
        }
        if (actions.inspector) {
            ui.show_inspector = !ui.show_inspector;
            ui.show_threads = ui.show_inspector;
            /* The inspector can display list contents; frames parsed before
             * the toggle carry none, new frames pick them up. */
            if (ui.show_inspector) {
                source->want_lists = 1;
            }
        }
        if (actions.threads) {
            ui.show_threads = !ui.show_threads;
        }
        if (actions.help) {
            ui.show_help = !ui.show_help;
        }
        if (actions.pause) {
            tw_debug_set_paused(&debug, !tw_debug_is_paused(&debug));
            ui.paused = tw_debug_is_paused(&debug);
        }
        if (actions.breakpoint && ui.selected >= 0 && ui.selected < frame.target_count) {
            /* Toggle a breakpoint on the selected target's current script and
             * line, the host's equivalent of TurboWarp's breakpoint block. */
            const host_target_state *target = &frame.targets[ui.selected];
            int line = 0;
            const char *script = "";
            for (int i = 0; i < frame.thread_count; i++) {
                if (frame.threads[i].target != NULL && target->name != NULL &&
                    strcmp(frame.threads[i].target, target->name) == 0) {
                    line = frame.threads[i].line;
                    script = frame.threads[i].script != NULL ? frame.threads[i].script : "";
                    break;
                }
            }
            int existing = -1;
            for (int i = 0; i < debug.breakpoint_count; i++) {
                if (debug.breakpoints[i].line == line &&
                    strcmp(debug.breakpoints[i].target, target->name != NULL ? target->name : "") ==
                        0 &&
                    strcmp(debug.breakpoints[i].script, script) == 0) {
                    existing = i;
                    break;
                }
            }
            if (existing >= 0) {
                tw_debug_remove_breakpoint(&debug, existing);
            } else {
                tw_debug_add_breakpoint(&debug, target->name, script, line);
            }
        }
        if (actions.watch && ui.selected >= 0 && ui.selected < frame.target_count) {
            /* Pin every variable and list of the selected target. The reader
             * leaves list contents as byte ranges unless asked and the watcher
             * reads them directly, so ask for this frame and every frame after
             * it. Gating on the debug flag alone would materialise every
             * target's lists on every frame, which is what the lazy path is
             * there to avoid. */
            host_frame_materialise_lists(&frame, ui.selected);
            source->want_lists = 1;
            const host_target_state *target = &frame.targets[ui.selected];
            int pinned = 0;
            for (int i = 0; i < target->var_count; i++) {
                if (tw_debug_add_watcher(&debug, target->vars[i].key, target->name, 0) == 0) {
                    pinned++;
                }
            }
            for (int i = 0; i < target->list_count; i++) {
                if (tw_debug_add_watcher(&debug, target->lists[i].key, target->name, 1) == 0) {
                    pinned++;
                }
            }
            if (pinned == 0) {
                tw_debug_clear_watchers(&debug);
            }
        }
        if (actions.clear_log) {
            tw_debug_clear_log(&debug);
        }
        if (actions.speed == 1) {
            ui.speed = 0.25;
        } else if (actions.speed == 2) {
            ui.speed = 1.0;
        } else if (actions.speed == 3) {
            ui.speed = 2.0;
        } else if (actions.speed == 4) {
            ui.speed = 4.0;
        }
        if (actions.restart) {
            host_audio_stop_all(audio);
            trace_source_rewind(source);
            host_render_reset_pen(render);
            host_frame_free(&frame);
            host_frame_init(&frame);
            if (trace_source_next(source, &frame, err, sizeof(err)) <= 0) {
                fprintf(stderr, "scratchhost: cannot restart the trace\n");
            }
            accumulator = 0.0;
        }
        if (actions.next_target && frame.target_count > 0) {
            ui.selected = (ui.selected + 1) % frame.target_count;
        }
        if (source->live != NULL) {
            /* The engine reads the tw_mouse model, not the window cursor: with
             * pointer lock on the cursor stops moving and the addon's deltas
             * are the only mouse motion there is, so feeding raw events left
             * locked projects with a frozen pointer. */
            source->pending.mouse_x = tw_mouse_scratch_x(&mouse, &options->tw);
            source->pending.mouse_y = tw_mouse_scratch_y(&mouse, &options->tw);
            source->pending.mouse_down = tw_mouse_down(&mouse) ? 1 : 0;
            source->pending.click = project_events.click;
            size_t off = 0;
            for (int vk = 0; vk < 256 && off < sizeof(source->pending.keys_down) - 2; vk++) {
                if (!project_events.key_down[vk]) {
                    continue;
                }
                const char *name = host_window_key_name(vk);
                if (name == NULL) {
                    continue;
                }
                if (off > 0) {
                    source->pending.keys_down[off++] = '\n';
                }
                off += (size_t)snprintf(source->pending.keys_down + off,
                                        sizeof(source->pending.keys_down) - off, "%s", name);
            }
            source->pending.keys_down[off] = '\0';
            source->pending.valid = 1;
            apply_pointer_plan(source, options, frames_shown + 1);
        }
        if (events.resized) {
            client_w = host_window_width(window);
            client_h = host_window_height(window);
            int avail_w = client_w - panel_w;
            /* Fractional nearest-neighbour zoom: the stage fills the window at
             * any size, pixel-exact when the factor lands on an integer. */
            double scale_x = stage_w > 0 ? (double)avail_w / (double)stage_w : 1.0;
            double scale_y = stage_h > 0 ? (double)client_h / (double)stage_h : 1.0;
            view_scale = scale_x < scale_y ? scale_x : scale_y;
            if (view_scale < 1.0) {
                view_scale = 1.0;
            }
            view_x = (int)((avail_w - stage_w * view_scale) / 2.0);
            view_y = (int)((client_h - stage_h * view_scale) / 2.0);
            if (lock != NULL) {
                RECT stage_rect;
                stage_rect.left = view_x;
                stage_rect.top = view_y;
                stage_rect.right = view_x + stage_w * view_scale;
                stage_rect.bottom = view_y + stage_h * view_scale;
                tw_lock_set_stage_rect(lock, &stage_rect);
            }
            free(client);
            client = (uint8_t *)malloc((size_t)client_w * (size_t)client_h * 4);
            if (client == NULL) {
                break;
            }
            /* The swap chain is client-sized and the stage's corner moved, so
             * the direct-present target has to follow. */
            host_render_attach_window(render, host_window_hwnd(window), client_w, client_h, view_x,
                                      view_y, err, sizeof(err));
        }
        if (events.click) {
            const uint8_t *ids = host_render_ids(render);
            /* Map the click back from presented pixels to the stage raster. */
            int stage_px = (events.mouse_x - view_x) / view_scale;
            int stage_py = (events.mouse_y - view_y) / view_scale;
            int picked = host_ui_pick(ids, stage_w, stage_h, stage_px, stage_py);
            if (picked >= 0) {
                ui.selected = picked;
            }
        }
        int stepped = 0;
        if (actions.step) {
            tw_debug_request_step(&debug);
        }
        double now = host_window_seconds();
        double delta = now - last_time;
        last_time = now;
        if (delta > 0.25) {
            delta = 0.25;
        }
        if (!tw_debug_is_paused(&debug)) {
            accumulator += delta * fps_target * ui.speed;
            int budget = 8;
            while (accumulator >= 1.0 && budget-- > 0) {
                accumulator -= 1.0;
                int have = trace_source_next(source, &frame, err, sizeof(err));
                if (have < 0) {
                    if (log_file != NULL) {
                        fprintf(log_file, "%8.2f s frame %d: lua error: %s\n",
                                host_window_seconds() - started, frame.frame, err);
                        fflush(log_file);
                    }
                    total_errors++;
                    status = 2;
                    running = 0;
                    break;
                }
                if (have == 0) {
                    if (options->loop) {
                        host_audio_stop_all(audio);
                        trace_source_rewind(source);
                        host_render_reset_pen(render);
                        host_frame_free(&frame);
                        host_frame_init(&frame);
                        have = trace_source_next(source, &frame, err, sizeof(err));
                        if (have <= 0) {
                            running = 0;
                            break;
                        }
                    } else {
                        running = 0;
                        break;
                    }
                }
                stepped = 1;
            }
        } else if (tw_debug_wants_step(&debug)) {
            int have = trace_source_next(source, &frame, err, sizeof(err));
            if (have < 0) {
                if (log_file != NULL) {
                    fprintf(log_file, "%8.2f s frame %d: lua error: %s\n",
                            host_window_seconds() - started, frame.frame, err);
                    fflush(log_file);
                }
                total_errors++;
            }
            if (have <= 0) {
                if (options->loop) {
                    host_audio_stop_all(audio);
                    trace_source_rewind(source);
                    host_render_reset_pen(render);
                    host_frame_free(&frame);
                    host_frame_init(&frame);
                    have = trace_source_next(source, &frame, err, sizeof(err));
                }
            }
            if (have <= 0) {
                running = 0;
            } else {
                stepped = 1;
            }
        }
        if (!running) {
            break;
        }
        double phase_start = host_window_seconds();
        if (stepped) {
            /* The addon recentres the pointer after every runtime step, so a
             * project sees the movement of the last frame and nothing more. */
            tw_mouse_end_step(&mouse, &options->tw);
            const tw_breakpoint *hit = NULL;
            tw_debug_after_step(&debug, &frame, &hit);
            ui.paused = tw_debug_is_paused(&debug);
        }
        /* Interpolation blends the previous frame into this one for drawing
         * only; the frame the engine produced is restored right after. */
        int blended = 0;
        if (options->tw.interpolation) {
            double alpha = accumulator;
            if (alpha < 0.0) {
                alpha = 0.0;
            }
            if (alpha > 1.0) {
                alpha = 1.0;
            }
            blended = tw_interp_apply(&interp, &frame, project, alpha);
        }
        /* Nothing on the CPU needs the pixels when no UI layer is drawing and
         * the view is 1:1: the frame can go from the render target to the
         * screen through the swapchain, with no readback and no blit. */
        int ui_pixels = host_ui_wants_pixels(&ui) || options->tw.debug;
        int bubble = options->draw_bubbles && host_render_needs_cpu(&frame);
        /* A screenshot reads the client raster, so keep the frame on the
         * readback path until the requested frame has been captured. */
        int screenshot_due = options->screenshot != NULL && !screenshot_taken;
        /* Pen work composites a stage-sized layer into the target and does not
         * match the offscreen raster when the target is the larger client
         * area, so a frame with pen ink takes the readback path, which is
         * pixel-identical to an offscreen render. */
        int pen_pixels = options->draw_pen && (frame.pen_count > 0 || host_render_pen_marks(render) > 0);
        int direct = host_render_has_present(render) && view_scale == 1.0 && !ui_pixels && !bubble &&
                     !screenshot_due && !pen_pixels;
        int render_status;
        if (direct) {
            render_status = host_render_frame(render, &frame, NULL, 0, err, sizeof(err));
        } else if (view_scale == 1.0) {
            /* 1:1: render straight into the client buffer at the stage's
             * origin, so the zoom pass has nothing to do. */
            uint8_t *dst = client + ((size_t)view_y * (size_t)client_w + (size_t)view_x) * 4;
            render_status =
                host_render_frame(render, &frame, dst, client_w * 4, err, sizeof(err));
        } else {
            render_status = host_render_frame(render, &frame, stage, 0, err, sizeof(err));
        }
        if (blended) {
            tw_interp_restore(&interp, &frame);
        }
        if (options->tw.interpolation) {
            tw_interp_capture(&interp, &frame);
        }
        if (render_status != 0) {
            ui.error = err;
            memset(stage, 0, (size_t)stage_w * (size_t)stage_h * 4);
            if (!direct && view_scale == 1.0) {
                uint8_t *dst = client + ((size_t)view_y * (size_t)client_w + (size_t)view_x) * 4;
                for (int row = 0; row < stage_h; row++) {
                    memset(dst + (size_t)row * (size_t)client_w * 4, 0, (size_t)stage_w * 4);
                }
            }
        } else {
            ui.error = NULL;
        }
        /* --presented must read the back buffer the window is about to show,
         * i.e. before Present flips it: after the flip the texture object is
         * reused for the next frame and only holds clears. */
        if (options->presented != NULL && !presented_taken && render_status == 0 &&
            frame.frame >= options->screenshot_frame) {
            uint8_t *shot = (uint8_t *)malloc((size_t)client_w * (size_t)client_h * 4);
            if (shot != NULL) {
                int read_rc = -1;
                if (direct) {
                    read_rc = host_render_read_presented(render, shot, client_w * 4);
                } else if (view_scale == 1.0) {
                    memcpy(shot, client, (size_t)client_w * (size_t)client_h * 4);
                    read_rc = 0;
                }
                /* Write the stage rectangle, so the file is directly comparable
                 * with an offscreen render of the same frame. */
                int write_rc = -1;
                if (read_rc == 0) {
                    uint8_t *stage_shot =
                        (uint8_t *)malloc((size_t)stage_w * (size_t)stage_h * 4);
                    if (stage_shot != NULL) {
                        for (int row = 0; row < stage_h; row++) {
                            memcpy(stage_shot + (size_t)row * (size_t)stage_w * 4,
                                   shot + ((size_t)(row + view_y) * (size_t)client_w +
                                           (size_t)view_x) * 4,
                                   (size_t)stage_w * 4);
                        }
                        write_rc = host_image_write_png(options->presented, stage_shot, stage_w,
                                                        stage_h);
                        free(stage_shot);
                    }
                }
                printf("presented: %s (frame %d) direct %d read %d write %d\n",
                       options->presented, frame.frame, direct, read_rc, write_rc);
                free(shot);
                presented_taken = 1;
            }
        }
        if (profiling) {
            prof_render += (host_window_seconds() - phase_start) * 1000.0;
            phase_start = host_window_seconds();
        }
        dispatch_sounds(audio, &frame, project, log_file, started, &total_errors);
        if (direct) {
            if (host_render_present(render) != 0) {
                /* The swapchain went away (a lost device, a mode change). Fall
                 * back to the readback path from the next frame on. */
                host_render_attach_window(render, NULL, 0, 0, 0, 0, err, sizeof(err));
            }
            if (profiling) {
                prof_blit += (host_window_seconds() - phase_start) * 1000.0;
                phase_start = host_window_seconds();
            }
        } else {
            if (view_scale != 1.0) {
                memset(client, 0, (size_t)client_w * (size_t)client_h * 4);
                /* Nearest-neighbour zoom of the stage raster: exact pixel
                 * doubling at integer factors (row-run copy), even replication
                 * at fractional ones so any window size fills. */
                int blit_rows = (int)(stage_h * view_scale);
                int blit_cols = (int)(stage_w * view_scale);
                if (view_scale == (double)(int)view_scale) {
                    int zoom = (int)view_scale;
                    for (int row = 0; row < blit_rows; row++) {
                        int dy = view_y + row;
                        if (dy < 0 || dy >= client_h) {
                            continue;
                        }
                        const uint8_t *src = stage + (size_t)(row / zoom) * stage_w * 4;
                        uint8_t *dst = client + (size_t)dy * client_w * 4 + view_x * 4;
                        for (int col = 0; col < stage_w; col++) {
                            uint32_t px;
                            memcpy(&px, src, 4);
                            for (int z = 0; z < zoom && view_x + col * zoom + z < client_w; z++) {
                                memcpy(dst, &px, 4);
                                dst += 4;
                            }
                            src += 4;
                        }
                    }
                } else {
                    for (int row = 0; row < blit_rows; row++) {
                        int dy = view_y + row;
                        if (dy < 0 || dy >= client_h) {
                            continue;
                        }
                        int srow = (int)((double)row / view_scale);
                        if (srow >= stage_h) {
                            srow = stage_h - 1;
                        }
                        const uint8_t *src_row = stage + (size_t)srow * stage_w * 4;
                        uint8_t *dst_row = client + (size_t)dy * client_w * 4;
                        for (int col = 0; col < blit_cols; col++) {
                            int dx = view_x + col;
                            if (dx < 0 || dx >= client_w) {
                                continue;
                            }
                            int scol = (int)((double)col / view_scale);
                            if (scol >= stage_w) {
                                scol = stage_w - 1;
                            }
                            memcpy(dst_row + (size_t)dx * 4, src_row + (size_t)scol * 4, 4);
                        }
                    }
                }
            } else if (client_w > stage_w) {
                /* The render filled the stage area; only the panel column is
                 * still whatever the last frame left there. */
                for (int row = 0; row < client_h; row++) {
                    memset(client + ((size_t)row * (size_t)client_w + (size_t)stage_w) * 4, 0,
                           (size_t)(client_w - stage_w) * 4);
                }
            }
            if (profiling) {
                prof_blit += (host_window_seconds() - phase_start) * 1000.0;
                phase_start = host_window_seconds();
            }
            ui.fps = fps_measured;
            ui.mouse_x = tw_mouse_scratch_x(&mouse, &options->tw);
            ui.mouse_y = tw_mouse_scratch_y(&mouse, &options->tw);
            ui.mouse_down = tw_mouse_down(&mouse);
            ui.mouse_locked = lock != NULL && tw_lock_active(lock);
            ui.username = options->tw.username;
            ui.settings = settings_line;
            if (options->tw.debug) {
                /* The debugger panel owns the right-hand column; host_ui keeps
                 * the overlay, the selection box and the help card. */
                int saved_inspector = ui.show_inspector;
                int saved_threads = ui.show_threads;
                ui.show_inspector = 0;
                ui.show_threads = 0;
                host_ui_draw(client, client_w, client_h, stage_w * view_scale,
                             stage_h * view_scale, project, &frame, &ui);
                ui.show_inspector = saved_inspector;
                ui.show_threads = saved_threads;
                debug_ui.fps = ui.fps;
                tw_debug_ui_draw(client, client_w, client_h, stage_w * view_scale, project, &frame,
                                 &debug, &debug_ui);
            } else {
                host_ui_draw(client, client_w, client_h, stage_w * view_scale,
                             stage_h * view_scale, project, &frame, &ui);
            }
            if (profiling) {
                prof_ui += (host_window_seconds() - phase_start) * 1000.0;
                phase_start = host_window_seconds();
            }
            host_window_present(window, client, client_w, client_h);
            if (profiling) {
                prof_present += (host_window_seconds() - phase_start) * 1000.0;
            }
        }
        double frame_ms = (host_window_seconds() - frame_start) * 1000.0;
        frame_ms_sum += frame_ms;
        if (frame_ms > frame_ms_worst) {
            frame_ms_worst = frame_ms;
        }
        if (frame.target_count > peak_targets) {
            peak_targets = frame.target_count;
        }
        if (frame.thread_count > peak_threads) {
            peak_threads = frame.thread_count;
        }
        if (log_file != NULL) {
            double elapsed = host_window_seconds() - started;
            if (frame_ms > 50.0) {
                fprintf(log_file, "%8.2f s frame %d: slow frame %.1f ms\n", elapsed, frame.frame,
                        frame_ms);
            }
            if (frame.target_count != last_seen_targets ||
                frame.thread_count != last_seen_threads) {
                fprintf(log_file, "%8.2f s frame %d: targets %d threads %d\n", elapsed, frame.frame,
                        frame.target_count, frame.thread_count);
                last_seen_targets = frame.target_count;
                last_seen_threads = frame.thread_count;
            }
            int missing_now = host_render_missing_count(render);
            while (last_seen_missing < missing_now) {
                const host_missing_asset *m = host_render_missing(render, last_seen_missing);
                fprintf(log_file, "%8.2f s frame %d: %s target \"%s\" costume \"%s\": %s\n", elapsed,
                        frame.frame,
                        strstr(m->reason, "decoded to no visible pixels") != NULL ? "empty-asset"
                                                                                 : "missing-asset",
                        m->target, m->costume, m->reason);
                total_errors++;
                last_seen_missing++;
            }
            fflush(log_file);
        }
        host_crash_note_frame(frame.frame);
        frames_shown++;
        fps_accum += delta;
        fps_frames++;
        if (fps_accum >= 0.25) {
            fps_measured = fps_frames / fps_accum;
            fps_accum = 0.0;
            fps_frames = 0;
            if (host_window_seconds() - last_status >= 0.5) {
                last_status = host_window_seconds();
                printf("\rframe %d | %5.1f fps | %5.1f ms | tgt %d | thr %d   ", frame.frame,
                       fps_measured, frames_shown > 0 ? frame_ms_sum / frames_shown : 0.0,
                       frame.target_count, frame.thread_count);
                fflush(stdout);
            }
        }
        if (options->screenshot != NULL && !screenshot_taken &&
            frame.frame >= options->screenshot_frame) {
            if (host_image_write_png(options->screenshot, client, client_w, client_h) == 0) {
                printf("screenshot: %s (frame %d)\n", options->screenshot, frame.frame);
            }
            screenshot_taken = 1;
        }
        /* --presented captures exactly what the window shows: the swap chain's
         * back buffer after present, read back through the renderer. It is the
         * oracle for "the window equals the offscreen render". */
        if (options->frames > 0 && frames_shown >= options->frames) {
            break;
        }
    }
    if (profiling && frames_shown > 0) {
        double paint_ms = 0.0;
        long paint_count = 0;
        host_window_paint_stats(window, &paint_ms, &paint_count);
        fprintf(stderr,
                "profile: %d frames, per-frame render %.2f ms, blit %.2f ms, ui %.2f ms, "
                "present %.2f ms, paint %.2f ms over %ld paints\n",
                frames_shown, prof_render / frames_shown, prof_blit / frames_shown,
                prof_ui / frames_shown, prof_present / frames_shown, paint_ms, paint_count);
    }
    host_frame_free(&frame);
    tw_interp_free(&interp);
    host_audio_stop_all(audio);
    if (lock != NULL) {
        host_window_set_mouse_hook(window, NULL, NULL);
        tw_lock_destroy(lock);
    }
    host_audio_destroy(audio);
    printf("\nframes: %d | avg frame %.1f ms | worst %.1f ms | peak targets %d | "
           "peak threads %d | errors %d\n",
           frames_shown, frames_shown > 0 ? frame_ms_sum / frames_shown : 0.0, frame_ms_worst,
           peak_targets, peak_threads, total_errors);
    for (int i = 0; i < host_render_missing_count(render); i++) {
        const host_missing_asset *m = host_render_missing(render, i);
        fprintf(stderr, "%s: target \"%s\" costume \"%s\": %s\n",
                strstr(m->reason, "decoded to no visible pixels") != NULL ? "empty-asset"
                                                                          : "missing-asset",
                m->target, m->costume, m->reason);
    }
    if (log_file != NULL) {
        PROCESS_MEMORY_COUNTERS pmc;
        unsigned long peak_kb = 0;
        pmc.cb = sizeof(pmc);
        if (K32GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
            peak_kb = (unsigned long)(pmc.PeakWorkingSetSize / 1024);
        }
        fprintf(log_file, "exit: frames %d, avg %.1f ms, worst %.1f ms, peak targets %d, "
                          "peak threads %d, peak memory %lu KB, errors %d\n",
                frames_shown, frames_shown > 0 ? frame_ms_sum / frames_shown : 0.0,
                frame_ms_worst, peak_targets, peak_threads, peak_kb, total_errors);
        fclose(log_file);
    }
    free(stage);
    free(client);
    free(ui.panel_cache);
    host_window_destroy(window);
    host_render_destroy(render);
    return status;
}

static int parse_int(const char *text, int fallback)
{
    if (text == NULL) {
        return fallback;
    }
    char *end = NULL;
    long value = strtol(text, &end, 10);
    if (end == text) {
        return fallback;
    }
    return (int)value;
}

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
        if (host_project_load(payload->extract_dir, &project, err, sizeof(err)) != 0) {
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
    options.renderer = 1; /* GPU with the loud no-device fallback to CPU */
    options.ui_overlay = 0;
    options.ui_inspector = 0;
    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (strcmp(arg, "--frames") == 0 && i + 1 < argc) {
            options.frames = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--scale") == 0 && i + 1 < argc) {
            options.scale = parse_int(argv[++i], 1);
        } else if (strcmp(arg, "--no-window") == 0) {
            options.window = 0;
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
    /* A live payload carries the project and no trace: the packaged game
     * runs the decompiled Lua in the engine, exactly like `scratchhost run
     * DIR --live` does. A trace payload replays its recorded frames. */
    if (payload->trace == NULL) {
#ifdef S2L_HAVE_ENGINE
        if (payload->sb3 == NULL || payload->sb3_len == 0) {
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
           "                 [--start-at F] [--window|--no-window] [--scale S]\n"
           "                 [--renderer cpu|gpu] [--no-pen] [--no-bubbles] [--loop]\n"
           "                 [--live] [--trace-lists] [--overlay] [--inspector]\n"
           "                 [--screenshot FILE --screenshot-frame N] [--log FILE]\n"
           "  scratchhost render <project.sb3|dir> --trace FILE --frames N [--start-at F]\n"
           "                 --out DIR [--scale S] [--ids] [--renderer cpu|gpu]\n"
           "                 [--no-pen] [--no-bubbles] [--allow-missing]\n"
           "  scratchhost build <project.sb3> -o Game.exe\n"
           "  scratchhost version\n"
           "\n"
           "Defaults: GPU renderer (loud CPU fallback), no debug UI. The project owns\n"
           "the keyboard; press the debug toggle (F1, or the first unused key) to open\n"
           "the debug layer, then O overlay, I inspector, T threads, H help, Space\n"
           "pause, N/Right step, 1-4 speed, R restart, B breakpoint, V pin, L clear log,\n"
           "Tab next target. Esc closes the debug layer; Esc again quits the window.\n"
           "--overlay/--inspector show those panels at startup; --debug opens the debug\n"
           "layer and the debugger panel.\n"
           "A trace file is a recorded frame source (docs/SPEC.md 4.1 plus the host\n"
           "extensions in host_engine.h). Live play needs the engine linked in.\n");
}

int main(int argc, char **argv)
{
    s_startup_t0 = host_window_seconds();
    crash_install();
    startup_mark("crash-install");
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
    options.renderer = 1; /* GPU with the loud no-device fallback to CPU */
    options.ui_overlay = 0;
    options.ui_inspector = 0;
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
        } else if (strcmp(arg, "--clicks") == 0 && i + 1 < argc) {
            options.clicks = argv[++i];
        } else if (strcmp(arg, "--pick") == 0 && i + 1 < argc) {
            options.pick_xy = argv[++i];
        } else if (strcmp(arg, "--hidden") == 0) {
            options.hidden = 1;
        } else if (strcmp(arg, "--presented") == 0 && i + 1 < argc) {
            options.presented = argv[++i];
        } else if (strcmp(arg, "--mouse") == 0 && i + 1 < argc) {
            options.mouse_xy = argv[++i];
        } else if (strcmp(arg, "--hold-mouse") == 0) {
            options.hold_mouse = 1;
        } else if (strcmp(arg, "--live") == 0) {
            options.live = 1;
        } else if (strcmp(arg, "--trace-lists") == 0) {
            options.trace_lists = 1;
        } else if (strcmp(arg, "--quiet") == 0) {
            options.quiet = 1;
        } else if (strcmp(arg, "--stats") == 0) {
            options.stats = 1;
            options.draw_ids = 1;
        } else if (strcmp(arg, "--screenshot") == 0 && i + 1 < argc) {
            options.screenshot = argv[++i];
        } else if (strcmp(arg, "--screenshot-frame") == 0 && i + 1 < argc) {
            options.screenshot_frame = parse_int(argv[++i], 0);
        } else if (strcmp(arg, "--log") == 0 && i + 1 < argc) {
            options.log_path = argv[++i];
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
        if (GetModuleFileNameA(NULL, exe_path, MAX_PATH) == 0) {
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
    host_project project;
    if (host_project_load(path, &project, err, sizeof(err)) != 0) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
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

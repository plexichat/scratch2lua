#include "host_keys.h"

#if !defined(_WIN32)
#include "host_posix.h"
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_run.h"
#include "host_trace_source.h"
#include "host_image.h"

static double s_startup_t0;

static int startup_profiling(void)
{
    static int on = -1;
    if (on < 0) {
        on = getenv("S2L_PROFILE") != NULL;
    }
    return on;
}

void startup_begin(void)
{
    s_startup_t0 = host_window_seconds();
}

void startup_mark(const char *what)
{
    if (startup_profiling()) {
        fprintf(stderr, "startup: %-12s %7.1f ms\n", what,
                (host_window_seconds() - s_startup_t0) * 1000.0);
    }
}

int parse_int(const char *text, int fallback)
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

void apply_key_plan(trace_source *source, const run_options *options, int index)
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

/* An answer plan is "frame:text,frame:text,..." and delivers text on the step
 * that produces the given 0-based frame. Text may contain spaces; commas split
 * entries and the first colon separates the frame index from the text. */
static int answer_plan_fill(const char *plan, int index, char *out, size_t out_size)
{
    int matched = 0;
    const char *p = plan;
    if (out_size == 0) {
        return 0;
    }
    out[0] = '\0';
    while (*p != '\0') {
        const char *comma = strchr(p, ',');
        size_t len = comma != NULL ? (size_t)(comma - p) : strlen(p);
        char spec[512];
        if (len < sizeof(spec)) {
            memcpy(spec, p, len);
            spec[len] = '\0';
            char *colon = strchr(spec, ':');
            if (colon != NULL) {
                *colon = '\0';
                if (parse_int(spec, -1) == index) {
                    const char *text = colon + 1;
                    size_t text_len = strlen(text);
                    if (text_len > 0) {
                        size_t copy = text_len < out_size - 1 ? text_len : out_size - 1;
                        memcpy(out, text, copy);
                        out[copy] = '\0';
                        matched = 1;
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

void apply_answer_plan(trace_source *source, const run_options *options, int index)
{
    if (options->answers == NULL || source->live == NULL) {
        return;
    }
    char text[256];
    if (answer_plan_fill(options->answers, index, text, sizeof(text)) == 0) {
        return;
    }
    snprintf(source->pending.answer, sizeof(source->pending.answer), "%s", text);
    source->pending.valid = 1;
}

/* --answer TEXT: answer the first pending ask once, on the step after the
 * frame that carries the question. */
void apply_auto_answer(trace_source *source, const run_options *options, const host_frame *frame,
                       int *answered)
{
    if (options->answer == NULL || answered == NULL || *answered || source->live == NULL ||
        frame == NULL || frame->question == NULL || frame->question[0] == '\0') {
        return;
    }
    snprintf(source->pending.answer, sizeof(source->pending.answer), "%s", options->answer);
    source->pending.valid = 1;
    *answered = 1;
}

int host_rect_contains(double px, double py, double x, double y, double w, double h)
{
    return px >= x && py >= y && px < x + w && py < y + h;
}

/* Scratch Addons' Alt+X pause shortcut: Alt held while X goes down. */
int host_pause_shortcut(const host_window_events *events)
{
    if (events == NULL) {
        return 0;
    }
    int alt = events->key_down[VK_MENU] || events->key_down[VK_LMENU] || events->key_down[VK_RMENU];
    return alt && events->key_pressed['X'];
}

/* Client pixel to stage pixel: the inverse of the layout transform, so a
 * pointer over the stage at any zoom reads the stage coordinate drawn there. */
double host_stage_from_client(int client_px, int view_origin, double scale)
{
    if (scale < 1.0) {
        scale = 1.0;
    }
    return (double)(client_px - view_origin) / scale;
}

/* Lay the stage out inside the client area: the largest whole-number zoom that
 * fits (pixel-exact, nothing resampled), centred and letterboxed, with the UI
 * column, when there is one, taken off the right. Used at open and on every
 * resize so the window and the frame always agree about the zoom. */
void host_compute_layout(int client_w, int client_h, int stage_w, int stage_h, int panel_w,
                         double *scale, int *view_x, int *view_y)
{
    int avail_w = client_w - panel_w;
    if (avail_w < 1) {
        avail_w = 1;
    }
    if (stage_w < 1 || stage_h < 1) {
        *scale = 1.0;
        *view_x = 0;
        *view_y = 0;
        return;
    }
    double fit_x = (double)avail_w / (double)stage_w;
    double fit_y = (double)client_h / (double)stage_h;
    double zoom = fit_x < fit_y ? fit_x : fit_y;
    int whole = (int)zoom;
    if (whole < 1) {
        whole = 1;
    }
    *scale = (double)whole;
    *view_x = (avail_w - stage_w * whole) / 2;
    *view_y = (client_h - stage_h * whole) / 2;
}

/* ---- ask box input ---- */

void host_ask_input_clear(host_ask_input *ask)
{
    if (ask == NULL) {
        return;
    }
    ask->len = 0;
    ask->text[0] = '\0';
}

void host_ask_input_init(host_ask_input *ask, const char *prefill)
{
    if (ask == NULL) {
        return;
    }
    memset(ask, 0, sizeof(*ask));
    if (prefill != NULL) {
        snprintf(ask->text, sizeof(ask->text), "%s", prefill);
        ask->len = (int)strlen(ask->text);
    }
}

void host_ask_input_reset(host_ask_input *ask, const char *prefill)
{
    if (ask == NULL) {
        return;
    }
    int was_asking = ask->was_asking;
    host_ask_input_init(ask, prefill);
    ask->was_asking = was_asking;
}

int host_ask_input_asking(const host_frame *frame)
{
    return frame != NULL && frame->question != NULL && frame->question[0] != '\0';
}

/* Clear the typed text when a question stops being pending, but keep a
 * pre-filled buffer while no question has appeared yet. */
void host_ask_input_sync(host_ask_input *ask, int asking)
{
    if (ask == NULL) {
        return;
    }
    if (!asking && ask->was_asking) {
        host_ask_input_clear(ask);
    }
    ask->was_asking = asking ? 1 : 0;
}

/* Apply the polled WM_CHAR text to the ask box. Returns 1 when Enter was
 * pressed (WM_CHAR 13 or VK_RETURN). */
int host_ask_input_type(host_ask_input *ask, const host_window_events *events)
{
    if (ask == NULL || events == NULL) {
        return 0;
    }
    int submit = 0;
    for (int i = 0; i < events->text_len; i++) {
        unsigned char ch = (unsigned char)events->text[i];
        if (ch >= 32 && ch <= 126) {
            if (ask->len < (int)sizeof(ask->text) - 1) {
                ask->text[ask->len++] = (char)ch;
                ask->text[ask->len] = '\0';
            }
        } else if (ch == 8) {
            if (ask->len > 0) {
                ask->text[--ask->len] = '\0';
            }
        } else if (ch == 13) {
            submit = 1;
        }
    }
    if (events->key_pressed[VK_RETURN]) {
        submit = 1;
    }
    return submit;
}

/* ---- window diagnostics ---- */

void host_window_log_init(host_window_log *log)
{
    if (log == NULL) {
        return;
    }
    memset(log, 0, sizeof(*log));
    log->last_paused = -1;
}

void host_window_log_frame(host_window_log *log, FILE *file, const host_frame *frame, int paused,
                           double elapsed, const host_chrome_rect *pause_rect,
                           const host_chrome_rect *stage_rect)
{
    if (log == NULL || file == NULL || frame == NULL) {
        return;
    }
    if (!log->logged_controls && pause_rect != NULL) {
        fprintf(file, "controls: pause rect %.0f,%.0f %.0fx%.0f\n", pause_rect->x, pause_rect->y,
                pause_rect->w, pause_rect->h);
        log->logged_controls = 1;
    }
    if (!log->logged_stage && stage_rect != NULL) {
        fprintf(file, "controls: stage rect %.0f,%.0f %.0fx%.0f\n", stage_rect->x, stage_rect->y,
                stage_rect->w, stage_rect->h);
        log->logged_stage = 1;
    }
    const char *answer_now = frame->answer != NULL ? frame->answer : "";
    if (strcmp(answer_now, log->last_answer) != 0) {
        fprintf(file, "%8.2f s frame %d: answer \"%s\"\n", elapsed, frame->frame, answer_now);
        snprintf(log->last_answer, sizeof(log->last_answer), "%s", answer_now);
    }
    const char *question_now = frame->question != NULL ? frame->question : "";
    if (strcmp(question_now, log->last_question) != 0) {
        if (question_now[0] != '\0') {
            fprintf(file, "%8.2f s frame %d: question \"%s\"\n", elapsed, frame->frame,
                    question_now);
        } else {
            fprintf(file, "%8.2f s frame %d: question cleared\n", elapsed, frame->frame);
        }
        snprintf(log->last_question, sizeof(log->last_question), "%s", question_now);
    }
    int paused_now = paused ? 1 : 0;
    if (paused_now != log->last_paused) {
        fprintf(file, "%8.2f s frame %d: paused %d\n", elapsed, frame->frame, paused_now);
        log->last_paused = paused_now;
    }
}

void host_window_set_paused(tw_debug *debug, host_audio *audio, int paused)
{
    tw_debug_set_paused(debug, paused);
    if (paused) {
        host_audio_stop_all(audio);
    }
}

/* Dispatch a frame's sound events to the mixer. Voice ids are not tracked
 * per target yet; stop_all on a restart covers the common cases. Failures
 * are logged and counted so the exit block reports them. */
void host_dispatch_sounds(host_audio *audio, const host_frame *frame, const host_project *project,
                          FILE *log_file, double started, int *errors)
{
    if (frame->sound_count == 0) {
        return;
    }
    if (log_file != NULL) {
        for (int i = 0; i < frame->sound_count; i++) {
            fprintf(log_file, "%8.2f s frame %d: sound %s\n",
                    host_window_seconds() - started, frame->frame, frame->sounds[i].asset);
        }
        fflush(log_file);
    }
    if (audio == NULL) {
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
#if defined(_WIN32)
            CreateDirectoryA(copy, NULL); /* already exists: harmless */
#else
            host_mkdir(copy); /* already exists: harmless */
#endif
            copy[i] = saved;
        }
    }
}

int write_png(const char *dir, const char *prefix, int index, const uint8_t *rgba, int width,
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

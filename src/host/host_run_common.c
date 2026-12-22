#define WIN32_LEAN_AND_MEAN
#include <windows.h>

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

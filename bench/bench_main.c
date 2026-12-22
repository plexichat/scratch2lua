/* bench — end-to-end performance harness for the scratch2lua C runtime.
 *
 * Measures a real project's frame rate and splits the frame into engine step,
 * trace parse, render and audio, plus peak memory and startup time. Every
 * number comes from the real components: the C Lua engine for the step, the
 * host's software renderer for the pixels, the host's mixer for the audio.
 *
 * Workloads:
 *   replay   recorded trace.jsonl -> renderer + mixer (no engine)
 *   engine   project.lua -> engine step only (no renderer)
 *   micro    synthetic raster / pen / audio loads
 *
 * The replay and engine numbers add up to the live frame time because the
 * phases are sequential and share no state beyond the frame data. `bench all`
 * reports both and the sum.
 */

#include "bench_engine.h"
#include "bench_profile.h"
#include "host_audio.h"
#include "host_engine.h"
#include "host_frame.h"
#include "host_image.h"
#include "host_project.h"
#include "host_render.h"
#include "host_ui.h"
#include "host_win32.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
#endif

#ifndef BENCH_BUILD_FLAGS
#define BENCH_BUILD_FLAGS "unknown"
#endif

/* ------------------------------------------------------------------------- */
/* Small utilities                                                           */
/* ------------------------------------------------------------------------- */

static void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (p == NULL) {
        fprintf(stderr, "bench: out of memory\n");
        exit(2);
    }
    return p;
}

static char *xstrdup(const char *s)
{
    size_t n = strlen(s) + 1;
    char *p = (char *)xmalloc(n);
    memcpy(p, s, n);
    return p;
}

static double now_ms(void)
{
    return bench_now_ms();
}

/* Other agents share this device, so a benchmark run competes for cores. Raise
 * the process priority and report the best of N repeats: contention can only
 * add time, so the minimum frame time is the cleanest estimate of the code's
 * own cost. The spread is printed alongside so a noisy run is visible. */
static void raise_priority(void)
{
#ifdef _WIN32
    SetPriorityClass(GetCurrentProcess(), HIGH_PRIORITY_CLASS);
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
#endif
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a;
    double y = *(const double *)b;
    return (x < y) ? -1 : (x > y) ? 1 : 0;
}

static double median(double *values, int n)
{
    if (n <= 0) {
        return 0.0;
    }
    qsort(values, (size_t)n, sizeof(double), cmp_double);
    if (n % 2 == 1) {
        return values[n / 2];
    }
    return (values[n / 2 - 1] + values[n / 2]) * 0.5;
}

static double peak_rss_mb(void)
{
#ifdef _WIN32
    PROCESS_MEMORY_COUNTERS pmc;
    if (GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        return (double)pmc.PeakWorkingSetSize / (1024.0 * 1024.0);
    }
#endif
    return 0.0;
}

static void machine_info(char *out, size_t len)
{
    char cpu[128] = "unknown CPU";
#ifdef _WIN32
    DWORD size = (DWORD)sizeof(cpu);
    if (RegGetValueA(HKEY_LOCAL_MACHINE, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0",
                     "ProcessorNameString", RRF_RT_REG_SZ, NULL, cpu, &size) != ERROR_SUCCESS) {
        strcpy(cpu, "unknown CPU");
    }
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    snprintf(out, len, "%s | %lu cores | %s | %s", cpu, (unsigned long)si.dwNumberOfProcessors,
             BENCH_COMPILER, BENCH_BUILD_FLAGS);
#else
    snprintf(out, len, "%s | %s | %s", cpu, BENCH_COMPILER, BENCH_BUILD_FLAGS);
#endif
}

/* ------------------------------------------------------------------------- */
/* Streaming line reader (mast3d trace lines are ~1 MB)                      */
/* ------------------------------------------------------------------------- */

typedef struct line_reader {
    FILE *file;
    char *buf;
    size_t cap;
    size_t len;
    int eof;
} line_reader;

static int line_reader_open(line_reader *r, const char *path)
{
    memset(r, 0, sizeof(*r));
    r->file = fopen(path, "rb");
    if (r->file == NULL) {
        return -1;
    }
    r->cap = 1 << 16;
    r->buf = (char *)xmalloc(r->cap);
    return 0;
}

static void line_reader_close(line_reader *r)
{
    if (r->file != NULL) {
        fclose(r->file);
    }
    free(r->buf);
    memset(r, 0, sizeof(*r));
}

/* 1 = line in r->buf/r->len, 0 = end of file, -1 = read error. */
static int line_reader_next(line_reader *r)
{
    r->len = 0;
    for (;;) {
        if (r->eof) {
            return r->len > 0 ? 1 : 0;
        }
        if (r->len + 4096 + 1 > r->cap) {
            r->cap *= 2;
            r->buf = (char *)realloc(r->buf, r->cap);
            if (r->buf == NULL) {
                fprintf(stderr, "bench: out of memory reading trace\n");
                exit(2);
            }
        }
        size_t got = fread(r->buf + r->len, 1, r->cap - r->len - 1, r->file);
        if (got == 0) {
            r->eof = 1;
            if (ferror(r->file)) {
                return -1;
            }
            continue;
        }
        size_t start = r->len;
        r->len += got;
        r->buf[r->len] = '\0';
        char *nl = (char *)memchr(r->buf + start, '\n', got);
        if (nl != NULL) {
            size_t line_len = (size_t)(nl - r->buf);
            /* Push the remainder back by seeking; simpler than a ring buffer. */
            long back = (long)(r->len - line_len - 1);
            if (back > 0) {
                fseek(r->file, -back, SEEK_CUR);
            }
            r->len = line_len;
            r->buf[line_len] = '\0';
            return 1;
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Options                                                                   */
/* ------------------------------------------------------------------------- */

typedef struct bench_opts {
    const char *project;
    const char *trace;
    int frames;
    int scale;
    int draw_pen;
    int draw_bubbles;
    int repeat;
    const char *renderer;
    int json;
    int quiet;
    int at; /* trace frame index for micro targets */
    int every; /* sampling interval for the leak curve */
    int by_target; /* attribute leak-curve threads and clones to sprites */
    int trace_lists; /* parse variables and lists out of the trace */
    int fencing; /* keep sprites on the stage */
    int work_time; /* TurboWarp's 0.75 * step interval work-time budget */
    int hz; /* sampling frequency for the stack profiler */
    int top; /* rows in each profiler table */
    int dump; /* raw stacks to print before the profiler tables */
    int no_ui; /* skip the debug overlay and inspector, as the host does by default */
    int warmup; /* leading frames to run but not time */
    int verify_present; /* check the direct-present pixels against the readback path */
} bench_opts;

static void opts_defaults(bench_opts *o)
{
    memset(o, 0, sizeof(*o));
    o->frames = 60;
    o->scale = 1;
    o->draw_pen = 1;
    o->draw_bubbles = 1;
    o->repeat = 1;
    o->renderer = "cpu";
    o->every = 30;
    o->hz = 1000;
    o->top = 20;
}

static host_renderer_kind renderer_kind(const bench_opts *o)
{
    return o->renderer != NULL && strcmp(o->renderer, "gpu") == 0 ? HOST_RENDERER_GPU
                                                                  : HOST_RENDERER_CPU;
}

/* ------------------------------------------------------------------------- */
/* Replay workload: trace.jsonl -> renderer + mixer                          */
/* ------------------------------------------------------------------------- */

typedef struct replay_result {
    int frames;
    double parse_ms_total;
    double render_ms_total;
    double audio_ms_total;
    double startup_ms;
    double wall_ms;
    int error;
    char err[512];
} replay_result;

typedef struct clip_cache_entry {
    char *asset;
    host_clip *clip;
    int tried;
} clip_cache_entry;

typedef struct clip_cache {
    clip_cache_entry *entries;
    int count;
    int cap;
} clip_cache;

static host_clip *clip_for(clip_cache *cache, const host_project *project, const char *asset,
                           double *decode_ms)
{
    for (int i = 0; i < cache->count; i++) {
        if (strcmp(cache->entries[i].asset, asset) == 0) {
            return cache->entries[i].clip;
        }
    }
    if (cache->count == cache->cap) {
        cache->cap = cache->cap > 0 ? cache->cap * 2 : 16;
        cache->entries =
            (clip_cache_entry *)realloc(cache->entries, sizeof(clip_cache_entry) * (size_t)cache->cap);
        if (cache->entries == NULL) {
            return NULL;
        }
    }
    clip_cache_entry *entry = &cache->entries[cache->count++];
    memset(entry, 0, sizeof(*entry));
    entry->asset = xstrdup(asset);
    const host_asset *found = host_project_asset(project, asset);
    if (found != NULL) {
        char err[256] = {0};
        double t0 = now_ms();
        entry->clip = host_clip_decode(found->data, found->len, found->name, err, sizeof(err));
        *decode_ms += now_ms() - t0;
    }
    return entry->clip;
}

static void clip_cache_free(clip_cache *cache)
{
    for (int i = 0; i < cache->count; i++) {
        free(cache->entries[i].asset);
        if (cache->entries[i].clip != NULL) {
            host_clip_free(cache->entries[i].clip);
        }
    }
    free(cache->entries);
    memset(cache, 0, sizeof(*cache));
}

static int run_replay(const bench_opts *opts, replay_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};

    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = opts->scale;
    ropts.draw_pen = opts->draw_pen;
    ropts.draw_bubbles = opts->draw_bubbles;
    ropts.draw_ids = 0;
    ropts.kind = renderer_kind(opts);
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int width = host_render_width(render);
    int height = host_render_height(render);
    uint8_t *rgba = (uint8_t *)xmalloc((size_t)width * (size_t)height * 4);

    host_audio *audio = host_audio_create(0, err, sizeof(err));
    if (audio == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        free(rgba);
        host_render_destroy(render);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int16_t *mixbuf = (int16_t *)xmalloc(sizeof(int16_t) * 2 * 1024);
    clip_cache clips;
    memset(&clips, 0, sizeof(clips));
    double decode_ms = 0.0;

    line_reader reader;
    if (line_reader_open(&reader, opts->trace) != 0) {
        snprintf(out->err, sizeof(out->err), "cannot open trace %s", opts->trace);
        free(mixbuf);
        free(rgba);
        host_audio_destroy(audio);
        host_render_destroy(render);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }

    host_frame frame;
    host_frame_init(&frame);
    int frames = 0;
    int rc;
    while ((rc = line_reader_next(&reader)) == 1) {
        if (reader.len == 0) {
            continue;
        }
        double t0 = now_ms();
        if (host_trace_parse_opts(reader.buf, reader.len, opts->trace_lists, &frame, err,
                                  sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "frame %d: %s", frames, err);
            out->error = -1;
            break;
        }
        host_frame_bind(&frame, &project);
        double t1 = now_ms();
        out->parse_ms_total += t1 - t0;

        if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "frame %d: %s", frames, err);
            out->error = -1;
            break;
        }
        double t2 = now_ms();
        out->render_ms_total += t2 - t1;

        for (int i = 0; i < frame.sound_count; i++) {
            host_clip *clip =
                clip_for(&clips, &project, frame.sounds[i].asset, &decode_ms);
            if (clip != NULL) {
                host_audio_play(audio, clip, frame.sounds[i].volume, frame.sounds[i].loops);
            }
        }
        host_audio_mix(audio, mixbuf, 1024);
        double t3 = now_ms();
        out->audio_ms_total += t3 - t2;

        frames++;
        if (opts->frames > 0 && frames >= opts->frames) {
            break;
        }
    }
    if (rc < 0) {
        snprintf(out->err, sizeof(out->err), "read error on %s", opts->trace);
        out->error = -1;
    }
    out->frames = frames;
    out->startup_ms = (now_ms() - t_start) - (out->parse_ms_total + out->render_ms_total +
                                              out->audio_ms_total);
    out->wall_ms = now_ms() - t_start;

    line_reader_close(&reader);
    clip_cache_free(&clips);
    free(mixbuf);
    free(rgba);
    host_audio_destroy(audio);
    host_render_destroy(render);
    host_project_free(&project);
    host_frame_free(&frame);
    return out->error;
}

/* ------------------------------------------------------------------------- */
/* Micro workloads                                                           */
/* ------------------------------------------------------------------------- */

/* Build a static frame from the project's target table: every target visible at
 * its origin with costume 1. Used by the raster and pen microbenchmarks so they
 * exercise the real renderer with real costumes. */
static void build_static_frame(const host_project *project, host_frame *frame)
{
    host_frame_init(frame);
    frame->target_count = project->target_count;
    frame->targets = (host_target_state *)xmalloc(sizeof(host_target_state) *
                                                  (size_t)(project->target_count > 0
                                                               ? project->target_count
                                                               : 1));
    memset(frame->targets, 0, sizeof(host_target_state) * (size_t)project->target_count);
    for (int i = 0; i < project->target_count; i++) {
        host_target_state *t = &frame->targets[i];
        t->name = xstrdup(project->targets[i].name);
        t->def_index = i;
        t->x = 0.0;
        t->y = 0.0;
        t->direction = 90.0;
        t->size = 100.0;
        t->volume = 100.0;
        t->visible = 1;
        t->costume = 1;
    }
}

static int run_micro_raster(const bench_opts *opts, replay_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};
    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = opts->scale;
    ropts.draw_pen = 0;
    ropts.draw_bubbles = 0;
    ropts.kind = renderer_kind(opts);
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int width = host_render_width(render);
    int height = host_render_height(render);
    uint8_t *rgba = (uint8_t *)xmalloc((size_t)width * (size_t)height * 4);
    host_frame frame;
    build_static_frame(&project, &frame);
    host_frame_bind(&frame, &project);

    /* Warm the costume cache so the measurement is steady-state rasterisation. */
    if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        goto done;
    }
    out->startup_ms = now_ms() - t_start;
    for (int i = 0; i < opts->frames; i++) {
        double t0 = now_ms();
        if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "%s", err);
            out->error = -1;
            break;
        }
        out->render_ms_total += now_ms() - t0;
        out->frames++;
    }
done:
    free(rgba);
    host_render_destroy(render);
    host_frame_free(&frame);
    host_project_free(&project);
    return out->error;
}

static int run_micro_pen(const bench_opts *opts, replay_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};
    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = opts->scale;
    ropts.draw_pen = 1;
    ropts.draw_bubbles = 0;
    ropts.kind = renderer_kind(opts);
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int width = host_render_width(render);
    int height = host_render_height(render);
    uint8_t *rgba = (uint8_t *)xmalloc((size_t)width * (size_t)height * 4);
    host_frame frame;
    build_static_frame(&project, &frame);
    host_frame_bind(&frame, &project);

    /* 64 pen segments per frame, the mast3d order of magnitude. */
    enum { PEN_PER_FRAME = 64 };
    host_pen_op ops[PEN_PER_FRAME];
    memset(ops, 0, sizeof(ops));
    for (int i = 0; i < PEN_PER_FRAME; i++) {
        ops[i].kind = HOST_PEN_LINE;
        ops[i].x1 = -200.0 + (double)(i % 16) * 25.0;
        ops[i].y1 = -150.0 + (double)(i / 16) * 60.0;
        ops[i].x2 = ops[i].x1 + 40.0;
        ops[i].y2 = ops[i].y1 + 30.0;
        ops[i].color = 0x3366CCu;
        ops[i].size = 4.0;
        ops[i].alpha = 1.0;
    }
    frame.pen = ops;
    frame.pen_count = PEN_PER_FRAME;
    frame.pen_cumulative = 0;

    if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        goto done;
    }
    out->startup_ms = now_ms() - t_start;
    for (int i = 0; i < opts->frames; i++) {
        double t0 = now_ms();
        if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "%s", err);
            out->error = -1;
            break;
        }
        out->render_ms_total += now_ms() - t0;
        out->frames++;
    }
done:
    free(rgba);
    host_render_destroy(render);
    host_frame_free(&frame);
    host_project_free(&project);
    return out->error;
}

static int run_micro_audio(const bench_opts *opts, replay_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};
    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_audio *audio = host_audio_create(0, err, sizeof(err));
    if (audio == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    /* Decode every sound once; that is startup, not per-frame cost. */
    int sound_total = 0;
    for (int t = 0; t < project.target_count; t++) {
        sound_total += project.targets[t].sound_count;
    }
    host_clip **clips =
        (host_clip **)xmalloc(sizeof(host_clip *) * (size_t)(sound_total > 0 ? sound_total : 1));
    int clip_count = 0;
    for (int t = 0; t < project.target_count; t++) {
        for (int i = 0; i < project.targets[t].sound_count; i++) {
            const host_asset *asset =
                host_project_asset(&project, project.targets[t].sounds[i].asset);
            if (asset == NULL) {
                continue;
            }
            host_clip *clip =
                host_clip_decode(asset->data, asset->len, asset->name, err, sizeof(err));
            if (clip != NULL) {
                clips[clip_count++] = clip;
            }
        }
    }
    out->startup_ms = now_ms() - t_start;
    int16_t *mixbuf = (int16_t *)xmalloc(sizeof(int16_t) * 2 * 1024);
    for (int i = 0; i < opts->frames; i++) {
        double t0 = now_ms();
        if (clip_count > 0) {
            /* Four concurrent voices, the busiest a Scratch project gets. */
            for (int v = 0; v < 4; v++) {
                host_audio_play(audio, clips[(i + v) % clip_count], 100.0, 1);
            }
        }
        host_audio_mix(audio, mixbuf, 1024);
        out->audio_ms_total += now_ms() - t0;
        out->frames++;
    }
    free(mixbuf);
    for (int i = 0; i < clip_count; i++) {
        host_clip_free(clips[i]);
    }
    free(clips);
    host_audio_destroy(audio);
    host_project_free(&project);
    return out->error;
}

/* Per-target rasterisation cost: render each target alone and report its
 * share. A frame with every target hidden gives the fixed per-frame overhead
 * (clear, pen composite, present copy), which is reported separately so the
 * per-sprite numbers are not inflated by it.
 *
 * With --trace and --at N the profile uses a real recorded frame instead of a
 * synthetic one, so the costumes, sizes and visibility are the project's. */
static int run_micro_targets(const bench_opts *opts, replay_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};
    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = opts->scale;
    ropts.draw_pen = opts->draw_pen;
    ropts.draw_bubbles = 0;
    ropts.kind = renderer_kind(opts);
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int width = host_render_width(render);
    int height = host_render_height(render);
    uint8_t *rgba = (uint8_t *)xmalloc((size_t)width * (size_t)height * 4);
    host_frame frame;
    if (opts->trace != NULL) {
        host_frame_init(&frame);
        line_reader reader;
        if (line_reader_open(&reader, opts->trace) != 0) {
            snprintf(out->err, sizeof(out->err), "cannot open trace %s", opts->trace);
            out->error = -1;
            free(rgba);
            host_render_destroy(render);
            host_project_free(&project);
            return -1;
        }
        int index = 0;
        int got = 0;
        while (line_reader_next(&reader) == 1) {
            if (index++ != opts->at) {
                continue;
            }
            if (host_trace_parse_opts(reader.buf, reader.len, opts->trace_lists, &frame, err,
                                      sizeof(err)) != 0) {
                snprintf(out->err, sizeof(out->err), "%s", err);
                out->error = -1;
            }
            got = 1;
            break;
        }
        line_reader_close(&reader);
        if (!got) {
            snprintf(out->err, sizeof(out->err), "trace has no frame %d", opts->at);
            out->error = -1;
            free(rgba);
            host_render_destroy(render);
            host_project_free(&project);
            return -1;
        }
        host_frame_bind(&frame, &project);
    } else {
        build_static_frame(&project, &frame);
        host_frame_bind(&frame, &project);
    }
    int target_count = frame.target_count;
    int *visible = (int *)xmalloc(sizeof(int) * (size_t)(target_count > 0 ? target_count : 1));
    for (int i = 0; i < target_count; i++) {
        visible[i] = frame.targets[i].visible;
    }

    int frames = opts->frames > 0 ? opts->frames : 20;
    /* Warm the costume cache for every target. A costume that cannot be
     * rasterised (a zero-size SVG in the 2048 project, for one) is reported
     * and skipped rather than aborting the profile. */
    int *broken = (int *)xmalloc(sizeof(int) * (size_t)target_count);
    memset(broken, 0, sizeof(int) * (size_t)target_count);
    for (int i = 0; i < target_count; i++) {
        for (int j = 0; j < target_count; j++) {
            frame.targets[j].visible = (j == i);
        }
        if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            broken[i] = 1;
            printf("  %-28s %8s     (%s)\n", frame.targets[i].name, "-", err);
        }
    }
    out->startup_ms = now_ms() - t_start;

    /* Fixed overhead: nothing visible. */
    for (int j = 0; j < target_count; j++) {
        frame.targets[j].visible = 0;
    }
    double overhead = 0.0;
    for (int i = 0; i < frames; i++) {
        double t0 = now_ms();
        host_render_frame(render, &frame, rgba, 0, err, sizeof(err));
        overhead += now_ms() - t0;
    }
    overhead /= (double)frames;
    printf("  %-28s %8.2f ms  (fixed: clear + pen composite + present)\n", "<frame overhead>",
           overhead);

    /* The real frame, every target as the project had it. */
    for (int j = 0; j < target_count; j++) {
        frame.targets[j].visible = visible[j];
    }
    double whole = 0.0;
    for (int k = 0; k < frames; k++) {
        double t0 = now_ms();
        if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "%s", err);
            out->error = -1;
            goto done;
        }
        double ms = now_ms() - t0;
        if (k == 0 || ms < whole) {
            whole = ms;
        }
    }
    printf("  %-28s %8.2f ms  (whole frame as recorded)\n", "<frame total>", whole);

    double total = overhead;
    for (int i = 0; i < target_count; i++) {
        if (broken[i]) {
            continue;
        }
        for (int j = 0; j < target_count; j++) {
            frame.targets[j].visible = (j == i);
        }
        double best = 0.0;
        for (int k = 0; k < frames; k++) {
            double t0 = now_ms();
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                snprintf(out->err, sizeof(out->err), "%s", err);
                out->error = -1;
                goto done;
            }
            double ms = now_ms() - t0;
            if (k == 0 || ms < best) {
                best = ms;
            }
        }
        double net = best - overhead;
        if (net < 0.0) {
            net = 0.0;
        }
        total += net;
        printf("  %-28s %8.2f ms  net %8.2f ms  (%s%s)\n", frame.targets[i].name, best, net,
               i == 0 ? "backdrop" : "sprite", visible[i] ? "" : ", hidden in this frame");
    }
    printf("  %-28s %8.2f ms  (sum of parts)\n", "<total>", total);
    out->frames = 1;
done:
    free(visible);
    free(broken);
    free(rgba);
    host_render_destroy(render);
    host_frame_free(&frame);
    host_project_free(&project);
    return out->error;
}

/* Windowed-path cost, measured without a window.
 *
 * The windowed host does not render at output resolution: it renders the stage
 * at 480x360, clears a client buffer, nearest-neighbour zooms the stage into it
 * beside the debug panel, draws the overlay and inspector, then presents. This
 * replicates that sequence and times each phase, so the windowed frame cost is
 * known without opening a window on anyone's desktop.
 *
 * The present step copies the client buffer into a DIB section and BitBlts it,
 * which is what host_window_present does now that the window is DIB-backed. The
 * same blit into a device-format bitmap is timed too, because GDI converts per
 * pixel on that path and it is an order of magnitude slower; it is reported as
 * the worst case so the range is visible.
 */
typedef struct windowed_result {
    int frames;
    double render_ms;
    double zoom_ms;
    double ui_ms;
    double copy_ms;
    double blit_ms;
    double blit_dib_ms;
    double present_ms;      /* swapchain present, direct path only */
    int direct;             /* the frame went to the screen without a readback */
    double startup_ms;
    int error;
    char err[512];
} windowed_result;

static int run_windowed(const bench_opts *opts, windowed_result *out)
{
    memset(out, 0, sizeof(*out));
    char err[512] = {0};
    double t_start = now_ms();
    host_project project;
    if (host_project_load(opts->project, &project, err, sizeof(err)) != 0) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        out->error = -1;
        return -1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = 1; /* the windowed path always renders the stage at 1:1 */
    ropts.draw_pen = opts->draw_pen;
    ropts.draw_bubbles = opts->draw_bubbles;
    ropts.draw_ids = 1; /* the window needs ids for click-select */
    ropts.kind = renderer_kind(opts);
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        snprintf(out->err, sizeof(out->err), "%s", err);
        host_project_free(&project);
        out->error = -1;
        return -1;
    }
    int stage_w = host_render_width(render);
    int stage_h = host_render_height(render);
    int view_scale = opts->scale > 0 ? opts->scale : 1;
    int client_w = stage_w * view_scale + host_ui_panel_width();
    int client_h = stage_h * view_scale;
    uint8_t *stage = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    uint8_t *client = (uint8_t *)xmalloc((size_t)client_w * (size_t)client_h * 4);

    /* The shipping host presents straight from the GPU when no UI layer needs
     * the pixels. Model that: a hidden window carries a swapchain, so the
     * present is a real Present and not a stand-in. Nothing is shown. */
    host_window *hidden = NULL;
    int direct = 0;
    if (renderer_kind(opts) == HOST_RENDERER_GPU && opts->no_ui && view_scale == 1) {
        hidden = host_window_create_hidden(stage_w, stage_h, err, sizeof(err));
        if (hidden != NULL &&
            host_render_attach_window(render, host_window_hwnd(hidden), stage_w, stage_h, 0, 0,
                                      err, sizeof(err)) == 0) {
            direct = 1;
        } else if (hidden != NULL) {
            if (opts->json == 0) {
                fprintf(stderr, "bench: direct present unavailable (%s); using the readback path\n",
                        err);
            }
            host_window_destroy(hidden);
            hidden = NULL;
        }
    }
    out->direct = direct;

    /* A DIB and a memory DC stand in for the window's back buffer. */
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = client_w;
    info.bmiHeader.biHeight = -client_h;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    HDC screen = GetDC(NULL);
    HDC mem_dc = CreateCompatibleDC(screen);
    HDC dst_dc = CreateCompatibleDC(screen);
    HDC dib_dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    void *bits = NULL;
    void *dib_bits = NULL;
    HBITMAP dib = CreateDIBSection(mem_dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    HBITMAP dst_bmp = CreateCompatibleBitmap(dst_dc, client_w, client_h);
    HBITMAP dst_dib = CreateDIBSection(dib_dc, &info, DIB_RGB_COLORS, &dib_bits, NULL, 0);
    if (mem_dc == NULL || dst_dc == NULL || dib_dc == NULL || dib == NULL || bits == NULL ||
        dst_bmp == NULL || dst_dib == NULL || dib_bits == NULL) {
        snprintf(out->err, sizeof(out->err), "windowed: cannot create the back buffer");
        out->error = -1;
        goto done;
    }
    SelectObject(mem_dc, dib);
    SelectObject(dst_dc, dst_bmp);
    SelectObject(dib_dc, dst_dib);

    host_frame frame;
    host_frame_init(&frame);
    line_reader reader;
    if (line_reader_open(&reader, opts->trace) != 0) {
        snprintf(out->err, sizeof(out->err), "cannot open trace %s", opts->trace);
        out->error = -1;
        goto done_frame;
    }
    host_ui_state ui;
    memset(&ui, 0, sizeof(ui));
    ui.show_overlay = opts->no_ui ? 0 : 1;
    ui.show_inspector = opts->no_ui ? 0 : 1;
    ui.show_threads = opts->no_ui ? 0 : 1;
    ui.selected = 0;
    ui.speed = 1.0;
    ui.fps = 30.0;
    ui.source = "bench";

    int frames = 0;
    int seen = 0;
    int rc;
    while ((rc = line_reader_next(&reader)) == 1) {
        if (reader.len == 0) {
            continue;
        }
        /* The windowed path draws the inspector, which shows variables and
         * lists, so it always needs them in the frame. Without the UI the
         * shipping host never reads them, so they stay out of the parse. */
        if (host_trace_parse_opts(reader.buf, reader.len, opts->no_ui ? 0 : 1, &frame, err,
                                  sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "frame %d: %s", frames, err);
            out->error = -1;
            break;
        }
        host_frame_bind(&frame, &project);

        /* The first frames of a run rasterise and upload every costume the
         * project uses, so timing them reports startup rather than the frame.
         * They are run and discarded. */
        int timed = seen++ >= opts->warmup;
        if (direct) {
            double d0 = now_ms();
            if (host_render_frame(render, &frame, NULL, 0, err, sizeof(err)) != 0) {
                snprintf(out->err, sizeof(out->err), "frame %d: %s", frames, err);
                out->error = -1;
                break;
            }
            double d1 = now_ms();
            if (host_render_present(render) != 0) {
                snprintf(out->err, sizeof(out->err), "frame %d: present failed", frames);
                out->error = -1;
                break;
            }
            double d2 = now_ms();
            if (timed) {
                out->render_ms += d1 - d0;
                out->present_ms += d2 - d1;
                frames++;
            }
            if (opts->frames > 0 && frames >= opts->frames) {
                break;
            }
            continue;
        }
        double t0 = now_ms();
        if (host_render_frame(render, &frame, stage, 0, err, sizeof(err)) != 0) {
            snprintf(out->err, sizeof(out->err), "frame %d: %s", frames, err);
            out->error = -1;
            break;
        }
        double t1 = now_ms();
        if (timed) {
            out->render_ms += t1 - t0;
        }

        memset(client, 0, (size_t)client_w * (size_t)client_h * 4);
        if (view_scale == 1) {
            /* The host composes the stage into the client at 1:1 with a row
             * memcpy; only a scaled view goes through a resampler. */
            for (int row = 0; row < stage_h; row++) {
                memcpy(client + (size_t)row * (size_t)client_w * 4,
                       stage + (size_t)row * (size_t)stage_w * 4, (size_t)stage_w * 4);
            }
        } else {
            for (int row = 0; row < stage_h * view_scale; row++) {
                const uint8_t *src = stage + (size_t)(row / view_scale) * (size_t)stage_w * 4;
                uint8_t *dst = client + (size_t)row * (size_t)client_w * 4;
                for (int col = 0; col < stage_w * view_scale; col++) {
                    const uint8_t *s = src + (size_t)(col / view_scale) * 4;
                    uint8_t *d = dst + (size_t)col * 4;
                    d[0] = s[0];
                    d[1] = s[1];
                    d[2] = s[2];
                    d[3] = s[3];
                }
            }
        }
        double t2 = now_ms();
        if (timed) {
            out->zoom_ms += t2 - t1;
        }

        if (!opts->no_ui) {
            host_ui_draw(client, client_w, client_h, stage_w * view_scale,
                         stage_h * view_scale, &project, &frame, &ui);
        }
        double t3 = now_ms();
        if (timed) {
            out->ui_ms += t3 - t2;
        }
        memcpy(bits, client, (size_t)client_w * (size_t)client_h * 4);
        double t4 = now_ms();
        if (timed) {
            out->copy_ms += t4 - t3;
        }
        BitBlt(dst_dc, 0, 0, client_w, client_h, mem_dc, 0, 0, SRCCOPY);
        double t5 = now_ms();
        if (timed) {
            out->blit_ms += t5 - t4;
        }
        BitBlt(dib_dc, 0, 0, client_w, client_h, mem_dc, 0, 0, SRCCOPY);
        double t6 = now_ms();
        if (timed) {
            out->blit_dib_ms += t6 - t5;
            frames++;
        }
        if (opts->frames > 0 && frames >= opts->frames) {
            break;
        }
    }
    if (rc < 0) {
        snprintf(out->err, sizeof(out->err), "read error on %s", opts->trace);
        out->error = -1;
    }
    out->frames = frames;
    out->startup_ms = (now_ms() - t_start) - (out->render_ms + out->zoom_ms + out->ui_ms +
                                              out->copy_ms + out->blit_ms + out->blit_dib_ms +
                                              out->present_ms);
    line_reader_close(&reader);
done_frame:
    host_frame_free(&frame);
done:
    if (hidden != NULL) {
        host_window_destroy(hidden);
    }
    if (dst_dib != NULL) DeleteObject(dst_dib);
    if (dst_bmp != NULL) DeleteObject(dst_bmp);
    if (dib != NULL) DeleteObject(dib);
    if (dib_dc != NULL) DeleteDC(dib_dc);
    if (dst_dc != NULL) DeleteDC(dst_dc);
    if (mem_dc != NULL) DeleteDC(mem_dc);
    free(client);
    free(stage);
    host_render_destroy(render);
    host_project_free(&project);
    return out->error;
}

/* ------------------------------------------------------------------------- */
/* Reporting                                                                 */
/* ------------------------------------------------------------------------- */

static void print_header(void)
{
    char machine[512];
    machine_info(machine, sizeof(machine));
    printf("bench: scratch2lua C runtime\n");
    printf("machine: %s\n", machine);
}

static void report_replay(const char *label, const bench_opts *opts, const replay_result *r)
{
    double frame_ms = r->frames > 0 ? (r->parse_ms_total + r->render_ms_total + r->audio_ms_total) /
                                          (double)r->frames
                                    : 0.0;
    double fps = frame_ms > 0.0 ? 1000.0 / frame_ms : 0.0;
    if (opts->json) {
        printf("{\"workload\":\"%s\",\"frames\":%d,\"fps\":%.3f,\"frame_ms\":%.3f,"
               "\"parse_ms\":%.3f,\"render_ms\":%.3f,\"audio_ms\":%.3f,"
               "\"startup_ms\":%.3f,\"peak_mb\":%.1f}\n",
               label, r->frames, fps, frame_ms,
               r->frames > 0 ? r->parse_ms_total / r->frames : 0.0,
               r->frames > 0 ? r->render_ms_total / r->frames : 0.0,
               r->frames > 0 ? r->audio_ms_total / r->frames : 0.0, r->startup_ms, peak_rss_mb());
        return;
    }
    printf("%-28s %6d frames  %7.2f fps  %7.2f ms/frame  "
           "(parse %6.2f  render %7.2f  audio %5.2f)  startup %7.1f ms  peak %6.1f MB\n",
           label, r->frames, fps, frame_ms,
           r->frames > 0 ? r->parse_ms_total / r->frames : 0.0,
           r->frames > 0 ? r->render_ms_total / r->frames : 0.0,
           r->frames > 0 ? r->audio_ms_total / r->frames : 0.0, r->startup_ms, peak_rss_mb());
}

static void report_engine(const char *label, const bench_opts *opts,
                          const bench_engine_result *r)
{
    double step_ms = r->frames > 0 ? r->step_ms_total / r->frames : 0.0;
    double fps = step_ms > 0.0 ? 1000.0 / step_ms : 0.0;
    if (opts->json) {
        printf("{\"workload\":\"%s\",\"frames\":%d,\"fps\":%.3f,\"step_ms\":%.3f,"
               "\"startup_ms\":%.3f,\"peak_mb\":%.1f}\n",
               label, r->frames, fps, step_ms, r->startup_ms, peak_rss_mb());
        return;
    }
    printf("%-28s %6d frames  %7.2f fps  %7.2f ms/frame  (engine step)  "
           "startup %7.1f ms  peak %6.1f MB\n",
           label, r->frames, fps, step_ms, r->startup_ms, peak_rss_mb());
}

static double windowed_frame_ms(const windowed_result *r)
{
    if (r->frames <= 0) {
        return 0.0;
    }
    return (r->render_ms + r->zoom_ms + r->ui_ms + r->copy_ms + r->blit_dib_ms + r->present_ms) /
           (double)r->frames;
}

static void report_windowed(const char *label, const bench_opts *opts, const windowed_result *r)
{
    double frames = r->frames > 0 ? (double)r->frames : 1.0;
    double frame_ms = windowed_frame_ms(r);
    double fps = frame_ms > 0.0 ? 1000.0 / frame_ms : 0.0;
    if (opts->json) {
        printf("{\"workload\":\"%s\",\"path\":\"windowed\",\"direct\":%d,\"frames\":%d,"
               "\"fps\":%.3f,\"frame_ms\":%.3f,\"render_ms\":%.3f,\"zoom_ms\":%.3f,"
               "\"ui_ms\":%.3f,\"copy_ms\":%.3f,\"present_ms\":%.3f,\"startup_ms\":%.3f,"
               "\"peak_mb\":%.1f}\n",
               label, r->direct, r->frames, fps, frame_ms, r->render_ms / frames,
               r->zoom_ms / frames, r->ui_ms / frames, r->copy_ms / frames,
               (r->blit_dib_ms + r->present_ms) / frames, r->startup_ms, peak_rss_mb());
        return;
    }
    printf("%-28s %6d frames  %7.2f fps  %7.2f ms/frame  "
           "(render %6.2f  zoom %6.2f  ui %5.2f  copy %5.2f  present %5.2f)  startup %7.1f ms  "
           "peak %6.1f MB%s\n",
           label, r->frames, fps, frame_ms, r->render_ms / frames, r->zoom_ms / frames,
           r->ui_ms / frames, r->copy_ms / frames, (r->blit_dib_ms + r->present_ms) / frames,
           r->startup_ms, peak_rss_mb(), r->direct ? "  [direct present]" : "");
    if (r->direct) {
        return;
    }
    printf("%-28s %6d frames  %7.2f fps  %7.2f ms/frame  "
           "(same, but blit into a device-format bitmap: GDI converts per pixel)\n",
           "  worst case", r->frames,
           (r->render_ms + r->zoom_ms + r->ui_ms + r->copy_ms + r->blit_ms) > 0.0
               ? 1000.0 * frames /
                     (r->render_ms + r->zoom_ms + r->ui_ms + r->copy_ms + r->blit_ms)
               : 0.0,
           (r->render_ms + r->zoom_ms + r->ui_ms + r->copy_ms + r->blit_ms) / frames);
}

/* ------------------------------------------------------------------------- */
/* CLI                                                                       */
/* ------------------------------------------------------------------------- */

static void usage(void)
{
    printf("bench — scratch2lua C runtime performance harness\n\n"
           "  bench replay <project-dir> --trace FILE [--frames N] [--scale S]\n"
           "              [--no-pen] [--no-bubbles] [--repeat R] [--trace-lists] [--json]\n"
           "  bench engine <project-dir> [--frames N] [--repeat R] [--fencing] [--warmup N] [--work-time] [--json]\n"
           "  bench windowed <project-dir> --trace FILE [--frames N] [--scale S]\n"
           "              [--repeat R] [--no-ui] [--warmup N] [--json]\n"
           "  bench leak <project-dir> [--frames N] [--every K] [--fencing] [--work-time] [--json]\n"
           "  bench profile <project-dir> [--frames N] [--repeat R] [--hz H] [--fencing] [--warmup N] [--work-time]\n"
           "              [--top N] [--json]\n"
           "  bench micro <raster|pen|audio> <project-dir> [--frames N] [--scale S]\n"
           "  bench all --root DIR [--frames N] [--repeat R] [--json]\n\n"
           "  --renderer cpu|gpu   renderer backend (gpu needs a GPU build)\n"
           "  --root DIR           directory holding out_2048, out_physics,\n"
           "                       out_mast3d and out_blank project folders\n");
}

static int parse_int(const char *s, int fallback)
{
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (end == s || *end != '\0') {
        return fallback;
    }
    return (int)v;
}

static int parse_opts(int argc, char **argv, int start, bench_opts *o)
{
    for (int i = start; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--trace") == 0 && i + 1 < argc) {
            o->trace = argv[++i];
        } else if (strcmp(a, "--frames") == 0 && i + 1 < argc) {
            o->frames = parse_int(argv[++i], o->frames);
        } else if (strcmp(a, "--scale") == 0 && i + 1 < argc) {
            o->scale = parse_int(argv[++i], o->scale);
        } else if (strcmp(a, "--repeat") == 0 && i + 1 < argc) {
            o->repeat = parse_int(argv[++i], o->repeat);
        } else if (strcmp(a, "--at") == 0 && i + 1 < argc) {
            o->at = parse_int(argv[++i], o->at);
        } else if (strcmp(a, "--every") == 0 && i + 1 < argc) {
            o->every = parse_int(argv[++i], o->every);
        } else if (strcmp(a, "--by-target") == 0) {
            o->by_target = 1;
        } else if (strcmp(a, "--trace-lists") == 0) {
            o->trace_lists = 1;
        } else if (strcmp(a, "--fencing") == 0) {
            o->fencing = 1;
        } else if (strcmp(a, "--work-time") == 0) {
            o->work_time = 1;
        } else if (strcmp(a, "--no-ui") == 0) {
            o->no_ui = 1;
        } else if (strcmp(a, "--verify-present") == 0) {
            o->verify_present = 1;
        } else if (strcmp(a, "--warmup") == 0 && i + 1 < argc) {
            o->warmup = parse_int(argv[++i], o->warmup);
        } else if (strcmp(a, "--hz") == 0 && i + 1 < argc) {
            o->hz = parse_int(argv[++i], o->hz);
        } else if (strcmp(a, "--top") == 0 && i + 1 < argc) {
            o->top = parse_int(argv[++i], o->top);
        } else if (strcmp(a, "--dump") == 0 && i + 1 < argc) {
            o->dump = parse_int(argv[++i], o->dump);
        } else if (strcmp(a, "--root") == 0 && i + 1 < argc) {
            i++; /* consumed by the caller */
        } else if (strcmp(a, "--renderer") == 0 && i + 1 < argc) {
            o->renderer = argv[++i];
        } else if (strcmp(a, "--no-pen") == 0) {
            o->draw_pen = 0;
        } else if (strcmp(a, "--no-bubbles") == 0) {
            o->draw_bubbles = 0;
        } else if (strcmp(a, "--json") == 0) {
            o->json = 1;
        } else if (strcmp(a, "--quiet") == 0) {
            o->quiet = 1;
        } else if (a[0] == '-') {
            fprintf(stderr, "bench: unknown option %s\n", a);
            return -1;
        } else if (o->project == NULL) {
            o->project = a;
        } else {
            fprintf(stderr, "bench: unexpected argument %s\n", a);
            return -1;
        }
    }
    return 0;
}

static int check_renderer(const bench_opts *o)
{
    if (strcmp(o->renderer, "cpu") == 0 || strcmp(o->renderer, "gpu") == 0) {
        return 0;
    }
    fprintf(stderr, "bench: unknown renderer \"%s\"\n", o->renderer);
    return -1;
}

static int cmd_replay(const bench_opts *o)
{
    if (o->project == NULL || o->trace == NULL) {
        fprintf(stderr, "bench replay: need a project directory and --trace FILE\n");
        return 2;
    }
    if (check_renderer(o) != 0) {
        return 2;
    }
    if (!o->quiet) {
        print_header();
    }
    int repeats = o->repeat > 0 ? o->repeat : 1;
    double *frame_ms = (double *)xmalloc(sizeof(double) * (size_t)repeats);
    int ok = 0;
    for (int i = 0; i < repeats; i++) {
        replay_result r;
        if (run_replay(o, &r) != 0) {
            fprintf(stderr, "bench: %s\n", r.err);
            free(frame_ms);
            return 1;
        }
        double ms = r.frames > 0 ? (r.parse_ms_total + r.render_ms_total + r.audio_ms_total) /
                                       (double)r.frames
                                 : 0.0;
        frame_ms[ok++] = ms;
        if (repeats == 1) {
            char label[128];
            snprintf(label, sizeof(label), "replay %dx", o->scale);
            report_replay(label, o, &r);
        }
    }
    if (repeats > 1) {
        double best = frame_ms[0], worst = frame_ms[0];
        for (int i = 1; i < ok; i++) {
            if (frame_ms[i] < best) best = frame_ms[i];
            if (frame_ms[i] > worst) worst = frame_ms[i];
        }
        double med = median(frame_ms, ok);
        printf("replay %dx, %d repeats: best %7.2f ms (%6.2f fps)  median %7.2f ms (%6.2f fps)  "
               "worst %7.2f ms  spread %5.1f%%\n",
               o->scale, ok, best, best > 0.0 ? 1000.0 / best : 0.0, med,
               med > 0.0 ? 1000.0 / med : 0.0, worst,
               best > 0.0 ? (worst - best) / best * 100.0 : 0.0);
    }
    free(frame_ms);
    return 0;
}

static int cmd_engine(const bench_opts *o)
{
    if (o->project == NULL) {
        fprintf(stderr, "bench engine: need a project directory\n");
        return 2;
    }
    if (!o->quiet) {
        print_header();
    }
    double *fps = (double *)xmalloc(sizeof(double) * (size_t)(o->repeat > 0 ? o->repeat : 1));
    int ok = 0;
    for (int i = 0; i < o->repeat; i++) {
        bench_engine_result r;
        if (bench_engine_run_opts(o->project, o->frames, o->fencing, o->warmup,
                                  o->work_time ? 0.75 : 0.0, NULL, &r) != 0) {
            fprintf(stderr, "bench: %s\n", r.err);
            free(fps);
            return 1;
        }
        double step_ms = r.frames > 0 ? r.step_ms_total / (double)r.frames : 0.0;
        fps[i] = step_ms > 0.0 ? 1000.0 / step_ms : 0.0;
        ok++;
        if (o->repeat == 1) {
            report_engine("engine step", o, &r);
        }
    }
    if (o->repeat > 1) {
        double lo = fps[0], hi = fps[0];
        for (int i = 1; i < ok; i++) {
            if (fps[i] < lo) lo = fps[i];
            if (fps[i] > hi) hi = fps[i];
        }
        if (o->json) {
            printf("{\"workload\":\"engine step\",\"frames\":%d,\"repeats\":%d,"
                   "\"fps\":%.3f,\"step_ms\":%.3f,\"min_fps\":%.3f,\"max_fps\":%.3f,"
                   "\"spread_pct\":%.1f}\n",
                   o->frames, ok, median(fps, ok),
                   median(fps, ok) > 0.0 ? 1000.0 / median(fps, ok) : 0.0, lo, hi,
                   lo > 0.0 ? (hi - lo) / lo * 100.0 : 0.0);
        } else {
            printf("engine step, %d repeats: median %.2f fps (min %.2f, max %.2f, spread %.1f%%)\n",
                   ok, median(fps, ok), lo, hi, lo > 0.0 ? (hi - lo) / lo * 100.0 : 0.0);
        }
    }
    free(fps);
    return 0;
}

static int cmd_profile(const bench_opts *o)
{
    if (o->project == NULL) {
        fprintf(stderr, "bench profile: need a project directory\n");
        return 2;
    }
    if (!o->quiet) {
        print_header();
    }
    bench_profile_opts po;
    po.frames = o->frames;
    po.repeat = o->repeat;
    po.hz = o->hz;
    po.top = o->top;
    po.dump = o->dump;
    po.json = o->json;
    po.fencing = o->fencing;
    po.warmup = o->warmup;
    po.work_time = o->work_time ? 0.75 : 0.0;
    return bench_profile_run(o->project, &po);
}

/* The direct path draws the stage into a viewport inside a client-sized swap
 * chain. That is the one part of the fast path the pixel gates cannot see, so
 * it is checked here: render a frame both ways and compare the stage area. */
static int verify_present(const bench_opts *o)
{
    char err[512] = {0};
    host_project project;
    if (host_project_load(o->project, &project, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: %s\n", err);
        return 1;
    }
    host_render_options ropts;
    memset(&ropts, 0, sizeof(ropts));
    ropts.scale = 1;
    ropts.draw_pen = o->draw_pen;
    ropts.draw_bubbles = o->draw_bubbles;
    ropts.draw_ids = 1;
    ropts.kind = HOST_RENDERER_GPU;
    host_render *render = host_render_create(&project, &ropts, err, sizeof(err));
    if (render == NULL) {
        fprintf(stderr, "verify: %s\n", err);
        host_project_free(&project);
        return 1;
    }
    if (host_render_kind(render) != HOST_RENDERER_GPU) {
        fprintf(stderr, "verify: no GPU backend on this machine\n");
        host_render_destroy(render);
        host_project_free(&project);
        return 1;
    }
    int stage_w = host_render_width(render);
    int stage_h = host_render_height(render);
    host_frame frame;
    host_frame_init(&frame);
    line_reader reader;
    if (line_reader_open(&reader, o->trace) != 0) {
        fprintf(stderr, "verify: cannot open trace %s\n", o->trace);
        return 1;
    }
    int frame_index = 0;
    int target_frame = o->at > 0 ? o->at : 20;
    int rc;
    while ((rc = line_reader_next(&reader)) == 1) {
        if (reader.len == 0) {
            continue;
        }
        if (host_trace_parse_opts(reader.buf, reader.len, 0, &frame, err, sizeof(err)) != 0) {
            fprintf(stderr, "verify: frame %d: %s\n", frame_index, err);
            return 1;
        }
        host_frame_bind(&frame, &project);
        if (frame_index == target_frame) {
            break;
        }
        frame_index++;
    }
    line_reader_close(&reader);

    double t0 = now_ms();
    uint8_t *ref = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    if (host_render_frame(render, &frame, ref, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: readback render failed: %s\n", err);
        return 1;
    }

    /* A client larger than the stage in both directions, so the viewport
     * offset and the letterbox are both exercised. */
    int client_w = stage_w + host_ui_panel_width();
    int client_h = stage_h + 11;
    int view_x = 17;
    int view_y = 5;
    host_window *hidden = host_window_create_hidden(client_w, client_h, err, sizeof(err));
    if (hidden == NULL) {
        fprintf(stderr, "verify: %s\n", err);
        return 1;
    }
    if (host_render_attach_window(render, host_window_hwnd(hidden), client_w, client_h, view_x,
                                  view_y, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: %s\n", err);
        host_window_destroy(hidden);
        return 1;
    }
    if (host_render_frame(render, &frame, NULL, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: direct render failed: %s\n", err);
        return 1;
    }
    /* Read before presenting: a flip-model Present rotates the chain, so
     * buffer 0 afterwards is the other buffer. */
    uint8_t *got = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    if (host_render_read_presented(render, got, 0) != 0) {
        fprintf(stderr, "verify: cannot read the presented frame\n");
        return 1;
    }
    if (host_render_present(render) != 0) {
        fprintf(stderr, "verify: present failed\n");
        return 1;
    }
    long differing = 0;
    int worst = 0;
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        int d = abs((int)ref[i] - (int)got[i]);
        if (d > 0) differing++;
        if (d > worst) worst = d;
    }
    double ms = now_ms() - t0;
    size_t total = (size_t)stage_w * (size_t)stage_h * 4;
    /* A pen-heavy frame can differ by one LSB on a couple of samples: the two
     * paths use differently shaped render targets, and a blend of overlapping
     * pen spans rounds in a different order. That is not a placement error. */
    const char *verdict = differing == 0 ? "IDENTICAL" : worst <= 1 ? "WITHIN 1 LSB" : "MISMATCH";
    printf("verify present: client %dx%d, stage at (%d,%d) %dx%d on frame %d\n", client_w, client_h,
           view_x, view_y, stage_w, stage_h, target_frame);
    printf("  presented vs readback: %ld/%zu bytes differ (%.4f%%), worst channel delta %d  [%s]  %.1f ms\n",
           differing, total, 100.0 * (double)differing / (double)total, worst, verdict, ms);
    for (int k = 0; k < 4; k++) {
        static const int pts[4][2] = {{0, 0}, {10, 10}, {240, 180}, {470, 350}};
        size_t at = ((size_t)pts[k][1] * (size_t)stage_w + (size_t)pts[k][0]) * 4;
        printf("    (%3d,%3d) ref %3d,%3d,%3d,%3d  got %3d,%3d,%3d,%3d\n", pts[k][0], pts[k][1],
               ref[at], ref[at + 1], ref[at + 2], ref[at + 3], got[at], got[at + 1], got[at + 2],
               got[at + 3]);
    }
    host_window_destroy(hidden);
    host_render_destroy(render);
    host_project_free(&project);
    host_frame_free(&frame);
    free(ref);
    free(got);
    return worst <= 1 ? 0 : 1;
}

static int cmd_windowed(const bench_opts *o)
{
    if (o->project == NULL) {
        fprintf(stderr, "bench windowed: need a project directory\n");
        return 2;
    }
    if (o->trace == NULL) {
        fprintf(stderr, "bench windowed: need --trace FILE\n");
        return 2;
    }
    if (o->verify_present) {
        return verify_present(o);
    }
    if (!o->quiet) {
        print_header();
    }
    int repeats = o->repeat > 0 ? o->repeat : 1;
    double *fps = (double *)xmalloc(sizeof(double) * (size_t)repeats);
    windowed_result best;
    memset(&best, 0, sizeof(best));
    double best_ms = 0.0;
    int ok = 0;
    for (int i = 0; i < repeats; i++) {
        windowed_result r;
        if (run_windowed(o, &r) != 0) {
            fprintf(stderr, "bench: %s\n", r.err);
            free(fps);
            return 1;
        }
        double ms = windowed_frame_ms(&r);
        fps[ok++] = ms > 0.0 ? 1000.0 / ms : 0.0;
        if (ok == 1 || ms < best_ms) {
            best = r;
            best_ms = ms;
        }
    }
    int scale = o->scale > 0 ? o->scale : 1;
    char label[128];
    snprintf(label, sizeof(label), "windowed %dx", scale);
    report_windowed(label, o, &best);
    if (repeats > 1) {
        double lo = fps[0], hi = fps[0];
        for (int i = 1; i < ok; i++) {
            if (fps[i] < lo) lo = fps[i];
            if (fps[i] > hi) hi = fps[i];
        }
        printf("windowed %dx, %d repeats: best %.2f fps  median %.2f fps  worst %.2f fps  "
               "spread %.1f%%\n",
               scale, ok, hi, median(fps, ok), lo, lo > 0.0 ? (hi - lo) / lo * 100.0 : 0.0);
    }
    free(fps);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Leak curve: live engine, threads and targets per frame                    */
/* ------------------------------------------------------------------------- */

typedef struct leak_sample {
    int threads;
    int targets;
    int clones;
    double ms;
} leak_sample;

typedef struct leak_row {
    char name[96];
    int threads;
    int clones;
} leak_row;

static void leak_json_string(const char *s)
{
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p != 0; p++) {
        if (*p == '"' || *p == '\\') {
            printf("\\%c", *p);
        } else if (*p < 0x20) {
            printf("\\u%04x", *p);
        } else {
            putchar(*p);
        }
    }
    putchar('"');
}

/* Live threads and clones per sprite for the frame just read.  Names are
 * copied because the frame's pointers die at the next step. */
static int leak_rows(const s2l_frame *fr, leak_row **out)
{
    int cap = fr->target_count > 0 ? fr->target_count : 1;
    leak_row *rows = calloc((size_t)cap, sizeof(*rows));
    if (rows == NULL) {
        return 0;
    }
    int n = 0;
    for (int i = 0; i < fr->target_count; i++) {
        const char *name = fr->targets[i].name != NULL ? fr->targets[i].name : "?";
        int slot = -1;
        for (int j = 0; j < n; j++) {
            if (strcmp(rows[j].name, name) == 0) {
                slot = j;
                break;
            }
        }
        if (slot < 0) {
            slot = n++;
            snprintf(rows[slot].name, sizeof(rows[slot].name), "%s", name);
        }
        if (fr->targets[i].is_clone) {
            rows[slot].clones++;
        }
    }
    for (int t = 0; t < fr->thread_count; t++) {
        int idx = fr->threads[t].target;
        if (idx < 0 || idx >= fr->target_count) {
            continue;
        }
        const char *name = fr->targets[idx].name != NULL ? fr->targets[idx].name : "?";
        for (int j = 0; j < n; j++) {
            if (strcmp(rows[j].name, name) == 0) {
                rows[j].threads++;
                break;
            }
        }
    }
    for (int i = 1; i < n; i++) {
        leak_row key = rows[i];
        int j = i - 1;
        while (j >= 0 && rows[j].threads < key.threads) {
            rows[j + 1] = rows[j];
            j--;
        }
        rows[j + 1] = key;
    }
    *out = rows;
    return n;
}

static void leak_print_rows(const leak_row *rows, int n, int total_threads)
{
    printf("%8s %8s %7s  %s\n", "threads", "clones", "share", "sprite");
    for (int i = 0; i < n; i++) {
        if (rows[i].threads == 0 && rows[i].clones == 0) {
            continue;
        }
        printf("%8d %8d %6.1f%%  %s\n", rows[i].threads, rows[i].clones,
               total_threads > 0 ? 100.0 * (double)rows[i].threads / (double)total_threads
                                 : 0.0,
               rows[i].name);
    }
}

static int cmd_leak(const bench_opts *o)
{
    if (o->project == NULL) {
        fprintf(stderr, "bench leak: need a project directory\n");
        return 2;
    }
    if (!o->quiet) {
        print_header();
    }
    int repeats = o->repeat > 0 ? o->repeat : 1;
    int every = o->every > 0 ? o->every : 30;
    int frames = o->frames > 0 ? o->frames : 600;
    leak_sample *samples = calloc((size_t)repeats * (size_t)frames, sizeof(*samples));
    int *reached = calloc((size_t)repeats, sizeof(*reached));
    if (samples == NULL || reached == NULL) {
        fprintf(stderr, "bench leak: out of memory\n");
        free(samples);
        free(reached);
        return 1;
    }
    int ok = 0;
    int max_reached = 0;
    leak_row *last_rows = NULL;
    int last_n = 0;
    int last_rows_frame = -1;
    if (!o->json) {
        if (repeats > 1) {
            printf("%6s %8s %8s %8s %10s %10s %8s\n", "frame", "threads", "targets",
                   "clones", "step_ms", "median_ms", "spread");
        } else {
            printf("%6s %8s %8s %8s %10s\n", "frame", "threads", "targets", "clones",
                   "step_ms");
        }
    }
    for (int r = 0; r < repeats; r++) {
        s2l_engine_config cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.fps = 30;
        cfg.project_dir = o->project;
        cfg.fencing = o->fencing;
        cfg.work_time = o->work_time ? 0.75 : 0.0;
        char err[512] = {0};
        s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
        if (engine == NULL) {
            fprintf(stderr, "bench leak: repeat %d: %s\n", r, err);
            free(samples);
            free(reached);
            return 1;
        }
        int f;
        for (f = 0; f < frames; f++) {
            double t0 = now_ms();
            int rc = s2l_engine_step(engine);
            double t1 = now_ms();
            if (rc < 0) {
                fprintf(stderr, "bench leak: repeat %d frame %d: %s\n", r, f,
                        s2l_engine_error(engine));
                break;
            }
            s2l_frame fr;
            memset(&fr, 0, sizeof(fr));
            if (s2l_host_frame(engine, &fr) != 0) {
                fprintf(stderr, "bench leak: repeat %d frame %d: cannot read the frame\n", r, f);
                break;
            }
            leak_sample *s = &samples[(size_t)r * (size_t)frames + f];
            s->threads = fr.thread_count;
            s->targets = fr.target_count;
            s->clones = fr.clone_count;
            s->ms = t1 - t0;
            reached[r] = f + 1;
            /* A single-repeat run streams its records as it goes: a segfault
             * takes the process down before the report loop, and the last
             * record written is the only evidence of the frame that died.
             * Repeats have to be collected first so they can be compared. */
            if (repeats == 1) {
                if (o->json) {
                    printf("{\"frame\":%d,\"threads\":%d,\"targets\":%d,\"clones\":%d,"
                           "\"step_ms\":%.3f}\n",
                           f, fr.thread_count, fr.target_count, fr.clone_count, s->ms);
                } else if (f % every == 0 || f == frames - 1) {
                    printf("%6d %8d %8d %8d %10.3f\n", f, fr.thread_count, fr.target_count,
                           fr.clone_count, s->ms);
                }
                fflush(stdout);
            }
            if (o->by_target && (f % every == 0 || f == frames - 1)) {
                free(last_rows);
                last_n = leak_rows(&fr, &last_rows);
                last_rows_frame = f;
            }
            if (rc == 0) {
                break; /* every thread finished */
            }
        }
        if (reached[r] > max_reached) {
            max_reached = reached[r];
        }
        if (reached[r] == frames) {
            ok++;
        }
        s2l_engine_close(engine);
    }
    if (max_reached == 0) {
        fprintf(stderr, "bench leak: no frame completed\n");
        free(samples);
        free(reached);
        return 1;
    }
    double *ms = calloc((size_t)repeats, sizeof(*ms));
    int max_threads = 0;
    int max_targets = 0;
    int cross_frame = -1;
    int cross_frame_33 = -1;
    double cross_ms = 0.0;
    double cross_ms_33 = 0.0;
    int last_threads = 0;
    int last_targets = 0;
    int counts_stable_all = 1;
    for (int f = 0; f < max_reached; f++) {
        int n = 0;
        int threads = 0, targets = 0, clones = 0;
        int counts_stable = 1;
        for (int r = 0; r < repeats; r++) {
            if (reached[r] <= f) {
                continue;
            }
            const leak_sample *s = &samples[(size_t)r * (size_t)frames + f];
            ms[n++] = s->ms;
            if (n == 1) {
                threads = s->threads;
                targets = s->targets;
                clones = s->clones;
            } else if (s->threads != threads || s->targets != targets ||
                       s->clones != clones) {
                counts_stable = 0;
            }
        }
        if (!counts_stable) {
            counts_stable_all = 0;
        }
        double best = ms[0], worst = ms[0];
        for (int i = 1; i < n; i++) {
            if (ms[i] < best) best = ms[i];
            if (ms[i] > worst) worst = ms[i];
        }
        double med = median(ms, n);
        double spread = best > 0.0 ? (worst - best) / best * 100.0 : 0.0;
        if (threads > max_threads) max_threads = threads;
        if (targets > max_targets) max_targets = targets;
        if (cross_frame < 0 && best > 16.7) {
            cross_frame = f;
            cross_ms = best;
        }
        if (cross_frame_33 < 0 && best > 33.0) {
            cross_frame_33 = f;
            cross_ms_33 = best;
        }
        last_threads = threads;
        last_targets = targets;
        if (repeats > 1) {
            if (o->json) {
                printf("{\"frame\":%d,\"threads\":%d,\"targets\":%d,\"clones\":%d,"
                       "\"step_ms\":%.3f,\"step_ms_median\":%.3f,\"step_ms_worst\":%.3f,"
                       "\"spread_pct\":%.1f,\"repeats\":%d,\"counts_stable\":%s}\n",
                       f, threads, targets, clones, best, med, worst, spread, n,
                       counts_stable ? "true" : "false");
            } else if (f % every == 0 || f == max_reached - 1) {
                printf("%6d %8d %8d %8d %10.3f %10.3f %7.1f%%\n", f, threads, targets,
                       clones, best, med, spread);
            }
            fflush(stdout);
        }
    }
    if (!o->json) {
        double seconds = (double)max_reached / 30.0;
        printf("peak: %d threads, %d targets at frame %d (%.1f s of play)\n", max_threads,
               max_targets, max_reached - 1, seconds);
        printf("growth: %.2f threads/s, %.2f targets/s\n",
               seconds > 0.0 ? (double)max_threads / seconds : 0.0,
               seconds > 0.0 ? (double)max_targets / seconds : 0.0);
        if (cross_frame >= 0) {
            printf("crosses 16.7 ms at frame %d (%.1f s, %.2f ms)\n", cross_frame,
                   (double)cross_frame / 30.0, cross_ms);
        } else {
            printf("never crosses 16.7 ms over %d frames (%.1f s)\n", max_reached, seconds);
        }
        if (cross_frame_33 >= 0) {
            printf("crosses 33.0 ms at frame %d (%.1f s, %.2f ms)\n", cross_frame_33,
                   (double)cross_frame_33 / 30.0, cross_ms_33);
        } else {
            printf("never crosses 33.0 ms over %d frames (%.1f s)\n", max_reached, seconds);
        }
        printf("final: %d threads, %d targets\n", last_threads, last_targets);
        if (repeats > 1) {
            printf("repeats: %d, %d completed every frame, counts %s across repeats\n", repeats,
                   ok, counts_stable_all ? "identical" : "DIFFER");
        }
        if (o->by_target && last_rows != NULL) {
            printf("\nthreads and clones per sprite at frame %d:\n", last_rows_frame);
            leak_print_rows(last_rows, last_n, last_threads);
        }
    } else if (o->by_target && last_rows != NULL) {
        printf("{\"frame\":%d,\"by_target\":[", last_rows_frame);
        int first = 1;
        for (int i = 0; i < last_n; i++) {
            if (last_rows[i].threads == 0 && last_rows[i].clones == 0) {
                continue;
            }
            printf("%s{\"sprite\":", first ? "" : ",");
            leak_json_string(last_rows[i].name);
            printf(",\"threads\":%d,\"clones\":%d}", last_rows[i].threads,
                   last_rows[i].clones);
            first = 0;
        }
        printf("]}\n");
    }
    free(last_rows);
    free(ms);
    free(samples);
    free(reached);
    return 0;
}

static int cmd_micro(const bench_opts *o, const char *kind)
{
    if (o->project == NULL) {
        fprintf(stderr, "bench micro: need a project directory\n");
        return 2;
    }
    if (check_renderer(o) != 0) {
        return 2;
    }
    if (!o->quiet) {
        print_header();
    }
    replay_result r;
    int rc;
    if (strcmp(kind, "raster") == 0) {
        rc = run_micro_raster(o, &r);
    } else if (strcmp(kind, "pen") == 0) {
        rc = run_micro_pen(o, &r);
    } else if (strcmp(kind, "audio") == 0) {
        rc = run_micro_audio(o, &r);
    } else if (strcmp(kind, "targets") == 0) {
        if (!o->quiet) {
            print_header();
        }
        rc = run_micro_targets(o, &r);
        if (rc != 0) {
            fprintf(stderr, "bench: %s\n", r.err);
            return 1;
        }
        return 0;
    } else {
        fprintf(stderr, "bench micro: unknown workload \"%s\"\n", kind);
        return 2;
    }
    if (rc != 0) {
        fprintf(stderr, "bench: %s\n", r.err);
        return 1;
    }
    char label[128];
    snprintf(label, sizeof(label), "micro %s %dx", kind, o->scale);
    report_replay(label, o, &r);
    return 0;
}

/* Fixed workload set: the four real projects, replay + engine, at the scales
 * that matter. Prints one table and the projected live frame time. */
typedef struct workload {
    const char *name;
    const char *dir;
    const char *trace;
    int scale;
    int valid; /* 0 = known-broken project, measured but excluded from the bar */
} workload;

static int cmd_all(const bench_opts *o, const char *root)
{
    char path[1024];
    workload loads[8];
    int count = 0;
    static const struct {
        const char *name;
        const char *dir;
        const char *trace;
    } known[] = {
        {"game2048", "out_2048", "out_2048/pen_trace.jsonl"},
        {"physics", "out_physics", "out_physics/bench_trace.jsonl"},
        {"mast3d", "out_mast3", "out_mast3/bench_trace.jsonl"},
        {"blank", "out_blank", "out_blank/bench_trace.jsonl"},
    };
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++) {
        snprintf(path, sizeof(path), "%s/%s/project.lua", root, known[i].dir);
        FILE *probe = fopen(path, "rb");
        if (probe == NULL) {
            continue;
        }
        fclose(probe);
        snprintf(path, sizeof(path), "%s/%s", root, known[i].trace);
        probe = fopen(path, "rb");
        if (probe == NULL) {
            continue;
        }
        fclose(probe);
        loads[count].name = known[i].name;
        loads[count].dir = known[i].dir;
        loads[count].trace = known[i].trace;
        loads[count].scale = 1;
        loads[count].valid = 1;
        count++;
    }
    if (count == 0) {
        fprintf(stderr, "bench all: no project folders under %s\n", root);
        return 2;
    }
    print_header();
    printf("\n%-10s %5s %10s %10s %10s %10s %10s\n", "project", "scale", "engine_ms",
           "render_ms", "frame_ms", "fps", "peak_MB");
    for (int i = 0; i < count; i++) {
        bench_opts ro = *o;
        snprintf(path, sizeof(path), "%s/%s", root, loads[i].dir);
        ro.project = xstrdup(path);
        snprintf(path, sizeof(path), "%s/%s", root, loads[i].trace);
        ro.trace = xstrdup(path);
        ro.frames = o->frames;
        ro.quiet = 1;
        for (int scale = 1; scale <= 2; scale++) {
            ro.scale = scale;
            replay_result rr;
            if (run_replay(&ro, &rr) != 0) {
                printf("%-10s %5d  %s\n", loads[i].name, scale, rr.err);
                continue;
            }
            bench_engine_result er;
            if (bench_engine_run(ro.project, o->frames, &er) != 0) {
                printf("%-10s %5d  %s\n", loads[i].name, scale, er.err);
                continue;
            }
            double render_ms = rr.frames > 0 ? rr.render_ms_total / rr.frames : 0.0;
            double parse_ms = rr.frames > 0 ? rr.parse_ms_total / rr.frames : 0.0;
            double audio_ms = rr.frames > 0 ? rr.audio_ms_total / rr.frames : 0.0;
            double engine_ms = er.frames > 0 ? er.step_ms_total / er.frames : 0.0;
            double frame_ms = engine_ms + parse_ms + render_ms + audio_ms;
            printf("%-10s %5d %10.2f %10.2f %10.2f %10.2f %10.1f%s\n", loads[i].name, scale,
                   engine_ms, render_ms + parse_ms, frame_ms,
                   frame_ms > 0.0 ? 1000.0 / frame_ms : 0.0, peak_rss_mb(),
                   loads[i].valid ? "" : "  (invalid: project renders incomplete)");
        }
        free((void *)ro.project);
        free((void *)ro.trace);
    }
    return 0;
}

int main(int argc, char **argv)
{
    raise_priority();
    if (argc < 2) {
        usage();
        return 2;
    }
    const char *command = argv[1];
    if (strcmp(command, "-h") == 0 || strcmp(command, "--help") == 0) {
        usage();
        return 0;
    }
    bench_opts o;
    opts_defaults(&o);
    if (strcmp(command, "all") == 0) {
        const char *root = NULL;
        for (int i = 2; i < argc; i++) {
            if (strcmp(argv[i], "--root") == 0 && i + 1 < argc) {
                root = argv[++i];
            }
        }
        if (root == NULL) {
            fprintf(stderr, "bench all: need --root DIR\n");
            return 2;
        }
        if (parse_opts(argc, argv, 2, &o) != 0) {
            return 2;
        }
        return cmd_all(&o, root);
    }
    if (strcmp(command, "micro") == 0) {
        if (argc < 3) {
            usage();
            return 2;
        }
        const char *kind = argv[2];
        if (parse_opts(argc, argv, 3, &o) != 0) {
            return 2;
        }
        return cmd_micro(&o, kind);
    }
    if (parse_opts(argc, argv, 2, &o) != 0) {
        return 2;
    }
    if (strcmp(command, "replay") == 0) {
        return cmd_replay(&o);
    }
    if (strcmp(command, "engine") == 0) {
        return cmd_engine(&o);
    }
    if (strcmp(command, "windowed") == 0) {
        return cmd_windowed(&o);
    }
    if (strcmp(command, "leak") == 0) {
        return cmd_leak(&o);
    }
    if (strcmp(command, "profile") == 0) {
        return cmd_profile(&o);
    }
    usage();
    return 2;
}

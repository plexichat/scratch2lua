#include "bench_internal.h"

/* ------------------------------------------------------------------------- */
/* Replay workload: trace.jsonl -> renderer + mixer                          */
/* ------------------------------------------------------------------------- */

host_clip *clip_for(clip_cache *cache, const host_project *project, const char *asset,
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

void clip_cache_free(clip_cache *cache)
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

int run_replay(const bench_opts *opts, replay_result *out)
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
void build_static_frame(const host_project *project, host_frame *frame)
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

int run_micro_raster(const bench_opts *opts, replay_result *out)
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

int run_micro_pen(const bench_opts *opts, replay_result *out)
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

int run_micro_audio(const bench_opts *opts, replay_result *out)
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
int run_micro_targets(const bench_opts *opts, replay_result *out)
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
int run_windowed(const bench_opts *opts, windowed_result *out)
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
    if (renderer_kind(opts) == HOST_RENDERER_GPU && opts->no_ui) {
        int win_w = stage_w * view_scale;
        int win_h = stage_h * view_scale;
        hidden = host_window_create_hidden(win_w, win_h, err, sizeof(err));
        if (hidden != NULL &&
            host_render_attach_window(render, host_window_hwnd(hidden), win_w, win_h, 0, 0,
                                      (double)view_scale, err, sizeof(err)) == 0) {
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

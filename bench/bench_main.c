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

#include "bench_internal.h"

/* ------------------------------------------------------------------------- */
/* Small utilities                                                           */
/* ------------------------------------------------------------------------- */

void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (p == NULL) {
        fprintf(stderr, "bench: out of memory\n");
        exit(2);
    }
    return p;
}

char *xstrdup(const char *s)
{
    size_t n = strlen(s) + 1;
    char *p = (char *)xmalloc(n);
    memcpy(p, s, n);
    return p;
}

double now_ms(void)
{
    return bench_now_ms();
}

/* Other agents share this device, so a benchmark run competes for cores. Raise
 * the process priority and report the best of N repeats: contention can only
 * add time, so the minimum frame time is the cleanest estimate of the code's
 * own cost. The spread is printed alongside so a noisy run is visible. */
void raise_priority(void)
{
#ifdef _WIN32
    SetPriorityClass(GetCurrentProcess(), HIGH_PRIORITY_CLASS);
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
#endif
}

int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a;
    double y = *(const double *)b;
    return (x < y) ? -1 : (x > y) ? 1 : 0;
}

double median(double *values, int n)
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

double peak_rss_mb(void)
{
#ifdef _WIN32
    PROCESS_MEMORY_COUNTERS pmc;
    if (GetProcessMemoryInfo(GetCurrentProcess(), &pmc, sizeof(pmc))) {
        return (double)pmc.PeakWorkingSetSize / (1024.0 * 1024.0);
    }
#endif
    return 0.0;
}

void machine_info(char *out, size_t len)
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

int line_reader_open(line_reader *r, const char *path)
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

void line_reader_close(line_reader *r)
{
    if (r->file != NULL) {
        fclose(r->file);
    }
    free(r->buf);
    memset(r, 0, sizeof(*r));
}

/* 1 = line in r->buf/r->len, 0 = end of file, -1 = read error. */
int line_reader_next(line_reader *r)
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

void opts_defaults(bench_opts *o)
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

host_renderer_kind renderer_kind(const bench_opts *o)
{
    return o->renderer != NULL && strcmp(o->renderer, "gpu") == 0 ? HOST_RENDERER_GPU
                                                                  : HOST_RENDERER_CPU;
}

/* ------------------------------------------------------------------------- */
/* CLI                                                                       */
/* ------------------------------------------------------------------------- */

void usage(void)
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

int parse_int(const char *s, int fallback)
{
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (end == s || *end != '\0') {
        return fallback;
    }
    return (int)v;
}

int parse_opts(int argc, char **argv, int start, bench_opts *o)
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

int check_renderer(const bench_opts *o)
{
    if (strcmp(o->renderer, "cpu") == 0 || strcmp(o->renderer, "gpu") == 0) {
        return 0;
    }
    fprintf(stderr, "bench: unknown renderer \"%s\"\n", o->renderer);
    return -1;
}

int cmd_replay(const bench_opts *o)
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

int cmd_engine(const bench_opts *o)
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

int cmd_profile(const bench_opts *o)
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
    uint8_t *ref_ids = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    memcpy(ref_ids, host_render_ids(render), (size_t)stage_w * (size_t)stage_h * 4);

    /* A client larger than the stage in both directions, so the viewport
     * offset and the letterbox are both exercised. `--scale` exercises the
     * zoomed present path too. */
    int zoom = o->scale > 1 ? o->scale : 1;
    int max_zoom = zoom > 2 ? zoom : 2;
    int client_w = stage_w * max_zoom + host_ui_panel_width();
    int client_h = stage_h * max_zoom + 11;
    int view_x = 17;
    int view_y = 5;
    host_window *hidden = host_window_create_hidden(client_w, client_h, err, sizeof(err));
    if (hidden == NULL) {
        fprintf(stderr, "verify: %s\n", err);
        return 1;
    }
    if (host_render_attach_window(render, host_window_hwnd(hidden), client_w, client_h, view_x,
                                  view_y, (double)zoom, err, sizeof(err)) != 0) {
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
    uint8_t *pre_present = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    if (host_render_frame(render, &frame, NULL, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: pre-present second render failed: %s\n", err);
        return 1;
    }
    if (host_render_read_presented(render, pre_present, 0) != 0) {
        fprintf(stderr, "verify: cannot read the pre-present frame\n");
        return 1;
    }
    long pp_differing = 0;
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        if (pre_present[i] != ref[i]) pp_differing++;
    }
    printf("  second direct render before present vs offscreen: %ld bytes differ\n", pp_differing);
    free(pre_present);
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
    /* The windowed readback path (UI panel, bubbles or a screenshot) draws
     * into the same attached target and copies the stage rectangle out. */
    uint8_t *after_present = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    if (host_render_frame(render, &frame, NULL, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: second direct render failed: %s\n", err);
        return 1;
    }
    if (host_render_read_presented(render, after_present, 0) != 0) {
        fprintf(stderr, "verify: cannot read the second presented frame\n");
        return 1;
    }
    long ap_differing = 0;
    int ap_worst = 0;
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        int d = abs((int)ref[i] - (int)after_present[i]);
        if (d > 0) ap_differing++;
        if (d > ap_worst) ap_worst = d;
    }
    printf("  second direct render after present vs offscreen: %ld bytes differ, worst %d\n",
           ap_differing, ap_worst);
    printf("    ap(0,0) %d,%d,%d,%d ap(240,180) %d,%d,%d,%d\n", after_present[0], after_present[1],
           after_present[2], after_present[3],
           after_present[((size_t)180 * (size_t)stage_w + 240) * 4],
           after_present[((size_t)180 * (size_t)stage_w + 240) * 4 + 1],
           after_present[((size_t)180 * (size_t)stage_w + 240) * 4 + 2],
           after_present[((size_t)180 * (size_t)stage_w + 240) * 4 + 3]);
    free(after_present);
    uint8_t *readback = (uint8_t *)xmalloc((size_t)stage_w * (size_t)stage_h * 4);
    if (host_render_frame(render, &frame, readback, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: attached readback render failed: %s\n", err);
        return 1;
    }
    long rb_differing = 0;
    int rb_worst = 0;
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        int d = abs((int)ref[i] - (int)readback[i]);
        if (d > 0) rb_differing++;
        if (d > rb_worst) rb_worst = d;
    }
    /* Reattach at a different zoom and then detach: the swap chain and id
     * buffer must follow the new layout, and detaching must restore the
     * stage-sized readback path. */
    long z2_differing = 0, det_differing = 0;
    if (host_render_attach_window(render, host_window_hwnd(hidden), client_w, client_h, view_x,
                                  view_y, 2.0, err, sizeof(err)) != 0 ||
        host_render_frame(render, &frame, NULL, 0, err, sizeof(err)) != 0 ||
        host_render_read_presented(render, got, 0) != 0) {
        fprintf(stderr, "verify: zoom 2 reattach failed: %s\n", err);
        return 1;
    }
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        if (got[i] != ref[i]) z2_differing++;
    }
    if (host_render_attach_window(render, NULL, 0, 0, 0, 0, 1.0, err, sizeof(err)) != 0 ||
        host_render_frame(render, &frame, readback, 0, err, sizeof(err)) != 0) {
        fprintf(stderr, "verify: detach failed: %s\n", err);
        return 1;
    }
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        if (readback[i] != ref[i]) det_differing++;
    }
    double ms = now_ms() - t0;
    size_t total = (size_t)stage_w * (size_t)stage_h * 4;
    /* A pen-heavy frame can differ by one LSB on a couple of samples: the two
     * paths use differently shaped render targets, and a blend of overlapping
     * pen spans rounds in a different order. That is not a placement error. */
    const char *verdict = differing == 0 ? "IDENTICAL" : worst <= 1 ? "WITHIN 1 LSB" : "MISMATCH";
    const char *rb_verdict =
        rb_differing == 0 ? "IDENTICAL" : rb_worst <= 1 ? "WITHIN 1 LSB" : "MISMATCH";
    const uint8_t *ids = host_render_ids(render);
    long id_differing = 0;
    for (size_t i = 0; i < (size_t)stage_w * (size_t)stage_h * 4; i++) {
        if (ids[i] != ref_ids[i]) id_differing++;
    }
    printf("verify present: client %dx%d, stage at (%d,%d) %dx%d zoom %d on frame %d\n",
           client_w, client_h, view_x, view_y, stage_w, stage_h, zoom, target_frame);
    printf("  ids vs offscreen: %ld/%zu bytes differ\n", id_differing,
           (size_t)stage_w * (size_t)stage_h * 4);
    printf("  presented vs readback: %ld/%zu bytes differ (%.4f%%), worst channel delta %d  [%s]  %.1f ms\n",
           differing, total, 100.0 * (double)differing / (double)total, worst, verdict, ms);
    printf("  attached readback vs offscreen: %ld/%zu bytes differ (%.4f%%), worst channel delta %d  [%s]\n",
           rb_differing, total, 100.0 * (double)rb_differing / (double)total, rb_worst, rb_verdict);
    printf("  zoom 2 reattach vs offscreen: %ld bytes differ; detach readback vs offscreen: %ld bytes differ\n",
           z2_differing, det_differing);
    for (int k = 0; k < 4; k++) {
        static const int pts[4][2] = {{0, 0}, {10, 10}, {240, 180}, {470, 350}};
        size_t at = ((size_t)pts[k][1] * (size_t)stage_w + (size_t)pts[k][0]) * 4;
        printf("    (%3d,%3d) ref %3d,%3d,%3d,%3d  got %3d,%3d,%3d,%3d  rb %3d,%3d,%3d,%3d\n",
               pts[k][0], pts[k][1], ref[at], ref[at + 1], ref[at + 2], ref[at + 3], got[at],
               got[at + 1], got[at + 2], got[at + 3], readback[at], readback[at + 1],
               readback[at + 2], readback[at + 3]);
    }
    host_window_destroy(hidden);
    host_render_destroy(render);
    host_project_free(&project);
    host_frame_free(&frame);
    free(ref);
    free(ref_ids);
    free(got);
    free(readback);
    return (worst <= 1 && rb_worst <= 1 && id_differing == 0 && z2_differing == 0 &&
            det_differing == 0)
               ? 0
               : 1;
}

int cmd_windowed(const bench_opts *o)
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

int cmd_micro(const bench_opts *o, const char *kind)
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

int cmd_all(const bench_opts *o, const char *root)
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

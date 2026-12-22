#include "bench_internal.h"

/* ------------------------------------------------------------------------- */
/* Reporting                                                                 */
/* ------------------------------------------------------------------------- */

void print_header(void)
{
    char machine[512];
    machine_info(machine, sizeof(machine));
    printf("bench: scratch2lua C runtime\n");
    printf("machine: %s\n", machine);
}

void report_replay(const char *label, const bench_opts *opts, const replay_result *r)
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

void report_engine(const char *label, const bench_opts *opts,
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

double windowed_frame_ms(const windowed_result *r)
{
    if (r->frames <= 0) {
        return 0.0;
    }
    return (r->render_ms + r->zoom_ms + r->ui_ms + r->copy_ms + r->blit_dib_ms + r->present_ms) /
           (double)r->frames;
}

void report_windowed(const char *label, const bench_opts *opts, const windowed_result *r)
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

int cmd_leak(const bench_opts *o)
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

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "host_run.h"
#include "host_trace_source.h"
#include "host_render.h"
#include "host_frame.h"
#include "host_image.h"
#include "host_ui.h"
#include "host_win32.h"
#include "tw/tw_interpolate.h"
#include "tw/tw_settings.h"
#include "tw/tw_debug.h"
#include "tw/tw_debug_ui.h"
#include "tw/tw_mouse.h"

/* ------------------------------------------------------------------------- */
/* Offscreen rendering                                                       */
/* ------------------------------------------------------------------------- */

int run_offscreen(trace_source *source, const host_project *project,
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
    render_options.draw_controls = options->controls;
    render_options.kind = options->renderer ? HOST_RENDERER_GPU : HOST_RENDERER_CPU;
    host_render *render = host_render_create(project, &render_options, err, sizeof(err));
    if (render == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    if (options->ask_text != NULL) {
        host_render_set_ask_text(render, options->ask_text);
    }
    startup_mark("renderer");
    int width = host_render_width(render);
    int height = host_render_height(render);
    if (!options->quiet) {
        printf("renderer: %s\n", host_render_description(render));
        printf("audio: disabled\n");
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
    int auto_answered = 0;
    tw_interp interp;
    tw_interp_init(&interp, NULL, 0);
    clock_t started = clock();
    int profiling = getenv("S2L_PROFILE") != NULL;
    double prof_parse = 0.0, prof_render = 0.0;
    double prof_ui = 0.0, prof_present = 0.0;
    double timing_step_total = 0.0;
    double timing_render_total = 0.0;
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
        apply_answer_plan(source, options, seen);
        double step_start = options->timing ? host_window_seconds() : 0.0;
        int have = trace_source_next(source, &frame, err, sizeof(err));
        double frame_step_ms =
            options->timing ? (host_window_seconds() - step_start) * 1000.0 : 0.0;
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
        apply_auto_answer(source, options, &frame, &auto_answered);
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
        int paused = options->paused ||
                     (options->pause_at >= 0 && frame.frame >= options->pause_at);
        host_render_set_paused(render, paused);
        double render_start = options->timing ? host_window_seconds() : 0.0;
        int render_status = host_render_frame(render, &frame, rgba, 0, err, sizeof(err));
        double frame_render_ms =
            options->timing ? (host_window_seconds() - render_start) * 1000.0 : 0.0;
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
            fprintf(stderr, "frame-profile: %d step %.2f ms render %.2f ms pen %d\n",
                    frame.frame, prof_step, render_phase, frame.pen_count);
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
        if (options->timing) {
            timing_step_total += frame_step_ms;
            timing_render_total += frame_render_ms;
        }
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
    if (options->timing) {
        double step_ms = rendered > 0 ? timing_step_total / rendered : 0.0;
        double render_ms = rendered > 0 ? timing_render_total / rendered : 0.0;
        double step_render_ms =
            rendered > 0 ? (timing_step_total + timing_render_total) / rendered : 0.0;
        printf("timing: frames %d step_ms %.3f render_ms %.3f step_render_ms %.3f\n", rendered,
               step_ms, render_ms, step_render_ms);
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

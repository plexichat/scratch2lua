#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_run.h"
#include "host_trace_source.h"
#include "host_render.h"
#include "host_frame.h"
#include "host_ui.h"
#include "host_audio.h"
#include "host_keymap.h"
#include "host_win32.h"
#include "host_image.h"
#include "host_gdi.h"
#include "host_crash.h"
#include "tw/tw_settings.h"
#include "tw/tw_debug.h"
#include "tw/tw_debug_ui.h"
#include "tw/tw_interpolate.h"
#include "tw/tw_mouse.h"
#include "tw/tw_win32_lock.h"

/* ------------------------------------------------------------------------- */
/* Windowed play                                                             */
/* ------------------------------------------------------------------------- */

int run_window(trace_source *source, const host_project *project, const run_options *options)
{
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
    /* A right-hand column exists only when one of the UI layers will actually
     * paint it: otherwise the window is exactly the stage and there is no dead
     * strip beside it. The debugger panel replaces the inspector when it is
     * on. */
    int show_ui = options->tw.debug || options->ui_overlay || options->ui_inspector;
    int panel_w = !show_ui ? 0
                           : (options->tw.debug ? tw_debug_ui_panel_width()
                                                : host_ui_panel_width());
    /* --hidden keeps the whole windowed loop - message pump, keymap, engine -
     * but never shows the window, so the input path can be exercised without
     * anything appearing on the user's desktop. */
    /* Open at the largest whole zoom of the stage that fits comfortably on the
     * desktop: a 480x360 window on a 4K screen is unreadably small, and any
     * non-integer zoom costs a resample of the whole frame every frame. */
    int initial_zoom = 1;
    if (!options->hidden) {
        int screen_w = GetSystemMetrics(SM_CXSCREEN);
        int screen_h = GetSystemMetrics(SM_CYSCREEN);
        for (int zoom = 4; zoom > 1; zoom--) {
            if ((stage_w + panel_w) * zoom + 120 <= screen_w &&
                stage_h * zoom + 160 <= screen_h) {
                initial_zoom = zoom;
                break;
            }
        }
    }
    host_window *window =
        options->hidden
            ? host_window_create_hidden(stage_w + panel_w, stage_h, err, sizeof(err))
            : host_window_create(title, (stage_w + panel_w) * initial_zoom,
                                 stage_h * initial_zoom, err, sizeof(err));
    if (window == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        return 1;
    }
    startup_mark("window");
    if (options->park) {
        host_window_park(window);
    }
    /* Nothing but a window the user is actually looking at may touch the audio
     * device - not even the prefetch, which opens it. A hidden or off-screen
     * run is a test run, and its sound would be audible to whoever is using
     * the machine. */
    int audible = !options->hidden && !options->park;
    if (!options->no_audio && audible) {
        host_audio_prefetch();
    }
    int client_w = (stage_w + panel_w) * initial_zoom;
    int client_h = stage_h * initial_zoom;
    /* Presentation layout: the stage raster is blitted with an integer zoom
     * into the window, letterboxed; the debug panel keeps its fixed width on
     * the right. Recomputed on every resize. */
    double view_scale = 1.0;
    int view_x = 0, view_y = 0;
    host_compute_layout(client_w, client_h, stage_w, stage_h, panel_w, &view_scale, &view_x,
                        &view_y);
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
    render_options.draw_controls = 1;
    render_options.kind = options->renderer ? HOST_RENDERER_GPU : HOST_RENDERER_CPU;
    /* Step the engine for the first frame before waiting on the renderer:
     * the GPU device is built on a prefetch thread, so the first frame's
     * simulation runs while that worker finishes instead of after it. */
    host_frame frame;
    host_frame_init(&frame);
    apply_answer_plan(source, options, 0);
    int have_frame = trace_source_next(source, &frame, err, sizeof(err));
    if (have_frame < 0) {
        fprintf(stderr, "scratchhost: %s\n", err);
        have_frame = 0;
    }
    if (have_frame == 0) {
        fprintf(stderr, "scratchhost: the trace has no frames\n");
    }
    host_render *render = host_render_create(project, &render_options, err, sizeof(err));
    if (render == NULL) {
        fprintf(stderr, "scratchhost: %s\n", err);
        host_frame_free(&frame);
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
            host_frame_free(&frame);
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
    if (options->renderer != 0 &&
        host_render_attach_window(render, host_window_hwnd(window), client_w, client_h, view_x,
                                  view_y, view_scale, err, sizeof(err)) != 0 &&
        err[0] != '\0') {
        fprintf(stderr, "scratchhost: direct present unavailable (%s); using the readback path\n",
                err);
    }
    host_audio *audio = NULL;
    if (!options->no_audio && audible) {
        char audio_err[256] = {0};
        audio = host_audio_create(1, audio_err, sizeof(audio_err));
        if (audio == NULL) {
            fprintf(stderr, "scratchhost: audio unavailable (%s); playing silent\n", audio_err);
        }
    } else if (!options->quiet) {
        printf("audio: disabled\n");
    }
    startup_mark("first-frame");
    /* TurboWarp pointer lock: the addon requests the lock when the project
     * starts and on every click inside the canvas, and releases it on Esc. */
    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    tw_debug debug;
    tw_debug_init(&debug);
    if (options->paused) {
        tw_debug_set_paused(&debug, 1);
    }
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
            host_crash_set_log_path(options->log_path);
        }
    }
    double accumulator = 0.0;
    double started = host_window_seconds();
    double frame_ms_sum = 0.0, frame_ms_worst = 0.0;
    int peak_targets = 0, peak_threads = 0, total_errors = 0;
    host_dispatch_sounds(audio, &frame, project, log_file, started, &total_errors);
    int last_seen_targets = -1, last_seen_threads = -1, last_seen_missing = 0;
    double last_status = 0.0;
    double last_time = host_window_seconds();
    double last_step_time = last_time;
    double fps_measured = fps_target;
    double fps_accum = 0.0;
    int fps_frames = 0;
    int frames_shown = have_frame > 0 ? 1 : 0;
    int renders_shown = 0;
    int running = 1;
    int status = 0;
    int screenshot_taken = 0;
    int first_frame = 1;
    int profiling = getenv("S2L_PROFILE") != NULL;
    double prof_render = 0.0, prof_blit = 0.0, prof_ui = 0.0, prof_present = 0.0;
    int auto_answered = 0;
    host_ask_input ask;
    host_ask_input_init(&ask, options->ask_text);
    int next_frame_index = have_frame > 0 ? frame.frame + 1 : 0;
    int pause_at_done = options->paused ? 1 : 0;
    host_window_log window_log;
    host_window_log_init(&window_log);
    if (have_frame > 0) {
        apply_auto_answer(source, options, &frame, &auto_answered);
    }
    while (running) {
        double frame_start = host_window_seconds();
        host_window_events events;
        if (host_window_poll(window, &events) != 0) {
            break;
        }
        host_window_events project_events;
        host_debug_actions actions;
        if (options->input_log != NULL) {
            /* Ground truth for "the window gets no input": every event the
             * message pump delivered this frame, appended so a run on a real
             * desktop can be inspected afterwards. */
            int pressed = 0, held = 0;
            for (int vk = 0; vk < 256; vk++) {
                pressed += events.key_pressed[vk] ? 1 : 0;
                held += events.key_down[vk] ? 1 : 0;
            }
            FILE *log = fopen(options->input_log, "a");
            if (log != NULL) {
                fprintf(log,
                        "frame %d: pressed=%d held=%d click=%d mouse=%d,%d buttons=%d fg=%d\n",
                        frames_shown, pressed, held, events.click, events.mouse_x,
                        events.mouse_y, events.buttons_down,
                        GetForegroundWindow() == (HWND)host_window_hwnd(window) ? 1 : 0);
                fclose(log);
            }
        }
        int asking = host_ask_input_asking(&frame);
        host_ask_input_sync(&ask, asking);
        int toggle_pause = host_pause_shortcut(&events);
        int click_consumed = 0;
        int submit_answer = 0;
        int layer_was_active = debug_layer;
        if (events.click) {
            double click_x = host_stage_from_client(events.mouse_x, view_x, view_scale);
            double click_y = host_stage_from_client(events.mouse_y, view_y, view_scale);
            double px, py, pw, ph;
            if (host_render_pause_rect(render, &px, &py, &pw, &ph) &&
                host_rect_contains(click_x, click_y, px, py, pw, ph)) {
                toggle_pause ^= 1;
                click_consumed = 1;
            } else if (asking && !layer_was_active) {
                double bx, by, bw, bh;
                if (host_render_question_submit_rect(&frame, &bx, &by, &bw, &bh) &&
                    host_rect_contains(click_x, click_y, bx, by, bw, bh)) {
                    submit_answer = 1;
                }
                click_consumed = 1;
            }
        }
        debug_layer = host_keymap_route(&options->keymap, debug_layer, &events, &actions,
                                        &project_events);
        ui.debug_layer = debug_layer;
        if (asking) {
            memset(project_events.key_down, 0, sizeof(project_events.key_down));
            memset(project_events.key_pressed, 0, sizeof(project_events.key_pressed));
        }
        if (click_consumed) {
            project_events.click = 0;
        }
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
        /* The mouse model is updated for every project, not only the ones that
         * ask for a pointer lock: without this an unlocked project kept the
         * model at its default, so mouse x/y stayed 0 and the button never
         * reported down, whatever the user did with the mouse. */
        double delta_x = 0.0;
        double delta_y = 0.0;
        if (lock != NULL && tw_lock_read_delta(lock, &delta_x, &delta_y)) {
            if (delta_x != 0.0 || delta_y != 0.0) {
                tw_mouse_move_delta(&mouse, &options->tw, delta_x, delta_y);
            }
        } else {
            /* Unlocked: the cursor position is the mouse position, mapped back
             * through the layout transform so it lands on the pixel of the
             * stage drawn under the cursor at any zoom, then clamped exactly as
             * Mouse.postData does. */
            tw_mouse_set_position(&mouse, &options->tw,
                                  host_stage_from_client(events.mouse_x, view_x, view_scale),
                                  host_stage_from_client(events.mouse_y, view_y, view_scale));
        }
        for (int button = 0; button < 3; button++) {
            if ((events.buttons_changed & (1 << button)) != 0) {
                tw_mouse_button(&mouse, &options->tw, button,
                                (events.buttons_down >> button) & 1);
                /* The addon re-requests the lock on a click inside the canvas
                 * once it has been released. */
                if (lock != NULL && !tw_lock_active(lock) &&
                    ((events.buttons_down >> button) & 1) != 0) {
                    tw_lock_acquire(lock);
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
        if (actions.pause ^ toggle_pause) {
            host_window_set_paused(&debug, audio, !tw_debug_is_paused(&debug));
            ui.paused = tw_debug_is_paused(&debug);
        }
        if (asking && !layer_was_active && !debug_layer) {
            if (host_ask_input_type(&ask, &events) || submit_answer) {
                snprintf(source->pending.answer, sizeof(source->pending.answer), "%s", ask.text);
                source->pending.valid = 1;
                auto_answered = 1;
                host_ask_input_clear(&ask);
            }
        }
        if (!pause_at_done && options->pause_at >= 0 && frame.frame >= options->pause_at) {
            host_window_set_paused(&debug, audio, 1);
            ui.paused = 1;
            pause_at_done = 1;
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
            auto_answered = 0;
            host_ask_input_reset(&ask, options->ask_text);
            ask.was_asking = 0;
            next_frame_index = 0;
            apply_answer_plan(source, options, 0);
            if (trace_source_next(source, &frame, err, sizeof(err)) <= 0) {
                fprintf(stderr, "scratchhost: cannot restart the trace\n");
            } else {
                next_frame_index = frame.frame + 1;
                apply_auto_answer(source, options, &frame, &auto_answered);
                host_dispatch_sounds(audio, &frame, project, log_file, started, &total_errors);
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
            /* A tap released before this poll still has to reach the project
             * for one frame: key_pressed is the edge the poll captured. */
            int keys_this_frame[256];
            for (int key = 0; key < 256; key++) {
                keys_this_frame[key] =
                    project_events.key_down[key] || project_events.key_pressed[key];
            }
            host_window_format_keys(keys_this_frame, source->pending.keys_down,
                                    sizeof(source->pending.keys_down));
            source->pending.valid = 1;
        }
        if (events.resized) {
            client_w = host_window_width(window);
            client_h = host_window_height(window);
            host_compute_layout(client_w, client_h, stage_w, stage_h, panel_w, &view_scale,
                                &view_x, &view_y);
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
             * the direct-present target has to follow. If the chain cannot
             * follow the new size, drop it: the readback path then keeps
             * presenting, instead of the window freezing on its last frame. */
            if (host_render_attach_window(render, host_window_hwnd(window), client_w, client_h,
                                          view_x, view_y, view_scale, err, sizeof(err)) != 0) {
                host_render_attach_window(render, NULL, 0, 0, 0, 0, 1.0, err, sizeof(err));
            }
        }
        if (events.click && !click_consumed) {
            const uint8_t *ids = host_render_ids(render);
            /* Map the click back from presented pixels to the stage raster. */
            int stage_px = (int)host_stage_from_client(events.mouse_x, view_x, view_scale);
            int stage_py = (int)host_stage_from_client(events.mouse_y, view_y, view_scale);
            int picked = host_ui_pick(ids, stage_w, stage_h, stage_px, stage_py);
            if (picked >= 0) {
                ui.selected = picked;
            }
        }
        int stepped = 0;
        int steps = 0;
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
            double max_accum = ui.speed > 1.0 ? ui.speed : 1.0;
            if (accumulator > max_accum) {
                accumulator = max_accum;
            }
            int budget = 8;
            while (accumulator >= 1.0 && budget-- > 0) {
                accumulator -= 1.0;
                apply_key_plan(source, options, frames_shown + steps);
                apply_answer_plan(source, options, next_frame_index);
                int have = trace_source_next(source, &frame, err, sizeof(err));
                if (have > 0) {
                    next_frame_index = frame.frame + 1;
                    apply_auto_answer(source, options, &frame, &auto_answered);
                }
                if (have < 0) {
                    fprintf(stderr, "scratchhost: lua error: %s\n", err);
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
                        next_frame_index = 0;
                        apply_answer_plan(source, options, 0);
                        have = trace_source_next(source, &frame, err, sizeof(err));
                        if (have <= 0) {
                            running = 0;
                            break;
                        }
                        next_frame_index = frame.frame + 1;
                        apply_auto_answer(source, options, &frame, &auto_answered);
                    } else {
                        running = 0;
                        break;
                    }
                }
                host_dispatch_sounds(audio, &frame, project, log_file, started, &total_errors);
                stepped = 1;
                steps++;
            }
        } else if (tw_debug_wants_step(&debug)) {
            apply_key_plan(source, options, frames_shown);
            apply_answer_plan(source, options, next_frame_index);
            int have = trace_source_next(source, &frame, err, sizeof(err));
            if (have > 0) {
                next_frame_index = frame.frame + 1;
                apply_auto_answer(source, options, &frame, &auto_answered);
            }
            if (have < 0) {
                fprintf(stderr, "scratchhost: lua error: %s\n", err);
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
            if (have <= 0) {
                if (options->loop) {
                    host_audio_stop_all(audio);
                    trace_source_rewind(source);
                    host_render_reset_pen(render);
                    host_frame_free(&frame);
                    host_frame_init(&frame);
                    next_frame_index = 0;
                    apply_answer_plan(source, options, 0);
                    have = trace_source_next(source, &frame, err, sizeof(err));
                    if (have > 0) {
                        next_frame_index = frame.frame + 1;
                        apply_auto_answer(source, options, &frame, &auto_answered);
                    }
                }
            }
            if (have <= 0) {
                running = 0;
            } else {
                host_dispatch_sounds(audio, &frame, project, log_file, started, &total_errors);
                stepped = 1;
                steps = 1;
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
        }
        int paused_now = tw_debug_is_paused(&debug) ? 1 : 0;
        ui.paused = paused_now;
        int render_asking = host_ask_input_asking(&frame);
        host_ask_input_sync(&ask, render_asking);
        host_render_set_paused(render, paused_now);
        host_render_set_ask_text(render, render_asking ? ask.text : "");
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
        int bubble = host_render_needs_cpu(&frame);
        /* A screenshot reads the client raster, so keep the frame on the
         * readback path until the requested frame has been captured. */
        int screenshot_due = options->screenshot != NULL && !screenshot_taken;
        int direct = host_render_has_present(render) && !ui_pixels && !bubble && !screenshot_due &&
                     !render_options.draw_controls;
        host_window_set_paint_enabled(window, !direct);
        int render_needed = stepped || ui_pixels || bubble || events.resized || events.click ||
                            screenshot_due || first_frame;
        int render_status = 0;
        if (!render_needed) {
            /* The engine has not advanced and nothing on screen changed. Do
             * not render or present again: a flip-model Present can block once
             * DXGI's frame queue fills, and the window would stop pumping
             * messages while it waits. */
        } else if (direct) {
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
        if (render_needed) {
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
        }
        if (render_needed) {
        if (profiling) {
            prof_render += (host_window_seconds() - phase_start) * 1000.0;
            phase_start = host_window_seconds();
        }
        if (direct) {
            if (host_render_present(render) != 0) {
                /* The swapchain went away (a lost device, a mode change). Fall
                 * back to the readback path from the next frame on. */
                host_render_attach_window(render, NULL, 0, 0, 0, 0, 1.0, err, sizeof(err));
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
            } else if (show_ui) {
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
        first_frame = 0;
        }
        double frame_ms = (host_window_seconds() - frame_start) * 1000.0;
        if (stepped) {
            frame_ms_sum += frame_ms;
            renders_shown++;
            if (frame_ms > frame_ms_worst) {
                frame_ms_worst = frame_ms;
            }
        }
        if (frame.target_count > peak_targets) {
            peak_targets = frame.target_count;
        }
        if (frame.thread_count > peak_threads) {
            peak_threads = frame.thread_count;
        }
        if (log_file != NULL) {
            double elapsed = host_window_seconds() - started;
            if (stepped && frame_ms > 50.0) {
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
            int paused_log = tw_debug_is_paused(&debug) ? 1 : 0;
            host_window_log_frame(&window_log, log_file, render, &frame, paused_log, elapsed);
            fflush(log_file);
        }
        host_crash_note_frame(frame.frame);
        if (stepped) {
            double step_delta = now - last_step_time;
            last_step_time = now;
            frames_shown += steps;
            if (step_delta > 0.0 && steps > 0) {
                fps_accum += step_delta;
                fps_frames += 1;
            }
            if (fps_accum >= 0.25) {
                fps_measured = fps_frames / fps_accum;
                fps_accum = 0.0;
                fps_frames = 0;
                if (host_window_seconds() - last_status >= 0.5) {
                    last_status = host_window_seconds();
                    printf("\rframe %d | %5.1f fps | %5.1f ms | tgt %d | thr %d   ", frame.frame,
                           fps_measured, renders_shown > 0 ? frame_ms_sum / renders_shown : 0.0,
                           frame.target_count, frame.thread_count);
                    fflush(stdout);
                }
            }
        }
        if (options->screenshot != NULL && !screenshot_taken &&
            frame.frame >= options->screenshot_frame) {
            if (host_image_write_png(options->screenshot, client, client_w, client_h) == 0) {
                printf("screenshot: %s (frame %d)\n", options->screenshot, frame.frame);
            }
            screenshot_taken = 1;
        }
        if (options->frames > 0 && frames_shown >= options->frames) {
            break;
        }
        if (!stepped) {
            Sleep(1);
        }
    }
    if (profiling && renders_shown > 0) {
        double paint_ms = 0.0;
        long paint_count = 0;
        host_window_paint_stats(window, &paint_ms, &paint_count);
        fprintf(stderr,
                "profile: %d frames, %d renders, per-frame render %.2f ms, blit %.2f ms, "
                "ui %.2f ms, present %.2f ms, paint %.2f ms over %ld paints\n",
                frames_shown, renders_shown, prof_render / renders_shown,
                prof_blit / renders_shown, prof_ui / renders_shown,
                prof_present / renders_shown, paint_ms, paint_count);
    }
    host_frame_free(&frame);
    tw_interp_free(&interp);
    host_audio_stop_all(audio);
    if (lock != NULL) {
        host_window_set_mouse_hook(window, NULL, NULL);
        tw_lock_destroy(lock);
    }
    host_audio_destroy(audio);
    printf("\nframes: %d | renders: %d | avg frame %.1f ms | worst %.1f ms | peak targets %d | "
           "peak threads %d | errors %d\n",
           frames_shown, renders_shown, renders_shown > 0 ? frame_ms_sum / renders_shown : 0.0,
           frame_ms_worst, peak_targets, peak_threads, total_errors);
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

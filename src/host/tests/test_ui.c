/* ui: on-stage monitors, ask input, bubbles and the window chrome.
 *
 * Layer A drives the engine directly (s2l_engine_open / s2l_host_frame) and
 * checks the fixture's monitors, visibility transitions, bubbles, ask prompt
 * and answer delivery, plus the JSON snapshot fields.
 *
 * Layer B renders the same frames through host_render and checks the pixels
 * the UI gate cares about: monitor pills, bubbles, the ask box and typed text.
 * The stage raster never contains the pause/play control.
 *
 * Layer C checks the window text buffer and the CLI answer/pause helpers.
 *
 * Layer D checks the window chrome: the toolbar and pause/play button sit
 * outside the stage area.
 *
 * argv[1] is the prepared fixture directory. No window is ever shown. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_keys.h"
#if !defined(_WIN32)
#include "x11_inject.h"
#endif

#include "host_chrome.h"
#include "host_engine.h"
#include "host_engine_source.h"
#include "host_frame.h"
#include "host_project.h"
#include "host_render.h"
#include "host_run.h"
#include "host_trace_source.h"
#include "host_win32.h"
#include "tw/tw_settings.h"

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        printf("  FAIL %s\n", what);
        failures++;
    } else {
        printf("  ok   %s\n", what);
    }
}

static const s2l_monitor *find_monitor(const s2l_frame *frame, const char *label)
{
    for (int i = 0; i < frame->monitor_count; i++) {
        if (frame->monitors[i].label != NULL && strcmp(frame->monitors[i].label, label) == 0) {
            return &frame->monitors[i];
        }
    }
    return NULL;
}

static const s2l_target *find_target(const s2l_frame *frame, const char *name)
{
    for (int i = 0; i < frame->target_count; i++) {
        if (frame->targets[i].name != NULL && strcmp(frame->targets[i].name, name) == 0) {
            return &frame->targets[i];
        }
    }
    return NULL;
}

static const s2l_var *find_var(const s2l_target *target, const char *name)
{
    if (target == NULL) {
        return NULL;
    }
    for (int i = 0; i < target->var_count; i++) {
        if (target->vars[i].name != NULL && strcmp(target->vars[i].name, name) == 0) {
            return &target->vars[i];
        }
    }
    return NULL;
}

static int monitor_value_is(const s2l_monitor *m, const char *value)
{
    return m != NULL && m->value != NULL && strcmp(m->value, value) == 0;
}

static int say_is(const s2l_target *t, const char *text)
{
    return t != NULL && t->say != NULL && strcmp(t->say, text) == 0;
}

/* ---- layer A: engine frames ---- */

static void test_engine(const char *dir)
{
    printf("engine layer\n");
    s2l_engine_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.fps = 30;
    cfg.project_dir = dir;
    cfg.fencing = 1;
    cfg.max_clones = 300;
    cfg.stage_width = 480;
    cfg.stage_height = 360;
    cfg.trace_lists = 1;
    char err[512] = {0};
    s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
    if (engine == NULL) {
        printf("  FAIL cannot open the fixture: %s\n", err);
        failures++;
        return;
    }
    int saw_question = 0;
    int saw_answer = 0;
    int saw_snapshot = 0;
    for (int i = 0; i <= 12; i++) {
        s2l_input in;
        memset(&in, 0, sizeof(in));
        if (i == 7) {
            in.answer = "Dennis";
        }
        s2l_host_input(engine, &in);
        if (s2l_engine_step(engine) < 0) {
            printf("  FAIL frame %d: %s\n", i, s2l_engine_error(engine));
            failures++;
            break;
        }
        s2l_frame f;
        memset(&f, 0, sizeof(f));
        if (s2l_host_frame(engine, &f) != 0) {
            printf("  FAIL frame %d: no frame payload\n", i);
            failures++;
            break;
        }
        const s2l_target *cat = find_target(&f, "Cat");
        const s2l_target *dog = find_target(&f, "Dog");
        const s2l_target *stage = find_target(&f, "Stage");
        if (i == 0) {
            check(f.monitor_count >= 9, "monitor_count > 0");
            const s2l_monitor *score = find_monitor(&f, "score");
            check(score != NULL && score->visible && score->has_position &&
                      score->x == 5 && score->y == 5 && score->category == 0 &&
                      monitor_value_is(score, "1"),
                  "score monitor is visible at 5,5 with value 1");
            const s2l_monitor *items = find_monitor(&f, "items");
            check(items != NULL && items->visible && items->mode != NULL &&
                      strcmp(items->mode, "list") == 0 && items->width == 110 &&
                      items->height == 120 && items->item_count == 1 &&
                      items->items != NULL && strcmp(items->items[0], "1") == 0,
                  "items list monitor has size 110x120 and one item");
            const s2l_monitor *lives = find_monitor(&f, "Cat: lives");
            check(lives != NULL && lives->visible && lives->sprite_name != NULL &&
                      strcmp(lives->sprite_name, "Cat") == 0 && monitor_value_is(lives, "3"),
                  "Cat: lives monitor is visible with value 3");
            const s2l_monitor *xpos = find_monitor(&f, "Cat: x position");
            check(xpos != NULL && xpos->visible && xpos->category == 2 &&
                      monitor_value_is(xpos, "-100"),
                  "Cat: x position monitor reads -100");
            const s2l_monitor *costume = find_monitor(&f, "Cat: costume number");
            check(costume != NULL && costume->visible && costume->category == 3 &&
                      monitor_value_is(costume, "1"),
                  "Cat: costume number monitor reads 1");
            const s2l_monitor *timer = find_monitor(&f, "timer");
            check(timer != NULL && timer->visible && timer->category == 5 &&
                      monitor_value_is(timer, "0"),
                  "timer monitor reads 0 on frame 0");
            const s2l_monitor *big = find_monitor(&f, "big");
            check(big != NULL && big->visible && big->mode != NULL &&
                      strcmp(big->mode, "large") == 0 && monitor_value_is(big, "10"),
                  "big monitor is large mode with value 10");
            const s2l_monitor *secret = find_monitor(&f, "secret");
            check(secret != NULL && !secret->visible &&
                      (secret->value == NULL || secret->value[0] == '\0'),
                  "secret monitor starts hidden and skips its value in live snapshots");
            const s2l_monitor *log = find_monitor(&f, "log");
            check(log != NULL && !log->visible && log->mode != NULL &&
                      strcmp(log->mode, "list") == 0 && log->item_count == 0,
                  "log list monitor starts hidden and skips its items in live snapshots");
            check(cat != NULL && cat->visible && cat->say_kind == S2L_SAY_SAY &&
                      cat->say != NULL && strstr(cat->say, "Hello there!") != NULL,
                  "Cat says the long sentence");
            check(dog != NULL && dog->say_kind == S2L_SAY_THINK && say_is(dog, "Hmm..."),
                  "Dog thinks Hmm...");
            check(f.question == NULL, "no question on frame 0");
            const char *json = NULL;
            size_t json_len = 0;
            if (s2l_host_snapshot(engine, &json, &json_len) == 0 && json != NULL) {
                saw_snapshot = 1;
                check(strstr(json, "\"monitors\"") != NULL, "snapshot JSON has monitors");
                check(strstr(json, "\"question\"") != NULL, "snapshot JSON has question");
                check(strstr(json, "\"question_in_bubble\"") != NULL,
                      "snapshot JSON has question_in_bubble");
            } else {
                check(0, "snapshot JSON is available");
            }
        } else if (i == 1) {
            check(monitor_value_is(find_monitor(&f, "score"), "2"), "score updates to 2");
            const s2l_monitor *items = find_monitor(&f, "items");
            check(items != NULL && items->item_count == 2 && items->items != NULL &&
                      strcmp(items->items[1], "2") == 0,
                  "items list grows to two items");
            check(monitor_value_is(find_monitor(&f, "timer"), "0.033333"),
                  "timer advances to 0.033333");
        } else if (i == 2) {
            check(dog != NULL && (dog->say == NULL || dog->say[0] == '\0'),
                  "Dog clears the think bubble");
        } else if (i == 3) {
            const s2l_monitor *secret = find_monitor(&f, "secret");
            check(secret != NULL && secret->visible && monitor_value_is(secret, "42"),
                  "show_variable makes secret visible with value 42");
            check(monitor_value_is(find_monitor(&f, "score"), "4"), "score updates to 4");
            check(monitor_value_is(find_monitor(&f, "timer"), "0.1"), "timer reads 0.1");
        } else if (i == 4) {
            check(cat != NULL && (cat->say == NULL || cat->say[0] == '\0'),
                  "Cat clears the long sentence");
        } else if (i == 5) {
            const s2l_monitor *log = find_monitor(&f, "log");
            check(log != NULL && log->visible && log->item_count == 1 &&
                      log->items != NULL && strcmp(log->items[0], "shown") == 0,
                  "show_list makes log visible with its item");
        } else if (i == 6) {
            check(f.question != NULL && strcmp(f.question, "What is your name?") == 0,
                  "ask prompt is pending on frame 6");
            check(f.question_in_bubble == 1, "ask prompt is shown in the sprite bubble");
            check(cat != NULL && cat->visible, "Cat is visible while asking");
            check(say_is(cat, "What is your name?"), "Cat bubble carries the question");
            saw_question = 1;
        } else if (i == 7) {
            check(f.question == NULL, "feeding an answer clears the question");
            const s2l_var *answer = find_var(stage, "answer");
            check(answer != NULL && !answer->is_number && answer->string != NULL &&
                      strcmp(answer->string, "Dennis") == 0,
                  "answer variable holds the fed answer");
            check(f.answer != NULL && strcmp(f.answer, "Dennis") == 0,
                  "frame answer reports Dennis");
            check(say_is(cat, "Hi Dennis"), "Cat says Hi Dennis");
            check(cat != NULL && cat->say_kind == S2L_SAY_SAY, "Hi Dennis is a say bubble");
            check(monitor_value_is(find_monitor(&f, "Cat: lives"), "4"),
                  "lives increments after the answer");
            const s2l_monitor *secret = find_monitor(&f, "secret");
            check(secret != NULL && !secret->visible, "hide_variable hides secret again");
            saw_answer = 1;
        } else if (i == 11) {
            const s2l_monitor *log = find_monitor(&f, "log");
            check(log != NULL && !log->visible, "hide_list hides log again");
        }
    }
    check(saw_question, "saw the pending question");
    check(saw_answer, "saw the answer delivered");
    check(saw_snapshot, "saw the JSON snapshot");
    s2l_engine_close(engine);
}

/* ---- layer B: rendered pixels ---- */

static int count_orange(const uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1)
{
    int count = 0;
    for (int y = y0; y < y1 && y < h; y++) {
        for (int x = x0; x < x1 && x < w; x++) {
            const uint8_t *p = rgba + ((size_t)y * w + x) * 4;
            if (p[0] >= 200 && p[1] >= 80 && p[1] <= 190 && p[2] <= 110) {
                count++;
            }
        }
    }
    return count;
}

static int count_white(const uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1)
{
    int count = 0;
    for (int y = y0; y < y1 && y < h; y++) {
        for (int x = x0; x < x1 && x < w; x++) {
            const uint8_t *p = rgba + ((size_t)y * w + x) * 4;
            if (p[0] >= 225 && p[1] >= 225 && p[2] >= 225) {
                count++;
            }
        }
    }
    return count;
}

static int region_diff(const uint8_t *a, const uint8_t *b, int w, int h, int x0, int y0, int x1,
                       int y1)
{
    int diff = 0;
    for (int y = y0; y < y1 && y < h; y++) {
        for (int x = x0; x < x1 && x < w; x++) {
            size_t at = ((size_t)y * w + x) * 4;
            if (a[at] != b[at] || a[at + 1] != b[at + 1] || a[at + 2] != b[at + 2]) {
                diff++;
            }
        }
    }
    return diff;
}

static void test_render(const char *dir)
{
    printf("render layer\n");
    char err[512] = {0};
    host_project project;
    memset(&project, 0, sizeof(project));
    if (host_project_load(dir, &project, err, sizeof(err)) != 0) {
        printf("  FAIL cannot load the fixture project: %s\n", err);
        failures++;
        return;
    }
    host_render_options opts;
    memset(&opts, 0, sizeof(opts));
    opts.scale = 1;
    opts.draw_pen = 1;
    opts.draw_bubbles = 1;
    opts.kind = HOST_RENDERER_CPU;
    host_render *render = host_render_create(&project, &opts, err, sizeof(err));
    if (render == NULL) {
        printf("  FAIL cannot create the renderer: %s\n", err);
        failures++;
        host_project_free(&project);
        return;
    }
    int w = host_render_width(render);
    int h = host_render_height(render);
    uint8_t *rgba = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    uint8_t *other = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    if (rgba == NULL || other == NULL) {
        check(0, "render buffers allocated");
        free(rgba);
        free(other);
        host_render_destroy(render);
        host_project_free(&project);
        return;
    }
    tw_settings tw;
    tw_settings_defaults(&tw);
    engine_source src;
    memset(&src, 0, sizeof(src));
    if (engine_source_open(&src, dir, 30, 0, 1, &tw, err, sizeof(err)) != 0) {
        printf("  FAIL cannot open the engine source: %s\n", err);
        failures++;
        free(rgba);
        free(other);
        host_render_destroy(render);
        host_project_free(&project);
        return;
    }
    host_frame frame;
    host_frame_init(&frame);
    int white_bubbles = 0;
    int white_ask = 0;
    for (int i = 0; i <= 11; i++) {
        host_frame_free(&frame);
        s2l_input in;
        memset(&in, 0, sizeof(in));
        if (i == 7) {
            in.answer = "Dennis";
        }
        engine_source_input(&src, &in);
        if (engine_source_step(&src, &frame, err, sizeof(err)) <= 0) {
            printf("  FAIL render frame %d: %s\n", i, err);
            failures++;
            break;
        }
        host_frame_bind(&frame, &project);
        if (i == 0) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 0: %s\n", err);
                failures++;
                break;
            }
            check(count_orange(rgba, w, h, 0, 0, 140, 40) > 20,
                  "score monitor pill is orange at the top-left");
            check(count_orange(rgba, w, h, 10, 40, 120, 160) > 100,
                  "items list monitor is orange at 10,40");
            white_bubbles = count_white(rgba, w, h, 0, 0, w, 300);
            check(white_bubbles > 100, "say and think bubbles are white");
            check(count_orange(rgba, w, h, 440, 8, 472, 40) == 0,
                  "stage top-right has no pause control icon");
            check(count_white(rgba, w, h, 440, 8, 472, 40) == 0,
                  "stage top-right has no pause control disc");
            check(count_orange(rgba, w, h, 0, 280, 240, 360) > 20,
                  "big large monitor is orange at the bottom-left");
            check(count_orange(rgba, w, h, 150, 0, 260, 40) == 0,
                  "hidden secret monitor draws no orange pixels");
            check(count_orange(rgba, w, h, 300, 0, 420, 60) == 0,
                  "hidden log list monitor draws no orange pixels");
            if (host_render_frame(render, &frame, other, 0, err, sizeof(err)) == 0) {
                check(region_diff(rgba, other, w, h, 0, 0, w, h) == 0,
                      "stage frames are identical across renders (no pause state in stage)");
            } else {
                check(0, "second render of frame 0 succeeds");
            }
        } else if (i == 3) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 3: %s\n", err);
                failures++;
                break;
            }
            check(count_orange(rgba, w, h, 150, 0, 260, 40) > 20,
                  "secret monitor becomes orange when shown");
        } else if (i == 4) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 4: %s\n", err);
                failures++;
                break;
            }
            int white_now = count_white(rgba, w, h, 0, 0, w, 300);
            check(white_now < white_bubbles, "cleared bubbles remove white pixels");
        } else if (i == 5) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 5: %s\n", err);
                failures++;
                break;
            }
            check(count_orange(rgba, w, h, 300, 0, 420, 60) > 20,
                  "log list monitor becomes orange when shown");
            check(count_orange(rgba, w, h, 25, 134, 115, 140) > 20,
                  "items list clips a partial fourth row above the footer");
        } else if (i == 6) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 6: %s\n", err);
                failures++;
                break;
            }
            white_ask = count_white(rgba, w, h, 0, 300, w, h);
            check(white_ask > 100, "ask box is a white container at the bottom");
            double bx = 0, by = 0, bw = 0, bh = 0;
            int submit_ok = host_render_question_submit_rect(&frame, &bx, &by, &bw, &bh);
            check(submit_ok && by > 240 && bw > 0 && bh > 0 && bx + bw <= w && by + bh <= h,
                  "ask submit rect is at the bottom of the stage");
            host_render_set_ask_text(render, "Den");
            host_render_frame(render, &frame, other, 0, err, sizeof(err));
            check(region_diff(rgba, other, w, h, 0, 300, w, h) > 5,
                  "typed ask text changes the ask box pixels");
            host_render_set_ask_text(render, "");
        } else if (i == 7) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 7: %s\n", err);
                failures++;
                break;
            }
            int white_now = count_white(rgba, w, h, 0, 300, w, h);
            check(white_now < white_ask, "answered ask box disappears");
            check(count_orange(rgba, w, h, 150, 0, 260, 40) == 0,
                  "secret monitor hides again on frame 7");
        } else if (i == 11) {
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render frame 11: %s\n", err);
                failures++;
                break;
            }
            check(count_orange(rgba, w, h, 300, 0, 420, 60) == 0,
                  "log list monitor hides again on frame 11");
        }
    }
    host_frame_free(&frame);
    engine_source_close(&src);
    free(rgba);
    free(other);
    host_render_destroy(render);
    host_project_free(&project);
}

/* ---- layer E: hidden-sprite ask prompt shown as the box label ---- */

static int count_dark(const uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1)
{
    int count = 0;
    for (int y = y0; y < y1 && y < h; y++) {
        for (int x = x0; x < x1 && x < w; x++) {
            const uint8_t *p = rgba + ((size_t)y * w + x) * 4;
            if (p[0] < 160 && p[1] < 160 && p[2] < 180) {
                count++;
            }
        }
    }
    return count;
}

static const host_target_state *host_find_target(const host_frame *frame, const char *name)
{
    for (int i = 0; i < frame->target_count; i++) {
        if (frame->targets[i].name != NULL && strcmp(frame->targets[i].name, name) == 0) {
            return &frame->targets[i];
        }
    }
    return NULL;
}

static void test_ask_label(const char *dir)
{
    printf("ask label layer\n");
    char err[512] = {0};
    host_project project;
    memset(&project, 0, sizeof(project));
    if (host_project_load(dir, &project, err, sizeof(err)) != 0) {
        printf("  FAIL cannot load the ask-label fixture: %s\n", err);
        failures++;
        return;
    }
    host_render_options opts;
    memset(&opts, 0, sizeof(opts));
    opts.scale = 1;
    opts.draw_pen = 1;
    opts.draw_bubbles = 1;
    opts.kind = HOST_RENDERER_CPU;
    host_render *render = host_render_create(&project, &opts, err, sizeof(err));
    if (render == NULL) {
        printf("  FAIL cannot create the renderer: %s\n", err);
        failures++;
        host_project_free(&project);
        return;
    }
    int w = host_render_width(render);
    int h = host_render_height(render);
    uint8_t *rgba = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    if (rgba == NULL) {
        check(0, "ask-label render buffer allocated");
        host_render_destroy(render);
        host_project_free(&project);
        return;
    }
    tw_settings tw;
    tw_settings_defaults(&tw);
    engine_source src;
    memset(&src, 0, sizeof(src));
    if (engine_source_open(&src, dir, 30, 0, 1, &tw, err, sizeof(err)) != 0) {
        printf("  FAIL cannot open the ask-label engine source: %s\n", err);
        failures++;
        free(rgba);
        host_render_destroy(render);
        host_project_free(&project);
        return;
    }
    host_frame frame;
    host_frame_init(&frame);
    int saw_label = 0;
    int saw_answered = 0;
    for (int i = 0; i <= 12; i++) {
        host_frame_free(&frame);
        s2l_input in;
        memset(&in, 0, sizeof(in));
        if (i == 7) {
            in.answer = "Dennis";
        }
        engine_source_input(&src, &in);
        if (engine_source_step(&src, &frame, err, sizeof(err)) <= 0) {
            printf("  FAIL ask-label frame %d: %s\n", i, err);
            failures++;
            break;
        }
        host_frame_bind(&frame, &project);
        if (i == 6) {
            check(frame.question != NULL && strcmp(frame.question, "What is your name?") == 0,
                  "hidden-sprite ask prompt is pending on frame 6");
            check(frame.question_in_bubble == 0,
                  "hidden sprite shows the ask prompt as the box label");
            const host_target_state *cat = host_find_target(&frame, "Cat");
            check(cat != NULL && !cat->visible, "the asking sprite is hidden");
            host_render_set_ask_text(render, "");
            if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
                printf("  FAIL render ask-label frame 6: %s\n", err);
                failures++;
                break;
            }
            check(count_white(rgba, w, h, 0, 300, w, h) > 100,
                  "ask box is a white container at the bottom");
            check(count_dark(rgba, w, h, 20, 278, 320, 296) > 20,
                  "ask label text is drawn inside the box");
            check(count_white(rgba, w, h, 150, 40, 290, 170) < 100,
                  "no bubble is drawn for the hidden asking sprite");
            double bx = 0, by = 0, bw = 0, bh = 0;
            int submit_ok = host_render_question_submit_rect(&frame, &bx, &by, &bw, &bh);
            check(submit_ok && by > 240 && bw > 0 && bh > 0 && bx + bw <= w && by + bh <= h,
                  "ask submit rect is at the bottom of the stage");
            saw_label = 1;
        } else if (i == 7) {
            check(frame.question == NULL, "feeding an answer clears the label ask");
            saw_answered = 1;
        }
    }
    check(saw_label, "saw the hidden-sprite ask label");
    check(saw_answered, "saw the label ask answered");
    host_frame_free(&frame);
    engine_source_close(&src);
    free(rgba);
    host_render_destroy(render);
    host_project_free(&project);
}

/* ---- layer D: window chrome outside the stage ---- */

static int row_is_color(const uint8_t *rgba, int w, int y, uint8_t r, uint8_t g, uint8_t b)
{
    for (int x = 0; x < w; x++) {
        const uint8_t *p = rgba + ((size_t)y * w + x) * 4;
        if (p[0] != r || p[1] != g || p[2] != b || p[3] != 0xFF) {
            return 0;
        }
    }
    return 1;
}

static void test_chrome(void)
{
    printf("chrome layer\n");
    host_chrome_rect pause;
    host_chrome_pause_rect(480, 480, &pause);
    check(pause.x == 440.0 && pause.y == 4.0 && pause.w == 32.0 && pause.h == 32.0,
          "pause button sits at the right end of the toolbar");
    check(pause.y >= 0.0 && pause.y + pause.h <= HOST_CHROME_HEIGHT &&
              pause.x + pause.w <= 480.0,
          "pause button is inside the toolbar above the stage");
    host_chrome_rect wide;
    host_chrome_pause_rect(860, 480, &wide);
    check(wide.x == 440.0 && wide.y + wide.h <= HOST_CHROME_HEIGHT,
          "pause button stays above the stage when the panel widens the window");
    int cw = 480, ch = 360 + HOST_CHROME_HEIGHT;
    uint8_t *buf = (uint8_t *)malloc((size_t)cw * (size_t)ch * 4);
    uint8_t *other = (uint8_t *)malloc((size_t)cw * (size_t)ch * 4);
    if (buf == NULL || other == NULL) {
        check(0, "chrome buffers allocated");
        free(buf);
        free(other);
        return;
    }
    memset(buf, 0xAA, (size_t)cw * (size_t)ch * 4);
    host_chrome_draw(buf, cw, ch, 480, 0);
    check(buf[0] == 0x22 && buf[1] == 0x22 && buf[2] == 0x2B && buf[3] == 0xFF,
          "toolbar paints the dark host theme strip");
    check(row_is_color(buf, cw, HOST_CHROME_HEIGHT - 1, 0x33, 0x33, 0x3F),
          "toolbar bottom edge row is the edge colour");
    check(row_is_color(buf, cw, 0, 0x22, 0x22, 0x2B),
          "toolbar spans the full client width at y=0");
    int x0 = (int)pause.x, y0 = (int)pause.y;
    int x1 = (int)(pause.x + pause.w), y1 = (int)(pause.y + pause.h);
    check(count_orange(buf, cw, ch, x0, y0, x1, y1) > 5,
          "running pause button draws orange bars");
    check(count_white(buf, cw, ch, x0, y0, x1, y1) > 100,
          "pause button is a white disc in the toolbar");
    int below_changed = 0;
    for (int y = HOST_CHROME_HEIGHT; y < ch && !below_changed; y++) {
        for (int x = 0; x < cw; x++) {
            const uint8_t *p = buf + ((size_t)y * cw + x) * 4;
            if (p[0] != 0xAA || p[1] != 0xAA || p[2] != 0xAA || p[3] != 0xAA) {
                below_changed = 1;
                break;
            }
        }
    }
    check(!below_changed, "chrome never draws into the stage area below the toolbar");
    memcpy(other, buf, (size_t)cw * (size_t)ch * 4);
    host_chrome_draw(other, cw, ch, 480, 1);
    check(region_diff(buf, other, cw, ch, x0, y0, x1, y1) > 10,
          "paused chrome swaps the bars for a play triangle");
    check(count_orange(other, cw, ch, x0, y0, x1, y1) > 5,
          "paused button still draws an orange icon");
    {
        const uint8_t *mid = other + ((size_t)(y0 + 16) * cw + (size_t)(x0 + 15)) * 4;
        check(mid[0] > 200 && mid[1] > 120 && mid[2] < 80,
              "play triangle is solid at its centre");
        const uint8_t *corner = other + ((size_t)(y0 + 11) * cw + (size_t)(x0 + 20)) * 4;
        check(!(corner[0] > 200 && corner[1] > 120 && corner[2] < 80),
              "play icon is a triangle, not a filled square");
    }
    free(buf);
    free(other);
}

/* ---- layer C: window text buffer and CLI helpers ---- */

static void test_window_text(void)
{
    printf("window text layer\n");
    char err[256] = {0};
    host_window *window = host_window_create_hidden(320, 240, err, sizeof(err));
    if (window == NULL) {
        printf("  FAIL cannot create a hidden window: %s\n", err);
        failures++;
        return;
    }
    host_window_events events;
#if defined(_WIN32)
    HWND hwnd = (HWND)host_window_hwnd(window);
    PostMessageA(hwnd, WM_CHAR, 'h', 0);
    PostMessageA(hwnd, WM_CHAR, 'i', 0);
    PostMessageA(hwnd, WM_CHAR, 8, 0);
    PostMessageA(hwnd, WM_CHAR, 13, 0);
    PostMessageA(hwnd, WM_CHAR, 7, 0);
    PostMessageA(hwnd, WM_CHAR, 200, 0);
    host_window_poll(window, &events);
    check(events.text_len == 4, "WM_CHAR collects printable, backspace and enter only");
    check(events.text[0] == 'h' && events.text[1] == 'i' && events.text[2] == 8 &&
              events.text[3] == 13,
          "WM_CHAR text buffer preserves order");
#else
    Display *display = XOpenDisplay(NULL);
    Window xwindow = (Window)(uintptr_t)host_window_hwnd(window);
    if (display == NULL) {
        printf("  FAIL cannot open an X display\n");
        failures++;
        host_window_destroy(window);
        return;
    }
    test_x11_key(display, xwindow, 'H', 1);
    test_x11_key(display, xwindow, 'H', 0);
    test_x11_key(display, xwindow, 'I', 1);
    test_x11_key(display, xwindow, 'I', 0);
    test_x11_key(display, xwindow, VK_BACK, 1);
    test_x11_key(display, xwindow, VK_BACK, 0);
    test_x11_key(display, xwindow, VK_RETURN, 1);
    test_x11_key(display, xwindow, VK_RETURN, 0);
    host_window_poll(window, &events);
    check(events.text_len == 4, "key events collect printable, backspace and enter only");
    check(events.text[0] == 'h' && events.text[1] == 'i' && events.text[2] == 8 &&
              events.text[3] == 13,
          "text buffer preserves order");
    XCloseDisplay(display);
#endif
    host_window_poll(window, &events);
    check(events.text_len == 0 && events.text[0] == '\0', "the text buffer clears after a poll");
    host_window_destroy(window);
}

static void test_cli_helpers(void)
{
    printf("cli helpers layer\n");
    host_window_events ev;
    memset(&ev, 0, sizeof(ev));
    ev.key_down[VK_MENU] = 1;
    ev.key_pressed['X'] = 1;
    check(host_pause_shortcut(&ev) == 1, "Alt+X is the pause shortcut");
    ev.key_down[VK_MENU] = 0;
    check(host_pause_shortcut(&ev) == 0, "X without Alt is not the pause shortcut");
    ev.key_down[VK_MENU] = 1;
    ev.key_pressed['X'] = 0;
    check(host_pause_shortcut(&ev) == 0, "Alt without X is not the pause shortcut");
    check(host_rect_contains(10.0, 10.0, 5.0, 5.0, 20.0, 20.0) == 1, "rect contains an inside point");
    check(host_rect_contains(25.0, 10.0, 5.0, 5.0, 20.0, 20.0) == 0,
          "rect rejects an outside point");
    check(host_stage_from_client(100, 0, 2.0) == 50.0, "client pixels map to stage pixels");
    double layout_scale = 0.0;
    int layout_x = -1, layout_y = -1;
    host_compute_layout(960, 720, 480, 360, 0, &layout_scale, &layout_x, &layout_y);
    check(layout_scale == 2.0 && layout_x == 0 && layout_y == 0, "layout picks the whole zoom");

    host_ask_input ask;
    host_ask_input_init(&ask, "Den");
    host_ask_input_sync(&ask, 0);
    check(strcmp(ask.text, "Den") == 0, "ask prefill survives before the question appears");
    host_ask_input_sync(&ask, 1);
    host_window_events typed;
    memset(&typed, 0, sizeof(typed));
    typed.text[0] = 'i';
    typed.text[1] = 8;
    typed.text[2] = 's';
    typed.text[3] = 13;
    typed.text_len = 4;
    int submit = host_ask_input_type(&ask, &typed);
    check(submit == 1 && strcmp(ask.text, "Dens") == 0,
          "ask input appends, backspaces and submits on enter");
    host_ask_input_sync(&ask, 0);
    check(ask.len == 0 && ask.text[0] == '\0', "ask text clears when the question clears");

    trace_source source;
    memset(&source, 0, sizeof(source));
    engine_source live;
    memset(&live, 0, sizeof(live));
    source.live = &live;
    run_options options;
    memset(&options, 0, sizeof(options));
    options.answers = "5:hello world,7:Dennis";
    apply_answer_plan(&source, &options, 4);
    check(source.pending.answer[0] == '\0', "answer plan ignores other frames");
    apply_answer_plan(&source, &options, 5);
    check(strcmp(source.pending.answer, "hello world") == 0 && source.pending.valid == 1,
          "answer plan keeps spaces in the text");
    source.pending.answer[0] = '\0';
    apply_answer_plan(&source, &options, 7);
    check(strcmp(source.pending.answer, "Dennis") == 0, "answer plan delivers on its frame");

    options.answer = "Auto";
    host_frame frame;
    host_frame_init(&frame);
    frame.question = "Name?";
    int answered = 0;
    apply_auto_answer(&source, &options, &frame, &answered);
    check(strcmp(source.pending.answer, "Auto") == 0 && answered == 1,
          "--answer answers the first pending ask");
    source.pending.answer[0] = '\0';
    apply_auto_answer(&source, &options, &frame, &answered);
    check(source.pending.answer[0] == '\0', "--answer is one-shot");
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: test_ui <fixture-dir> <ask-label-fixture-dir>\n");
        return 2;
    }
    test_window_text();
    test_cli_helpers();
    test_chrome();
    test_engine(argv[1]);
    test_render(argv[1]);
    test_ask_label(argv[2]);
    if (failures != 0) {
        printf("ui: %d failure(s)\n", failures);
        return 1;
    }
    printf("ui: monitors, ask input, bubbles and window chrome all pass\n");
    return 0;
}

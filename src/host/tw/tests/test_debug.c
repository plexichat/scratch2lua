/*
 * test_debug - unit tests for the TurboWarp debugger model (tw_debug) and
 * its panel (tw_debug_ui).
 *
 * The model tests replay a synthetic session against frames built in memory:
 * pause and resume semantics, the single-step thread order (skip done and
 * user-paused threads, wrap after the last), breakpoint matching and hit
 * handling, the watcher and per-thread-pause tables, and the 128-entry log
 * ring. The panel tests draw into an RGBA buffer — host_gdi is a memory-DC
 * rasteriser, so no window is needed — and check the panel fills, that the
 * thread rows actually render, that pause state and the stepping marker
 * change what is drawn, and the row geometry tw_debug_ui_pick_thread maps
 * mouse points to thread indices with.
 *
 * Run from build/host: ./test_debug.exe
 */

#include "host_frame.h"
#include "host_gdi.h"
#include "tw/tw_debug.h"
#include "tw/tw_debug_ui.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks;
static int g_failures;

static void check(int condition, const char *label)
{
    g_checks++;
    if (!condition) {
        g_failures++;
        printf("FAIL %s\n", label);
    }
}

static char *dup_text(const char *text)
{
    size_t len = strlen(text);
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, text, len + 1);
    }
    return copy;
}

static void frame_add_thread(host_frame *frame, const char *target, const char *script,
                             host_thread_state state, int line, int warp)
{
    frame->threads = (host_thread_info *)realloc(
        frame->threads, sizeof(host_thread_info) * (size_t)(frame->thread_count + 1));
    host_thread_info *thread = &frame->threads[frame->thread_count++];
    memset(thread, 0, sizeof(*thread));
    thread->target = dup_text(target);
    thread->script = dup_text(script);
    thread->state = state;
    thread->line = line;
    thread->warp = warp;
}

static void frame_add_target_with_var(host_frame *frame, const char *target, const char *key,
                                      double value)
{
    frame->targets = (host_target_state *)realloc(
        frame->targets, sizeof(host_target_state) * (size_t)(frame->target_count + 1));
    host_target_state *state = &frame->targets[frame->target_count++];
    memset(state, 0, sizeof(*state));
    state->name = dup_text(target);
    state->vars = (host_named_val *)malloc(sizeof(host_named_val));
    state->var_count = 1;
    state->vars[0].key = dup_text(key);
    state->vars[0].val.kind = HOST_VAL_NUM;
    state->vars[0].val.num = value;
}

/* A paused debugger that has consumed one step request, ready for after_step. */
static void arm_step(tw_debug *debug)
{
    tw_debug_set_paused(debug, 1);
    tw_debug_request_step(debug);
}

static void test_pause_and_requests(void)
{
    printf("pause, resume and engine requests:\n");
    tw_debug debug;
    tw_debug_init(&debug);

    check(!tw_debug_is_paused(&debug), "init leaves the model running");
    check(debug.stepping_thread == -1, "init clears the stepping thread");
    check(tw_debug_engine_request(&debug) == TW_ENGINE_RUN, "running asks the engine to run");
    check(tw_debug_wants_step(&debug), "running always advances the frame source");
    check(debug.log_count == 0, "init writes no log");

    tw_debug_request_step(&debug);
    check(tw_debug_engine_request(&debug) == TW_ENGINE_RUN,
          "a step request while running is ignored, matching TurboWarp");

    tw_debug_set_paused(&debug, 1);
    check(tw_debug_is_paused(&debug), "pause takes effect");
    check(tw_debug_engine_request(&debug) == TW_ENGINE_PAUSE,
          "paused without a request holds the engine");
    check(!tw_debug_wants_step(&debug), "paused without a request does not advance");
    check(debug.stepping_thread == -1, "pause clears the stepping thread");
    check(debug.log_count == 1, "pause logs one entry");
    check(debug.log[0].kind == TW_LOG_INFO && strcmp(debug.log[0].text, "paused") == 0,
          "pause logs an info 'paused'");

    tw_debug_set_paused(&debug, 1);
    check(debug.log_count == 1, "pausing twice logs once");

    tw_debug_request_step(&debug);
    check(tw_debug_wants_step(&debug), "a step request while paused wants one advance");
    check(tw_debug_engine_request(&debug) == TW_ENGINE_STEP_ONE,
          "a step request asks the engine for one block");

    tw_debug_set_paused(&debug, 0);
    check(tw_debug_engine_request(&debug) == TW_ENGINE_RUN, "resume runs again");
    check(!debug.step_requested && debug.stepping_thread == -1 && debug.step_count == 0,
          "resume clears the step state");
    check(debug.log_count == 2 && strcmp(debug.log[1].text, "resumed") == 0,
          "resume logs 'resumed'");

    tw_debug_set_paused(&debug, 1);
    tw_debug_reset(&debug);
    check(tw_debug_is_paused(&debug), "reset keeps the paused state");
    check(debug.log_count == 0 && debug.stepping_thread == -1,
          "reset clears everything else");
    tw_debug_set_paused(&debug, 0);
}

static void test_stepping_order(void)
{
    printf("single-step thread order:\n");
    tw_debug debug;
    tw_debug_init(&debug);

    host_frame frame;
    host_frame_init(&frame);
    frame.frame = 10;
    frame_add_thread(&frame, "A", "when green flag clicked", HOST_THREAD_RUNNING, 1, 0);
    frame_add_thread(&frame, "B", "when I receive flip", HOST_THREAD_WAITING, 4, 0);
    frame_add_thread(&frame, "C", "forever", HOST_THREAD_RUNNING, 9, 1);

    arm_step(&debug);
    int hits = tw_debug_after_step(&debug, &frame, NULL);
    check(hits == 0, "no breakpoints, no hits");
    check(debug.stepping_thread == 0, "first step picks the first thread");
    check(debug.step_requested == 0, "after_step consumes the step request");
    check(debug.step_count == 1, "after_step counts the block stepped");
    check(debug.frame == 10, "after_step records the frame seen");
    check(!tw_debug_wants_step(&debug), "the consumed request does not advance again");

    arm_step(&debug);
    tw_debug_after_step(&debug, &frame, NULL);
    check(debug.stepping_thread == 1, "the next step moves to the next thread");

    arm_step(&debug);
    tw_debug_after_step(&debug, &frame, NULL);
    check(debug.stepping_thread == 2, "the third step moves to the third thread");

    arm_step(&debug);
    tw_debug_after_step(&debug, &frame, NULL);
    check(debug.stepping_thread == 0, "a full pass wraps to the first thread");
    tw_debug_set_paused(&debug, 0);

    host_frame done_frame;
    host_frame_init(&done_frame);
    done_frame.frame = 11;
    frame_add_thread(&done_frame, "A", "finished", HOST_THREAD_DONE, 1, 0);
    frame_add_thread(&done_frame, "B", "running", HOST_THREAD_RUNNING, 2, 0);
    frame_add_thread(&done_frame, "C", "waiting", HOST_THREAD_WAITING, 3, 0);

    arm_step(&debug);
    tw_debug_after_step(&debug, &done_frame, NULL);
    check(debug.stepping_thread == 1, "a done thread is never picked");

    host_frame paused_frame;
    host_frame_init(&paused_frame);
    paused_frame.frame = 12;
    frame_add_thread(&paused_frame, "A", "held", HOST_THREAD_RUNNING, 1, 0);
    frame_add_thread(&paused_frame, "B", "free", HOST_THREAD_RUNNING, 2, 0);

    tw_debug_pause_thread(&debug, "A", "held");
    arm_step(&debug);
    tw_debug_after_step(&debug, &paused_frame, NULL);
    check(debug.stepping_thread == 1, "a user-paused thread is skipped");

    host_frame all_paused;
    host_frame_init(&all_paused);
    all_paused.frame = 13;
    frame_add_thread(&all_paused, "A", "held", HOST_THREAD_RUNNING, 1, 0);

    arm_step(&debug);
    tw_debug_after_step(&debug, &all_paused, NULL);
    check(debug.stepping_thread == -1, "no runnable thread leaves the marker unset");
    tw_debug_resume_all_threads(&debug);
    check(debug.paused_thread_count == 0, "resume all clears the per-thread pauses");

    host_frame_free(&frame);
    host_frame_free(&done_frame);
    host_frame_free(&paused_frame);
    host_frame_free(&all_paused);
    tw_debug_set_paused(&debug, 0);
}

static void test_breakpoints(void)
{
    printf("breakpoints:\n");
    tw_debug debug;
    tw_debug_init(&debug);

    check(tw_debug_add_breakpoint(&debug, "Sprite1", "", 0) == 0, "add a target breakpoint");
    check(tw_debug_add_breakpoint(&debug, "", "when I receive flip", 0) == 0,
          "add a script breakpoint");
    check(tw_debug_add_breakpoint(&debug, "", "", 42) == 0, "add a line breakpoint");
    check(debug.breakpoint_count == 3, "three breakpoints stored");

    host_frame frame;
    host_frame_init(&frame);
    frame.frame = 1;
    frame_add_thread(&frame, "Sprite1", "forever", HOST_THREAD_RUNNING, 7, 0);
    frame_add_thread(&frame, "Ball", "when I receive flip", HOST_THREAD_RUNNING, 42, 0);

    check(tw_debug_breakpoint_at(&debug, &frame.threads[0]) == 0,
          "the target breakpoint matches its target at any line");
    check(tw_debug_breakpoint_at(&debug, &frame.threads[1]) == 1,
          "the script breakpoint matches the script at any target");
    check(debug.breakpoints[2].line == 42 &&
              tw_debug_breakpoint_at(&debug, &frame.threads[1]) == 1,
          "the line breakpoint and the script breakpoint both name thread 1, first wins");

    host_thread_info elsewhere;
    memset(&elsewhere, 0, sizeof(elsewhere));
    elsewhere.target = dup_text("Stage");
    elsewhere.script = dup_text("forever");
    elsewhere.line = 3;
    check(tw_debug_breakpoint_at(&debug, &elsewhere) == -1, "no breakpoint matches other threads");

    debug.breakpoints[0].enabled = 0;
    check(tw_debug_breakpoint_at(&debug, &frame.threads[0]) == -1,
          "a disabled breakpoint never matches");
    check(tw_debug_add_breakpoint(&debug, "Sprite1", "", 0) == 0 && debug.breakpoint_count == 3,
          "adding a duplicate re-enables it instead of growing the table");
    check(debug.breakpoints[0].enabled == 1, "the duplicate add re-enabled the breakpoint");

    check(tw_debug_remove_breakpoint(&debug, -1) == -1 &&
              tw_debug_remove_breakpoint(&debug, 99) == -1,
          "out-of-range removes fail");
    check(tw_debug_remove_breakpoint(&debug, 1) == 0 && debug.breakpoint_count == 2,
          "removing the middle shifts the rest");
    check(strcmp(debug.breakpoints[1].target, "") == 0 && debug.breakpoints[1].line == 42,
          "the line breakpoint moved into the removed slot");
    tw_debug_clear_breakpoints(&debug);
    check(debug.breakpoint_count == 0, "clear empties the table");
    check(tw_debug_breakpoint_at(&debug, &frame.threads[0]) == -1,
          "nothing matches an empty table");

    /* A hit pauses the model, counts the breakpoint, logs one BREAK entry and
     * reports the first matching breakpoint. */
    tw_debug_add_breakpoint(&debug, "Ball", "", 0);
    arm_step(&debug);
    const tw_breakpoint *hit = NULL;
    int hits = tw_debug_after_step(&debug, &frame, &hit);
    check(hits == 1, "one thread on the breakpoint gives one hit");
    check(hit == &debug.breakpoints[0], "the hit reports the matching breakpoint");
    check(tw_debug_is_paused(&debug), "a breakpoint hit pauses");
    check(debug.breakpoints[0].hits == 1, "the breakpoint counts its hit");
    check(debug.log_count == 2 && debug.log[1].kind == TW_LOG_BREAK,
          "the hit logs a BREAK entry");
    char expected[192];
    snprintf(expected, sizeof(expected), "breakpoint at %s:%s:%d", frame.threads[1].target,
             frame.threads[1].script, frame.threads[1].line);
    check(strcmp(debug.log[1].text, expected) == 0, "the log names thread, script and line");

    debug.breakpoints[0].hits = 0;
    debug.breakpoints[0].enabled = 0;
    arm_step(&debug);
    hits = tw_debug_after_step(&debug, &frame, &hit);
    check(hits == 0 && hit == NULL && debug.breakpoints[0].hits == 0,
          "a disabled breakpoint does not fire");

    host_frame_free(&frame);
    free(elsewhere.target);
    free(elsewhere.script);
    tw_debug_set_paused(&debug, 0);
}

static void test_watchers(void)
{
    printf("watchers:\n");
    tw_debug debug;
    tw_debug_init(&debug);

    check(tw_debug_add_watcher(&debug, "score", "", 0) == 0, "add a variable watcher");
    check(tw_debug_add_watcher(&debug, "score", "", 0) == 0 && debug.watcher_count == 1,
          "the same watcher twice stores once");
    check(tw_debug_add_watcher(&debug, "score", "", 1) == 0 && debug.watcher_count == 2,
          "a list watcher with the same name is a distinct watcher");
    check(tw_debug_add_watcher(&debug, NULL, "", 0) == -1 &&
              tw_debug_add_watcher(&debug, "", "", 0) == -1,
          "empty and NULL names are rejected");

    for (int i = 0; i < TW_DEBUG_MAX_WATCHERS - 2; i++) {
        char name[32];
        snprintf(name, sizeof(name), "w%d", i);
        if (tw_debug_add_watcher(&debug, name, "", 0) != 0) {
            check(0, "watcher table accepts up to its maximum");
            break;
        }
    }
    check(debug.watcher_count == TW_DEBUG_MAX_WATCHERS, "the watcher table fills to its maximum");
    check(tw_debug_add_watcher(&debug, "extra", "", 0) == -1,
          "a full watcher table refuses more");
    check(tw_debug_remove_watcher(&debug, 0) == 0 && debug.watcher_count == TW_DEBUG_MAX_WATCHERS - 1,
          "removing shifts the rest");
    check(tw_debug_add_watcher(&debug, "extra", "", 0) == 0,
          "a freed slot accepts a new watcher");
    tw_debug_clear_watchers(&debug);
    check(debug.watcher_count == 0, "clear empties the watchers");
    check(tw_debug_remove_watcher(&debug, 0) == -1, "removing from an empty table fails");
}

static void test_thread_pause_table(void)
{
    printf("per-thread pause:\n");
    tw_debug debug;
    tw_debug_init(&debug);

    check(tw_debug_pause_thread(&debug, "A", "when green flag clicked") == 0, "pause a thread");
    check(tw_debug_thread_paused(&debug, "A", "when green flag clicked"),
          "the paused thread is reported");
    check(tw_debug_pause_thread(&debug, "A", "when green flag clicked") == 0 &&
              debug.paused_thread_count == 1,
          "pausing twice stores once");
    check(!tw_debug_thread_paused(&debug, "A", "other script"),
          "a different script on the same target is not paused");
    check(tw_debug_resume_thread(&debug, "B", "x") == -1,
          "resuming an unpaused thread fails");
    check(tw_debug_resume_thread(&debug, "A", "when green flag clicked") == 0 &&
              !tw_debug_thread_paused(&debug, "A", "when green flag clicked"),
          "resume clears the entry");

    for (int i = 0; i < TW_DEBUG_MAX_PAUSED_THREADS; i++) {
        char name[16];
        snprintf(name, sizeof(name), "t%d", i);
        tw_debug_pause_thread(&debug, name, "s");
    }
    check(debug.paused_thread_count == TW_DEBUG_MAX_PAUSED_THREADS,
          "the pause table fills to its maximum");
    check(tw_debug_pause_thread(&debug, "over", "s") == -1,
          "a full pause table refuses more");
    tw_debug_resume_all_threads(&debug);
    check(debug.paused_thread_count == 0, "resume all empties the table");
}

static void test_log_ring(void)
{
    printf("log ring:\n");
    tw_debug debug;
    tw_debug_init(&debug);
    debug.frame = 5;

    tw_debug_log(&debug, TW_LOG_INFO, "Sprite1", "one");
    tw_debug_log(&debug, TW_LOG_WARN, "Sprite1", "two");
    tw_debug_log(&debug, TW_LOG_ERROR, "", "three");
    check(tw_debug_log_count(&debug) == 3, "three entries logged");
    check(strcmp(tw_debug_log_at(&debug, 0)->text, "one") == 0,
          "index 0 is the oldest entry");
    check(tw_debug_log_at(&debug, 0)->kind == TW_LOG_INFO &&
              tw_debug_log_at(&debug, 2)->kind == TW_LOG_ERROR,
          "kinds survive the ring");
    check(tw_debug_log_at(&debug, 0)->frame == 5, "entries carry the frame the model saw");
    check(tw_debug_log_at(&debug, 1)->target[0] != '\0' &&
              tw_debug_log_at(&debug, 2)->target[0] == '\0',
          "targets are stored");
    check(tw_debug_log_at(&debug, 3) == NULL && tw_debug_log_at(&debug, -1) == NULL,
          "out-of-range reads return NULL");

    char text[32];
    for (int i = 0; i < TW_DEBUG_MAX_LOG + 2; i++) {
        snprintf(text, sizeof(text), "e%d", i);
        tw_debug_log(&debug, TW_LOG_INFO, "", text);
    }
    check(tw_debug_log_count(&debug) == TW_DEBUG_MAX_LOG,
          "the ring holds at most its capacity");
    check(strcmp(tw_debug_log_at(&debug, 0)->text, "e2") == 0,
          "the oldest entries fall off the front");
    check(strcmp(tw_debug_log_at(&debug, TW_DEBUG_MAX_LOG - 1)->text, "e129") == 0,
          "the newest entry is last");

    tw_debug_clear_log(&debug);
    check(tw_debug_log_count(&debug) == 0 && tw_debug_log_at(&debug, 0) == NULL,
          "clear empties the ring");
}

static void test_warp_flag(void)
{
    printf("warp flag:\n");
    host_thread_info thread;
    memset(&thread, 0, sizeof(thread));
    thread.warp = 1;
    check(tw_debug_thread_warp(&thread), "a warp thread reports warp");
    thread.warp = 0;
    check(!tw_debug_thread_warp(&thread), "a normal thread reports no warp");
    check(!tw_debug_thread_warp(NULL), "a null thread reports no warp");
}

static int pixel_is(const uint8_t *rgba, int width, int x, int y, unsigned color)
{
    const uint8_t *p = rgba + ((size_t)y * (size_t)width + (size_t)x) * 4;
    return p[0] == ((color >> 16) & 0xFF) && p[1] == ((color >> 8) & 0xFF) &&
           p[2] == (color & 0xFF) && p[3] == 255;
}

/* RGB only: GDI's copy-back does not preserve the alpha of untouched bytes. */
static int rgb_is(const uint8_t *rgba, int width, int x, int y, unsigned color)
{
    const uint8_t *p = rgba + ((size_t)y * (size_t)width + (size_t)x) * 4;
    return p[0] == ((color >> 16) & 0xFF) && p[1] == ((color >> 8) & 0xFF) &&
           p[2] == (color & 0xFF);
}

static int region_all_is(const uint8_t *rgba, int width, int x0, int y0, int x1, int y1,
                         unsigned color)
{
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            if (!pixel_is(rgba, width, x, y, color)) {
                return 0;
            }
        }
    }
    return 1;
}

static int region_has_other(const uint8_t *rgba, int width, int x0, int y0, int x1, int y1,
                            unsigned color)
{
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            if (!pixel_is(rgba, width, x, y, color)) {
                return 1;
            }
        }
    }
    return 0;
}

static void test_panel_draw(void)
{
    printf("panel draw:\n");
    tw_debug_ui_state state;
    tw_debug_ui_state_init(&state);
    check(state.show_threads && state.show_watchers && state.show_breakpoints &&
              state.show_log && state.selected_thread == -1,
          "state init shows every section and no selection");
    check(tw_debug_ui_panel_width() == 460, "the panel is 460 px wide");

    const int width = 940;   /* 480 stage + 460 panel */
    const int height = 360;
    const int panel_x = 480;
    uint8_t *buffer = (uint8_t *)malloc((size_t)width * (size_t)height * 4);
    uint8_t *other = (uint8_t *)malloc((size_t)width * (size_t)height * 4);
    if (buffer == NULL || other == NULL) {
        printf("FAIL panel buffers\n");
        g_failures++;
        free(buffer);
        free(other);
        return;
    }

    host_project project;
    memset(&project, 0, sizeof(project));
    host_frame frame;
    host_frame_init(&frame);
    frame.frame = 3;
    frame_add_target_with_var(&frame, "Player", "score", 7);
    frame_add_thread(&frame, "Player", "when green flag clicked", HOST_THREAD_RUNNING, 1, 0);
    frame_add_thread(&frame, "Player", "forever", HOST_THREAD_WAITING, 5, 1);
    frame_add_thread(&frame, "Player", "when I receive flip", HOST_THREAD_DONE, 9, 0);

    tw_debug debug;
    tw_debug_init(&debug);
    tw_debug_add_watcher(&debug, "score", "Player", 0);
    tw_debug_add_breakpoint(&debug, "Player", "forever", 0);
    tw_debug_set_paused(&debug, 1);
    debug.stepping_thread = 1;

    memset(buffer, 0, (size_t)width * (size_t)height * 4);
    tw_debug_ui_draw(buffer, width, height, panel_x, &project, &frame, &debug, &state);

    check(rgb_is(buffer, width, 200, 200, 0x000000u),
          "the draw leaves the stage side untouched");
    check(pixel_is(buffer, width, 700, 200, 0x22222Bu),
          "the panel background fills with the panel colour");
    check(pixel_is(buffer, width, 480, 200, 0x33333Fu) &&
              pixel_is(buffer, width, 481, 200, 0x33333Fu),
          "the panel's left stripe is the header colour");
    check(region_all_is(buffer, width, 928, 0, 940, 46, 0x33333Fu),
          "the header band fills the panel top beside the text");
    check(rgb_is(buffer, width, 700, 3, 0x33333Fu) && rgb_is(buffer, width, 700, 44, 0x33333Fu),
          "the header band runs above and below the text lines");
    check(region_has_other(buffer, width, 494, 74, 900, 128, 0x22222Bu),
          "thread rows render text over the panel background");
    check(region_has_other(buffer, width, 494, 20, 900, 44, 0x33333Fu),
          "the header summary line renders");

    memset(other, 0, (size_t)width * (size_t)height * 4);
    tw_debug paused_copy = debug;
    paused_copy.paused = 0;
    tw_debug_ui_draw(other, width, height, panel_x, &project, &frame, &paused_copy, &state);
    check(memcmp(buffer, other, (size_t)width * (size_t)height * 4) != 0,
          "paused and running draw different panels");

    memset(other, 0, (size_t)width * (size_t)height * 4);
    tw_debug stepping_copy = debug;
    stepping_copy.stepping_thread = -1;
    tw_debug_ui_draw(other, width, height, panel_x, &project, &frame, &stepping_copy, &state);
    check(memcmp(buffer, other, (size_t)width * (size_t)height * 4) != 0,
          "the stepping marker changes its row");

    state.show_threads = 0;
    state.show_watchers = 0;
    state.show_breakpoints = 0;
    state.show_log = 0;
    memset(other, 0, (size_t)width * (size_t)height * 4);
    tw_debug_ui_draw(other, width, height, panel_x, &project, &frame, &debug, &state);
    check(pixel_is(other, width, 700, 300, 0x22222Bu),
          "with every section off the panel still fills");
    tw_debug_ui_state_init(&state);

    state.scroll = 1;
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 74) == 1,
          "scroll shifts the picked row");
    state.scroll = 0;
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 74) == 0,
          "the first row maps to thread 0");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 91) == 0,
          "the row spans ROW_HEIGHT pixels");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 92) == 1,
          "the next row maps to thread 1");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 110) == 2,
          "the third row maps to thread 2");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 128) == -1,
          "past the last thread nothing is picked");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 164) == -1,
          "well past the last thread nothing is picked");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, 73) == -1,
          "above the first row nothing is picked");
    check(tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, -1, 74) == -1 &&
              tw_debug_ui_pick_thread(&frame, &state, panel_x, 0, 500, -1) == -1,
          "negative points pick nothing");
    check(tw_debug_ui_pick_thread(NULL, &state, panel_x, 0, 500, 74) == -1,
          "a null frame picks nothing");

    host_frame_free(&frame);
    free(buffer);
    free(other);
}

int main(void)
{
    test_pause_and_requests();
    test_stepping_order();
    test_breakpoints();
    test_watchers();
    test_thread_pause_table();
    test_log_ring();
    test_warp_flag();
    test_panel_draw();

    printf("\n%d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

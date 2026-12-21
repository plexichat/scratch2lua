#include "tw_debug.h"

#include <stdio.h>
#include <string.h>

/* TurboWarp/scratch-gui src/addons/addons/debugger/module.js:
 *
 *   setPaused(true)   every thread's status becomes STATUS_PROMISE_WAIT and its
 *                     real status is remembered; the clock stops.
 *   setPaused(false)  every thread's remembered status is restored, then the
 *                     threads that did not get stepped in the tick the pause
 *                     interrupted are stepped once so the project does not
 *                     change behaviour.
 *   singleStep()      executes exactly one block of the current thread, then
 *                     moves to the next runnable thread; when a full pass ends
 *                     it advances the clock one step and runs edge-activated
 *                     hats.
 *
 * The host model keeps the same shape: a paused flag, a stepping thread, and a
 * per-thread pause set. The engine owns the actual block execution, so the
 * model's job is to decide, per iteration, whether the frame source advances
 * and which thread is being stepped.
 */

static void copy_text(char *out, size_t outlen, const char *text)
{
    snprintf(out, outlen, "%s", text != NULL ? text : "");
}

void tw_debug_init(tw_debug *debug)
{
    memset(debug, 0, sizeof(*debug));
    debug->stepping_thread = -1;
    debug->frame = -1;
}

void tw_debug_reset(tw_debug *debug)
{
    int paused = debug->paused;
    tw_debug_init(debug);
    debug->paused = paused;
}

void tw_debug_set_paused(tw_debug *debug, int paused)
{
    if (debug->paused == (paused ? 1 : 0)) {
        return;
    }
    debug->paused = paused ? 1 : 0;
    if (debug->paused) {
        /* TurboWarp leaves the stepping thread unset until the first step, so
         * the first press steps the first runnable thread. */
        debug->stepping_thread = -1;
        tw_debug_log(debug, TW_LOG_INFO, "", "paused");
    } else {
        debug->step_requested = 0;
        debug->stepping_thread = -1;
        debug->step_count = 0;
        tw_debug_log(debug, TW_LOG_INFO, "", "resumed");
    }
}

int tw_debug_is_paused(const tw_debug *debug)
{
    return debug->paused;
}

void tw_debug_request_step(tw_debug *debug)
{
    if (debug->paused) {
        debug->step_requested = 1;
    }
}

int tw_debug_wants_step(const tw_debug *debug)
{
    if (!debug->paused) {
        return 1;
    }
    return debug->step_requested;
}

int tw_debug_thread_warp(const host_thread_info *thread)
{
    return thread != NULL && thread->warp != 0;
}

tw_engine_request tw_debug_engine_request(const tw_debug *debug)
{
    if (!debug->paused) {
        return TW_ENGINE_RUN;
    }
    return debug->step_requested ? TW_ENGINE_STEP_ONE : TW_ENGINE_PAUSE;
}

/* ------------------------------------------------------------------------- */
/* Breakpoints                                                               */
/* ------------------------------------------------------------------------- */

static int breakpoint_matches(const tw_breakpoint *breakpoint, const host_thread_info *thread)
{
    if (!breakpoint->enabled) {
        return 0;
    }
    if (breakpoint->target[0] != '\0' && strcmp(breakpoint->target, thread->target) != 0) {
        return 0;
    }
    if (breakpoint->script[0] != '\0' && strcmp(breakpoint->script, thread->script) != 0) {
        return 0;
    }
    if (breakpoint->line > 0 && breakpoint->line != thread->line) {
        return 0;
    }
    return 1;
}

int tw_debug_add_breakpoint(tw_debug *debug, const char *target, const char *script, int line)
{
    if (debug->breakpoint_count >= TW_DEBUG_MAX_BREAKPOINTS) {
        return -1;
    }
    for (int i = 0; i < debug->breakpoint_count; i++) {
        tw_breakpoint *existing = &debug->breakpoints[i];
        if (existing->line == line && strcmp(existing->target, target != NULL ? target : "") == 0 &&
            strcmp(existing->script, script != NULL ? script : "") == 0) {
            existing->enabled = 1;
            return 0;
        }
    }
    tw_breakpoint *slot = &debug->breakpoints[debug->breakpoint_count++];
    memset(slot, 0, sizeof(*slot));
    copy_text(slot->target, sizeof(slot->target), target);
    copy_text(slot->script, sizeof(slot->script), script);
    slot->line = line;
    slot->enabled = 1;
    return 0;
}

int tw_debug_remove_breakpoint(tw_debug *debug, int index)
{
    if (index < 0 || index >= debug->breakpoint_count) {
        return -1;
    }
    for (int i = index; i + 1 < debug->breakpoint_count; i++) {
        debug->breakpoints[i] = debug->breakpoints[i + 1];
    }
    debug->breakpoint_count--;
    return 0;
}

void tw_debug_clear_breakpoints(tw_debug *debug)
{
    debug->breakpoint_count = 0;
}

int tw_debug_breakpoint_at(const tw_debug *debug, const host_thread_info *thread)
{
    if (thread == NULL) {
        return -1;
    }
    for (int i = 0; i < debug->breakpoint_count; i++) {
        if (breakpoint_matches(&debug->breakpoints[i], thread)) {
            return i;
        }
    }
    return -1;
}

/* ------------------------------------------------------------------------- */
/* Watchers                                                                  */
/* ------------------------------------------------------------------------- */

int tw_debug_add_watcher(tw_debug *debug, const char *name, const char *target, int is_list)
{
    if (debug->watcher_count >= TW_DEBUG_MAX_WATCHERS || name == NULL || name[0] == '\0') {
        return -1;
    }
    for (int i = 0; i < debug->watcher_count; i++) {
        tw_watcher *existing = &debug->watchers[i];
        if (existing->is_list == (is_list ? 1 : 0) && strcmp(existing->name, name) == 0 &&
            strcmp(existing->target, target != NULL ? target : "") == 0) {
            return 0;
        }
    }
    tw_watcher *slot = &debug->watchers[debug->watcher_count++];
    memset(slot, 0, sizeof(*slot));
    copy_text(slot->name, sizeof(slot->name), name);
    copy_text(slot->target, sizeof(slot->target), target);
    slot->is_list = is_list ? 1 : 0;
    return 0;
}

int tw_debug_remove_watcher(tw_debug *debug, int index)
{
    if (index < 0 || index >= debug->watcher_count) {
        return -1;
    }
    for (int i = index; i + 1 < debug->watcher_count; i++) {
        debug->watchers[i] = debug->watchers[i + 1];
    }
    debug->watcher_count--;
    return 0;
}

void tw_debug_clear_watchers(tw_debug *debug)
{
    debug->watcher_count = 0;
}

/* ------------------------------------------------------------------------- */
/* Per-thread pause                                                          */
/* ------------------------------------------------------------------------- */

int tw_debug_thread_paused(const tw_debug *debug, const char *target, const char *script)
{
    for (int i = 0; i < debug->paused_thread_count; i++) {
        if (strcmp(debug->paused_threads[i].target, target != NULL ? target : "") == 0 &&
            strcmp(debug->paused_threads[i].script, script != NULL ? script : "") == 0) {
            return 1;
        }
    }
    return 0;
}

int tw_debug_pause_thread(tw_debug *debug, const char *target, const char *script)
{
    if (tw_debug_thread_paused(debug, target, script)) {
        return 0;
    }
    if (debug->paused_thread_count >= TW_DEBUG_MAX_PAUSED_THREADS) {
        return -1;
    }
    int slot = debug->paused_thread_count++;
    copy_text(debug->paused_threads[slot].target, sizeof(debug->paused_threads[slot].target),
              target);
    copy_text(debug->paused_threads[slot].script, sizeof(debug->paused_threads[slot].script),
              script);
    return 0;
}

int tw_debug_resume_thread(tw_debug *debug, const char *target, const char *script)
{
    for (int i = 0; i < debug->paused_thread_count; i++) {
        if (strcmp(debug->paused_threads[i].target, target != NULL ? target : "") == 0 &&
            strcmp(debug->paused_threads[i].script, script != NULL ? script : "") == 0) {
            for (int k = i; k + 1 < debug->paused_thread_count; k++) {
                debug->paused_threads[k] = debug->paused_threads[k + 1];
            }
            debug->paused_thread_count--;
            return 0;
        }
    }
    return -1;
}

void tw_debug_resume_all_threads(tw_debug *debug)
{
    debug->paused_thread_count = 0;
}

/* ------------------------------------------------------------------------- */
/* Log                                                                       */
/* ------------------------------------------------------------------------- */

void tw_debug_log(tw_debug *debug, tw_log_kind kind, const char *target, const char *text)
{
    tw_log_entry *entry = &debug->log[debug->log_next];
    memset(entry, 0, sizeof(*entry));
    entry->kind = kind;
    entry->frame = debug->frame;
    copy_text(entry->target, sizeof(entry->target), target);
    copy_text(entry->text, sizeof(entry->text), text);
    debug->log_next = (debug->log_next + 1) % TW_DEBUG_MAX_LOG;
    if (debug->log_count < TW_DEBUG_MAX_LOG) {
        debug->log_count++;
    }
}

void tw_debug_clear_log(tw_debug *debug)
{
    debug->log_count = 0;
    debug->log_next = 0;
}

int tw_debug_log_count(const tw_debug *debug)
{
    return debug->log_count;
}

const tw_log_entry *tw_debug_log_at(const tw_debug *debug, int index)
{
    if (index < 0 || index >= debug->log_count) {
        return NULL;
    }
    /* The ring holds the newest TW_DEBUG_MAX_LOG entries; index 0 is the
     * oldest of those. */
    int start = (debug->log_next - debug->log_count + TW_DEBUG_MAX_LOG) % TW_DEBUG_MAX_LOG;
    return &debug->log[(start + index) % TW_DEBUG_MAX_LOG];
}

/* ------------------------------------------------------------------------- */
/* Stepping                                                                  */
/* ------------------------------------------------------------------------- */

/* TurboWarp's findNewSteppingThread: the first thread from `start` that is
 * runnable. A thread that is paused by the user is never picked. */
static int find_stepping_thread(const tw_debug *debug, const host_frame *frame, int start)
{
    for (int i = start; i < frame->thread_count; i++) {
        const host_thread_info *thread = &frame->threads[i];
        if (thread->state == HOST_THREAD_DONE) {
            continue;
        }
        if (tw_debug_thread_paused(debug, thread->target, thread->script)) {
            continue;
        }
        return i;
    }
    return -1;
}

int tw_debug_after_step(tw_debug *debug, const host_frame *frame, const tw_breakpoint **hit)
{
    if (hit != NULL) {
        *hit = NULL;
    }
    debug->frame = frame->frame;

    /* Breakpoints first: TurboWarp's breakpoint block pauses the project the
     * moment the block runs, before anything else in the frame. */
    int hits = 0;
    const tw_breakpoint *first = NULL;
    for (int i = 0; i < frame->thread_count; i++) {
        const host_thread_info *thread = &frame->threads[i];
        if (thread->state == HOST_THREAD_DONE) {
            continue;
        }
        int index = tw_debug_breakpoint_at(debug, thread);
        if (index < 0) {
            continue;
        }
        debug->breakpoints[index].hits++;
        hits++;
        if (first == NULL) {
            first = &debug->breakpoints[index];
            char text[192];
            snprintf(text, sizeof(text), "breakpoint at %s:%s:%d", thread->target, thread->script,
                     thread->line);
            tw_debug_log(debug, TW_LOG_BREAK, thread->target, text);
        }
    }
    if (hits > 0) {
        tw_debug_set_paused(debug, 1);
        if (hit != NULL) {
            *hit = first;
        }
    }

    if (!debug->paused) {
        return hits;
    }

    /* Advance the stepping thread: TurboWarp steps one block of the current
     * thread, then moves on to the next runnable thread. */
    debug->step_requested = 0;
    debug->step_count++;
    int next = debug->stepping_thread + 1;
    if (debug->stepping_thread < 0 || next >= frame->thread_count) {
        next = 0;
    }
    debug->stepping_thread = find_stepping_thread(debug, frame, next);
    if (debug->stepping_thread < 0) {
        debug->stepping_thread = find_stepping_thread(debug, frame, 0);
    }
    return hits;
}

#ifndef TW_DEBUG_H
#define TW_DEBUG_H

#include <stddef.h>

#include "host_frame.h"

/* TurboWarp debugger parity.
 *
 * Reference: TurboWarp/scratch-gui src/addons/addons/debugger/
 *
 *   module.js   pause/resume and single-step semantics
 *   threads.js  the thread list: one header per thread, then its block stack
 *               with the running block marked, nested threads indented
 *   userscript.js  the breakpoint block pauses; log/warn/error append to a log
 *
 * The host cannot run blocks itself, so the model is driven by the frame the
 * engine produced: every frame carries each live thread's target, script,
 * state and line (host_frame.h). Pausing, stepping and breakpoints therefore
 * act on the frame source, and the engine is told what to do through
 * tw_debug_engine_request().
 *
 * TurboWarp's single-step runs exactly one block of one thread and then moves
 * to the next thread, so a full pass over N threads advances N blocks. The
 * model reproduces that order: tw_debug_step() picks the next thread that is
 * runnable, marks it as the stepping thread, and the caller advances the
 * frame source once. */

#define TW_DEBUG_MAX_BREAKPOINTS 64
#define TW_DEBUG_MAX_WATCHERS 32
#define TW_DEBUG_MAX_LOG 128
#define TW_DEBUG_MAX_PAUSED_THREADS 64

typedef struct tw_breakpoint {
    char target[128];   /* target name, "" for any target */
    char script[128];   /* script description, "" for any script */
    int line;           /* 0 for any line */
    int enabled;
    int hits;
} tw_breakpoint;

typedef struct tw_watcher {
    char name[128];     /* variable or list name */
    char target[128];   /* target name, "" for any target */
    int is_list;
} tw_watcher;

typedef enum tw_log_kind {
    TW_LOG_INFO = 0,
    TW_LOG_WARN,
    TW_LOG_ERROR,
    TW_LOG_BREAK
} tw_log_kind;

typedef struct tw_log_entry {
    tw_log_kind kind;
    int frame;
    char target[128];
    char text[192];
} tw_log_entry;

typedef struct tw_debug {
    int paused;
    int step_requested;      /* a single step is pending */
    int stepping_thread;     /* index into the last frame's threads, -1 none */
    int step_count;          /* blocks stepped since the last resume */
    int frame;               /* the frame the model last saw */

    tw_breakpoint breakpoints[TW_DEBUG_MAX_BREAKPOINTS];
    int breakpoint_count;

    tw_watcher watchers[TW_DEBUG_MAX_WATCHERS];
    int watcher_count;

    /* Per-thread pause: a thread is identified by (target, script), which is
     * stable across frames even though the frame's thread array is not. */
    struct {
        char target[128];
        char script[128];
    } paused_threads[TW_DEBUG_MAX_PAUSED_THREADS];
    int paused_thread_count;

    tw_log_entry log[TW_DEBUG_MAX_LOG];
    int log_count;   /* entries written, capped at TW_DEBUG_MAX_LOG */
    int log_next;    /* ring write position */
} tw_debug;

void tw_debug_init(tw_debug *debug);
void tw_debug_reset(tw_debug *debug);

/* Pause or resume. Pausing records the frame it happened on so the thread
 * list can show where every thread stopped. */
void tw_debug_set_paused(tw_debug *debug, int paused);
int tw_debug_is_paused(const tw_debug *debug);

/* Request one single step. Ignored when not paused, matching TurboWarp, where
 * the step button only exists while paused. */
void tw_debug_request_step(tw_debug *debug);

/* True when the caller should advance the frame source this iteration: always
 * when running, once per request when paused. */
int tw_debug_wants_step(const tw_debug *debug);

/* Called after the frame source advanced. `frame` is the new frame. Applies
 * breakpoints, advances the stepping thread and appends log entries. Returns
 * the number of breakpoints hit (0 when none), and sets *hit to the first. */
int tw_debug_after_step(tw_debug *debug, const host_frame *frame, const tw_breakpoint **hit);

/* Breakpoints. add returns 0 on success, -1 when the table is full or the
 * breakpoint already exists. remove takes an index. */
int tw_debug_add_breakpoint(tw_debug *debug, const char *target, const char *script, int line);
int tw_debug_remove_breakpoint(tw_debug *debug, int index);
void tw_debug_clear_breakpoints(tw_debug *debug);
/* Index of the breakpoint a thread is sitting on, -1 when none. */
int tw_debug_breakpoint_at(const tw_debug *debug, const host_thread_info *thread);

/* Watchers. */
int tw_debug_add_watcher(tw_debug *debug, const char *name, const char *target, int is_list);
int tw_debug_remove_watcher(tw_debug *debug, int index);
void tw_debug_clear_watchers(tw_debug *debug);

/* Per-thread pause. */
int tw_debug_pause_thread(tw_debug *debug, const char *target, const char *script);
int tw_debug_resume_thread(tw_debug *debug, const char *target, const char *script);
int tw_debug_thread_paused(const tw_debug *debug, const char *target, const char *script);
void tw_debug_resume_all_threads(tw_debug *debug);

/* Log. */
void tw_debug_log(tw_debug *debug, tw_log_kind kind, const char *target, const char *text);
void tw_debug_clear_log(tw_debug *debug);
/* Entry i counted from the oldest, 0 <= i < tw_debug_log_count(). */
const tw_log_entry *tw_debug_log_at(const tw_debug *debug, int index);
int tw_debug_log_count(const tw_debug *debug);

/* Warp visibility: TurboWarp's debugger shows warp in its timing tab; the host
 * thread list marks it directly. A thread is in warp mode when the engine says
 * so, which the frame carries as a "warp" flag on the thread. */
int tw_debug_thread_warp(const host_thread_info *thread);

/* What the engine should do with the next step, so the host and the engine
 * agree on pause/step without the engine reading the UI. */
typedef enum tw_engine_request {
    TW_ENGINE_RUN = 0,
    TW_ENGINE_PAUSE,
    TW_ENGINE_STEP_ONE
} tw_engine_request;

tw_engine_request tw_debug_engine_request(const tw_debug *debug);

#endif

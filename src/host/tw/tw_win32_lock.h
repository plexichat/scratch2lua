#ifndef TW_WIN32_LOCK_H
#define TW_WIN32_LOCK_H

#include <stddef.h>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
typedef RECT tw_lock_rect;
#else
typedef struct tw_lock_rect {
    int left, top, right, bottom;
} tw_lock_rect;
#endif

/* Native window handle passed to the lock: HWND on Windows, host_window* on
 * X11. NULL makes the lock headless. */
typedef void *tw_lock_native;

/* Win32 pointer lock for the stage rect.
 *
 * The lock clips the cursor to the stage, hides it, and turns WM_MOUSEMOVE
 * positions into accumulated movement. The window procedure forwards mouse
 * moves with tw_lock_on_mouse_move(); the frame loop calls
 * tw_lock_read_delta() once per poll, which returns the movement since the
 * last read in stage pixels and recentres the OS cursor.
 *
 * The cursor is recentred after every mouse move as well as on read, so a
 * fast movement cannot run into the clip rectangle between frames and lose
 * distance. Movement is measured from WM_MOUSEMOVE client coordinates, which
 * carry the same OS pointer acceleration as the DOM's movementX/movementY
 * that TurboWarp's pointerlock.js reads.
 *
 * A NULL window makes the lock headless: no clipping, hiding, capture or
 * recentring happens, but movement still accumulates and scales. That is what
 * test_mouse.c uses; the shipped host always passes a real window.
 *
 * The lock is not thread-safe and must be used from the thread that owns the
 * window. */

typedef struct tw_lock tw_lock;

/* stage_rect is the stage raster in client coordinates (the letterboxed,
 * zoomed rectangle the host presents), stage_width/stage_height the logical
 * stage size. Movement is divided by the rect-to-stage scale, so
 * tw_lock_read_delta() returns stage pixels. Returns NULL with a message in
 * err when the arguments are unusable. */
tw_lock *tw_lock_create(tw_lock_native native, const tw_lock_rect *stage_rect, int stage_width,
                        int stage_height, char *err, size_t errlen);
void tw_lock_destroy(tw_lock *lock);

/* Clip, hide and centre the cursor. Returns 0 on success, -1 with
 * tw_lock_error() set when the OS refused (for example the window is not in
 * the foreground, or another process holds the cursor clip). Acquiring an
 * active lock is a no-op. */
int tw_lock_acquire(tw_lock *lock);

/* Restore the cursor clip and visibility. Safe to call when not active. */
void tw_lock_release(tw_lock *lock);

int tw_lock_active(const tw_lock *lock);

/* Last acquire error, "" when there is none. */
const char *tw_lock_error(const tw_lock *lock);

/* Update the stage rectangle after a resize; re-clips and recentres when the
 * lock is active. */
void tw_lock_set_stage_rect(tw_lock *lock, const tw_lock_rect *stage_rect);

/* Forward one WM_MOUSEMOVE client position. Ignored when the lock is not
 * active. */
void tw_lock_on_mouse_move(tw_lock *lock, int client_x, int client_y);

/* host_window_mouse_hook adapter: pass the lock as the hook's user pointer. */
void tw_lock_mouse_hook(void *user, int client_x, int client_y);

/* Return the movement accumulated since the last read, in stage pixels, and
 * recentre the OS cursor. Returns 1 when the lock is active and dx/dy were
 * written, 0 when it is not (dx/dy are set to 0). Releases the lock
 * automatically when the window is no longer the foreground window. */
int tw_lock_read_delta(tw_lock *lock, double *dx, double *dy);

#endif

#include "tw_win32_lock.h"

#include <stdio.h>
#include <stdlib.h>

/* Win32 pointer lock. The cursor is clipped to the stage rect and hidden, and
 * every WM_MOUSEMOVE is turned into a delta from the last position. The cursor
 * is recentred after each move so a fast movement cannot reach the clip edge
 * between frames and lose distance; tw_lock_read_delta() also recentres, so
 * the cursor is at the centre whenever the frame loop looks at it.
 *
 * This is the OS half of TurboWarp/packager src/addons/pointerlock.js. The
 * movement values it produces are fed to tw_mouse_move_delta(), which owns the
 * TurboWarp arithmetic. */

struct tw_lock {
    HWND hwnd;          /* NULL for a headless lock (tests) */
    int stage_width;    /* logical stage size */
    int stage_height;
    RECT stage_rect;    /* stage raster in client coordinates */
    RECT clip_rect;     /* stage raster in screen coordinates */
    int centre_x;       /* stage centre in client coordinates */
    int centre_y;
    double scale_x;     /* client pixels per stage pixel */
    double scale_y;
    int active;
    int captured;
    int clip_saved;
    RECT saved_clip;
    int hide_count;
    int have_last;
    int last_x;
    int last_y;
    double accum_x;
    double accum_y;
    char error[160];
};

static void hide_cursor(tw_lock *lock)
{
    int count = ShowCursor(FALSE);
    lock->hide_count = 1;
    while (count >= 0) {
        count = ShowCursor(FALSE);
        lock->hide_count++;
    }
}

static void show_cursor(tw_lock *lock)
{
    while (lock->hide_count > 0) {
        ShowCursor(TRUE);
        lock->hide_count--;
    }
}

static void recentre(tw_lock *lock)
{
    if (lock->hwnd == NULL) {
        return;
    }
    POINT point;
    point.x = lock->centre_x;
    point.y = lock->centre_y;
    if (ClientToScreen(lock->hwnd, &point)) {
        SetCursorPos(point.x, point.y);
    }
}

tw_lock *tw_lock_create(tw_lock_native native, const tw_lock_rect *stage_rect, int stage_width,
                        int stage_height, char *err, size_t errlen)
{
    if (stage_rect == NULL || stage_width <= 0 || stage_height <= 0) {
        snprintf(err, errlen, "pointer lock needs a stage rect and a positive stage size");
        return NULL;
    }
    if (stage_rect->right <= stage_rect->left || stage_rect->bottom <= stage_rect->top) {
        snprintf(err, errlen, "pointer lock stage rect is empty");
        return NULL;
    }
    tw_lock *lock = (tw_lock *)calloc(1, sizeof(tw_lock));
    if (lock == NULL) {
        snprintf(err, errlen, "out of memory");
        return NULL;
    }
    lock->hwnd = (HWND)native;
    lock->stage_width = stage_width;
    lock->stage_height = stage_height;
    tw_lock_set_stage_rect(lock, stage_rect);
    return lock;
}

void tw_lock_destroy(tw_lock *lock)
{
    if (lock == NULL) {
        return;
    }
    tw_lock_release(lock);
    free(lock);
}

void tw_lock_set_stage_rect(tw_lock *lock, const tw_lock_rect *stage_rect)
{
    if (lock == NULL || stage_rect == NULL) {
        return;
    }
    lock->stage_rect = *stage_rect;
    lock->centre_x = (stage_rect->left + stage_rect->right) / 2;
    lock->centre_y = (stage_rect->top + stage_rect->bottom) / 2;
    lock->scale_x = (double)(stage_rect->right - stage_rect->left) / (double)lock->stage_width;
    lock->scale_y = (double)(stage_rect->bottom - stage_rect->top) / (double)lock->stage_height;
    if (lock->scale_x <= 0.0) {
        lock->scale_x = 1.0;
    }
    if (lock->scale_y <= 0.0) {
        lock->scale_y = 1.0;
    }
    lock->clip_rect = *stage_rect;
    if (lock->hwnd != NULL) {
        POINT top_left;
        POINT bottom_right;
        top_left.x = stage_rect->left;
        top_left.y = stage_rect->top;
        bottom_right.x = stage_rect->right;
        bottom_right.y = stage_rect->bottom;
        if (ClientToScreen(lock->hwnd, &top_left) && ClientToScreen(lock->hwnd, &bottom_right)) {
            lock->clip_rect.left = top_left.x;
            lock->clip_rect.top = top_left.y;
            lock->clip_rect.right = bottom_right.x;
            lock->clip_rect.bottom = bottom_right.y;
        }
    }
    if (lock->active) {
        lock->last_x = lock->centre_x;
        lock->last_y = lock->centre_y;
        if (lock->hwnd != NULL) {
            ClipCursor(&lock->clip_rect);
            recentre(lock);
        }
    }
}

int tw_lock_acquire(tw_lock *lock)
{
    if (lock == NULL) {
        return -1;
    }
    if (lock->active) {
        return 0;
    }
    lock->error[0] = '\0';
    lock->last_x = lock->centre_x;
    lock->last_y = lock->centre_y;
    lock->have_last = 1;
    if (lock->hwnd != NULL) {
        if (!IsWindow(lock->hwnd)) {
            snprintf(lock->error, sizeof(lock->error), "window is gone");
            return -1;
        }
        if (GetForegroundWindow() != lock->hwnd) {
            snprintf(lock->error, sizeof(lock->error), "window is not in the foreground");
            return -1;
        }
        if (!GetClipCursor(&lock->saved_clip)) {
            snprintf(lock->error, sizeof(lock->error), "GetClipCursor failed (%lu)",
                     (unsigned long)GetLastError());
            return -1;
        }
        lock->clip_saved = 1;
        if (!ClipCursor(&lock->clip_rect)) {
            snprintf(lock->error, sizeof(lock->error), "ClipCursor failed (%lu)",
                     (unsigned long)GetLastError());
            lock->clip_saved = 0;
            return -1;
        }
        hide_cursor(lock);
        SetCapture(lock->hwnd);
        lock->captured = GetCapture() == lock->hwnd;
        recentre(lock);
    }
    lock->active = 1;
    lock->accum_x = 0.0;
    lock->accum_y = 0.0;
    return 0;
}

void tw_lock_release(tw_lock *lock)
{
    if (lock == NULL || !lock->active) {
        return;
    }
    if (lock->hwnd != NULL) {
        if (lock->captured && GetCapture() == lock->hwnd) {
            ReleaseCapture();
        }
        lock->captured = 0;
        show_cursor(lock);
        if (lock->clip_saved) {
            ClipCursor(&lock->saved_clip);
            lock->clip_saved = 0;
        } else {
            ClipCursor(NULL);
        }
    }
    lock->active = 0;
    lock->accum_x = 0.0;
    lock->accum_y = 0.0;
    lock->have_last = 0;
}

int tw_lock_active(const tw_lock *lock)
{
    return lock != NULL && lock->active;
}

const char *tw_lock_error(const tw_lock *lock)
{
    return lock != NULL ? lock->error : "no lock";
}

void tw_lock_on_mouse_move(tw_lock *lock, int client_x, int client_y)
{
    if (lock == NULL || !lock->active) {
        return;
    }
    if (!lock->have_last) {
        lock->last_x = lock->centre_x;
        lock->last_y = lock->centre_y;
        lock->have_last = 1;
    }
    int dx = client_x - lock->last_x;
    int dy = client_y - lock->last_y;
    if (dx == 0 && dy == 0) {
        return;
    }
    lock->accum_x += (double)dx;
    lock->accum_y += (double)dy;
    lock->last_x = client_x;
    lock->last_y = client_y;
    if (lock->hwnd != NULL) {
        /* Set the reference point before moving the cursor: the WM_MOUSEMOVE
         * that SetCursorPos generates must read as zero movement. */
        lock->last_x = lock->centre_x;
        lock->last_y = lock->centre_y;
        recentre(lock);
    }
}

void tw_lock_mouse_hook(void *user, int client_x, int client_y)
{
    tw_lock_on_mouse_move((tw_lock *)user, client_x, client_y);
}

int tw_lock_read_delta(tw_lock *lock, double *dx, double *dy)
{
    if (dx != NULL) {
        *dx = 0.0;
    }
    if (dy != NULL) {
        *dy = 0.0;
    }
    if (lock == NULL || !lock->active) {
        return 0;
    }
    if (lock->hwnd != NULL && GetForegroundWindow() != lock->hwnd) {
        tw_lock_release(lock);
        return 0;
    }
    if (dx != NULL) {
        *dx = lock->accum_x / lock->scale_x;
    }
    if (dy != NULL) {
        *dy = lock->accum_y / lock->scale_y;
    }
    lock->accum_x = 0.0;
    lock->accum_y = 0.0;
    lock->last_x = lock->centre_x;
    lock->last_y = lock->centre_y;
    if (lock->hwnd != NULL) {
        recentre(lock);
    }
    return 1;
}

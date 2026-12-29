#include "tw_win32_lock.h"

#include <X11/Xlib.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_win32.h"

/* X11 pointer lock: the same contract as the Win32 lock in tw_win32_lock.c.
 * The cursor is grabbed to the window, hidden with a 1x1 blank cursor, and
 * every motion event becomes a delta from the stage centre; the pointer is
 * warped back to the centre after each move and read. A NULL window is the
 * headless lock the unit tests use. */

struct tw_lock {
    host_window *window;
    int stage_width;
    int stage_height;
    tw_lock_rect stage_rect;
    int centre_x;
    int centre_y;
    double scale_x;
    double scale_y;
    int active;
    int have_last;
    int last_x;
    int last_y;
    double accum_x;
    double accum_y;
    char error[160];
    Cursor blank;
};

static Display *lock_display(const tw_lock *lock)
{
    return lock->window != NULL ? (Display *)host_window_display(lock->window) : NULL;
}

static Window lock_xwindow(const tw_lock *lock)
{
    return lock->window != NULL ? (Window)(uintptr_t)host_window_hwnd(lock->window) : 0;
}

static void hide_cursor(tw_lock *lock)
{
    Display *display = lock_display(lock);
    Window window = lock_xwindow(lock);
    if (display == NULL || window == 0) {
        return;
    }
    if (lock->blank == None) {
        XColor dummy;
        memset(&dummy, 0, sizeof(dummy));
        Pixmap pixmap = XCreatePixmap(display, window, 1, 1, 1);
        lock->blank = XCreatePixmapCursor(display, pixmap, pixmap, &dummy, &dummy, 0, 0);
        XFreePixmap(display, pixmap);
    }
    if (lock->blank != None) {
        XDefineCursor(display, window, lock->blank);
    }
    XFlush(display);
}

static void show_cursor(tw_lock *lock)
{
    Display *display = lock_display(lock);
    Window window = lock_xwindow(lock);
    if (display == NULL || window == 0) {
        return;
    }
    XUndefineCursor(display, window);
    XFlush(display);
}

static void recentre(tw_lock *lock)
{
    Display *display = lock_display(lock);
    Window window = lock_xwindow(lock);
    if (display == NULL || window == 0) {
        return;
    }
    XWarpPointer(display, None, window, 0, 0, 0, 0, lock->centre_x, lock->centre_y);
    XFlush(display);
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
    lock->window = (host_window *)native;
    lock->stage_width = stage_width;
    lock->stage_height = stage_height;
    lock->blank = None;
    tw_lock_set_stage_rect(lock, stage_rect);
    return lock;
}

void tw_lock_destroy(tw_lock *lock)
{
    if (lock == NULL) {
        return;
    }
    tw_lock_release(lock);
    Display *display = lock_display(lock);
    if (display != NULL && lock->blank != None) {
        XFreeCursor(display, lock->blank);
        XFlush(display);
    }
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
    if (lock->active) {
        lock->last_x = lock->centre_x;
        lock->last_y = lock->centre_y;
        if (lock->window != NULL) {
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
    if (lock->window != NULL) {
        Display *display = lock_display(lock);
        Window window = lock_xwindow(lock);
        if (display == NULL || window == 0) {
            snprintf(lock->error, sizeof(lock->error), "window is gone");
            return -1;
        }
        int rc = XGrabPointer(display, window, False,
                              PointerMotionMask | ButtonPressMask | ButtonReleaseMask,
                              GrabModeAsync, GrabModeAsync, window, None, CurrentTime);
        if (rc != GrabSuccess) {
            snprintf(lock->error, sizeof(lock->error), "XGrabPointer failed (%d)", rc);
            return -1;
        }
        hide_cursor(lock);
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
    if (lock->window != NULL) {
        Display *display = lock_display(lock);
        if (display != NULL) {
            XUngrabPointer(display, CurrentTime);
            show_cursor(lock);
            XFlush(display);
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
    if (lock->window != NULL) {
        /* Set the reference point before warping: the motion event the warp
         * generates must read as zero movement. */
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
    if (lock->window != NULL && !host_window_has_focus(lock->window)) {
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
    if (lock->window != NULL) {
        recentre(lock);
    }
    return 1;
}

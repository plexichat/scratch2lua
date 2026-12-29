#ifndef HOST_WIN32_H
#define HOST_WIN32_H

#include <stddef.h>
#include <stdint.h>

/* Window, presentation and input. The window never owns simulation state: the
 * host drives it with a fixed-step accumulator, so a slow or fast repaint
 * cannot change what the project does. */
typedef struct host_window host_window;

typedef struct host_window_events {
    int quit;
    int key_pressed[256];   /* key went down since the last poll */
    int key_down[256];      /* key is currently held */
    int mouse_down;
    int click;              /* left button went down since the last poll */
    int mouse_x, mouse_y;   /* client coordinates */
    int resized;            /* client size changed since the last poll */
    int buttons_down;       /* bit n set while button n is held: 0 left, 1 middle, 2 right */
    int buttons_changed;    /* bit n set when button n changed state since the last poll */
    char text[64];          /* WM_CHAR printable/backspace/enter since the last poll */
    int text_len;
} host_window_events;

/* Called for every WM_MOUSEMOVE with the client position, before the event
 * poll sees it. The pointer lock uses it to accumulate movement while the
 * cursor is captured. */
typedef void (*host_window_mouse_hook)(void *user, int client_x, int client_y);

host_window *host_window_create(const char *title, int client_width, int client_height, char *err,
                                size_t errlen);

/* A window that is created but never shown. The benchmark needs a real HWND to
 * attach a swapchain to, and nothing may open a window on the user's desktop. */
host_window *host_window_create_hidden(int client_width, int client_height, char *err,
                                       size_t errlen);
void host_window_destroy(host_window *window);

/* Drain the message queue. Returns 0 normally, 1 when the user asked to quit.
 * events->resized is 1 when the client area changed since the last poll. */
int host_window_poll(host_window *window, host_window_events *events);

/* Copy an RGBA image (client-sized) to the window. */
void host_window_present(host_window *window, const uint8_t *rgba, int width, int height);

/* Finish any pending paint (UpdateWindow on Windows, a flush on X11). */
void host_window_flush(host_window *window);

/* Enable or disable the GDI WM_PAINT blit. The direct GPU present path draws
 * through the swapchain, so a stale memory DC must not paint over it when the
 * system sends WM_PAINT. */
void host_window_set_paint_enabled(host_window *window, int enabled);

/* The window's own back buffer, so a renderer can draw straight into it and
 * skip the copy in host_window_present. Valid until the next resize. */
uint8_t *host_window_bits(host_window *window);

void host_window_resize(host_window *window, int client_width, int client_height);

/* Move a shown window off-screen: it keeps focus and receives real input while
 * nothing appears on the desktop. */
void host_window_park(host_window *window);
int host_window_width(const host_window *window);
int host_window_height(const host_window *window);

/* The native window handle, for modules that need to talk to the OS directly
 * (the pointer lock clips and recentres the cursor). HWND on Windows, X11
 * Window on Linux. */
void *host_window_hwnd(const host_window *window);

/* The platform display connection behind the window: NULL on Windows, the
 * X11 Display* on Linux. */
void *host_window_display(const host_window *window);

/* Opaque handle the pointer lock needs: the HWND on Windows, the window
 * object on X11 (which carries both the Display and the Window). */
void *host_window_lock_handle(const host_window *window);

/* Whether the window currently has keyboard focus. */
int host_window_has_focus(const host_window *window);

/* Desktop size in pixels, for picking the initial zoom. */
void host_window_screen_size(int *width, int *height);

/* Install the mouse-move hook. Passing NULL removes it. */
void host_window_set_mouse_hook(host_window *window, host_window_mouse_hook hook, void *user);

/* Monotonic seconds. */
double host_window_seconds(void);

/* Scratch key name for a virtual-key code ("space", "a", "left arrow", ...). */
const char *host_window_key_name(int vk);

/* The Win32 class every host window is created with, so a test process can
 * find a running host's window by class instead of by title. */
const char *host_window_class_name(void);

/* The held keys as the newline-separated list the engine takes, in virtual-key
 * order. Returns the length written; buf is always terminated. */
size_t host_window_format_keys(const int *key_down, char *buf, size_t cap);

/* WM_PAINT blit accounting since the window was created: the composite blit
 * runs at the system's paint cadence after InvalidateRect, so its cost is
 * reported separately from host_window_present. */
void host_window_paint_stats(const host_window *window, double *ms, long *count);

/* Offscreen presentation rig: the same DIB-plus-BitBlt path a window uses,
 * but the blit lands on a memory DC, so present cost is measurable without a
 * visible window. */
typedef struct host_present_rig host_present_rig;

host_present_rig *host_present_rig_create(int width, int height);

/* Copy an RGBA image (rig-sized) into the DIB and blit it to the memory DC. */
void host_present_rig_present(host_present_rig *rig, const uint8_t *rgba, int width, int height);

void host_present_rig_destroy(host_present_rig *rig);

#endif

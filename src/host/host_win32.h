#ifndef HOST_WIN32_H
#define HOST_WIN32_H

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
} host_window_events;

host_window *host_window_create(const char *title, int client_width, int client_height, char *err,
                                size_t errlen);
void host_window_destroy(host_window *window);

/* Drain the message queue. Returns 0 normally, 1 when the user asked to quit.
 * events->resized is 1 when the client area changed since the last poll. */
int host_window_poll(host_window *window, host_window_events *events);

/* Copy an RGBA image (client-sized) to the window. */
void host_window_present(host_window *window, const uint8_t *rgba, int width, int height);

void host_window_resize(host_window *window, int client_width, int client_height);
int host_window_width(const host_window *window);
int host_window_height(const host_window *window);

/* Monotonic seconds. */
double host_window_seconds(void);

/* Scratch key name for a virtual-key code ("space", "a", "left arrow", ...). */
const char *host_window_key_name(int vk);

#endif

#ifndef HOST_CHROME_H
#define HOST_CHROME_H

#include <stdint.h>

/* Window chrome: the toolbar strip above the stage. It is UI outside the
 * stage raster, so offscreen frames and screenshots of the stage never
 * contain the pause/play control. */
#define HOST_CHROME_HEIGHT 40

typedef struct host_chrome_rect {
    double x, y, w, h;
} host_chrome_rect;

/* Pause/play button rect in client coordinates. The button sits at the right
 * end of the stage area inside the top toolbar. */
void host_chrome_pause_rect(int client_w, int stage_right, host_chrome_rect *out);

/* Draw the top toolbar and pause/play button into the top HOST_CHROME_HEIGHT
 * rows of a client-sized RGBA raster. */
void host_chrome_draw(uint8_t *rgba, int client_w, int client_h, int stage_right, int paused);

/* Draw the pre-renderer loading screen: dark client with the toolbar and a
 * "Loading..." label in the stage area. */
void host_chrome_draw_loading(uint8_t *rgba, int client_w, int client_h, int stage_w, int stage_h,
                              int stage_right, int paused);

#endif

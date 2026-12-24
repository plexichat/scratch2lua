#ifndef HOST_RENDER_H
#define HOST_RENDER_H

#include <stddef.h>
#include <stdint.h>

#include "host_frame.h"
#include "host_project.h"

/* Software renderer for the stage: backdrop, sprites, pen layer, bubbles.
 * It owns no clock and reads no input, so the same frame always produces the
 * same pixels. Downstream consumers (window, offscreen PNG writer, comparator)
 * all go through host_render_frame. */
typedef struct host_render host_render;

/* Which backend composites the stage. The software renderer is the reference
 * and the fallback; the D3D11 backend (src/host/gpu) must draw the same
 * pixels. Both are driven through this same interface. */
typedef enum host_renderer_kind {
    HOST_RENDERER_CPU = 0,
    HOST_RENDERER_GPU = 1
} host_renderer_kind;

typedef struct host_render_options {
    int scale;          /* integer upscale of the 480x360 stage; 1 = native */
    int draw_pen;       /* composite the pen layer */
    int draw_bubbles;   /* draw say/think bubbles */
    int draw_ids;       /* fill the target id buffer */
    int draw_controls;  /* draw the window pause/play control over the stage */
    host_renderer_kind kind;   /* CPU unless the caller asks for the GPU */
} host_render_options;

/* A costume or backdrop that failed to rasterise. The renderer skips the
 * asset and keeps rendering; the CLI surfaces these loudly (stderr,
 * missing-assets.txt, exit code 3) and the comparator gates on the file. */
typedef struct host_missing_asset {
    char target[64];
    char costume[64];
    char reason[192];
} host_missing_asset;

host_render *host_render_create(const host_project *project, const host_render_options *options,
                                char *err, size_t errlen);
void host_render_destroy(host_render *render);

/* Assets that failed to rasterise since create, deduplicated. */
int host_render_missing_count(const host_render *render);
const host_missing_asset *host_render_missing(const host_render *render, int index);

int host_render_width(const host_render *render);
int host_render_height(const host_render *render);
int host_render_scale(const host_render *render);

/* Render one frame. `rgba` receives the composited stage, top-left origin,
 * straight alpha, with `stride` bytes between rows (0 means width*4). A stride
 * lets the caller render straight into a larger buffer — the window's client
 * area beside the debug panel, or its DIB — instead of rendering to a
 * stage-sized buffer and copying. Returns 0 on success and -1 with a message
 * naming the offending target/costume on a broken asset. */
int host_render_frame(host_render *render, const host_frame *frame, uint8_t *rgba, int stride,
                      char *err, size_t errlen);

/* Target ids from the last frame: R = frame target index + 1, G = 255 for a
 * clone, B = 0. Returns a pointer valid until the next frame. */
const uint8_t *host_render_ids(const host_render *render);

/* Clear the persistent pen layer. */
void host_render_reset_pen(host_render *render);

/* Number of spans of pen ink currently on the pen layer (diagnostics). */
int host_render_pen_marks(const host_render *render);

/* Which backend actually ran: the GPU request falls back to the CPU renderer
 * when no D3D11 device can be created. */
host_renderer_kind host_render_kind(const host_render *render);

/* Direct present. Attaching a window gives the GPU backend a swapchain, so a
 * frame can go from the render target to the screen without a readback into
 * system memory. host_render_present returns 0 when it presented, 1 when there
 * is no present path (the caller must read the frame back and blit it), and -1
 * on a device error. */
/* `client_w`/`client_h` size the swap chain and `view_x`/`view_y` are the
 * stage's corner inside the client, so the stage is not stretched across the
 * debug panel's column. `view_scale` is the integer zoom of the stage; above 1
 * the GPU scales the stage into the client in a shader. Pass a NULL hwnd to
 * detach. */
int host_render_attach_window(host_render *render, void *hwnd, int client_w, int client_h,
                              int view_x, int view_y, double view_scale, char *err,
                              size_t errlen);
int host_render_present(host_render *render);
int host_render_has_present(const host_render *render);

/* Whether compositing this frame needs CPU pixels: say and think bubbles,
 * monitors, the ask box and the pause control are rasterised by the CPU over
 * the finished stage, so a frame that has one cannot be presented straight
 * from the GPU. */
int host_render_needs_cpu(const host_frame *frame);

/* Pause state drawn by the window pause/play control (draw_controls). */
void host_render_set_paused(host_render *render, int paused);
int host_render_paused(const host_render *render);

/* Text currently typed into the ask box (window mode). NULL or "" shows the
 * empty input with its caret. */
void host_render_set_ask_text(host_render *render, const char *text);

/* Stage-space rect (480x360 units, top-left origin) of the pause/play control
 * drawn when draw_controls is on. Returns 1 when the control is drawn. */
int host_render_pause_rect(const host_render *render, double *x, double *y, double *w, double *h);

/* Stage-space rect of the ask box's submit button for this frame. Returns 1
 * when a question is pending. */
int host_render_question_submit_rect(const host_frame *frame, double *x, double *y, double *w,
                                     double *h);

/* The stage area of the last directly presented frame, for diagnostics and
 * tests. Returns 1 when there is no present path to read. */
int host_render_read_presented(host_render *render, uint8_t *rgba, int stride);

/* Human-readable backend name ("cpu", "d3d11 hardware (NVIDIA ...)"). */
const char *host_render_description(const host_render *render);

/* Start the GPU backend's device and shader pipeline creation in the
 * background so it overlaps payload extraction, project load and engine
 * startup. A no-op when the CPU renderer is used. */
void host_render_prefetch_gpu(void);

#endif

#ifndef HOST_GPU_H
#define HOST_GPU_H

#include <stddef.h>
#include <stdint.h>

#include "host_frame.h"
#include "host_project.h"
#include "host_render.h"

/* D3D11 compositing backend for the stage. Same contract as the software
 * renderer in host_render.c: it draws a host_frame into an RGBA buffer and
 * never simulates Scratch. host_render.c owns the dispatch; nothing outside
 * this directory includes D3D11 headers. */
typedef struct host_gpu host_gpu;

host_gpu *host_gpu_create(const host_project *project, const host_render_options *options,
                          char *err, size_t errlen);
void host_gpu_destroy(host_gpu *gpu);

/* Start creating the D3D11 device and shader pipelines on background threads
 * so the cost overlaps payload extraction, project load and engine startup.
 * host_gpu_create adopts the prepared device; calling this is optional. */
void host_gpu_prefetch(void);

/* Draw one frame. `rgba` receives the stage with `stride` bytes between rows
 * (0 means width*4). Passing NULL skips the readback entirely: the frame stays
 * on the GPU, ready for host_gpu_present. That is the whole point of the
 * present path — a 480x360 readback costs more than everything else in the
 * frame put together. */
int host_gpu_frame(host_gpu *gpu, const host_frame *frame, uint8_t *rgba, int stride, char *err,
                   size_t errlen);

/* Present the last frame to `hwnd` through a DXGI swapchain, with no readback
 * and no GDI blit. Returns 0 when the frame was presented, 1 when no swapchain
 * is attached (the caller must fall back to the readback path) and -1 on a
 * device error. */
/* `client_w`/`client_h` are the window's client area and `view_x`/`view_y` the
 * stage's top-left corner inside it: the stage is drawn into a viewport there,
 * with the rest of the client left black. `view_scale` is the integer zoom of
 * the stage; above 1 the stage renders to its own texture and a shader scales
 * it into the client, so the present stays on the GPU. */
int host_gpu_attach_window(host_gpu *gpu, void *hwnd, int client_w, int client_h, int view_x,
                           int view_y, double view_scale, char *err, size_t errlen);
int host_gpu_present(host_gpu *gpu);
int host_gpu_has_window(const host_gpu *gpu);

/* Copy the stage area of the last directly presented frame into `rgba`
 * (width*height*4, `stride` bytes apart). Diagnostics and tests: it is the
 * only way to see what the direct path actually put on the swap chain.
 * Returns 1 when there is no swap chain to read. */
int host_gpu_read_presented(host_gpu *gpu, uint8_t *rgba, int stride);

/* Target ids from the last frame, read back from the GPU on first call. */
const uint8_t *host_gpu_ids(host_gpu *gpu);

void host_gpu_reset_pen(host_gpu *gpu);
int host_gpu_pen_marks(const host_gpu *gpu);

int host_gpu_width(const host_gpu *gpu);
int host_gpu_height(const host_gpu *gpu);
int host_gpu_scale(const host_gpu *gpu);

/* "d3d11 hardware (NVIDIA ...)" or "d3d11 warp"; for the host's startup line. */
const char *host_gpu_description(const host_gpu *gpu);

#endif

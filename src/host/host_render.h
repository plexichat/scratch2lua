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

/* Render one frame. `rgba` must hold width*height*4 bytes and receives the
 * composited stage, top-left origin, straight alpha. Returns 0 on success and
 * -1 with a message naming the offending target/costume on a broken asset. */
int host_render_frame(host_render *render, const host_frame *frame, uint8_t *rgba,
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

/* Human-readable backend name ("cpu", "d3d11 hardware (NVIDIA ...)"). */
const char *host_render_description(const host_render *render);

#endif

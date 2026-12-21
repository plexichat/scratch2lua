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

int host_gpu_frame(host_gpu *gpu, const host_frame *frame, uint8_t *rgba, char *err,
                   size_t errlen);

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

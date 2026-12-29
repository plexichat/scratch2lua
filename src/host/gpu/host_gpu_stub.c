#include "host_gpu.h"

#include <stdio.h>

/* Non-Windows builds have no GPU compositor: the CPU renderer in host_render.c
 * is the reference and draws every frame. The contract is the same, with
 * host_gpu_create() returning NULL so host_render keeps its software path. */

struct host_gpu {
    int unused;
};

host_gpu *host_gpu_create(const host_project *project, const host_render_options *options,
                          char *err, size_t errlen)
{
    (void)project;
    (void)options;
    if (err != NULL && errlen > 0) {
        snprintf(err, errlen, "no GPU backend on this platform");
    }
    return NULL;
}

void host_gpu_destroy(host_gpu *gpu)
{
    (void)gpu;
}

void host_gpu_prefetch(void)
{
}

int host_gpu_frame(host_gpu *gpu, const host_frame *frame, uint8_t *rgba, int stride, char *err,
                   size_t errlen)
{
    (void)gpu;
    (void)frame;
    (void)rgba;
    (void)stride;
    if (err != NULL && errlen > 0) {
        snprintf(err, errlen, "no GPU backend on this platform");
    }
    return -1;
}

int host_gpu_attach_window(host_gpu *gpu, void *hwnd, int client_w, int client_h, int view_x,
                           int view_y, double view_scale, char *err, size_t errlen)
{
    (void)gpu;
    (void)hwnd;
    (void)client_w;
    (void)client_h;
    (void)view_x;
    (void)view_y;
    (void)view_scale;
    (void)err;
    (void)errlen;
    return 1;
}

int host_gpu_present(host_gpu *gpu)
{
    (void)gpu;
    return 1;
}

int host_gpu_has_window(const host_gpu *gpu)
{
    (void)gpu;
    return 0;
}

int host_gpu_read_presented(host_gpu *gpu, uint8_t *rgba, int stride)
{
    (void)gpu;
    (void)rgba;
    (void)stride;
    return 1;
}

const uint8_t *host_gpu_ids(host_gpu *gpu)
{
    (void)gpu;
    return NULL;
}

void host_gpu_reset_pen(host_gpu *gpu)
{
    (void)gpu;
}

int host_gpu_pen_marks(const host_gpu *gpu)
{
    (void)gpu;
    return 0;
}

int host_gpu_width(const host_gpu *gpu)
{
    (void)gpu;
    return 0;
}

int host_gpu_height(const host_gpu *gpu)
{
    (void)gpu;
    return 0;
}

int host_gpu_scale(const host_gpu *gpu)
{
    (void)gpu;
    return 1;
}

const char *host_gpu_description(const host_gpu *gpu)
{
    (void)gpu;
    return "cpu (no gpu backend)";
}

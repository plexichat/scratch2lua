#include "host_gpu_internal.h"

#include <stdio.h>

void gpu_pen_clear(host_gpu *gpu)
{
    float zero[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    ID3D11DeviceContext_ClearRenderTargetView(gpu->context, gpu->pen_rtv, zero);
    gpu->pen_marks = 0;
}

static int gpu_pen_span(host_gpu *gpu, double x1, double y1, double x2, double y2,
                        double width, unsigned color, double alpha, char *err, size_t errlen)
{
    /* Same model as pen_segment in host_render.c: the diameter 1/3 snap in
     * stage units, then the pen shader's coverage in stage units. */
    double snap = (width == 1.0 || width == 3.0) ? 0.5 : 0.0;
    double sx1 = (gpu->stage_w * 0.5 + x1 + snap) * (double)gpu->scale;
    double sy1 = (gpu->stage_h * 0.5 - y1 - snap) * (double)gpu->scale;
    double sx2 = (gpu->stage_w * 0.5 + x2 + snap) * (double)gpu->scale;
    double sy2 = (gpu->stage_h * 0.5 - y2 - snap) * (double)gpu->scale;
    /* Same capsule as pen_segment: the ink reaches diameter/2 + 0.5 stage
     * units from the centreline. */
    double reach = (width * 0.5 + 0.5) * (double)gpu->scale;
    double pad = reach + 0.5;
    double min_x = (sx1 < sx2 ? sx1 : sx2) - pad;
    double max_x = (sx1 > sx2 ? sx1 : sx2) + pad;
    double min_y = (sy1 < sy2 ? sy1 : sy2) - pad;
    double max_y = (sy1 > sy2 ? sy1 : sy2) + pad;
    if (max_x <= 0.0 || max_y <= 0.0 || min_x >= (double)gpu->width ||
        min_y >= (double)gpu->height) {
        return 0;
    }
    if (min_x < 0.0) min_x = 0.0;
    if (min_y < 0.0) min_y = 0.0;
    if (max_x > (double)gpu->width) max_x = (double)gpu->width;
    if (max_y > (double)gpu->height) max_y = (double)gpu->height;
    gpu_pen_instance *instance;
    if (gpu->pen_map != NULL && gpu->pen_map_count < gpu->pen_map_cap) {
        instance = &gpu->pen_map[gpu->pen_map_count++];
    } else {
        instance = gpu_draw_pen_reserve(gpu, err, errlen);
        if (instance == NULL) {
            return -1;
        }
    }
    instance->seg[0] = (float)sx1;
    instance->seg[1] = (float)sy1;
    instance->seg[2] = (float)sx2;
    instance->seg[3] = (float)sy2;
    instance->box[0] = (float)min_x;
    instance->box[1] = (float)min_y;
    instance->box[2] = (float)max_x;
    instance->box[3] = (float)max_y;
    instance->color[0] = gpu_color_lut[(color >> 16) & 0xFF];
    instance->color[1] = gpu_color_lut[(color >> 8) & 0xFF];
    instance->color[2] = gpu_color_lut[color & 0xFF];
    instance->color[3] = (float)alpha;
    /* The coverage reach in screen pixels. */
    instance->radius = (float)reach;
    gpu->pen_marks++;
    return 0;
}

static int gpu_pen_op(host_gpu *gpu, const host_frame *frame, const host_pen_op *op, char *err,
                      size_t errlen)
{
    switch (op->kind) {
    case HOST_PEN_CLEAR:
        gpu_pen_clear(gpu);
        break;
    case HOST_PEN_STAMP: {
        if (gpu_draw_pen_flush(gpu) != 0) {
            snprintf(err, errlen, "gpu: out of memory batching pen spans");
            return -1;
        }
        int index = op->target;
        if (index < 0 || index >= frame->target_count) {
            break;
        }
        host_target_state stamp = frame->targets[index];
        stamp.x = op->x1;
        stamp.y = op->y1;
        stamp.size = op->stamp_size;
        stamp.direction = op->direction;
        stamp.visible = 1;
        if (op->costume > 0) {
            stamp.costume = op->costume;
        }
        gpu_sprite_instance instance;
        ID3D11ShaderResourceView *srv = NULL;
        int rc = gpu_build_instance(gpu, &stamp, 0, &instance, &srv, err, errlen);
        if (rc < 0) {
            return -1;
        }
        if (rc > 0) {
            if (gpu_draw_sprite(gpu, &instance, srv) != 0 ||
                gpu_draw_flush(gpu, gpu->pen_rtv, NULL) != 0) {
                snprintf(err, errlen, "gpu: cannot draw a pen stamp");
                return -1;
            }
        }
        gpu->pen_marks++;
        break;
    }
    default:
        break;
    }
    return 0;
}

int gpu_apply_pen(host_gpu *gpu, const host_frame *frame, char *err, size_t errlen)
{
    if (frame->pen_cumulative) {
        gpu_pen_clear(gpu);
    }
    if (frame->pen_count > 0 && gpu_draw_pen_begin(gpu, frame->pen_count, err, errlen) != 0) {
        return -1;
    }
    for (int i = 0; i < frame->pen_count; i++) {
        const host_pen_op *op = &frame->pen[i];
        if (op->kind == HOST_PEN_LINE || op->kind == HOST_PEN_DOT) {
            double x2 = op->kind == HOST_PEN_DOT ? op->x1 : op->x2;
            double y2 = op->kind == HOST_PEN_DOT ? op->y1 : op->y2;
            if (gpu_pen_span(gpu, op->x1, op->y1, x2, y2, op->size, op->color, op->alpha, err,
                             errlen) != 0) {
                return -1;
            }
            continue;
        }
        if (gpu_pen_op(gpu, frame, op, err, errlen) != 0) {
            return -1;
        }
    }
    if (gpu_draw_pen_flush(gpu) != 0) {
        snprintf(err, errlen, "gpu: out of memory batching pen spans");
        return -1;
    }
    return 0;
}

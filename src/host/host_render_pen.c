#include "host_render_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Pen layer                                                                 */
/* ------------------------------------------------------------------------- */

void pen_segment(host_render *render, double x1, double y1, double x2, double y2,
                 unsigned color, double width, double alpha)
{
    /* scratch-render offsets pen lines of diameter 1 and 3 by half a stage
     * unit in x and y (PenSkin.drawLine, Scratch 2.0 compatibility); the y
     * flip turns the y offset negative on screen. */
    double snap = (width == 1.0 || width == 3.0) ? 0.5 : 0.0;
    double sx1 = (render->stage_w * 0.5 + x1 + snap) * render->scale;
    double sy1 = (render->stage_h * 0.5 - y1 - snap) * render->scale;
    double sx2 = (render->stage_w * 0.5 + x2 + snap) * render->scale;
    double sy2 = (render->stage_h * 0.5 - y2 - snap) * render->scale;
    /* The pen line shader's coverage, decoded: v_texCoord is half-scaled
     * (pen.vert maps the perpendicular span to +/-expandedRadius/2), so
     * sprite.frag's `distance(vec2(0.5), vec2(d, y)) * 2` is the plain
     * Euclidean distance to the segment with round caps, in stage units:
     *   cover = clamp((diameter+1)/2 - dist, 0, 1).
     * The ink reaches diameter/2 + 0.5 stage units from the centreline and
     * stops there - no extra half-pixel of ramp beyond it. */
    double radius = (width * 0.5 + 0.5) * render->scale;
    double reach = radius + 0.5; /* rasterisation slack for the bounding box */
    double dx = sx2 - sx1;
    double dy = sy2 - sy1;
    double length_sq = dx * dx + dy * dy;
    int bx0 = (int)floor((sx1 < sx2 ? sx1 : sx2) - reach);
    int bx1 = (int)ceil((sx1 > sx2 ? sx1 : sx2) + reach);
    int by0 = (int)floor((sy1 < sy2 ? sy1 : sy2) - reach);
    int by1 = (int)ceil((sy1 > sy2 ? sy1 : sy2) + reach);
    if (bx0 < 0) bx0 = 0;
    if (by0 < 0) by0 = 0;
    if (bx1 > render->width) bx1 = render->width;
    if (by1 > render->height) by1 = render->height;
    double cr = (double)((color >> 16) & 0xFF);
    double cg = (double)((color >> 8) & 0xFF);
    double cb = (double)(color & 0xFF);
    render->pen_has_ink = 1;
    for (int y = by0; y < by1; y++) {
        for (int x = bx0; x < bx1; x++) {
            double px = (double)x + 0.5;
            double py = (double)y + 0.5;
            double t = 0.0;
            if (length_sq > 0.0) {
                t = ((px - sx1) * dx + (py - sy1) * dy) / length_sq;
                t = clamp_d(t, 0.0, 1.0);
            }
            double cx = sx1 + dx * t;
            double cy = sy1 + dy * t;
            double dist = sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
            double cover = clamp_d(radius - dist, 0.0, 1.0);
            if (cover <= 0.0) {
                continue;
            }
            uint8_t *dst = render->pen + ((size_t)y * render->width + x) * 4;
            blend_pixel(dst, cr, cg, cb, cover * alpha);
        }
    }
}

void pen_clear(host_render *render)
{
    memset(render->pen, 0, (size_t)render->width * (size_t)render->height * 4);
    render->pen_mark_count = 0;
    render->pen_has_ink = 0;
}

void pen_record(host_render *render, const host_pen_op *op)
{
    if (render->pen_mark_count == render->pen_mark_cap) {
        int cap = render->pen_mark_cap > 0 ? render->pen_mark_cap * 2 : 256;
        pen_entry *grown = (pen_entry *)realloc(render->pen_marks, sizeof(pen_entry) * (size_t)cap);
        if (grown == NULL) {
            return;
        }
        render->pen_marks = grown;
        render->pen_mark_cap = cap;
    }
    pen_entry *entry = &render->pen_marks[render->pen_mark_count++];
    entry->x1 = (float)op->x1;
    entry->y1 = (float)op->y1;
    entry->x2 = (float)op->x2;
    entry->y2 = (float)op->y2;
    entry->color = op->color;
    entry->size = (float)op->size;
}

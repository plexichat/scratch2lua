#include "host_render_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_gdi.h"

/* ------------------------------------------------------------------------- */
/* Speech and think bubbles (Scratch 3.0 TextBubbleSkin geometry)            */
/* ------------------------------------------------------------------------- */

#define BUBBLE_MAX_CHARS 330
#define BUBBLE_TEXT_COLOR 0x575E75u

typedef struct bubble_draw {
    int bx, by;             /* pixel top-left of the bubble canvas */
    int bubble_w, bubble_h; /* pixels, including stroke and tail */
    int padded_w, padded_h; /* pixels, text area plus padding */
    int text_x;             /* pixel left edge of the text area */
    int text_w;             /* pixel max text width */
    int think;
    int on_right;
    render_text_lines lines;
} bubble_draw;

static int utf8_char_len(unsigned char c)
{
    if (c < 0x80) {
        return 1;
    }
    if ((c & 0xE0) == 0xC0) {
        return 2;
    }
    if ((c & 0xF0) == 0xE0) {
        return 3;
    }
    if ((c & 0xF8) == 0xF0) {
        return 4;
    }
    return 1;
}

static void truncate_utf8(const char *src, int max_units, char *dst, size_t dstlen)
{
    if (dst == NULL || dstlen == 0) {
        return;
    }
    if (src == NULL) {
        dst[0] = '\0';
        return;
    }
    size_t out = 0;
    int units = 0;
    const char *p = src;
    while (*p != '\0') {
        int len = utf8_char_len((unsigned char)*p);
        int complete = 1;
        for (int i = 1; i < len; i++) {
            if (p[i] == '\0') {
                complete = 0;
                break;
            }
        }
        if (!complete) {
            break;
        }
        int add = len == 4 ? 2 : 1;
        if (units + add > max_units) {
            break;
        }
        if (out + (size_t)len + 1 > dstlen) {
            break;
        }
        memcpy(dst + out, p, (size_t)len);
        out += (size_t)len;
        p += len;
        units += add;
    }
    dst[out] = '\0';
}

static int bubble_wrap(const char *text, int font_px, int max_text_w, render_text_lines *lines)
{
    render_wrap_text(text, font_px, 0, HOST_GDI_FAMILY_SANS, max_text_w, lines);
    host_gdi_measure_ctx ctx;
    host_gdi_measure_begin(&ctx, font_px, 0, HOST_GDI_FAMILY_SANS);
    int longest = 0;
    for (int i = 0; i < lines->count; i++) {
        int w = 0, h = 0;
        host_gdi_measure_text(&ctx, lines->lines[i], &w, &h);
        if (w > longest) {
            longest = w;
        }
    }
    host_gdi_measure_end(&ctx);
    return longest;
}

/* Bounds of the target's costume in screen pixels, rotated about its rotation
 * centre. Returns 0 when the costume size is unknown. */
static int target_bubble_bounds(host_render *render, const host_frame *frame, int index,
                                double *out_left, double *out_top, double *out_right,
                                double *out_bottom)
{
    const host_target_state *target = &frame->targets[index];
    if (target->def_index < 0 || target->def_index >= render->project->target_count) {
        return 0;
    }
    const host_target_def *def = &render->project->targets[target->def_index];
    int costume_index = target->costume - 1;
    if (costume_index < 0 || costume_index >= def->costume_count) {
        return 0;
    }
    const host_costume *costume = &def->costumes[costume_index];
    double lw = costume->w;
    double lh = costume->h;
    if (lw <= 0.0 || lh <= 0.0) {
        return 0;
    }
    double sf = target->size / 100.0;
    double sx = render->stage_w * 0.5 + target->x;
    double sy = render->stage_h * 0.5 - target->y;
    double direction = target->direction;
    if (direction > 180.0) {
        direction -= 360.0;
    } else if (direction < -180.0) {
        direction += 360.0;
    }
    int mirror = 0;
    double angle = 0.0;
    switch (def->rotation_style) {
    case 1:
        mirror = direction < 0.0;
        angle = 0.0;
        break;
    case 2:
        angle = 0.0;
        break;
    default:
        angle = (direction - 90.0) * 3.14159265358979323846 / 180.0;
        break;
    }
    double cx = costume->cx * sf;
    double cy = costume->cy * sf;
    double corners[4][2] = {
        {-cx, -cy},
        {lw * sf - cx, -cy},
        {lw * sf - cx, lh * sf - cy},
        {-cx, lh * sf - cy},
    };
    double cos_a = cos(angle);
    double sin_a = sin(angle);
    double min_x = 1e30, min_y = 1e30, max_x = -1e30, max_y = -1e30;
    for (int i = 0; i < 4; i++) {
        double px = corners[i][0];
        double py = corners[i][1];
        if (mirror) {
            px = -px;
        }
        double rx = px * cos_a - py * sin_a;
        double ry = px * sin_a + py * cos_a;
        double x = sx + rx;
        double y = sy + ry;
        if (x < min_x) min_x = x;
        if (x > max_x) max_x = x;
        if (y < min_y) min_y = y;
        if (y > max_y) max_y = y;
    }
    *out_left = min_x;
    *out_top = min_y;
    *out_right = max_x;
    *out_bottom = max_y;
    return 1;
}

#define BUBBLE_MAX_CIRCLES 3
#define BUBBLE_TAIL_BEZIER1 24
#define BUBBLE_TAIL_ARC 12
#define BUBBLE_TAIL_BEZIER2 32
#define BUBBLE_TAIL_CURVE_POINTS (1 + BUBBLE_TAIL_BEZIER1 + BUBBLE_TAIL_ARC + BUBBLE_TAIL_BEZIER2)
#define BUBBLE_TAIL_POLY_POINTS (BUBBLE_TAIL_CURVE_POINTS + 2)
#define BUBBLE_SS 8

typedef struct bubble_pt {
    double x, y;
} bubble_pt;

typedef struct bubble_shape {
    int has_rect;
    double rect_x0, rect_y0, rect_x1, rect_y1, rect_r;
    int circle_count;
    double circle_x[BUBBLE_MAX_CIRCLES];
    double circle_y[BUBBLE_MAX_CIRCLES];
    double circle_r[BUBBLE_MAX_CIRCLES];
    int poly_count;
    bubble_pt poly[BUBBLE_TAIL_POLY_POINTS];
    double poly_x0, poly_y0, poly_x1, poly_y1;
} bubble_shape;

static int bubble_rrect_contains(double x0, double y0, double x1, double y1, double radius,
                                 double px, double py)
{
    double max_r = (x1 - x0) * 0.5;
    if ((y1 - y0) * 0.5 < max_r) {
        max_r = (y1 - y0) * 0.5;
    }
    if (radius > max_r) {
        radius = max_r;
    }
    if (radius < 0.0) {
        radius = 0.0;
    }
    double dx = 0.0;
    if (px < x0 + radius) {
        dx = x0 + radius - px;
    } else if (px > x1 - radius) {
        dx = px - (x1 - radius);
    }
    double dy = 0.0;
    if (py < y0 + radius) {
        dy = y0 + radius - py;
    } else if (py > y1 - radius) {
        dy = py - (y1 - radius);
    }
    if (dx > 0.0 && dy > 0.0) {
        return dx * dx + dy * dy <= radius * radius;
    }
    if (dx > 0.0) {
        return dx <= radius;
    }
    if (dy > 0.0) {
        return dy <= radius;
    }
    return 1;
}

static int bubble_circle_contains(double cx, double cy, double radius, double px, double py)
{
    double dx = px - cx;
    double dy = py - cy;
    return dx * dx + dy * dy <= radius * radius;
}

static int bubble_point_in_poly(const bubble_pt *poly, int count, double px, double py)
{
    int inside = 0;
    for (int i = 0; i < count; i++) {
        const bubble_pt *a = &poly[i];
        const bubble_pt *b = &poly[(i + 1) % count];
        if ((a->y > py) != (b->y > py)) {
            double xint = a->x + (py - a->y) * (b->x - a->x) / (b->y - a->y);
            if (px < xint) {
                inside = !inside;
            }
        }
    }
    return inside;
}

static void bubble_shape_add_circle(bubble_shape *shape, double cx, double cy, double radius)
{
    if (shape->circle_count >= BUBBLE_MAX_CIRCLES) {
        return;
    }
    int i = shape->circle_count++;
    shape->circle_x[i] = cx;
    shape->circle_y[i] = cy;
    shape->circle_r[i] = radius;
}

static void bubble_shape_set_poly(bubble_shape *shape, const bubble_pt *pts, int count)
{
    shape->poly_count = count;
    double min_x = pts[0].x;
    double max_x = pts[0].x;
    double min_y = pts[0].y;
    double max_y = pts[0].y;
    for (int i = 0; i < count; i++) {
        shape->poly[i] = pts[i];
        if (pts[i].x < min_x) min_x = pts[i].x;
        if (pts[i].x > max_x) max_x = pts[i].x;
        if (pts[i].y < min_y) min_y = pts[i].y;
        if (pts[i].y > max_y) max_y = pts[i].y;
    }
    shape->poly_x0 = min_x;
    shape->poly_x1 = max_x;
    shape->poly_y0 = min_y;
    shape->poly_y1 = max_y;
}

static int bubble_shape_contains(const bubble_shape *shape, double px, double py)
{
    if (shape->has_rect &&
        bubble_rrect_contains(shape->rect_x0, shape->rect_y0, shape->rect_x1, shape->rect_y1,
                              shape->rect_r, px, py)) {
        return 1;
    }
    for (int i = 0; i < shape->circle_count; i++) {
        if (bubble_circle_contains(shape->circle_x[i], shape->circle_y[i], shape->circle_r[i],
                                   px, py)) {
            return 1;
        }
    }
    if (shape->poly_count > 0 && px >= shape->poly_x0 && px <= shape->poly_x1 &&
        py >= shape->poly_y0 && py <= shape->poly_y1 &&
        bubble_point_in_poly(shape->poly, shape->poly_count, px, py)) {
        return 1;
    }
    return 0;
}

static void bubble_cubic_append(bubble_pt *pts, int *count, double x0, double y0, double x1,
                                double y1, double x2, double y2, double x3, double y3, int segs)
{
    for (int i = 1; i <= segs; i++) {
        double t = (double)i / (double)segs;
        double mt = 1.0 - t;
        double a = mt * mt * mt;
        double b = 3.0 * mt * mt * t;
        double c = 3.0 * mt * t * t;
        double d = t * t * t;
        pts[*count].x = a * x0 + b * x1 + c * x2 + d * x3;
        pts[*count].y = a * y0 + b * y1 + c * y2 + d * y3;
        (*count)++;
    }
}

static void bubble_tail_curve(bubble_pt *pts)
{
    int n = 0;
    pts[n].x = 0.0;
    pts[n].y = 0.0;
    n++;
    bubble_cubic_append(pts, &n, 0.0, 0.0, 0.0, 4.0, 4.0, 8.0, 4.0, 10.0, BUBBLE_TAIL_BEZIER1);
    for (int i = 1; i <= BUBBLE_TAIL_ARC; i++) {
        double a = (3.14159265358979323846 * 0.5) * (double)i / (double)BUBBLE_TAIL_ARC;
        pts[n].x = 2.0 + 2.0 * cos(a);
        pts[n].y = 10.0 + 2.0 * sin(a);
        n++;
    }
    bubble_cubic_append(pts, &n, 2.0, 12.0, -1.0, 12.0, -11.0, 8.0, -16.0, 0.0,
                        BUBBLE_TAIL_BEZIER2);
}

static void bubble_offset_polyline(const bubble_pt *pts, int count, double dist, bubble_pt *out)
{
    for (int i = 0; i < count; i++) {
        double dx, dy;
        if (i == 0) {
            dx = pts[1].x - pts[0].x;
            dy = pts[1].y - pts[0].y;
        } else if (i == count - 1) {
            dx = pts[count - 1].x - pts[count - 2].x;
            dy = pts[count - 1].y - pts[count - 2].y;
        } else {
            dx = pts[i + 1].x - pts[i - 1].x;
            dy = pts[i + 1].y - pts[i - 1].y;
        }
        double len = sqrt(dx * dx + dy * dy);
        if (len < 1e-12) {
            out[i] = pts[i];
            continue;
        }
        double nx = dy / len;
        double ny = -dx / len;
        out[i].x = pts[i].x + nx * dist;
        out[i].y = pts[i].y + ny * dist;
    }
}

static void bubble_draw_shape(host_render *render, uint8_t *canvas, const bubble_draw *d)
{
    double scale = render->scale > 0.0 ? render->scale : 1.0;
    int W = render->width;
    int H = render->height;
    double bx = (double)d->bx;
    double by = (double)d->by;
    double pw = (double)d->padded_w;
    double ph = (double)d->padded_h;
    double s2 = 2.0 * scale;
    double s4 = 4.0 * scale;
    bubble_shape stroke;
    bubble_shape fill;
    memset(&stroke, 0, sizeof(stroke));
    memset(&fill, 0, sizeof(fill));
    stroke.has_rect = 1;
    stroke.rect_x0 = bx;
    stroke.rect_y0 = by;
    stroke.rect_x1 = bx + pw + s4;
    stroke.rect_y1 = by + ph + s4;
    stroke.rect_r = 18.0 * scale;
    fill.has_rect = 1;
    fill.rect_x0 = bx + s2;
    fill.rect_y0 = by + s2;
    fill.rect_x1 = bx + pw + s2;
    fill.rect_y1 = by + ph + s2;
    fill.rect_r = 16.0 * scale;
    if (d->think) {
        double ax = d->on_right ? bx + 34.0 * scale : bx + pw - 30.0 * scale;
        double ay = by + ph + s2;
        bubble_shape_add_circle(&stroke, ax, ay, 6.0 * scale);
        bubble_shape_add_circle(&fill, ax, ay, 4.0 * scale);
        double dx1 = d->on_right ? bx + 27.25 * scale : bx + pw - 23.25 * scale;
        double dy1 = by + ph + 9.25 * scale;
        bubble_shape_add_circle(&stroke, dx1, dy1, 4.25 * scale);
        bubble_shape_add_circle(&fill, dx1, dy1, 2.25 * scale);
        double dx2 = d->on_right ? bx + 19.5 * scale : bx + pw - 15.5 * scale;
        double dy2 = by + ph + 11.5 * scale;
        bubble_shape_add_circle(&stroke, dx2, dy2, 3.5 * scale);
        bubble_shape_add_circle(&fill, dx2, dy2, 1.5 * scale);
    } else {
        bubble_pt local_curve[BUBBLE_TAIL_CURVE_POINTS];
        bubble_pt curve[BUBBLE_TAIL_CURVE_POINTS];
        bubble_pt outer_curve[BUBBLE_TAIL_CURVE_POINTS];
        bubble_pt fill_poly[BUBBLE_TAIL_POLY_POINTS];
        bubble_pt stroke_poly[BUBBLE_TAIL_POLY_POINTS];
        bubble_tail_curve(local_curve);
        double origin_x = bx + pw - 14.0 * scale;
        double origin_y = by + ph + s2;
        double mirror_axis2 = 2.0 * bx + pw + s4;
        for (int i = 0; i < BUBBLE_TAIL_CURVE_POINTS; i++) {
            curve[i].x = origin_x + local_curve[i].x * scale;
            curve[i].y = origin_y + local_curve[i].y * scale;
        }
        bubble_offset_polyline(curve, BUBBLE_TAIL_CURVE_POINTS, s2, outer_curve);
        if (d->on_right) {
            for (int i = 0; i < BUBBLE_TAIL_CURVE_POINTS; i++) {
                curve[i].x = mirror_axis2 - curve[i].x;
                outer_curve[i].x = mirror_axis2 - outer_curve[i].x;
            }
        }
        double base_y = origin_y - s2;
        for (int i = 0; i < BUBBLE_TAIL_CURVE_POINTS; i++) {
            fill_poly[i] = curve[i];
            stroke_poly[i] = outer_curve[i];
        }
        fill_poly[BUBBLE_TAIL_CURVE_POINTS].x = curve[BUBBLE_TAIL_CURVE_POINTS - 1].x;
        fill_poly[BUBBLE_TAIL_CURVE_POINTS].y = base_y;
        fill_poly[BUBBLE_TAIL_CURVE_POINTS + 1].x = curve[0].x;
        fill_poly[BUBBLE_TAIL_CURVE_POINTS + 1].y = base_y;
        stroke_poly[BUBBLE_TAIL_CURVE_POINTS].x = outer_curve[BUBBLE_TAIL_CURVE_POINTS - 1].x;
        stroke_poly[BUBBLE_TAIL_CURVE_POINTS].y = base_y;
        stroke_poly[BUBBLE_TAIL_CURVE_POINTS + 1].x = outer_curve[0].x;
        stroke_poly[BUBBLE_TAIL_CURVE_POINTS + 1].y = base_y;
        bubble_shape_set_poly(&fill, fill_poly, BUBBLE_TAIL_POLY_POINTS);
        bubble_shape_set_poly(&stroke, stroke_poly, BUBBLE_TAIL_POLY_POINTS);
    }
    int x0 = d->bx;
    int y0 = d->by;
    int x1 = d->bx + d->bubble_w;
    int y1 = d->by + d->bubble_h;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > W) x1 = W;
    if (y1 > H) y1 = H;
    double inv_ss = 1.0 / (double)BUBBLE_SS;
    double inv_total = 1.0 / (double)(BUBBLE_SS * BUBBLE_SS);
    for (int y = y0; y < y1; y++) {
        uint8_t *row = canvas + (size_t)y * (size_t)W * 4;
        for (int x = x0; x < x1; x++) {
            double stroke_cov = 0.0;
            double fill_cov = 0.0;
            for (int sy = 0; sy < BUBBLE_SS; sy++) {
                double py = (double)y + ((double)sy + 0.5) * inv_ss;
                for (int sx = 0; sx < BUBBLE_SS; sx++) {
                    double px = (double)x + ((double)sx + 0.5) * inv_ss;
                    if (bubble_shape_contains(&stroke, px, py)) {
                        stroke_cov += 1.0;
                    }
                    if (bubble_shape_contains(&fill, px, py)) {
                        fill_cov += 1.0;
                    }
                }
            }
            uint8_t *dst = row + (size_t)x * 4;
            if (stroke_cov > 0.0) {
                blend_pixel(dst, 0.0, 0.0, 0.0, 0.15 * stroke_cov * inv_total);
            }
            if (fill_cov > 0.0) {
                blend_pixel(dst, 255.0, 255.0, 255.0, fill_cov * inv_total);
            }
        }
    }
}

/* Bubbles are drawn last, over the composited stage, exactly as Scratch does.
 * The GPU backend calls this on the read-back buffer so both paths share one
 * text rasteriser. */
void draw_bubbles(host_render *render, const host_frame *frame, uint8_t *canvas)
{
    if (render == NULL || frame == NULL || canvas == NULL || frame->targets == NULL ||
        frame->target_count <= 0) {
        return;
    }
    if (frame->target_count > render->bubble_right_cap) {
        int cap = render->bubble_right_cap > 0 ? render->bubble_right_cap : 16;
        while (cap < frame->target_count) {
            cap *= 2;
        }
        unsigned char *grown = (unsigned char *)realloc(render->bubble_right, (size_t)cap);
        if (grown != NULL) {
            for (int i = render->bubble_right_cap; i < cap; i++) {
                grown[i] = 1;
            }
            render->bubble_right = grown;
            render->bubble_right_cap = cap;
        }
    }
    double scale = render->scale > 0.0 ? render->scale : 1.0;
    int font_px = (int)lround(14.0 * scale);
    if (font_px < 1) {
        font_px = 1;
    }
    int max_text_w = (int)lround(170.0 * scale);
    if (max_text_w < 1) {
        max_text_w = 1;
    }
    int pad = (int)lround(10.0 * scale);
    int min_w = (int)lround(50.0 * scale);
    int line_h = (int)lround(16.0 * scale);
    int stroke = (int)lround(4.0 * scale);
    int tail = (int)lround(12.0 * scale);
    bubble_draw **draws = NULL;
    int draw_count = 0;
    int draw_cap = 0;
    double stage_w = render->stage_w > 0.0 ? render->stage_w : 480.0;
    double stage_h = render->stage_h > 0.0 ? render->stage_h : 360.0;
    for (int i = 0; i < frame->target_count; i++) {
        const host_target_state *target = &frame->targets[i];
        if (!target->visible || target->say == NULL || target->say[0] == '\0') {
            continue;
        }
        char text[BUBBLE_MAX_CHARS * 4 + 4];
        truncate_utf8(target->say, BUBBLE_MAX_CHARS, text, sizeof(text));
        bubble_draw *d = (bubble_draw *)calloc(1, sizeof(bubble_draw));
        if (d == NULL) {
            continue;
        }
        int longest = bubble_wrap(text, font_px, max_text_w, &d->lines);
        int line_count = d->lines.count > 0 ? d->lines.count : 1;
        d->padded_w = (longest > min_w ? longest : min_w) + 2 * pad;
        d->padded_h = line_h * line_count + 2 * pad;
        d->bubble_w = d->padded_w + stroke;
        d->bubble_h = d->padded_h + stroke + tail;
        d->think = target->say_think ? 1 : 0;
        double left = 0.0, top = 0.0, right = 0.0, bottom = 0.0;
        if (!target_bubble_bounds(render, frame, i, &left, &top, &right, &bottom)) {
            left = right = stage_w * 0.5 + target->x;
            top = bottom = stage_h * 0.5 - target->y;
        }
        double slice_bottom = bottom < top + 8.0 ? bottom : top + 8.0;
        double left_s = left - stage_w * 0.5;
        double right_s = right - stage_w * 0.5;
        double bottom_s = stage_h * 0.5 - slice_bottom;
        double bubble_w_stage = (double)d->bubble_w / scale;
        double bubble_h_stage = (double)d->bubble_h / scale;
        double stage_left = -stage_w * 0.5;
        double stage_right = stage_w * 0.5;
        double stage_top = stage_h * 0.5;
        int on_right = render->bubble_right != NULL ? (render->bubble_right[i] != 0) : 1;
        if (on_right && bubble_w_stage + right_s > stage_right &&
            (left_s - bubble_w_stage > stage_left)) {
            on_right = 0;
            if (render->bubble_right != NULL) {
                render->bubble_right[i] = 0;
            }
        } else if (!on_right && left_s - bubble_w_stage < stage_left &&
                   (bubble_w_stage + right_s < stage_right)) {
            on_right = 1;
            if (render->bubble_right != NULL) {
                render->bubble_right[i] = 1;
            }
        }
        double x_s = on_right ? right_s : left_s - bubble_w_stage;
        double max_x = stage_right - bubble_w_stage;
        if (max_x < stage_left) {
            max_x = stage_left;
        }
        if (x_s < stage_left) {
            x_s = stage_left;
        }
        if (x_s > max_x) {
            x_s = max_x;
        }
        double y_s = bottom_s + bubble_h_stage;
        if (y_s > stage_top) {
            y_s = stage_top;
        }
        d->on_right = on_right;
        d->bx = (int)lround((stage_w * 0.5 + x_s) * scale);
        d->by = (int)lround((stage_h * 0.5 - y_s) * scale);
        d->text_x = d->bx + (int)lround(12.0 * scale);
        d->text_w = d->padded_w - (int)lround(20.0 * scale);
        if (d->text_w < 1) {
            d->text_w = 1;
        }
        if (draw_count == draw_cap) {
            int cap = draw_cap > 0 ? draw_cap * 2 : 8;
            bubble_draw **grown = (bubble_draw **)realloc(draws, sizeof(bubble_draw *) * (size_t)cap);
            if (grown == NULL) {
                free(d);
                continue;
            }
            draws = grown;
            draw_cap = cap;
        }
        draws[draw_count++] = d;
    }
    for (int i = 0; i < draw_count; i++) {
        bubble_draw_shape(render, canvas, draws[i]);
    }
    host_gdi_surface surface;
    if (host_gdi_attach(&surface, canvas, render->width, render->height) == 0) {
        int ascent = host_gdi_ascent(font_px, 0, HOST_GDI_FAMILY_SANS);
        for (int i = 0; i < draw_count; i++) {
            bubble_draw *d = draws[i];
            for (int line = 0; line < d->lines.count; line++) {
                int baseline_y = d->by + (int)lround((24.6 + 16.0 * (double)line) * scale);
                host_gdi_text_line(&surface, d->text_x, baseline_y - ascent, d->text_w,
                                   d->lines.lines[line], font_px, BUBBLE_TEXT_COLOR, 0, 0,
                                   HOST_GDI_FAMILY_SANS);
            }
        }
        host_gdi_detach(&surface, canvas);
    }
    for (int i = 0; i < draw_count; i++) {
        free(draws[i]);
    }
    free(draws);
}

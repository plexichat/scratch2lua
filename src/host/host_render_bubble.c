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
    int text_x, text_y;     /* pixel top-left of the text area */
    int text_w;             /* pixel max text width */
    int line_h;             /* pixels */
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

static void truncate_utf8(const char *src, int max_chars, char *dst, size_t dstlen)
{
    if (dst == NULL || dstlen == 0) {
        return;
    }
    if (src == NULL) {
        dst[0] = '\0';
        return;
    }
    size_t out = 0;
    int chars = 0;
    const char *p = src;
    while (*p != '\0' && chars < max_chars) {
        int len = utf8_char_len((unsigned char)*p);
        if (out + (size_t)len + 1 >= dstlen) {
            break;
        }
        memcpy(dst + out, p, (size_t)len);
        out += (size_t)len;
        p += len;
        chars++;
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

static void bubble_draw_shape(host_render *render, uint8_t *canvas, const bubble_draw *d)
{
    double scale = render->scale;
    int W = render->width;
    int H = render->height;
    double bx = (double)d->bx;
    double by = (double)d->by;
    double pw = (double)d->padded_w;
    double ph = (double)d->padded_h;
    double s2 = 2.0 * scale;
    double s4 = 4.0 * scale;
    double corner = 16.0 * scale;
    double tail = 12.0 * scale;
    double outer_r = corner + s2;
    double inner_r = corner - s2;
    if (inner_r < 0.0) {
        inner_r = 0.0;
    }
    if (d->think) {
        double ax = d->on_right ? bx + 34.0 * scale : bx + pw - 30.0 * scale;
        double ay = by + ph + s2;
        fill_circle(canvas, W, H, ax, ay, 4.0 * scale + s2, 0x000000, 0.15);
        fill_circle(canvas, W, H, ax, ay, 4.0 * scale, 0xFFFFFF, 1.0);
        fill_round_rect(canvas, W, H, bx, by, bx + pw + s4, by + ph + s4, outer_r, 0x000000, 0.15);
        fill_round_rect(canvas, W, H, bx + s2, by + s2, bx + pw + s2, by + ph + s2, inner_r,
                        0xFFFFFF, 1.0);
        double dx1 = d->on_right ? bx + 27.25 * scale : bx + pw - 23.25 * scale;
        double dy1 = by + ph + 9.25 * scale;
        fill_circle(canvas, W, H, dx1, dy1, 2.25 * scale + s2, 0x000000, 0.15);
        fill_circle(canvas, W, H, dx1, dy1, 2.25 * scale, 0xFFFFFF, 1.0);
        double dx2 = d->on_right ? bx + 19.5 * scale : bx + pw - 15.5 * scale;
        double dy2 = by + ph + 11.5 * scale;
        fill_circle(canvas, W, H, dx2, dy2, 1.5 * scale + s2, 0x000000, 0.15);
        fill_circle(canvas, W, H, dx2, dy2, 1.5 * scale, 0xFFFFFF, 1.0);
        return;
    }
    double base_y = by + ph + s2;
    double tip_y = by + ph + 14.0 * scale;
    double outer_tip_y = by + ph + 16.0 * scale;
    if (d->on_right) {
        fill_triangle(canvas, W, H, bx + 16.0 * scale, base_y, bx + 36.0 * scale, base_y,
                      bx + 13.0 * scale, outer_tip_y, 0x000000, 0.15);
        fill_triangle(canvas, W, H, bx + 18.0 * scale, base_y, bx + 34.0 * scale, base_y,
                      bx + 15.0 * scale, tip_y, 0xFFFFFF, 1.0);
    } else {
        fill_triangle(canvas, W, H, bx + pw - 32.0 * scale, base_y, bx + pw - 12.0 * scale, base_y,
                      bx + pw - 9.0 * scale, outer_tip_y, 0x000000, 0.15);
        fill_triangle(canvas, W, H, bx + pw - 30.0 * scale, base_y, bx + pw - 14.0 * scale, base_y,
                      bx + pw - 11.0 * scale, tip_y, 0xFFFFFF, 1.0);
    }
    fill_round_rect(canvas, W, H, bx, by, bx + pw + s4, by + ph + s4, outer_r, 0x000000, 0.15);
    fill_round_rect(canvas, W, H, bx + s2, by + s2, bx + pw + s2, by + ph + s2, inner_r, 0xFFFFFF,
                    1.0);
    (void)tail;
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
        d->line_h = line_h;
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
        d->text_y = d->by + (int)lround(12.0 * scale);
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
        for (int i = 0; i < draw_count; i++) {
            bubble_draw *d = draws[i];
            for (int line = 0; line < d->lines.count; line++) {
                host_gdi_text_line(&surface, d->text_x, d->text_y + line * d->line_h, d->text_w,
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

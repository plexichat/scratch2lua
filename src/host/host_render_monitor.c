#include "host_render_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_gdi.h"

/* ------------------------------------------------------------------------- */
/* Scratch 3.0 on-stage monitors                                             */
/* ------------------------------------------------------------------------- */

#define MON_COLOR_PRIMARY 0xE5F0FFu
#define MON_COLOR_WHITE 0xFFFFFFu
#define MON_COLOR_TEXT 0x575E75u
#define MON_COLOR_SLIDER 0xEEEFEFu
#define MON_COLOR_SLIDER_FILL 0x0075FFu
#define MON_COLOR_THUMB 0x0075FFu

typedef struct monitor_layout {
    const host_monitor *monitor;
    int mode; /* 0 default, 1 large, 2 slider, 3 list */
    double x, y, w, h; /* stage units */
    double font_size;  /* stage units */
    double line_h;     /* stage units */
    double label_w, value_w;
    double value_box_w, value_box_h;
    double header_h, footer_h, row_h;
    double index_col_w;
    unsigned color;
} monitor_layout;

typedef struct placed_rect {
    double x, y, w, h;
} placed_rect;

static unsigned monitor_color(int category)
{
    switch (category) {
    case HOST_MONITOR_DATA:
        return 0xFF8C1A;
    case HOST_MONITOR_LIST:
        return 0xFF661A;
    case HOST_MONITOR_MOTION:
        return 0x4C97FF;
    case HOST_MONITOR_LOOKS:
        return 0x9966FF;
    case HOST_MONITOR_SOUND:
        return 0xCF63CF;
    case HOST_MONITOR_SENSING:
        return 0x5CB1D6;
    default:
        return 0x0FBD8C;
    }
}

static int monitor_mode(const host_monitor *m)
{
    const char *mode = m->mode;
    if (mode != NULL) {
        if (strcmp(mode, "large") == 0) {
            return 1;
        }
        if (strcmp(mode, "slider") == 0) {
            return 2;
        }
        if (strcmp(mode, "list") == 0) {
            return 3;
        }
        if (strcmp(mode, "default") == 0) {
            return 0;
        }
    }
    if (m->opcode != NULL && strcmp(m->opcode, "data_listcontents") == 0) {
        return 3;
    }
    return 0;
}

static void monitor_measure(const host_monitor *m, int mode, double scale, monitor_layout *out)
{
    memset(out, 0, sizeof(*out));
    out->monitor = m;
    out->mode = mode;
    out->color = monitor_color(m->category);
    const char *label = m->label != NULL ? m->label : "";
    const char *value = m->value != NULL ? m->value : "";
    double font_size = mode == 1 ? 16.0 : 12.0;
    out->font_size = font_size;
    int font_px = (int)lround(font_size * scale);
    if (font_px < 1) {
        font_px = 1;
    }
    int w = 0, h = 0;
    host_gdi_measure_line("Ag", font_px, 0, HOST_GDI_FAMILY_SANS, &w, &h);
    out->line_h = (h > 0 ? (double)h : (double)font_px + 2.0) / scale;
    if (mode == 1) {
        int vw = 0, vh = 0;
        host_gdi_measure_line(value, font_px, 0, HOST_GDI_FAMILY_SANS, &vw, &vh);
        out->value_w = (double)vw / scale;
        out->value_box_w = out->value_w + 8.0;
        if (out->value_box_w < 48.0) {
            out->value_box_w = 48.0;
        }
        out->value_box_h = out->line_h + 3.2;
        if (out->value_box_h < 22.4) {
            out->value_box_h = 22.4;
        }
        out->w = out->value_box_w + 2.0;
        out->h = out->value_box_h + 2.0;
    } else if (mode == 3) {
        out->w = m->width > 0.0 ? m->width : 110.0;
        out->h = m->height > 0.0 ? m->height : 200.0;
        out->header_h = out->line_h + 6.0 + 1.0;
        out->footer_h = out->line_h + 6.0;
        out->row_h = 24.0;
        out->value_box_h = 22.0;
        if (out->h < out->header_h + out->footer_h + out->row_h) {
            out->h = out->header_h + out->footer_h + out->row_h;
        }
        char num[32];
        int count = m->item_count > 0 ? m->item_count : 1;
        snprintf(num, sizeof(num), "%d", count);
        int iw = 0, ih = 0;
        host_gdi_measure_line(num, font_px, 1, HOST_GDI_FAMILY_SANS, &iw, &ih);
        out->index_col_w = (double)iw / scale + 6.0;
    } else {
        int lw = 0, lh = 0, vw = 0, vh = 0;
        host_gdi_measure_line(label, font_px, 1, HOST_GDI_FAMILY_SANS, &lw, &lh);
        host_gdi_measure_line(value, font_px, 0, HOST_GDI_FAMILY_SANS, &vw, &vh);
        out->label_w = (double)lw / scale;
        out->value_w = (double)vw / scale;
        out->value_box_w = out->value_w + 4.0;
        if (out->value_box_w < 40.0) {
            out->value_box_w = 40.0;
        }
        out->value_box_h = out->line_h;
        out->w = out->label_w + 10.0 + out->value_box_w + 10.0 + 6.0 + 2.0;
        out->h = out->line_h + 6.0 + 2.0;
        if (mode == 2) {
            out->h += 16.0;
        }
    }
}

static int rects_intersect(double ax0, double ay0, double ax1, double ay1, double bx0, double by0,
                           double bx1, double by1)
{
    return ax0 < bx1 && bx0 < ax1 && ay0 < by1 && by0 < ay1;
}

/* Scratch's monitor auto-placement: try the top-left corner and the ends of
 * already placed monitors (rounded to a 50px tab width in x), keeping a 5px
 * gap and staying inside the 400x300 layout screen Scratch uses. */
static void auto_place(const placed_rect *placed, int placed_count, double w, double h,
                       double *out_x, double *out_y)
{
    const double PADDING = 5.0;
    const double SCREEN_WIDTH = 400.0;
    const double SCREEN_HEIGHT = 300.0;
    const double EDGE_BUFFER = 40.0;
    double xs[64], ys[64];
    int nx = 0, ny = 0;
    xs[nx++] = 0.0;
    ys[ny++] = 0.0;
    for (int i = 0; i < placed_count; i++) {
        double ex = ceil((placed[i].x + placed[i].w) / 50.0) * 50.0;
        double ey = ceil(placed[i].y + placed[i].h);
        int found = 0;
        for (int k = 0; k < nx; k++) {
            if (xs[k] == ex) {
                found = 1;
                break;
            }
        }
        if (!found && nx < 64) {
            xs[nx++] = ex;
        }
        found = 0;
        for (int k = 0; k < ny; k++) {
            if (ys[k] == ey) {
                found = 1;
                break;
            }
        }
        if (!found && ny < 64) {
            ys[ny++] = ey;
        }
    }
    for (int i = 1; i < nx; i++) {
        double v = xs[i];
        int j = i - 1;
        while (j >= 0 && xs[j] > v) {
            xs[j + 1] = xs[j];
            j--;
        }
        xs[j + 1] = v;
    }
    for (int i = 1; i < ny; i++) {
        double v = ys[i];
        int j = i - 1;
        while (j >= 0 && ys[j] > v) {
            ys[j + 1] = ys[j];
            j--;
        }
        ys[j + 1] = v;
    }
    int have_plan_b = 0;
    double plan_bx = 0.0, plan_by = 0.0;
    for (int i = 0; i < nx; i++) {
        for (int j = 0; j < ny; j++) {
            double x = xs[i], y = ys[j];
            double rx0 = x, ry0 = y;
            double rx1 = x + w + 2.0 * PADDING;
            double ry1 = y + h + 2.0 * PADDING;
            int hit = 0;
            for (int k = 0; k < placed_count; k++) {
                if (rects_intersect(rx0, ry0, rx1, ry1, placed[k].x, placed[k].y,
                                    placed[k].x + placed[k].w, placed[k].y + placed[k].h)) {
                    hit = 1;
                    break;
                }
            }
            if (hit) {
                continue;
            }
            if (rx1 > SCREEN_WIDTH || ry1 > SCREEN_HEIGHT) {
                if (!have_plan_b && !(x + PADDING + EDGE_BUFFER > SCREEN_WIDTH ||
                                      y + PADDING + EDGE_BUFFER > SCREEN_HEIGHT)) {
                    have_plan_b = 1;
                    plan_bx = x + PADDING;
                    plan_by = y + PADDING;
                }
                continue;
            }
            *out_x = x + PADDING;
            *out_y = y + PADDING;
            return;
        }
    }
    if (have_plan_b) {
        *out_x = plan_bx;
        *out_y = plan_by;
        return;
    }
    double fy = PADDING;
    for (int k = 0; k < placed_count; k++) {
        double bottom = placed[k].y + placed[k].h + PADDING;
        if (bottom > fy) {
            fy = bottom;
        }
    }
    *out_x = PADDING;
    *out_y = fy;
}

static void mon_box(uint8_t *rgba, int w, int h, double x0, double y0, double x1, double y1,
                    double radius, double border, unsigned fill, double fill_alpha)
{
    if (border > 0.0) {
        fill_round_rect(rgba, w, h, x0, y0, x1, y1, radius, 0x000000, 0.15);
        fill_round_rect(rgba, w, h, x0 + border, y0 + border, x1 - border, y1 - border,
                        radius > border ? radius - border : 0.0, fill, fill_alpha);
    } else {
        fill_round_rect(rgba, w, h, x0, y0, x1, y1, radius, fill, fill_alpha);
    }
}

/* White list footer with square top corners and rounded bottom corners. Drawn
 * after the rows so it clips a partially visible last row, as Scratch's
 * virtualized list does. */
static void mon_list_footer(uint8_t *rgba, int w, int h, double x0, double x1, double y1,
                            double footer_h, double inner_r)
{
    fill_round_rect(rgba, w, h, x0, y1 - footer_h, x1, y1, inner_r, MON_COLOR_WHITE, 1.0);
    if (footer_h > inner_r) {
        fill_round_rect(rgba, w, h, x0, y1 - footer_h, x1, y1 - inner_r, 0.0, MON_COLOR_WHITE, 1.0);
    }
}

static int mon_text(host_gdi_surface *surface, int x, int y, int max_width, const char *text,
                    int px, unsigned color, int bold, int align)
{
    return host_gdi_text_line(surface, x, y, max_width, text, px, color, bold, align,
                              HOST_GDI_FAMILY_SANS);
}

static void monitor_draw_shapes(host_render *render, uint8_t *canvas, const monitor_layout *l)
{
    double scale = render->scale;
    int W = render->width;
    int H = render->height;
    double x = l->x * scale;
    double y = l->y * scale;
    double w = l->w * scale;
    double h = l->h * scale;
    double border = 1.0 * scale;
    double radius = 4.0 * scale;
    double pad = 3.0 * scale;
    double margin = 5.0 * scale;
    double line_h = l->line_h * scale;
    const host_monitor *m = l->monitor;
    if (l->mode == 1) {
        mon_box(canvas, W, H, x, y, x + w, y + h, radius, border, l->color, 1.0);
        return;
    }
    if (l->mode == 3) {
        mon_box(canvas, W, H, x, y, x + w, y + h, radius, border, MON_COLOR_PRIMARY, 1.0);
        double x0 = x + border;
        double y0 = y + border;
        double x1 = x + w - border;
        double y1 = y + h - border;
        double header_h = l->header_h * scale;
        double footer_h = l->footer_h * scale;
        double inner_r = radius > border ? radius - border : 0.0;
        fill_round_rect(canvas, W, H, x0, y0, x1, y0 + header_h, inner_r, MON_COLOR_WHITE, 1.0);
        if (header_h > inner_r) {
            fill_round_rect(canvas, W, H, x0, y0 + inner_r, x1, y0 + header_h, 0.0, MON_COLOR_WHITE,
                            1.0);
        }
        fill_round_rect(canvas, W, H, x0, y0 + header_h - border, x1, y0 + header_h, 0.0, 0x000000,
                        0.15);
        double body_top = y0 + header_h;
        double body_bottom = y1 - footer_h;
        double row_h = l->row_h * scale;
        double box_h = l->value_box_h * scale;
        double inner_w_stage = l->w - 2.0;
        double box_x_stage = 2.0 + l->index_col_w + 3.0;
        double box_w_stage = inner_w_stage - box_x_stage - 2.0 - 3.0;
        if (box_w_stage < 1.0) {
            box_w_stage = 1.0;
        }
        for (int i = 0; i < m->item_count; i++) {
            double row_y = body_top + i * row_h;
            if (row_y >= body_bottom) {
                break;
            }
            double box_x = x0 + box_x_stage * scale;
            double box_w = box_w_stage * scale;
            double box_y = row_y + 1.0 * scale;
            mon_box(canvas, W, H, box_x, box_y, box_x + box_w, box_y + box_h, radius, border,
                    l->color, 1.0);
        }
        mon_list_footer(canvas, W, H, x0, x1, y1, footer_h, inner_r);
        return;
    }
    mon_box(canvas, W, H, x, y, x + w, y + h, radius, border, MON_COLOR_PRIMARY, 1.0);
    double cx = x + border + pad;
    double cy = y + border + pad;
    double vbx = cx + (l->label_w + 15.0) * scale;
    double vbw = l->value_box_w * scale;
    double vbh = l->value_box_h * scale;
    fill_round_rect(canvas, W, H, vbx, cy, vbx + vbw, cy + vbh, radius, l->color, 1.0);
    if (l->mode == 2) {
        double track_x = x + border + pad;
        double track_w = w - 2.0 * (border + pad);
        double track_h = 4.0 * scale;
        double track_y = cy + line_h + 6.0 * scale;
        fill_round_rect(canvas, W, H, track_x, track_y, track_x + track_w, track_y + track_h,
                        2.0 * scale, MON_COLOR_SLIDER, 1.0);
        double min = m->slider_min;
        double max = m->slider_max;
        double value = m->value != NULL ? strtod(m->value, NULL) : 0.0;
        double t = 0.0;
        if (max > min) {
            t = (value - min) / (max - min);
            if (t < 0.0) t = 0.0;
            if (t > 1.0) t = 1.0;
        }
        double thumb_r = 6.0 * scale;
        double thumb_x = track_x + thumb_r + t * (track_w - 2.0 * thumb_r);
        double thumb_y = track_y + track_h * 0.5;
        fill_round_rect(canvas, W, H, track_x, track_y, thumb_x, track_y + track_h, 2.0 * scale,
                        MON_COLOR_SLIDER_FILL, 1.0);
        fill_circle(canvas, W, H, thumb_x, thumb_y, thumb_r, MON_COLOR_THUMB, 1.0);
    }
    (void)margin;
}

static void monitor_draw_text(host_gdi_surface *surface, host_render *render,
                              const monitor_layout *l)
{
    double scale = render->scale;
    int font_px = (int)lround(l->font_size * scale);
    if (font_px < 1) {
        font_px = 1;
    }
    double x = l->x * scale;
    double y = l->y * scale;
    double w = l->w * scale;
    double h = l->h * scale;
    double border = 1.0 * scale;
    double radius = 4.0 * scale;
    double pad = 3.0 * scale;
    double margin = 5.0 * scale;
    double line_h = l->line_h * scale;
    const host_monitor *m = l->monitor;
    const char *label = m->label != NULL ? m->label : "";
    const char *value = m->value != NULL ? m->value : "";
    if (l->mode == 1) {
        double ix = x + border;
        double iy = y + border;
        double iw = w - 2.0 * border;
        double ih = h - 2.0 * border;
        int ty = (int)lround(iy + (ih - line_h) * 0.5);
        mon_text(surface, (int)lround(ix), ty, (int)lround(iw), value, font_px, MON_COLOR_WHITE,
                 0, 1);
        return;
    }
    if (l->mode == 3) {
        double x0 = x + border;
        double y0 = y + border;
        double x1 = x + w - border;
        double y1 = y + h - border;
        double header_h = l->header_h * scale;
        double footer_h = l->footer_h * scale;
        int hy = (int)lround(y0 + (header_h - border - line_h) * 0.5);
        mon_text(surface, (int)lround(x0 + 3.0 * scale), hy,
                 (int)lround((x1 - x0) - 6.0 * scale), label, font_px, MON_COLOR_TEXT, 1, 1);
        double body_top = y0 + header_h;
        double body_bottom = y1 - footer_h;
        double row_h = l->row_h * scale;
        double box_h = l->value_box_h * scale;
        double inner_w_stage = l->w - 2.0;
        double box_x_stage = 2.0 + l->index_col_w + 3.0;
        double box_w_stage = inner_w_stage - box_x_stage - 2.0 - 3.0;
        if (box_w_stage < 1.0) {
            box_w_stage = 1.0;
        }
        if (m->item_count <= 0) {
            int ey = (int)lround(body_top + 7.0 * scale);
            mon_text(surface, (int)lround(x0), ey, (int)lround(x1 - x0), "(empty)", font_px,
                     MON_COLOR_TEXT, 0, 1);
        } else {
            for (int i = 0; i < m->item_count; i++) {
                double row_y = body_top + i * row_h;
                if (row_y >= body_bottom) {
                    break;
                }
                char index[32];
                snprintf(index, sizeof(index), "%d", i + 1);
                int iy = (int)lround(row_y + (row_h - line_h) * 0.5);
                mon_text(surface, (int)lround(x0 + 2.0 * scale + 3.0 * scale), iy,
                         (int)lround((l->index_col_w - 6.0) * scale), index, font_px,
                         MON_COLOR_TEXT, 1, 2);
                double box_x = x0 + box_x_stage * scale;
                double box_w = box_w_stage * scale;
                double box_y = row_y + 1.0 * scale;
                const char *item = (m->items != NULL && i < m->item_count && m->items[i] != NULL)
                                       ? m->items[i]
                                       : "";
                int ty = (int)lround(box_y + (box_h - line_h) * 0.5);
                mon_text(surface, (int)lround(box_x + 6.0 * scale), ty,
                         (int)lround(box_w - 12.0 * scale), item, font_px, MON_COLOR_WHITE, 0, 0);
            }
        }
        double inner_r = radius > border ? radius - border : 0.0;
        mon_list_footer(surface->bits, surface->width, surface->height, x0, x1, y1, footer_h,
                        inner_r);
        int fy = (int)lround(y1 - footer_h + (footer_h - line_h) * 0.5);
        double fw = x1 - x0;
        double side = 16.0 * scale;
        mon_text(surface, (int)lround(x0 + 3.0 * scale), fy, (int)lround(side), "+", font_px,
                 MON_COLOR_TEXT, 1, 0);
        char length[64];
        snprintf(length, sizeof(length), "length %d", m->item_count);
        mon_text(surface, (int)lround(x0 + 3.0 * scale + side), fy,
                 (int)lround(fw - 6.0 * scale - 2.0 * side), length, font_px, MON_COLOR_TEXT, 1,
                 1);
        mon_text(surface, (int)lround(x1 - 3.0 * scale - side), fy, (int)lround(side), "=",
                 font_px, MON_COLOR_TEXT, 1, 2);
        return;
    }
    double cx = x + border + pad;
    double cy = y + border + pad;
    int ly = (int)lround(cy);
    mon_text(surface, (int)lround(cx + margin), ly,
             (int)lround(l->label_w * scale + 2.0 * scale), label, font_px, MON_COLOR_TEXT, 1, 0);
    double vbx = cx + (l->label_w + 15.0) * scale;
    double vbw = l->value_box_w * scale;
    double vbh = l->value_box_h * scale;
    int vy = (int)lround(cy + (vbh - line_h) * 0.5);
    mon_text(surface, (int)lround(vbx + 2.0 * scale), vy, (int)lround(vbw - 4.0 * scale), value,
             font_px, MON_COLOR_WHITE, 0, 1);
}

void draw_monitors(host_render *render, const host_frame *frame, uint8_t *canvas)
{
    if (render == NULL || frame == NULL || canvas == NULL || frame->monitors == NULL ||
        frame->monitor_count <= 0) {
        return;
    }
    int count = frame->monitor_count;
    monitor_layout *layouts = (monitor_layout *)calloc((size_t)count, sizeof(monitor_layout));
    placed_rect *placed = (placed_rect *)calloc((size_t)count, sizeof(placed_rect));
    if (layouts == NULL || placed == NULL) {
        free(layouts);
        free(placed);
        return;
    }
    int placed_count = 0;
    int layout_count = 0;
    for (int i = 0; i < count; i++) {
        const host_monitor *m = &frame->monitors[i];
        if (!m->visible) {
            continue;
        }
        monitor_layout *l = &layouts[layout_count];
        monitor_measure(m, monitor_mode(m), render->scale, l);
        if (m->has_position && isfinite(m->x) && isfinite(m->y)) {
            l->x = m->x;
            l->y = m->y;
        } else {
            auto_place(placed, placed_count, l->w, l->h, &l->x, &l->y);
        }
        placed[placed_count].x = l->x;
        placed[placed_count].y = l->y;
        placed[placed_count].w = l->w;
        placed[placed_count].h = l->h;
        placed_count++;
        layout_count++;
    }
    for (int i = 0; i < layout_count; i++) {
        monitor_draw_shapes(render, canvas, &layouts[i]);
    }
    host_gdi_surface surface;
    if (host_gdi_attach(&surface, canvas, render->width, render->height) == 0) {
        for (int i = 0; i < layout_count; i++) {
            monitor_draw_text(&surface, render, &layouts[i]);
        }
        host_gdi_detach(&surface, canvas);
    }
    free(layouts);
    free(placed);
}

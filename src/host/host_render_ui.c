#include "host_render_internal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_gdi.h"

/* ------------------------------------------------------------------------- */
/* Shared Scratch stage-overlay drawing                                      */
/* ------------------------------------------------------------------------- */

#define UI_COLOR_PRIMARY 0xE5F0FFu
#define UI_COLOR_WHITE 0xFFFFFFu
#define UI_COLOR_TEXT 0x575E75u
#define UI_COLOR_LOOKS 0x855CD6u
#define UI_COLOR_PAUSE 0xFFAE00u

static void lines_push(render_text_lines *out, const char *line)
{
    if (out->count >= RENDER_TEXT_MAX_LINES) {
        return;
    }
    snprintf(out->lines[out->count], RENDER_TEXT_LINE_LEN, "%s", line != NULL ? line : "");
    out->count++;
}

static void copy_line(char *dst, size_t dstlen, const char *src)
{
    size_t n = src != NULL ? strlen(src) : 0;
    if (n >= dstlen) {
        n = dstlen - 1;
    }
    if (n > 0) {
        memcpy(dst, src, n);
    }
    dst[n] = '\0';
}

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

/* Greedy word wrap with explicit newlines and codepoint breaking for a word
 * wider than the line, matching Scratch's text wrapper closely enough for
 * bubbles and the ask prompt. */
void render_wrap_text(const char *text, int px, int bold, int family, int max_width,
                      render_text_lines *out)
{
    out->count = 0;
    if (text == NULL || text[0] == '\0' || max_width <= 0) {
        return;
    }
    host_gdi_measure_ctx ctx;
    host_gdi_measure_begin(&ctx, px, bold, family);
    char line[RENDER_TEXT_LINE_LEN];
    line[0] = '\0';
    int line_len = 0;
    const char *p = text;
    while (1) {
        const char *para_end = p;
        while (*para_end != '\0' && *para_end != '\n') {
            para_end++;
        }
        int para_empty = (para_end == p);
        if (para_empty) {
            if (line_len > 0) {
                lines_push(out, line);
                line[0] = '\0';
                line_len = 0;
            }
            if (*para_end != '\0' || out->count == 0) {
                lines_push(out, "");
            }
        } else {
            const char *q = p;
            while (q < para_end) {
                while (q < para_end && (*q == ' ' || *q == '\t' || *q == '\r')) {
                    q++;
                }
                if (q >= para_end) {
                    break;
                }
                const char *word_start = q;
                while (q < para_end && *q != ' ' && *q != '\t' && *q != '\r') {
                    q++;
                }
                int word_len = (int)(q - word_start);
                char candidate[RENDER_TEXT_LINE_LEN * 2];
                int w = 0, h = 0;
                if (word_len < RENDER_TEXT_LINE_LEN &&
                    line_len + 1 + word_len < RENDER_TEXT_LINE_LEN) {
                    if (line_len > 0) {
                        snprintf(candidate, sizeof(candidate), "%s %.*s", line, word_len,
                                 word_start);
                    } else {
                        snprintf(candidate, sizeof(candidate), "%.*s", word_len, word_start);
                    }
                    host_gdi_measure_text(&ctx, candidate, &w, &h);
                    if (w <= max_width) {
                        copy_line(line, sizeof(line), candidate);
                        line_len = (int)strlen(line);
                        continue;
                    }
                }
                if (line_len > 0) {
                    lines_push(out, line);
                    line[0] = '\0';
                    line_len = 0;
                    if (word_len < RENDER_TEXT_LINE_LEN) {
                        snprintf(candidate, sizeof(candidate), "%.*s", word_len, word_start);
                        host_gdi_measure_text(&ctx, candidate, &w, &h);
                        if (w <= max_width) {
                            copy_line(line, sizeof(line), candidate);
                            line_len = (int)strlen(line);
                            continue;
                        }
                    }
                }
                const char *c = word_start;
                while (c < q) {
                    int clen = utf8_char_len((unsigned char)*c);
                    if (c + clen > q) {
                        clen = (int)(q - c);
                    }
                    char next[RENDER_TEXT_LINE_LEN * 2];
                    if (line_len > 0) {
                        snprintf(next, sizeof(next), "%s%.*s", line, clen, c);
                    } else {
                        snprintf(next, sizeof(next), "%.*s", clen, c);
                    }
                    host_gdi_measure_text(&ctx, next, &w, &h);
                    if (line_len > 0 &&
                        (w > max_width || line_len + clen >= RENDER_TEXT_LINE_LEN)) {
                        lines_push(out, line);
                        line[0] = '\0';
                        line_len = 0;
                        snprintf(line, sizeof(line), "%.*s", clen, c);
                        line_len = (int)strlen(line);
                    } else {
                        copy_line(line, sizeof(line), next);
                        line_len = (int)strlen(line);
                    }
                    c += clen;
                }
            }
            if (line_len > 0) {
                lines_push(out, line);
                line[0] = '\0';
                line_len = 0;
            }
        }
        if (*para_end == '\0') {
            break;
        }
        p = para_end + 1;
    }
    if (out->count == 0) {
        lines_push(out, "");
    }
    host_gdi_measure_end(&ctx);
}

/* Border + fill for a rounded Scratch panel. The border is the same 15% black
 * Scratch uses for monitor, ask-box and input outlines. */
static void ui_box(uint8_t *rgba, int w, int h, double x0, double y0, double x1, double y1,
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

static int ui_text(host_gdi_surface *surface, int x, int y, int max_width, const char *text,
                   int px, unsigned color, int bold, int align)
{
    return host_gdi_text_line(surface, x, y, max_width, text, px, color, bold, align,
                              HOST_GDI_FAMILY_SANS);
}

/* ------------------------------------------------------------------------- */
/* Ask / answer box                                                          */
/* ------------------------------------------------------------------------- */

typedef struct question_layout {
    int has_label;
    render_text_lines label;
    int label_line_h;
    int label_h;
    double box_x, box_y, box_w, box_h;
    double inner_x, inner_w;
    double input_x, input_y, input_w, input_h;
    double submit_x, submit_y, submit_w, submit_h;
} question_layout;

static void question_compute(const host_frame *frame, double stage_w, double stage_h,
                             question_layout *out)
{
    memset(out, 0, sizeof(*out));
    const double margin = 8.0;
    const double border = 2.0;
    const double padding = 16.0;
    const double input_h = 32.0;
    const double label_gap = 8.0;
    out->box_x = margin;
    out->box_w = stage_w - 2.0 * margin;
    out->inner_x = out->box_x + border + padding;
    out->inner_w = out->box_w - 2.0 * border - 2.0 * padding;
    if (frame->question != NULL && !frame->question_in_bubble && frame->question[0] != '\0') {
        render_wrap_text(frame->question, 12, 1, HOST_GDI_FAMILY_SANS,
                         (int)floor(out->inner_w), &out->label);
        if (out->label.count > 0) {
            int w = 0, h = 0;
            host_gdi_measure_line("Ag", 12, 1, HOST_GDI_FAMILY_SANS, &w, &h);
            out->label_line_h = h > 0 ? h : 14;
            out->label_h = out->label_line_h * out->label.count;
            out->has_label = 1;
        }
    }
    double content_h = (out->has_label ? out->label_h + label_gap : 0.0) + input_h;
    out->box_h = 2.0 * border + 2.0 * padding + content_h;
    out->box_y = stage_h - margin - out->box_h;
    out->input_x = out->inner_x;
    out->input_y =
        out->box_y + border + padding + (out->has_label ? out->label_h + label_gap : 0.0);
    out->input_w = out->inner_w;
    out->input_h = input_h;
    out->submit_w = 24.0;
    out->submit_h = 24.0;
    out->submit_x = out->input_x + out->input_w - 4.0 - out->submit_w;
    out->submit_y = out->input_y + 4.0;
}

void draw_question(host_render *render, const host_frame *frame, uint8_t *canvas)
{
    if (render == NULL || frame == NULL || canvas == NULL || frame->question == NULL) {
        return;
    }
    double stage_w = render->stage_w > 0.0 ? render->stage_w : 480.0;
    double stage_h = render->stage_h > 0.0 ? render->stage_h : 360.0;
    double scale = render->scale > 0.0 ? render->scale : 1.0;
    question_layout layout;
    question_compute(frame, stage_w, stage_h, &layout);
    int W = render->width;
    int H = render->height;
    double bx = layout.box_x * scale;
    double by = layout.box_y * scale;
    double bw = layout.box_w * scale;
    double bh = layout.box_h * scale;
    ui_box(canvas, W, H, bx, by, bx + bw, by + bh, 8.0 * scale, 2.0 * scale, UI_COLOR_WHITE, 1.0);
    double ix = layout.input_x * scale;
    double iy = layout.input_y * scale;
    double iw = layout.input_w * scale;
    double ih = layout.input_h * scale;
    /* The ask input is focused while a question is pending: Scratch draws a
     * looks-purple border with a soft 4px glow. */
    fill_round_rect(canvas, W, H, ix - 4.0 * scale, iy - 4.0 * scale, ix + iw + 4.0 * scale,
                    iy + ih + 4.0 * scale, 36.0 * scale, UI_COLOR_LOOKS, 0.35);
    fill_round_rect(canvas, W, H, ix, iy, ix + iw, iy + ih, 32.0 * scale, UI_COLOR_LOOKS, 1.0);
    fill_round_rect(canvas, W, H, ix + 1.0 * scale, iy + 1.0 * scale, ix + iw - 1.0 * scale,
                    iy + ih - 1.0 * scale, 31.0 * scale, UI_COLOR_WHITE, 1.0);
    double sx = layout.submit_x * scale;
    double sy = layout.submit_y * scale;
    double sw = layout.submit_w * scale;
    double sh = layout.submit_h * scale;
    fill_circle(canvas, W, H, sx + sw * 0.5, sy + sh * 0.5, sw * 0.5, UI_COLOR_LOOKS, 1.0);
    double cx0 = sx + sw * 0.29;
    double cy0 = sy + sh * 0.50;
    double cx1 = sx + sw * 0.44;
    double cy1 = sy + sh * 0.65;
    double cx2 = sx + sw * 0.72;
    double cy2 = sy + sh * 0.35;
    draw_thick_line(canvas, W, H, cx0, cy0, cx1, cy1, 2.5 * scale, UI_COLOR_WHITE, 1.0);
    draw_thick_line(canvas, W, H, cx1, cy1, cx2, cy2, 2.5 * scale, UI_COLOR_WHITE, 1.0);
    host_gdi_surface surface;
    int attached = host_gdi_attach(&surface, canvas, W, H) == 0;
    int font_px = (int)lround(12.0 * scale);
    if (font_px < 1) {
        font_px = 1;
    }
    if (attached && layout.has_label) {
        int lx = (int)lround(layout.inner_x * scale);
        double ly = (layout.box_y + 2.0 + 16.0) * scale;
        double lh = layout.label_line_h * scale;
        int lw = (int)lround(layout.inner_w * scale);
        for (int i = 0; i < layout.label.count; i++) {
            ui_text(&surface, lx, (int)lround(ly + i * lh), lw, layout.label.lines[i], font_px,
                    UI_COLOR_TEXT, 1, 0);
        }
    }
    int input_font_px = (int)lround(10.0 * scale);
    if (input_font_px < 1) {
        input_font_px = 1;
    }
    int text_w = 0, text_h = 0;
    host_gdi_measure_line(render->ask_text, input_font_px, 0, HOST_GDI_FAMILY_SANS, &text_w,
                          &text_h);
    int text_max_w = (int)lround((layout.input_w - 12.0 - 32.0) * scale);
    if (text_max_w < 1) {
        text_max_w = 1;
    }
    int text_x = (int)lround((layout.input_x + 12.0) * scale);
    int text_y = (int)lround((layout.input_y + (layout.input_h - 14.0) * 0.5) * scale);
    if (attached && render->ask_text[0] != '\0') {
        ui_text(&surface, text_x, text_y, text_max_w, render->ask_text, input_font_px,
                UI_COLOR_TEXT, 0, 0);
    }
    if (attached) {
        host_gdi_detach(&surface, canvas);
    }
    int caret_w = (int)lround(1.0 * scale);
    if (caret_w < 1) {
        caret_w = 1;
    }
    int caret_h = (int)lround(14.0 * scale);
    int caret_x = text_x + (text_w < text_max_w ? text_w : text_max_w) + (int)lround(1.0 * scale);
    int caret_y = (int)lround((layout.input_y + (layout.input_h - 14.0) * 0.5) * scale);
    fill_rect(canvas, W, H, caret_x, caret_y, caret_x + caret_w, caret_y + caret_h, UI_COLOR_TEXT,
              1.0);
}

int host_render_question_submit_rect(const host_frame *frame, double *x, double *y, double *w,
                                     double *h)
{
    if (frame == NULL || frame->question == NULL) {
        return 0;
    }
    question_layout layout;
    question_compute(frame, 480.0, 360.0, &layout);
    if (x != NULL) {
        *x = layout.submit_x;
    }
    if (y != NULL) {
        *y = layout.submit_y;
    }
    if (w != NULL) {
        *w = layout.submit_w;
    }
    if (h != NULL) {
        *h = layout.submit_h;
    }
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Pause / play control                                                      */
/* ------------------------------------------------------------------------- */

void draw_controls(host_render *render, uint8_t *canvas)
{
    if (render == NULL || canvas == NULL || !render->options.draw_controls) {
        return;
    }
    double stage_w = render->stage_w > 0.0 ? render->stage_w : 480.0;
    double stage_h = render->stage_h > 0.0 ? render->stage_h : 360.0;
    double scale = render->scale > 0.0 ? render->scale : 1.0;
    (void)stage_h;
    double rx = stage_w - 8.0 - 32.0;
    double ry = 8.0;
    double cx = (rx + 16.0) * scale;
    double cy = (ry + 16.0) * scale;
    double radius = 16.0 * scale;
    int W = render->width;
    int H = render->height;
    fill_circle(canvas, W, H, cx, cy + 1.0 * scale, radius, 0x000000, 0.15);
    fill_circle(canvas, W, H, cx, cy, radius, 0x000000, 0.15);
    fill_circle(canvas, W, H, cx, cy, radius - 1.0 * scale, UI_COLOR_WHITE, 1.0);
    double icon_x = cx - 9.0 * scale;
    double icon_y = cy - 9.0 * scale;
    if (render->paused) {
        fill_triangle(canvas, W, H, icon_x + 5.0 * scale, icon_y + 3.0 * scale,
                      icon_x + 5.0 * scale, icon_y + 15.0 * scale,
                      icon_x + 15.0 * scale, icon_y + 9.0 * scale, UI_COLOR_PAUSE, 1.0);
    } else {
        double bar_w = 4.0 * scale;
        double bar_h = 14.0 * scale;
        double gap = 4.0 * scale;
        double total_w = bar_w * 2.0 + gap;
        double x0 = cx - total_w * 0.5;
        double y0 = cy - bar_h * 0.5;
        fill_round_rect(canvas, W, H, x0, y0, x0 + bar_w, y0 + bar_h, 1.0 * scale, UI_COLOR_PAUSE,
                        1.0);
        fill_round_rect(canvas, W, H, x0 + bar_w + gap, y0, x0 + bar_w * 2.0 + gap, y0 + bar_h,
                        1.0 * scale, UI_COLOR_PAUSE, 1.0);
    }
}

int host_render_pause_rect(const host_render *render, double *x, double *y, double *w, double *h)
{
    if (render == NULL || !render->options.draw_controls) {
        return 0;
    }
    double stage_w = render->stage_w > 0.0 ? render->stage_w : 480.0;
    if (x != NULL) {
        *x = stage_w - 8.0 - 32.0;
    }
    if (y != NULL) {
        *y = 8.0;
    }
    if (w != NULL) {
        *w = 32.0;
    }
    if (h != NULL) {
        *h = 32.0;
    }
    return 1;
}

void host_render_set_paused(host_render *render, int paused)
{
    if (render != NULL) {
        render->paused = paused ? 1 : 0;
    }
}

int host_render_paused(const host_render *render)
{
    return render != NULL ? render->paused : 0;
}

void host_render_set_ask_text(host_render *render, const char *text)
{
    if (render == NULL) {
        return;
    }
    if (text == NULL) {
        render->ask_text[0] = '\0';
        return;
    }
    size_t max = sizeof(render->ask_text) - 1;
    size_t len = strlen(text);
    if (len > max) {
        len = max;
        while (len > 0 && ((unsigned char)text[len] & 0xC0) == 0x80) {
            len--;
        }
    }
    memcpy(render->ask_text, text, len);
    render->ask_text[len] = '\0';
}

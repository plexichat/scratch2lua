#include "host_render.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_image.h"

typedef struct costume_cache_entry {
    int asset_index;
    int scale;              /* rasterisation scale for SVG assets */
    host_image image;
    int loaded;
    char error[256];
} costume_cache_entry;

typedef struct pen_entry {
    float x1, y1, x2, y2;
    unsigned color;
    float size;
} pen_entry;

struct host_render {
    const host_project *project;
    host_render_options options;
    int width;
    int height;
    double scale;
    double stage_w;
    double stage_h;

    uint8_t *canvas;        /* RGBA, width*height*4 */
    uint8_t *pen;           /* RGBA, width*height*4 */
    uint16_t *ids;          /* per-pixel target slot, 0 = none */
    uint8_t *ids_rgba;      /* ids as RGBA for the comparator */

    costume_cache_entry *cache;
    int cache_count;
    int cache_cap;

    pen_entry *pen_marks;
    int pen_mark_count;
    int pen_mark_cap;

    /* scratch state of the pen we are replaying, for cumulative traces */
    int pen_cumulative_marks;

    host_missing_asset *missing;
    int missing_count;
    int missing_cap;
};

/* ------------------------------------------------------------------------- */
/* Small drawing helpers                                                     */
/* ------------------------------------------------------------------------- */

static inline uint8_t clamp_u8(double v)
{
    if (v <= 0.0) {
        return 0;
    }
    if (v >= 255.0) {
        return 255;
    }
    return (uint8_t)(v + 0.5);
}

static inline double clamp_d(double v, double lo, double hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static void blend_pixel(uint8_t *dst, const double r, const double g, const double b,
                        const double a)
{
    if (a <= 0.0) {
        return;
    }
    double alpha = a > 1.0 ? 1.0 : a;
    double inv = 1.0 - alpha;
    dst[0] = clamp_u8(r * alpha + dst[0] * inv);
    dst[1] = clamp_u8(g * alpha + dst[1] * inv);
    dst[2] = clamp_u8(b * alpha + dst[2] * inv);
    double out_a = alpha + (dst[3] / 255.0) * inv;
    dst[3] = clamp_u8(out_a * 255.0);
}

/* Fill a rect with a solid colour, clipped to the canvas. */
static void fill_rect(uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1,
                      unsigned color, double alpha)
{
    if (x0 < 0) {
        x0 = 0;
    }
    if (y0 < 0) {
        y0 = 0;
    }
    if (x1 > w) {
        x1 = w;
    }
    if (y1 > h) {
        y1 = h;
    }
    double r = (double)((color >> 16) & 0xFF);
    double g = (double)((color >> 8) & 0xFF);
    double b = (double)(color & 0xFF);
    for (int y = y0; y < y1; y++) {
        uint8_t *row = rgba + (size_t)y * (size_t)w * 4;
        for (int x = x0; x < x1; x++) {
            blend_pixel(row + (size_t)x * 4, r, g, b, alpha);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Costume cache                                                             */
/* ------------------------------------------------------------------------- */

static void note_missing(host_render *render, const char *target, const char *costume,
                         const char *reason)
{
    for (int i = 0; i < render->missing_count; i++) {
        host_missing_asset *m = &render->missing[i];
        if (strcmp(m->target, target) == 0 && strcmp(m->costume, costume) == 0 &&
            strcmp(m->reason, reason) == 0) {
            return;
        }
    }
    if (render->missing_count == render->missing_cap) {
        int cap = render->missing_cap > 0 ? render->missing_cap * 2 : 8;
        host_missing_asset *grown =
            (host_missing_asset *)realloc(render->missing, sizeof(host_missing_asset) * (size_t)cap);
        if (grown == NULL) {
            return;
        }
        render->missing = grown;
        render->missing_cap = cap;
    }
    host_missing_asset *m = &render->missing[render->missing_count++];
    snprintf(m->target, sizeof(m->target), "%s", target != NULL ? target : "?");
    snprintf(m->costume, sizeof(m->costume), "%s", costume != NULL ? costume : "?");
    snprintf(m->reason, sizeof(m->reason), "%s", reason != NULL ? reason : "rasterisation failed");
}

static costume_cache_entry *cache_find(host_render *render, int asset_index, int scale,
                                       int *asset_failed, char *err, size_t errlen)
{
    *asset_failed = 0;
    for (int i = 0; i < render->cache_count; i++) {
        if (render->cache[i].asset_index == asset_index && render->cache[i].scale == scale) {
            if (!render->cache[i].loaded) {
                snprintf(err, errlen, "%s", render->cache[i].error);
                *asset_failed = 1;
                return NULL;
            }
            return &render->cache[i];
        }
    }
    if (render->cache_count == render->cache_cap) {
        int cap = render->cache_cap > 0 ? render->cache_cap * 2 : 64;
        costume_cache_entry *grown =
            (costume_cache_entry *)realloc(render->cache, sizeof(costume_cache_entry) * (size_t)cap);
        if (grown == NULL) {
            snprintf(err, errlen, "out of memory growing the costume cache");
            return NULL;
        }
        render->cache = grown;
        render->cache_cap = cap;
    }
    costume_cache_entry *entry = &render->cache[render->cache_count++];
    memset(entry, 0, sizeof(*entry));
    entry->asset_index = asset_index;
    entry->scale = scale;
    const host_asset *asset = &render->project->assets[asset_index];
    char image_err[256] = {0};
    float logical_w = 0.0f, logical_h = 0.0f;
    if (host_image_load_memory(asset->data, asset->len, asset->name, (float)scale, &entry->image,
                               &logical_w, &logical_h, image_err, sizeof(image_err)) != 0) {
        snprintf(entry->error, sizeof(entry->error), "%s", image_err);
        entry->loaded = 0;
        snprintf(err, errlen, "%s", entry->error);
        *asset_failed = 1;
        return NULL;
    }
    /* A decode that succeeds but rasterises nothing visible is the silent
     * failure mode; treat it exactly like a decode failure. */
    {
        size_t total = (size_t)entry->image.w * (size_t)entry->image.h;
        int visible = 0;
        for (size_t i = 0; i < total; i++) {
            if (entry->image.rgba[i * 4 + 3] > 0) {
                visible = 1;
                break;
            }
        }
        if (!visible) {
            snprintf(entry->error, sizeof(entry->error),
                     "%s decoded to no visible pixels", asset->name);
            host_image_free(&entry->image);
            memset(&entry->image, 0, sizeof(entry->image));
            entry->loaded = 0;
            snprintf(err, errlen, "%s", entry->error);
            *asset_failed = 1;
            return NULL;
        }
    }
    entry->loaded = 1;
    return entry;
}

/* ------------------------------------------------------------------------- */
/* Sprite drawing                                                            */
/* ------------------------------------------------------------------------- */

typedef struct draw_params {
    const host_image *image;
    double origin_x, origin_y;   /* screen position of the rotation centre */
    double angle;                /* radians, clockwise */
    double step_x, step_y;       /* output pixels per source pixel */
    int mirror;
    host_effects fx;
    double alpha;
    double brightness;
    double saturation;
    double hue;
    int write_ids;
    int slot;                    /* id written for this target */
    int clip_x0, clip_y0, clip_x1, clip_y1;
} draw_params;

static void apply_effects(double *r, double *g, double *b, const draw_params *p)
{
    int needs_color = (p->fx.have & (HOST_FX_COLOR | HOST_FX_SATURATION)) != 0 &&
                      (p->hue != 0.0 || p->saturation != 1.0);
    if (needs_color) {
        double rr = *r / 255.0, gg = *g / 255.0, bb = *b / 255.0;
        double maxv = rr > gg ? (rr > bb ? rr : bb) : (gg > bb ? gg : bb);
        double minv = rr < gg ? (rr < bb ? rr : bb) : (gg < bb ? gg : bb);
        double l = (maxv + minv) * 0.5;
        double h = 0.0, s = 0.0;
        if (maxv > minv) {
            double d = maxv - minv;
            s = l > 0.5 ? d / (2.0 - maxv - minv) : d / (maxv + minv);
            if (maxv == rr) {
                h = (gg - bb) / d + (gg < bb ? 6.0 : 0.0);
            } else if (maxv == gg) {
                h = (bb - rr) / d + 2.0;
            } else {
                h = (rr - gg) / d + 4.0;
            }
            h /= 6.0;
        }
        h += p->hue;
        h = h - floor(h);
        s = clamp_d(s * p->saturation, 0.0, 1.0);
        double q = l < 0.5 ? l * (1.0 + s) : l + s - l * s;
        double pp = 2.0 * l - q;
        double t[3] = {h + 1.0 / 3.0, h, h - 1.0 / 3.0};
        double out[3];
        for (int i = 0; i < 3; i++) {
            double tv = t[i];
            if (tv < 0.0) {
                tv += 1.0;
            }
            if (tv > 1.0) {
                tv -= 1.0;
            }
            double v;
            if (tv < 1.0 / 6.0) {
                v = pp + (q - pp) * 6.0 * tv;
            } else if (tv < 1.0 / 2.0) {
                v = q;
            } else if (tv < 2.0 / 3.0) {
                v = pp + (q - pp) * (2.0 / 3.0 - tv) * 6.0;
            } else {
                v = pp;
            }
            out[i] = v * 255.0;
        }
        *r = out[0];
        *g = out[1];
        *b = out[2];
    }
    if (p->brightness != 0.0) {
        *r = clamp_d(*r + p->brightness, 0.0, 255.0);
        *g = clamp_d(*g + p->brightness, 0.0, 255.0);
        *b = clamp_d(*b + p->brightness, 0.0, 255.0);
    }
}

/* Draw a costume bitmap with rotation, mirroring and effects. */
static void draw_bitmap(host_render *render, const draw_params *p)
{
    double cos_a = cos(p->angle);
    double sin_a = sin(p->angle);
    double half_w = p->image->w * p->step_x * 0.5;
    double half_h = p->image->h * p->step_y * 0.5;
    /* Bounding box of the rotated image quad, not the circumscribed circle: a
     * wide flat sprite would otherwise walk mostly empty pixels. */
    double extent_x = fabs(half_w * cos_a) + fabs(half_h * sin_a) + 2.0;
    double extent_y = fabs(half_w * sin_a) + fabs(half_h * cos_a) + 2.0;
    int x0 = (int)floor(p->origin_x - extent_x);
    int y0 = (int)floor(p->origin_y - extent_y);
    int x1 = (int)ceil(p->origin_x + extent_x);
    int y1 = (int)ceil(p->origin_y + extent_y);
    if (x0 < p->clip_x0) x0 = p->clip_x0;
    if (y0 < p->clip_y0) y0 = p->clip_y0;
    if (x1 > p->clip_x1) x1 = p->clip_x1;
    if (y1 > p->clip_y1) y1 = p->clip_y1;
    /* Source pixel the rotation centre sits on. */
    double cx = p->image->w * 0.5;
    double cy = p->image->h * 0.5;
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            double dx = (x + 0.5) - p->origin_x;
            double dy = (y + 0.5) - p->origin_y;
            double ux = dx * cos_a + dy * sin_a;
            double uy = -dx * sin_a + dy * cos_a;
            if (p->mirror) {
                ux = -ux;
            }
            double sx = ux / p->step_x + cx - 0.5;
            double sy = uy / p->step_y + cy - 0.5;
            int ix = (int)floor(sx);
            int iy = (int)floor(sy);
            if (ix < -1 || iy < -1 || ix >= p->image->w || iy >= p->image->h) {
                continue;
            }
            double fx = sx - ix;
            double fy = sy - iy;
            int x1i = ix + 1 < p->image->w ? ix + 1 : ix;
            int y1i = iy + 1 < p->image->h ? iy + 1 : iy;
            int x0i = ix < 0 ? 0 : ix;
            int y0i = iy < 0 ? 0 : iy;
            const uint8_t *px00 = p->image->rgba + ((size_t)y0i * p->image->w + x0i) * 4;
            const uint8_t *px10 = p->image->rgba + ((size_t)y0i * p->image->w + x1i) * 4;
            const uint8_t *px01 = p->image->rgba + ((size_t)y1i * p->image->w + x0i) * 4;
            const uint8_t *px11 = p->image->rgba + ((size_t)y1i * p->image->w + x1i) * 4;
            double w00 = (1 - fx) * (1 - fy);
            double w10 = fx * (1 - fy);
            double w01 = (1 - fx) * fy;
            double w11 = fx * fy;
            double a = (px00[3] * w00 + px10[3] * w10 + px01[3] * w01 + px11[3] * w11) / 255.0;
            if (a <= 0.01) {
                continue;
            }
            double r = px00[0] * w00 + px10[0] * w10 + px01[0] * w01 + px11[0] * w11;
            double g = px00[1] * w00 + px10[1] * w10 + px01[1] * w01 + px11[1] * w11;
            double b = px00[2] * w00 + px10[2] * w10 + px01[2] * w01 + px11[2] * w11;
            apply_effects(&r, &g, &b, p);
            a *= p->alpha;
            uint8_t *dst = render->canvas + ((size_t)y * render->width + x) * 4;
            blend_pixel(dst, r, g, b, a);
            if (p->write_ids && render->ids != NULL && a > 0.35) {
                render->ids[(size_t)y * render->width + x] = (uint16_t)p->slot;
            }
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Bubbles and text (GDI)                                                    */
/* ------------------------------------------------------------------------- */

typedef struct gdi_surface {
    HDC dc;
    HBITMAP bitmap;
    HBITMAP previous;
    uint8_t *bits;
    int width;
    int height;
} gdi_surface;

static int gdi_attach(gdi_surface *surface, uint8_t *rgba, int width, int height)
{
    memset(surface, 0, sizeof(*surface));
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    HDC screen = GetDC(NULL);
    if (screen == NULL) {
        return -1;
    }
    surface->dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (surface->dc == NULL) {
        return -1;
    }
    void *bits = NULL;
    surface->bitmap = CreateDIBSection(surface->dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (surface->bitmap == NULL || bits == NULL) {
        DeleteDC(surface->dc);
        surface->dc = NULL;
        return -1;
    }
    surface->bits = (uint8_t *)bits;
    memcpy(surface->bits, rgba, (size_t)width * (size_t)height * 4);
    surface->previous = (HBITMAP)SelectObject(surface->dc, surface->bitmap);
    surface->width = width;
    surface->height = height;
    SetBkMode(surface->dc, TRANSPARENT);
    SetTextColor(surface->dc, RGB(0, 0, 0));
    return 0;
}

static void gdi_detach(gdi_surface *surface, uint8_t *rgba)
{
    if (surface->dc == NULL) {
        return;
    }
    memcpy(rgba, surface->bits, (size_t)surface->width * (size_t)surface->height * 4);
    SelectObject(surface->dc, surface->previous);
    DeleteObject(surface->bitmap);
    DeleteDC(surface->dc);
    surface->dc = NULL;
}

static void bubble_rect_coords(const host_render *render, const host_frame *frame, int index,
                               int bubble_w, int bubble_h, int *out_x, int *out_y)
{
    const host_target_state *target = &frame->targets[index];
    double left = (render->stage_w * 0.5 + target->x) * render->scale;
    double top = (render->stage_h * 0.5 - target->y) * render->scale;
    int x = (int)(left - bubble_w / 2.0);
    int y = (int)(top - bubble_h - 12 * (int)render->scale);
    if (x + bubble_w > render->width - 4) {
        x = render->width - bubble_w - 4;
    }
    if (x < 4) {
        x = 4;
    }
    if (y < 4) {
        y = 4;
    }
    *out_x = x;
    *out_y = y;
}

static void draw_bubble(host_render *render, const host_frame *frame, int index, const char *text,
                        int think)
{
    if (text == NULL || text[0] == '\0') {
        return;
    }
    int font_px = (int)(14 * render->scale);
    int pad = (int)(8 * render->scale);
    int max_text_w = (int)(180 * render->scale);
    /* Measure with a scratch DC so the bubble sizes to its text. */
    HDC screen = GetDC(NULL);
    HDC measure = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (measure == NULL) {
        return;
    }
    HFONT font = CreateFontW(-font_px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                             OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
                             DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
    HGDIOBJ old_font = SelectObject(measure, font);
    int wide_len = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
    if (wide_len <= 0) {
        SelectObject(measure, old_font);
        DeleteObject(font);
        DeleteDC(measure);
        return;
    }
    wchar_t *wide = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)wide_len);
    if (wide == NULL) {
        SelectObject(measure, old_font);
        DeleteObject(font);
        DeleteDC(measure);
        return;
    }
    MultiByteToWideChar(CP_UTF8, 0, text, -1, wide, wide_len);
    RECT calc;
    calc.left = 0;
    calc.top = 0;
    calc.right = max_text_w;
    calc.bottom = 0;
    DrawTextW(measure, wide, -1, &calc, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    int text_w = calc.right - calc.left;
    int text_h = calc.bottom - calc.top;
    SelectObject(measure, old_font);
    DeleteObject(font);
    DeleteDC(measure);
    if (text_w <= 0 || text_h <= 0) {
        free(wide);
        return;
    }
    int bubble_w = text_w + pad * 2;
    int bubble_h = text_h + pad * 2;
    int bx = 0, by = 0;
    bubble_rect_coords(render, frame, index, bubble_w, bubble_h, &bx, &by);
    /* Body plus a little tail, drawn in software so alpha stays correct. */
    unsigned border = 0x000000;
    unsigned body = 0xFFFFFF;
    fill_rect(render->canvas, render->width, render->height, bx - 1, by - 1, bx + bubble_w + 1,
              by + bubble_h + 1, border, 1.0);
    fill_rect(render->canvas, render->width, render->height, bx, by, bx + bubble_w, by + bubble_h,
              body, 1.0);
    (void)border;
    int tail_w = (int)(10 * render->scale);
    int tail_h = (int)(8 * render->scale);
    int tail_x = bx + bubble_w / 2 - tail_w / 2;
    if (!think) for (int row = 0; row < tail_h; row++) {
        int inset = row * tail_w / (tail_h * 2);
        fill_rect(render->canvas, render->width, render->height, tail_x + inset,
                  by + bubble_h + 1 + row, tail_x + tail_w - inset, by + bubble_h + 2 + row, body,
                  1.0);
    }
    if (think) {
        /* Thought bubbles trail off in three shrinking dots. */
        for (int dot = 0; dot < 3; dot++) {
            int radius = (int)((3 - dot) * render->scale);
            if (radius < 1) {
                radius = 1;
            }
            int dot_x = tail_x + tail_w / 2 + (dot - 1) * radius;
            int dot_y = by + bubble_h + 1 + dot * (int)(4 * render->scale);
            fill_rect(render->canvas, render->width, render->height, dot_x - radius, dot_y,
                      radius * 2, radius * 2, body, 1.0);
        }
    }
    gdi_surface surface;
    if (gdi_attach(&surface, render->canvas, render->width, render->height) == 0) {
        HFONT draw_font = CreateFontW(-font_px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                      DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                      ANTIALIASED_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
                                      L"Segoe UI");
        HGDIOBJ prev = SelectObject(surface.dc, draw_font);
        SetBkMode(surface.dc, TRANSPARENT);
        SetTextColor(surface.dc, RGB(0, 0, 0));
        RECT rect;
        rect.left = bx + pad;
        rect.top = by + pad;
        rect.right = bx + pad + max_text_w;
        rect.bottom = by + pad + text_h;
        DrawTextW(surface.dc, wide, -1, &rect, DT_WORDBREAK | DT_NOPREFIX | DT_LEFT);
        SelectObject(surface.dc, prev);
        DeleteObject(draw_font);
        gdi_detach(&surface, render->canvas);
        /* The bubble body is opaque: force full alpha across it. */
        for (int y = by - 1; y < by + bubble_h + 1; y++) {
            if (y < 0 || y >= render->height) {
                continue;
            }
            for (int x = bx - 1; x < bx + bubble_w + 1; x++) {
                if (x < 0 || x >= render->width) {
                    continue;
                }
                render->canvas[((size_t)y * render->width + x) * 4 + 3] = 255;
            }
        }
    }
    free(wide);
}

/* ------------------------------------------------------------------------- */
/* Pen layer                                                                 */
/* ------------------------------------------------------------------------- */

static void pen_disc(host_render *render, double cx, double cy, double radius, unsigned color,
                     double alpha)
{
    int x0 = (int)floor(cx - radius - 1);
    int x1 = (int)ceil(cx + radius + 1);
    int y0 = (int)floor(cy - radius - 1);
    int y1 = (int)ceil(cy + radius + 1);
    double r = (double)((color >> 16) & 0xFF);
    double g = (double)((color >> 8) & 0xFF);
    double b = (double)(color & 0xFF);
    for (int y = y0; y <= y1; y++) {
        if (y < 0 || y >= render->height) {
            continue;
        }
        for (int x = x0; x <= x1; x++) {
            if (x < 0 || x >= render->width) {
                continue;
            }
            double dx = (x + 0.5) - cx;
            double dy = (y + 0.5) - cy;
            double dist = sqrt(dx * dx + dy * dy);
            double cover = clamp_d(radius + 0.5 - dist, 0.0, 1.0);
            if (cover <= 0.0) {
                continue;
            }
            uint8_t *dst = render->pen + ((size_t)y * render->width + x) * 4;
            blend_pixel(dst, r, g, b, cover * alpha);
        }
    }
}

static void pen_segment(host_render *render, double x1, double y1, double x2, double y2,
                        unsigned color, double width, double alpha)
{
    double sx1 = (render->stage_w * 0.5 + x1) * render->scale;
    double sy1 = (render->stage_h * 0.5 - y1) * render->scale;
    double sx2 = (render->stage_w * 0.5 + x2) * render->scale;
    double sy2 = (render->stage_h * 0.5 - y2) * render->scale;
    double radius = width * 0.5 * render->scale;
    if (radius < 0.5) {
        radius = 0.5;
    }
    /* Capsule rasteriser: distance to the segment per pixel, one blend per
     * pixel. A 1-unit stroke leaves its core fully opaque like GL lines do,
     * which disc stamping could not achieve. */
    double dx = sx2 - sx1;
    double dy = sy2 - sy1;
    double length_sq = dx * dx + dy * dy;
    double reach = radius + 0.5;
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
            double cover = clamp_d(reach - dist, 0.0, 1.0);
            if (cover <= 0.0) {
                continue;
            }
            uint8_t *dst = render->pen + ((size_t)y * render->width + x) * 4;
            blend_pixel(dst, cr, cg, cb, cover * alpha);
        }
    }
}

static void pen_clear(host_render *render)
{
    memset(render->pen, 0, (size_t)render->width * (size_t)render->height * 4);
    render->pen_mark_count = 0;
}

static void pen_record(host_render *render, const host_pen_op *op)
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

/* ------------------------------------------------------------------------- */
/* Scene composition                                                         */
/* ------------------------------------------------------------------------- */

static void clear_canvas(host_render *render)
{
    /* scratch-render clears its canvas to opaque white before drawing; an
     * empty backdrop leaves that white showing, so the stage under-layer is
     * white, not transparent black. */
    size_t pixels = (size_t)render->width * (size_t)render->height;
    for (size_t i = 0; i < pixels; i++) {
        uint8_t *pixel = render->canvas + i * 4;
        pixel[0] = 255;
        pixel[1] = 255;
        pixel[2] = 255;
        pixel[3] = 255;
    }
    if (render->ids != NULL) {
        memset(render->ids, 0, (size_t)render->width * (size_t)render->height * sizeof(uint16_t));
    }
}

static int draw_target(host_render *render, const host_frame *frame, int index, char *err,
                       size_t errlen)
{
    const host_target_state *target = &frame->targets[index];
    if (!target->visible) {
        return 0;
    }
    if (target->def_index < 0 || target->def_index >= render->project->target_count) {
        snprintf(err, errlen, "target \"%s\" is not declared by the project",
                 target->name != NULL ? target->name : "?");
        return -1;
    }
    const host_target_def *def = &render->project->targets[target->def_index];
    int costume_index = target->costume - 1;
    if (costume_index < 0 || costume_index >= def->costume_count) {
        snprintf(err, errlen, "target \"%s\" costume %d is out of range (%d costumes)", def->name,
                 target->costume, def->costume_count);
        return -1;
    }
    const host_costume *costume = &def->costumes[costume_index];
    if (costume->asset_index < 0 || costume->asset_index >= render->project->asset_count) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has no asset (%s)", def->name,
                 costume->name, costume->asset);
        return -1;
    }
    int raster_scale = (int)render->scale;
    if (raster_scale < 1) {
        raster_scale = 1;
    }
    int asset_failed = 0;
    costume_cache_entry *entry =
        cache_find(render, costume->asset_index, raster_scale, &asset_failed, err, errlen);
    if (entry == NULL) {
        if (asset_failed) {
            note_missing(render, def->name, costume->name, err);
            err[0] = '\0';
            return 0;
        }
        return -1;
    }
    const host_image *image = &entry->image;
    double logical_w = costume->w > 0.0f ? costume->w : (double)image->w / (double)costume->resolution;
    double logical_h = costume->h > 0.0f ? costume->h : (double)image->h / (double)costume->resolution;
    double rcx = costume->cx;
    double rcy = costume->cy;
    if (logical_w <= 0.0 || logical_h <= 0.0) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has zero size", def->name, costume->name);
        return -1;
    }
    double size_factor = target->size / 100.0;
    double draw_w = logical_w * size_factor * render->scale;
    double draw_h = logical_h * size_factor * render->scale;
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
    int is_stage = target->def_index == 0 && def->is_stage;
    if (is_stage) {
        angle = 0.0;
        mirror = 0;
    }
    double origin_x = (render->stage_w * 0.5 + target->x) * render->scale;
    double origin_y = (render->stage_h * 0.5 - target->y) * render->scale;
    /* Shift the origin so the costume's rotation centre lands on the target. */
    double centre_offset_x = size_factor * render->scale * (rcx - logical_w * 0.5);
    double centre_offset_y = size_factor * render->scale * (rcy - logical_h * 0.5);
    draw_params params;
    memset(&params, 0, sizeof(params));
    params.image = image;
    params.origin_x = origin_x;
    params.origin_y = origin_y;
    params.angle = angle;
    params.step_x = draw_w / (double)image->w;
    params.step_y = draw_h / (double)image->h;
    params.mirror = mirror;
    params.fx = target->fx;
    params.alpha = 1.0;
    if (target->fx.have & HOST_FX_GHOST) {
        params.alpha = clamp_d(1.0 - target->fx.ghost / 100.0, 0.0, 1.0);
    }
    params.brightness = (target->fx.have & HOST_FX_BRIGHTNESS) ? target->fx.brightness * 2.55 : 0.0;
    params.saturation =
        (target->fx.have & HOST_FX_SATURATION) ? clamp_d(1.0 + target->fx.saturation / 100.0, 0.0, 3.0)
                                              : 1.0;
    params.hue = (target->fx.have & HOST_FX_COLOR) ? target->fx.color * 0.005 : 0.0;
    params.write_ids = render->options.draw_ids && !is_stage;
    params.slot = index + 1;
    params.clip_x0 = 0;
    params.clip_y0 = 0;
    params.clip_x1 = render->width;
    params.clip_y1 = render->height;
    (void)centre_offset_x;
    (void)centre_offset_y;
    /* draw_bitmap rotates about the sprite position; move the image so that its
     * rotation centre coincides with that position by biasing the sample centre. */
    params.origin_x = origin_x;
    params.origin_y = origin_y;
    /* The bitmap centre used by draw_bitmap is image centre; the costume's
     * rotation centre may be elsewhere, so translate the origin by the delta. */
    double delta_x = (rcx - logical_w * 0.5) * size_factor * render->scale;
    double delta_y = (rcy - logical_h * 0.5) * size_factor * render->scale;
    double rot_dx = delta_x * cos(angle) - delta_y * sin(angle);
    double rot_dy = delta_x * sin(angle) + delta_y * cos(angle);
    params.origin_x = origin_x - rot_dx;
    params.origin_y = origin_y - rot_dy;
    if (mirror) {
        params.origin_x = origin_x + rot_dx;
    }
    draw_bitmap(render, &params);
    return 0;
}

int host_render_frame(host_render *render, const host_frame *frame, uint8_t *rgba, char *err,
                      size_t errlen)
{
    if (render == NULL || frame == NULL || rgba == NULL) {
        snprintf(err, errlen, "renderer: null argument");
        return -1;
    }
    clear_canvas(render);
    if (render->options.draw_ids && render->ids != NULL) {
        memset(render->ids, 0, (size_t)render->width * (size_t)render->height * sizeof(uint16_t));
    }
    /* Backdrop. */
    if (frame->target_count > 0) {
        if (draw_target(render, frame, 0, err, errlen) != 0) {
            return -1;
        }
    }
    /* Pen layer between the backdrop and the sprites, as Scratch composites it. */
    if (render->options.draw_pen) {
        if (frame->pen_cumulative) {
            pen_clear(render);
            for (int i = 0; i < frame->pen_count; i++) {
                pen_segment(render, frame->pen[i].x1, frame->pen[i].y1, frame->pen[i].x2,
                            frame->pen[i].y2, frame->pen[i].color, frame->pen[i].size,
                            frame->pen[i].alpha);
                pen_record(render, &frame->pen[i]);
            }
        } else {
            for (int i = 0; i < frame->pen_count; i++) {
                const host_pen_op *op = &frame->pen[i];
                switch (op->kind) {
                case HOST_PEN_CLEAR:
                    pen_clear(render);
                    break;
                case HOST_PEN_LINE:
                    pen_segment(render, op->x1, op->y1, op->x2, op->y2, op->color, op->size,
                                op->alpha);
                    pen_record(render, op);
                    break;
                case HOST_PEN_DOT:
                    pen_disc(render,
                             (render->stage_w * 0.5 + op->x1) * render->scale,
                             (render->stage_h * 0.5 - op->y1) * render->scale,
                             op->size * 0.5 * render->scale, op->color, op->alpha);
                    pen_record(render, op);
                    break;
                case HOST_PEN_STAMP: {
                    host_frame target_snapshot = *frame;
                    host_target_state stamp_state;
                    int index = op->target;
                    if (index < 0 || index >= frame->target_count) {
                        break;
                    }
                    stamp_state = frame->targets[index];
                    stamp_state.x = op->x1;
                    stamp_state.y = op->y1;
                    stamp_state.size = op->stamp_size;
                    stamp_state.direction = op->direction;
                    stamp_state.visible = 1;
                    if (op->costume > 0) {
                        stamp_state.costume = op->costume;
                    }
                    target_snapshot.targets = &stamp_state;
                    /* Render the stamp into the pen layer by drawing it into a
                     * scratch canvas: swap the canvas, draw, then composite. */
                    uint8_t *saved_canvas = render->canvas;
                    int saved_ids = render->options.draw_ids;
                    render->canvas = render->pen;
                    render->options.draw_ids = 0; /* stamped ink is not clickable */
                    int rc = draw_target(render, &target_snapshot, 0, err, errlen);
                    render->options.draw_ids = saved_ids;
                    render->canvas = saved_canvas;
                    if (rc != 0) {
                        return -1;
                    }
                    break;
                }
                default:
                    break;
                }
            }
        }
    }
    /* Composite the pen layer. */
    if (render->options.draw_pen) {
        for (size_t i = 0; i < (size_t)render->width * (size_t)render->height; i++) {
            uint8_t *src = render->pen + i * 4;
            if (src[3] == 0) {
                continue;
            }
            uint8_t *dst = render->canvas + i * 4;
            double a = src[3] / 255.0;
            blend_pixel(dst, src[0], src[1], src[2], a);
        }
    }
    /* Sprites in trace order (stage first, then layers, then clones). */
    for (int i = 1; i < frame->target_count; i++) {
        if (draw_target(render, frame, i, err, errlen) != 0) {
            return -1;
        }
    }
    if (render->options.draw_bubbles) {
        for (int i = 0; i < frame->target_count; i++) {
            if (frame->targets[i].say != NULL && frame->targets[i].visible) {
                draw_bubble(render, frame, i, frame->targets[i].say,
                            frame->targets[i].say_think);
            }
        }
    }
    memcpy(rgba, render->canvas, (size_t)render->width * (size_t)render->height * 4);
    if (render->options.draw_ids && render->ids_rgba != NULL) {
        for (size_t i = 0; i < (size_t)render->width * (size_t)render->height; i++) {
            uint16_t slot = render->ids[i];
            uint8_t *dst = render->ids_rgba + i * 4;
            dst[0] = (uint8_t)(slot & 0xFF);
            dst[1] = 0;
            dst[2] = 0;
            dst[3] = 255;
        }
    }
    return 0;
}

const uint8_t *host_render_ids(const host_render *render)
{
    return render->ids_rgba;
}

void host_render_reset_pen(host_render *render)
{
    if (render != NULL) {
        pen_clear(render);
    }
}

int host_render_pen_marks(const host_render *render)
{
    return render != NULL ? render->pen_mark_count : 0;
}

int host_render_width(const host_render *render)
{
    return render->width;
}

int host_render_height(const host_render *render)
{
    return render->height;
}

int host_render_scale(const host_render *render)
{
    return (int)render->scale;
}

host_render *host_render_create(const host_project *project, const host_render_options *options,
                                char *err, size_t errlen)
{
    if (project == NULL) {
        snprintf(err, errlen, "renderer: no project");
        return NULL;
    }
    host_render *render = (host_render *)calloc(1, sizeof(host_render));
    if (render == NULL) {
        snprintf(err, errlen, "renderer: out of memory");
        return NULL;
    }
    render->project = project;
    render->options = *options;
    if (render->options.scale < 1) {
        render->options.scale = 1;
    }
    render->scale = (double)render->options.scale;
    render->stage_w = project->stage_w > 0 ? project->stage_w : 480.0;
    render->stage_h = project->stage_h > 0 ? project->stage_h : 360.0;
    render->width = (int)lround(render->stage_w * render->scale);
    render->height = (int)lround(render->stage_h * render->scale);
    size_t pixels = (size_t)render->width * (size_t)render->height;
    render->canvas = (uint8_t *)calloc(pixels * 4, 1);
    render->pen = (uint8_t *)calloc(pixels * 4, 1);
    render->ids = (uint16_t *)calloc(pixels, sizeof(uint16_t));
    render->ids_rgba = (uint8_t *)calloc(pixels * 4, 1);
    if (render->canvas == NULL || render->pen == NULL || render->ids == NULL ||
        render->ids_rgba == NULL) {
        host_render_destroy(render);
        snprintf(err, errlen, "renderer: out of memory for a %dx%d stage", render->width,
                 render->height);
        return NULL;
    }
    return render;
}

int host_render_missing_count(const host_render *render)
{
    return render != NULL ? render->missing_count : 0;
}

const host_missing_asset *host_render_missing(const host_render *render, int index)
{
    if (render == NULL || index < 0 || index >= render->missing_count) {
        return NULL;
    }
    return &render->missing[index];
}

void host_render_destroy(host_render *render)
{
    if (render == NULL) {
        return;
    }
    for (int i = 0; i < render->cache_count; i++) {
        host_image_free(&render->cache[i].image);
    }
    free(render->cache);
    free(render->missing);
    free(render->pen_marks);
    free(render->canvas);
    free(render->pen);
    free(render->ids);
    free(render->ids_rgba);
    free(render);
}

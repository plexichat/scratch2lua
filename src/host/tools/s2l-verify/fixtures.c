/* Synthetic fixture writers for s2l-verify selftest. Everything here is
 * deterministic: no rand(), no wall clock. */

#include "pngio.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void frame_path(char *buf, size_t buflen, const char *dir, int index)
{
    snprintf(buf, buflen, "%s/frame_%04u.png", dir, (unsigned)index);
}

int vfix_write_solid(const char *dir, int index, int w, int h, int r, int g, int b)
{
    vimg img;
    if (vimg_alloc_solid(&img, w, h, r, g, b) != 0) {
        return -1;
    }
    char path[1024];
    frame_path(path, sizeof(path), dir, index);
    int rc = vimg_save(path, &img);
    vimg_free(&img);
    return rc;
}

/* Smooth 2D gradient, optionally shifted right by `shift` pixels (edge
 * columns clamp). A 4 px shift stays far inside the default agreement
 * thresholds while giving a clearly nonzero mae. */
int vfix_write_pattern(const char *dir, int index, int w, int h, int shift)
{
    vimg img;
    img.w = w;
    img.h = h;
    img.pix = (unsigned char *)malloc((size_t)w * (size_t)h * 4);
    if (img.pix == NULL) {
        return -1;
    }
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            int sx = x - shift;
            if (sx < 0) {
                sx = 0;
            }
            if (sx > w - 1) {
                sx = w - 1;
            }
            int r = sx * 127 / (w > 1 ? w - 1 : 1);
            int g = y * 191 / (h > 1 ? h - 1 : 1);
            int b = (r + g) / 2;
            unsigned char *p = img.pix + ((size_t)y * w + (size_t)x) * 4;
            p[0] = (unsigned char)r;
            p[1] = (unsigned char)g;
            p[2] = (unsigned char)b;
            p[3] = 255;
        }
    }
    char path[1024];
    frame_path(path, sizeof(path), dir, index);
    int rc = vimg_save(path, &img);
    vimg_free(&img);
    return rc;
}

/* Per-pixel noise from the SPEC 4 LCG, for the blank-sanity failure case. */
int vfix_write_noise(const char *dir, int index, int w, int h, unsigned seed)
{
    unsigned state = seed * 1664525u + 1013904223u;
    vimg img;
    img.w = w;
    img.h = h;
    img.pix = (unsigned char *)malloc((size_t)w * (size_t)h * 4);
    if (img.pix == NULL) {
        return -1;
    }
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            state = state * 1664525u + 1013904223u;
            unsigned char *p = img.pix + ((size_t)y * w + (size_t)x) * 4;
            p[0] = (unsigned char)((state >> 24) & 0xFF);
            p[1] = (unsigned char)((state >> 16) & 0xFF);
            p[2] = (unsigned char)((state >> 8) & 0xFF);
            p[3] = 255;
        }
    }
    char path[1024];
    frame_path(path, sizeof(path), dir, index);
    int rc = vimg_save(path, &img);
    vimg_free(&img);
    return rc;
}

/* ID map: pixels of a half-size square centred on (cx, cy) carry
 * R = target_index + 1, G = 0 (original, not clone); everything else is
 * R = 0 (no target). */
int vfix_write_ids_square(const char *dir, int index, int w, int h,
                          int cx, int cy, int half, int target_index)
{
    vimg img;
    img.w = w;
    img.h = h;
    img.pix = (unsigned char *)calloc((size_t)w * (size_t)h, 4);
    if (img.pix == NULL) {
        return -1;
    }
    unsigned char tr = (unsigned char)(target_index + 1);
    for (int y = cy - half; y < cy + half; y++) {
        if (y < 0 || y >= h) {
            continue;
        }
        for (int x = cx - half; x < cx + half; x++) {
            if (x < 0 || x >= w) {
                continue;
            }
            unsigned char *p = img.pix + ((size_t)y * w + (size_t)x) * 4;
            p[0] = tr;
            p[1] = 0;
            p[2] = 0;
            p[3] = 255;
        }
    }
    char path[1024];
    snprintf(path, sizeof(path), "%s/ids_%04u.png", dir, (unsigned)index);
    int rc = vimg_save(path, &img);
    vimg_free(&img);
    return rc;
}

/* Draw an axis-free thick line in pixel coordinates with square joints. */
void vfix_draw_thick_line(vimg *img, double x1, double y1, double x2, double y2,
                          double size, int r, int g, int b)
{
    double dx = x2 - x1, dy = y2 - y1;
    double len = dx * dx + dy * dy;
    len = len > 0.0 ? sqrt(len) : 0.0;
    int steps = (int)(len * 2.0) + 1;
    int half = (int)(size / 2.0);
    for (int i = 0; i <= steps; i++) {
        double t = (double)i / (double)steps;
        int cx = (int)(x1 + dx * t);
        int cy = (int)(y1 + dy * t);
        for (int oy = -half; oy <= half; oy++) {
            for (int ox = -half; ox <= half; ox++) {
                int px = cx + ox, py = cy + oy;
                if (px < 0 || py < 0 || px >= img->w || py >= img->h) {
                    continue;
                }
                unsigned char *p = img->pix + ((size_t)py * img->w + (size_t)px) * 4;
                p[0] = (unsigned char)r;
                p[1] = (unsigned char)g;
                p[2] = (unsigned char)b;
                p[3] = 255;
            }
        }
    }
}

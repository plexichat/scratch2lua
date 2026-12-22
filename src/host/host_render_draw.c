#include "host_render_internal.h"

#include <math.h>
#include <stdint.h>

/* ------------------------------------------------------------------------- */
/* Small drawing helpers                                                     */
/* ------------------------------------------------------------------------- */

uint8_t clamp_u8(double v)
{
    if (v <= 0.0) {
        return 0;
    }
    if (v >= 255.0) {
        return 255;
    }
    return (uint8_t)(v + 0.5);
}

double clamp_d(double v, double lo, double hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

void blend_pixel(uint8_t *dst, const double r, const double g, const double b,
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
void fill_rect(uint8_t *rgba, int w, int h, int x0, int y0, int x1, int y1,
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
/* Sprite drawing                                                            */
/* ------------------------------------------------------------------------- */

void apply_effects(double *r, double *g, double *b, const draw_params *p)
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

/* Axis-aligned sprite blit: no rotation and no mirroring, which is what almost
 * every Scratch frame contains. The general path below recomputes four bilinear
 * weights and a double blend for every output pixel; here the vertical sample
 * position is constant per row and, when the sprite is drawn at 1:1, the
 * horizontal weights are constant across the row as well, so they hoist out of
 * the inner loop. The per-pixel arithmetic is the same expression as the
 * general path, so the pixels are identical. */
static void draw_bitmap_axis(host_render *render, const draw_params *p)
{
    if (!(fabs(p->origin_x) < 1e7 && fabs(p->origin_y) < 1e7)) {
        return; /* far off-stage; the int casts below would overflow */
    }
    const int src_w = p->image->w;
    const int src_h = p->image->h;
    double half_w = src_w * p->step_x * 0.5;
    double half_h = src_h * p->step_y * 0.5;
    double extent_x = half_w + 2.0;
    double extent_y = half_h + 2.0;
    int x0 = (int)floor(p->origin_x - extent_x);
    int y0 = (int)floor(p->origin_y - extent_y);
    int x1 = (int)ceil(p->origin_x + extent_x);
    int y1 = (int)ceil(p->origin_y + extent_y);
    if (x0 < p->clip_x0) x0 = p->clip_x0;
    if (y0 < p->clip_y0) y0 = p->clip_y0;
    if (x1 > p->clip_x1) x1 = p->clip_x1;
    if (y1 > p->clip_y1) y1 = p->clip_y1;
    if (x0 >= x1 || y0 >= y1) {
        return;
    }
    const double cx = src_w * 0.5;
    const double cy = src_h * 0.5;
    const double inv_step_x = 1.0 / p->step_x;
    const double inv_step_y = 1.0 / p->step_y;
    /* At 1:1 the sample position advances by exactly one source pixel per
     * output pixel, so the fractional part is constant for the whole sprite. */
    const int uniform_x = (p->step_x == 1.0);
    const double base = cx - p->origin_x;
    const int ix_base = uniform_x ? (int)floor(base) : 0;
    const double fx_const = uniform_x ? base - (double)ix_base : 0.0;
    const size_t canvas_stride = (size_t)render->width * 4;
    const int write_ids = p->write_ids && render->ids != NULL;
    /* apply_effects is a no-op unless colour/saturation or brightness is set;
     * hoisting that decision out of the pixel loop removes a call and two
     * branches per pixel without changing any result. */
    const int fx_any = (((p->fx.have & (HOST_FX_COLOR | HOST_FX_SATURATION)) != 0 &&
                         (p->hue != 0.0 || p->saturation != 1.0)) ||
                        p->brightness != 0.0);
    /* A costume with no translucent pixel, drawn at full alpha, always lands on
     * the opaque branch of blend_pixel, so the alpha sample and the branch can
     * both go. Test the region actually sampled rather than the whole image: a
     * costume whose anti-aliased edge falls outside the clip is opaque
     * everywhere on screen, and a whole-image scan would miss that. */
    int copy_path = 0;
    if (p->alpha >= 1.0) {
        if (p->src_opaque) {
            copy_path = 1;
        } else {
            int sx0, sy0, sx1, sy1;
            source_rect_for(p, x0, y0, x1, y1, &sx0, &sy0, &sx1, &sy1);
            copy_path = image_region_opaque(p->image, sx0, sy0, sx1, sy1);
        }
    }

    if (p->nearest) {
        /* Bitmap costumes sample nearest (scratch-render sets gl.NEAREST for
         * every bitmap skin): one texel per output pixel, no weights. */
        for (int y = y0; y < y1; y++) {
            double dy = (y + 0.5) - p->origin_y;
            double sy = dy * inv_step_y + cy - 0.5;
            int iy = (int)floor(sy + 0.5);
            if (iy < 0 || iy >= src_h) {
                continue;
            }
            const uint8_t *row = p->image->rgba + (size_t)iy * (size_t)src_w * 4;
            uint8_t *dst_row = render->canvas + (size_t)y * canvas_stride;
            uint16_t *id_row = write_ids ? render->ids + (size_t)y * (size_t)render->width : NULL;
            for (int x = x0; x < x1; x++) {
                double dx = (x + 0.5) - p->origin_x;
                double sx = dx * inv_step_x + cx - 0.5;
                int ix = (int)floor(sx + 0.5);
                if (ix < 0 || ix >= src_w) {
                    continue;
                }
                const uint8_t *px = row + (size_t)ix * 4;
                uint8_t *dst = dst_row + (size_t)x * 4;
                double r = px[0], g = px[1], b = px[2];
                if (fx_any) {
                    apply_effects(&r, &g, &b, p);
                }
                if (copy_path) {
                    dst[0] = clamp_u8(r);
                    dst[1] = clamp_u8(g);
                    dst[2] = clamp_u8(b);
                    dst[3] = 255;
                    if (id_row != NULL) {
                        id_row[x] = (uint16_t)p->slot;
                    }
                    continue;
                }
                double a = px[3] / 255.0;
                if (a <= 0.01) {
                    continue;
                }
                a *= p->alpha;
                if (a >= 1.0) {
                    dst[0] = clamp_u8(r);
                    dst[1] = clamp_u8(g);
                    dst[2] = clamp_u8(b);
                    dst[3] = 255;
                } else {
                    blend_pixel(dst, r, g, b, a);
                }
                if (id_row != NULL && a > 0.35) {
                    id_row[x] = (uint16_t)p->slot;
                }
            }
        }
        return;
    }

    for (int y = y0; y < y1; y++) {
        double dy = (y + 0.5) - p->origin_y;
        double sy = dy * inv_step_y + cy - 0.5;
        int iy = (int)floor(sy);
        if (iy < -1 || iy >= src_h) {
            continue;
        }
        double fy = sy - (double)iy;
        int y0i = iy < 0 ? 0 : iy;
        int y1i = iy + 1 < src_h ? iy + 1 : iy;
        const uint8_t *row0 = p->image->rgba + (size_t)y0i * (size_t)src_w * 4;
        const uint8_t *row1 = p->image->rgba + (size_t)y1i * (size_t)src_w * 4;
        const double wy0 = 1.0 - fy;
        const double wy1 = fy;
        uint8_t *dst_row = render->canvas + (size_t)y * canvas_stride;
        uint16_t *id_row = write_ids ? render->ids + (size_t)y * (size_t)render->width : NULL;

        if (uniform_x) {
            /* Horizontal weights are constant for the row: hoist them. */
            const double w00 = (1.0 - fx_const) * wy0;
            const double w10 = fx_const * wy0;
            const double w01 = (1.0 - fx_const) * wy1;
            const double w11 = fx_const * wy1;
            if (fx_const == 0.0) {
                /* The right-hand taps carry weight exactly 0.0, so dropping
                 * them is exact: the row is a two-tap vertical lerp. */
                if (copy_path && !fx_any) {
                    /* The common case for a large opaque costume: no alpha and
                     * no effects. Every branch in the general loop below is
                     * loop-invariant here, so hoist them all and let the row
                     * vectorise. */
                    int xa = x0;
                    int xb = x1;
                    if (xa < -1 - ix_base) {
                        xa = -1 - ix_base;
                    }
                    if (xb > src_w - ix_base) {
                        xb = src_w - ix_base;
                    }
                    if (id_row == NULL) {
                        for (int x = xa; x < xb; x++) {
                            int ix = x + ix_base;
                            int x0i = ix < 0 ? 0 : ix;
                            const uint8_t *p00 = row0 + (size_t)x0i * 4;
                            const uint8_t *p01 = row1 + (size_t)x0i * 4;
                            uint8_t *dst = dst_row + (size_t)x * 4;
                            dst[0] = (uint8_t)(p00[0] * wy0 + p01[0] * wy1 + 0.5);
                            dst[1] = (uint8_t)(p00[1] * wy0 + p01[1] * wy1 + 0.5);
                            dst[2] = (uint8_t)(p00[2] * wy0 + p01[2] * wy1 + 0.5);
                            dst[3] = 255;
                        }
                    } else {
                        for (int x = xa; x < xb; x++) {
                            int ix = x + ix_base;
                            int x0i = ix < 0 ? 0 : ix;
                            const uint8_t *p00 = row0 + (size_t)x0i * 4;
                            const uint8_t *p01 = row1 + (size_t)x0i * 4;
                            uint8_t *dst = dst_row + (size_t)x * 4;
                            dst[0] = (uint8_t)(p00[0] * wy0 + p01[0] * wy1 + 0.5);
                            dst[1] = (uint8_t)(p00[1] * wy0 + p01[1] * wy1 + 0.5);
                            dst[2] = (uint8_t)(p00[2] * wy0 + p01[2] * wy1 + 0.5);
                            dst[3] = 255;
                            id_row[x] = (uint16_t)p->slot;
                        }
                    }
                    continue;
                }
                for (int x = x0; x < x1; x++) {
                    int ix = x + ix_base;
                    if (ix < -1 || ix >= src_w) {
                        continue;
                    }
                    int x0i = ix < 0 ? 0 : ix;
                    const uint8_t *p00 = row0 + (size_t)x0i * 4;
                    const uint8_t *p01 = row1 + (size_t)x0i * 4;
                    uint8_t *dst = dst_row + (size_t)x * 4;
                    if (copy_path) {
                        double r = p00[0] * wy0 + p01[0] * wy1;
                        double g = p00[1] * wy0 + p01[1] * wy1;
                        double b = p00[2] * wy0 + p01[2] * wy1;
                        if (fx_any) {
                            apply_effects(&r, &g, &b, p);
                            dst[0] = clamp_u8(r);
                            dst[1] = clamp_u8(g);
                            dst[2] = clamp_u8(b);
                        } else {
                            /* wy0 + wy1 == 1 and both are non-negative, so the
                             * lerp of two 0..255 samples is already in range and
                             * the clamp branches are dead. Dropping them keeps
                             * the row branch-free. */
                            dst[0] = (uint8_t)(r + 0.5);
                            dst[1] = (uint8_t)(g + 0.5);
                            dst[2] = (uint8_t)(b + 0.5);
                        }
                        dst[3] = 255;
                        if (id_row != NULL) {
                            id_row[x] = (uint16_t)p->slot;
                        }
                        continue;
                    }
                    double a = (p00[3] * wy0 + p01[3] * wy1) / 255.0;
                    if (a <= 0.01) {
                        continue;
                    }
                    double r = p00[0] * wy0 + p01[0] * wy1;
                    double g = p00[1] * wy0 + p01[1] * wy1;
                    double b = p00[2] * wy0 + p01[2] * wy1;
                    if (fx_any) {
                        apply_effects(&r, &g, &b, p);
                    }
                    a *= p->alpha;
                    if (a >= 1.0) {
                        dst[0] = clamp_u8(r);
                        dst[1] = clamp_u8(g);
                        dst[2] = clamp_u8(b);
                        dst[3] = 255;
                    } else {
                        blend_pixel(dst, r, g, b, a);
                    }
                    if (id_row != NULL && a > 0.35) {
                        id_row[x] = (uint16_t)p->slot;
                    }
                }
                continue;
            }
            for (int x = x0; x < x1; x++) {
                int ix = x + ix_base;
                if (ix < -1 || ix >= src_w) {
                    continue;
                }
                int x0i = ix < 0 ? 0 : ix;
                int x1i = ix + 1 < src_w ? ix + 1 : ix;
                const uint8_t *p00 = row0 + (size_t)x0i * 4;
                const uint8_t *p10 = row0 + (size_t)x1i * 4;
                const uint8_t *p01 = row1 + (size_t)x0i * 4;
                const uint8_t *p11 = row1 + (size_t)x1i * 4;
                double a = (p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11) / 255.0;
                if (a <= 0.01) {
                    continue;
                }
                double r = p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11;
                double g = p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11;
                double b = p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11;
                apply_effects(&r, &g, &b, p);
                a *= p->alpha;
                uint8_t *dst = dst_row + (size_t)x * 4;
                if (a >= 1.0) {
                    /* Opaque source at full alpha: the blend is a copy. */
                    dst[0] = clamp_u8(r);
                    dst[1] = clamp_u8(g);
                    dst[2] = clamp_u8(b);
                    dst[3] = 255;
                } else {
                    blend_pixel(dst, r, g, b, a);
                }
                if (id_row != NULL && a > 0.35) {
                    id_row[x] = (uint16_t)p->slot;
                }
            }
            continue;
        }

        for (int x = x0; x < x1; x++) {
            double dx = (x + 0.5) - p->origin_x;
            double sx = dx * inv_step_x + cx - 0.5;
            int ix = (int)floor(sx);
            if (ix < -1 || ix >= src_w) {
                continue;
            }
            double fx = sx - (double)ix;
            int x0i = ix < 0 ? 0 : ix;
            int x1i = ix + 1 < src_w ? ix + 1 : ix;
            const uint8_t *p00 = row0 + (size_t)x0i * 4;
            const uint8_t *p10 = row0 + (size_t)x1i * 4;
            const uint8_t *p01 = row1 + (size_t)x0i * 4;
            const uint8_t *p11 = row1 + (size_t)x1i * 4;
            double w00 = (1.0 - fx) * wy0;
            double w10 = fx * wy0;
            double w01 = (1.0 - fx) * wy1;
            double w11 = fx * wy1;
            double a = (p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11) / 255.0;
            if (a <= 0.01) {
                continue;
            }
            double r = p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11;
            double g = p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11;
            double b = p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11;
            apply_effects(&r, &g, &b, p);
            a *= p->alpha;
            uint8_t *dst = dst_row + (size_t)x * 4;
            if (a >= 1.0) {
                dst[0] = clamp_u8(r);
                dst[1] = clamp_u8(g);
                dst[2] = clamp_u8(b);
                dst[3] = 255;
            } else {
                blend_pixel(dst, r, g, b, a);
            }
            if (id_row != NULL && a > 0.35) {
                id_row[x] = (uint16_t)p->slot;
            }
        }
    }
}

/* Draw a costume bitmap with rotation, mirroring and effects. */
void draw_bitmap(host_render *render, const draw_params *p)
{
    if (!(fabs(p->origin_x) < 1e7 && fabs(p->origin_y) < 1e7)) {
        return; /* far off-stage; the int casts below would overflow */
    }
    if (p->angle == 0.0 && !p->mirror) {
        draw_bitmap_axis(render, p);
        return;
    }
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
            if (p->nearest) {
                /* Bitmap costume: the nearest texel, no weights. */
                int nx = (int)floor(sx + 0.5);
                int ny = (int)floor(sy + 0.5);
                if (nx < 0 || ny < 0 || nx >= p->image->w || ny >= p->image->h) {
                    continue;
                }
                const uint8_t *px = p->image->rgba + ((size_t)ny * p->image->w + nx) * 4;
                double r = px[0], g = px[1], b = px[2];
                apply_effects(&r, &g, &b, p);
                double a = px[3] / 255.0;
                if (a <= 0.01) {
                    continue;
                }
                a *= p->alpha;
                uint8_t *dst = render->canvas + ((size_t)y * render->width + x) * 4;
                if (a >= 1.0) {
                    dst[0] = clamp_u8(r);
                    dst[1] = clamp_u8(g);
                    dst[2] = clamp_u8(b);
                    dst[3] = 255;
                } else {
                    blend_pixel(dst, r, g, b, a);
                }
                if (p->write_ids && render->ids != NULL && a > 0.35) {
                    render->ids[(size_t)y * render->width + x] = (uint16_t)p->slot;
                }
                continue;
            }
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

/* True when every pixel of `img` inside the given rectangle has alpha 255. The
 * rectangle is clamped to the image; an empty rectangle is not opaque. */
int image_region_opaque(const host_image *img, int x0, int y0, int x1, int y1)
{
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > img->w) x1 = img->w;
    if (y1 > img->h) y1 = img->h;
    if (x0 >= x1 || y0 >= y1) {
        return 0;
    }
    for (int y = y0; y < y1; y++) {
        const uint8_t *row = img->rgba + ((size_t)y * (size_t)img->w + (size_t)x0) * 4;
        for (int x = x0; x < x1; x++) {
            if (row[3] != 255) {
                return 0;
            }
            row += 4;
        }
    }
    return 1;
}

/* Source pixels sampled by an output rectangle, widened by one for the bilinear
 * taps. Works for any scale and for the axis-aligned case. */
void source_rect_for(const draw_params *p, int x0, int y0, int x1, int y1, int *sx0,
                     int *sy0, int *sx1, int *sy1)
{
    double cx = p->image->w * 0.5;
    double cy = p->image->h * 0.5;
    double ax = ((double)x0 + 0.5 - p->origin_x) / p->step_x + cx - 0.5;
    double bx = ((double)(x1 - 1) + 0.5 - p->origin_x) / p->step_x + cx - 0.5;
    double ay = ((double)y0 + 0.5 - p->origin_y) / p->step_y + cy - 0.5;
    double by = ((double)(y1 - 1) + 0.5 - p->origin_y) / p->step_y + cy - 0.5;
    if (ax > bx) {
        double t = ax;
        ax = bx;
        bx = t;
    }
    if (ay > by) {
        double t = ay;
        ay = by;
        by = t;
    }
    *sx0 = (int)floor(ax) - 1;
    *sx1 = (int)ceil(bx) + 2;
    *sy0 = (int)floor(ay) - 1;
    *sy1 = (int)ceil(by) + 2;
}

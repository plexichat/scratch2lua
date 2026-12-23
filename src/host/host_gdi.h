#ifndef HOST_GDI_H
#define HOST_GDI_H

#include <stdint.h>

/* Thin GDI wrapper for drawing text and panels into an RGBA buffer. The buffer
 * is copied into a DIB section, GDI draws into it, and the result is copied
 * back with the drawn area forced opaque. */

/* CSS generic font families, resolved to a Windows face with matching metrics. */
enum {
    HOST_GDI_FAMILY_DEFAULT = 0,
    HOST_GDI_FAMILY_SANS = 1,
    HOST_GDI_FAMILY_SERIF = 2,
    HOST_GDI_FAMILY_MONO = 3
};

typedef struct host_gdi_surface {
    void *dc;
    void *bitmap;
    void *previous;
    uint8_t *bits;
    int width;
    int height;
} host_gdi_surface;

int host_gdi_attach(host_gdi_surface *surface, uint8_t *rgba, int width, int height);
void host_gdi_detach(host_gdi_surface *surface, uint8_t *rgba);

/* Opaque rectangle fill in RGBA space (no GDI involved). */
void host_gdi_fill(uint8_t *rgba, int width, int height, int x, int y, int w, int h,
                   unsigned color, int alpha);

/* Draw UTF-8 text with wrapping. Returns the height used. */
int host_gdi_text(host_gdi_surface *surface, int x, int y, int max_width, const char *utf8, int px,
                  unsigned color, int bold);

/* Draw one text run for SVG <text> content: (x, y) is the baseline position in
 * pixels, size_px the em height, anchor 0 = start, 1 = middle, 2 = end. The
 * glyphs are rasterised into a scratch coverage mask and composited over the
 * straight-alpha RGBA buffer, so transparent pixels stay transparent and the
 * colour channels are not swapped by the DIB byte order. */
void host_gdi_svg_text(uint8_t *rgba, int width, int height, double x, double y, double size_px,
                       unsigned color, unsigned stroke_color, double stroke_width_px, int bold,
                       int anchor, int family, const char *utf8);
/* Measure wrapped text without drawing. */
void host_gdi_measure(const char *utf8, int px, int max_width, int *out_width, int *out_height);

#endif

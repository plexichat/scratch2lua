#ifndef HOST_GDI_H
#define HOST_GDI_H

#include <stdint.h>

/* Thin GDI wrapper for drawing text and panels into an RGBA buffer. The buffer
 * is copied into a DIB section, GDI draws into it, and the result is copied
 * back with the drawn area forced opaque. */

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
/* Measure wrapped text without drawing. */
void host_gdi_measure(const char *utf8, int px, int max_width, int *out_width, int *out_height);

#endif

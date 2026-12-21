#ifndef S2L_VERIFY_PNGIO_H
#define S2L_VERIFY_PNGIO_H

#include <stddef.h>

/* A small RGBA8 image wrapper over vendor/stb_image.h (decode) and
 * vendor/stb_image_write.h (encode). Rows are top-down, matching PNG. */

typedef struct vimg {
    int w, h;
    unsigned char *pix; /* w * h * 4 bytes, RGBA, row-major, top-down */
} vimg;

/* Load an image and force it to RGBA. Returns 0 on success, -1 on failure
 * (reason copied into err when err is not NULL). */
int vimg_load(const char *path, vimg *out, char *err, size_t errlen);

/* Write an RGBA image as PNG. Returns 0 on success, -1 on failure. */
int vimg_save(const char *path, const vimg *img);

/* Allocate a w*h RGBA image filled with a solid colour. Returns 0 on
 * success. r, g, b in 0..255. */
int vimg_alloc_solid(vimg *out, int w, int h, int r, int g, int b);

void vimg_free(vimg *img);

#endif

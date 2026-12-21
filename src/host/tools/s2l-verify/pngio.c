/* PNG in/out for s2l-verify, on top of the vendored stb headers. */

#include "pngio.h"

#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_NO_FAILURE_STRINGS
#include "stb_image.h"
#include "stb_image_write.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int vimg_load(const char *path, vimg *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof(*out));
    int w = 0, h = 0, n = 0;
    unsigned char *data = stbi_load(path, &w, &h, &n, 4);
    if (data == NULL) {
        if (err != NULL && errlen > 0) {
            snprintf(err, errlen, "cannot load image '%s'", path);
        }
        return -1;
    }
    out->w = w;
    out->h = h;
    out->pix = data;
    return 0;
}

int vimg_save(const char *path, const vimg *img)
{
    if (img == NULL || img->pix == NULL || img->w <= 0 || img->h <= 0) {
        return -1;
    }
    return stbi_write_png(path, img->w, img->h, 4, img->pix, (ptrdiff_t)img->w * 4) == 0 ? -1 : 0;
}

int vimg_alloc_solid(vimg *out, int w, int h, int r, int g, int b)
{
    memset(out, 0, sizeof(*out));
    if (w <= 0 || h <= 0) {
        return -1;
    }
    out->w = w;
    out->h = h;
    out->pix = (unsigned char *)malloc((size_t)w * (size_t)h * 4);
    if (out->pix == NULL) {
        return -1;
    }
    for (int y = 0; y < h; y++) {
        unsigned char *row = out->pix + (size_t)y * w * 4;
        for (int x = 0; x < w; x++) {
            unsigned char *p = row + (size_t)x * 4;
            p[0] = (unsigned char)r;
            p[1] = (unsigned char)g;
            p[2] = (unsigned char)b;
            p[3] = 255;
        }
    }
    return 0;
}

void vimg_free(vimg *img)
{
    if (img == NULL) {
        return;
    }
    free(img->pix);
    memset(img, 0, sizeof(*img));
}

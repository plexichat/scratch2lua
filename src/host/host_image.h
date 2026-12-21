#ifndef HOST_IMAGE_H
#define HOST_IMAGE_H

#include <stddef.h>
#include <stdint.h>

/* A decoded bitmap: 8-bit non-premultiplied RGBA, origin top-left. */
typedef struct host_image {
    int w;
    int h;
    uint8_t *rgba;
    int is_vector; /* decoded from SVG: rasterised, resampled with smoothing */
} host_image;

/* Decode PNG/JPEG/GIF or rasterise SVG from memory.
 *
 * `scale` is the rasterisation scale for SVG (1.0 = one CSS unit per output
 * pixel). Bitmap assets ignore it and decode at their natural size.
 * `logical_w`/`logical_h` (optional) receive the asset's size in stage units:
 * the SVG's declared width/height, or the bitmap's pixel size.
 * `hint_name` is the asset name, used to pick the decoder and in messages.
 *
 * Returns 0 on success (caller frees with host_image_free) or -1 on failure
 * with a message in `err`. A malformed asset is an error, never an empty image.
 */
int host_image_load_memory(const void *data, size_t len, const char *hint_name,
                           float scale, host_image *out,
                           float *logical_w, float *logical_h,
                           char *err, size_t errlen);

void host_image_free(host_image *img);

/* Write RGBA pixels as a PNG. Returns 0 on success. */
int host_image_write_png(const char *path, const uint8_t *rgba, int w, int h);

/* Write RGB(A) pixels as a BMP for quick inspection. Returns 0 on success. */
int host_image_write_bmp(const char *path, const uint8_t *rgba, int w, int h);

#endif

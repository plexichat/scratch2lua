#include "host_image.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Only the formats Scratch projects contain; anything else is a decode error. */
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_ONLY_GIF
#define STBI_FAILURE_USERMSG
#define STB_IMAGE_IMPLEMENTATION
#include "vendor/stb_image.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "vendor/stb_image_write.h"

/* The vendored implementation trips two -Wextra heuristics in GCC; silence them
 * for this translation unit rather than editing vendored sources. */
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wsign-compare"
#pragma GCC diagnostic ignored "-Wmaybe-uninitialized"
#endif
#define NANOSVG_ALL_COLOR_KEYWORDS
#define NANOSVG_IMPLEMENTATION
#include "vendor/nanosvg.h"
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC diagnostic pop
#endif

#define NANOSVGRAST_IMPLEMENTATION
#include "vendor/nanosvgrast.h"

#define HOST_IMAGE_MAX_DIM 32768
#define HOST_IMAGE_MAX_PIXELS 268435456.0 /* 16384 x 16384 */

typedef enum img_format {
    IMG_UNKNOWN = 0,
    IMG_PNG,
    IMG_JPEG,
    IMG_GIF,
    IMG_SVG
} img_format;

static void err_set(char *err, size_t errlen, const char *name, const char *fmt, ...)
{
    char reason[256];
    va_list ap;

    if (err == NULL || errlen == 0)
        return;

    va_start(ap, fmt);
    vsnprintf(reason, sizeof reason, fmt, ap);
    va_end(ap);

    snprintf(err, errlen, "%s: %s", (name != NULL && *name != '\0') ? name : "image", reason);
}

static int contains_ci(const unsigned char *hay, size_t n, const char *needle)
{
    size_t m = strlen(needle);
    size_t i;

    if (m == 0 || n < m)
        return 0;

    for (i = 0; i + m <= n; i++) {
        size_t j = 0;
        while (j < m && (unsigned char)tolower(hay[i + j]) == (unsigned char)needle[j])
            j++;
        if (j == m)
            return 1;
    }
    return 0;
}

static img_format sniff_format(const void *data, size_t len)
{
    const unsigned char *d = (const unsigned char *)data;

    if (len >= 8 && d[0] == 0x89 && d[1] == 'P' && d[2] == 'N' && d[3] == 'G' &&
        d[4] == '\r' && d[5] == '\n' && d[6] == 0x1a && d[7] == '\n')
        return IMG_PNG;

    if (len >= 2 && d[0] == 0xff && d[1] == 0xd8)
        return IMG_JPEG;

    if (len >= 6 && (memcmp(d, "GIF87a", 6) == 0 || memcmp(d, "GIF89a", 6) == 0))
        return IMG_GIF;

    /* SVG root elements sit near the top of the file, after an optional XML
     * prolog, doctype and comments. Sniffing the whole buffer keeps files with
     * large <defs> blocks working. */
    if (contains_ci(d, len, "<svg"))
        return IMG_SVG;

    return IMG_UNKNOWN;
}

static int load_bitmap(const void *data, size_t len, img_format fmt, const char *name,
                       host_image *out, float *logical_w, float *logical_h,
                       char *err, size_t errlen)
{
    int w = 0, h = 0, channels = 0;
    stbi_uc *rgba;
    const char *why;

    if (len > (size_t)0x7fffffff) {
        err_set(err, errlen, name, "file too large (%llu bytes)", (unsigned long long)len);
        return -1;
    }

    rgba = stbi_load_from_memory((const stbi_uc *)data, (int)len, &w, &h, &channels, 4);
    if (rgba == NULL) {
        why = stbi_failure_reason();
        err_set(err, errlen, name, "%s decode failed: %s",
                fmt == IMG_PNG ? "PNG" : (fmt == IMG_JPEG ? "JPEG" : "GIF"),
                (why != NULL && *why != '\0') ? why : "invalid image data");
        return -1;
    }

    if (w <= 0 || h <= 0) {
        stbi_image_free(rgba);
        err_set(err, errlen, name, "decoded to invalid size %dx%d", w, h);
        return -1;
    }

    out->w = w;
    out->h = h;
    out->rgba = rgba;
    if (logical_w != NULL)
        *logical_w = (float)w;
    if (logical_h != NULL)
        *logical_h = (float)h;
    return 0;
}

static int load_svg(const void *data, size_t len, const char *name, float scale,
                    host_image *out, float *logical_w, float *logical_h,
                    char *err, size_t errlen)
{
    const unsigned char *src = (const unsigned char *)data;
    size_t start = 0, copy_len;
    char *text;
    NSVGimage *svg;
    NSVGrasterizer *rast;
    uint8_t *rgba;
    double lw, lh, ow, oh;
    int w, h;

    if (len >= 3 && src[0] == 0xef && src[1] == 0xbb && src[2] == 0xbf)
        start = 3;

    copy_len = len - start;
    text = (char *)malloc(copy_len + 1);
    if (text == NULL) {
        err_set(err, errlen, name, "out of memory (%llu bytes)", (unsigned long long)copy_len);
        return -1;
    }
    if (copy_len != 0)
        memcpy(text, src + start, copy_len);
    text[copy_len] = '\0';

    svg = nsvgParse(text, "px", 96.0f);
    free(text);

    if (svg == NULL) {
        err_set(err, errlen, name, "malformed SVG (parser rejected it)");
        return -1;
    }

    lw = (double)svg->width;
    lh = (double)svg->height;
    if (!isfinite(lw) || !isfinite(lh) || lw <= 0.0 || lh <= 0.0) {
        err_set(err, errlen, name, "zero-size SVG (%.4g x %.4g)", lw, lh);
        nsvgDelete(svg);
        return -1;
    }

    if (!isfinite(scale) || scale <= 0.0f) {
        if (isfinite(scale)) {
            scale = 1.0f;
        } else {
            err_set(err, errlen, name, "invalid scale");
            nsvgDelete(svg);
            return -1;
        }
    }

    ow = ceil(lw * (double)scale);
    oh = ceil(lh * (double)scale);
    if (ow < 1.0 || oh < 1.0 || ow > HOST_IMAGE_MAX_DIM || oh > HOST_IMAGE_MAX_DIM ||
        ow * oh > HOST_IMAGE_MAX_PIXELS) {
        err_set(err, errlen, name, "raster size too large (%.0f x %.0f)", ow, oh);
        nsvgDelete(svg);
        return -1;
    }

    w = (int)ow;
    h = (int)oh;

    rgba = (uint8_t *)calloc((size_t)w * (size_t)h, 4);
    if (rgba == NULL) {
        err_set(err, errlen, name, "out of memory (%dx%d RGBA)", w, h);
        nsvgDelete(svg);
        return -1;
    }

    rast = nsvgCreateRasterizer();
    if (rast == NULL) {
        free(rgba);
        err_set(err, errlen, name, "out of memory (rasterizer)");
        nsvgDelete(svg);
        return -1;
    }

    nsvgRasterize(rast, svg, 0.0f, 0.0f, scale, rgba, w, h, w * 4);
    nsvgDeleteRasterizer(rast);
    nsvgDelete(svg);

    out->w = w;
    out->h = h;
    out->rgba = rgba;
    if (logical_w != NULL)
        *logical_w = (float)lw;
    if (logical_h != NULL)
        *logical_h = (float)lh;
    return 0;
}

int host_image_load_memory(const void *data, size_t len, const char *hint_name,
                           float scale, host_image *out,
                           float *logical_w, float *logical_h,
                           char *err, size_t errlen)
{
    img_format fmt;

    if (out == NULL) {
        err_set(err, errlen, hint_name, "no output image");
        return -1;
    }

    out->w = 0;
    out->h = 0;
    out->rgba = NULL;
    if (logical_w != NULL)
        *logical_w = 0.0f;
    if (logical_h != NULL)
        *logical_h = 0.0f;

    if (data == NULL || len == 0) {
        err_set(err, errlen, hint_name, "empty input");
        return -1;
    }

    fmt = sniff_format(data, len);
    switch (fmt) {
    case IMG_PNG:
    case IMG_JPEG:
    case IMG_GIF:
        return load_bitmap(data, len, fmt, hint_name, out, logical_w, logical_h, err, errlen);
    case IMG_SVG:
        return load_svg(data, len, hint_name, scale, out, logical_w, logical_h, err, errlen);
    case IMG_UNKNOWN:
    default:
        err_set(err, errlen, hint_name, "unrecognised image data (not PNG, JPEG, GIF or SVG)");
        return -1;
    }
}

void host_image_free(host_image *img)
{
    if (img == NULL)
        return;
    free(img->rgba);
    img->rgba = NULL;
    img->w = 0;
    img->h = 0;
}

int host_image_write_png(const char *path, const uint8_t *rgba, int w, int h)
{
    if (path == NULL || rgba == NULL || w <= 0 || h <= 0)
        return -1;
    return stbi_write_png(path, w, h, 4, rgba, w * 4) != 0 ? 0 : -1;
}

int host_image_write_bmp(const char *path, const uint8_t *rgba, int w, int h)
{
    if (path == NULL || rgba == NULL || w <= 0 || h <= 0)
        return -1;
    return stbi_write_bmp(path, w, h, 4, rgba) != 0 ? 0 : -1;
}

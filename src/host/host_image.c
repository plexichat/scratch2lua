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

#include "host_gdi.h"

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

/* SVG <text> support: nanoSVG ignores text elements entirely, so digit
 * costumes rasterise as empty cells without this pass. Scan the <text>
 * elements out of the document before parsing, blank them, and draw the runs
 * through GDI once the shapes are rasterised. Only translate() transforms are
 * composed (Paint-style exports translate; deeper transforms degrade
 * position, not presence). */
typedef struct svg_text_run {
    double tx, ty;    /* composed user-unit baseline position */
    double size;      /* font-size in user units */
    unsigned color;   /* 0xRRGGBB */
    int bold;
    int anchor;       /* 0 start, 1 middle, 2 end */
    char *text;       /* owned content, tags stripped */
} svg_text_run;

static int svg_ci_prefix(const char *s, const char *prefix)
{
    size_t n = strlen(prefix);
    for (size_t i = 0; i < n; i++) {
        if (tolower((unsigned char)s[i]) != prefix[i]) {
            return 0;
        }
    }
    return 1;
}

static int svg_attr_value(const char *tag, const char *tag_end, const char *name,
                          char *out, size_t out_cap)
{
    size_t name_len = strlen(name);
    const char *p = tag;
    while (p < tag_end - (ptrdiff_t)name_len - 2) {
        if (tolower((unsigned char)p[0]) == name[0] &&
            svg_ci_prefix(p, name) && p[name_len] == '=' &&
            (p[name_len + 1] == '"' || p[name_len + 1] == '\'')) {
            char quote = p[name_len + 1];
            const char *v = p + name_len + 2;
            const char *end = v;
            while (end < tag_end && *end != quote) {
                end++;
            }
            size_t len = (size_t)(end - v);
            if (len >= out_cap) {
                len = out_cap - 1;
            }
            memcpy(out, v, len);
            out[len] = '\0';
            return 1;
        }
        p++;
    }
    return 0;
}

static void svg_parse_translate(const char *value, double *tx, double *ty)
{
    const char *tr = strstr(value, "translate(");
    if (tr != NULL) {
        double a = 0.0, b = 0.0;
        if (sscanf(tr + 10, "%lf%*[, ]%lf", &a, &b) >= 1) {
            *tx += a;
            *ty += b;
        }
        return;
    }
    const char *mx = strstr(value, "matrix(");
    if (mx != NULL) {
        double a, b, c, d, e, f;
        if (sscanf(mx + 7, "%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf",
                   &a, &b, &c, &d, &e, &f) == 6) {
            *tx += e;
            *ty += f;
        }
    }
}

static unsigned svg_parse_color(const char *value)
{
    if (value[0] == '#') {
        unsigned r = 0, g = 0, b = 0;
        if (sscanf(value + 1, "%2x%2x%2x", &r, &g, &b) == 3) {
            return (r << 16) | (g << 8) | b;
        }
        if (sscanf(value + 1, "%1x%1x%1x", &r, &g, &b) == 3) {
            return (r << 20) | (g << 16) | (b << 12) | (r << 16) | (g << 12) | (b << 8);
        }
    }
    return 0x333333;
}

static void svg_push_text(svg_text_run **runs, int *count, int *cap, double tx, double ty,
                          const char *open_tag, const char *open_end, const char *body,
                          const char *body_end)
{
    char value[256];
    svg_text_run run;
    memset(&run, 0, sizeof(run));
    run.tx = tx;
    run.ty = ty;
    run.color = 0x333333;
    if (svg_attr_value(open_tag, open_end, "transform", value, sizeof(value))) {
        svg_parse_translate(value, &run.tx, &run.ty);
    }
    if (svg_attr_value(open_tag, open_end, "font-size", value, sizeof(value))) {
        run.size = atof(value);
    }
    if (svg_attr_value(open_tag, open_end, "fill", value, sizeof(value))) {
        run.color = svg_parse_color(value);
    }
    if (svg_attr_value(open_tag, open_end, "font-weight", value, sizeof(value))) {
        run.bold = strstr(value, "bold") != NULL || strstr(value, "700") != NULL ||
                   strstr(value, "800") != NULL || strstr(value, "900") != NULL;
    }
    if (svg_attr_value(open_tag, open_end, "text-anchor", value, sizeof(value))) {
        if (strstr(value, "middle") != NULL) {
            run.anchor = 1;
        } else if (strstr(value, "end") != NULL) {
            run.anchor = 2;
        }
    }
    /* Content: keep character data, drop nested tags such as <tspan>. */
    size_t content_cap = (size_t)(body_end - body) + 1;
    run.text = (char *)malloc(content_cap);
    if (run.text == NULL) {
        return;
    }
    size_t out = 0;
    for (const char *p = body; p < body_end; p++) {
        if (*p == '<') {
            while (p < body_end && *p != '>') {
                p++;
            }
            continue;
        }
        run.text[out++] = *p;
    }
    while (out > 0 && (run.text[out - 1] == ' ' || run.text[out - 1] == '\n' ||
                       run.text[out - 1] == '\r' || run.text[out - 1] == '\t')) {
        out--;
    }
    run.text[out] = '\0';
    if (out == 0) {
        free(run.text);
        return;
    }
    if (*count == *cap) {
        int grown = *cap > 0 ? *cap * 2 : 8;
        svg_text_run *moved = (svg_text_run *)realloc(*runs, (size_t)grown * sizeof(svg_text_run));
        if (moved == NULL) {
            free(run.text);
            return;
        }
        *runs = moved;
        *cap = grown;
    }
    (*runs)[(*count)++] = run;
}

static int svg_scan_texts(char *xml, svg_text_run **out_runs, int *out_count)
{
    svg_text_run *runs = NULL;
    int count = 0, cap = 0;
    struct { double tx, ty; } stack[64];
    int depth = 0;
    const char *p = xml;
    while (*p != '\0') {
        if (*p != '<') {
            p++;
            continue;
        }
        if (svg_ci_prefix(p, "<!--")) {
            const char *end = strstr(p, "-->");
            if (end == NULL) {
                break;
            }
            p = end + 3;
            continue;
        }
        const char *tag_end = strchr(p, '>');
        if (tag_end == NULL) {
            break;
        }
        if (svg_ci_prefix(p, "<g") && (p[2] == ' ' || p[2] == '>' || p[2] == '/' || p[2] == '\n')) {
            char value[256] = "";
            if (depth < 64) {
                stack[depth].tx = 0.0;
                stack[depth].ty = 0.0;
                if (svg_attr_value(p, tag_end, "transform", value, sizeof(value))) {
                    svg_parse_translate(value, &stack[depth].tx, &stack[depth].ty);
                }
                depth++;
            }
            p = tag_end + 1;
            continue;
        }
        if (svg_ci_prefix(p, "</g")) {
            if (depth > 0) {
                depth--;
            }
            p = tag_end + 1;
            continue;
        }
        if (svg_ci_prefix(p, "<text") &&
            (p[5] == ' ' || p[5] == '>' || p[5] == '/' || p[5] == '\n')) {
            const char *close = strstr(p, "</text");
            if (close == NULL) {
                break;
            }
            const char *body = tag_end + 1;
            double tx = 0.0, ty = 0.0;
            for (int d = 0; d < depth; d++) {
                tx += stack[d].tx;
                ty += stack[d].ty;
            }
            svg_push_text(&runs, &count, &cap, tx, ty, p, tag_end, body, close);
            /* Blank the whole element so nanoSVG never sees it. */
            for (char *q = (char *)p; q < close + 7 && *q != '\0'; q++) {
                if (*q != '\n' && *q != '\r') {
                    *q = ' ';
                }
            }
            p = close + 7;
            continue;
        }
        p = tag_end + 1;
    }
    *out_runs = runs;
    *out_count = count;
    if (getenv("S2L_PROFILE") != NULL && count > 0) {
        fprintf(stderr, "svg-text: %d runs, first '%s' at (%.2f,%.2f) size %.1f color %06x\n",
                count, runs != NULL ? runs[0].text : "?", runs != NULL ? runs[0].tx : 0.0,
                runs != NULL ? runs[0].ty : 0.0, runs != NULL ? runs[0].size : 0.0,
                runs != NULL ? runs[0].color : 0u);
    }
    return 0;
}

static void svg_free_runs(svg_text_run *runs, int count)
{
    for (int i = 0; i < count; i++) {
        free(runs[i].text);
    }
    free(runs);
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

    svg_text_run *text_runs = NULL;
    int text_run_count = 0;
    svg_scan_texts(text, &text_runs, &text_run_count);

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
        svg_free_runs(text_runs, text_run_count);
            return -1;
        }
    }

    ow = ceil(lw * (double)scale);
    oh = ceil(lh * (double)scale);
    if (ow < 1.0 || oh < 1.0 || ow > HOST_IMAGE_MAX_DIM || oh > HOST_IMAGE_MAX_DIM ||
        ow * oh > HOST_IMAGE_MAX_PIXELS) {
        err_set(err, errlen, name, "raster size too large (%.0f x %.0f)", ow, oh);
        nsvgDelete(svg);
        svg_free_runs(text_runs, text_run_count);
        return -1;
    }

    w = (int)ow;
    h = (int)oh;

    rgba = (uint8_t *)calloc((size_t)w * (size_t)h, 4);
    if (rgba == NULL) {
        err_set(err, errlen, name, "out of memory (%dx%d RGBA)", w, h);
        nsvgDelete(svg);
        svg_free_runs(text_runs, text_run_count);
        return -1;
    }

    rast = nsvgCreateRasterizer();
    if (rast == NULL) {
        free(rgba);
        err_set(err, errlen, name, "out of memory (rasterizer)");
        nsvgDelete(svg);
        svg_free_runs(text_runs, text_run_count);
        return -1;
    }

    nsvgRasterize(rast, svg, 0.0f, 0.0f, scale, rgba, w, h, w * 4);
    nsvgDeleteRasterizer(rast);
    nsvgDelete(svg);

    /* Draw the <text> runs on top of the rasterised shapes: baseline at the
     * composed translate, em height and colour scaled from user units. */
    if (text_run_count > 0) {
        host_gdi_surface surface;
        if (host_gdi_attach(&surface, rgba, w, h) == 0) {
            for (int i = 0; i < text_run_count; i++) {
                host_gdi_svg_text(&surface, text_runs[i].tx * (double)scale,
                                  text_runs[i].ty * (double)scale,
                                  text_runs[i].size * (double)scale, text_runs[i].color,
                                  text_runs[i].bold, text_runs[i].anchor, text_runs[i].text);
            }
            host_gdi_detach(&surface, rgba);
        }
        svg_free_runs(text_runs, text_run_count);
    }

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
    out->is_vector = 0;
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
        out->is_vector = 1;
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

#include "host_image.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <pthread.h>
#include "host_posix.h"
#endif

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

static double profile_now(void)
{
#if defined(_WIN32)
    LARGE_INTEGER freq;
    LARGE_INTEGER counter;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&counter);
    return (double)counter.QuadPart * 1000.0 / (double)freq.QuadPart;
#else
    return host_seconds() * 1000.0;
#endif
}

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
    unsigned stroke_color;
    double stroke_width; /* stroke width in user units, 0 when no stroke */
    int bold;
    int anchor;       /* 0 start, 1 middle, 2 end */
    int family;       /* HOST_GDI_FAMILY_* */
    char *text;       /* owned content, tags stripped */
} svg_text_run;

static int svg_ci_prefix(const char *s, const char *prefix);
static int svg_attr_value(const char *tag, const char *tag_end, const char *name,
                          char *out, size_t out_cap);

typedef struct svg_image_run {
    double x, y;      /* composed user-unit top-left */
    double w, h;      /* composed user-unit size */
    uint8_t *pix;     /* decoded RGBA, w*h*4, owned */
    int pw, ph;
} svg_image_run;

/* Base64 decode of an inline data URI payload; non-alphabet bytes (whitespace,
 * '=') are skipped. Returns the decoded length or -1. */
static long svg_base64_decode(const char *in, size_t len, uint8_t *out)
{
    static signed char table[256];
    static int ready = 0;
#if defined(_WIN32)
    static SRWLOCK lock = SRWLOCK_INIT;
    AcquireSRWLockExclusive(&lock);
#else
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
#endif
    if (!ready) {
        ready = 1;
        for (int i = 0; i < 256; i++) {
            table[i] = -1;
        }
        for (int i = 0; i < 26; i++) {
            table['A' + i] = (signed char)i;
            table['a' + i] = (signed char)(26 + i);
        }
        for (int i = 0; i < 10; i++) {
            table['0' + i] = (signed char)(52 + i);
        }
        table['+'] = 62;
        table['/'] = 63;
    }
#if defined(_WIN32)
    ReleaseSRWLockExclusive(&lock);
#else
    pthread_mutex_unlock(&lock);
#endif
    long out_len = 0;
    unsigned acc = 0;
    int bits = 0;
    for (size_t i = 0; i < len; i++) {
        signed char v = table[(unsigned char)in[i]];
        if (v < 0) {
            continue;
        }
        acc = (acc << 6) | (unsigned)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[out_len++] = (uint8_t)((acc >> bits) & 0xFF);
        }
    }
    return out_len;
}

/* Collect an <image> element's raster payload: href data URI decoded with
 * stb_image. Returns 0 on success, -1 when the element has no usable payload. */
static int svg_load_image_payload(const char *open_tag, const char *open_end,
                                  svg_image_run *run)
{
    char value[64];
    if (svg_attr_value(open_tag, open_end, "xlink:href", value, sizeof(value)) == 0 &&
        svg_attr_value(open_tag, open_end, "href", value, sizeof(value)) == 0) {
        return -1;
    }
    /* A data URI may be far longer than the attribute buffer above; re-scan
     * the tag for the payload directly so large images survive. */
    const char *comma = NULL;
    for (const char *p = open_tag; p + 6 < open_end; p++) {
        if ((svg_ci_prefix(p, "xlink:href=\"") || svg_ci_prefix(p, "href=\"")) &&
            (svg_ci_prefix(p, "xlink:href=\"data:") || svg_ci_prefix(p, "href=\"data:"))) {
            comma = strchr(p, ',');
            if (comma != NULL && comma < open_end) {
                break;
            }
            comma = NULL;
        }
    }
    if (comma == NULL) {
        return -1;
    }
    size_t payload_len = (size_t)(open_end - comma - 1);
    const char *quote = strchr(comma + 1, '"');
    if (quote != NULL && quote < open_end) {
        payload_len = (size_t)(quote - comma - 1);
    }
    size_t cap = payload_len / 4 * 3 + 16;
    uint8_t *raw = (uint8_t *)malloc(cap);
    if (raw == NULL) {
        return -1;
    }
    long raw_len = svg_base64_decode(comma + 1, payload_len, raw);
    if (raw_len <= 0) {
        free(raw);
        return -1;
    }
    int pw = 0, ph = 0, channels = 0;
    uint8_t *pix = stbi_load_from_memory(raw, (int)raw_len, &pw, &ph, &channels, 4);
    free(raw);
    if (pix == NULL || pw <= 0 || ph <= 0) {
        free(pix);
        return -1;
    }
    run->pix = pix;
    run->pw = pw;
    run->ph = ph;
    return 0;
}

static void svg_free_images(svg_image_run *images, int count)
{
    for (int i = 0; i < count; i++) {
        free(images[i].pix);
    }
    free(images);
}

static int svg_ci_prefix(const char *s, const char *prefix)
{
    for (size_t i = 0; prefix[i] != '\0'; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c >= 'A' && c <= 'Z') {
            c = (unsigned char)(c + 32);
        }
        if (c != (unsigned char)prefix[i]) {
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

/* Compose a transform attribute (translate/scale/matrix, SVG order: the
 * element's own transform is applied to its coordinates first, then the
 * parent's) into an accumulated translate and scale. */
static void svg_parse_transform(const char *value, double *tx, double *ty,
                                double *sx, double *sy)
{
    const char *tr = strstr(value, "translate(");
    if (tr != NULL) {
        double a = 0.0, b = 0.0;
        if (sscanf(tr + 10, "%lf%*[, ]%lf", &a, &b) >= 1) {
            *tx += *sx * a;
            *ty += *sy * b;
        }
    }
    const char *sc = strstr(value, "scale(");
    if (sc != NULL) {
        double a = 1.0, b = 1.0;
        int n = sscanf(sc + 6, "%lf%*[, ]%lf", &a, &b);
        if (n >= 1) {
            *sx *= a;
            *sy *= n >= 2 ? b : a;
        }
    }
    const char *mx = strstr(value, "matrix(");
    if (mx != NULL) {
        double a, b, c, d, e, f;
        if (sscanf(mx + 7, "%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf%*[, ]%lf",
                   &a, &b, &c, &d, &e, &f) == 6) {
            *tx += *sx * e;
            *ty += *sy * f;
            *sx *= a;
            *sy *= d;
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

/* Generic families and the font names a browser resolves them to; the advance
 * widths have to match the browser that laid the text out. */
static int svg_parse_family(const char *value)
{
    if (strstr(value, "sans") != NULL || strstr(value, "Sans") != NULL ||
        strstr(value, "Arial") != NULL || strstr(value, "Helvetica") != NULL ||
        strstr(value, "Verdana") != NULL || strstr(value, "Tahoma") != NULL) {
        return HOST_GDI_FAMILY_SANS;
    }
    if (strstr(value, "serif") != NULL || strstr(value, "Serif") != NULL ||
        strstr(value, "Times") != NULL || strstr(value, "Georgia") != NULL) {
        return HOST_GDI_FAMILY_SERIF;
    }
    if (strstr(value, "mono") != NULL || strstr(value, "Mono") != NULL ||
        strstr(value, "Courier") != NULL || strstr(value, "Consolas") != NULL) {
        return HOST_GDI_FAMILY_MONO;
    }
    return HOST_GDI_FAMILY_DEFAULT;
}

/* font-family may sit on the element or inside its style="..." declaration. */
static int svg_text_family(const char *open_tag, const char *open_end, char *value, size_t cap)
{
    if (svg_attr_value(open_tag, open_end, "font-family", value, cap)) {
        return svg_parse_family(value);
    }
    if (svg_attr_value(open_tag, open_end, "style", value, cap)) {
        const char *found = strstr(value, "font-family");
        if (found != NULL) {
            const char *colon = strchr(found, ':');
            if (colon != NULL) {
                return svg_parse_family(colon + 1);
            }
        }
    }
    return HOST_GDI_FAMILY_DEFAULT;
}

static void svg_push_text(svg_text_run **runs, int *count, int *cap, double tx, double ty,
                          double sx, double sy, const char *open_tag, const char *open_end,
                          const char *body, const char *body_end)
{
    char value[256];
    svg_text_run run;
    memset(&run, 0, sizeof(run));
    run.tx = tx;
    run.ty = ty;
    run.color = 0x333333;
    if (svg_attr_value(open_tag, open_end, "transform", value, sizeof(value))) {
        svg_parse_transform(value, &run.tx, &run.ty, &sx, &sy);
    }
    if (svg_attr_value(open_tag, open_end, "font-size", value, sizeof(value))) {
        run.size = atof(value) * sx;
    }
    if (svg_attr_value(open_tag, open_end, "fill", value, sizeof(value))) {
        run.color = svg_parse_color(value);
    }
    if (svg_attr_value(open_tag, open_end, "stroke", value, sizeof(value)) &&
        strstr(value, "none") == NULL && strstr(value, "None") == NULL) {
        run.stroke_color = svg_parse_color(value);
        run.stroke_width = 1.0;
        if (svg_attr_value(open_tag, open_end, "stroke-width", value, sizeof(value)) &&
            atof(value) > 0.0) run.stroke_width = atof(value);
        run.stroke_width *= sx;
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
    run.family = svg_text_family(open_tag, open_end, value, sizeof(value));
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

static int svg_scan_texts(char *xml, svg_text_run **out_runs, int *out_count,
                          svg_image_run **out_images, int *out_image_count)
{
    svg_text_run *runs = NULL;
    int count = 0, cap = 0;
    svg_image_run *images = NULL;
    int image_count = 0, image_cap = 0;
    struct { double tx, ty, sx, sy; } stack[64];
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
                double ptx = 0.0, pty = 0.0, psx = 1.0, psy = 1.0;
                if (depth > 0) {
                    ptx = stack[depth - 1].tx;
                    pty = stack[depth - 1].ty;
                    psx = stack[depth - 1].sx;
                    psy = stack[depth - 1].sy;
                }
                stack[depth].tx = ptx;
                stack[depth].ty = pty;
                stack[depth].sx = psx;
                stack[depth].sy = psy;
                if (svg_attr_value(p, tag_end, "transform", value, sizeof(value))) {
                    svg_parse_transform(value, &stack[depth].tx, &stack[depth].ty,
                                        &stack[depth].sx, &stack[depth].sy);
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
        if (svg_ci_prefix(p, "<image") &&
            (p[6] == ' ' || p[6] == '>' || p[6] == '/' || p[6] == '\n')) {
            int self_closed = tag_end[-1] == '/';
            const char *element_end = self_closed ? tag_end + 1 : NULL;
            if (!self_closed) {
                /* The element may span until the matching "</image>"; the
                 * href lives in the open tag either way. */
                const char *close = strstr(p, "</image");
                element_end = close != NULL ? close + 8 : tag_end + 1;
            }
            /* stack[d] holds the transform composed from the root down to
             * depth d, so the element's context is the top of the stack. */
            double ctx = 0.0, cty = 0.0, csx = 1.0, csy = 1.0;
            if (depth > 0) {
                ctx = stack[depth - 1].tx;
                cty = stack[depth - 1].ty;
                csx = stack[depth - 1].sx;
                csy = stack[depth - 1].sy;
            }
            svg_image_run run;
            memset(&run, 0, sizeof(run));
            char value[256];
            /* The element's own transform applies to its x/y/width/height
             * (SVG composes parent context first, then the element). */
            if (svg_attr_value(p, tag_end, "transform", value, sizeof(value))) {
                svg_parse_transform(value, &ctx, &cty, &csx, &csy);
            }
            double ox = 0.0, oy = 0.0, ow = 0.0, oh = 0.0;
            if (svg_attr_value(p, tag_end, "x", value, sizeof(value))) {
                ox = atof(value);
            }
            if (svg_attr_value(p, tag_end, "y", value, sizeof(value))) {
                oy = atof(value);
            }
            if (svg_attr_value(p, tag_end, "width", value, sizeof(value))) {
                ow = atof(value);
            }
            if (svg_attr_value(p, tag_end, "height", value, sizeof(value))) {
                oh = atof(value);
            }
            int usable = ow > 0.0 && oh > 0.0 &&
                         svg_load_image_payload(p, tag_end, &run) == 0;
            if (usable) {
                run.x = ctx + csx * ox;
                run.y = cty + csy * oy;
                run.w = csx * ow;
                run.h = csy * oh;
                if (image_count == image_cap) {
                    int grown = image_cap > 0 ? image_cap * 2 : 4;
                    svg_image_run *moved =
                        (svg_image_run *)realloc(images, (size_t)grown * sizeof(svg_image_run));
                    if (moved == NULL) {
                        free(run.pix);
                    } else {
                        images = moved;
                        image_cap = grown;
                        images[image_count++] = run;
                    }
                } else {
                    images[image_count++] = run;
                }
            }
            /* Blank the whole element so nanoSVG never sees it. */
            for (char *q = (char *)p; q < element_end && *q != '\0'; q++) {
                if (*q != '\n' && *q != '\r') {
                    *q = ' ';
                }
            }
            p = element_end;
            continue;
        }
        if (svg_ci_prefix(p, "<text") &&
            (p[5] == ' ' || p[5] == '>' || p[5] == '/' || p[5] == '\n')) {
            const char *close = strstr(p, "</text");
            if (close == NULL) {
                break;
            }
            const char *body = tag_end + 1;
            /* stack[d] holds the transform composed from the root down to
             * depth d, so the text's context is the top of the stack. */
            double ctx = 0.0, cty = 0.0, csx = 1.0, csy = 1.0;
            if (depth > 0) {
                ctx = stack[depth - 1].tx;
                cty = stack[depth - 1].ty;
                csx = stack[depth - 1].sx;
                csy = stack[depth - 1].sy;
            }
            svg_push_text(&runs, &count, &cap, ctx, cty, csx, csy, p, tag_end, body, close);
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
    *out_images = images;
    *out_image_count = image_count;
    if (getenv("S2L_PROFILE") != NULL && count > 0) {
        fprintf(stderr, "svg-text: %d runs, first '%s' at (%.2f,%.2f) size %.1f color %06x\n",
                count, runs != NULL ? runs[0].text : "?", runs != NULL ? runs[0].tx : 0.0,
                runs != NULL ? runs[0].ty : 0.0, runs != NULL ? runs[0].size : 0.0,
                runs != NULL ? runs[0].color : 0u);
    }
    if (getenv("S2L_PROFILE") != NULL) {
        fprintf(stderr, "svg-image: %d image runs", image_count);
        if (image_count > 0 && images != NULL) {
            fprintf(stderr, ", first at (%.1f,%.1f) %.1fx%.1f from %dx%d px",
                    images[0].x, images[0].y, images[0].w, images[0].h, images[0].pw,
                    images[0].ph);
        }
        fprintf(stderr, "\n");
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

static unsigned char image_clamp_u8(double v)
{
    if (v <= 0.0) {
        return 0;
    }
    if (v >= 255.0) {
        return 255;
    }
    return (unsigned char)(v + 0.5);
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

    int profile = getenv("S2L_PROFILE") != NULL;
    double pt0 = profile ? profile_now() : 0.0;
    svg_text_run *text_runs = NULL;
    int text_run_count = 0;
    svg_image_run *image_runs = NULL;
    int image_run_count = 0;
    svg_scan_texts(text, &text_runs, &text_run_count, &image_runs, &image_run_count);
    double pt1 = profile ? profile_now() : 0.0;

    svg = nsvgParse(text, "px", 96.0f);
    double pt2 = profile ? profile_now() : 0.0;
    free(text);

    if (svg == NULL) {
        err_set(err, errlen, name, "malformed SVG (parser rejected it)");
        return -1;
    }

    lw = (double)svg->width;
    lh = (double)svg->height;
    if (isfinite(lw) && isfinite(lh) && (lw <= 0.0 || lh <= 0.0)) {
        /* Scratch exports an empty costume as width="0" height="0" and draws
         * nothing for it; a zero-size costume is not a decode failure, so hand
         * back a transparent 1x1 image with a zero logical size and let the
         * renderers skip it. */
        uint8_t *blank = (uint8_t *)calloc(4, 1);
        if (blank == NULL) {
            err_set(err, errlen, name, "out of memory (empty SVG)");
            nsvgDelete(svg);
            return -1;
        }
        nsvgDelete(svg);
        out->w = 1;
        out->h = 1;
        out->rgba = blank;
        out->is_vector = 1;
        if (logical_w != NULL)
            *logical_w = 0.0f;
        if (logical_h != NULL)
            *logical_h = 0.0f;
        return 0;
    }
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
            svg_free_images(image_runs, image_run_count);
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
        svg_free_images(image_runs, image_run_count);
        return -1;
    }

    w = (int)ow;
    h = (int)oh;

    rgba = (uint8_t *)calloc((size_t)w * (size_t)h, 4);
    if (rgba == NULL) {
        err_set(err, errlen, name, "out of memory (%dx%d RGBA)", w, h);
        nsvgDelete(svg);
        svg_free_runs(text_runs, text_run_count);
        svg_free_images(image_runs, image_run_count);
        return -1;
    }

    rast = nsvgCreateRasterizer();
    if (rast == NULL) {
        free(rgba);
        err_set(err, errlen, name, "out of memory (rasterizer)");
        nsvgDelete(svg);
        svg_free_runs(text_runs, text_run_count);
        svg_free_images(image_runs, image_run_count);
        return -1;
    }

    nsvgRasterize(rast, svg, 0.0f, 0.0f, scale, rgba, w, h, w * 4);
    double pt3 = profile ? profile_now() : 0.0;
    nsvgDeleteRasterizer(rast);
    nsvgDelete(svg);

    /* Composite the <image> runs over the rasterised shapes: the embedded
     * raster at its composed position and size, bilinear-sampled like a
     * browser rasterises image elements. */
    for (int i = 0; i < image_run_count; i++) {
        const svg_image_run *img = &image_runs[i];
        double x0 = img->x * (double)scale;
        double y0 = img->y * (double)scale;
        double x1 = x0 + img->w * (double)scale;
        double y1 = y0 + img->h * (double)scale;
        if (x1 <= 0.0 || y1 <= 0.0 || x0 >= (double)w || y0 >= (double)h) {
            continue;
        }
        int bx0 = x0 < 0.0 ? 0 : (int)x0;
        int by0 = y0 < 0.0 ? 0 : (int)y0;
        int bx1 = x1 > (double)w ? w : (int)ceil(x1);
        int by1 = y1 > (double)h ? h : (int)ceil(y1);
        double inv_w = (double)img->pw / (x1 - x0);
        double inv_h = (double)img->ph / (y1 - y0);
        int span = bx1 - bx0;
        int *col_x0 = (int *)malloc((size_t)span * sizeof(int));
        int *col_x1 = (int *)malloc((size_t)span * sizeof(int));
        double *col_fx = (double *)malloc((size_t)span * sizeof(double));
        double *col_omfx = (double *)malloc((size_t)span * sizeof(double));
        if (col_x0 == NULL || col_x1 == NULL || col_fx == NULL || col_omfx == NULL) {
            free(col_x0);
            free(col_x1);
            free(col_fx);
            free(col_omfx);
            continue;
        }
        for (int x = bx0; x < bx1; x++) {
            int k = x - bx0;
            double sx = ((double)x + 0.5 - x0) * inv_w - 0.5;
            int ix = (int)floor(sx);
            col_fx[k] = sx - (double)ix;
            col_omfx[k] = 1.0 - col_fx[k];
            col_x0[k] = ix < 0 ? 0 : (ix >= img->pw ? img->pw - 1 : ix);
            col_x1[k] = ix + 1 < 0 ? 0 : (ix + 1 >= img->pw ? img->pw - 1 : ix + 1);
        }
        for (int y = by0; y < by1; y++) {
            double sy = ((double)y + 0.5 - y0) * inv_h - 0.5;
            int iy = (int)floor(sy);
            double fy = sy - (double)iy;
            double omfy = 1.0 - fy;
            int y0i = iy < 0 ? 0 : (iy >= img->ph ? img->ph - 1 : iy);
            int y1i = iy + 1 < 0 ? 0 : (iy + 1 >= img->ph ? img->ph - 1 : iy + 1);
            const uint8_t *row0 = img->pix + (size_t)y0i * (size_t)img->pw * 4;
            const uint8_t *row1 = img->pix + (size_t)y1i * (size_t)img->pw * 4;
            uint8_t *dst = rgba + ((size_t)y * (size_t)w + (size_t)bx0) * 4;
            for (int x = bx0; x < bx1; x++, dst += 4) {
                int k = x - bx0;
                double fx = col_fx[k];
                double omfx = col_omfx[k];
                const uint8_t *p00 = row0 + (size_t)col_x0[k] * 4;
                const uint8_t *p10 = row0 + (size_t)col_x1[k] * 4;
                const uint8_t *p01 = row1 + (size_t)col_x0[k] * 4;
                const uint8_t *p11 = row1 + (size_t)col_x1[k] * 4;
                double w00 = omfx * omfy;
                double w10 = fx * omfy;
                double w01 = omfx * fy;
                double w11 = fx * fy;
                double a = (p00[3] * w00 + p10[3] * w10 + p01[3] * w01 + p11[3] * w11) / 255.0;
                if (a <= 0.004) {
                    continue;
                }
                double r = (p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11) * a;
                double g = (p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11) * a;
                double b = (p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11) * a;
                double inv = 1.0 - a;
                dst[0] = image_clamp_u8(r + dst[0] * inv);
                dst[1] = image_clamp_u8(g + dst[1] * inv);
                dst[2] = image_clamp_u8(b + dst[2] * inv);
                dst[3] = image_clamp_u8(255.0 * (a + (dst[3] / 255.0) * inv));
            }
        }
        free(col_x0);
        free(col_x1);
        free(col_fx);
        free(col_omfx);
    }
    double pt4 = profile ? profile_now() : 0.0;
    svg_free_images(image_runs, image_run_count);
    image_runs = NULL;
    image_run_count = 0;

    /* Draw the <text> runs on top of the rasterised shapes: baseline at the
     * composed translate, em height and colour scaled from user units. */
    if (text_run_count > 0) {
        for (int i = 0; i < text_run_count; i++) {
            host_gdi_svg_text(rgba, w, h, text_runs[i].tx * (double)scale,
                              text_runs[i].ty * (double)scale, text_runs[i].size * (double)scale,
                              text_runs[i].color, text_runs[i].stroke_color,
                              text_runs[i].stroke_width * (double)scale, text_runs[i].bold,
                              text_runs[i].anchor, text_runs[i].family, text_runs[i].text);
        }
        svg_free_runs(text_runs, text_run_count);
    }
    if (profile) {
        double pt5 = profile_now();
        fprintf(stderr,
                "svg-load: %s %dx%d scan %.3f parse %.3f raster %.3f image %.3f text %.3f ms\n",
                name != NULL ? name : "?", w, h, pt1 - pt0, pt2 - pt1, pt3 - pt2, pt4 - pt3,
                pt5 - pt4);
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

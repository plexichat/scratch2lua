#include "host_gdi.h"

#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_posix.h"

#define STB_TRUETYPE_IMPLEMENTATION
#include "vendor/stb_truetype.h"

/* Text rendering for the Linux host: the interface in host_gdi.h, drawn with
 * stb_truetype over the system's Liberation fonts (metric-compatible with
 * Arial, Times New Roman and Courier New, the faces the Win32 build asks GDI
 * for) and DejaVu Sans for glyphs Liberation lacks. Buffers are straight-alpha
 * RGBA, so drawing composites glyph coverage over the existing pixels. */

enum {
    FACE_DEFAULT_R = 0,
    FACE_DEFAULT_B,
    FACE_SANS_R,
    FACE_SANS_B,
    FACE_SERIF_R,
    FACE_SERIF_B,
    FACE_MONO_R,
    FACE_MONO_B,
    FACE_FALLBACK,
    FACE_COUNT
};

static const char *const FACE_FILES[FACE_COUNT] = {
    "LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf",
    "LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf",
    "LiberationSerif-Regular.ttf", "LiberationSerif-Bold.ttf",
    "LiberationMono-Regular.ttf", "LiberationMono-Bold.ttf",
    "DejaVuSans.ttf",
};

static const char *const FONT_DIRS[] = {
    "/usr/share/fonts/liberation-sans-fonts",
    "/usr/share/fonts/liberation-serif-fonts",
    "/usr/share/fonts/liberation-mono-fonts",
    "/usr/share/fonts/truetype/liberation",
    "/usr/share/fonts/truetype/liberation2",
    "/usr/share/fonts/liberation",
    "/usr/share/fonts/dejavu",
    "/usr/share/fonts/truetype/dejavu",
    "/usr/share/fonts/TTF",
    "/usr/share/fonts/noto",
    "/usr/share/fonts/google-noto",
    "/usr/share/fonts/truetype",
};

typedef struct gdi_face {
    uint8_t *data;
    stbtt_fontinfo info;
    int state; /* 0 untried, 1 loaded, -1 unavailable */
} gdi_face;

static pthread_mutex_t g_face_lock = PTHREAD_MUTEX_INITIALIZER;
static gdi_face g_faces[FACE_COUNT];

static int read_file(const char *path, uint8_t **out, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        return -1;
    }
    long size = ftell(file);
    rewind(file);
    if (size <= 0) {
        fclose(file);
        return -1;
    }
    uint8_t *data = (uint8_t *)malloc((size_t)size);
    if (data == NULL) {
        fclose(file);
        return -1;
    }
    if (fread(data, 1, (size_t)size, file) != (size_t)size) {
        free(data);
        fclose(file);
        return -1;
    }
    fclose(file);
    *out = data;
    *out_len = (size_t)size;
    return 0;
}

static gdi_face *face_get(int index)
{
    if (index < 0 || index >= FACE_COUNT) {
        return NULL;
    }
    pthread_mutex_lock(&g_face_lock);
    gdi_face *face = &g_faces[index];
    if (face->state == 0) {
        face->state = -1;
        char dirs[24][1024];
        int dir_count = 0;
        const char *env = getenv("S2L_FONT_DIR");
        if (env != NULL && env[0] != '\0') {
            snprintf(dirs[dir_count++], sizeof(dirs[0]), "%s", env);
        }
        char exe[MAX_PATH];
        if (host_exe_dir(exe, sizeof(exe)) == 0) {
            char local[1200];
            host_path_join(local, sizeof(local), exe, "fonts");
            snprintf(dirs[dir_count++], sizeof(dirs[0]), "%s", local);
        }
        for (size_t i = 0; i < sizeof(FONT_DIRS) / sizeof(FONT_DIRS[0]) && dir_count < 24; i++) {
            snprintf(dirs[dir_count++], sizeof(dirs[0]), "%s", FONT_DIRS[i]);
        }
        for (int i = 0; i < dir_count; i++) {
            char path[1200];
            if (host_path_join(path, sizeof(path), dirs[i], FACE_FILES[index]) != 0) {
                continue;
            }
            uint8_t *data = NULL;
            size_t len = 0;
            if (read_file(path, &data, &len) != 0) {
                continue;
            }
            int offset = stbtt_GetFontOffsetForIndex(data, 0);
            if (offset >= 0 && stbtt_InitFont(&face->info, data, offset)) {
                face->data = data;
                face->state = 1;
                break;
            }
            free(data);
        }
    }
    pthread_mutex_unlock(&g_face_lock);
    return face->state == 1 ? face : NULL;
}

static gdi_face *pick_face(int bold, int family)
{
    int index;
    switch (family) {
    case HOST_GDI_FAMILY_SANS:
        index = bold ? FACE_SANS_B : FACE_SANS_R;
        break;
    case HOST_GDI_FAMILY_SERIF:
        index = bold ? FACE_SERIF_B : FACE_SERIF_R;
        break;
    case HOST_GDI_FAMILY_MONO:
        index = bold ? FACE_MONO_B : FACE_MONO_R;
        break;
    default:
        index = bold ? FACE_DEFAULT_B : FACE_DEFAULT_R;
        break;
    }
    gdi_face *face = face_get(index);
    if (face == NULL && bold) {
        face = pick_face(0, family);
    }
    if (face == NULL) {
        face = face_get(FACE_SANS_R);
    }
    if (face == NULL) {
        face = face_get(FACE_DEFAULT_R);
    }
    return face;
}

static float face_scale(gdi_face *face, int px)
{
    if (px < 1) {
        px = 1;
    }
    return stbtt_ScaleForPixelHeight(&face->info, (float)px);
}

static void face_metrics(gdi_face *face, int px, float *scale, float *ascent, float *line_height)
{
    float s = face_scale(face, px);
    int a = 0, d = 0, g = 0;
    stbtt_GetFontVMetrics(&face->info, &a, &d, &g);
    float lh = (float)(a - d + g) * s;
    if (lh < (float)px) {
        lh = (float)px;
    }
    if (scale != NULL) {
        *scale = s;
    }
    if (ascent != NULL) {
        *ascent = (float)a * s;
    }
    if (line_height != NULL) {
        *line_height = ceilf(lh);
    }
}

/* Decode one UTF-8 sequence. Returns 1 and sets *cp, or 0 at the end. Invalid
 * bytes advance one byte and decode as U+FFFD. */
static int utf8_next(const char *text, size_t len, size_t *pos, unsigned *cp)
{
    const unsigned char *s = (const unsigned char *)text;
    if (*pos >= len) {
        return 0;
    }
    unsigned char c = s[*pos];
    if (c < 0x80) {
        *cp = c;
        (*pos)++;
        return 1;
    }
    int extra = 0;
    unsigned value = 0;
    if ((c & 0xE0) == 0xC0) {
        extra = 1;
        value = c & 0x1F;
    } else if ((c & 0xF0) == 0xE0) {
        extra = 2;
        value = c & 0x0F;
    } else if ((c & 0xF8) == 0xF0) {
        extra = 3;
        value = c & 0x07;
    } else {
        *cp = 0xFFFD;
        (*pos)++;
        return 1;
    }
    if (*pos + (size_t)extra >= len) {
        *cp = 0xFFFD;
        (*pos)++;
        return 1;
    }
    for (int i = 1; i <= extra; i++) {
        unsigned char cc = s[*pos + (size_t)i];
        if ((cc & 0xC0) != 0x80) {
            *cp = 0xFFFD;
            (*pos)++;
            return 1;
        }
        value = (value << 6) | (cc & 0x3F);
    }
    *pos += (size_t)extra + 1;
    *cp = value;
    return 1;
}

/* Resolve the face that has a glyph for cp: the primary face when it covers
 * the codepoint, otherwise the fallback face, otherwise the primary face's
 * .notdef. */
static gdi_face *glyph_face(gdi_face *primary, unsigned cp, int *glyph)
{
    int gid = stbtt_FindGlyphIndex(&primary->info, (int)cp);
    if (gid != 0) {
        *glyph = gid;
        return primary;
    }
    gdi_face *fallback = face_get(FACE_FALLBACK);
    if (fallback != NULL) {
        int fgid = stbtt_FindGlyphIndex(&fallback->info, (int)cp);
        if (fgid != 0) {
            *glyph = fgid;
            return fallback;
        }
    }
    *glyph = 0;
    return primary;
}

static double run_advance(gdi_face *primary, int px, const char *text, size_t len)
{
    size_t pos = 0;
    unsigned cp = 0;
    double advance = 0.0;
    while (utf8_next(text, len, &pos, &cp)) {
        int gid = 0;
        gdi_face *face = glyph_face(primary, cp, &gid);
        int adv = 0, lsb = 0;
        stbtt_GetGlyphHMetrics(&face->info, gid, &adv, &lsb);
        advance += (double)adv * (double)face_scale(face, px);
    }
    return advance;
}

static void composite_opaque(uint8_t *rgba, int width, int height, int left, int top, int bw,
                             int bh, const uint8_t *mask, int stride, unsigned color)
{
    double sr = (double)((color >> 16) & 0xFF);
    double sg = (double)((color >> 8) & 0xFF);
    double sb = (double)(color & 0xFF);
    for (int row = 0; row < bh; row++) {
        int y = top + row;
        if (y < 0 || y >= height) {
            continue;
        }
        const uint8_t *mrow = mask + (size_t)row * (size_t)stride;
        for (int col = 0; col < bw; col++) {
            unsigned coverage = mrow[col];
            if (coverage == 0) {
                continue;
            }
            int x = left + col;
            if (x < 0 || x >= width) {
                continue;
            }
            double a = (double)coverage / 255.0;
            uint8_t *d = rgba + ((size_t)y * (size_t)width + (size_t)x) * 4;
            d[0] = (uint8_t)(sr * a + (double)d[0] * (1.0 - a) + 0.5);
            d[1] = (uint8_t)(sg * a + (double)d[1] * (1.0 - a) + 0.5);
            d[2] = (uint8_t)(sb * a + (double)d[2] * (1.0 - a) + 0.5);
            d[3] = 255;
        }
    }
}

/* Draw one glyph run with its baseline at baseline_y, starting at pen_x
 * (fractional). Returns the advance. */
static double draw_run(uint8_t *rgba, int width, int height, gdi_face *primary, int px, double pen_x,
                       double baseline_y, const char *text, size_t len, unsigned color)
{
    size_t pos = 0;
    unsigned cp = 0;
    while (utf8_next(text, len, &pos, &cp)) {
        int gid = 0;
        gdi_face *face = glyph_face(primary, cp, &gid);
        float scale = face_scale(face, px);
        int adv = 0, lsb = 0;
        stbtt_GetGlyphHMetrics(&face->info, gid, &adv, &lsb);
        double base_x = floor(pen_x);
        float shift_x = (float)(pen_x - base_x);
        int gw = 0, gh = 0, xoff = 0, yoff = 0;
        unsigned char *bitmap =
            stbtt_GetGlyphBitmapSubpixel(&face->info, scale, scale, shift_x, 0.0f, gid, &gw, &gh,
                                         &xoff, &yoff);
        if (bitmap != NULL) {
            int base_y = (int)floor(baseline_y);
            composite_opaque(rgba, width, height, (int)base_x + xoff, base_y + yoff, gw, gh, bitmap,
                             gw, color);
            stbtt_FreeBitmap(bitmap, face->info.userdata);
        }
        pen_x += (double)adv * (double)scale;
    }
    return pen_x;
}

/* Greedy word wrap: returns the number of lines and the widest line. When
 * draw is true each line is drawn at x, y + index * line_height. */
typedef struct wrap_result {
    int lines;
    int max_width;
} wrap_result;

static wrap_result wrap_text(uint8_t *rgba, int width, int height, gdi_face *face, int px,
                             int x, int y, int max_width, const char *utf8, unsigned color,
                             int draw)
{
    wrap_result result;
    result.lines = 0;
    result.max_width = 0;
    if (face == NULL || utf8 == NULL || utf8[0] == '\0') {
        return result;
    }
    float scale = 0.0f, ascent = 0.0f, line_height = 0.0f;
    face_metrics(face, px, &scale, &ascent, &line_height);
    int lh = (int)line_height;
    size_t len = strlen(utf8);
    int line_index = 0;
    double line_x = 0.0;
    int line_started = 0;
    size_t line_start = 0;
    size_t line_end = 0;
    size_t para = 0;
    while (para <= len) {
        size_t para_end = para;
        while (para_end < len && utf8[para_end] != '\n') {
            para_end++;
        }
        size_t cursor = para;
        while (cursor <= para_end) {
            while (cursor < para_end && utf8[cursor] == ' ') {
                cursor++;
            }
            if (cursor >= para_end) {
                break;
            }
            size_t word_end = cursor;
            while (word_end < para_end && utf8[word_end] != ' ') {
                word_end++;
            }
            double word_w = run_advance(face, px, utf8 + cursor, word_end - cursor);
            if (!line_started) {
                line_start = cursor;
                line_end = word_end;
                line_x = word_w;
                line_started = 1;
                /* A single word wider than the line breaks at characters. */
                while (line_x > (double)max_width && line_end > line_start) {
                    size_t fit = line_start;
                    size_t scan = line_start;
                    double best = 0.0;
                    while (scan < word_end) {
                        size_t next = scan;
                        unsigned cp = 0;
                        utf8_next(utf8, word_end, &next, &cp);
                        double w = run_advance(face, px, utf8 + line_start, next - line_start);
                        if (w > (double)max_width && fit > line_start) {
                            break;
                        }
                        fit = next;
                        best = w;
                        if (w > (double)max_width) {
                            break;
                        }
                        scan = next;
                    }
                    if (fit <= line_start) {
                        fit = line_start + 1;
                    }
                    if (draw) {
                        draw_run(rgba, width, height, face, px, (double)x, (double)y + line_index * lh + ascent,
                                 utf8 + line_start, fit - line_start, color);
                    }
                    if ((int)best > result.max_width) {
                        result.max_width = (int)best;
                    }
                    line_index++;
                    line_start = fit;
                    line_end = word_end;
                    line_x = run_advance(face, px, utf8 + line_start, line_end - line_start);
                }
            } else {
                double space_w = run_advance(face, px, " ", 1);
                double candidate = line_x + space_w + word_w;
                if (candidate > (double)max_width) {
                    if (draw) {
                        draw_run(rgba, width, height, face, px, (double)x, (double)y + line_index * lh + ascent,
                                 utf8 + line_start, line_end - line_start, color);
                    }
                    if ((int)line_x > result.max_width) {
                        result.max_width = (int)line_x;
                    }
                    line_index++;
                    line_start = cursor;
                    line_end = word_end;
                    line_x = word_w;
                } else {
                    line_end = word_end;
                    line_x = candidate;
                }
            }
            cursor = word_end;
        }
        if (line_started) {
            if (draw) {
                draw_run(rgba, width, height, face, px, (double)x, (double)y + line_index * lh + ascent,
                         utf8 + line_start, line_end - line_start, color);
            }
            if ((int)line_x > result.max_width) {
                result.max_width = (int)line_x;
            }
            line_index++;
            line_started = 0;
        }
        if (para_end >= len) {
            break;
        }
        para = para_end + 1;
        if (para == len) {
            /* Trailing newline: one more empty line is not drawn. */
            break;
        }
    }
    result.lines = line_index;
    return result;
}

int host_gdi_attach(host_gdi_surface *surface, uint8_t *rgba, int width, int height)
{
    memset(surface, 0, sizeof(*surface));
    if (rgba == NULL || width <= 0 || height <= 0) {
        return -1;
    }
    surface->bits = rgba;
    surface->width = width;
    surface->height = height;
    surface->dc = (void *)1; /* attached marker; Win32 stores a DC here */
    return 0;
}

void host_gdi_detach(host_gdi_surface *surface, uint8_t *rgba)
{
    (void)rgba;
    if (surface == NULL) {
        return;
    }
    surface->bits = NULL;
    surface->dc = NULL;
}

void host_gdi_fill(uint8_t *rgba, int width, int height, int x, int y, int w, int h,
                   unsigned color, int alpha)
{
    if (x < 0) {
        w += x;
        x = 0;
    }
    if (y < 0) {
        h += y;
        y = 0;
    }
    if (x + w > width) {
        w = width - x;
    }
    if (y + h > height) {
        h = height - y;
    }
    if (w <= 0 || h <= 0) {
        return;
    }
    uint8_t r = (uint8_t)((color >> 16) & 0xFF);
    uint8_t g = (uint8_t)((color >> 8) & 0xFF);
    uint8_t b = (uint8_t)(color & 0xFF);
    for (int row = y; row < y + h; row++) {
        uint8_t *pixel = rgba + ((size_t)row * width + x) * 4;
        for (int col = 0; col < w; col++) {
            if (alpha >= 255) {
                pixel[0] = r;
                pixel[1] = g;
                pixel[2] = b;
                pixel[3] = 255;
            } else {
                double a = alpha / 255.0;
                pixel[0] = (uint8_t)(r * a + pixel[0] * (1 - a));
                pixel[1] = (uint8_t)(g * a + pixel[1] * (1 - a));
                pixel[2] = (uint8_t)(b * a + pixel[2] * (1 - a));
                pixel[3] = 255;
            }
            pixel += 4;
        }
    }
}

static void force_opaque(uint8_t *rgba, int width, int height, int left, int top, int right,
                         int bottom)
{
    if (left < 0) {
        left = 0;
    }
    if (top < 0) {
        top = 0;
    }
    if (right > width) {
        right = width;
    }
    if (bottom > height) {
        bottom = height;
    }
    for (int row = top; row < bottom; row++) {
        uint8_t *pixel = rgba + ((size_t)row * (size_t)width + (size_t)left) * 4;
        for (int col = left; col < right; col++) {
            pixel[3] = 255;
            pixel += 4;
        }
    }
}

void host_gdi_measure(const char *utf8, int px, int max_width, int *out_width, int *out_height)
{
    *out_width = 0;
    *out_height = 0;
    if (utf8 == NULL || utf8[0] == '\0') {
        return;
    }
    gdi_face *face = pick_face(0, HOST_GDI_FAMILY_DEFAULT);
    if (face == NULL) {
        return;
    }
    float line_height = 0.0f;
    face_metrics(face, px, NULL, NULL, &line_height);
    wrap_result wrapped =
        wrap_text(NULL, 0, 0, face, px, 0, 0, max_width > 0 ? max_width : 4096, utf8, 0, 0);
    *out_width = wrapped.max_width;
    *out_height = (int)(wrapped.lines * (int)line_height);
}

void host_gdi_measure_begin(host_gdi_measure_ctx *ctx, int px, int bold, int family)
{
    memset(ctx, 0, sizeof(*ctx));
    ctx->px = px;
    ctx->bold = bold;
    ctx->family = family;
    if (pick_face(bold, family) != NULL) {
        ctx->dc = (void *)1;
    }
}

int host_gdi_measure_text(host_gdi_measure_ctx *ctx, const char *utf8, int *out_width,
                          int *out_height)
{
    *out_width = 0;
    *out_height = 0;
    if (ctx == NULL || ctx->dc == NULL) {
        return -1;
    }
    gdi_face *face = pick_face(ctx->bold, ctx->family);
    if (face == NULL) {
        return -1;
    }
    float ascent = 0.0f, line_height = 0.0f;
    face_metrics(face, ctx->px, NULL, &ascent, &line_height);
    if (utf8 == NULL || utf8[0] == '\0') {
        double w = run_advance(face, ctx->px, "Ag", 2);
        *out_width = (int)(w + 0.5);
        *out_height = (int)line_height;
        return 0;
    }
    *out_width = (int)(run_advance(face, ctx->px, utf8, strlen(utf8)) + 0.5);
    *out_height = (int)line_height;
    return 0;
}

void host_gdi_measure_end(host_gdi_measure_ctx *ctx)
{
    if (ctx == NULL) {
        return;
    }
    ctx->dc = NULL;
}

void host_gdi_measure_line(const char *utf8, int px, int bold, int family, int *out_width,
                           int *out_height)
{
    host_gdi_measure_ctx ctx;
    host_gdi_measure_begin(&ctx, px, bold, family);
    host_gdi_measure_text(&ctx, utf8, out_width, out_height);
    host_gdi_measure_end(&ctx);
}

int host_gdi_ascent(int px, int bold, int family)
{
    gdi_face *face = pick_face(bold, family);
    if (face == NULL) {
        return px;
    }
    float ascent = 0.0f;
    face_metrics(face, px, NULL, &ascent, NULL);
    int rounded = (int)lroundf(ascent);
    return rounded > 0 ? rounded : px;
}

/* Truncate a single line to max_width with an ellipsis, returning the prefix
 * byte length. */
static size_t fit_with_ellipsis(gdi_face *face, int px, const char *utf8, size_t len,
                                int max_width, const char **ellipsis, size_t *ellipsis_len)
{
    *ellipsis = "\xE2\x80\xA6";
    *ellipsis_len = 3;
    int gid = 0;
    if (stbtt_FindGlyphIndex(&face->info, 0x2026) == 0) {
        *ellipsis = "...";
        *ellipsis_len = 3;
    }
    /* Layout widths are rounded to whole pixels by host_gdi_measure_text, so a
     * line measured to fit can still exceed max_width by up to half a pixel. */
    double full = run_advance(face, px, utf8, len);
    if (full <= (double)max_width + 0.5) {
        *ellipsis_len = 0;
        return len;
    }
    double ell_w = run_advance(face, px, *ellipsis, *ellipsis_len);
    double budget = (double)max_width - ell_w + 0.5;
    size_t pos = 0;
    size_t fit = 0;
    double acc = 0.0;
    while (pos < len) {
        size_t next = pos;
        unsigned cp = 0;
        utf8_next(utf8, len, &next, &cp);
        double w = run_advance(face, px, utf8 + pos, next - pos);
        if (acc + w > budget) {
            break;
        }
        acc += w;
        fit = next;
        pos = next;
    }
    (void)gid;
    return fit;
}

int host_gdi_text_line(host_gdi_surface *surface, int x, int y, int max_width, const char *utf8,
                       int px, unsigned color, int bold, int align, int family)
{
    if (surface == NULL || surface->bits == NULL || utf8 == NULL || utf8[0] == '\0' ||
        max_width <= 0) {
        return 0;
    }
    gdi_face *face = pick_face(bold, family);
    if (face == NULL) {
        return 0;
    }
    float ascent = 0.0f, line_height = 0.0f;
    face_metrics(face, px, NULL, &ascent, &line_height);
    size_t len = strlen(utf8);
    const char *ellipsis = NULL;
    size_t ellipsis_len = 0;
    size_t fit = fit_with_ellipsis(face, px, utf8, len, max_width, &ellipsis, &ellipsis_len);
    double width = run_advance(face, px, utf8, fit);
    if (ellipsis_len > 0) {
        width += run_advance(face, px, ellipsis, ellipsis_len);
    }
    double pen_x = (double)x;
    if (align == 1) {
        pen_x = (double)x + ((double)max_width - width) / 2.0;
    } else if (align == 2) {
        pen_x = (double)x + (double)max_width - width;
    }
    double baseline = (double)y + ascent;
    double end_x = draw_run(surface->bits, surface->width, surface->height, face, px, pen_x,
                            baseline, utf8, fit, color);
    if (ellipsis_len > 0) {
        draw_run(surface->bits, surface->width, surface->height, face, px, end_x, baseline, ellipsis,
                 ellipsis_len, color);
    }
    int height = (int)line_height;
    force_opaque(surface->bits, surface->width, surface->height, x, y, x + max_width, y + height);
    return height;
}

int host_gdi_text(host_gdi_surface *surface, int x, int y, int max_width, const char *utf8, int px,
                  unsigned color, int bold)
{
    if (surface == NULL || surface->bits == NULL || utf8 == NULL || utf8[0] == '\0') {
        return 0;
    }
    gdi_face *face = pick_face(bold, HOST_GDI_FAMILY_DEFAULT);
    if (face == NULL) {
        return 0;
    }
    int wrap_w = max_width > 0 ? max_width : surface->width - x;
    if (wrap_w <= 0) {
        return 0;
    }
    float line_height = 0.0f;
    face_metrics(face, px, NULL, NULL, &line_height);
    wrap_result wrapped =
        wrap_text(surface->bits, surface->width, surface->height, face, px, x, y, wrap_w, utf8,
                  color, 1);
    int height = (int)(wrapped.lines * (int)line_height);
    force_opaque(surface->bits, surface->width, surface->height, x, y, x + wrap_w, y + height);
    return height;
}

/* ---- SVG text: straight-alpha compositing with optional stroke ---- */

static void composite_coverage(uint8_t *rgba, int width, int height, int left, int top, int bw,
                               int bh, const uint8_t *mask, unsigned color)
{
    double sr = (double)((color >> 16) & 0xFF);
    double sg = (double)((color >> 8) & 0xFF);
    double sb = (double)(color & 0xFF);
    for (int row = 0; row < bh; row++) {
        const uint8_t *mrow = mask + (size_t)row * (size_t)bw;
        uint8_t *drow = rgba + ((size_t)(top + row) * (size_t)width + (size_t)left) * 4;
        for (int col = 0; col < bw; col++) {
            unsigned coverage = mrow[col];
            if (coverage == 0) {
                continue;
            }
            double sa = (double)coverage / 255.0;
            double da = (double)drow[(size_t)col * 4 + 3] / 255.0;
            double oa = sa + da * (1.0 - sa);
            if (oa <= 0.0) {
                continue;
            }
            double under = da * (1.0 - sa);
            drow[(size_t)col * 4 + 0] =
                (uint8_t)((sr * sa + (double)drow[(size_t)col * 4 + 0] * under) / oa + 0.5);
            drow[(size_t)col * 4 + 1] =
                (uint8_t)((sg * sa + (double)drow[(size_t)col * 4 + 1] * under) / oa + 0.5);
            drow[(size_t)col * 4 + 2] =
                (uint8_t)((sb * sa + (double)drow[(size_t)col * 4 + 2] * under) / oa + 0.5);
            drow[(size_t)col * 4 + 3] = (uint8_t)(oa * 255.0 + 0.5);
        }
    }
}

static double mask_sample(const uint8_t *mask, int bw, int bh, double x, double y)
{
    int x0 = (int)floor(x);
    int y0 = (int)floor(y);
    double fx = x - (double)x0;
    double fy = y - (double)y0;
    double v00 = (x0 >= 0 && x0 < bw && y0 >= 0 && y0 < bh) ? mask[y0 * bw + x0] : 0.0;
    double v10 = (x0 + 1 >= 0 && x0 + 1 < bw && y0 >= 0 && y0 < bh) ? mask[y0 * bw + x0 + 1] : 0.0;
    double v01 = (x0 >= 0 && x0 < bw && y0 + 1 >= 0 && y0 + 1 < bh) ? mask[(y0 + 1) * bw + x0] : 0.0;
    double v11 =
        (x0 + 1 >= 0 && x0 + 1 < bw && y0 + 1 >= 0 && y0 + 1 < bh) ? mask[(y0 + 1) * bw + x0 + 1] : 0.0;
    return (v00 * (1.0 - fx) + v10 * fx) * (1.0 - fy) + (v01 * (1.0 - fx) + v11 * fx) * fy;
}

static void dilate_mask(const uint8_t *src, uint8_t *dst, int bw, int bh, double radius)
{
    static const double dirs[12][2] = {
        {1.0, 0.0},  {0.8660254, 0.5},  {0.5, 0.8660254},  {0.0, 1.0},
        {-0.5, 0.8660254}, {-0.8660254, 0.5}, {-1.0, 0.0}, {-0.8660254, -0.5},
        {-0.5, -0.8660254}, {0.0, -1.0}, {0.5, -0.8660254}, {0.8660254, -0.5},
    };
    int rings = (int)ceil(radius / 0.5);
    if (rings < 1) {
        rings = 1;
    }
    if (rings > 8) {
        rings = 8;
    }
    for (int y = 0; y < bh; y++) {
        for (int x = 0; x < bw; x++) {
            double best = (double)src[y * bw + x];
            for (int ring = 1; ring <= rings; ring++) {
                double r = radius * (double)ring / (double)rings;
                for (int d = 0; d < 12; d++) {
                    double v = mask_sample(src, bw, bh, (double)x + dirs[d][0] * r,
                                           (double)y + dirs[d][1] * r);
                    if (v > best) {
                        best = v;
                    }
                }
            }
            dst[y * bw + x] = (uint8_t)(best + 0.5);
        }
    }
}

void host_gdi_svg_text(uint8_t *rgba, int width, int height, double x, double y, double size_px,
                       unsigned color, unsigned stroke_color, double stroke_width_px, int bold,
                       int anchor, int family, const char *utf8)
{
    if (rgba == NULL || width <= 0 || height <= 0 || utf8 == NULL || utf8[0] == '\0' ||
        !(size_px > 0.0)) {
        return;
    }
    gdi_face *face = pick_face(bold, family);
    if (face == NULL) {
        return;
    }
    int px = (int)(size_px + 0.5);
    if (px < 1) {
        px = 1;
    }
    float ascent = 0.0f;
    face_metrics(face, px, NULL, &ascent, NULL);
    size_t len = strlen(utf8);
    double advance = run_advance(face, px, utf8, len);
    double pen = x;
    if (anchor == 1) {
        pen = x - advance / 2.0;
    } else if (anchor == 2) {
        pen = x - advance;
    }
    int pad = 2 + (int)ceil(stroke_width_px * 0.5);
    int left = (int)floor(pen) - pad;
    int right = (int)ceil(pen + advance) + pad;
    int top = (int)floor(y) - px - pad;
    int bottom = (int)ceil(y) + px / 4 + pad;
    if (left < 0) left = 0;
    if (top < 0) top = 0;
    if (right > width) right = width;
    if (bottom > height) bottom = height;
    int bw = right - left;
    int bh = bottom - top;
    if (bw <= 0 || bh <= 0) {
        return;
    }
    uint8_t *fill_mask = (uint8_t *)calloc((size_t)bw * (size_t)bh, 1);
    if (fill_mask == NULL) {
        return;
    }
    double cursor = pen - (double)left;
    double baseline = y - (double)top;
    size_t pos = 0;
    unsigned cp = 0;
    while (utf8_next(utf8, len, &pos, &cp)) {
        int gid = 0;
        gdi_face *gface = glyph_face(face, cp, &gid);
        float scale = face_scale(gface, px);
        int adv = 0, lsb = 0;
        stbtt_GetGlyphHMetrics(&gface->info, gid, &adv, &lsb);
        double base_x = floor(cursor);
        int base_y = (int)floor(baseline);
        float shift_x = (float)(cursor - base_x);
        float shift_y = (float)(baseline - (double)base_y);
        int gw = 0, gh = 0, xoff = 0, yoff = 0;
        unsigned char *bitmap = stbtt_GetGlyphBitmapSubpixel(&gface->info, scale, scale, shift_x,
                                                             shift_y, gid, &gw, &gh, &xoff, &yoff);
        if (bitmap != NULL) {
            int gx = (int)base_x + xoff;
            int gy = base_y + yoff;
            for (int row = 0; row < gh; row++) {
                int dy = gy + row;
                if (dy < 0 || dy >= bh) {
                    continue;
                }
                for (int col = 0; col < gw; col++) {
                    int dx = gx + col;
                    if (dx < 0 || dx >= bw) {
                        continue;
                    }
                    unsigned v = bitmap[(size_t)row * (size_t)gw + (size_t)col];
                    if (v > fill_mask[(size_t)dy * (size_t)bw + (size_t)dx]) {
                        fill_mask[(size_t)dy * (size_t)bw + (size_t)dx] = (uint8_t)v;
                    }
                }
            }
            stbtt_FreeBitmap(bitmap, gface->info.userdata);
        }
        cursor += (double)adv * (double)scale;
    }
    if (stroke_width_px > 0.0) {
        uint8_t *stroke_mask = (uint8_t *)malloc((size_t)bw * (size_t)bh);
        if (stroke_mask != NULL) {
            dilate_mask(fill_mask, stroke_mask, bw, bh, stroke_width_px * 0.5);
            composite_coverage(rgba, width, height, left, top, bw, bh, stroke_mask, stroke_color);
            free(stroke_mask);
        }
    }
    composite_coverage(rgba, width, height, left, top, bw, bh, fill_mask, color);
    free(fill_mask);
}

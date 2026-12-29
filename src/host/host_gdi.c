#include "host_gdi.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Generic CSS families resolve the way a browser resolves them: the exact face
 * only changes the advance widths, and a project whose text was laid out in a
 * browser has to be measured with the same widths here. */
static const wchar_t *family_face(int family)
{
    switch (family) {
    case HOST_GDI_FAMILY_SANS:
        return L"Arial";
    case HOST_GDI_FAMILY_SERIF:
        return L"Times New Roman";
    case HOST_GDI_FAMILY_MONO:
        return L"Courier New";
    default:
        return L"Segoe UI";
    }
}

static HFONT cached_font(int px, int bold, int family)
{
    static struct {
        int px;
        int bold;
        int family;
        HFONT font;
    } cache[16];
    static int count = 0;
    static SRWLOCK lock = SRWLOCK_INIT;
    AcquireSRWLockExclusive(&lock);
    for (int i = 0; i < count; i++) {
        if (cache[i].px == px && cache[i].bold == bold && cache[i].family == family) {
            HFONT found = cache[i].font;
            ReleaseSRWLockExclusive(&lock);
            return found;
        }
    }
    HFONT font = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, FALSE, FALSE, FALSE,
                             DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                             ANTIALIASED_QUALITY, DEFAULT_PITCH | FF_DONTCARE, family_face(family));
    if (count < 16) {
        cache[count].px = px;
        cache[count].bold = bold;
        cache[count].family = family;
        cache[count].font = font;
        count++;
    }
    ReleaseSRWLockExclusive(&lock);
    return font;
}

static wchar_t *to_wide(const char *utf8)
{
    int len = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (len <= 0) {
        return NULL;
    }
    wchar_t *wide = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)len);
    if (wide == NULL) {
        return NULL;
    }
    MultiByteToWideChar(CP_UTF8, 0, utf8, -1, wide, len);
    return wide;
}

int host_gdi_attach(host_gdi_surface *surface, uint8_t *rgba, int width, int height)
{
    memset(surface, 0, sizeof(*surface));
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    HDC screen = GetDC(NULL);
    if (screen == NULL) {
        return -1;
    }
    HDC dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (dc == NULL) {
        return -1;
    }
    void *bits = NULL;
    HBITMAP bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (bitmap == NULL || bits == NULL) {
        DeleteDC(dc);
        return -1;
    }
    memcpy(bits, rgba, (size_t)width * (size_t)height * 4);
    surface->dc = dc;
    surface->bitmap = bitmap;
    surface->bits = (uint8_t *)bits;
    surface->previous = SelectObject(dc, bitmap);
    surface->width = width;
    surface->height = height;
    SetBkMode(dc, TRANSPARENT);
    return 0;
}

void host_gdi_detach(host_gdi_surface *surface, uint8_t *rgba)
{
    if (surface->dc == NULL) {
        return;
    }
    memcpy(rgba, surface->bits, (size_t)surface->width * (size_t)surface->height * 4);
    SelectObject((HDC)surface->dc, (HGDIOBJ)surface->previous);
    DeleteObject((HGDIOBJ)surface->bitmap);
    DeleteDC((HDC)surface->dc);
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

void host_gdi_measure(const char *utf8, int px, int max_width, int *out_width, int *out_height)
{
    *out_width = 0;
    *out_height = 0;
    if (utf8 == NULL || utf8[0] == '\0') {
        return;
    }
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return;
    }
    HDC screen = GetDC(NULL);
    HDC dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (dc == NULL) {
        free(wide);
        return;
    }
    HFONT font = cached_font(px, 0, HOST_GDI_FAMILY_DEFAULT);
    HGDIOBJ previous = SelectObject(dc, font);
    RECT rect;
    rect.left = 0;
    rect.top = 0;
    rect.right = max_width > 0 ? max_width : 4096;
    rect.bottom = 0;
    DrawTextW(dc, wide, -1, &rect, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    *out_width = rect.right - rect.left;
    *out_height = rect.bottom - rect.top;
    SelectObject(dc, previous);
    DeleteDC(dc);
    free(wide);
}

void host_gdi_measure_begin(host_gdi_measure_ctx *ctx, int px, int bold, int family)
{
    memset(ctx, 0, sizeof(*ctx));
    ctx->px = px;
    ctx->bold = bold;
    ctx->family = family;
    HDC screen = GetDC(NULL);
    HDC dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (dc == NULL) {
        return;
    }
    HFONT font = cached_font(px, bold, family);
    ctx->dc = dc;
    ctx->font = font;
    ctx->previous = SelectObject(dc, font);
}

int host_gdi_measure_text(host_gdi_measure_ctx *ctx, const char *utf8, int *out_width,
                          int *out_height)
{
    *out_width = 0;
    *out_height = 0;
    if (ctx == NULL || ctx->dc == NULL) {
        return -1;
    }
    HDC dc = (HDC)ctx->dc;
    if (utf8 == NULL || utf8[0] == '\0') {
        SIZE size;
        if (GetTextExtentPoint32W(dc, L"Ag", 2, &size)) {
            *out_height = size.cy;
        }
        return 0;
    }
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return -1;
    }
    SIZE size;
    int ok = GetTextExtentPoint32W(dc, wide, (int)wcslen(wide), &size) ? 0 : -1;
    if (ok == 0) {
        *out_width = size.cx;
        *out_height = size.cy;
    }
    free(wide);
    return ok;
}

void host_gdi_measure_end(host_gdi_measure_ctx *ctx)
{
    if (ctx == NULL || ctx->dc == NULL) {
        return;
    }
    SelectObject((HDC)ctx->dc, (HGDIOBJ)ctx->previous);
    DeleteDC((HDC)ctx->dc);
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
    HDC screen = GetDC(NULL);
    HDC dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (dc == NULL) {
        return px;
    }
    HFONT font = cached_font(px, bold, family);
    HGDIOBJ previous = SelectObject(dc, font);
    TEXTMETRICW metrics;
    int ascent = px;
    if (GetTextMetricsW(dc, &metrics)) {
        ascent = metrics.tmAscent;
    }
    SelectObject(dc, previous);
    DeleteDC(dc);
    return ascent;
}

int host_gdi_text_line(host_gdi_surface *surface, int x, int y, int max_width, const char *utf8,
                       int px, unsigned color, int bold, int align, int family)
{
    if (surface == NULL || surface->dc == NULL || utf8 == NULL || utf8[0] == '\0' ||
        max_width <= 0) {
        return 0;
    }
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return 0;
    }
    HDC dc = (HDC)surface->dc;
    HFONT font = cached_font(px, bold, family);
    HGDIOBJ previous = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(color & 0xFF, (color >> 8) & 0xFF, (color >> 16) & 0xFF));
    UINT flags = DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX;
    if (align == 1) {
        flags |= DT_CENTER;
    } else if (align == 2) {
        flags |= DT_RIGHT;
    } else {
        flags |= DT_LEFT;
    }
    RECT rect;
    rect.left = x;
    rect.top = y;
    rect.right = x + max_width;
    rect.bottom = y + px * 2 + 4;
    if (rect.bottom > surface->height) {
        rect.bottom = surface->height;
    }
    int height = DrawTextW(dc, wide, -1, &rect, flags);
    SelectObject(dc, previous);
    free(wide);
    if (height <= 0) {
        return 0;
    }
    int left = x < 0 ? 0 : x;
    int top = y < 0 ? 0 : y;
    int right = x + max_width;
    if (right > surface->width) {
        right = surface->width;
    }
    int bottom = y + height;
    if (bottom > surface->height) {
        bottom = surface->height;
    }
    for (int row = top; row < bottom; row++) {
        uint8_t *pixel =
            surface->bits + ((size_t)row * (size_t)surface->width + (size_t)left) * 4;
        for (int col = left; col < right; col++) {
            pixel[3] = 255;
            pixel += 4;
        }
    }
    return height;
}

int host_gdi_text(host_gdi_surface *surface, int x, int y, int max_width, const char *utf8, int px,
                  unsigned color, int bold)
{
    if (surface->dc == NULL || utf8 == NULL || utf8[0] == '\0') {
        return 0;
    }
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return 0;
    }
    HDC dc = (HDC)surface->dc;
    HFONT font = cached_font(px, bold, HOST_GDI_FAMILY_DEFAULT);
    HGDIOBJ previous = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    /* The DIB stores B,G,R,A; swap the channels so the bytes copied back are
     * the caller's R,G,B,A. */
    SetTextColor(dc, RGB(color & 0xFF, (color >> 8) & 0xFF, (color >> 16) & 0xFF));
    RECT rect;
    rect.left = x;
    rect.top = y;
    rect.right = x + (max_width > 0 ? max_width : surface->width - x);
    rect.bottom = surface->height;
    int height = DrawTextW(dc, wide, -1, &rect, DT_WORDBREAK | DT_NOPREFIX | DT_LEFT);
    SelectObject(dc, previous);
    free(wide);
    /* GDI writes alpha 0 into a 32-bit DIB; the UI is opaque, so restore it. */
    int left = x < 0 ? 0 : x;
    int top = y < 0 ? 0 : y;
    int right = rect.right > surface->width ? surface->width : rect.right;
    int bottom = y + height;
    if (bottom > surface->height) {
        bottom = surface->height;
    }
    for (int row = top; row < bottom; row++) {
        uint8_t *pixel = surface->bits + ((size_t)row * surface->width + left) * 4;
        for (int col = left; col < right; col++) {
            pixel[3] = 255;
            pixel += 4;
        }
    }
    return height;
}

/* Advance of one glyph in pixels. GDI rounds a whole run's advances to whole
 * pixels, which shortens the run by several pixels against the browser that
 * laid the SVG out, so the run is placed glyph by glyph on the fractional
 * advances instead. */
static double glyph_advance(HDC dc, wchar_t c)
{
    ABCFLOAT abc;
    if (GetCharABCWidthsFloatW(dc, (UINT)c, (UINT)c, &abc)) {
        return abc.abcfA + abc.abcfB + abc.abcfC;
    }
    int width = 0;
    if (GetCharWidth32W(dc, (UINT)c, (UINT)c, &width)) {
        return (double)width;
    }
    return 0.0;
}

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
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return;
    }
    int px = (int)(size_px + 0.5);
    if (px < 1) {
        px = 1;
    }
    HDC screen = GetDC(NULL);
    HDC dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (dc == NULL) {
        free(wide);
        return;
    }
    HFONT font = cached_font(px, bold, family);
    HGDIOBJ previous = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    SetTextAlign(dc, TA_NOUPDATECP | TA_BASELINE | TA_LEFT);
    size_t len = wcslen(wide);
    double advance = 0.0;
    for (size_t i = 0; i < len; i++) {
        advance += glyph_advance(dc, wide[i]);
    }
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
        SelectObject(dc, previous);
        DeleteDC(dc);
        free(wide);
        return;
    }
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = bw;
    info.bmiHeader.biHeight = -bh;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void *bits = NULL;
    HBITMAP bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (bitmap == NULL || bits == NULL) {
        SelectObject(dc, previous);
        DeleteDC(dc);
        free(wide);
        return;
    }
    HGDIOBJ previous_bitmap = SelectObject(dc, bitmap);
    memset(bits, 0, (size_t)bw * (size_t)bh * 4);
    double cursor = pen - (double)left;
    double baseline = y - (double)top;
    for (size_t i = 0; i < len; i++) {
        if (wide[i] != L' ') {
            TextOutW(dc, (LONG)floor(cursor + 0.5), (LONG)floor(baseline + 0.5), wide + i, 1);
        }
        cursor += glyph_advance(dc, wide[i]);
    }
    GdiFlush();
    uint8_t *fill_mask = (uint8_t *)malloc((size_t)bw * (size_t)bh);
    if (fill_mask == NULL) {
        SelectObject(dc, previous_bitmap);
        DeleteObject(bitmap);
        SelectObject(dc, previous);
        DeleteDC(dc);
        free(wide);
        return;
    }
    const uint8_t *src = (const uint8_t *)bits;
    for (int row = 0; row < bh; row++) {
        const uint8_t *srow = src + (size_t)row * (size_t)bw * 4;
        uint8_t *mrow = fill_mask + (size_t)row * (size_t)bw;
        for (int col = 0; col < bw; col++) {
            mrow[col] = srow[(size_t)col * 4];
        }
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
    SelectObject(dc, previous_bitmap);
    DeleteObject(bitmap);
    SelectObject(dc, previous);
    DeleteDC(dc);
    free(wide);
}

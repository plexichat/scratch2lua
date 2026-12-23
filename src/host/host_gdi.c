#include "host_gdi.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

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
    SetTextColor(dc, RGB((color >> 16) & 0xFF, (color >> 8) & 0xFF, color & 0xFF));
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

void host_gdi_svg_text(host_gdi_surface *surface, double x, double y, double size_px,
                       unsigned color, int bold, int anchor, int family, const char *utf8)
{
    if (surface == NULL || surface->dc == NULL || utf8 == NULL || utf8[0] == '\0' ||
        !(size_px > 0.0)) {
        return;
    }
    wchar_t *wide = to_wide(utf8);
    if (wide == NULL) {
        return;
    }
    HDC dc = (HDC)surface->dc;
    int px = (int)(size_px + 0.5);
    if (px < 1) {
        px = 1;
    }
    HFONT font = cached_font(px, bold, family);
    HGDIOBJ previous = SelectObject(dc, font);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB((color >> 16) & 0xFF, (color >> 8) & 0xFF, color & 0xFF));
    SetTextAlign(dc, TA_NOUPDATECP | TA_BASELINE | TA_LEFT);
    size_t len = wcslen(wide);
    double width = 0.0;
    for (size_t i = 0; i < len; i++) {
        width += glyph_advance(dc, wide[i]);
    }
    double pen = x;
    if (anchor == 1) {
        pen = x - width / 2.0;
    } else if (anchor == 2) {
        pen = x - width;
    }
    for (size_t i = 0; i < len; i++) {
        if (wide[i] != L' ') {
            TextOutW(dc, (LONG)(pen + 0.5), (LONG)(y + 0.5), wide + i, 1);
        }
        pen += glyph_advance(dc, wide[i]);
    }
    /* GDI leaves alpha 0 under the glyph box; the SVG raster is straight alpha,
     * so restore opacity over the text extent. */
    int advance = (int)(width + 0.5);
    int left;
    if (anchor == 1) {
        left = (int)(x - width / 2.0) - 2;
    } else if (anchor == 2) {
        left = (int)(x - width) - 2;
    } else {
        left = (int)x - 2;
    }
    int right = left + advance + 4;
    int em = px + 1;
    int top = (int)y - em - 2;
    int bottom = (int)y + em / 4 + 2;
    if (left < 0) left = 0;
    if (top < 0) top = 0;
    if (right > surface->width) right = surface->width;
    if (bottom > surface->height) bottom = surface->height;
    for (int row = top; row < bottom; row++) {
        uint8_t *pixel = surface->bits + ((size_t)row * surface->width + left) * 4;
        for (int col = left; col < right; col++) {
            pixel[3] = 255;
            pixel += 4;
        }
    }
    SelectObject(dc, previous);
    free(wide);
}

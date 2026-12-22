#include "host_render_internal.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* Bubbles and text (GDI)                                                    */
/* ------------------------------------------------------------------------- */

typedef struct gdi_surface {
    HDC dc;
    HBITMAP bitmap;
    HBITMAP previous;
    uint8_t *bits;
    int width;
    int height;
} gdi_surface;

static int gdi_attach(gdi_surface *surface, uint8_t *rgba, int width, int height)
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
    surface->dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (surface->dc == NULL) {
        return -1;
    }
    void *bits = NULL;
    surface->bitmap = CreateDIBSection(surface->dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (surface->bitmap == NULL || bits == NULL) {
        DeleteDC(surface->dc);
        surface->dc = NULL;
        return -1;
    }
    surface->bits = (uint8_t *)bits;
    memcpy(surface->bits, rgba, (size_t)width * (size_t)height * 4);
    surface->previous = (HBITMAP)SelectObject(surface->dc, surface->bitmap);
    surface->width = width;
    surface->height = height;
    SetBkMode(surface->dc, TRANSPARENT);
    SetTextColor(surface->dc, RGB(0, 0, 0));
    return 0;
}

static void gdi_detach(gdi_surface *surface, uint8_t *rgba)
{
    if (surface->dc == NULL) {
        return;
    }
    memcpy(rgba, surface->bits, (size_t)surface->width * (size_t)surface->height * 4);
    SelectObject(surface->dc, surface->previous);
    DeleteObject(surface->bitmap);
    DeleteDC(surface->dc);
    surface->dc = NULL;
}

static void bubble_rect_coords(const host_render *render, const host_frame *frame, int index,
                               int bubble_w, int bubble_h, int *out_x, int *out_y)
{
    const host_target_state *target = &frame->targets[index];
    double left = (render->stage_w * 0.5 + target->x) * render->scale;
    double top = (render->stage_h * 0.5 - target->y) * render->scale;
    int x = (int)(left - bubble_w / 2.0);
    int y = (int)(top - bubble_h - 12 * (int)render->scale);
    if (x + bubble_w > render->width - 4) {
        x = render->width - bubble_w - 4;
    }
    if (x < 4) {
        x = 4;
    }
    if (y < 4) {
        y = 4;
    }
    *out_x = x;
    *out_y = y;
}

static void draw_bubble(host_render *render, const host_frame *frame, int index, const char *text,
                        int think, uint8_t *canvas)
{
    if (text == NULL || text[0] == '\0') {
        return;
    }
    int font_px = (int)(14 * render->scale);
    int pad = (int)(8 * render->scale);
    int max_text_w = (int)(180 * render->scale);
    /* Measure with a scratch DC so the bubble sizes to its text. */
    HDC screen = GetDC(NULL);
    HDC measure = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (measure == NULL) {
        return;
    }
    HFONT font = CreateFontW(-font_px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                             OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
                             DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
    HGDIOBJ old_font = SelectObject(measure, font);
    int wide_len = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
    if (wide_len <= 0) {
        SelectObject(measure, old_font);
        DeleteObject(font);
        DeleteDC(measure);
        return;
    }
    wchar_t *wide = (wchar_t *)malloc(sizeof(wchar_t) * (size_t)wide_len);
    if (wide == NULL) {
        SelectObject(measure, old_font);
        DeleteObject(font);
        DeleteDC(measure);
        return;
    }
    MultiByteToWideChar(CP_UTF8, 0, text, -1, wide, wide_len);
    RECT calc;
    calc.left = 0;
    calc.top = 0;
    calc.right = max_text_w;
    calc.bottom = 0;
    DrawTextW(measure, wide, -1, &calc, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    int text_w = calc.right - calc.left;
    int text_h = calc.bottom - calc.top;
    SelectObject(measure, old_font);
    DeleteObject(font);
    DeleteDC(measure);
    if (text_w <= 0 || text_h <= 0) {
        free(wide);
        return;
    }
    int bubble_w = text_w + pad * 2;
    int bubble_h = text_h + pad * 2;
    int bx = 0, by = 0;
    bubble_rect_coords(render, frame, index, bubble_w, bubble_h, &bx, &by);
    /* Body plus a little tail, drawn in software so alpha stays correct. */
    unsigned border = 0x000000;
    unsigned body = 0xFFFFFF;
    fill_rect(canvas, render->width, render->height, bx - 1, by - 1, bx + bubble_w + 1,
              by + bubble_h + 1, border, 1.0);
    fill_rect(canvas, render->width, render->height, bx, by, bx + bubble_w, by + bubble_h,
              body, 1.0);
    (void)border;
    int tail_w = (int)(10 * render->scale);
    int tail_h = (int)(8 * render->scale);
    int tail_x = bx + bubble_w / 2 - tail_w / 2;
    if (!think) for (int row = 0; row < tail_h; row++) {
        int inset = row * tail_w / (tail_h * 2);
        fill_rect(canvas, render->width, render->height, tail_x + inset,
                  by + bubble_h + 1 + row, tail_x + tail_w - inset, by + bubble_h + 2 + row, body,
                  1.0);
    }
    if (think) {
        /* Thought bubbles trail off in three shrinking dots. */
        for (int dot = 0; dot < 3; dot++) {
            int radius = (int)((3 - dot) * render->scale);
            if (radius < 1) {
                radius = 1;
            }
            int dot_x = tail_x + tail_w / 2 + (dot - 1) * radius;
            int dot_y = by + bubble_h + 1 + dot * (int)(4 * render->scale);
            fill_rect(canvas, render->width, render->height, dot_x - radius, dot_y,
                      radius * 2, radius * 2, body, 1.0);
        }
    }
    gdi_surface surface;
    if (gdi_attach(&surface, canvas, render->width, render->height) == 0) {
        HFONT draw_font = CreateFontW(-font_px, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                      DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                      ANTIALIASED_QUALITY, DEFAULT_PITCH | FF_DONTCARE,
                                      L"Segoe UI");
        HGDIOBJ prev = SelectObject(surface.dc, draw_font);
        SetBkMode(surface.dc, TRANSPARENT);
        SetTextColor(surface.dc, RGB(0, 0, 0));
        RECT rect;
        rect.left = bx + pad;
        rect.top = by + pad;
        rect.right = bx + pad + max_text_w;
        rect.bottom = by + pad + text_h;
        DrawTextW(surface.dc, wide, -1, &rect, DT_WORDBREAK | DT_NOPREFIX | DT_LEFT);
        SelectObject(surface.dc, prev);
        DeleteObject(draw_font);
        gdi_detach(&surface, canvas);
        /* The bubble body is opaque: force full alpha across it. */
        for (int y = by - 1; y < by + bubble_h + 1; y++) {
            if (y < 0 || y >= render->height) {
                continue;
            }
            for (int x = bx - 1; x < bx + bubble_w + 1; x++) {
                if (x < 0 || x >= render->width) {
                    continue;
                }
                canvas[((size_t)y * render->width + x) * 4 + 3] = 255;
            }
        }
    }
    free(wide);
}

/* Bubbles are drawn last, over the composited stage, exactly as Scratch does.
 * The GPU backend calls this on the read-back buffer so both paths share one
 * text rasteriser. */
void draw_bubbles(host_render *render, const host_frame *frame, uint8_t *canvas)
{
    for (int i = 0; i < frame->target_count; i++) {
        if (frame->targets[i].say != NULL && frame->targets[i].visible) {
            draw_bubble(render, frame, i, frame->targets[i].say, frame->targets[i].say_think,
                        canvas);
        }
    }
}

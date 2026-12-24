#include "host_chrome.h"

#include "host_gdi.h"
#include "host_render_internal.h"

#define CHROME_COLOR_BAR 0x22222Bu
#define CHROME_COLOR_EDGE 0x33333Fu
#define CHROME_COLOR_BG 0x1B1B21u
#define CHROME_COLOR_TEXT 0xE9E9F2u
#define CHROME_COLOR_WHITE 0xFFFFFFu
#define CHROME_COLOR_ICON 0xFFAE00u
#define CHROME_BUTTON 32.0
#define CHROME_MARGIN 8.0

void host_chrome_pause_rect(int client_w, int stage_right, host_chrome_rect *out)
{
    if (out == NULL) {
        return;
    }
    double x = (double)stage_right - CHROME_MARGIN - CHROME_BUTTON;
    if (x < CHROME_MARGIN) {
        x = CHROME_MARGIN;
    }
    if (client_w > 0 && x + CHROME_BUTTON > (double)client_w - CHROME_MARGIN) {
        x = (double)client_w - CHROME_MARGIN - CHROME_BUTTON;
    }
    if (x < CHROME_MARGIN) {
        x = CHROME_MARGIN;
    }
    out->x = x;
    out->y = (HOST_CHROME_HEIGHT - CHROME_BUTTON) * 0.5;
    out->w = CHROME_BUTTON;
    out->h = CHROME_BUTTON;
}

void host_chrome_draw(uint8_t *rgba, int client_w, int client_h, int stage_right, int paused)
{
    if (rgba == NULL || client_w <= 0 || client_h <= 0) {
        return;
    }
    int bar_h = HOST_CHROME_HEIGHT < client_h ? HOST_CHROME_HEIGHT : client_h;
    fill_rect(rgba, client_w, client_h, 0, 0, client_w, bar_h, CHROME_COLOR_BAR, 1.0);
    if (bar_h >= 2) {
        fill_rect(rgba, client_w, client_h, 0, bar_h - 1, client_w, bar_h, CHROME_COLOR_EDGE, 1.0);
    }
    host_chrome_rect rect;
    host_chrome_pause_rect(client_w, stage_right, &rect);
    double cx = rect.x + rect.w * 0.5;
    double cy = rect.y + rect.h * 0.5;
    double radius = rect.w * 0.5;
    fill_circle(rgba, client_w, client_h, cx, cy + 1.0, radius, 0x000000, 0.15);
    fill_circle(rgba, client_w, client_h, cx, cy, radius, 0x000000, 0.15);
    fill_circle(rgba, client_w, client_h, cx, cy, radius - 1.0, CHROME_COLOR_WHITE, 1.0);
    double icon_x = cx - 9.0;
    double icon_y = cy - 9.0;
    if (paused) {
        fill_triangle(rgba, client_w, client_h, icon_x + 5.0, icon_y + 3.0, icon_x + 5.0,
                      icon_y + 15.0, icon_x + 15.0, icon_y + 9.0, CHROME_COLOR_ICON, 1.0);
    } else {
        double bar_w = 4.0;
        double icon_h = 14.0;
        double gap = 4.0;
        double total_w = bar_w * 2.0 + gap;
        double x0 = cx - total_w * 0.5;
        double y0 = cy - icon_h * 0.5;
        fill_round_rect(rgba, client_w, client_h, x0, y0, x0 + bar_w, y0 + icon_h, 1.0,
                        CHROME_COLOR_ICON, 1.0);
        fill_round_rect(rgba, client_w, client_h, x0 + bar_w + gap, y0, x0 + bar_w * 2.0 + gap,
                        y0 + icon_h, 1.0, CHROME_COLOR_ICON, 1.0);
    }
}

void host_chrome_draw_loading(uint8_t *rgba, int client_w, int client_h, int stage_w, int stage_h,
                              int stage_right, int paused)
{
    if (rgba == NULL || client_w <= 0 || client_h <= 0) {
        return;
    }
    fill_rect(rgba, client_w, client_h, 0, 0, client_w, client_h, CHROME_COLOR_BG, 1.0);
    host_gdi_surface loading;
    if (host_gdi_attach(&loading, rgba, client_w, client_h) == 0) {
        int text_w = stage_w > 48 ? stage_w - 48 : 1;
        host_gdi_text(&loading, 24, HOST_CHROME_HEIGHT + stage_h / 2 - 12, text_w, "Loading...",
                      18, CHROME_COLOR_TEXT, 1);
        host_gdi_detach(&loading, rgba);
    }
    host_chrome_draw(rgba, client_w, client_h, stage_right, paused);
}

#include "tw_debug_ui.h"

#include <stdio.h>
#include <string.h>

#include "host_gdi.h"

#define PANEL_WIDTH 460
#define ROW_HEIGHT 18
#define HEADER_HEIGHT 46

#define COLOR_PANEL 0x22222Bu
#define COLOR_HEADER 0x33333Fu
#define COLOR_TEXT 0xE9E9F2u
#define COLOR_DIM 0x9C9CB0u
#define COLOR_ACCENT 0x4CC2FFu
#define COLOR_OK 0x5BD98Bu
#define COLOR_WARN 0xFFC24Bu
#define COLOR_ERROR 0xFF6B6Bu
#define COLOR_SELECT 0xFFD34Eu
#define COLOR_WARP 0xC792EAu

void tw_debug_ui_state_init(tw_debug_ui_state *state)
{
    memset(state, 0, sizeof(*state));
    state->show_threads = 1;
    state->show_watchers = 1;
    state->show_breakpoints = 1;
    state->show_log = 1;
    state->selected_thread = -1;
}

int tw_debug_ui_panel_width(void)
{
    return PANEL_WIDTH;
}

static void format_value(const host_val *value, char *buffer, size_t buflen)
{
    switch (value->kind) {
    case HOST_VAL_NUM: {
        double v = value->num;
        if (v == (double)(long long)v && v > -1e15 && v < 1e15) {
            snprintf(buffer, buflen, "%.0f", v);
        } else {
            snprintf(buffer, buflen, "%.6g", v);
        }
        break;
    }
    case HOST_VAL_STR:
        snprintf(buffer, buflen, "%s", value->str != NULL ? value->str : "");
        break;
    case HOST_VAL_BOOL:
        snprintf(buffer, buflen, "%s", value->num != 0.0 ? "true" : "false");
        break;
    default:
        snprintf(buffer, buflen, "");
        break;
    }
}

/* Find a watched variable or list in the frame. Returns 1 when found. */
static int find_watched(const host_frame *frame, const tw_watcher *watcher, char *out,
                        size_t outlen)
{
    for (int t = 0; t < frame->target_count; t++) {
        const host_target_state *target = &frame->targets[t];
        if (watcher->target[0] != '\0' &&
            (target->name == NULL || strcmp(target->name, watcher->target) != 0)) {
            continue;
        }
        if (watcher->is_list) {
            for (int i = 0; i < target->list_count; i++) {
                if (strcmp(target->lists[i].key, watcher->name) != 0) {
                    continue;
                }
                const host_list *list = &target->lists[i];
                size_t used = 0;
                out[0] = '\0';
                for (int k = 0; k < list->count && k < 8 && used + 16 < outlen; k++) {
                    char item[48];
                    format_value(&list->items[k], item, sizeof(item));
                    int written = snprintf(out + used, outlen - used, "%s%s", k > 0 ? ", " : "",
                                           item);
                    if (written > 0) {
                        used += (size_t)written;
                    }
                }
                if (list->count > 8) {
                    snprintf(out + used, outlen - used, ", ...");
                }
                return 1;
            }
        } else {
            for (int i = 0; i < target->var_count; i++) {
                if (strcmp(target->vars[i].key, watcher->name) != 0) {
                    continue;
                }
                format_value(&target->vars[i].val, out, outlen);
                return 1;
            }
        }
    }
    return 0;
}

static const char *state_text(host_thread_state state)
{
    switch (state) {
    case HOST_THREAD_RUNNING: return "running";
    case HOST_THREAD_WAITING: return "waiting";
    default: return "done";
    }
}

static unsigned state_color(host_thread_state state)
{
    switch (state) {
    case HOST_THREAD_RUNNING: return COLOR_OK;
    case HOST_THREAD_WAITING: return COLOR_WARN;
    default: return COLOR_DIM;
    }
}

typedef struct cursor {
    host_gdi_surface *surface;
    int x;
    int y;
    int width;
} cursor;

static void line(cursor *c, const char *text, unsigned color, int bold)
{
    int used = host_gdi_text(c->surface, c->x, c->y, c->width, text, 13, color, bold);
    c->y += used > 0 ? used + 2 : ROW_HEIGHT;
}

static void section(cursor *c, const char *title, const char *detail)
{
    char text[160];
    if (detail != NULL && detail[0] != '\0') {
        snprintf(text, sizeof(text), "%s  %s", title, detail);
    } else {
        snprintf(text, sizeof(text), "%s", title);
    }
    line(c, text, COLOR_ACCENT, 1);
}

void tw_debug_ui_draw(uint8_t *rgba, int width, int height, int panel_x, const host_project *project,
                      const host_frame *frame, const tw_debug *debug,
                      const tw_debug_ui_state *state)
{
    (void)project;
    int panel_w = width - panel_x;
    if (panel_w <= 0) {
        return;
    }
    host_gdi_fill(rgba, width, height, panel_x, 0, panel_w, height, COLOR_PANEL, 255);
    host_gdi_fill(rgba, width, height, panel_x, 0, 2, height, COLOR_HEADER, 255);
    host_gdi_fill(rgba, width, height, panel_x + 2, 0, panel_w - 2, HEADER_HEIGHT, COLOR_HEADER,
                  255);

    host_gdi_surface surface;
    if (host_gdi_attach(&surface, rgba, width, height) != 0) {
        return;
    }
    cursor c;
    c.surface = &surface;
    c.x = panel_x + 14;
    c.y = 7;
    c.width = panel_w - 28;

    char header[128];
    snprintf(header, sizeof(header), "DEBUGGER  %s", debug->paused ? "PAUSED" : "RUNNING");
    host_gdi_text(&surface, c.x, c.y, c.width, header, 14,
                  debug->paused ? COLOR_WARN : COLOR_OK, 1);
    char summary[128];
    snprintf(summary, sizeof(summary), "fps %.1f  frame %d  tgt %d  thr %d", state->fps,
             frame->frame, frame->target_count, frame->thread_count);
    host_gdi_text(&surface, c.x, HEADER_HEIGHT - 20, c.width, summary, 14, COLOR_TEXT, 1);
    c.y = HEADER_HEIGHT + 8;

    if (state->show_threads) {
        char detail[64];
        snprintf(detail, sizeof(detail), "(%d)", frame->thread_count);
        section(&c, "THREADS", detail);
        if (frame->thread_count == 0) {
            line(&c, "no thread data in this frame source", COLOR_DIM, 0);
        }
        int drawn = 0;
        for (int i = 0; i < frame->thread_count; i++) {
            if (i < state->scroll) {
                continue;
            }
            if (c.y > height - 120) {
                line(&c, "...", COLOR_DIM, 0);
                break;
            }
            const host_thread_info *thread = &frame->threads[i];
            int is_stepping = i == debug->stepping_thread;
            int user_paused = tw_debug_thread_paused(debug, thread->target, thread->script);
            int on_breakpoint = tw_debug_breakpoint_at(debug, thread) >= 0;
            char name[24];
            char script[48];
            const char *raw_name = thread->target != NULL ? thread->target : "?";
            snprintf(name, sizeof(name), "%s", raw_name);
            if (strlen(raw_name) >= sizeof(name) - 2) {
                name[sizeof(name) - 3] = '.';
                name[sizeof(name) - 2] = '.';
                name[sizeof(name) - 1] = '\0';
            }
            const char *raw_script = thread->script != NULL ? thread->script : "";
            snprintf(script, sizeof(script), "%s", raw_script);
            if (strlen(raw_script) >= sizeof(script) - 2) {
                script[sizeof(script) - 3] = '.';
                script[sizeof(script) - 2] = '.';
                script[sizeof(script) - 1] = '\0';
            }
            char text[256];
            snprintf(text, sizeof(text), "%s%-14s %-7s %s L%d%s", is_stepping ? ">" : " ", name,
                     state_text(thread->state), script, thread->line,
                     tw_debug_thread_warp(thread) ? "  [warp]" : user_paused ? "  [paused]" : "");
            unsigned color = on_breakpoint ? COLOR_ERROR
                             : is_stepping  ? COLOR_SELECT
                             : user_paused  ? COLOR_WARN
                             : state_color(thread->state);
            line(&c, text, color, is_stepping || on_breakpoint);
            drawn++;
            if (drawn >= 16) {
                line(&c, "...", COLOR_DIM, 0);
                break;
            }
        }
        c.y += 4;
    }

    if (state->show_watchers) {
        char detail[64];
        snprintf(detail, sizeof(detail), "(%d)", debug->watcher_count);
        section(&c, "WATCHERS", detail);
        if (debug->watcher_count == 0) {
            line(&c, "none pinned", COLOR_DIM, 0);
        }
        for (int i = 0; i < debug->watcher_count; i++) {
            const tw_watcher *watcher = &debug->watchers[i];
            char value[192];
            char text[320];
            if (find_watched(frame, watcher, value, sizeof(value))) {
                snprintf(text, sizeof(text), "%s%s = %s", watcher->is_list ? "list " : "",
                         watcher->name, value);
                line(&c, text, COLOR_TEXT, 0);
            } else {
                snprintf(text, sizeof(text), "%s%s = <not found>", watcher->is_list ? "list " : "",
                         watcher->name);
                line(&c, text, COLOR_DIM, 0);
            }
            if (c.y > height - 90) {
                break;
            }
        }
        c.y += 4;
    }

    if (state->show_breakpoints) {
        char detail[64];
        snprintf(detail, sizeof(detail), "(%d)", debug->breakpoint_count);
        section(&c, "BREAKPOINTS", detail);
        if (debug->breakpoint_count == 0) {
            line(&c, "none", COLOR_DIM, 0);
        }
        for (int i = 0; i < debug->breakpoint_count; i++) {
            const tw_breakpoint *breakpoint = &debug->breakpoints[i];
            char text[320];
            snprintf(text, sizeof(text), "%s%s:%s:%d  x%d", breakpoint->enabled ? "" : "off ",
                     breakpoint->target[0] != '\0' ? breakpoint->target : "*",
                     breakpoint->script[0] != '\0' ? breakpoint->script : "*", breakpoint->line,
                     breakpoint->hits);
            line(&c, text, breakpoint->hits > 0 ? COLOR_ERROR : COLOR_TEXT, 0);
            if (c.y > height - 70) {
                break;
            }
        }
        c.y += 4;
    }

    if (state->show_log) {
        int count = tw_debug_log_count(debug);
        char detail[64];
        snprintf(detail, sizeof(detail), "(%d)", count);
        section(&c, "LOG", detail);
        int first = count > 6 ? count - 6 : 0;
        if (count == 0) {
            line(&c, "empty", COLOR_DIM, 0);
        }
        for (int i = first; i < count; i++) {
            const tw_log_entry *entry = tw_debug_log_at(debug, i);
            if (entry == NULL) {
                continue;
            }
            char text[320];
            snprintf(text, sizeof(text), "%s%s%s", entry->target[0] != '\0' ? entry->target : "",
                     entry->target[0] != '\0' ? ": " : "", entry->text);
            unsigned color = entry->kind == TW_LOG_ERROR   ? COLOR_ERROR
                             : entry->kind == TW_LOG_WARN  ? COLOR_WARN
                             : entry->kind == TW_LOG_BREAK ? COLOR_SELECT
                                                           : COLOR_DIM;
            line(&c, text, color, 0);
            if (c.y > height - 20) {
                break;
            }
        }
    }
    host_gdi_detach(&surface, rgba);
}

int tw_debug_ui_pick_thread(const host_frame *frame, const tw_debug_ui_state *state, int panel_x,
                            int panel_y, int x, int y)
{
    (void)panel_x;
    if (x < 0 || y < 0 || frame == NULL) {
        return -1;
    }
    /* Rows start after the header, the section title and the panel's top
     * padding; each thread takes one row. Compare against the top before
     * dividing: C division truncates toward zero, so y just above the first
     * row would otherwise land in row 0. */
    int top = panel_y + HEADER_HEIGHT + 8 + ROW_HEIGHT + 2;
    if (y < top) {
        return -1;
    }
    int row = (y - top) / ROW_HEIGHT;
    int index = state->scroll + row;
    if (index < 0 || index >= frame->thread_count) {
        return -1;
    }
    return index;
}

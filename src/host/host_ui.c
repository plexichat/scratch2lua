#include "host_ui.h"

#include <math.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

#include "host_gdi.h"
#include "host_win32.h"

#define PANEL_WIDTH 380
#define COLOR_BG 0x1B1B21u
#define COLOR_PANEL 0x22222Bu
#define COLOR_HEADER 0x33333Fu
#define COLOR_TEXT 0xE9E9F2u
#define COLOR_DIM 0x9C9CB0u
#define COLOR_ACCENT 0x4CC2FFu
#define COLOR_OK 0x5BD98Bu
#define COLOR_WARN 0xFFC24Bu
#define COLOR_ERROR 0xFF6B6Bu
#define COLOR_SELECT 0xFFD34Eu

int host_ui_panel_width(void)
{
    return PANEL_WIDTH;
}

int host_ui_wants_pixels(const host_ui_state *state)
{
    if (state == NULL) {
        return 0;
    }
    return state->show_inspector || state->show_threads || state->show_overlay || state->show_help ||
           state->debug_layer || state->selected >= 0 ||
           (state->error != NULL && state->error[0] != '\0');
}

static void format_value(const host_val *value, char *buffer, size_t buflen)
{
    switch (value->kind) {
    case HOST_VAL_NUM: {
        double v = value->num;
        if (v == floor(v) && fabs(v) < 1e15) {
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

static const char *costume_name(const host_project *project, const host_frame *frame, int index)
{
    const host_target_state *target = &frame->targets[index];
    if (target->def_index < 0 || target->def_index >= project->target_count) {
        return "?";
    }
    const host_target_def *def = &project->targets[target->def_index];
    int costume = target->costume - 1;
    if (costume < 0 || costume >= def->costume_count) {
        return "?";
    }
    return def->costumes[costume].name;
}

/* Bounds of a target in stage pixels, or 0 when the costume size is unknown. */
static int target_bounds(const host_project *project, const host_frame *frame, int index,
                         double scale, double *out_x, double *out_y, double *out_w, double *out_h)
{
    const host_target_state *target = &frame->targets[index];
    if (target->def_index < 0 || target->def_index >= project->target_count) {
        return 0;
    }
    const host_target_def *def = &project->targets[target->def_index];
    int costume = target->costume - 1;
    if (costume < 0 || costume >= def->costume_count) {
        return 0;
    }
    const host_costume *entry = &def->costumes[costume];
    double logical_w = entry->w;
    double logical_h = entry->h;
    if (logical_w <= 0.0 || logical_h <= 0.0) {
        return 0;
    }
    double factor = target->size / 100.0 * scale;
    *out_w = logical_w * factor;
    *out_h = logical_h * factor;
    *out_x = (project->stage_w * 0.5 + target->x) * scale - entry->cx * factor;
    *out_y = (project->stage_h * 0.5 - target->y) * scale - entry->cy * factor;
    return 1;
}

typedef struct text_cursor {
    host_gdi_surface *surface;
    int x;
    int y;
    int width;
    int line_height;
} text_cursor;

static void cursor_line(text_cursor *cursor, const char *text, unsigned color, int bold)
{
    int used = host_gdi_text(cursor->surface, cursor->x, cursor->y, cursor->width, text, 14, color,
                             bold);
    cursor->y += used > 0 ? used + 2 : cursor->line_height;
}

static void draw_overlay(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                         const host_frame *frame, const host_ui_state *state)
{
    (void)height;
    char line[512];
    int box_w = 372;
    int show_mouse = state->mouse_locked || state->mouse_down || state->mouse_x != 0.0 ||
                     state->mouse_y != 0.0;
    int show_user = state->username != NULL && state->username[0] != '\0';
    int show_settings = state->settings != NULL && state->settings[0] != '\0';
    int box_h = 108 + (state->debug_layer ? 20 : 0) + (state->demo ? 18 : 0) +
                (show_mouse ? 18 : 0) + (show_user ? 18 : 0) + (show_settings ? 16 : 0);
    host_gdi_fill(rgba, width, height, 10, 10, box_w, box_h, 0x000000, 170);
    host_gdi_surface surface;
    if (host_gdi_attach(&surface, rgba, width, height) != 0) {
        return;
    }
    int x = 20;
    int y = 16;
    snprintf(line, sizeof(line), "%.1f fps   frame %d   speed %.2gx%s", state->fps, frame->frame,
             state->speed, state->paused ? "   [PAUSED]" : "");
    host_gdi_text(&surface, x, y, box_w - 20, line, 14, state->paused ? COLOR_WARN : COLOR_TEXT, 1);
    y += 20;
    int running = 0;
    for (int i = 0; i < frame->thread_count; i++) {
        if (frame->threads[i].state == HOST_THREAD_RUNNING) {
            running++;
        }
    }
    snprintf(line, sizeof(line), "targets %d   threads %d   clones %d", frame->target_count,
             frame->thread_count > 0 ? frame->thread_count : running, frame->clones);
    host_gdi_text(&surface, x, y, box_w - 20, line, 14, COLOR_TEXT, 0);
    y += 20;
    const char *source = state->source != NULL ? state->source : "?";
    const char *slash = strrchr(source, '/');
    const char *backslash = strrchr(source, '\\');
    if (backslash != NULL && (slash == NULL || backslash > slash)) {
        slash = backslash;
    }
    snprintf(line, sizeof(line), "source: %s", slash != NULL ? slash + 1 : source);
    host_gdi_text(&surface, x, y, box_w - 20, line, 13, COLOR_DIM, 0);
    y += 18;
    if (state->debug_layer) {
        snprintf(line, sizeof(line), "DEBUG — %s to return",
                 state->toggle_label != NULL ? state->toggle_label : "F1");
        host_gdi_text(&surface, x, y, box_w - 20, line, 14, COLOR_WARN, 1);
        y += 20;
    }
    if (state->demo) {
        host_gdi_text(&surface, x, y, box_w - 20,
                      "DEMO - trace replay, not playable", 13, COLOR_WARN, 0);
        y += 18;
    }
    if (show_mouse) {
        snprintf(line, sizeof(line), "mouse %.0f, %.0f%s%s", state->mouse_x, state->mouse_y,
                 state->mouse_down ? "  down" : "", state->mouse_locked ? "  LOCKED" : "");
        host_gdi_text(&surface, x, y, box_w - 20, line, 13,
                      state->mouse_locked ? COLOR_ACCENT : COLOR_DIM, 0);
        y += 18;
    }
    if (show_user) {
        snprintf(line, sizeof(line), "user: %s", state->username);
        host_gdi_text(&surface, x, y, box_w - 20, line, 13, COLOR_DIM, 0);
        y += 18;
    }
    if (show_settings) {
        host_gdi_text(&surface, x, y, box_w - 20, state->settings, 12, COLOR_DIM, 0);
        y += 16;
    }
    host_gdi_text(&surface, x, y, box_w - 20, "H help  space pause  n step  o overlay", 13,
                  COLOR_DIM, 0);
    host_gdi_detach(&surface, rgba);
    (void)stage_px_w;
    (void)stage_px_h;
}

static void draw_selection(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                           const host_project *project, const host_frame *frame, int selected)
{
    if (selected < 0 || selected >= frame->target_count) {
        return;
    }
    double scale = (double)stage_px_w / project->stage_w;
    double x = 0, y = 0, w = 0, h = 0;
    if (!target_bounds(project, frame, selected, scale, &x, &y, &w, &h)) {
        return;
    }
    int x0 = (int)x - 2;
    int y0 = (int)y - 2;
    int x1 = (int)(x + w) + 2;
    int y1 = (int)(y + h) + 2;
    if (x1 < 0 || y1 < 0 || x0 > stage_px_w || y0 > stage_px_h) {
        return;
    }
    int thickness = 2;
    host_gdi_fill(rgba, width, height, x0, y0, x1 - x0, thickness, COLOR_SELECT, 255);
    host_gdi_fill(rgba, width, height, x0, y1 - thickness, x1 - x0, thickness, COLOR_SELECT, 255);
    host_gdi_fill(rgba, width, height, x0, y0, thickness, y1 - y0, COLOR_SELECT, 255);
    host_gdi_fill(rgba, width, height, x1 - thickness, y0, thickness, y1 - y0, COLOR_SELECT, 255);
}

static void draw_panel(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                       const host_project *project, const host_frame *frame,
                       const host_ui_state *state)
{
    int panel_x = stage_px_w;
    int panel_w = width - panel_x;
    if (panel_w <= 0) {
        return;
    }
    host_gdi_fill(rgba, width, height, panel_x, 0, panel_w, height, COLOR_PANEL, 255);
    host_gdi_fill(rgba, width, height, panel_x, 0, 2, height, COLOR_HEADER, 255);
    host_gdi_surface surface;
    if (host_gdi_attach(&surface, rgba, width, height) != 0) {
        return;
    }
    text_cursor cursor;
    cursor.surface = &surface;
    cursor.x = panel_x + 16;
    cursor.y = 14;
    cursor.width = panel_w - 32;
    cursor.line_height = 18;
    char line[512];

    /* Session summary on its own header line, legible at a glance. */
    snprintf(line, sizeof(line), "fps %5.1f  frame %d  tgt %d  thr %d", state->fps, frame->frame,
             frame->target_count, frame->thread_count);
    if (state->show_inspector) {
        host_gdi_fill(rgba, width, height, panel_x + 2, 0, panel_w - 2, 46, COLOR_HEADER, 255);
        host_gdi_text(&surface, cursor.x, 7, cursor.width, "TARGET INSPECTOR", 14, COLOR_ACCENT, 1);
        host_gdi_text(&surface, cursor.x, 25, cursor.width, line, 14, COLOR_TEXT, 1);
        cursor.y = 54;
        int selected = state->selected;
        if (selected < 0 || selected >= frame->target_count) {
            cursor_line(&cursor, "Click a sprite to inspect it.", COLOR_DIM, 0);
            cursor_line(&cursor, "Tab cycles through targets.", COLOR_DIM, 0);
        } else {
            const host_target_state *target = &frame->targets[selected];
            snprintf(line, sizeof(line), "%s%s", target->name != NULL ? target->name : "?",
                     target->clone ? "  (clone)" : "");
            cursor_line(&cursor, line, COLOR_TEXT, 1);
            snprintf(line, sizeof(line), "x %.2f   y %.2f   dir %.1f", target->x, target->y,
                     target->direction);
            cursor_line(&cursor, line, COLOR_TEXT, 0);
            snprintf(line, sizeof(line), "size %.1f%%   visible %s   costume %d %s", target->size,
                     target->visible ? "yes" : "no", target->costume,
                     costume_name(project, frame, selected));
            cursor_line(&cursor, line, COLOR_TEXT, 0);
            if (target->def_index >= 0 && target->def_index < project->target_count) {
                const host_target_def *def = &project->targets[target->def_index];
                snprintf(line, sizeof(line), "layer %d   rotation %s   volume %.0f", def->layer,
                         def->rotation_style == 0   ? "all around"
                         : def->rotation_style == 1 ? "left-right"
                                                    : "don't rotate",
                         target->volume);
                cursor_line(&cursor, line, COLOR_DIM, 0);
            }
            if (target->say != NULL) {
                snprintf(line, sizeof(line), "%s: %s", target->say_think ? "thinks" : "says",
                         target->say);
                cursor_line(&cursor, line, COLOR_WARN, 0);
            }
            cursor.y += 6;
            snprintf(line, sizeof(line), "VARIABLES (%d)", target->var_count);
            cursor_line(&cursor, line, COLOR_ACCENT, 1);
            if (target->var_count == 0) {
                cursor_line(&cursor, "none", COLOR_DIM, 0);
            }
            for (int i = 0; i < target->var_count; i++) {
                char value[160];
                format_value(&target->vars[i].val, value, sizeof(value));
                if (strlen(value) > 60) {
                    value[57] = '.';
                    value[58] = '.';
                    value[59] = '.';
                    value[60] = '\0';
                }
                snprintf(line, sizeof(line), "%s = %s", target->vars[i].key, value);
                cursor_line(&cursor, line, COLOR_TEXT, 0);
                if (cursor.y > height - 220) {
                    cursor_line(&cursor, "...", COLOR_DIM, 0);
                    break;
                }
            }
            cursor.y += 6;
            snprintf(line, sizeof(line), "LISTS (%d)", target->list_count);
            cursor_line(&cursor, line, COLOR_ACCENT, 1);
            if (target->list_count == 0) {
                cursor_line(&cursor, "none", COLOR_DIM, 0);
            }
            for (int i = 0; i < target->list_count; i++) {
                const host_list *list = &target->lists[i];
                snprintf(line, sizeof(line), "%s [%d]", list->key, list->count);
                cursor_line(&cursor, line, COLOR_TEXT, 0);
                char joined[400];
                size_t used = 0;
                joined[0] = '\0';
                for (int k = 0; k < list->count && k < 12 && used + 24 < sizeof(joined); k++) {
                    char value[64];
                    format_value(&list->items[k], value, sizeof(value));
                    int written = snprintf(joined + used, sizeof(joined) - used, "%s%s",
                                           k > 0 ? ", " : "", value);
                    if (written > 0) {
                        used += (size_t)written;
                    }
                }
                if (list->count > 12) {
                    snprintf(joined + used, sizeof(joined) - used, ", ...");
                }
                snprintf(line, sizeof(line), "  %s", joined);
                cursor_line(&cursor, line, COLOR_DIM, 0);
                if (cursor.y > height - 120) {
                    break;
                }
            }
        }
    }

    if (state->show_threads) {
        int threads_top = state->show_inspector ? (height > 520 ? height - 260 : cursor.y + 10) : 54;
        if (!state->show_inspector) {
            host_gdi_fill(rgba, width, height, panel_x + 2, 0, panel_w - 2, 46, COLOR_HEADER, 255);
            host_gdi_text(&surface, cursor.x, 7, cursor.width, "THREADS", 14, COLOR_ACCENT, 1);
            host_gdi_text(&surface, cursor.x, 25, cursor.width, line, 14, COLOR_TEXT, 1);
        }
        host_gdi_fill(rgba, width, height, panel_x + 2, threads_top - 6, panel_w - 2, 1,
                      COLOR_HEADER, 255);
        cursor.y = threads_top;
        snprintf(line, sizeof(line), "THREADS (%d)", frame->thread_count);
        cursor_line(&cursor, line, COLOR_ACCENT, 1);
        if (frame->thread_count == 0) {
            cursor_line(&cursor, "no thread data in this frame source", COLOR_DIM, 0);
        }
        for (int i = 0; i < frame->thread_count; i++) {
            const host_thread_info *thread = &frame->threads[i];
            const char *state_text = thread->state == HOST_THREAD_RUNNING   ? "running"
                                     : thread->state == HOST_THREAD_WAITING ? "waiting"
                                                                            : "done";
            unsigned color = thread->state == HOST_THREAD_RUNNING   ? COLOR_OK
                             : thread->state == HOST_THREAD_WAITING ? COLOR_WARN
                                                                    : COLOR_DIM;
            char name[20];
            char script[56];
            const char *raw_name = thread->target != NULL ? thread->target : "?";
            const char *raw_script = thread->script != NULL ? thread->script : "";
            snprintf(name, sizeof(name), "%s", raw_name);
            if (strlen(raw_name) >= sizeof(name) - 2) {
                name[sizeof(name) - 3] = '.';
                name[sizeof(name) - 2] = '.';
                name[sizeof(name) - 1] = '\0';
            }
            snprintf(script, sizeof(script), "%s", raw_script);
            if (strlen(raw_script) >= sizeof(script) - 2) {
                script[sizeof(script) - 3] = '.';
                script[sizeof(script) - 2] = '.';
                script[sizeof(script) - 1] = '\0';
            }
            if (thread->line > 0) {
                snprintf(line, sizeof(line), "%-12s %-7s %s L%d", name, state_text, script,
                         thread->line);
            } else {
                snprintf(line, sizeof(line), "%-12s %-7s %s", name, state_text, script);
            }
            cursor_line(&cursor, line, color, 0);
            if (cursor.y > height - 20) {
                break;
            }
        }
    }
    host_gdi_detach(&surface, rgba);
    (void)stage_px_h;
}

static void draw_help(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                      const host_ui_state *state)
{
    int box_w = 560;
    int box_h = 340;
    if (box_w > width) {
        box_w = width - 20;
    }
    if (box_h > height) {
        box_h = height - 20;
    }
    int x = (stage_px_w - box_w) / 2;
    int y = (stage_px_h - box_h) / 2;
    if (x < 0) {
        x = 0;
    }
    if (y < 0) {
        y = 0;
    }
    host_gdi_fill(rgba, width, height, x - 2, y - 2, box_w + 4, box_h + 4, 0x000000, 220);
    host_gdi_fill(rgba, width, height, x, y, box_w, box_h, 0x15151Bu, 255);
    host_gdi_surface surface;
    if (host_gdi_attach(&surface, rgba, width, height) != 0) {
        return;
    }
    int cursor_y = y + 14;
    host_gdi_text(&surface, x + 20, cursor_y, box_w - 40, "scratch2lua host - keys", 18,
                  COLOR_ACCENT, 1);
    cursor_y += 28;
    const char *toggle = state->toggle_label != NULL ? state->toggle_label : "F1";
    char line[512];
    if (state->debug_layer) {
        snprintf(line, sizeof(line), "DEBUG — %s to return", toggle);
        host_gdi_text(&surface, x + 20, cursor_y, box_w - 40, line, 14, COLOR_WARN, 1);
    } else {
        snprintf(line, sizeof(line), "Debug layer: off — press %s to open debug controls", toggle);
        host_gdi_text(&surface, x + 20, cursor_y, box_w - 40, line, 14, COLOR_DIM, 0);
    }
    cursor_y += 22;
    snprintf(line, sizeof(line), "Project keys: %s",
             state->project_keys != NULL && state->project_keys[0] != '\0' ? state->project_keys
                                                                           : "none");
    int used = host_gdi_text(&surface, x + 20, cursor_y, box_w - 40, line, 13, COLOR_DIM, 0);
    cursor_y += (used > 0 ? used : 18) + 6;
    int col_w = (box_w - 40) / 2;
    int right_x = x + 20 + col_w + 8;
    static const char *left_keys[] = {
        "Space       pause / resume",
        "N or Right  step frame",
        "1 2 3 4     speed 0.25x-4x",
        "R           restart project",
        "O           toggle overlay",
        "I           toggle inspector",
        "T           toggle threads",
    };
    static const char *right_keys[] = {
        "Tab         next target",
        "B           breakpoint",
        "V           pin variables",
        "L           clear log",
        "H           this help",
        "F1          help (if not toggle)",
        "Esc         close layer / quit",
        "Click       select sprite",
    };
    int row_y = cursor_y;
    for (size_t i = 0; i < sizeof(left_keys) / sizeof(left_keys[0]); i++) {
        host_gdi_text(&surface, x + 20, row_y, col_w, left_keys[i], 13, COLOR_TEXT, 0);
        row_y += 20;
    }
    int right_y = cursor_y;
    for (size_t i = 0; i < sizeof(right_keys) / sizeof(right_keys[0]); i++) {
        host_gdi_text(&surface, right_x, right_y, col_w, right_keys[i], 13, COLOR_TEXT, 0);
        right_y += 20;
    }
    cursor_y = row_y > right_y ? row_y : right_y;
    cursor_y += 4;
    host_gdi_text(&surface, x + 20, cursor_y, box_w - 40,
                  "While the debug layer is closed the project owns the keyboard.", 12, COLOR_DIM,
                  0);
    cursor_y += 16;
    host_gdi_text(&surface, x + 20, cursor_y, box_w - 40,
                  "Esc closes the layer; Esc again quits the window.", 12, COLOR_DIM, 0);
    cursor_y += 16;
    host_gdi_text(&surface, x + 20, cursor_y, box_w - 40,
                  "Frames are stepped by a fixed accumulator; offscreen renders match.", 12,
                  COLOR_DIM, 0);
    host_gdi_detach(&surface, rgba);
}

static unsigned long long hash_bytes(unsigned long long hash, const void *data, size_t len)
{
    const unsigned char *p = data;
    for (size_t i = 0; i < len; i++) {
        hash ^= p[i];
        hash *= 1099511628211ULL;
    }
    return hash;
}

static unsigned long long hash_text(unsigned long long hash, const char *text)
{
    return hash_bytes(hash, text != NULL ? text : "?", text != NULL ? strlen(text) : 1);
}

static unsigned long long panel_content_hash(const host_project *project, const host_frame *frame,
                                             const host_ui_state *state)
{
    unsigned long long hash = 1469598103934665603ULL;
    hash = hash_bytes(hash, &state->show_inspector, sizeof(state->show_inspector));
    hash = hash_bytes(hash, &state->show_threads, sizeof(state->show_threads));
    hash = hash_bytes(hash, &state->selected, sizeof(state->selected));
    hash = hash_bytes(hash, &state->paused, sizeof(state->paused));
    hash = hash_bytes(hash, &state->speed, sizeof(state->speed));
    hash = hash_bytes(hash, &state->demo, sizeof(state->demo));
    hash = hash_bytes(hash, &frame->frame, sizeof(frame->frame));
    hash = hash_bytes(hash, &frame->target_count, sizeof(frame->target_count));
    if (state->show_inspector && state->selected >= 0 && state->selected < frame->target_count) {
        const host_target_state *target = &frame->targets[state->selected];
        hash = hash_text(hash, target->name);
        hash = hash_bytes(hash, &target->clone, sizeof(target->clone));
        hash = hash_bytes(hash, &target->x, sizeof(target->x));
        hash = hash_bytes(hash, &target->y, sizeof(target->y));
        hash = hash_bytes(hash, &target->direction, sizeof(target->direction));
        hash = hash_bytes(hash, &target->size, sizeof(target->size));
        hash = hash_bytes(hash, &target->visible, sizeof(target->visible));
        hash = hash_bytes(hash, &target->costume, sizeof(target->costume));
        hash = hash_bytes(hash, &target->volume, sizeof(target->volume));
        hash = hash_text(hash, target->say);
        hash = hash_bytes(hash, &target->say_think, sizeof(target->say_think));
        hash = hash_bytes(hash, &target->def_index, sizeof(target->def_index));
        if (target->def_index >= 0 && target->def_index < project->target_count) {
            const host_target_def *def = &project->targets[target->def_index];
            hash = hash_bytes(hash, &def->layer, sizeof(def->layer));
            hash = hash_bytes(hash, &def->rotation_style, sizeof(def->rotation_style));
        }
        for (int i = 0; i < target->var_count; i++) {
            hash = hash_text(hash, target->vars[i].key);
            hash = hash_bytes(hash, &target->vars[i].val.kind,
                              sizeof(target->vars[i].val.kind));
            hash = hash_bytes(hash, &target->vars[i].val.num, sizeof(target->vars[i].val.num));
            hash = hash_text(hash, target->vars[i].val.str);
        }
        for (int i = 0; i < target->list_count; i++) {
            hash = hash_text(hash, target->lists[i].key);
            hash = hash_bytes(hash, &target->lists[i].count, sizeof(target->lists[i].count));
            for (int k = 0; k < target->lists[i].count && k < 12; k++) {
                hash = hash_text(hash, target->lists[i].items[k].str);
            }
        }
    }
    if (state->show_threads) {
        hash = hash_bytes(hash, &frame->thread_count, sizeof(frame->thread_count));
        for (int i = 0; i < frame->thread_count; i++) {
            hash = hash_text(hash, frame->threads[i].target);
            hash = hash_text(hash, frame->threads[i].script);
            hash = hash_bytes(hash, &frame->threads[i].state, sizeof(frame->threads[i].state));
        }
    }
    return hash;
}

void host_ui_draw(uint8_t *rgba, int width, int height, int stage_px_w, int stage_px_h,
                  const host_project *project, const host_frame *frame, host_ui_state *state)
{
    /* The trace reader keeps list contents as byte ranges, because the renderer
     * never reads them and on a software-3D project they are most of a frame's
     * bytes. The inspector is the only consumer and it shows one target, so
     * materialise just that one before the panel hash looks at it. */
    if (state->show_inspector) {
        host_frame_materialise_lists((host_frame *)frame, state->selected);
    }
    if (state->show_inspector || state->show_threads) {
        int panel_w = width - stage_px_w;
        if (panel_w > 0) {
            unsigned long long hash = panel_content_hash(project, frame, state);
            int cache_ok = state->panel_cache != NULL &&
                           state->panel_cache_w == panel_w && state->panel_cache_h == height;
            if (cache_ok && state->panel_hash == hash) {
                /* Content unchanged since the last draw: serve the cache. */
                for (int row = 0; row < height; row++) {
                    memcpy(rgba + ((size_t)row * width + stage_px_w) * 4,
                           state->panel_cache + (size_t)row * panel_w * 4,
                           (size_t)panel_w * 4);
                }
            } else {
                /* Live content changes every frame, so redraw at most at
                 * ~10 Hz and show the cached strip in between; a paused or
                 * first draw is immediate. */
                double now = host_window_seconds();
                if (!cache_ok || state->paused || now - state->panel_last_draw >= 0.1) {
                    draw_panel(rgba, width, height, stage_px_w, stage_px_h, project, frame,
                               state);
                    size_t need = (size_t)panel_w * (size_t)height * 4;
                    if (state->panel_cache_w != panel_w || state->panel_cache_h != height ||
                        state->panel_cache == NULL) {
                        uint8_t *grown = (uint8_t *)realloc(state->panel_cache, need);
                        if (grown != NULL) {
                            state->panel_cache = grown;
                            state->panel_cache_w = panel_w;
                            state->panel_cache_h = height;
                        }
                    }
                    if (state->panel_cache != NULL && state->panel_cache_w == panel_w &&
                        state->panel_cache_h == height) {
                        for (int row = 0; row < height; row++) {
                            memcpy(state->panel_cache + (size_t)row * panel_w * 4,
                                   rgba + ((size_t)row * width + stage_px_w) * 4,
                                   (size_t)panel_w * 4);
                        }
                        state->panel_hash = hash;
                        state->panel_last_draw = now;
                    }
                } else {
                    for (int row = 0; row < height; row++) {
                        memcpy(rgba + ((size_t)row * width + stage_px_w) * 4,
                               state->panel_cache + (size_t)row * panel_w * 4,
                               (size_t)panel_w * 4);
                    }
                }
            }
        }
    }
    if (state->selected >= 0) {
        draw_selection(rgba, width, height, stage_px_w, stage_px_h, project, frame, state->selected);
    }
    if (state->show_overlay) {
        draw_overlay(rgba, width, height, stage_px_w, stage_px_h, frame, state);
    }
    if (state->show_help) {
        draw_help(rgba, width, height, stage_px_w, stage_px_h, state);
    }
    if (state->debug_layer && !state->show_overlay && !state->show_help) {
        char badge[128];
        snprintf(badge, sizeof(badge), "DEBUG — %s to return",
                 state->toggle_label != NULL ? state->toggle_label : "F1");
        host_gdi_fill(rgba, width, height, 10, 10, 280, 30, 0x000000, 170);
        host_gdi_surface surface;
        if (host_gdi_attach(&surface, rgba, width, height) == 0) {
            host_gdi_text(&surface, 18, 16, 264, badge, 14, COLOR_WARN, 1);
            host_gdi_detach(&surface, rgba);
        }
    }
    if (state->error != NULL && state->error[0] != '\0') {
        int banner_h = 44;
        int banner_y = stage_px_h - banner_h;
        host_gdi_fill(rgba, width, height, 0, banner_y, stage_px_w, banner_h, 0x5A1414, 235);
        host_gdi_surface surface;
        if (host_gdi_attach(&surface, rgba, width, height) == 0) {
            host_gdi_text(&surface, 12, banner_y + 6, stage_px_w - 24, state->error, 14,
                          COLOR_ERROR, 1);
            host_gdi_detach(&surface, rgba);
        }
    }
}

int host_ui_pick(const uint8_t *ids, int ids_w, int ids_h, int x, int y)
{
    if (ids == NULL || x < 0 || y < 0 || x >= ids_w || y >= ids_h) {
        return -1;
    }
    /* Search a small neighbourhood so thin sprites are still clickable. */
    for (int radius = 0; radius <= 4; radius++) {
        for (int dy = -radius; dy <= radius; dy++) {
            for (int dx = -radius; dx <= radius; dx++) {
                if (radius > 0 && abs(dx) != radius && abs(dy) != radius) {
                    continue;
                }
                int px = x + dx;
                int py = y + dy;
                if (px < 0 || py < 0 || px >= ids_w || py >= ids_h) {
                    continue;
                }
                unsigned slot = ids[((size_t)py * ids_w + px) * 4];
                if (slot != 0) {
                    return (int)slot - 1;
                }
            }
        }
    }
    return -1;
}

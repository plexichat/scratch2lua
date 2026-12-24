#include "host_render_internal.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "gpu/host_gpu.h"
#include "host_win32.h"

/* ------------------------------------------------------------------------- */
/* Costume cache                                                             */
/* ------------------------------------------------------------------------- */

void note_missing(host_render *render, const char *target, const char *costume,
                  const char *reason)
{
    for (int i = 0; i < render->missing_count; i++) {
        host_missing_asset *m = &render->missing[i];
        if (strcmp(m->target, target) == 0 && strcmp(m->costume, costume) == 0 &&
            strcmp(m->reason, reason) == 0) {
            return;
        }
    }
    if (render->missing_count == render->missing_cap) {
        int cap = render->missing_cap > 0 ? render->missing_cap * 2 : 8;
        host_missing_asset *grown =
            (host_missing_asset *)realloc(render->missing, sizeof(host_missing_asset) * (size_t)cap);
        if (grown == NULL) {
            return;
        }
        render->missing = grown;
        render->missing_cap = cap;
    }
    host_missing_asset *m = &render->missing[render->missing_count++];
    snprintf(m->target, sizeof(m->target), "%s", target != NULL ? target : "?");
    snprintf(m->costume, sizeof(m->costume), "%s", costume != NULL ? costume : "?");
    snprintf(m->reason, sizeof(m->reason), "%s", reason != NULL ? reason : "rasterisation failed");
}

costume_cache_entry *cache_find(host_render *render, int asset_index, int scale,
                                int *asset_failed, char *err, size_t errlen)
{
    *asset_failed = 0;
    for (int i = 0; i < render->cache_count; i++) {
        if (render->cache[i].asset_index == asset_index && render->cache[i].scale == scale) {
            if (!render->cache[i].loaded) {
                snprintf(err, errlen, "%s", render->cache[i].error);
                *asset_failed = 1;
                return NULL;
            }
            return &render->cache[i];
        }
    }
    if (render->cache_count == render->cache_cap) {
        int cap = render->cache_cap > 0 ? render->cache_cap * 2 : 64;
        costume_cache_entry *grown =
            (costume_cache_entry *)realloc(render->cache, sizeof(costume_cache_entry) * (size_t)cap);
        if (grown == NULL) {
            snprintf(err, errlen, "out of memory growing the costume cache");
            return NULL;
        }
        render->cache = grown;
        render->cache_cap = cap;
    }
    costume_cache_entry *entry = &render->cache[render->cache_count++];
    memset(entry, 0, sizeof(*entry));
    entry->asset_index = asset_index;
    entry->scale = scale;
    const host_asset *asset = &render->project->assets[asset_index];
    char image_err[256] = {0};
    float logical_w = 0.0f, logical_h = 0.0f;
    if (host_image_load_memory(asset->data, asset->len, asset->name, (float)scale, &entry->image,
                               &logical_w, &logical_h, image_err, sizeof(image_err)) != 0) {
        snprintf(entry->error, sizeof(entry->error), "%s", image_err);
        entry->loaded = 0;
        snprintf(err, errlen, "%s", entry->error);
        *asset_failed = 1;
        return NULL;
    }
    /* Opacity scan for the sprite fast path, then the loud-failure check for
     * a decode that succeeds but rasterises nothing visible. */
    entry->is_vector = entry->image.is_vector;
    entry->opaque = 1;
    {
        size_t total = (size_t)entry->image.w * (size_t)entry->image.h;
        int visible = 0;
        for (size_t i = 0; i < total; i++) {
            if (entry->image.rgba[i * 4 + 3] != 255) {
                entry->opaque = 0;
            }
            if (entry->image.rgba[i * 4 + 3] > 0) {
                visible = 1;
            }
        }
        if (!visible) {
            snprintf(entry->error, sizeof(entry->error),
                     "%s decoded to no visible pixels", asset->name);
            host_image_free(&entry->image);
            memset(&entry->image, 0, sizeof(entry->image));
            entry->loaded = 0;
            snprintf(err, errlen, "%s", entry->error);
            *asset_failed = 1;
            return NULL;
        }
    }
    entry->loaded = 1;
    return entry;
}

/* ------------------------------------------------------------------------- */
/* Scene composition                                                         */
/* ------------------------------------------------------------------------- */

void clear_canvas(host_render *render)
{
    /* scratch-render clears its canvas to opaque white before drawing; an
     * empty backdrop leaves that white showing, so the stage under-layer is
     * white, not transparent black. */
    size_t pixels = (size_t)render->width * (size_t)render->height;
    memset(render->canvas, 0xFF, pixels * 4);
    if (render->ids != NULL) {
        memset(render->ids, 0, (size_t)render->width * (size_t)render->height * sizeof(uint16_t));
    }
}

int draw_target(host_render *render, const host_frame *frame, int index, char *err,
                size_t errlen)
{
    const host_target_state *target = &frame->targets[index];
    if (!target->visible) {
        return 0;
    }
    if (target->def_index < 0 || target->def_index >= render->project->target_count) {
        snprintf(err, errlen, "target \"%s\" is not declared by the project",
                 target->name != NULL ? target->name : "?");
        return -1;
    }
    const host_target_def *def = &render->project->targets[target->def_index];
    int costume_index = target->costume - 1;
    if (costume_index < 0 || costume_index >= def->costume_count) {
        snprintf(err, errlen, "target \"%s\" costume %d is out of range (%d costumes)", def->name,
                 target->costume, def->costume_count);
        return -1;
    }
    const host_costume *costume = &def->costumes[costume_index];
    if (costume->asset_index < 0 || costume->asset_index >= render->project->asset_count) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has no asset (%s)", def->name,
                 costume->name, costume->asset);
        return -1;
    }
    int raster_scale = (int)render->scale;
    if (raster_scale < 1) {
        raster_scale = 1;
    }
    int asset_failed = 0;
    costume_cache_entry *entry =
        cache_find(render, costume->asset_index, raster_scale, &asset_failed, err, errlen);
    if (entry == NULL) {
        if (asset_failed) {
            note_missing(render, def->name, costume->name, err);
            err[0] = '\0';
            return 0;
        }
        return -1;
    }
    const host_image *image = &entry->image;
    double logical_w = costume->w > 0.0f ? costume->w : (double)image->w / (double)costume->resolution;
    double logical_h = costume->h > 0.0f ? costume->h : (double)image->h / (double)costume->resolution;
    double rcx = costume->cx;
    double rcy = costume->cy;
    if (logical_w <= 0.0 || logical_h <= 0.0) {
        snprintf(err, errlen, "target \"%s\" costume \"%s\" has zero size", def->name, costume->name);
        return -1;
    }
    double size_factor = target->size / 100.0;
    double draw_w = logical_w * size_factor * render->scale;
    double draw_h = logical_h * size_factor * render->scale;
    double direction = target->direction;
    if (direction > 180.0) {
        direction -= 360.0;
    } else if (direction < -180.0) {
        direction += 360.0;
    }
    int mirror = 0;
    double angle = 0.0;
    switch (def->rotation_style) {
    case 1:
        mirror = direction < 0.0;
        angle = 0.0;
        break;
    case 2:
        angle = 0.0;
        break;
    default:
        angle = (direction - 90.0) * 3.14159265358979323846 / 180.0;
        break;
    }
    int is_stage = target->def_index == 0 && def->is_stage;
    if (is_stage) {
        angle = 0.0;
        mirror = 0;
    }
    double origin_x = (render->stage_w * 0.5 + target->x) * render->scale;
    double origin_y = (render->stage_h * 0.5 - target->y) * render->scale;
    /* Shift the origin so the costume's rotation centre lands on the target. */
    double centre_offset_x = size_factor * render->scale * (rcx - logical_w * 0.5);
    double centre_offset_y = size_factor * render->scale * (rcy - logical_h * 0.5);
    draw_params params;
    memset(&params, 0, sizeof(params));
    params.image = image;
    params.origin_x = origin_x;
    params.origin_y = origin_y;
    params.angle = angle;
    params.step_x = draw_w / (double)image->w;
    params.step_y = draw_h / (double)image->h;
    params.mirror = mirror;
    params.fx = target->fx;
    params.alpha = 1.0;
    if (target->fx.have & HOST_FX_GHOST) {
        params.alpha = clamp_d(1.0 - target->fx.ghost / 100.0, 0.0, 1.0);
    }
    params.brightness = (target->fx.have & HOST_FX_BRIGHTNESS) ? target->fx.brightness * 2.55 : 0.0;
    params.saturation =
        (target->fx.have & HOST_FX_SATURATION) ? clamp_d(1.0 + target->fx.saturation / 100.0, 0.0, 3.0)
                                              : 1.0;
    params.hue = (target->fx.have & HOST_FX_COLOR) ? target->fx.color * 0.005 : 0.0;
    params.write_ids = render->options.draw_ids && !is_stage;
    params.src_opaque = entry->opaque;
    params.nearest = !entry->is_vector;
    params.slot = index + 1;
    params.clip_x0 = 0;
    params.clip_y0 = 0;
    params.clip_x1 = render->width;
    params.clip_y1 = render->height;
    (void)centre_offset_x;
    (void)centre_offset_y;
    /* draw_bitmap rotates about the sprite position; move the image so that its
     * rotation centre coincides with that position by biasing the sample centre. */
    params.origin_x = origin_x;
    params.origin_y = origin_y;
    /* The bitmap centre used by draw_bitmap is image centre; the costume's
     * rotation centre may be elsewhere, so translate the origin by the delta. */
    double delta_x = (rcx - logical_w * 0.5) * size_factor * render->scale;
    double delta_y = (rcy - logical_h * 0.5) * size_factor * render->scale;
    double rot_dx = delta_x * cos(angle) - delta_y * sin(angle);
    double rot_dy = delta_x * sin(angle) + delta_y * cos(angle);
    params.origin_x = origin_x - rot_dx;
    params.origin_y = origin_y - rot_dy;
    if (mirror) {
        params.origin_x = origin_x + rot_dx;
    }
    draw_bitmap(render, &params);
    return 0;
}

/* True when drawing target `index` paints every pixel of the stage with an
 * opaque colour: it is visible, axis-aligned, has no transparency and its drawn
 * rectangle contains the whole canvas. A later sprite that satisfies this hides
 * every sprite drawn before it, so those draws can be skipped. Any costume that
 * cannot be rasterised returns 0 here and is reported by draw_target instead. */
int target_covers_stage(host_render *render, const host_frame *frame, int index)
{
    const host_target_state *target = &frame->targets[index];
    if (!target->visible) {
        return 0;
    }
    if (target->def_index < 0 || target->def_index >= render->project->target_count) {
        return 0;
    }
    const host_target_def *def = &render->project->targets[target->def_index];
    if (def->is_stage) {
        return 0;
    }
    int costume_index = target->costume - 1;
    if (costume_index < 0 || costume_index >= def->costume_count) {
        return 0;
    }
    const host_costume *costume = &def->costumes[costume_index];
    if (costume->asset_index < 0 || costume->asset_index >= render->project->asset_count) {
        return 0;
    }
    int raster_scale = (int)render->scale;
    if (raster_scale < 1) {
        raster_scale = 1;
    }
    int asset_failed = 0;
    char local[256] = {0};
    costume_cache_entry *entry = cache_find(render, costume->asset_index, raster_scale,
                                            &asset_failed, local, sizeof(local));
    if (entry == NULL) {
        if (asset_failed) {
            note_missing(render, target->name, costume->name, local);
        }
        return 0;
    }
    double alpha = 1.0;
    if (target->fx.have & HOST_FX_GHOST) {
        alpha = clamp_d(1.0 - target->fx.ghost / 100.0, 0.0, 1.0);
    }
    if (alpha < 1.0) {
        return 0;
    }
    double direction = target->direction;
    if (direction > 180.0) {
        direction -= 360.0;
    } else if (direction < -180.0) {
        direction += 360.0;
    }
    int mirror = 0;
    double angle = 0.0;
    switch (def->rotation_style) {
    case 1:
        mirror = direction < 0.0;
        angle = 0.0;
        break;
    case 2:
        angle = 0.0;
        break;
    default:
        angle = (direction - 90.0) * 3.14159265358979323846 / 180.0;
        break;
    }
    if (mirror || angle != 0.0) {
        return 0;
    }
    double logical_w =
        costume->w > 0.0f ? costume->w : (double)entry->image.w / (double)costume->resolution;
    double logical_h =
        costume->h > 0.0f ? costume->h : (double)entry->image.h / (double)costume->resolution;
    if (logical_w <= 0.0 || logical_h <= 0.0) {
        return 0;
    }
    double size_factor = target->size / 100.0;
    double draw_w = logical_w * size_factor * render->scale;
    double draw_h = logical_h * size_factor * render->scale;
    double origin_x = (render->stage_w * 0.5 + target->x) * render->scale;
    double origin_y = (render->stage_h * 0.5 - target->y) * render->scale;
    double delta_x = (costume->cx - logical_w * 0.5) * size_factor * render->scale;
    double delta_y = (costume->cy - logical_h * 0.5) * size_factor * render->scale;
    double left = origin_x - delta_x - draw_w * 0.5;
    double top = origin_y - delta_y - draw_h * 0.5;
    if (!(left <= 0.0 && top <= 0.0 && left + draw_w >= (double)render->width &&
          top + draw_h >= (double)render->height)) {
        return 0;
    }
    /* The sprite covers the stage; it only hides what is behind it if the
     * source pixels it samples there are all opaque. Anti-aliased costume edges
     * sit outside the stage for a sprite this large, so test the sampled region
     * rather than the whole image. */
    draw_params probe;
    memset(&probe, 0, sizeof(probe));
    probe.image = &entry->image;
    probe.origin_x = origin_x - delta_x;
    probe.origin_y = origin_y - delta_y;
    probe.step_x = draw_w / (double)entry->image.w;
    probe.step_y = draw_h / (double)entry->image.h;
    int sx0, sy0, sx1, sy1;
    source_rect_for(&probe, 0, 0, render->width, render->height, &sx0, &sy0, &sx1, &sy1);
    return image_region_opaque(&entry->image, sx0, sy0, sx1, sy1);
}

/* Internal phase profiling, active when S2L_PROFILE is set in the
 * environment: prints one averaged summary line every 60 calls. */
static double prof_ms(double start, double now)
{
    return (now - start) * 1000.0;
}

int host_render_frame(host_render *render, const host_frame *frame, uint8_t *rgba, int stride,
                      char *err, size_t errlen)
{
    if (render == NULL || frame == NULL) {
        snprintf(err, errlen, "renderer: null argument");
        return -1;
    }
    if (rgba == NULL && render->gpu == NULL) {
        snprintf(err, errlen, "renderer: the software backend needs a destination buffer");
        return -1;
    }
    static int prof_on = -1;
    static double prof_clear, prof_backdrop, prof_pen, prof_sprites, prof_bubbles, prof_out;
    static int prof_calls;
    static long prof_draws;
    static long prof_first;
    double prof_t0 = 0.0, prof_t1 = 0.0;
    if (render->gpu != NULL) {
        if (host_gpu_frame((host_gpu *)render->gpu, frame, rgba, stride, err, errlen) != 0) {
            return -1;
        }
        if (rgba != NULL) {
            int packed = render->width * 4;
            int use_stride = stride > 0 && stride != packed;
            uint8_t *target = rgba;
            uint8_t *tmp = NULL;
            if (use_stride) {
                tmp = (uint8_t *)malloc((size_t)render->width * (size_t)render->height * 4);
                if (tmp != NULL) {
                    for (int y = 0; y < render->height; y++) {
                        memcpy(tmp + (size_t)y * (size_t)packed,
                               rgba + (size_t)y * (size_t)stride, (size_t)packed);
                    }
                    target = tmp;
                } else {
                    target = NULL;
                }
            }
            if (target != NULL) {
                if (render->options.draw_bubbles) {
                    draw_bubbles(render, frame, target);
                }
                draw_monitors(render, frame, target);
                draw_question(render, frame, target);
                if (render->options.draw_controls) {
                    draw_controls(render, target);
                }
            }
            if (tmp != NULL) {
                for (int y = 0; y < render->height; y++) {
                    memcpy(rgba + (size_t)y * (size_t)stride,
                           tmp + (size_t)y * (size_t)packed, (size_t)packed);
                }
                free(tmp);
            }
        }
        return 0;
    }
    if (prof_on < 0) {
        prof_on = getenv("S2L_PROFILE") != NULL;
    }
    if (prof_on) {
        prof_t0 = host_window_seconds();
    }
    clear_canvas(render);
    if (render->options.draw_ids && render->ids != NULL) {
        memset(render->ids, 0, (size_t)render->width * (size_t)render->height * sizeof(uint16_t));
    }
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_clear += prof_ms(prof_t0, prof_t1);
        prof_t0 = prof_t1;
    }
    /* Backdrop. */
    if (frame->target_count > 0) {
        if (draw_target(render, frame, 0, err, errlen) != 0) {
            return -1;
        }
    }
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_backdrop += prof_ms(prof_t0, prof_t1);
        prof_t0 = prof_t1;
    }
    /* Pen layer between the backdrop and the sprites, as Scratch composites it. */
    if (render->options.draw_pen) {
        if (frame->pen_cumulative) {
            pen_clear(render);
            for (int i = 0; i < frame->pen_count; i++) {
                pen_segment(render, frame->pen[i].x1, frame->pen[i].y1, frame->pen[i].x2,
                            frame->pen[i].y2, frame->pen[i].color, frame->pen[i].size,
                            frame->pen[i].alpha);
                pen_record(render, &frame->pen[i]);
            }
        } else {
            for (int i = 0; i < frame->pen_count; i++) {
                const host_pen_op *op = &frame->pen[i];
                switch (op->kind) {
                case HOST_PEN_CLEAR:
                    pen_clear(render);
                    break;
                case HOST_PEN_LINE:
                    pen_segment(render, op->x1, op->y1, op->x2, op->y2, op->color, op->size,
                                op->alpha);
                    pen_record(render, op);
                    break;
                case HOST_PEN_DOT:
                    /* A dot is a zero-length line (PenSkin.drawPoint calls
                     * drawLine with both endpoints equal), so it takes the
                     * same odd-width snap and the round-cap profile. */
                    pen_segment(render, op->x1, op->y1, op->x1, op->y1, op->color, op->size,
                                op->alpha);
                    pen_record(render, op);
                    break;
                case HOST_PEN_STAMP: {
                    host_frame target_snapshot = *frame;
                    host_target_state stamp_state;
                    int index = op->target;
                    if (index < 0 || index >= frame->target_count) {
                        break;
                    }
                    stamp_state = frame->targets[index];
                    stamp_state.x = op->x1;
                    stamp_state.y = op->y1;
                    stamp_state.size = op->stamp_size;
                    stamp_state.direction = op->direction;
                    stamp_state.visible = 1;
                    if (op->costume > 0) {
                        stamp_state.costume = op->costume;
                    }
                    target_snapshot.targets = &stamp_state;
                    /* Render the stamp into the pen layer by drawing it into a
                     * scratch canvas: swap the canvas, draw, then composite. */
                    uint8_t *saved_canvas = render->canvas;
                    int saved_ids = render->options.draw_ids;
                    render->canvas = render->pen;
                    render->options.draw_ids = 0; /* stamped ink is not clickable */
                    render->pen_has_ink = 1;
                    int rc = draw_target(render, &target_snapshot, 0, err, errlen);
                    render->options.draw_ids = saved_ids;
                    render->canvas = saved_canvas;
                    if (rc != 0) {
                        return -1;
                    }
                    break;
                }
                default:
                    break;
                }
            }
        }
    }
    /* Composite the pen layer. An untouched pen layer is fully transparent,
     * so skipping the pass leaves the canvas bit-identical. The layer
     * accumulates premultiplied colour (blending onto transparent black
     * stores colour already scaled by alpha), so the composite is
     * premultiplied-over: blending again by alpha would square every edge
     * pixel's coverage. */
    if (render->options.draw_pen && render->pen_has_ink) {
        for (size_t i = 0; i < (size_t)render->width * (size_t)render->height; i++) {
            uint8_t *src = render->pen + i * 4;
            if (src[3] == 0) {
                continue;
            }
            uint8_t *dst = render->canvas + i * 4;
            double a = src[3] / 255.0;
            double inv = 1.0 - a;
            dst[0] = clamp_u8(src[0] + dst[0] * inv);
            dst[1] = clamp_u8(src[1] + dst[1] * inv);
            dst[2] = clamp_u8(src[2] + dst[2] * inv);
            dst[3] = clamp_u8(255.0 * (a + (dst[3] / 255.0) * inv));
        }
    }
    /* Sprites in trace order (stage first, then layers, then clones).
     *
     * A sprite that is opaque, axis-aligned and covers the whole stage hides
     * every sprite drawn before it, so the loop can start at the topmost such
     * sprite. The skipped draws would have written pixels that the covering
     * sprite overwrites completely, so the canvas and the id buffer come out
     * identical. The backdrop (index 0) is never skipped: the pen layer
     * composites onto it before the sprites run. */
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_pen += prof_ms(prof_t0, prof_t1);
        prof_t0 = prof_t1;
    }
    int first_sprite = 1;
    for (int i = frame->target_count - 1; i >= 1; i--) {
        if (target_covers_stage(render, frame, i)) {
            first_sprite = i;
            break;
        }
    }
    prof_first += first_sprite;
    for (int i = first_sprite; i < frame->target_count; i++) {
        if (draw_target(render, frame, i, err, errlen) != 0) {
            return -1;
        }
        prof_draws++;
    }
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_sprites += prof_ms(prof_t0, prof_t1);
        prof_t0 = prof_t1;
    }
    if (render->options.draw_bubbles) {
        draw_bubbles(render, frame, render->canvas);
    }
    draw_monitors(render, frame, render->canvas);
    draw_question(render, frame, render->canvas);
    if (render->options.draw_controls) {
        draw_controls(render, render->canvas);
    }
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_bubbles += prof_ms(prof_t0, prof_t1);
        prof_t0 = prof_t1;
    }
    if (stride <= 0 || stride == render->width * 4) {
        memcpy(rgba, render->canvas, (size_t)render->width * (size_t)render->height * 4);
    } else {
        for (int y = 0; y < render->height; y++) {
            memcpy(rgba + (size_t)y * (size_t)stride,
                   render->canvas + (size_t)y * (size_t)render->width * 4,
                   (size_t)render->width * 4);
        }
    }
    if (render->options.draw_ids && render->ids_rgba != NULL) {
        for (size_t i = 0; i < (size_t)render->width * (size_t)render->height; i++) {
            uint16_t slot = render->ids[i];
            uint8_t *dst = render->ids_rgba + i * 4;
            dst[0] = (uint8_t)(slot & 0xFF);
            dst[1] = 0;
            dst[2] = 0;
            dst[3] = 255;
        }
    }
    if (prof_on) {
        prof_t1 = host_window_seconds();
        prof_out += prof_ms(prof_t0, prof_t1);
        prof_calls++;
        if (prof_calls % 60 == 0) {
            fprintf(stderr,
                    "render-phases: %d calls, clear %.2f, backdrop %.2f, pen %.2f, "
                    "sprites %.2f, bubbles %.2f, out %.2f ms/call (%dx%d, %d targets, "
                    "%.1f drawn, first %.1f)\n",
                    prof_calls, prof_clear / prof_calls, prof_backdrop / prof_calls,
                    prof_pen / prof_calls, prof_sprites / prof_calls,
                    prof_bubbles / prof_calls, prof_out / prof_calls,
                    render->width, render->height, frame->target_count,
                    (double)prof_draws / (double)prof_calls,
                    (double)prof_first / (double)prof_calls);
        }
    }
    return 0;
}

const uint8_t *host_render_ids(const host_render *render)
{
    if (render->gpu != NULL) {
        return host_gpu_ids((host_gpu *)render->gpu);
    }
    return render->ids_rgba;
}

int host_render_attach_window(host_render *render, void *hwnd, int client_w, int client_h,
                              int view_x, int view_y, double view_scale, char *err,
                              size_t errlen)
{
    if (render == NULL || render->gpu == NULL) {
        return 1;
    }
    return host_gpu_attach_window((host_gpu *)render->gpu, hwnd, client_w, client_h, view_x,
                                  view_y, view_scale, err, errlen);
}

int host_render_present(host_render *render)
{
    if (render == NULL || render->gpu == NULL) {
        return 1;
    }
    return host_gpu_present((host_gpu *)render->gpu);
}

int host_render_has_present(const host_render *render)
{
    return render != NULL && render->gpu != NULL && host_gpu_has_window((host_gpu *)render->gpu);
}

int host_render_read_presented(host_render *render, uint8_t *rgba, int stride)
{
    if (render == NULL || render->gpu == NULL) {
        return 1;
    }
    return host_gpu_read_presented((host_gpu *)render->gpu, rgba, stride);
}

int host_render_needs_cpu(const host_frame *frame)
{
    if (frame == NULL) {
        return 0;
    }
    if (frame->targets != NULL) {
        for (int i = 0; i < frame->target_count; i++) {
            if (frame->targets[i].say != NULL) {
                return 1;
            }
        }
    }
    if (frame->monitors != NULL) {
        for (int i = 0; i < frame->monitor_count; i++) {
            if (frame->monitors[i].visible) {
                return 1;
            }
        }
    }
    if (frame->question != NULL) {
        return 1;
    }
    return 0;
}

void host_render_reset_pen(host_render *render)
{
    if (render == NULL) {
        return;
    }
    if (render->gpu != NULL) {
        host_gpu_reset_pen((host_gpu *)render->gpu);
        return;
    }
    pen_clear(render);
}

int host_render_pen_marks(const host_render *render)
{
    if (render == NULL) {
        return 0;
    }
    if (render->gpu != NULL) {
        return host_gpu_pen_marks((const host_gpu *)render->gpu);
    }
    return render->pen_mark_count;
}

int host_render_width(const host_render *render)
{
    if (render->gpu != NULL) {
        return host_gpu_width((const host_gpu *)render->gpu);
    }
    return render->width;
}

int host_render_height(const host_render *render)
{
    if (render->gpu != NULL) {
        return host_gpu_height((const host_gpu *)render->gpu);
    }
    return render->height;
}

int host_render_scale(const host_render *render)
{
    if (render->gpu != NULL) {
        return host_gpu_scale((const host_gpu *)render->gpu);
    }
    return (int)render->scale;
}

host_renderer_kind host_render_kind(const host_render *render)
{
    return render->gpu != NULL ? HOST_RENDERER_GPU : HOST_RENDERER_CPU;
}

const char *host_render_description(const host_render *render)
{
    if (render->gpu != NULL) {
        return host_gpu_description((const host_gpu *)render->gpu);
    }
    return "cpu";
}

void host_render_prefetch_gpu(void)
{
    host_gpu_prefetch();
}

host_render *host_render_create(const host_project *project, const host_render_options *options,
                                char *err, size_t errlen)
{
    if (project == NULL) {
        snprintf(err, errlen, "renderer: no project");
        return NULL;
    }
    if (host_project_wait_assets(project, err, errlen) != 0) {
        return NULL;
    }
    host_render *render = (host_render *)calloc(1, sizeof(host_render));
    if (render == NULL) {
        snprintf(err, errlen, "renderer: out of memory");
        return NULL;
    }
    render->project = project;
    render->options = *options;
    if (render->options.scale < 1) {
        render->options.scale = 1;
    }
    if (render->options.kind == HOST_RENDERER_GPU) {
        render->gpu = host_gpu_create(project, &render->options, err, errlen);
        if (render->gpu != NULL) {
            render->scale = (double)host_gpu_scale((host_gpu *)render->gpu);
            render->stage_w = project->stage_w > 0 ? project->stage_w : 480.0;
            render->stage_h = project->stage_h > 0 ? project->stage_h : 360.0;
            render->width = host_gpu_width((host_gpu *)render->gpu);
            render->height = host_gpu_height((host_gpu *)render->gpu);
            return render;
        }
        /* The CPU renderer stays the fallback, but never silently: the caller
         * asked for the GPU and gets a named reason. */
        fprintf(stderr, "scratchhost: gpu renderer unavailable (%s); using the cpu renderer\n",
                err);
        render->options.kind = HOST_RENDERER_CPU;
    }
    render->scale = (double)render->options.scale;
    render->stage_w = project->stage_w > 0 ? project->stage_w : 480.0;
    render->stage_h = project->stage_h > 0 ? project->stage_h : 360.0;
    render->width = (int)lround(render->stage_w * render->scale);
    render->height = (int)lround(render->stage_h * render->scale);
    size_t pixels = (size_t)render->width * (size_t)render->height;
    render->canvas = (uint8_t *)calloc(pixels * 4, 1);
    render->pen = (uint8_t *)calloc(pixels * 4, 1);
    render->ids = (uint16_t *)calloc(pixels, sizeof(uint16_t));
    render->ids_rgba = (uint8_t *)calloc(pixels * 4, 1);
    if (render->canvas == NULL || render->pen == NULL || render->ids == NULL ||
        render->ids_rgba == NULL) {
        host_render_destroy(render);
        snprintf(err, errlen, "renderer: out of memory for a %dx%d stage", render->width,
                 render->height);
        return NULL;
    }
    /* Decode the costumes the project can show straight away — the stage and
     * every target that starts visible — with the renderer, not on the first
     * frame that shows them: a first-use rasterisation is a frame hitch. A
     * target beyond the decoded-pixel budget, and hidden targets, decode on
     * demand. Failures stay on the cache entry and are reported when the
     * costume is drawn. */
    {
        int raster_scale = (int)render->scale;
        if (raster_scale < 1) {
            raster_scale = 1;
        }
        long long budget = (long long)HOST_PRELOAD_PIXEL_BUDGET;
        char local[256];
        for (int t = 0; t < project->target_count && budget > 0; t++) {
            const host_target_def *def = &project->targets[t];
            if (!def->is_stage && !def->visible) {
                continue;
            }
            for (int c = 0; c < def->costume_count && budget > 0; c++) {
                int asset_index = def->costumes[c].asset_index;
                if (asset_index < 0 || asset_index >= project->asset_count) {
                    continue;
                }
                int asset_failed = 0;
                costume_cache_entry *entry =
                    cache_find(render, asset_index, raster_scale, &asset_failed, local,
                               sizeof(local));
                if (entry != NULL) {
                    budget -= (long long)entry->image.w * (long long)entry->image.h;
                }
            }
        }
    }
    return render;
}

int host_render_missing_count(const host_render *render)
{
    return render != NULL ? render->missing_count : 0;
}

const host_missing_asset *host_render_missing(const host_render *render, int index)
{
    if (render == NULL || index < 0 || index >= render->missing_count) {
        return NULL;
    }
    return &render->missing[index];
}

void host_render_destroy(host_render *render)
{
    if (render == NULL) {
        return;
    }
    free(render->bubble_right);
    if (render->gpu != NULL) {
        host_gpu_destroy((host_gpu *)render->gpu);
        free(render);
        return;
    }
    for (int i = 0; i < render->cache_count; i++) {
        host_image_free(&render->cache[i].image);
    }
    free(render->cache);
    free(render->missing);
    free(render->pen_marks);
    free(render->canvas);
    free(render->pen);
    free(render->ids);
    free(render->ids_rgba);
    free(render);
}

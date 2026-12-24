#include "host_engine_source.h"

#include "tw/tw_settings.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef S2L_HAVE_ENGINE

static char *dup_text(const char *s)
{
    if (s == NULL) {
        return NULL;
    }
    size_t n = strlen(s) + 1;
    char *copy = (char *)malloc(n);
    if (copy != NULL) {
        memcpy(copy, s, n);
    }
    return copy;
}

int engine_source_open(engine_source *source, const char *project_dir, int fps, unsigned seed,
                       int trace_lists, const tw_settings *tw, char *err, size_t errlen)
{
    memset(source, 0, sizeof(*source));
    s2l_engine_config config;
    memset(&config, 0, sizeof(config));
    config.fps = fps > 0 ? fps : 30;
    config.seed = seed;
    config.project_dir = project_dir;
    config.main_lua = NULL;
    config.trace_pen = 1;
    config.pen_merge = 1;
    config.trace_lists = trace_lists;
    /* Scratch's real runtime and TurboWarp fence by default; the headless
     * oracle only lacks it because it has no renderer. The host fences
     * unless the caller's settings say otherwise, so a run without
     * settings still matches the product's default. */
    config.fencing = 1;
    if (tw != NULL) {
        config.fencing = tw->fencing;
        config.misc_limits = tw->misc_limits;
        config.max_clones = tw->max_clones;
        config.turbo = tw->turbo;
        config.stage_width = tw->stage_width;
        config.stage_height = tw->stage_height;
        config.interpolation = tw->interpolation;
        config.work_time = tw->work_time ? 0.75 : 0.0;
    }
    source->engine = s2l_engine_open(&config, err, errlen);
    return source->engine != NULL ? 0 : -1;
}

static int convert_vars(const s2l_var *in, int count, host_named_val **out_vars, int *out_count)
{
    *out_vars = NULL;
    *out_count = 0;
    if (count <= 0 || in == NULL) {
        return 0;
    }
    host_named_val *vars = (host_named_val *)calloc((size_t)count, sizeof(host_named_val));
    if (vars == NULL) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        vars[i].key = dup_text(in[i].name);
        if (in[i].is_number) {
            vars[i].val.kind = HOST_VAL_NUM;
            vars[i].val.num = in[i].number;
        } else if (in[i].string != NULL) {
            vars[i].val.kind = HOST_VAL_STR;
            vars[i].val.str = dup_text(in[i].string);
        } else {
            vars[i].val.kind = HOST_VAL_NULL;
        }
    }
    *out_vars = vars;
    *out_count = count;
    return 0;
}

static int convert_lists(const s2l_var *in, int count, host_list **out_lists, int *out_count)
{
    *out_lists = NULL;
    *out_count = 0;
    if (count <= 0 || in == NULL) {
        return 0;
    }
    host_list *lists = (host_list *)calloc((size_t)count, sizeof(host_list));
    if (lists == NULL) {
        return -1;
    }
    for (int i = 0; i < count; i++) {
        lists[i].key = dup_text(in[i].name);
        lists[i].count = 1;
        lists[i].items = (host_val *)calloc(1, sizeof(host_val));
        if (lists[i].items == NULL) {
            return -1;
        }
        lists[i].items[0].kind = in[i].string != NULL ? HOST_VAL_STR : HOST_VAL_NULL;
        lists[i].items[0].str = dup_text(in[i].string);
    }
    *out_lists = lists;
    *out_count = count;
    return 0;
}

int engine_source_step(engine_source *source, host_frame *frame, char *err, size_t errlen)
{
    if (source->engine == NULL) {
        snprintf(err, errlen, "engine is not open");
        return -1;
    }
    int live = s2l_engine_step(source->engine);
    if (live < 0) {
        const char *message = s2l_engine_error(source->engine);
        snprintf(err, errlen, "%s", message != NULL ? message : "engine error");
        return -1;
    }
    source->live_threads = live;
    source->finished = live == 0;

    s2l_frame sf;
    if (s2l_host_frame(source->engine, &sf) != 0) {
        snprintf(err, errlen, "engine returned no frame payload");
        return -1;
    }

    host_frame_free(frame);
    frame->frame = sf.frame;
    frame->timer = sf.timer;
    frame->mouse_x = sf.mouse_x;
    frame->mouse_y = sf.mouse_y;
    frame->mouse_down = sf.mouse_down;
    frame->answer = dup_text(sf.answer);
    frame->clones = sf.clone_count;
    frame->pen_cumulative = 0;

    frame->target_count = sf.target_count;
    if (sf.target_count > 0) {
        frame->targets = (host_target_state *)calloc((size_t)sf.target_count,
                                                     sizeof(host_target_state));
        if (frame->targets == NULL) {
            snprintf(err, errlen, "out of memory converting engine frame");
            return -1;
        }
    }
    for (int i = 0; i < sf.target_count; i++) {
        host_target_state *dst = &frame->targets[i];
        const s2l_target *src = &sf.targets[i];
        dst->name = dup_text(src->name);
        dst->clone = src->is_clone;
        dst->def_index = -1;
        dst->x = src->x;
        dst->y = src->y;
        dst->direction = src->direction;
        dst->size = src->size;
        dst->volume = src->volume;
        dst->visible = src->visible;
        dst->pen_down = src->pen_down;
        dst->costume = src->costume;
        dst->fx.ghost = src->ghost;
        dst->fx.brightness = src->brightness;
        dst->fx.saturation = src->saturation;
        dst->fx.color = src->hue;
        dst->fx.fisheye = src->fisheye;
        dst->fx.whirl = src->whirl;
        dst->fx.mosaic = src->mosaic;
        dst->fx.pixelate = src->pixelate;
        dst->fx.have = 0;
        if (src->effect_mask & (1u << 0)) {
            dst->fx.have |= HOST_FX_GHOST;
        }
        if (src->effect_mask & (1u << 1)) {
            dst->fx.have |= HOST_FX_BRIGHTNESS;
        }
        if (src->effect_mask & (1u << 2)) {
            dst->fx.have |= HOST_FX_SATURATION;
        }
        if (src->effect_mask & (1u << 3)) {
            dst->fx.have |= HOST_FX_COLOR;
        }
        if (src->effect_mask & (1u << 4)) {
            dst->fx.have |= HOST_FX_FISHEYE;
        }
        if (src->effect_mask & (1u << 5)) {
            dst->fx.have |= HOST_FX_WHIRL;
        }
        if (src->effect_mask & (1u << 6)) {
            dst->fx.have |= HOST_FX_MOSAIC;
        }
        if (src->effect_mask & (1u << 7)) {
            dst->fx.have |= HOST_FX_PIXELATE;
        }
        dst->say_think = src->say_kind == S2L_SAY_THINK;
        dst->say = dup_text(src->say);
        if (convert_vars(src->vars, src->var_count, &dst->vars, &dst->var_count) != 0 ||
            convert_lists(src->lists, src->list_count, &dst->lists, &dst->list_count) != 0) {
            snprintf(err, errlen, "out of memory converting engine variables");
            return -1;
        }
    }

    frame->pen_count = sf.pen_op_count > 0 ? (int)sf.pen_op_count : 0;
    if (frame->pen_count > 0) {
        frame->pen = (host_pen_op *)calloc((size_t)frame->pen_count, sizeof(host_pen_op));
        if (frame->pen == NULL) {
            snprintf(err, errlen, "out of memory converting engine pen ops");
            return -1;
        }
    }
    for (int i = 0; i < frame->pen_count; i++) {
        host_pen_op *dst = &frame->pen[i];
        const s2l_pen_op *src = &sf.pen_ops[i];
        switch (src->op) {
        case S2L_PEN_LINE:
            dst->kind = HOST_PEN_LINE;
            break;
        case S2L_PEN_DOT:
            dst->kind = HOST_PEN_DOT;
            break;
        case S2L_PEN_STAMP:
            dst->kind = HOST_PEN_STAMP;
            break;
        case S2L_PEN_CLEAR:
            dst->kind = HOST_PEN_CLEAR;
            break;
        default:
            /* S2L_PEN_TEXT has no host rasteriser yet; skip the op. */
            dst->kind = HOST_PEN_NONE;
            break;
        }
        if (src->op == S2L_PEN_DOT || src->op == S2L_PEN_STAMP) {
            dst->x1 = src->x;
            dst->y1 = src->y;
        } else {
            dst->x1 = src->x1;
            dst->y1 = src->y1;
        }
        dst->x2 = src->x2;
        dst->y2 = src->y2;
        dst->color = (unsigned)src->color;
        dst->alpha = src->a;
        dst->size = src->size;
        dst->target = src->target;
        dst->costume = src->costume;
        dst->stamp_size = src->op == S2L_PEN_STAMP ? src->size : 0.0;
        dst->direction = src->direction;
    }

    frame->sound_count = sf.sound_count;
    if (sf.sound_count > 0) {
        frame->sounds = (host_sound_event *)calloc((size_t)sf.sound_count,
                                                   sizeof(host_sound_event));
        if (frame->sounds == NULL) {
            snprintf(err, errlen, "out of memory converting engine sounds");
            return -1;
        }
    }
    for (int i = 0; i < sf.sound_count; i++) {
        frame->sounds[i].asset = dup_text(sf.sounds[i].asset);
        frame->sounds[i].volume = sf.sounds[i].volume;
        frame->sounds[i].loops = sf.sounds[i].loops;
        frame->sounds[i].target = sf.sounds[i].target;
    }

    frame->thread_count = sf.thread_count;
    if (sf.thread_count > 0) {
        frame->threads = (host_thread_info *)calloc((size_t)sf.thread_count,
                                                    sizeof(host_thread_info));
        if (frame->threads == NULL) {
            snprintf(err, errlen, "out of memory converting engine threads");
            return -1;
        }
    }
    for (int i = 0; i < sf.thread_count; i++) {
        host_thread_info *dst = &frame->threads[i];
        const s2l_thread_info *src = &sf.threads[i];
        const char *name = (src->target >= 0 && src->target < sf.target_count)
                               ? sf.targets[src->target].name : NULL;
        dst->target = dup_text(name);
        dst->script = dup_text(src->script);
        dst->state = (host_thread_state)src->state;
        dst->line = src->line;
        dst->warp = src->warp;
    }

    if (sf.monitor_count > 0) {
        frame->monitors = (host_monitor *)calloc((size_t)sf.monitor_count,
                                                 sizeof(host_monitor));
        if (frame->monitors == NULL) {
            snprintf(err, errlen, "out of memory converting engine monitors");
            return -1;
        }
        frame->monitor_count = sf.monitor_count;
    }
    for (int i = 0; i < sf.monitor_count; i++) {
        host_monitor *dst = &frame->monitors[i];
        const s2l_monitor *src = &sf.monitors[i];
        dst->id = dup_text(src->id);
        dst->opcode = dup_text(src->opcode);
        dst->label = dup_text(src->label);
        dst->sprite_name = dup_text(src->sprite_name);
        dst->mode = dup_text(src->mode);
        dst->category = src->category;
        dst->x = src->x;
        dst->y = src->y;
        dst->has_position = src->has_position;
        dst->visible = src->visible;
        dst->width = src->width;
        dst->height = src->height;
        dst->slider_min = src->slider_min;
        dst->slider_max = src->slider_max;
        dst->is_discrete = src->is_discrete;
        dst->value = dup_text(src->value);
        dst->item_count = src->item_count;
        if (src->item_count > 0) {
            dst->items = (char **)calloc((size_t)src->item_count, sizeof(char *));
            if (dst->items == NULL) {
                snprintf(err, errlen, "out of memory converting engine monitor items");
                return -1;
            }
            for (int k = 0; k < src->item_count; k++) {
                dst->items[k] = dup_text(src->items[k]);
            }
        }
    }
    frame->question = dup_text(sf.question);
    frame->question_in_bubble = sf.question_in_bubble;
    return 1;
}

void engine_source_input(engine_source *source, const s2l_input *input)
{
    if (source->engine != NULL) {
        s2l_host_input(source->engine, input);
    }
}

void engine_source_close(engine_source *source)
{
    if (source->engine != NULL) {
        s2l_engine_close(source->engine);
        source->engine = NULL;
    }
}

#endif /* S2L_HAVE_ENGINE */

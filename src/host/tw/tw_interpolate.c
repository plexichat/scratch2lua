#include "tw_interpolate.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* TurboWarp/scratch-vm src/engine/tw-interpolate.js.
 *
 * The rules, in the order the reference applies them:
 *
 *   position   only when |dx| > 0.1 or |dy| > 0.1, and only when the distance
 *              is below min(240, max(50, 1.5 * (aabb.width + aabb.height))).
 *              Large jumps are treated as teleports and are not blended.
 *   ghost      only when 0 < |change| < 25. The reference computes
 *              `target.ghost + change * time`, which starts at the END value
 *              and overshoots by one change; that is reproduced here rather
 *              than corrected, because a project tuned on TurboWarp should
 *              look the same.
 *   direction  only when the costume did not change and not both directions
 *              are multiples of 90; blended on the unit circle with atan2 so
 *              the shortest arc is taken.
 *   scale      only when the costume did not change, both scale signs match,
 *              and both changes are below 100.
 *
 * The AABB comes from the costume's logical size rotated by the sprite's
 * direction, which is the box scratch-render's getAABB reports for a
 * rectangular costume. */

#define TW_PI 3.14159265358979323846

static int ensure_capacity(tw_interp *interp, int count)
{
    if (interp->count >= count) {
        return 0;
    }
    tw_interp_target *grown =
        (tw_interp_target *)realloc(interp->targets, (size_t)count * sizeof(*grown));
    if (grown == NULL) {
        return -1;
    }
    memset(grown + interp->count, 0, (size_t)(count - interp->count) * sizeof(*grown));
    interp->targets = grown;
    tw_interp_target *saved =
        (tw_interp_target *)realloc(interp->saved, (size_t)count * sizeof(*saved));
    if (saved == NULL) {
        return -1;
    }
    memset(saved + interp->count, 0, (size_t)(count - interp->count) * sizeof(*saved));
    interp->saved = saved;
    interp->count = count;
    return 0;
}

int tw_interp_init(tw_interp *interp, char *err, size_t errlen)
{
    (void)err;
    (void)errlen;
    memset(interp, 0, sizeof(*interp));
    return 0;
}

void tw_interp_free(tw_interp *interp)
{
    if (interp == NULL) {
        return;
    }
    free(interp->targets);
    free(interp->saved);
    memset(interp, 0, sizeof(*interp));
}

void tw_interp_capture(tw_interp *interp, const host_frame *frame)
{
    if (interp == NULL || frame == NULL) {
        return;
    }
    if (ensure_capacity(interp, frame->target_count) != 0) {
        interp->have_previous = 0;
        return;
    }
    for (int i = 0; i < frame->target_count; i++) {
        const host_target_state *target = &frame->targets[i];
        tw_interp_target *slot = &interp->targets[i];
        if (i == 0 || !target->visible) {
            /* The stage never interpolates, and a hidden sprite has no state
             * to blend from. */
            slot->present = 0;
            continue;
        }
        slot->present = 1;
        slot->x = target->x;
        slot->y = target->y;
        slot->direction = target->direction;
        slot->size = target->size;
        slot->costume = target->costume;
        slot->ghost = (target->fx.have & HOST_FX_GHOST) ? target->fx.ghost : 0.0;
    }
    interp->have_previous = 1;
}

/* The sprite's rendered scale, as rendered-target.js _getRenderedDirectionAndScale
 * computes it: size/100, with X negated for a left-right sprite facing left. */
static void rendered_scale(const host_project *project, const host_target_state *target,
                           double size, double direction, double *scale_x, double *scale_y)
{
    double factor = size / 100.0;
    int rotation_style = 0;
    if (project != NULL && target->def_index >= 0 && target->def_index < project->target_count) {
        rotation_style = project->targets[target->def_index].rotation_style;
    }
    *scale_x = factor;
    *scale_y = factor;
    if (rotation_style == 1 && direction < 0.0) {
        *scale_x = -factor;
    }
}

/* Axis-aligned bounds of the costume box rotated by `direction`, in stage
 * units, relative to the rotation centre. */
static void rotated_bounds(const host_project *project, const host_target_state *target,
                           double *width, double *height)
{
    *width = 0.0;
    *height = 0.0;
    if (project == NULL || target->def_index < 0 || target->def_index >= project->target_count) {
        return;
    }
    const host_target_def *def = &project->targets[target->def_index];
    int costume = target->costume - 1;
    if (costume < 0 || costume >= def->costume_count) {
        return;
    }
    const host_costume *entry = &def->costumes[costume];
    if (entry->w <= 0.0f || entry->h <= 0.0f) {
        return;
    }
    double scale_x = 0.0;
    double scale_y = 0.0;
    rendered_scale(project, target, target->size, target->direction, &scale_x, &scale_y);
    double w = fabs((double)entry->w * scale_x);
    double h = fabs((double)entry->h * scale_y);
    double radians = target->direction * TW_PI / 180.0;
    double c = fabs(cos(radians));
    double s = fabs(sin(radians));
    *width = w * c + h * s;
    *height = w * s + h * c;
}

int tw_interp_apply(tw_interp *interp, host_frame *frame, const host_project *project, double time)
{
    if (interp == NULL || frame == NULL || !interp->have_previous) {
        return 0;
    }
    if (time < 0.0) {
        time = 0.0;
    }
    if (time > 1.0) {
        time = 1.0;
    }
    if (interp->count < frame->target_count) {
        return 0;
    }
    int changed = 0;
    interp->applied = 0;
    for (int i = 0; i < frame->target_count; i++) {
        host_target_state *target = &frame->targets[i];
        const tw_interp_target *start = &interp->targets[i];
        if (!start->present || !target->visible || i == 0) {
            continue;
        }
        tw_interp_target *saved = &interp->saved[i];
        saved->present = 1;
        saved->x = target->x;
        saved->y = target->y;
        saved->direction = target->direction;
        saved->size = target->size;
        saved->costume = target->costume;
        saved->ghost = (target->fx.have & HOST_FX_GHOST) ? target->fx.ghost : 0.0;
        interp->applied = 1;
        double x_distance = target->x - start->x;
        double y_distance = target->y - start->y;
        if (fabs(x_distance) > 0.1 || fabs(y_distance) > 0.1) {
            double width = 0.0;
            double height = 0.0;
            rotated_bounds(project, target, &width, &height);
            double tolerance = fmin(240.0, fmax(50.0, 1.5 * (width + height)));
            double distance = sqrt(x_distance * x_distance + y_distance * y_distance);
            if (distance < tolerance) {
                target->x = start->x + x_distance * time;
                target->y = start->y + y_distance * time;
                changed = 1;
            }
        }
        double ghost = (target->fx.have & HOST_FX_GHOST) ? target->fx.ghost : 0.0;
        double ghost_change = ghost - start->ghost;
        if (fabs(ghost_change) > 0.0 && fabs(ghost_change) < 25.0) {
            /* Reference formula, overshoot included. */
            target->fx.have |= HOST_FX_GHOST;
            target->fx.ghost = ghost + ghost_change * time;
            changed = 1;
        }
        if (start->costume == target->costume) {
            if (target->direction != start->direction) {
                double current_mod = fmod(target->direction, 90.0);
                double start_mod = fmod(start->direction, 90.0);
                if (current_mod != 0.0 || start_mod != 0.0) {
                    double current_radians = target->direction * TW_PI / 180.0;
                    double start_radians = start->direction * TW_PI / 180.0;
                    target->direction =
                        atan2(sin(current_radians) * time + sin(start_radians) * (1.0 - time),
                              cos(current_radians) * time + cos(start_radians) * (1.0 - time)) *
                        180.0 / TW_PI;
                    changed = 1;
                }
            }
            double scale_x = 0.0;
            double scale_y = 0.0;
            double start_scale_x = 0.0;
            double start_scale_y = 0.0;
            rendered_scale(project, target, target->size, target->direction, &scale_x, &scale_y);
            rendered_scale(project, target, start->size, start->direction, &start_scale_x,
                           &start_scale_y);
            if (scale_x != start_scale_x || scale_y != start_scale_y) {
                int same_sign = ((scale_x < 0.0) == (start_scale_x < 0.0)) &&
                                ((scale_y < 0.0) == (start_scale_y < 0.0));
                double change_x = scale_x - start_scale_x;
                double change_y = scale_y - start_scale_y;
                if (same_sign && fabs(change_x) < 100.0 && fabs(change_y) < 100.0) {
                    /* The frame carries one percentage, so blend the magnitude
                     * the two axes share. */
                    target->size = (start_scale_y + change_y * time) * 100.0;
                    changed = 1;
                }
            }
        }
    }
    return changed;
}

void tw_interp_restore(tw_interp *interp, host_frame *frame)
{
    if (interp == NULL || frame == NULL || !interp->applied) {
        return;
    }
    for (int i = 0; i < frame->target_count && i < interp->count; i++) {
        const tw_interp_target *saved = &interp->saved[i];
        if (!saved->present) {
            continue;
        }
        host_target_state *target = &frame->targets[i];
        target->x = saved->x;
        target->y = saved->y;
        target->direction = saved->direction;
        target->size = saved->size;
        target->fx.ghost = saved->ghost;
    }
    interp->applied = 0;
}

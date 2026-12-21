#include "tw_limits.h"

#include <math.h>

/* scratch-render src/RenderWebGL.js */
#define FENCE_WIDTH 15.0

/* scratch-vm src/extensions/scratch3_pen/index.js PEN_SIZE_RANGE */
#define PEN_SIZE_MIN 1.0
#define PEN_SIZE_MAX 1200.0

static double clamp(double value, double low, double high)
{
    if (value < low) {
        return low;
    }
    if (value > high) {
        return high;
    }
    return value;
}

void tw_fence_position(const tw_settings *settings, const tw_bounds *bounds, double current_x,
                       double current_y, double requested_x, double requested_y, double *out_x,
                       double *out_y)
{
    double x = requested_x;
    double y = requested_y;
    if (settings->fencing && bounds != NULL) {
        double dx = requested_x - current_x;
        double dy = requested_y - current_y;
        /* Stage coordinates have Y up, so top > bottom and the height is
         * top - bottom; scratch-render's aabb.height is the same magnitude. */
        double width = bounds->right - bounds->left;
        double height = bounds->top - bounds->bottom;
        /* Math.floor(Math.min(aabb.width, aabb.height) / 2) */
        double inset = floor(fmin(width, height) / 2.0);
        double sx = (double)settings->stage_width / 2.0 - fmin(FENCE_WIDTH, inset);
        if (bounds->right + dx < -sx) {
            x = ceil(current_x - (sx + bounds->right));
        } else if (bounds->left + dx > sx) {
            x = floor(current_x + (sx - bounds->left));
        }
        double sy = (double)settings->stage_height / 2.0 - fmin(FENCE_WIDTH, inset);
        if (bounds->top + dy < -sy) {
            y = ceil(current_y - (sy + bounds->top));
        } else if (bounds->bottom + dy > sy) {
            y = floor(current_y + (sy - bounds->bottom));
        }
    }
    *out_x = x;
    *out_y = y;
}

double tw_fence_size(const tw_settings *settings, double costume_w, double costume_h,
                     double requested_size)
{
    if (costume_w <= 0.0 || costume_h <= 0.0) {
        return requested_size;
    }
    double min_scale = 0.0;
    double max_scale = INFINITY;
    if (settings->fencing) {
        min_scale = fmin(1.0, fmax(5.0 / costume_w, 5.0 / costume_h));
        max_scale = fmin((1.5 * (double)settings->stage_width) / costume_w,
                         (1.5 * (double)settings->stage_height) / costume_h);
    }
    return clamp(requested_size / 100.0, min_scale, max_scale) * 100.0;
}

int tw_clone_allowed(const tw_settings *settings, int clone_count)
{
    return clone_count < settings->max_clones;
}

double tw_pen_size_clamp(const tw_settings *settings, double requested)
{
    if (settings->high_quality_pen || !settings->misc_limits) {
        return fmax(0.0, requested);
    }
    return clamp(requested, PEN_SIZE_MIN, PEN_SIZE_MAX);
}

int tw_sound_effect_range(const tw_settings *settings, int effect, double *min, double *max)
{
    /* EFFECT_RANGE / LARGER_EFFECT_RANGE from scratch3_sound.js: pitch is
     * [-360, 360] limited and [-1000, 1000] unlimited; pan is [-100, 100]
     * either way. */
    double low = 0.0;
    double high = 0.0;
    switch (effect) {
    case 0:
        low = settings->misc_limits ? -360.0 : -1000.0;
        high = settings->misc_limits ? 360.0 : 1000.0;
        break;
    case 1:
        low = -100.0;
        high = 100.0;
        break;
    default:
        return 0;
    }
    if (min != NULL) {
        *min = low;
    }
    if (max != NULL) {
        *max = high;
    }
    return 1;
}

double tw_mouse_round(const tw_settings *settings, double value)
{
    /* Mouse.getScratchX/Y: Math.round when miscLimits, else
     * Math.round(value * 1000) / 1000. Math.round is floor(x + 0.5). */
    if (settings->misc_limits) {
        return floor(value + 0.5);
    }
    return floor(value * 1000.0 + 0.5) / 1000.0;
}

void tw_stage_size(const tw_settings *settings, int *width, int *height)
{
    if (width != NULL) {
        *width = settings->stage_width;
    }
    if (height != NULL) {
        *height = settings->stage_height;
    }
}

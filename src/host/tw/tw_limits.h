#ifndef TW_LIMITS_H
#define TW_LIMITS_H

#include "tw_settings.h"

/* TurboWarp's limit-related runtime options.
 *
 * References:
 *   scratch-render src/RenderWebGL.js getFencedPositionOfDrawable (FENCE_WIDTH
 *     = 15) and src/sprites/rendered-target.js setSize
 *   scratch-vm src/engine/runtime.js  runtimeOptions.maxClones
 *   scratch-vm src/extensions/scratch3_pen/index.js _clampPenSize
 *   scratch-vm src/blocks/scratch3_sound.js EFFECT_RANGE / LARGER_EFFECT_RANGE
 *   scratch-vm src/io/mouse.js getScratchX/Y
 *
 * Every function takes the settings and returns the value TurboWarp would use
 * for them, so the engine can call one place instead of re-deriving the rules. */

/* A sprite's bounding box in stage units, relative to its rotation centre.
 * Stage coordinates have Y up, so top > bottom. */
typedef struct tw_bounds {
    double left, top, right, bottom;
} tw_bounds;

/* Fence a requested position so the sprite stays at least partly on stage.
 *
 * `current` is where the sprite is now, `requested` where it wants to go, and
 * `bounds` its box at the current position (scratch-render's getAABB). With
 * fencing off the request passes through untouched. Mirrors
 * getFencedPositionOfDrawable, including its ceil/floor rounding, so the
 * result is an integer stage coordinate exactly when TurboWarp's is. */
void tw_fence_position(const tw_settings *settings, const tw_bounds *bounds, double current_x,
                       double current_y, double requested_x, double requested_y, double *out_x,
                       double *out_y);

/* Clamp a requested size percentage the way rendered-target.js setSize does.
 * `costume_w`/`costume_h` are the costume's unscaled stage-unit size. With
 * fencing off the lower bound is 0 and the upper bound is infinite. */
double tw_fence_size(const tw_settings *settings, double costume_w, double costume_h,
                     double requested_size);

/* runtimeOptions.maxClones: true while another clone may be created. */
int tw_clone_allowed(const tw_settings *settings, int clone_count);

/* Pen size clamp. With miscLimits off (or the high-quality pen on) only the
 * lower bound of 0 applies; otherwise the size is clamped to [1, 1200]. */
double tw_pen_size_clamp(const tw_settings *settings, double requested);

/* Sound effect range. `effect` is 0 pitch, 1 pan. Writes the range and returns
 * 1, or returns 0 for an unknown effect. */
int tw_sound_effect_range(const tw_settings *settings, int effect, double *min, double *max);

/* Mouse coordinate rounding: integer when miscLimits is on, three decimals
 * when it is off. */
double tw_mouse_round(const tw_settings *settings, double value);

/* The stage size the project should run at. TurboWarp's packager sets
 * scaffolding.width/height from the same options. */
void tw_stage_size(const tw_settings *settings, int *width, int *height);

#endif

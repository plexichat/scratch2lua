#include "tw_mouse.h"

#include <math.h>
#include <string.h>

/* TurboWarp/packager src/addons/pointerlock.js, postMouseData:
 *
 *   const x = mouse._clientX + movementX;
 *   const y = mouse._clientY - movementY;
 *   mouse._clientX = x;
 *   mouse._scratchX = mouse.runtime.stageWidth * ((x / width) - 0.5);
 *   mouse._clientY = y;
 *   mouse._scratchY = mouse.runtime.stageWidth * ((y / height) - 0.5);
 *
 * where width/height are scaffolding.layersRect, the canvas rect. The host's
 * canvas is the stage raster, so both are the stage size.
 *
 * Divergence: the addon scales _scratchY by stageWidth where stageHeight
 * belongs. On the default 480x360 stage a 10 px upward move reports -13.333
 * instead of -10, and a 250 px move reports -333.333 instead of -250. We use
 * stageHeight; test_mouse.c pins both numbers from the real addon and asserts
 * they differ. */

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

/* JavaScript's Math.round: floor(x + 0.5), so -0.5 rounds to 0 rather than
 * away from zero. Mouse.getScratchX/Y use it for both the integer and the
 * three-decimal path. */
static double js_round(double value)
{
    return floor(value + 0.5);
}

void tw_mouse_reset(tw_mouse *mouse)
{
    memset(mouse, 0, sizeof(*mouse));
}

void tw_mouse_move_delta(tw_mouse *mouse, const tw_settings *settings, double dx, double dy)
{
    double width = (double)settings->stage_width;
    double height = (double)settings->stage_height;
    double x = mouse->client_x + dx;
    double y = mouse->client_y - dy;
    mouse->client_x = x;
    mouse->scratch_x = (double)settings->stage_width * ((x / width) - 0.5);
    mouse->client_y = y;
    mouse->scratch_y = (double)settings->stage_height * ((y / height) - 0.5);
}

void tw_mouse_set_position(tw_mouse *mouse, const tw_settings *settings, double client_x,
                           double client_y)
{
    double width = (double)settings->stage_width;
    double height = (double)settings->stage_height;
    mouse->client_x = client_x;
    mouse->client_y = client_y;
    mouse->scratch_x = clamp((double)settings->stage_width * ((client_x / width) - 0.5),
                             -width / 2.0, width / 2.0);
    mouse->scratch_y = clamp(-(double)settings->stage_height * ((client_y / height) - 0.5),
                             -height / 2.0, height / 2.0);
}

void tw_mouse_button(tw_mouse *mouse, const tw_settings *settings, int button, int is_down)
{
    /* pointerlock.js routes button events through postMouseData, which
     * recomputes the scratch position from the stored client position with
     * zero movement. The stored position is already consistent in both modes
     * (tw_mouse_set_position negates Y for the unlocked top-down client
     * coordinates, tw_mouse_move_delta keeps the locked Y-up formula), so
     * recomputing here would flip the unlocked Y. */
    (void)settings;
    if (button >= 0 && button < 32) {
        unsigned bit = 1u << button;
        if (is_down) {
            mouse->buttons |= bit;
        } else {
            mouse->buttons &= ~bit;
        }
    }
    mouse->is_down = is_down ? 1 : 0;
}

void tw_mouse_end_step(tw_mouse *mouse, const tw_settings *settings)
{
    /* The addon's wrapper around runtime._step, run after every step:
     *   mouse._clientX = width / 2;
     *   mouse._clientY = height / 2;
     *   mouse._scratchX = 0;
     *   mouse._scratchY = 0;
     * width/height are layersRect, i.e. the stage raster. */
    mouse->client_x = (double)settings->stage_width / 2.0;
    mouse->client_y = (double)settings->stage_height / 2.0;
    mouse->scratch_x = 0.0;
    mouse->scratch_y = 0.0;
}

double tw_mouse_scratch_x(const tw_mouse *mouse, const tw_settings *settings)
{
    if (settings->misc_limits) {
        return js_round(mouse->scratch_x);
    }
    return js_round(mouse->scratch_x * 1000.0) / 1000.0;
}

double tw_mouse_scratch_y(const tw_mouse *mouse, const tw_settings *settings)
{
    if (settings->misc_limits) {
        return js_round(mouse->scratch_y);
    }
    return js_round(mouse->scratch_y * 1000.0) / 1000.0;
}

int tw_mouse_down(const tw_mouse *mouse)
{
    return mouse->is_down;
}

int tw_mouse_button_down(const tw_mouse *mouse, int button)
{
    if (button < 0 || button >= 32) {
        return 0;
    }
    return (mouse->buttons & (1u << button)) != 0;
}

#ifndef TW_MOUSE_H
#define TW_MOUSE_H

#include "tw_settings.h"

/* TurboWarp pointer-lock mouse model.
 *
 * Mirrors TurboWarp/packager src/addons/pointerlock.js and the unlocked path
 * of TurboWarp/scratch-vm src/io/mouse.js. The model owns the same four
 * numbers the VM's Mouse device owns:
 *
 *   client_x/client_y    the stored client position. While locked it is in
 *                        stage pixels with Y up (the addon adds movementX and
 *                        subtracts movementY); while unlocked it is the
 *                        canvas position with Y down, as postData receives it.
 *   scratch_x/scratch_y  the Scratch-coordinate position before rounding.
 *   buttons/is_down      the button set and the last button event's state.
 *
 * The host feeds it from the window loop:
 *
 *   - while the pointer lock is active, tw_lock_read_delta() gives the
 *     movement since the last read and tw_mouse_move_delta() accumulates it;
 *   - while it is not, tw_mouse_set_position() takes the clamped cursor
 *     position;
 *   - button transitions go to tw_mouse_button();
 *   - after every simulation step, tw_mouse_end_step() recentres, because the
 *     addon wraps runtime._step and resets the position after each step.
 *
 * Rounding happens on read, not on write: tw_mouse_scratch_x/y apply
 * runtimeOptions.miscLimits exactly as Mouse.getScratchX/Y do. */

typedef struct tw_mouse {
    double client_x;
    double client_y;
    double scratch_x;
    double scratch_y;
    unsigned buttons; /* bit n set when button n is down, n in 0..31 */
    int is_down;      /* the last button event's isDown, as Mouse._isDown */
} tw_mouse;

/* Initial state: client (0,0), scratch 0, no buttons. This is the state of a
 * freshly constructed Mouse device, which is what the addon sees before its
 * first step recentres. */
void tw_mouse_reset(tw_mouse *mouse);

/* Accumulate one pointer-lock movement, in stage pixels. dx/dy are the DOM's
 * movementX/movementY (Y down), so the stored client Y is client_y - dy.
 * The position is deliberately not clamped: while locked the project can see
 * mouse x/y outside the stage. */
void tw_mouse_move_delta(tw_mouse *mouse, const tw_settings *settings, double dx, double dy);

/* Set the unlocked position, in stage raster pixels (0..stage_width,
 * 0..stage_height, Y down). Mirrors Mouse.postData: the scratch position is
 * clamped to the stage and Y is negated. */
void tw_mouse_set_position(tw_mouse *mouse, const tw_settings *settings, double client_x,
                           double client_y);

/* Apply a button event. pointerlock.js routes button events through
 * postMouseData, which recomputes the scratch position from the stored client
 * position even though a button event carries no movement; the stored
 * position is already consistent in both modes, so the position is left
 * unchanged here. button is 0 left, 1 middle, 2 right; ids outside 0..31
 * update is_down but not the button set. */
void tw_mouse_button(tw_mouse *mouse, const tw_settings *settings, int button, int is_down);

/* The addon's per-step recentre: client position to the stage centre, scratch
 * position to 0. Call after every step, locked or not. */
void tw_mouse_end_step(tw_mouse *mouse, const tw_settings *settings);

/* The values a project sees, rounded like Mouse.getScratchX/Y: integer when
 * misc_limits is set, otherwise three decimals. */
double tw_mouse_scratch_x(const tw_mouse *mouse, const tw_settings *settings);
double tw_mouse_scratch_y(const tw_mouse *mouse, const tw_settings *settings);

/* sensing_mousedown: the last button event's state, not "any button down". */
int tw_mouse_down(const tw_mouse *mouse);

/* TurboWarp's getButtonIsDown(button). */
int tw_mouse_button_down(const tw_mouse *mouse, int button);

#endif

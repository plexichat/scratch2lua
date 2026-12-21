#ifndef TW_INTERPOLATE_H
#define TW_INTERPOLATE_H

#include "host_frame.h"
#include "host_project.h"
#include "tw_settings.h"

/* Render-time interpolation, matching TurboWarp/scratch-vm
 * src/engine/tw-interpolate.js.
 *
 * TurboWarp captures each target's render state at the start of a step
 * (setupInitialState) and then blends from that captured state to the current
 * one on every animation frame (interpolate(time)). The host sees a frame only
 * after the step, so the captured state is the previous frame: the model keeps
 * one snapshot and blends it into the frame that is about to be drawn.
 *
 * The blend never feeds back into the simulation. tw_interp_apply() writes the
 * blended values into the frame's targets for drawing and tw_interp_restore()
 * puts the real values back, so anything that reads the frame afterwards (the
 * debugger, a trace dump) sees what the engine produced. */

typedef struct tw_interp_target {
    int present;
    double x, y, direction, size;
    int costume;
    double ghost;
} tw_interp_target;

typedef struct tw_interp {
    tw_interp_target *targets;   /* owned: the start state, one per frame target */
    tw_interp_target *saved;     /* owned: the frame's real values while blended */
    int count;
    int have_previous;
    int applied;
} tw_interp;

int tw_interp_init(tw_interp *interp, char *err, size_t errlen);
void tw_interp_free(tw_interp *interp);

/* Remember the frame as the start state for the next blend. Call once per new
 * frame, before drawing. */
void tw_interp_capture(tw_interp *interp, const host_frame *frame);

/* Blend the captured state into `frame` by `time` in [0, 1]. Returns 1 when
 * anything was changed. The frame's real values are saved so
 * tw_interp_restore() can put them back after drawing. */
int tw_interp_apply(tw_interp *interp, host_frame *frame, const host_project *project, double time);

/* Put the frame's real values back after drawing, so anything that reads the
 * frame afterwards (the debugger, a trace dump) sees what the engine
 * produced. */
void tw_interp_restore(tw_interp *interp, host_frame *frame);

#endif

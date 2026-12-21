#ifndef HOST_PEN_OPS_H
#define HOST_PEN_OPS_H

#include "host_frame.h"

/* A trace may hand the renderer the whole pen layer every frame: either the
 * section 4.1 stroke list, or a clear op followed by every stroke again. Both
 * backends keep the layer between frames, so a list that only extends what is
 * already on the layer needs its tail applied and nothing else. */

static inline int host_pen_op_same(const host_pen_op *a, const host_pen_op *b)
{
    return a->kind == b->kind && a->x1 == b->x1 && a->y1 == b->y1 && a->x2 == b->x2 &&
           a->y2 == b->y2 && a->color == b->color && a->alpha == b->alpha &&
           a->size == b->size && a->target == b->target && a->costume == b->costume &&
           a->stamp_size == b->stamp_size && a->direction == b->direction;
}

/* Number of leading ops the two lists share. */
static inline int host_pen_common_prefix(const host_pen_op *a, int a_count,
                                         const host_pen_op *b, int b_count)
{
    int limit = a_count < b_count ? a_count : b_count;
    int i = 0;
    while (i < limit && host_pen_op_same(&a[i], &b[i])) {
        i++;
    }
    return i;
}

#endif

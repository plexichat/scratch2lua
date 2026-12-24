/* pen: host frame pen ops and the merge tail reset across frames.
 *
 * Frame 0 draws a line; the host consumes the frame's pen ops and must reset
 * the runtime merge tail. Frame 1 records that tail, then stamps and draws a
 * line. argv[1] is the prepared fixture directory. */

#include <stdio.h>
#include <string.h>

#include "host_engine.h"

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        printf("  FAIL %s\n", what);
        failures++;
    } else {
        printf("  ok   %s\n", what);
    }
}

static const s2l_target *find_target(const s2l_frame *frame, const char *name)
{
    for (int i = 0; i < frame->target_count; i++) {
        if (frame->targets[i].name != NULL && strcmp(frame->targets[i].name, name) == 0) {
            return &frame->targets[i];
        }
    }
    return NULL;
}

static const s2l_var *find_var(const s2l_target *target, const char *name)
{
    if (target == NULL) {
        return NULL;
    }
    for (int i = 0; i < target->var_count; i++) {
        if (target->vars[i].name != NULL && strcmp(target->vars[i].name, name) == 0) {
            return &target->vars[i];
        }
    }
    return NULL;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: test_pen <fixture-dir>\n");
        return 2;
    }
    s2l_engine_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.fps = 30;
    cfg.project_dir = argv[1];
    cfg.fencing = 1;
    cfg.max_clones = 300;
    cfg.stage_width = 480;
    cfg.stage_height = 360;
    cfg.trace_pen = 1;
    cfg.trace_lists = 1;
    cfg.pen_merge = 1;
    char err[512] = {0};
    s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
    if (engine == NULL) {
        fprintf(stderr, "pen: %s\n", err[0] != '\0' ? err : "engine did not open");
        return 1;
    }
    for (int i = 0; i < 2; i++) {
        s2l_input in;
        memset(&in, 0, sizeof(in));
        s2l_host_input(engine, &in);
        if (s2l_engine_step(engine) < 0) {
            fprintf(stderr, "pen: frame %d: %s\n", i, s2l_engine_error(engine));
            failures++;
            break;
        }
        s2l_frame frame;
        memset(&frame, 0, sizeof(frame));
        if (s2l_host_frame(engine, &frame) != 0) {
            fprintf(stderr, "pen: frame %d: no frame payload\n", i);
            failures++;
            break;
        }
        if (i == 0) {
            check(frame.pen_op_count == 1, "frame 0 has one pen line");
            if (frame.pen_op_count >= 1) {
                const s2l_pen_op *op = &frame.pen_ops[0];
                check(op->op == S2L_PEN_LINE && op->x1 == 0 && op->y1 == 0 &&
                          op->x2 == 10 && op->y2 == 0,
                      "frame 0 line runs from 0,0 to 10,0");
            }
        } else {
            check(frame.pen_op_count == 2, "frame 1 has a stamp and a line");
            if (frame.pen_op_count >= 2) {
                check(frame.pen_ops[0].op == S2L_PEN_STAMP, "frame 1 starts with a stamp");
                const s2l_pen_op *line = &frame.pen_ops[1];
                check(line->op == S2L_PEN_LINE && line->x1 == 10 && line->y1 == 0 &&
                          line->x2 == 15 && line->y2 == 0,
                      "frame 1 line runs from 10,0 to 15,0");
            }
            const s2l_target *pen = find_target(&frame, "Pen");
            check(pen != NULL, "Pen target is present on frame 1");
            const s2l_var *tail_n = find_var(pen, "tail_n");
            const s2l_var *tail_target = find_var(pen, "tail_target");
            check(tail_n != NULL && tail_n->is_number && tail_n->number == -1,
                  "host resets pen_tail_n after consuming frame pen ops");
            check(tail_target != NULL && tail_target->is_number && tail_target->number == 0,
                  "host resets pen_tail_target after consuming frame pen ops");
        }
    }
    s2l_engine_close(engine);
    if (failures != 0) {
        printf("pen: %d failure(s)\n", failures);
        return 1;
    }
    printf("pen: frame pen ops and merge tail reset pass\n");
    return 0;
}

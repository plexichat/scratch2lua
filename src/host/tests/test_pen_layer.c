/* The pen layer is kept between frames, so a trace that resends the whole
 * layer every frame only pays for the strokes it has not drawn yet. That is an
 * optimisation only if it is invisible: this test renders a sequence through
 * one renderer that keeps its layer, and through a fresh renderer per frame
 * that has to replay everything, and requires the two canvases to be
 * byte-identical. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_frame.h"
#include "host_project.h"
#include "host_render.h"

static int failures;

static void check(int cond, const char *what)
{
    if (!cond) {
        fprintf(stderr, "FAIL %s\n", what);
        failures++;
    }
}

static host_pen_op pen_line(double x1, double y1, double x2, double y2, unsigned color,
                            double size)
{
    host_pen_op op;
    memset(&op, 0, sizeof(op));
    op.kind = HOST_PEN_LINE;
    op.x1 = x1;
    op.y1 = y1;
    op.x2 = x2;
    op.y2 = y2;
    op.color = color;
    op.alpha = 1.0;
    op.size = size;
    op.target = -1;
    return op;
}

static host_pen_op pen_clear_op(void)
{
    host_pen_op op;
    memset(&op, 0, sizeof(op));
    op.kind = HOST_PEN_CLEAR;
    op.alpha = 1.0;
    op.target = -1;
    return op;
}

/* A growing list, then the same list again, then a rewritten list, then a
 * delta frame, then a cumulative (section 4.1) frame that extends. */
static int build_frames(host_pen_op ops[6][8], int counts[6], int cumulative[6])
{
    for (int f = 0; f < 6; f++) {
        counts[f] = 0;
        cumulative[f] = 0;
    }
    ops[0][counts[0]++] = pen_clear_op();
    ops[0][counts[0]++] = pen_line(-100, -50, 100, 50, 0xFF0000, 4);
    ops[0][counts[0]++] = pen_line(100, -50, -100, 50, 0x00FF00, 4);

    ops[1][counts[1]++] = pen_clear_op();
    ops[1][counts[1]++] = pen_line(-100, -50, 100, 50, 0xFF0000, 4);
    ops[1][counts[1]++] = pen_line(100, -50, -100, 50, 0x00FF00, 4);
    ops[1][counts[1]++] = pen_line(-150, 0, 150, 0, 0x0000FF, 6);
    ops[1][counts[1]++] = pen_line(0, -120, 0, 120, 0xFFFF00, 2);

    ops[2][counts[2]++] = pen_clear_op();
    ops[2][counts[2]++] = pen_line(-100, -50, 100, 50, 0xFF0000, 4);
    ops[2][counts[2]++] = pen_line(100, -50, -100, 50, 0x00FF00, 4);
    ops[2][counts[2]++] = pen_line(-150, 0, 150, 0, 0x0000FF, 6);
    ops[2][counts[2]++] = pen_line(0, -120, 0, 120, 0xFFFF00, 2);

    ops[3][counts[3]++] = pen_clear_op();
    ops[3][counts[3]++] = pen_line(-200, -100, 0, 100, 0x00FFFF, 8);
    ops[3][counts[3]++] = pen_line(0, 100, 200, -100, 0xFF00FF, 8);

    ops[4][counts[4]++] = pen_line(-60, 60, 60, -60, 0x808080, 3);
    ops[4][counts[4]++] = pen_line(60, -60, 60, 60, 0x404040, 3);

    ops[5][counts[5]++] = pen_line(-100, -50, 100, 50, 0xFF0000, 4);
    ops[5][counts[5]++] = pen_line(100, -50, -100, 50, 0x00FF00, 4);
    ops[5][counts[5]++] = pen_line(-150, 0, 150, 0, 0x0000FF, 6);
    ops[5][counts[5]++] = pen_line(0, -120, 0, 120, 0xFFFF00, 2);
    ops[5][counts[5]++] = pen_line(-60, 60, 60, -60, 0x808080, 3);
    cumulative[5] = 1;
    return 0;
}

static int run_case(host_renderer_kind kind, const char *label)
{
    host_project project;
    memset(&project, 0, sizeof(project));
    project.stage_w = 480;
    project.stage_h = 360;

    host_render_options options;
    memset(&options, 0, sizeof(options));
    options.scale = 1;
    options.draw_pen = 1;
    options.kind = kind;

    char err[512] = {0};
    host_render *kept = host_render_create(&project, &options, err, sizeof(err));
    if (kept == NULL) {
        if (kind == HOST_RENDERER_GPU) {
            printf("pen-layer %s: skipped (%s)\n", label, err);
            return 0;
        }
        fprintf(stderr, "FAIL %s: renderer: %s\n", label, err);
        failures++;
        return 1;
    }
    if (host_render_kind(kept) != kind) {
        printf("pen-layer %s: skipped (no device)\n", label);
        host_render_destroy(kept);
        return 0;
    }
    int w = host_render_width(kept);
    int h = host_render_height(kept);
    size_t bytes = (size_t)w * (size_t)h * 4;
    uint8_t *got = (uint8_t *)malloc(bytes);
    uint8_t *want = (uint8_t *)malloc(bytes);
    if (got == NULL || want == NULL) {
        fprintf(stderr, "FAIL %s: out of memory\n", label);
        failures++;
        free(got);
        free(want);
        host_render_destroy(kept);
        return 1;
    }

    host_pen_op ops[6][8];
    int counts[6];
    int cumulative[6];
    build_frames(ops, counts, cumulative);

    for (int f = 0; f < 6; f++) {
        host_frame frame;
        host_frame_init(&frame);
        frame.frame = f;
        frame.pen = ops[f];
        frame.pen_count = counts[f];
        frame.pen_cumulative = cumulative[f];

        if (host_render_frame(kept, &frame, got, err, sizeof(err)) != 0) {
            fprintf(stderr, "FAIL %s frame %d: %s\n", label, f, err);
            failures++;
            break;
        }

        /* A delta frame builds on the layer's history, which a fresh renderer
         * does not have; the whole-layer frames after it are the ones that
         * prove the layer is still reconstructed exactly. */
        if (!cumulative[f] && counts[f] > 0 && ops[f][0].kind != HOST_PEN_CLEAR) {
            continue;
        }

        host_render *fresh = host_render_create(&project, &options, err, sizeof(err));
        if (fresh == NULL) {
            fprintf(stderr, "FAIL %s frame %d: fresh renderer: %s\n", label, f, err);
            failures++;
            break;
        }
        if (host_render_frame(fresh, &frame, want, err, sizeof(err)) != 0) {
            fprintf(stderr, "FAIL %s frame %d: fresh render: %s\n", label, f, err);
            failures++;
            host_render_destroy(fresh);
            break;
        }
        host_render_destroy(fresh);

        if (memcmp(got, want, bytes) != 0) {
            size_t diff = 0;
            for (size_t i = 0; i < bytes; i += 4) {
                if (memcmp(got + i, want + i, 4) != 0) {
                    diff++;
                }
            }
            fprintf(stderr, "FAIL %s frame %d: %zu of %zu pixels differ from a full replay\n",
                    label, f, diff, (size_t)w * (size_t)h);
            failures++;
            break;
        }
    }

    free(got);
    free(want);
    host_render_destroy(kept);
    return 0;
}

int main(void)
{
    run_case(HOST_RENDERER_CPU, "cpu");
    run_case(HOST_RENDERER_GPU, "gpu");
    if (failures != 0) {
        fprintf(stderr, "pen-layer: %d failure(s)\n", failures);
        return 1;
    }
    printf("pen-layer: ok\n");
    return 0;
}

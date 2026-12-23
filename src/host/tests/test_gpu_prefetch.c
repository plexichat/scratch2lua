#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_frame.h"
#include "host_project.h"
#include "host_render.h"

/* Regression for the GPU prefetch handoff. A blank project loads so quickly
 * that the main thread reaches host_render_create before the prefetch worker
 * has been scheduled for the first time. The worker must still receive the
 * host_gpu it was started for; when it read the shared global after the main
 * thread had adopted and cleared it, D3D11CreateDevice was called with a NULL
 * device pointer and crashed with 0xC0000005 (write at 0x38).
 *
 * Each round starts a prefetch and immediately adopts it, which is the tightest
 * form of that race. No window is opened; the frame is rendered offscreen. */

int main(int argc, char **argv)
{
    int rounds = 6;
    if (argc > 1) {
        rounds = atoi(argv[1]);
    }
    if (rounds < 1) {
        rounds = 1;
    }
    host_project project;
    memset(&project, 0, sizeof(project));
    project.stage_w = 480.0;
    project.stage_h = 360.0;
    project.fps = 30;

    host_render_options options;
    memset(&options, 0, sizeof(options));
    options.scale = 1;
    options.draw_pen = 1;
    options.draw_bubbles = 0;
    options.kind = HOST_RENDERER_GPU;

    host_frame frame;
    host_frame_init(&frame);
    int width = 480;
    int height = 360;
    uint8_t *rgba = (uint8_t *)malloc((size_t)width * (size_t)height * 4);
    if (rgba == NULL) {
        printf("FAIL out of memory\n");
        host_frame_free(&frame);
        return 1;
    }

    int failures = 0;
    for (int i = 0; i < rounds; i++) {
        char err[512] = {0};
        host_render_prefetch_gpu();
        host_render *render = host_render_create(&project, &options, err, sizeof(err));
        if (render == NULL) {
            printf("FAIL round %d: %s\n", i, err);
            failures++;
            continue;
        }
        if (host_render_kind(render) != HOST_RENDERER_GPU) {
            printf("FAIL round %d: gpu request fell back to the cpu renderer (%s)\n", i, err);
            failures++;
        } else if (host_render_frame(render, &frame, rgba, 0, err, sizeof(err)) != 0) {
            printf("FAIL round %d: frame: %s\n", i, err);
            failures++;
        } else if (host_render_width(render) != width || host_render_height(render) != height) {
            printf("FAIL round %d: %dx%d stage\n", i, host_render_width(render),
                   host_render_height(render));
            failures++;
        } else {
            for (size_t px = 0; px < (size_t)width * (size_t)height * 4; px += 4) {
                if (rgba[px] != 255 || rgba[px + 1] != 255 || rgba[px + 2] != 255 ||
                    rgba[px + 3] != 255) {
                    printf("FAIL round %d: stage is not cleared white\n", i);
                    failures++;
                    break;
                }
            }
        }
        host_render_destroy(render);
    }
    free(rgba);
    host_frame_free(&frame);
    printf("%s %d prefetch rounds\n", failures == 0 ? "PASS" : "FAIL", rounds);
    return failures == 0 ? 0 : 1;
}

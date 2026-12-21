#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "tw/tw_interpolate.h"
#include "tw/tw_settings.h"

/* Replays tools/tw-parity-extras/fixtures.json's interpolation_cases, which
 * record what TurboWarp/scratch-vm src/engine/tw-interpolate.js does when its
 * interpolate() runs against a stub renderer that logs every updateDrawable*
 * call. A null field in the fixture means the reference made no call for that
 * property, so the host must leave it alone too. */

static int failures;
static int checks;

static void check(int condition, const char *label)
{
    checks++;
    if (!condition) {
        failures++;
        printf("FAIL %s\n", label);
    }
}

static char *read_file(const char *path, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return NULL;
    }
    fseek(file, 0, SEEK_END);
    long size = ftell(file);
    rewind(file);
    if (size < 0) {
        fclose(file);
        return NULL;
    }
    char *data = (char *)malloc((size_t)size + 1);
    if (data == NULL) {
        fclose(file);
        return NULL;
    }
    size_t got = fread(data, 1, (size_t)size, file);
    fclose(file);
    data[got] = '\0';
    *out_len = got;
    return data;
}

static int close_enough(double a, double b)
{
    return fabs(a - b) < 1e-6;
}

/* A project with a stage and one 40x40 sprite, which is the AABB the harness
 * stub reports, so the tolerance heuristic sees the same numbers. */
typedef struct fixture_project {
    host_project project;
    host_target_def targets[2];
    host_costume costumes[1];
} fixture_project;

static void build_project(fixture_project *fixture)
{
    memset(fixture, 0, sizeof(*fixture));
    fixture->costumes[0].w = 40.0f;
    fixture->costumes[0].h = 40.0f;
    fixture->costumes[0].cx = 20.0f;
    fixture->costumes[0].cy = 20.0f;
    snprintf(fixture->costumes[0].name, sizeof(fixture->costumes[0].name), "costume");
    fixture->targets[0].is_stage = 1;
    snprintf(fixture->targets[0].name, sizeof(fixture->targets[0].name), "Stage");
    fixture->targets[1].costumes = fixture->costumes;
    fixture->targets[1].costume_count = 1;
    fixture->targets[1].rotation_style = 0;
    snprintf(fixture->targets[1].name, sizeof(fixture->targets[1].name), "Sprite1");
    fixture->project.targets = fixture->targets;
    fixture->project.target_count = 2;
    fixture->project.stage_w = 480.0;
    fixture->project.stage_h = 360.0;
}

static void set_target(host_target_state *target, const hj_value *state)
{
    target->x = hj_num(hj_get(state, "x"), 0.0);
    target->y = hj_num(hj_get(state, "y"), 0.0);
    target->direction = hj_num(hj_get(state, "direction"), 90.0);
    target->size = hj_num(hj_get(state, "size"), 100.0);
    target->costume = (int)hj_num(hj_get(state, "costume"), 0.0) + 1;
    target->visible = 1;
    target->fx.have = HOST_FX_GHOST;
    target->fx.ghost = hj_num(hj_get(state, "ghost"), 0.0);
}

static void run_fixture(const char *path)
{
    size_t len = 0;
    char *text = read_file(path, &len);
    if (text == NULL) {
        printf("FAIL cannot read fixture %s\n", path);
        failures++;
        return;
    }
    char err[256] = {0};
    hj_value *root = hj_parse(text, len, err, sizeof(err));
    free(text);
    if (root == NULL) {
        printf("FAIL fixture %s: %s\n", path, err);
        failures++;
        return;
    }
    const hj_value *cases = hj_get(root, "interpolation_cases");
    int count = hj_count(cases);
    check(count > 0, "the fixture has interpolation cases");

    fixture_project fixture;
    build_project(&fixture);

    int mismatches = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *item = hj_at(cases, i);
        const hj_value *start = hj_get(item, "start");
        const hj_value *end = hj_get(item, "end");
        double time = hj_num(hj_get(item, "time"), 0.0);

        host_frame frame;
        host_frame_init(&frame);
        frame.target_count = 2;
        frame.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
        if (frame.targets == NULL) {
            hj_free(root);
            printf("FAIL out of memory\n");
            failures++;
            return;
        }
        frame.targets[0].name = NULL;
        frame.targets[0].visible = 1;
        frame.targets[1].name = NULL;
        set_target(&frame.targets[1], end);

        tw_interp interp;
        tw_interp_init(&interp, NULL, 0);
        /* The start state is what the previous frame looked like. */
        host_frame previous;
        host_frame_init(&previous);
        previous.target_count = 2;
        previous.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
        if (previous.targets == NULL) {
            free(frame.targets);
            hj_free(root);
            printf("FAIL out of memory\n");
            failures++;
            return;
        }
        previous.targets[0].visible = 1;
        previous.targets[1].visible = 1;
        set_target(&previous.targets[1], start);
        tw_interp_capture(&interp, &previous);

        tw_interp_apply(&interp, &frame, &fixture.project, time);

        const hj_value *position_x = hj_get(item, "position_x");
        const hj_value *position_y = hj_get(item, "position_y");
        const hj_value *ghost = hj_get(item, "ghost");
        const hj_value *direction = hj_get(item, "direction");
        const hj_value *scale_y = hj_get(item, "scale_y");

        int ok = 1;
        if (position_x != NULL && position_x->kind != HJ_NULL) {
            ok = ok && close_enough(frame.targets[1].x, hj_num(position_x, 0.0));
            ok = ok && close_enough(frame.targets[1].y, hj_num(position_y, 0.0));
        } else {
            /* No position call: the host must not have moved the sprite. */
            ok = ok && close_enough(frame.targets[1].x, hj_num(hj_get(end, "x"), 0.0));
            ok = ok && close_enough(frame.targets[1].y, hj_num(hj_get(end, "y"), 0.0));
        }
        if (ghost != NULL && ghost->kind != HJ_NULL) {
            ok = ok && close_enough(frame.targets[1].fx.ghost, hj_num(ghost, 0.0));
        } else {
            ok = ok && close_enough(frame.targets[1].fx.ghost, hj_num(hj_get(end, "ghost"), 0.0));
        }
        if (direction != NULL && direction->kind != HJ_NULL) {
            ok = ok && close_enough(frame.targets[1].direction, hj_num(direction, 0.0));
        } else {
            ok = ok && close_enough(frame.targets[1].direction,
                                    hj_num(hj_get(end, "direction"), 90.0));
        }
        if (scale_y != NULL && scale_y->kind != HJ_NULL) {
            ok = ok && close_enough(frame.targets[1].size, hj_num(scale_y, 1.0) * 100.0);
        } else {
            ok = ok && close_enough(frame.targets[1].size, hj_num(hj_get(end, "size"), 100.0));
        }
        if (!ok) {
            if (mismatches < 6) {
                printf("  case %d (time %.2f): got x %.4f y %.4f dir %.4f size %.4f ghost %.4f\n",
                       i, time, frame.targets[1].x, frame.targets[1].y,
                       frame.targets[1].direction, frame.targets[1].size,
                       frame.targets[1].fx.ghost);
            }
            mismatches++;
        }
        free(previous.targets);
        free(frame.targets);
        tw_interp_free(&interp);
    }
    check(mismatches == 0, "every interpolation case matches tw-interpolate.js");
    hj_free(root);
}

static void test_teleport(void)
{
    /* A jump beyond the tolerance must not be blended: TurboWarp treats it as
     * a teleport. */
    fixture_project fixture;
    build_project(&fixture);
    host_frame previous;
    host_frame_init(&previous);
    previous.target_count = 2;
    previous.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
    previous.targets[0].visible = 1;
    previous.targets[1].visible = 1;
    previous.targets[1].x = 0.0;
    previous.targets[1].y = 0.0;
    previous.targets[1].direction = 90.0;
    previous.targets[1].size = 100.0;
    previous.targets[1].costume = 1;

    host_frame frame;
    host_frame_init(&frame);
    frame.target_count = 2;
    frame.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
    frame.targets[0].visible = 1;
    frame.targets[1].visible = 1;
    frame.targets[1].x = 400.0;
    frame.targets[1].y = 0.0;
    frame.targets[1].direction = 90.0;
    frame.targets[1].size = 100.0;
    frame.targets[1].costume = 1;

    tw_interp interp;
    tw_interp_init(&interp, NULL, 0);
    tw_interp_capture(&interp, &previous);
    tw_interp_apply(&interp, &frame, &fixture.project, 0.5);
    check(close_enough(frame.targets[1].x, 400.0), "a teleport is not interpolated");

    frame.targets[1].x = 20.0;
    tw_interp_apply(&interp, &frame, &fixture.project, 0.5);
    check(close_enough(frame.targets[1].x, 10.0), "a short move is interpolated halfway");

    free(previous.targets);
    free(frame.targets);
    tw_interp_free(&interp);
}

static void test_hidden(void)
{
    fixture_project fixture;
    build_project(&fixture);
    host_frame previous;
    host_frame_init(&previous);
    previous.target_count = 2;
    previous.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
    previous.targets[1].visible = 0;
    previous.targets[1].x = 0.0;

    host_frame frame;
    host_frame_init(&frame);
    frame.target_count = 2;
    frame.targets = (host_target_state *)calloc(2, sizeof(host_target_state));
    frame.targets[1].visible = 1;
    frame.targets[1].x = 20.0;
    frame.targets[1].size = 100.0;
    frame.targets[1].costume = 1;

    tw_interp interp;
    tw_interp_init(&interp, NULL, 0);
    tw_interp_capture(&interp, &previous);
    tw_interp_apply(&interp, &frame, &fixture.project, 0.5);
    check(close_enough(frame.targets[1].x, 20.0), "a sprite that was hidden is not interpolated");

    free(previous.targets);
    free(frame.targets);
    tw_interp_free(&interp);
}

int main(int argc, char **argv)
{
    const char *fixture = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--fixtures") == 0 && i + 1 < argc) {
            fixture = argv[++i];
        }
    }
    test_teleport();
    test_hidden();
    if (fixture != NULL) {
        run_fixture(fixture);
    } else {
        printf("note: no --fixtures path, skipping the recorded TurboWarp cases\n");
    }
    if (failures != 0) {
        printf("%d failure(s) of %d checks\n", failures, checks);
        return 1;
    }
    printf("OK interpolate: position, ghost, direction, scale, teleport, hidden (%d checks)\n",
           checks);
    return 0;
}

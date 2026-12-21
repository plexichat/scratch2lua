#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"
#include "tw/tw_limits.h"
#include "tw/tw_settings.h"

/* Replays tools/tw-parity-extras/fixtures.json, which records what the real
 * TurboWarp implementations do:
 *
 *   fence_cases   scratch-render getFencedPositionOfDrawable, lifted out of
 *                 RenderWebGL.js and run on a stub renderer
 *   constants     PEN_SIZE_RANGE and EFFECT_RANGE / LARGER_EFFECT_RANGE read
 *                 out of the real source files
 *
 * Run with --fixtures PATH; without it only the self-contained checks run. */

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
    return fabs(a - b) < 1e-9;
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

    tw_settings settings;
    tw_settings_defaults(&settings);

    const hj_value *cases = hj_get(root, "fence_cases");
    int count = hj_count(cases);
    check(count > 0, "the fixture has fence cases");
    int mismatches = 0;
    for (int i = 0; i < count; i++) {
        const hj_value *item = hj_at(cases, i);
        settings.stage_width = (int)hj_num(hj_get(item, "stage_width"), 480.0);
        settings.stage_height = (int)hj_num(hj_get(item, "stage_height"), 360.0);
        double width = hj_num(hj_get(item, "width"), 0.0);
        double height = hj_num(hj_get(item, "height"), 0.0);
        double current_x = hj_num(hj_get(item, "current_x"), 0.0);
        double current_y = hj_num(hj_get(item, "current_y"), 0.0);
        double requested_x = hj_num(hj_get(item, "requested_x"), 0.0);
        double requested_y = hj_num(hj_get(item, "requested_y"), 0.0);
        double expected_x = hj_num(hj_get(item, "expected_x"), 0.0);
        double expected_y = hj_num(hj_get(item, "expected_y"), 0.0);
        tw_bounds bounds;
        bounds.left = current_x - width / 2.0;
        bounds.right = current_x + width / 2.0;
        bounds.top = current_y + height / 2.0;
        bounds.bottom = current_y - height / 2.0;
        double out_x = 0.0;
        double out_y = 0.0;
        tw_fence_position(&settings, &bounds, current_x, current_y, requested_x, requested_y,
                          &out_x, &out_y);
        if (!close_enough(out_x, expected_x) || !close_enough(out_y, expected_y)) {
            if (mismatches < 5) {
                printf("  fence case %d: got (%.4f, %.4f) want (%.4f, %.4f)\n", i, out_x, out_y,
                       expected_x, expected_y);
            }
            mismatches++;
        }
    }
    check(mismatches == 0, "every fence case matches scratch-render");

    const hj_value *constants = hj_get(root, "constants");
    double pen_min = hj_num(hj_get(hj_get(constants, "pen_size_min"), NULL), -1.0);
    double pen_max = hj_num(hj_get(hj_get(constants, "pen_size_max"), NULL), -1.0);
    if (pen_min > 0.0) {
        settings.misc_limits = 1;
        check(close_enough(tw_pen_size_clamp(&settings, pen_min - 10.0), pen_min),
              "pen size clamps to the real minimum");
        check(close_enough(tw_pen_size_clamp(&settings, pen_max + 10.0), pen_max),
              "pen size clamps to the real maximum");
        settings.misc_limits = 0;
        check(close_enough(tw_pen_size_clamp(&settings, pen_max + 10.0), pen_max + 10.0),
              "miscLimits off removes the pen size maximum");
    }

    const hj_value *effect = hj_get(constants, "effect_range");
    const hj_value *larger = hj_get(constants, "larger_effect_range");
    if (effect != NULL && larger != NULL) {
        double min = 0.0;
        double max = 0.0;
        settings.misc_limits = 1;
        check(tw_sound_effect_range(&settings, 0, &min, &max) == 1, "pitch range exists");
        check(close_enough(min, hj_num(hj_get(hj_get(effect, "pitch"), "min"), 0.0)) &&
                  close_enough(max, hj_num(hj_get(hj_get(effect, "pitch"), "max"), 0.0)),
              "pitch range matches EFFECT_RANGE");
        settings.misc_limits = 0;
        check(tw_sound_effect_range(&settings, 0, &min, &max) == 1, "unlimited pitch range exists");
        check(close_enough(min, hj_num(hj_get(hj_get(larger, "pitch"), "min"), 0.0)) &&
                  close_enough(max, hj_num(hj_get(hj_get(larger, "pitch"), "max"), 0.0)),
              "unlimited pitch range matches LARGER_EFFECT_RANGE");
        settings.misc_limits = 1;
        check(tw_sound_effect_range(&settings, 1, &min, &max) == 1, "pan range exists");
        check(close_enough(min, hj_num(hj_get(hj_get(effect, "pan"), "min"), 0.0)) &&
                  close_enough(max, hj_num(hj_get(hj_get(effect, "pan"), "max"), 0.0)),
              "pan range matches EFFECT_RANGE");
    }
    hj_free(root);
}

static void test_fencing_off(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.fencing = 0;
    tw_bounds bounds = {-10.0, 10.0, 10.0, -10.0};
    double x = 0.0;
    double y = 0.0;
    tw_fence_position(&settings, &bounds, 0.0, 0.0, 500.0, -500.0, &x, &y);
    check(close_enough(x, 500.0) && close_enough(y, -500.0), "fencing off passes the request through");
}

static void test_fence_size(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    /* A 20x20 costume: min scale is min(1, max(5/20, 5/20)) = 0.25, max is
     * min(1.5*480/20, 1.5*360/20) = 27. */
    check(close_enough(tw_fence_size(&settings, 20.0, 20.0, 1.0), 25.0),
          "size clamps up to the fencing minimum");
    check(close_enough(tw_fence_size(&settings, 20.0, 20.0, 100000.0), 2700.0),
          "size clamps down to the fencing maximum");
    settings.fencing = 0;
    check(close_enough(tw_fence_size(&settings, 20.0, 20.0, 1.0), 1.0),
          "fencing off removes the minimum");
    check(close_enough(tw_fence_size(&settings, 20.0, 20.0, 100000.0), 100000.0),
          "fencing off removes the maximum");
}

static void test_clones(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    check(tw_clone_allowed(&settings, 299), "clone 299 of 300 is allowed");
    check(!tw_clone_allowed(&settings, 300), "clone 300 of 300 is refused");
    settings.max_clones = 10;
    check(!tw_clone_allowed(&settings, 10), "a lowered clone limit is honoured");
}

static void test_mouse_rounding(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    check(close_enough(tw_mouse_round(&settings, 12.6), 13.0), "miscLimits rounds to an integer");
    check(close_enough(tw_mouse_round(&settings, -12.5), -12.0), "rounding follows Math.round");
    settings.misc_limits = 0;
    check(close_enough(tw_mouse_round(&settings, 12.3456), 12.346),
          "miscLimits off keeps three decimals");
}

static void test_stage_size(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.stage_width = 640;
    settings.stage_height = 480;
    int width = 0;
    int height = 0;
    tw_stage_size(&settings, &width, &height);
    check(width == 640 && height == 480, "the configured stage size is reported");
}

int main(int argc, char **argv)
{
    const char *fixture = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--fixtures") == 0 && i + 1 < argc) {
            fixture = argv[++i];
        }
    }
    test_fencing_off();
    test_fence_size();
    test_clones();
    test_mouse_rounding();
    test_stage_size();
    if (fixture != NULL) {
        run_fixture(fixture);
    } else {
        printf("note: no --fixtures path, skipping the recorded TurboWarp cases\n");
    }
    if (failures != 0) {
        printf("%d failure(s) of %d checks\n", failures, checks);
        return 1;
    }
    printf("OK limits: fencing, size, clones, pen, sound, mouse, stage (%d checks)\n", checks);
    return 0;
}

/*
 * test_mouse - differential test for the TurboWarp pointer-lock mouse model.
 *
 * Replays the fixture recorded by tools/tw-parity-mouse/capture.mjs (the real
 * scratch-vm plus the real pointerlock.js addon) through tw_mouse and checks
 * mouse x, mouse y and mousedown to three decimals. Also checks the unlocked
 * path against scratch-vm's Mouse.postData, the deliberate stageHeight
 * divergence, the button set, and the headless Win32 lock's accumulation and
 * scaling.
 *
 * Run from build/host:
 *   ./test_mouse.exe [path/to/fixture.json]
 */

#include "tw/tw_mouse.h"
#include "tw/tw_win32_lock.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_json.h"

static int g_checks;
static int g_failures;

static void check(int condition, const char *fmt, ...)
{
    va_list ap;
    g_checks++;
    if (condition) {
        printf("  ok   ");
    } else {
        printf("  FAIL ");
        g_failures++;
    }
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    fflush(stdout);
}

static int close_to(double a, double b)
{
    return fabs(a - b) <= 1e-9;
}

/* JavaScript's Math.round(x * 1000) / 1000, used to reproduce the addon's
 * buggy Y independently of tw_mouse. */
static double js_round3(double value)
{
    return floor(value * 1000.0 + 0.5) / 1000.0;
}

static int file_exists(const char *path)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return 0;
    }
    fclose(file);
    return 1;
}

static char *read_file(const char *path, size_t *out_len)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return NULL;
    }
    if (fseek(file, 0, SEEK_END) != 0) {
        fclose(file);
        return NULL;
    }
    long size = ftell(file);
    if (size < 0) {
        fclose(file);
        return NULL;
    }
    rewind(file);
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

static int strip_last_component(char *path)
{
    char *slash = strrchr(path, '/');
    char *backslash = strrchr(path, '\\');
    char *sep = slash;
    if (backslash != NULL && (sep == NULL || backslash > sep)) {
        sep = backslash;
    }
    if (sep == NULL) {
        return -1;
    }
    *sep = '\0';
    return 0;
}

/* The fixture sits next to this source file, so derive it from __FILE__ and
 * fall back to the usual working directories. */
static const char *find_fixture(const char *override)
{
    static char derived[1024];
    static const char *fallbacks[] = {
        "src/host/tw/tools/tw-parity-mouse/fixture.json",
        "../../src/host/tw/tools/tw-parity-mouse/fixture.json",
        "../src/host/tw/tools/tw-parity-mouse/fixture.json",
        "fixture.json"
    };
    if (override != NULL) {
        return override;
    }
    snprintf(derived, sizeof(derived), "%s", __FILE__);
    if (strip_last_component(derived) == 0 && strip_last_component(derived) == 0) {
        size_t len = strlen(derived);
        snprintf(derived + len, sizeof(derived) - len, "/tools/tw-parity-mouse/fixture.json");
        if (file_exists(derived)) {
            return derived;
        }
    }
    for (size_t i = 0; i < sizeof(fallbacks) / sizeof(fallbacks[0]); i++) {
        if (file_exists(fallbacks[i])) {
            return fallbacks[i];
        }
    }
    return NULL;
}

static void replay_locked(const hj_value *variant, int stage_width, int stage_height)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.stage_width = stage_width;
    settings.stage_height = stage_height;
    settings.misc_limits = hj_bool(hj_get(variant, "misc_limits"), 0);

    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    const hj_value *frames = hj_get(variant, "frames");
    int count = hj_count(frames);
    check(count > 0, "misc_limits=%d: fixture has frames", settings.misc_limits);
    for (int i = 0; i < count; i++) {
        const hj_value *frame = hj_at(frames, i);
        const hj_value *events = hj_get(frame, "events");
        int event_count = hj_count(events);
        for (int e = 0; e < event_count; e++) {
            const hj_value *event = hj_at(events, e);
            const char *type = hj_str(hj_get(event, "type"), "");
            if (strcmp(type, "move") == 0) {
                tw_mouse_move_delta(&mouse, &settings, hj_num(hj_get(event, "dx"), 0.0),
                                    hj_num(hj_get(event, "dy"), 0.0));
            } else if (strcmp(type, "down") == 0) {
                tw_mouse_button(&mouse, &settings, (int)hj_num(hj_get(event, "button"), 0.0), 1);
            } else if (strcmp(type, "up") == 0) {
                tw_mouse_button(&mouse, &settings, (int)hj_num(hj_get(event, "button"), 0.0), 0);
            } else {
                check(0, "misc_limits=%d frame %d: unknown event type \"%s\"",
                      settings.misc_limits, i, type);
            }
        }

        double want_x = hj_num(hj_get(frame, "x"), 0.0);
        double want_y = hj_num(hj_get(frame, "y"), 0.0);
        int want_down = (int)hj_num(hj_get(frame, "down"), 0.0);
        double want_client_x = hj_num(hj_get(frame, "client_x"), 0.0);
        double want_client_y = hj_num(hj_get(frame, "client_y"), 0.0);
        double got_x = tw_mouse_scratch_x(&mouse, &settings);
        double got_y = tw_mouse_scratch_y(&mouse, &settings);
        int got_down = tw_mouse_down(&mouse);

        check(close_to(got_x, want_x) && close_to(got_y, want_y) && got_down == want_down &&
                  close_to(mouse.client_x, want_client_x) &&
                  close_to(mouse.client_y, want_client_y),
              "misc_limits=%d frame %2d: x %9.3f y %9.3f down %d client (%.4f,%.4f) "
              "(want x %9.3f y %9.3f down %d client (%.4f,%.4f))",
              settings.misc_limits, i, got_x, got_y, got_down, mouse.client_x, mouse.client_y,
              want_x, want_y, want_down, want_client_x, want_client_y);

        double tw_y = hj_num(hj_get(frame, "tw_y"), 0.0);
        if (fabs(tw_y - want_y) > 0.0005) {
            check(fabs(got_y - tw_y) > 0.0005,
                  "misc_limits=%d frame %2d: corrected y %.3f differs from TurboWarp's %.3f",
                  settings.misc_limits, i, got_y, tw_y);
        }

        tw_mouse_end_step(&mouse, &settings);
        check(mouse.scratch_x == 0.0 && mouse.scratch_y == 0.0 &&
                  close_to(mouse.client_x, stage_width / 2.0) &&
                  close_to(mouse.client_y, stage_height / 2.0),
              "misc_limits=%d frame %2d: recentre -> scratch (0,0), client (%.1f,%.1f)",
              settings.misc_limits, i, mouse.client_x, mouse.client_y);
    }
}

static void replay_unlocked(const hj_value *section, int stage_width, int stage_height)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.stage_width = stage_width;
    settings.stage_height = stage_height;
    settings.misc_limits = hj_bool(hj_get(section, "misc_limits"), 0);

    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    const hj_value *samples = hj_get(section, "samples");
    int count = hj_count(samples);
    check(count > 0, "misc_limits=%d: unlocked fixture has samples", settings.misc_limits);
    for (int i = 0; i < count; i++) {
        const hj_value *sample = hj_at(samples, i);
        double x = hj_num(hj_get(sample, "x"), 0.0);
        double y = hj_num(hj_get(sample, "y"), 0.0);
        tw_mouse_set_position(&mouse, &settings, x, y);
        double got_x = tw_mouse_scratch_x(&mouse, &settings);
        double got_y = tw_mouse_scratch_y(&mouse, &settings);
        double want_x = hj_num(hj_get(sample, "scratch_x"), 0.0);
        double want_y = hj_num(hj_get(sample, "scratch_y"), 0.0);
        check(close_to(got_x, want_x) && close_to(got_y, want_y),
              "misc_limits=%d sample %d: (%.4f,%.4f) -> x %9.3f y %9.3f (want x %9.3f y %9.3f)",
              settings.misc_limits, i, x, y, got_x, got_y, want_x, want_y);
    }
}

/* The addon's Y bug, pinned independently of the fixture: a 10 px upward move
 * must be -10 with stageHeight and is -13.333 with the addon's stageWidth. */
static void test_divergence(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.misc_limits = 0;

    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    tw_mouse_end_step(&mouse, &settings);
    tw_mouse_move_delta(&mouse, &settings, 0.0, 10.0);
    double correct = tw_mouse_scratch_y(&mouse, &settings);
    double buggy = js_round3((double)settings.stage_width *
                             ((mouse.client_y / (double)settings.stage_height) - 0.5));
    check(close_to(correct, -10.0), "10 px up: stageHeight gives -10 (got %.3f)", correct);
    check(close_to(buggy, -13.333), "10 px up: the addon's stageWidth gives -13.333 (got %.3f)",
          buggy);
    check(fabs(correct - buggy) > 0.0005, "the two formulas differ by %.3f", fabs(correct - buggy));

    tw_mouse_reset(&mouse);
    tw_mouse_end_step(&mouse, &settings);
    tw_mouse_move_delta(&mouse, &settings, 0.0, 250.0);
    correct = tw_mouse_scratch_y(&mouse, &settings);
    buggy = js_round3((double)settings.stage_width *
                      ((mouse.client_y / (double)settings.stage_height) - 0.5));
    check(close_to(correct, -250.0), "250 px up: stageHeight gives -250 (got %.3f)", correct);
    check(close_to(buggy, -333.333), "250 px up: the addon's stageWidth gives -333.333 (got %.3f)",
          buggy);
    check(fabs(correct - buggy) > 0.0005, "the two formulas differ by %.3f", fabs(correct - buggy));
}

static void test_buttons(void)
{
    tw_settings settings;
    tw_settings_defaults(&settings);
    settings.misc_limits = 0;
    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    tw_mouse_end_step(&mouse, &settings);

    tw_mouse_button(&mouse, &settings, 0, 1);
    check(tw_mouse_down(&mouse) && tw_mouse_button_down(&mouse, 0), "left down sets is_down and button 0");
    check(!tw_mouse_button_down(&mouse, 2), "right is not down");
    tw_mouse_button(&mouse, &settings, 2, 1);
    check(tw_mouse_down(&mouse) && tw_mouse_button_down(&mouse, 0) &&
              tw_mouse_button_down(&mouse, 2),
          "right down keeps left in the set");
    tw_mouse_button(&mouse, &settings, 0, 0);
    check(!tw_mouse_down(&mouse), "left up clears is_down even while right is held");
    check(tw_mouse_button_down(&mouse, 2), "right stays in the set");
    tw_mouse_button(&mouse, &settings, 2, 0);
    check(!tw_mouse_button_down(&mouse, 2), "right up clears the set");
    check(!tw_mouse_button_down(&mouse, -1) && !tw_mouse_button_down(&mouse, 32),
          "out-of-range buttons are never down");

    tw_mouse_set_position(&mouse, &settings, 200.0, 90.0);
    double unlocked_y = tw_mouse_scratch_y(&mouse, &settings);
    tw_mouse_button(&mouse, &settings, 0, 1);
    check(tw_mouse_scratch_y(&mouse, &settings) == unlocked_y,
          "a button event keeps the unlocked scratch y");
    tw_mouse_button(&mouse, &settings, 0, 0);
    check(tw_mouse_scratch_y(&mouse, &settings) == unlocked_y,
          "a release keeps the unlocked scratch y");
}

static void test_lock_headless(void)
{
    char err[128] = {0};
    tw_lock_rect rect;
    rect.left = 10;
    rect.top = 20;
    rect.right = 10 + 640;
    rect.bottom = 20 + 480;
    tw_lock *lock = tw_lock_create(NULL, &rect, 320, 240, err, sizeof(err));
    check(lock != NULL, "headless lock created (%s)", err);
    if (lock == NULL) {
        return;
    }
    check(!tw_lock_active(lock), "starts inactive");
    check(tw_lock_acquire(lock) == 0, "acquires");
    check(tw_lock_active(lock), "reports active");
    check(tw_lock_acquire(lock) == 0, "second acquire is a no-op");

    /* centre is (330,260); 10 client px is 5 stage px at 2x */
    tw_lock_on_mouse_move(lock, 340, 260);
    tw_lock_on_mouse_move(lock, 340, 270);
    double dx = -1.0;
    double dy = -1.0;
    check(tw_lock_read_delta(lock, &dx, &dy) == 1, "read returns 1 while active");
    check(close_to(dx, 5.0) && close_to(dy, 5.0), "deltas scale to stage pixels (%.3f, %.3f)", dx,
          dy);
    check(tw_lock_read_delta(lock, &dx, &dy) == 1 && close_to(dx, 0.0) && close_to(dy, 0.0),
          "read resets the accumulator");

    /* after a read the reference is the centre again */
    tw_lock_on_mouse_move(lock, 330, 250);
    int read_ok = tw_lock_read_delta(lock, &dx, &dy);
    check(read_ok == 1 && close_to(dx, 0.0) && close_to(dy, -5.0),
          "read recentres the reference (%.3f, %.3f)", dx, dy);

    /* resize to 1x */
    tw_lock_rect smaller;
    smaller.left = 0;
    smaller.top = 0;
    smaller.right = 320;
    smaller.bottom = 240;
    tw_lock_set_stage_rect(lock, &smaller);
    tw_lock_on_mouse_move(lock, 170, 120);
    read_ok = tw_lock_read_delta(lock, &dx, &dy);
    check(read_ok == 1 && close_to(dx, 10.0) && close_to(dy, 0.0),
          "resize updates the scale (%.3f, %.3f)", dx, dy);

    tw_lock_release(lock);
    check(!tw_lock_active(lock), "released");
    tw_lock_release(lock);
    check(!tw_lock_active(lock), "second release is safe");
    check(tw_lock_read_delta(lock, &dx, &dy) == 0 && close_to(dx, 0.0) && close_to(dy, 0.0),
          "read returns 0 when inactive");
    tw_lock_destroy(lock);
    tw_lock_destroy(NULL);
    check(1, "destroy(NULL) is safe");
}

int main(int argc, char **argv)
{
    const char *path = find_fixture(argc > 1 ? argv[1] : NULL);
    if (path == NULL) {
        fprintf(stderr, "test_mouse: cannot find fixture.json; pass its path as the first argument\n");
        return 2;
    }
    size_t len = 0;
    char *text = read_file(path, &len);
    if (text == NULL) {
        fprintf(stderr, "test_mouse: cannot read %s\n", path);
        return 2;
    }
    char err[512] = {0};
    hj_value *root = hj_parse(text, len, err, sizeof(err));
    free(text);
    if (root == NULL) {
        fprintf(stderr, "test_mouse: %s: %s\n", path, err);
        return 2;
    }

    printf("fixture: %s\n", path);
    printf("recorded from scratch-vm %s + packager %s\n",
           hj_str(hj_get(root, "vm_version"), "?"),
           hj_str(hj_get(root, "packager_version"), "?"));
    int stage_width = (int)hj_num(hj_get(root, "stage_width"), 480);
    int stage_height = (int)hj_num(hj_get(root, "stage_height"), 360);
    int layers_width = (int)hj_num(hj_get(root, "layers_width"), 480);
    int layers_height = (int)hj_num(hj_get(root, "layers_height"), 360);
    check(stage_width == layers_width && stage_height == layers_height,
          "fixture canvas %dx%d equals the stage %dx%d", layers_width, layers_height, stage_width,
          stage_height);

    printf("\nlocked path (pointerlock.js):\n");
    const hj_value *variants = hj_get(root, "variants");
    int variant_count = hj_count(variants);
    check(variant_count == 2, "fixture has both rounding variants");
    for (int i = 0; i < variant_count; i++) {
        replay_locked(hj_at(variants, i), stage_width, stage_height);
    }

    printf("\nunlocked path (mouse.js postData):\n");
    const hj_value *unlocked = hj_get(root, "unlocked");
    int unlocked_count = hj_count(unlocked);
    check(unlocked_count == 2, "fixture has both rounding variants for the unlocked path");
    for (int i = 0; i < unlocked_count; i++) {
        replay_unlocked(hj_at(unlocked, i), stage_width, stage_height);
    }

    printf("\nstageWidth/stageHeight divergence:\n");
    test_divergence();

    printf("\nbutton set:\n");
    test_buttons();

    printf("\nheadless Win32 lock:\n");
    test_lock_headless();

    hj_free(root);
    printf("\n%d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}

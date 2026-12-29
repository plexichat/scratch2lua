/* input: prove an input actually reaches the project, in both layers.
 *
 * Layer A drives the real window: a hidden window gets the key and mouse
 * events a keyboard and mouse produce (Win32 window messages on Windows,
 * synthetic X11 events on Linux) and host_window_poll has to report them,
 * because everything behind it - the keymap, the debug layer routing, the
 * engine - only ever sees what this layer reports.
 *
 * Layer B drives the engine: an input handed to s2l_host_input has to be seen
 * by a running script through the sensors it uses (key pressed, mouse down,
 * mouse position). The fixture stops the project with a marker error, so a
 * failure names the layer that lost the input.
 *
 * argv[1] is the prepared fixture directory. No window is ever shown. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#else
#include "x11_inject.h"
#endif

#include "host_engine.h"
#include "host_win32.h"
#include "tw/tw_mouse.h"
#include "tw/tw_settings.h"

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

/* ---- layer A: window messages become host_window_events ---- */

static void test_window_events(void)
{
    printf("window layer\n");
    char err[256] = {0};
    host_window *window = host_window_create_hidden(320, 240, err, sizeof(err));
    if (window == NULL) {
        printf("  FAIL cannot create a hidden window: %s\n", err);
        failures++;
        return;
    }
    host_window_events events;
#if defined(_WIN32)
    HWND hwnd = (HWND)host_window_hwnd(window);

    PostMessageA(hwnd, WM_KEYDOWN, 'A', 0);
    host_window_poll(window, &events);
    check(events.key_pressed['A'] == 1, "WM_KEYDOWN reports the key as pressed");
    check(events.key_down['A'] == 1, "WM_KEYDOWN holds the key down");

    host_window_poll(window, &events);
    check(events.key_pressed['A'] == 0 && events.key_down['A'] == 1,
          "a held key stops reporting a fresh press but stays down");

    PostMessageA(hwnd, WM_KEYUP, 'A', 0);
    host_window_poll(window, &events);
    check(events.key_down['A'] == 0, "WM_KEYUP releases the key");

    PostMessageA(hwnd, WM_MOUSEMOVE, 0, MAKELPARAM(40, 50));
    host_window_poll(window, &events);
    check(events.mouse_x == 40 && events.mouse_y == 50, "WM_MOUSEMOVE reports the client position");

    PostMessageA(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(40, 50));
    host_window_poll(window, &events);
    check(events.click == 1, "WM_LBUTTONDOWN reports a click");
    check(events.mouse_down == 1, "WM_LBUTTONDOWN reports the button held");
    check((events.buttons_down & 1) != 0, "WM_LBUTTONDOWN sets the button bit");

    PostMessageA(hwnd, WM_LBUTTONUP, 0, MAKELPARAM(40, 50));
    host_window_poll(window, &events);
    check(events.mouse_down == 0 && (events.buttons_down & 1) == 0, "WM_LBUTTONUP releases it");
#else
    Display *display = XOpenDisplay(NULL);
    Window xwindow = (Window)(uintptr_t)host_window_hwnd(window);
    if (display == NULL) {
        printf("  FAIL cannot open an X display\n");
        failures++;
        host_window_destroy(window);
        return;
    }
    test_x11_key(display, xwindow, 'A', 1);
    host_window_poll(window, &events);
    check(events.key_pressed['A'] == 1, "a KeyPress reports the key as pressed");
    check(events.key_down['A'] == 1, "a KeyPress holds the key down");

    host_window_poll(window, &events);
    check(events.key_pressed['A'] == 0 && events.key_down['A'] == 1,
          "a held key stops reporting a fresh press but stays down");

    test_x11_key(display, xwindow, 'A', 0);
    host_window_poll(window, &events);
    check(events.key_down['A'] == 0, "a KeyRelease releases the key");

    test_x11_mouse(display, xwindow, 40, 50, 0);
    host_window_poll(window, &events);
    check(events.mouse_x == 40 && events.mouse_y == 50, "a motion event reports the client position");

    test_x11_mouse(display, xwindow, 40, 50, 1);
    host_window_poll(window, &events);
    check(events.click == 1, "ButtonPress reports a click");
    check(events.mouse_down == 1, "ButtonPress reports the button held");
    check((events.buttons_down & 1) != 0, "ButtonPress sets the button bit");

    test_x11_mouse(display, xwindow, 40, 50, 2);
    host_window_poll(window, &events);
    check(events.mouse_down == 0 && (events.buttons_down & 1) == 0, "ButtonRelease releases it");
    XCloseDisplay(display);
#endif

    host_window_destroy(window);
}

/* ---- layer B: a fed input reaches a running script ---- */

static s2l_engine *open_fixture(const char *dir)
{
    s2l_engine_config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.fps = 30;
    cfg.project_dir = dir;
    cfg.fencing = 1;
    cfg.max_clones = 300;
    cfg.stage_width = 480;
    cfg.stage_height = 360;
    char err[512] = {0};
    s2l_engine *engine = s2l_engine_open(&cfg, err, sizeof(err));
    if (engine == NULL) {
        printf("  FAIL cannot open the fixture: %s\n", err);
        failures++;
    }
    return engine;
}

/* Steps until the fixture reports a marker, and returns the marker it saw
 * (NULL when the run failed some other way or never saw one). */
static const char *step_until_marker(s2l_engine *engine, const s2l_input *input, int frames,
                                     char *err, size_t errlen)
{
    for (int i = 0; i < frames; i++) {
        s2l_host_input(engine, input);
        if (s2l_engine_step(engine) < 0) {
            const char *e = s2l_engine_error(engine);
            if (e != NULL) {
                snprintf(err, errlen, "%s", e);
                return strstr(e, "SEEN-") != NULL ? "marker" : NULL;
            }
            return NULL;
        }
    }
    return NULL;
}

static void test_engine_input(const char *dir)
{
    printf("engine layer\n");
    char err[512] = {0};

    /* No input: the fixture must not see anything, which is what makes the
     * three positive checks below meaningful. */
    s2l_engine *engine = open_fixture(dir);
    if (engine == NULL) {
        return;
    }
    const char *marker = step_until_marker(engine, NULL, 10, err, sizeof(err));
    check(marker == NULL, "no input reaches the project before anything is fed");
    if (marker != NULL) {
        printf("       control saw %s\n", err);
    }
    s2l_engine_close(engine);

    /* A key. */
    engine = open_fixture(dir);
    if (engine == NULL) {
        return;
    }
    s2l_input in;
    memset(&in, 0, sizeof(in));
    in.keys_down = "space";
    marker = step_until_marker(engine, &in, 5, err, sizeof(err));
    check(marker != NULL && strstr(err, "SEEN-KEY") != NULL, "a key press reaches the project");
    if (marker != NULL && strstr(err, "SEEN-KEY") == NULL) {
        printf("       saw %s\n", err);
    }
    s2l_engine_close(engine);

    /* A held mouse button. */
    engine = open_fixture(dir);
    if (engine == NULL) {
        return;
    }
    memset(&in, 0, sizeof(in));
    in.mouse_down = 1;
    marker = step_until_marker(engine, &in, 5, err, sizeof(err));
    check(marker != NULL && strstr(err, "SEEN-MOUSE") != NULL,
          "a held mouse button reaches the project");
    if (marker != NULL && strstr(err, "SEEN-MOUSE") == NULL) {
        printf("       saw %s\n", err);
    }
    s2l_engine_close(engine);
}

/* ---- layer C: the held keys survive the trip to the engine's list ---- */

static void test_key_list(void)
{
    printf("key list layer\n");
    int down[256];
    char list[128];
    memset(down, 0, sizeof(down));
    down['A'] = 1;
    down[VK_SPACE] = 1;
    down[VK_LEFT] = 1;
    host_window_format_keys(down, list, sizeof(list));
    /* Virtual-key order: space (0x20), left arrow (0x25), A (0x41). */
    check(strcmp(list, "space\nleft arrow\na") == 0, "held keys become the engine key list");
    if (strcmp(list, "space\nleft arrow\na") != 0) {
        printf("       got \"%s\"\n", list);
    }

    memset(down, 0, sizeof(down));
    host_window_format_keys(down, list, sizeof(list));
    check(list[0] == '\0', "no held keys is an empty list");

    down['B'] = 1;
    host_window_format_keys(down, list, 6);
    check(strlen(list) < 6, "a short buffer truncates instead of overflowing");
}

/* ---- layer D: the mouse model the engine reads ---- */

static void test_mouse_model(void)
{
    printf("mouse model layer\n");
    tw_settings settings;
    tw_settings_defaults(&settings);
    tw_mouse mouse;
    tw_mouse_reset(&mouse);
    tw_mouse_set_position(&mouse, &settings, 200.0, 90.0);
    double before_y = tw_mouse_scratch_y(&mouse, &settings);
    tw_mouse_button(&mouse, &settings, 0, 1);
    check(tw_mouse_down(&mouse) != 0, "a pressed button reports down");
    check(tw_mouse_scratch_x(&mouse, &settings) != 0.0 ||
              tw_mouse_scratch_y(&mouse, &settings) != 0.0,
          "a moved cursor reports a non-centred position");
    check(tw_mouse_scratch_y(&mouse, &settings) == before_y,
          "a button event keeps the unlocked mouse y");
    tw_mouse_button(&mouse, &settings, 0, 0);
    check(tw_mouse_down(&mouse) == 0, "a released button reports up");
    check(tw_mouse_scratch_y(&mouse, &settings) == before_y,
          "a release keeps the unlocked mouse y");
}

/* ---- injector mode: send a real key/mouse event to a running host ----
 *
 * `test_input inject key <vk> [hold_ms]` and
 * `test_input inject mouse <x> <y> [down|up|click]`
 * find the host's window by class (it may be created with --hidden, so nothing
 * appears on screen) and send the event a real keyboard or mouse would.
 * `--pid N` narrows the search to one host process so a test never posts into
 * an unrelated window with the same class. The lookup retries for a few
 * seconds so it can race a launch. */

#if defined(_WIN32)
typedef HWND host_handle;
#else
typedef struct host_handle {
    Display *display;
    Window window;
} host_handle;
#endif

#if defined(_WIN32)
typedef struct {
    const char *class_name;
    DWORD pid;
    HWND hwnd;
} find_window_ctx;

static BOOL CALLBACK find_window_proc(HWND hwnd, LPARAM lparam)
{
    find_window_ctx *ctx = (find_window_ctx *)lparam;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != ctx->pid) {
        return TRUE;
    }
    char name[128];
    if (GetClassNameA(hwnd, name, (int)sizeof(name)) == 0) {
        return TRUE;
    }
    if (strcmp(name, ctx->class_name) == 0) {
        ctx->hwnd = hwnd;
        return FALSE;
    }
    return TRUE;
}

static host_handle find_host_window(unsigned long pid, int timeout_ms)
{
    const char *class_name = host_window_class_name();
    int waited = 0;
    for (;;) {
        HWND hwnd = NULL;
        if (pid != 0) {
            find_window_ctx ctx;
            ctx.class_name = class_name;
            ctx.pid = (DWORD)pid;
            ctx.hwnd = NULL;
            EnumWindows(find_window_proc, (LPARAM)&ctx);
            hwnd = ctx.hwnd;
        } else {
            hwnd = FindWindowA(class_name, NULL);
        }
        if (hwnd != NULL) {
            return hwnd;
        }
        if (waited >= timeout_ms) {
            return NULL;
        }
        Sleep(25);
        waited += 25;
    }
}

static int send_key_event(host_handle hwnd, int vk, int down)
{
    PostMessageA(hwnd, down ? WM_KEYDOWN : WM_KEYUP, (WPARAM)vk, 0);
    return 0;
}

/* action: 0 motion, 1 down, 2 up, 3 click */
static int send_mouse_event(host_handle hwnd, int x, int y, int action)
{
    PostMessageA(hwnd, WM_MOUSEMOVE, 0, MAKELPARAM(x, y));
    if (action == 1) {
        Sleep(60);
        PostMessageA(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(x, y));
    } else if (action == 2) {
        PostMessageA(hwnd, WM_LBUTTONUP, 0, MAKELPARAM(x, y));
    } else if (action == 3) {
        PostMessageA(hwnd, WM_LBUTTONDOWN, MK_LBUTTON, MAKELPARAM(x, y));
        Sleep(60);
        PostMessageA(hwnd, WM_LBUTTONUP, 0, MAKELPARAM(x, y));
    }
    return 0;
}
#else
static host_handle find_host_window(unsigned long pid, int timeout_ms)
{
    host_handle handle;
    handle.display = XOpenDisplay(NULL);
    handle.window = None;
    if (handle.display == NULL) {
        return handle;
    }
    handle.window =
        test_x11_find_host(handle.display, host_window_class_name(), pid, timeout_ms);
    return handle;
}

static int send_key_event(host_handle handle, int vk, int down)
{
    return test_x11_key(handle.display, handle.window, vk, down);
}

/* action: 0 motion, 1 down, 2 up, 3 click */
static int send_mouse_event(host_handle handle, int x, int y, int action)
{
    test_x11_mouse(handle.display, handle.window, x, y, 0);
    if (action == 1) {
        host_sleep_ms(60);
        test_x11_mouse(handle.display, handle.window, x, y, 1);
    } else if (action == 2) {
        test_x11_mouse(handle.display, handle.window, x, y, 2);
    } else if (action == 3) {
        test_x11_mouse(handle.display, handle.window, x, y, 1);
        host_sleep_ms(60);
        test_x11_mouse(handle.display, handle.window, x, y, 2);
    }
    return 0;
}
#endif

static int inject(int argc, char **argv)
{
    unsigned long pid = 0;
    const char *args[8];
    int count = 0;
    for (int i = 2; i < argc && count < 8; i++) {
        if (strcmp(argv[i], "--pid") == 0 && i + 1 < argc) {
            pid = strtoul(argv[++i], NULL, 10);
            continue;
        }
        args[count++] = argv[i];
    }
    if (count < 2) {
        fprintf(stderr,
                "usage: test_input inject key <vk> [hold_ms] [--pid N] | "
                "inject keydown <vk> [--pid N] | inject keyup <vk> [--pid N] | "
                "inject mouse <x> <y> [down|up|click] [--pid N]\n");
        return 2;
    }
    host_handle hwnd = find_host_window(pid, 5000);
#if defined(_WIN32)
    int found = hwnd != NULL;
#else
    int found = hwnd.display != NULL && hwnd.window != None;
#endif
    if (!found) {
        if (pid != 0) {
            fprintf(stderr, "inject: no host window found (class %s, pid %lu)\n",
                    host_window_class_name(), (unsigned long)pid);
        } else {
            fprintf(stderr, "inject: no host window found (class %s)\n", host_window_class_name());
        }
        return 1;
    }
    if (strcmp(args[0], "key") == 0) {
        int vk = atoi(args[1]);
        int hold_ms = count > 2 ? atoi(args[2]) : 120;
        if (hold_ms < 0) {
            hold_ms = 0;
        }
        send_key_event(hwnd, vk, 1);
#if defined(_WIN32)
        Sleep((DWORD)hold_ms);
#else
        host_sleep_ms(hold_ms);
#endif
        send_key_event(hwnd, vk, 0);
        printf("inject: posted key %d\n", vk);
        return 0;
    }
    if (strcmp(args[0], "keydown") == 0 || strcmp(args[0], "keyup") == 0) {
        int vk = atoi(args[1]);
        if (strcmp(args[0], "keydown") == 0) {
            send_key_event(hwnd, vk, 1);
            printf("inject: posted keydown %d\n", vk);
        } else {
            send_key_event(hwnd, vk, 0);
            printf("inject: posted keyup %d\n", vk);
        }
        return 0;
    }
    if (strcmp(args[0], "mouse") == 0) {
        int x = atoi(args[1]);
        int y = count > 2 ? atoi(args[2]) : 0;
        const char *action = count > 3 ? args[3] : "";
        int down = strcmp(action, "down") == 0;
        int up = strcmp(action, "up") == 0;
        int click = strcmp(action, "click") == 0;
        if (action[0] != '\0' && !down && !up && !click) {
            fprintf(stderr, "inject: unknown mouse action %s\n", action);
            return 2;
        }
        send_mouse_event(hwnd, x, y, down ? 1 : up ? 2 : click ? 3 : 0);
        if (action[0] != '\0') {
            printf("inject: posted mouse %d,%d %s\n", x, y, action);
        } else {
            printf("inject: posted mouse %d,%d\n", x, y);
        }
        return 0;
    }
    fprintf(stderr, "inject: unknown target %s\n", args[0]);
    return 2;
}

/* `test_input resize <w> <h>`: resize a running host's window the way a drag
 * of its border would, so the resize/rerender path can be tested without
 * touching the desktop (pair it with --parked). */
static int resize_window(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: test_input resize <client-width> <client-height>\n");
        return 2;
    }
    int w = atoi(argv[2]);
    int h = atoi(argv[3]);
#if defined(_WIN32)
    HWND hwnd = FindWindowA(host_window_class_name(), NULL);
    if (hwnd == NULL) {
        fprintf(stderr, "resize: no host window found\n");
        return 1;
    }
    RECT rect;
    GetWindowRect(hwnd, &rect);
    RECT client;
    GetClientRect(hwnd, &client);
    int frame_w = (rect.right - rect.left) - (client.right - client.left);
    int frame_h = (rect.bottom - rect.top) - (client.bottom - client.top);
    SetWindowPos(hwnd, NULL, rect.left, rect.top, w + frame_w, h + frame_h,
                 SWP_NOZORDER | SWP_NOACTIVATE);
#else
    host_handle handle = find_host_window(0, 0);
    if (handle.display == NULL || handle.window == None) {
        fprintf(stderr, "resize: no host window found\n");
        return 1;
    }
    XResizeWindow(handle.display, handle.window, (unsigned)w, (unsigned)h);
    XFlush(handle.display);
#endif
    printf("resize: %dx%d client\n", w, h);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc >= 3 && strcmp(argv[1], "inject") == 0) {
        return inject(argc, argv);
    }
    if (argc >= 3 && strcmp(argv[1], "resize") == 0) {
        return resize_window(argc, argv);
    }
    if (argc < 2) {
        fprintf(stderr, "usage: test_input <fixture-dir> | test_input inject ...\n");
        return 2;
    }
    test_window_events();
    test_key_list();
    test_mouse_model();
    test_engine_input(argv[1]);
    if (failures != 0) {
        printf("input: %d failure(s)\n", failures);
        return 1;
    }
    printf("input: window messages and engine inputs both reach the project\n");
    return 0;
}

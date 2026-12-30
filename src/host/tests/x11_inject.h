#ifndef X11_INJECT_H
#define X11_INJECT_H

/* Test helpers that deliver synthetic X11 input to a host window and find a
 * running host's window by WM_CLASS / _NET_WM_PID. Windows tests use Win32
 * messages directly instead and never include this. */

#if !defined(_WIN32)

#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <stdint.h>
#include <string.h>

#include "host_keys.h"
#include "host_posix.h"

static KeySym test_vk_to_keysym(int vk)
{
    if (vk >= 'A' && vk <= 'Z') {
        return XK_a + (vk - 'A');
    }
    if (vk >= '0' && vk <= '9') {
        return XK_0 + (vk - '0');
    }
    if (vk >= VK_F1 && vk <= VK_F12) {
        return XK_F1 + (vk - VK_F1);
    }
    switch (vk) {
    case VK_SPACE: return XK_space;
    case VK_RETURN: return XK_Return;
    case VK_ESCAPE: return XK_Escape;
    case VK_BACK: return XK_BackSpace;
    case VK_TAB: return XK_Tab;
    case VK_DELETE: return XK_Delete;
    case VK_INSERT: return XK_Insert;
    case VK_HOME: return XK_Home;
    case VK_END: return XK_End;
    case VK_PRIOR: return XK_Page_Up;
    case VK_NEXT: return XK_Page_Down;
    case VK_LEFT: return XK_Left;
    case VK_RIGHT: return XK_Right;
    case VK_UP: return XK_Up;
    case VK_DOWN: return XK_Down;
    case VK_SHIFT:
    case VK_LSHIFT: return XK_Shift_L;
    case VK_RSHIFT: return XK_Shift_R;
    case VK_CONTROL:
    case VK_LCONTROL: return XK_Control_L;
    case VK_RCONTROL: return XK_Control_R;
    case VK_MENU:
    case VK_LMENU: return XK_Alt_L;
    case VK_RMENU: return XK_Alt_R;
    case VK_OEM_MINUS: return XK_minus;
    case VK_OEM_PLUS: return XK_equal;
    case VK_OEM_4: return XK_bracketleft;
    case VK_OEM_6: return XK_bracketright;
    case VK_OEM_5: return XK_backslash;
    case VK_OEM_1: return XK_semicolon;
    case VK_OEM_7: return XK_apostrophe;
    case VK_OEM_COMMA: return XK_comma;
    case VK_OEM_PERIOD: return XK_period;
    case VK_OEM_2: return XK_slash;
    case VK_OEM_3: return XK_grave;
    default: break;
    }
    return NoSymbol;
}

/* A project can exit between the press and the release (the input gate stops
 * on the first key), destroying the host window while the injector still has
 * a release to send. Xlib's default handler aborts the injector on BadWindow;
 * ignore errors around the send so a delivered key is not reported as a
 * failed injection. */
static int test_x11_ignore_error(Display *display, XErrorEvent *event)
{
    (void)display;
    (void)event;
    return 0;
}

/* Send a key press or release with the keysym a real keyboard would produce
 * for that virtual-key code. Returns 0 on success. */
static int test_x11_key(Display *display, Window window, int vk, int down)
{
    KeySym sym = test_vk_to_keysym(vk);
    if (sym == NoSymbol) {
        return -1;
    }
    KeyCode code = XKeysymToKeycode(display, sym);
    if (code == 0) {
        return -1;
    }
    XKeyEvent event;
    memset(&event, 0, sizeof(event));
    event.type = down ? KeyPress : KeyRelease;
    event.display = display;
    event.window = window;
    event.root = DefaultRootWindow(display);
    event.subwindow = None;
    event.time = CurrentTime;
    event.x = 1;
    event.y = 1;
    event.x_root = 1;
    event.y_root = 1;
    event.same_screen = True;
    event.keycode = code;
    event.state = 0;
    XErrorHandler previous = XSetErrorHandler(test_x11_ignore_error);
    XSendEvent(display, window, True, down ? KeyPressMask : KeyReleaseMask, (XEvent *)&event);
    /* XSendEvent is asynchronous: the first round trip makes the server
     * process the request, the second lets it flush the event to the target
     * connection before the caller polls it. */
    XSync(display, False);
    XSync(display, False);
    XSetErrorHandler(previous);
    return 0;
}

/* action: 0 motion, 1 button press, 2 button release. */
static int test_x11_mouse(Display *display, Window window, int x, int y, int action)
{
    XErrorHandler previous = XSetErrorHandler(test_x11_ignore_error);
    if (action == 0) {
        XMotionEvent event;
        memset(&event, 0, sizeof(event));
        event.type = MotionNotify;
        event.display = display;
        event.window = window;
        event.root = DefaultRootWindow(display);
        event.subwindow = None;
        event.time = CurrentTime;
        event.x = x;
        event.y = y;
        event.x_root = x;
        event.y_root = y;
        event.same_screen = True;
        XSendEvent(display, window, True, PointerMotionMask, (XEvent *)&event);
    } else {
        XButtonEvent event;
        memset(&event, 0, sizeof(event));
        event.type = action == 1 ? ButtonPress : ButtonRelease;
        event.display = display;
        event.window = window;
        event.root = DefaultRootWindow(display);
        event.subwindow = None;
        event.time = CurrentTime;
        event.x = x;
        event.y = y;
        event.x_root = x;
        event.y_root = y;
        event.same_screen = True;
        event.button = Button1;
        event.state = action == 1 ? Button1Mask : 0;
        XSendEvent(display, window, True, action == 1 ? ButtonPressMask : ButtonReleaseMask,
                   (XEvent *)&event);
    }
    /* XSendEvent is asynchronous: round-trip so the event has reached the
     * target connection before the caller polls it. */
    XSync(display, False);
    XSync(display, False);
    XSetErrorHandler(previous);
    return 0;
}

static int test_x11_window_matches(Display *display, Window window, const char *class_name,
                                   unsigned long want_pid)
{
    XClassHint hint;
    memset(&hint, 0, sizeof(hint));
    int is_host = 0;
    if (XGetClassHint(display, window, &hint) != 0) {
        if (hint.res_class != NULL && strcmp(hint.res_class, class_name) == 0) {
            is_host = 1;
        }
        if (hint.res_name != NULL) {
            XFree(hint.res_name);
        }
        if (hint.res_class != NULL) {
            XFree(hint.res_class);
        }
    }
    if (!is_host) {
        return 0;
    }
    if (want_pid == 0) {
        return 1;
    }
    Atom net_pid = XInternAtom(display, "_NET_WM_PID", True);
    if (net_pid == None) {
        return 0;
    }
    Atom actual = None;
    int format = 0;
    unsigned long count = 0;
    unsigned long remaining = 0;
    unsigned char *data = NULL;
    unsigned long pid = 0;
    if (XGetWindowProperty(display, window, net_pid, 0, 1, False, XA_CARDINAL, &actual, &format,
                           &count, &remaining, &data) == Success &&
        data != NULL) {
        if (format == 32 && count >= 1) {
            pid = *(unsigned long *)data;
        }
        XFree(data);
    }
    return pid == want_pid;
}

static Window test_x11_search(Display *display, Window parent, const char *class_name,
                              unsigned long want_pid)
{
    Window root = 0;
    Window parent_return = 0;
    Window *children = NULL;
    unsigned int count = 0;
    if (XQueryTree(display, parent, &root, &parent_return, &children, &count) == 0) {
        return None;
    }
    Window found = None;
    for (unsigned int i = 0; i < count && found == None; i++) {
        if (test_x11_window_matches(display, children[i], class_name, want_pid)) {
            found = children[i];
        } else {
            found = test_x11_search(display, children[i], class_name, want_pid);
        }
    }
    if (children != NULL) {
        XFree(children);
    }
    return found;
}

static Window test_x11_find_host(Display *display, const char *class_name, unsigned long pid,
                                 int timeout_ms)
{
    int waited = 0;
    for (;;) {
        Window found = test_x11_search(display, DefaultRootWindow(display), class_name, pid);
        if (found != None) {
            return found;
        }
        if (waited >= timeout_ms) {
            return None;
        }
        host_sleep_ms(25);
        waited += 25;
    }
}

#endif

#endif

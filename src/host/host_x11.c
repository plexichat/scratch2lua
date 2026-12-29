#include "host_win32.h"

#include <X11/XKBlib.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_keys.h"
#include "host_posix.h"

/* X11 window, presentation and input for the Linux host. The interface is
 * host_win32.h: the rest of the host drives a window through it and never sees
 * Xlib. A hidden window is created but never mapped, so it still receives
 * events sent to it directly without appearing on the desktop. */

struct host_window {
    Display *display;
    Window window;
    int screen;
    int depth;
    Visual *visual;
    GC gc;
    Pixmap backbuffer;
    XImage *image;
    uint8_t *bits;            /* RGBA shadow of the last presented frame */
    int width;
    int height;
    int quit;
    int key_down[256];
    int key_pressed[256];
    int mouse_down;
    int click;
    int mouse_x;
    int mouse_y;
    int resized;
    int buttons_down;
    int buttons_changed;
    char text[64];
    int text_len;
    host_window_mouse_hook mouse_hook;
    void *mouse_hook_user;
    double paint_ms;
    long paint_count;
    int paint_enabled;
    int visible;
    int focused;
    int r_shift, g_shift, b_shift;
    unsigned long r_max, g_max, b_max;
    int keycode_vk[256];
    Atom wm_delete;
};

static const char *WINDOW_CLASS = "Scratch2LuaHostWindow";

static unsigned mask_shift(unsigned long mask)
{
    unsigned shift = 0;
    if (mask == 0) {
        return 0;
    }
    while ((mask & 1UL) == 0) {
        mask >>= 1;
        shift++;
    }
    return shift;
}

static unsigned long mask_max(unsigned long mask)
{
    return mask >> mask_shift(mask);
}

static int keysym_to_vk(KeySym sym)
{
    if (sym >= XK_a && sym <= XK_z) {
        return (int)('A' + (sym - XK_a));
    }
    if (sym >= XK_A && sym <= XK_Z) {
        return (int)sym;
    }
    if (sym >= XK_0 && sym <= XK_9) {
        return (int)sym;
    }
    if (sym >= XK_KP_0 && sym <= XK_KP_9) {
        return (int)('0' + (sym - XK_KP_0));
    }
    if (sym >= XK_F1 && sym <= XK_F12) {
        return VK_F1 + (int)(sym - XK_F1);
    }
    switch (sym) {
    case XK_space: return VK_SPACE;
    case XK_Return:
    case XK_KP_Enter: return VK_RETURN;
    case XK_Escape: return VK_ESCAPE;
    case XK_BackSpace: return VK_BACK;
    case XK_Tab:
    case XK_ISO_Left_Tab: return VK_TAB;
    case XK_Delete: return VK_DELETE;
    case XK_Insert: return VK_INSERT;
    case XK_Home: return VK_HOME;
    case XK_End: return VK_END;
    case XK_Page_Up:
    case XK_KP_Page_Up: return VK_PRIOR;
    case XK_Page_Down:
    case XK_KP_Page_Down: return VK_NEXT;
    case XK_Left:
    case XK_KP_Left: return VK_LEFT;
    case XK_Right:
    case XK_KP_Right: return VK_RIGHT;
    case XK_Up:
    case XK_KP_Up: return VK_UP;
    case XK_Down:
    case XK_KP_Down: return VK_DOWN;
    case XK_Shift_L:
    case XK_Shift_R: return VK_SHIFT;
    case XK_Control_L: return VK_LCONTROL;
    case XK_Control_R: return VK_RCONTROL;
    case XK_Alt_L:
    case XK_Meta_L: return VK_LMENU;
    case XK_Alt_R:
    case XK_Meta_R: return VK_RMENU;
    case XK_minus: return VK_OEM_MINUS;
    case XK_equal: return VK_OEM_PLUS;
    case XK_bracketleft: return VK_OEM_4;
    case XK_bracketright: return VK_OEM_6;
    case XK_backslash: return VK_OEM_5;
    case XK_semicolon: return VK_OEM_1;
    case XK_apostrophe: return VK_OEM_7;
    case XK_comma: return VK_OEM_COMMA;
    case XK_period: return VK_OEM_PERIOD;
    case XK_slash: return VK_OEM_2;
    case XK_grave: return VK_OEM_3;
    default: break;
    }
    return 0;
}

static int create_buffers(host_window *window, int width, int height)
{
    if (width <= 0 || height <= 0) {
        return -1;
    }
    if (window->width == width && window->height == height && window->image != NULL) {
        return 0;
    }
    if (window->image != NULL) {
        XDestroyImage(window->image);
        window->image = NULL;
    }
    if (window->backbuffer != None) {
        XFreePixmap(window->display, window->backbuffer);
        window->backbuffer = None;
    }
    free(window->bits);
    window->bits = NULL;
    window->width = 0;
    window->height = 0;
    /* ZPixmap scanlines are padded to 32 bits, so a 24-bit TrueColor image is
     * still 32 bits per pixel; XCreateImage rejects a 3-byte stride. */
    int bytes_per_pixel = window->depth <= 8 ? 1 : window->depth <= 16 ? 2 : 4;
    int bpl = width * bytes_per_pixel;
    uint8_t *data = (uint8_t *)calloc((size_t)bpl, (size_t)height);
    window->bits = (uint8_t *)calloc((size_t)width * (size_t)height, 4);
    if (data == NULL || window->bits == NULL) {
        free(data);
        free(window->bits);
        window->bits = NULL;
        return -1;
    }
    window->image = XCreateImage(window->display, window->visual, (unsigned)window->depth, ZPixmap,
                                 0, (char *)data, (unsigned)width, (unsigned)height, 32, bpl);
    if (window->image == NULL) {
        free(data);
        free(window->bits);
        window->bits = NULL;
        return -1;
    }
    window->backbuffer = XCreatePixmap(window->display, window->window, (unsigned)width,
                                       (unsigned)height, (unsigned)window->depth);
    if (window->backbuffer == None) {
        XDestroyImage(window->image);
        window->image = NULL;
        free(window->bits);
        window->bits = NULL;
        return -1;
    }
    window->width = width;
    window->height = height;
    return 0;
}

static void blit_window(host_window *window)
{
    if (window == NULL || window->image == NULL || window->bits == NULL || !window->visible) {
        return;
    }
    int w = window->width;
    int h = window->height;
    int bpp = window->image->bits_per_pixel / 8;
    int bpl = window->image->bytes_per_line;
    uint8_t *img = (uint8_t *)window->image->data;
    int fast = 0;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    fast = bpp == 4 && window->r_shift == 16 && window->g_shift == 8 && window->b_shift == 0 &&
           window->r_max == 255 && window->g_max == 255 && window->b_max == 255;
#endif
    double start = host_seconds();
    for (int y = 0; y < h; y++) {
        const uint8_t *src = window->bits + (size_t)y * (size_t)w * 4;
        uint8_t *dst = img + (size_t)y * (size_t)bpl;
        if (fast) {
            for (int x = 0; x < w; x++) {
                dst[0] = src[2];
                dst[1] = src[1];
                dst[2] = src[0];
                dst[3] = 0;
                src += 4;
                dst += 4;
            }
        } else {
            for (int x = 0; x < w; x++) {
                unsigned long px =
                    (((unsigned long)src[0] * window->r_max / 255) << window->r_shift) |
                    (((unsigned long)src[1] * window->g_max / 255) << window->g_shift) |
                    (((unsigned long)src[2] * window->b_max / 255) << window->b_shift);
                for (int b = 0; b < bpp && b < 8; b++) {
                    dst[b] = (uint8_t)((px >> (8 * b)) & 0xFF);
                }
                src += 4;
                dst += bpp;
            }
        }
    }
    XPutImage(window->display, window->backbuffer, window->gc, window->image, 0, 0, 0, 0,
              (unsigned)w, (unsigned)h);
    XCopyArea(window->display, window->backbuffer, window->window, window->gc, 0, 0, (unsigned)w,
              (unsigned)h, 0, 0);
    XFlush(window->display);
    window->paint_ms += (host_seconds() - start) * 1000.0;
    window->paint_count++;
}

static host_window *window_create(const char *title, int client_width, int client_height,
                                  int visible, char *err, size_t errlen)
{
    host_window *window = (host_window *)calloc(1, sizeof(host_window));
    if (window == NULL) {
        snprintf(err, errlen, "out of memory");
        return NULL;
    }
    window->display = XOpenDisplay(NULL);
    if (window->display == NULL) {
        const char *name = getenv("DISPLAY");
        snprintf(err, errlen, "cannot open an X display (DISPLAY=%s)", name != NULL ? name : "");
        free(window);
        return NULL;
    }
    window->screen = DefaultScreen(window->display);
    window->visual = DefaultVisual(window->display, window->screen);
    window->depth = DefaultDepth(window->display, window->screen);
    if (window->visual->class != TrueColor) {
        snprintf(err, errlen, "unsupported X visual class %d", (int)window->visual->class);
        XCloseDisplay(window->display);
        free(window);
        return NULL;
    }
    window->r_shift = (int)mask_shift(window->visual->red_mask);
    window->g_shift = (int)mask_shift(window->visual->green_mask);
    window->b_shift = (int)mask_shift(window->visual->blue_mask);
    window->r_max = mask_max(window->visual->red_mask);
    window->g_max = mask_max(window->visual->green_mask);
    window->b_max = mask_max(window->visual->blue_mask);
    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.background_pixel = BlackPixel(window->display, window->screen);
    attrs.border_pixel = 0;
    attrs.event_mask = ExposureMask | StructureNotifyMask | KeyPressMask | KeyReleaseMask |
                       ButtonPressMask | ButtonReleaseMask | PointerMotionMask | FocusChangeMask;
    window->window = XCreateWindow(window->display, RootWindow(window->display, window->screen),
                                   0, 0, (unsigned)client_width, (unsigned)client_height, 0,
                                   window->depth, InputOutput, window->visual,
                                   CWBackPixel | CWBorderPixel | CWEventMask, &attrs);
    if (window->window == 0) {
        snprintf(err, errlen, "cannot create the X window");
        XCloseDisplay(window->display);
        free(window);
        return NULL;
    }
    window->gc = XCreateGC(window->display, window->window, 0, NULL);
    XStoreName(window->display, window->window, title);
    XClassHint hint;
    hint.res_name = (char *)"scratch2lua-host";
    hint.res_class = (char *)WINDOW_CLASS;
    XSetClassHint(window->display, window->window, &hint);
    window->wm_delete = XInternAtom(window->display, "WM_DELETE_WINDOW", False);
    XSetWMProtocols(window->display, window->window, &window->wm_delete, 1);
    Atom net_pid = XInternAtom(window->display, "_NET_WM_PID", False);
    unsigned long pid = host_pid();
    XChangeProperty(window->display, window->window, net_pid, XA_CARDINAL, 32, PropModeReplace,
                    (unsigned char *)&pid, 1);
    Bool supported = False;
    XkbSetDetectableAutoRepeat(window->display, True, &supported);
    for (int kc = 8; kc < 256; kc++) {
        window->keycode_vk[kc] =
            keysym_to_vk(XkbKeycodeToKeysym(window->display, (KeyCode)kc, 0, 0));
    }
    window->paint_enabled = 1;
    window->visible = visible;
    if (create_buffers(window, client_width, client_height) != 0) {
        snprintf(err, errlen, "cannot create the window back buffer");
        XDestroyWindow(window->display, window->window);
        XCloseDisplay(window->display);
        free(window);
        return NULL;
    }
    if (visible) {
        XMapWindow(window->display, window->window);
        XSetInputFocus(window->display, window->window, RevertToParent, CurrentTime);
        XRaiseWindow(window->display, window->window);
    }
    XFlush(window->display);
    return window;
}

host_window *host_window_create(const char *title, int client_width, int client_height, char *err,
                                size_t errlen)
{
    return window_create(title, client_width, client_height, 1, err, errlen);
}

host_window *host_window_create_hidden(int client_width, int client_height, char *err,
                                       size_t errlen)
{
    return window_create("scratch2lua host", client_width, client_height, 0, err, errlen);
}

void host_window_destroy(host_window *window)
{
    if (window == NULL) {
        return;
    }
    if (window->display != NULL) {
        if (window->image != NULL) {
            XDestroyImage(window->image);
            window->image = NULL;
        }
        if (window->backbuffer != None) {
            XFreePixmap(window->display, window->backbuffer);
            window->backbuffer = None;
        }
        if (window->gc != NULL) {
            XFreeGC(window->display, window->gc);
            window->gc = NULL;
        }
        if (window->window != 0) {
            XDestroyWindow(window->display, window->window);
            window->window = 0;
        }
        XCloseDisplay(window->display);
        window->display = NULL;
    }
    free(window->bits);
    free(window);
}

int host_window_poll(host_window *window, host_window_events *events)
{
    memset(events, 0, sizeof(*events));
    if (window == NULL || window->display == NULL) {
        events->quit = 1;
        return 1;
    }
    while (XPending(window->display) > 0) {
        XEvent ev;
        XNextEvent(window->display, &ev);
        switch (ev.type) {
        case ClientMessage:
            if ((Atom)ev.xclient.data.l[0] == window->wm_delete) {
                window->quit = 1;
            }
            break;
        case DestroyNotify:
            if (ev.xdestroywindow.window == window->window) {
                window->quit = 1;
            }
            break;
        case ConfigureNotify:
            if (ev.xconfigure.window == window->window) {
                int w = ev.xconfigure.width;
                int h = ev.xconfigure.height;
                if (w > 0 && h > 0 && (w != window->width || h != window->height)) {
                    if (create_buffers(window, w, h) == 0) {
                        window->resized = 1;
                    }
                }
            }
            break;
        case Expose:
            if (ev.xexpose.window == window->window && ev.xexpose.count == 0) {
                blit_window(window);
            }
            break;
        case KeyPress: {
            unsigned keycode = ev.xkey.keycode;
            int vk = keycode < 256 ? window->keycode_vk[keycode] : 0;
            if (vk > 0 && vk < 256) {
                if (!window->key_down[vk]) {
                    window->key_pressed[vk] = 1;
                }
                window->key_down[vk] = 1;
            }
            /* XLookupString reads the display from the event; a synthetic
             * event sent by another connection carries its own pointer, so
             * translate through this window's connection. */
            XKeyEvent key = ev.xkey;
            key.display = window->display;
            char buf[16];
            KeySym ks = NoSymbol;
            int n = XLookupString(&key, buf, (int)sizeof(buf), &ks, NULL);
            for (int i = 0; i < n; i++) {
                unsigned char ch = (unsigned char)buf[i];
                if (((ch >= 32 && ch <= 126) || ch == 8 || ch == 13) &&
                    window->text_len < (int)sizeof(window->text) - 1) {
                    window->text[window->text_len++] = (char)ch;
                    window->text[window->text_len] = '\0';
                }
            }
            break;
        }
        case KeyRelease: {
            unsigned keycode = ev.xkey.keycode;
            int vk = keycode < 256 ? window->keycode_vk[keycode] : 0;
            if (vk > 0 && vk < 256) {
                window->key_down[vk] = 0;
            }
            break;
        }
        case MotionNotify:
            window->mouse_x = ev.xmotion.x;
            window->mouse_y = ev.xmotion.y;
            if (window->mouse_hook != NULL) {
                window->mouse_hook(window->mouse_hook_user, window->mouse_x, window->mouse_y);
            }
            break;
        case ButtonPress: {
            unsigned button = ev.xbutton.button;
            window->mouse_x = ev.xbutton.x;
            window->mouse_y = ev.xbutton.y;
            if (button == Button1) {
                window->mouse_down = 1;
                window->click = 1;
                window->buttons_down |= 1;
                window->buttons_changed |= 1;
            } else if (button == Button2) {
                window->buttons_down |= 2;
                window->buttons_changed |= 2;
            } else if (button == Button3) {
                window->buttons_down |= 4;
                window->buttons_changed |= 4;
            }
            break;
        }
        case ButtonRelease: {
            unsigned button = ev.xbutton.button;
            if (button == Button1) {
                window->mouse_down = 0;
                window->buttons_down &= ~1;
                window->buttons_changed |= 1;
            } else if (button == Button2) {
                window->buttons_down &= ~2;
                window->buttons_changed |= 2;
            } else if (button == Button3) {
                window->buttons_down &= ~4;
                window->buttons_changed |= 4;
            }
            break;
        }
        case FocusIn:
            if (ev.xfocus.window == window->window) {
                window->focused = 1;
            }
            break;
        case FocusOut:
            if (ev.xfocus.window == window->window) {
                window->focused = 0;
            }
            break;
        default:
            break;
        }
    }
    events->quit = window->quit;
    memcpy(events->key_down, window->key_down, sizeof(events->key_down));
    memcpy(events->key_pressed, window->key_pressed, sizeof(events->key_pressed));
    memset(window->key_pressed, 0, sizeof(window->key_pressed));
    events->mouse_down = window->mouse_down;
    events->click = window->click;
    window->click = 0;
    events->mouse_x = window->mouse_x;
    events->mouse_y = window->mouse_y;
    events->resized = window->resized;
    window->resized = 0;
    events->buttons_down = window->buttons_down;
    events->buttons_changed = window->buttons_changed;
    window->buttons_changed = 0;
    events->text_len = window->text_len;
    if (window->text_len > 0) {
        memcpy(events->text, window->text, (size_t)window->text_len);
    }
    events->text[events->text_len] = '\0';
    window->text_len = 0;
    window->text[0] = '\0';
    return window->quit ? 1 : 0;
}

void host_window_set_paint_enabled(host_window *window, int enabled)
{
    if (window != NULL) {
        window->paint_enabled = enabled != 0;
    }
}

void host_window_present(host_window *window, const uint8_t *rgba, int width, int height)
{
    if (window == NULL || rgba == NULL) {
        return;
    }
    window->paint_enabled = 1;
    if (width != window->width || height != window->height) {
        if (create_buffers(window, width, height) != 0) {
            return;
        }
    }
    memcpy(window->bits, rgba, (size_t)width * (size_t)height * 4);
    blit_window(window);
}

void host_window_flush(host_window *window)
{
    if (window != NULL && window->display != NULL) {
        XFlush(window->display);
    }
}

uint8_t *host_window_bits(host_window *window)
{
    return window != NULL ? window->bits : NULL;
}

void host_window_resize(host_window *window, int client_width, int client_height)
{
    if (window == NULL || window->display == NULL || client_width <= 0 || client_height <= 0) {
        return;
    }
    if (client_width == window->width && client_height == window->height) {
        return;
    }
    XResizeWindow(window->display, window->window, (unsigned)client_width, (unsigned)client_height);
    if (create_buffers(window, client_width, client_height) == 0) {
        window->resized = 1;
    }
    XFlush(window->display);
}

int host_window_width(const host_window *window)
{
    return window != NULL ? window->width : 0;
}

int host_window_height(const host_window *window)
{
    return window != NULL ? window->height : 0;
}

void *host_window_hwnd(const host_window *window)
{
    return window != NULL ? (void *)(uintptr_t)window->window : NULL;
}

void *host_window_display(const host_window *window)
{
    return window != NULL ? (void *)window->display : NULL;
}

void *host_window_lock_handle(const host_window *window)
{
    return (void *)window;
}

int host_window_has_focus(const host_window *window)
{
    return window != NULL && window->focused;
}

void host_window_screen_size(int *width, int *height)
{
    Display *display = XOpenDisplay(NULL);
    if (display == NULL) {
        if (width != NULL) {
            *width = 1920;
        }
        if (height != NULL) {
            *height = 1080;
        }
        return;
    }
    int screen = DefaultScreen(display);
    if (width != NULL) {
        *width = DisplayWidth(display, screen);
    }
    if (height != NULL) {
        *height = DisplayHeight(display, screen);
    }
    XCloseDisplay(display);
}

void host_window_set_mouse_hook(host_window *window, host_window_mouse_hook hook, void *user)
{
    if (window == NULL) {
        return;
    }
    window->mouse_hook = hook;
    window->mouse_hook_user = user;
}

double host_window_seconds(void)
{
    return host_seconds();
}

const char *host_window_key_name(int vk)
{
    static char buffer[32];
    switch (vk) {
    case VK_SPACE: return "space";
    case VK_LEFT: return "left arrow";
    case VK_RIGHT: return "right arrow";
    case VK_UP: return "up arrow";
    case VK_DOWN: return "down arrow";
    case VK_RETURN: return "enter";
    case VK_ESCAPE: return "escape";
    case VK_BACK: return "backspace";
    case VK_TAB: return "tab";
    case VK_SHIFT:
    case VK_LSHIFT:
    case VK_RSHIFT: return "shift";
    case VK_CONTROL:
    case VK_LCONTROL:
    case VK_RCONTROL: return "control";
    case VK_MENU:
    case VK_LMENU:
    case VK_RMENU: return "alt";
    case VK_DELETE: return "delete";
    case VK_INSERT: return "insert";
    case VK_HOME: return "home";
    case VK_END: return "end";
    case VK_PRIOR: return "page up";
    case VK_NEXT: return "page down";
    case VK_OEM_3: return "`";
    case VK_OEM_MINUS: return "-";
    case VK_OEM_PLUS: return "=";
    case VK_OEM_4: return "[";
    case VK_OEM_6: return "]";
    case VK_OEM_5: return "\\";
    case VK_OEM_1: return ";";
    case VK_OEM_7: return "'";
    case VK_OEM_COMMA: return ",";
    case VK_OEM_PERIOD: return ".";
    case VK_OEM_2: return "/";
    default: break;
    }
    if (vk >= 'A' && vk <= 'Z') {
        buffer[0] = (char)(vk + 32);
        buffer[1] = '\0';
        return buffer;
    }
    if (vk >= '0' && vk <= '9') {
        buffer[0] = (char)vk;
        buffer[1] = '\0';
        return buffer;
    }
    if (vk >= VK_F1 && vk <= VK_F12) {
        snprintf(buffer, sizeof(buffer), "f%d", vk - VK_F1 + 1);
        return buffer;
    }
    return NULL;
}

const char *host_window_class_name(void)
{
    return WINDOW_CLASS;
}

void host_window_park(host_window *window)
{
    if (window == NULL || window->display == NULL) {
        return;
    }
    XMoveWindow(window->display, window->window, -32000, -32000);
    XFlush(window->display);
}

size_t host_window_format_keys(const int *key_down, char *buf, size_t cap)
{
    if (buf == NULL || cap == 0) {
        return 0;
    }
    buf[0] = '\0';
    if (key_down == NULL) {
        return 0;
    }
    size_t off = 0;
    for (int vk = 0; vk < 256; vk++) {
        if (!key_down[vk]) {
            continue;
        }
        const char *name = host_window_key_name(vk);
        if (name == NULL) {
            continue;
        }
        size_t len = strlen(name);
        size_t need = len + (off > 0 ? 1 : 0);
        if (off + need + 1 > cap) {
            break;
        }
        if (off > 0) {
            buf[off++] = '\n';
        }
        memcpy(buf + off, name, len);
        off += len;
        buf[off] = '\0';
    }
    return off;
}

/* ------------------------------------------------------------------------- */
/* Offscreen present rig                                                      */
/* ------------------------------------------------------------------------- */

struct host_present_rig {
    uint8_t *bits;
    int width;
    int height;
};

host_present_rig *host_present_rig_create(int width, int height)
{
    if (width <= 0 || height <= 0) {
        return NULL;
    }
    host_present_rig *rig = (host_present_rig *)calloc(1, sizeof(host_present_rig));
    if (rig == NULL) {
        return NULL;
    }
    rig->bits = (uint8_t *)calloc((size_t)width * (size_t)height, 4);
    if (rig->bits == NULL) {
        free(rig);
        return NULL;
    }
    rig->width = width;
    rig->height = height;
    return rig;
}

void host_present_rig_present(host_present_rig *rig, const uint8_t *rgba, int width, int height)
{
    if (rig == NULL || rgba == NULL || width != rig->width || height != rig->height) {
        return;
    }
    memcpy(rig->bits, rgba, (size_t)width * (size_t)height * 4);
}

void host_present_rig_destroy(host_present_rig *rig)
{
    if (rig == NULL) {
        return;
    }
    free(rig->bits);
    free(rig);
}

void host_window_paint_stats(const host_window *window, double *ms, long *count)
{
    if (ms != NULL) {
        *ms = window != NULL ? window->paint_ms : 0.0;
    }
    if (count != NULL) {
        *count = window != NULL ? window->paint_count : 0;
    }
}

#include "host_win32.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct host_window {
    HWND hwnd;
    HDC memory_dc;
    HBITMAP bitmap;
    HBITMAP previous_bitmap;
    uint8_t *bits;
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
    double paint_ms;         /* accumulated WM_PAINT blit time */
    long paint_count;
    int paint_enabled;
    LARGE_INTEGER frequency;
    LARGE_INTEGER start;
};

static int create_backbuffer(host_window *window, int width, int height);

static const char *WINDOW_CLASS = "Scratch2LuaHostWindow";

static LRESULT CALLBACK window_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam)
{
    host_window *window = (host_window *)GetWindowLongPtrA(hwnd, GWLP_USERDATA);
    switch (message) {
    case WM_CLOSE:
        if (window != NULL) {
            window->quit = 1;
        }
        DestroyWindow(hwnd);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_SIZE:
        if (window != NULL && wparam != SIZE_MINIMIZED) {
            int width = (int)LOWORD(lparam);
            int height = (int)HIWORD(lparam);
            if (width > 0 && height > 0 && (width != window->width || height != window->height)) {
                create_backbuffer(window, width, height);
                window->resized = 1;
            }
        }
        return 0;
    case WM_PAINT: {
        PAINTSTRUCT paint;
        HDC dc = BeginPaint(hwnd, &paint);
        if (window != NULL && window->paint_enabled && window->memory_dc != NULL) {
            LARGE_INTEGER paint_start;
            QueryPerformanceCounter(&paint_start);
            BitBlt(dc, 0, 0, window->width, window->height, window->memory_dc, 0, 0, SRCCOPY);
            LARGE_INTEGER paint_end;
            QueryPerformanceCounter(&paint_end);
            window->paint_ms += (double)(paint_end.QuadPart - paint_start.QuadPart) /
                                (double)window->frequency.QuadPart * 1000.0;
            window->paint_count++;
        }
        EndPaint(hwnd, &paint);
        return 0;
    }
    case WM_KEYDOWN:
    case WM_SYSKEYDOWN:
        if (window != NULL && wparam < 256) {
            if (!window->key_down[wparam]) {
                window->key_pressed[wparam] = 1;
            }
            window->key_down[wparam] = 1;
        }
        return 0;
    case WM_KEYUP:
    case WM_SYSKEYUP:
        if (window != NULL && wparam < 256) {
            window->key_down[wparam] = 0;
        }
        return 0;
    case WM_CHAR:
        if (window != NULL) {
            unsigned ch = (unsigned)wparam;
            if (((ch >= 32 && ch <= 126) || ch == 8 || ch == 13) &&
                window->text_len < (int)sizeof(window->text) - 1) {
                window->text[window->text_len++] = (char)ch;
                window->text[window->text_len] = '\0';
            }
        }
        return 0;
    case WM_MOUSEMOVE:
        if (window != NULL) {
            window->mouse_x = (int)(short)LOWORD(lparam);
            window->mouse_y = (int)(short)HIWORD(lparam);
            if (window->mouse_hook != NULL) {
                window->mouse_hook(window->mouse_hook_user, window->mouse_x, window->mouse_y);
            }
        }
        return 0;
    case WM_LBUTTONDOWN:
        if (window != NULL) {
            window->mouse_down = 1;
            window->click = 1;
            window->mouse_x = (int)(short)LOWORD(lparam);
            window->mouse_y = (int)(short)HIWORD(lparam);
            window->buttons_down |= 1;
            window->buttons_changed |= 1;
        }
        return 0;
    case WM_LBUTTONUP:
        if (window != NULL) {
            window->mouse_down = 0;
            window->buttons_down &= ~1;
            window->buttons_changed |= 1;
        }
        return 0;
    case WM_MBUTTONDOWN:
        if (window != NULL) {
            window->buttons_down |= 2;
            window->buttons_changed |= 2;
        }
        return 0;
    case WM_MBUTTONUP:
        if (window != NULL) {
            window->buttons_down &= ~2;
            window->buttons_changed |= 2;
        }
        return 0;
    case WM_RBUTTONDOWN:
        if (window != NULL) {
            window->buttons_down |= 4;
            window->buttons_changed |= 4;
        }
        return 0;
    case WM_RBUTTONUP:
        if (window != NULL) {
            window->buttons_down &= ~4;
            window->buttons_changed |= 4;
        }
        return 0;
    default:
        break;
    }
    return DefWindowProcA(hwnd, message, wparam, lparam);
}

static int create_backbuffer(host_window *window, int width, int height)
{
    if (window->memory_dc != NULL) {
        if (window->width == width && window->height == height) {
            return 0;
        }
        SelectObject(window->memory_dc, window->previous_bitmap);
        DeleteObject(window->bitmap);
        DeleteDC(window->memory_dc);
        window->memory_dc = NULL;
    }
    HDC screen = GetDC(NULL);
    window->memory_dc = CreateCompatibleDC(screen);
    ReleaseDC(NULL, screen);
    if (window->memory_dc == NULL) {
        return -1;
    }
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void *bits = NULL;
    window->bitmap = CreateDIBSection(window->memory_dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    if (window->bitmap == NULL || bits == NULL) {
        return -1;
    }
    window->bits = (uint8_t *)bits;
    window->previous_bitmap = (HBITMAP)SelectObject(window->memory_dc, window->bitmap);
    window->width = width;
    window->height = height;
    memset(window->bits, 0, (size_t)width * (size_t)height * 4);
    return 0;
}

static host_window *window_create(const char *title, int client_width, int client_height,
                                  int visible, char *err, size_t errlen);

host_window *host_window_create(const char *title, int client_width, int client_height, char *err,
                                size_t errlen)
{
    return window_create(title, client_width, client_height, 1, err, errlen);
}

host_window *host_window_create_hidden(int client_width, int client_height, char *err,
                                       size_t errlen)
{
    return window_create("scratch2lua bench", client_width, client_height, 0, err, errlen);
}
static host_window *window_create(const char *title, int client_width, int client_height,
                                  int visible, char *err, size_t errlen)
{
    host_window *window = (host_window *)calloc(1, sizeof(host_window));
    if (window == NULL) {
        snprintf(err, errlen, "out of memory");
        return NULL;
    }
    QueryPerformanceFrequency(&window->frequency);
    QueryPerformanceCounter(&window->start);
    SetProcessDPIAware();
    HINSTANCE instance = GetModuleHandleA(NULL);
    WNDCLASSEXA klass;
    memset(&klass, 0, sizeof(klass));
    klass.cbSize = sizeof(klass);
    klass.style = CS_HREDRAW | CS_VREDRAW | CS_OWNDC;
    klass.lpfnWndProc = window_proc;
    klass.hInstance = instance;
    klass.hCursor = LoadCursorA(NULL, IDC_ARROW);
    klass.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    klass.lpszClassName = WINDOW_CLASS;
    if (RegisterClassExA(&klass) == 0) {
        DWORD error = GetLastError();
        if (error != ERROR_CLASS_ALREADY_EXISTS) {
            snprintf(err, errlen, "cannot register the window class (%lu)", (unsigned long)error);
            free(window);
            return NULL;
        }
    }
    RECT rect;
    rect.left = 0;
    rect.top = 0;
    rect.right = client_width;
    rect.bottom = client_height;
    AdjustWindowRect(&rect, WS_OVERLAPPEDWINDOW, FALSE);
    HWND hwnd = CreateWindowExA(0, WINDOW_CLASS, title, WS_OVERLAPPEDWINDOW, CW_USEDEFAULT,
                                CW_USEDEFAULT, rect.right - rect.left, rect.bottom - rect.top, NULL,
                                NULL, instance, NULL);
    if (hwnd == NULL) {
        snprintf(err, errlen, "cannot create the window (%lu)", (unsigned long)GetLastError());
        free(window);
        return NULL;
    }
    window->hwnd = hwnd;
    window->paint_enabled = 1;
    SetWindowLongPtrA(hwnd, GWLP_USERDATA, (LONG_PTR)window);
    if (create_backbuffer(window, client_width, client_height) != 0) {
        snprintf(err, errlen, "cannot create the window back buffer");
        DestroyWindow(hwnd);
        free(window);
        return NULL;
    }
    ShowWindow(hwnd, visible ? SW_SHOW : SW_HIDE);
    if (visible) {
        UpdateWindow(hwnd);
        /* Take the keyboard at launch. A window that opens without the
         * foreground loses every WM_KEYDOWN until the user clicks into it, so
         * a packaged app read as "the keyboard does nothing". */
        SetForegroundWindow(hwnd);
        SetFocus(hwnd);
    }
    return window;
}

void host_window_destroy(host_window *window)
{
    if (window == NULL) {
        return;
    }
    if (window->memory_dc != NULL) {
        SelectObject(window->memory_dc, window->previous_bitmap);
        DeleteObject(window->bitmap);
        DeleteDC(window->memory_dc);
    }
    if (window->hwnd != NULL) {
        DestroyWindow(window->hwnd);
    }
    free(window);
}

int host_window_poll(host_window *window, host_window_events *events)
{
    memset(events, 0, sizeof(*events));
    MSG message;
    while (PeekMessageA(&message, NULL, 0, 0, PM_REMOVE)) {
        if (message.message == WM_QUIT) {
            window->quit = 1;
        }
        /* Only key-down messages carry a character; translating a key-up
         * would post a second WM_CHAR for the same keystroke. */
        if (message.message == WM_KEYDOWN || message.message == WM_SYSKEYDOWN) {
            TranslateMessage(&message);
        }
        DispatchMessageA(&message);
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
        if (create_backbuffer(window, width, height) != 0) {
            return;
        }
    }
    memcpy(window->bits, rgba, (size_t)width * (size_t)height * 4);
    /* The frame now lives in the DIB back buffer; the window composites it
     * on WM_PAINT at the system's cadence instead of paying a synchronous
     * blit to the window DC every frame. */
    InvalidateRect(window->hwnd, NULL, FALSE);
}

void host_window_flush(host_window *window)
{
    if (window != NULL && window->hwnd != NULL) {
        UpdateWindow(window->hwnd);
    }
}

uint8_t *host_window_bits(host_window *window)
{
    return window != NULL ? window->bits : NULL;
}

void host_window_resize(host_window *window, int client_width, int client_height)
{
    if (window == NULL || window->hwnd == NULL) {
        return;
    }
    RECT rect;
    rect.left = 0;
    rect.top = 0;
    rect.right = client_width;
    rect.bottom = client_height;
    AdjustWindowRect(&rect, WS_OVERLAPPEDWINDOW, FALSE);
    SetWindowPos(window->hwnd, NULL, 0, 0, rect.right - rect.left, rect.bottom - rect.top,
                 SWP_NOMOVE | SWP_NOZORDER);
    create_backbuffer(window, client_width, client_height);
}

int host_window_width(const host_window *window)
{
    return window->width;
}

int host_window_height(const host_window *window)
{
    return window->height;
}

void *host_window_hwnd(const host_window *window)
{
    return window != NULL ? (void *)window->hwnd : NULL;
}

void *host_window_display(const host_window *window)
{
    (void)window;
    return NULL;
}

void *host_window_lock_handle(const host_window *window)
{
    return host_window_hwnd(window);
}

int host_window_has_focus(const host_window *window)
{
    return window != NULL && window->hwnd != NULL && GetForegroundWindow() == window->hwnd;
}

void host_window_screen_size(int *width, int *height)
{
    if (width != NULL) {
        *width = GetSystemMetrics(SM_CXSCREEN);
    }
    if (height != NULL) {
        *height = GetSystemMetrics(SM_CYSCREEN);
    }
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
    static LARGE_INTEGER frequency;
    static int ready = 0;
    if (!ready) {
        QueryPerformanceFrequency(&frequency);
        ready = 1;
    }
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart / (double)frequency.QuadPart;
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
    if (window == NULL || window->hwnd == NULL) {
        return;
    }
    SetWindowPos((HWND)window->hwnd, HWND_TOP, -32000, -32000, 0, 0,
                 SWP_NOSIZE | SWP_NOACTIVATE);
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
    HDC dib_dc;            /* source: the DIB section we copy the frame into */
    HDC dest_dc;           /* destination: a screen-format memory bitmap */
    HBITMAP bitmap;
    HBITMAP previous_bitmap;
    HBITMAP dest_bitmap;
    HBITMAP dest_previous;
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
    HDC screen = GetDC(NULL);
    rig->dib_dc = CreateCompatibleDC(screen);
    rig->dest_dc = CreateCompatibleDC(screen);
    if (rig->dib_dc == NULL || rig->dest_dc == NULL) {
        ReleaseDC(NULL, screen);
        host_present_rig_destroy(rig);
        return NULL;
    }
    BITMAPINFO info;
    memset(&info, 0, sizeof(info));
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void *bits = NULL;
    rig->bitmap = CreateDIBSection(rig->dib_dc, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    rig->dest_bitmap = CreateCompatibleBitmap(screen, width, height);
    ReleaseDC(NULL, screen);
    if (rig->bitmap == NULL || bits == NULL || rig->dest_bitmap == NULL) {
        host_present_rig_destroy(rig);
        return NULL;
    }
    rig->bits = (uint8_t *)bits;
    rig->previous_bitmap = (HBITMAP)SelectObject(rig->dib_dc, rig->bitmap);
    rig->dest_previous = (HBITMAP)SelectObject(rig->dest_dc, rig->dest_bitmap);
    rig->width = width;
    rig->height = height;
    memset(rig->bits, 0, (size_t)width * (size_t)height * 4);
    return rig;
}

void host_present_rig_present(host_present_rig *rig, const uint8_t *rgba, int width, int height)
{
    if (rig == NULL || rgba == NULL || width != rig->width || height != rig->height) {
        return;
    }
    memcpy(rig->bits, rgba, (size_t)width * (size_t)height * 4);
    BitBlt(rig->dest_dc, 0, 0, width, height, rig->dib_dc, 0, 0, SRCCOPY);
}

void host_present_rig_destroy(host_present_rig *rig)
{
    if (rig == NULL) {
        return;
    }
    if (rig->dib_dc != NULL) {
        SelectObject(rig->dib_dc, rig->previous_bitmap);
        DeleteObject(rig->bitmap);
        DeleteDC(rig->dib_dc);
    }
    if (rig->dest_dc != NULL) {
        SelectObject(rig->dest_dc, rig->dest_previous);
        DeleteObject(rig->dest_bitmap);
        DeleteDC(rig->dest_dc);
    }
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

#ifndef HOST_KEYMAP_H
#define HOST_KEYMAP_H

#include <stddef.h>
#include <stdint.h>

#include "host_project.h"
#include "host_win32.h"

/* Conflict-free keyboard routing for the windowed host.
 *
 * The project owns the keyboard while the debug layer is closed: every key
 * event is forwarded unchanged and no debug hotkey fires. One toggle key
 * opens the modal debug layer; while it is open the host consumes every key
 * for debug actions and the project receives none. The toggle is chosen at
 * project load from a fallback list, skipping any key the project uses
 * (event_whenkeypressed hats and sensing_keypressed / sensing_keyoptions).
 * If the project uses every fallback key the toggle becomes Ctrl+F1. */

#define HOST_KEYMAP_MAX_KEYS 64
#define HOST_KEYMAP_KEY_LEN 24

typedef struct host_keymap {
    char keys[HOST_KEYMAP_MAX_KEYS][HOST_KEYMAP_KEY_LEN];
    int key_count;
    int uses_any_key;
    int toggle_vk;          /* virtual-key code of the toggle key */
    int toggle_ctrl;        /* 1 when the toggle chord requires Ctrl */
    char toggle_label[32];  /* display label: "F1", "`", "Ctrl+F1" */
} host_keymap;

/* Debug actions produced by one poll while the debug layer is open. */
typedef struct host_debug_actions {
    int toggle_layer;       /* toggle key pressed: layer state changed */
    int escape;             /* Esc closed the debug layer */
    int overlay;
    int inspector;
    int threads;
    int help;
    int pause;
    int step;
    int restart;
    int speed;              /* 0 none, 1..4 for 0.25x / 1x / 2x / 4x */
    int breakpoint;
    int watch;
    int clear_log;
    int next_target;
} host_debug_actions;

void host_keymap_init(host_keymap *keymap);
void host_keymap_add_key(host_keymap *keymap, const char *scratch_key);
void host_keymap_choose_toggle(host_keymap *keymap);
int host_keymap_project_uses(const host_keymap *keymap, const char *scratch_key);

/* Scan a loaded project's source (project.json in an .sb3 or directory, or
 * the decompiled Lua files) for the keys it uses, then choose the toggle.
 * Returns 0 on success, -1 when the source could not be read (the keymap is
 * still initialized with the default toggle). */
int host_keymap_load(const host_project *project, host_keymap *keymap);

/* Scan project.json bytes from an embedded .sb3 payload. */
int host_keymap_scan_sb3_memory(const uint8_t *bytes, size_t len, host_keymap *keymap);

/* Text scanners exposed for tests. */
void host_keymap_scan_project_json_text(const char *text, size_t len, host_keymap *keymap);
void host_keymap_scan_lua_text(const char *text, size_t len, host_keymap *keymap);

/* Comma-separated list of the project's keys for the help overlay. */
int host_keymap_describe_keys(const host_keymap *keymap, char *buffer, size_t buflen);

/* Route one poll of raw window events. debug_layer is the layer state before
 * the poll; the return value is the state after it. project_events receives
 * the events the project may see (all keys cleared while the layer is open,
 * and the toggle chord consumed when it opens the layer). */
int host_keymap_route(const host_keymap *keymap, int debug_layer,
                      const host_window_events *raw, host_debug_actions *actions,
                      host_window_events *project_events);

#endif

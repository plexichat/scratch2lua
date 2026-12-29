#include <stdio.h>
#include <string.h>

#define WIN32_LEAN_AND_MEAN
#include "host_keys.h"

#include "host_keymap.h"
#include "host_win32.h"

static int failures = 0;

static void check(int condition, const char *message)
{
    if (!condition) {
        printf("FAIL: %s\n", message);
        failures++;
    }
}

static host_window_events empty_events(void)
{
    host_window_events events;
    memset(&events, 0, sizeof(events));
    return events;
}

static int any_project_key(const host_window_events *events)
{
    for (int vk = 0; vk < 256; vk++) {
        if (events->key_pressed[vk] || events->key_down[vk]) {
            return 1;
        }
    }
    return 0;
}

static void test_toggle_selection(void)
{
    host_keymap keymap;
    host_keymap_init(&keymap);
    check(keymap.toggle_vk == VK_F1 && keymap.toggle_ctrl == 0 &&
              strcmp(keymap.toggle_label, "F1") == 0,
          "empty project chooses F1");

    host_keymap_add_key(&keymap, "f1");
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F2 && strcmp(keymap.toggle_label, "F2") == 0,
          "project using F1 chooses F2");

    host_keymap_add_key(&keymap, "f2");
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F12 && strcmp(keymap.toggle_label, "F12") == 0,
          "project using F1,F2 chooses F12");

    host_keymap_add_key(&keymap, "f12");
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_OEM_3 && strcmp(keymap.toggle_label, "`") == 0,
          "project using F1,F2,F12 chooses backtick");

    host_keymap_add_key(&keymap, "`");
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F3 && strcmp(keymap.toggle_label, "F3") == 0,
          "project using F1,F2,F12,backtick chooses F3");

    host_keymap_init(&keymap);
    static const char *all[] = { "f1", "f2", "f12", "`", "f3", "f4", "f5",
                                 "f6", "f7", "f8",  "f9", "f10", "f11" };
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) {
        host_keymap_add_key(&keymap, all[i]);
    }
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F1 && keymap.toggle_ctrl == 1 &&
              strcmp(keymap.toggle_label, "Ctrl+F1") == 0,
          "project using every fallback key requires Ctrl+F1");

    host_keymap_init(&keymap);
    host_keymap_add_key(&keymap, "any");
    host_keymap_choose_toggle(&keymap);
    check(keymap.uses_any_key && keymap.toggle_ctrl == 1 &&
              strcmp(keymap.toggle_label, "Ctrl+F1") == 0,
          "project using any key requires Ctrl+F1");
}

static void test_json_scan(void)
{
    static const char *json =
        "{\"targets\":[{\"blocks\":{"
        "\"h1\":{\"opcode\":\"event_whenkeypressed\",\"fields\":{\"KEY_OPTION\":[\"space\",null]}},"
        "\"h2\":{\"opcode\":\"event_whenkeypressed\",\"fields\":{\"KEY_OPTION\":[\"a\",null]}},"
        "\"k1\":{\"opcode\":\"sensing_keypressed\",\"inputs\":{\"KEY_OPTION\":[1,[10,\"left "
        "arrow\"]]}},"
        "\"k2\":{\"opcode\":\"sensing_keypressed\",\"inputs\":{\"KEY_OPTION\":[3,\"ko\",[10,"
        "\"f1\"]]}},"
        "\"ko\":{\"opcode\":\"sensing_keyoptions\",\"fields\":{\"KEY_OPTION\":[\"f1\",null]}},"
        "\"k3\":{\"opcode\":\"sensing_keypressed\",\"inputs\":{\"KEY_OPTION\":[1,\"ko\"]}}"
        "}}]}";
    host_keymap keymap;
    host_keymap_init(&keymap);
    host_keymap_scan_project_json_text(json, strlen(json), &keymap);
    host_keymap_choose_toggle(&keymap);
    check(host_keymap_project_uses(&keymap, "space"), "json scan finds space hat");
    check(host_keymap_project_uses(&keymap, "a"), "json scan finds a hat");
    check(host_keymap_project_uses(&keymap, "left arrow"), "json scan finds sensing literal");
    check(host_keymap_project_uses(&keymap, "f1"), "json scan finds sensing_keyoptions");
    check(!host_keymap_project_uses(&keymap, "b"), "json scan leaves unused key alone");
    check(keymap.toggle_vk == VK_F2, "json scan moves toggle off F1");
    char description[128];
    host_keymap_describe_keys(&keymap, description, sizeof(description));
    check(strstr(description, "space") != NULL && strstr(description, "left arrow") != NULL,
          "describe keys lists project keys");
}

static void test_lua_scan(void)
{
    static const char *lua =
        "-- scratch.key_pressed(\"z\")\n"
        "local s = \"scratch.key_pressed('q')\"\n"
        "function S.key_pressed(key) end\n"
        "scratch.when_key_pressed(\"h\", function() end)\n"
        "if scratch.key_pressed(\"left arrow\") then end\n"
        "--[[ scratch.key_pressed(\"y\") ]]\n"
        "scratch.when_key_pressed(\"f1\", function() end)\n";
    host_keymap keymap;
    host_keymap_init(&keymap);
    host_keymap_scan_lua_text(lua, strlen(lua), &keymap);
    host_keymap_choose_toggle(&keymap);
    check(host_keymap_project_uses(&keymap, "h"), "lua scan finds when_key_pressed");
    check(host_keymap_project_uses(&keymap, "left arrow"), "lua scan finds key_pressed");
    check(host_keymap_project_uses(&keymap, "f1"), "lua scan finds f1 hat");
    check(!host_keymap_project_uses(&keymap, "z"), "lua scan ignores line comments");
    check(!host_keymap_project_uses(&keymap, "q"), "lua scan ignores strings");
    check(!host_keymap_project_uses(&keymap, "y"), "lua scan ignores long comments");
    check(keymap.toggle_vk == VK_F2, "lua scan moves toggle off F1");

    host_keymap_init(&keymap);
    static const char *any_lua = "scratch.when_key_pressed(\"any\", function() end)\n";
    host_keymap_scan_lua_text(any_lua, strlen(any_lua), &keymap);
    host_keymap_choose_toggle(&keymap);
    check(keymap.uses_any_key && keymap.toggle_ctrl == 1,
          "lua scan treats any key as using every key");

    host_keymap_init(&keymap);
    static const char *idiomatic_lua =
        "local scripts = {\n"
        "  { when = \"key_pressed\", key = \"space\", run = when_key_space },\n"
        "  { when = \"key_pressed\", key = \"left arrow\", run = when_key_left },\n"
        "  { when = \"broadcast\", key = \"space\", run = when_message },\n"
        "}\n"
        "return { scripts = {\n"
        "  { when = \"key_pressed\", key = \"space\", run = when_key_space },\n"
        "  { when = \"key_pressed\", key = \"a\", run = when_key_a },\n"
        "} }\n"
        "local function f(self) return self:key_pressed(\"b\") end\n"
        "local function g(self) if self:key_pressed(\"left arrow\") then end end\n";
    host_keymap_scan_lua_text(idiomatic_lua, strlen(idiomatic_lua), &keymap);
    check(host_keymap_project_uses(&keymap, "space"),
          "lua scan finds idiomatic key_pressed hat");
    check(host_keymap_project_uses(&keymap, "left arrow"),
          "lua scan finds idiomatic key with spaces");
    check(host_keymap_project_uses(&keymap, "b"),
          "lua scan finds method key_pressed");
    check(host_keymap_project_uses(&keymap, "a"),
          "lua scan finds second idiomatic key event");
}

static void set_source_path(host_project *project, const char *root, const char *suffix)
{
    size_t cap = sizeof(project->source_path);
    size_t root_len = strlen(root);
    size_t suffix_len = strlen(suffix);
    if (root_len > cap - 1) {
        root_len = cap - 1;
    }
    if (root_len + suffix_len > cap - 1) {
        suffix_len = cap - 1 - root_len;
    }
    memcpy(project->source_path, root, root_len);
    memcpy(project->source_path + root_len, suffix, suffix_len);
    project->source_path[root_len + suffix_len] = '\0';
}

static void test_file_scan(const char *root)
{
    host_project project;
    host_keymap keymap;
    memset(&project, 0, sizeof(project));

    set_source_path(&project, root, "/tests/fixtures/generated/events_keys.sb3");
    check(host_keymap_load(&project, &keymap) == 0, "load events_keys.sb3");
    check(host_keymap_project_uses(&keymap, "space") &&
              host_keymap_project_uses(&keymap, "a"),
          "events_keys.sb3 uses space and a");
    check(keymap.toggle_vk == VK_F1, "events_keys.sb3 keeps F1 toggle");

    set_source_path(&project, root, "/tests/c_decompiler/golden/events_keys-O3");
    check(host_keymap_load(&project, &keymap) == 0, "load decompiled events_keys");
    check(host_keymap_project_uses(&keymap, "space") &&
              host_keymap_project_uses(&keymap, "a"),
          "decompiled events_keys uses space and a");

    set_source_path(&project, root, "/tests/fixtures/generated/sensing_keyboard.sb3");
    check(host_keymap_load(&project, &keymap) == 0, "load sensing_keyboard.sb3");
    check(host_keymap_project_uses(&keymap, "space"), "sensing_keyboard.sb3 uses space");
}

static void test_routing(void)
{
    host_keymap keymap;
    host_keymap_init(&keymap);
    static const char *lua_project =
        "scratch.when_key_pressed(\"space\", function() end)\n"
        "scratch.key_pressed(\"n\")\n"
        "scratch.key_pressed(\"right arrow\")\n"
        "scratch.key_pressed(\"1\")\n"
        "scratch.key_pressed(\"2\")\n"
        "scratch.key_pressed(\"3\")\n"
        "scratch.key_pressed(\"4\")\n"
        "scratch.key_pressed(\"r\")\n"
        "scratch.key_pressed(\"o\")\n"
        "scratch.key_pressed(\"i\")\n"
        "scratch.key_pressed(\"t\")\n"
        "scratch.key_pressed(\"tab\")\n"
        "scratch.key_pressed(\"h\")\n"
        "scratch.when_key_pressed(\"f1\", function() end)\n"
        "scratch.key_pressed(\"escape\")\n"
        "scratch.key_pressed(\"b\")\n"
        "scratch.key_pressed(\"v\")\n"
        "scratch.key_pressed(\"l\")\n";
    host_keymap_scan_lua_text(lua_project, strlen(lua_project), &keymap);
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F2 && keymap.toggle_ctrl == 0 &&
              strcmp(keymap.toggle_label, "F2") == 0,
          "routing project using every debug key chooses F2");

    static const struct {
        int vk;
        const char *name;
        int action;
    } keys[] = {
        { VK_SPACE, "space", 1 },  { 'N', "n", 2 },        { VK_RIGHT, "right", 2 },
        { '1', "1", 3 },           { '2', "2", 4 },        { '3', "3", 5 },
        { '4', "4", 6 },           { 'R', "r", 7 },        { 'O', "o", 8 },
        { 'I', "i", 9 },           { 'T', "t", 10 },       { VK_TAB, "tab", 11 },
        { 'H', "h", 12 },          { VK_F1, "f1", 12 },    { 'B', "b", 13 },
        { 'V', "v", 14 },          { 'L', "l", 15 },       { VK_ESCAPE, "escape", 16 },
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        host_window_events raw = empty_events();
        raw.key_pressed[keys[i].vk] = 1;
        raw.key_down[keys[i].vk] = 1;
        raw.mouse_x = 123;
        raw.mouse_y = 45;
        raw.click = 1;
        host_debug_actions actions;
        host_window_events project;

        int layer = host_keymap_route(&keymap, 0, &raw, &actions, &project);
        check(layer == 0, "closed layer stays closed");
        check(project.key_pressed[keys[i].vk] == 1, "closed layer forwards key press");
        check(project.key_down[keys[i].vk] == 1, "closed layer forwards key down");
        check(project.mouse_x == 123 && project.mouse_y == 45 && project.click == 1,
              "closed layer preserves mouse events");
        check(actions.toggle_layer == 0 && actions.escape == 0 && actions.overlay == 0 &&
                  actions.inspector == 0 && actions.threads == 0 && actions.help == 0 &&
                  actions.pause == 0 && actions.step == 0 && actions.restart == 0 &&
                  actions.speed == 0 && actions.breakpoint == 0 && actions.watch == 0 &&
                  actions.clear_log == 0 && actions.next_target == 0,
              "closed layer fires no debug action");

        layer = host_keymap_route(&keymap, 1, &raw, &actions, &project);
        int expect_layer = keys[i].vk == VK_ESCAPE ? 0 : 1;
        check(layer == expect_layer, "open layer state after key");
        check(!any_project_key(&project), "open layer forwards no keys");
        check(project.mouse_x == 123 && project.mouse_y == 45 && project.click == 1,
              "open layer preserves mouse events");
        switch (keys[i].action) {
        case 1: check(actions.pause == 1, "open layer pause"); break;
        case 2: check(actions.step == 1, "open layer step"); break;
        case 3: check(actions.speed == 1, "open layer speed 1"); break;
        case 4: check(actions.speed == 2, "open layer speed 2"); break;
        case 5: check(actions.speed == 3, "open layer speed 3"); break;
        case 6: check(actions.speed == 4, "open layer speed 4"); break;
        case 7: check(actions.restart == 1, "open layer restart"); break;
        case 8: check(actions.overlay == 1, "open layer overlay"); break;
        case 9: check(actions.inspector == 1, "open layer inspector"); break;
        case 10: check(actions.threads == 1, "open layer threads"); break;
        case 11: check(actions.next_target == 1, "open layer next target"); break;
        case 12: check(actions.help == 1, "open layer help"); break;
        case 13: check(actions.breakpoint == 1, "open layer breakpoint"); break;
        case 14: check(actions.watch == 1, "open layer watch"); break;
        case 15: check(actions.clear_log == 1, "open layer clear log"); break;
        case 16: check(actions.escape == 1, "open layer escape closes layer"); break;
        default: check(0, "unknown action"); break;
        }
    }

    host_window_events raw = empty_events();
    raw.key_pressed[VK_F2] = 1;
    raw.key_down[VK_F2] = 1;
    raw.key_pressed['A'] = 1;
    raw.key_down['A'] = 1;
    host_debug_actions actions;
    host_window_events project;
    int layer = host_keymap_route(&keymap, 0, &raw, &actions, &project);
    check(layer == 1 && actions.toggle_layer == 1, "toggle opens the layer");
    check(!any_project_key(&project), "opening the layer consumes keys");
    layer = host_keymap_route(&keymap, 1, &raw, &actions, &project);
    check(layer == 0 && actions.toggle_layer == 1, "toggle closes the layer");
    check(!any_project_key(&project), "closing the layer consumes keys");
}

static void test_ctrl_chord(void)
{
    host_keymap keymap;
    host_keymap_init(&keymap);
    static const char *all[] = { "f1", "f2", "f12", "`", "f3", "f4", "f5",
                                 "f6", "f7", "f8",  "f9", "f10", "f11" };
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) {
        host_keymap_add_key(&keymap, all[i]);
    }
    host_keymap_choose_toggle(&keymap);
    check(keymap.toggle_vk == VK_F1 && keymap.toggle_ctrl == 1 &&
              strcmp(keymap.toggle_label, "Ctrl+F1") == 0,
          "ctrl chord chosen when every fallback key is used");

    host_window_events raw = empty_events();
    raw.key_pressed[VK_F1] = 1;
    raw.key_down[VK_F1] = 1;
    host_debug_actions actions;
    host_window_events project;
    int layer = host_keymap_route(&keymap, 0, &raw, &actions, &project);
    check(layer == 0 && actions.toggle_layer == 0, "plain F1 does not toggle the chord");
    check(project.key_pressed[VK_F1] == 1 && project.key_down[VK_F1] == 1,
          "plain F1 reaches the project");

    raw.key_down[VK_LCONTROL] = 1;
    layer = host_keymap_route(&keymap, 0, &raw, &actions, &project);
    check(layer == 1 && actions.toggle_layer == 1, "Ctrl+F1 opens the layer");
    check(!any_project_key(&project), "Ctrl+F1 is consumed");
    layer = host_keymap_route(&keymap, 1, &raw, &actions, &project);
    check(layer == 0 && actions.toggle_layer == 1, "Ctrl+F1 closes the layer");

    raw.key_down[VK_LCONTROL] = 0;
    layer = host_keymap_route(&keymap, 1, &raw, &actions, &project);
    check(layer == 1 && actions.help == 1, "plain F1 is help while the layer is open");
}

static void test_key_names(void)
{
    check(strcmp(host_window_key_name(VK_F1), "f1") == 0, "key name f1");
    check(strcmp(host_window_key_name(VK_OEM_3), "`") == 0, "key name backtick");
    check(strcmp(host_window_key_name(VK_TAB), "tab") == 0, "key name tab");
    check(strcmp(host_window_key_name(VK_LCONTROL), "control") == 0, "key name control");
}

int main(int argc, char **argv)
{
    test_toggle_selection();
    test_json_scan();
    test_lua_scan();
    if (argc > 1) {
        test_file_scan(argv[1]);
    }
    test_routing();
    test_ctrl_chord();
    test_key_names();
    printf("%s (%d failures)\n", failures == 0 ? "PASS" : "FAIL", failures);
    return failures == 0 ? 0 : 1;
}

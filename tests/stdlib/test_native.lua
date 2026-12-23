local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local METHODS = {
    "move", "turn_right", "turn_left", "goto_", "goto_xy", "glide_to",
    "glide_to_xy", "point_in_direction", "point_towards", "change_x",
    "change_y", "bounce_on_edge", "set_rotation_style",
    "say", "say_for", "think", "think_for", "show", "hide",
    "switch_costume", "next_costume", "switch_backdrop",
    "switch_backdrop_and_wait", "next_backdrop", "change_size", "set_effect",
    "change_effect", "clear_graphic_effects", "go_to_front_back",
    "go_forward_backward",
    "play_sound", "play_sound_until_done", "stop_all_sounds", "set_volume",
    "change_volume", "set_sound_effect", "change_sound_effect",
    "clear_sound_effects",
    "create_clone", "delete_clone",
    "touching", "touching_color", "color_touching_color", "distance_to",
    "ask_and_wait", "set_drag_mode", "of",
    "pen_clear", "stamp", "pen_down", "pen_up", "set_pen_color",
    "set_pen_color_param", "change_pen_color_param", "set_pen_size",
    "change_pen_size", "set_pen_shade", "change_pen_shade", "set_pen_hue",
    "change_pen_hue", "proc",
    "wait", "yield", "broadcast", "broadcast_and_wait", "stop_all",
    "stop_this_script", "stop_other_scripts", "reset_timer", "timer",
    "mouse_x", "mouse_y", "mouse_down", "key_pressed", "answer",
    "username", "days_since_2000", "current", "loudness", "random",
}

local project = H.project {
    stage = { variables = { stage_value = 0 } },
    sprites = { H.sprite {
        variables = { missing = 0, native_var = 0, dir = 0, small = 0,
            large = 0, visible = true, same_self = false, same_stage = false,
            stage_name = "", goto_key = "", costume = 0, costume_name = "",
            backdrop = 0, backdrop_name = "", x_type = "" },
        lists = { missing_methods = {}, native_list = {} },
        scripts = {
            scratch.when_green_flag(function(self)
                local list = self.lists.missing_methods
                for _, name in ipairs(METHODS) do
                    if type(self[name]) ~= "function" then
                        table.insert(list, name)
                    end
                end
                self.vars.x_type = type(self.x)
                self.vars.same_self = scratch.self() == self
                self.vars.same_stage = scratch.stage == scratch.stage
                self.vars.stage_name = scratch.stage.name
                self.vars.goto_key = type(self["goto"])
                self.vars.costume = self.costume_number
                self.vars.costume_name = self.costume_name
                self.vars.backdrop = self.backdrop_number
                self.vars.backdrop_name = self.backdrop_name
                scratch.stage.vars.stage_value = 7
                self.vars.native_var = 1
                self.lists.native_list[1] = "a"

                scratch.move(self, 10)
                scratch.say(self, "native")
                self.x = 5
                self.y = 6
                self.direction = 181
                self.vars.dir = self.direction
                self.size = 1
                self.vars.small = self.size
                self.size = 200
                self.vars.large = self.size
                self.visible = false
                self.vars.visible = self.visible
            end),
        },
    } },
}

local snapshot = H.run(project, 1)
local target = H.target(snapshot, "Sprite1", false)
H.eq(#target.lists.missing_methods, 0,
    "missing methods: " .. table.concat(target.lists.missing_methods, ", "))
H.eq(target.variables.x_type, "number", "x property type")
H.eq(target.variables.same_self, true, "scratch.self is self")
H.eq(target.variables.same_stage, true, "scratch.stage is stable")
H.eq(target.variables.stage_name, "Stage", "scratch.stage name")
H.eq(target.variables.goto_key, "function", "goto method key")
H.eq(target.variables.costume, 1, "costume_number property")
H.eq(target.variables.costume_name, "costume1", "costume_name property")
H.eq(target.variables.backdrop, 1, "backdrop_number property")
H.eq(target.variables.backdrop_name, "backdrop1", "backdrop_name property")
H.eq(H.stage(snapshot).variables.stage_value, 7, "stage vars are live")
H.eq(target.variables.native_var, 1, "self.vars is live")
H.eq(target.lists.native_list[1], "a", "self.lists is live")
H.eq(target.x, 5, "x property setter")
H.eq(target.y, 6, "y property setter")
H.eq(target.variables.dir, -179, "direction property setter wraps")
H.eq(target.variables.small, 5, "size property setter clamps")
H.eq(target.variables.large, 200, "size property setter value")
H.eq(target.variables.visible, false, "visible property setter")
H.eq(target.visible, false, "trace visible")
H.eq(target.say, "native", "functional say")

print("PASS test_native")

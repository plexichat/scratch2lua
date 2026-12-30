local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function expect_error(pattern, fn, label)
    local ok, message = pcall(fn)
    H.check(not ok, (label or "expected an error") .. " did not fail")
    if pattern ~= nil then
        H.check(tostring(message):find(pattern, 1, true) ~= nil,
            (label or "error") .. " message was: " .. tostring(message))
    end
end

local API = {
    "project", "run", "step", "trace", "stop", "self", "yield",
    "when_green_flag", "when_key_pressed", "when_this_sprite_clicked",
    "when_stage_clicked", "when_broadcast", "when_backdrop_switches_to",
    "when_greater_than", "when_touching", "when_cloned",
    "move", "turn_right", "turn_left", "goto_", "goto_xy", "glide_to",
    "glide_to_xy", "point_in_direction", "point_towards", "change_x", "set_x",
    "change_y", "set_y", "bounce_on_edge", "set_rotation_style", "x", "y",
    "direction",
    "say", "say_for", "think", "think_for", "show", "hide",
    "switch_costume_to", "switch_costume", "next_costume", "switch_backdrop_to",
    "switch_backdrop_and_wait", "next_backdrop", "change_size", "set_size",
    "change_effect", "set_effect", "clear_graphic_effects", "go_to_front_back",
    "go_forward_backward", "costume_number", "costume_name", "backdrop_number",
    "backdrop_name", "size",
    "play_sound", "play_sound_until_done", "stop_all_sounds", "set_volume",
    "change_volume", "volume", "set_sound_effect", "clear_sound_effects",
    "broadcast", "broadcast_and_wait", "wait", "repeat_", "forever",
    "repeat_until", "wait_until", "while_", "for_each", "stop_all",
    "stop_this_script", "stop_other_scripts", "create_clone_of",
    "create_clone", "delete_this_clone", "delete_clone", "if_", "if_else",
    "touching", "touching_color", "color_touching_color", "distance_to",
    "ask_and_wait", "answer", "key_pressed", "mouse_down", "mouse_x",
    "mouse_y", "set_drag_mode", "loudness", "timer", "reset_timer", "of",
    "current", "days_since_2000", "username",
    "add", "sub", "mul", "div", "random", "lt", "gt", "eq", "le", "ge",
    "and_", "or_", "not_", "join", "letter_of", "length", "contains", "mod",
    "round", "mathop", "abs", "floor", "ceil", "sqrt", "sin", "cos", "tan",
    "asin", "acos", "atan", "ln", "log", "exp", "pow10",
    "set", "get", "change", "show_variable", "hide_variable",
    "show_list", "hide_list", "list_add",
    "list_delete", "list_delete_all", "list_insert", "list_replace",
    "list_item", "list_index_of", "list_length", "list_contains",
    "list_contents", "list_set", "list_remove", "call", "proc",
    "change_sound_effect", "bool", "sprite", "debug", "noop",
    "unsupported", "unknown_procedure",
    "pen_clear", "stamp", "pen_down", "pen_up", "set_pen_color",
    "change_pen_color_param", "set_pen_color_param", "change_pen_size",
    "set_pen_size", "set_pen_shade", "change_pen_shade", "set_pen_hue",
    "change_pen_hue",
}

for i = 1, #API do
    local name = API[i]
    H.eq(type(scratch[name]), "function", "scratch." .. name .. " is missing")
end

H.eq(type(scratch.oo), "table", "scratch.oo")
H.eq(type(scratch.oo.class), "function", "scratch.oo.class")
H.eq(type(scratch.oo.instanceof), "function", "scratch.oo.instanceof")
H.eq(type(scratch.pen), "table", "scratch.pen")
H.eq(type(scratch.assets), "table", "scratch.assets")
H.eq(type(scratch.vec), "table", "scratch.vec")
H.eq(scratch.unknown_procedure("deleted %s", 1), 0, "unknown procedure no-op")

expect_error("unknown function", function()
    scratch.definitely_not_a_block()
end, "unknown scratch function")

expect_error("unknown field", function()
    scratch.project { nope = true }
end, "unknown project field")

expect_error("expected 30 or 60", function()
    scratch.project { fps = 45 }
end, "bad fps")

expect_error("duplicate sprite name", function()
    scratch.project {
        sprites = { H.sprite { name = "A" }, H.sprite { name = "A" } },
    }
end, "duplicate sprite")

do
    local project = scratch.project {
        name = "metadata",
        extensions = { "music", "pen" },
        meta = { semver = "3.0.0", vm = "15.4.0", agent = "test" },
        stage = {
            video_transparency = 25,
            video_state = "on-flipped",
            text_to_speech_language = "en",
            comment_meta = {
                { text = "Stage note", x = 11, y = 22, width = 240, height = 90, minimized = true },
            },
            variable_ids = { score = "var-score" },
            list_ids = { items = "list-items" },
        },
        sprites = { H.sprite {
            name = "A",
            variable_ids = { x = "var-x" },
            list_ids = { items = "list-items-a" },
            comment_meta = { { text = "Sprite note" } },
        } },
        monitors = {
            { id = "var-score", opcode = "data_variable", params = { VARIABLE = "score" }, value = 7 },
            { id = "list-items", opcode = "data_listcontents", params = { LIST = "items" }, value = { "a", "b" } },
            { id = "list-empty", opcode = "data_listcontents", params = { LIST = "empty" }, value = "" },
        },
    }
    H.eq(project.extensions[2], "pen", "extensions preserved")
    H.eq(project.meta.agent, "test", "meta preserved")
    H.eq(project.stage.video_transparency, 25, "video transparency preserved")
    H.eq(project.stage.video_state, "on-flipped", "video state preserved")
    H.eq(project.stage.text_to_speech_language, "en", "tts language preserved")
    H.eq(project.stage.comment_meta[1].minimized, true, "stage comment metadata preserved")
    H.eq(project.stage.variable_ids.score, "var-score", "stage variable ids preserved")
    H.eq(project.sprites[1].list_ids.items, "list-items-a", "sprite list ids preserved")
    H.eq(project.sprites[1].comment_meta[1].width, 200, "comment defaults preserved")
    H.eq(project.monitors[1].value, 7, "scalar monitor value preserved")
    H.eq(project.monitors[2].value[2], "b", "list monitor value preserved")
    H.eq(project.monitors[3].value, "", "scalar list monitor value preserved")
end

expect_error("unknown or missing hat kind", function()
    scratch.project {
        sprites = { H.sprite { scripts = { { kind = "bogus", fn = function() end } } } },
    }
end, "unknown hat")

expect_error("parameter placeholders", function()
    scratch.project {
        sprites = { H.sprite {
            procedures = {
                bad = {
                    proccode = "takes %s %s",
                    params = { { name = "one", type = "number", default = "" } },
                    body = function(self, one) end,
                },
            },
        } },
    }
end, "procedure placeholder mismatch")

expect_error("scope must be", function()
    local project = H.project {
        sprites = { H.sprite {
            variables = { value = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.set("value", 1, "nonsense")
                end),
            },
        } },
    }
    scratch.run(project, { frames = 1 })
end, "bad scope")

-- Object orientation.
local Point
Point = scratch.oo.class("Point", {
    init = function(self, x, y)
        self.x = x
        self.y = y
    end,
    add = function(self, other)
        return Point.new(self.x + other.x, self.y + other.y)
    end,
    scaled = function(self, factor)
        return Point.new(self.x * factor, self.y * factor)
    end,
})
local point = Point.new(1, 2)
point.x = 4
local sum = point:add(Point.new(3, 4))
H.eq(sum.x, 7, "oo add x")
H.eq(sum.y, 6, "oo add y")
H.check(scratch.oo.instanceof(sum, Point), "instanceof Point")
local Child
Child = Point:extend("Child", {
    negate = function(self)
        return Child.new(-self.x, -self.y)
    end,
})
local child = Child.new(2, 3)
H.eq(child:add(Point.new(1, 1)).x, 3, "inherited method")
H.eq(child:negate().x, -2, "child method")
H.check(scratch.oo.instanceof(child, Point), "child is a Point")
H.check(not scratch.oo.instanceof(point, Child), "point is not a Child")

-- Vector helpers.
local Vec2 = scratch.vec.Vec2
local a = Vec2.new(3, 4)
H.near(a:length(), 5, 1e-12, "vec length")
H.near(a:dot(Vec2.new(1, 0)), 3, 1e-12, "vec dot")
H.eq((a + Vec2.new(1, 1)).x, 4, "vec add")
local matrix = scratch.vec.Mat4.identity()
H.eq(matrix.m[1], 1, "identity")
H.eq(matrix.m[6], 1, "identity diagonal")

-- Asset probing.
local svg_path = "tests/stdlib/.probe.svg"
local file = assert(io.open(svg_path, "wb"))
file:write('<svg width="94" height="110" viewBox="0 0 94 110"></svg>')
file:close()
local svg_width, svg_height = scratch.assets.svg_size(svg_path)
H.eq(svg_width, 94, "svg width")
H.eq(svg_height, 110, "svg height")
H.check(scratch.assets.exists(svg_path), "asset exists")
local probe = scratch.assets.probe(svg_path)
H.eq(probe.kind, "svg", "probe kind")
local sample, reason = scratch.assets.sample(svg_path, 1, 1)
H.eq(sample, nil, "image sampling is explicitly unsupported")
H.eq(reason, "unsupported", "sample reason")
os.remove(svg_path)

local function u32(value)
    return string.char(math.floor(value / 16777216) % 256,
        math.floor(value / 65536) % 256, math.floor(value / 256) % 256,
        value % 256)
end
local function u16(value)
    return string.char(value % 256, math.floor(value / 256) % 256)
end
local function u32le(value)
    return string.char(value % 256, math.floor(value / 256) % 256,
        math.floor(value / 65536) % 256, math.floor(value / 16777216) % 256)
end

local png_path = "tests/stdlib/.probe.png"
local png = "\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(94) .. u32(110) ..
    "\8\6\0\0\0"
file = assert(io.open(png_path, "wb"))
file:write(png)
file:close()
local png_width, png_height = scratch.assets.png_size(png_path)
H.eq(png_width, 94, "png width")
H.eq(png_height, 110, "png height")
H.eq(scratch.assets.probe(png_path).kind, "png", "png probe")
os.remove(png_path)

local wav_path = "tests/stdlib/.probe.wav"
local wav = "RIFF" .. u32le(36) .. "WAVE" .. "fmt " .. u32le(16) ..
    u16(1) .. u16(1) .. u32le(44100) .. u32le(88200) .. u16(2) .. u16(16) ..
    "data" .. u32le(44100)
file = assert(io.open(wav_path, "wb"))
file:write(wav)
file:close()
local info = scratch.assets.wav_info(wav_path)
H.eq(info.rate, 44100, "wav rate")
H.eq(info.channels, 1, "wav channels")
H.eq(info.samples, 22050, "wav samples")
H.near(info.duration, 0.5, 1e-12, "wav duration")
H.eq(scratch.assets.probe(wav_path).kind, "wav", "wav probe")
os.remove(wav_path)

-- Audio backend hook.
local played_asset = nil
scratch.audio_backend = function(asset, loops)
    played_asset = asset
    H.eq(loops, true, "play_sound passes loops=true")
end
local sound_project = H.project {
    sprites = { H.sprite {
        sounds = { { name = "beep", asset = "beep.wav", samples = 4410, rate = 44100 } },
        scripts = {
            scratch.when_green_flag(function(self)
                self:play_sound("beep")
            end),
        },
    } },
}
scratch.run(sound_project, { frames = 1 })
H.eq(played_asset, "beep.wav", "audio backend asset")
scratch.audio_backend = nil

-- Raw project tables returned by project.lua must receive the runtime handle
-- on the original table, not only the normalized copy.
do
    local raw = { name = "raw", fps = 30, broadcasts = {}, stage = {}, sprites = {} }
    scratch.run(raw, { frames = 0 })
    H.eq(type(raw._rt), "table", "run attaches runtime to raw project")
    H.eq(type(scratch.step(raw)), "table", "step works on raw project")
    local raw2 = { name = "raw2", fps = 30, broadcasts = {}, stage = {}, sprites = {} }
    H.eq(type(scratch.step(raw2)), "table", "step returns snapshot for raw project")
    H.eq(type(raw2._rt), "table", "step attaches runtime to raw project")
end

print("PASS test_api")

local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function frames(project, count)
    local snapshots = {}
    for i = 1, count do
        scratch.step(project)
        snapshots[i] = scratch.trace(project)
    end
    return snapshots
end

local function sprite(snapshot, name)
    return H.target(snapshot, name or "Sprite1", false)
end

local function frames_with_options(project, count, options)
    options = options or {}
    options.frames = 0
    scratch.run(project, options)
    local snapshots = {}
    for i = 1, count do
        scratch.step(project)
        snapshots[i] = scratch.trace(project)
    end
    return snapshots
end

-- play_sound returns immediately; play_sound_until_done waits for duration.
do
    local project = H.project {
        sprites = { H.sprite {
            sounds = { { name = "beep", asset = "beep.wav", samples = 4410, rate = 44100, format = "wav" } },
            variables = { a = 0, b = 0, c = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:play_sound("beep")
                    self.vars.a = 1
                    self:play_sound_until_done("beep")
                    self.vars.b = 1
                    self:play_sound_until_done("missing")
                    self.vars.c = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).variables.a, 1, "play_sound immediate")
    H.eq(sprite(snapshots[1]).variables.b, 0, "play until done waits")
    H.eq(sprite(snapshots[3]).variables.b, 0, "play until done still waiting")
    H.eq(sprite(snapshots[4]).variables.b, 1, "play until done finished")
    H.eq(sprite(snapshots[4]).variables.c, 1, "missing sound does not wait")
end

-- Volume clamps to 0..100.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { a = 0, b = 0, c = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_volume(150)
                    self.vars.a = scratch.volume()
                    self:change_volume(-30)
                    self.vars.b = scratch.volume()
                    self:change_volume(-100)
                    self.vars.c = scratch.volume()
                    self:set_sound_effect("pitch", 1000)
                    self:change_sound_effect("pan", -200)
                    self:set_sound_effect("nonsense", 4)
                    self:clear_sound_effects()
                    self:stop_all_sounds()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.a, 100, "set volume clamps")
    H.eq(sprite(snapshot).variables.b, 70, "change volume")
    H.eq(sprite(snapshot).variables.c, 0, "change volume clamps")
end

-- Mouse, keyboard, loudness and username come from host inputs.
do
    local function inputs(frame)
        if frame == 1 then
            return {
                mouse_x = 10, mouse_y = 20, mouse_down = false,
                keys = { space = true }, loudness = 30, username = "Capy",
            }
        elseif frame == 2 then
            return {
                mouse_x = 11, mouse_y = 21, mouse_down = true,
                keys = { space = true, a = true }, loudness = 40, username = "Capy",
            }
        end
        return { mouse_x = 12, mouse_y = 22, keys = {}, loudness = 50, username = "Capy" }
    end
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                mx1 = 0, my1 = 0, md1 = true, space1 = false, any1 = false,
                mx2 = 0, my2 = 0, md2 = false, a2 = false, any2 = false,
                mx3 = 0, my3 = 0, md3 = false, a3 = false, any3 = false,
                loud = 0, user = "",
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.mx1 = scratch.mouse_x()
                    self.vars.my1 = scratch.mouse_y()
                    self.vars.md1 = scratch.mouse_down()
                    self.vars.space1 = scratch.key_pressed("space")
                    self.vars.any1 = scratch.key_pressed("any")
                    self.vars.loud = scratch.loudness()
                    self.vars.user = scratch.username()
                end),
                scratch.when_green_flag(function(self)
                    scratch.wait(0)
                    self.vars.mx2 = scratch.mouse_x()
                    self.vars.my2 = scratch.mouse_y()
                    self.vars.md2 = scratch.mouse_down()
                    self.vars.a2 = scratch.key_pressed("a")
                    self.vars.any2 = scratch.key_pressed("any")
                    scratch.wait(0)
                    self.vars.mx3 = scratch.mouse_x()
                    self.vars.my3 = scratch.mouse_y()
                    self.vars.md3 = scratch.mouse_down()
                    self.vars.a3 = scratch.key_pressed("a")
                    self.vars.any3 = scratch.key_pressed("any")
                end),
            },
        } },
    }
    local snapshots = frames_with_options(project, 3, { inputs = inputs })
    local first = sprite(snapshots[1]).variables
    H.eq(first.mx1, 12, "mouse x frame 0")
    H.eq(first.my1, 22, "mouse y frame 0")
    H.eq(first.md1, false, "mouse down frame 0")
    H.eq(first.space1, false, "space not pressed frame 0")
    H.eq(first.any1, false, "no key frame 0")
    H.eq(first.loud, 50, "loudness")
    H.eq(first.user, "Capy", "username")
    local second = sprite(snapshots[2]).variables
    H.eq(second.mx2, 10, "mouse x frame 1")
    H.eq(second.my2, 20, "mouse y frame 1")
    H.eq(second.md2, false, "mouse down frame 1")
    H.eq(second.a2, false, "key a not yet frame 1")
    H.eq(second.any2, true, "any key frame 1")
    local third = sprite(snapshots[3]).variables
    H.eq(third.mx3, 11, "mouse x frame 2")
    H.eq(third.my3, 21, "mouse y frame 2")
    H.eq(third.md3, true, "mouse down frame 2")
    H.eq(third.a3, true, "key a frame 2")
    H.eq(third.any3, true, "any key frame 2")
end

-- Timer is virtual seconds and reset_timer restarts it.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { t1 = 0, t2 = -1, t3 = -1 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.wait(0.1)
                    self.vars.t1 = scratch.timer()
                    scratch.reset_timer()
                    self.vars.t2 = scratch.timer()
                    scratch.wait(0)
                    self.vars.t3 = scratch.timer()
                end),
            },
        } },
    }
    local snapshots = frames(project, 6)
    H.near(sprite(snapshots[4]).variables.t1, 3 / 30, 1e-9, "timer after wait")
    H.near(sprite(snapshots[4]).variables.t2, 0, 1e-12, "reset timer")
    H.near(sprite(snapshots[5]).variables.t3, 1 / 30, 1e-9, "timer after reset")
end

-- Bounding-box sensing and distance.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Sprite1",
                variables = {
                    near = false, far = false, mouse = false, edge = false,
                    dist_near = 0, dist_far = 0, dist_mouse = 0,
                    touching_color = true, color_touching = true,
                },
                scripts = {
                    scratch.when_green_flag(function(self)
                        self.vars.near = self:touching("Near")
                        self.vars.far = self:touching("Far")
                        self.vars.mouse = self:touching("_mouse_")
                        self.vars.edge = self:touching("_edge_")
                        self.vars.dist_near = self:distance_to("Near")
                        self.vars.dist_far = self:distance_to("Far")
                        self.vars.dist_mouse = self:distance_to("_mouse_")
                        self.vars.touching_color = self:touching_color(0xFF0000)
                        self.vars.color_touching = self:color_touching_color(0xFF0000, 0x00FF00)
                    end),
                },
            },
            H.sprite { name = "Near", x = 80, y = 0, layer_order = 2 },
            H.sprite { name = "Far", x = 200, y = 0, layer_order = 3 },
        },
    }
    local snapshot = H.run(project, 1, { inputs = { mouse_x = 0, mouse_y = 0 } })
    local v = sprite(snapshot).variables
    H.eq(v.near, true, "touching near")
    H.eq(v.far, false, "touching far")
    H.eq(v.mouse, true, "touching mouse")
    H.eq(v.edge, false, "not touching edge")
    H.eq(v.dist_near, 80, "distance near")
    H.eq(v.dist_far, 200, "distance far")
    H.eq(v.dist_mouse, 0, "distance mouse")
    H.eq(v.touching_color, false, "touching color approximation")
    H.eq(v.color_touching, false, "color touching color approximation")
end

do
    local project = H.project {
        sprites = { H.sprite {
            name = "Sprite1",
            x = 200,
            variables = { edge = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.edge = self:touching("_edge_")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.edge, true, "touching edge")
end

-- Hidden sprites still touch the mouse pointer and the stage edge, matching
-- scratch-vm; sprite-to-sprite touching still requires both sprites visible.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Hidden",
                visible = false,
                x = 0, y = 0,
                variables = { mouse = false, edge = false, other = true },
                scripts = {
                    scratch.when_green_flag(function(self)
                        self.vars.mouse = self:touching("_mouse_")
                        self.vars.edge = self:touching("_edge_")
                        self.vars.other = self:touching("Other")
                    end),
                },
            },
            H.sprite { name = "Other", x = 0, y = 0, layer_order = 2 },
        },
    }
    local snapshot = H.run(project, 1, { inputs = { mouse_x = 0, mouse_y = 0 } })
    local v = sprite(snapshot, "Hidden").variables
    H.eq(v.mouse, true, "hidden sprite touches mouse pointer")
    H.eq(v.edge, false, "hidden sprite inside stage does not touch edge")
    H.eq(v.other, false, "hidden sprite does not touch visible sprite")
end

do
    local project = H.project {
        sprites = { H.sprite {
            name = "HiddenEdge",
            visible = false,
            x = 200,
            variables = { edge = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.edge = self:touching("_edge_")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot, "HiddenEdge").variables.edge, true, "hidden sprite touches edge")
end

-- Mouse-pointer touching tests the costume's pixels, not just its bounding box.
do
    local function square_costume()
        return {
            name = "square", asset = "hit-square.svg", resolution = 1,
            w = 100, h = 100, cx = 50, cy = 50,
        }
    end
    local project = H.project {
        sprites = { H.sprite {
            name = "Square",
            x = 0, y = 0,
            costumes = { square_costume() },
            variables = { hit = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.hit = self:touching("_mouse_")
                end),
            },
        } },
    }
    local center = H.run(project, 1, { inputs = { mouse_x = 0, mouse_y = 0 } })
    H.eq(sprite(center, "Square").variables.hit, true, "mouse on opaque pixel touches")
    local corner = H.run(project, 1, { inputs = { mouse_x = 40, mouse_y = 40 } })
    H.eq(sprite(corner, "Square").variables.hit, false, "mouse in transparent corner misses")
end

-- touching_color samples PNG costume pixels with scratch-render's 5-5-4
-- colour quantisation; SVG costumes have no colour data and stay false.
do
    local function png_costume(name, asset, w, h, cx, cy)
        return { name = name, asset = asset, resolution = 1, w = w, h = h, cx = cx, cy = cy }
    end
    local function probe_project(px, py)
        return H.project {
            sprites = {
                H.sprite {
                    name = "Quad",
                    x = 0, y = 0, layer_order = 1,
                    costumes = { png_costume("quad", "color-quad.png", 4, 4, 2, 2) },
                },
                H.sprite {
                    name = "Probe",
                    x = px, y = py, layer_order = 2,
                    costumes = { png_costume("white", "color-white.png", 1, 1, 0.5, 0.5) },
                    variables = { red = false, green = false, blue = false,
                        quant = false, near = false, color_touch = false },
                    scripts = {
                        scratch.when_green_flag(function(self)
                            self.vars.red = self:touching_color(0xFF0000)
                            self.vars.green = self:touching_color(0x00FF00)
                            self.vars.blue = self:touching_color(0x0000FF)
                            self.vars.quant = self:touching_color(0xF80000)
                            self.vars.near = self:touching_color(0xF70000)
                            self.vars.color_touch = self:color_touching_color(0xFFFFFF, 0xFF0000)
                        end),
                    },
                },
            },
        }
    end
    local red = sprite(H.run(probe_project(-1, 1), 1), "Probe").variables
    H.eq(red.red, true, "touching color red pixel")
    H.eq(red.green, false, "red pixel is not green")
    H.eq(red.blue, false, "red pixel is not blue")
    H.eq(red.quant, true, "colour match quantises red to 5 bits")
    H.eq(red.near, false, "colour match rejects the neighbouring red bucket")
    H.eq(red.color_touch, true, "white sprite touches red pixel")
    local green = sprite(H.run(probe_project(1, 1), 1), "Probe").variables
    H.eq(green.green, true, "touching color green pixel")
    H.eq(green.red, false, "green pixel is not red")
    local blue = sprite(H.run(probe_project(-1, -1), 1), "Probe").variables
    H.eq(blue.blue, true, "touching color blue pixel")
    local clear = sprite(H.run(probe_project(1, -1), 1), "Probe").variables
    H.eq(clear.red, false, "transparent pixel does not touch red")
    H.eq(clear.green, false, "transparent pixel does not touch green")
    H.eq(clear.blue, false, "transparent pixel does not touch blue")
end

-- touching_color samples the stage backdrop too.
do
    local project = H.project {
        stage = {
            costumes = { {
                name = "green", asset = "color-green.png", resolution = 1,
                w = 480, h = 360, cx = 240, cy = 180,
            } },
        },
        sprites = { H.sprite {
            name = "Probe",
            x = 0, y = 0,
            costumes = { {
                name = "white", asset = "color-white.png", resolution = 1,
                w = 1, h = 1, cx = 0.5, cy = 0.5,
            } },
            variables = { green = false, red = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.green = self:touching_color(0x00FF00)
                    self.vars.red = self:touching_color(0xFF0000)
                end),
            },
        } },
    }
    local v = sprite(H.run(project, 1), "Probe").variables
    H.eq(v.green, true, "touching color samples the stage backdrop")
    H.eq(v.red, false, "backdrop green is not red")
end

-- sensing_of reads target properties and variables.
do
    local project = H.project {
        stage = {
            costumes = { H.costume("b1", 480, 360), H.costume("b2", 480, 360) },
            current_costume = 1,
            variables = { score = 7 },
            volume = 90,
        },
        sprites = {
            H.sprite {
                name = "Sprite1",
                variables = {
                    x = 0, y = 0, dir = 0, costume = 0, costume_name = "",
                    size = 0, volume = 0, local_value = 0, missing = -1,
                    backdrop = 0, backdrop_name = "", stage_volume = 0,
                    stage_score = 0,
                },
                scripts = {
                    scratch.when_green_flag(function(self)
                        self.vars.x = scratch.of("x position", "Other")
                        self.vars.y = scratch.of("y position", "Other")
                        self.vars.dir = scratch.of("direction", "Other")
                        self.vars.costume = scratch.of("costume #", "Other")
                        self.vars.costume_name = scratch.of("costume name", "Other")
                        self.vars.size = scratch.of("size", "Other")
                        self.vars.volume = scratch.of("volume", "Other")
                        self.vars.local_value = scratch.of("local", "Other")
                        self.vars.missing = scratch.of("nothing", "Other")
                        self.vars.backdrop = scratch.of("backdrop #", "_stage_")
                        self.vars.backdrop_name = scratch.of("backdrop name", "_stage_")
                        self.vars.stage_volume = scratch.of("volume", "_stage_")
                        self.vars.stage_score = scratch.of("score", "_stage_")
                    end),
                },
            },
            H.sprite {
                name = "Other",
                x = 80,
                y = -20,
                direction = 45,
                size = 150,
                volume = 80,
                layer_order = 2,
                current_costume = 1,
                costumes = { H.costume("a", 100, 100), H.costume("b", 100, 100) },
                variables = { ["local"] = 5 },
            },
        },
    }
    local snapshot = H.run(project, 1)
    local v = sprite(snapshot).variables
    H.eq(v.x, 80, "of x position")
    H.eq(v.y, -20, "of y position")
    H.eq(v.dir, 45, "of direction")
    H.eq(v.costume, 2, "of costume number")
    H.eq(v.costume_name, "b", "of costume name")
    H.eq(v.size, 150, "of size")
    H.eq(v.volume, 80, "of volume")
    H.eq(v.local_value, 5, "of variable")
    H.eq(v.missing, 0, "of missing variable")
    H.eq(v.backdrop, 2, "of backdrop")
    H.eq(v.backdrop_name, "b2", "of backdrop name")
    H.eq(v.stage_volume, 90, "of stage volume")
    H.eq(v.stage_score, 7, "of stage variable")
end

-- ask_and_wait consumes a host answer and clears the question bubble.
do
    local asked = nil
    local project = H.project {
        sprites = { H.sprite {
            variables = { before = 0, after = 0, answer = "" },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.before = 1
                    scratch.ask_and_wait("Name?")
                    self.vars.after = 1
                    self.vars.answer = scratch.answer()
                end),
            },
        } },
    }
    local snapshots = frames_with_options(project, 2, {
        answer = function(question)
            asked = question
            return "Ada"
        end,
    })
    H.eq(asked, "Name?", "ask question")
    H.eq(sprite(snapshots[1]).variables.before, 1, "ask before")
    H.eq(sprite(snapshots[1]).variables.after, 0, "ask waits one frame")
    H.eq(sprite(snapshots[1]).say, "Name?", "question bubble")
    H.eq(sprite(snapshots[2]).variables.after, 1, "ask resumed")
    H.eq(sprite(snapshots[2]).variables.answer, "Ada", "answer reporter")
    H.eq(sprite(snapshots[2]).say, nil, "question bubble cleared")
end

-- current and days_since_2000 report clock values.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { year_ok = false, month_ok = false, days = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.year_ok = scratch.current("YEAR") == tonumber(os.date("%Y"))
                    self.vars.month_ok = scratch.current("MONTH") == tonumber(os.date("%m"))
                    self.vars.days = scratch.days_since_2000()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.year_ok, true, "current year")
    H.eq(sprite(snapshot).variables.month_ok, true, "current month")
    H.check(sprite(snapshot).variables.days > 0, "days since 2000")
end

print("PASS test_sound_sensing")

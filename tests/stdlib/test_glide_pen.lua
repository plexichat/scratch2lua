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

local function sprite(snapshot)
    return H.target(snapshot, "Sprite1", false)
end

-- Glide moves one third of the distance per frame at 30 fps.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:glide_to_xy(0.1, 100, 0)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.near(sprite(snapshots[1]).x, 0, 1e-9, "glide starts at origin")
    H.near(sprite(snapshots[2]).x, 100 / 3, 1e-9, "glide frame 2")
    H.near(sprite(snapshots[3]).x, 200 / 3, 1e-9, "glide frame 3")
    H.near(sprite(snapshots[4]).x, 100, 1e-9, "glide ends frame 4")
    H.eq(sprite(snapshots[4]).variables.done, 1, "glide caller continued")
end

-- Zero-duration glide jumps immediately.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:glide_to_xy(0, 30, 40)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).x, 30, "glide zero x")
    H.eq(sprite(snapshot).y, 40, "glide zero y")
end

-- glide_to captures another sprite's position at call time.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Sprite1",
                scripts = {
                    scratch.when_green_flag(function(self)
                        self:glide_to(0.1, "Sprite2")
                    end),
                },
            },
            H.sprite {
                name = "Sprite2",
                x = 40,
                y = 20,
                layer_order = 2,
            },
        },
    }
    local snapshot = H.run(project, 4)
    H.near(sprite(snapshot).x, 40, 1e-9, "glide to sprite x")
    H.near(sprite(snapshot).y, 20, 1e-9, "glide to sprite y")
end

-- Pen strokes record stage-space segments with color and size.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_pen_color(0xFF0000)
                    self:set_pen_size(2)
                    self:pen_down()
                    self:move(10)
                    self:change_pen_size(3)
                    self:move(10)
                    self:pen_up()
                    self:move(10)
                    self:set_pen_color_param("transparency", 50)
                    self:pen_down()
                    self:move(5)
                    self:stamp()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 4, "three pen segments and a stamp")
    H.eq(pen[1].color, 16711680, "pen red")
    H.eq(pen[1].size, 2, "pen size 2")
    H.eq(pen[1].x1, 0, "segment 1 start")
    H.eq(pen[1].x2, 10, "segment 1 end")
    H.eq(pen[2].size, 5, "pen size changed")
    H.eq(pen[2].x1, 10, "segment 2 start")
    H.eq(pen[2].x2, 20, "segment 2 end")
    H.eq(pen[3].x1, 30, "pen up skipped a segment")
    H.eq(pen[3].x2, 35, "segment 3 end")
    H.eq(pen[4].op, "stamp", "stamp descriptor")
    H.eq(pen[4].x, 35, "stamp x")
    H.eq(pen[4].costume, 1, "stamp costume")
end

-- Pen clear is recorded as an op after the draws it erases: the frame's pen
-- array is the op log the reference capture records, not the layer state.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                    self:stamp()
                    self:pen_clear()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 3, "pen clear keeps the frame's ops")
    H.eq(pen[1].op, "line", "segment before the clear")
    H.eq(pen[2].op, "stamp", "stamp before the clear")
    H.eq(pen[3].op, "clear", "pen clear op recorded")
end

-- Setting x through the property records a pen move.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self.x = 25
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 1, "property move pen segment")
    H.eq(pen[1].x2, 25, "property move x")
end

-- Pen size clamps to [1, 1200].
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_pen_size(0)
                    self:pen_down()
                    self:move(1)
                    self:change_pen_size(2000)
                    self:move(1)
                    self:set_pen_size(-5)
                    self:move(1)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(pen[1].size, 1, "minimum pen size")
    H.eq(pen[2].size, 1200, "maximum pen size")
    H.eq(pen[3].size, 1, "negative pen size clamps")
end

-- Deferred pen color params convert before a segment and invalidate the
-- set_pen_color cache.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_pen_color(0xFF0000)
                    self:set_pen_color_param("saturation", 0)
                    self:pen_down()
                    self:move(1)
                    self:set_pen_color_param("brightness", 50)
                    self:move(1)
                    self:set_pen_color(0xFF0000)
                    self:move(1)
                    self:set_pen_color_param("transparency", 50)
                    self:set_pen_color(0xFF0000)
                    self:move(1)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(pen[1].color, 16777215, "saturation zero draws white")
    H.eq(pen[2].color, 8355711, "brightness 50 draws gray")
    H.eq(pen[3].color, 16711680, "set_pen_color restores red after params")
    H.eq(pen[4].color, 16711680, "set_pen_color restores red after transparency")
    H.eq(pen[4].a, 1, "set_pen_color restores alpha after transparency")
end

-- Legacy shade and hue blocks alter the drawn color.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_pen_color(0xFF0000)
                    self:set_pen_shade(100)
                    self:pen_down()
                    self:move(1)
                    self:set_pen_shade(50)
                    self:set_pen_hue(0)
                    self:move(1)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.check(pen[1].color ~= 16711680, "legacy shade changes color")
    H.eq(pen[2].color, 16711680, "legacy hue zero restores red")
end

-- scratch.pen drawing helpers append geometry to the pen layer.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.pen.line(0, 0, 10, 0)
                    scratch.pen.triangle(0, 0, 10, 0, 0, 10)
                    scratch.pen.circle(0, 0, 5, 4)
                    scratch.pen.polygon(0, 0, 5, 4)
                    scratch.pen.text("hi", 1, 2, 3)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 13, "pen helpers segment count")
    H.eq(pen[1].x2, 10, "pen line end")
    H.eq(pen[13].text, "hi", "pen text descriptor")
    H.eq(pen[13].x, 1, "pen text x")
end

-- Renderer merge mode must not fold a reversed move into the previous line.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                    self:move(-5)
                    self:pen_up()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true, pen_merge = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 2, "reversed move keeps both segments")
    H.eq(pen[1].x1, 0, "first segment start")
    H.eq(pen[1].x2, 10, "first segment end")
    H.eq(pen[2].x1, 10, "second segment start")
    H.eq(pen[2].x2, 5, "second segment end")
end

-- Renderer merge mode folds a colinear forward move into the previous line.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                    self:move(5)
                    self:pen_up()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true, pen_merge = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 1, "colinear moves merge into one segment")
    H.eq(pen[1].x1, 0, "merged segment start")
    H.eq(pen[1].x2, 15, "merged segment end")
end

-- A color change breaks the merge tail instead of folding the next move in.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                    self:set_pen_color(0x00FF00)
                    self:move(5)
                    self:pen_up()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true, pen_merge = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 2, "color change keeps both segments")
    H.eq(pen[1].x2, 10, "first segment end before color change")
    H.eq(pen[2].x1, 10, "second segment start after color change")
    H.eq(pen[2].x2, 15, "second segment end after color change")
end

-- A frame reset clears the merge tail so a stamp at the start of the next
-- frame cannot be overwritten by a colinear move.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                    self:pen_up()
                    scratch.wait(0)
                    self:stamp()
                    self:pen_down()
                    self:move(5)
                    self:pen_up()
                end),
            },
        } },
    }
    local snapshots = {}
    scratch.run(project, {
        frames = 2,
        trace_pen = true,
        pen_merge = true,
        trace = function(snapshot) snapshots[#snapshots + 1] = snapshot end,
    })
    local pen = scratch.pen_entries(snapshots[2])
    H.eq(#pen, 2, "stamp and line after frame reset")
    H.eq(pen[1].op, "stamp", "stamp preserved after frame reset")
    H.eq(pen[1].x, 10, "stamp x preserved")
    H.eq(pen[2].op, "line", "line after stamp")
    H.eq(pen[2].x1, 10, "line starts at stamp")
    H.eq(pen[2].x2, 15, "line end after stamp")
end

print("PASS test_glide_pen")

local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function sprite(snapshot, name)
    return H.target(snapshot, name or "Sprite1", false)
end

-- Motion and direction primitives.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Sprite1",
                variables = {
                    x1 = 0, dir1 = 0, dir2 = 0, dir3 = 0, x2 = 0, y2 = 0,
                    x3 = 0, y3 = 0, x4 = 0, y4 = 0, x5 = 0, y5 = 0,
                    dx = 0, dy = 0,
                },
                scripts = {
                    scratch.when_green_flag(function(self)
                        self:move(10)
                        self.vars.x1 = self.x
                        self:turn_right(15)
                        self.vars.dir1 = self.direction
                        self:turn_left(30)
                        self.vars.dir2 = self.direction
                        self:point_in_direction(181)
                        self.vars.dir3 = self.direction
                        self:goto_xy(20, -30)
                        self.vars.x2 = self.x
                        self.vars.y2 = self.y
                        self:change_x(5)
                        self:change_y(10)
                        self.vars.x3 = self.x
                        self.vars.y3 = self.y
                        self:set_x(-7)
                        self:set_y(8)
                        self.vars.x4 = self.x
                        self.vars.y4 = self.y
                        self:goto_("Other")
                        self.vars.x5 = self.x
                        self.vars.y5 = self.y
                    end),
                },
            },
            H.sprite { name = "Other", x = 0, y = 0, layer_order = 2 },
        },
    }
    local snapshot = H.run(project, 1)
    local v = sprite(snapshot).variables
    H.eq(v.x1, 10, "move")
    H.eq(v.dir1, 105, "turn right")
    H.eq(v.dir2, 75, "turn left")
    H.eq(v.dir3, -179, "direction wraps")
    H.eq(v.x2, 20, "goto x")
    H.eq(v.y2, -30, "goto y")
    H.eq(v.x3, 25, "change x")
    H.eq(v.y3, -20, "change y")
    H.eq(v.x4, -7, "set x")
    H.eq(v.y4, 8, "set y")
    H.eq(v.x5, 0, "goto sprite x")
    H.eq(v.y5, 0, "goto sprite y")
end

-- move follows the current direction.
do
    local project = H.project {
        sprites = { H.sprite {
            direction = 0,
            variables = { x = 0, y = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:move(10)
                    self.vars.x = self.x
                    self.vars.y = self.y
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.near(sprite(snapshot).variables.x, 0, 1e-9, "direction 0 x")
    H.near(sprite(snapshot).variables.y, 10, 1e-9, "direction 0 y")
end

-- point_towards and mouse goto.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Sprite1",
                x = -7,
                y = 8,
                variables = { dir = 0, x = 0, y = 0 },
                scripts = {
                    scratch.when_green_flag(function(self)
                        self:point_towards("Other")
                        self.vars.dir = self.direction
                        self:goto_("_mouse_")
                        self.vars.x = self.x
                        self.vars.y = self.y
                    end),
                },
            },
            H.sprite { name = "Other", x = 0, y = 0, layer_order = 2 },
        },
    }
    local snapshot = H.run(project, 1, { inputs = { mouse_x = 3, mouse_y = 4 } })
    local v = sprite(snapshot).variables
    H.near(v.dir, 90 - math.atan(-8, 7) * 180 / math.pi, 1e-9, "point towards")
    H.eq(v.x, 3, "goto mouse x")
    H.eq(v.y, 4, "goto mouse y")
end

-- Bounce off the right edge.
do
    local project = H.project {
        sprites = { H.sprite {
            x = 240,
            y = 0,
            direction = 90,
            variables = { x = 0, dir = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:bounce_on_edge()
                    self.vars.x = self.x
                    self.vars.dir = self.direction
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.x, 190, "bounce fences x")
    H.eq(sprite(snapshot).variables.dir, -90, "bounce direction")
end

-- A sprite away from the edge does not bounce.
do
    local project = H.project {
        sprites = { H.sprite {
            x = 0,
            y = 0,
            direction = 90,
            variables = { x = 0, dir = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:bounce_on_edge()
                    self.vars.x = self.x
                    self.vars.dir = self.direction
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.x, 0, "no bounce x")
    H.eq(sprite(snapshot).variables.dir, 90, "no bounce direction")
end

-- Axis-aware coordinate writes preserve signed zero, Lua 5.4 subtypes, and
-- NaN normalization on both the moved and the untouched coordinate.
do
    local project = H.project {
        sprites = { H.sprite {
            x = -0.0,
            y = 0,
            variables = { x_pos_zero = false, x_subtype = false,
                y_zero_pos = false, y_subtype = false,
                x_kept_neg = false, x_kept_subtype = false,
                nan_y = 0, nan_x = 0, set_y_nan = 0, prop_y_nan = 0,
                prop_x_nan = 0, set_x_nan = 0, set_x_neg = false, set_y_neg = false,
                str_y = 0, str_float = 0, str_zero = 0, num_str = "",
                api_x_pos = false, api_y_float = false,
                change_x_api = 0, change_y_api = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    local st = self.__state
                    self:change_x(0)
                    self.vars.x_pos_zero = (1 / st.x) > 0
                    st.x = 5
                    self:change_x(0.0)
                    self.vars.x_subtype = math.type == nil or math.type(st.x) == "float"
                    st.x = -0.0
                    self:change_y(1)
                    self.vars.x_kept_neg = (1 / st.x) < 0
                    st.x = 5.0
                    self:change_y(1)
                    self.vars.x_kept_subtype = math.type == nil or math.type(st.x) == "float"
                    st.y = -0.0
                    self:change_y(0)
                    self.vars.y_zero_pos = (1 / st.y) > 0
                    st.y = 5
                    self:change_y(0.0)
                    self.vars.y_subtype = math.type == nil or math.type(st.y) == "float"
                    st.x = 1
                    st.y = 0 / 0
                    self:change_x(1)
                    self.vars.nan_y = st.y
                    st.y = 1
                    st.x = 0 / 0
                    self:change_y(1)
                    self.vars.nan_x = st.x
                    st.y = 0 / 0
                    self:set_x(5)
                    self.vars.set_y_nan = st.y
                    st.y = 0 / 0
                    self.x = 7
                    self.vars.prop_y_nan = st.y
                    st.x = 0 / 0
                    self.y = 7
                    self.vars.prop_x_nan = st.x
                    st.x = 0 / 0
                    self:set_y(5)
                    self.vars.set_x_nan = st.x
                    st.x = 0.0
                    self:set_x(-0.0)
                    self.vars.set_x_neg = (1 / st.x) < 0
                    st.y = 0.0
                    self:set_y(-0.0)
                    self.vars.set_y_neg = (1 / st.y) < 0
                    st.y = "5"
                    self:set_x(7)
                    self.vars.str_y = st.y
                    st.y = "5.0"
                    self:set_x(7)
                    self.vars.str_float = st.y
                    st.y = "abc"
                    self:set_x(7)
                    self.vars.str_zero = st.y
                    st.y = "5"
                    self:change_x(1)
                    self.vars.num_str = st.y
                    st.x = -0.0
                    scratch.change_x(0)
                    self.vars.api_x_pos = (1 / st.x) > 0
                    st.y = 5
                    scratch.change_y(0.0)
                    self.vars.api_y_float = math.type == nil or math.type(st.y) == "float"
                    st.x = 0
                    st.y = 0
                    scratch.change_x(4)
                    scratch.change_y(6)
                    self.vars.change_x_api = st.x
                    self.vars.change_y_api = st.y
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local v = sprite(snapshot).variables
    H.eq(v.x_pos_zero, true, "change_x writes +0 over -0")
    H.eq(v.x_subtype, true, "change_x writes float subtype")
    H.eq(v.x_kept_neg, true, "change_y keeps x signed zero")
    H.eq(v.x_kept_subtype, true, "change_y keeps x subtype")
    H.eq(v.y_zero_pos, true, "change_y writes +0 over -0")
    H.eq(v.y_subtype, true, "change_y writes float subtype")
    H.eq(v.nan_y, 0, "change_x normalizes NaN y")
    H.eq(v.nan_x, 0, "change_y normalizes NaN x")
    H.eq(v.set_y_nan, 0, "set_x normalizes NaN y")
    H.eq(v.prop_y_nan, 0, "x property setter normalizes NaN y")
    H.eq(v.prop_x_nan, 0, "y property setter normalizes NaN x")
    H.eq(v.set_x_nan, 0, "set_y normalizes NaN x")
    H.eq(v.set_x_neg, true, "set_x writes -0 over +0")
    H.eq(v.set_y_neg, true, "set_y writes -0 over +0")
    H.eq(v.str_y, 5, "set_x coerces numeric string y")
    H.eq(v.str_float, 5.0, "set_x keeps float string y")
    H.eq(v.str_zero, 0, "set_x coerces nonnumeric string y to 0")
    H.eq(v.num_str, "5", "numeric change_x leaves string y untouched")
    H.eq(v.api_x_pos, true, "scratch.change_x writes +0 over -0")
    H.eq(v.api_y_float, true, "scratch.change_y writes float subtype")
    H.eq(v.change_x_api, 4, "scratch.change_x moves x")
    H.eq(v.change_y_api, 6, "scratch.change_y moves y")
end

-- Pen-active axis moves record the same segment and hash as goto_xy.
do
    local function run(body)
        local project = H.project {
            sprites = { H.sprite {
                scripts = { scratch.when_green_flag(function(self)
                    self:set_pen_color(0xFF0000)
                    self:pen_down()
                    body(self)
                    self:pen_up()
                end) },
            } },
        }
        return H.run(project, 1, { trace_pen = true })
    end
    local axis_x = run(function(self) self:change_x(10) end)
    local control_x = run(function(self) self:goto_xy(10, 0) end)
    local pen_x = scratch.pen_entries(axis_x)
    H.eq(#pen_x, 1, "change_x records one pen segment")
    H.eq(pen_x[1].x1, 0, "change_x segment start x")
    H.eq(pen_x[1].x2, 10, "change_x segment end x")
    H.eq(pen_x[1].y1, 0, "change_x segment start y")
    H.eq(pen_x[1].y2, 0, "change_x segment end y")
    H.eq(type(axis_x.pen_hash), "number", "change_x pen hash present")
    H.eq(axis_x.pen_hash, control_x.pen_hash, "change_x pen hash matches goto_xy")
    H.eq(axis_x.pen_count, control_x.pen_count, "change_x pen count matches goto_xy")
    local axis_y = run(function(self) self:change_y(10) end)
    local control_y = run(function(self) self:goto_xy(0, 10) end)
    local pen_y = scratch.pen_entries(axis_y)
    H.eq(#pen_y, 1, "change_y records one pen segment")
    H.eq(pen_y[1].x1, 0, "change_y segment start x")
    H.eq(pen_y[1].x2, 0, "change_y segment end x")
    H.eq(pen_y[1].y1, 0, "change_y segment start y")
    H.eq(pen_y[1].y2, 10, "change_y segment end y")
    H.eq(axis_y.pen_hash, control_y.pen_hash, "change_y pen hash matches goto_xy")
    H.eq(axis_y.pen_count, control_y.pen_count, "change_y pen count matches goto_xy")
end

-- Colinear change_x moves merge into one segment in pen merge mode.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:change_x(10)
                    self:change_x(5)
                    self:pen_up()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true, pen_merge = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 1, "colinear change_x moves merge")
    H.eq(pen[1].x1, 0, "merged change_x start")
    H.eq(pen[1].x2, 15, "merged change_x end")
end

-- Fencing clamps the untouched coordinate too, even with an axis write.
do
    local previous_fencing = scratch.config.fencing
    scratch.config.fencing = true
    local project = H.project {
        sprites = { H.sprite {
            x = 0,
            y = 1000,
            variables = { clamped_y = 0, clamped_x = 0,
                lower_y = 0, lower_x = 0, in_bounds_y_neg = false,
                moved_x_float = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    local st = self.__state
                    self:change_x(1)
                    self.vars.clamped_y = st.y
                    st.x = 1000
                    st.y = 0
                    self:change_y(1)
                    self.vars.clamped_x = st.x
                    st.x = 0
                    st.y = -1000
                    self:change_x(1)
                    self.vars.lower_y = st.y
                    st.x = -1000
                    st.y = 0
                    self:change_y(1)
                    self.vars.lower_x = st.x
                    st.x = 0
                    st.y = -0.0
                    self:change_x(1)
                    self.vars.in_bounds_y_neg = (1 / st.y) < 0
                    st.x = 5
                    self:change_x(0.0)
                    self.vars.moved_x_float = math.type == nil or math.type(st.x) == "float"
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    scratch.config.fencing = previous_fencing
    local v = sprite(snapshot).variables
    H.eq(v.clamped_y, 215, "change_x fences untouched y")
    H.eq(v.clamped_x, 275, "change_y fences untouched x")
    H.eq(v.lower_y, -215, "change_x fences untouched lower y")
    H.eq(v.lower_x, -275, "change_y fences untouched lower x")
    H.eq(v.in_bounds_y_neg, true, "fencing keeps untouched signed zero in bounds")
    H.eq(v.moved_x_float, true, "fencing writes moved float subtype")
end

print("PASS test_motion")

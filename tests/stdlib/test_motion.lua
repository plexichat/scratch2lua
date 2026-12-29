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
                nan_y = 0, nan_x = 0, set_y_nan = 0, prop_y_nan = 0 },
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
end

-- Fencing clamps the untouched coordinate too, even with an axis write.
do
    scratch.config.fencing = true
    local project = H.project {
        sprites = { H.sprite {
            x = 0,
            y = 1000,
            variables = { clamped_y = 0, clamped_x = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    local st = self.__state
                    self:change_x(1)
                    self.vars.clamped_y = st.y
                    st.x = 1000
                    st.y = 0
                    self:change_y(1)
                    self.vars.clamped_x = st.x
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    scratch.config.fencing = false
    local v = sprite(snapshot).variables
    H.eq(v.clamped_y, 215, "change_x fences untouched y")
    H.eq(v.clamped_x, 275, "change_y fences untouched x")
end

print("PASS test_motion")

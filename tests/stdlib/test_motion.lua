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

print("PASS test_motion")

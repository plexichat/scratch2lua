local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

-- Clones copy variables/lists/position/size/effects/pen state by value.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { n = 0 },
            lists = { items = { 0 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.n = 5
                    self.lists.items[1] = 7
                    self.x = 10
                    self.size = 150
                    self:set_effect("ghost", 20)
                    self:pen_down()
                    self:set_pen_color(0xFF0000)
                    self:create_clone("_myself_")
                    scratch.wait(0)
                    self.vars.n = 6
                    self.lists.items[1] = 8
                    self.x = 11
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2, { trace_pen = true })
    local original = H.target(snapshot, "Sprite1", false)
    local clone = H.target(snapshot, "Sprite1", true)
    H.eq(clone.variables.n, 5, "clone copied variable")
    H.eq(clone.lists.items[1], 7, "clone copied list")
    H.eq(clone.x, 10, "clone copied x")
    H.eq(clone.size, 150, "clone copied size")
    H.eq(clone.effects.ghost, 20, "clone copied effects")
    H.eq(clone.pen_down, true, "clone copied pen state")
    H.eq(original.variables.n, 6, "original variable changed")
    H.eq(original.lists.items[1], 8, "original list changed")
    H.eq(original.x, 11, "original x changed")
end

-- Clone hat runs on the clone, in the frame the clone is created.
do
    local project = H.project {
        stage = { variables = { seen = 0 } },
        sprites = { H.sprite {
            variables = { cloned = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    self.vars.cloned = 1
                    self.x = 50
                    scratch.stage.vars.seen = scratch.stage.vars.seen + 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(snapshot.clones, 1, "clone created")
    H.eq(H.target(snapshot, "Sprite1", true).variables.cloned, 1, "clone hat ran")
    H.eq(H.target(snapshot, "Sprite1", true).x, 50, "clone hat changed clone")
    H.eq(H.stage(snapshot).variables.seen, 1, "clone hat saw clone")
    H.eq(H.target(snapshot, "Sprite1", false).x, 0, "original unchanged")
end

-- delete_clone removes the clone and stops its threads.
do
    local project = H.project {
        stage = { variables = { seen = 0 } },
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    scratch.stage.vars.seen = scratch.stage.vars.seen + 1
                    self:delete_clone()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(snapshot.clones, 0, "clone deleted")
    H.eq(H.stage(snapshot).variables.seen, 1, "clone hat ran before deletion")
end

-- Deleting a clone frees clone capacity for later frames.
do
    local project = H.project {
        stage = { variables = { seen = 0 } },
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    while true do
                        self:create_clone("_myself_")
                        scratch.yield()
                    end
                end),
                scratch.when_cloned(function(self)
                    scratch.stage.vars.seen = scratch.stage.vars.seen + 1
                    self:delete_clone()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 5)
    H.eq(snapshot.clones, 0, "all short-lived clones deleted")
    H.eq(H.stage(snapshot).variables.seen, 5, "one clone per frame")
end

-- Clone limit is 300 active clones.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    while true do
                        self:create_clone("_myself_")
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local snapshot = H.run(project, 305)
    H.eq(snapshot.clones, 300, "clone limit")
    H.eq(#snapshot.targets, 302, "stage and original plus 300 clones")
end

-- Clone movement uses the copied pen state.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:set_pen_color(0xFF0000)
                    self:set_pen_size(3)
                    self:create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    self:move(10)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    local pen = scratch.pen_entries(snapshot)
    H.eq(#pen, 1, "clone drew one segment")
    H.eq(pen[1].color, 16711680, "clone pen color")
    H.eq(pen[1].size, 3, "clone pen size")
    H.eq(pen[1].x1, 0, "clone pen start")
    H.eq(pen[1].x2, 10, "clone pen end")
end

-- Very large lists are shared with clones instead of being duplicated.
do
    local big = {}
    for i = 1, 10001 do
        big[i] = i
    end
    local original_big
    local project = H.project {
        sprites = { H.sprite {
            variables = { shared = 0 },
            lists = { big = big },
            scripts = {
                scratch.when_green_flag(function(self)
                    original_big = self.lists.big
                    self:create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    self.vars.shared = self.lists.big == original_big and 1 or 0
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(H.target(snapshot, "Sprite1", true).variables.shared, 1,
        "large list shared with clone")
    H.eq(H.target(snapshot, "Sprite1", false).variables.shared, 0,
        "original clone flag unchanged")
end

print("PASS test_clone")

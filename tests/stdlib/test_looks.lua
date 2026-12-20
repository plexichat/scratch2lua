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

-- say persists; say_for clears after its duration.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:say("hello")
                    while true do
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    for i = 1, 5 do
        H.eq(sprite(snapshots[i]).say, "hello", "say persists frame " .. i)
    end
end

do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:say("persistent")
                end),
            },
        } },
    }
    local snapshots = frames(project, 3)
    H.eq(sprite(snapshots[3]).say, "persistent", "say persists after thread ends")
end

do
    local project = H.project {
        sprites = { H.sprite {
            variables = { done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:say_for("temporary", 0.1)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).say, "temporary", "say_for frame 1")
    H.eq(sprite(snapshots[3]).say, "temporary", "say_for frame 3")
    H.eq(sprite(snapshots[4]).say, nil, "say_for clears frame 4")
    H.eq(sprite(snapshots[4]).variables.done, 1, "say_for continued")
end

do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:think("thinking")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    H.eq(sprite(snapshot).say, "thinking", "think bubble text")
end

-- Costume switching by name, number, next and previous.
do
    local project = H.project {
        sprites = { H.sprite {
            costumes = {
                H.costume("a", 100, 100),
                H.costume("b", 100, 100),
                H.costume("c", 100, 100),
            },
            variables = { n1 = 0, n2 = 0, n3 = 0, n4 = 0, name = "" },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:switch_costume("b")
                    self.vars.n1 = self.costume_number
                    self:switch_costume(3)
                    self.vars.n2 = self.costume_number
                    self:next_costume()
                    self.vars.n3 = self.costume_number
                    self:switch_costume("previous costume")
                    self.vars.n4 = self.costume_number
                    self.vars.name = self.costume_name
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.n1, 2, "costume by name")
    H.eq(target.variables.n2, 3, "costume by number")
    H.eq(target.variables.n3, 1, "next costume wraps")
    H.eq(target.variables.n4, 3, "previous costume wraps")
    H.eq(target.variables.name, "c", "costume name")
    H.eq(target.costume, 3, "trace costume number")
end

-- Backdrop switching on the stage.
do
    local project = H.project {
        stage = {
            costumes = { H.costume("b1", 480, 360), H.costume("b2", 480, 360), H.costume("b3", 480, 360) },
            variables = { n1 = 0, n2 = 0, n3 = 0, name = "" },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage:switch_backdrop("b2")
                    stage.vars.n1 = stage.backdrop_number
                    stage:next_backdrop()
                    stage.vars.n2 = stage.backdrop_number
                    stage:switch_backdrop(1)
                    stage.vars.n3 = stage.backdrop_number
                    stage.vars.name = stage.backdrop_name
                end),
            },
        },
    }
    local snapshot = H.run(project, 1)
    local stage = H.stage(snapshot)
    H.eq(stage.variables.n1, 2, "backdrop by name")
    H.eq(stage.variables.n2, 3, "next backdrop")
    H.eq(stage.variables.n3, 1, "backdrop by number")
    H.eq(stage.variables.name, "b1", "backdrop name")
    H.eq(stage.costume, 1, "trace backdrop number")
end

-- Sizes clamp relative to costume dimensions.
do
    local project = H.project {
        sprites = { H.sprite {
            costumes = { H.costume("c", 100, 100) },
            variables = { small = 0, large = 0, changed = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_size(1)
                    self.vars.small = self.size
                    self:set_size(1000)
                    self.vars.large = self.size
                    self:change_size(-10)
                    self.vars.changed = self.size
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.small, 5, "minimum size")
    H.eq(target.variables.large, 540, "maximum size")
    H.eq(target.variables.changed, 530, "change size")
    H.eq(target.size, 530, "trace size")
end

-- Graphic effects clamp.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_effect("ghost", 200)
                    self:set_effect("brightness", -200)
                    self:change_effect("color", 10)
                    self:change_effect("nonsense", 5)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local effects = sprite(snapshot).effects
    H.eq(effects.ghost, 100, "ghost clamps to 100")
    H.eq(effects.brightness, -100, "brightness clamps to -100")
    H.eq(effects.color, 10, "color effect")
end

do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:set_effect("ghost", 20)
                    self:clear_graphic_effects()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(next(sprite(snapshot).effects), nil, "clear graphic effects")
end

-- Layer order changes are reflected in trace target order.
do
    local project = H.project {
        sprites = {
            H.sprite { name = "A", layer_order = 1, scripts = {
                scratch.when_green_flag(function(self) self:go_to_front_back("front") end),
            } },
            H.sprite { name = "B", layer_order = 2 },
            H.sprite { name = "C", layer_order = 3 },
        },
    }
    local snapshot = H.run(project, 1)
    H.eq(snapshot.targets[2].name, "B", "go to front order 1")
    H.eq(snapshot.targets[3].name, "C", "go to front order 2")
    H.eq(snapshot.targets[4].name, "A", "go to front order 3")
end

do
    local project = H.project {
        sprites = {
            H.sprite { name = "A", layer_order = 1, scripts = {
                scratch.when_green_flag(function(self) self:go_forward_backward("forward", 1) end),
            } },
            H.sprite { name = "B", layer_order = 2 },
            H.sprite { name = "C", layer_order = 3 },
        },
    }
    local snapshot = H.run(project, 1)
    H.eq(snapshot.targets[2].name, "B", "forward order 1")
    H.eq(snapshot.targets[3].name, "A", "forward order 2")
    H.eq(snapshot.targets[4].name, "C", "forward order 3")
end

do
    local project = H.project {
        sprites = {
            H.sprite { name = "A", layer_order = 1 },
            H.sprite { name = "B", layer_order = 2, scripts = {
                scratch.when_green_flag(function(self) self:go_forward_backward(1) end),
            } },
            H.sprite { name = "C", layer_order = 3 },
        },
    }
    local snapshot = H.run(project, 1)
    H.eq(snapshot.targets[2].name, "A", "one-arg forward order 1")
    H.eq(snapshot.targets[3].name, "C", "one-arg forward order 2")
    H.eq(snapshot.targets[4].name, "B", "one-arg forward order 3")
end

-- show/hide control visibility.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:hide()
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).visible, false, "hide")
end

print("PASS test_looks")

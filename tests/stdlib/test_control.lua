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

local function sprite_of(snapshot)
    return H.target(snapshot, "Sprite1", false)
end

-- Native numeric for loop: one iteration per frame, loop exits on the next frame.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { n = 0, done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    for i = 1, 3 do
                        self.vars.n = i
                        scratch.yield()
                    end
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite_of(snapshots[1]).variables.n, 1, "for frame 1")
    H.eq(sprite_of(snapshots[2]).variables.n, 2, "for frame 2")
    H.eq(sprite_of(snapshots[3]).variables.n, 3, "for frame 3")
    H.eq(sprite_of(snapshots[4]).variables.n, 3, "for frame 4")
    H.eq(sprite_of(snapshots[4]).variables.done, 1, "for exits on frame 4")
end

-- while loop.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { i = 0, done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    while self.vars.i < 3 do
                        self.vars.i = self.vars.i + 1
                        scratch.yield()
                    end
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 4)
    H.eq(sprite_of(snapshots[1]).variables.i, 1, "while 1")
    H.eq(sprite_of(snapshots[3]).variables.i, 3, "while 3")
    H.eq(sprite_of(snapshots[3]).variables.done, 0, "while not done yet")
    H.eq(sprite_of(snapshots[4]).variables.done, 1, "while done")
end

-- repeat_until compatibility helper checks the condition before the body.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { ran = 0, done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.repeat_until(function() return true end, function()
                        self.vars.ran = self.vars.ran + 1
                    end)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite_of(snapshot).variables.ran, 0, "repeat_until pre-check")
    H.eq(sprite_of(snapshot).variables.done, 1, "repeat_until completes immediately")
end

-- wait_until yields while false and continues on the frame it becomes true.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { flag = 0, done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.wait_until(function() return self.vars.flag == 1 end)
                    self.vars.done = 1
                end),
                scratch.when_green_flag(function(self)
                    if self.vars.flag < 1 then
                        self.vars.flag = self.vars.flag + 1
                    end
                end),
            },
        } },
    }
    local snapshots = frames(project, 3)
    H.eq(sprite_of(snapshots[1]).variables.done, 0, "wait_until waits frame 1")
    H.eq(sprite_of(snapshots[1]).variables.flag, 1, "flag is set frame 1")
    H.eq(sprite_of(snapshots[2]).variables.done, 1, "wait_until continues frame 2")
end

-- wait timing at 30 fps.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { zero = 0, tenth = 0, half = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.wait(0)
                    self.vars.zero = scratch.timer()
                    scratch.wait(0.1)
                    self.vars.tenth = scratch.timer()
                    scratch.wait(0.5)
                    self.vars.half = scratch.timer()
                end),
            },
        } },
    }
    local snapshots = frames(project, 22)
    H.near(sprite_of(snapshots[2]).variables.zero, 1 / 30, 1e-9,
        "wait(0) continues on frame 2")
    H.near(sprite_of(snapshots[5]).variables.tenth, 4 / 30, 1e-9,
        "wait(0.1) continues on frame 5")
    H.near(sprite_of(snapshots[20]).variables.half, 19 / 30, 1e-9,
        "wait(0.5) continues on frame 20")
end

-- if / elseif / else.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { result = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.result = 0
                    if self.x > 0 then
                        self.vars.result = 1
                    elseif self.x < 0 then
                        self.vars.result = 2
                    else
                        self.vars.result = 3
                    end
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite_of(snapshot).variables.result, 3, "if/else")
end

-- stop_all stops every thread and removes clones.
do
    local project = H.project {
        stage = {
            variables = { stage_ticks = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    while true do
                        stage.vars.stage_ticks = stage.vars.stage_ticks + 1
                        scratch.yield()
                    end
                end),
            },
        },
        sprites = { H.sprite {
            variables = { ticks = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    while true do
                        self.vars.ticks = self.vars.ticks + 1
                        if self.vars.ticks == 2 then
                            self:create_clone("_myself_")
                            scratch.stop_all()
                        end
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local snapshot = H.run(project, 5)
    H.eq(H.stage(snapshot).variables.stage_ticks, 2, "stop_all stops stage thread")
    H.eq(sprite_of(snapshot).variables.ticks, 2, "stop_all stops sprite thread")
    H.eq(snapshot.clones, 0, "stop_all removes clones")
end

-- stop_this_script inside a procedure ends that procedure and resumes the
-- caller after the call (scratch-vm Thread.stopThisScript pops to the
-- enclosing procedures_call and goToNextBlock's; only a stop with no
-- procedure frame left ends the thread). Mast 3D's triangle filler depends
-- on this: it stops mid-fill and the render thread has to carry on.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { before = 0, after = 0, inside = 0 },
            procedures = {
                inner = {
                    proccode = "inner",
                    params = {},
                    warp = false,
                    body = function(self)
                        self.vars.before = 1
                        scratch.stop_this_script()
                        self.vars.inside = 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:inner()
                    self.vars.after = 2
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    local sprite = sprite_of(snapshot)
    H.eq(sprite.variables.before, 1, "stop_this ran before")
    H.eq(sprite.variables.inside, 0, "stop_this skipped the rest of the procedure")
    H.eq(sprite.variables.after, 2, "stop_this resumed the caller after the call")
end

-- stop_this_script at script top level ends only that script.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { a = 0, b = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.a = 1
                    scratch.stop_this_script()
                    self.vars.a = 2
                end),
                scratch.when_green_flag(function(self)
                    self.vars.b = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    H.eq(sprite_of(snapshot).variables.a, 1, "stop_this top level")
    H.eq(sprite_of(snapshot).variables.b, 1, "other script survives stop_this")
end

-- stop_other_scripts stops siblings of the same target only.
do
    local project = H.project {
        stage = {
            variables = { stage_ticks = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    while true do
                        stage.vars.stage_ticks = stage.vars.stage_ticks + 1
                        scratch.yield()
                    end
                end),
            },
        },
        sprites = { H.sprite {
            variables = { other = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    while true do
                        if self.vars.other == 1 then
                            scratch.stop_other_scripts()
                        end
                        scratch.yield()
                    end
                end),
                scratch.when_green_flag(function(self)
                    while true do
                        self.vars.other = self.vars.other + 1
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local snapshots = frames(project, 3)
    H.eq(sprite_of(snapshots[1]).variables.other, 1, "sibling frame 1")
    H.eq(sprite_of(snapshots[2]).variables.other, 1, "sibling stopped frame 2")
    H.eq(H.stage(snapshots[3]).variables.stage_ticks, 3, "stage thread survives")
end

-- Compatibility repeat_/forever/while_/for_each callbacks.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { sum = 0, i = 0, done = 0 },
            lists = { items = { 2, 4, 6 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.repeat_(3, function()
                        self.vars.sum = self.vars.sum + 1
                    end)
                    scratch.for_each("i", "items", function()
                        self.vars.sum = self.vars.sum + self.vars.i
                    end)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 8)
    H.eq(sprite_of(snapshot).variables.sum, 15, "compat loops sum")
    H.eq(sprite_of(snapshot).variables.done, 1, "compat loops done")
end

print("PASS test_control")

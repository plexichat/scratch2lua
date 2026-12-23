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

-- A non-warp procedure runs natively; the emitted yield controls frame timing.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { count = 0, done = 0 },
            procedures = {
                up = {
                    proccode = "up %s",
                    params = { { name = "times", type = "number", default = "" } },
                    warp = false,
                    body = function(self, times)
                        for _ = 1, times do
                            self.vars.count = self.vars.count + 1
                            scratch.yield()
                        end
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:up(3)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).variables.count, 1, "procedure frame 1")
    H.eq(sprite(snapshots[3]).variables.count, 3, "procedure frame 3")
    H.eq(sprite(snapshots[3]).variables.done, 0, "procedure not done")
    H.eq(sprite(snapshots[4]).variables.done, 1, "caller continues after procedure")
end

-- A wait inside a non-warp procedure blocks the caller.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { started = 0, finished = 0, after = 0 },
            procedures = {
                pause = {
                    proccode = "pause",
                    params = {},
                    warp = false,
                    body = function(self)
                        self.vars.started = 1
                        scratch.wait(0.1)
                        self.vars.finished = 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pause()
                    self.vars.after = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).variables.started, 1, "procedure wait started")
    H.eq(sprite(snapshots[3]).variables.finished, 0, "procedure still waiting")
    H.eq(sprite(snapshots[4]).variables.finished, 1, "procedure wait finished")
    H.eq(sprite(snapshots[4]).variables.after, 1, "caller continued same frame")
end

-- Warp procedures suppress loop yields.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { count = 0, done = 0 },
            procedures = {
                fast = {
                    proccode = "fast",
                    params = {},
                    warp = true,
                    body = function(self)
                        scratch.repeat_(1000, function(self)
                            self.vars.count = self.vars.count + 1
                        end)
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:fast()
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 2)
    H.eq(sprite(snapshots[1]).variables.count, 1000, "warp loop completed in one frame")
    H.eq(sprite(snapshots[1]).variables.done, 1, "warp caller continued")
    H.eq(sprite(snapshots[2]).variables.count, 1000, "warp loop stays complete")
    H.eq(sprite(snapshots[2]).variables.done, 1, "warp caller stays done")
end

-- The warp budget is wall-clock, like scratch-vm's: a block that finishes
-- quickly keeps the frame however many iterations it runs, and the broadcast
-- receiver still runs inside that same frame. A loop that spends the whole
-- 500 ms budget yields instead (Mast 3D's OBJ cache is the real-world case;
-- a time-based assertion here would sleep the suite for half a second).
do
    local project = H.project {
        stage = { variables = { handled = 0 } },
        sprites = {
            H.sprite {
                name = "Engine",
                variables = { count = 0, done = 0 },
                procedures = {
                    spin = {
                        proccode = "spin",
                        params = {},
                        warp = true,
                        body = function(self)
                            scratch.repeat_(1000, function(self)
                                self.vars.count = self.vars.count + 1
                            end)
                        end,
                    },
                },
                scripts = {
                    scratch.when_green_flag(function(self)
                        scratch.broadcast("started")
                        self:spin()
                        self.vars.done = 1
                    end),
                },
            },
            H.sprite {
                name = "Listener",
                scripts = {
                    scratch.when_broadcast("started", function()
                        scratch.stage.vars.handled = 1
                    end),
                },
            },
        },
    }
    scratch.config.misc_limits = true
    local snapshots = frames(project, 2)
    scratch.config.misc_limits = false
    local first = H.target(snapshots[1], "Engine")
    H.eq(first.variables.count, 1000, "a fast warp loop runs to completion")
    H.eq(first.variables.done, 1, "warp caller continued in the same frame")
    H.eq(H.stage(snapshots[1]).variables.handled, 1, "receiver ran in the same frame")
    H.eq(H.target(snapshots[2], "Engine").variables.count, 1000, "warp loop stays complete")
end

-- Non-warp recursion yields once per recursive call.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { depth = 0, unwind = 0 },
            procedures = {
                down = {
                    proccode = "down %s",
                    params = { { name = "n", type = "number", default = "" } },
                    warp = false,
                    body = function(self, n)
                        self.vars.depth = self.vars.depth + 1
                        if n > 0 then
                            self:down(n - 1)
                        end
                        self.vars.unwind = self.vars.unwind + 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:down(3)
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).variables.depth, 1, "recursion depth 1")
    H.eq(sprite(snapshots[2]).variables.depth, 2, "recursion depth 2")
    H.eq(sprite(snapshots[3]).variables.depth, 3, "recursion depth 3")
    H.eq(sprite(snapshots[3]).variables.unwind, 0, "recursion not unwound yet")
    H.eq(sprite(snapshots[4]).variables.depth, 4, "recursion depth 4")
    H.eq(sprite(snapshots[4]).variables.unwind, 4, "recursion unwound")
end

-- Warp recursion is synchronous.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { depth = 0, unwind = 0 },
            procedures = {
                down = {
                    proccode = "down %s",
                    params = { { name = "n", type = "number", default = "" } },
                    warp = true,
                    body = function(self, n)
                        self.vars.depth = self.vars.depth + 1
                        if n > 0 then
                            self:down(n - 1)
                        end
                        self.vars.unwind = self.vars.unwind + 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:down(3)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.depth, 4, "warp recursion depth")
    H.eq(sprite(snapshot).variables.unwind, 4, "warp recursion unwound")
end

-- Parameter defaults and the legacy scratch.call entry point.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { value = 0, called = 0 },
            procedures = {
                take = {
                    proccode = "take %s",
                    params = { { name = "value", type = "number", default = "7" } },
                    warp = false,
                    body = function(self, value)
                        self.vars.value = value
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:take()
                    self.vars.value = self.vars.value + 1
                    scratch.call("take", 11)
                    self.vars.called = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.value, 11, "default and scratch.call")
    H.eq(sprite(snapshot).variables.called, 1, "scratch.call returned")
end

-- Procedure keys that are not Lua identifiers are reachable through proc.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { value = 0 },
            procedures = {
                ["the region %s"] = {
                    proccode = "the region %s",
                    params = { { name = "value", type = "number", default = "" } },
                    warp = false,
                    body = function(self, value)
                        self.vars.value = value
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:proc("the region %s", 5)
                    scratch.call("the region %s", 6)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.value, 6, "proc and call by exact key")
end

-- A numeric parameter placeholder is a parameter: "%n" counts like "%s" and
-- "%b". Pen Platformer and Paper Minecraft declare "fill tri %n %n %n" blocks,
-- and counting only %s/%b rejected every one of them at load.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { value = 0, text = "" },
            procedures = {
                region = {
                    proccode = "the region %n %n %s %b",
                    params = {
                        { name = "x", type = "number", default = "" },
                        { name = "y", type = "number", default = "" },
                        { name = "label", type = "string", default = "" },
                        { name = "warp", type = "boolean", default = "false" },
                    },
                    warp = false,
                    body = function(self, x, y, label, warp)
                        self.vars.value = x + y
                        self.vars.text = label
                        if warp then self.vars.text = self.vars.text .. "!" end
                    end,
                },
                ["single %s"] = {
                    proccode = "single %s",
                    params = { { name = "only", type = "string", default = "" } },
                    warp = false,
                    body = function(self, only)
                        self.vars.text = only
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:region(2, 3, "label", true)
                    self:proc("single %s", "text")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.value, 5, "numeric placeholders accepted")
    H.eq(sprite(snapshot).variables.text, "text", "string parameter accepted")
end

-- Deep warp recursion with stops = false uses the direct call path instead of
-- pcall, so it must not overflow the C stack.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { depth = 0, unwind = 0 },
            procedures = {
                down = {
                    proccode = "down %s",
                    params = { { name = "n", type = "number", default = "" } },
                    warp = true,
                    stops = false,
                    body = function(self, n)
                        self.vars.depth = self.vars.depth + 1
                        if n > 0 then
                            self:down(n - 1)
                        end
                        self.vars.unwind = self.vars.unwind + 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:down(1000)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.depth, 1001, "deep warp recursion depth")
    H.eq(sprite(snapshot).variables.unwind, 1001, "deep warp recursion unwound")
end

-- Trace runs pin the warp timer to the virtual frame clock: a warp procedure
-- that takes longer than the 500 ms budget on the host still finishes in one
-- frame so its trace does not depend on machine load.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { count = 0, done = 0 },
            procedures = {
                slow = {
                    proccode = "slow",
                    params = {},
                    warp = true,
                    body = function(self)
                        for i = 1, 4 do
                            local started = os.clock()
                            while os.clock() - started < 0.2 do end
                            self.vars.count = i
                            if scratch.warp_tick() then
                                scratch.yield()
                            end
                        end
                        self.vars.done = 1
                    end,
                },
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:slow()
                end),
            },
        } },
    }
    scratch.run(project, { frames = 0, trace = true })
    local snapshot = scratch.step(project)
    H.eq(sprite(snapshot).variables.count, 4, "trace warp loop completes in one frame")
    H.eq(sprite(snapshot).variables.done, 1, "trace warp caller continues in one frame")
end

print("PASS test_custom")

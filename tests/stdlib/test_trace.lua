local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

-- Snapshot has the required target fields and 0-based frame numbering.
do
    local project = H.project {
        stage = {
            variables = { score = 5 },
            lists = { items = { "a", 1 } },
        },
        sprites = { H.sprite {
            variables = { local_value = 1 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:say("hi")
                    while true do
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local seen = {}
    scratch.run(project, {
        frames = 3,
        trace = function(snapshot)
            seen[#seen + 1] = snapshot
        end,
    })
    H.eq(#seen, 3, "one trace per frame")
    H.eq(seen[1].frame, 0, "first trace frame 0")
    H.eq(seen[3].frame, 2, "third trace frame 2")
    H.eq(seen[1].timer, 0, "first trace timer 0")
    H.near(seen[3].timer, 2 / 30, 1e-9, "trace timer")
    local stage = seen[3].targets[1]
    H.eq(stage.name, "Stage", "stage first")
    H.eq(stage.clone, false, "stage clone flag")
    H.eq(stage.direction, 90, "stage direction")
    H.eq(stage.size, 100, "stage size")
    H.eq(stage.visible, true, "stage visible")
    H.eq(stage.costume, 1, "stage costume")
    H.eq(stage.variables.score, 5, "stage variable")
    H.eq(stage.lists.items[2], 1, "stage list")
    H.eq(stage.say, nil, "stage say empty")
    H.eq(stage.pen_down, false, "stage pen down")
    local target = seen[3].targets[2]
    H.eq(target.name, "Sprite1", "sprite name")
    H.eq(target.clone, false, "sprite clone flag")
    H.eq(target.say, "hi", "sprite say")
    H.eq(target.variables.local_value, 1, "sprite variable")
    H.eq(target.lists.items, nil, "sprite has no lists")
    H.eq(seen[3].answer, "", "trace answer")
    H.eq(seen[3].mouse.x, 0, "trace mouse x")
    H.eq(seen[3].mouse.down, false, "trace mouse down")
    H.eq(seen[3].clones, 0, "trace clone count")
    H.eq(seen[3].pen, nil, "pen omitted unless requested")
end

-- trace_pen opts into pen geometry.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, { trace_pen = true })
    H.check(snapshot.pen ~= nil, "pen requested")
    H.eq(#scratch.pen_entries(snapshot), 1, "pen segment captured")
end

-- step advances exactly one frame.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { n = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    while true do
                        self.vars.n = self.vars.n + 1
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    scratch.run(project, { frames = 0 })
    local first = scratch.step(project)
    H.eq(first.frame, 0, "step frame 0")
    H.eq(H.target(first, "Sprite1").variables.n, 1, "step ran one frame")
    local second = scratch.step(project)
    H.eq(second.frame, 1, "step frame 1")
    H.eq(H.target(second, "Sprite1").variables.n, 2, "second step")
end

-- run without frames stops when all threads finish.
do
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    for _ = 1, 3 do
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    local count = 0
    local last_frame = -1
    scratch.run(project, {
        trace = function(snapshot)
            count = count + 1
            last_frame = snapshot.frame
        end,
    })
    H.eq(count, 4, "finite run frame count")
    H.eq(last_frame, 3, "finite run last frame")
end

-- render receives the stage snapshot.
do
    local rendered = 0
    local project = H.project {
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.yield()
                end),
            },
        } },
    }
    scratch.run(project, {
        frames = 2,
        render = function(stage)
            rendered = rendered + 1
            H.eq(stage.name, "Stage", "render stage snapshot")
        end,
    })
    H.eq(rendered, 2, "render called per frame")
end

-- Runs are deterministic for the same seed.
do
    local function make_project()
        return H.project {
            sprites = { H.sprite {
                scripts = {
                    scratch.when_green_flag(function(self)
                        for i = 1, 4 do
                            self.vars["r" .. i] = scratch.random(1, 1000)
                            scratch.yield()
                        end
                    end),
                },
            } },
        }
    end
    local function run_values(seed)
        local project = make_project()
        scratch.run(project, { frames = 5, seed = seed })
        return H.target(scratch.trace(project), "Sprite1").variables
    end
    local first = run_values(42)
    local second = run_values(42)
    for i = 1, 4 do
        H.eq(first["r" .. i], second["r" .. i], "deterministic random " .. i)
    end
end

-- scratch.stop clears clones and threads.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { n = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:create_clone("_myself_")
                    while true do
                        self.vars.n = self.vars.n + 1
                        scratch.yield()
                    end
                end),
            },
        } },
    }
    scratch.run(project, { frames = 2 })
    local before = scratch.trace(project)
    H.eq(before.clones, 1, "clone before stop")
    scratch.stop()
    local after = scratch.trace(project)
    H.eq(after.clones, 0, "clones removed by stop")
    scratch.step(project)
    H.eq(H.target(scratch.trace(project), "Sprite1").variables.n, 2, "threads stopped")
end

print("PASS test_trace")

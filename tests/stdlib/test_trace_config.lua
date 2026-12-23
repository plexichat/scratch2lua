local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function quiet_run(project, options)
    options.frames = options.frames or 1
    local old_write = io.write
    local lines = 0
    io.write = function(...)
        if select("#", ...) == 2 then
            lines = lines + 1
        end
        return true
    end
    local ok, err = pcall(scratch.run, project, options)
    io.write = old_write
    if not ok then
        error(err, 0)
    end
    return lines
end

-- The default trace reports pen counts and small lists, but no geometry.
do
    local project = H.project {
        stage = { lists = { items = { "a", 1 } } },
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    self:pen_down()
                    self:move(10)
                end),
            },
        } },
    }
    local seen
    scratch.run(project, {
        frames = 1,
        trace = function(snapshot)
            seen = snapshot
        end,
    })
    local stage = seen.targets[1]
    H.eq(stage.lists.items[2], 1, "small lists included by default")
    H.eq(seen.pen_count, 1, "pen count included by default")
    H.eq(type(seen.pen_hash), "number", "pen hash included by default")
    H.eq(seen.pen, nil, "pen geometry omitted by default")
end

-- trace configuration filters targets, variables, lists, and pen output.
do
    local project = H.project {
        stage = {
            variables = { score = 7, hidden = 9 },
            lists = { keep = { 1 }, drop = { 2 } },
        },
        sprites = { H.sprite {
            variables = { local_value = 3 },
            lists = { local_list = { 4 } },
        } },
    }
    local lines = quiet_run(project, {
        trace = {
            targets = { "Stage" },
            variables = { "score" },
            lists = { "keep" },
            pen = false,
        },
    })
    H.eq(lines, 1, "trace table emits JSON")
    local snapshot = scratch.trace(project)
    H.eq(#snapshot.targets, 1, "target filter applied")
    H.eq(snapshot.targets[1].name, "Stage", "filtered target is stage")
    H.eq(snapshot.targets[1].variables.score, 7, "selected variable retained")
    H.eq(snapshot.targets[1].variables.hidden, nil, "unselected variable omitted")
    H.eq(snapshot.targets[1].lists.keep[1], 1, "selected list retained")
    H.eq(snapshot.targets[1].lists.drop, nil, "unselected list omitted")
    H.eq(snapshot.pen_count, nil, "pen count disabled")
    H.eq(snapshot.pen_hash, nil, "pen hash disabled")
end

-- trace.lists=false suppresses lists even for otherwise small projects.
do
    local project = H.project {
        stage = { lists = { items = { 1, 2 } } },
    }
    quiet_run(project, { trace = { lists = false } })
    local snapshot = scratch.trace(project)
    H.eq(type(snapshot.targets[1].lists), "table", "lists key stays stable")
    H.eq(next(snapshot.targets[1].lists), nil, "lists disabled by config")
end

-- Pen geometry is available when explicitly requested. The pen array is a
-- per-frame delta like the reference capture, so the snapshot is taken from
-- the frame's trace callback rather than after the run.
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
    local seen
    quiet_run(project, {
        trace_pen = "full",
        trace = function(snapshot)
            seen = snapshot
        end,
    })
    H.eq(seen.pen_count, 1, "full pen keeps count")
    H.eq(type(seen.pen), "table", "full pen geometry requested")
    local pen = scratch.pen_entries(seen)
    H.eq(#pen, 1, "full pen segment captured")
    H.eq(pen[1].x2, 10, "pen segment endpoint")
end

-- A large list switches automatic tracing to summary mode.
do
    local big = {}
    for i = 1, 10001 do
        big[i] = i
    end
    local project = H.project {
        stage = { lists = { big = big } },
        sprites = { H.sprite {
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.yield()
                end),
            },
        } },
    }
    local seen
    scratch.run(project, {
        frames = 1,
        trace = function(snapshot)
            seen = snapshot
        end,
    })
    H.eq(type(seen.targets[1].lists), "table", "huge lists key stays stable")
    H.eq(next(seen.targets[1].lists), nil, "huge list summarized by default")
    H.eq(type(seen.pen_count), "number", "summary keeps pen counts")

    local old_write = io.write
    local pieces = {}
    io.write = function(...)
        for i = 1, select("#", ...) do
            pieces[#pieces + 1] = tostring((select(i, ...)))
        end
        return true
    end
    local ok, err = pcall(scratch.run, project, { frames = 1, trace = {} })
    io.write = old_write
    if not ok then
        error(err, 0)
    end
    local line = table.concat(pieces)
    H.check(string.find(line, '"lists":{}', 1, true) ~= nil,
        "huge trace emits empty lists object")
    H.check(string.find(line, "10001", 1, true) == nil,
        "huge trace does not dump the list")
end

-- A list that grows during the run also switches to summary mode.
do
    local project = H.project {
        sprites = { H.sprite {
            lists = { grown = {} },
            scripts = {
                scratch.when_green_flag(function(self)
                    for i = 1, 10001 do
                        self.lists.grown[i] = i
                    end
                end),
            },
        } },
    }
    local seen
    scratch.run(project, {
        frames = 1,
        trace = function(snapshot)
            seen = snapshot
        end,
    })
    H.eq(type(seen.targets[2].lists), "table", "grown lists key stays stable")
    H.eq(next(seen.targets[2].lists), nil, "grown huge list summarized")
end

print("PASS test_trace_config")

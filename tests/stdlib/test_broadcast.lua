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

-- A plain broadcast starts receivers in the same frame and does not wait.
do
    local project = H.project {
        stage = {
            variables = { before = 0, after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage.vars.before = 1
                    scratch.broadcast("go")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            name = "Receiver",
            variables = { got = 0 },
            scripts = {
                scratch.when_broadcast("go", function(self)
                    self.vars.got = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(H.stage(snapshot).variables.before, 1, "broadcast before")
    H.eq(H.stage(snapshot).variables.after, 1, "broadcast does not wait")
    H.eq(H.target(snapshot, "Receiver").variables.got, 1, "receiver ran same frame")
end

-- broadcast_and_wait waits for receiver threads, including receiver waits.
do
    local project = H.project {
        stage = {
            variables = { after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    scratch.broadcast_and_wait("go")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            name = "Receiver",
            variables = { got = 0, done = 0 },
            scripts = {
                scratch.when_broadcast("go", function(self)
                    self.vars.got = 1
                    scratch.wait(0.1)
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 6)
    H.eq(H.target(snapshots[1], "Receiver").variables.got, 1, "receiver got")
    H.eq(H.stage(snapshots[4]).variables.after, 0, "sender waits through receiver wait")
    H.eq(H.target(snapshots[4], "Receiver").variables.done, 1, "receiver finished")
    H.eq(H.stage(snapshots[5]).variables.after, 1, "sender continued after receiver")
end

-- Chained broadcasts preserve receiver order and and-wait delays one frame.
do
    local project = H.project {
        broadcasts = { "Go", "done" },
        stage = {
            lists = { log = {} },
            scripts = {
                scratch.when_green_flag(function(stage)
                    table.insert(stage.lists.log, "start")
                    scratch.broadcast("Go")
                    table.insert(stage.lists.log, "after-go")
                    scratch.broadcast_and_wait("done")
                    table.insert(stage.lists.log, "after-wait")
                end),
            },
        },
        sprites = {
            H.sprite {
                name = "B",
                scripts = {
                    scratch.when_broadcast("go", function()
                        table.insert(scratch.stage.lists.log, "go-recv")
                        scratch.broadcast("DONE")
                    end),
                },
            },
            H.sprite {
                name = "C",
                scripts = {
                    scratch.when_broadcast("done", function()
                        table.insert(scratch.stage.lists.log, "done-recv")
                    end),
                },
            },
        },
    }
    local snapshots = frames(project, 2)
    local first = H.stage(snapshots[1]).lists.log
    local second = H.stage(snapshots[2]).lists.log
    H.eq(table.concat(first, ","), "start,after-go,go-recv,done-recv",
        "chained broadcast order frame 0")
    H.eq(table.concat(second, ","), "start,after-go,go-recv,done-recv,after-wait",
        "chained broadcast order frame 1")
end

-- Broadcasts are case-insensitive and undefined broadcasts do nothing.
do
    local project = H.project {
        broadcasts = { "Go" },
        stage = {
            variables = { after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    scratch.broadcast("gO")
                    scratch.broadcast("never declared")
                    scratch.broadcast_and_wait("empty")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            name = "Receiver",
            variables = { got = 0 },
            scripts = {
                scratch.when_broadcast("GO", function(self)
                    self.vars.got = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(H.target(snapshot, "Receiver").variables.got, 1, "case-insensitive broadcast")
    H.eq(H.stage(snapshot).variables.after, 1, "empty broadcast_and_wait is immediate")
end

-- Broadcasting restarts an existing receiver thread.
do
    local project = H.project {
        stage = {
            scripts = {
                scratch.when_green_flag(function()
                    scratch.broadcast("go")
                end),
                scratch.when_green_flag(function()
                    scratch.wait(0.1)
                    scratch.broadcast("go")
                end),
            },
        },
        sprites = { H.sprite {
            name = "Receiver",
            variables = { starts = 0, finished = 0 },
            scripts = {
                scratch.when_broadcast("go", function(self)
                    self.vars.starts = self.vars.starts + 1
                    scratch.wait(1)
                    self.vars.finished = self.vars.finished + 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 100)
    H.eq(H.target(snapshot, "Receiver").variables.starts, 2, "receiver restarted")
    H.eq(H.target(snapshot, "Receiver").variables.finished, 1, "old receiver was killed")
end

-- Receivers on clones are started and waited for too.
do
    local project = H.project {
        stage = {
            variables = { after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage:create_clone("Receiver")
                    scratch.broadcast_and_wait("go")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            name = "Receiver",
            variables = { got = 0 },
            scripts = {
                scratch.when_broadcast("go", function(self)
                    self.vars.got = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    H.eq(snapshot.clones, 1, "clone exists")
    H.eq(H.target(snapshot, "Receiver", false).variables.got, 1, "original receiver")
    H.eq(H.target(snapshot, "Receiver", true).variables.got, 1, "clone receiver")
    H.eq(H.stage(snapshot).variables.after, 1, "sender finished")
end

print("PASS test_broadcast")

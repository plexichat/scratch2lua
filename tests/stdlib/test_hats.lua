local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function frames_with_options(project, count, options)
    options = options or {}
    options.frames = 0
    scratch.run(project, options)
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

-- Key hats fire on the key-down edge, and "any" also fires.
do
    local function inputs(frame)
        if frame >= 2 then
            return { keys = { space = true } }
        end
        return { keys = {} }
    end
    local project = H.project {
        sprites = { H.sprite {
            variables = { pressed = 0, any = 0 },
            scripts = {
                scratch.when_key_pressed("space", function(self)
                    self.vars.pressed = self.vars.pressed + 1
                end),
                scratch.when_key_pressed("any", function(self)
                    self.vars.any = self.vars.any + 1
                end),
            },
        } },
    }
    local snapshots = frames_with_options(project, 3, { inputs = inputs })
    H.eq(sprite(snapshots[1]).variables.pressed, 0, "key not pressed frame 0")
    H.eq(sprite(snapshots[2]).variables.pressed, 0, "key not pressed frame 1")
    H.eq(sprite(snapshots[3]).variables.pressed, 1, "key pressed frame 2")
    H.eq(sprite(snapshots[3]).variables.any, 1, "any key hat")
end

-- Sprite clicks go to the topmost visible sprite under the mouse.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Bottom",
                layer_order = 1,
                variables = { clicks = 0 },
                scripts = {
                    scratch.when_this_sprite_clicked(function(self)
                        self.vars.clicks = self.vars.clicks + 1
                    end),
                },
            },
            H.sprite {
                name = "Top",
                layer_order = 2,
                variables = { clicks = 0 },
                scripts = {
                    scratch.when_this_sprite_clicked(function(self)
                        self.vars.clicks = self.vars.clicks + 1
                    end),
                },
            },
        },
    }
    local snapshots = frames_with_options(project, 2, {
        inputs = function(frame)
            if frame == 1 then
                return { mouse_x = 0, mouse_y = 0, mouse_down = true }
            end
            return { mouse_x = 0, mouse_y = 0, mouse_down = false }
        end,
    })
    H.eq(sprite(snapshots[1], "Top").variables.clicks, 0, "no click before frame 1")
    H.eq(sprite(snapshots[2], "Top").variables.clicks, 1, "top sprite clicked")
    H.eq(sprite(snapshots[2], "Bottom").variables.clicks, 0, "bottom sprite not clicked")
end

-- Clicking empty stage space starts stage-clicked hats.
do
    local project = H.project {
        stage = {
            variables = { clicks = 0 },
            scripts = {
                scratch.when_stage_clicked(function(stage)
                    stage.vars.clicks = stage.vars.clicks + 1
                end),
            },
        },
        sprites = { H.sprite {
            variables = { clicks = 0 },
            scripts = {
                scratch.when_this_sprite_clicked(function(self)
                    self.vars.clicks = self.vars.clicks + 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1, {
        inputs = { mouse_x = 100, mouse_y = 100, mouse_down = true },
    })
    H.eq(H.stage(snapshot).variables.clicks, 1, "stage clicked")
    H.eq(sprite(snapshot).variables.clicks, 0, "sprite not clicked")
end

-- Clicks outside the stage do not start click hats, and mouse coordinates clamp.
do
    local project = H.project {
        stage = {
            variables = { clicks = 0, mx = 0, my = 0 },
            scripts = {
                scratch.when_stage_clicked(function(stage)
                    stage.vars.clicks = stage.vars.clicks + 1
                end),
                scratch.when_green_flag(function(stage)
                    stage.vars.mx = scratch.mouse_x()
                    stage.vars.my = scratch.mouse_y()
                end),
            },
        },
    }
    local snapshot = H.run(project, 1, {
        inputs = { mouse_x = 1000, mouse_y = -1000, mouse_down = true },
    })
    H.eq(H.stage(snapshot).variables.clicks, 0, "outside click ignored")
    H.eq(H.stage(snapshot).variables.mx, 240, "mouse x clamps")
    H.eq(H.stage(snapshot).variables.my, -180, "mouse y clamps")
end

-- click=false is not a click.
do
    local project = H.project {
        stage = {
            variables = { clicks = 0 },
            scripts = {
                scratch.when_stage_clicked(function(stage)
                    stage.vars.clicks = stage.vars.clicks + 1
                end),
            },
        },
    }
    local snapshots = frames_with_options(project, 2, {
        inputs = function()
            return { click = false }
        end,
    })
    H.eq(H.stage(snapshots[1]).variables.clicks, 0, "click=false frame 0")
    H.eq(H.stage(snapshots[2]).variables.clicks, 0, "click=false frame 1")
end

-- an immediate backdrop receiver does not add a frame to and-wait.
do
    local project = H.project {
        stage = {
            costumes = {
                H.costume("b1", 480, 360), H.costume("b2", 480, 360),
                H.costume("b3", 480, 360),
            },
            variables = { after = 0, hat = 0 },
            scripts = {
                scratch.when_backdrop_switches_to("b3", function(stage)
                    stage.vars.hat = 1
                end),
                scratch.when_green_flag(function(stage)
                    stage:switch_backdrop("b2")
                    stage:next_backdrop()
                    stage:switch_backdrop("b1")
                    stage:switch_backdrop_and_wait("b3")
                    stage.vars.after = stage.backdrop_number
                end),
            },
        },
    }
    local snapshots = frames_with_options(project, 2)
    H.eq(H.stage(snapshots[1]).variables.hat, 1, "backdrop chain hat ran")
    H.eq(H.stage(snapshots[1]).variables.after, 0, "backdrop chain and-wait pending")
    H.eq(H.stage(snapshots[2]).variables.after, 3, "backdrop chain and-wait resumed")
end

-- timer > hat is edge activated.
do
    local project = H.project {
        stage = {
            variables = { hits = 0 },
            scripts = {
                scratch.when_greater_than("timer", 0.1, function(stage)
                    stage.vars.hits = stage.vars.hits + 1
                end),
            },
        },
    }
    scratch.run(project, { frames = 0 })
    local seen = {}
    for i = 1, 7 do
        scratch.step(project)
        seen[i] = scratch.trace(project)
    end
    H.eq(H.stage(seen[5]).variables.hits, 0, "timer hat not yet")
    H.eq(H.stage(seen[6]).variables.hits, 1, "timer hat fired")
    H.eq(H.stage(seen[7]).variables.hits, 1, "timer hat does not retrigger")
end

-- reset_timer allows the timer edge to fire again.
do
    local project = H.project {
        stage = {
            variables = { hits = 0, done = 0 },
            scripts = {
                scratch.when_greater_than("timer", 0.1, function(stage)
                    stage.vars.hits = stage.vars.hits + 1
                end),
                scratch.when_green_flag(function(stage)
                    scratch.wait(0.3)
                    scratch.reset_timer()
                    scratch.wait(0.2)
                    stage.vars.done = 1
                end),
            },
        },
    }
    local snapshot = H.run(project, 20)
    H.eq(H.stage(snapshot).variables.hits, 2, "timer hat retriggered after reset")
    H.eq(H.stage(snapshot).variables.done, 1, "timer test finished")
end

-- loudness > hat is driven by host input.
do
    local function inputs(frame)
        if frame >= 2 then
            return { loudness = 50 }
        end
        return { loudness = 0 }
    end
    local project = H.project {
        stage = {
            variables = { hits = 0 },
            scripts = {
                scratch.when_greater_than("loudness", 10, function(stage)
                    stage.vars.hits = stage.vars.hits + 1
                end),
            },
        },
    }
    local snapshots = frames_with_options(project, 4, { inputs = inputs })
    H.eq(H.stage(snapshots[1]).variables.hits, 0, "loudness not yet")
    H.eq(H.stage(snapshots[2]).variables.hits, 0, "loudness still low")
    H.eq(H.stage(snapshots[3]).variables.hits, 1, "loudness fired")
    H.eq(H.stage(snapshots[4]).variables.hits, 1, "loudness does not retrigger")
end

-- touching mouse-pointer hat is edge activated.
do
    local function inputs(frame)
        if frame == 1 or frame == 2 or frame == 4 then
            return { mouse_x = 0, mouse_y = 0 }
        end
        return { mouse_x = 200, mouse_y = 0 }
    end
    local project = H.project {
        sprites = { H.sprite {
            variables = { hits = 0 },
            scripts = {
                scratch.when_touching("_mouse_", function(self)
                    self.vars.hits = self.vars.hits + 1
                end),
            },
        } },
    }
    local snapshots = frames_with_options(project, 5, { inputs = inputs })
    H.eq(sprite(snapshots[1]).variables.hits, 0, "touching mouse hat not yet")
    H.eq(sprite(snapshots[2]).variables.hits, 1, "touching mouse hat fired")
    H.eq(sprite(snapshots[3]).variables.hits, 1, "touching mouse hat does not retrigger")
    H.eq(sprite(snapshots[4]).variables.hits, 1, "touching mouse hat stays idle")
    H.eq(sprite(snapshots[5]).variables.hits, 2, "touching mouse hat fires on re-entry")
end

-- touching edge hat fires for a sprite crossing the stage edge.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Edge",
                x = 230, y = 0,
                variables = { hits = 0 },
                scripts = {
                    { when = "touching", object = "_edge_", run = function(self)
                        self.vars.hits = self.vars.hits + 1
                    end },
                },
            },
            H.sprite {
                name = "Inside",
                x = 0, y = 0,
                variables = { hits = 0 },
                scripts = {
                    scratch.when_touching("_edge_", function(self)
                        self.vars.hits = self.vars.hits + 1
                    end),
                },
            },
        },
    }
    local snapshots = frames_with_options(project, 2)
    H.eq(sprite(snapshots[1], "Edge").variables.hits, 1, "touching edge hat fired")
    H.eq(sprite(snapshots[2], "Edge").variables.hits, 1, "touching edge hat does not retrigger")
    H.eq(sprite(snapshots[1], "Inside").variables.hits, 0, "inside sprite does not fire edge hat")
end

-- Backdrop-switch hats fire on switch, including and-wait timing.
do
    local project = H.project {
        stage = {
            costumes = { H.costume("b1", 480, 360), H.costume("b2", 480, 360) },
            variables = { after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage:switch_backdrop("b2")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            variables = { switched = 0 },
            scripts = {
                scratch.when_backdrop_switches_to("B2", function(self)
                    self.vars.switched = self.vars.switched + 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.switched, 1, "backdrop hat fired same frame")
    H.eq(H.stage(snapshot).variables.after, 1, "switch_backdrop does not wait")
end

do
    local project = H.project {
        stage = {
            costumes = { H.costume("b1", 480, 360), H.costume("b2", 480, 360) },
            variables = { after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage:switch_backdrop_and_wait("b2")
                    stage.vars.after = 1
                end),
            },
        },
        sprites = { H.sprite {
            variables = { switched = 0 },
            scripts = {
                scratch.when_backdrop_switches_to("b2", function(self)
                    self.vars.switched = 1
                    scratch.wait(0.1)
                    self.vars.switched = 2
                end),
            },
        } },
    }
    scratch.run(project, { frames = 0 })
    local seen = {}
    for i = 1, 5 do
        scratch.step(project)
        seen[i] = scratch.trace(project)
    end
    H.eq(sprite(seen[1]).variables.switched, 1, "backdrop hat started")
    H.eq(H.stage(seen[3]).variables.after, 0, "backdrop and wait still waiting")
    H.eq(sprite(seen[4]).variables.switched, 2, "backdrop hat finished")
    H.eq(H.stage(seen[5]).variables.after, 1, "backdrop and wait returned")
end

print("PASS test_hats")

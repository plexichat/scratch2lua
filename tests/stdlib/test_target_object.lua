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

local function start_frames(project, count, options)
    options = options or {}
    options.frames = 0
    scratch.run(project, options)
    return frames(project, count)
end

local function sprite(snapshot, name)
    return H.target(snapshot, name or "Sprite1", false)
end

-- Every target object exposes `stage`: the stage itself, sprite originals and clones.
do
    local project = H.project {
        stage = {
            variables = {
                global = 5, stage_self_ok = 0, stage_global_ok = 0,
                stage_cached = 0, sprite_global = 0, clone_global = 0,
                clone_stage_ok = 0, clone_cached = 0,
            },
            scripts = {
                scratch.when_green_flag(function(stage)
                    local same = stage.stage
                    stage.vars.stage_self_ok = (same == stage) and 1 or 0
                    stage.vars.stage_global_ok = (stage.stage == scratch.stage) and 1 or 0
                    stage.vars.stage_cached = (rawget(stage, "stage") == stage) and 1 or 0
                end),
            },
        },
        sprites = { H.sprite {
            name = "Sprite1",
            variables = { sprite_stage_ok = 0, sprite_cached = 0, sprite_global = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    local stage = self.stage
                    self.vars.sprite_stage_ok = (stage == scratch.stage) and 1 or 0
                    self.vars.sprite_cached = (rawget(self, "stage") == stage) and 1 or 0
                    self.vars.sprite_global = stage.vars.global
                    stage.vars.global = 6
                    self:create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    local stage = self.stage
                    stage.vars.clone_stage_ok = (stage == scratch.stage) and 1 or 0
                    stage.vars.clone_cached = (rawget(self, "stage") == stage) and 1 or 0
                    stage.vars.clone_global = stage.vars.global
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    local stage = H.stage(snapshot)
    local sprite_vars = sprite(snapshot).variables
    H.eq(stage.variables.stage_self_ok, 1, "stage.stage is the stage")
    H.eq(stage.variables.stage_global_ok, 1, "stage.stage is scratch.stage")
    H.eq(stage.variables.stage_cached, 1, "stage.stage is a raw field")
    H.eq(sprite_vars.sprite_stage_ok, 1, "sprite self.stage is scratch.stage")
    H.eq(sprite_vars.sprite_cached, 1, "sprite self.stage is a raw field")
    H.eq(sprite_vars.sprite_global, 5, "sprite reads stage vars")
    H.eq(stage.variables.clone_stage_ok, 1, "clone self.stage is scratch.stage")
    H.eq(stage.variables.clone_cached, 1, "clone self.stage is a raw field")
    H.eq(stage.variables.clone_global, 6, "clone reads stage vars")
end

-- Target methods wait/broadcast/broadcast_and_wait/timer behave like their
-- scratch.* counterparts frame for frame.
do
    local function build(use_methods)
        local function wait(self, seconds)
            if use_methods then self:wait(seconds) else scratch.wait(seconds) end
        end
        local function broadcast(self, message)
            if use_methods then self:broadcast(message) else scratch.broadcast(message) end
        end
        local function broadcast_and_wait(self, message)
            if use_methods then
                self:broadcast_and_wait(message)
            else
                scratch.broadcast_and_wait(message)
            end
        end
        local function timer(self)
            if use_methods then return self:timer() end
            return scratch.timer()
        end
        local function stage_of(self)
            if use_methods then return self.stage end
            return scratch.stage
        end
        return H.project {
            broadcasts = { "go", "done" },
            stage = {
                variables = { log = "", after_wait = 0, done = 0 },
                lists = { events = {} },
                scripts = {
                    scratch.when_green_flag(function(stage)
                        stage.vars.log = "start,"
                        wait(stage, 0)
                        stage.vars.after_wait = timer(stage)
                        broadcast(stage, "go")
                        stage.vars.log = stage.vars.log .. "after-go,"
                        broadcast_and_wait(stage, "done")
                        local st = stage_of(stage)
                        st.vars.log = st.vars.log .. "after-done,"
                        stage.vars.done = 1
                    end),
                },
            },
            sprites = { H.sprite {
                name = "Receiver",
                variables = { got = 0, done_got = 0, done_finished = 0, stage_ok = 0 },
                scripts = {
                    scratch.when_broadcast("go", function(self)
                        self.vars.got = self.vars.got + 1
                        local st = stage_of(self)
                        self.vars.stage_ok = (st == scratch.stage) and 1 or 0
                        table.insert(st.lists.events, "go")
                    end),
                    scratch.when_broadcast("done", function(self)
                        self.vars.done_got = self.vars.done_got + 1
                        wait(self, 0.1)
                        self.vars.done_finished = 1
                        local st = stage_of(self)
                        table.insert(st.lists.events, "done")
                    end),
                },
            } },
        }
    end
    local method_snaps = start_frames(build(true), 7)
    local plain_snaps = start_frames(build(false), 7)
    for i = 1, 7 do
        local ma, mb = method_snaps[i], plain_snaps[i]
        local sa, sb = H.stage(ma).variables, H.stage(mb).variables
        H.eq(sa.log, sb.log, "log matches frame " .. i)
        H.eq(sa.after_wait, sb.after_wait, "after_wait matches frame " .. i)
        H.eq(sa.done, sb.done, "done matches frame " .. i)
        H.eq(table.concat(H.stage(ma).lists.events, ","),
            table.concat(H.stage(mb).lists.events, ","), "events match frame " .. i)
        local ra, rb = H.target(ma, "Receiver").variables, H.target(mb, "Receiver").variables
        H.eq(ra.got, rb.got, "got matches frame " .. i)
        H.eq(ra.done_got, rb.done_got, "done_got matches frame " .. i)
        H.eq(ra.done_finished, rb.done_finished, "done_finished matches frame " .. i)
        H.eq(ra.stage_ok, rb.stage_ok, "stage_ok matches frame " .. i)
    end
    local last = method_snaps[7]
    H.near(H.stage(last).variables.after_wait, 1 / 30, 1e-9, "wait resumes next frame")
    H.eq(H.stage(last).variables.done, 1, "broadcast_and_wait finished")
    H.eq(table.concat(H.stage(last).lists.events, ","), "go,done", "event order")
    H.eq(H.target(last, "Receiver").variables.stage_ok, 1, "receiver self.stage")
end

-- self:random matches scratch.random for the same seed and arguments.
do
    local function build(use_methods)
        return H.project {
            sprites = { H.sprite {
                name = "Sprite1",
                variables = { r1 = 0, r2 = 0, r3 = 0, r4 = 0 },
                scripts = {
                    scratch.when_green_flag(function(self)
                        if use_methods then
                            self.vars.r1 = self:random(1, 100)
                            self.vars.r2 = self:random(1.5, 2.5)
                            self.vars.r3 = self:random(50, 50)
                            self.vars.r4 = self:random(-10, 10)
                        else
                            self.vars.r1 = scratch.random(1, 100)
                            self.vars.r2 = scratch.random(1.5, 2.5)
                            self.vars.r3 = scratch.random(50, 50)
                            self.vars.r4 = scratch.random(-10, 10)
                        end
                    end),
                },
            } },
        }
    end
    local method_snap = H.run(build(true), 1, { seed = 12345 })
    local plain_snap = H.run(build(false), 1, { seed = 12345 })
    local va = sprite(method_snap).variables
    local vb = sprite(plain_snap).variables
    H.eq(va.r1, vb.r1, "random integer matches")
    H.eq(va.r2, vb.r2, "random float matches")
    H.eq(va.r3, vb.r3, "random equal bounds matches")
    H.eq(va.r4, vb.r4, "random negative bounds matches")
    H.eq(va.r3, 50, "random equal bounds value")
    H.check(va.r1 >= 1 and va.r1 <= 100 and va.r1 == math.floor(va.r1),
        "random integer range")
end

-- self:yield yields one frame per call.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { n = 0, done = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    for i = 1, 3 do
                        self.vars.n = i
                        self:yield()
                    end
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = frames(project, 5)
    H.eq(sprite(snapshots[1]).variables.n, 1, "yield frame 1")
    H.eq(sprite(snapshots[2]).variables.n, 2, "yield frame 2")
    H.eq(sprite(snapshots[3]).variables.n, 3, "yield frame 3")
    H.eq(sprite(snapshots[4]).variables.done, 1, "yield done frame 4")
end

-- self:stop_this_script ends only the calling script, on sprites and the stage.
do
    local project = H.project {
        stage = {
            variables = { stage_after = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage.vars.stage_after = 1
                    stage:stop_this_script()
                    stage.vars.stage_after = 2
                end),
            },
        },
        sprites = { H.sprite {
            variables = { a = 0, b = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.a = 1
                    self:stop_this_script()
                    self.vars.a = 2
                end),
                scratch.when_green_flag(function(self)
                    self.vars.b = 1
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    H.eq(sprite(snapshot).variables.a, 1, "sprite stop_this_script")
    H.eq(sprite(snapshot).variables.b, 1, "sibling script survives")
    H.eq(H.stage(snapshot).variables.stage_after, 1, "stage stop_this_script")
end

-- self:stop_other_scripts stops siblings of the same target only.
do
    local project = H.project {
        stage = {
            variables = { stage_ticks = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    while true do
                        stage.vars.stage_ticks = stage.vars.stage_ticks + 1
                        stage:yield()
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
                            self:stop_other_scripts()
                        end
                        self:yield()
                    end
                end),
                scratch.when_green_flag(function(self)
                    while true do
                        self.vars.other = self.vars.other + 1
                        self:yield()
                    end
                end),
            },
        } },
    }
    local snapshots = frames(project, 3)
    H.eq(sprite(snapshots[1]).variables.other, 1, "sibling frame 1")
    H.eq(sprite(snapshots[2]).variables.other, 1, "sibling stopped frame 2")
    H.eq(H.stage(snapshots[3]).variables.stage_ticks, 3, "stage thread survives")
end

-- self:stop_all stops every thread and removes clones.
do
    local project = H.project {
        stage = {
            variables = { stage_ticks = 0 },
            scripts = {
                scratch.when_green_flag(function(stage)
                    while true do
                        stage.vars.stage_ticks = stage.vars.stage_ticks + 1
                        stage:yield()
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
                            self:stop_all()
                        end
                        self:yield()
                    end
                end),
            },
        } },
    }
    local snapshot = H.run(project, 5)
    H.eq(H.stage(snapshot).variables.stage_ticks, 2, "stop_all stops stage thread")
    H.eq(sprite(snapshot).variables.ticks, 2, "stop_all stops sprite thread")
    H.eq(snapshot.clones, 0, "stop_all removes clones")
end

-- Sensing and value-returning target methods work on sprites and the stage.
do
    local project = H.project {
        stage = {
            variables = {
                stage_mx = 0, stage_my = 0, stage_loud = 0, stage_user = "",
                stage_rand = 0, stage_timer = -1, stage_key = 0, stage_md = 0,
            },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage.vars.stage_mx = stage:mouse_x()
                    stage.vars.stage_my = stage:mouse_y()
                    stage.vars.stage_loud = stage:loudness()
                    stage.vars.stage_user = stage:username()
                    stage.vars.stage_rand = stage:random(3, 3)
                    stage.vars.stage_timer = stage:timer()
                    stage.vars.stage_key = (stage:key_pressed("space") == true) and 1 or 0
                    stage.vars.stage_md = (stage:mouse_down() == false) and 1 or 0
                end),
            },
        },
        sprites = { H.sprite {
            name = "Sprite1",
            variables = {
                mx = 0, my = 0, md_false = 0, md_type = "", space = 0, a_false = 0,
                loud = 0, user = "", user_type = "", year_ok = 0, month_ok = 0,
                days_ok = 0, rand_fixed = 0, rand_ok = 0, timer0 = -1,
                timer_reset = -1, timer_after = -1, answer_before = "x",
                answer_after = "x", answer_type = "", done = 0,
            },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.mx = self:mouse_x()
                    self.vars.my = self:mouse_y()
                    self.vars.md_false = (self:mouse_down() == false) and 1 or 0
                    self.vars.md_type = type(self:mouse_down())
                    self.vars.space = (self:key_pressed("space") == true) and 1 or 0
                    self.vars.a_false = (self:key_pressed("a") == false) and 1 or 0
                    self.vars.loud = self:loudness()
                    self.vars.user = self:username()
                    self.vars.user_type = type(self:username())
                    self.vars.year_ok = (self:current("YEAR") == tonumber(os.date("%Y"))) and 1 or 0
                    self.vars.month_ok = (self:current("MONTH") == tonumber(os.date("%m"))) and 1 or 0
                    self.vars.days_ok = (self:days_since_2000() > 0) and 1 or 0
                    self.vars.rand_fixed = self:random(5, 5)
                    local r = self:random(1, 10)
                    self.vars.rand_ok = (r >= 1 and r <= 10 and r == math.floor(r)) and 1 or 0
                    self.vars.timer0 = self:timer()
                    self:reset_timer()
                    self.vars.timer_reset = self:timer()
                    self:wait(0)
                    self.vars.timer_after = self:timer()
                    self.vars.answer_before = self:answer()
                    self.vars.answer_type = type(self:answer())
                    self:ask_and_wait("Name?")
                    self.vars.answer_after = self:answer()
                    self.vars.done = 1
                end),
            },
        } },
    }
    local snapshots = start_frames(project, 4, {
        inputs = { mouse_x = 10, mouse_y = 20, mouse_down = false,
            keys = { space = true }, loudness = 30, username = "Capy" },
        answer = function() return "Ada" end,
    })
    local first = sprite(snapshots[1]).variables
    H.eq(first.mx, 10, "mouse_x method")
    H.eq(first.my, 20, "mouse_y method")
    H.eq(first.md_false, 1, "mouse_down returns false")
    H.eq(first.md_type, "boolean", "mouse_down value type")
    H.eq(first.space, 1, "key_pressed true")
    H.eq(first.a_false, 1, "key_pressed false")
    H.eq(first.loud, 30, "loudness method")
    H.eq(first.user, "Capy", "username method")
    H.eq(first.user_type, "string", "username value type")
    H.eq(first.year_ok, 1, "current year method")
    H.eq(first.month_ok, 1, "current month method")
    H.eq(first.days_ok, 1, "days_since_2000 method")
    H.eq(first.rand_fixed, 5, "random fixed bounds")
    H.eq(first.rand_ok, 1, "random integer range")
    H.eq(first.timer0, 0, "timer initial")
    H.eq(first.timer_reset, 0, "reset_timer")
    local stage = H.stage(snapshots[1]).variables
    H.eq(stage.stage_mx, 10, "stage mouse_x")
    H.eq(stage.stage_my, 20, "stage mouse_y")
    H.eq(stage.stage_loud, 30, "stage loudness")
    H.eq(stage.stage_user, "Capy", "stage username")
    H.eq(stage.stage_rand, 3, "stage random")
    H.eq(stage.stage_timer, 0, "stage timer")
    H.eq(stage.stage_key, 1, "stage key_pressed")
    H.eq(stage.stage_md, 1, "stage mouse_down")
    local third = sprite(snapshots[3]).variables
    H.near(third.timer_after, 1 / 30, 1e-9, "timer after wait")
    H.eq(third.answer_before, "", "answer before ask")
    H.eq(third.answer_type, "string", "answer value type")
    H.eq(third.answer_after, "Ada", "answer after ask")
    H.eq(third.done, 1, "sensing script done")
end

print("PASS test_target_object")

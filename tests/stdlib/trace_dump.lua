-- Emits a trace stream for the trace JSON shape test.
local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local project = H.project {
    stage = {
        variables = { score = 5, flag = true },
        lists = { items = { "a", 1 } },
    },
    sprites = { H.sprite {
        variables = { local_value = 1 },
        scripts = {
            scratch.when_green_flag(function(self)
                self:say('he said "hi"\nnext')
                self:set_effect("ghost", 20)
                self:pen_down()
                self:move(10)
                self:create_clone("_myself_")
                while true do
                    scratch.yield()
                end
            end),
        },
    } },
}

scratch.run(project, { frames = 2, trace = true, trace_pen = true })

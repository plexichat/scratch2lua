-- Emits one trace line with a small list and pen motion for env tests.
local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local project = H.project {
    stage = { lists = { items = { 1, 2 } } },
    sprites = { H.sprite {
        scripts = {
            scratch.when_green_flag(function(self)
                self:pen_down()
                self:move(10)
            end),
        },
    } },
}

scratch.run(project, { frames = 1, trace = true })

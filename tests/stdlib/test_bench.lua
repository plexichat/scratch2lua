local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local project = H.project {
    sprites = { H.sprite {
        variables = { n = 0, total = 0 },
        lists = { samples = {} },
        scripts = {
            scratch.when_green_flag(function(self)
                while true do
                    self.vars.n = self.vars.n + 1
                    self.vars.total = self.vars.total + (self.vars.n % 7)
                    if self.vars.n % 100 == 0 then
                        table.insert(self.lists.samples, self.vars.total)
                    end
                    scratch.yield()
                end
            end),
        },
    } },
}

local start = os.clock()
scratch.run(project, { frames = 5000 })
local elapsed = os.clock() - start

local snapshot = scratch.trace(project)
local target = H.target(snapshot, "Sprite1", false)
H.eq(target.variables.n, 5000, "benchmark frames")
H.eq(target.variables.total, 14997, "benchmark total")
H.eq(#target.lists.samples, 50, "benchmark list length")
H.check(elapsed < 10, "5000 frames took too long: " .. string.format("%.3f", elapsed))

print(string.format("PASS test_bench (5000 frames in %.3fs)", elapsed))

-- scratch.lua -- Scratch 3 runtime for the scratch2lua toolchain.
--
-- This module is a dependency-free Lua 5.4 implementation of the public
-- interface documented in docs/SPEC.md.  It is written in the conservative
-- subset of Lua used by the bundled C interpreter: no goto, no bitwise
-- operators, no utf8/debug/string.pack.
--
-- Implementation is split by responsibility under stdlib/scratch/runtime/.

require("scratch.runtime.state")
require("scratch.runtime.values")
require("scratch.runtime.trace_support")
require("scratch.runtime.project")
require("scratch.runtime.target")
require("scratch.runtime.runtime")
require("scratch.runtime.threads")
require("scratch.runtime.clones")
require("scratch.runtime.inputs")
require("scratch.runtime.trace")
require("scratch.runtime.scheduler")
require("scratch.runtime.motion")
require("scratch.runtime.looks")
require("scratch.runtime.sound")
require("scratch.runtime.pen")
require("scratch.runtime.data")
require("scratch.runtime.control")
require("scratch.runtime.events")
require("scratch.runtime.sensing")
require("scratch.runtime.operators")
require("scratch.runtime.target_object")
require("scratch.runtime.target_methods")
require("scratch.runtime.oo")
require("scratch.runtime.vec")
require("scratch.runtime.pen_helpers")
require("scratch.runtime.assets")

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local TARGET_METHODS = state.TARGET_METHODS

S.STAGE_WIDTH = CONST.STAGE_WIDTH
S.STAGE_HEIGHT = CONST.STAGE_HEIGHT
S.MAX_CLONES = CONST.MAX_CLONES

setmetatable(S, {
    __index = function(_, key)
        if key == "stage" or key == "audio_backend" then
            return nil
        end
        error("scratch: unknown function or field '" .. tostring(key) .. "'", 2)
    end,
})

-- The bundled C engine installs native versions of the hot coercion and
-- comparison helpers.  Stock Lua 5.4 has no __s2l_fast table and keeps the
-- Lua implementations above.  The wrapper function keeps its locals out of
-- the chunk's 200-local budget.
;(function()
    local FAST = rawget(_G, "__s2l_fast")
    if type(FAST) ~= "table" then
        return
    end
    S.num = FAST.num
    S.round = FAST.round
    S.sin = FAST.sin
    S.cos = FAST.cos
    S.tan = FAST.tan
    S.abs = FAST.abs
    S.floor = FAST.floor
    S.ceil = FAST.ceil
    S.sqrt = FAST.sqrt
    S.bool = FAST.bool
    S.letter_of = FAST.letter_of(S.letter_of)
    S.gt = FAST.cmp("gt", S.gt)
    S.lt = FAST.cmp("lt", S.lt)
    S.le = FAST.cmp("le", S.le)
    S.ge = FAST.cmp("ge", S.ge)
    S.eq = FAST.cmp("eq", S.eq)
    if FAST.methods ~= nil then
        local methods = FAST.methods(S.config, TARGET_METHODS)
        if methods ~= nil then
            TARGET_METHODS.goto_xy = methods.goto_xy
            TARGET_METHODS.change_x = methods.change_x
            TARGET_METHODS.pen_down = methods.pen_down
            TARGET_METHODS.pen_up = methods.pen_up
            TARGET_METHODS.set_pen_color = methods.set_pen_color
            TARGET_METHODS.set_pen_size = methods.set_pen_size
        end
    end
    if FAST.helpers ~= nil then
        local ok, helpers = pcall(require, "helpers")
        if ok and type(helpers) == "table" then
            FAST.helpers(helpers)
        end
    end
end)()

return S

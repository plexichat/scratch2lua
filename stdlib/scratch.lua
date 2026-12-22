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

return S

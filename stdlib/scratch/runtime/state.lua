-- state -- Shared runtime tables, constants, configuration and error helpers.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local CONST = {}

local S = {}

local type = type

-- Library lookups are table reads through the global table and, for method
-- syntax on strings, a metatable lookup; the hot paths below call these
-- cached functions directly. One table keeps the chunk's local count down.
local LIB = {
    byte = string.byte, sub = string.sub, find = string.find,
    lower = string.lower, format = string.format, gsub = string.gsub,
    floor = math.floor, ceil = math.ceil, abs = math.abs,
    min = math.min, max = math.max, sqrt = math.sqrt,
    sin = math.sin, cos = math.cos, tan = math.tan,
    insert = table.insert, remove = table.remove, sort = table.sort,
    concat = table.concat, unpack = table.unpack or unpack,
    pi = math.pi, huge = math.huge, atan = math.atan,
    atan2 = math.atan2 or function(y, x) return math.atan(y, x) end,
}

local STOP_ALL = {}
local STOP_THIS = {}
local STOP_THREAD = {}
CONST.COOPERATIVE_YIELD = {}

local RT = { active = nil, thread = nil, target = nil }

local TARGET_METHODS = {}
local TARGET_PROPERTIES = {}
local TARGET_SETTERS = {}

local function is_target_object(value)
    return type(value) == "table" and rawget(value, "__scratch_target") == true
end

local TARGET_OBJECT_MT = {}

local function make_target_object(state)
    local object = rawget(state, "object")
    if object ~= nil then
        return object
    end
    object = {}
    rawset(object, "__scratch_target", true)
    rawset(object, "__state", state)
    -- The stable tables are fields on the object, not `__index` results, so the
    -- hottest reads in emitted code (`self.n.x`, `self.vars.x`, `self.lists.x`)
    -- never call the metamethod at all.
    rawset(object, "vars", state.vars)
    rawset(object, "lists", state.lists)
    rawset(object, "n", state.n)
    rawset(object, "s", state.s)
    rawset(object, "name", state.name)
    rawset(object, "__pen", state.pen)
    if state.is_stage then
        rawset(object, "stage", object)
    else
        local runtime = state.__runtime
        if runtime ~= nil and runtime.stage_obj ~= nil then
            rawset(object, "stage", runtime.stage_obj)
        end
    end
    state.object = object
    setmetatable(object, TARGET_OBJECT_MT)
    return object
end

local function target_state(value)
    if type(value) == "table" then
        return rawget(value, "__state")
    end
    return nil
end

CONST.STAGE_WIDTH = 480
CONST.STAGE_HEIGHT = 360
CONST.MAX_CLONES = 300
CONST.LIST_ITEM_LIMIT = 200000
CONST.WARP_TIME = 500
CONST.DEFAULT_FPS = 30
CONST.WORK_TIME_FRACTION = 0.75
CONST.WORK_CHECK_INTERVAL = 64
CONST.EMPTY_INPUTS = {}
CONST.EMPTY_KEYS = {}
CONST.KEY_NAME_CACHE = {}

-- Runtime configuration. The host may install a global table named
-- S2L_ENGINE_CONFIG before main.lua runs, or set fields on scratch.config
-- afterwards; missing fields keep these Scratch-compatible defaults. The
-- warp watchdog only runs when the host turns TurboWarp misc limits on: a
-- warp ("run without screen refresh") procedure must run to completion
-- within one frame to match scratch-vm, even when it loops for a long time.
S.config = {
    -- Vanilla scratch-vm fences only through its renderer; headless runs
    -- (the differential oracle) never fence. The windowed host opts in by
    -- setting S2L_ENGINE_CONFIG.fencing = true.
    fencing = false,
    misc_limits = false,
    max_clones = CONST.MAX_CLONES,
    turbo = false,
    stage_width = CONST.STAGE_WIDTH,
    stage_height = CONST.STAGE_HEIGHT,
    interpolation = false,
    -- TurboWarp's sequencer caps a frame at 0.75 of the step interval
    -- (WORK_TIME = 0.75 * currentStepTime). 0 disables the cap; a positive
    -- number is the fraction of the step interval a frame may spend working.
    -- Off by default: the cap reads the wall clock, so it is machine-speed
    -- dependent and cannot be part of the deterministic trace model.
    work_time = 0,
}
local config = S.config
do
    local raw = rawget(_G, "S2L_ENGINE_CONFIG")
    if type(raw) == "table" then
        local function flag(value, default)
            if type(value) == "boolean" then return value end
            return default
        end
        local function number(value, default)
            if type(value) == "number" and value == value and value ~= math.huge then
                return value
            end
            return default
        end
        local function fraction(value, default)
            if type(value) == "boolean" then
                return value and CONST.WORK_TIME_FRACTION or 0
            end
            if type(value) == "number" and value == value and value ~= math.huge then
                if value <= 0 then return 0 end
                if value > 1 then value = value / 100 end
                return value
            end
            return default
        end
        config.fencing = flag(raw.fencing, config.fencing)
        config.misc_limits = flag(raw.misc_limits, config.misc_limits)
        config.max_clones = number(raw.max_clones, config.max_clones)
        if config.max_clones <= 0 then config.max_clones = CONST.MAX_CLONES end
        config.turbo = flag(raw.turbo, config.turbo)
        config.stage_width = number(raw.stage_width, config.stage_width)
        config.stage_height = number(raw.stage_height, config.stage_height)
        if config.stage_width <= 0 then config.stage_width = CONST.STAGE_WIDTH end
        if config.stage_height <= 0 then config.stage_height = CONST.STAGE_HEIGHT end
        config.interpolation = flag(raw.interpolation, config.interpolation)
        config.work_time = fraction(raw.work_time, config.work_time)
    end
end
local os_clock = os.clock
local set_work_deadline = os.set_work_deadline
local set_warp_deadline = os.set_warp_deadline

-- Long pure-Lua decoders (PNG inflate, unfilter and pixel loops) run inside
-- the calling script's coroutine, or inside the click hit-test coroutine the
-- scheduler resumes each frame. They call this every few thousand iterations:
-- once a slice of wall time has gone by, the script yields the frame so the
-- window keeps painting and the decode resumes where it left off. Trace runs
-- and runs without misc limits keep the decode inside one frame so traces
-- stay deterministic.
local DECODE_SLICE = 0.1

local function decode_slice(started)
    local thread = RT.thread
    local runtime = thread ~= nil and thread.runtime or RT.active
    if runtime == nil or runtime.trace_warp or not config.misc_limits then
        return started
    end
    if thread == nil and not coroutine.isyieldable() then
        return started
    end
    local now = os_clock()
    if now - started < DECODE_SLICE then
        return started
    end
    coroutine.yield()
    return os_clock()
end

-- Wall-clock deadline (milliseconds) for a warp slice that began at `now`
-- seconds: CONST.WARP_TIME after the warp started, capped at CONST.WARP_TIME
-- after the frame began so two warp scripts in one frame cannot stack two
-- 500 ms slices into a one-second freeze.
local function warp_deadline_ms(runtime, now)
    local limit = now * 1000 + CONST.WARP_TIME
    local frame_start = runtime ~= nil and runtime.frame_start or nil
    if frame_start ~= nil then
        local frame_limit = frame_start * 1000 + CONST.WARP_TIME
        if frame_limit < limit then
            limit = frame_limit
        end
    end
    return limit
end

CONST.EFFECT_NAMES = {
    color = true, fisheye = true, whirl = true, pixelate = true,
    mosaic = true, brightness = true, ghost = true,
}
CONST.SOUND_EFFECT_NAMES = { pitch = true, pan = true }
CONST.ROTATION_STYLES = {
    ["all around"] = true, ["left-right"] = true, ["don't rotate"] = true,
}

local function perror(path, message)
    error("scratch.project: " .. path .. ": " .. message, 0)
end

local function rerror(name, message)
    error("scratch." .. name .. ": " .. message, 3)
end

local function type_name(value)
    local t = type(value)
    if t == "table" and value ~= nil and value.__scratch_null then
        return "null"
    end
    return t
end

return {
    CONST = CONST,
    S = S,
    LIB = LIB,
    STOP_ALL = STOP_ALL,
    STOP_THIS = STOP_THIS,
    STOP_THREAD = STOP_THREAD,
    RT = RT,
    TARGET_METHODS = TARGET_METHODS,
    TARGET_PROPERTIES = TARGET_PROPERTIES,
    TARGET_SETTERS = TARGET_SETTERS,
    TARGET_OBJECT_MT = TARGET_OBJECT_MT,
    is_target_object = is_target_object,
    make_target_object = make_target_object,
    target_state = target_state,
    perror = perror,
    rerror = rerror,
    type_name = type_name,
    config = config,
    os_clock = os_clock,
    set_work_deadline = set_work_deadline,
    set_warp_deadline = set_warp_deadline,
    warp_deadline_ms = warp_deadline_ms,
    decode_slice = decode_slice,
}

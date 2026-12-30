-- project -- Project spec validation, normalization and hat constructors.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local perror = state.perror
local type_name = state.type_name

local type = type

local function is_finite_number(value)
    return type(value) == "number" and value == value and
        value ~= math.huge and value ~= -math.huge
end

local function check_finite_number(value, path)
    if not is_finite_number(value) then
        perror(path, "expected a finite number, got " .. type_name(value))
    end
    return value
end

local function check_boolean(value, path)
    if type(value) ~= "boolean" then
        perror(path, "expected a boolean, got " .. type_name(value))
    end
    return value
end

local function check_string(value, path)
    if type(value) ~= "string" then
        perror(path, "expected a string, got " .. type_name(value))
    end
    return value
end

local function check_scalar(value, path)
    local t = type(value)
    if t ~= "number" and t ~= "string" and t ~= "boolean" then
        perror(path, "expected a number, string or boolean, got " .. type_name(value))
    end
    if t == "number" and not is_finite_number(value) then
        perror(path, "expected a finite number")
    end
    return value
end

local function check_array(value, path)
    if type(value) ~= "table" then
        perror(path, "expected an array, got " .. type_name(value))
    end
    local length = #value
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key ~= math.floor(key) or key < 1 or key > length then
            perror(path, "expected a dense array (invalid key " .. tostring(key) .. ")")
        end
        count = count + 1
    end
    if count ~= length then
        perror(path, "expected a dense array")
    end
    return length
end

local function check_fields(value, allowed, path)
    for key in pairs(value) do
        if type(key) ~= "string" or not allowed[key] then
            perror(path, "unknown field '" .. tostring(key) .. "'")
        end
    end
end

-- ---------------------------------------------------------------------------
-- Project specification validation
-- ---------------------------------------------------------------------------

CONST.PROJECT_FIELDS = {
    name = true, fps = true, broadcasts = true, stage = true, sprites = true,
    monitors = true, extensions = true, meta = true,
}
CONST.MONITOR_FIELDS = {
    id = true, opcode = true, params = true, key = true, sprite_name = true,
    mode = true, x = true, y = true, visible = true, width = true, height = true,
    slider_min = true, slider_max = true, is_discrete = true, value = true,
}
CONST.STAGE_FIELDS = {
    name = true, costumes = true, sounds = true, variables = true, lists = true,
    scripts = true, procedures = true, volume = true, tempo = true,
    current_costume = true, numeric_only = true, variable_names = true, variable_order = true,
    list_names = true, list_order = true, video_transparency = true, video_state = true,
    text_to_speech_language = true, comment_meta = true, variable_ids = true, list_ids = true,
}
CONST.SPRITE_FIELDS = {
    name = true, x = true, y = true, direction = true, size = true,
    visible = true, draggable = true, rotation_style = true, layer_order = true,
    current_costume = true, volume = true, costumes = true, sounds = true,
    variables = true, lists = true, scripts = true, procedures = true,
    numeric_only = true, variable_names = true, variable_order = true,
    list_names = true, list_order = true, comment_meta = true, variable_ids = true,
    list_ids = true,
}
CONST.COMMENT_META_FIELDS = {
    text = true, x = true, y = true, width = true, height = true, minimized = true,
}
CONST.COSTUME_FIELDS = {
    name = true, asset = true, resolution = true, cx = true, cy = true,
    w = true, h = true,
}
CONST.SOUND_FIELDS = {
    name = true, asset = true, samples = true, rate = true, format = true,
}
CONST.PROCEDURE_FIELDS = { proccode = true, params = true, warp = true, body = true, stops = true }
CONST.PARAM_FIELDS = { name = true, type = true, default = true }

CONST.VALID_HATS = {
    green_flag = true, key_pressed = true, this_sprite_clicked = true,
    stage_clicked = true, broadcast = true, backdrop_switches = true,
    greater_than = true, touching = true, cloned = true,
}
CONST.HAT_EVENT_KINDS = {
    green_flag = "green_flag",
    key_pressed = "key_pressed",
    clicked = "this_sprite_clicked",
    stage_clicked = "stage_clicked",
    broadcast = "broadcast",
    backdrop_switches_to = "backdrop_switches",
    greater_than = "greater_than",
    touching = "touching",
    clone = "cloned",
}

local function normalize_costume(costume, path)
    if type(costume) ~= "table" then
        perror(path, "expected a costume table, got " .. type_name(costume))
    end
    check_fields(costume, CONST.COSTUME_FIELDS, path)
    local name = check_string(costume.name, path .. ".name")
    local asset = costume.asset
    if asset == nil then
        asset = ""
    end
    asset = check_string(asset, path .. ".asset")
    local resolution = costume.resolution
    if resolution == nil then
        resolution = 1
    end
    check_finite_number(resolution, path .. ".resolution")
    if resolution <= 0 then
        perror(path .. ".resolution", "must be greater than zero")
    end
    local cx = costume.cx
    if cx == nil then cx = 0 end
    check_finite_number(cx, path .. ".cx")
    local cy = costume.cy
    if cy == nil then cy = 0 end
    check_finite_number(cy, path .. ".cy")
    local w, h = costume.w, costume.h
    if w ~= nil then
        check_finite_number(w, path .. ".w")
        if w < 0 then perror(path .. ".w", "must not be negative") end
    end
    if h ~= nil then
        check_finite_number(h, path .. ".h")
        if h < 0 then perror(path .. ".h", "must not be negative") end
    end
    return {
        name = name, asset = asset, resolution = resolution,
        cx = cx, cy = cy, w = w, h = h,
    }
end

local function normalize_sound(sound, path)
    if type(sound) ~= "table" then
        perror(path, "expected a sound table, got " .. type_name(sound))
    end
    check_fields(sound, CONST.SOUND_FIELDS, path)
    local name = check_string(sound.name, path .. ".name")
    local asset = sound.asset
    if asset == nil then
        asset = ""
    end
    asset = check_string(asset, path .. ".asset")
    local samples = sound.samples
    if samples == nil then samples = 0 end
    check_finite_number(samples, path .. ".samples")
    if samples < 0 then perror(path .. ".samples", "must not be negative") end
    local rate = sound.rate
    if rate == nil then rate = 44100 end
    check_finite_number(rate, path .. ".rate")
    if rate <= 0 then perror(path .. ".rate", "must be greater than zero") end
    local format = sound.format
    if format ~= nil then
        format = check_string(format, path .. ".format")
    end
    return {
        name = name, asset = asset, samples = samples, rate = rate,
        format = format,
    }
end

local function normalize_costumes(list, path)
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_costume(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_sounds(list, path)
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_sound(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_variables(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of variables, got " .. type_name(map))
    end
    local result = {}
    for key, value in pairs(map) do
        if type(key) ~= "string" then
            perror(path, "variable names must be strings (got " .. type_name(key) .. ")")
        end
        result[key] = check_scalar(value, path .. "[" .. ("'" .. key .. "'") .. "]")
    end
    return result
end

local function normalize_lists(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of lists, got " .. type_name(map))
    end
    local result = {}
    for key, value in pairs(map) do
        if type(key) ~= "string" then
            perror(path, "list names must be strings (got " .. type_name(key) .. ")")
        end
        local item_path = path .. "[" .. ("'" .. key .. "'") .. "]"
        local length = check_array(value, item_path)
        local copy = {}
        for i = 1, length do
            local item = value[i]
            local item_type = type(item)
            if item_type == "number" then
                if not is_finite_number(item) then
                    check_scalar(item, item_path .. "[" .. i .. "]")
                end
            elseif item_type ~= "string" and item_type ~= "boolean" then
                check_scalar(item, item_path .. "[" .. i .. "]")
            end
            copy[i] = item
        end
        result[key] = copy
    end
    return result
end

local function copy_string_map(map, path)
    if map == nil then return nil end
    if type(map) ~= "table" then
        perror(path, "expected a table, got " .. type_name(map))
    end
    local result = {}
    for key, value in pairs(map) do
        if type(key) ~= "string" then
            perror(path, "keys must be strings (got " .. type_name(key) .. ")")
        end
        result[key] = check_string(value, path .. "[" .. ("'" .. key .. "'") .. "]")
    end
    return result
end

local function copy_string_list(list, path)
    if list == nil then return nil end
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = check_string(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function normalize_comment_meta(list, path)
    if list == nil then return nil end
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        local entry = list[i]
        local entry_path = path .. "[" .. i .. "]"
        if type(entry) ~= "table" then
            perror(entry_path, "expected a comment table, got " .. type_name(entry))
        end
        check_fields(entry, CONST.COMMENT_META_FIELDS, entry_path)
        local x = entry.x
        if x == nil then x = 0 end
        local y = entry.y
        if y == nil then y = 0 end
        local width = entry.width
        if width == nil then width = 200 end
        local height = entry.height
        if height == nil then height = 100 end
        local minimized = entry.minimized
        if minimized == nil then minimized = false end
        result[i] = {
            text = check_string(entry.text, entry_path .. ".text"),
            x = check_finite_number(x, entry_path .. ".x"),
            y = check_finite_number(y, entry_path .. ".y"),
            width = check_finite_number(width, entry_path .. ".width"),
            height = check_finite_number(height, entry_path .. ".height"),
            minimized = check_boolean(minimized, entry_path .. ".minimized"),
        }
    end
    return result
end

local function normalize_monitor(monitor, path)
    if type(monitor) ~= "table" then
        perror(path, "expected a monitor table, got " .. type_name(monitor))
    end
    check_fields(monitor, CONST.MONITOR_FIELDS, path)
    local id = check_string(monitor.id, path .. ".id")
    local opcode = check_string(monitor.opcode, path .. ".opcode")
    local params = monitor.params
    if params == nil then params = {} end
    if type(params) ~= "table" then
        perror(path .. ".params", "expected a table of parameters, got " .. type_name(params))
    end
    local normalized_params = {}
    for key, value in pairs(params) do
        if type(key) ~= "string" then
            perror(path .. ".params", "parameter names must be strings (got " .. type_name(key) .. ")")
        end
        normalized_params[key] = check_string(value, path .. ".params[" .. ("'" .. key .. "'") .. "]")
    end
    local key = monitor.key
    if key ~= nil then
        key = check_string(key, path .. ".key")
    end
    local sprite_name = monitor.sprite_name
    if sprite_name ~= nil then
        sprite_name = check_string(sprite_name, path .. ".sprite_name")
    end
    local mode = monitor.mode
    if mode == nil then mode = "default" end
    mode = check_string(mode, path .. ".mode")
    local x = monitor.x
    if x ~= nil then x = check_finite_number(x, path .. ".x") end
    local y = monitor.y
    if y ~= nil then y = check_finite_number(y, path .. ".y") end
    local visible = monitor.visible
    if visible == nil then visible = true end
    visible = check_boolean(visible, path .. ".visible")
    local width = monitor.width
    if width == nil then width = 0 end
    width = check_finite_number(width, path .. ".width")
    local height = monitor.height
    if height == nil then height = 0 end
    height = check_finite_number(height, path .. ".height")
    local slider_min = monitor.slider_min
    if slider_min == nil then slider_min = 0 end
    slider_min = check_finite_number(slider_min, path .. ".slider_min")
    local slider_max = monitor.slider_max
    if slider_max == nil then slider_max = 100 end
    slider_max = check_finite_number(slider_max, path .. ".slider_max")
    local is_discrete = monitor.is_discrete
    if is_discrete == nil then is_discrete = true end
    is_discrete = check_boolean(is_discrete, path .. ".is_discrete")
    local value = monitor.value
    if value ~= nil then
        local value_path = path .. ".value"
        if type(value) == "table" then
            local length = check_array(value, value_path)
            local copy = {}
            for i = 1, length do
                copy[i] = check_scalar(value[i], value_path .. "[" .. i .. "]")
            end
            value = copy
        else
            value = check_scalar(value, value_path)
        end
    end
    return {
        id = id, opcode = opcode, params = normalized_params, key = key,
        sprite_name = sprite_name, mode = mode,
        x = x, y = y, visible = visible,
        width = width, height = height,
        slider_min = slider_min, slider_max = slider_max,
        is_discrete = is_discrete, value = value,
    }
end

local function normalize_monitors(list, path)
    if list == nil then return {} end
    local length = check_array(list, path)
    local result = {}
    for i = 1, length do
        result[i] = normalize_monitor(list[i], path .. "[" .. i .. "]")
    end
    return result
end

local function count_proccode_params(proccode)
    local count = 0
    local index = 1
    while true do
        local start_position = proccode:find("%", index, true)
        if start_position == nil then
            break
        end
        local kind = proccode:sub(start_position + 1, start_position + 1)
        if kind == "n" or kind == "s" or kind == "b" then
            count = count + 1
        end
        index = start_position + 1
    end
    return count
end

local function normalize_procedure(definition, path)
    if type(definition) ~= "table" then
        perror(path, "expected a procedure table, got " .. type_name(definition))
    end
    check_fields(definition, CONST.PROCEDURE_FIELDS, path)
    local proccode = check_string(definition.proccode, path .. ".proccode")
    local params = definition.params
    if params == nil then params = {} end
    local length = check_array(params, path .. ".params")
    local normalized_params = {}
    for i = 1, length do
        local parameter = params[i]
        local parameter_path = path .. ".params[" .. i .. "]"
        if type(parameter) ~= "table" then
            perror(parameter_path, "expected a parameter table, got " .. type_name(parameter))
        end
        check_fields(parameter, CONST.PARAM_FIELDS, parameter_path)
        local name = check_string(parameter.name, parameter_path .. ".name")
        local kind = parameter.type
        if kind == nil then kind = "number" end
        if kind ~= "number" and kind ~= "boolean" and kind ~= "string" then
            perror(parameter_path .. ".type", "expected 'number', 'string' or 'boolean', got " .. tostring(kind))
        end
        local default = parameter.default
        if default == nil then default = "" end
        check_scalar(default, parameter_path .. ".default")
        normalized_params[i] = { name = name, type = kind, default = default }
    end
    local placeholders = count_proccode_params(proccode)
    if placeholders ~= length then
        perror(path .. ".proccode", "has " .. placeholders .. " parameter placeholders but " ..
            length .. " params were declared")
    end
    local warp = definition.warp
    if warp == nil then warp = false end
    check_boolean(warp, path .. ".warp")
    local stops = definition.stops
    if stops ~= nil then
        check_boolean(stops, path .. ".stops")
    end
    local body = definition.body
    if type(body) ~= "function" then
        perror(path .. ".body", "expected a function, got " .. type_name(body))
    end
    return {
        key = nil, proccode = proccode, params = normalized_params,
        warp = warp, stops = stops, body = body,
    }
end

local function normalize_procedures(map, path)
    if type(map) ~= "table" then
        perror(path, "expected a table of procedures, got " .. type_name(map))
    end
    local result = {}
    for key, definition in pairs(map) do
        if type(key) ~= "string" and type(key) ~= "number" then
            perror(path, "procedure keys must be strings (got " .. type_name(key) .. ")")
        end
        local procedure = normalize_procedure(definition, path .. "[" .. tostring(key) .. "]")
        procedure.key = tostring(key)
        result[tostring(key)] = procedure
    end
    return result
end

local function normalize_hat(hat, path)
    if type(hat) ~= "table" then
        perror(path, "expected a hat descriptor, got " .. type_name(hat))
    end
    local kind, fn
    local fn_field = "fn"
    local key = hat.key
    local message = hat.message
    local backdrop = hat.backdrop
    local backdrop_field = "backdrop"
    local menu = hat.menu
    local menu_field = "menu"
    local object = hat.object
    if hat.kind == nil and hat.when ~= nil then
        local event = hat.when
        if type(event) ~= "string" then
            perror(path .. ".when", "expected a string, got " .. type_name(event))
        end
        kind = CONST.HAT_EVENT_KINDS[event]
        if kind == nil then
            perror(path .. ".when", "unknown or missing hat kind '" .. tostring(event) .. "'")
        end
        fn = hat.run
        fn_field = "run"
        if kind == "backdrop_switches" then
            backdrop = hat.name
            backdrop_field = "name"
        elseif kind == "greater_than" then
            menu = hat.what
            menu_field = "what"
        end
    else
        kind = hat.kind
        fn = hat.fn
    end
    if type(kind) ~= "string" or not CONST.VALID_HATS[kind] then
        perror(path .. ".kind", "unknown or missing hat kind '" .. tostring(kind) .. "'")
    end
    if type(fn) ~= "function" then
        perror(path .. "." .. fn_field, "expected a function, got " .. type_name(fn))
    end
    local normalized = { kind = kind, fn = fn }
    if kind == "key_pressed" then
        normalized.key = check_string(key, path .. ".key")
        normalized.key_lower = LIB.lower(normalized.key)
    elseif kind == "broadcast" then
        normalized.message = check_string(message, path .. ".message")
        normalized.message_lower = LIB.lower(normalized.message)
    elseif kind == "backdrop_switches" then
        normalized.backdrop = check_string(backdrop, path .. "." .. backdrop_field)
        normalized.backdrop_lower = LIB.lower(normalized.backdrop)
    elseif kind == "greater_than" then
        if menu ~= "timer" and menu ~= "loudness" then
            perror(path .. "." .. menu_field, "expected 'timer' or 'loudness', got " .. tostring(menu))
        end
        normalized.menu = menu
        normalized.value = check_finite_number(hat.value, path .. ".value")
    elseif kind == "touching" then
        normalized.object = check_string(object, path .. ".object")
    end
    return normalized
end

local function normalize_scripts(list, path)
    local length = check_array(list, path)
    local result = {}
    -- Which broadcast messages this target listens for, lowercased, so a
    -- broadcast can skip targets that cannot have a matching hat instead of
    -- running hat_matches over every hat of every target. Mast 3D has 112
    -- hats and broadcasts about fifteen times a frame.
    local messages = nil
    local broadcast_hats = nil
    for i = 1, length do
        local entry = list[i]
        local hat
        if type(entry) == "function" then
            hat = { kind = "green_flag", fn = entry }
        else
            hat = normalize_hat(entry, path .. "[" .. i .. "]")
        end
        result[i] = hat
        if hat.kind == "broadcast" then
            local message = hat.message_lower
            if messages == nil then
                messages = {}
            end
            messages[message] = true
            if broadcast_hats == nil then
                broadcast_hats = {}
            end
            local hats = broadcast_hats[message]
            if hats == nil then
                hats = {}
                broadcast_hats[message] = hats
            end
            hats[#hats + 1] = hat
        end
    end
    if messages ~= nil then
        result.broadcast_messages = messages
        result.broadcast_hats = broadcast_hats
    end
    return result
end

-- A decompiled project lists the variables whose canonical table entry the
-- emitter never writes: nothing in the scripts reads them as anything but a
-- number, so only the numeric shadow is kept up to date. Their value lives in
-- that shadow, which is what clones inherit and what traces report.
CONST.normalize_numeric_only = function(list, path)
    if list == nil then return {} end
    local names = {}
    if type(list) ~= "table" then
        perror(path, "expected a list of variable names, got " .. type_name(list))
    end
    for i = 1, #list do
        names[i] = check_string(list[i], path .. "[" .. i .. "]")
    end
    return names
end

local function normalize_base_target(spec, path, is_stage, index)
    local costumes = spec.costumes
    if costumes == nil then costumes = {} end
    local sounds = spec.sounds
    if sounds == nil then sounds = {} end
    local variables = spec.variables
    if variables == nil then variables = {} end
    local lists = spec.lists
    if lists == nil then lists = {} end
    local scripts = spec.scripts
    if scripts == nil then scripts = {} end
    local procedures = spec.procedures
    if procedures == nil then procedures = {} end

    local normalized = {
        is_stage = is_stage,
        costumes = normalize_costumes(costumes, path .. ".costumes"),
        sounds = normalize_sounds(sounds, path .. ".sounds"),
        variables = normalize_variables(variables, path .. ".variables"),
        lists = normalize_lists(lists, path .. ".lists"),
        scripts = normalize_scripts(scripts, path .. ".scripts"),
        procedures = normalize_procedures(procedures, path .. ".procedures"),
        numeric_only = CONST.normalize_numeric_only(spec.numeric_only, path .. ".numeric_only"),
        x = 0, y = 0, direction = 90, size = 100,
        visible = true, draggable = false, rotation_style = "all around",
        layer_order = 0, current_costume = 0, volume = 100, tempo = 60,
        index = index,
    }

    if spec.volume ~= nil then
        normalized.volume = check_finite_number(spec.volume, path .. ".volume")
    end
    if spec.tempo ~= nil then
        if is_stage then
            normalized.tempo = check_finite_number(spec.tempo, path .. ".tempo")
        end
    end
    if spec.current_costume ~= nil then
        local current = check_finite_number(spec.current_costume, path .. ".current_costume")
        if current ~= math.floor(current) or current < 0 then
            perror(path .. ".current_costume", "expected a non-negative integer")
        end
        normalized.current_costume = current
    end
    if #normalized.costumes > 0 and normalized.current_costume >= #normalized.costumes then
        normalized.current_costume = normalized.current_costume % #normalized.costumes
    end
    local variable_names = spec.variable_names
    if type(variable_names) == "table" then
        local copy = {}
        for key, value in pairs(variable_names) do
            if type(key) == "string" and type(value) == "string" then
                copy[key] = value
            end
        end
        normalized.variable_names = copy
    end
    local variable_order = spec.variable_order
    if type(variable_order) == "table" then
        local copy = {}
        for i = 1, #variable_order do
            if type(variable_order[i]) == "string" then
                copy[#copy + 1] = variable_order[i]
            end
        end
        normalized.variable_order = copy
    end
    local list_names = spec.list_names
    if type(list_names) == "table" then
        local copy = {}
        for key, value in pairs(list_names) do
            if type(key) == "string" and type(value) == "string" then
                copy[key] = value
            end
        end
        normalized.list_names = copy
    end
    local list_order = spec.list_order
    if type(list_order) == "table" then
        local copy = {}
        for i = 1, #list_order do
            if type(list_order[i]) == "string" then
                copy[#copy + 1] = list_order[i]
            end
        end
        normalized.list_order = copy
    end
    if spec.variable_ids ~= nil then
        normalized.variable_ids = copy_string_map(spec.variable_ids, path .. ".variable_ids")
    end
    if spec.list_ids ~= nil then
        normalized.list_ids = copy_string_map(spec.list_ids, path .. ".list_ids")
    end
    if spec.comment_meta ~= nil then
        normalized.comment_meta = normalize_comment_meta(spec.comment_meta, path .. ".comment_meta")
    end
    return normalized
end

local function normalize_stage(spec, path)
    if type(spec) ~= "table" then
        perror(path, "expected the stage table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.STAGE_FIELDS, path)
    local stage = normalize_base_target(spec, path, true, 0)
    local name = spec.name
    if name == nil then name = "Stage" end
    stage.name = check_string(name, path .. ".name")
    if spec.video_transparency ~= nil then
        local transparency = check_finite_number(spec.video_transparency, path .. ".video_transparency")
        if transparency < 0 or transparency > 100 then
            perror(path .. ".video_transparency", "expected a number between 0 and 100")
        end
        stage.video_transparency = transparency
    end
    if spec.video_state ~= nil then
        local video_state = check_string(spec.video_state, path .. ".video_state")
        if video_state ~= "on" and video_state ~= "off" and video_state ~= "on-flipped" then
            perror(path .. ".video_state", "expected 'on', 'off' or 'on-flipped'")
        end
        stage.video_state = video_state
    end
    if spec.text_to_speech_language ~= nil then
        stage.text_to_speech_language = check_string(spec.text_to_speech_language,
            path .. ".text_to_speech_language")
    end
    return stage
end

local function normalize_sprite(spec, path, index)
    if type(spec) ~= "table" then
        perror(path, "expected a sprite table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.SPRITE_FIELDS, path)
    local sprite = normalize_base_target(spec, path, false, index)
    sprite.name = check_string(spec.name, path .. ".name")
    if sprite.name == "" then
        perror(path .. ".name", "must not be empty")
    end

    local numeric_fields = { "x", "y", "direction", "size", "layer_order" }
    for i = 1, #numeric_fields do
        local field = numeric_fields[i]
        if spec[field] ~= nil then
            sprite[field] = check_finite_number(spec[field], path .. "." .. field)
        end
    end
    if spec.visible ~= nil then
        sprite.visible = check_boolean(spec.visible, path .. ".visible")
    end
    if spec.draggable ~= nil then
        sprite.draggable = check_boolean(spec.draggable, path .. ".draggable")
    end
    if spec.rotation_style ~= nil then
        local style = check_string(spec.rotation_style, path .. ".rotation_style")
        if not CONST.ROTATION_STYLES[style] then
            perror(path .. ".rotation_style", "expected 'all around', 'left-right' or \"don't rotate\"")
        end
        sprite.rotation_style = style
    end
    if spec.layer_order == nil then
        sprite.layer_order = index
    end
    return sprite
end

function S.project(spec)
    if type(spec) ~= "table" then
        perror("project", "expected a table, got " .. type_name(spec))
    end
    check_fields(spec, CONST.PROJECT_FIELDS, "project")

    local name = spec.name
    if name == nil then name = "Project" end
    name = check_string(name, "project.name")

    local fps = spec.fps
    if fps == nil then fps = CONST.DEFAULT_FPS end
    check_finite_number(fps, "project.fps")
    if fps ~= 30 and fps ~= 60 then
        perror("project.fps", "expected 30 or 60, got " .. tostring(fps))
    end

    local broadcasts = spec.broadcasts
    if broadcasts == nil then broadcasts = {} end
    local broadcast_length = check_array(broadcasts, "project.broadcasts")
    local broadcast_list = {}
    for i = 1, broadcast_length do
        broadcast_list[i] = check_string(broadcasts[i], "project.broadcasts[" .. i .. "]")
    end

    local stage_spec = spec.stage
    if stage_spec == nil then stage_spec = {} end
    local stage = normalize_stage(stage_spec, "project.stage")

    local sprites_spec = spec.sprites
    if sprites_spec == nil then sprites_spec = {} end
    local sprite_length = check_array(sprites_spec, "project.sprites")
    local sprites = {}
    local names = {}
    for i = 1, sprite_length do
        local sprite = normalize_sprite(sprites_spec[i], "project.sprites[" .. i .. "]", i)
        if names[sprite.name] then
            perror("project.sprites[" .. i .. "].name", "duplicate sprite name '" .. sprite.name .. "'")
        end
        names[sprite.name] = true
        sprites[i] = sprite
    end

    local monitors = normalize_monitors(spec.monitors, "project.monitors")

    local project = {
        _scratch_project = true,
        name = name,
        fps = fps,
        broadcasts = broadcast_list,
        stage = stage,
        sprites = sprites,
        monitors = monitors,
    }
    if spec.extensions ~= nil then
        project.extensions = copy_string_list(spec.extensions, "project.extensions")
    end
    if spec.meta ~= nil then
        project.meta = copy_string_map(spec.meta, "project.meta")
    end
    return project
end

-- ---------------------------------------------------------------------------
-- Hat constructors
-- ---------------------------------------------------------------------------

-- Assemble a script list from modules, so a sprite whose scripts are split
-- across `sprites/<name>/<group>.lua` can still declare one `scripts` list:
-- `scripts = scratch.scripts{ "sprites.Cat.green_flag", ... }`.
function S.scripts(modules)
    local result = {}
    for _, name in ipairs(modules) do
        for _, script in ipairs(require(name)) do
            result[#result + 1] = script
        end
    end
    return result
end

-- Merge keyed tables from modules, for procedures, variables and lists that
-- were split across several files: `scratch.merge{ "sprites.Cat.procedures_1",
-- ... }`.  Later modules win on a duplicate key.
function S.merge(modules)
    local result = {}
    for _, name in ipairs(modules) do
        for key, value in pairs(require(name)) do
            result[key] = value
        end
    end
    return result
end

function S.when_green_flag(fn)
    return { kind = "green_flag", fn = fn }
end

function S.when_key_pressed(key, fn)
    return { kind = "key_pressed", key = key,
        key_lower = type(key) == "string" and LIB.lower(key) or nil, fn = fn }
end

function S.when_this_sprite_clicked(fn)
    return { kind = "this_sprite_clicked", fn = fn }
end

function S.when_stage_clicked(fn)
    return { kind = "stage_clicked", fn = fn }
end

function S.when_broadcast(message, fn)
    return { kind = "broadcast", message = message,
        message_lower = type(message) == "string" and LIB.lower(message) or nil, fn = fn }
end

function S.when_backdrop_switches_to(backdrop, fn)
    return { kind = "backdrop_switches", backdrop = backdrop,
        backdrop_lower = type(backdrop) == "string" and LIB.lower(backdrop) or nil, fn = fn }
end

function S.when_greater_than(menu, value, fn)
    return { kind = "greater_than", menu = menu, value = value, fn = fn }
end

function S.when_touching(object, fn)
    return { kind = "touching", object = object, fn = fn }
end

function S.when_cloned(fn)
    return { kind = "cloned", fn = fn }
end

return {
    is_finite_number = is_finite_number,
    check_finite_number = check_finite_number,
    check_boolean = check_boolean,
    check_string = check_string,
    check_scalar = check_scalar,
    check_array = check_array,
    check_fields = check_fields,
    normalize_costume = normalize_costume,
    normalize_sound = normalize_sound,
    normalize_costumes = normalize_costumes,
    normalize_sounds = normalize_sounds,
    normalize_variables = normalize_variables,
    normalize_lists = normalize_lists,
    normalize_monitor = normalize_monitor,
    normalize_monitors = normalize_monitors,
    count_proccode_params = count_proccode_params,
    normalize_procedure = normalize_procedure,
    normalize_procedures = normalize_procedures,
    normalize_hat = normalize_hat,
    normalize_scripts = normalize_scripts,
    normalize_base_target = normalize_base_target,
    normalize_stage = normalize_stage,
    normalize_sprite = normalize_sprite,
}

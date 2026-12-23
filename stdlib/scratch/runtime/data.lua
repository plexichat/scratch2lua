-- data -- Variables, lists and data blocks.
-- Split from stdlib/scratch.lua; see stdlib/scratch.lua for the entry point.

local state = require("scratch.runtime.state")
local S = state.S
local CONST = state.CONST
local LIB = state.LIB
local RT = state.RT
local rerror = state.rerror
local type_name = state.type_name

local values = require("scratch.runtime.values")
local compare_values = values.compare_values
local to_number = values.to_number
local to_string = values.to_string

local target = require("scratch.runtime.target")
local refresh_variable_shadows = target.refresh_variable_shadows

local runtime_mod = require("scratch.runtime.runtime")
local random_unit = runtime_mod.random_unit

local threads = require("scratch.runtime.threads")
local require_current = threads.require_current

local type = type
local tonumber = tonumber
local floor = math.floor

local lookup_variable
local lookup_list

-- ---------------------------------------------------------------------------
-- Data
-- ---------------------------------------------------------------------------

CONST.LIST_INVALID = {}
CONST.LIST_ALL = {}

local function normalize_scope(scope, name)
    if scope == nil then
        return nil
    end
    if scope ~= "global" then
        rerror(name, "scope must be \"global\" or omitted")
    end
    return "global"
end

lookup_variable = function(target, name, scope)
    if type(name) ~= "string" then
        rerror("variable", "variable name must be a string, got " .. type_name(name))
    end
    if scope ~= nil and scope ~= "global" then
        normalize_scope(scope, "variable")
    end
    local runtime = target.__runtime
    if scope == "global" or target.is_stage then
        local value = runtime.stage.vars[name]
        if value ~= nil then
            return runtime.stage.vars, name, runtime.stage
        end
        runtime.stage.vars[name] = 0
        return runtime.stage.vars, name, runtime.stage
    end
    local value = target.vars[name]
    if value ~= nil then
        return target.vars, name, target
    end
    local global = runtime.stage.vars[name]
    if global ~= nil then
        return runtime.stage.vars, name, runtime.stage
    end
    target.vars[name] = 0
    return target.vars, name, target
end

lookup_list = function(target, name, scope)
    if type(name) ~= "string" then
        rerror("list", "list name must be a string, got " .. type_name(name))
    end
    if scope ~= nil and scope ~= "global" then
        normalize_scope(scope, "list")
    end
    local runtime = target.__runtime
    if scope == "global" or target.is_stage then
        local value = runtime.stage.lists[name]
        if value ~= nil then
            return value
        end
        runtime.stage.lists[name] = {}
        table.insert(runtime.stage.list_names, name)
        table.sort(runtime.stage.list_names)
        return runtime.stage.lists[name]
    end
    local value = target.lists[name]
    if value ~= nil then
        return value
    end
    local global = runtime.stage.lists[name]
    if global ~= nil then
        return global
    end
    target.lists[name] = {}
    table.insert(target.list_names, name)
    table.sort(target.list_names)
    return target.lists[name]
end

local function resolve_list_value(first, scope, block_name)
    if type(first) == "table" then
        return first
    end
    local _, target = require_current(block_name)
    return lookup_list(target, first, scope)
end

function S.get(name, scope)
    local _, target = require_current("get")
    local map, key = lookup_variable(target, name, scope)
    return map[key]
end

function S.set(name, value, scope)
    local _, target = require_current("set")
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = value == nil and "" or value
    refresh_variable_shadows(owner, key)
end

function S.change(name, value, scope)
    local _, target = require_current("change")
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = to_number(map[key]) + to_number(value)
    refresh_variable_shadows(owner, key)
end

function S.set_var(name, value, scope)
    -- Hot path: the receiver is already CURRENT.target and an existing
    -- sprite-local variable resolves to the receiver's own table, so both the
    -- helper call and the lookup are skipped. Anything else — a new name, a
    -- global, the stage — takes the general path, which raises the same errors
    -- at the same level.
    local target = RT.target
    if target == nil then
        require_current("set_var")
    end
    local store = value
    if store == nil then
        store = ""
    end
    local vars = target.vars_raw or target.vars
    if scope == nil and vars[name] ~= nil then
        vars[name] = store
        local n = target.n
        if n ~= nil then
            local nv = tonumber(store)
            if nv == nil then
                if type(store) == "string" then
                    local first = LIB.byte(store, 1)
                    if first == nil or not ((first >= 48 and first <= 57) or first == 73 or
                            first == 43 or first == 45 or first == 46 or first == 32 or
                            (first >= 9 and first <= 13)) then
                        nv = 0
                    else
                        nv = to_number(store)
                    end
                else
                    nv = to_number(store)
                end
            elseif nv ~= nv then
                nv = 0
            end
            n[name] = nv
        end
        return
    end
    local map, key, owner = lookup_variable(target, name, scope)
    map[key] = store
    local n = owner.n
    if n ~= nil then
        local stored = map[key]
        local nv = tonumber(stored)
        if nv ~= nil then
            if nv ~= nv then nv = 0 end
            n[key] = nv
        else
            n[key] = to_number(stored)
        end
    end
end

function S.get_var(name, scope)
    local _, target = require_current("get_var")
    local map, key = lookup_variable(target, name, scope)
    return map[key]
end

function S.show_variable(name, scope)
    local _, target = require_current("show_variable")
    lookup_variable(target, name, scope)
end

function S.hide_variable(name, scope)
    local _, target = require_current("hide_variable")
    lookup_variable(target, name, scope)
end

local function to_list_index(index, length, accept_all)
    if type(index) == "number" then
        if index ~= index then
            return CONST.LIST_INVALID
        end
        local position = floor(index)
        if position < 1 or position > length then
            return CONST.LIST_INVALID
        end
        return position
    end
    if index == "all" then
        if accept_all then
            return CONST.LIST_ALL
        end
        return CONST.LIST_INVALID
    elseif index == "last" then
        if length > 0 then
            return length
        end
        return CONST.LIST_INVALID
    elseif index == "random" or index == "any" then
        if length > 0 then
            local runtime = RT.active
            return 1 + floor(random_unit(runtime) * length)
        end
        return CONST.LIST_INVALID
    end
    local number = tonumber(index)
    if number == nil then
        number = to_number(index)
    elseif number ~= number then
        number = 0
    end
    index = LIB.floor(number)
    if index < 1 or index > length then
        return CONST.LIST_INVALID
    end
    return index
end

function S.list_item(list, index, scope)
    if scope == nil and type(list) == "table" then
        local number = tonumber(index)
        if number ~= nil then
            local position = floor(number)
            if position >= 1 and position <= #list then
                return list[position]
            end
            return ""
        end
    end
    list = resolve_list_value(list, scope, "list_item")
    local position = to_list_index(index, #list, false)
    if position == CONST.LIST_INVALID then
        return ""
    end
    return list[position]
end

function S.list_set(list, index, value, scope)
    if scope == nil and type(list) == "table" then
        local number = tonumber(index)
        if number ~= nil then
            if number == number then
                local position = floor(number)
                if position >= 1 and position <= #list then
                    list[position] = value
                end
            end
            return
        end
    end
    list = resolve_list_value(list, scope, "list_set")
    local position = to_list_index(index, #list, false)
    if position == CONST.LIST_INVALID then
        return
    end
    list[position] = value
end

local function list_remove_index(list, index)
    if type(index) == "number" and index == index then
        local position = floor(index)
        if position >= 1 and position <= #list then
            table.remove(list, position)
        end
        return
    end
    local position = to_list_index(index, #list, true)
    if position == CONST.LIST_INVALID then
        return
    elseif position == CONST.LIST_ALL then
        for i = #list, 1, -1 do
            list[i] = nil
        end
        return
    end
    table.remove(list, position)
end

function S.list_add(list, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_add")
    end
    if #list < CONST.LIST_ITEM_LIMIT then
        list[#list + 1] = item
    end
end

function S.list_delete(list, index, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_delete")
    end
    list_remove_index(list, index)
end

function S.list_remove(list, index, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_remove")
    end
    list_remove_index(list, index)
end

function S.list_delete_all(list, scope)
    local kind = type(list)
    if kind == "table" then
        for i = #list, 1, -1 do
            list[i] = nil
        end
        return
    end
    list = resolve_list_value(list, scope, "list_delete_all")
    for i = #list, 1, -1 do
        list[i] = nil
    end
end

function S.list_insert(list, index, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_insert")
    end
    local length = #list
    local position
    if type(index) == "number" and index == index then
        position = floor(index)
        if position < 1 or position > length + 1 then
            return
        end
    else
        position = to_list_index(index, length + 1, false)
        if position == CONST.LIST_INVALID then
            return
        end
    end
    if position > CONST.LIST_ITEM_LIMIT then
        return
    end
    table.insert(list, position, item)
    if #list > CONST.LIST_ITEM_LIMIT then
        list[#list] = nil
    end
end

function S.list_replace(list, index, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_replace")
    end
    local position
    if type(index) == "number" and index == index then
        position = floor(index)
        if position < 1 or position > #list then
            return
        end
    else
        position = to_list_index(index, #list, false)
        if position == CONST.LIST_INVALID then
            return
        end
    end
    list[position] = item
end

function S.list_index_of(list, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_index_of")
    end
    local length = #list
    if type(item) == "string" then
        local first = LIB.byte(item, 1)
        if first ~= nil and not ((first >= 48 and first <= 57) or first == 73 or
                first == 43 or first == 45 or first == 46 or first == 32 or
                (first >= 9 and first <= 13)) then
            local needle = LIB.lower(item)
            for i = 1, length do
                local value = list[i]
                if value == item then
                    return i
                end
                if type(value) == "string" then
                    local vfirst = LIB.byte(value, 1)
                    if vfirst ~= nil and not ((vfirst >= 48 and vfirst <= 57) or vfirst == 73 or
                            vfirst == 43 or vfirst == 45 or vfirst == 46 or vfirst == 32 or
                            (vfirst >= 9 and vfirst <= 13)) then
                        if LIB.lower(value) == needle then
                            return i
                        end
                    elseif compare_values(value, item) == 0 then
                        return i
                    end
                elseif compare_values(value, item) == 0 then
                    return i
                end
            end
            return 0
        end
    end
    for i = 1, length do
        local value = list[i]
        if value == item or compare_values(value, item) == 0 then
            return i
        end
    end
    return 0
end

function S.list_length(list, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_length")
    end
    return #list
end

local function raw_equal(a, b)
    return a == b
end

function S.list_contains(list, item, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_contains")
    end
    local length = #list
    for i = 1, length do
        if list[i] == item then
            return true
        end
    end
    for i = 1, length do
        if compare_values(list[i], item) == 0 then
            return true
        end
    end
    return false
end

function S.list_contents(list, scope)
    if type(list) ~= "table" then
        list = resolve_list_value(list, scope, "list_contents")
    end
    local parts = {}
    local all_letters = true
    local length = #list
    for i = 1, length do
        local item = list[i]
        if all_letters and (type(item) ~= "string" or #item ~= 1) then
            all_letters = false
        end
        parts[i] = to_string(item)
    end
    return table.concat(parts, all_letters and "" or " ")
end

return {
    lookup_variable = lookup_variable,
    lookup_list = lookup_list,
    normalize_scope = normalize_scope,
    resolve_list_value = resolve_list_value,
    to_list_index = to_list_index,
    list_remove_index = list_remove_index,
}

local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch

local function sprite(snapshot)
    return H.target(snapshot, "Sprite1", false)
end

-- Native variable/list tables are the real storage.
do
    local project = H.project {
        stage = { variables = { global = 9 } },
        sprites = { H.sprite {
            variables = { score = 0, ["my var"] = 1, global = 2 },
            lists = { items = { 1, 2, 3 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.score = 5
                    self.vars["my var"] = 3
                    self.lists.items[1] = 99
                    table.insert(self.lists.items, 4)
                    self.vars.dynamic = 7
                    self.lists.dynamic_list = { "x" }
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.score, 5, "native variable write")
    H.eq(target.variables["my var"], 3, "variable with spaces")
    H.eq(target.variables.dynamic, 7, "new native variable tracked")
    H.eq(target.lists.items[1], 99, "native list write")
    H.eq(target.lists.items[4], 4, "table.insert on native list")
    H.eq(target.lists.dynamic_list[1], "x", "new native list tracked")
end

-- Sprite locals shadow globals unless the global scope is explicit.
do
    local project = H.project {
        stage = { variables = { value = 9 } },
        sprites = { H.sprite {
            variables = { value = 2 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.local_result = scratch.get("value")
                    self.vars.global_result = scratch.get("value", "global")
                    scratch.set("value", 5)
                    scratch.set("value", 10, "global")
                    scratch.change("value", 1)
                    scratch.change("value", 1, "global")
                    self.vars.after_local = scratch.get("value")
                    self.vars.after_global = scratch.get("value", "global")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.local_result, 2, "local lookup")
    H.eq(target.variables.global_result, 9, "global lookup")
    H.eq(target.variables.after_local, 6, "local set/change")
    H.eq(target.variables.after_global, 11, "global set/change")
    H.eq(H.stage(snapshot).variables.value, 11, "stage variable changed")
end

-- Lists are global when owned by the stage.
do
    local project = H.project {
        stage = { lists = { items = { "g" } } },
        sprites = { H.sprite {
            lists = { items = { "l" } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.list_add("items", "x")
                    scratch.list_add("items", "y", "global")
                    self.vars.local_contents = scratch.list_contents("items")
                    self.vars.global_contents = scratch.list_contents("items", "global")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.lists.items[1], "l", "local list kept")
    H.eq(target.lists.items[2], "x", "local list add")
    H.eq(H.stage(snapshot).lists.items[1], "g", "global list kept")
    H.eq(H.stage(snapshot).lists.items[2], "y", "global list add")
    H.eq(target.variables.local_contents, "lx", "local list contents")
    H.eq(target.variables.global_contents, "gy", "global list contents")
end

-- List indexing is 1-based with Scratch's special index values.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { a = 0, b = 0, c = 0, d = 0, e = 0 },
            lists = { items = { 10, 20, 30 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    local list = self.lists.items
                    self.vars.a = scratch.list_item(list, 1)
                    self.vars.b = scratch.list_item(list, 0)
                    self.vars.c = scratch.list_item(list, 4)
                    self.vars.d = scratch.list_item(list, "last")
                    self.vars.e = scratch.list_item(list, 2.7)
                    self.vars.f = scratch.list_item(list, "2.9")
                    self.vars.g = scratch.list_item(list, -1)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.a, 10, "list item 1")
    H.eq(target.variables.b, "", "list item 0")
    H.eq(target.variables.c, "", "list item past end")
    H.eq(target.variables.d, 30, "list item last")
    H.eq(target.variables.e, 20, "list index rounded")
    H.eq(target.variables.f, 20, "list numeric string index")
    H.eq(target.variables.g, "", "negative list index")
end

-- Mutation blocks: add, insert, replace, delete, delete all.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { invalid_insert = 0, invalid_replace = 0 },
            lists = { items = { 10, 20, 30 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.list_insert("items", 1, 5)
                    scratch.list_replace("items", 3, 99)
                    scratch.list_add("items", 40)
                    scratch.list_delete("items", 0)
                    scratch.list_delete("items", 2)
                    scratch.list_insert("items", 3, 7)
                    scratch.list_delete("items", "last")
                    scratch.list_replace("items", 10, 1)
                    scratch.list_insert("items", 10, 1)
                    self.vars.invalid_replace = scratch.list_item(self.lists.items, 10)
                    self.vars.named_item = scratch.list_item("items", 1)
                    self.vars.invalid_insert = scratch.list_length("items")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local list = sprite(snapshot).lists.items
    H.eq(#list, 4, "list length after mutations")
    H.eq(list[1], 5, "insert front")
    H.eq(list[2], 99, "delete shifts left")
    H.eq(list[3], 7, "insert middle")
    H.eq(list[4], 30, "delete last")
    H.eq(sprite(snapshot).variables.invalid_replace, "", "replace invalid index")
    H.eq(sprite(snapshot).variables.named_item, 5, "list_item by name overload")
    H.eq(sprite(snapshot).variables.invalid_insert, 4, "insert invalid index")
end

-- delete all and all-as-index.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { len = 0 },
            lists = { items = { "a", "b", "c" } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.list_delete("items", "all")
                    self.vars.len = scratch.list_length("items")
                    scratch.list_insert("items", 1, "z")
                    scratch.list_add("items", "q")
                    scratch.list_delete_all("items")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(sprite(snapshot).variables.len, 0, "delete all via index all")
    H.eq(#sprite(snapshot).lists.items, 0, "delete all block")
end

-- List search and contents use Scratch comparison/joining.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { found = 0, found_string = 0, missing = 0, has = 0, has_string = 0 },
            lists = { items = { 4, 7, 123, "123", 9 }, letters = { "a", "b", "c" } },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.found = scratch.list_index_of("items", 123)
                    self.vars.found_string = scratch.list_index_of("items", "123")
                    self.vars.missing = scratch.list_index_of("items", 5)
                    self.vars.has = scratch.list_contains("items", 123)
                    self.vars.has_string = scratch.list_contains("items", "123")
                    self.vars.joined = scratch.list_contents("letters")
                    self.vars.joined_mixed = scratch.list_contents("items")
                    self.vars.empty_contents = scratch.list_contents("empty")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.found, 3, "index of number")
    H.eq(target.variables.found_string, 3, "index of numeric string")
    H.eq(target.variables.missing, 0, "index of missing item")
    H.eq(target.variables.has, true, "contains number")
    H.eq(target.variables.has_string, true, "contains numeric string")
    H.eq(target.variables.joined, "abc", "single-letter list joins without spaces")
    H.eq(target.variables.joined_mixed, "4 7 123 123 9", "mixed list joins with spaces")
    H.eq(target.variables.empty_contents, "", "empty list contents")
end

-- list_set is the safe native write helper.
do
    local project = H.project {
        sprites = { H.sprite {
            lists = { items = { 1, 2 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.list_set(self.lists.items, 2, 20)
                    scratch.list_set(self.lists.items, 0, 99)
                    scratch.list_set(self.lists.items, "last", 21)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local list = sprite(snapshot).lists.items
    H.eq(list[1], 1, "list_set first")
    H.eq(list[2], 21, "list_set last")
end

-- for_each iterates the list with a dynamic length.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { sum = 0, seen = 0 },
            lists = { items = { 1, 2, 3 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.for_each("item", "items", function()
                        self.vars.seen = self.vars.seen + 1
                        self.vars.sum = self.vars.sum + self.vars.item
                        if self.vars.seen == 1 then
                            table.insert(self.lists.items, 4)
                        end
                    end)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 4)
    H.eq(sprite(snapshot).variables.seen, 4, "for_each iterations")
    H.eq(sprite(snapshot).variables.sum, 10, "for_each sum")
end

-- Every list helper accepts the actual array as well as a list name.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { index = 0, has = false, length = 0, contents = "" },
            lists = { items = { 1, 2, 3, 4 } },
            scripts = {
                scratch.when_green_flag(function(self)
                    local list = self.lists.items
                    scratch.list_add(list, 5)
                    scratch.list_insert(list, 1, 0)
                    scratch.list_remove(list, 2)
                    scratch.list_delete(list, 1)
                    scratch.list_replace(list, 2, 9)
                    self.vars.index = scratch.list_index_of(list, 9)
                    self.vars.has = scratch.list_contains(list, 9)
                    self.vars.length = scratch.list_length(list)
                    self.vars.contents = scratch.list_contents(list)
                    scratch.list_set(list, 1, 8)
                    scratch.list_delete_all(list)
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.index, 2, "array list index_of")
    H.eq(target.variables.has, true, "array list contains")
    H.eq(target.variables.length, 4, "array list length")
    H.eq(target.variables.contents, "2 9 4 5", "array list contents")
    H.eq(#target.lists.items, 0, "array list delete all")
end

-- Hash-indexed list search keeps Scratch equality across mutations.
do
    local items = { "alpha", "beta", "gamma", "42", "true", "Infinity", "NaN", "delta", "epsilon", "zeta" }
    for i = 11, 40 do
        items[i] = "f" .. i
    end
    local dups = { "dup", "x", "DUP" }
    for i = 4, 36 do
        dups[i] = "d" .. i
    end
    local project = H.project {
        sprites = { H.sprite {
            variables = {
                case_index = 0, num_index = 0, bool_index = 0, inf_index = 0,
                nan_index = 0, missing = 0, has = false, has_missing = true,
                old_after_set = 0, new_after_set = 0, after_add = 0,
                after_remove = 0, after_insert = 0, after_clear = 0,
                direct_append = 0, dup_first = 0, dup_second = 0, dup_gone = 0,
            },
            lists = { items = items, dups = dups },
            scripts = {
                scratch.when_green_flag(function(self)
                    local list = self.lists.items
                    self.vars.case_index = scratch.list_index_of(list, "ALPHA")
                    self.vars.num_index = scratch.list_index_of(list, 42)
                    self.vars.bool_index = scratch.list_index_of(list, "true")
                    self.vars.inf_index = scratch.list_index_of(list, math.huge)
                    self.vars.nan_index = scratch.list_index_of(list, 0 / 0)
                    self.vars.missing = scratch.list_index_of(list, "nope")
                    self.vars.has = scratch.list_contains(list, "ALPHA")
                    self.vars.has_missing = scratch.list_contains(list, "nope")
                    scratch.list_set(list, 1, "omega")
                    self.vars.old_after_set = scratch.list_index_of(list, "alpha")
                    self.vars.new_after_set = scratch.list_index_of(list, "OMEGA")
                    scratch.list_add(list, "tail")
                    self.vars.after_add = scratch.list_index_of(list, "TAIL")
                    scratch.list_remove(list, 2)
                    self.vars.after_remove = scratch.list_index_of(list, "beta")
                    scratch.list_insert(list, 1, "head")
                    self.vars.after_insert = scratch.list_index_of(list, "HEAD")
                    list[#list + 1] = "direct"
                    self.vars.direct_append = scratch.list_index_of(list, "DIRECT")
                    local dup_list = self.lists.dups
                    self.vars.dup_first = scratch.list_index_of(dup_list, "dup")
                    scratch.list_set(dup_list, 1, "other")
                    self.vars.dup_second = scratch.list_index_of(dup_list, "dup")
                    scratch.list_set(dup_list, 3, "other2")
                    self.vars.dup_gone = scratch.list_index_of(dup_list, "dup")
                    scratch.list_delete_all(list)
                    self.vars.after_clear = scratch.list_index_of(list, "head")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.case_index, 1, "hash index case-insensitive string")
    H.eq(target.variables.num_index, 4, "hash index numeric string")
    H.eq(target.variables.bool_index, 5, "hash index boolean text")
    H.eq(target.variables.inf_index, 6, "hash index Infinity")
    H.eq(target.variables.nan_index, 7, "hash index NaN")
    H.eq(target.variables.missing, 0, "hash index missing")
    H.eq(target.variables.has, true, "hash index contains")
    H.eq(target.variables.has_missing, false, "hash index contains missing")
    H.eq(target.variables.old_after_set, 0, "hash index set removes old key")
    H.eq(target.variables.new_after_set, 1, "hash index set adds new key")
    H.eq(target.variables.after_add, 41, "hash index append")
    H.eq(target.variables.after_remove, 0, "hash index remove rebuilds")
    H.eq(target.variables.after_insert, 1, "hash index insert rebuilds")
    H.eq(target.variables.direct_append, 42, "hash index direct append")
    H.eq(target.variables.dup_first, 1, "hash index duplicate first")
    H.eq(target.variables.dup_second, 3, "hash index duplicate next after set")
    H.eq(target.variables.dup_gone, 0, "hash index duplicate gone")
    H.eq(target.variables.after_clear, 0, "hash index clear")
end

-- Proxy fast path must preserve signed zero and Lua 5.4 number subtypes in raw.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { a = 0, b = -1, z = 0, w = 0, out = false, raw_neg = false,
                n = 10, d = 2, x = 5, subtype = false,
                neg = 0, pos = 0, neg_to_pos = false, pos_to_neg = false },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.a = 0
                    self.vars.b = -1
                    self.vars.z = self.vars.a / self.vars.b
                    self.vars.w = self.vars.z
                    self.vars.out = (1 / self.vars.w) < 0
                    self.vars.raw_neg = (1 / self.vars_raw.z) < 0
                    self.vars.x = self.vars.n / self.vars.d
                    self.vars.neg = -0.0
                    self.vars.neg = 0.0
                    self.vars.neg_to_pos = (1 / self.vars_raw.neg) > 0
                    self.vars.pos = 0.0
                    self.vars.pos = -0.0
                    self.vars.pos_to_neg = (1 / self.vars_raw.pos) < 0
                    if math.type then
                        self.vars.subtype = math.type(self.vars_raw.x) == "float"
                    else
                        self.vars.subtype = true
                    end
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.out, true, "signed zero preserved through proxy")
    H.eq(target.variables.raw_neg, true, "signed zero preserved in raw")
    H.eq(target.variables.subtype, true, "float subtype preserved in raw")
    H.eq(target.variables.neg_to_pos, true, "negative zero to positive zero raw write")
    H.eq(target.variables.pos_to_neg, true, "positive zero to negative zero raw write")
end

-- Proxy string path must preserve numeric-start conversion semantics.
do
    local project = H.project {
        sprites = { H.sprite {
            variables = { text = "", num = 0, hex = 0, radix = 0, inf = 0, nan = 0,
                spaced = 0, malformed = 0, boolv = 0, nilv = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.text = "hello"
                    self.vars.num = "42"
                    self.vars.hex = "0x10"
                    self.vars.radix = "0b101"
                    self.vars.inf = "Infinity"
                    self.vars.nan = "NaN"
                    self.vars.spaced = " 12 "
                    self.vars.malformed = "0x1p"
                    self.vars.boolv = true
                    self.vars.nilv = nil
                    self.vars.out_text = self.vars.text
                    self.vars.out_num = self.n.num
                    self.vars.out_hex = self.n.hex
                    self.vars.out_radix = self.n.radix
                    self.vars.out_inf = self.n.inf > 1e300
                    self.vars.out_nan = self.n.nan
                    self.vars.out_spaced = self.n.spaced
                    self.vars.out_malformed = self.n.malformed
                    self.vars.out_bool = self.n.boolv
                    self.vars.out_nil = self.n.nilv
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local target = sprite(snapshot)
    H.eq(target.variables.out_text, "hello", "nonnumeric string raw")
    H.eq(target.variables.out_num, 42, "decimal string numeric shadow")
    H.eq(target.variables.out_hex, 16, "hex string numeric shadow")
    H.eq(target.variables.out_radix, 5, "radix string numeric shadow")
    H.eq(target.variables.out_inf, true, "Infinity string numeric shadow")
    H.eq(target.variables.out_nan, 0, "NaN string numeric shadow")
    H.eq(target.variables.out_spaced, 12, "whitespace string numeric shadow")
    H.eq(target.variables.out_malformed, 0, "malformed hex string numeric shadow")
    H.eq(target.variables.out_bool, 1, "boolean numeric shadow")
    H.eq(target.variables.out_nil, 0, "nil numeric shadow")
end

print("PASS test_data")

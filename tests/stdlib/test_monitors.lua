local H = dofile("tests/stdlib/harness.lua")
local scratch = H.scratch
local trace_mod = require("scratch.runtime.trace")

local function monitor_by_id(snapshot, id)
    for i = 1, #(snapshot.monitors or {}) do
        if snapshot.monitors[i].id == id then
            return snapshot.monitors[i]
        end
    end
    error("monitor not found: " .. tostring(id), 2)
end

local function monitor_by_label(snapshot, label)
    for i = 1, #(snapshot.monitors or {}) do
        if snapshot.monitors[i].label == label then
            return snapshot.monitors[i]
        end
    end
    error("monitor not found: " .. tostring(label), 2)
end

-- Project monitors: visible and hidden, built-in reporters, formatting, lists.
do
    local project = H.project {
        monitors = {
            { id = "score", opcode = "data_variable", params = { VARIABLE = "score" },
              mode = "default", x = 5, y = 10, visible = true, width = 0, height = 0,
              slider_min = 0, slider_max = 100, is_discrete = true },
            { id = "hidden_local", opcode = "data_variable", params = { VARIABLE = "secret" },
              sprite_name = "Sprite1", visible = false },
            { id = "items", opcode = "data_listcontents", params = { LIST = "items" },
              mode = "list", x = 20, y = 30, visible = true, width = 100, height = 50 },
            { id = "x_pos", opcode = "motion_xposition", sprite_name = "Sprite1",
              x = 1, y = 2, visible = true },
            { id = "y_pos", opcode = "motion_yposition", sprite_name = "Sprite1", visible = true },
            { id = "dir", opcode = "motion_direction", sprite_name = "Sprite1", visible = true },
            { id = "size", opcode = "looks_size", sprite_name = "Sprite1", visible = true },
            { id = "costume_num", opcode = "looks_costumenumbername",
              params = { NUMBER_NAME = "number" }, sprite_name = "Sprite1", visible = true },
            { id = "costume_name", opcode = "looks_costumenumbername",
              params = { NUMBER_NAME = "name" }, sprite_name = "Sprite1", visible = true },
            { id = "backdrop_num", opcode = "looks_backdropnumbername",
              params = { NUMBER_NAME = "number" }, visible = true },
            { id = "backdrop_name", opcode = "looks_backdropnumbername",
              params = { NUMBER_NAME = "name" }, visible = true },
            { id = "backdrop_name2", opcode = "looks_backdropname", visible = true },
            { id = "volume", opcode = "sound_volume", sprite_name = "Sprite1", visible = true },
            { id = "tempo", opcode = "sound_tempo", visible = true },
            { id = "answer", opcode = "sensing_answer", visible = true },
            { id = "loudness", opcode = "sensing_loudness", visible = true },
            { id = "username", opcode = "sensing_username", visible = true },
            { id = "timer", opcode = "sensing_timer", visible = true },
            { id = "year", opcode = "sensing_current", params = { CURRENTMENU = "YEAR" },
              visible = true },
            { id = "day", opcode = "sensing_current", params = { CURRENTMENU = "DAYOFWEEK" },
              visible = true },
            { id = "unknown", opcode = "motion_unknownthing", visible = true },
            { id = "third", opcode = "data_variable", params = { VARIABLE = "third" },
              sprite_name = "Sprite1", visible = true },
            { id = "two", opcode = "data_variable", params = { VARIABLE = "two" },
              sprite_name = "Sprite1", visible = true },
            { id = "sum", opcode = "data_variable", params = { VARIABLE = "sum" },
              sprite_name = "Sprite1", visible = true },
            { id = "big", opcode = "data_variable", params = { VARIABLE = "big" },
              sprite_name = "Sprite1", visible = true },
        },
        stage = {
            variables = { score = 0 },
            lists = { items = { "a", 1, 2.5 } },
            costumes = { H.costume("backdrop1", 480, 360), H.costume("backdrop2", 480, 360) },
            current_costume = 1,
        },
        sprites = { H.sprite {
            name = "Sprite1",
            x = 42, y = -7, direction = 45, size = 150.4, volume = 80,
            current_costume = 1,
            costumes = { H.costume("c1", 100, 100), H.costume("c2", 100, 100) },
            variables = { secret = 3, third = 0, two = 0, sum = 0, big = 0 },
            scripts = {
                scratch.when_green_flag(function(self)
                    self.vars.third = 1 / 3
                    self.vars.two = 2
                    self.vars.sum = 0.1 + 0.2
                    self.vars.big = 1e21
                end),
            },
        } },
    }
    local snapshot = H.run(project, 2)
    H.eq(#snapshot.monitors, 25, "all monitors reported")

    local score = monitor_by_id(snapshot, "score")
    H.eq(score.label, "score", "variable label")
    H.eq(score.category, 0, "variable category")
    H.eq(score.visible, true, "variable visible")
    H.eq(score.has_position, true, "variable has position")
    H.eq(score.x, 5, "variable x")
    H.eq(score.y, 10, "variable y")
    H.eq(score.width, 0, "variable width")
    H.eq(score.height, 0, "variable height")
    H.eq(score.slider_min, 0, "variable slider min")
    H.eq(score.slider_max, 100, "variable slider max")
    H.eq(score.is_discrete, true, "variable discrete")
    H.eq(score.value, "0", "variable value")
    H.eq(score.items, nil, "variable has no items")

    local hidden = monitor_by_id(snapshot, "hidden_local")
    H.eq(hidden.visible, false, "hidden monitor")
    H.eq(hidden.label, "Sprite1: secret", "sprite variable label")
    H.eq(hidden.sprite_name, "Sprite1", "sprite variable sprite name")
    H.eq(hidden.value, "3", "sprite variable value")
    H.eq(hidden.has_position, false, "hidden monitor has no position")
    H.eq(hidden.x, nil, "hidden monitor x nil")
    H.eq(hidden.y, nil, "hidden monitor y nil")

    local items = monitor_by_id(snapshot, "items")
    H.eq(items.label, "items", "list label")
    H.eq(items.category, 1, "list category")
    H.eq(items.mode, "list", "list mode")
    H.eq(items.width, 100, "list width")
    H.eq(items.height, 50, "list height")
    H.eq(items.value, "", "list value empty")
    H.eq(#items.items, 3, "list item count")
    H.eq(items.items[1], "a", "list item string")
    H.eq(items.items[2], "1", "list item number")
    H.eq(items.items[3], "2.5", "list item decimal")

    local x_pos = monitor_by_id(snapshot, "x_pos")
    H.eq(x_pos.label, "Sprite1: x position", "x position label")
    H.eq(x_pos.category, 2, "motion category")
    H.eq(x_pos.value, "42", "x position value")
    H.eq(monitor_by_id(snapshot, "y_pos").value, "-7", "y position value")
    H.eq(monitor_by_id(snapshot, "dir").value, "45", "direction value")
    H.eq(monitor_by_id(snapshot, "size").value, "150", "size rounded")
    H.eq(monitor_by_id(snapshot, "costume_num").label, "Sprite1: costume number",
         "costume number label")
    H.eq(monitor_by_id(snapshot, "costume_num").value, "2", "costume number value")
    H.eq(monitor_by_id(snapshot, "costume_name").label, "Sprite1: costume name",
         "costume name label")
    H.eq(monitor_by_id(snapshot, "costume_name").value, "c2", "costume name value")
    H.eq(monitor_by_id(snapshot, "backdrop_num").value, "2", "backdrop number value")
    H.eq(monitor_by_id(snapshot, "backdrop_name").value, "backdrop2", "backdrop name value")
    H.eq(monitor_by_id(snapshot, "backdrop_name2").value, "backdrop2", "backdrop name opcode")
    H.eq(monitor_by_id(snapshot, "volume").label, "Sprite1: volume", "volume label")
    H.eq(monitor_by_id(snapshot, "volume").value, "80", "volume value")
    H.eq(monitor_by_id(snapshot, "tempo").value, "60", "tempo value")
    H.eq(monitor_by_id(snapshot, "answer").value, "", "answer default")
    H.eq(monitor_by_id(snapshot, "loudness").value, "0", "loudness default")
    H.eq(monitor_by_id(snapshot, "username").value, "", "username default")
    H.eq(monitor_by_id(snapshot, "timer").value, "0.033333", "timer formatted")
    local year = monitor_by_id(snapshot, "year")
    H.eq(year.label, "year", "current year label")
    H.eq(year.category, 5, "sensing category")
    H.check(tonumber(year.value) ~= nil, "current year value is numeric")
    H.eq(monitor_by_id(snapshot, "day").label, "day of week", "day of week label")
    local unknown = monitor_by_id(snapshot, "unknown")
    H.eq(unknown.label, "motion_unknownthing", "fallback label")
    H.eq(unknown.category, 2, "motion prefix category")
    H.eq(unknown.value, "", "unknown opcode value")

    H.eq(monitor_by_id(snapshot, "third").value, "0.333333", "1/3 formatting")
    H.eq(monitor_by_id(snapshot, "two").value, "2", "integer formatting")
    H.eq(monitor_by_id(snapshot, "sum").value, "0.3", "0.1+0.2 formatting")
    H.eq(monitor_by_id(snapshot, "big").value, "1e+21", "large number formatting")

    local encoded = trace_mod.encode_trace(snapshot)
    H.check(encoded:find('"monitors":[', 1, true) ~= nil, "trace encodes monitors")
    H.check(encoded:find('"question":null', 1, true) ~= nil, "trace encodes null question")
    H.check(encoded:find('"question_in_bubble":false', 1, true) ~= nil,
        "trace encodes bubble flag")
end

-- show/hide variable and list blocks create and hide monitors.
do
    local project = H.project {
        stage = {
            variables = { score = 5 },
            lists = { items = { "x", 2 } },
        },
        sprites = { H.sprite {
            variables = { localvar = 7 },
            lists = { localitems = { "l" } },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.show_variable("score")
                    scratch.show_variable("localvar")
                    scratch.show_list("items")
                    scratch.show_list("localitems")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(#snapshot.monitors, 4, "show blocks create monitors")
    local score = monitor_by_id(snapshot, "var::score")
    H.eq(score.label, "score", "shown global variable label")
    H.eq(score.sprite_name, nil, "shown global variable sprite name")
    H.eq(score.value, "5", "shown global variable value")
    H.eq(score.visible, true, "shown global variable visible")
    H.eq(score.has_position, false, "shown variable has no position")
    H.eq(score.mode, "default", "shown variable mode")
    local localvar = monitor_by_id(snapshot, "var:Sprite1:localvar")
    H.eq(localvar.label, "Sprite1: localvar", "shown local variable label")
    H.eq(localvar.sprite_name, "Sprite1", "shown local variable sprite name")
    H.eq(localvar.value, "7", "shown local variable value")
    local items = monitor_by_id(snapshot, "list::items")
    H.eq(items.label, "items", "shown global list label")
    H.eq(items.opcode, "data_listcontents", "shown list opcode")
    H.eq(items.items[1], "x", "shown global list item 1")
    H.eq(items.items[2], "2", "shown global list item 2")
    local localitems = monitor_by_id(snapshot, "list:Sprite1:localitems")
    H.eq(localitems.label, "Sprite1: localitems", "shown local list label")
    H.eq(localitems.items[1], "l", "shown local list item")
end

do
    local project = H.project {
        monitors = {
            { id = "score", opcode = "data_variable", params = { VARIABLE = "score" },
              visible = true },
        },
        stage = { variables = { score = 5 }, lists = { items = { "x" } } },
        sprites = { H.sprite {
            variables = { localvar = 7 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.show_variable("score")
                    scratch.show_variable("localvar")
                    scratch.show_list("items")
                    scratch.hide_variable("score")
                    scratch.hide_variable("localvar")
                    scratch.hide_list("items")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(#snapshot.monitors, 3, "show then hide does not duplicate")
    H.eq(monitor_by_id(snapshot, "score").visible, false, "hidden project variable monitor")
    H.eq(monitor_by_id(snapshot, "var:Sprite1:localvar").visible, false,
         "hidden local variable monitor")
    H.eq(monitor_by_id(snapshot, "list::items").visible, false, "hidden list monitor")
end

do
    local project = H.project {
        stage = { variables = { value = 9 } },
        sprites = { H.sprite {
            variables = { value = 2 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.show_variable("value", "global")
                    scratch.show_variable("value")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local global = monitor_by_id(snapshot, "var::value")
    H.eq(global.label, "value", "global scope label")
    H.eq(global.sprite_name, nil, "global scope sprite name")
    H.eq(global.value, "9", "global scope value")
    local local_monitor = monitor_by_id(snapshot, "var:Sprite1:value")
    H.eq(local_monitor.label, "Sprite1: value", "local scope label")
    H.eq(local_monitor.value, "2", "local scope value")
end

-- Target methods toggle monitors the same way as the scratch.* functions.
do
    local project = H.project {
        stage = {
            variables = { score = 4 },
            lists = { items = { "a" } },
            scripts = {
                scratch.when_green_flag(function(stage)
                    stage:show_variable("score")
                    stage:show_list("items")
                end),
            },
        },
        sprites = { H.sprite {
            variables = { localvar = 6 },
            lists = { localitems = { "b" } },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:show_variable("localvar")
                    self:show_list("localitems")
                    self:hide_variable("localvar")
                    self:hide_list("localitems")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(#snapshot.monitors, 4, "target methods create monitors")
    H.eq(monitor_by_id(snapshot, "var::score").visible, true, "stage target variable shown")
    H.eq(monitor_by_id(snapshot, "var::score").value, "4", "stage target variable value")
    H.eq(monitor_by_id(snapshot, "list::items").visible, true, "stage target list shown")
    H.eq(monitor_by_id(snapshot, "list::items").items[1], "a", "stage target list item")
    H.eq(monitor_by_id(snapshot, "var:Sprite1:localvar").visible, false,
         "sprite target variable hidden")
    H.eq(monitor_by_id(snapshot, "list:Sprite1:localitems").visible, false,
         "sprite target list hidden")
end

-- Monitors resolve renamed duplicate variables and lists through their aliases.
do
    local project = H.project {
        monitors = {
            { id = "dup", opcode = "data_variable", params = { VARIABLE = "score" },
              sprite_name = "Sprite1", visible = false },
            { id = "dup_list", opcode = "data_listcontents", params = { LIST = "items" },
              sprite_name = "Sprite1", visible = false },
        },
        sprites = { H.sprite {
            name = "Sprite1",
            variables = { score = 1, ["score$2"] = 9 },
            variable_names = { ["score$2"] = "score" },
            lists = { items = { "a" }, ["items$2"] = { "b" } },
            list_names = { ["items$2"] = "items" },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:show_variable("score$2")
                    self:show_list("items$2")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    local dup = monitor_by_id(snapshot, "dup")
    H.eq(dup.visible, true, "aliased variable monitor shown")
    H.eq(dup.label, "Sprite1: score", "aliased variable monitor label")
    H.eq(dup.value, "9", "aliased variable monitor value")
    local dup_list = monitor_by_id(snapshot, "dup_list")
    H.eq(dup_list.visible, true, "aliased list monitor shown")
    H.eq(dup_list.label, "Sprite1: items", "aliased list monitor label")
    H.eq(dup_list.items[1], "b", "aliased list monitor item")
end

-- Ask state: visible sprite asks in a bubble, stage and hidden sprites do not.
do
    local calls = 0
    local project = H.project {
        sprites = { H.sprite {
            variables = { done = 0, answer = "" },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.ask_and_wait("Name?")
                    self.vars.done = 1
                    self.vars.answer = scratch.answer()
                end),
            },
        } },
    }
    scratch.run(project, {
        frames = 0,
        answer = function(question)
            calls = calls + 1
            if calls == 1 then
                return nil
            end
            return "Ada"
        end,
    })
    local s0 = scratch.step(project)
    H.eq(s0.question, "Name?", "question pending")
    H.eq(s0.question_in_bubble, true, "visible sprite question in bubble")
    H.eq(H.target(s0, "Sprite1").say, "Name?", "question bubble text")
    local encoded = trace_mod.encode_trace(s0)
    H.check(encoded:find('"question":"Name?"', 1, true) ~= nil, "trace encodes question")
    H.check(encoded:find('"question_in_bubble":true', 1, true) ~= nil,
        "trace encodes bubble true")
    local s1 = scratch.step(project)
    H.eq(s1.question, "Name?", "question still pending after nil answer")
    H.eq(s1.question_in_bubble, true, "still in bubble")
    local s2 = scratch.step(project)
    H.eq(s2.question, nil, "question cleared after answer")
    H.eq(s2.question_in_bubble, false, "bubble flag cleared")
    H.eq(s2.answer, "Ada", "answer recorded")
    H.eq(H.target(s2, "Sprite1").variables.done, 1, "ask resumed")
    H.eq(H.target(s2, "Sprite1").variables.answer, "Ada", "answer reporter")
    H.eq(H.target(s2, "Sprite1").say, nil, "bubble cleared")
end

do
    local project = H.project {
        stage = { scripts = { scratch.when_green_flag(function(self)
            scratch.ask_and_wait("Stage?")
        end) } },
    }
    scratch.run(project, { frames = 0 })
    local s0 = scratch.step(project)
    H.eq(s0.question, "Stage?", "stage question")
    H.eq(s0.question_in_bubble, false, "stage question not in bubble")
end

do
    local project = H.project {
        sprites = { H.sprite {
            visible = false,
            scripts = { scratch.when_green_flag(function(self)
                scratch.ask_and_wait("Hidden?")
            end) },
        } },
    }
    scratch.run(project, { frames = 0 })
    local s0 = scratch.step(project)
    H.eq(s0.question, "Hidden?", "hidden sprite question")
    H.eq(s0.question_in_bubble, false, "hidden sprite question not in bubble")
    H.eq(H.target(s0, "Sprite1").say, nil, "hidden sprite has no bubble")
end

-- stop_all clears a pending ask.
do
    local project = H.project {
        sprites = {
            H.sprite {
                name = "Asker",
                scripts = { scratch.when_green_flag(function(self)
                    scratch.ask_and_wait("Stuck?")
                end) },
            },
            H.sprite {
                name = "Stopper",
                layer_order = 2,
                scripts = { scratch.when_green_flag(function(self)
                    scratch.wait(0)
                    scratch.stop_all()
                end) },
            },
        },
    }
    scratch.run(project, { frames = 0 })
    local s0 = scratch.step(project)
    H.eq(s0.question, "Stuck?", "ask pending before stop")
    H.eq(s0.question_in_bubble, true, "ask in bubble before stop")
    local s1 = scratch.step(project)
    H.eq(s1.question, nil, "stop_all clears question")
    H.eq(s1.question_in_bubble, false, "stop_all clears bubble flag")
    H.eq(H.target(s1, "Asker").say, nil, "stop_all clears bubble text")
end

-- A killed asking thread does not leave the ask box stuck.
do
    local project = H.project {
        sprites = { H.sprite {
            name = "Sprite1",
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.ask_and_wait("Killed?")
                end),
                scratch.when_green_flag(function(self)
                    scratch.wait(0)
                    scratch.stop_other_scripts()
                end),
            },
        } },
    }
    scratch.run(project, { frames = 0 })
    local s0 = scratch.step(project)
    H.eq(s0.question, "Killed?", "ask pending before stop other")
    local s1 = scratch.step(project)
    H.eq(s1.question, nil, "killed asking thread clears question")
    H.eq(s1.question_in_bubble, false, "killed asking thread clears bubble flag")
    H.eq(H.target(s1, "Sprite1").say, nil, "killed asking thread clears bubble text")
end

-- A clone showing a local variable targets the original sprite's monitor.
do
    local project = H.project {
        monitors = {
            { id = "localvar", opcode = "data_variable", params = { VARIABLE = "localvar" },
              sprite_name = "Sprite1", visible = false },
        },
        sprites = { H.sprite {
            name = "Sprite1",
            variables = { localvar = 7 },
            scripts = {
                scratch.when_green_flag(function(self)
                    scratch.create_clone("_myself_")
                end),
                scratch.when_cloned(function(self)
                    self.vars.localvar = 99
                    self:show_variable("localvar")
                end),
            },
        } },
    }
    scratch.run(project, { frames = 0 })
    local snapshot = scratch.step(project)
    H.eq(#snapshot.monitors, 1, "clone show reuses the project monitor")
    local monitor = monitor_by_id(snapshot, "localvar")
    H.eq(monitor.visible, true, "clone show monitor visible")
    H.eq(monitor.value, "7", "clone show reads the original variable")
end

-- A list monitor created by show_list uses list mode.
do
    local project = H.project {
        stage = { lists = { items = { "a" } } },
        sprites = { H.sprite {
            scripts = { scratch.when_green_flag(function(self) scratch.show_list("items") end) },
        } },
    }
    local snapshot = H.run(project, 1)
    local items = monitor_by_id(snapshot, "list::items")
    H.eq(items.mode, "list", "shown list monitor mode")
end

-- Monitor keys disambiguate duplicate variable names on one target.
do
    local project = H.project {
        monitors = {
            { id = "m1", opcode = "data_variable", params = { VARIABLE = "i" },
              sprite_name = "Sprite1", key = "i", visible = true },
            { id = "m2", opcode = "data_variable", params = { VARIABLE = "i" },
              sprite_name = "Sprite1", key = "i$2", visible = true },
        },
        sprites = { H.sprite {
            name = "Sprite1",
            variables = { i = 11, ["i$2"] = 22 },
            variable_names = { ["i$2"] = "i" },
            scripts = {
                scratch.when_green_flag(function(self)
                    self:show_variable("i")
                    self:show_variable("i$2")
                    self:hide_variable("i$2")
                end),
            },
        } },
    }
    local snapshot = H.run(project, 1)
    H.eq(#snapshot.monitors, 2, "keyed monitors not duplicated")
    local first = monitor_by_id(snapshot, "m1")
    local second = monitor_by_id(snapshot, "m2")
    H.eq(first.label, "Sprite1: i", "keyed first duplicate label")
    H.eq(second.label, "Sprite1: i", "keyed second duplicate label")
    H.eq(first.value, "11", "keyed first duplicate value")
    H.eq(second.value, "22", "keyed second duplicate value")
    H.eq(first.visible, true, "keyed first duplicate shown")
    H.eq(second.visible, false, "keyed second duplicate hidden")
end

-- Monitor spec validation and defaults.
do
    local project = scratch.project {
        monitors = {
            { id = "m", opcode = "data_variable", params = { VARIABLE = "x" } },
        },
        stage = { variables = { x = 1 } },
    }
    local monitor = project.monitors[1]
    H.eq(monitor.mode, "default", "default mode")
    H.eq(monitor.visible, true, "default visible")
    H.eq(monitor.width, 0, "default width")
    H.eq(monitor.height, 0, "default height")
    H.eq(monitor.slider_min, 0, "default slider min")
    H.eq(monitor.slider_max, 100, "default slider max")
    H.eq(monitor.is_discrete, true, "default discrete")
    H.eq(monitor.x, nil, "default x nil")
    H.eq(monitor.y, nil, "default y nil")
    local ok = pcall(scratch.project, {
        monitors = { { id = "m", opcode = "data_variable", bogus = true } },
    })
    H.check(not ok, "unknown monitor field rejected")
end

print("PASS test_monitors")

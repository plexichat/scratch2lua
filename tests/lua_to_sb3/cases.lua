-- Expected final state for each compiler fixture.

local array_mt = { __array = true }
local function A(value)
  return setmetatable(value or {}, array_mt)
end

return {
  ["green_flag_set.lua"] = {
    frames = 20,
    expect = { targets = {
      Stage = { variables = { global_counter = 3 } },
      Sprite1 = { variables = { local_score = 5 } },
    } },
  },
  ["motion.lua"] = {
    frames = 5,
    expect = { targets = {
      Mover = { x = 20, y = 15, direction = 45, size = 100 },
    } },
  },
  ["early_return.lua"] = {
    frames = 10,
    expect = { targets = {
      Returner = { variables = { before = 1, after = 0 } },
    } },
  },
  ["if_else.lua"] = {
    frames = 5,
    expect = { targets = {
      Decider = { variables = { branch = "zero", kind = "A!" } },
    } },
  },
  ["loops.lua"] = {
    frames = 20,
    expect = {
      targets = { Looper = { variables = { count = 20, ticks = 3, finished = 1 } } },
      min_vars = { Looper = { spin = 1 } },
    },
  },
  ["custom_block.lua"] = {
    frames = 25,
    expect = { targets = {
      Caller = { y = 5, variables = { fact = 120, picked = 1, jumped = 1 } },
    } },
  },
  ["recursive_locals.lua"] = {
    frames = 5,
    expect = { targets = {
      Counter = { variables = { total = 10, depth = 60, order = 123, ping_sum = 4, pong_sum = 2 } },
    } },
  },
  ["list_ops.lua"] = {
    frames = 10,
    expect = { targets = {
      Lister = {
        variables = { total = 6, first = 5, last = 10, combined = 33 },
        lists = { items = A({ "99", "10" }) },
      },
    } },
  },
  ["broadcast_wait.lua"] = {
    frames = 20,
    expect = { targets = {
      Stage = { variables = { hits = 3 } },
      Sender = { variables = { done = 1 } },
    } },
  },
  ["pen.lua"] = {
    frames = 5,
    expect = { targets = { Artist = { x = 10, variables = { done = 1 } } } },
  },
  ["clones.lua"] = {
    frames = 20,
    expect = {
      targets = { Stage = { variables = { clones = 2 } } },
      clone_count = 2,
    },
  },
  ["native_list_helpers.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { lists = { Data = A({ "1", "0", "9" }), Cleared = A() } },
      Checker = {
        variables = {
          found = 1, length = 3, first = "1", combined = "102", at = 2,
          ["my.id"] = 1, vol = 100,
        },
        lists = { local_items = A() },
      },
    } },
  },
  ["stage_globals.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 7 } },
      Shadow = { variables = { score = 3, global_seen = 9 } },
    } },
  },
  ["native_operators.lua"] = {
    frames = 20,
    expect = { targets = {
      Calculator = { variables = {
        a = 14, b = 20, c = 3, d = 3.5, neg = -5, text = "ab", logic = 1,
        sum = 10, w = 3, r = 3, last = 6, le = true, ne = true, chars = 3,
        floor = 3,
      } },
    } },
  },
  ["empty_script.lua"] = {
    frames = 5,
    expect = { targets = { Idle = { variables = { ready = 1 } } } },
  },
  ["sanitized_param.lua"] = {
    frames = 5,
    expect = { targets = { Sanitize = { variables = { out = 42 } } } },
  },
  ["duplicate_proc.lua"] = {
    frames = 5,
    expect = { targets = {
      Duplicator = { variables = { first = 11, second = 22 } },
    } },
  },
  ["unicode_names.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { variables = { ["global score"] = 7 } },
      ["猫 Cat"] = {
        variables = { ["my score"] = 42 },
        lists = { ["my list"] = A({ "a", "z" }) },
      },
    } },
  },
  ["variable_alias.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = { variables = { ["Global score!"] = 7 } },
        Aliaser = { variables = { ["My score: player's total!"] = 42 } },
      },
      variable_keys = {
        Stage = A({ "Global score!" }),
        Aliaser = A({ "My score: player's total!" }),
      },
    },
  },
  ["variable_duplicate_names.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Duplicator = { variables = { x = 22, combined = 1122 } },
      },
      variable_keys = { Duplicator = A({ "x", "combined" }) },
    },
  },
  ["goto_keyword.lua"] = {
    frames = 5,
    expect = { targets = { Pointer = { x = 30, y = 40 } } },
  },
  ["legacy_helpers.lua"] = {
    frames = 20,
    expect = {
      targets = { Legacy = {
        variables = { count = 7, item = 6, legacy = 4 },
        lists = { items = A({ "9", "2", "3" }) },
      } },
      min_vars = { Legacy = { spin = 1 } },
    },
  },
  ["ipairs_loop.lua"] = {
    frames = 20,
    expect = { targets = {
      Iterator = { variables = { sum = 15, count = 3, last = 3, local_sum = 10 } },
    } },
  },
  ["break_loops.lua"] = {
    frames = 20,
    expect = { targets = {
      Breaker = { variables = {
        for_sum = 10, last_i = 5, while_count = 2, last_n = 3,
        repeat_count = 1, last_r = 2, after = 1,
      } },
    } },
  },
  ["local_uninit.lua"] = {
    frames = 5,
    expect = { targets = {
      Uninit = { variables = { value = 8, text = "ok", flag = 1 } },
    } },
  },
  ["local_shadowing.lua"] = {
    frames = 5,
    expect = { targets = {
      Shadower = { variables = { sum = 3, outer = 1, inner = 2 } },
    } },
  },
  ["nested_table.lua"] = {
    frames = 5,
    expect = { targets = {
      Nester = { variables = { px = 10, py = 20, total = 36 } },
    } },
  },
  ["math_random.lua"] = {
    frames = 5,
    expect = { targets = {
      Roller = { variables = { a = 2, b = 3, c = 15 } },
    } },
  },
  ["scratch_not.lua"] = {
    frames = 5,
    expect = { targets = {
      Negator = { variables = { a = 1, b = 2, c = 1, flag = 1 } },
    } },
  },
  ["scratch_unsupported.lua"] = {
    frames = 5,
    expect = { targets = {
      Skipper = { variables = { before = 1, after = 1 } },
    } },
  },
  ["nested_void_function.lua"] = {
    frames = 5,
    expect = { targets = {
      Caller = {
        variables = { total = 10, calls = 3 },
        lists = { log = A({ "2", "3", "5" }) },
      },
    } },
  },
  ["doc_hello.lua"] = {
    frames = 5,
    expect = { targets = {
      Cat = { variables = { greeted = 1 } },
    } },
  },
  ["doc_moving.lua"] = {
    frames = 10,
    expect = { targets = {
      Mover = { x = -50, variables = { steps = 5 } },
    } },
  },
  ["doc_variable.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 3 } },
      Counter = { variables = { best = 3 } },
    } },
  },
  ["doc_list.lua"] = {
    frames = 10,
    expect = { targets = {
      Collector = {
        variables = { total = 20, count = 3 },
        lists = { items = A({ "4", "7", "9" }) },
      },
    } },
  },
  ["doc_custom_block.lua"] = {
    frames = 10,
    expect = { targets = {
      Jumper = { y = 25, variables = { jumps = 2 } },
    } },
  },
  ["doc_clone.lua"] = {
    frames = 20,
    expect = {
      targets = { Stage = { variables = { clones = 2 } } },
      clone_count = 2,
    },
  },
  ["doc_broadcast.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { pings = 1 } },
    } },
  },
  ["list_alias.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { lists = { Shared = A({ "b", "c" }) } },
      Aliaser = {
        variables = { count = 2, joined = "bc", local_count = 3, first = 1 },
        lists = { local_items = A({ "1", "2", "3" }) },
      },
    } },
  },
  ["for_each_items.lua"] = {
    frames = 10,
    expect = { targets = {
      Iterator = {
        variables = { sum = 12, seen = 3, last = 6, extra = 4 },
        lists = { items = A({ "2", "4", "6", "8" }) },
      },
    } },
  },
  ["param_assign.lua"] = {
    frames = 10,
    expect = { targets = {
      Mutator = { variables = { total = 15, flag = 1 } },
    } },
  },
  ["idiomatic_math_strings.lua"] = {
    frames = 5,
    expect = { targets = {
      Trig = {
        variables = {
          sin_rad30 = 0.5, cos_rad60 = 0.5, tan_rad45 = 1, sin_rad90 = 1,
          asin1 = 90, acos0 = 90, atan1 = 45, sin_pi2 = 1, deg_rad180 = 180,
          len_literal = 5, char_two = "e", len_string = 5,
        },
      },
    } },
  },
  ["idiomatic_helpers.lua"] = {
    frames = 5,
    expect = { targets = {
      Helper = {
        variables = {
          num = 13, str = "42", joined = "ab", letter = "e", len = 5, has = true,
          cmp = 1, truthy_ok = 1, falsy_ok = 1, sin30 = 0.5, cos60 = 0.5,
          asin1 = 90, rand = 2, rnd = 3, item = 9, llen = 3, lhas = true,
          idx = 2, contents = "9 3 8",
        },
        lists = { items = A({ 9, 3, 8 }), other = A() },
      },
    } },
  },
  ["idiomatic_structure.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = {
        variables = { score = 6, stage_self = 1, go = 0 },
        lists = { log = A({ "start", "go" }) },
      },
      Actor = {
        variables = { loops = 3, rand = 3, timer_ok = 1, key = 1, answer_ok = 1, x_seen = 3 },
        lists = { items = A({ 2, 4, 6 }) },
      },
    } },
  },
  ["idiomatic_shared.lua"] = {
    path = "idiomatic_shared/project.lua",
    frames = 5,
    expect = { targets = {
      Shared = {
        variables = { a = 8, b = "xy", c = 1, d = 2, e = 0.5, f = "direct", g = 3, h = 1 },
        lists = { items = A({ 1, 2, 3 }) },
      },
    } },
  },
  ["warp_yield_multi.lua"] = {
    frames = 5,
    expect = { targets = {
      Warp = { variables = { i = 1, ["vert a"] = "a", ["tri v1 index"] = "b", out = 1 } },
    } },
  },
  ["idiomatic_warp_guard.lua"] = {
    frames = 10,
    expect = { targets = {
      Stage = { variables = { score = 3, stage_else = 1 } },
      Warped = { variables = {
        warp_count = 5, cached = 4, legacy_count = 2, mode = 1,
        elseif_taken = 1, else_taken = 0, if_taken = 1,
        else_after_guard = 0, guard_else = 1,
      } },
    } },
  },
  ["idiomatic_split.lua"] = {
    path = "idiomatic_split/project.lua",
    frames = 10,
    expect = { targets = {
      Stage = {
        variables = { score = 22, ready = 1 },
        lists = { log = A({ "go" }) },
      },
      Runner = {
        x = 6,
        variables = { local_count = 2, answer = 3 },
        lists = { items = A({ 1, 2, 3 }) },
      },
    } },
  },
  ["idiomatic_case_fold.lua"] = {
    frames = 5,
    expect = { targets = {
      Comparer = {
        variables = {
          eq = 1, ne = 1, both = 1, le = 1, ge = 1, literal = 1, lt = 1,
          hoist_eq = 1, hoist_ne = 1, hoist_chain = 1,
          helper_eq = 1, helper_lt = 1, helper_ne = 1,
        },
      },
    } },
  },
  ["idiomatic_string_builder.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { variables = { built = "S1234" } },
      Builder = {
        variables = {
          out = "34Z", tail = "T10203040", generic = "ab", list_joined = "xyz",
          num_copy = 7, num_sum = 5, num_good = 12,
        },
        lists = { words = A({ "x", "y", "z" }), nums = A({ "7", "bad" }) },
      },
    }, comment_texts = { Builder = { "Reset the builder at two." } } },
  },
  ["idiomatic_native_lists.lua"] = {
    frames = 5,
    expect = { targets = {
      Lists = {
        variables = {
          idx = 9, item = "b", out_of_range = "", removed = 3,
          len = 0, joined = "ab", trig = 0.5,
        },
        lists = { items = A({ "a", "c", "d" }), cleared = A() },
      },
    } },
  },
  ["idiomatic_roadmap_forms.lua"] = {
    frames = 20,
    expect = { targets = {
      Roadmap = {
        variables = { num = 25, flag = 1, else_hit = 0 },
        lists = {
          out = A({ "a2a5a8a4a7a10", "b2b5b8b4b7b10", "cap", "cap2" }),
          items = A({ "keep", "keep2", "keep3" }),
        },
      },
    } },
  },
  ["list_metadata.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Lister = {
          lists = { items = A({ "a", "b", "x" }), log = A({ 5 }) },
        },
      },
      list_keys = { Lister = A({ "items", "log" }) },
    },
  },
  ["procedure_return.lua"] = {
    frames = 5,
    expect = { targets = {
      Returner = { variables = { out = 55, flag = 1, nested = 0 } },
    } },
  },
  ["idiomatic_splitter.lua"] = {
    frames = 5,
    expect = { targets = {
      Splitter = {
        variables = { edge1 = "", edge2 = "ef", edge3 = "bcde", edge4 = "", edge5 = 2 },
        lists = { out = A({ "a", "b", "", "c" }) },
      },
    } },
  },
  ["hash_index.lua"] = {
    frames = 5,
    expect = { targets = {
      Hash = { variables = { out = 9, flag = 1, sparse = 10 } },
    } },
  },
  ["procedure_metadata.lua"] = {
    frames = 5,
    expect = { targets = {
      ProcMeta = { variables = { out = 30 } },
    } },
  },
  ["truncation_loop.lua"] = {
    frames = 5,
    expect = { targets = {
      Trunc = {
        variables = { count = 2 },
        lists = { items = A({ "x", "y" }), copy = A({ "x", "y" }) },
      },
    } },
  },
  ["idiomatic_coercions.lua"] = {
    frames = 5,
    expect = { targets = {
      Coerce = { variables = { out = "42:13:7:5:3:7:16" } },
    } },
  },
  ["comments.lua"] = {
    frames = 5,
    expect = {
      targets = { Commenter = { variables = { x = 1 } } },
      comment_texts = {
        Stage = { "Top-level workspace comment." },
        Commenter = { "Helper procedure comment.", "Before the assignment.", "Before the call." },
      },
    },
  },
  ["split_comments.lua"] = {
    path = "split_comments/project.lua",
    frames = 1,
    expect = {
      targets = {
        Stage = { variables = { ticks = 1 } },
        A = { variables = { out = "A" } },
        B = { variables = { out = "B" } },
      },
      proccodes = {
        A = { "foo" },
        B = { "foo" },
      },
      comment_texts = {
        Stage = { "Stage workspace comment." },
        A = { "Foo procedure comment.", "A workspace comment." },
        B = { "B workspace comment." },
      },
    },
  },
  ["idiomatic_emitter_forms.lua"] = {
    frames = 1,
    expect = { targets = {
      Forms = {
        variables = { i = 4, total = 20, substr = "c", ["char i"] = 6, score = 10 },
        lists = {
          items = A({ "10", "20", "30", "40", "40" }),
          ["split line"] = A({ "a", "b", "", "c" }),
        },
      },
    } },
  },
  ["promoted_locals.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { variables = { gx = 3, gy = 6 } },
      Promoted = {
        variables = { x = 3, y = 6, ro = 7, seen = 14, ["char i"] = 30 },
        lists = { items = A({ 10, 20, 30 }) },
      },
    } },
  },
  ["show_hide.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = {},
        Viewer = { variables = { local_score = 1 } },
      },
      opcodes = {
        Stage = { "data_showvariable", "data_hidevariable", "data_showlist", "data_hidelist" },
        Viewer = { "data_showvariable", "data_hidevariable", "data_showlist", "data_hidelist" },
      },
    },
  },
  ["procedure_param_names.lua"] = {
    frames = 5,
    expect = { targets = {
      ParamNames = { variables = { out = "hi", out2 = "there" } },
    } },
  },
  ["stage_properties.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = { stop_options = A({ "other scripts in stage" }) },
        Stopper = { stop_options = A({ "other scripts in sprite" }) },
      },
      opcodes = {
        Stage = {
          "motion_setx", "motion_sety", "motion_pointindirection",
          "looks_setsizeto", "looks_hide", "control_stop",
        },
      },
    },
  },
  ["target_metadata.lua"] = {
    frames = 5,
    expect = { targets = {
      Stage = { volume = 80, tempo = 120 },
      Meta = {
        volume = 50,
        draggable = true,
        costumes = A({
          { name = "bitmap", bitmapResolution = 2, rotationCenterX = 4, rotationCenterY = 6 },
        }),
      },
    } },
  },
  ["broadcast_forms.lua"] = {
    frames = 20,
    expect = { targets = {
      Stage = { variables = { hits123 = 1, hitstrue = 1, hitsnull = 1, hitsgo = 1 } },
      Sender = { variables = { done = 1 } },
    } },
  },
  ["layer_directions.lua"] = {
    frames = 5,
    expect = { targets = {
      Layered = { layer_directions = A({ "backward", "backward", "forward" }) },
    } },
  },
  ["menu_targets.lua"] = {
    frames = 5,
    expect = { targets = {
      Targets = { variables = { of_self = 42, of_stage = 1, dist_self = 0 } },
    } },
  },
  ["menu_defaults.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = { currentCostume = 0 },
        Defaults = {
          x = 10, y = 20, direction = 30, currentCostume = 0,
          variables = {
            x = 10, y = 20, dir = 30, touching = false,
            dist = 10000, of_x = 0, costume = 1,
          },
        },
      },
      clone_count = 0,
    },
  },
  ["numeric_selectors.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = {
          currentCostume = 1,
          variables = { after_num = 2, after_str = 1, after_num2 = 2 },
        },
        Picker = {
          currentCostume = 1,
          variables = { after_num = 2, after_str = 1, after_num2 = 2 },
        },
      },
      opcodes = {
        Stage = { "operator_add" },
        Picker = { "operator_add" },
      },
    },
  },
  ["touching_hat.lua"] = {
    frames = 2,
    expect = {
      targets = {
        Watcher = { touching_objects = A({ "_edge_", "_mouse_" }) },
      },
      opcodes = {
        Watcher = { "event_whentouchingobject", "event_touchingobjectmenu" },
      },
    },
  },
  ["procedure_omitted_args.lua"] = {
    frames = 5,
    expect = {
      targets = {
        ProcArgs = { variables = {
          word1 = "hi", num1 = 3, flag1 = 1, flag2 = 20,
          out2 = "hi", flag3 = 1, out3 = "", flag4 = 100,
        } },
      },
      proccodes = { ProcArgs = { "check %b", "explicit %s %b", "greet %s %b %s" } },
      procedure_defaults = { ProcArgs = {
        ["greet %s %b %s"] = A({ "hello", "false", "5" }),
        ["check %b"] = A({ "true" }),
        ["explicit %s %b"] = A({ "hello", "false" }),
      } },
    },
  },
  ["monitor_metadata.lua"] = {
    frames = 1,
    expect = {
      targets = {
        Runner = { variables = { out = 1 } },
      },
      monitors = A({
        {
          id = "list_1", opcode = "data_listcontents",
          params = { LIST = "items" }, spriteName = "Runner",
          value = "", mode = "list", visible = true,
        },
        {
          id = "list_2", opcode = "data_listcontents",
          params = { LIST = "items" }, spriteName = "Runner",
          value = A({ "a", "b" }), mode = "list",
        },
        {
          id = "motion_xposition", opcode = "motion_xposition",
          params = {}, value = 0,
        },
        {
          id = "stale-1", opcode = "data_variable",
          params = { VARIABLE = "gone" }, spriteName = "Runner", value = "no",
        },
        {
          id = "var_1", opcode = "data_variable",
          params = { VARIABLE = "score" }, value = 42, mode = "slider",
          sliderMin = 1, sliderMax = 100, isDiscrete = false, visible = true,
        },
        {
          id = "var_3", opcode = "data_variable",
          params = { VARIABLE = "x" }, spriteName = "Runner", visible = false,
        },
        {
          id = "var_4", opcode = "data_variable",
          params = { VARIABLE = "x" }, spriteName = "Runner", value = "hi",
        },
      }),
    },
  },
  ["monitor_source_ids.lua"] = {
    frames = 1,
    expect = {
      monitors = A({
        {
          id = "list_1", opcode = "data_listcontents",
          params = { LIST = "items" }, spriteName = "Ghost",
          value = A({ "a", "b" }), mode = "list", visible = true,
        },
        {
          id = "var_3", opcode = "data_variable",
          params = { VARIABLE = "x" }, spriteName = "Ghost",
          value = 7, visible = true,
        },
      }),
    },
  },
  ["comment_multiline.lua"] = {
    frames = 1,
    expect = {
      comment_texts = {
        Stage = { "First line\nSecond line", "" },
      },
      comments = {
        Stage = A({
          { text = "First line\nSecond line", x = 10, y = 20, width = 210, height = 70, minimized = false },
          { text = "", x = 30, y = 40, width = 180, height = 60, minimized = true },
        }),
      },
    },
  },
  ["sound_format.lua"] = {
    frames = 1,
    expect = {
      sounds = {
        Stage = A({
          { name = "beep", dataFormat = "wav", format = "adpcm", rate = 48000, sampleCount = 100 },
          { name = "quiet", dataFormat = "wav", format = "", rate = 44100, sampleCount = 0 },
          { name = "click", dataFormat = "wav", format = "", rate = 44100, sampleCount = 0 },
        }),
        Player = A({
          { name = "pop", dataFormat = "wav", format = "", rate = 44100, sampleCount = 0 },
        }),
      },
    },
  },
  ["project_metadata.lua"] = {
    frames = 1,
    expect = {
      extensions = A({ "music", "pen" }),
      meta = { semver = "3.0.0", vm = "15.4.0", agent = "Mozilla/5.0 test" },
      targets = {
        Stage = {
          videoTransparency = 25, videoState = "on-flipped",
          textToSpeechLanguage = "en",
        },
      },
      comment_texts = {
        Stage = { "Stage workspace comment." },
        Commented = { "Before the assignment." },
      },
      comments = {
        Stage = A({
          { text = "Stage workspace comment.", x = 11, y = 22, width = 240, height = 90, minimized = true },
        }),
        Commented = A({
          { text = "Before the assignment.", x = 12, y = 34, width = 250, height = 80, minimized = true },
        }),
      },
    },
  },
  ["method_aliases.lua"] = {
    frames = 5,
    expect = {
      targets = {
        Stage = { currentCostume = 0 },
        Mover = {
          direction = 45, currentCostume = 1,
          touching_objects = A({ "Mover" }),
        },
      },
      opcodes = {
        Mover = {
          "motion_pointindirection", "looks_switchcostumeto",
          "looks_switchbackdropto", "looks_switchbackdroptoandwait",
          "event_whentouchingobject", "event_touchingobjectmenu",
        },
      },
    },
  },
  ["substring_negative.lua"] = {
    frames = 1,
    expect = {
      targets = {
        Slicer = { variables = {
          last = "e", first = "a", neg2 = "d", dyn = "c:e", method = "c",
          oob = "", zero = "", idx = -3, word = "abcde",
        } },
      },
    },
  },
}

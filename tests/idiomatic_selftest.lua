-- Self-tests and committed-corpus scans for tests/idiomatic_lua.lua.
--
-- Kept separate from tests/idiomatic_scan.lua so both modules stay under the
-- 1000-line source limit while the self-test cases grow with new emitted forms.

local SELF_TESTS = {
  { label = "header-only file is clean",
    source = 'local scratch = require("scratch")\n', expected = {} },
  { label = "CRLF, whitespace, single quotes and blank lines around header",
    source = "\r\n  local scratch = require('scratch')  \r\n\r\nlocal x = 1 + 2\r\n", expected = {} },
  { label = "member accesses counted by first identifier",
    source = table.concat({
      'local scratch = require("scratch")', 'local a = scratch.num(1)',
      'local b = scratch.eq(a, a)', 'local c = scratch.join("a", "b")',
      'local d = scratch.stage', 'local e = scratch.yield()',
      'local f = scratch.list_add({}, 1)', 'local g = scratch.list_add({}, 2)',
      'local h = scratch.list_delete({}, 1)',
    }, "\n"),
    expected = { num = 1, eq = 1, join = 1, stage = 1, yield = 1,
      list_add = 2, list_delete = 1 } },
  { label = "scratch.stage.vars counts under stage only",
    source = 'local scratch = require("scratch")\nlocal score = scratch.stage.vars["score"]\n',
    expected = { stage = 1 } },
  { label = "bracket access and bare scratch flagged",
    source = 'local scratch = require("scratch")\nlocal a = scratch["x"]\nlocal b = scratch [1]\nprint(scratch)\nlocal c = scratch\n',
    expected = { ["[expr]"] = 2, scratch = 2 } },
  { label = "aliased require is a require violation",
    source = 'local scratch = require("scratch")\nlocal sc = require("scratch")\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "require('scratch').run counts under require",
    source = 'local x = require("scratch").run\n',
    expected = { ['require("scratch")'] = 1 } },
  { label = "duplicate header flagged",
    source = 'local scratch = require("scratch")\nlocal scratch = require("scratch")\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "comments and string literals ignored",
    source = table.concat({
      'local scratch = require("scratch")',
      '-- scratch.num(1) require("scratch")',
      '--[[', '  scratch.eq(1, 2)', '  scratch.stage',
      '  require("scratch")', ']]',
      '--[==[ scratch.yield() require("scratch") ]==]',
      'local s = "scratch.num(1)"', "local t = 'scratch.stage.vars'",
      'local u = [[scratch.join("a", "b")]]', 'local v = [=[ scratch["x"] ]=]',
      'local w = "require(\\"scratch\\")"',
    }, "\n"), expected = {} },
  { label = "header with trailing comment is not an allowed header",
    source = 'local scratch = require("scratch") -- header\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "similar identifiers are not scratch",
    source = 'local my_scratch = {}\nlocal a = my_scratch.num(1)\nlocal b = scratchy.stage\nlocal c = obj.scratch\n',
    expected = {} },
  { label = "comment between tokens still exposes access",
    source = 'local scratch = require("scratch")\nlocal a = scratch --[[member]] .num(1)\n',
    expected = { num = 1 } },
  { label = "runtime header is allowed and pure Lua helpers pass",
    source = 'local runtime = require("scratch")\nlocal function to_number(v) return v + 0 end\nlocal function lt(a, b) return to_number(a) < to_number(b) end\n',
    expected = {} },
  { label = "runtime member accesses count like scratch names",
    source = 'local runtime = require("scratch")\nlocal a = runtime.num(1)\nlocal b = runtime.stage.vars.x\nlocal c = runtime["x"]\nprint(runtime)\n',
    expected = { num = 1, stage = 1, ["[expr]"] = 1, runtime = 1 } },
  { label = "literal scratch use fails even with runtime header",
    source = 'local runtime = require("scratch")\nlocal a = scratch.num(1)\n',
    expected = { num = 1 } },
  { label = "main.lua bootstrap alias is allowed",
    main = true,
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = {} },
  { label = "bootstrap alias outside main.lua is flagged",
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nrun(project, opts)\n',
    expected = { run = 1 } },
  { label = "direct runtime.run in main.lua is flagged",
    main = true,
    source = 'local runtime = require("scratch")\nruntime.run(project, opts)\n',
    expected = { run = 1 } },
  { label = "main.lua preamble before header is allowed",
    main = true,
    source = table.concat({
      'local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\\\])") or ""',
      'package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path',
      'local runtime = require("scratch")',
      'local project = require("project")',
      'local run = runtime.run',
      'run(project, opts)',
    }, "\n"), expected = {} },
  { label = "shared helpers module aliases pass",
    source = table.concat({
      'local helpers = require("helpers")',
      'local to_number = helpers.to_number',
      'local join = helpers.join',
      'local function f(a, b) return join(to_number(a), to_number(b)) end',
    }, "\n"), expected = {} },
  { label = "all helper aliases pass",
    source = table.concat({
      'local runtime = require("scratch")',
      'local helpers = require("helpers")',
      'local to_number = helpers.to_number',
      'local to_string = helpers.to_string',
      'local truthy = helpers.truthy',
      'local join = helpers.join',
      'local letter_of = helpers.letter_of',
      'local length = helpers.length',
      'local contains = helpers.contains',
      'local eq = helpers.eq',
      'local neq = helpers.neq',
      'local lt = helpers.lt',
      'local gt = helpers.gt',
      'local le = helpers.le',
      'local ge = helpers.ge',
      'local mod = helpers.mod',
      'local round = helpers.round',
      'local sin = helpers.sin',
      'local cos = helpers.cos',
      'local tan = helpers.tan',
      'local asin = helpers.asin',
      'local acos = helpers.acos',
      'local atan = helpers.atan',
      'local list_index_of = helpers.list_index_of',
      'local list_item = helpers.list_item',
      'local list_set = helpers.list_set',
      'local list_delete_all = helpers.list_delete_all',
      'local list_remove = helpers.list_remove',
      'local list_contains = helpers.list_contains',
      'local list_contents = helpers.list_contents',
      'local list_add = helpers.list_add',
      'local list_delete = helpers.list_delete',
      'local list_insert = helpers.list_insert',
      'local function f(a, b) return eq(a, b) and not neq(a, b) end',
    }, "\n"), expected = {} },
  { label = "split module requires and plain tables pass",
    source = table.concat({
      'local procedures_1 = require("sprites.X.procedures_1")',
      'local stage = require("stage")',
      'return { name = "X", stage = stage, sprites = { (require("sprites.X")) }, procedures = procedures_1 }',
    }, "\n"), expected = {} },
  { label = "strided loops pass",
    source = table.concat({
      'local function load_strided(self)',
      '  local f = self.lists.f',
      '  local first = 1',
      '  local last = #f',
      '  if last <= #f then',
      '    local count = math.floor((last - first) / 10 + 0.5)',
      '    for k = 0, count - 1 do',
      '      local i = first + k * 10',
      '      local a, b, c = f[i + 1], f[i + 4], f[i + 7]',
      '      self.lists.out[#self.lists.out + 1] = a .. b .. c .. f[i + 3] .. f[i + 6] .. f[i + 9]',
      '    end',
      '  end',
      'end',
      'for i = 1, #items, 2 do items[i] = items[i] + 1 end',
    }, "\n"), expected = {} },
  { label = "splitter string.find plain and string.sub loop pass",
    source = table.concat({
      'local function split(self, line, delimiter)',
      '  local out = self.lists.out',
      '  local start = 1',
      '  while true do',
      '    local p = string.find(line, delimiter, start, true)',
      '    if not p then',
      '      break',
      '    end',
      '    out[#out + 1] = string.sub(line, start, p - 1)',
      '    start = p + #delimiter',
      '  end',
      '  out[#out + 1] = string.sub(line, start)',
      'end',
    }, "\n"), expected = {} },
  { label = "compaction loops pass",
    source = table.concat({
      'local items = self.lists.items',
      'local write = 1',
      'for read = 1, #items do',
      '  local item = items[read] or ""',
      '  if item ~= "drop" then',
      '    items[write] = item',
      '    write = write + 1',
      '  end',
      'end',
      'for i = #items, write, -1 do items[i] = nil end',
      'for i = #items, write, -1 do table.remove(items) end',
      'for i = #list, 1, -1 do list[i] = nil end',
      'while #list > limit do table.remove(list) end',
    }, "\n"), expected = {} },
  { label = "warp context guards and _warp_yield helper pass",
    source = table.concat({
      'local function _warp_yield(self, _v_cached, _n_cached)',
      '  self.n.cached = _n_cached',
      '  self.vars.cached = _v_cached',
      '  self:yield()',
      '  return self.vars.cached, self.n.cached',
      'end',
      'local function warp_inc(self)',
      '  for _ = 1, 5 do',
      '    local _v = self.n.warp_count + 1',
      '    self.n.warp_count = _v',
      '    self.vars.warp_count = _v',
      '    if self:warp_tick() then',
      '      self:yield()',
      '    end',
      '  end',
      'end',
      'local function on_stage_flag(stage)',
      '  for _ = 1, 3 do',
      '    stage.vars.score = stage.vars.score + 1',
      '    if stage:warp_tick() then',
      '      stage:yield()',
      '    end',
      '  end',
      'end',
      'return { procedures = { warp_inc = { proccode = "warp inc", params = {}, warp = true, body = warp_inc } } }',
    }, "\n"), expected = {} },
  { label = "renamed metadata and bracket keys pass",
    source = table.concat({
      'return {',
      '  name = "renamed",',
      '  sprites = {',
      '    {',
      '      name = "S",',
      '      variables = { x = 0, y = 0, mode = 0 },',
      '      lists = { items = {}, log = {} },',
      '      variable_names = { ["x$2"] = "x", ["y$2"] = "y", ["mode$2"] = "mode" },',
      '      variable_order = { "x$2", "y$2", "mode$2" },',
      '      list_names = { ["items$2"] = "items", ["items$1"] = "items" },',
      '      list_order = { "items$2", "items$1", "log" },',
      '      procedure_names = { get_vert_renamed = "get vert %s" },',
      '      procedure_order = { "get_vert_renamed", "double_meta" },',
      '      procedure_meta = {',
      '        double_meta = { proccode = "double %s", warp = true },',
      '        get_vert_renamed = { proccode = "get vert %s", warp = true },',
      '      },',
      '      procedures = {',
      '        get_vert_renamed = { proccode = "get vert %s", params = {}, warp = true, body = function(self, i) return i end },',
      '        double_meta = { proccode = "double %s", params = {}, warp = true, body = function(self, i) return i * 2 end },',
      '      },',
      '    },',
      '  },',
      '}',
    }, "\n"), expected = {} },
  { label = "finite list reads and native operators pass",
    source = table.concat({
      'local nums = self.lists.nums',
      'local words = self.lists.words',
      'local total = (nums[1] or 0) + ((nums[2] or 0) + 0)',
      'local label = (nums[math.floor(self.vars.i)] or "")',
      'local inline_item = (nums[math.floor(self.vars.i)] or "")',
      'local numeric = (tonumber(words[1] or "") or 0)',
      'local numeric_item = to_number((nums[math.floor(self.vars.i)] or ""))',
      'self.n.total = total ~= total and 0 or total',
      'self.vars.total = self.n.total',
      'if (nums[1] or 0) < (nums[2] or 0) then',
      '  self.vars.total = total + numeric',
      'end',
      'if (nums[1] or 0) == 0 then',
      '  self.vars.total = self.vars.total + 1',
      'end',
      'local scaled = (2 * (nums[1] or 0) - 1) * (nums[2] or 0)',
      'local rounded = math.floor((nums[1] or 0) + 0.5)',
      'local remainder = (nums[1] or 0) % 256',
      'local modded = ((nums[1] or 0) + 1) % 256',
      'self.vars.total = self.vars.total + scaled + rounded',
      'local items = self.lists.items',
      'local items_len = #items',
      'if items_len < 200000 then',
      '  items[items_len + 1] = label',
      '  items_len = items_len + 1',
      'end',
      'local stage = self.stage',
      'local stage_lists = stage.lists',
      'local scores = stage_lists["scores"]',
      'if stage:warp_tick() then',
      '  stage:yield()',
      'end',
    }, "\n"), expected = {} },
  { label = "hoist aliases and shared warp cache pass",
    source = table.concat({
      'local x = to_number(x)',
      'local x_num = to_number(x)',
      'local flag = to_number(flag)',
      'local y = self.vars.y',
      'local y_num = self.n.y',
      'local x = self.vars.x',
      'self.n.x = x',
      'local stage = self.stage',
      'local _s = self.s',
      'local _sn = stage.n',
      'local _ss = stage.s',
      'local _vars_2 = self.vars',
      'local _n_2 = self.n',
      'local items_2 = self.lists.items',
      'local scratch_lists_2 = self.lists',
    }, "\n"), expected = {} },
  { label = "helper preamble and cached global/list aliases pass",
    source = table.concat({
      'local type = _G.type',
      'local tonumber = _G.tonumber',
      'local tostring = _G.tostring',
      'local pairs = _G.pairs',
      'local error = _G.error',
      'local math = _G.math',
      'local string = _G.string',
      'local table = _G.table',
      'local Timer = stage.vars_raw.Timer',
      'local i_2 = stage.vars_raw.i',
      'local cam_rot_z = stage.vars_raw["cam rot z"]',
      'local physics_queue = stage.lists.physics_queue',
      'local local_sfx_data = self.lists["! local sfx data"]',
      'local _svars = stage.vars_raw',
      'local _sn = stage.n',
      'stage.n.score = score_num',
      'stage.vars.score = score',
      'score = stage.vars_raw.score',
      'local function _warp_yield(self, vert_z, vert_z_num, f_num)',
      '  self.stage.n.f = f_num',
      '  self.stage.vars_raw.vert_z = vert_z',
      '  self:yield()',
      '  return self.vars["vert z"], self.n["vert z"], self.stage.n.f',
      'end',
    }, "\n"), expected = {} },
  { label = "list_index_state helper shape passes",
    source = table.concat({
      'local LIST_INDEX = setmetatable({}, { __mode = "k" })',
      'local LIST_MT = {}',
      'local LIST_INDEX_THRESHOLD = 32',
      'local function list_index_state(list)',
      '  local state = LIST_INDEX[list]',
      '  if state == nil then',
      '    state = { map = {}, dups = {}, length = #list, dirty = false }',
      '    LIST_INDEX[list] = state',
      '  end',
      '  return state',
      'end',
      'LIST_MT.__newindex = function(list, key, value)',
      '  local state = LIST_INDEX[list]',
      '  if state ~= nil and not state.dirty then',
      '    state.dirty = true',
      '  end',
      '  rawset(list, key, value)',
      'end',
    }, "\n"), expected = {} },
  { label = "show/hide variable and list methods pass",
    source = table.concat({
      'local function show_hide(self)',
      '  self:show_variable("score")',
      '  self:hide_variable("score")',
      '  self:show_variable("score", "global")',
      '  self:hide_variable("score", "global")',
      '  self:show_list("items")',
      '  self:hide_list("items")',
      '  self:show_list("items", "global")',
      '  self:hide_list("items", "global")',
      'end',
      'local function stage_show_hide(stage)',
      '  stage:show_variable("score")',
      '  stage:hide_variable("score")',
      '  stage:show_list("items")',
      '  stage:hide_list("items")',
      'end',
    }, "\n"), expected = {} },
  { label = "string costume and backdrop literals pass",
    source = table.concat({
      'self:switch_costume("2")',
      'self:switch_costume("costume2")',
      'self:switch_backdrop("3")',
      'self:switch_backdrop_and_wait("4")',
    }, "\n"), expected = {} },
  { label = "warp loop-local promotion forms pass",
    source = table.concat({
      'local function warp_loop(self)',
      '  local x = self.vars_raw.x',
      '  local x_num = self.n.x',
      '  for i = 1, #self.lists.items do',
      '    x = self.lists.items[i]',
      '    x_num = x ~= x and 0 or x',
      '    self.vars.out = x_num',
      '  end',
      '  self.n.x = x_num',
      '  self.vars.x = x',
      'end',
      'local function warp_foreach(self)',
      '  local y = self.vars_raw.y',
      '  local y_num = self.n.y',
      '  for i = 1, 3 do',
      '    y = i',
      '    y_num = y',
      '  end',
      '  self.n.y = y_num',
      '  self.vars.y = y',
      'end',
      'local unlocked_level = stage.vars_raw["unlocked level"]',
      'local unlocked_level_num = stage.n["unlocked level"]',
      'unlocked_level = unlocked_level_num + 1',
      'unlocked_level_num = unlocked_level',
      'local t_tileIdx = _vars.t_tileIdx',
      'local t_tileIdx_num = _n.t_tileIdx',
      't_tileIdx = t_tileIdx_num + 1',
      't_tileIdx_num = t_tileIdx',
      '_n.t_tileIdx = t_tileIdx_num',
      '_vars.t_tileIdx = t_tileIdx',
    }, "\n"), expected = {} },
  { label = "procedure stops metadata passes",
    source = table.concat({
      'return {',
      '  procedures = {',
      '    halt = { proccode = "halt", params = {}, warp = false, stops = false, body = function() end },',
      '  },',
      '}',
    }, "\n"), expected = {} },
  { label = "member tokens after dot or colon pass",
    source = table.concat({
      'local runtime = require("scratch")',
      'local a = obj.runtime.foo',
      'local b = self.lists.runtime[1]',
      'local c = obj.scratch.foo',
      'local d = self.lists.scratch[1]',
      'local e = obj:runtime()',
      'local f = self.vars.blocks[1]',
      'local g = self.vars.opcode',
      'local h = self.vars.dispatch(1)',
    }, "\n"), expected = {} },
  { label = "header-like line inside long comment is ignored",
    source = table.concat({
      '--[=[',
      'local sc = require("scratch")',
      ']=]',
      'local a = sc.num(1)',
    }, "\n"), expected = {} },
  { label = "header-like line inside long string is ignored",
    source = table.concat({
      'local s = [[',
      'local sc = require("scratch")',
      ']]',
      'local a = sc.num(1)',
    }, "\n"), expected = {} },
  { label = "header-like line in long comment does not hide scratch use",
    source = table.concat({
      '--[=[',
      'local scratch = require("scratch")',
      ']=]',
      'local a = scratch.num(1)',
    }, "\n"), expected = { num = 1 } },
  { label = "header after code is flagged",
    source = 'local x = 1\nlocal scratch = require("scratch")\n',
    expected = { ['require("scratch")'] = 1, scratch = 1 } },
  { label = "duplicate main alias is flagged",
    main = true,
    source = 'local runtime = require("scratch")\nlocal run = runtime.run\nlocal run = runtime.run\n',
    expected = { run = 1 } },
  { label = "scratch.warp_tick is flagged",
    source = 'local scratch = require("scratch")\nscratch.warp_tick()\n',
    expected = { warp_tick = 1 } },
  { label = "runtime.warp_tick and runtime.num are flagged",
    source = 'local runtime = require("scratch")\nruntime.warp_tick()\nlocal a = runtime.num(1)\n',
    expected = { warp_tick = 1, num = 1 } },
  { label = "runtime is tracked even with a scratch header",
    source = 'local scratch = require("scratch")\nruntime.warp_tick()\nlocal a = runtime.num(1)\n',
    expected = { warp_tick = 1, num = 1 } },
  { label = "scratch.stage is flagged",
    source = 'local scratch = require("scratch")\nlocal a = scratch.stage\n',
    expected = { stage = 1 } },
  { label = "finite list read through scratch or runtime is flagged",
    source = table.concat({
      'local total = scratch.num((nums[1] or 0))',
      'local other = runtime.num((nums[2] or 0))',
      'local same = scratch.eq(total, other)',
    }, "\n"),
    expected = { num = 2, eq = 1 } },
  { label = "stage list access through scratch or runtime is flagged",
    source = table.concat({
      'local nums = scratch.stage.lists["nums"]',
      'local words = runtime.stage.lists["words"]',
      'local stage = scratch.stage',
    }, "\n"),
    expected = { stage = 3 } },
  { label = "helper alias bound to scratch or runtime is flagged",
    source = table.concat({
      'local list_item = scratch.list_item',
      'local list_set = runtime.list_set',
      'local warp_tick = scratch.warp_tick',
    }, "\n"),
    expected = { list_item = 1, list_set = 1, warp_tick = 1 } },
  { label = "helper definition referencing scratch is flagged",
    source = 'local function to_number(value) return scratch.num(value) end\n',
    expected = { num = 1 } },
  { label = "warp guard through scratch or runtime is flagged",
    source = table.concat({
      'if scratch.warp_tick() then scratch.yield() end',
      'if runtime.warp_tick() then runtime.yield() end',
    }, "\n"),
    expected = { warp_tick = 2, yield = 2 } },
  { label = "show/hide through scratch or runtime is flagged",
    source = table.concat({
      'scratch.show_variable("score")',
      'runtime.hide_variable("score", "global")',
      'scratch.show_list("items")',
      'runtime.hide_list("items", "global")',
    }, "\n"),
    expected = { show_variable = 1, hide_variable = 1, show_list = 1, hide_list = 1 } },
  { label = "concatenation before scratch tokens is flagged",
    source = table.concat({
      'local a = "x" .. runtime.stage.vars.x',
      'local b = "x" .. scratch.num(1)',
      'local c = "x" .. scratch.show_variable("score")',
      'local d = "x" .. opcode',
      'local e = "x" .. blocks[1]',
      'local f = "x" .. vm.run(program)',
      'local g = "x" .. exec{op = "add"}',
      'local h = "x" .. dispatch(1)',
      'local i = "x" .. _G.scratch',
      'local j = "x" .. package.loaded["scratch"]',
      'local k = "x" .. runtime',
      'local l = "x" .. scratch',
    }, "\n"),
    expected = {
      stage = 1, num = 1, show_variable = 1,
      ["dispatch:opcode"] = 1, ["dispatch:blocks"] = 1,
      ["dispatch:vm.run"] = 1, ["dispatch:exec"] = 1, ["dispatch:dispatch"] = 1,
      ["indirect:scratch"] = 2, runtime = 1, scratch = 1,
    } },
  { label = "require with extra argument is flagged",
    source = 'local x = require("scratch", {})\nlocal y = "x" .. require("scratch")\n',
    expected = { ['require("scratch")'] = 2 } },
  { label = "member require of scratch string is not a require violation",
    source = table.concat({
      'local a = obj.require("scratch")',
      'local b = obj:require("scratch")',
    }, "\n"), expected = {} },
  { label = "dispatch opcode and blocks are flagged",
    source = table.concat({
      'local opcode = 1',
      'local blocks = {}',
      'local x = blocks[opcode]',
    }, "\n"),
    expected = { ["dispatch:opcode"] = 2, ["dispatch:blocks"] = 1 } },
  { label = "dispatch vm.run, exec and dispatch call are flagged",
    source = table.concat({
      'vm.run(program)',
      'exec{op = "add"}',
      'dispatch(1)',
    }, "\n"),
    expected = { ["dispatch:vm.run"] = 1, ["dispatch:exec"] = 1, ["dispatch:dispatch"] = 1 } },
  { label = "indirect scratch access is flagged",
    source = table.concat({
      'local a = package.loaded["scratch"]',
      'local b = _G["scratch"]',
      'local c = _G.scratch',
    }, "\n"),
    expected = { ["indirect:scratch"] = 3 } },
}

local function scan_corpus_dir(scan, dir)
  local files = scan.list_lua_files(dir)
  if not files or #files == 0 then return nil end
  local refs = 0
  local files_with_refs = 0
  local bad = {}
  for _, rel in ipairs(files) do
    local text = scan.read_file(dir .. "/" .. rel)
    if not text then
      bad[#bad + 1] = rel .. ": cannot read"
    else
      local base = rel:match("([^/\\]+)$") or rel
      local counts, total = scan.scan_source(text, base == "main.lua")
      if total > 0 then
        refs = refs + total
        files_with_refs = files_with_refs + 1
        local parts = {}
        for name, count in pairs(counts) do
          parts[#parts + 1] = scan.display_name(name) .. "=" .. tostring(count)
        end
        table.sort(parts)
        bad[#bad + 1] = rel .. ": " .. table.concat(parts, ", ")
      end
    end
  end
  return { files = #files, refs = refs, files_with_refs = files_with_refs, bad = bad }
end

local function run_self_test(scan)
  local problems = {}
  for _, case in ipairs(SELF_TESTS) do
    local ok, counts, total = pcall(scan.scan_source, case.source, case.main == true)
    if not ok then
      problems[#problems + 1] = case.label .. ": scanner error: " .. tostring(counts)
    else
      local expected_total = 0
      for _, count in pairs(case.expected) do expected_total = expected_total + count end
      local mismatch = nil
      if total ~= expected_total then
        mismatch = string.format("total expected %d got %d", expected_total, total)
      else
        local expected_names = {}
        for name, count in pairs(case.expected) do
          expected_names[name] = true
          if counts[name] ~= count then
            mismatch = string.format("%s expected %d got %s", name, count,
              tostring(counts[name] or 0))
            break
          end
        end
        if not mismatch then
          for name, count in pairs(counts) do
            if not expected_names[name] then
              mismatch = string.format("unexpected %s=%d", tostring(name), count)
              break
            end
          end
        end
      end
      if mismatch then
        local actual = {}
        for name, count in pairs(counts) do
          actual[#actual + 1] = tostring(name) .. "=" .. tostring(count)
        end
        table.sort(actual)
        problems[#problems + 1] = string.format("%s: %s (got [%s])",
          case.label, mismatch, table.concat(actual, ", "))
      end
    end
  end
  for _, dir in ipairs({ "tests/c_decompiler/golden", "tests/idiomatic_forms" }) do
    local result = scan_corpus_dir(scan, dir)
    if result then
      print(string.format("idiomatic self-test: %s: %d files, %d references",
        dir, result.files, result.refs))
      for _, line in ipairs(result.bad) do
        problems[#problems + 1] = "corpus " .. dir .. " " .. line
      end
    else
      problems[#problems + 1] = "corpus " .. dir .. ": missing or empty"
    end
  end
  if #problems == 0 then
    print("idiomatic self-test ok")
    return true
  end
  for _, problem in ipairs(problems) do
    print("FAIL " .. problem)
  end
  print(string.format("idiomatic self-test FAILED (%d problems)", #problems))
  return false
end

return {
  SELF_TESTS = SELF_TESTS,
  run_self_test = run_self_test,
}

-- Lua -> Scratch 3 compiler for the C s2l host.
--
-- The C side exports the engine's parsed AST as Lua tables (s2l_parse); this
-- module turns that AST into a project.json block graph and writes a store-only
-- .sb3. It is deliberately self-contained: no Python, no external Lua modules.

local base = (arg[0]:match("^(.*/)") or "")
local deps = { base = base }

local function load(name)
  local factory = dofile(base .. "compile/" .. name .. ".lua")
  local module = factory(deps)
  deps[name] = module
  return module
end

local core = load("core")
local comments_mod = load("comments")
load("literal_module")
load("project_inline")
load("project_meta")
load("project_procedures")
load("undeclared")
local project_mod = load("project")
load("fold")
local concat_pass = load("idiomatic_concat")
load("builder")
load("recursion")
local compiler_mod = load("compiler")
load("compiler_maps")
load("idiomatic_expr")
load("idiomatic_helpers")
load("idiomatic")
load("expressions")
load("statements_lists")
load("statements_loops")
load("statements")
load("finalize")
local sb3 = load("sb3")

local project = project_mod.project
local ast = s2l_parse(core.input_path)
local source_comments = comments_mod.extract(core.input_path)
comments_mod.attach(ast, source_comments)
project_mod.parse_project(ast)
concat_pass.rewrite_project(project)

-- Attach body parameter names to procedure ASTs so positional parameters can
-- be bound under their source names.
local function scan_functions(node, procs)
  if type(node) ~= "table" then return end
  if node.kind == "function" and node.proto then
    local body = node.proto.body or {}
    -- Names are not exported for proto parameters; rely on spec parameter order.
  end
  for _, v in pairs(node) do scan_functions(v, procs) end
end

local compiler = compiler_mod.Compiler.new()
compiler:compile_target(project.stage)
for _, target in ipairs(project.sprites) do
  compiler:compile_target(target)
end
for _, comment in ipairs(comments_mod.all) do
  if not comment.emitted then
    comment.emitted = true
    compiler:add_comment(project.stage, nil, comment.text)
  end
end
comments_mod.check_meta()
deps.finalize.renumber()

local p = sb3.project_json()
local text = core.json.encode(p, true, true)
sb3.write_sb3(core.output_path, text, project.assets)

if core.want_stats then
  local blocks = 0
  local vars, lists, procs, scripts = 0, 0, 0, 0
  for _, t in ipairs(p.targets) do
    for _ in pairs(t.blocks) do blocks = blocks + 1 end
    for _ in pairs(t.variables) do vars = vars + 1 end
    for _ in pairs(t.lists) do lists = lists + 1 end
  end
  for _, t in ipairs({ project.stage, table.unpack(project.sprites) }) do
    procs = procs + #t.procedures
    scripts = scripts + #t.scripts
  end
  print(core.json.encode({
    targets = #p.targets, blocks = blocks, assets = #project.assets,
    variables = vars, lists = lists, procedures = procs, scripts = scripts,
  }, true))
else
  print(core.output_path)
end

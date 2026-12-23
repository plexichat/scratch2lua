-- Extract Lua comments and attach them to the nearest following statement or
-- function node so the compiler can emit Scratch comments.

return function(deps)
local M = { all = {} }

local function long_bracket(src, pos)
  local j = pos + 1
  local eq = 0
  while src:sub(j, j) == "=" do eq = eq + 1; j = j + 1 end
  if src:sub(j, j) == "[" then return eq, j + 1 end
  return nil
end

function M.extract(path)
  local handle = io.open(path, "rb")
  if not handle then return {} end
  local src = handle:read("*a")
  handle:close()
  local comments = {}
  local i, n, line = 1, #src, 1
  local function advance_to(target)
    for k = i, target - 1 do
      if src:sub(k, k) == "\n" then line = line + 1 end
    end
    i = target
  end
  while i <= n do
    local c = src:sub(i, i)
    if c == "\n" then
      line = line + 1
      i = i + 1
    elseif c == "-" and src:sub(i + 1, i + 1) == "-" then
      local start_line = line
      local eq, content_start = long_bracket(src, i + 2)
      if eq then
        local close = "]" .. string.rep("=", eq) .. "]"
        local s, e = src:find(close, content_start, true)
        local text_end = (s and s - 1) or n
        local text = src:sub(content_start, text_end)
        text = text:gsub("^\r?\n", ""):gsub("\r?\n$", "")
        comments[#comments + 1] = { line = start_line, text = text }
        advance_to((e and e + 1) or (n + 1))
      else
        local s, e = src:find("\n", i + 2, true)
        local text_end = (s and s - 1) or n
        local text = src:sub(i + 2, text_end):gsub("\r$", "")
        if text:sub(1, 1) == " " then text = text:sub(2) end
        comments[#comments + 1] = { line = start_line, text = text }
        advance_to((e and e + 1) or (n + 1))
      end
    elseif c == "\"" or c == "'" then
      local quote = c
      i = i + 1
      while i <= n do
        local ch = src:sub(i, i)
        if ch == "\\" then
          i = i + 2
        elseif ch == quote then
          i = i + 1
          break
        elseif ch == "\n" then
          line = line + 1
          i = i + 1
        else
          i = i + 1
        end
      end
    elseif c == "[" then
      local eq, content_start = long_bracket(src, i)
      if eq then
        local close = "]" .. string.rep("=", eq) .. "]"
        local s, e = src:find(close, content_start, true)
        advance_to((e and e + 1) or (n + 1))
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  for _, comment in ipairs(comments) do M.all[#M.all + 1] = comment end
  return comments
end

local STMT_KINDS = {
  ["local"] = true, assign = true, expr = true, ["do"] = true,
  ["while"] = true, ["repeat"] = true, ["if"] = true, numfor = true,
  genfor = true, ["return"] = true, ["break"] = true, localfunc = true,
}

local function collect(node, out)
  if type(node) ~= "table" then return end
  if node.kind and (STMT_KINDS[node.kind] or node.kind == "function")
      and type(node.line) == "number" then
    out[#out + 1] = { line = node.line, node = node }
  end
  for key, value in pairs(node) do
    if key ~= "_comments" and key ~= "_workspace_comments" and type(value) == "table" then
      collect(value, out)
    end
  end
end

function M.attach(ast, comments)
  if not comments or #comments == 0 then return end
  local nodes = {}
  collect(ast, nodes)
  table.sort(nodes, function(a, b) return a.line < b.line end)
  for _, comment in ipairs(comments) do
    comment.emitted = false
    local target = nil
    for _, entry in ipairs(nodes) do
      if entry.line >= comment.line then target = entry.node; break end
    end
    if target then
      target._comments = target._comments or {}
      target._comments[#target._comments + 1] = comment
    else
      ast._workspace_comments = ast._workspace_comments or {}
      ast._workspace_comments[#ast._workspace_comments + 1] = comment
    end
  end
end

return M
end

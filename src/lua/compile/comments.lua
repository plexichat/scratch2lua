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
  local n = #src
  local i = 1
  local next_dash = src:find("-", 1, true) or n + 1
  local next_dq = src:find('"', 1, true) or n + 1
  local next_sq = src:find("'", 1, true) or n + 1
  local next_lb = src:find("[", 1, true) or n + 1
  local next_bs = src:find("\\", 1, true) or n + 1
  local next_nl = src:find("\n", 1, true) or n + 1
  local line = 1
  local line_pos = 1
  local escaped = {}
  local escaped_idx = 1
  local function line_at(pos)
    local count = 0
    local p = line_pos
    while true do
      local q = src:find("\n", p, true)
      if not q or q >= pos then break end
      count = count + 1
      p = q + 1
    end
    while escaped_idx <= #escaped and escaped[escaped_idx] < pos do
      if escaped[escaped_idx] >= line_pos then count = count - 1 end
      escaped_idx = escaped_idx + 1
    end
    line = line + count
    line_pos = pos
    return line
  end
  while i <= n do
    if next_dash < i then next_dash = src:find("-", i, true) or n + 1 end
    if next_dq < i then next_dq = src:find('"', i, true) or n + 1 end
    if next_sq < i then next_sq = src:find("'", i, true) or n + 1 end
    if next_lb < i then next_lb = src:find("[", i, true) or n + 1 end
    local pos = next_dash
    if next_dq < pos then pos = next_dq end
    if next_sq < pos then pos = next_sq end
    if next_lb < pos then pos = next_lb end
    if pos > n then break end
    i = pos
    local c = src:sub(i, i)
    if c == "-" then
      if src:sub(i + 1, i + 1) == "-" then
        local start_line = line_at(i)
        local eq, content_start = long_bracket(src, i + 2)
        if eq then
          local close = "]" .. string.rep("=", eq) .. "]"
          local s, e = src:find(close, content_start, true)
          local text_end = (s and s - 1) or n
          local text = src:sub(content_start, text_end)
          text = text:gsub("^\r?\n", ""):gsub("\r?\n$", "")
          comments[#comments + 1] = { line = start_line, text = text }
          i = (e and e + 1) or (n + 1)
        else
          local s, e = src:find("\n", i + 2, true)
          local text_end = (s and s - 1) or n
          local text = src:sub(i + 2, text_end):gsub("\r$", "")
          if text:sub(1, 1) == " " then text = text:sub(2) end
          comments[#comments + 1] = { line = start_line, text = text }
          i = (e and e + 1) or (n + 1)
        end
      else
        i = i + 1
      end
    elseif c == "\"" or c == "'" then
      local quote = c
      local j = i + 1
      i = n + 1
      while j <= n do
        if next_bs < j then next_bs = src:find("\\", j, true) or n + 1 end
        if next_nl < j then next_nl = src:find("\n", j, true) or n + 1 end
        local nq
        if quote == "\"" then
          if next_dq < j then next_dq = src:find('"', j, true) or n + 1 end
          nq = next_dq
        else
          if next_sq < j then next_sq = src:find("'", j, true) or n + 1 end
          nq = next_sq
        end
        local p = next_bs
        if nq < p then p = nq end
        if next_nl < p then p = next_nl end
        if p > n then break end
        local ch = src:sub(p, p)
        if ch == "\\" then
          if p + 1 <= n and src:byte(p + 1) == 10 then
            escaped[#escaped + 1] = p + 1
          end
          j = p + 2
        elseif ch == quote then
          i = p + 1
          break
        else
          j = p + 1
        end
      end
    elseif c == "[" then
      local eq, content_start = long_bracket(src, i)
      if eq then
        local close = "]" .. string.rep("=", eq) .. "]"
        local s, e = src:find(close, content_start, true)
        i = (e and e + 1) or (n + 1)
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

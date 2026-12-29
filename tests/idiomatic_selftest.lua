-- Self-test runner and committed-corpus scans for tests/idiomatic_lua.lua.
--
-- Scanner lexical/rule cases live in tests/idiomatic_selftest_scanner.lua and
-- emitted-form allowlist cases in tests/idiomatic_selftest_forms.lua so each
-- module stays under the 1000-line source limit and keeps a clear boundary.

local function script_dir_from(script_dir)
  if script_dir and script_dir ~= "" then return script_dir end
  local source = debug.getinfo(1, "S").source or ""
  if source:sub(1, 1) == "@" then
    local dir = source:sub(2):match("^(.*)[/\\][^/\\]+$")
    if dir and dir ~= "" then return dir end
  end
  return "tests"
end

local function load_cases(dir)
  local scanner = dofile(dir .. "/idiomatic_selftest_scanner.lua")
  local forms = dofile(dir .. "/idiomatic_selftest_forms.lua")
  local all = {}
  for _, cases in ipairs({ scanner, forms }) do
    for _, case in ipairs(cases) do all[#all + 1] = case end
  end
  return all
end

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

local function run_self_test(scan, script_dir)
  local problems = {}
  local dir = script_dir_from(script_dir)
  local cases = load_cases(dir)
  for _, case in ipairs(cases) do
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
  local display_checks = {
    { "num", "scratch.num" },
    { "scratch[expr]", "scratch[expr]" },
    { "runtime[expr]", "runtime[expr]" },
    { "indirect:scratch", "indirect:scratch" },
    { "dispatch:vm.run", "dispatch:vm.run" },
    { 'require("scratch")', 'require("scratch")' },
  }
  for _, check in ipairs(display_checks) do
    local got = scan.display_name(check[1])
    if got ~= check[2] then
      problems[#problems + 1] = string.format("display_name(%s) expected %s got %s",
        check[1], check[2], tostring(got))
    end
  end
  local corpora = {
    { label = "tests/c_decompiler/golden",
      candidates = { "tests/c_decompiler/golden", dir .. "/c_decompiler/golden" } },
    { label = "tests/idiomatic_forms",
      candidates = { "tests/idiomatic_forms", dir .. "/idiomatic_forms" } },
  }
  for _, corpus in ipairs(corpora) do
    local result = nil
    for _, candidate in ipairs(corpus.candidates) do
      result = scan_corpus_dir(scan, candidate)
      if result then break end
    end
    if result then
      print(string.format("idiomatic self-test: %s: %d files, %d references",
        corpus.label, result.files, result.refs))
      for _, line in ipairs(result.bad) do
        problems[#problems + 1] = "corpus " .. corpus.label .. " " .. line
      end
    else
      problems[#problems + 1] = "corpus " .. corpus.label .. ": missing or empty"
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
  run_self_test = run_self_test,
}

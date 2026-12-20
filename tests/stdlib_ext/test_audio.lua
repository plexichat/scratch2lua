local h = require("helpers")
local audio = require("scratch.audio")
local assets = require("scratch.assets")

return function()
  h.group("audio")
  assets.dir(h.root .. "/tests/stdlib_ext/fixtures")

  local info = audio.wav_info("tone.wav")
  h.ok(info ~= nil, "tone.wav metadata")
  if info then
    h.eq(info.rate, 8000, "sample rate")
    h.eq(info.samples, 800, "sample count")
  end

  local win = audio.command("C:/tmp/tone.wav", "windows")
  h.ok(win:find('start ""', 1, true) ~= nil, "windows command")
  local mac = audio.command("/tmp/tone.wav", "mac")
  h.ok(mac:find("afplay", 1, true) ~= nil, "mac command")
  local unix = audio.command("/tmp/tone.wav", "unix")
  h.ok(unix:find("aplay", 1, true) ~= nil, "unix command")

  local calls = {}
  local ok = audio.play("tone.wav", 1, function(cmd)
    calls[#calls + 1] = cmd
    return true
  end)
  h.ok(ok, "play succeeds with a runner")
  h.eq(#calls, 1, "one player invocation")

  local missing, why = audio.play("missing.wav", 1, function() return true end)
  h.ok(not missing, "missing asset fails")
  h.ok(type(why) == "string", "missing asset reason")
end

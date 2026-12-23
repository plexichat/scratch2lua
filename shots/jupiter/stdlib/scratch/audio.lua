-- scratch.audio -- WAV metadata and optional OS playback for generated projects.
--
-- The runtime is headless by default: sound blocks update their state and
-- timing, but no device is opened.  Call `audio.install()` (or set
-- `S2L_AUDIO=1` before `scratch.run`) to route `play_sound` through the
-- platform's command-line player.  MP3 is not decoded; it is timing-only.

local assets = require("scratch.assets")

local audio = {}

local function quote(path)
  return '"' .. tostring(path):gsub('"', '\\"') .. '"'
end

function audio.wav_info(name)
  return assets.wav_info(name)
end

function audio.resolve(name)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  local first = name:sub(1, 1)
  if first == "/" or first == string.char(92) or name:match("^%a:[/]") then
    return name
  end
  local path = assets.path(name)
  if path ~= nil then
    return path
  end
  return name
end

function audio.command(path, platform)
  platform = platform or (package.config:sub(1, 1) == "\\" and "windows" or "unix")
  if platform == "windows" then
    return 'start "" /b ' .. quote(path)
  elseif platform == "mac" then
    return "afplay " .. quote(path) .. " >/dev/null 2>&1 &"
  end
  return "aplay -q " .. quote(path) .. " >/dev/null 2>&1 || " ..
    "paplay " .. quote(path) .. " >/dev/null 2>&1 || " ..
    "ffplay -nodisp -autoexit -loglevel quiet " .. quote(path) .. " >/dev/null 2>&1 &"
end

function audio.play(name, loops, runner)
  local path = audio.resolve(name)
  if path == nil then
    return false, "no sound asset"
  end
  local info = assets.wav_info(name)
  if info == nil then
    return false, "not a WAV file"
  end
  local run = runner or os.execute
  local ok, why = run(audio.command(path))
  if ok == nil or ok == false then
    return false, why or "player failed"
  end
  return true
end

function audio.install(scratch, runner)
  scratch = scratch or require("scratch")
  scratch.audio_backend = function(asset, loops)
    return audio.play(asset, loops, runner)
  end
  return scratch.audio_backend
end

return audio

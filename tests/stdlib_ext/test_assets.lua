-- Tests for scratch.assets: PNG decode, WAV/SVG probing, sampling.

local assets = require("scratch.assets")

local function pixel(h, image, x, y)
  return image.pixels[y * image.w + x + 1]
end

local function expect_rgba(h, image, x, y, r, g, b, a, label)
  local cr, cg, cb, ca = assets.unpack(pixel(h, image, x, y))
  h.eq(cr, r, label .. " r")
  h.eq(cg, g, label .. " g")
  h.eq(cb, b, label .. " b")
  h.eq(ca, a, label .. " a")
end

return function(h)
  local fixtures = h.root .. "/tests/stdlib_ext/fixtures"
  local previous = assets.dir()
  assets.dir(fixtures)

  h.group("assets: directory and files")
  h.eq(assets.dir(), fixtures, "dir getter")
  h.ok(assets.exists("rgba.png"), "existing fixture")
  h.ok(not assets.exists("missing.png"), "missing fixture")
  local bytes, read_error = assets.read("rgba.png")
  h.ok(bytes ~= nil, "read fixture")
  h.eq(bytes and bytes:sub(1, 8), "\137PNG\r\n\26\n", "PNG signature")
  local missing, missing_error = assets.read("missing.png")
  h.eq(missing, nil, "missing read returns nil")
  h.contains(missing_error, "cannot open", "missing read message")

  h.group("assets: PNG info")
  local info = assets.png_info("rgba.png")
  h.eq(info and info.w, 4, "rgba width")
  h.eq(info and info.h, 4, "rgba height")
  h.eq(info and info.bit_depth, 8, "rgba bit depth")
  h.eq(info and info.color_type, 6, "rgba colour type")
  local palette_info = assets.png_info("palette.png")
  h.eq(palette_info and palette_info.bit_depth, 4, "palette bit depth")
  h.eq(palette_info and palette_info.color_type, 3, "palette colour type")
  local bad_info, bad_error = assets.png_info("bad.png")
  h.eq(bad_info, nil, "bad PNG info nil")
  h.contains(bad_error, "truncated", "bad PNG message")
  local wrong_kind, wrong_kind_error = assets.png_info("shape.svg")
  h.eq(wrong_kind, nil, "non-PNG info nil")
  h.contains(wrong_kind_error, "signature", "non-PNG message")

  h.group("assets: RGBA PNG decode")
  local rgba = assets.png_decode("rgba.png")
  h.ok(rgba ~= nil, "rgba decoded")
  h.eq(rgba and rgba.w, 4, "rgba decoded width")
  h.eq(rgba and rgba.h, 4, "rgba decoded height")
  h.eq(rgba and #rgba.pixels, 16, "rgba pixel count")
  for y = 0, 3 do
    for x = 0, 3 do
      expect_rgba(h, rgba, x, y, x * 60, y * 60, 255 - x * 40, 255 - y * 50,
                  "rgba " .. x .. "," .. y)
    end
  end

  h.group("assets: RGB PNG decode")
  local rgb = assets.png_decode("rgb.png")
  expect_rgba(h, rgb, 0, 0, 255, 0, 0, 255, "rgb red")
  expect_rgba(h, rgb, 1, 0, 0, 255, 0, 255, "rgb green")
  expect_rgba(h, rgb, 0, 1, 0, 0, 255, 255, "rgb blue")
  expect_rgba(h, rgb, 1, 1, 10, 20, 30, 255, "rgb dark")

  h.group("assets: palette PNG decode")
  local paletted = assets.png_decode("palette.png")
  expect_rgba(h, paletted, 0, 0, 255, 0, 0, 255, "palette red")
  expect_rgba(h, paletted, 1, 0, 0, 255, 0, 128, "palette green alpha")
  expect_rgba(h, paletted, 2, 0, 0, 0, 255, 0, "palette blue alpha")
  expect_rgba(h, paletted, 3, 0, 255, 255, 255, 64, "palette white alpha")
  expect_rgba(h, paletted, 0, 1, 255, 255, 255, 64, "palette reversed")

  h.group("assets: sub-byte grayscale PNG decode")
  local gray = assets.png_decode("gray2.png")
  local expected = { 0, 85, 170, 255, 255, 170, 85, 0 }
  for i = 1, 8 do
    local value = expected[i]
    local x = (i - 1) % 4
    local y = math.floor((i - 1) / 4)
    expect_rgba(h, gray, x, y, value, value, value, 255,
                "gray2 pixel " .. i)
  end

  h.group("assets: 16-bit PNG decode")
  local rgb16 = assets.png_decode("rgb16.png")
  expect_rgba(h, rgb16, 0, 0, 255, 0, 0, 255, "rgb16 red")
  expect_rgba(h, rgb16, 1, 0, 128, 128, 128, 255, "rgb16 gray")

  h.group("assets: stored deflate PNG decode")
  local stored = assets.png_decode("stored.png")
  expect_rgba(h, stored, 0, 0, 10, 20, 30, 255, "stored top-left")
  expect_rgba(h, stored, 1, 0, 40, 50, 60, 255, "stored top-right")
  expect_rgba(h, stored, 0, 1, 70, 80, 90, 255, "stored bottom-left")
  expect_rgba(h, stored, 1, 1, 100, 110, 120, 255, "stored bottom-right")

  h.group("assets: dynamic Huffman PNG decode")
  local dynamic = assets.png_decode("dynamic.png")
  h.eq(dynamic and dynamic.w, 16, "dynamic width")
  h.eq(dynamic and #dynamic.pixels, 256, "dynamic pixel count")
  expect_rgba(h, dynamic, 0, 0, 0, 0, 0, 255, "dynamic first pixel")
  expect_rgba(h, dynamic, 15, 15, 70, 14, 14, 255,
              "dynamic last pixel")

  h.group("assets: 1-bit grayscale PNG decode")
  local gray1 = assets.png_decode("gray1.png")
  local gray1_expected = { 255, 0, 255, 0, 255, 0, 255, 0 }
  for i = 1, 8 do
    local value = gray1_expected[i]
    expect_rgba(h, gray1, i - 1, 0, value, value, value, 255,
                "gray1 pixel " .. i)
  end

  h.group("assets: grayscale+alpha PNG decode")
  local graya = assets.png_decode("graya.png")
  expect_rgba(h, graya, 0, 0, 0, 0, 0, 255, "graya black")
  expect_rgba(h, graya, 1, 0, 128, 128, 128, 64, "graya half alpha")
  expect_rgba(h, graya, 0, 1, 200, 200, 200, 0, "graya transparent")
  expect_rgba(h, graya, 1, 1, 255, 255, 255, 255, "graya white")

  h.group("assets: decoded byte API")
  local data = assets.read("rgb.png")
  local from_bytes = assets.png_decode_bytes(data)
  h.eq(from_bytes and from_bytes.w, 2, "decode_bytes width")
  expect_rgba(h, from_bytes, 0, 0, 255, 0, 0, 255, "decode_bytes pixel")

  h.group("assets: malformed PNG")
  local bad, decode_error = assets.png_decode("bad.png")
  h.eq(bad, nil, "bad PNG decode nil")
  h.ok(type(decode_error) == "string" and #decode_error > 0,
       "bad PNG decode message")
  local corrupt, corrupt_error = assets.png_decode("corrupt.png")
  h.eq(corrupt, nil, "corrupt PNG decode nil")
  h.ok(type(corrupt_error) == "string" and #corrupt_error > 0,
       "corrupt PNG decode message")
  local missing_png, missing_png_error = assets.png_decode("missing.png")
  h.eq(missing_png, nil, "missing PNG decode nil")
  h.contains(missing_png_error, "cannot open", "missing PNG decode message")

  h.group("assets: sampling")
  local image = assets.image("rgba.png")
  local r, g, b, a = assets.sample(image, 0, 0)
  h.eq(r, 0, "sample top-left r")
  h.eq(g, 0, "sample top-left g")
  h.eq(b, 255, "sample top-left b")
  h.eq(a, 255, "sample top-left a")
  r, g, b, a = assets.sample(image, 1, 1)
  h.eq(r, 180, "sample bottom-right r")
  h.eq(g, 180, "sample bottom-right g")
  h.eq(b, 135, "sample bottom-right b")
  h.eq(a, 105, "sample bottom-right a")
  r, g, b, a = assets.sample(image, 0.5, 0.5)
  h.eq(r, 120, "sample centre r")
  h.eq(g, 120, "sample centre g")
  h.eq(b, 175, "sample centre b")
  h.eq(a, 155, "sample centre a")
  r, g, b, a = assets.sample(image, -1, -1)
  h.eq(r, 0, "sample clamps low")
  r, g, b, a = assets.sample(image, 2, 2)
  h.eq(r, 180, "sample clamps high")
  local no_image, no_image_error = assets.sample(nil, 0, 0)
  h.eq(no_image, nil, "sample without image nil")
  h.contains(no_image_error, "not a decoded image", "sample bad input message")

  h.group("assets: WAV info")
  local wav = assets.wav_info("tone.wav")
  h.eq(wav and wav.rate, 8000, "wav rate")
  h.eq(wav and wav.channels, 2, "wav channels")
  h.eq(wav and wav.bits, 16, "wav bits")
  h.eq(wav and wav.samples, 800, "wav samples")
  h.near(wav and wav.duration, 0.1, 0.000001, "wav duration")
  h.eq(wav and wav.format, 1, "wav PCM format")
  local bad_wav, bad_wav_error = assets.wav_info("rgba.png")
  h.eq(bad_wav, nil, "non-WAV info nil")
  h.contains(bad_wav_error, "RIFF", "non-WAV message")

  h.group("assets: SVG size")
  local width, height = assets.svg_size("shape.svg")
  h.near(width, 120, 0.000001, "svg width")
  h.near(height, 60, 0.000001, "svg height")
  width, height = assets.svg_size("viewbox.svg")
  h.near(width, 64, 0.000001, "viewBox width")
  h.near(height, 32, 0.000001, "viewBox height")
  width, height = assets.svg_size("units.svg")
  h.near(width, 96, 0.000001, "inch width in px")
  h.near(height, 48, 0.000001, "half inch height in px")
  local bad_svg, bad_svg_height, bad_svg_error = assets.svg_size("rgba.png")
  h.eq(bad_svg, nil, "non-SVG size nil")
  h.eq(bad_svg_height, nil, "non-SVG height nil")
  h.contains(bad_svg_error, "<svg>", "non-SVG message")

  h.group("assets: missing image")
  h.eq(assets.image("missing.png"), nil, "missing image nil")

  assets.dir(previous)
end

-- scratch.font -- compact 5x7 bitmap font for printable ASCII.
--
-- Each glyph is seven row masks, top row first.  A mask is a 5-bit number whose
-- leftmost pixel is bit 4 (value 16) and rightmost pixel is bit 0 (value 1).
-- No bitwise operators are used, so the data works on minimal Lua hosts.
--
-- Glyph boxes are 5x7.  Text advances 6 pixels per character (one blank column
-- of spacing).  The baseline is the bottom of row 6; upper case letters occupy
-- all seven rows, lower case letters start at row 2, descenders reach row 6.

local font = {
  width = 5,
  height = 7,
  advance = 6,
  first = 32,
  last = 126,
}

local glyphs = {
  [32] = {0, 0, 0, 0, 0, 0, 0}, -- space
  [33] = {2, 2, 2, 2, 2, 0, 2}, -- !
  [34] = {10, 10, 0, 0, 0, 0, 0}, -- "
  [35] = {10, 10, 31, 10, 31, 10, 10}, -- #
  [36] = {2, 15, 20, 14, 5, 30, 2}, -- $
  [37] = {24, 25, 2, 4, 8, 19, 3}, -- %
  [38] = {12, 18, 20, 8, 21, 18, 13}, -- &
  [39] = {2, 2, 0, 0, 0, 0, 0}, -- '
  [40] = {2, 4, 8, 8, 8, 4, 2}, -- (
  [41] = {8, 4, 2, 2, 2, 4, 8}, -- )
  [42] = {0, 2, 21, 14, 21, 2, 0}, -- *
  [43] = {0, 2, 2, 31, 2, 2, 0}, -- +
  [44] = {0, 0, 0, 0, 2, 2, 8}, -- ,
  [45] = {0, 0, 0, 31, 0, 0, 0}, -- -
  [46] = {0, 0, 0, 0, 0, 0, 2}, -- .
  [47] = {1, 1, 2, 4, 8, 16, 16}, -- /
  [48] = {14, 17, 19, 21, 25, 17, 14}, -- 0
  [49] = {2, 6, 2, 2, 2, 2, 14}, -- 1
  [50] = {14, 17, 1, 2, 4, 8, 31}, -- 2
  [51] = {31, 2, 4, 2, 1, 17, 14}, -- 3
  [52] = {2, 6, 10, 18, 31, 2, 2}, -- 4
  [53] = {31, 16, 30, 1, 1, 17, 14}, -- 5
  [54] = {6, 8, 16, 30, 17, 17, 14}, -- 6
  [55] = {31, 1, 2, 4, 8, 8, 8}, -- 7
  [56] = {14, 17, 17, 14, 17, 17, 14}, -- 8
  [57] = {14, 17, 17, 15, 1, 2, 12}, -- 9
  [58] = {0, 2, 0, 0, 2, 0, 0}, -- :
  [59] = {0, 2, 0, 0, 2, 2, 8}, -- ;
  [60] = {2, 4, 8, 16, 8, 4, 2}, -- <
  [61] = {0, 0, 31, 0, 31, 0, 0}, -- =
  [62] = {8, 4, 2, 1, 2, 4, 8}, -- >
  [63] = {14, 17, 1, 2, 4, 0, 4}, -- ?
  [64] = {14, 17, 23, 21, 23, 16, 14}, -- @
  [65] = {14, 17, 17, 31, 17, 17, 17}, -- A
  [66] = {30, 17, 17, 30, 17, 17, 30}, -- B
  [67] = {14, 17, 16, 16, 16, 17, 14}, -- C
  [68] = {28, 18, 17, 17, 17, 18, 28}, -- D
  [69] = {31, 16, 16, 30, 16, 16, 31}, -- E
  [70] = {31, 16, 16, 30, 16, 16, 16}, -- F
  [71] = {14, 17, 16, 23, 17, 17, 15}, -- G
  [72] = {17, 17, 17, 31, 17, 17, 17}, -- H
  [73] = {14, 2, 2, 2, 2, 2, 14}, -- I
  [74] = {7, 2, 2, 2, 2, 18, 12}, -- J
  [75] = {17, 18, 20, 24, 20, 18, 17}, -- K
  [76] = {16, 16, 16, 16, 16, 16, 31}, -- L
  [77] = {17, 27, 21, 21, 17, 17, 17}, -- M
  [78] = {17, 25, 21, 19, 17, 17, 17}, -- N
  [79] = {14, 17, 17, 17, 17, 17, 14}, -- O
  [80] = {30, 17, 17, 30, 16, 16, 16}, -- P
  [81] = {14, 17, 17, 17, 21, 18, 13}, -- Q
  [82] = {30, 17, 17, 30, 20, 18, 17}, -- R
  [83] = {15, 16, 16, 14, 1, 1, 30}, -- S
  [84] = {31, 2, 2, 2, 2, 2, 2}, -- T
  [85] = {17, 17, 17, 17, 17, 17, 14}, -- U
  [86] = {17, 17, 17, 17, 10, 10, 4}, -- V
  [87] = {17, 17, 17, 21, 21, 27, 17}, -- W
  [88] = {17, 17, 10, 4, 10, 17, 17}, -- X
  [89] = {17, 17, 10, 4, 4, 4, 4}, -- Y
  [90] = {31, 1, 2, 4, 8, 16, 31}, -- Z
  [91] = {14, 8, 8, 8, 8, 8, 14}, -- [
  [92] = {16, 16, 8, 4, 2, 1, 1}, -- backslash
  [93] = {14, 2, 2, 2, 2, 2, 14}, -- ]
  [94] = {2, 10, 17, 0, 0, 0, 0}, -- ^
  [95] = {0, 0, 0, 0, 0, 0, 31}, -- _
  [96] = {8, 4, 0, 0, 0, 0, 0}, -- `
  [97] = {0, 0, 14, 1, 15, 17, 15}, -- a
  [98] = {16, 16, 30, 17, 17, 17, 30}, -- b
  [99] = {0, 0, 14, 17, 16, 17, 14}, -- c
  [100] = {1, 1, 15, 17, 17, 17, 15}, -- d
  [101] = {0, 0, 14, 17, 31, 16, 14}, -- e
  [102] = {6, 8, 8, 30, 8, 8, 8}, -- f
  [103] = {0, 14, 17, 17, 15, 1, 14}, -- g
  [104] = {16, 16, 30, 17, 17, 17, 17}, -- h
  [105] = {2, 0, 6, 2, 2, 2, 14}, -- i
  [106] = {2, 0, 6, 2, 2, 18, 12}, -- j
  [107] = {16, 16, 18, 20, 24, 20, 18}, -- k
  [108] = {6, 2, 2, 2, 2, 2, 14}, -- l
  [109] = {0, 0, 26, 21, 21, 21, 21}, -- m
  [110] = {0, 0, 30, 17, 17, 17, 17}, -- n
  [111] = {0, 0, 14, 17, 17, 17, 14}, -- o
  [112] = {0, 30, 17, 17, 30, 16, 16}, -- p
  [113] = {0, 15, 17, 17, 15, 1, 1}, -- q
  [114] = {0, 0, 22, 24, 16, 16, 16}, -- r
  [115] = {0, 0, 15, 16, 14, 1, 30}, -- s
  [116] = {8, 8, 30, 8, 8, 9, 6}, -- t
  [117] = {0, 0, 17, 17, 17, 17, 15}, -- u
  [118] = {0, 0, 17, 17, 17, 10, 4}, -- v
  [119] = {0, 0, 17, 17, 21, 21, 10}, -- w
  [120] = {0, 0, 17, 10, 4, 10, 17}, -- x
  [121] = {0, 17, 17, 17, 15, 1, 14}, -- y
  [122] = {0, 0, 31, 2, 4, 8, 31}, -- z
  [123] = {6, 8, 8, 16, 8, 8, 6}, -- {
  [124] = {2, 2, 2, 2, 2, 2, 2}, -- |
  [125] = {12, 2, 2, 1, 2, 2, 12}, -- }
  [126] = {0, 0, 8, 21, 2, 0, 0}, -- ~
}

font.glyphs = glyphs
font.fallback = 63 -- "?"

local fallback_rows = glyphs[63]

-- Return the seven row masks for one character.  Unknown characters and
-- control codes fall back to "?" so text rendering never aborts mid-string.
function font.glyph(ch)
  if type(ch) == "number" then
    local code = math.floor(ch)
    if code >= 32 and code <= 126 then
      return glyphs[code]
    end
    return fallback_rows
  end
  if type(ch) ~= "string" or #ch == 0 then
    return fallback_rows
  end
  local byte = string.byte(ch, 1)
  return glyphs[byte] or fallback_rows
end

font.rows = font.glyph

-- True when the glyph pixel at 1-based column/row is set.
function font.pixel(ch, col, row)
  local rows = font.glyph(ch)
  local mask = rows[row]
  if mask == nil or col < 1 or col > 5 then
    return false
  end
  return math.floor(mask / 2 ^ (5 - col)) % 2 == 1
end

-- Split a row mask into runs of set pixels.  Returns an array of
-- {first_col, last_col} pairs using 1-based columns.
function font.row_runs(mask)
  local runs = {}
  local col = 1
  while col <= 5 do
    if math.floor(mask / 2 ^ (5 - col)) % 2 == 1 then
      local start_col = col
      while col < 5 and math.floor(mask / 2 ^ (5 - (col + 1))) % 2 == 1 do
        col = col + 1
      end
      runs[#runs + 1] = { start_col, col }
    end
    col = col + 1
  end
  return runs
end

-- Split a column of the glyph into vertical runs of set pixels.  Returns an
-- array of {first_row, last_row} pairs using 1-based rows.  Pen text uses
-- these runs to emit as few strokes as possible.
function font.column_runs(ch, col)
  local runs = {}
  local row = 1
  while row <= 7 do
    if font.pixel(ch, col, row) then
      local start_row = row
      while row < 7 and font.pixel(ch, col, row + 1) do
        row = row + 1
      end
      runs[#runs + 1] = { start_row, row }
    end
    row = row + 1
  end
  return runs
end

-- Pixels per glyph pixel for a requested text size.  Sizes below 7 collapse
-- to a scale of 1 so text stays visible.
function font.scale(size)
  size = tonumber(size) or 7
  if size < 7 then
    size = 7
  end
  return size / 7
end

-- Width in stage units of a single-line string at the given size, excluding
-- the blank spacing after the final glyph.
function font.text_width(str, size)
  str = tostring(str or "")
  if #str == 0 then
    return 0
  end
  local scale = font.scale(size)
  return (#str * font.advance - 1) * scale
end

-- Height of one line of text in stage units.
function font.text_height(size)
  return font.height * font.scale(size)
end

-- Number of characters that fit in a width, used by callers laying out text.
function font.fit(str, size, width)
  str = tostring(str or "")
  if width <= 0 then
    return ""
  end
  local scale = font.scale(size)
  local count = math.floor((width / scale + 1) / font.advance)
  if count < 0 then
    count = 0
  elseif count > #str then
    count = #str
  end
  return string.sub(str, 1, count)
end

return font

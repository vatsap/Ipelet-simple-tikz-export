----------------------------------------------------------------------
-- Simple TikZ export ipelet
----------------------------------------------------------------------
--[[
  A standalone, deliberately simple TikZ exporter for Ipe.

  Inspired by and partially based on ipe2tikz by Joseph Rabinoff.
  The implementation has been significantly simplified and reworked.

  This code is distributed under the terms of the GNU General Public License v3.0 or later.
--]]
----------------------------------------------------------------------

local LABEL = "Simple TikZ export"
local INDENT = "  "

-- Ipe executes ipelets in a private Lua environment. Only commonly used
-- globals are imported directly; everything else has to be accessed through
-- _G. Keeping explicit local aliases avoids crashes such as "pcall is nil" or
-- "type is nil" in Ipe even though the same script works in ordinary Lua.
local G = _G or {}
local string = G.string or string
local table = G.table or table
local math = G.math or math
local io = G.io or io
local ipe = G.ipe or ipe
local ipeui = G.ipeui or ipeui
local prefs = G.prefs or prefs
local shortcuts = G.shortcuts or shortcuts

local type = G.type or type
local tostring = G.tostring or tostring
local tonumber = G.tonumber or tonumber
local ipairs = G.ipairs or ipairs
local pairs = G.pairs or pairs
local unpack_table = (table and table.unpack) or G.unpack or unpack

-- Wrapper around pcall/xpcall that only reads them through _G. Some Ipe
-- versions do not import pcall into the ipelet's private environment.
local function protected_call(fn)
  local pc = G.pcall
  if pc then
    return pc(fn)
  end
  local xc = G.xpcall
  if xc then
    return xc(fn, function(err) return err end)
  end
  return true, fn()
end

----------------------------------------------------------------------
-- Small utilities
----------------------------------------------------------------------

local function pack(...)
  return {...}
end

local function round(num, idp)
  idp = idp or 4
  local mult = 10 ^ idp
  if math.abs(num) < 0.5 / mult then
    return 0
  end
  if num >= 0 then
    return math.floor(num * mult + 0.5) / mult
  else
    return math.ceil(num * mult - 0.5) / mult
  end
end

local function sround(num, idp)
  idp = idp or 4
  num = round(tonumber(num) or 0, idp)
  if num == 0 then return "0" end
  local s = string.format("%." .. idp .. "f", num)
  s = s:gsub("0+$", ""):gsub("%.$", "")
  return s
end

local function dim(num, idp)
  return sround(num, idp or 3) .. "bp"
end

local function vec(x, y)
  return ipe.Vector(x, y)
end

local function coord(v, idp)
  return "(" .. sround(v.x, idp or 3) .. ", " .. sround(v.y, idp or 3) .. ")"
end

local function is_number(x)
  if type(x) == "number" then return true end
  if type(x) ~= "string" then return false end
  return tonumber(x) ~= nil
end

local function as_number(x)
  if type(x) == "number" then return x end
  if type(x) == "string" then return tonumber(x) end
  return nil
end

local function trim(s)
  return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function atan2(y, x)
  if math.atan2 then
    return math.atan2(y, x)
  end
  if x > 0 then
    return math.atan(y / x)
  elseif x < 0 and y >= 0 then
    return math.atan(y / x) + math.pi
  elseif x < 0 and y < 0 then
    return math.atan(y / x) - math.pi
  elseif x == 0 and y > 0 then
    return math.pi / 2
  elseif x == 0 and y < 0 then
    return -math.pi / 2
  end
  return 0
end

local function almost(a, b, eps)
  eps = eps or 1e-4
  return math.abs((a or 0) - (b or 0)) <= eps
end

local function is_almost_identity(matrix)
  local a, c, b, d = unpack_table(matrix:coeff())
  return almost(a, 1) and almost(b, 0) and almost(c, 0) and almost(d, 1)
end

local function safe_get(obj, key)
  local ok, value = protected_call(function() return obj:get(key) end)
  if ok then return value end
  return nil
end

local function sheet_find(ctx, kind, name)
  if not ctx or not ctx.sheets then return nil end
  local ok, value
  if name == nil then
    ok, value = protected_call(function() return ctx.sheets:find(kind) end)
  else
    ok, value = protected_call(function() return ctx.sheets:find(kind, name) end)
  end
  if ok then return value end
  return nil
end

local function sanitize_identifier(s)
  s = tostring(s or "")
  s = s:gsub("[^%w]+", " ")
  local out = ""
  for part in s:gmatch("%S+") do
    out = out .. part:sub(1, 1):upper() .. part:sub(2)
  end
  if out == "" then out = "Color" end
  if out:match("^%d") then out = "N" .. out end
  return out
end

local function append_option(options, value)
  if value and value ~= "" then
    table.insert(options, value)
  end
end

local function option_string(options)
  if #options == 0 then return "" end
  return "[" .. table.concat(options, ", ") .. "]"
end

local function bounding_box(model, selected_only)
  local page = model:page()
  local box = ipe.Rect()
  for i, obj, sel, layer in page:objects() do
    if page:visible(model.vno, i) and ((not selected_only) or sel) then
      box:add(page:bbox(i))
    end
  end
  return box
end

----------------------------------------------------------------------
-- Output context
----------------------------------------------------------------------

local function new_context(model, opts)
  opts = opts or {}
  if opts.apply_transforms == nil then
    opts.apply_transforms = true
  end

  return {
    model = model,
    options = opts,
    sheets = model.doc:sheets(),
    parts = {},
    indent = INDENT,
    warnings = {},
    colors = {},
    color_by_key = {},
    color_index = 0,
    uses_svgnames = false,
    rough_svgnames_warning = false,
    rough_svgnames_count = 0,
    rough_svgnames_max_distance = 0,
    uses_tikz_styles = false,
    pen_styles = {},
    pen_style_by_key = {},
  }
end

local function write(ctx, s)
  table.insert(ctx.parts, s)
end

local function writeln(ctx, s)
  table.insert(ctx.parts, s .. "\n")
end

local function warn(ctx, message)
  table.insert(ctx.warnings, message)
end

local function body_text(ctx)
  return table.concat(ctx.parts)
end

----------------------------------------------------------------------
-- Stylesheet values resolved to plain TikZ values
----------------------------------------------------------------------

local fallback_pen_order = {
  "normal",
  "heavier",
  "fat",
  "ultrafat",
}

local fallback_pen = {
  normal = 0.8,
  heavier = 1.2,
  fat = 1.6,
  ultrafat = 2.0,
}

local fallback_symbolsize = {
  tiny = 1.1,
  small = 2,
  normal = 3,
  large = 5,
}

local fallback_opacity = {
  opaque = 1,
  transparent = 0,
  semitransparent = 0.5,
}

local function numeric_style(ctx, kind, value, fallback)
  if value == nil or value == "undefined" then return nil end
  local n = as_number(value)
  if n then return n end

  local found = sheet_find(ctx, kind, value)
  n = as_number(found)
  if n then return n end

  if fallback then
    return fallback[tostring(value)]
  end
  return nil
end

local function pen_width(ctx, value)
  if value == nil or value == "undefined" or value == "normal" then
    return nil
  end
  return numeric_style(ctx, "pen", value, fallback_pen)
end

-- Resolve a pen value even when it is the implicit/default Ipe pen. This is
-- used only by style-based export, where even the normal pen should have an
-- explicit reusable TikZ style.
local function styled_pen_width(ctx, value)
  if value == nil or value == "undefined" then
    value = "normal"
  end
  return numeric_style(ctx, "pen", value, fallback_pen)
end

-- Convert an Ipe style name into a stable, readable TikZ key fragment.  The
-- resulting fragment is deliberately lower-case so users can define the same
-- keys in a shared LaTeX preamble without remembering Ipe's original casing.
local function tikz_style_token(value)
  local s = tostring(value or "")
  local parts = {}
  for part in s:gmatch("[%w]+") do
    table.insert(parts, part:lower())
  end
  if #parts == 0 then return "style" end
  return table.concat(parts, "-")
end

-- Deterministic style names for numeric pens.  A width of 0.4bp becomes
-- "ipe pen w0p4", so a separately maintained LaTeX preamble can define the
-- same style across multiple exported figures.
local function pen_width_token(width)
  local s = sround(width, 4)
  s = s:gsub("%-", "m"):gsub("%.", "p")
  return "w" .. s
end

-- Create or reuse a named TikZ style for an Ipe pen. Symbolic stylesheet names
-- such as "normal" and "thick" remain stable. Numeric pens use deterministic
-- width-based names.
local function pen_style_option(ctx, value)
  if not (ctx.options and ctx.options.use_styles) then return nil end

  local width = styled_pen_width(ctx, value)
  if not width then return nil end

  local raw = tostring(value or "normal")
  if raw == "" or raw == "undefined" then raw = "normal" end
  local key = raw .. ":" .. sround(width, 5)
  if ctx.pen_style_by_key[key] then
    ctx.uses_tikz_styles = true
    return ctx.pen_style_by_key[key]
  end

  local base
  if as_number(raw) then
    base = "ipe pen " .. pen_width_token(width)
  else
    base = "ipe pen " .. tikz_style_token(raw)
  end

  local used = {}
  for _, style in ipairs(ctx.pen_styles) do
    used[style.name] = true
  end

  local name = base
  local suffix = 2
  while used[name] do
    name = base .. "-" .. suffix
    suffix = suffix + 1
  end

  table.insert(ctx.pen_styles, {name = name, width = width})
  ctx.pen_style_by_key[key] = name
  ctx.uses_tikz_styles = true
  return name
end

local function symbol_radius(ctx, value)
  local size = numeric_style(ctx, "symbolsize", value or "normal", fallback_symbolsize)
  size = size or fallback_symbolsize.normal
  return size / 2
end

local function opacity_value(ctx, value)
  if value == nil or value == "undefined" or value == "opaque" then
    return nil
  end
  local n = as_number(value)
  if not n and type(value) == "string" then
    local percent = value:match("^(%d+)%s*%%$")
    if percent then n = tonumber(percent) / 100 end
  end
  if not n then
    n = numeric_style(ctx, "opacity", value, fallback_opacity)
  end
  if not n then return nil end
  if n > 1 then n = n / 100 end
  return math.max(0, math.min(1, n))
end

local function dash_options_from_pdf(dash)
  if not dash or dash == "" then return nil end
  local dashstr, phase = dash:match("%[(.*)%]%s*(%S+)")
  if not dashstr then return nil end

  local parts = {}
  local single = dashstr:match("^%s*(%S+)%s*$")
  if single then
    table.insert(parts, "on " .. dim(single) .. " off " .. dim(single))
  else
    local values = {}
    for n in dashstr:gmatch("%S+") do
      table.insert(values, n)
    end
    local i = 1
    while i < #values do
      table.insert(parts, "on " .. dim(values[i]) .. " off " .. dim(values[i + 1]))
      i = i + 2
    end
  end

  if #parts == 0 then return nil end
  local opt = "dash pattern=" .. table.concat(parts, " ")
  local ph = tonumber(phase or "0") or 0
  if ph ~= 0 then
    opt = opt .. ", dash phase=" .. dim(ph)
  end
  return opt
end

local builtin_colors = {
  black   = {0, 0, 0},
  white   = {1, 1, 1},
  red     = {1, 0, 0},
  green   = {0, 1, 0},
  blue    = {0, 0, 1},
  cyan    = {0, 1, 1},
  magenta = {1, 0, 1},
  yellow  = {1, 1, 0},
  gray    = {0.5, 0.5, 0.5},
}

-- Maximum accepted RGB distance for conversion to a nearest SVG color name.
-- This is intentionally permissive: when enabled, the user wants readable names.
local DEFAULT_SVGNAMES_COLOR_DISTANCE = 0.25

-- Above this distance, the color is still converted, but the exported TikZ
-- code receives a warning comment because the approximation may be rough.
local DEFAULT_SVGNAMES_ROUGH_WARNING_DISTANCE = 0.1
local svg_named_colors = {
  {name = "AliceBlue", r = 0.94, g = 0.972, b = 1},
  {name = "AntiqueWhite", r = 0.98, g = 0.92, b = 0.844},
  {name = "Aqua", r = 0, g = 1, b = 1},
  {name = "Aquamarine", r = 0.498, g = 1, b = 0.83},
  {name = "Azure", r = 0.94, g = 1, b = 1},
  {name = "Beige", r = 0.96, g = 0.96, b = 0.864},
  {name = "Bisque", r = 1, g = 0.894, b = 0.77},
  {name = "Black", r = 0, g = 0, b = 0},
  {name = "BlanchedAlmond", r = 1, g = 0.92, b = 0.804},
  {name = "Blue", r = 0, g = 0, b = 1},
  {name = "BlueViolet", r = 0.54, g = 0.17, b = 0.888},
  {name = "Brown", r = 0.648, g = 0.165, b = 0.165},
  {name = "BurlyWood", r = 0.87, g = 0.72, b = 0.53},
  {name = "CadetBlue", r = 0.372, g = 0.62, b = 0.628},
  {name = "Chartreuse", r = 0.498, g = 1, b = 0},
  {name = "Chocolate", r = 0.824, g = 0.41, b = 0.116},
  {name = "Coral", r = 1, g = 0.498, b = 0.312},
  {name = "CornflowerBlue", r = 0.392, g = 0.585, b = 0.93},
  {name = "Cornsilk", r = 1, g = 0.972, b = 0.864},
  {name = "Crimson", r = 0.864, g = 0.08, b = 0.235},
  {name = "Cyan", r = 0, g = 1, b = 1},
  {name = "DarkBlue", r = 0, g = 0, b = 0.545},
  {name = "DarkCyan", r = 0, g = 0.545, b = 0.545},
  {name = "DarkGoldenrod", r = 0.72, g = 0.525, b = 0.044},
  {name = "DarkGray", r = 0.664, g = 0.664, b = 0.664},
  {name = "DarkGreen", r = 0, g = 0.392, b = 0},
  {name = "DarkGrey", r = 0.664, g = 0.664, b = 0.664},
  {name = "DarkKhaki", r = 0.74, g = 0.716, b = 0.42},
  {name = "DarkMagenta", r = 0.545, g = 0, b = 0.545},
  {name = "DarkOliveGreen", r = 0.332, g = 0.42, b = 0.185},
  {name = "DarkOrange", r = 1, g = 0.55, b = 0},
  {name = "DarkOrchid", r = 0.6, g = 0.196, b = 0.8},
  {name = "DarkRed", r = 0.545, g = 0, b = 0},
  {name = "DarkSalmon", r = 0.912, g = 0.59, b = 0.48},
  {name = "DarkSeaGreen", r = 0.56, g = 0.736, b = 0.56},
  {name = "DarkSlateBlue", r = 0.284, g = 0.24, b = 0.545},
  {name = "DarkSlateGray", r = 0.185, g = 0.31, b = 0.31},
  {name = "DarkSlateGrey", r = 0.185, g = 0.31, b = 0.31},
  {name = "DarkTurquoise", r = 0, g = 0.808, b = 0.82},
  {name = "DarkViolet", r = 0.58, g = 0, b = 0.828},
  {name = "DeepPink", r = 1, g = 0.08, b = 0.576},
  {name = "DeepSkyBlue", r = 0, g = 0.75, b = 1},
  {name = "DimGray", r = 0.41, g = 0.41, b = 0.41},
  {name = "DimGrey", r = 0.41, g = 0.41, b = 0.41},
  {name = "DodgerBlue", r = 0.116, g = 0.565, b = 1},
  {name = "FireBrick", r = 0.698, g = 0.132, b = 0.132},
  {name = "FloralWhite", r = 1, g = 0.98, b = 0.94},
  {name = "ForestGreen", r = 0.132, g = 0.545, b = 0.132},
  {name = "Fuchsia", r = 1, g = 0, b = 1},
  {name = "Gainsboro", r = 0.864, g = 0.864, b = 0.864},
  {name = "GhostWhite", r = 0.972, g = 0.972, b = 1},
  {name = "Gold", r = 1, g = 0.844, b = 0},
  {name = "Goldenrod", r = 0.855, g = 0.648, b = 0.125},
  {name = "Gray", r = 0.5, g = 0.5, b = 0.5},
  {name = "Green", r = 0, g = 0.5, b = 0},
  {name = "GreenYellow", r = 0.68, g = 1, b = 0.185},
  {name = "Grey", r = 0.5, g = 0.5, b = 0.5},
  {name = "Honeydew", r = 0.94, g = 1, b = 0.94},
  {name = "HotPink", r = 1, g = 0.41, b = 0.705},
  {name = "IndianRed", r = 0.804, g = 0.36, b = 0.36},
  {name = "Indigo", r = 0.294, g = 0, b = 0.51},
  {name = "Ivory", r = 1, g = 1, b = 0.94},
  {name = "Khaki", r = 0.94, g = 0.9, b = 0.55},
  {name = "Lavender", r = 0.9, g = 0.9, b = 0.98},
  {name = "LavenderBlush", r = 1, g = 0.94, b = 0.96},
  {name = "LawnGreen", r = 0.488, g = 0.99, b = 0},
  {name = "LemonChiffon", r = 1, g = 0.98, b = 0.804},
  {name = "LightBlue", r = 0.68, g = 0.848, b = 0.9},
  {name = "LightCoral", r = 0.94, g = 0.5, b = 0.5},
  {name = "LightCyan", r = 0.88, g = 1, b = 1},
  {name = "LightGoldenrod", r = 0.933, g = 0.867, b = 0.51},
  {name = "LightGoldenrodYellow", r = 0.98, g = 0.98, b = 0.824},
  {name = "LightGray", r = 0.828, g = 0.828, b = 0.828},
  {name = "LightGreen", r = 0.565, g = 0.932, b = 0.565},
  {name = "LightGrey", r = 0.828, g = 0.828, b = 0.828},
  {name = "LightPink", r = 1, g = 0.712, b = 0.756},
  {name = "LightSalmon", r = 1, g = 0.628, b = 0.48},
  {name = "LightSeaGreen", r = 0.125, g = 0.698, b = 0.668},
  {name = "LightSkyBlue", r = 0.53, g = 0.808, b = 0.98},
  {name = "LightSlateBlue", r = 0.518, g = 0.44, b = 1},
  {name = "LightSlateGray", r = 0.468, g = 0.532, b = 0.6},
  {name = "LightSlateGrey", r = 0.468, g = 0.532, b = 0.6},
  {name = "LightSteelBlue", r = 0.69, g = 0.77, b = 0.87},
  {name = "LightYellow", r = 1, g = 1, b = 0.88},
  {name = "Lime", r = 0, g = 1, b = 0},
  {name = "LimeGreen", r = 0.196, g = 0.804, b = 0.196},
  {name = "Linen", r = 0.98, g = 0.94, b = 0.9},
  {name = "Magenta", r = 1, g = 0, b = 1},
  {name = "Maroon", r = 0.5, g = 0, b = 0},
  {name = "MediumAquamarine", r = 0.4, g = 0.804, b = 0.668},
  {name = "MediumBlue", r = 0, g = 0, b = 0.804},
  {name = "MediumOrchid", r = 0.73, g = 0.332, b = 0.828},
  {name = "MediumPurple", r = 0.576, g = 0.44, b = 0.86},
  {name = "MediumSeaGreen", r = 0.235, g = 0.7, b = 0.444},
  {name = "MediumSlateBlue", r = 0.484, g = 0.408, b = 0.932},
  {name = "MediumSpringGreen", r = 0, g = 0.98, b = 0.604},
  {name = "MediumTurquoise", r = 0.284, g = 0.82, b = 0.8},
  {name = "MediumVioletRed", r = 0.78, g = 0.084, b = 0.52},
  {name = "MidnightBlue", r = 0.098, g = 0.098, b = 0.44},
  {name = "MintCream", r = 0.96, g = 1, b = 0.98},
  {name = "MistyRose", r = 1, g = 0.894, b = 0.884},
  {name = "Moccasin", r = 1, g = 0.894, b = 0.71},
  {name = "NavajoWhite", r = 1, g = 0.87, b = 0.68},
  {name = "Navy", r = 0, g = 0, b = 0.5},
  {name = "NavyBlue", r = 0, g = 0, b = 0.5},
  {name = "OldLace", r = 0.992, g = 0.96, b = 0.9},
  {name = "Olive", r = 0.5, g = 0.5, b = 0},
  {name = "OliveDrab", r = 0.42, g = 0.556, b = 0.136},
  {name = "Orange", r = 1, g = 0.648, b = 0},
  {name = "OrangeRed", r = 1, g = 0.27, b = 0},
  {name = "Orchid", r = 0.855, g = 0.44, b = 0.84},
  {name = "PaleGoldenrod", r = 0.932, g = 0.91, b = 0.668},
  {name = "PaleGreen", r = 0.596, g = 0.985, b = 0.596},
  {name = "PaleTurquoise", r = 0.688, g = 0.932, b = 0.932},
  {name = "PaleVioletRed", r = 0.86, g = 0.44, b = 0.576},
  {name = "PapayaWhip", r = 1, g = 0.936, b = 0.835},
  {name = "PeachPuff", r = 1, g = 0.855, b = 0.725},
  {name = "Peru", r = 0.804, g = 0.52, b = 0.248},
  {name = "Pink", r = 1, g = 0.752, b = 0.796},
  {name = "Plum", r = 0.868, g = 0.628, b = 0.868},
  {name = "PowderBlue", r = 0.69, g = 0.88, b = 0.9},
  {name = "Purple", r = 0.5, g = 0, b = 0.5},
  {name = "Red", r = 1, g = 0, b = 0},
  {name = "RosyBrown", r = 0.736, g = 0.56, b = 0.56},
  {name = "RoyalBlue", r = 0.255, g = 0.41, b = 0.884},
  {name = "SaddleBrown", r = 0.545, g = 0.27, b = 0.075},
  {name = "Salmon", r = 0.98, g = 0.5, b = 0.448},
  {name = "SandyBrown", r = 0.956, g = 0.644, b = 0.376},
  {name = "SeaGreen", r = 0.18, g = 0.545, b = 0.34},
  {name = "Seashell", r = 1, g = 0.96, b = 0.932},
  {name = "Sienna", r = 0.628, g = 0.32, b = 0.176},
  {name = "Silver", r = 0.752, g = 0.752, b = 0.752},
  {name = "SkyBlue", r = 0.53, g = 0.808, b = 0.92},
  {name = "SlateBlue", r = 0.415, g = 0.352, b = 0.804},
  {name = "SlateGray", r = 0.44, g = 0.5, b = 0.565},
  {name = "SlateGrey", r = 0.44, g = 0.5, b = 0.565},
  {name = "Snow", r = 1, g = 0.98, b = 0.98},
  {name = "SpringGreen", r = 0, g = 1, b = 0.498},
  {name = "SteelBlue", r = 0.275, g = 0.51, b = 0.705},
  {name = "Tan", r = 0.824, g = 0.705, b = 0.55},
  {name = "Teal", r = 0, g = 0.5, b = 0.5},
  {name = "Thistle", r = 0.848, g = 0.75, b = 0.848},
  {name = "Tomato", r = 1, g = 0.39, b = 0.28},
  {name = "Turquoise", r = 0.25, g = 0.88, b = 0.815},
  {name = "Violet", r = 0.932, g = 0.51, b = 0.932},
  {name = "VioletRed", r = 0.816, g = 0.125, b = 0.565},
  {name = "Wheat", r = 0.96, g = 0.87, b = 0.7},
  {name = "White", r = 1, g = 1, b = 1},
  {name = "WhiteSmoke", r = 0.96, g = 0.96, b = 0.96},
  {name = "Yellow", r = 1, g = 1, b = 0},
  {name = "YellowGreen", r = 0.604, g = 0.804, b = 0.196},
}

local function squared_rgb_distance(r1, g1, b1, r2, g2, b2)
  local dr = r1 - r2
  local dg = g1 - g2
  local db = b1 - b2
  return dr * dr + dg * dg + db * db
end

local function nearest_svg_color(r, g, b)
  local best_name = nil
  local best_dist = nil
  for _, color in ipairs(svg_named_colors) do
    local d = squared_rgb_distance(r, g, b, color.r, color.g, color.b)
    if not best_dist or d < best_dist then
      best_name = color.name
      best_dist = d
    end
  end
  if not best_name then return nil, nil end
  return best_name, math.sqrt(best_dist)
end

-- Remember when an accepted SVG-name approximation is visibly rough.
-- The warning is emitted later as a LaTeX comment next to the exported picture.
local function remember_rough_svgnames_approximation(ctx, dist)
  local rough_limit = ctx.options.svgnames_rough_warning_distance
    or DEFAULT_SVGNAMES_ROUGH_WARNING_DISTANCE

  if dist and dist > rough_limit then
    ctx.rough_svgnames_warning = true
    ctx.rough_svgnames_count = (ctx.rough_svgnames_count or 0) + 1

    if dist > (ctx.rough_svgnames_max_distance or 0) then
      ctx.rough_svgnames_max_distance = dist
    end
  end
end

local function maybe_svgnames_color(ctx, r, g, b)
  if not (ctx.options and ctx.options.prefer_svgnames) then
    return nil
  end

  local name, dist = nearest_svg_color(r, g, b)
  local limit = ctx.options.svgnames_color_distance or DEFAULT_SVGNAMES_COLOR_DISTANCE
  if name and dist <= limit then
    remember_rough_svgnames_approximation(ctx, dist)

    local lower = name:lower()
    local builtin = builtin_colors[lower]
    if builtin
        and almost(builtin[1], r)
        and almost(builtin[2], g)
        and almost(builtin[3], b) then
      -- Ordinary TikZ already knows these exact lowercase base colors, so using
      -- them keeps the output dependency-light for exact matches.
      return lower
    end
    ctx.uses_svgnames = true
    return name
  end
  return nil
end

local function rgb_key(r, g, b)
  return table.concat({sround(r, 5), sround(g, 5), sround(b, 5)}, ",")
end

local function rgb_from_value(ctx, value)
  if value == nil or value == "undefined" then return nil end

  if type(value) == "table" then
    return value.r, value.g, value.b, nil
  end

  if type(value) == "string" then
    local lower = value:lower()
    local builtin = builtin_colors[lower]
    if builtin then
      return builtin[1], builtin[2], builtin[3], lower
    end

    local found = sheet_find(ctx, "color", value)
    if type(found) == "table" then
      return found.r, found.g, found.b, value
    end

    return nil, nil, nil, value
  end

  return nil
end

local function color_name(ctx, value)
  local r, g, b, preferred = rgb_from_value(ctx, value)

  -- Unknown symbolic color: leave it as-is instead of silently changing it.
  if not r then
    if type(preferred) == "string" and preferred ~= "" then
      warn(ctx, "Color '" .. preferred .. "' was not found in the stylesheet; exported as a raw TikZ color name.")
      return preferred
    end
    return nil
  end

  for name, rgb in pairs(builtin_colors) do
    if almost(r, rgb[1]) and almost(g, rgb[2]) and almost(b, rgb[3]) then
      return name
    end
  end

  local svg_name = maybe_svgnames_color(ctx, r, g, b)
  if svg_name then
    return svg_name
  end

  local key = rgb_key(r, g, b)
  if ctx.color_by_key[key] then
    return ctx.color_by_key[key]
  end

  ctx.color_index = ctx.color_index + 1
  local base = "ipe" .. sanitize_identifier(preferred or ("Color" .. ctx.color_index))
  local name = base
  local used = {}
  for _, def in ipairs(ctx.colors) do
    used[def.name] = true
  end
  local suffix = 2
  while used[name] do
    name = base .. suffix
    suffix = suffix + 1
  end

  table.insert(ctx.colors, {name = name, r = r, g = g, b = b})
  ctx.color_by_key[key] = name
  return name
end

local function color_is_black(ctx, value)
  local r, g, b, raw = rgb_from_value(ctx, value)
  if r then
    return almost(r, 0) and almost(g, 0) and almost(b, 0)
  end
  return raw == "black" or raw == nil
end

local function add_color(ctx, options, key, value)
  local name = color_name(ctx, value)
  if name then
    append_option(options, key .. "=" .. name)
  end
end

local function color_definitions(ctx)
  if #ctx.colors == 0 then return "" end
  local parts = {}
  for _, c in ipairs(ctx.colors) do
    table.insert(parts, string.format(
      "\\definecolor{%s}{rgb}{%s,%s,%s}",
      c.name, sround(c.r, 5), sround(c.g, 5), sround(c.b, 5)))
  end
  return table.concat(parts, "\n") .. "\n"
end

-- Emit reusable TikZ styles used by style-based export. The marker/text-node
-- styles form a small stable public vocabulary. Standard Ipe pen styles are
-- always emitted so one style block can be reused by later exports; ad hoc or
-- custom pen widths are added only when they appear in the current figure.
local function tikz_style_definitions(ctx)
  if not (ctx.options and ctx.options.use_styles and ctx.options.include_style_definitions) then
    return ""
  end

  local entries = {
    "  ipe text node/.style={inner sep=0pt, outer sep=0pt}",
    "  ipe mark/.style={inner sep=0pt, outer sep=0pt}",
    "  ipe mark circle/.style={ipe mark, circle, draw}",
    "  ipe mark disk/.style={ipe mark, circle, draw, fill}",
    "  ipe mark fdisk/.style={ipe mark, circle, draw, fill}",
    "  ipe mark box/.style={ipe mark, rectangle, draw}",
    "  ipe mark square/.style={ipe mark, rectangle, draw, fill}",
    "  ipe mark fsquare/.style={ipe mark, rectangle, draw, fill}",
    "  ipe mark cross/.style={draw}",
  }

  local emitted_pen_styles = {}
  for _, pen_name in ipairs(fallback_pen_order) do
    local style_name = "ipe pen " .. tikz_style_token(pen_name)
    table.insert(entries, string.format("  %s/.style={line width=%s}",
      style_name, dim(fallback_pen[pen_name])))
    emitted_pen_styles[style_name] = true
  end

  for _, style in ipairs(ctx.pen_styles) do
    if not emitted_pen_styles[style.name] then
      table.insert(entries, string.format("  %s/.style={line width=%s}",
        style.name, dim(style.width)))
      emitted_pen_styles[style.name] = true
    end
  end

  for i = 1, #entries - 1 do
    entries[i] = entries[i] .. ","
  end

  return "\\tikzset{\n" .. table.concat(entries, "\n") .. "\n}\n"
end

local function tikz_style_requirement_comment(ctx)
  return ""
end

----------------------------------------------------------------------
-- Matrix handling
----------------------------------------------------------------------

local function normalized_object_matrix(obj)
  local matrix = obj:matrix()
  local typ = obj:type()

  if typ ~= "text" and typ ~= "reference" then
    local trans = safe_get(obj, "transformations")
    if trans == "translations" then
      matrix = ipe.Translation(matrix:translation())
    elseif trans == "rigid" then
      local x, y = unpack_table(matrix:coeff())
      local angle = ipe.Vector(x, y):angle()
      matrix = ipe.Translation(matrix:translation()) * ipe.Rotation(angle)
    end
  end

  return matrix
end

-- This decomposition is used only for transformed text nodes.  Paths are
-- exported with all transformations applied to coordinates.
local function mat_decompose(matrix)
  local a, c, b, d = unpack_table(matrix:coeff())
  local ret = {}

  if is_almost_identity(matrix) then
    ret.type = "identity"
    return ret
  end

  if almost(b, 0) and almost(c, 0) then
    ret.type = "scale"
    if almost(a, d) then
      table.insert(ret, {type = "scale", scale = a})
    else
      table.insert(ret, {type = "xyscale", xscale = a, yscale = d})
    end
    return ret
  end

  local norm1 = math.sqrt(a * a + c * c)
  local norm2 = math.sqrt(b * b + d * d)
  if norm1 > 0 and norm2 > 0 and almost(norm1, 1) and almost(norm2, 1)
      and almost(a, d) and almost(b, -c) then
    ret.type = "rotate"
    table.insert(ret, {type = "rotate", angle = atan2(-b, a) * 180 / math.pi})
    return ret
  end

  if norm1 > 0 and norm2 > 0
      and almost(a / norm1, d / norm2)
      and almost(c / norm1, -b / norm2) then
    ret.type = "scale,rotate"
    if almost(norm1, norm2) then
      table.insert(ret, {type = "scale", scale = norm1})
    else
      table.insert(ret, {type = "xyscale", xscale = norm1, yscale = norm2})
    end
    table.insert(ret, {type = "rotate", angle = atan2(-b / norm2, a / norm1) * 180 / math.pi})
    return ret
  end

  ret.type = "matrix"
  table.insert(ret, {type = "matrix", a = a, b = b, c = c, d = d})
  return ret
end

local function add_text_transform_options(matrix, options)
  local decomposed = mat_decompose(matrix)
  local has_transform = false

  for i = #decomposed, 1, -1 do
    local t = decomposed[i]
    if t.type == "scale" then
      if not almost(t.scale, 1) then
        append_option(options, "scale=" .. sround(t.scale, 4))
        has_transform = true
      end
    elseif t.type == "xyscale" then
      if not almost(t.xscale, 1) then
        append_option(options, "xscale=" .. sround(t.xscale, 4))
        has_transform = true
      end
      if not almost(t.yscale, 1) then
        append_option(options, "yscale=" .. sround(t.yscale, 4))
        has_transform = true
      end
    elseif t.type == "rotate" then
      if not almost(t.angle, 0) then
        append_option(options, "rotate=" .. sround(t.angle, 3))
        has_transform = true
      end
    elseif t.type == "matrix" then
      append_option(options, "cm={" .. sround(t.a, 4) .. "," .. sround(t.c, 4)
        .. "," .. sround(t.b, 4) .. "," .. sround(t.d, 4) .. ",(0,0)}")
      has_transform = true
    end
  end

  if has_transform then
    append_option(options, "transform shape")
  end
end

-- Add a TikZ transform option for an Ipe matrix. This is used only when the
-- user chooses not to bake object transformations into the exported coordinates.
local function add_transform_options(matrix, options, transform_shape)
  local t = matrix:translation()
  if t and (not almost(t.x, 0) or not almost(t.y, 0)) then
    append_option(options, "shift={" .. coord(t) .. "}")
  end

  local decomposed = mat_decompose(matrix)
  local has_linear_transform = false
  for i = #decomposed, 1, -1 do
    local part = decomposed[i]
    if part.type == "scale" then
      if not almost(part.scale, 1) then
        append_option(options, "scale=" .. sround(part.scale, 4))
        has_linear_transform = true
      end
    elseif part.type == "xyscale" then
      if not almost(part.xscale, 1) then
        append_option(options, "xscale=" .. sround(part.xscale, 4))
        has_linear_transform = true
      end
      if not almost(part.yscale, 1) then
        append_option(options, "yscale=" .. sround(part.yscale, 4))
        has_linear_transform = true
      end
    elseif part.type == "rotate" then
      if not almost(part.angle, 0) then
        append_option(options, "rotate=" .. sround(part.angle, 3))
        has_linear_transform = true
      end
    elseif part.type == "matrix" then
      append_option(options, "cm={" .. sround(part.a, 4) .. "," .. sround(part.c, 4)
        .. "," .. sround(part.b, 4) .. "," .. sround(part.d, 4) .. ",(0,0)}")
      has_linear_transform = true
    end
  end

  if transform_shape and has_linear_transform then
    append_option(options, "transform shape")
  end
end

----------------------------------------------------------------------
-- Path construction: all geometric transforms are applied to coordinates
----------------------------------------------------------------------

local function transformed(M, p)
  return M * p
end

local function add_move_if_needed(lines, started, p)
  if not started then
    table.insert(lines, coord(p))
    return true
  end
  return started
end

local function add_bezier(lines, p1, c1, c2, p2, started)
  started = add_move_if_needed(lines, started, p1)
  table.insert(lines, ".. controls " .. coord(c1) .. " and " .. coord(c2) .. " .. " .. coord(p2))
  return started
end

local function unit_point(theta)
  return vec(math.cos(theta), math.sin(theta))
end

local function append_arc_as_beziers(lines, M, arc, started)
  local alpha, beta = arc:angles()
  while beta < alpha do
    beta = beta + 2 * math.pi
  end

  local total = beta - alpha
  if almost(total, 0) then return started end

  local A = M * arc:matrix()
  local n = math.max(1, math.ceil(math.abs(total) / (math.pi / 2)))
  local step = total / n

  for i = 0, n - 1 do
    local t0 = alpha + i * step
    local t1 = t0 + step
    local k = 4 / 3 * math.tan((t1 - t0) / 4)

    local p0 = unit_point(t0)
    local p3 = unit_point(t1)
    local c1 = vec(math.cos(t0) - k * math.sin(t0), math.sin(t0) + k * math.cos(t0))
    local c2 = vec(math.cos(t1) + k * math.sin(t1), math.sin(t1) - k * math.cos(t1))

    started = add_bezier(lines, transformed(A, p0), transformed(A, c1),
      transformed(A, c2), transformed(A, p3), started)
  end

  return started
end

local function append_full_ellipse_as_beziers(lines, M, started)
  local n = 4
  local step = math.pi / 2
  for i = 0, n - 1 do
    local t0 = i * step
    local t1 = t0 + step
    local k = 4 / 3 * math.tan(step / 4)

    local p0 = unit_point(t0)
    local p3 = unit_point(t1)
    local c1 = vec(math.cos(t0) - k * math.sin(t0), math.sin(t0) + k * math.cos(t0))
    local c2 = vec(math.cos(t1) + k * math.sin(t1), math.sin(t1) - k * math.cos(t1))

    started = add_bezier(lines, transformed(M, p0), transformed(M, c1),
      transformed(M, c2), transformed(M, p3), started)
  end
  table.insert(lines, "-- cycle")
  return started
end

local function try_simple_ellipse_line(M)
  local center = transformed(M, vec(0, 0))
  local ex = transformed(M, vec(1, 0)) - center
  local ey = transformed(M, vec(0, 1)) - center

  -- Axis-aligned ellipse or circle.  Rotated ellipses are emitted as Beziers
  -- to avoid transform options.
  if almost(ex.y, 0) and almost(ey.x, 0) then
    local rx = math.abs(ex.x)
    local ry = math.abs(ey.y)
    if almost(rx, ry) then
      return coord(center) .. " circle[radius=" .. dim(rx) .. "]"
    end
    return coord(center) .. " ellipse[x radius=" .. dim(rx) .. ", y radius=" .. dim(ry) .. "]"
  end

  if almost(ex.x, 0) and almost(ey.y, 0) then
    local rx = math.abs(ey.x)
    local ry = math.abs(ex.y)
    if almost(rx, ry) then
      return coord(center) .. " circle[radius=" .. dim(rx) .. "]"
    end
    return coord(center) .. " ellipse[x radius=" .. dim(rx) .. ", y radius=" .. dim(ry) .. "]"
  end

  return nil
end

local function append_curve(lines, subpath, M)
  local started = false

  for i, segment in ipairs(subpath) do
    if segment.type == "segment" then
      local p1 = transformed(M, segment[1])
      local p2 = transformed(M, segment[2])
      started = add_move_if_needed(lines, started, p1)
      table.insert(lines, "-- " .. coord(p2))

    elseif segment.type == "spline" or segment.type == "oldspline" then
      local beziers = ipe.splineToBeziers(segment, false, segment.type == "oldspline")
      for _, bezier in ipairs(beziers) do
        started = add_bezier(lines,
          transformed(M, bezier[1]), transformed(M, bezier[2]),
          transformed(M, bezier[3]), transformed(M, bezier[4]), started)
      end

    elseif segment.type == "arc" then
      started = append_arc_as_beziers(lines, M, segment.arc, started)
    end
  end

  if subpath.closed then
    table.insert(lines, "-- cycle")
  end
end

local function append_closed_spline(lines, subpath, M)
  local started = false
  local beziers = ipe.splineToBeziers(subpath, true)
  for _, bezier in ipairs(beziers) do
    started = add_bezier(lines,
      transformed(M, bezier[1]), transformed(M, bezier[2]),
      transformed(M, bezier[3]), transformed(M, bezier[4]), started)
  end
  table.insert(lines, "-- cycle")
end

local function shape_to_lines(ctx, shape, M)
  local lines = {}

  for _, subpath in ipairs(shape) do
    if subpath.type == "curve" then
      append_curve(lines, subpath, M)

    elseif subpath.type == "ellipse" then
      local EM = M * subpath[1]
      local simple = try_simple_ellipse_line(EM)
      if simple then
        table.insert(lines, simple)
      else
        append_full_ellipse_as_beziers(lines, EM, false)
      end

    elseif subpath.type == "closedspline" then
      append_closed_spline(lines, subpath, M)

    else
      warn(ctx, "Unsupported subpath type '" .. tostring(subpath.type) .. "' was skipped.")
    end
  end

  return lines
end

----------------------------------------------------------------------
-- Object exporters
----------------------------------------------------------------------

local function path_options(ctx, obj, mode)
  local options = {}
  local drawing = mode == "stroked" or mode == "strokedfilled"
  local filling = mode == "filled" or mode == "strokedfilled"

  if drawing then
    local stroke = safe_get(obj, "stroke") or "black"
    if not color_is_black(ctx, stroke) then
      add_color(ctx, options, "draw", stroke)
    end

    local pen = safe_get(obj, "pen")
    local pen_style = pen_style_option(ctx, pen)
    if pen_style then
      append_option(options, pen_style)
    else
      local width = pen_width(ctx, pen)
      if width then
        append_option(options, "line width=" .. dim(width))
      end
    end

    local dash = safe_get(obj, "dashstyle")
    if dash and dash ~= "normal" and dash ~= "undefined" then
      local dashdef = sheet_find(ctx, "dashstyle", dash)
      local dashopt = dash_options_from_pdf(dashdef or dash)
      if dashopt then
        append_option(options, dashopt)
      else
        -- Some styles, e.g. TikZ-native "dashed", are already valid options.
        append_option(options, tostring(dash))
      end
    end

    local linejoin = safe_get(obj, "linejoin")
    if linejoin and linejoin ~= "normal" and linejoin ~= "undefined" then
      append_option(options, "line join=" .. linejoin)
    end

    local cap_map = { round = "round", square = "rect", butt = "butt" }
    local linecap = cap_map[safe_get(obj, "linecap")]
    if linecap then
      append_option(options, "line cap=" .. linecap)
    end

    local farrow = safe_get(obj, "farrow")
    local rarrow = safe_get(obj, "rarrow")
    if farrow and rarrow then
      append_option(options, "<->")
    elseif farrow then
      append_option(options, "->")
    elseif rarrow then
      append_option(options, "<-")
    end
  end

  if filling then
    local fill = safe_get(obj, "fill") or "black"
    if not color_is_black(ctx, fill) then
      add_color(ctx, options, "fill", fill)
    end

    local tiling = safe_get(obj, "tiling")
    if tiling and tiling ~= "normal" and tiling ~= "undefined" then
      warn(ctx, "Tiling/pattern '" .. tostring(tiling) .. "' was ignored in simple export.")
    end

    local fillrule = safe_get(obj, "fillrule")
    if fillrule == "evenodd" then
      append_option(options, "even odd rule")
    end
  end

  local opacity = opacity_value(ctx, safe_get(obj, "opacity"))
  if opacity and opacity < 1 then
    append_option(options, "opacity=" .. sround(opacity, 3))
  end

  return options
end

local function command_for_mode(mode)
  if mode == "stroked" then return "\\draw" end
  if mode == "filled" then return "\\fill" end
  if mode == "strokedfilled" then return "\\filldraw" end
  if mode == "clip" then return "\\clip" end
  return "\\draw"
end

local export_object -- forward declaration

local function export_shape_command(ctx, shape, mode, M, options)
  local lines = shape_to_lines(ctx, shape, M)
  if #lines == 0 then return end

  write(ctx, ctx.indent .. command_for_mode(mode) .. option_string(options or {}))
  for _, line in ipairs(lines) do
    write(ctx, "\n" .. ctx.indent .. INDENT .. line)
  end
  write(ctx, ";\n")
end

local function export_path(ctx, obj, parent_matrix)
  local M = parent_matrix * normalized_object_matrix(obj)
  local mode = safe_get(obj, "pathmode") or "stroked"
  local options = path_options(ctx, obj, mode)

  if ctx.options.apply_transforms then
    export_shape_command(ctx, obj:shape(), mode, M, options)
  else
    add_transform_options(M, options, false)
    export_shape_command(ctx, obj:shape(), mode, ipe.Matrix(), options)
  end
end

local function text_anchor(obj)
  local minipage = safe_get(obj, "minipage")
  local ha = safe_get(obj, "horizontalalignment") or "left"
  local va = safe_get(obj, "verticalalignment") or "baseline"
  if minipage then ha = "left" end

  if ha == "left" then
    if va == "bottom" then return "south west" end
    if va == "baseline" then return "base west" end
    if va == "vcenter" then return "west" end
    if va == "top" then return "north west" end
  elseif ha == "hcenter" then
    if va == "bottom" then return "south" end
    if va == "baseline" then return "base" end
    if va == "vcenter" then return "center" end
    if va == "top" then return "north" end
  elseif ha == "right" then
    if va == "bottom" then return "south east" end
    if va == "baseline" then return "base east" end
    if va == "vcenter" then return "east" end
    if va == "top" then return "north east" end
  end

  return "base west"
end

local function apply_text_style(ctx, obj, text)
  local style_attr = "textstyle"
  local style_name = safe_get(obj, "textstyle")

  if not safe_get(obj, "minipage") then
    local labelstyle = safe_get(obj, "labelstyle")
    if labelstyle then
      style_attr = "labelstyle"
      style_name = labelstyle
    end
  end

  if not style_name then return text end
  local val = sheet_find(ctx, style_attr, style_name)
  if type(val) ~= "string" then return text end

  local before, after = val:match("^(.*)%z(.*)$")
  if before or after then
    return (before or "") .. text .. (after or "")
  end
  return text
end

local function text_font_option(ctx, obj)
  local size = safe_get(obj, "textsize")
  if not size or size == "normal" or size == "undefined" then return nil end

  local n = as_number(size)
  if n then
    return "font=\\fontsize{" .. dim(n) .. "}{" .. dim(n * 1.2) .. "}\\selectfont"
  end

  local found = sheet_find(ctx, "textsize", size)
  if type(found) == "string" and found ~= "" then
    return "font=" .. found
  end

  return nil
end

local function export_text(ctx, obj, parent_matrix)
  local object_matrix = obj:matrix()
  local M = parent_matrix * object_matrix
  local pos = M * obj:position()
  local options
  if ctx.options and ctx.options.use_styles then
    options = {"ipe text node", "anchor=" .. text_anchor(obj)}
    ctx.uses_tikz_styles = true
  else
    options = {"anchor=" .. text_anchor(obj), "inner sep=0pt", "outer sep=0pt"}
  end

  local trans = safe_get(obj, "transformations")
  if trans == "translations" then
    -- no linear transformation
  elseif trans == "rigid" then
    local x, y = unpack_table(M:coeff())
    local angle = ipe.Vector(x, y):angle() * 180 / math.pi
    if not almost(angle, 0) then
      append_option(options, "rotate=" .. sround(angle, 3))
    end
  else
    add_text_transform_options(M, options)
  end

  local font = text_font_option(ctx, obj)
  if font then append_option(options, font) end

  local stroke = safe_get(obj, "stroke") or "black"
  if not color_is_black(ctx, stroke) then
    add_color(ctx, options, "text", stroke)
  end

  local opacity = opacity_value(ctx, safe_get(obj, "opacity"))
  if opacity and opacity < 1 then
    append_option(options, "opacity=" .. sround(opacity, 3))
  end

  if safe_get(obj, "minipage") then
    local width = as_number(safe_get(obj, "width"))
    if width then
      append_option(options, "text width=" .. dim(width))
    end
    local ha = safe_get(obj, "horizontalalignment")
    if ha == "hcenter" then append_option(options, "align=center")
    elseif ha == "right" then append_option(options, "align=right")
    else append_option(options, "align=left") end
  end

  local text = apply_text_style(ctx, obj, obj:text())
  writeln(ctx, ctx.indent .. "\\node" .. option_string(options) .. " at " .. coord(pos) .. " {" .. text .. "};")
end

local function marker_geometry(shape_name)
  if not shape_name then return "circle" end
  if shape_name == "circle" or shape_name == "disk" or shape_name == "fdisk" then
    return "circle"
  end
  if shape_name == "box" or shape_name == "square" or shape_name == "fsquare" then
    return "square"
  end
  if shape_name == "cross" then
    return "cross"
  end
  return "circle"
end

-- Add an explicit draw option, using bare "draw" for black.
local function add_draw_option(ctx, options, color)
  if color_is_black(ctx, color) then
    append_option(options, "draw")
  else
    add_color(ctx, options, "draw", color)
  end
end

-- Add an explicit fill option, using bare "fill" for black.
local function add_fill_option(ctx, options, color)
  if color_is_black(ctx, color) then
    append_option(options, "fill")
  else
    add_color(ctx, options, "fill", color)
  end
end

-- Add opacity options for an Ipe reference marker.
local function marker_opacity_options(ctx, obj, options)
  local opacity = opacity_value(ctx, safe_get(obj, "opacity"))
  if opacity and opacity < 1 then
    append_option(options, "opacity=" .. sround(opacity, 3))
  end
end

-- Build node options for the built-in Ipe marker shapes.
--
-- For the stock symbols we deliberately map the semantic Ipe meaning rather
-- than the low-level pic implementation:
--   disk    = filled circle using the stroke color
--   fdisk   = filled circle using the fill color, outlined in stroke color
--   box     = square outline using the stroke color
--   square  = filled square using the stroke color
--   fsquare = filled square using the fill color, outlined in stroke color
local function marker_style_name(shape_name)
  if shape_name == "circle" then return "ipe mark circle" end
  if shape_name == "fdisk" then return "ipe mark fdisk" end
  if shape_name == "box" then return "ipe mark box" end
  if shape_name == "square" then return "ipe mark square" end
  if shape_name == "fsquare" then return "ipe mark fsquare" end
  return "ipe mark disk"
end

local function add_draw_color_override(ctx, options, color)
  if not color_is_black(ctx, color) then
    add_color(ctx, options, "draw", color)
  end
end

local function add_fill_color_override(ctx, options, color)
  if not color_is_black(ctx, color) then
    add_color(ctx, options, "fill", color)
  end
end

local function marker_node_options(ctx, obj, shape_name, radius)
  local stroke = safe_get(obj, "stroke") or "black"
  local fill = safe_get(obj, "fill") or "black"

  -- In style mode, \tikzset owns the constant shape/default styling. The node
  -- keeps only variable information: marker type, size, colors, opacity, and
  -- possible object transformation options.
  if ctx.options and ctx.options.use_styles then
    local options = {
      marker_style_name(shape_name),
      "minimum size=" .. dim(2 * radius),
    }
    ctx.uses_tikz_styles = true

    if shape_name == "box" or shape_name == "circle" then
      add_draw_color_override(ctx, options, stroke)
    elseif shape_name == "disk" or shape_name == "square" then
      add_draw_color_override(ctx, options, stroke)
      add_fill_color_override(ctx, options, stroke)
    elseif shape_name == "fdisk" or shape_name == "fsquare" then
      add_draw_color_override(ctx, options, stroke)
      add_fill_color_override(ctx, options, fill)
    else
      add_draw_color_override(ctx, options, stroke)
    end

    marker_opacity_options(ctx, obj, options)
    return options
  end

  local options = {
    "inner sep=0pt",
    "outer sep=0pt",
    "minimum size=" .. dim(2 * radius),
  }

  if shape_name == "disk" or shape_name == "fdisk" or shape_name == "circle" then
    append_option(options, "circle")
  else
    append_option(options, "rectangle")
  end

  if shape_name == "box" then
    add_draw_option(ctx, options, stroke)
  elseif shape_name == "disk" or shape_name == "square" then
    add_draw_option(ctx, options, stroke)
    add_fill_option(ctx, options, stroke)
  elseif shape_name == "fdisk" or shape_name == "fsquare" then
    add_draw_option(ctx, options, stroke)
    add_fill_option(ctx, options, fill)
  else
    add_draw_option(ctx, options, stroke)
  end

  marker_opacity_options(ctx, obj, options)
  return options
end

-- Build draw options for the cross marker.
local function marker_cross_options(ctx, obj)
  local options = {}
  if ctx.options and ctx.options.use_styles then
    append_option(options, "ipe mark cross")
    ctx.uses_tikz_styles = true
    add_draw_color_override(ctx, options, safe_get(obj, "stroke") or "black")
  else
    add_draw_option(ctx, options, safe_get(obj, "stroke") or "black")
  end
  marker_opacity_options(ctx, obj, options)
  return options
end

-- Export an Ipe reference object as a simple marker.
--
-- Built-in marker types are exported as plain TikZ nodes when possible.
-- Compared with drawing a literal path, this keeps the output compact and also
-- matches the intended usage of these stock symbols more closely.
local function export_reference(ctx, obj, parent_matrix)
  local M = parent_matrix * obj:matrix()
  local pos

  local markshape = safe_get(obj, "markshape") or "mark/disk(sfx)"
  local shape_name = markshape:match("mark/([^(]+)%(")
  shape_name = shape_name or "disk"

  local r = symbol_radius(ctx, safe_get(obj, "symbolsize"))
  local geom = marker_geometry(shape_name)

  if ctx.options.apply_transforms then
    pos = M * obj:position()
  else
    pos = obj:position()
  end

  if geom == "cross" then
    local options = marker_cross_options(ctx, obj)
    if not ctx.options.apply_transforms then
      add_transform_options(M, options, false)
    end
    local p1 = vec(pos.x - r, pos.y - r)
    local p2 = vec(pos.x + r, pos.y + r)
    local p3 = vec(pos.x - r, pos.y + r)
    local p4 = vec(pos.x + r, pos.y - r)
    writeln(ctx, ctx.indent .. "\\draw" .. option_string(options)
      .. " " .. coord(p1) .. " -- " .. coord(p2)
      .. " " .. coord(p3) .. " -- " .. coord(p4) .. ";")
    return
  end

  local options = marker_node_options(ctx, obj, shape_name, r)
  if not ctx.options.apply_transforms then
    add_transform_options(M, options, false)
  end
  writeln(ctx, ctx.indent .. "\\node" .. option_string(options)
    .. " at " .. coord(pos) .. " {};")
end

local function export_group(ctx, obj, parent_matrix)
  local M = parent_matrix * normalized_object_matrix(obj)
  local clip = obj:clip()

  if ctx.options.apply_transforms then
    if clip then
      writeln(ctx, ctx.indent .. "\\begin{scope}")
      local old_indent = ctx.indent
      ctx.indent = ctx.indent .. INDENT
      export_shape_command(ctx, clip, "clip", M, {})
      for _, element in ipairs(obj:elements()) do
        export_object(ctx, element, M)
      end
      ctx.indent = old_indent
      writeln(ctx, ctx.indent .. "\\end{scope}")
    else
      for _, element in ipairs(obj:elements()) do
        export_object(ctx, element, M)
      end
    end
  else
    if clip then
      writeln(ctx, ctx.indent .. "\\begin{scope}")
      local old_indent = ctx.indent
      ctx.indent = ctx.indent .. INDENT
      local clip_options = {}
      add_transform_options(M, clip_options, false)
      export_shape_command(ctx, clip, "clip", ipe.Matrix(), clip_options)
      for _, element in ipairs(obj:elements()) do
        export_object(ctx, element, M)
      end
      ctx.indent = old_indent
      writeln(ctx, ctx.indent .. "\\end{scope}")
    else
      for _, element in ipairs(obj:elements()) do
        export_object(ctx, element, M)
      end
    end
  end
end

export_object = function(ctx, obj, parent_matrix)
  local typ = obj:type()
  if typ == "path" then
    export_path(ctx, obj, parent_matrix)
  elseif typ == "text" then
    export_text(ctx, obj, parent_matrix)
  elseif typ == "reference" then
    export_reference(ctx, obj, parent_matrix)
  elseif typ == "group" then
    export_group(ctx, obj, parent_matrix)
  else
    warn(ctx, "Unsupported Ipe object type '" .. tostring(typ) .. "' was skipped.")
  end
end

----------------------------------------------------------------------
-- TikZ document assembly
----------------------------------------------------------------------

local function selected_count(model)
  local n = 0
  for _, _, sel in model:page():objects() do
    if sel then n = n + 1 end
  end
  return n
end

local function choose_origin(model, selected_only)
  if model.snap and model.snap.with_axes then
    return model.snap.origin
  end
  if selected_only then
    local box = bounding_box(model, true)
    local ok_empty, empty = protected_call(function() return box:isEmpty() end)
    if not (ok_empty and empty) then
      local ok_bl, bl = protected_call(function() return box:bottomLeft() end)
      if ok_bl and bl then return bl end
    end
  end
  return ipe.Vector(0, 0)
end

local function export_body(model, selected_only, opts)
  local ctx = new_context(model, opts)
  local page = model:page()
  local origin = choose_origin(model, selected_only)
  local base_matrix = ipe.Translation(-origin)

  for i, obj, sel, layer in page:objects() do
    if page:visible(model.vno, i) and ((not selected_only) or sel) then
      export_object(ctx, obj, base_matrix)
    end
  end

  return ctx, origin
end

local function warning_comments(ctx)
  local parts = {}

  if ctx.rough_svgnames_warning then
    local maxdist = sround(ctx.rough_svgnames_max_distance or 0, 3)
    table.insert(parts,
      "% Simple TikZ export warning: some colors were approximated roughly by nearest xcolor svgnames (max RGB distance "
      .. maxdist .. ").")
  end

  for _, w in ipairs(ctx.warnings) do
    table.insert(parts, "% Simple TikZ export: " .. w)
  end

  if #parts == 0 then return "" end
  return table.concat(parts, "\n") .. "\n"
end

local function tikz_picture(ctx)
  local parts = {}
  table.insert(parts, "\\begin{tikzpicture}[x=1bp, y=1bp]\n")
  table.insert(parts, body_text(ctx))
  table.insert(parts, "\\end{tikzpicture}\n")
  return table.concat(parts)
end

local function build_export(model, opts)
  opts = opts or {}
  if opts.apply_transforms == nil then
    opts.apply_transforms = true
  end

  local ctx, origin = export_body(model, opts.selected_only, opts)
  local defs = color_definitions(ctx)
  local style_defs = tikz_style_definitions(ctx)
  local comments = warning_comments(ctx)
  local package_comment = ""
  if ctx.uses_svgnames then
    package_comment = "% Required before TikZ for SVG color names: \\usepackage[svgnames]{xcolor}\n"
  end
  local style_comment = tikz_style_requirement_comment(ctx)

  local picture = tikz_picture(ctx)
  local wrapped_picture = picture
  if opts.figure then
    wrapped_picture = "\\begin{figure}[ht]\n\\centering\n" .. picture .. "\\end{figure}\n"
  end

  local preamble = (ctx.uses_svgnames and "\\usepackage[svgnames]{xcolor}\n" or "")
    .. "\\usepackage{tikz}\n" .. defs .. style_defs
  local text = package_comment .. style_comment .. comments .. defs .. style_defs .. wrapped_picture

  if opts.standalone then
    local sheets = model.doc:sheets()
    local layout = sheet_find({sheets = sheets}, "layout")
    local geometry = ""
    if layout and layout.papersize then
      geometry = string.format("\\usepackage[papersize={%sbp,%sbp},scale=1,margin=0pt]{geometry}\n",
        sround(layout.papersize.x), sround(layout.papersize.y))
    end
    text = "\\documentclass{article}\n"
      .. (ctx.uses_svgnames and "\\usepackage[svgnames]{xcolor}\n" or "")
      .. "\\usepackage{tikz}\n"
      .. geometry
      .. defs
      .. style_defs
      .. "\\begin{document}\n\\thispagestyle{empty}\n\\noindent\n"
      .. style_comment
      .. comments
      .. wrapped_picture
      .. "\\end{document}\n"
    preamble = ""
  end

  return text, preamble, origin, ctx
end

----------------------------------------------------------------------
-- Ipe UI helpers
----------------------------------------------------------------------

if shortcuts then
  shortcuts.ipelet_1_simple_tikz_export = "Ctrl+Shift+E"
end

local simple_params = {
  filename = nil,
  selected_only = false,
  standalone = false,
  figure = true,
  apply_transforms = true,
  prefer_svgnames = true,
  use_styles = false,
  include_style_definitions = true,
}

local function default_filename(model)
  local current = simple_params.filename or model.file_name or "Untitled.tex"
  local dir = current and current:match(prefs.dir_pattern) or prefs.save_as_directory
  if not dir then dir = prefs.save_as_directory end

  local base = current and current:match(prefs.basename_pattern) or current
  if not base or base == "" then base = "Untitled.tex" end
  base = base:match("(.*)%.[^.]+$") or base
  return dir, base .. "-simple-tikz.tex"
end

local function run_file_dialog(model)
  local d = ipeui.Dialog(model.ui:win(), "Simple TikZ Export")
  local sel_count = selected_count(model)
  local dir, name = default_filename(model)
  local curname = dir .. prefs.fsep .. name

  local function extract_dir()
    return curname:match(prefs.dir_pattern) or prefs.save_as_directory
  end

  local function extract_name()
    return curname:match(prefs.basename_pattern) or curname
  end

  local function filedialog()
    local chosen = ipeui.fileDialog(model.ui:win(), "save", "Simple TikZ Output File",
      {"TeX (*.tex)", "*.tex"}, extract_dir(), extract_name(), 1)
    if chosen then
      curname = chosen
      d:set("filename", extract_name())
    end
  end

  d:add("selected_only", "checkbox",
    {label = "Export selected objects only" .. (sel_count == 0 and " (nothing selected)" or "")},
    1, 1, 1, 3)
  d:set("selected_only", simple_params.selected_only and sel_count > 0)
  d:setEnabled("selected_only", sel_count > 0)

  d:add("standalone", "checkbox", {label = "Standalone LaTeX document"}, 2, 1, 1, 3)
  d:set("standalone", simple_params.standalone)

  d:add("figure", "checkbox", {label = "Wrap in figure environment"}, 3, 1, 1, 3)
  d:set("figure", simple_params.figure)

  d:add("apply_transforms", "checkbox", {label = "Apply object transformations to coordinates"}, 4, 1, 1, 3)
  d:set("apply_transforms", simple_params.apply_transforms)

  d:add("prefer_svgnames", "checkbox", {label = "Convert colors to nearest xcolor svgnames"}, 5, 1, 1, 3)
  d:set("prefer_svgnames", simple_params.prefer_svgnames)

  local function update_style_controls(dialog)
    local dlg = dialog or d
    protected_call(function()
      dlg:setEnabled("include_style_definitions", dlg:get("use_styles"))
    end)
  end

  d:add("use_styles", "checkbox",
    {label = "Use TikZ styles for nodes and line widths", action = update_style_controls},
    6, 1, 1, 3)
  d:set("use_styles", simple_params.use_styles)

  d:add("include_style_definitions", "checkbox",
    {label = "Include style definitions in exported file"},
    7, 1, 1, 3)
  d:set("include_style_definitions", simple_params.include_style_definitions)
  d:setEnabled("include_style_definitions", simple_params.use_styles)

  d:add("label_filename", "label", {label = "Output file"}, 8, 1)
  d:add("filename", "input", {}, 8, 2)
  d:set("filename", extract_name())
  d:setEnabled("filename", false)
  d:add("choose", "button", {label = "C&hoose", action = filedialog}, 8, 3)

  d:addButton("ok", "&Ok", "accept")
  d:addButton("cancel", "&Cancel", "reject")

  if not d:execute() then return nil end

  simple_params.selected_only = d:get("selected_only") and sel_count > 0
  simple_params.standalone = d:get("standalone")
  simple_params.figure = d:get("figure")
  simple_params.apply_transforms = d:get("apply_transforms")
  simple_params.prefer_svgnames = d:get("prefer_svgnames")
  simple_params.use_styles = d:get("use_styles")
  simple_params.include_style_definitions = d:get("include_style_definitions")
  simple_params.filename = curname

  return {
    filename = curname,
    selected_only = simple_params.selected_only,
    standalone = simple_params.standalone,
    figure = simple_params.figure,
    apply_transforms = simple_params.apply_transforms,
    prefer_svgnames = simple_params.prefer_svgnames,
    use_styles = simple_params.use_styles,
    include_style_definitions = simple_params.include_style_definitions,
  }
end

-- Open output files through Ipe's file wrapper when available. This follows
-- Ipe's ipelet environment more closely than relying only on io.open.
local function open_output_file(filename)
  if ipe and ipe.openFile then
    return ipe.openFile(filename, "w")
  end
  if io and io.open then
    return io.open(filename, "w")
  end
  return nil, "No file-opening function is available in this Ipe environment."
end

local function run(model)
  local opts = run_file_dialog(model)
  if not opts then return end

  local text = build_export(model, opts)
  local file, err = open_output_file(opts.filename)
  if not file then
    ipeui.messageBox(model.ui:win(), "warning", "Simple TikZ export error",
      "Cannot open " .. tostring(opts.filename) .. "\n" .. tostring(err), "ok")
    return
  end
  file:write(text)
  file:close()
end

label = LABEL
about = "Export plain, dependency-light TikZ code from Ipe."
methods = {
  {label = "Export to File", run = run},
}

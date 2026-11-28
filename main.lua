-- Env sensor: reads an SHT3x (ENV III unit) on Port A every 2 s. Two dials
-- (temperature, humidity) ease to each new reading, a comfort label, and a
-- chart of the readings so far; the log is on the left.
-- On the device that's the real Port A bus; the simulator has a mock at 0x44.
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local timer = require "tb.timer"
local kv    = require "tb.kv"

local floor, min, max, abs = math.floor, math.min, math.max, math.abs

local s = ui.state{ log = {}, status = "Starting..." }
local readings = 0
local MAX_HIST = 180                         -- 6 min at one reading every 2 s
local temps, hums = {}, {}
local shown_t, shown_h = nil, nil            -- what the dials show (eased)
local cur_t, cur_h = nil, nil                -- the last reading
local T_LO, T_HI = -10, 50
local view

local function show(list, i, item)
  s.status = item and ("Reading " .. i .. ": " .. item) or ""
end

local sht = i2c.open("porta", 0x44)

local function comfort(t, h)
  if not t then return "", "dim" end
  if t < 16 then return "Cold", "accent" end
  if t > 28 then return "Hot", "err" end
  if h < 30 then return "Dry", "warn" end
  if h > 65 then return "Humid", "warn" end
  if t > 25 then return "Warm", "warn" end
  return "Comfortable", "ok"
end

local function temp_col(t)
  if t < 10 then return "#4cc2ff" elseif t < 18 then return "#5ce1e6" elseif t < 26 then return "#7ee081"
  elseif t < 32 then return "#ffb547" end
  return "#ff6b6b"
end

-- A 270° dial: a track in zones, the value arc, a knob at its end.
local function dial(c, cx, cy, r, frac, col, zones, big, unit, label)
  local a0, sweep = 135, 270
  local wdt = max(8, r // 7)
  for _, z in ipairs(zones) do
    c:alpha(0.22):arc(cx, cy, r, a0 + sweep * z[1], a0 + sweep * z[2], z[3], wdt)
  end
  c:alpha(1)
  if frac then
    frac = max(0, min(1, frac))
    if frac > 0.004 then c:arc(cx, cy, r, a0, a0 + sweep * frac, col, wdt, true) end
    local a = math.rad(a0 + sweep * frac)
    local kx, ky = cx + r * math.cos(a), cy + r * math.sin(a)
    c:fill_circle(kx, ky, wdt * 0.9, "text")
    c:fill_circle(kx, ky, wdt * 0.5, col)
  end
  local font = r >= 120 and "big" or "title"
  c:text(cx, cy - 4, big, frac and "text" or "dim", font, "cm")
  c:text(cx, cy + (r >= 120 and 42 or 26), unit, "dim", "small", "ct")
  c:text(cx, cy + r * 0.78, label, "dim", "body", "ct")
end

local T_ZONES = { { 0, 0.33, "#4cc2ff" }, { 0.33, 0.6, "#7ee081" }, { 0.6, 0.75, "#ffb547" }, { 0.75, 1, "#ff6b6b" } }
local H_ZONES = { { 0, 0.3, "#ffb547" }, { 0.3, 0.65, "#7ee081" }, { 0.65, 1, "#4cc2ff" } }

local function chart(c, x, y, w, h)
  c:fill_rect(x, y, w, h, "surface", 12)
  local L, R, T, B = x + 60, x + w - 64, y + 56, y + h - 24
  c:text(x + 16, y + 10, "Temperature", "#ffb547", "small")
  c:text(14, -2, "Humidity", "#4cc2ff", "small", "+lb")
  local n = #temps
  c:text(x + w - 16, y + 10, n > 0 and string.format("last %d min", max(1, (n * 2 + 59) // 60)) or "", "dim",
         "small", "rt")
  if n < 2 then
    c:text(x + w / 2, (T + B) / 2, "The chart starts with the second reading", "dim", "small", "cm")
    return
  end
  local tlo, thi = math.huge, -math.huge
  for i = 1, n do tlo, thi = min(tlo, temps[i]), max(thi, temps[i]) end
  tlo, thi = floor(tlo - 1), math.ceil(thi + 1)
  if (thi - tlo) % 2 == 1 then thi = thi + 1 end        -- a whole number in the middle too
  for k = 0, 2 do
    local yy = B - (B - T) * k / 2
    c:line(L, yy, R, yy, "border", 1, true)
    c:text(L - 8, yy, string.format("%.0f°", tlo + (thi - tlo) * k / 2), "#ffb547", "small", "rm")
    c:text(R + 8, yy, string.format("%d%%", 50 * k), "#4cc2ff", "small", "lm")
  end
  local pt, ph = {}, {}
  local span = max(n, 30) - 1                -- fills the width from 30 readings (1 min) on
  for i = 1, n do
    local xx = L + (R - L) * (i - 1 + span - (n - 1)) / span
    pt[#pt + 1], pt[#pt + 2] = xx, B - (B - T) * (temps[i] - tlo) / (thi - tlo)
    ph[#ph + 1], ph[#ph + 2] = xx, B - (B - T) * hums[i] / 100
  end
  c:poly(ph, "#4cc2ff", 3)
  c:poly(pt, "#ffb547", 3)
end

local function draw(c, w, h)
  c:clear("bg")
  local wide = w > 600
  local top = wide and h * 0.58 or h * 0.62
  local r = max(40, min(wide and w / 4 - 30 or w / 4 - 12, top / 2 - 24))
  local cy = 12 + r + 6
  local tcol = shown_t and temp_col(shown_t) or "dim"
  dial(c, w * 0.25, cy, r, shown_t and (shown_t - T_LO) / (T_HI - T_LO), tcol, T_ZONES,
       shown_t and string.format("%.1f", shown_t) or "--", "°C", "Temperature")
  dial(c, w * 0.75, cy, r, shown_h and shown_h / 100, "#4cc2ff", H_ZONES,
       shown_h and string.format("%.0f", shown_h) or "--", "% RH", "Humidity")
  local word, col = comfort(cur_t, cur_h)
  if word ~= "" and w > 640 then
    c:fill_rect(w / 2 - 90, cy + r * 0.78 - 4, 180, 40, "surface", 20)
    c:text(w / 2, cy + r * 0.78 + 16, word, col, "body", "cm")
  end
  local gy = cy + r + 24
  if h - gy > 120 then chart(c, 8, gy, w - 16, h - gy - 8) end
end

local function ease_to_reading()
  if view:animating() then return end
  view:animate(function(c, dt)
    local k = min(1, dt * 7)
    shown_t = shown_t and shown_t + (cur_t - shown_t) * k or cur_t
    shown_h = shown_h and shown_h + (cur_h - shown_h) * k or cur_h
    if abs(shown_t - cur_t) < 0.02 and abs(shown_h - cur_h) < 0.1 then
      shown_t, shown_h = cur_t, cur_h
      return false
    end
  end)
end

local function refresh()
  -- Single shot, no clock stretching: the result is ready ~15 ms later.
  local ok, err = sht:write({0x24, 0x00})
  local raw
  if ok then
    timer.sleep(20)
    raw, err = sht:read(6)
  end
  if not raw then
    s.status = "No sensor on Port A (" .. err .. "): plug an SHT3x unit into the Grove port"
    return
  end
  local t  = -45 + 175 * ((raw[1] << 8 | raw[2]) / 65535)
  local rh = 100 * ((raw[4] << 8 | raw[5]) / 65535)
  readings = readings + 1
  cur_t, cur_h = t, rh
  temps[#temps + 1], hums[#hums + 1] = t, rh
  if #temps > MAX_HIST then table.remove(temps, 1); table.remove(hums, 1) end
  local log = s.log
  table.insert(log, 1, string.format("%s  %.2f °C\t%.0f%%", os.date("%H:%M:%S"), t, rh))
  if #log > 200 then table.remove(log) end
  s.log = log
  s.status = string.format("%d readings, last at %s", readings, os.date("%H:%M:%S"))
  kv.set("last_temp", t)
  view:redraw()
  ease_to_reading()
end

local win = ui.window{
  title = "Env sensor",
  ui.split{ ratio = 0.3,
    ui.list{ items = s.bind.log, on_select = show },
    ui.column{ grow = 1,
      ui.canvas{ id = "view", grow = 1, on_draw = draw },
      ui.row{
        ui.button{ "Refresh", key = "r", on_press = refresh },
        ui.text{ s.bind.status, style = "small", wrap = true, grow = 1 },
      },
    },
  },
}
view = win:find("view")

local last = kv.get("last_temp")
if last then s.status = string.format("Last run ended at %.1f °C", last) end

win:command{ id = "clear", title = "Clear log", keys = "Ctrl+K", fn = function()
  s.log = {}
  temps, hums = {}, {}
  view:redraw()
  ui.toast("Log cleared")
end }

function on_command(id)
  if id == "refresh" then refresh() end
end

refresh()
timer.every(2000, refresh)

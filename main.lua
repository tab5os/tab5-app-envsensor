-- Env sensor (v2): SHT3x on Port A (0x44 or 0x45) with eased dials, °C/°F
-- toggle, dew point, min/max/avg stats, configurable poll interval, pause,
-- CSV export, and self-check.
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local fs    = require "tb.fs"
local timer = require "tb.timer"
local kv    = require "tb.kv"

local floor, min, max, abs, log = math.floor, math.min, math.max, math.abs, math.log

local s = ui.state{ log = {}, status = "Starting...", stats = "" }
local readings = 0
local MAX_HIST = 180
local temps, hums = {}, {}
local shown_t, shown_h = nil, nil
local cur_t, cur_h = nil, nil
local min_t, max_t, sum_t = nil, nil, 0
local T_LO, T_HI = -10, 50
local view

local use_f = kv.get("fahrenheit", false)
local addr  = kv.get("addr", 0x44)
local INTERVALS = { 2, 5, 15, 60 }
local poll_s = kv.get("poll_s", 2)
local paused = false
local poll_tmr

local function fmt_t(c)
  return use_f and (c * 9 / 5 + 32) or c
end
local function unit_t() return use_f and "°F" or "°C" end

local function dew_point(t, rh)
  if not t or not rh or rh <= 0 then return nil end
  local a, b = 17.27, 237.7
  local alpha = (a * t) / (b + t) + log(rh / 100)
  return (b * alpha) / (a - alpha)
end

local function show(list, i, item)
  s.status = item and ("Reading " .. i .. ": " .. item) or ""
end

local sht = i2c.open("porta", addr)

local function reopen_sensor(new_addr)
  if sht then pcall(function() sht:close() end); sht = nil end
  addr = new_addr
  kv.set("addr", addr)
  local ok, dev = pcall(i2c.open, "porta", addr)
  if ok then sht = dev end
  s.status = string.format("Switched to SHT3x at 0x%02x", addr)
end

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
  c:text(x + 16, y + 10, "Temperature (" .. unit_t() .. ")", "#ffb547", "small")
  c:text(14, -2, "Humidity", "#4cc2ff", "small", "+lb")
  local n = #temps
  c:text(x + w - 16, y + 10, n > 0 and string.format("last %d min (%ds)", max(1, (n * poll_s + 59) // 60), poll_s) or "",
         "dim", "small", "rt")
  if n < 2 then
    c:text(x + w / 2, (T + B) / 2, "The chart starts with the second reading", "dim", "small", "cm")
    return
  end
  local tlo, thi = math.huge, -math.huge
  for i = 1, n do
    local tv = fmt_t(temps[i])
    tlo, thi = min(tlo, tv), max(thi, tv)
  end
  tlo, thi = floor(tlo - 1), math.ceil(thi + 1)
  if (thi - tlo) % 2 == 1 then thi = thi + 1 end
  for k = 0, 2 do
    local yy = B - (B - T) * k / 2
    c:line(L, yy, R, yy, "border", 1, true)
    c:text(L - 8, yy, string.format("%.0f°", tlo + (thi - tlo) * k / 2), "#ffb547", "small", "rm")
    c:text(R + 8, yy, string.format("%d%%", 50 * k), "#4cc2ff", "small", "lm")
  end
  local pt, ph = {}, {}
  local span = max(n, 30) - 1
  for i = 1, n do
    local xx = L + (R - L) * (i - 1 + span - (n - 1)) / span
    pt[#pt + 1], pt[#pt + 2] = xx, B - (B - T) * (fmt_t(temps[i]) - tlo) / (thi - tlo)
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
       shown_t and string.format("%.1f", fmt_t(shown_t)) or "--", unit_t(), "Temperature")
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

local function update_stats()
  if readings == 0 or not cur_t then s.stats = string.format("0x%02x · %ds", addr, poll_s); return end
  local dp = dew_point(cur_t, cur_h)
  s.stats = string.format("Min %.1f · Max %.1f · Avg %.1f %s · Dew %.1f %s · 0x%02x · %ds%s",
    fmt_t(min_t), fmt_t(max_t), fmt_t(sum_t / readings), unit_t(),
    dp and fmt_t(dp) or 0, unit_t(), addr, poll_s, paused and " (paused)" or "")
end

local function refresh()
  if not sht then return end
  local ok, err = sht:write({0x24, 0x00})
  local raw
  if ok then
    timer.sleep(20)
    raw, err = sht:read(6)
  end
  if not raw then
    s.status = string.format("No sensor at 0x%02x (%s): plug an SHT3x into Port A", addr, tostring(err))
    return
  end
  local t  = -45 + 175 * ((raw[1] << 8 | raw[2]) / 65535)
  local rh = 100 * ((raw[4] << 8 | raw[5]) / 65535)
  readings = readings + 1
  cur_t, cur_h = t, rh
  min_t = min_t and min(min_t, t) or t
  max_t = max_t and max(max_t, t) or t
  sum_t = sum_t + t
  temps[#temps + 1], hums[#hums + 1] = t, rh
  if #temps > MAX_HIST then table.remove(temps, 1); table.remove(hums, 1) end
  local log_list = s.log
  table.insert(log_list, 1, string.format("%s  %.2f %s\t%.0f%%", os.date("%H:%M:%S"), fmt_t(t), unit_t(), rh))
  if #log_list > 200 then table.remove(log_list) end
  s.log = log_list
  s.status = string.format("%d readings, last at %s", readings, os.date("%H:%M:%S"))
  update_stats()
  kv.set("last_temp", t)
  view:redraw()
  ease_to_reading()
end

local function restart_timer()
  if poll_tmr then timer.cancel(poll_tmr); poll_tmr = nil end
  if not paused then poll_tmr = timer.every(poll_s * 1000, refresh) end
end

local function export_csv()
  local lines = { "index,temp_c,rh_pct" }
  for i = 1, #temps do lines[#lines + 1] = string.format("%d,%.2f,%.1f", i, temps[i], hums[i]) end
  local path = "data:/env-" .. os.date("%Y%m%d-%H%M%S") .. ".csv"
  local ok, err = fs.write(path, table.concat(lines, "\n") .. "\n")
  ui.toast(ok and ("Exported " .. #temps .. " readings to " .. path) or ("Export failed: " .. tostring(err)), 2000)
end

local win = ui.window{
  title = "Env sensor",
  ui.split{ ratio = 0.3,
    ui.list{ items = s.bind.log, on_select = show },
    ui.column{ grow = 1,
      ui.canvas{ id = "view", grow = 1, on_draw = draw },
      ui.text{ s.bind.stats, style = "small" },
      ui.row{
        ui.button{ "Refresh", key = "r", on_press = refresh },
        ui.button{ "°C/°F", key = "u", on_press = function()
          use_f = not use_f; kv.set("fahrenheit", use_f); update_stats(); view:redraw()
        end },
        ui.button{ "Interval", key = "i", on_press = function()
          for k, v in ipairs(INTERVALS) do if v == poll_s then poll_s = INTERVALS[k % #INTERVALS + 1]; break end end
          kv.set("poll_s", poll_s); restart_timer(); update_stats(); view:redraw()
        end },
        ui.button{ "Pause", key = "Space", on_press = function()
          paused = not paused; restart_timer(); update_stats()
        end },
        ui.button{ "Addr", key = "a", on_press = function()
          reopen_sensor(addr == 0x44 and 0x45 or 0x44); update_stats(); refresh()
        end },
        ui.button{ "CSV", key = "e", on_press = export_csv },
      },
      ui.text{ s.bind.status, style = "small", wrap = true },
    },
  },
}
view = win:find("view")

local last = kv.get("last_temp")
if last then s.status = string.format("Last run ended at %.1f %s", fmt_t(last), unit_t()) end

win:command{ id = "clear", title = "Clear log & stats", keys = "Ctrl+K", fn = function()
  s.log = {}
  temps, hums = {}, {}
  readings, min_t, max_t, sum_t = 0, nil, nil, 0
  update_stats()
  view:redraw()
  ui.toast("Log cleared")
end }

local function selfcheck()
  local sc = require("tb.selfcheck").new()
  sc:check("i2c_open", sht ~= nil, string.format("porta 0x%02x", addr))
  refresh()
  if cur_t then
    sc:check("reading", cur_t > -40 and cur_t < 85 and cur_h >= 0 and cur_h <= 100,
             string.format("%.2f °C, %.1f%% RH", cur_t, cur_h))
  else
    sc:skip("reading", "no SHT3x on Port A")
  end
  local w, h = view:size()
  sc:check("canvas", w >= 0 and h >= 0, string.format("%dx%d", w, h))
  return sc:done()
end

function on_command(id)
  if id == "refresh" then refresh()
  elseif id == "selfcheck" then selfcheck() end
end

update_stats()
refresh()
restart_timer()

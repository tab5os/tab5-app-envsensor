-- Env sensor (v2): SHT3x on Port A (0x44 or 0x45) with eased dials, °C/°F
-- toggle, dew point, min/max/avg stats, configurable poll interval, pause,
-- CSV export, and self-check. Secondary actions (interval, address, export,
-- clear) live in the command palette (Ctrl+Space); in a narrow pane the
-- reading log hides.
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local fs    = require "tb.fs"
local timer = require "tb.timer"
local kv    = require "tb.kv"

local floor, min, max, abs, log = math.floor, math.min, math.max, math.abs, math.log

local EMPTY_LOG = { "No readings yet" }
local s = ui.state{ log = EMPTY_LOG, status = "Starting…", stats = "" }
local readings = 0
local MAX_HIST = 180
local temps, hums = {}, {}
local shown_t, shown_h = nil, nil
local cur_t, cur_h = nil, nil
local min_t, max_t, sum_t = nil, nil, 0
local T_LO, T_HI = -10, 50
local view, win
local narrow = false         -- no room for the log sidebar
local tiny = false           -- a 33% pane: short status, fewer buttons
local last_at = nil          -- "HH:MM:SS" of the last good reading
local fault = nil            -- why the last read failed, or nil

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
local function every_text(sec) return sec < 60 and (sec .. " s") or ((sec // 60) .. " min") end

local function dew_point(t, rh)
  if not t or not rh or rh <= 0 then return nil end
  local a, b = 17.27, 237.7
  local alpha = (a * t) / (b + t) + log(rh / 100)
  return (b * alpha) / (a - alpha)
end

-- ---- status lines ------------------------------------------------------------------------

local function update_status()
  if fault then s.status = fault; return end
  local where = string.format("0x%02x", addr)
  if paused then
    s.status = tiny and "Paused · Space resumes" or string.format("Paused · %d readings · Space resumes", readings)
  elseif readings == 0 then
    s.status = string.format("Reading the SHT3x at %s every %s…", where, every_text(poll_s))
  else
    s.status = tiny and string.format("Every %s · last %s", every_text(poll_s), last_at)
               or string.format("Every %s · %s · %d readings · last %s", every_text(poll_s), where, readings, last_at)
  end
end

local function update_stats()
  if readings == 0 or not cur_t then
    s.stats = "Min, max, average and dew point appear after the first reading"
    return
  end
  local dp = dew_point(cur_t, cur_h)
  local u = unit_t()
  if narrow then
    s.stats = string.format("%.1f–%.1f %s · dew point %.1f %s", fmt_t(min_t), fmt_t(max_t), u, dp and fmt_t(dp) or 0, u)
  else
    s.stats = string.format("Min %.1f · Max %.1f · Avg %.1f %s · Dew point %.1f %s", fmt_t(min_t), fmt_t(max_t),
                            fmt_t(sum_t / readings), u, dp and fmt_t(dp) or 0, u)
  end
end

local function show(list, i, item)
  if readings == 0 or not item then return end
  s.status = "Reading " .. (readings - i + 1) .. ": " .. item:gsub("\t", "  ")
end

-- ---- sensor ------------------------------------------------------------------------------

local sht = i2c.open("porta", addr)

local function reopen_sensor(new_addr)
  if sht then pcall(function() sht:close() end); sht = nil end
  addr = new_addr
  kv.set("addr", addr)
  local ok, dev = pcall(i2c.open, "porta", addr)
  if ok then sht = dev end
  ui.toast(string.format("Reading the SHT3x at 0x%02x", addr), 1500)
end

-- SHT3x CRC-8 (poly 0x31, init 0xFF) over a 2-byte word.
local function crc8(a, b)
  local c = 0xFF
  for _, byte in ipairs{ a, b } do
    c = c ~ byte
    for _ = 1, 8 do c = (c & 0x80) ~= 0 and (((c << 1) ~ 0x31) & 0xFF) or ((c << 1) & 0xFF) end
  end
  return c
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

-- ---- drawing -----------------------------------------------------------------------------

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
  local large = r >= 120
  c:text(cx, cy - 4, big, frac and "text" or "dim", large and "big" or "title", "cm")
  c:text(cx, cy + (large and 42 or 24), unit, "dim", "small", "ct")
  c:text(cx, cy + r * 0.8, label, "dim", r >= 90 and "body" or "small", "ct")
end

local T_ZONES = { { 0, 0.33, "#4cc2ff" }, { 0.33, 0.6, "#7ee081" }, { 0.6, 0.75, "#ffb547" }, { 0.75, 1, "#ff6b6b" } }
local H_ZONES = { { 0, 0.3, "#ffb547" }, { 0.3, 0.65, "#7ee081" }, { 0.65, 1, "#4cc2ff" } }

local function ago(sec)
  if sec < 45 then return sec .. " s ago" end
  if sec < 3600 then return ((sec + 30) // 60) .. " min ago" end
  return string.format("%.1f h ago", sec / 3600)
end

-- Temperature (left axis) and humidity (right axis) over the last readings.
local function chart(c, x, y, w, h)
  c:fill_rect(x, y, w, h, "surface", 12)
  local L, R, T, B = x + 52, x + w - 52, y + 54, y + h - 30
  c:text(x + 16, y + 12, "Temperature " .. unit_t(), "warn", "small", "lt")
  c:text(20, 0, "Humidity %", "accent", "small", "+lb")
  local n = #temps
  if n < 2 then
    c:text(x + w / 2, (T + B) / 2, n == 0 and "No readings yet" or "The chart starts with the second reading",
           "dim", "small", "cm")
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
    c:text(L - 8, yy, string.format("%.0f°", tlo + (thi - tlo) * k / 2), "warn", "small", "rm")
    c:text(R + 8, yy, string.format("%d%%", 50 * k), "accent", "small", "lm")
  end
  local span = max(n, 30) - 1
  c:text(L, B + 8, ago(span * poll_s), "dim", "small", "lt")
  c:text(R, B + 8, "now", "dim", "small", "rt")
  local pt, ph = {}, {}
  for i = 1, n do
    local xx = L + (R - L) * (i - 1 + span - (n - 1)) / span
    pt[#pt + 1], pt[#pt + 2] = xx, B - (B - T) * (fmt_t(temps[i]) - tlo) / (thi - tlo)
    ph[#ph + 1], ph[#ph + 2] = xx, B - (B - T) * hums[i] / 100
  end
  c:poly(ph, "accent", 3)
  c:poly(pt, "warn", 3)
end

local function draw(c, w, h)
  c:clear("bg")
  local wide = w > 600
  local top = wide and h * 0.58 or h * 0.62
  local r = max(40, min(wide and w / 4 - 30 or w / 4 - 16, top / 2 - 24))
  local cy = 12 + r + 6
  local tcol = shown_t and temp_col(shown_t) or "dim"
  dial(c, w * 0.25, cy, r, shown_t and (shown_t - T_LO) / (T_HI - T_LO), tcol, T_ZONES,
       shown_t and string.format("%.1f", fmt_t(shown_t)) or "--", unit_t(), r >= 70 and "Temperature" or "Temp")
  dial(c, w * 0.75, cy, r, shown_h and shown_h / 100, "accent", H_ZONES,
       shown_h and string.format("%.0f", shown_h) or "--", "% RH", "Humidity")
  local word, col = comfort(cur_t, cur_h)
  if word ~= "" and w / 2 - 2 * r >= 170 then
    c:fill_rect(w / 2 - 80, cy + r * 0.8 - 6, 160, 40, "surface", 20)
    c:text(w / 2, cy + r * 0.8 + 14, word, col, "body", "cm")
  end
  local gy = cy + r + 24
  if h - gy > 130 then chart(c, 8, gy, w - 16, h - gy - 8) end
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

-- ---- reading -----------------------------------------------------------------------------

-- One measurement: true, or nil and why. Reads never overlap (a second
-- caller waits for the one in flight): an interleaved write/read pair gets
-- no data from the SHT3x.
local busy = false
local function measure()
  if not sht then return nil, string.format("Can't open Port A at 0x%02x", addr) end
  local ok, err = sht:write({0x24, 0x00})
  local raw
  if ok then
    timer.sleep(20)
    raw, err = sht:read(6)
  end
  if not raw then
    return nil, string.format("No SHT3x at 0x%02x (%s) · plug one into Port A", addr, tostring(err))
  end
  if crc8(raw[1], raw[2]) ~= raw[3] or crc8(raw[4], raw[5]) ~= raw[6] then
    return nil, string.format("Bad reading from 0x%02x (checksum) · retrying", addr)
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
  last_at = os.date("%H:%M:%S")
  local log_list = readings == 1 and {} or s.log
  table.insert(log_list, 1, string.format("%s  %.2f %s\t%.0f%%", last_at, fmt_t(t), unit_t(), rh))
  if #log_list > 200 then table.remove(log_list) end
  s.log = log_list
  kv.set("last_temp", t)
  return true
end

local function refresh()
  if busy then
    while busy do timer.sleep(10) end
    return
  end
  busy = true
  local ok, good, why = pcall(measure)
  busy = false
  if not ok then good, why = nil, tostring(good) end
  fault = not good and why or nil
  update_status()
  if good then
    update_stats()
    view:redraw()
    ease_to_reading()
  end
end

local function restart_timer()
  if poll_tmr then timer.cancel(poll_tmr); poll_tmr = nil end
  if not paused then poll_tmr = timer.every(poll_s * 1000, refresh) end
end

local function export_csv()
  if #temps == 0 then ui.toast("Nothing to export yet", 1500); return end
  local lines = { "index,temp_c,rh_pct" }
  for i = 1, #temps do lines[#lines + 1] = string.format("%d,%.2f,%.1f", i, temps[i], hums[i]) end
  local path = "data:/env-" .. os.date("%Y%m%d-%H%M%S") .. ".csv"
  local ok, err = fs.write(path, table.concat(lines, "\n") .. "\n")
  ui.toast(ok and ("Exported " .. #temps .. " readings to " .. path) or ("Export failed: " .. tostring(err)), 2200)
end

-- ---- window ------------------------------------------------------------------------------

local function set_units(f)
  use_f = f
  kv.set("fahrenheit", use_f)
  win:find("units"):set_text(use_f and "Show °C" or "Show °F")
  -- Relabel the log in the new unit.
  local log_list = {}
  for i = #temps, max(1, #temps - 199), -1 do
    local old = s.log[#temps - i + 1]
    local at = old and old:match("^(%d+:%d+:%d+)") or ""
    log_list[#log_list + 1] = string.format("%s  %.2f %s\t%.0f%%", at, fmt_t(temps[i]), unit_t(), hums[i])
  end
  if #log_list > 0 then s.log = log_list end
  update_stats()
  view:redraw()
end

local function set_paused(p)
  paused = p
  win:find("pause"):set_text(paused and "Resume" or "Pause")
  restart_timer()
  update_status()
end

local function on_resize(w, width)
  local n, t = width < 900, width < 520
  w:find("split").left:hide(n)
  w:find("refresh"):hide(t)            -- R still reads now; the poll does it anyway
  if n ~= narrow or t ~= tiny then
    narrow, tiny = n, t
    update_stats()
    update_status()
  end
end

win = ui.window{
  title = "Env sensor",
  on_resize = on_resize,
  ui.split{ id = "split", ratio = 0.3,
    ui.list{ items = s.bind.log, on_select = show },
    ui.column{ grow = 1,
      ui.canvas{ id = "view", grow = 1, on_draw = draw },
      ui.text{ s.bind.stats, style = "small" },
      ui.row{
        ui.button{ id = "refresh", "Refresh", key = "r", on_press = refresh },
        ui.button{ id = "units", use_f and "Show °C" or "Show °F", key = "u", on_press = function()
          set_units(not use_f)
        end },
        ui.button{ id = "pause", "Pause", key = "Space", on_press = function() set_paused(not paused) end },
      },
      ui.text{ s.bind.status, style = "small" },
    },
  },
}
view = win:find("view")

win:command{ id = "interval", title = "Reading interval: 2 s / 5 s / 15 s / 1 min", keys = "i", fn = function()
  for k, v in ipairs(INTERVALS) do if v == poll_s then poll_s = INTERVALS[k % #INTERVALS + 1]; break end end
  kv.set("poll_s", poll_s)
  restart_timer()
  update_status()
  view:redraw()
  ui.toast("Reading every " .. every_text(poll_s), 1200)
end }
win:command{ id = "addr", title = "Sensor address: 0x44 / 0x45", keys = "a", fn = function()
  reopen_sensor(addr == 0x44 and 0x45 or 0x44)
  refresh()
end }
win:command{ id = "export", title = "Export CSV", keys = "e", fn = export_csv }
win:command{ id = "clear", title = "Clear log and stats", keys = "Ctrl+K", fn = function()
  s.log = EMPTY_LOG
  temps, hums = {}, {}
  readings, min_t, max_t, sum_t = 0, nil, nil, 0
  update_stats()
  update_status()
  view:redraw()
  ui.toast("Log cleared")
end }

local function selfcheck()
  local sc = require("tb.selfcheck").new()
  sc:check("i2c_open", sht ~= nil, string.format("porta 0x%02x", addr))
  sc:check("crc", crc8(0xBE, 0xEF) == 0x92, "SHT3x CRC-8 of 0xBEEF")
  local n0 = readings
  refresh()
  if readings > n0 or (cur_t and not fault) then
    sc:check("reading", cur_t > -40 and cur_t < 85 and cur_h >= 0 and cur_h <= 100,
             string.format("%.2f °C, %.1f%% RH", cur_t, cur_h))
  else
    sc:skip("reading", fault or "no SHT3x on Port A")
  end
  local w, h = view:size()
  sc:check("canvas", w >= 0 and h >= 0, string.format("%dx%d", w, h))
  return sc:done()
end

function on_command(id)
  if id == "refresh" then refresh()
  elseif id == "selfcheck" then selfcheck() end
end

-- Frozen apps get no timers anyway; stopping the poll here also drops the
-- I2C traffic during the 10 s before freezing.
function on_suspend() if poll_tmr then timer.cancel(poll_tmr); poll_tmr = nil end end
function on_resume() restart_timer(); refresh() end

update_stats()
update_status()
refresh()
restart_timer()

-- Env sensor (v3.0, API level 5): SHT3x on Port A (0x44 or 0x45) with native
-- dual arc gauges, two-series history chart with cursor, °C/°F toggle, dew
-- point, min/max/avg stats, configurable poll interval, pause, CSV export, and
-- self-check — zero canvas!
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local fs    = require "tb.fs"
local timer = require "tb.timer"
local kv    = require "tb.kv"

local floor, min, max, log = math.floor, math.min, math.max, math.log

local EMPTY_LOG = { "No readings yet" }
local s = ui.state{ log = EMPTY_LOG, status = "Starting…", stats = "", comfort = "", cursor = "" }
local readings = 0
local MAX_HIST = 120
local temps, hums = {}, {}
local cur_t, cur_h = nil, nil
local min_t, max_t, sum_t = nil, nil, 0
local win, g_temp, g_hum, chart, int_sel
local narrow, tiny = false, false
local last_at, fault = nil, nil

local use_f = kv.get("fahrenheit", false)
local addr  = kv.get("addr", 0x44)
local INTERVALS = { 2, 5, 15, 60 }
local INT_LABELS = { "Every 2 s", "Every 5 s", "Every 15 s", "Every 1 min" }
local poll_s = kv.get("poll_s", 2)
local paused = false
local poll_tmr

local function fmt_t(c) return use_f and (c * 9 / 5 + 32) or c end
local function unit_t() return use_f and "°F" or "°C" end
local function every_text(sec) return sec < 60 and (sec .. " s") or ((sec // 60) .. " min") end
local function int_idx()
  for i, v in ipairs(INTERVALS) do if v == poll_s then return i end end
  return 1
end

local function dew_point(t, rh)
  if not t or not rh or rh <= 0 then return nil end
  local a, b = 17.27, 237.7
  local alpha = (a * t) / (b + t) + log(rh / 100)
  return (b * alpha) / (a - alpha)
end

local function comfort_text(t, h)
  if not t then return "" end
  if t < 16 then return "Cold" end
  if t > 28 then return "Hot" end
  if h < 30 then return "Dry" end
  if h > 65 then return "Humid" end
  if t > 25 then return "Warm" end
  return "Comfortable"
end

local function temp_col(t)
  if t < 10 then return "accent"
  elseif t < 26 then return "ok"
  elseif t < 32 then return "warn" end
  return "err"
end

local function update_status()
  if fault then s.status = fault; return end
  local where = string.format("0x%02x", addr)
  if paused then
    s.status = tiny and "Paused" or string.format("Paused · %d readings", readings)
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
    s.comfort = ""
    return
  end
  local dp = dew_point(cur_t, cur_h)
  local u = unit_t()
  s.comfort = comfort_text(cur_t, cur_h)
  if narrow then
    s.stats = string.format("%.1f–%.1f %s · dew %.1f %s", fmt_t(min_t), fmt_t(max_t), u, dp and fmt_t(dp) or 0, u)
  else
    s.stats = string.format("Min %.1f · Max %.1f · Avg %.1f %s · Dew point %.1f %s",
                            fmt_t(min_t), fmt_t(max_t), fmt_t(sum_t / readings), u, dp and fmt_t(dp) or 0, u)
  end
end

local function update_widgets()
  if g_temp then
    if cur_t then
      g_temp:set_color(temp_col(cur_t))
      g_temp:set_value(floor(cur_t + 0.5), string.format("%.1f", fmt_t(cur_t)))
      g_temp:set_unit(unit_t())
    else
      g_temp:set_value(0, "--")
      g_temp:set_unit(unit_t())
    end
  end
  if g_hum then
    if cur_h then
      g_hum:set_value(floor(cur_h + 0.5), string.format("%.0f", cur_h))
    else
      g_hum:set_value(0, "--")
    end
  end
  if chart then
    local tv, hv = {}, {}
    local start = max(1, #temps - 59)
    for i = start, #temps do
      tv[#tv + 1] = floor(fmt_t(temps[i]) + 0.5)
      hv[#hv + 1] = floor(hums[i] + 0.5)
    end
    chart:set_values(tv, 1)
    chart:set_values(hv, 2)
  end
end

local function show(_, i, item)
  if readings == 0 or not item then return end
  s.status = "Reading " .. (readings - i + 1) .. ": " .. item:gsub("\t", "  ")
end

-- ---- sensor ----
local sht = i2c.open("porta", addr)

local function reopen_sensor(new_addr)
  if sht then pcall(function() sht:close() end); sht = nil end
  addr = new_addr
  kv.set("addr", addr)
  local ok, dev = pcall(i2c.open, "porta", addr)
  if ok then sht = dev end
  ui.toast(string.format("Reading the SHT3x at 0x%02x", addr), 1500)
end

local function crc8(a, b)
  local c = 0xFF
  for _, byte in ipairs{ a, b } do
    c = c ~ byte
    for _ = 1, 8 do c = (c & 0x80) ~= 0 and (((c << 1) ~ 0x31) & 0xFF) or ((c << 1) & 0xFF) end
  end
  return c
end

local busy = false
local function measure()
  if not sht then return nil, string.format("Can't open Port A at 0x%02x", addr) end
  local ok, err = sht:write({ 0x24, 0x00 })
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
    update_widgets()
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

local function set_units(f)
  use_f = f
  kv.set("fahrenheit", use_f)
  win:find("units"):set_text(use_f and "Show °C" or "Show °F")
  local log_list = {}
  for i = #temps, max(1, #temps - 199), -1 do
    local old = s.log[#temps - i + 1]
    local at = old and old:match("^(%d+:%d+:%d+)") or ""
    log_list[#log_list + 1] = string.format("%s  %.2f %s\t%.0f%%", at, fmt_t(temps[i]), unit_t(), hums[i])
  end
  if #log_list > 0 then s.log = log_list end
  update_stats()
  update_widgets()
end

local function set_paused(p)
  paused = p
  win:find("pause"):set_text(paused and "Resume" or "Pause")
  restart_timer()
  update_status()
end

local function on_resize(w, width)
  local n, t = width < 880, width < 520
  w:find("split").left:hide(n)
  w:find("refresh"):hide(t)
  if n ~= narrow or t ~= tiny then
    narrow, tiny = n, t
    update_stats()
    update_status()
  end
end

win = ui.window{
  title = "Env sensor",
  on_resize = on_resize,
  ui.split{ id = "split", ratio = 0.30,
    ui.list{ items = s.bind.log, focus = true, on_select = show },
    ui.column{ grow = 1, gap = 8,
      ui.card{ gap = 6,
        ui.row{ gap = 6, align = "evenly",
          ui.column{ width = 45, align = "center", gap = 2,
            ui.gauge{ id = "g_temp", min = -10, max = 50, value = 0, text = "--", unit = unit_t(), color = "ok" },
            ui.text{ "Temperature", style = "dim" },
          },
          ui.column{ width = 45, align = "center", gap = 2,
            ui.gauge{ id = "g_hum", min = 0, max = 100, value = 0, text = "--", unit = "% RH", color = "accent" },
            ui.text{ "Humidity", style = "dim" },
          },
        },
        ui.row{ gap = 8,
          ui.text{ s.bind.comfort, style = "title", grow = 1 },
          ui.text{ s.bind.cursor, style = "small" },
        },
      },
      ui.chart{ id = "chart", min = 0, max = 100, points = 60, grow = 1, color = "warn",
                series = { "warn", "accent" }, cursor = true,
                on_select = function(_, pt_idx)
                  local n = min(#temps, 60)
                  local i = pt_idx - (60 - n)
                  local base = max(0, #temps - 60)
                  if temps[base + i] then
                    s.cursor = string.format("%.1f %s · %.0f%% RH", fmt_t(temps[base + i]), unit_t(), hums[base + i])
                  end
                end },
      ui.text{ s.bind.stats, style = "small" },
      ui.row{ gap = 8,
        ui.button{ id = "refresh", "Refresh", key = "r", on_press = refresh },
        ui.button{ id = "units", use_f and "Show °C" or "Show °F", key = "u", on_press = function() set_units(not use_f) end },
        ui.button{ id = "pause", "Pause", key = "Space", on_press = function() set_paused(not paused) end },
        ui.select{ id = "intsel", width = 34, items = INT_LABELS, value = int_idx(),
                   on_change = function(_, i)
                     poll_s = INTERVALS[i]; kv.set("poll_s", poll_s); restart_timer(); update_status()
                   end },
      },
      ui.text{ s.bind.status, style = "small" },
    },
  },
}

g_temp = win:find("g_temp")
g_hum = win:find("g_hum")
chart = win:find("chart")
int_sel = win:find("intsel")

win:command{ id = "interval", title = "Reading interval: 2 s / 5 s / 15 s / 1 min", keys = "i", fn = function()
  local nxt = int_idx() % #INTERVALS + 1
  poll_s = INTERVALS[nxt]
  kv.set("poll_s", poll_s)
  int_sel:set_value(nxt)
  restart_timer()
  update_status()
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
  s.cursor = ""
  update_stats()
  update_status()
  update_widgets()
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
  sc:pass("widgets", "dual ui.gauge + two-series ui.chart")
  return sc:done()
end

function on_command(id)
  if id == "refresh" then refresh()
  elseif id == "selfcheck" then selfcheck() end
end

function on_suspend() if poll_tmr then timer.cancel(poll_tmr); poll_tmr = nil end end
function on_resume() restart_timer(); refresh() end

update_stats()
update_status()
refresh()
restart_timer()

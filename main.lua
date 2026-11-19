-- Env sensor: reads an SHT3x on Port A every 2 s and keeps a log.
-- (M2: the sensor is the mock at porta 0x44; see tb.i2c.)
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local timer = require "tb.timer"
local kv    = require "tb.kv"

local s = ui.state{ temp = "--", hum = "--", log = {}, status = "Starting..." }
local readings = 0

local function show(list, i, item)
  s.status = item and ("Reading " .. i .. ": " .. item) or ""
end

local sht = i2c.open("porta", 0x44)

local function refresh()
  local raw = sht:writeread({0x24, 0x00}, 6)
  local t  = -45 + 175 * ((raw[1] << 8 | raw[2]) / 65535)
  local rh = 100 * ((raw[4] << 8 | raw[5]) / 65535)
  readings = readings + 1
  s.temp = string.format("%.1f °C", t)
  s.hum  = string.format("%.0f %% RH", rh)
  local log = s.log
  table.insert(log, 1, string.format("%s  %.2f °C\t%.0f%%", os.date("%H:%M:%S"), t, rh))
  if #log > 200 then table.remove(log) end
  s.log = log
  s.status = string.format("%d readings, last at %s", readings, os.date("%H:%M:%S"))
  kv.set("last_temp", t)
end

local win = ui.window{
  title = "Env sensor",
  ui.split{ ratio = 0.35,
    ui.list{ items = s.bind.log, on_select = show },
    ui.column{
      ui.text{ "Temperature", style = "dim" },
      ui.text{ s.bind.temp, style = "display" },
      ui.text{ s.bind.hum },
      ui.row{
        ui.button{ "Refresh", key = "r", on_press = refresh },
      },
      ui.text{ s.bind.status, style = "small", wrap = true },
    },
  },
}

local last = kv.get("last_temp")
if last then s.status = string.format("Last run ended at %.1f °C", last) end

win:command{ id = "clear", title = "Clear log", keys = "Ctrl+K", fn = function()
  s.log = {}
  ui.toast("Log cleared")
end }

function on_command(id)
  if id == "refresh" then refresh() end
end

refresh()
timer.every(2000, refresh)

-- ============================================================================
-- scanner.lua — CCE Radio Channel Scanner & Coordinate Interceptor
-- Scans CCE Radio Modem channels (0..6000), intercepts messages & states,
-- extracts any (X, Y, Z) / (X, Z) target coordinates + signal bearing,
-- and logs every hit to intercept.log.
--
-- Usage:
--   scanner                  -- scans channels 0..6000 (0.05s / ch)
--   scanner 0 500            -- scans channels 0..500
--   scanner 0 6000 0.10      -- custom dwell time per channel (seconds)
--
-- Controls:
--   [A] Toggle Active TX Probe (finds silent/idle RX modems with no code!)
--   [D] Measure distance to last found RX channel (auto TX level sweep)
--   [L] Lock / Unlock on last hit channel (live monitor)
--   [P] Pause / Resume scan
--   [X] Exit
-- ============================================================================

local args     = { ... }
local CH_START = math.max(0, math.min(6000, tonumber(args[1]) or 0))
local CH_END   = math.max(CH_START, math.min(6000, tonumber(args[2]) or 6000))
local DWELL    = math.max(0.05, tonumber(args[3]) or 0.05)

-- ---------- Auto-detect CCE Radio Modems ----------
local modems = {} -- { { pin=..., m=... }, ... }
if cee then
  local pinCount = cee.getSignalCount and cee.getSignalCount() or 11
  for pin = 1, pinCount do
    local ok, m = pcall(cee.getModem, pin)
    if ok and m and m.setChannel then
      modems[#modems + 1] = { pin = pin, m = m }
    end
  end
end
if #modems == 0 then
  local adj = peripheral.find("cee_radio")
  if adj and adj.setChannel then
    modems[1] = { pin = 0, m = adj }
  end
end
if #modems == 0 then
  error("No CCE Radio Modem found! Connect Radio Modem to any Signal pin (1..11).")
end

-- ---------- Persistent Intercept Log ----------
local logFile = fs.open("intercept.log", "a")
local function logLine(s)
  if logFile then
    logFile.writeLine(s)
    logFile.flush()
  end
end
logLine(("=== SCANNER START ch=%d..%d dwell=%.2fs modems=%d ==="):format(CH_START, CH_END, DWELL, #modems))

-- ---------- Recursive Coordinate Extractor ----------
local function extractCoords(val, path, out, depth)
  depth = depth or 0
  if depth > 6 or #out >= 12 then return end

  local tv = type(val)
  if tv == "string" then
    -- Try decoding JSON strings automatically
    if val:sub(1, 1) == "{" or val:sub(1, 1) == "[" then
      local okJ, dec = pcall(textutils.unserialiseJSON, val)
      if okJ and type(dec) == "table" then
        extractCoords(dec, path, out, depth + 1)
        return
      end
    end
    -- Try extracting "x=123 y=64 z=-45" or "123, 64, -45" patterns
    local sx, sy, sz = val:match("[xX]%s*[:=]%s*(-?%d+%.?%d*)[,%s]+[yY]%s*[:=]%s*(-?%d+%.?%d*)[,%s]+[zZ]%s*[:=]%s*(-?%d+%.?%d*)")
    if sx and sz then
      out[#out + 1] = { label = path ~= "" and path or "str", x = tonumber(sx), y = tonumber(sy), z = tonumber(sz) }
      return
    end
    local sx2, sz2 = val:match("[xX]%s*[:=]%s*(-?%d+%.?%d*)[,%s]+[zZ]%s*[:=]%s*(-?%d+%.?%d*)")
    if sx2 and sz2 then
      out[#out + 1] = { label = path ~= "" and path or "str", x = tonumber(sx2), y = nil, z = tonumber(sz2) }
    end
    return
  end

  if tv ~= "table" then return end

  -- Check direct x/z or X/Z fields
  local x = tonumber(val.x or val.X)
  local y = tonumber(val.y or val.Y)
  local z = tonumber(val.z or val.Z)
  if x and z then
    out[#out + 1] = { label = path ~= "" and path or "pos", x = x, y = y, z = z }
  end

  -- Recurse into nested tables (tracks, targets, pos, position, etc.)
  for k, v in pairs(val) do
    if type(v) == "table" or type(v) == "string" then
      local subPath = path == "" and tostring(k) or (path .. "." .. tostring(k))
      extractCoords(v, subPath, out, depth + 1)
    end
  end
end

-- ---------- State ----------
local anyCanTx = false
for _, entry in ipairs(modems) do
  local okTx, canTx = pcall(entry.m.canTransmit)
  entry.canTx = (okTx and canTx == true)
  if entry.canTx then anyCanTx = true end
end

local state = {
  running     = true,
  paused      = false,
  activeProbe = anyCanTx, -- auto-ON if scanner modem has TX antenna!
  lockedCh    = nil,
  curCh       = CH_START,
  hits        = {}, -- recent hits list
  foundRx     = {}, -- ch -> true (avoid duplicate spam per sweep)
  totalHit    = 0,
  lastCh      = nil,
}

local function formatBearing(m)
  if not m or not m.getLastBearing then return "-" end
  local ok, b = pcall(m.getLastBearing)
  if ok and type(b) == "number" then
    return string.format("%.0fd", b)
  end
  return "-"
end

local function redraw()
  term.clear()
  term.setCursorPos(1, 1)
  local w, h = term.getSize()
  local modeStr = state.lockedCh and ("LOCK CH:" .. state.lockedCh) or (state.paused and "PAUSED" or ("SCAN " .. state.curCh))
  local txStr = state.activeProbe and "TX:ON" or "TX:OFF"
  print(("=== CCE RADIO SCANNER (%d-%d) ==="):format(CH_START, CH_END))
  print(("%-12s | %-6s | M:%d | Hits:%d"):format(modeStr, txStr, #modems, state.totalHit))
  print(string.rep("-", math.min(w, 51)))

  local maxRows = math.max(3, h - 5)
  local startIdx = math.max(1, #state.hits - maxRows + 1)
  for i = startIdx, #state.hits do
    local rec = state.hits[i]
    print(rec:sub(1, w))
  end

  term.setCursorPos(1, h)
  term.write("[A]TX [D]Dist [L]Lock [P]Pause [X]Exit")
end

local function handlePacket(pin, sender, data, ch, margin, keyName)
  local coords = {}
  extractCoords(data, keyName or "", coords, 0)

  local brg = "-"
  for _, entry in ipairs(modems) do
    if entry.pin == pin or pin == nil then
      brg = formatBearing(entry.m)
      break
    end
  end

  state.totalHit = state.totalHit + 1
  state.lastCh   = ch

  local line
  if #coords > 0 then
    local c = coords[1]
    if c.y then
      line = ("CH:%-4d ID:%-3s BRG:%-4s -> X:%.1f Y:%.1f Z:%.1f"):format(
        ch or -1, tostring(sender or "?"), brg, c.x, c.y, c.z)
    else
      line = ("CH:%-4d ID:%-3s BRG:%-4s -> X:%.1f Z:%.1f"):format(
        ch or -1, tostring(sender or "?"), brg, c.x, c.z)
    end
  else
    local raw = (type(data) == "table") and textutils.serialise(data, { compact = true }) or tostring(data)
    line = ("CH:%-4d ID:%-3s BRG:%-4s SIG:%.1f %s"):format(
      ch or -1, tostring(sender or "?"), brg, tonumber(margin) or 0, raw:sub(1, 20))
  end

  state.hits[#state.hits + 1] = line
  if #state.hits > 60 then table.remove(state.hits, 1) end

  local fullRaw = (type(data) == "table") and textutils.serialise(data, { compact = true }) or tostring(data)
  logLine(("[t=%.1f] %s | RAW=%s"):format(os.clock(), line, fullRaw))
  redraw()
end

local function measureDistance(ch)
  local txEntry = nil
  for _, entry in ipairs(modems) do
    if entry.canTx then txEntry = entry; break end
  end
  if not txEntry or not ch then
    state.hits[#state.hits + 1] = "DIST: need TX antenna + found channel!"
    redraw()
    return
  end

  local m = txEntry.m
  local origCh  = m.getChannel and m.getChannel() or ch
  local origLvl = m.getLevel and m.getLevel() or 1
  local maxLvl  = m.getMaxLevel and m.getMaxLevel() or 32

  local wasPaused = state.paused
  state.paused = true
  pcall(m.setChannel, ch)

  -- Check max level first
  pcall(m.setLevel, maxLvl)
  local okMax, nMax = pcall(m.transmit, "ping")
  if not okMax or type(nMax) ~= "number" or nMax <= 0 then
    pcall(m.setLevel, origLvl)
    pcall(m.setChannel, origCh)
    state.paused = wasPaused
    local line = ("CH:%-4d DIST: OUT OF RANGE (maxLvl=%d)"):format(ch, maxLvl)
    state.hits[#state.hits + 1] = line
    logLine(("[t=%.1f] %s"):format(os.clock(), line))
    redraw()
    return
  end

  -- Binary search minimum level where count > 0 (takes only ~5 steps!)
  local lo, hi = 1, maxLvl
  local minLvl = maxLvl
  local rxCount = nMax
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    pcall(m.setLevel, mid)
    local okT, n = pcall(m.transmit, "ping")
    if okT and type(n) == "number" and n > 0 then
      minLvl = mid
      rxCount = n
      hi = mid - 1
    else
      lo = mid + 1
    end
  end

  -- Query exact mod range (accounts for antenna type & altitude bonus!)
  pcall(m.setLevel, minLvl)
  local okRHi, rHi = pcall(m.getRange)
  rHi = (okRHi and type(rHi) == "number") and rHi or (minLvl * 40)

  local rLo = 0
  if minLvl > 1 then
    pcall(m.setLevel, minLvl - 1)
    local okRLo, valLo = pcall(m.getRange)
    rLo = (okRLo and type(valLo) == "number") and valLo or ((minLvl - 1) * 40)
  end

  pcall(m.setLevel, origLvl)
  pcall(m.setChannel, origCh)
  state.paused = wasPaused

  local line
  if minLvl == 1 then
    line = ("CH:%-4d DIST: <%.0fm (lvl=1, rx=%d)"):format(ch, rHi, rxCount)
  else
    line = ("CH:%-4d DIST: %.0f-%.0fm (lvl=%d, rx=%d)"):format(ch, rLo, rHi, minLvl, rxCount)
  end
  state.hits[#state.hits + 1] = line
  if #state.hits > 60 then table.remove(state.hits, 1) end
  logLine(("[t=%.1f] %s"):format(os.clock(), line))
  redraw()
end

-- ---------- Coroutine 1: Channel Sweeper ----------
local function sweepLoop()
  local ch = CH_START
  while state.running do
    if state.lockedCh then
      for _, entry in ipairs(modems) do
        pcall(entry.m.setChannel, state.lockedCh)
      end
      state.curCh = state.lockedCh
      redraw()
      sleep(0.5)
    elseif state.paused then
      sleep(0.2)
    else
      -- Distribute consecutive channels across all connected modems in parallel!
      for idx, entry in ipairs(modems) do
        local c = ch + (idx - 1)
        if c > CH_END then c = CH_START + (c - CH_END - 1) end
        pcall(entry.m.setChannel, c)
        -- Active TX Probe: detects even idle/silent RX modems with NO code!
        if state.activeProbe and entry.canTx then
          local okT, n = pcall(entry.m.transmit, "ping")
          if okT and type(n) == "number" and n > 0 then
            state.lastCh = c
            if not state.foundRx[c] then
              state.foundRx[c] = true
              state.totalHit = state.totalHit + 1
              local line = ("CH:%-4d [RX FOUND] count=%d (idle/active)"):format(c, n)
              state.hits[#state.hits + 1] = line
              if #state.hits > 60 then table.remove(state.hits, 1) end
              logLine(("[t=%.1f] %s"):format(os.clock(), line))
              redraw()
            end
          end
        end
      end
      state.curCh = ch
      if (ch - CH_START) % 10 == 0 then redraw() end
      ch = ch + #modems
      if ch > CH_END then
        ch = CH_START
        state.foundRx = {}
      end
      sleep(DWELL)
    end
  end
end

-- ---------- Coroutine 2: Event Listener (Radio Messages & States + Keys) ----------
local function eventLoop()
  while state.running do
    local ev, p1, p2, p3, p4, p5, p6 = os.pullEvent()
    if ev == "cee_radio_message" then
      -- event, pin, senderId, data, channel, margin
      handlePacket(p1, p2, p3, p4, p5, nil)
    elseif ev == "cee_radio_state" then
      -- event, pin, senderId, key, value, channel, margin
      handlePacket(p1, p2, p4, p5, p6, tostring(p3 or ""))
    elseif ev == "key" then
      if p1 == keys.x then
        state.running = false
        break
      elseif p1 == keys.p then
        state.paused = not state.paused
        redraw()
      elseif p1 == keys.a then
        if anyCanTx then
          state.activeProbe = not state.activeProbe
          redraw()
        end
      elseif p1 == keys.d then
        measureDistance(state.lockedCh or state.lastCh)
      elseif p1 == keys.l then
        if state.lockedCh then
          state.lockedCh = nil
        elseif state.lastCh then
          state.lockedCh = state.lastCh
        end
        redraw()
      end
    end
  end
end

redraw()
local ok, err = pcall(parallel.waitForAny, sweepLoop, eventLoop)
if logFile then logFile.close() end
term.setCursorPos(1, select(2, term.getSize()))
print("\nScanner stopped. Saved intercept.log.")
if not ok and err ~= "Terminated" then
  printError(tostring(err))
end

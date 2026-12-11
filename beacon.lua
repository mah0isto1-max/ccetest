-- ============================================================================
-- beacon.lua — Test CCE Radio Transmitter (for 2-computer radio simulation)
--
-- Usage:
--   beacon              -- transmits on channel 250, level 8, every 1.0s
--   beacon 420 12       -- custom channel 420, power level 12
--
-- Controls:
--   [Up/Down]   +-1 power level
--   [X]         Stop
-- ============================================================================

local args  = { ... }
local CH    = math.max(0, math.min(6000, tonumber(args[1]) or 250))
local LEVEL = math.max(1, math.min(32, tonumber(args[2]) or 8))

-- Auto-detect CCE Radio Modem
local modem = nil
local usedPin = 0
if cee then
  local pinCount = cee.getSignalCount and cee.getSignalCount() or 11
  for pin = 1, pinCount do
    local ok, m = pcall(cee.getModem, pin)
    if ok and m and m.setChannel then
      modem = m
      usedPin = pin
      break
    end
  end
end
if not modem then
  modem = peripheral.find("cee_radio")
end
if not modem then
  error("No CCE Radio Modem found! Connect Radio Modem to any Signal pin.")
end

pcall(modem.setChannel, CH)
pcall(modem.setLevel, LEVEL)

local running = true
local seq = 0

local function txLoop()
  while running do
    seq = seq + 1
    local payload = {
      type   = "telemetry",
      name   = "TEST-STATION-1",
      seq    = seq,
      pos    = { x = 125, y = 70, z = -340 },
      status = "ONLINE",
    }
    local ok, rxCount = pcall(modem.transmit, payload)
    local rng = (modem.getRange and select(2, pcall(modem.getRange))) or (LEVEL * 40)

    term.clear()
    term.setCursorPos(1, 1)
    print("=== CCE TEST BEACON (PC #1) ===")
    print(("Pin: %d | CH: %d | Level: %d | Range: %.0fm"):format(usedPin, CH, LEVEL, tonumber(rng) or 0))
    print(("Sent #%d | Receivers: %s"):format(seq, ok and tostring(rxCount) or "ERR"))
    print("Payload: X=125 Y=70 Z=-340")
    print("")
    print("[Up/Down] Level +-1  [X] Stop")
    sleep(1.0)
  end
end

local function keyLoop()
  while running do
    local _, key = os.pullEvent("key")
    if key == keys.x then
      running = false
      break
    elseif key == keys.up then
      LEVEL = math.min(32, LEVEL + 1)
      pcall(modem.setLevel, LEVEL)
    elseif key == keys.down then
      LEVEL = math.max(1, LEVEL - 1)
      pcall(modem.setLevel, LEVEL)
    end
  end
end

parallel.waitForAny(txLoop, keyLoop)
print("\nBeacon stopped.")

--[[
fluidexport - move an exact amount of a fluid from AE2 into a GregTech tank.
For OpenComputers in GT New Horizons 2.9 (OpenOS).

Example layout (other arrangements work if the same blocks touch):

    [Adapter][ME Dual Interface][Transposer][Super Tank]

  * Adapter     touches the ME Dual Interface (the full BLOCK, not the panel).
  * Transposer  touches both the ME Dual Interface and the tank. The tank's
                output (front) must be facing away from the transposer.
  * Computer, adapter and transposer are joined with OpenComputers cable.

Optional fast mode, for large amounts:

  * Put an ME Fluid Export Bus on an ME cable, facing the same tank, whose
    output must be facing away from the bus, with up to 4 Acceleration
    Cards. Leave it unconfigured.
  * Put a second adapter against that ME cable block.

  The bus moves the bulk, then the transposer moves the exact remainder.

Usage:
    fluidexport         start the UI
    fluidexport diag    print what the script can see, for troubleshooting
]]

local component = require("component")
local computer = require("computer")
local event = require("event")
local filesystem = require("filesystem")
local keyboard = require("keyboard")
local term = require("term")
local unicode = require("unicode")

---------------------------------------------------------------------- config --

local CONFIG = {
  -- Leave these as nil to auto-detect. Sides: 0 down, 1 up, 2 north, 3 south,
  -- 4 west, 5 east. They are relative to the transposer.
  interfaceAddress = nil,
  transposerAddress = nil,
  interfaceSide = nil,
  tankSide = nil,
  busAddress = nil,
  busSide = nil, -- relative to the ME cable the export bus is on

  -- The most the export bus can move at once: 96000 with 4 Acceleration Cards.
  -- Raise this if you use Hyper-Acceleration or Superluminal cards.
  busMaxStep = 96000,
  -- Fall back to the transposer if the bus moves nothing for this long.
  busTimeout = 8,

  -- Give up if no fluid has moved for this many seconds.
  stallTimeout = 15,
}

local STATE_FILE = "/home/.fluidexport_state"
local IFACE_SLOTS = 6
local IFACE_SLOT_CAPACITY = 16000
local INT_MAX = 2147483647 -- a GT tank reports this capacity when it voids
local SIDE_NAMES = {[0] = "down", "up", "north", "south", "west", "east"}

---------------------------------------------------------------------- helpers --

local function clean(text)
  -- Minecraft formatting codes start with a section sign.
  return (tostring(text or ""):gsub("\194\167.", ""))
end

local function commas(n)
  local s = string.format("%.0f", n)
  local sign, digits = s:match("^(-?)(%d+)$")
  digits = digits:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
  return sign .. digits
end

local function duration(seconds)
  seconds = math.ceil(seconds)
  if seconds < 60 then return string.format("%ds", seconds) end
  if seconds < 3600 then
    return string.format("%dm %02ds", math.floor(seconds / 60), seconds % 60)
  end
  return string.format("%dh %02dm", math.floor(seconds / 3600),
    math.floor(seconds % 3600 / 60))
end

-- Accepts 1500, 1,500, 1_500, 1.5k, 2m, 1g. Returns liters, or nil + reason.
local function parseAmount(text)
  local s = text:lower():gsub("[%s,_]", "")
  local number, suffix = s:match("^(%d*%.?%d*)([kmg]?)l?$")
  if not number or not number:match("%d") then
    return nil, "Enter a number, e.g. 144, 1,000 or 2.5m"
  end
  local zeros = ({[""] = 0, k = 3, m = 6, g = 9})[suffix]
  -- Shift the decimal point as text, so no floating point error can creep in.
  local whole, fraction = number:match("^(%d*)%.?(%d*)$")
  fraction = fraction:gsub("0+$", "")
  if #fraction > zeros then
    return nil, "That is not a whole number of liters"
  end
  local digits = whole .. fraction .. ("0"):rep(zeros - #fraction)
  digits = digits:gsub("^0+", "")
  if digits == "" then return nil, "Amount must be more than zero" end
  if #digits > 10 or tonumber(digits) > INT_MAX then
    return nil, "Amount is larger than any tank can hold"
  end
  return math.floor(tonumber(digits))
end

----------------------------------------------------------------- fuzzy search --

-- Edit distance where swapping two neighboring letters counts as one typo.
local function editDistance(a, b)
  local before, previous, current = nil, {}, nil
  for j = 0, #b do previous[j] = j end
  for i = 1, #a do
    current = {[0] = i}
    for j = 1, #b do
      local cost = a:byte(i) == b:byte(j) and 0 or 1
      local best = math.min(previous[j] + 1, current[j - 1] + 1,
        previous[j - 1] + cost)
      if i > 1 and j > 1 and a:byte(i) == b:byte(j - 1)
          and a:byte(i - 1) == b:byte(j) then
        best = math.min(best, before[j - 2] + 1)
      end
      current[j] = best
    end
    before, previous = previous, current
  end
  return previous[#b]
end

-- Higher is better, nil means no match.
local function scoreToken(token, text)
  local at = text:find(token, 1, true)
  if at then
    local score = 1000 - math.min(at, 100) - math.min(#text - #token, 200)
    if at == 1 or text:sub(at - 1, at - 1):match("[%s%._%-%(]") then
      score = score + 300
    end
    if text == token then score = score + 1000 end
    return score
  end

  -- Letters in order but with gaps: "sulacid" finds "sulfuric acid".
  local position, first, gaps = 0, nil, 0
  for i = 1, #token do
    local found = text:find(token:sub(i, i), position + 1, true)
    if not found then first = nil break end
    if first then gaps = gaps + found - position - 1 end
    first = first or found
    position = found
  end
  if first and #token >= 2 and gaps <= #token * 2 then
    return 500 - gaps * 10 - math.min(first, 100)
  end

  -- Typos: "oxgyen" finds "oxygen".
  if #token >= 4 then
    local allowed = #token >= 8 and 2 or 1
    local best
    for word in text:gmatch("[^%s%._%-%(%)]+") do
      if #word >= #token - allowed then
        for length = #token - 1, #token + 1 do
          local distance = editDistance(token, word:sub(1, length))
          if distance <= allowed and (not best or distance < best) then
            best = distance
          end
        end
      end
    end
    if best then return 200 - best * 50 end
  end
end

local function search(fluids, query)
  local tokens = {}
  for token in unicode.lower(query):gmatch("%S+") do
    tokens[#tokens + 1] = token
  end
  local matches = {}
  for _, fluid in ipairs(fluids) do
    local total = 0
    for _, token in ipairs(tokens) do
      local label = scoreToken(token, fluid.searchLabel)
      local name = scoreToken(token, fluid.searchName)
      if not label and not name then total = nil break end
      -- Prefer the visible label when both match equally well.
      total = total + math.max(label or 0, (name or 0) - 50)
    end
    if total then matches[#matches + 1] = {fluid = fluid, score = total} end
  end
  table.sort(matches, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.fluid.amount ~= b.fluid.amount then
      return a.fluid.amount > b.fluid.amount
    end
    return a.fluid.name < b.fluid.name
  end)
  local result = {}
  for i, match in ipairs(matches) do result[i] = match.fluid end
  return result
end

-------------------------------------------------------------------- hardware --

local hw = {} -- iface, network, transposer (addresses), ifaceSide, tankSide

local function call(address, method, ...)
  local result = table.pack(pcall(component.invoke, address, method, ...))
  if not result[1] then return nil, tostring(result[2]) end
  return table.unpack(result, 2, result.n)
end

local function hasMethod(address, method)
  local methods = component.methods(address)
  return methods ~= nil and methods[method] ~= nil
end

local function tanksAt(transposer, side)
  local tanks, reason = call(transposer, "getFluidInTank", side)
  if type(tanks) ~= "table" then return nil, reason end
  return tanks
end

local function looksLikeInterface(tanks)
  return #tanks == IFACE_SLOTS and tanks[1].capacity == IFACE_SLOT_CAPACITY
end

-- Reports why the bus cannot be used, or nil if it is ready.
local function busProblem(bus)
  local size, reason = call(bus.address, "getExportSlotSize", bus.side)
  if type(size) ~= "number" then return tostring(reason) end
  for slot = 1, size do
    local config, why = call(bus.address, "getExportConfiguration", bus.side,
      slot)
    if why then return why end
    if config ~= nil then return "it is already configured, clear its slots" end
  end
end

-- The export bus is optional: returns it, or nil and why it is not used.
local function findBus()
  local found = {}
  for address in component.list("fluid_exportbus", true) do
    if not CONFIG.busAddress or address == CONFIG.busAddress then
      for side = 0, 5 do
        if (not CONFIG.busSide or side == CONFIG.busSide)
            and type(call(address, "getExportSlotSize", side)) == "number" then
          found[#found + 1] = {address = address, side = side}
        end
      end
    end
  end
  if #found == 0 then return nil end
  if #found > 1 then
    return nil, "several found, set CONFIG.busAddress and CONFIG.busSide"
  end
  local problem = busProblem(found[1])
  if problem then return nil, problem end
  return found[1]
end

local function detect()
  hw = {}
  local panelSeen = false
  for address in component.list() do
    if hasMethod(address, "setFluidInterfaceConfiguration") then
      -- The panel version wants an extra side argument and cannot be read by
      -- the same calls, so only the full block is supported.
      local doc = component.doc(address, "setFluidInterfaceConfiguration") or ""
      if doc:find("side:number", 1, true) then
        panelSeen = true
      elseif not CONFIG.interfaceAddress
          or address == CONFIG.interfaceAddress then
        if hw.iface then
          return nil, "More than one ME Dual Interface is connected. Set "
            .. "CONFIG.interfaceAddress at the top of the script."
        end
        hw.iface = address
      end
    end
  end
  if not hw.iface then
    if panelSeen then
      return nil, "Found an ME Dual Interface panel. Use the full block "
        .. "version instead."
    end
    return nil, "No ME Dual Interface found. Place an adapter touching it and "
      .. "connect the adapter with cable."
  end

  if hasMethod(hw.iface, "getFluidsInNetwork") then
    hw.network = hw.iface
  else
    for address in component.list() do
      if hasMethod(address, "getFluidsInNetwork") then hw.network = address end
    end
  end
  if not hw.network then
    return nil, "Cannot read the ME network. Put an adapter on the ME "
      .. "Controller too."
  end

  local candidates, transposers, inspectError = {}, 0, nil
  for address in component.list("transposer", true) do
    if not CONFIG.transposerAddress or address == CONFIG.transposerAddress then
      transposers = transposers + 1
      local ifaceSide, tankSides = CONFIG.interfaceSide, {}
      for side = 0, 5 do
        local tanks, reason = tanksAt(address, side)
        if tanks and #tanks > 0 then
          if looksLikeInterface(tanks) then
            ifaceSide = ifaceSide or side
          elseif #tanks == 1
              and (not CONFIG.tankSide or CONFIG.tankSide == side) then
            tankSides[#tankSides + 1] = side
          end
        elseif reason == "not enabled in config" then
          inspectError = true
        end
      end
      if ifaceSide then
        candidates[#candidates + 1] =
          {address = address, ifaceSide = ifaceSide, tankSides = tankSides}
      end
    end
  end
  if transposers == 0 then
    return nil, "No transposer found. Connect it with OpenComputers cable."
  elseif inspectError then
    return nil, "allowItemStackInspection is disabled in the OpenComputers "
      .. "config, so tanks cannot be read."
  elseif #candidates == 0 then
    return nil, "The transposer is not touching the ME Dual Interface."
  elseif #candidates > 1 then
    return nil, "More than one transposer touches an ME Dual Interface. Set "
      .. "CONFIG.transposerAddress at the top of the script."
  end

  local found = candidates[1]
  if #found.tankSides == 0 then
    return nil, "The transposer is not touching a tank."
  elseif #found.tankSides > 1 then
    local names = {}
    for i, side in ipairs(found.tankSides) do
      names[i] = side .. " (" .. SIDE_NAMES[side] .. ")"
    end
    return nil, "The transposer touches several tanks, on sides "
      .. table.concat(names, ", ") .. ". Set CONFIG.tankSide at the top of "
      .. "the script."
  end
  hw.transposer = found.address
  hw.ifaceSide = found.ifaceSide
  hw.tankSide = found.tankSides[1]
  local rate = call(hw.transposer, "getFluidTransferRate")
  hw.rate = type(rate) == "number" and rate > 0 and rate or 16000
  hw.bus, hw.busNote = findBus()
  return true
end

local function readTank()
  local tanks, reason = tanksAt(hw.transposer, hw.tankSide)
  local tank = tanks and tanks[1]
  if not tank then return nil, reason or "the tank is missing" end
  return {
    name = tank.name,
    label = tank.name and clean(tank.label or tank.name),
    amount = tank.amount or 0,
    capacity = tank.capacity or 0,
  }
end

local function readFluids()
  local list, reason = call(hw.network, "getFluidsInNetwork")
  if type(list) ~= "table" then
    return nil, reason or "the ME network did not answer"
  end
  local fluids = {}
  for _, stack in ipairs(list) do
    if stack.name and (stack.amount or 0) > 0 then
      local label = clean(stack.label or stack.name)
      fluids[#fluids + 1] = {
        name = stack.name,
        label = label,
        amount = stack.amount,
        searchLabel = unicode.lower(label),
        searchName = unicode.lower(stack.name),
      }
    end
  end
  return fluids
end

local function amountInNetwork(name)
  local stack, reason = call(hw.network, "getFluidInNetwork", name)
  if type(stack) == "table" then return stack.amount or 0 end
  if reason then return nil, reason end
  return 0
end

----------------------------------------------------------- interface stocking --

-- What is configured is written to disk while a transfer runs, so that it can
-- be undone on the next start after a power cut or a closed computer.
local function saveState(slots, bus)
  local file = io.open(STATE_FILE, "w")
  if file then
    file:write(hw.iface, "\n", "slots ", table.concat(slots, " "), "\n")
    if bus then file:write(bus.address, " ", bus.side, "\n") end
    file:close()
  end
end

local function stopBus(bus)
  local ok, reason = call(bus.address, "setExportConfiguration", bus.side, 1)
  if not ok then return false, tostring(reason) end
  return true
end

local function cleanup(iface, slots, bus)
  local failure
  if bus then
    local ok, reason = stopBus(bus)
    if not ok then failure = "export bus: " .. reason end
  end
  for _, slot in ipairs(slots) do
    local ok, reason = call(iface, "setFluidInterfaceConfiguration", slot)
    if not ok then failure = "interface: " .. tostring(reason) end
  end
  if not failure and filesystem.exists(STATE_FILE) then
    filesystem.remove(STATE_FILE)
  end
  return not failure, failure
end

local function recoverState()
  local file = io.open(STATE_FILE, "r")
  if not file then return true end
  local iface, line = file:read("*l"), file:read("*l")
  local busLine = file:read("*l")
  file:close()
  if not iface then return true end
  local slots = {}
  for slot in (line or ""):gmatch("%d+") do
    slots[#slots + 1] = math.floor(tonumber(slot))
  end
  local bus
  local address, side = (busLine or ""):match("^(%S+) (%d)")
  if address then
    bus = {address = address, side = math.floor(tonumber(side))}
  end
  return cleanup(iface, slots, bus)
end

local function freeSlots()
  local free = {}
  for slot = 1, IFACE_SLOTS do
    local config, reason = call(hw.iface, "getFluidInterfaceConfiguration", slot)
    if reason then return nil, reason end
    if config == nil then free[#free + 1] = slot end
  end
  return free
end

-- Returns the zero-based index of an interface tank holding the fluid. Note
-- that transferFluid counts source tanks from 0, unlike the other calls.
local function findStocked(name)
  local tanks, reason = tanksAt(hw.transposer, hw.ifaceSide)
  if not tanks then return nil, reason end
  for i, tank in ipairs(tanks) do
    if tank.name == name and (tank.amount or 0) > 0 then return i - 1 end
  end
end

-- Moves up to `target` liters. `onProgress(moved)` may return true to cancel.
local function runTransfer(name, target, onProgress)
  local moved, failure = 0, nil
  local lastMove = computer.uptime()
  -- The transposer pauses the computer for amount / rate, so moving about one
  -- second's worth at a time keeps the screen and the cancel key responsive.
  local chunk = math.max(1000, math.floor(math.min(hw.rate, INT_MAX)))

  while moved < target do
    local source, reason = findStocked(name)
    if source then
      local count = math.floor(math.min(chunk, target - moved))
      local ok, amount = call(hw.transposer, "transferFluid",
        hw.ifaceSide, hw.tankSide, count, source)
      if ok and type(amount) == "number" and amount > 0 then
        moved = moved + amount
        lastMove = computer.uptime()
      elseif ok == nil then
        reason = amount
      else
        reason = "the tank is not accepting the fluid. Check that its output "
          .. "is facing away from the transposer and that no cover blocks it"
      end
    end
    if onProgress(moved) then failure = "canceled" break end
    if moved < target and computer.uptime() - lastMove > CONFIG.stallTimeout then
      failure = reason or "the ME network stopped supplying the fluid. Check "
        .. "that the interface is powered and has a channel"
      break
    end
  end
  return moved, failure
end

-- Lets the export bus move the bulk of `target`, stopping short of it.
-- Returns the liters that arrived, a failure that must stop the whole transfer,
-- and a note if the bus did not work but the transposer can carry on.
local function runBus(bus, name, target, before, onProgress)
  local moved, failure, note = 0, nil, nil
  local step = CONFIG.busMaxStep
  local measured = 0
  local ok, reason = call(bus.address, "setExportConfiguration", bus.side, 1,
    {name = name})
  if not ok then
    return 0, nil, "The export bus was not used: " .. tostring(reason) .. "."
  end

  local lastMove = computer.uptime()
  while true do
    local tank, why = readTank()
    if not tank then failure = "cannot read the tank: " .. why break end
    local level = tank.amount - before
    if level > moved then
      -- Once a real step has been seen, use its size for the safety margin.
      measured = math.max(measured, level - moved)
      step = measured
      moved = level
      lastMove = computer.uptime()
    elseif level < moved then
      moved = level
      failure = "something else is draining the tank (auto-output?)"
      break
    end
    -- Two steps, because one more can happen while the bus is being stopped.
    if target - moved <= step * 2 then break end
    if onProgress(moved, "bus") then failure = "canceled" break end
    if computer.uptime() - lastMove > CONFIG.busTimeout then
      note = "The export bus stopped moving fluid, so the transposer took "
        .. "over. Check that the bus faces the tank, is powered and has a "
        .. "channel."
      break
    end
  end

  ok, reason = stopBus(bus)
  if not ok then
    return moved, "could not stop the export bus (" .. reason .. "). Clear or "
      .. "remove it by hand now"
  end

  -- With the bus off the level must hold still. GT auto-output runs once per
  -- second, so watch for a little longer than that.
  local tank, why = readTank()
  if not tank then return moved, "cannot read the tank: " .. why end
  moved = tank.amount - before
  if failure then return moved, failure end
  local settled = computer.uptime() + 1.5
  while computer.uptime() < settled do
    if onProgress(moved, "bus") then return moved, "canceled" end
  end
  tank, why = readTank()
  if not tank then return moved, "cannot read the tank: " .. why end
  if tank.amount - before ~= moved then
    return tank.amount - before,
      "something else is filling or draining the tank (auto-output?)"
  end
  return moved, nil, note
end

-- Sends `excess` liters from the tank back into the ME network. Returns how
-- much went back.
local function sendBack(excess, onProgress)
  local returned, lastMove = 0, computer.uptime()
  local chunk = math.max(1000, math.floor(math.min(hw.rate, INT_MAX)))
  while returned < excess do
    local ok, amount = call(hw.transposer, "transferFluid", hw.tankSide,
      hw.ifaceSide, math.floor(math.min(chunk, excess - returned)))
    if ok and type(amount) == "number" and amount > 0 then
      returned = returned + amount
      lastMove = computer.uptime()
    end
    if onProgress(returned) then return returned, "canceled" end
    if returned < excess
        and computer.uptime() - lastMove > CONFIG.stallTimeout then
      return returned, "the export bus moved too much and the excess could "
        .. "not be returned to the ME network"
    end
  end
  return returned
end

local function transfer(name, target, onProgress)
  local before, reason = readTank()
  if not before then return {moved = 0, failure = reason} end
  local free
  free, reason = freeSlots()
  if not free then return {moved = 0, failure = reason} end
  if #free == 0 then
    return {moved = 0, failure = "all " .. IFACE_SLOTS .. " fluid slots of the "
      .. "ME Dual Interface are configured. Clear at least one"}
  end

  local moved, failure, note = 0, nil, nil
  local used = {}
  local bus = target > CONFIG.busMaxStep * 2 and hw.bus or nil
  if bus then
    local problem = busProblem(bus)
    if problem then
      note = "The export bus was not used: " .. problem .. "."
      bus = nil
    end
  end

  local ok, crash = pcall(function()
    if bus then
      saveState(used, bus)
      moved, failure, note = runBus(bus, name, target, before.amount,
        function(amount, phase)
          moved = amount
          return onProgress(amount, phase)
        end)
      if failure then return end
      if moved > target then
        local over = moved
        local returned
        returned, failure = sendBack(over - target, function(amount)
          moved = over - amount
          return onProgress(moved, "return")
        end)
        moved = over - returned
        return
      end
    end

    -- More slots means a bigger buffer, which only matters for large amounts.
    local base = moved
    local remaining = target - base
    local wanted = math.min(#free, math.ceil(remaining / IFACE_SLOT_CAPACITY))
    for i = 1, wanted do used[i] = free[i] end
    saveState(used, bus)
    for _, slot in ipairs(used) do
      local set, why = call(hw.iface, "setFluidInterfaceConfiguration", slot,
        {name = name})
      if not set then
        failure = "could not configure the interface: " .. tostring(why)
        return
      end
    end
    local amount
    amount, failure = runTransfer(name, remaining, function(part)
      moved = base + part
      return onProgress(moved, "exact")
    end)
    moved = base + amount
  end)
  if not ok then failure = tostring(crash) end

  local cleared, clearReason = cleanup(hw.iface, used, bus)
  local result = {moved = moved, failure = failure, warning = note}
  if not cleared then
    result.warning = "Could not clear the configuration of the "
      .. tostring(clearReason) .. ". Clear it by hand."
  end
  local after = readTank()
  if after then
    result.tank = after
    local change = after.amount - before.amount
    if change ~= moved and cleared then
      result.warning = "The tank changed by " .. commas(change)
        .. " L, not " .. commas(moved) .. " L. Something else is filling or "
        .. "draining it (auto-output?)."
    end
  end
  return result
end

-------------------------------------------------------------------------- ui --

local gpu = component.isAvailable("gpu") and component.gpu or nil
local width, height, colors

local function setupScreen()
  width, height = gpu.getViewport()
  if gpu.getDepth() == 1 then
    colors = {text = 0xFFFFFF, dim = 0xFFFFFF, accent = 0xFFFFFF,
      warn = 0xFFFFFF, bad = 0xFFFFFF, good = 0xFFFFFF, back = 0x000000,
      barText = 0x000000, bar = 0xFFFFFF, empty = 0x000000}
  else
    colors = {text = 0xFFFFFF, dim = 0xAAAAAA, accent = 0x66CCFF,
      warn = 0xFFCC33, bad = 0xFF3333, good = 0x33CC33, back = 0x000000,
      barText = 0xFFFFFF, bar = 0x336699, empty = 0x333333}
  end
end

local function fit(text, columns)
  if columns <= 0 then return "" end
  local length = unicode.wlen(text)
  if length > columns then
    -- wtrunc keeps strictly fewer columns than the number it is given.
    text = unicode.wtrunc(text, columns) .. "~"
    length = unicode.wlen(text)
  end
  return text .. (" "):rep(columns - length)
end

local function line(y, text, color, background)
  if y < 1 or y > height then return end
  gpu.setForeground(color or colors.text)
  gpu.setBackground(background or colors.back)
  gpu.set(1, y, fit(" " .. (text or ""), width))
end

local function wrap(text, columns)
  local lines, current = {}, ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif unicode.wlen(current) + 1 + unicode.wlen(word) <= columns then
      current = current .. " " .. word
    else
      lines[#lines + 1] = current
      current = word
    end
  end
  lines[#lines + 1] = current
  return lines
end

local function paragraph(y, text, color)
  for _, part in ipairs(wrap(text, width - 2)) do
    line(y, part, color)
    y = y + 1
  end
  return y
end

local function clearFrom(y)
  gpu.setBackground(colors.back)
  gpu.setForeground(colors.text)
  if y <= height then gpu.fill(1, y, width, height - y + 1, " ") end
end

local function header(title)
  line(1, title, colors.barText, colors.bar)
end

local QUIT = {} -- thrown to leave the program from any screen

local function pull(timeout)
  local signal = table.pack(event.pull(timeout))
  if signal[1] == "interrupted" then error(QUIT, 0) end
  if signal[1] == "key_down" and signal[4] == keyboard.keys.q
      and keyboard.isControlDown() then
    error(QUIT, 0)
  end
  return table.unpack(signal, 1, signal.n)
end

local function waitKey()
  while true do
    local name, _, char, code = pull()
    if name == "key_down" then return char, code end
  end
end

local function drawTank(y, tank, reason)
  if not tank then
    line(y, "!! TANK: " .. tostring(reason), colors.bad)
  elseif tank.amount > 0 then
    line(y, "!! WARNING: tank already contains " .. commas(tank.amount)
      .. " L of " .. tank.label, colors.warn)
  elseif tank.name then
    line(y, "Tank: empty, but locked to " .. tank.label, colors.warn)
  else
    line(y, "Tank: empty (" .. commas(tank.capacity) .. " L)", colors.good)
  end
end

-- Applies a typed or pasted character to a text field. Returns the new text,
-- or nil if the event was not an edit.
local function editText(text, name, char, code)
  if name == "clipboard" then
    return text .. tostring(char):gsub("[%c]", "")
  end
  if code == keyboard.keys.back then
    return unicode.sub(text, 1, math.max(0, unicode.len(text) - 1))
  elseif code == keyboard.keys.delete then
    return ""
  elseif char and char >= 32 and char ~= 127
      and not keyboard.isControlDown() then
    return text .. unicode.char(char)
  end
end

local function pickFluid(query)
  local top = 6
  local rows = height - top
  local fluids, reason, matches, tank, tankReason
  local selected, offset = 1, 0

  local function refilter()
    matches = search(fluids or {}, query)
    selected, offset = 1, 0
  end

  local function reload()
    fluids, reason = readFluids()
    tank, tankReason = readTank()
    refilter()
  end

  local function draw()
    drawTank(2, tank, tankReason)
    if hw.bus then
      line(3, "Fast mode: export bus found", colors.dim)
    elseif hw.busNote then
      line(3, "Export bus not used: " .. hw.busNote, colors.warn)
    else
      line(3, "")
    end
    line(4, "Search: " .. query .. "_", colors.accent)
    line(5, fluids and string.format("%d of %d fluids", #matches, #fluids)
      or "!! " .. tostring(reason), fluids and colors.dim or colors.bad)
    if selected <= offset then offset = selected - 1 end
    if selected > offset + rows then offset = selected - rows end
    for row = 1, rows do
      local fluid = matches[offset + row]
      if fluid then
        local amount = commas(fluid.amount) .. " L"
        local text = fit(fluid.label .. "  [" .. fluid.name .. "]",
          width - #amount - 4) .. " " .. amount
        local active = offset + row == selected
        line(top + row - 1, (active and ">" or " ") .. text,
          active and colors.barText or colors.text,
          active and colors.bar or colors.back)
      else
        line(top + row - 1, "")
      end
    end
    line(height, "Type to search  Up/Down  Enter: select  Tab: refresh  "
      .. "Ctrl+Q: quit", colors.dim)
  end

  header("AE2 fluid export")
  reload()
  draw()
  local nextPoll = computer.uptime() + 2
  while true do
    local name, _, a, b, c = pull(math.max(0, nextPoll - computer.uptime()))
    local dirty = false
    local function move(delta)
      selected = math.max(1, math.min(#matches, selected + delta))
      dirty = true
    end
    if name == "key_down" then
      local keys = keyboard.keys
      if b == keys.up then move(-1)
      elseif b == keys.down then move(1)
      elseif b == keys.pageUp then move(-rows)
      elseif b == keys.pageDown then move(rows)
      elseif b == keys.tab then reload() dirty = true
      elseif b == keys.enter or b == keys.numpadenter then
        if matches[selected] then return matches[selected], query end
      else
        local text = editText(query, name, a, b)
        if text and text ~= query then query = text refilter() dirty = true end
      end
    elseif name == "clipboard" then
      query = editText(query, name, a)
      refilter()
      dirty = true
    elseif name == "scroll" then
      move(c > 0 and -3 or 3)
    elseif name == "touch" and b >= top and b < top + rows then
      local index = offset + b - top + 1
      if matches[index] then
        if index == selected then return matches[index], query end
        selected = index
        dirty = true
      end
    end
    if computer.uptime() >= nextPoll then
      tank, tankReason = readTank()
      drawTank(2, tank, tankReason)
      nextPoll = computer.uptime() + 2
    end
    if dirty then draw() end
  end
end

-- Returns a blocking reason, or nil if the transfer can go ahead.
local function checkTransfer(fluid, amount, tank, available)
  if tank.capacity >= INT_MAX then
    return "The tank is set to void fluid, so an exact amount cannot be "
      .. "guaranteed. Turn off both void buttons in the tank's GUI."
  elseif tank.name and tank.name ~= fluid.name then
    if tank.amount > 0 then
      return "The tank holds a different fluid (" .. tank.label .. "). Empty "
        .. "it first."
    end
    return "The tank is locked to " .. tank.label .. ". Unlock it first."
  elseif amount and amount > tank.capacity - tank.amount then
    return "Not enough room. The tank has space for "
      .. commas(tank.capacity - tank.amount) .. " L."
  elseif amount and amount > available then
    return "The ME network only has " .. commas(available) .. " L."
  end
end

-- Returns the amount, or nil to go back to the list.
local function pickAmount(fluid)
  local text, message = "", nil
  header("Amount to export")
  clearFrom(2)
  while true do
    local tank, tankReason = readTank()
    local available, networkReason = amountInNetwork(fluid.name)
    local amount, parseReason = parseAmount(text)
    local problem
    if not tank then
      problem = "Cannot read the tank: " .. tostring(tankReason)
    elseif not available then
      problem = "Cannot read the ME network: " .. tostring(networkReason)
    else
      problem = checkTransfer(fluid, amount, tank, available)
    end

    clearFrom(2)
    drawTank(2, tank, tankReason)
    line(4, "Fluid:     " .. fluid.label .. "  [" .. fluid.name .. "]")
    line(5, "In ME:     " .. (available and commas(available) .. " L" or "?"))
    if tank then
      line(6, "Tank room: " .. commas(math.max(0, tank.capacity - tank.amount))
        .. " L")
    end
    line(8, "Amount (L): " .. text .. "_", colors.accent)
    if amount then
      local fast = hw.bus and amount > CONFIG.busMaxStep * 2
      line(9, "= " .. commas(amount) .. " L, " .. (fast and "using the "
        .. "export bus" or "about " .. duration(amount / hw.rate)), colors.dim)
    end
    if problem then
      paragraph(11, "!! " .. problem, colors.bad)
    elseif message then
      paragraph(11, message, colors.warn)
    end
    line(height, "k/m/g suffixes work  Enter: continue  Tab: back  "
      .. "Ctrl+Q: quit", colors.dim)

    local name, _, a, b = pull(2)
    if name == "key_down" and b == keyboard.keys.tab then
      return nil
    elseif name == "key_down"
        and (b == keyboard.keys.enter or b == keyboard.keys.numpadenter) then
      if amount and not problem then return amount end
      message = parseReason
    elseif name == "key_down" or name == "clipboard" then
      local edited = editText(text, name, a, b)
      if edited then
        text = edited:gsub("[^%d%.,_kKmMgGlL]", "")
        message = nil
      end
    end
  end
end

local function confirm(fluid, amount)
  local tank, reason = readTank()
  header("Confirm")
  clearFrom(2)
  if not tank then
    paragraph(3, "!! Cannot read the tank: " .. tostring(reason), colors.bad)
    line(height, "Press any key to go back", colors.dim)
    waitKey()
    return false
  end
  local y = 3
  if tank.amount > 0 then
    y = paragraph(y, "!! WARNING: the tank already contains "
      .. commas(tank.amount) .. " L of " .. tank.label .. ".", colors.warn)
    y = paragraph(y, "The new fluid will be added on top, for a total of "
      .. commas(tank.amount + amount) .. " L.", colors.warn) + 1
  end
  y = paragraph(y, "Export exactly " .. commas(amount) .. " L of "
    .. fluid.label .. "?")
  line(y + 1, "Y: start    N: back", colors.accent)
  clearFrom(y + 2)
  while true do
    local char = waitKey()
    if char == 121 or char == 89 then return true end
    if char == 110 or char == 78 then return false end
  end
end

local function export(fluid, amount)
  -- Conditions may have changed while the confirmation was open.
  local tank, reason = readTank()
  local available, networkReason = amountInNetwork(fluid.name)
  local problem
  if not tank then
    problem = "Cannot read the tank: " .. tostring(reason)
  elseif not available then
    problem = "Cannot read the ME network: " .. tostring(networkReason)
  else
    problem = checkTransfer(fluid, amount, tank, available)
  end

  local result
  local quit = false
  if problem then
    result = {moved = 0, failure = problem}
  else
    header("Exporting " .. fluid.label)
    clearFrom(2)
    line(height, "C: cancel", colors.dim)
    result = transfer(fluid.name, amount, function(moved, phase)
      local fraction = math.max(0, math.min(1, moved / amount))
      local filled = math.floor((width - 2) * fraction)
      line(4, commas(moved) .. " / " .. commas(amount) .. " L  ("
        .. string.format("%.1f", math.floor(fraction * 1000) / 10) .. "%)")
      gpu.setBackground(colors.bar)
      if filled > 0 then
        gpu.fill(2, 6, filled, 1, gpu.getDepth() == 1 and "#" or " ")
      end
      gpu.setBackground(colors.empty)
      if filled < width - 2 then
        gpu.fill(2 + filled, 6, width - 2 - filled, 1,
          gpu.getDepth() == 1 and "." or " ")
      end
      if phase == "return" then
        line(8, "Returning the excess to the ME network...", colors.dim)
      elseif moved <= 0 then
        line(8, "Waiting for the ME network...", colors.dim)
      elseif phase == "bus" then
        line(8, "Export bus is moving the bulk...", colors.dim)
      else
        line(8, "Transposer, time left: about "
          .. duration((amount - moved) / hw.rate), colors.dim)
      end
      -- Quitting must not skip the cleanup in transfer(), so treat it as a
      -- cancel here and leave the program afterwards.
      local ok, name, _, char = pcall(pull, 0.05)
      if not ok then
        if name == QUIT then quit = true return true end
        error(name, 0)
      end
      return name == "key_down" and (char == 99 or char == 67)
    end)
  end
  if quit then error(QUIT, 0) end

  header("Result")
  clearFrom(2)
  local y = 3
  if not result.failure and result.moved == amount then
    y = paragraph(y, "Done. Exported exactly " .. commas(result.moved)
      .. " L of " .. fluid.label .. ".", colors.good)
  else
    y = paragraph(y, "!! Stopped after " .. commas(result.moved) .. " of "
      .. commas(amount) .. " L: " .. tostring(result.failure):gsub("%.$", "") .. ".",
      colors.bad)
  end
  if result.warning then
    y = paragraph(y + 1, "!! " .. result.warning, colors.warn)
  end
  if result.tank and result.tank.name then
    paragraph(y + 1, "The tank now holds " .. commas(result.tank.amount)
      .. " L of " .. result.tank.label .. ".")
  end
  line(height, "Press any key to continue", colors.dim)
  waitKey()
end

local function runUi()
  local query = ""
  while true do
    local fluid
    fluid, query = pickFluid(query)
    local amount = pickAmount(fluid)
    if amount and confirm(fluid, amount) then
      export(fluid, amount)
      query = ""
    end
  end
end

---------------------------------------------------------------- diagnostics --

local function diagnose()
  local ok, reason = detect()
  print("Setup: " .. (ok and "OK" or tostring(reason)))
  for address, kind in component.list() do
    if kind == "transposer" or hasMethod(address, "getFluidsInNetwork")
        or hasMethod(address, "setFluidInterfaceConfiguration") then
      print(address:sub(1, 8) .. " " .. kind
        .. (hasMethod(address, "getFluidsInNetwork") and " +network" or "")
        .. (hasMethod(address, "setFluidInterfaceConfiguration")
          and " +fluidconfig" or ""))
    end
    if kind == "transposer" then
      print("  rate " .. tostring(call(address, "getFluidTransferRate")))
      for side = 0, 5 do
        local tanks, why = tanksAt(address, side)
        if tanks and #tanks > 0 then
          print(string.format("  %d %-5s: %d tank(s), capacity %s, %s %s", side,
            SIDE_NAMES[side], #tanks, tostring(tanks[1].capacity),
            tostring(tanks[1].amount), tostring(tanks[1].name)))
        elseif why and why ~= "no tank" then
          print(string.format("  %d %-5s: %s", side, SIDE_NAMES[side], why))
        end
      end
    end
  end
  print("Export bus: " .. (hw.bus and "ready, " .. hw.bus.address:sub(1, 8)
    .. " side " .. hw.bus.side .. " (" .. SIDE_NAMES[hw.bus.side] .. ")"
    or hw.busNote or "none (optional)"))
  if hw.network then
    local fluids, why = readFluids()
    print("Fluids in ME: " .. (fluids and #fluids or tostring(why)))
  end
end

------------------------------------------------------------------------ main --

local arguments = {...}
if arguments[1] == "diag" then
  diagnose()
  return
end

if not gpu then
  io.stderr:write("This program needs a graphics card and a screen.\n")
  return
end

-- Undo leftovers first: an export bus left running looks like a configured one.
local recovered, recoverReason = recoverState()
if not recovered then
  io.stderr:write("The last export was interrupted and could not be undone ("
    .. tostring(recoverReason) .. ").\nClear the export bus and interface "
    .. "fluid slots by hand, then delete " .. STATE_FILE .. "\n")
  return
end

local ready, problem = detect()
if not ready then
  io.stderr:write(problem .. "\n")
  io.stderr:write("Run 'fluidexport diag' to see what is connected.\n")
  return
end

setupScreen()
term.clear()
term.setCursorBlink(false)
local ok, failure = pcall(runUi)
gpu.setForeground(0xFFFFFF)
gpu.setBackground(0x000000)
term.clear()
term.setCursorBlink(true)
if not ok and failure ~= QUIT then
  io.stderr:write(tostring(failure) .. "\n")
end

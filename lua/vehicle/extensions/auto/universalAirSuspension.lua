local M = {}

local clamp = clamp
local PSI_TO_PA = 6894.757293178
local MIN_PSI = 1
local MAX_PSI = 400
local RATE = 82.5

local bags = {}
local airbags = nil
local autoLevel = nil
local groups = {front = {}, rear = {}, all = {}}
local hold = {front = 0, rear = 0}
local enabled = false
local direct = false
local saveTimer = 0
local holdFrames = 0
local lastMessage = ""
local messageTimer = 0
local spawnPressure = 200
local soundUp = nil
local soundDown = nil
local soundPlaying = 0
local playSounds
local initSounds
local saveRide
local restoreRide
local requestSavedRide

local function addGroup(axle, name)
  if not name or name == "" then
    return
  end
  local list = groups[axle]
  for _, existing in ipairs(list) do
    if existing == name then
      return
    end
  end
  list[#list + 1] = name
  if axle ~= "all" then
    local found = false
    for _, existing in ipairs(groups.all) do
      if existing == name then
        found = true
        break
      end
    end
    if not found then
      groups.all[#groups.all + 1] = name
    end
  end
end

local function classifyGroup(name)
  local text = string.lower(tostring(name or ""))
  if text:find("front", 1, true) then
    return "front"
  end
  if text:find("rear", 1, true) then
    return "rear"
  end
  return "all"
end

local function scanGroups(section)
  if type(section) ~= "table" then
    return
  end
  for _, row in pairs(section) do
    if type(row) == "table" then
      local name = row.groupName or row.controlGroupName or row.beamGroup
      if name then
        addGroup(classifyGroup(name), name)
      end
    end
  end
end

local function findAirbags()
  if not controller then
    return nil
  end
  local named = controller.getController("airbags")
  if named and named.setBeamMomentaryIncrease then
    return named
  end
  if controller.getControllersByType then
    local list = controller.getControllersByType("pneumatics")
    for _, item in ipairs(list) do
      if item and item.setBeamMomentaryIncrease then
        return item
      end
    end
  end
  return nil
end

local function findAutoLevel()
  if not controller then
    return nil
  end
  local named = controller.getController("airSuspension") or controller.getController("autoLevelSuspension")
  if named and named.setAdjustmentRate then
    return named
  end
  if controller.getControllersByType then
    local list = controller.getControllersByType("pneumatics/autoLevelSuspension")
    if list[1] and list[1].setAdjustmentRate then
      return list[1]
    end
  end
  return nil
end

local function groupsFor(axle)
  if axle == "all" then
    if #groups.all > 0 then
      return groups.all
    end
    return {"frontAxle", "rearAxle"}
  end
  if #groups[axle] > 0 then
    return groups[axle]
  end
  return {axle == "front" and "frontAxle" or "rearAxle"}
end

local function axlePressure(axle)
  local sum, count = 0, 0
  for _, bag in ipairs(bags) do
    if axle == "all" or bag.axle == axle then
      sum = sum + bag.pressure
      count = count + 1
    end
  end
  if count == 0 then
    return 0
  end
  return sum / count
end

local function applyBag(bag)
  local basePre = bag.basePre or 0.75
  if bag.pressure < bag.defaultPressure then
    local drop = 1 - bag.pressure / math.max(bag.defaultPressure, 1)
    obj:setPrecompressionRatio(bag.cid, math.max(0.28, basePre * (1 - drop * 0.62)))
  else
    obj:setPrecompressionRatio(bag.cid, basePre)
  end
  obj:setBeamPressureRel(bag.cid, bag.pressure * PSI_TO_PA, MAX_PSI * PSI_TO_PA, 0, 0)
end

local function applyAxle(axle)
  for _, bag in ipairs(bags) do
    if axle == "all" or bag.axle == axle then
      applyBag(bag)
    end
  end
end

local function showMessage(text, ttl)
  lastMessage = text
  guihooks.message(text, ttl or 2, "universalAirSuspension")
end

local function axleLabel(axle)
  if axle == "front" then
    return "перед"
  end
  if axle == "rear" then
    return "зад"
  end
  return "вся машина"
end

local function reportAxle(axle, moving)
  local psi = math.floor(axlePressure(axle) + 0.5)
  local text
  if moving > 0 then
    text = string.format("Пневмоподвеска: %s поднимается, %d psi", axleLabel(axle), psi)
  elseif moving < 0 then
    text = string.format("Пневмоподвеска: %s опускается, %d psi", axleLabel(axle), psi)
  else
    text = string.format("Пневмоподвеска: %s %d psi", axleLabel(axle), psi)
  end
  showMessage(text, moving ~= 0 and 1.2 or 2)
end

local function setNativeHold(axle, direction)
  local names = groupsFor(axle)
  if autoLevel then
    if direction == 0 then
      autoLevel.stopAdjusting(names, true)
    else
      autoLevel.setAdjustmentRate(names, direction)
    end
    return
  end
  if airbags then
    airbags.setBeamMomentaryIncrease(names, direction > 0)
    airbags.setBeamMomentaryDecrease(names, direction < 0)
  end
end

local function setHold(axle, direction)
  if not enabled then
    return
  end

  if axle == "all" then
    setHold("front", direction)
    setHold("rear", direction)
    return
  end

  hold[axle] = direction
  if direct then
    if direction ~= 0 then
      reportAxle(axle, direction)
    else
      if hold.front == 0 and hold.rear == 0 then
        playSounds(0)
      end
      saveRide()
      reportAxle(axle, 0)
    end
  else
    setNativeHold(axle, direction)
  end
end

local function resetAxle(axle)
  if not enabled then
    return
  end
  if axle == "all" then
    resetAxle("front")
    resetAxle("rear")
    return
  end

  hold[axle] = 0
  if direct then
    for _, bag in ipairs(bags) do
      if bag.axle == axle then
        bag.pressure = bag.defaultPressure
        applyBag(bag)
      end
    end
    saveRide()
    reportAxle(axle, 0)
  else
    if autoLevel then
      autoLevel.stopAdjusting(groupsFor(axle), false)
    end
    if airbags and airbags.setBeamDefault then
      airbags.setBeamDefault(groupsFor(axle), true)
    end
  end
end

local function collectBags()
  bags = {}
  if not v.data or not v.data.beams then
    return
  end

  for i = 0, tableSizeC(v.data.beams) - 1 do
    local beam = v.data.beams[i]
    if beam and (beam.uasAirbag or (type(beam.name) == "string" and beam.name:find("uas_airbag_", 1, true))) then
      local axle = beam.uasAxle
      if axle ~= "front" and axle ~= "rear" then
        local wheelName = tostring(beam.name or "")
        axle = (wheelName:find("_F", 1, true) or wheelName:find("FL", 1, true) or wheelName:find("FR", 1, true)) and "front" or "rear"
      end
      bags[#bags + 1] = {
        cid = beam.cid or i,
        axle = axle,
        defaultPressure = spawnPressure,
        pressure = spawnPressure,
        basePre = beam.beamPrecompression or ((axle == "front") and 0.7 or 0.8),
        name = beam.name
      }
    end
  end
end

playSounds = function(direction)
  if direction == soundPlaying then
    return
  end
  if soundUp then obj:stopSFX(soundUp) end
  if soundDown then obj:stopSFX(soundDown) end
  soundPlaying = direction
  if direction > 0 and soundUp then
    obj:setVolume(soundUp, 0.16)
    obj:cutSFX(soundUp)
    obj:playSFX(soundUp)
  elseif direction < 0 and soundDown then
    obj:setVolume(soundDown, 0.14)
    obj:cutSFX(soundDown)
    obj:playSFX(soundDown)
  end
end

initSounds = function()
  local node = 0
  if v.data and v.data.wheels and v.data.wheels[0] then
    node = v.data.wheels[0].node1 or 0
  end
  soundUp = obj:createSFXSource("event:>Vehicle>Pneumatics>Suspension_Up", "AudioDefaultLoop3D", "uas_susp_up", node)
  soundDown = obj:createSFXSource("event:>Vehicle>Pneumatics>Suspension_Down", "AudioDefaultLoop3D", "uas_susp_down", node)
end

saveRide = function()
  if not direct then
    return
  end
  obj:queueGameEngineLua(string.format(
    "if extensions.universalAirSuspension and extensions.universalAirSuspension.saveRide then extensions.universalAirSuspension.saveRide(%d, %.3f, %.3f) end",
    obj:getID(), axlePressure("front"), axlePressure("rear")
  ))
end

requestSavedRide = function()
  obj:queueGameEngineLua(string.format(
    "if extensions.universalAirSuspension and extensions.universalAirSuspension.requestRide then extensions.universalAirSuspension.requestRide(%d) end",
    obj:getID()
  ))
end

restoreRide = function(frontPsi, rearPsi)
  if not direct then
    return
  end
  for _, bag in ipairs(bags) do
    if bag.axle == "front" and frontPsi and frontPsi >= 0 then
      bag.pressure = clamp(frontPsi, MIN_PSI, MAX_PSI)
    elseif bag.axle == "rear" and rearPsi and rearPsi >= 0 then
      bag.pressure = clamp(rearPsi, MIN_PSI, MAX_PSI)
    end
  end
  applyAxle("all")
  holdFrames = 90
end

local function applySpawnPressure()
  if not direct then
    return
  end
  for _, bag in ipairs(bags) do
    bag.pressure = spawnPressure
    bag.defaultPressure = spawnPressure
    applyBag(bag)
  end
  holdFrames = 90
end

local function setup()
  groups = {front = {}, rear = {}, all = {}}
  hold.front, hold.rear = 0, 0
  airbags = findAirbags()
  autoLevel = findAutoLevel()
  collectBags()

  if v.data then
    scanGroups(v.data.airbagBeamData)
    if v.data.controller then
      for _, cfg in pairs(v.data.controller) do
        if type(cfg) == "table" and type(cfg.actuatorGroups) == "string" then
          scanGroups(v.data[cfg.actuatorGroups])
        end
      end
    end
  end

  if #groups.front == 0 and #groups.rear == 0 and airbags then
    addGroup("front", "frontAxle")
    addGroup("rear", "rearAxle")
  end

  direct = #bags > 0
  enabled = direct or airbags ~= nil or autoLevel ~= nil

  if direct then
    applyAxle("all")
    holdFrames = 90
    log("I", "universalAirSuspension", string.format("Direct airbags ready: %d", #bags))
    for _, bag in ipairs(bags) do
      log("I", "universalAirSuspension", string.format("bag %s cid=%s axle=%s psi=%.1f", tostring(bag.name), tostring(bag.cid), bag.axle, bag.pressure))
    end
  elseif enabled then
    log("I", "universalAirSuspension", string.format(
      "Native controls ready, airbags=%s autolevel=%s front=%d rear=%d",
      tostring(airbags ~= nil), tostring(autoLevel ~= nil), #groups.front, #groups.rear
    ))
  else
    log("W", "universalAirSuspension", "No pneumatic suspension on this vehicle")
  end
end

local function updateGFX(dt)
  if not direct then
    return
  end

  if holdFrames > 0 then
    holdFrames = holdFrames - 1
    applyAxle("all")
  end

  local function axleStillMoving(axle, direction)
    if direction == 0 then
      return false
    end
    for _, bag in ipairs(bags) do
      if bag.axle == axle then
        if direction > 0 and bag.pressure < MAX_PSI - 0.15 then
          return true
        end
        if direction < 0 and bag.pressure > MIN_PSI + 0.15 then
          return true
        end
      end
    end
    return false
  end

  local movingFront = hold.front
  local movingRear = hold.rear
  local frontMoves = axleStillMoving("front", movingFront)
  local rearMoves = axleStillMoving("rear", movingRear)
  local moving = 0
  if (frontMoves and movingFront > 0) or (rearMoves and movingRear > 0) then
    moving = 1
  elseif (frontMoves and movingFront < 0) or (rearMoves and movingRear < 0) then
    moving = -1
  end
  playSounds(moving)

  if movingFront == 0 and movingRear == 0 then
    return
  end

  for _, bag in ipairs(bags) do
    local direction = hold[bag.axle] or 0
    if direction ~= 0 then
      bag.pressure = clamp(bag.pressure + direction * RATE * dt, MIN_PSI, MAX_PSI)
      applyBag(bag)
    end
  end

  saveTimer = saveTimer + dt
  if saveTimer >= 0.35 then
    saveTimer = 0
    saveRide()
  end

  messageTimer = messageTimer + dt
  if messageTimer >= 0.25 then
    messageTimer = 0
    if movingFront ~= 0 then
      reportAxle("front", movingFront)
    end
    if movingRear ~= 0 then
      reportAxle("rear", movingRear)
    end
  end
end

local function onExtensionLoaded()
  setup()
  initSounds()
end

local function onReset()
  hold.front, hold.rear = 0, 0
  playSounds(0)
  if direct then
    -- R calls this before beamstate.reset, so keep reapplying the current ride.
    -- Saved pressure is restored by the game-engine reset hook, not by a menu spawn.
    applyAxle("all")
    holdFrames = 90
  else
    if airbags then
      airbags.setBeamMomentaryIncrease(groupsFor("all"), false)
      airbags.setBeamMomentaryDecrease(groupsFor("all"), false)
    end
    if autoLevel then
      autoLevel.stopAdjusting(groupsFor("all"), true)
    end
  end
end

M.onExtensionLoaded = onExtensionLoaded
M.onReset = onReset
M.updateGFX = updateGFX
M.raiseFront = function(active) setHold("front", active and 1 or 0) end
M.lowerFront = function(active) setHold("front", active and -1 or 0) end
M.resetFront = function() resetAxle("front") end
M.raiseRear = function(active) setHold("rear", active and 1 or 0) end
M.lowerRear = function(active) setHold("rear", active and -1 or 0) end
M.resetRear = function() resetAxle("rear") end
M.raiseAll = function(active) setHold("all", active and 1 or 0) end
M.lowerAll = function(active) setHold("all", active and -1 or 0) end
M.resetAll = function() resetAxle("all") end
M.restoreRide = restoreRide
M.applySpawnPressure = applySpawnPressure

if controller and v and v.data then
  setup()
  if not soundUp then
    initSounds()
  end
end

return M

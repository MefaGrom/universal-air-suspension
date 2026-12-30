local M = {}

local abs = math.abs
local min = math.min
local max = math.max
local sqrt = math.sqrt

local BEAM_NORMAL = 0
local BEAM_PRESSURED = 3
local BEAM_LBEAM = 4
local BEAM_BROKEN = 5
local BEAM_SUPPORT = 7

local DEFAULT_PSI = 200
local MIN_PSI = 1
local MAX_PSI = 400
local MEDIUM_HEIGHT = 50
local MEDIUM_STIFFNESS = 70
local PSI_TO_PA = 6894.757293178
local GRAVITY = 9.81

local savedRide = {}

local function clampValue(value, minValue, maxValue)
  if value < minValue then return minValue end
  if value > maxValue then return maxValue end
  return value
end

local function nodeOf(vehicle, id)
  if not vehicle.nodes or id == nil then
    return nil
  end
  local node = vehicle.nodes[id]
  if node then
    return node
  end
  if type(id) == "string" then
    for _, candidate in pairs(vehicle.nodes) do
      if type(candidate) == "table" and candidate.name == id then
        return candidate
      end
    end
  end
  return nil
end

local function nodePos(vehicle, id)
  local node = nodeOf(vehicle, id)
  if node and node.pos then
    return node.pos.x, node.pos.y, node.pos.z
  end
  return nil
end

local function distance(ax, ay, az, bx, by, bz)
  local dx, dy, dz = ax - bx, ay - by, az - bz
  return sqrt(dx * dx + dy * dy + dz * dz)
end

local function beamTypeId(beam)
  local beamType = beam.beamType
  if beamType == nil then
    return BEAM_NORMAL
  end
  if type(beamType) == "number" then
    return beamType
  end
  local text = tostring(beamType)
  if text:find("PRESSURED", 1, true) then return BEAM_PRESSURED end
  if text:find("LBEAM", 1, true) then return BEAM_LBEAM end
  if text:find("SUPPORT", 1, true) then return BEAM_SUPPORT end
  if text:find("BOUNDED", 1, true) then return 2 end
  if text:find("HYDRO", 1, true) then return 6 end
  return BEAM_NORMAL
end

local function labelOf(beam)
  local tag = beam.vkTag
  if type(tag) == "table" then
    tag = table.concat(tag, " ")
  end
  return string.lower(tostring(beam.name or "") .. " " .. tostring(tag or "") .. " " .. tostring(beam.soundFile or ""))
end

local function collectWheels(vehicle)
  local wheelsList = {}
  if not vehicle.wheels then
    return wheelsList
  end

  local sumX, sumY, sumZ, count = 0, 0, 0, 0
  for _, wheel in pairs(vehicle.wheels) do
    if type(wheel) == "table" and wheel.node1 ~= nil then
      local x, y, z = nodePos(vehicle, wheel.node1)
      if x then
        wheelsList[#wheelsList + 1] = {
          name = wheel.name or tostring(#wheelsList),
          x = x, y = y, z = z,
          node1 = wheel.node1
        }
        sumX, sumY, sumZ = sumX + x, sumY + y, sumZ + z
        count = count + 1
      end
    end
  end

  if count == 0 then
    return wheelsList
  end

  local avgX, avgY, avgZ = sumX / count, sumY / count, sumZ / count
  local forwardX, forwardY, forwardZ = 0, -1, 0
  if vehicle.refNodes and vehicle.refNodes[0] then
    local ref = vehicle.refNodes[0]
    local rx, ry, rz = nodePos(vehicle, ref.ref)
    local bx, by, bz = nodePos(vehicle, ref.back)
    if rx and bx then
      forwardX, forwardY, forwardZ = rx - bx, ry - by, rz - bz
    end
  end

  for _, wheel in ipairs(wheelsList) do
    local relX, relY, relZ = wheel.x - avgX, wheel.y - avgY, wheel.z - avgZ
    local along = forwardX * relX + forwardY * relY + forwardZ * relZ
    wheel.axle = (along >= 0) and "front" or "rear"
  end

  return wheelsList
end

local function nearestWheel(wheelsList, x, y, z)
  local best, bestDist
  for _, wheel in ipairs(wheelsList) do
    local dist = distance(x, y, z, wheel.x, wheel.y, wheel.z)
    if not bestDist or dist < bestDist then
      best = wheel
      bestDist = dist
    end
  end
  return best, bestDist or math.huge
end

local function vehicleMass(vehicle)
  local mass = 0
  if not vehicle.nodes then
    return 0
  end
  for _, node in pairs(vehicle.nodes) do
    if type(node) == "table" then
      mass = mass + (tonumber(node.nodeWeight) or 0)
    end
  end
  return mass
end

local function hasNativeAirController(vehicle)
  if not vehicle.controller then
    return false, false
  end
  local hasAirbags = false
  local hasAutoLevel = false
  for _, row in pairs(vehicle.controller) do
    if type(row) == "table" then
      local fileName = tostring(row.fileName or "")
      local name = tostring(row.name or "")
      if fileName == "pneumatics" or name == "airbags" then
        hasAirbags = true
      end
      if fileName:find("autoLevelSuspension", 1, true) or fileName:find("airSuspension", 1, true) or name == "airSuspension" then
        hasAutoLevel = true
      end
    end
  end
  return hasAirbags, hasAutoLevel
end

local function isMarkedSpring(beam, label)
  if type(beam.precompressionRange) == "number" then
    return true
  end
  if label:find("spring", 1, true) or label:find("airbag", 1, true) or label:find("coilover", 1, true) or label:find("leaf_", 1, true) then
    return true
  end
  return false
end

local function isCoilSpring(beam, label)
  local beamType = beamTypeId(beam)
  if beam.wheelID ~= nil or beamType == BEAM_BROKEN or beamType == BEAM_SUPPORT or beamType == 2 or beamType == 6 then
    return false
  end
  if beamType ~= BEAM_NORMAL and beamType ~= BEAM_LBEAM then
    return false
  end
  local spring = tonumber(beam.beamSpring) or 0
  local damp = tonumber(beam.beamDamp) or 0
  if spring < 4000 or spring > 500000 then
    return false
  end
  if beamType == BEAM_LBEAM then
    return label:find("leaf", 1, true) ~= nil and spring >= 20000
  end
  return damp <= 8 and isMarkedSpring(beam, label)
end

local function isFallbackSpring(beam, label)
  local beamType = beamTypeId(beam)
  if beam.wheelID ~= nil or beamType ~= BEAM_NORMAL then
    return false
  end
  local spring = tonumber(beam.beamSpring) or 0
  local damp = tonumber(beam.beamDamp) or 0
  if damp > 1 or spring < 8000 or spring > 250000 then
    return false
  end
  if label:find("damp", 1, true) or label:find("shock", 1, true) or label:find("bump", 1, true) then
    return false
  end
  return true
end

local function springGeometry(vehicle, beam, wheelsList)
  local x1, y1, z1 = nodePos(vehicle, beam.id1)
  local x2, y2, z2 = nodePos(vehicle, beam.id2)
  if not x1 or not x2 then
    return nil
  end
  local length = distance(x1, y1, z1, x2, y2, z2)
  local mx, my, mz = (x1 + x2) * 0.5, (y1 + y2) * 0.5, (z1 + z2) * 0.5
  local wheel, dist = nearestWheel(wheelsList, mx, my, mz)
  if not wheel then
    return nil
  end
  local nearTire = distance(x1, y1, z1, wheel.x, wheel.y, wheel.z) < 0.24 and distance(x2, y2, z2, wheel.x, wheel.y, wheel.z) < 0.24
  local vertical = abs(z1 - z2) / max(length, 0.001)
  local lateral = abs(x1 - x2) > abs(z1 - z2) * 1.35 and abs(x1 - x2) > abs(y1 - y2)
  return {
    wheel = wheel,
    dist = dist,
    length = length,
    vertical = vertical,
    lateral = lateral,
    nearTire = nearTire
  }
end

local function appendRow(section, row)
  local maxIndex = -1
  for key, _ in pairs(section) do
    if type(key) == "number" and key > maxIndex then
      maxIndex = key
    end
  end
  section[maxIndex + 1] = row
end

local function existingBeamNames(vehicle)
  local names = {}
  if vehicle.airbagBeamData then
    for _, row in pairs(vehicle.airbagBeamData) do
      if type(row) == "table" and row.beamName then
        names[row.beamName] = true
      end
    end
  end
  return names
end

local function configNumber(vehicleConfig, name, default)
  if vehicleConfig and type(vehicleConfig.vars) == "table" and type(vehicleConfig.vars[name]) == "number" then
    return vehicleConfig.vars[name]
  end
  return default
end

local function makeTuningVar(name, unit, category, subCategory, default, minValue, maxValue, step, title, description)
  return {
    name = name,
    type = "range",
    unit = unit,
    category = category,
    subCategory = subCategory,
    default = default,
    min = minValue,
    max = maxValue,
    minDis = minValue,
    maxDis = maxValue,
    stepDis = step,
    step = step,
    val = default,
    title = title,
    description = description
  }
end

local function installTuningVars(vehicle, vehicleConfig)
  vehicle.variables = vehicle.variables or {}
  local specs = {
    makeTuningVar("$uas_height_F", "%", "Suspension", "Front", MEDIUM_HEIGHT, 0, 100, 1, "Высота пневмоподвески", "0 — низко, 50 — средняя высота, 100 — высоко"),
    makeTuningVar("$uas_height_R", "%", "Suspension", "Rear", MEDIUM_HEIGHT, 0, 100, 1, "Высота пневмоподвески", "0 — низко, 50 — средняя высота, 100 — высоко"),
    makeTuningVar("$uas_stiffness_F", "psi", "Suspension", "Front", MEDIUM_STIFFNESS, 20, 400, 1, "Жёсткость пневмоподвески", "Жёсткость баллонов от 20 до 400 psi"),
    makeTuningVar("$uas_stiffness_R", "psi", "Suspension", "Rear", MEDIUM_STIFFNESS, 20, 400, 1, "Жёсткость пневмоподвески", "Жёсткость баллонов от 20 до 400 psi")
  }
  for _, spec in ipairs(specs) do
    spec.val = clampValue(configNumber(vehicleConfig, spec.name, spec.default), spec.min, spec.max)
    vehicle.variables[spec.name] = spec
  end
end

local function heightPressure(heightValue)
  local t = clampValue(heightValue, 0, 100) / 100
  local lowP = MIN_PSI
  local highP = min(MAX_PSI, DEFAULT_PSI * 2.4)
  if t <= 0.5 then
    return lowP + (DEFAULT_PSI - lowP) * (t / 0.5)
  end
  return DEFAULT_PSI + (highP - DEFAULT_PSI) * ((t - 0.5) / 0.5)
end

local function volumeFromStiffness(psi, axle)
  local medium = (axle == "front") and 2.7 or 3.5
  psi = clampValue(psi, 20, MAX_PSI)
  if psi <= MEDIUM_STIFFNESS then
    local t = (psi - 20) / (MEDIUM_STIFFNESS - 20)
    local soft = medium * 2.2
    return soft + (medium - soft) * t
  end
  local t = (psi - MEDIUM_STIFFNESS) / (MAX_PSI - MEDIUM_STIFFNESS)
  return medium + (0.45 - medium) * t
end

local function convertVehicle(vehicle, vehicleConfig)
  if type(vehicle) ~= "table" or not vehicle.beams or not vehicle.nodes then
    return
  end

  local wheelsList = collectWheels(vehicle)
  if #wheelsList < 2 then
    return
  end

  local hasAirbags, hasAutoLevel = hasNativeAirController(vehicle)
  if hasAutoLevel then
    log("I", "universalAirSuspension", "Native auto-level air suspension kept")
    return
  end

  local mass = vehicleMass(vehicle)
  local cornerForce = (mass > 50) and (mass * GRAVITY / #wheelsList) or 3500
  local candidates = {}
  local wheelsWithSpring = {}

  for _, beam in pairs(vehicle.beams) do
    if type(beam) == "table" and beam.id1 ~= nil and beam.id2 ~= nil then
      local beamType = beamTypeId(beam)
      local label = labelOf(beam)
      if beamType == BEAM_PRESSURED and (label:find("airbag", 1, true) or beam.pressurePSI ~= nil) then
        -- already an airbag
      elseif isCoilSpring(beam, label) then
        local geo = springGeometry(vehicle, beam, wheelsList)
        local maxLen = (beamTypeId(beam) == BEAM_LBEAM) and 1.45 or 1.05
        if geo and not geo.nearTire and not geo.lateral and geo.dist <= 1.25 and geo.length >= 0.08 and geo.length <= maxLen and (beamTypeId(beam) == BEAM_LBEAM or geo.vertical >= 0.28) then
          candidates[#candidates + 1] = {beam = beam, geo = geo, label = label}
          wheelsWithSpring[geo.wheel] = true
        end
      end
    end
  end

  for _, wheel in ipairs(wheelsList) do
    if not wheelsWithSpring[wheel] then
      local best, bestScore
      for _, beam in pairs(vehicle.beams) do
        if type(beam) == "table" then
          local label = labelOf(beam)
          if isFallbackSpring(beam, label) then
            local geo = springGeometry(vehicle, beam, wheelsList)
            if geo and geo.wheel == wheel and not geo.nearTire and not geo.lateral and geo.dist <= 1.15 and geo.length >= 0.12 and geo.length <= 0.95 and geo.vertical >= 0.4 then
              local score = geo.vertical * 10 + min(geo.length, 0.6) * 3 - geo.dist
              if not bestScore or score > bestScore then
                best = {beam = beam, geo = geo, label = label}
                bestScore = score
              end
            end
          end
        end
      end
      if best then
        candidates[#candidates + 1] = best
        wheelsWithSpring[wheel] = true
      end
    end
  end

  if #candidates == 0 then
    log("W", "universalAirSuspension", "No suspension springs found for " .. tostring(vehicle.model or vehicle.partName or "vehicle"))
    return
  end

  local springsPerWheel = {}
  for _, item in ipairs(candidates) do
    springsPerWheel[item.geo.wheel] = (springsPerWheel[item.geo.wheel] or 0) + 1
  end

  installTuningVars(vehicle, vehicleConfig)
  local heightF = clampValue(configNumber(vehicleConfig, "$uas_height_F", MEDIUM_HEIGHT), 0, 100)
  local heightR = clampValue(configNumber(vehicleConfig, "$uas_height_R", MEDIUM_HEIGHT), 0, 100)
  local stiffF = clampValue(configNumber(vehicleConfig, "$uas_stiffness_F", MEDIUM_STIFFNESS), 20, MAX_PSI)
  local stiffR = clampValue(configNumber(vehicleConfig, "$uas_stiffness_R", MEDIUM_STIFFNESS), 20, MAX_PSI)

  vehicle.airbagBeamData = vehicle.airbagBeamData or {}
  local usedNames = existingBeamNames(vehicle)
  local converted = 0
  local axleCount = {front = 0, rear = 0}

  for _, item in ipairs(candidates) do
    local beam = item.beam
    local wheel = item.geo.wheel
    local axle = wheel.axle or "rear"
    axleCount[axle] = (axleCount[axle] or 0) + 1

    local compression = beam.precompressionRange
    if type(compression) ~= "number" or compression <= 0 then
      local pre = tonumber(beam.beamPrecompression)
      if pre and pre > 1 then
        compression = (pre - 1) * item.geo.length
      else
        compression = 0.12
      end
    end

    local springForce = (tonumber(beam.beamSpring) or 0) * compression
    local share = springsPerWheel[wheel] or 1
    local targetForce = max(springForce, cornerForce * 0.9) / share
    local surface = targetForce / (DEFAULT_PSI * PSI_TO_PA)
    surface = clampValue(surface, 0.006, 0.22)

    local baseName = "uas_airbag_" .. tostring(wheel.name or "W")
    local beamName = baseName
    local suffix = 1
    while usedNames[beamName] do
      suffix = suffix + 1
      beamName = baseName .. "_" .. suffix
    end
    usedNames[beamName] = true

    beam.beamType = BEAM_PRESSURED
    beam.beamSpring = 0
    beam.beamDamp = 0
    beam.beamLimitSpring = 0
    beam.beamLimitDamp = 0
    beam.beamPrecompression = (axle == "front") and 0.7 or 0.8
    beam.precompressionRange = nil
    local axleHeight = (axle == "front") and heightF or heightR
    local axleStiffness = (axle == "front") and stiffF or stiffR
    -- Vehicle-selector spawn always starts at 200 psi on both axles.
    beam.pressure = nil
    beam.pressurePSI = DEFAULT_PSI
    beam.surface = surface
    beam.volumeCoef = volumeFromStiffness(axleStiffness, axle)
    beam.maxPressure = nil
    beam.maxPressurePSI = MAX_PSI
    beam.pressureLimit = nil
    beam.pressureLimitPSI = nil
    beam.uasStiffness = axleStiffness
    beam.uasHeight = axleHeight
    beam.name = beamName
    beam.uasAirbag = true
    beam.uasAxle = axle
    beam.beamDeform = max(tonumber(beam.beamDeform) or 0, 100000)
    beam.beamStrength = max(tonumber(beam.beamStrength) or 0, 250000)

    appendRow(vehicle.airbagBeamData, {
      beamName = beamName,
      groupName = (axle == "front") and "frontAxle" or "rearAxle"
    })

    converted = converted + 1
    log("I", "universalAirSuspension", string.format(
      "Converted %s %s spring=%.0f surface=%.4f wheel=%s",
      axle, item.label, springForce, surface, tostring(wheel.name)
    ))
  end

  vehicle.airbags = vehicle.airbags or {
    pressureLevels = {
      {"name", "pressure"},
      {"default", DEFAULT_PSI},
      {"minPressure", MIN_PSI},
      {"maxPressure", MAX_PSI}
    },
    increaseRate = 35,
    decreaseRate = 50,
    pressuredBeams = "airbagBeamData",
    groupSounds = "airbagBeamSoundData"
  }
  vehicle.airbags.pressuredBeams = vehicle.airbags.pressuredBeams or "airbagBeamData"
  vehicle.airbags.groupSounds = vehicle.airbags.groupSounds or "airbagBeamSoundData"
  vehicle.airbags.increaseRate = vehicle.airbags.increaseRate or 35
  vehicle.airbags.decreaseRate = vehicle.airbags.decreaseRate or 50
  if not vehicle.airbags.pressureLevels then
    vehicle.airbags.pressureLevels = {
      {"name", "pressure"},
      {"default", DEFAULT_PSI},
      {"minPressure", MIN_PSI},
      {"maxPressure", MAX_PSI}
    }
  end

  if not vehicle.airbagBeamSoundData then
    local soundNode = 0
    if wheelsList[1] and type(wheelsList[1].node1) == "number" then
      soundNode = wheelsList[1].node1
    end
    vehicle.airbagBeamSoundData = {
      [0] = {
        groupName = "frontAxle",
        soundUp = "event:>Vehicle>Pneumatics>Suspension_Up",
        soundDown = "event:>Vehicle>Pneumatics>Suspension_Down",
        volumeUp = 0.16,
        volumeDown = 0.14,
        node = soundNode
      },
      [1] = {
        groupName = "rearAxle",
        soundUp = "event:>Vehicle>Pneumatics>Suspension_Up",
        soundDown = "event:>Vehicle>Pneumatics>Suspension_Down",
        volumeUp = 0.16,
        volumeDown = 0.14,
        node = soundNode
      }
    }
  end

  if not hasAirbags then
    vehicle.controller = vehicle.controller or {}
    appendRow(vehicle.controller, {fileName = "pneumatics", name = "airbags"})
  end

  log("I", "universalAirSuspension", string.format(
    "Air suspension ready on %s: %d bags, front=%d rear=%d, mass=%.0f",
    tostring(vehicle.model or vehicle.partName or "vehicle"),
    converted, axleCount.front or 0, axleCount.rear or 0, mass
  ))
end

local function onJbeamLoadingPhase2(loadingProgress, objID, vehicle, unifyJournal, vehicleConfig, vars)
  local ok, err = pcall(convertVehicle, vehicle, vehicleConfig)
  if not ok then
    log("E", "universalAirSuspension", "Conversion failed: " .. tostring(err))
  end
end

local function onExtensionLoaded()
  setExtensionUnloadMode(M, "manual")
  log("I", "universalAirSuspension", "Universal air suspension loaded")
end

local function saveRide(vehId, frontPsi, rearPsi)
  savedRide[vehId] = {front = frontPsi, rear = rearPsi}
end

local function requestRide(vehId)
  local state = savedRide[vehId]
  if not state then
    return
  end
  local veh = getObjectByID(vehId)
  if veh then
    veh:queueLuaCommand(string.format("if extensions.universalAirSuspension and extensions.universalAirSuspension.restoreRide then extensions.universalAirSuspension.restoreRide(%f, %f) end", state.front or -1, state.rear or -1))
  end
end

local function onVehicleSpawned(vehId)
  -- Vehicle selector spawn: start from 200 psi, do not reuse a previous ride.
  savedRide[vehId] = nil
  local veh = getObjectByID(vehId)
  if veh then
    veh:queueLuaCommand("if extensions.universalAirSuspension and extensions.universalAirSuspension.applySpawnPressure then extensions.universalAirSuspension.applySpawnPressure() end")
  end
end

local function onVehicleResetted(vehId)
  -- R respawn: restore the pressure that was set before the reset.
  requestRide(vehId)
end

local function onVehicleDestroyed(vehId)
  savedRide[vehId] = nil
end

M.onExtensionLoaded = onExtensionLoaded
M.onJbeamLoadingPhase2 = onJbeamLoadingPhase2
M.onVehicleSpawned = onVehicleSpawned
M.onVehicleResetted = onVehicleResetted
M.onVehicleDestroyed = onVehicleDestroyed
M.saveRide = saveRide
M.requestRide = requestRide

return M

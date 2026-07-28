
-- LOGISTIQUE BLUE - V1.1
--   1) Logistique C-130 IA (ravitaillement aerien)
--   2) Gestion des stocks (Carburant / Munitions A-A / A-G)
--   3) Role logistique joueur (menu F10, manifeste de soute)
--
-- AFFICHAGE : carburant en Tonnes, munitions en Compteur.
-- Format "courant / max". Les seuils internes restent en fraction.
--
-- A CHARGER APRES MOOSE_3.14a.
-- Prerequis editeur : bases dependantes en RESSOURCES LIMITEES
-- (carburant ET munitions ET avions decoches de l'illimite).
--
-- Template requis dans la mission : groupe avion "LOGI_C130_TEMPLATE"
-- Zones trigger : LOGI_INF* (bases infinies) / LOGI_DEP* (dependantes)


if not (BASE and SPAWN and SET_AIRBASE and SET_ZONE and STORAGE and ENUMS
        and COORDINATE and MENU_COALITION and MENU_GROUP and EVENTHANDLER) then
  env.error("LOGI SUITE: MOOSE incomplet ou non charge")
  return
end


-- ==== CONFIG ====


-- ----- Zones / bases -----
ZONE_INF_PREFIX = "LOGI_INF"
ZONE_DEP_PREFIX = "LOGI_DEP"

GROUND_MAX_KM          = 46        -- reserve (usage futur)
DELIVERY_FUEL          = 10000     -- repli abstrait si la gestion de stock est desactivee
CHECK_CAPTURE_INTERVAL = 180

-- ----- C-130 IA -----
C130_HOT_START   = true            -- true = moteurs en route (rapide) / false = froid (lent)
C130_SPEED_KMH   = 500             -- vitesse de croisiere en KM/H (MOOSE convertit en m/s)
C130_CRUISE_ALT  = 7000            -- altitude de croisiere en metres (MSL / BARO)
C130_DESPAWN_SEC = 360             -- delai avant despawn du C-130 apres atterrissage

-- ----- Gestion des stocks -----
-- Liste blanche des MISSILES air-air (sous-chaines, insensible a la casse).
-- bombs/nurs/containers -> A-G ; missiles listes -> A-A ; missiles absents -> A-G.
AA_MISSILE_TOKENS = {
  "AIM_9", "AIM_7", "AIM_120", "AIM_54",           -- US
  "MAGIC", "MICA", "SUPER_530", "METEOR",           -- FR / EU
  "PYTHON", "DERBY",                                -- IL
  "R_27", "P_27", "R_73", "P_73", "R_77",           -- RU
  "R_60", "P_60", "R_24", "P_24", "R_40", "P_40",
  "R_13", "P_13", "R_3", "P_3",
}

POLL_INTERVAL      = 60      -- secondes entre deux releves
RESUPPLY_THRESHOLD = 0.50    -- base candidate au reappro IA si une ressource < 50%
MAX_ACTIVE_C130    = 2       -- nb max de C-130 IA simultanes
DELIVERY_FRACTION  = 0.50    -- rotation C-130 IA : +50% de la reference (plafonne au plein)
DELIVERY_DETAIL    = true    -- detail arme par arme dans le message de livraison
STABLE_FULL_TTE    = 7200    -- "temps avant rupture" d'une ressource pleine et stable (s)
EMA_ALPHA          = 0.40    -- lissage de la vitesse de depletion (0..1)
AUTO_DISPATCH      = true    -- reappro automatique IA active
ALERT_BANDS        = { 50, 25, 10 }   -- seuils d'alerte coalition (%) ; 0% gere a part

-- ----- Role logistique joueur -----
-- Noms de TYPE DCS exacts (logges a l'entree d'un joueur : "LOGIP: joueur ... type ...").
LOGI_PLAYER_TYPES = {
  ["Hercules"]  = true, ["C-130"]  = true,
  ["CH-47Fbl1"] = true, ["CH-47D"] = true,
  ["UH-1H"]     = true, ["Mi-8MT"] = true, ["Mi-24P"] = true,
}
-- Emplacements de soute par type d'appareil
LOGI_PLAYER_SLOTS = {
  ["Hercules"]  = 4, ["C-130"]  = 4,
  ["CH-47Fbl1"] = 3, ["CH-47D"] = 3,
  ["Mi-8MT"]    = 2, ["Mi-24P"] = 1, ["UH-1H"] = 1,
}
LOGI_PLAYER_SLOTS_DEFAULT = 1
LOGI_SLOT_FRACTION        = 0.25   -- ce qu'un emplacement recharge (fraction de la reference)
LOGI_PLAYER_RANGE_KM      = 5      -- distance max au point de reference d'une base


-- ==== UTILS COMMUNS ====


local RES_LIST  = { "fuel", "AA", "AG" }
local RES_LABEL = { fuel = "Carburant", AA = "Munitions A/A", AG = "Munitions A/G" }

local function CountKeys(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

local function DistanceKM(a, b)
  return a:GetCoordinate():Get2DDistance(b:GetCoordinate()) / 1000
end

local function NormName(s)
  return (tostring(s):gsub("[%-%.]", "_")):upper()
end

-- "weapons.missiles.AIM_120C" -> "AIM_120C"
local function ShortName(wsName)
  return (tostring(wsName):gsub("^weapons%.%w+%.", ""))
end

-- Carburant : interne en kg, affiche en tonnes (10000 kg -> "10.0 t")
local function FmtTons(kg)
  return string.format("%.1f t", (kg or 0) / 1000)
end


--  1) LOGISTIQUE C-130 IA 


InfiniteBases  = {}
DependentBases = {}
ActiveMissions = {}

SpawnC130 = SPAWN:New("LOGI_C130_TEMPLATE")

local function FindAirbaseInZone(zone)
  local found = nil
  SET_AIRBASE:New():FilterOnce():ForEachAirbase(function(ab)
    if zone:IsVec2InZone(ab:GetCoordinate():GetVec2()) then
      found = ab
    end
  end)
  return found
end

local function RegisterInfiniteBase(ab)
  InfiniteBases[ab:GetName()] = ab
  env.info("LOGI Base infinie: "..ab:GetName())
end

local function RegisterDependentBase(ab)
  DependentBases[ab:GetName()] = { airbase = ab, fuel = 30000, fuelMax = 80000 }
  env.info("LOGI Base dependante: "..ab:GetName())
end

local function ScanZones()
  SET_ZONE:New()
    :FilterPrefixes({ZONE_INF_PREFIX, ZONE_DEP_PREFIX})
    :FilterOnce()
    :ForEachZone(function(zone)
      local ab = FindAirbaseInZone(zone)
      if not ab then return end
      local name = ab:GetName()
      if zone:GetName():find(ZONE_INF_PREFIX) then
        if not InfiniteBases[name] then RegisterInfiniteBase(ab) end
      elseif zone:GetName():find(ZONE_DEP_PREFIX) then
        if not DependentBases[name] then RegisterDependentBase(ab) end
      end
    end)
end

-- Livraison terminee : delegue au gestionnaire de stock si present, sinon repli abstrait
function CompleteDelivery(baseName)
  local base = DependentBases[baseName]
  if not base then return end
  ActiveMissions[baseName] = nil

  if STOCK and STOCK.Deliver then
    STOCK.Deliver(baseName)
  else
    base.fuel = math.min(base.fuelMax, base.fuel + DELIVERY_FUEL)
    MESSAGE:New("Ravitaillement livre a "..baseName.." (+"..FmtTons(DELIVERY_FUEL)..")", 15):ToBlue()
  end

  env.info("LOGI Livraison terminee a "..baseName)
end

function LaunchC130(originAB, targetAB)
  local targetName = targetAB:GetName()
  if ActiveMissions[targetName] then return end
  ActiveMissions[targetName] = true

  local takeoffMode = C130_HOT_START and SPAWN.Takeoff.Hot or SPAWN.Takeoff.Cold
  local group = SpawnC130:SpawnAtAirbase(originAB, takeoffMode)

  if not group then
    env.error("LOGI: echec spawn C130 a "..originAB:GetName().." (parking plein ?)")
    ActiveMissions[targetName] = nil
    return
  end

  local o = originAB:GetCoordinate()
  local t = targetAB:GetCoordinate()

  local wpType, wpAction
  if C130_HOT_START then
    wpType   = COORDINATE.WaypointType.TakeOffParkingHot
    wpAction = COORDINATE.WaypointAction.FromParkingAreaHot
  else
    wpType   = COORDINATE.WaypointType.TakeOffParking
    wpAction = COORDINATE.WaypointAction.FromParkingArea
  end

  local wpTakeoff = o:WaypointAir(
    COORDINATE.WaypointAltType.RADIO, wpType, wpAction,
    C130_SPEED_KMH, true, originAB, {}, "Decollage")

  local mid = COORDINATE:New((o.x + t.x) / 2, C130_CRUISE_ALT, (o.z + t.z) / 2)
  local wpCruise = mid:WaypointAirTurningPoint(COORDINATE.WaypointAltType.BARO, C130_SPEED_KMH)

  local wpLand = t:WaypointAirLanding(C130_SPEED_KMH, targetAB, {}, "Atterrissage")

  group:Route({ wpTakeoff, wpCruise, wpLand }, 3)

  local delivered = false
  group:HandleEvent(EVENTS.Land)
  function group:OnEventLand(EventData)
    if delivered then return end
    local match = false
    if EventData.Place and EventData.Place:GetID() == targetAB:GetID() then
      match = true
    elseif EventData.PlaceName and EventData.PlaceName == targetName then
      match = true
    end
    if match then
      delivered = true
      CompleteDelivery(targetName)
      group:Destroy(false, C130_DESPAWN_SEC)
    end
  end

  MESSAGE:New("C-130 Cargo en route : "..originAB:GetName().." -> "..targetName, 15):ToBlue()
  env.info("LOGI C130 SPAWN PARKING "..originAB:GetName().." -> "..targetName)
end

function LaunchResupply(baseName)
  local target = DependentBases[baseName]
  if not target then return end

  local bestAB, bestDist
  for _, ab in pairs(InfiniteBases) do
    local d = DistanceKM(ab, target.airbase)
    if not bestDist or d < bestDist then bestDist = d; bestAB = ab end
  end

  if not bestAB then
    MESSAGE:New("Aucune base infinie disponible pour ravitailler "..baseName, 15):ToBlue()
    return
  end
  if ActiveMissions[baseName] then
    MESSAGE:New("Ravitaillement deja en cours vers "..baseName, 10):ToBlue()
    return
  end

  LaunchC130(bestAB, target.airbase)
end

ForceMenu = MENU_COALITION:New(coalition.side.BLUE, "Logistique IA")

function BuildForceMenu()
  ForceMenu:RemoveSubMenus()
  for name, _ in pairs(DependentBases) do
    MENU_COALITION_COMMAND:New(coalition.side.BLUE, "Ravitailler "..name, ForceMenu,
      function() LaunchResupply(name) end)
  end
end


--  2) GESTION DES STOCKS 


STOCK = {}
STOCK.bases = {}

-- Classement d'un armement d'apres son identifiant DCS
local _loggedWeapon = {}
local function ClassifyWeapon(wsName)
  local cat = tostring(wsName):match("weapons%.([%w_]+)%.")
  cat = cat and cat:lower() or nil
  if cat == "bombs" or cat == "nurs" or cat == "containers" then
    return "AG"
  elseif cat == "missiles" then
    local norm = NormName(wsName)
    for _, tok in ipairs(AA_MISSILE_TOKENS) do
      if norm:find(tok, 1, true) then return "AA" end
    end
    if not _loggedWeapon[wsName] then
      _loggedWeapon[wsName] = true
      env.info("STOCK: missile classe A-G (absent liste A-A), a verifier: "..tostring(wsName))
    end
    return "AG"
  else
    if not _loggedWeapon[wsName] then
      _loggedWeapon[wsName] = true
      env.info("STOCK: arme non reconnue -> A-G par defaut: "..tostring(wsName))
    end
    return "AG"
  end
end

local function ReadFuel(b)
  return b.storage:GetLiquidAmount(STORAGE.Liquid.JETFUEL) or 0
end

local function ReadCurrent(b)
  b.cur.fuel = ReadFuel(b)
  local aa, ag = 0, 0
  for wsName, info in pairs(b.weapons) do
    local c = b.storage:GetItemAmount(wsName) or 0
    if info.class == "AA" then aa = aa + c else ag = ag + c end
  end
  b.cur.AA = aa
  b.cur.AG = ag
end

local function BuildBase(name, ab)
  local storage = STORAGE:New(name)
  local b = {
    name = name, airbase = ab, storage = storage,
    weapons = {},
    ref  = { fuel = 0, AA = 0, AG = 0 },
    cur  = { fuel = 0, AA = 0, AG = 0 },
    prev = { fuel = 0, AA = 0, AG = 0 },
    rate = { fuel = 0, AA = 0, AG = 0 },
    tte  = { fuel = math.huge, AA = math.huge, AG = math.huge },
    alert= { fuel = 0, AA = 0, AG = 0 },
    track= { fuel = true, weap = true },
  }

  b.track.fuel = storage:IsLimitedLiquids()
  b.track.weap = storage:IsLimitedWeapons()
  if not b.track.fuel then
    env.info("STOCK: "..name.." -> CARBURANT ILLIMITE (non suivi). Reglez la base en limite dans l'editeur.")
  end
  if not b.track.weap then
    env.info("STOCK: "..name.." -> MUNITIONS ILLIMITEES (non suivies). Reglez la base en limite dans l'editeur.")
  end

  local _ac, _lq, wp = storage:GetInventory()
  if type(wp) == "table" then
    for wsName, count in pairs(wp) do
      if type(wsName) == "string" and (count or 0) > 0 then
        local cls = ClassifyWeapon(wsName)
        b.weapons[wsName] = { class = cls, ref = count }
        b.ref[cls] = b.ref[cls] + count
      end
    end
  else
    env.info("STOCK: "..name.." inventaire armes indisponible a l'init (munitions non suivies)")
  end

  b.ref.fuel = ReadFuel(b)

  for _, res in ipairs(RES_LIST) do
    b.cur[res]  = b.ref[res]
    b.prev[res] = b.ref[res]
  end
  return b
end

local function UpdateRates(b, dt)
  for _, res in ipairs(RES_LIST) do
    local ref = b.ref[res]
    if ref > 0 and dt > 0 then
      local dropFrac = ((b.prev[res] or 0) - (b.cur[res] or 0)) / ref / dt
      if dropFrac < 0 then dropFrac = 0 end
      b.rate[res] = EMA_ALPHA * dropFrac + (1 - EMA_ALPHA) * b.rate[res]
      local frac = (b.cur[res] or 0) / ref
      b.tte[res] = frac / (b.rate[res] + 1 / STABLE_FULL_TTE)
    else
      b.tte[res] = math.huge
    end
    b.prev[res] = b.cur[res]
  end
end

local function IsTracked(b, res)
  if b.ref[res] <= 0 then return false end
  if res == "fuel" then return b.track.fuel end
  return b.track.weap
end

local function BaseTTE(b)
  local best = math.huge
  for _, res in ipairs(RES_LIST) do
    if IsTracked(b, res) then best = math.min(best, b.tte[res]) end
  end
  return best
end

local function NeedsResupply(b)
  for _, res in ipairs(RES_LIST) do
    if IsTracked(b, res) and (b.cur[res] / b.ref[res]) < RESUPPLY_THRESHOLD then
      return true
    end
  end
  return false
end

-- Affichage concret : carburant en TONNES, munitions en COMPTEUR ; "courant / max"
local function FmtLevel(b, res)
  if b.ref[res] <= 0 then return "--" end
  if not IsTracked(b, res) then return "illimite" end
  if res == "fuel" then
    return string.format("%.1f / %.1f t", b.cur.fuel / 1000, b.ref.fuel / 1000)
  else
    return string.format("%d / %d", math.floor(b.cur[res] + 0.5), math.floor(b.ref[res] + 0.5))
  end
end

local function AlertRank(b, res)
  local ref = b.ref[res]
  if ref <= 0 then return 0 end
  local cur = b.cur[res] or 0
  if cur <= 0 then return 4 end
  local pct = cur / ref * 100
  if pct <= ALERT_BANDS[3] then return 3 end
  if pct <= ALERT_BANDS[2] then return 2 end
  if pct <= ALERT_BANDS[1] then return 1 end
  return 0
end

local function CheckAlerts(b)
  for _, res in ipairs(RES_LIST) do
    if IsTracked(b, res) then
      local rank = AlertRank(b, res)
      if rank > (b.alert[res] or 0) then
        local lvl = FmtLevel(b, res)
        local msg
        if rank == 4 then
          msg = "EPUISE - "..b.name.." : "..RES_LABEL[res]
        elseif rank == 3 then
          msg = "TRES CRITIQUE - "..b.name.." : "..RES_LABEL[res].." ("..lvl..")"
        elseif rank == 2 then
          msg = "CRITIQUE - "..b.name.." : "..RES_LABEL[res].." ("..lvl..")"
        else
          msg = "ALERTE - "..b.name.." : "..RES_LABEL[res].." faible ("..lvl..")"
        end
        MESSAGE:New(msg, 20):ToBlue()
      end
      b.alert[res] = rank
    end
  end
end

-- Livraison (IA via la logistique OU role joueur).
-- amounts : nil -> DELIVERY_FRACTION pour les 3 ; number -> uniforme ; {fuel,AA,AG} -> par ressource
function STOCK.Deliver(baseName, amounts, label)
  local b = STOCK.bases[baseName]
  if not b then return end

  local fFuel, fAA, fAG
  if amounts == nil then
    fFuel, fAA, fAG = DELIVERY_FRACTION, DELIVERY_FRACTION, DELIVERY_FRACTION
  elseif type(amounts) == "number" then
    fFuel, fAA, fAG = amounts, amounts, amounts
  else
    fFuel, fAA, fAG = amounts.fuel or 0, amounts.AA or 0, amounts.AG or 0
  end

  local addedFuel, addedAA, addedAG = 0, 0, 0
  local detail = {}

  if IsTracked(b, "fuel") and fFuel > 0 then
    local cur = ReadFuel(b)
    local target = math.min(b.ref.fuel, cur + fFuel * b.ref.fuel)
    if target > cur then
      b.storage:SetLiquid(STORAGE.Liquid.JETFUEL, target)
      addedFuel = target - cur
    end
  end

  if b.track.weap then
    for wsName, info in pairs(b.weapons) do
      local frac = (info.class == "AA") and fAA or fAG
      if frac > 0 then
        local cur = b.storage:GetItemAmount(wsName) or 0
        local add = math.ceil(frac * info.ref)
        local target = math.min(info.ref, cur + add)
        if target > cur then
          b.storage:SetItem(wsName, target)
          local delta = target - cur
          if info.class == "AA" then addedAA = addedAA + delta else addedAG = addedAG + delta end
          detail[#detail + 1] = ShortName(wsName).." +"..delta
        end
      end
    end
  end

  ReadCurrent(b)
  for _, res in ipairs(RES_LIST) do
    b.prev[res]  = b.cur[res]
    b.alert[res] = AlertRank(b, res)
  end

  local title = "Ravitaillement livre a "..baseName
  if label then title = title.." "..label end
  local lines = { title }
  if IsTracked(b, "fuel") and fFuel > 0 then
    lines[#lines + 1] = "Carburant +"..FmtTons(addedFuel).."  ("..FmtLevel(b, "fuel")..")"
  end
  if b.track.weap and (fAA > 0 or fAG > 0) then
    lines[#lines + 1] = "A/A +"..addedAA.." ("..FmtLevel(b, "AA")..")    |    A/G +"..addedAG.." ("..FmtLevel(b, "AG")..")"
    if DELIVERY_DETAIL and #detail > 0 then
      lines[#lines + 1] = table.concat(detail, ", ")
    end
  end
  MESSAGE:New(table.concat(lines, "\n"), 20):ToBlue()

  env.info("STOCK: livraison "..baseName.." fuel+"..FmtTons(addedFuel).." AA+"..addedAA.." AG+"..addedAG)
end

local function CountActiveMissions()
  local n = 0
  if ActiveMissions then
    for _, v in pairs(ActiveMissions) do if v then n = n + 1 end end
  end
  return n
end

local function AutoDispatch()
  if not AUTO_DISPATCH then return end
  if CountActiveMissions() >= MAX_ACTIVE_C130 then return end

  local pick, pickTTE = nil, math.huge
  for name, b in pairs(STOCK.bases) do
    local busy = ActiveMissions and ActiveMissions[name]
    if not busy and NeedsResupply(b) then
      local t = BaseTTE(b)
      if t < pickTTE then pickTTE = t; pick = name end
    end
  end

  if pick then
    env.info("STOCK: reappro auto -> "..pick.." (TTE="..math.floor(pickTTE).."s)")
    LaunchResupply(pick)
  end
end

local _lastTime = nil
function STOCK.Update()
  local now = timer.getTime()
  local dt  = _lastTime and (now - _lastTime) or POLL_INTERVAL
  _lastTime = now

  for _, b in pairs(STOCK.bases) do
    ReadCurrent(b)
    UpdateRates(b, dt)
    CheckAlerts(b)
  end
  AutoDispatch()
end

function STOCK.Status()
  local lines = { "=== ETAT DES STOCKS ===" }
  for name, b in pairs(STOCK.bases) do
    local active = (ActiveMissions and ActiveMissions[name]) and "   [C-130 en route]" or ""
    lines[#lines + 1] = name..active
    lines[#lines + 1] = "   Carburant "..FmtLevel(b, "fuel").."  |  A/A "..FmtLevel(b, "AA").."  |  A/G "..FmtLevel(b, "AG")
  end
  MESSAGE:New(table.concat(lines, "\n"), 25):ToBlue()
end

StockMenu = MENU_COALITION:New(coalition.side.BLUE, "Gestion des ressources")
MENU_COALITION_COMMAND:New(coalition.side.BLUE, "Etat des stocks", StockMenu, STOCK.Status)


--  3) ROLE LOGISTIQUE JOUEUR 


PlayerLogi = {}
PlayerLogi.state = {}

local function NearestBase(unit, basesTable, maxKm)
  local uc = unit:GetCoordinate()
  if not uc then return nil end
  local best, bestD = nil, nil
  for name, data in pairs(basesTable) do
    local ab = (type(data) == "table" and data.airbase) or data
    if ab and ab.GetCoordinate then
      local abc = ab:GetCoordinate()
      if abc then
        local d = uc:Get2DDistance(abc) / 1000
        if d <= maxKm and (not bestD or d < bestD) then bestD = d; best = name end
      end
    end
  end
  return best
end

local function GetState(group)
  local gname = group:GetName()
  local st = PlayerLogi.state[gname]
  if not st then
    st = { cargo = { fuel = 0, AA = 0, AG = 0 }, from = nil, menu = nil }
    PlayerLogi.state[gname] = st
  end
  return st
end

local function SlotsUsed(st)
  return st.cargo.fuel + st.cargo.AA + st.cargo.AG
end

local function Capacity(unit)
  return LOGI_PLAYER_SLOTS[unit:GetTypeName()] or LOGI_PLAYER_SLOTS_DEFAULT
end

local function ManifestText(st, cap)
  return "Soute : Carburant x"..st.cargo.fuel
      .." | A/A x"..st.cargo.AA
      .." | A/G x"..st.cargo.AG
      .."   ("..SlotsUsed(st).."/"..cap..")"
end

local function LoadSlot(group, res)
  local unit = group:GetUnit(1)
  if not unit or not unit:IsAlive() then return end
  if unit:InAir() then
    MESSAGE:New("Posez-vous sur une base de ravitaillement (infinie) pour charger.", 10):ToGroup(group)
    return
  end
  local baseName = NearestBase(unit, InfiniteBases, LOGI_PLAYER_RANGE_KM)
  if not baseName then
    MESSAGE:New("Aucune base de ravitaillement (infinie) a proximite.", 10):ToGroup(group)
    return
  end
  local st  = GetState(group)
  local cap = Capacity(unit)
  if SlotsUsed(st) >= cap then
    MESSAGE:New("Soute pleine ("..cap.." emplacements). Livrez ou videz d'abord.", 10):ToGroup(group)
    return
  end
  st.cargo[res] = st.cargo[res] + 1
  st.from = baseName
  MESSAGE:New("Charge +1 "..RES_LABEL[res].."\n"..ManifestText(st, cap), 10):ToGroup(group)
end

local function DeliverCargo(group)
  local unit = group:GetUnit(1)
  if not unit or not unit:IsAlive() then return end
  local st = GetState(group)
  if SlotsUsed(st) <= 0 then
    MESSAGE:New("Soute vide. Chargez d'abord sur une base infinie.", 10):ToGroup(group)
    return
  end
  if unit:InAir() then
    MESSAGE:New("Posez-vous sur la base a ravitailler pour livrer.", 10):ToGroup(group)
    return
  end
  local baseName = NearestBase(unit, DependentBases, LOGI_PLAYER_RANGE_KM)
  if not baseName then
    MESSAGE:New("Aucune base a ravitailler a proximite.", 10):ToGroup(group)
    return
  end
  local amounts = {
    fuel = st.cargo.fuel * LOGI_SLOT_FRACTION,
    AA   = st.cargo.AA   * LOGI_SLOT_FRACTION,
    AG   = st.cargo.AG   * LOGI_SLOT_FRACTION,
  }
  local pname    = unit:GetPlayerName() or "joueur"
  local typeName = unit:GetTypeName()
  STOCK.Deliver(baseName, amounts, "par "..pname.." ("..tostring(typeName)..")")
  st.cargo = { fuel = 0, AA = 0, AG = 0 }
  st.from = nil
  env.info("LOGIP: livraison joueur "..pname.." -> "..baseName)
end

local function DumpCargo(group)
  local st = GetState(group)
  st.cargo = { fuel = 0, AA = 0, AG = 0 }
  st.from = nil
  MESSAGE:New("Soute videe.", 8):ToGroup(group)
end

local function PlayerStatus(group)
  local unit = group:GetUnit(1)
  local st = GetState(group)
  local cap = unit and Capacity(unit) or LOGI_PLAYER_SLOTS_DEFAULT
  local txt
  if SlotsUsed(st) > 0 then
    txt = ManifestText(st, cap).."\nCharge a "..tostring(st.from)..". Posez-vous sur une base a ravitailler puis 'Livrer'."
  else
    txt = ManifestText(st, cap).."\nSoute vide. Posez-vous sur une base infinie puis chargez."
  end
  MESSAGE:New(txt, 12):ToGroup(group)
end

local function BuildPlayerMenu(group)
  local st = GetState(group)
  if st.menu then st.menu:Remove() end
  st.menu = MENU_GROUP:New(group, "Logistique pilote")
  local loadMenu = MENU_GROUP:New(group, "Charger (au sol, base infinie)", st.menu)
  MENU_GROUP_COMMAND:New(group, "+ Carburant",     loadMenu, LoadSlot, group, "fuel")
  MENU_GROUP_COMMAND:New(group, "+ Munitions A/A", loadMenu, LoadSlot, group, "AA")
  MENU_GROUP_COMMAND:New(group, "+ Munitions A/G", loadMenu, LoadSlot, group, "AG")
  MENU_GROUP_COMMAND:New(group, "Livrer le ravitaillement (base a ravitailler)", st.menu, DeliverCargo, group)
  MENU_GROUP_COMMAND:New(group, "Vider la soute", st.menu, DumpCargo, group)
  MENU_GROUP_COMMAND:New(group, "Mon statut (soute)", st.menu, PlayerStatus, group)
end

local function OnPlayerBirth(EventData)
  local unit = EventData and EventData.IniUnit
  if not unit then return end
  local pname = EventData.IniPlayerName
  if not pname then return end

  local typeName = unit:GetTypeName()
  env.info("LOGIP: joueur "..pname.." type "..tostring(typeName))
  if not LOGI_PLAYER_TYPES[typeName] then return end

  local group = unit:GetGroup()
  if not group then return end

  BuildPlayerMenu(group)
  local cap = Capacity(unit)
  MESSAGE:New("Role logistique disponible (menu F10 'Logistique pilote'). Soute : "..cap.." emplacements.", 12):ToGroup(group)
end

PlayerLogiEH = EVENTHANDLER:New()
PlayerLogiEH:HandleEvent(EVENTS.Birth)
function PlayerLogiEH:OnEventBirth(EventData)
  OnPlayerBirth(EventData)
end


-- ==== INIT (ordonne) ====


-- 1) Scan des zones -> peuple InfiniteBases / DependentBases
ScanZones()

-- 2) Menu de reappro IA (a partir des bases dependantes)
BuildForceMenu()

-- 3) Construction des stocks (snapshot reference de chaque base dependante)
for name, data in pairs(DependentBases) do
  local ab = data.airbase
  if ab then
    local b = BuildBase(name, ab)
    STOCK.bases[name] = b
    env.info("STOCK: base suivie "..name
      .." | fuel(ref)="..math.floor(b.ref.fuel)
      .." AA(ref)="..b.ref.AA.." AG(ref)="..b.ref.AG)
  end
end

-- 4) Boucle de releve / reappro auto
timer.scheduleFunction(function()
  STOCK.Update()
  return timer.getTime() + POLL_INTERVAL
end, nil, timer.getTime() + POLL_INTERVAL)

-- 5) Annonce
MESSAGE:New(
  "LOGISTIQUE + STOCKS + ROLE JOUEUR ACTIFS\n" ..
  "Bases infinies: "..CountKeys(InfiniteBases).."  |  dependantes: "..CountKeys(DependentBases),
  20
):ToBlue()
env.info("LOGI SUITE INITIALISEE")

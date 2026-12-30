-- Station Architect - places a bill of modules through the vanilla build menu's own editor,
-- one module every two frames, so the player watches the plan grow and keeps undo, save plan and Apply.
-- Design, engine facts and the test plan: claude/mod-station_architect.md.

---@diagnostic disable-next-line: unresolved-require
local ffi = require("ffi")
local C = ffi.C

ffi.cdef [[
  typedef uint64_t UniverseID;
  typedef struct {
    float x;
    float y;
    float z;
    float yaw;
    float pitch;
    float roll;
  } UIPosRot;
  typedef struct {
    float x;
    float y;
    float z;
  } Coord3D;
  void AddFloatingSequenceToConstructionPlan(UniverseID holomapid);
  void AddMacroToConstructionMap(UniverseID holomapid, const char* macroname, bool startdragging);
  void GenerateModuleLoadout(UILoadout* result, UniverseID holomapid, size_t cp_idx, UniverseID defensibleid, float level);
  void GenerateModuleLoadoutCounts(UILoadoutCounts* result, UniverseID holomapid, size_t cp_idx, UniverseID defensibleid, float level);
  uint32_t GetAllRaces(RaceInfo* result, uint32_t resultlen);
  int64_t GetEstimatedBuildPrice(UniverseID containerid, const char* macroname);
  uint32_t GetNumAllRaces(void);
  float GetTextWidth(const char*const text, const char*const fontname, const float fontsize);
  uint32_t GetNumWares(const char* tags, bool research, const char* licenceownerid, const char* exclusiontags);
  uint32_t GetWares(const char** result, uint32_t resultlen, const char* tags, bool research, const char* licenceownerid, const char* exclusiontags);
  size_t GetNumBuildMapConstructionPlan(UniverseID holomapid, bool usestoredplan);
  size_t GetNumUpgradeSlots(UniverseID destructibleid, const char* macroname, const char* upgradetypename);
  UniverseID GetPlayerID(void);
  void RemoveFloatingSequenceFromConstructionPlan(UniverseID holomapid);
  uint32_t GetNumDropDownOptions(const int dropdownid);
  uint32_t GetDropDownOptionWidth(const int dropdownid);
  void SetDropDownActive(const int dropdownid, bool active);
  void SetMouseOverText(int widgetid, const char* text);
  void UpdateConstructionMapItemLoadout(UniverseID holomapid, size_t itemidx, UniverseID defensibleid, UILoadout uiloadout);
  int64_t GetBuildPlotPrice(UniverseID sectorid, UIPosRot location, float x, float y, float z, const char* factionid);
  int64_t GetBuildPlotPayment(UniverseID stationid, bool* positionchanged);
  UIPosRot GetObjectPositionInSector(UniverseID objectid);
  UIPosRot GetPositionalOffset(UniverseID positionalid, UniverseID spaceid);
  const char* GetComponentName(UniverseID componentid);
  const char* GetObjectIDCode(UniverseID objectid);
  UniverseID GetSectorControlStation(UniverseID sectorid);
  bool IsComponentClass(UniverseID componentid, const char* classname);
  bool ExtendBuildPlot(UniverseID stationid, Coord3D poschange, Coord3D negchange, bool allowreduction);
  void UpdateConstructionMapBuildPlot(UniverseID holomapid);
  void PayBuildPlotSize(UniverseID stationid, Coord3D plotsize, Coord3D plotcenter);
  Coord3D GetPaidBuildPlotSize(UniverseID stationid);
  Coord3D GetPaidBuildPlotCenterOffset(UniverseID stationid);
  UniverseID ReserveBuildPlot(UniverseID sectorid, const char* factionid, const char* set, UIPosRot location, float x, float y, float z);
  void SetConstructionMapCollisionDetection(UniverseID holomapid, bool value);
  void SetStationModuleLoadoutLevel(UniverseID stationid, float value);
  bool StopPanMap(UniverseID holomapid);
]]

local MENU_NAME = "StationConfigurationMenu"

-- vanilla's cdefs (ego_detailmonitor loads first); the Plan2 variant is 9.00 only
local PLAN_ENTRIES = ffi.typeof("UIConstructionPlanEntry[?]")
local BOOL1 = ffi.typeof("bool[1]")
local RACES = ffi.typeof("RaceInfo[?]")

-- the build plot's helpers (one local: the main chunk is near Lua's 200-local cap)
local plot = {}
-- 9.00 only; 8.00 has no such export, its build menu never grows the plot
do
  local ok, f = pcall(function() return C.UpdateConstructionMapBuildPlot end)
  plot.update = ok and f or nil
end

local sab = {
  configBlackboard = "$StationArchitectConfig",
  playerId = nil,
  cfg = {},
  debugLevel = "none",
  menu = nil,
  -- the active run; nil between runs
  run = nil,
  -- macro -> { maxX, maxY, maxZ, cX, cY, cZ }, read on first use
  sizes = {},
  -- macro -> snap connections from the Extra UI API
  snapCache = {},
  -- "entry macro|station connection|module macro|module connection" the engine refused to snap
  incompatible = {},
}

-- *** logging ***

local function format(fmt, ...)
  if select("#", ...) > 0 then fmt = string.format(fmt, ...) end
  return "StationArchitect: " .. fmt
end

function sab.Error(fmt, ...) UIError(format(fmt, ...)) end
-- sab.mute: set over the panel's dock room job, which repeats a run's setup
function sab.Debug(fmt, ...) if sab.debugLevel ~= "none" and not sab.mute then UIDebug(format(fmt, ...)) end end
function sab.Trace(fmt, ...) if sab.debugLevel == "trace" and not sab.mute then UITrace(format(fmt, ...)) end end

-- *** config ***

function sab.ReadConfig()
  sab.playerId = ConvertStringTo64Bit(tostring(C.GetPlayerID()))
  if sab.playerId == 0 then return end
  local cfg = GetNPCBlackboard(sab.playerId, sab.configBlackboard)
  sab.cfg = (type(cfg) == "table") and cfg or {}
  sab.debugLevel = tostring(sab.cfg.debugLevel or "none")
  sab.countResearch = sab.cfg.countResearch == true or sab.cfg.countResearch == 1
  sab.planner.lShare = math.max(50, math.min(95, tonumber(sab.cfg.pierShare) or 70)) / 100
  sab.largestPlot = math.max(20, math.min(40, tonumber(sab.cfg.largestPlot) or 20))
  -- the layout last chosen in the panel
  local shape = sab.cfg.stationShape
  sab.stationShape = (shape == "box" or shape == "few") and shape or "cube"
  sab.panelDirty = true
end

-- The layouts in the panel's order, and the one a run takes: the player's, or the eval override (grid.shape).
local LAYOUTS = { "cube", "box", "few" }
local LAYOUT_TEXT = { cube = 90011, box = 90012, few = 90015 }
local LAYOUT_TIP = { cube = 90016, box = 90017, few = 90019 }
function sab.Layout() return sab.grid.shape or sab.stationShape or "cube" end

-- { id, name, tip } of the layouts, without except
function sab.Layouts(except)
  local list = {}
  for _, id in ipairs(LAYOUTS) do
    if id ~= except then list[#list + 1] = { id = id, name = tostring(ReadText(1972092448, LAYOUT_TEXT[id])), tip = tostring(ReadText(1972092448, LAYOUT_TIP[id])) } end
  end
  return list
end

-- nil removes the key
function sab.WriteConfig(key, value)
  if not sab.playerId or sab.playerId == 0 then return end
  local cfg = GetNPCBlackboard(sab.playerId, sab.configBlackboard)
  cfg = (type(cfg) == "table") and cfg or {}
  cfg[key] = value
  SetNPCBlackboard(sab.playerId, sab.configBlackboard, cfg)
  sab.cfg = cfg
  sab.Debug("config %s set to %s", key, tostring(value))
end

-- *** module sizes ***
-- half-extents about a centre, metres, from the Extra UI API; nil when it cannot answer

setmetatable(sab.sizes, { __index = function(sizes, macro)
  if not ExtraUI then return nil end
  local box = ExtraUI.GetMacroDataEx(macro, "boundingbox")
  if not box then
    sizes[macro] = false
    return nil
  end
  local size = { maxX = box.max[1], maxY = box.max[2], maxZ = box.max[3], cX = box.centre[1], cY = box.centre[2], cZ = box.centre[3] }
  sizes[macro] = size
  return size
end })

-- *** plan read-back ***

local function planEntry(e)
  return {
    idx = tonumber(e.idx),
    macro = ffi.string(e.macroid),
    component = ConvertStringTo64Bit(tostring(e.componentid)),
    offset = { x = e.offset.x, y = e.offset.y, z = e.offset.z, yaw = e.offset.yaw, pitch = e.offset.pitch, roll = e.offset.roll },
    connection = ffi.string(e.connectionid),
    predecessorIdx = tonumber(e.predecessoridx),
    predecessorConnection = ffi.string(e.predecessorconnectionid),
    isFixed = e.isfixed,
  }
end

-- The plan as the map holds it: one entry per module, map order.
function sab.ReadPlan()
  local menu = sab.menu
  local n = C.GetNumBuildMapConstructionPlan(menu.holomap, false)
  local plan = {}
  if n == 0 then return plan end
  local buf = ffi.new(PLAN_ENTRIES, n)
  n = C.GetBuildMapConstructionPlan(menu.holomap, menu.container, false, buf, n)
  for i = 0, tonumber(n) - 1 do plan[#plan + 1] = planEntry(buf[i]) end
  return plan
end

-- The plan's last entry, the one just added; nil for an empty plan.
function sab.ReadPlanLast()
  local menu = sab.menu
  local n = C.GetNumBuildMapConstructionPlan(menu.holomap, false)
  if n == 0 then return nil end
  local buf = ffi.new(PLAN_ENTRIES, n)
  n = tonumber(C.GetBuildMapConstructionPlan(menu.holomap, menu.container, false, buf, n))
  return n > 0 and planEntry(buf[n - 1]) or nil
end

-- The default loadout the vanilla drop handler gives a new module (onRenderTargetMouseUp); nothing when the
-- menu's default loadout is "none" (-1) or the macro has no macro-type upgrade slot.
local function applyDefaultLoadout(added)
  local menu = sab.menu
  if menu.defaultLoadout == nil or menu.defaultLoadout == -1 then return end
  for _, upgradetype in ipairs(Helper.upgradetypes) do
    if upgradetype.supertype == "macro" and C.GetNumUpgradeSlots(added.component, added.macro, upgradetype.type) > 0 then
      local loadout = Helper.getLoadoutHelper(C.GenerateModuleLoadout, C.GenerateModuleLoadoutCounts, menu.holomap, added.idx, menu.container, menu.defaultLoadout)
      local upgradeplan = Helper.convertLoadout(added.component, added.macro, loadout, nil)
      Helper.callLoadoutFunction(upgradeplan, nil, function(uiloadout) return C.UpdateConstructionMapItemLoadout(menu.holomap, added.idx, menu.container, uiloadout) end)
      sab.Trace("entry %d %s: default loadout %s applied", added.idx, added.macro, tostring(menu.defaultLoadout))
      return
    end
  end
end

-- *** engine access ***
-- The build editor through the Extra UI API; the editor handle below is the menu's holomap.

-- set when an entry pose disagrees with the plan: the route stays off for the session
local engineLost = false

-- The menu's holomap when the Extra UI API reaches its editor, or nil.
function sab.Editor()
  local menu = sab.menu
  if engineLost or not (ExtraUI and ExtraUI.GetConstructionMapSnap and menu and menu.holomap and menu.holomap ~= 0) then return nil end
  if not select(6, ExtraUI.Available()) then return nil end
  return menu.holomap
end

function sab.ReadFloating(editor)
  return ExtraUI.GetConstructionMapFloatingPose(editor)
end

function sab.HasFloating(editor)
  return ExtraUI.GetConstructionMapFloatingPose(editor) ~= nil
end

-- pos = { x, y, z } in the plan's frame; rows = three { x, y, z } or nil to keep the rotation
function sab.WriteFloating(editor, pos, rows)
  ExtraUI.SetConstructionMapFloatingPose(editor, pos, rows)
end

-- A plan entry's transform as the editor holds it, built ones included.
function sab.EntryPose(editor, idx)
  return ExtraUI.GetConstructionMapEntryPose(editor, idx)
end

-- The editor's entry pose of a ReadPlan entry; a translation other than the plan's offset means the entry
-- layout differs from GOG 9.00: the route turns off.
local function checkedPose(editor, e)
  local pose = sab.EntryPose(editor, e.idx)
  if not pose then return nil end
  local o = e.offset
  if math.abs(pose.x - o.x) > 0.1 or math.abs(pose.y - o.y) > 0.1 or math.abs(pose.z - o.z) > 0.1 then
    engineLost = true
    sab.Error("engine access unavailable (entry %d %s at %.1f %.1f %.1f, the plan has %.1f %.1f %.1f)", e.idx, e.macro, pose.x, pose.y, pose.z, o.x, o.y, o.z)
    return nil
  end
  return pose
end

-- the module data the route needs from the Extra UI API is readable on this build
local function macroDataOk()
  if not (ExtraUI and ExtraUI.Available) then return false end
  local _, macros = ExtraUI.Available()
  return macros
end

-- A macro's snap connections from the Extra UI API: name, position and direction in the macro's frame.
function sab.Connections(name)
  if not (name and ExtraUI) then return {} end
  if sab.snapCache[name] then return sab.snapCache[name] end
  local list = {}
  for _, c in ipairs(ExtraUI.GetMacroDataEx(name, "snapconnections") or {}) do
    list[#list + 1] = { name = c.name, pos = c.position, dir = c.direction, rows = c.rows }
  end
  sab.snapCache[name] = list
  return list
end

-- *** pose math ***
-- The engine's transforms are row-major: world = local.x * row1 + local.y * row2 + local.z * row3 + translation.

local function rotate(v, rows)
  return { v[1] * rows[1][1] + v[2] * rows[2][1] + v[3] * rows[3][1],
    v[1] * rows[1][2] + v[2] * rows[2][2] + v[3] * rows[3][2],
    v[1] * rows[1][3] + v[2] * rows[2][3] + v[3] * rows[3][3] }
end

local function cross(a, b)
  return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] }
end

local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end

local function unit(v)
  local l = math.sqrt(dot(v, v))
  if l < 1e-6 then return { 0, 0, 1 } end
  return { v[1] / l, v[2] / l, v[3] / l }
end

-- Rows of the rotation about unit axis k by the angle with cosine c and sine s (Rodrigues).
local function rowsAxisAngle(k, c, s)
  local rows = {}
  for i = 1, 3 do
    local e = { 0, 0, 0 }
    e[i] = 1
    local kxe, kde = cross(k, e), dot(k, e)
    rows[i] = { e[1] * c + kxe[1] * s + k[1] * kde * (1 - c),
      e[2] * c + kxe[2] * s + k[2] * kde * (1 - c),
      e[3] * c + kxe[3] * s + k[3] * kde * (1 - c) }
  end
  return rows
end

-- Rows of the rotation that turns unit vector a onto unit vector b. Near a = -b the axis comes from a alone,
-- so engine float noise in b cannot pick it (that flips the roll by 180 deg).
local function rowsFromTo(a, b)
  local k, c = cross(a, b), dot(a, b)
  local s = math.sqrt(dot(k, k))
  if s < 1e-6 or c < -0.999 then
    if c > 0 then return { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } } end
    k = cross(a, math.abs(a[1]) < 0.9 and { 1, 0, 0 } or { 0, 1, 0 })
    s, c = 0, -1
  end
  return rowsAxisAngle(unit(k), c, s)
end

-- Rows of "a, then b": (v a) b = v (a b).
local function mulRows(a, b)
  local r = {}
  for i = 1, 3 do
    r[i] = {}
    for j = 1, 3 do r[i][j] = a[i][1] * b[1][j] + a[i][2] * b[2][j] + a[i][3] * b[3][j] end
  end
  return r
end

-- One entry's connections in the plan frame: { entryIdx, macro, name, pos, dir, used }.
local function connectionsOf(entryIdx, macroName, pose, usedNames)
  local list = {}
  for _, c in ipairs(sab.Connections(macroName)) do
    local p = rotate(c.pos, pose.rows)
    list[#list + 1] = { entryIdx = entryIdx, macro = macroName, name = c.name,
      pos = { p[1] + pose.x, p[2] + pose.y, p[3] + pose.z }, dir = unit(rotate(c.dir, pose.rows)),
      used = usedNames and usedNames[c.name] or false }
  end
  return list
end

-- Every entry's connections in the plan frame with the used ones marked.
function sab.PlanConnections(editor)
  local plan = sab.ReadPlan()
  local used = {}
  for _, e in ipairs(plan) do
    if e.connection ~= "" then
      used[e.idx] = used[e.idx] or {}
      used[e.idx][e.connection] = true
    end
    if e.predecessorConnection ~= "" then
      used[e.predecessorIdx] = used[e.predecessorIdx] or {}
      used[e.predecessorIdx][e.predecessorConnection] = true
    end
  end
  local list = {}
  for _, e in ipairs(plan) do
    local pose = checkedPose(editor, e)
    if pose then
      for _, c in ipairs(connectionsOf(e.idx, e.macro, pose, used[e.idx])) do list[#list + 1] = c end
    end
  end
  return list
end

-- The module pose that puts moduleConn onto a station connection at world sPos pointing along sDir,
-- directions opposed, turned by roll (radians) about that axis: { pos = { x, y, z }, rows }.
function sab.PoseForWorld(sPos, sDir, moduleConn, roll)
  local rows = rowsFromTo(unit(moduleConn.dir), { -sDir[1], -sDir[2], -sDir[3] })
  if roll and roll ~= 0 then rows = mulRows(rows, rowsAxisAngle(unit(sDir), math.cos(roll), math.sin(roll))) end
  local mPos = rotate(moduleConn.pos, rows)
  return { pos = { x = sPos[1] - mPos[1], y = sPos[2] - mPos[2], z = sPos[3] - mPos[3] }, rows = rows }
end

function sab.PoseForPair(entryPose, stationConn, moduleConn, roll)
  local eRows = entryPose.rows
  local sPos = rotate(stationConn.pos, eRows)
  return sab.PoseForWorld({ sPos[1] + entryPose.x, sPos[2] + entryPose.y, sPos[3] + entryPose.z },
    unit(rotate(stationConn.dir, eRows)), moduleConn, roll)
end

-- The editor's snap search from the floating transform as written.
function sab.Snap(editor)
  return ExtraUI.GetConstructionMapSnap(editor) or { snapped = false, valid = false }
end

-- Drops the float also while the real cursor picks it.
local function dropFloating(editor)
  local holomap = sab.menu.holomap
  if not (editor and ExtraUI.DropConstructionMapFloating(editor)) then C.AddFloatingSequenceToConstructionPlan(holomap) end
end

-- *** one placement ***
-- Frame 1: float the macro. Frame 2: write its transform, run the editor's snap search, drop, all in
-- one chunk, so the drag code's cursor write never reaches the search and the nearest compatible pair
-- to the written pose wins. The editor refuses a drop in the frame the module was floated.

local VALID_RETRIES = 10
-- a failed placement starts over from a new float this many times before the run stops
local FLOAT_RETRIES = 3

-- Ships of any owner within margin of a station-frame box.
local function trafficNear(box, margin)
  local station = sab.menu.container
  local sector = GetComponentData(ConvertStringTo64Bit(tostring(station)), "sectorid")
  local list, seen = {}, {}
  for _, f in ipairs(GetLibrary("factions") or {}) do
    local owner = f.id
    for _, o in ipairs(GetContainedObjectsByOwner(owner, sector) or {}) do
      local id = ConvertIDTo64Bit(o)
      if id and not seen[tostring(id)] and C.IsComponentClass(id, "ship") then
        seen[tostring(id)] = true
        local p = C.GetPositionalOffset(id, station)
        local v, gap = { p.x, p.y, p.z }, 0
        for i = 1, 3 do gap = math.max(gap, box.min[i] - v[i], v[i] - box.max[i]) end
        if gap <= margin then
          list[#list + 1] = string.format("%s (%s) %s at %.0f %.0f %.0f, gap %.0f", ffi.string(C.GetComponentName(id)), ffi.string(C.GetObjectIDCode(id)),
            owner, p.x, p.y, p.z, gap)
        end
      end
    end
  end
  return list
end

local function traceTraffic(item, box)
  if sab.debugLevel ~= "trace" or not box then return end
  local list = trafficNear(box, 500)
  sab.Trace("%s refused: valid per frame %s, box %.0f..%.0f x %.0f..%.0f x %.0f..%.0f, %d ships within 500 m", item.macro, item.validTrail or "-",
    box.min[1], box.max[1], box.min[2], box.max[2], box.min[3], box.max[3], #list)
  for _, s in ipairs(list) do sab.Trace("  %s", s) end
end

-- The snapped pose equals the planned one (within a metre and a near-identical rotation).
local function samePlace(pose, pos, rows)
  if math.abs(pose.x - pos.x) > 1 or math.abs(pose.y - pos.y) > 1 or math.abs(pose.z - pos.z) > 1 then return false end
  for i = 1, 3 do
    local a, b = pose.rows[i], rows and rows[i]
    if b and a[1] * b[1] + a[2] * b[2] + a[3] * b[3] < 0.999 then return false end
  end
  return true
end

-- above 1 the floats go undragged; the editor commits one drop a frame whatever the rate
local PER_FRAME = 2

local function beginPlacement(run, item)
  local menu = sab.menu
  run.countBefore = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false))
  -- dragged: the drop waits a frame; not dragged: the editor takes it in the frame of the float. A free drop
  -- is never dragged: a dragged float follows the cursor. The undragged add refuses some valid placements.
  item.dragged = (PER_FRAME <= 1 or (item.floatRetries or 0) > 0) and not item.free
  C.AddMacroToConstructionMap(menu.holomap, item.macro, item.dragged)
  menu.floatingNewModule = item.macro
  run.phase = "drop"
end

local function finishPlacement(run, item)
  local menu = sab.menu
  local editor = sab.Editor()
  if not (editor and sab.HasFloating(editor)) then
    C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
    menu.floatingNewModule = nil
    run.failed = run.failed + 1
    sab.Error(editor and "%s is not floating any more" or "no editor for %s", item.macro)
    return false
  end
  local pos, rows, pair = item.pos, item.rows, item.pair
  local entryIdx = pair and pair.entryIdx
  if entryIdx == "last" then entryIdx = run.lastPlacedIdx elseif type(entryIdx) == "table" then entryIdx = entryIdx.placedIdx end
  if (item.after and not item.after.placedIdx) or (pair and not entryIdx) then
    C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
    menu.floatingNewModule = nil
    run.failed = run.failed + 1
    sab.Debug("%s: the skeleton chain broke before it", item.macro)
    return false
  end
  if pair then
    local entry = entryIdx and sab.EntryPose(editor, entryIdx)
    local stationConn, moduleConn
    for _, c in ipairs(entry and sab.Connections(run.macros[entryIdx]) or {}) do
      if c.name == pair.predecessorConnection then stationConn = c end
    end
    for _, c in ipairs(sab.Connections(item.macro)) do
      if c.name == pair.connection then moduleConn = c end
    end
    if not (entry and stationConn and moduleConn) then
      C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
      menu.floatingNewModule = nil
      run.failed = run.failed + 1
      sab.Debug("no such pair for %s: entry %s %s / %s", item.macro, tostring(entryIdx), tostring(pair.predecessorConnection), tostring(pair.connection))
      return false
    end
    local pose = sab.PoseForPair(entry, stationConn, moduleConn, item.roll)
    pos, rows = pose.pos, pose.rows
  end
  -- a float drops only inside the plot
  local size = sab.sizes[item.macro]
  local box = size and sab.geo.worldBox(size, { pos.x, pos.y, pos.z }, rows or sab.ReadFloating(editor).rows)
  if run.plot and box then sab.FitPlot(box, false) end
  sab.WriteFloating(editor, pos, rows)
  local snap = sab.Snap(editor)
  -- alone: a free drop that must not snap (a detached grid's root)
  local wrongEntry = snap.snapped and ((item.entryIdx and snap.entryIdx ~= item.entryIdx) or item.alone
    or (pair and (snap.entryIdx ~= entryIdx or snap.connection ~= pair.connection or snap.predecessorConnection ~= pair.predecessorConnection)))
  -- a module touching two free connections may take the other one: the same place is the planned placement
  if wrongEntry and pair and not item.entryIdx and samePlace(snap.pose, pos, rows) then
    sab.Debug("%s: snapped to entry %d %s / %s, the planned place", item.macro, snap.entryIdx, snap.predecessorConnection, snap.connection)
    wrongEntry = false
  end
  if (snap.snapped and not wrongEntry) or (item.free and snap.valid and not (item.alone and snap.snapped)) then
    dropFloating(editor)
  end
  local count = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false))
  -- a snap to the wanted entry the editor calls invalid can be a passing state, so is a free drop not checked
  -- yet: stay floated, retry next frames
  local pending = (pair and snap.snapped and not wrongEntry) or (item.free and not snap.snapped and not snap.valid)
  if count <= run.countBefore and pending then
    if sab.debugLevel == "trace" then item.validTrail = (item.validTrail or "") .. (snap.valid and "1" or "0") end
    -- refused twice in a row at a valid pose: the undragged add's refusal, only a dragged float takes it
    item.validRefused = snap.valid and (item.validRefused or 0) + 1 or 0
    local undraggedRefusal = item.validRefused >= 2 and not item.dragged
    if undraggedRefusal then
      sab.Debug("%s: refused twice at a valid pose, the next float is dragged", item.macro)
    elseif (item.validRetries or 0) < VALID_RETRIES then
      item.validRetries = (item.validRetries or 0) + 1
      return false, true
    end
    traceTraffic(item, box)
    -- the body test refuses a pose whose boxes are clear: drop it once with that test off
    if pair and snap.snapped and not wrongEntry and size and not undraggedRefusal then
      -- the box at the pose the editor drops, not the planned one (samePlace allows a metre)
      local dropBox = sab.geo.worldBox(size, { snap.pose.x, snap.pose.y, snap.pose.z }, snap.pose.rows)
      local clear, why, other = sab.BoxesClear(run, dropBox, snap.entryIdx)
      if not clear then
        if other then item.overlapAt = { pose = snap.pose, entryIdx = other } end
        sab.Debug("%s: %s, the module overlap test stays on", item.macro, why)
        if sab.debugLevel ~= "none" then sab.Debug("  %s", sab.RefusalText(run, item, editor, snap, dropBox)) end
      else
        C.SetConstructionMapCollisionDetection(menu.holomap, false)
        local again = sab.Snap(editor)
        if again.snapped and again.entryIdx == snap.entryIdx and again.connection == snap.connection
            and again.predecessorConnection == snap.predecessorConnection then
          dropFloating(editor)
          count = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false))
          sab.Debug("%s: %s with the module overlap test off, the boxes are clear", item.macro, count > run.countBefore and "dropped" or "refused")
          local rec = item.gridRec
          if count > run.countBefore and rec and rec.pose and rec.pose.wrap then
            sab.Debug("%s: it wraps the cross of entry %d, its body may touch that cross", item.macro, snap.entryIdx)
          end
          if count <= run.countBefore and sab.debugLevel ~= "none" then sab.Debug("  %s", sab.RefusalText(run, item, editor, snap, dropBox)) end
        else
          sab.Debug("%s: the snap moved with the module overlap test off, not dropped", item.macro)
        end
        C.SetConstructionMapCollisionDetection(menu.holomap, true)
      end
    end
  end
  if (item.validRetries or 0) > 0 then sab.Debug("%s: %d retries for the editor's valid flag", item.macro, item.validRetries) end
  if count > run.countBefore then
    local added = sab.ReadPlanLast()
    menu.floatingNewModule = nil
    -- not this one module: the player changed the plan, Tick stops the run
    if count ~= run.countBefore + 1 or added.macro ~= item.macro then return false, true end
    -- the dragged float's stale body check let in a pose the editor refused for a placed box: take it out
    local o = item.overlapAt
    if o and samePlace(o.pose, added.offset) then
      C.RemoveItemFromConstructionMap2(menu.holomap, added.idx, false)
      run.failed = run.failed + 1
      sab.Debug("%s: dropped into entry %d %s by the dragged float, taken out", item.macro, o.entryIdx, tostring(run.macros[o.entryIdx]))
      return false
    end
    run.planCount = count
    run.placed = run.placed + 1
    applyDefaultLoadout(added)
    sab.Debug("placed %s as entry %d: %s on entry %d %s at %.0f %.0f %.0f", item.macro, added.idx, added.connection, added.predecessorIdx, added.predecessorConnection, added.offset.x, added.offset.y, added.offset.z)
    return true
  end
  C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
  menu.floatingNewModule = nil
  run.failed = run.failed + 1
  if item.spurAnchor then item.spurAnchor.spurFailed = true end
  if wrongEntry then
    sab.Debug("%s at %.0f %.0f %.0f snapped to entry %d %s / %s instead", item.macro, pos.x, pos.y, pos.z, snap.entryIdx, snap.predecessorConnection, snap.connection)
  elseif snap.snapped then
    sab.Debug("%s on entry %d rejected by the editor (valid %s): %s / %s, roll %.0f deg, at %.0f %.0f %.0f", item.macro, snap.entryIdx, tostring(snap.valid),
      pair and pair.predecessorConnection or "-", pair and pair.connection or "-", math.deg(item.roll or 0), pos.x, pos.y, pos.z)
  elseif item.free then
    sab.Debug("free drop of %s at %.0f %.0f %.0f refused by the editor (valid %s)", item.macro, pos.x, pos.y, pos.z, tostring(snap.valid))
  else
    sab.Debug("no snap for %s at %.0f %.0f %.0f", item.macro, pos.x, pos.y, pos.z)
  end
  return false
end

-- *** packing ***
-- A pack item goes onto the free station connection that keeps the plan compact: candidates are every
-- free connection x every connection of the module x four rolls, nearest module centre to the plan's
-- anchor first, pre-checked in Lua against the plot and the placed boxes; the engine's snap (tags) and
-- valid flag (collision) give the verdict. Outer modules take outward connections only, placed last.
-- No place: the plot grows when it blocked candidates, then a connector grows outward from the edge and the item tries again. Further
-- connectors for the same item continue straight from the previous one's tip (a spur); the item tries the tip first.
-- A target plan on an empty plot takes the grid layout (station_architect_grid.lua) instead.

local OUTER = { "dockarea", "pier", "buildmodule", "defencemodule", "ventureplatform" }
local TRIES_PER_FRAME, CHECKS_PER_FRAME = 8, 400
local ROLLS = { 0, math.pi / 2, math.pi, 3 * math.pi / 2 }
local MAX_REACH, MAX_SPURS, PLOT_STEP, PLOT_MARGIN = 6, 3, 1000, 10
local AXES = { "x", "y", "z" }
local STRAIGHT = 0.9
local SPUR_GAP = 500
-- candidates sort by their level from the run's base first (levels run.levelH apart): a level fills before the next
local W_LEVEL = 1e10
-- classes with approach zones the engine keeps free (exclusionzones)
local COLUMN = { "dockarea", "pier", "buildmodule" }
local GROUP_CLASSES = { { "production", "production" }, { "processingmodule", "production" }, { "buildmodule", "build" },
  { "storage", "storage" }, { "habitation", "habitation" }, { "dockarea", "dock" }, { "pier", "pier" } }

local function groupOf(macro)
  for _, g in ipairs(GROUP_CLASSES) do
    if IsMacroClass(macro, g[1]) then return g[2] end
  end
  return "other"
end

local function outerClass(macro)
  for _, class in ipairs(OUTER) do
    if IsMacroClass(macro, class) then return true end
  end
  return nil
end

local function columnClass(macro)
  for _, class in ipairs(COLUMN) do
    if IsMacroClass(macro, class) then return true end
  end
  return nil
end

-- World AABB of a size record through a pose (pos as an array).
local function worldBox(size, pos, rows)
  local box = { min = { math.huge, math.huge, math.huge }, max = { -math.huge, -math.huge, -math.huge } }
  for sx = -1, 1, 2 do
    for sy = -1, 1, 2 do
      for sz = -1, 1, 2 do
        local w = rotate({ size.cX + sx * size.maxX, size.cY + sy * size.maxY, size.cZ + sz * size.maxZ }, rows)
        for i = 1, 3 do
          local v = w[i] + pos[i]
          if v < box.min[i] then box.min[i] = v end
          if v > box.max[i] then box.max[i] = v end
        end
      end
    end
  end
  return box
end

-- a macro's approach zones: the Extra UI API reads them from the engine on every call
local zonesOf = {}

-- The approach zones (exclusionzones, Extra UI API) of a macro through a pose, as boxes with their direction.
local function zoneBoxes(macro, pos, rows)
  local list = {}
  if zonesOf[macro] == nil and ExtraUI then zonesOf[macro] = ExtraUI.GetMacroDataEx(macro, "exclusionzones") or false end
  for _, z in ipairs(zonesOf[macro] or {}) do
    local m = mulRows(z.rows, rows)
    local at, mid = rotate(z.position, rows), rotate(z.centre, m)
    local box = { min = {}, max = {}, dir = unit(rotate(z.direction, rows)) }
    for j = 1, 3 do
      local h = (math.abs(m[1][j]) * z.size[1] + math.abs(m[2][j]) * z.size[2] + math.abs(m[3][j]) * z.size[3]) / 2
      local c = pos[j] + at[j] + mid[j]
      box.min[j], box.max[j] = c - h, c + h
    end
    list[#list + 1] = box
  end
  return list
end

local function overlaps(a, b, margin)
  for i = 1, 3 do
    if a.min[i] - margin >= b.max[i] or a.max[i] + margin <= b.min[i] then return false end
  end
  return true
end

-- touching faces are the engine's body test refusing a millimetre; deeper than this is a real overlap
local FLUSH_MARGIN = -0.5

-- A box clear of every placed box but the entry it attaches to, flush faces allowed; else false and why.
function sab.BoxesClear(run, box, entryIdx)
  if (run.unsized or 0) > 0 then return false, "an entry without a size" end
  for idx, b in pairs(run.boxes) do
    if idx ~= entryIdx and overlaps(box, b, FLUSH_MARGIN) then return false, "a placed box overlaps", idx end
  end
  return true
end

-- the editor refuses a body flush against an approach zone: a zone keeps this clearance
local ZONE_MARGIN = 10

-- A box within the clearance of a placed approach zone.
local function inZone(run, box)
  for _, zones in pairs(run.zones) do
    for _, z in ipairs(zones) do
      if overlaps(box, z, ZONE_MARGIN) then return true end
    end
  end
  return false
end

-- box a inside the plot b, clear of its faces
local function inside(a, b)
  for i = 1, 3 do
    if a.min[i] < b.min[i] + PLOT_MARGIN or a.max[i] > b.max[i] - PLOT_MARGIN then return false end
  end
  return true
end

-- For the log: what refuses a snapped drop. Probes the editor with the module overlap test off, drops nothing.
function sab.RefusalText(run, item, editor, snap, box)
  local ours, count, worst, depth, per = {}, 0, nil, nil, nil
  if run.plot and not inside(box, run.plot) then ours[#ours + 1] = "over a plot face" end
  if inZone(run, box) then ours[#ours + 1] = "in a placed approach zone" end
  for idx, b in pairs(run.boxes) do
    if idx ~= snap.entryIdx then
      local o = {}
      for i = 1, 3 do o[i] = math.min(box.max[i], b.max[i]) - math.max(box.min[i], b.min[i]) end
      local d = math.min(o[1], o[2], o[3])
      if d > -FLUSH_MARGIN then
        count = count + 1
        if not depth or d > depth then worst, depth, per = idx, d, o end
      end
    end
  end
  if worst then
    ours[#ours + 1] = string.format("%d placed boxes overlap, deepest entry %d %s by %.1f m (x %.1f, y %.1f, z %.1f)", count, worst,
      tostring(run.macros[worst]), depth, per[1], per[2], per[3])
  end
  -- how far the box reaches back past the connection it hangs by (the grid counts that part as loose)
  local back
  for _, c in ipairs(sab.Connections(item.macro)) do
    if c.name == snap.connection then
      local rows, cp = snap.pose.rows, rotate(c.pos, snap.pose.rows)
      local cw, dw = { cp[1] + snap.pose.x, cp[2] + snap.pose.y, cp[3] + snap.pose.z }, unit(rotate(c.dir, rows))
      back = 0
      for i = 1, 3 do back = back + math.max(dw[i] * (box.max[i] - cw[i]), dw[i] * (box.min[i] - cw[i])) end
    end
  end
  local holomap = sab.menu.holomap
  C.SetConstructionMapCollisionDetection(holomap, false)
  local off = sab.Snap(editor)
  C.SetConstructionMapCollisionDetection(holomap, true)
  local same = off.snapped and off.entryIdx == snap.entryIdx and off.connection == snap.connection
  local verdict = "invalid with the module overlap test off: an approach zone or the plot"
  if not same then
    verdict = "the snap moves with the module overlap test off"
  elseif off.valid then
    verdict = "valid with the module overlap test off: the module body test"
  end
  return string.format("editor: %s; boxes: %s; box reaches %s m back past %s", verdict, ours[1] and table.concat(ours, ", ") or "clear",
    back and string.format("%.1f", back) or "?", tostring(snap.connection))
end

local function addEntry(run, idx, macro, pose)
  run.n = run.n + 1
  run.macros[idx], run.poses[idx] = macro, pose
  run.sum[1], run.sum[2], run.sum[3] = run.sum[1] + pose.x, run.sum[2] + pose.y, run.sum[3] + pose.z
  local size = sab.sizes[macro]
  if size then
    local box = worldBox(size, { pose.x, pose.y, pose.z }, pose.rows)
    run.boxes[idx] = box
    if columnClass(macro) then run.zones[idx] = zoneBoxes(macro, { pose.x, pose.y, pose.z }, pose.rows) end
    if run.plot then sab.FitPlot(box, false) end
  else
    -- no box to test against: the drop with the module overlap test off is not taken on this plan
    run.unsized = (run.unsized or 0) + 1
  end
end

local function readPlot(run)
  local menu = sab.menu
  local size, centre = C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container)
  sab.plotLimit = plot.limits()
  run.plot = { min = { centre.x - size.x / 2, centre.y - size.y / 2, centre.z - size.z / 2 },
    max = { centre.x + size.x / 2, centre.y + size.y / 2, centre.z + size.z / 2 } }
end

-- A station from a macro-only saved plan holds its modules as roots (no predecessor) stacked at its origin.
-- run.stacked: two or more such roots, run.stackedIdx those entries; run.comp: each entry's connected part, keyed
-- by one of its entries.
local function readStacked(run, plan)
  local parent, stacked = {}, 0
  run.stackedIdx = {}
  local function find(i)
    while parent[i] ~= i do i = parent[i] end
    return i
  end
  for _, e in ipairs(plan) do parent[e.idx] = e.idx end
  for _, e in ipairs(plan) do
    if parent[e.predecessorIdx] then
      parent[find(e.idx)] = find(e.predecessorIdx)
    else
      local o = e.offset
      if math.abs(o.x) < 1 and math.abs(o.y) < 1 and math.abs(o.z) < 1 and math.abs(o.yaw) < 0.01 and math.abs(o.pitch) < 0.01
          and math.abs(o.roll) < 0.01 then
        stacked = stacked + 1
        run.stackedIdx[e.idx] = true
      end
    end
  end
  run.stacked = stacked >= 2
  run.comp = {}
  for _, e in ipairs(plan) do run.comp[e.idx] = find(e.idx) end
  if run.stacked then sab.Debug("stacked station: %d of %d entries are roots at its origin", stacked, #plan) end
end

-- The plan's connections, boxes, anchor and plot at the start of a run.
local function readPlanState(run, editor)
  run.conns = sab.PlanConnections(editor)
  run.boxes, run.zones, run.macros, run.poses, run.sum, run.n, run.unsized = {}, {}, {}, {}, { 0, 0, 0 }, 0, 0
  local plan = sab.ReadPlan()
  for _, e in ipairs(plan) do
    local pose = checkedPose(editor, e)
    if pose then addEntry(run, e.idx, e.macro, pose) end
  end
  readStacked(run, plan)
  readPlot(run)
end

-- What stands, for the keys of the jobs that depend on it: every entry with its pose and connection, the plot's faces; "" for an empty plan.
function sab.StandKey(entries)
  if #entries == 0 then return "" end
  local parts = {}
  for i, e in ipairs(entries) do
    local o = e.offset
    parts[i] = string.format("%s@%.0f,%.0f,%.0f,%.2f,%.2f,%.2f<%d%s%s", e.macro, o.x, o.y, o.z, o.yaw, o.pitch, o.roll, e.predecessorIdx, e.predecessorConnection,
      e.connection)
  end
  parts[#parts + 1] = "plot " .. plot.facesText(plot.extents())
  return table.concat(parts, ";")
end

-- A plot's face distances from the station's position in metres, { pos = { x, y, z }, neg = { x, y, z } };
-- a map-reserved plot has faces half a step out.
function plot.extentsOf(size, centre)
  local e = { pos = {}, neg = {} }
  for i, axis in ipairs(AXES) do
    e.pos[i] = size[axis] / 2 + centre[axis]
    e.neg[i] = size[axis] / 2 - centre[axis]
  end
  return e
end

function plot.extents()
  local menu = sab.menu
  return plot.extentsOf(C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container))
end

-- The km a plot may take per axis in vanilla: the map menu hands its limit less the opposite side to the helper of its sliders.
function plot.vanillaLimit()
  if plot.limit then return plot.limit end
  local map, most = Helper.getMenu and Helper.getMenu("MapMenu"), nil
  if map and map.updatePlotSliders then
    local sliders, data, set = map.plotsliders, map.plotData, Helper.setSliderCellValue
    map.plotsliders = { { table = { id = 0 }, row = 1, col = 1, dimension = "posX" } }
    map.plotData = { dimensions = { posX = 0, negX = 0 } }
    Helper.setSliderCellValue = function(_, _, _, _, max) most = max end
    local ok, err = pcall(map.updatePlotSliders)
    map.plotsliders, map.plotData, Helper.setSliderCellValue = sliders, data, set
    if not ok then sab.Debug("plot limit not read: %s", tostring(err)) end
  end
  local read = type(most) == "number" and most >= 1
  plot.limit = read and math.floor(most) or 20
  sab.Debug("plot limit %d km, %s", plot.limit, read and "from the map menu" or "assumed")
  return plot.limit
end

-- Metres of a face as steps, whole ones exact.
function plot.steps(metres)
  return math.floor(metres / PLOT_STEP * 1000 + 0.5) / 1000
end

-- The km the plot may take per axis: vanilla's limit, more when the option allows it, or what a larger plot has.
-- fresh: a plot not placed yet.
function plot.limits(fresh)
  local km, most = plot.vanillaLimit(), sab.largestPlot or 20
  -- 20 is the option's "as the game", also where a mod lowers the limit
  if most > 20 then km = math.max(km, most) end
  ---@type number[]
  local limits = { km, km, km }
  if fresh then return limits end
  local have = plot.extents()
  -- never below the faces plot.change starts from
  for i = 1, 3 do limits[i] = math.max(km, plot.steps(have.pos[i]) + plot.steps(have.neg[i])) end
  return limits
end

function plot.kmText(km)
  return string.format(km % 1 == 0 and "%d" or "%.1f", km)
end

-- The limit for a message: one number, or all three when they differ.
function plot.limitText()
  local limit = sab.plotLimit or plot.limits()
  local x, y, z = plot.kmText(limit[1]), plot.kmText(limit[2]), plot.kmText(limit[3])
  return x == y and y == z and x or x .. " x " .. y .. " x " .. z
end

-- The plot box drawn anew after a plot change: at once on 9.00, on 8.00 by plot.flush once no run is on.
function plot.redraw()
  if plot.update then plot.update(sab.menu.holomap) else plot.stale = true end
end

-- 8.00: the construction map rebuilt as vanilla's loadout editor leaves it (plan and camera kept, planned modules
-- then drawn as holograms); it draws the plot as it is now.
function plot.flush()
  local menu = sab.menu
  if not plot.stale or sab.run or not (menu and menu.holomap and menu.holomap ~= 0) then return end
  plot.stale = nil
  C.StoreConstructionMapState(menu.holomap)
  local state = ffi.new("HoloMapState")
  C.GetMapState(menu.holomap, state)
  C.ShowConstructionMap(menu.holomap, menu.container, "", true)
  menu.applySettings()
  C.SetMapState(menu.holomap, state)
  sab.Debug("plot box redrawn: construction map restored")
end

-- The plot the licence was paid for (vanilla's Reset size); all 0 when none was.
function plot.paid()
  local menu = sab.menu
  return plot.extentsOf(C.GetPaidBuildPlotSize(menu.container), C.GetPaidBuildPlotCenterOffset(menu.container))
end

function plot.sameFaces(a, b)
  for i = 1, 3 do
    if math.abs(a.pos[i] - b.pos[i]) > 1 or math.abs(a.neg[i] - b.neg[i]) > 1 then return false end
  end
  return true
end

-- Each face of the plot that box (station coordinates; the station's position stays inside) passes moved on its own to
-- a whole step from the station's position; shrink moves all faces, inwards too. Capped per axis.
-- Returns the face moves (metres per axis), whether any face moves, the new faces in steps and, for a box past the
-- limit, { need, limit } in km of the axis furthest over.
function plot.change(box, shrink, quiet)
  local have, limits = plot.extents(), plot.limits()
  local pos, neg, change = { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }, false
  local faces, over = { pos = {}, neg = {}, uncapped = {} }, nil
  for i, axis in ipairs(AXES) do
    local hp, hn = plot.steps(have.pos[i]), plot.steps(have.neg[i])
    -- the editor refuses a module whose box ends on a plot face; 1 m slack for the placement's float noise
    local function face(need, stands)
      local km = math.max(0, math.ceil(need / PLOT_STEP - 0.001))
      -- a face round the box never moves out, one at half a kilometre neither
      if need <= stands * PLOT_STEP + 1 then return shrink and math.min(km, stands) or stands end
      return math.max(km, shrink and 0 or stands)
    end
    local p, n = face(box.max[i] + PLOT_MARGIN, hp), face(PLOT_MARGIN - box.min[i], hn)
    if p + n == 0 then p = 1 end
    faces.uncapped[i] = p + n
    if p + n > limits[i] then
      if not over or p + n - limits[i] > over.need - over.limit then over = { need = p + n, limit = limits[i] } end
      if not quiet then sab.Debug("the layout needs %.1f km on %s, above the plot cap %.1f km", p + n, axis, limits[i]) end
      while p + n > limits[i] do
        if p - hp >= n - hn and p > 0 then p = p - 1 else n = n - 1 end
        if not shrink then p, n = math.max(p, hp), math.max(n, hn) end
      end
    end
    pos[axis], neg[axis] = p * PLOT_STEP - have.pos[i], n * PLOT_STEP - have.neg[i]
    if math.abs(pos[axis]) > 1 or math.abs(neg[axis]) > 1 then change = true end
    faces.pos[i], faces.neg[i] = p, n
  end
  return pos, neg, change, faces, over
end

-- The faces f (steps) with each part of a km moved out to a whole one where the limit allows; returned as plot.change does.
function plot.whole(f)
  local have, limits = plot.extents(), plot.limits()
  local pos, neg, change = { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }, false
  local faces = { pos = {}, neg = {} }
  for i, axis in ipairs(AXES) do
    local p, n = f.pos[i], f.neg[i]
    if math.ceil(p) + n <= limits[i] then p = math.ceil(p) end
    if p + math.ceil(n) <= limits[i] then n = math.ceil(n) end
    pos[axis], neg[axis] = p * PLOT_STEP - have.pos[i], n * PLOT_STEP - have.neg[i]
    if math.abs(pos[axis]) > 1 or math.abs(neg[axis]) > 1 then change = true end
    faces.pos[i], faces.neg[i] = p, n
  end
  return pos, neg, change, faces
end

function plot.sizeOf(f)
  return { x = (f.pos[1] + f.neg[1]) * PLOT_STEP, y = (f.pos[2] + f.neg[2]) * PLOT_STEP, z = (f.pos[3] + f.neg[3]) * PLOT_STEP }
end

-- The whole-km faces the plot grows to for box (station frame), capped; uncapped: steps per axis before the cap.
function sab.PlotFaces(box)
  return select(4, plot.change(box, false, true))
end

-- The part of a box that stands (station frame) within the plot as it is: what the game let stand past a face needs no more plot.
function sab.InPlot(box)
  local e, cut = plot.extents(), { min = {}, max = {} }
  for i = 1, 3 do
    local lo, hi = PLOT_MARGIN - e.neg[i], e.pos[i] - PLOT_MARGIN
    cut.min[i], cut.max[i] = math.min(hi, math.max(lo, box.min[i])), math.max(lo, math.min(hi, box.max[i]))
  end
  return cut
end

-- Per axis, the shift of box (metres) that leaves the plot the least growth, then the least plot once a run from an
-- empty plan has fitted it: its low face just inside a whole km face; 0 where nothing beats the box as it is.
function sab.PlotShift(box)
  local shift = { 0, 0, 0 }
  for i = 1, 3 do
    local lo, hi = box.min[i], box.max[i]
    local moved = { min = { box.min[1], box.min[2], box.min[3] }, max = { box.max[1], box.max[2], box.max[3] } }
    local function total(s)
      moved.min[i], moved.max[i] = lo + s, hi + s
      return select(4, plot.change(moved, false, true)).uncapped[i], select(4, plot.change(moved, true, true)).uncapped[i]
    end
    local best, grown, fitted = nil, total(0)
    for n = 0, math.ceil((hi - lo) / PLOT_STEP) + 2 do
      local s = PLOT_MARGIN - n * PLOT_STEP - lo
      local t, f = total(s)
      if t < grown or t == grown and (f < fitted or f == fitted and (not best or math.abs(s) < math.abs(best))) then best, grown, fitted = s, t, f end
    end
    shift[i] = best or 0
  end
  return shift
end

-- Vanilla's licence rule: free where the sector owner is nobody, the Xenon or the player.
function plot.isFree(sector)
  local owner = GetComponentData(sector, "owner")
  return owner == "ownerless" or owner == "xenon" or GetComponentData(sector, "isplayerowned")
end

-- The whole-step faces that hold box (station frame), as plot.change grows them.
function plot.boxFaces(box)
  local e = { pos = {}, neg = {} }
  for i = 1, 3 do
    e.pos[i] = math.max(0, math.ceil((box.max[i] + PLOT_MARGIN) / PLOT_STEP - 0.001)) * PLOT_STEP
    e.neg[i] = math.max(0, math.ceil((PLOT_MARGIN - box.min[i]) / PLOT_STEP - 0.001)) * PLOT_STEP
  end
  return e
end

-- sab.plotGrowth = { container, before, after }: the faces ahead of the runs' growth and as this mod last left the
-- plot; a plot unlike after was resized by hand. After each change this mod makes (have: the faces before it).
function plot.noteChange(have, growing)
  local menu, rec = sab.menu, sab.plotGrowth
  if not (rec and rec.container == menu.container and plot.sameFaces(have, rec.after)) then
    if not growing then return end
    rec = { container = menu.container, before = have }
    sab.plotGrowth = rec
  end
  rec.after = plot.extents()
end

function plot.facesText(e)
  return string.format("x +%.1f -%.1f, y +%.1f -%.1f, z +%.1f -%.1f km", e.pos[1] / 1000, e.neg[1] / 1000, e.pos[2] / 1000, e.neg[2] / 1000,
    e.pos[3] / 1000, e.neg[3] / 1000)
end

-- The runs' growth no plan needs any more undone: faces back to the record's before, never below box (station
-- frame, nil: none) nor a faction sector's paid plot; a face a fit moved inside before goes back out to it.
function plot.shrinkGrowth(why, box)
  local menu, rec = sab.menu, sab.plotGrowth
  if sab.run or not menu or menu.container == 0 or not rec or rec.container ~= menu.container then return end
  local have = plot.extents()
  if not plot.sameFaces(have, rec.after) then
    sab.Debug("plot growth kept (%s): the plot was resized by hand", why)
    sab.plotGrowth = nil
    return
  end
  local keep = { pos = { rec.before.pos[1], rec.before.pos[2], rec.before.pos[3] }, neg = { rec.before.neg[1], rec.before.neg[2], rec.before.neg[3] } }
  local function atLeast(e)
    for i = 1, 3 do keep.pos[i], keep.neg[i] = math.max(keep.pos[i], e.pos[i]), math.max(keep.neg[i], e.neg[i]) end
  end
  if box then atLeast(plot.boxFaces(box)) end
  local free = plot.isFree(GetComponentData(menu.container, "sectorid"))
  if not free then atLeast(plot.paid()) end
  local function back(k, h, b)
    if h > k then return k - h end
    return math.max(0, b - h)
  end
  local pos, neg, change = { x = 0, y = 0, z = 0 }, { x = 0, y = 0, z = 0 }, false
  for i, axis in ipairs(AXES) do
    pos[axis], neg[axis] = back(keep.pos[i], have.pos[i], rec.before.pos[i]), back(keep.neg[i], have.neg[i], rec.before.neg[i])
    if math.abs(pos[axis]) > 1 or math.abs(neg[axis]) > 1 then change = true end
  end
  if change then
    if not C.ExtendBuildPlot(menu.container, pos, neg, true) then
      sab.Debug("plot growth kept (%s): the change was refused", why)
      return
    end
    plot.redraw()
    if free then C.PayBuildPlotSize(menu.container, C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container)) end
    sab.panelDirty = true
  end
  rec.after = plot.extents()
  if change then sab.Debug("plot growth undone (%s): faces %s, before the runs %s", why, plot.facesText(rec.after), plot.facesText(rec.before)) end
  if plot.sameFaces(rec.after, rec.before) then sab.plotGrowth = nil end
end

-- The plot's faces moved by pos and neg (metres per axis); growing: a run's growth, undone when no plan needs it.
function plot.move(pos, neg, growing)
  local menu, have = sab.menu, plot.extents()
  if not C.ExtendBuildPlot(menu.container, pos, neg, true) then
    sab.Debug("plot change refused: +%.0f %.0f %.0f / -%.0f %.0f %.0f m", pos.x, pos.y, pos.z, neg.x, neg.y, neg.z)
    return false
  end
  plot.noteChange(have, growing)
  plot.redraw()
  if plot.isFree(GetComponentData(menu.container, "sectorid")) then
    C.PayBuildPlotSize(menu.container, C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container))
  end
  if sab.run then readPlot(sab.run) end
  local e = plot.extents()
  sab.Debug("plot faces now x +%.1f -%.1f, y +%.1f -%.1f, z +%.1f -%.1f km", e.pos[1] / 1000, e.neg[1] / 1000, e.pos[2] / 1000, e.neg[2] / 1000,
    e.pos[3] / 1000, e.neg[3] / 1000)
  return true
end

function sab.FitPlot(box, shrink)
  local pos, neg, change = plot.change(box, shrink)
  return change and plot.move(pos, neg, sab.run ~= nil and not shrink)
end

-- The plot after a placement on whole km; in a faction sector not where this alone would make a licence due.
function plot.finish()
  local have, f = plot.extents(), { pos = {}, neg = {} }
  for i = 1, 3 do f.pos[i], f.neg[i] = plot.steps(have.pos[i]), plot.steps(have.neg[i]) end
  local pos, neg, change, faces = plot.whole(f)
  if not change then return end
  local sector = ConvertIDTo64Bit(GetComponentData(sab.menu.container, "sectorid"))
  if not plot.isFree(sector) and plot.price(sector) <= 0 and plot.price(sector, plot.sizeOf(faces)) > 0 then
    sab.Debug("the plot keeps its half kilometres: whole ones would need a licence")
    return
  end
  plot.move(pos, neg, true)
end

-- The licence still to pay for the plot (vanilla's plot menu price); size: metres per axis, nil for the plot as it is now.
function plot.price(sector, size)
  local menu, buf = sab.menu, ffi.new(BOOL1, 0)
  size = size or C.GetBuildPlotSize(menu.container)
  local full = tonumber(C.GetBuildPlotPrice(sector, C.GetObjectPositionInSector(menu.container), size.x, size.y, size.z, "player"))
  return full - tonumber(C.GetBuildPlotPayment(menu.container, buf))
end

-- After the pack: the plot the layout grows to (run.plotBox, station frame) and its licence price less what is
-- paid, and the docks the layout found no room for within the plot cap (they are out of the items already);
-- either waits in phase "confirm" for the panel's answer, else the placement begins.
function sab.OfferPlot(run)
  local menu, box = sab.menu, run.plotBox
  local sector = ConvertIDTo64Bit(GetComponentData(menu.container, "sectorid"))
  local pos, neg, change, f, over
  -- a new station's plot is fitted to it at the end of the run
  if box then pos, neg, change, f, over = plot.change(box, run.fromEmpty, true) end
  -- a layout past the plot cap would leave modules outside: nothing is placed
  if over then
    sab.StopLayout(string.format("the layout needs %.1f km, above the plot cap of %.1f km", over.need, over.limit), { tooLarge = plot.kmText(over.need), limit = over.limit })
    return
  end
  local g = run.grid
  local noRoom = g and g.dockFailed > 0 and { g.dockFailed, g.dockTotal } or nil
  if noRoom then
    local bays, lost = {}, {}
    for it in pairs(g.dockLost) do
      if IsMacroClass(it.macro, "buildmodule") then lost[it.macro] = (lost[it.macro] or 0) + 1 end
    end
    for macro, n in pairs(lost) do bays[#bays + 1] = n .. " x " .. tostring(GetMacroData(macro, "name")) end
    table.sort(bays)
    noRoom.bays = bays[1] and table.concat(bays, ", ") or nil
    -- offered only while the station keeps a pier and a dock (standing modules count), else nothing is placed
    local piers, docks = 0, 0
    local function count(macro)
      if IsMacroClass(macro, "pier") then piers = piers + 1 elseif IsMacroClass(macro, "dockarea") or IsMacroClass(macro, "buildmodule") then docks = docks + 1 end
    end
    for _, e in ipairs(sab.ReadPlan()) do count(e.macro) end
    for _, it in ipairs(run.items) do count(it.macro) end
    if piers == 0 or docks == 0 then
      sab.StopLayout(string.format("%d of %d docks find no room within the plot cap and the station would keep %d piers and %d docks", noRoom[1], noRoom[2], piers, docks), { noRoom = noRoom })
      return
    end
    sab.Debug("%d of %d docks find no room within the plot cap (%d piers and %d docks stay): the player decides whether the rest is placed", noRoom[1], noRoom[2], piers, docks)
  end
  -- an upgrade is large only when the plot grows for it, and by the plot it leads to
  local grows = change and run.largePlot and not run.fromEmpty
  local offer = { sector = sector, price = 0, noRoom = noRoom, large = run.fromEmpty and run.largePlot or nil }
  if box and not plot.isFree(sector) then
    local size = plot.sizeOf(f)
    local price = plot.price(sector, size)
    -- one licence for the plot as plot.finish leaves it
    if price > 0 then
      pos, neg, change, f = plot.whole(f)
      size = plot.sizeOf(f)
      price = plot.price(sector, size)
    end
    local e = plot.extents()
    sab.Debug("plot after the pack: %.0f x %.0f x %.0f km, licence %d Cr to pay; plot now x +%.1f -%.1f, y +%.1f -%.1f, z +%.1f -%.1f km, layout x %.1f..%.1f, y %.1f..%.1f, z %.1f..%.1f km",
      size.x / 1000, size.y / 1000, size.z / 1000, price, e.pos[1] / 1000, e.neg[1] / 1000, e.pos[2] / 1000, e.neg[2] / 1000, e.pos[3] / 1000, e.neg[3] / 1000,
      box.min[1] / 1000, box.max[1] / 1000, box.min[2] / 1000, box.max[2] / 1000, box.min[3] / 1000, box.max[3] / 1000)
    offer.pos, offer.neg, offer.change, offer.size, offer.price = pos, neg, change, size, price
  end
  if grows then
    -- as plot.finish leaves it
    local w = select(4, plot.whole(f))
    if offer.price > 0 or plot.isFree(sector) or plot.price(sector, plot.sizeOf(w)) <= 0 then f = w end
    offer.large = { plot.kmText(f.pos[1] + f.neg[1]), plot.kmText(f.pos[2] + f.neg[2]), plot.kmText(f.pos[3] + f.neg[3]) }
  end
  -- before the way out: a run packed again keeps nothing of its first pack
  run.skipped, run.skippedBays = noRoom and noRoom[1] or 0, noRoom and noRoom.bays
  if offer.price <= 0 and not (noRoom or offer.large) then
    run.phase = "begin"
    return
  end
  run.offer, run.phase = offer, "confirm"
  sab.expanded, sab.panelDirty = true, true
end

-- The panel's answer to the offer, one question at a time: the docks left out or the larger plot first, then the licence; accept
-- pays (when due) and places, decline stops with nothing placed.
function sab.AnswerPlot(accept)
  ---@type table?
  local run = sab.run
  local o = run and run.offer
  if not o then return end
  if not accept then
    if o.noRoom or o.large then
      sab.StopLayout(o.noRoom and "docks without room declined" or "larger plot declined", { noRoom = o.noRoom, large = o.large })
      return
    end
    sab.StopRun("plot licence declined")
    sab.lastRun = { placed = 0, failed = 0, declined = true }
    return
  end
  if (o.noRoom or o.large) and o.price > 0 then
    sab.Debug("%s agreed; the licence is the next question", o.noRoom and o.noRoom[1] .. " docks left out" or "the larger plot")
    o.noRoom, o.large = nil, nil
    sab.panelDirty = true
    return
  end
  if GetPlayerMoney() < o.price then return end
  if o.price > 0 then
    local menu = sab.menu
    local have = plot.extents()
    if o.change and not C.ExtendBuildPlot(menu.container, o.pos, o.neg, true) then
      sab.Debug("plot change refused: +%.0f %.0f %.0f / -%.0f %.0f %.0f m", o.pos.x, o.pos.y, o.pos.z, o.neg.x, o.neg.y, o.neg.z)
      sab.StopRun("plot change refused")
      return
    end
    if o.change then plot.noteChange(have, true) end
    plot.redraw()
    -- the plot as extended is what gets paid; the offer was its prediction
    local price = math.min(o.price, plot.price(o.sector))
    if price > 0 then TransferPlayerMoneyTo(price, ConvertStringTo64Bit(tostring(C.GetSectorControlStation(o.sector)))) end
    C.PayBuildPlotSize(menu.container, C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container))
    sab.Debug("plot licence paid: %d Cr (offered %d)", price, o.price)
    readPlot(run)
  end
  run.offer, run.phase = nil, "begin"
  sab.panelDirty = true
end

-- The licence still due on a plot in a faction sector (a bill run grows it unpaid), nil when none is due.
function sab.PlotFee()
  local menu = sab.menu
  if sab.run or not menu or menu.container == 0 then return nil end
  local sector = ConvertIDTo64Bit(GetComponentData(menu.container, "sectorid"))
  if plot.isFree(sector) then return nil end
  local price = plot.price(sector)
  return price > 0 and price or nil
end

function sab.BuyPlot()
  local price = sab.PlotFee()
  if not price or GetPlayerMoney() < price then return end
  local menu = sab.menu
  local sector = ConvertIDTo64Bit(GetComponentData(menu.container, "sectorid"))
  TransferPlayerMoneyTo(price, ConvertStringTo64Bit(tostring(C.GetSectorControlStation(sector))))
  C.PayBuildPlotSize(menu.container, C.GetBuildPlotSize(menu.container), C.GetBuildPlotCenterOffset(menu.container))
  sab.Debug("plot licence paid: %d Cr", price)
  sab.panelDirty = true
end

-- What Optimize plot fits the plot to: the plan's modules, an empty box on an empty plan; nil while a plan
-- module has no known size or the editor is not reachable.
local function optimizeBox(log)
  local menu = sab.menu
  if sab.run or not menu or menu.holomap == 0 then return nil end
  local plan, missing = sab.ReadPlan(), {}
  for _, e in ipairs(plan) do
    if not sab.sizes[e.macro] then missing[#missing + 1] = e.macro end
  end
  if #missing > 0 then
    if log then sab.Debug("optimize plot: no size for %d plan modules (%s); the plot stays", #missing, missing[1]) end
    return nil
  end
  if #plan == 0 then return { min = { 0, 0, 0 }, max = { 0, 0, 0 } } end
  local box = sab.PlanBox()
  if not box and log then sab.Debug("optimize plot: the editor is not reachable; the plot stays") end
  return box
end

-- Offered only when the fit would move a face of the plot.
function sab.CanOptimizePlot()
  local box = optimizeBox(false)
  return box ~= nil and select(3, plot.change(box, true, true))
end

-- The plot fitted to the plan's modules on each side; on an empty plan one step each side of the station's position.
function sab.OptimizePlot()
  local box = optimizeBox(true)
  if box and sab.FitPlot(box, true) then
    plot.flush()
    sab.panelDirty = true
  end
end

-- The box around every plan entry with a known size, nil on an empty plan.
function sab.PlanBox()
  local editor = sab.Editor()
  if not editor then return nil end
  local box
  for _, e in ipairs(sab.ReadPlan()) do
    local size, pose = sab.sizes[e.macro], checkedPose(editor, e)
    if size and pose then
      local b = worldBox(size, { pose.x, pose.y, pose.z }, pose.rows)
      if box then
        for i = 1, 3 do
          if b.min[i] < box.min[i] then box.min[i] = b.min[i] end
          if b.max[i] > box.max[i] then box.max[i] = b.max[i] end
        end
      else
        box = b
      end
    end
  end
  return box
end

local function anchorOf(run)
  if run.n == 0 then
    local p = run.plot
    return { (p.min[1] + p.max[1]) / 2, (p.min[2] + p.max[2]) / 2, (p.min[3] + p.max[3]) / 2 }
  end
  return { run.sum[1] / run.n, run.sum[2] / run.n, run.sum[3] / run.n }
end

-- *** connectors ***
-- Connection geometry from the Extra UI API at the start of the run: every connector and, on the grid
-- route, every module (cached per Lua state).

sab.macroConns = sab.macroConns or {}

-- The first maker race; nil for a generic macro (an empty list).
local function raceOf(macro)
  local races = GetMacroData(macro, "makerraceid")
  if type(races) == "table" then return races[1] end
  return races ~= "" and races or nil
end

local function armOf(conns, dir)
  for _, c in ipairs(conns or {}) do
    if dot(c.dir, dir) > 0.9 then return c end
  end
  return nil
end

-- A grid cross has an arm on each of the six axis directions (a Boron cross has diagonal arms and none up or down).
local ARM_DIRS = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }
local function sixArms(conns)
  for _, d in ipairs(ARM_DIRS) do
    if not armOf(conns, d) then return false end
  end
  return true
end

-- Whether the set's owned blueprints hold a cross the grid can take; without one a run packs plain.
function sab.GridCross(set)
  for _, m in ipairs(sab.planner.Blueprints(set or "", "moduletypes_other")) do
    if IsMacroClass(m, "connectionmodule") then
      sab.macroConns[m] = sab.macroConns[m] or sab.Connections(m)
      if #(sab.macroConns[m] or {}) >= 6 and sixArms(sab.macroConns[m]) then return true end
    end
  end
  return false
end

-- Two opposed collinear connections on a thin body make a strut: length, own axis, end names.
local function strutOf(macro, conns)
  if #conns ~= 2 then return nil end
  local a, b = conns[1], conns[2]
  if dot(a.dir, b.dir) > -0.9 then return nil end
  local d = { b.pos[1] - a.pos[1], b.pos[2] - a.pos[2], b.pos[3] - a.pos[3] }
  local len = math.sqrt(dot(d, d))
  if len < 1 or dot(unit(d), b.dir) < 0.9 then return nil end
  local s = sab.sizes[macro]
  if s and (s.maxX + s.maxY + s.maxZ - len / 2) > 0.75 * len then return nil end
  return { length = len, vertical = math.abs(b.dir[2]) > 0.9, near = a.name, far = b.name }
end

-- A cross's arm lengths per axis (a Terran cross is 400 x 200 x 400), its longest arm (for the spurs), its cell.
local function crossShape(conns)
  ---@type number[]
  local arms = { 0, 0, 0 }
  local arm, cell = 0, {}
  for _, c in ipairs(conns) do
    local len = math.abs(dot(c.pos, c.dir))
    local axis = math.abs(c.dir[1]) > 0.9 and 1 or math.abs(c.dir[2]) > 0.9 and 2 or 3
    arm, arms[axis] = math.max(arm, len), math.max(arms[axis] or 0, len)
  end
  for i = 1, 3 do
    if arms[i] == 0 then arms[i] = arm end
    cell[i] = 2 * arms[i]
  end
  return arms, arm, cell
end

-- Owned blueprints of the plot's set, read live: the menu's lists are built when it opens. Without the planner,
-- the menu's list.
local function owned(lib)
  local planner = sab.planner
  if planner and planner.Blueprints then return planner.Blueprints(sab.menu.set or "", lib) end
  return sab.menu.modules and sab.menu.modules[lib] or {}
end

-- The owned connection modules as a kit: the cross only first, then the fewest grid items without a pose on it
-- (items: the grid route), then one of race (nil: none), then the smallest cell (the denser pack), the most arms,
-- the name; every strut length.
local function connectorKit(race, only, items, R)
  local kit, seen, seenV = { struts = {}, lengths = {}, vLengths = {} }, {}, {}
  for _, m in ipairs(owned("moduletypes_other")) do
    local conns = sab.macroConns[m]
    if conns and IsMacroClass(m, "connectionmodule") then
      local tier = (m == only and -1) or ((race ~= nil and raceOf(m) == race) and 0 or 1)
      if #conns >= 6 and not sixArms(conns) then
        sab.Trace("kit: %s has no arm on every axis, not a cross", m)
      elseif #conns >= 6 then
        local arms, arm, cell = crossShape(conns)
        local volume, cur = math.floor(cell[1] + 0.5) * math.floor(cell[2] + 0.5) * math.floor(cell[3] + 0.5), kit.cross
        local misfits, names = 0, {}
        if items and tier >= 0 then
          misfits, names = sab.grid.Misfits({ cell = cell, arms = arms }, items, R)
          sab.Trace("kit fit: %s, %d items without a grid pose%s", m, misfits, misfits > 0 and " (" .. table.concat(names, ", ") .. ")" or "")
        end
        local better = not cur or (tier < 0) ~= (cur.tier < 0) and tier < 0
        if cur and (tier < 0) == (cur.tier < 0) then
          if misfits ~= cur.misfits then
            better = misfits < cur.misfits
          elseif tier ~= cur.tier then
            better = tier < cur.tier
          else
            better = volume < cur.volume or (volume == cur.volume and (#conns > #cur.conns or (#conns == #cur.conns and m < cur.macro)))
          end
        end
        if better then
          kit.cross = { macro = m, tier = tier, conns = conns, volume = volume, misfits = misfits }
          kit.arms, kit.arm, kit.cell = arms, arm, cell
        end
      else
        local s = strutOf(m, conns)
        if s then
          s.macro, s.tier = m, tier
          kit.struts[#kit.struts + 1] = s
          local key = math.floor(s.length + 0.5)
          if not seen[key] then
            seen[key] = true
            kit.lengths[#kit.lengths + 1] = key
          end
          if s.vertical and not seenV[key] then
            seenV[key] = true
            kit.vLengths[#kit.vLengths + 1] = key
          end
        end
      end
    end
  end
  table.sort(kit.lengths, function(a, b) return a > b end)
  table.sort(kit.vLengths, function(a, b) return a > b end)
  return kit
end

local function strutFor(kit, length, vertical)
  local best, bestRank
  for _, s in ipairs(kit.struts) do
    if math.floor(s.length + 0.5) == length then
      local rank = s.tier * 2 + ((s.vertical == vertical) and 0 or 1)
      if not best or rank < bestRank or (rank == bestRank and s.macro < best.macro) then best, bestRank = s, rank end
    end
  end
  return best
end

-- for the grid layout (station_architect_grid.lua)
sab.geo = { rotate = rotate, unit = unit, mulRows = mulRows, worldBox = worldBox, zoneBoxes = zoneBoxes, armOf = armOf, strutFor = strutFor,
  column = columnClass, zoneMargin = ZONE_MARGIN, raceOf = raceOf, owned = owned }

-- The shortest combination of at most four struts spanning need or more: lengths, longest first.
local function spanWith(lengths, need)
  local best
  local function try(i, sum, count, picked)
    if sum >= need then
      if not best or sum < best.sum or (sum == best.sum and count < best.count) then
        best = { sum = sum, count = count, picked = {} }
        for k, len in ipairs(picked) do best.picked[k] = len end
      end
      return
    end
    if i > #lengths then return end
    for n = 0, 4 - count do
      for _ = 1, n do picked[#picked + 1] = lengths[i] end
      try(i + 1, sum + n * lengths[i], count + n, picked)
      for _ = 1, n do picked[#picked] = nil end
    end
  end
  try(1, 0, 0, {})
  return best and best.picked, best and best.sum
end

-- Struts from a connection of the base entry along dir, then a cross on their far end: pairs on the entry
-- placed just before. Nil when the cross has no arm against dir.
local function link(kit, chain, baseIdx, baseItem, baseConn, dir, lengths, vertical, turn)
  local back = armOf(kit.cross.conns, { -dir[1], -dir[2], -dir[3] })
  if not back then return nil end
  local prevIdx, prevConn, prevItem = baseIdx, baseConn, baseItem
  for k = 1, #lengths do
    local s = strutFor(kit, lengths[k], vertical)
    local it = { macro = s.macro, pair = { entryIdx = prevIdx, predecessorConnection = prevConn, connection = s.near },
      isConnector = true, after = prevItem, turn = turn, far = s.far }
    chain[#chain + 1] = it
    prevIdx, prevConn, prevItem = "last", s.far, it
  end
  local it = { macro = kit.cross.macro, pair = { entryIdx = prevIdx, predecessorConnection = prevConn, connection = back.name },
    isConnector = true, after = prevItem, turn = turn }
  chain[#chain + 1] = it
  return it
end

-- A straight spur for an item that found no place: struts and a cross out of the farthest outward free
-- connection, long enough for the module to sit beyond the station; the item then tries the spur tip first.
-- Also the answer to a pier on a crowded station.
-- The Lua pre-check of a spur: every strut and the cross posed along the chain inside the plot, clear of the
-- placed boxes (the anchor's entry excepted).
local function chainClear(run, chain, f)
  local pos, dir = f.pos, f.dir
  for _, it in ipairs(chain) do
    local near, far
    for _, c in ipairs(sab.macroConns[it.macro] or {}) do
      if c.name == it.pair.connection then near = c end
      if it.far and c.name == it.far then far = c end
    end
    if not near then return false end
    local pose = sab.PoseForWorld(pos, dir, near, 0)
    local size = sab.sizes[it.macro]
    if size then
      local box = worldBox(size, { pose.pos.x, pose.pos.y, pose.pos.z }, pose.rows)
      if not inside(box, run.plot) then return false end
      for idx, b in pairs(run.boxes) do
        if idx ~= f.entryIdx and overlaps(box, b, -5) then return false end
      end
      if inZone(run, box) then return false end
    end
    if far then
      local p = rotate(far.pos, pose.rows)
      pos, dir = { pose.pos.x + p[1], pose.pos.y + p[2], pose.pos.z + p[3] }, unit(rotate(far.dir, pose.rows))
    end
  end
  return true
end

local function spurFor(run, item)
  local kit, anchor = run.kit, anchorOf(run)
  local cands = {}
  for _, f in ipairs(run.conns) do
    if not f.used and not f.spurFailed then
      local v = { f.pos[1] - anchor[1], f.pos[2] - anchor[2], f.pos[3] - anchor[3] }
      local depth = math.sqrt(dot(v, v))
      if depth > 0 and dot(f.dir, v) / depth > 0.7 then cands[#cands + 1] = { f = f, dir = f.dir, depth = depth } end
    end
  end
  if #cands == 0 then return nil, "no free connection facing out" end
  table.sort(cands, function(a, b) return a.depth > b.depth end)
  local s = sab.sizes[item.macro]
  local extent = s and 2 * math.max(s.maxX, s.maxY, s.maxZ) or 1000
  for k = 1, math.min(#cands, 12) do
    local c = cands[k]
    local lengths = spanWith(kit.lengths, extent / 2 + SPUR_GAP - 2 * kit.arm)
    if lengths then
      local chain = {}
      local tip = link(kit, chain, c.f.entryIdx, nil, c.f.name, c.dir, lengths, math.abs(c.dir[2]) > 0.9, item.turn)
      if tip and chainClear(run, chain, c.f) then
        tip.reach, tip.owner, tip.spurDir = true, item, c.dir
        chain[1].spurAnchor = c.f
        return chain, string.format("from entry %d %s, %d struts", c.f.entryIdx, c.f.name, #chain - 1)
      end
    end
  end
  return nil, string.format("no clear spur among %d connections", #cands)
end

-- After a placement: the entry for chained items, the spur tip of a reach connector.
local function notePlaced(run, item, addedIdx, cand)
  item.placedIdx = addedIdx
  if item.reach and (cand or item.spurDir) then run.spur = { owner = item.owner, tipIdx = addedIdx, dir = cand and cand.f.dir or item.spurDir } end
end

-- Distinct approach directions of a dock module.
local function approaches(macro)
  local dirs, n = {}, 0
  for _, z in ipairs(ExtraUI and ExtraUI.GetMacroDataEx(macro, "exclusionzones") or {}) do
    local k = string.format("%.1f,%.1f,%.1f", z.direction[1], z.direction[2], z.direction[3])
    if not dirs[k] then dirs[k], n = true, n + 1 end
  end
  return n
end

-- The upgrade packed as a grid of its own beside the station, rooted on the bill's pier with the fewest approach directions,
-- without a pier on a free cross.
function sab.DetachedRoot(run)
  local pier
  for _, it in ipairs(run.items) do
    if IsMacroClass(it.macro, "pier") and (not pier or approaches(it.macro) < approaches(pier.macro)) then pier = it end
  end
  if pier then pier.rootPier = true end
  run.rootPier, run.detached = pier, true
  sab.Debug("a detached grid rooted on %s", pier and pier.macro or "a free cross")
end

-- The greedy route keeps the turns but places a turn's outer modules after its inner ones, so an early pier's
-- lanes cannot cover the connections the core grows on.
local function innerFirst(items)
  local index = {}
  for i, it in ipairs(items) do index[it] = i end
  table.sort(items, function(a, b)
    if (a.turn or 0) ~= (b.turn or 0) then return (a.turn or 0) < (b.turn or 0) end
    if (a.outer ~= nil) ~= (b.outer ~= nil) then return a.outer == nil end
    return index[a] < index[b]
  end)
end

-- An upgrade the leading race's kit cannot seed tries the owned kits of the crosses it stands on, most entries
-- first; not with a Modules race set. The leading kit stays when none seeds.
local function reseed(run)
  if run.moduleRace then return false end
  local lead, counts, order = run.kit, {}, {}
  for _, m in pairs(run.macros) do
    if m ~= lead.cross.macro and IsMacroClass(m, "connectionmodule") then counts[m] = (counts[m] or 0) + 1 end
  end
  for m in pairs(counts) do order[#order + 1] = m end
  table.sort(order, function(a, b) return counts[a] > counts[b] or (counts[a] == counts[b] and a < b) end)
  for _, m in ipairs(order) do
    local kit = connectorKit(raceOf(m), m)
    if kit.cross and kit.cross.macro == m then
      run.kit = kit
      if sab.grid.Seed(run) then
        sab.Debug("grid: the upgrade takes the kit of the %s it stands on", m)
        return true
      end
    end
  end
  run.kit = lead
  return false
end

-- The race with the most of the block's volume among habitats and production modules, and every race's volume; docks hang
-- outside the block, a storage's race follows its capacity, anything else is no part of the block's bulk.
function sab.LeadRace(items)
  local lead, volumes = nil, {}
  for _, it in ipairs(items) do
    local race = (it.group == "habitation" or it.group == "production") and raceOf(it.macro)
    if race then
      volumes[race] = (volumes[race] or 0) + (it.volume or 0)
      if not lead or volumes[race] > volumes[lead] then lead = race end
    end
  end
  return lead, volumes
end

-- The connector kit: the race the run sets, else the leading one.
local function pickKit(run)
  local lead, volumes = sab.LeadRace(run.items)
  if not run.dry then
    for race, v in pairs(volumes) do sab.Trace("kit vote: %s %.2f km3", race, 8 * v / 1e9) end
  end
  run.kitRace = run.moduleRace or lead
  run.kit = connectorKit(run.kitRace, nil, run.gridRoute and run.items, run.subdivide or sab.grid.subdivide)
  if not run.kit.cross then run.kit = nil end
end

-- An upgrade's grid: its lattice (the leading kit, the kits it stands on, its free connections; not on a stacked
-- station), else a grid of its own beside it; false without a kit.
local function upgradeGrid(run)
  if not run.kit then return false end
  if sab.grid.Seed(run) or reseed(run) or (not run.stacked and sab.grid.Seed(run, true)) then return true end
  sab.DetachedRoot(run)
  return true
end

-- A new station grows from its first pier: placed first, the root cross on it.
local function newStationRoot(run)
  for _, it in ipairs(run.items) do
    if IsMacroClass(it.macro, "pier") then
      run.rootPier = it
      return it
    end
  end
end

-- The connector kit for spurs, then the packer of the layout; a new station's grid without a six-armed connector stops (run.noKit).
local function finishLayout(run)
  pickKit(run)
  if run.kit then
    sab.Debug("connection kit: %s (%s), %d items without a grid pose", run.kit.cross.macro, run.kitRace or "no race leads", run.kit.cross.misfits)
  end
  if not run.gridRoute then
    run.phase = "begin"
    return
  end
  if sab.direct.Wanted(run) then
    sab.direct.Start(run)
    return
  end
  -- modules left without a place on an upgrade's free connections (grid pack) also take a grid of their own
  if not run.fromEmpty and not upgradeGrid(run) then
    sab.Debug("grid: the upgrade packs without the grid")
    run.gridRoute = false
    if run.turns then innerFirst(run.items) end
    run.phase = "begin"
    return
  end
  if not run.kit then
    run.packer, run.phase = coroutine.create(function(r) r.noLayout, r.noKit = true, true end), "pack"
    return
  end
  if run.fromEmpty and newStationRoot(run) then sab.Debug("new station: rooted on its first pier %s", run.rootPier.macro) end
  sab.grid.Start(run)
end

-- One sorted list per item: every free connection x every module connection x four rolls; an outer or reach
-- item takes outward connections only. Bonuses order the list: a reach connector continues straight from the
-- spur tip, an item retried after a connector takes the tip (its straight connection first).
local function buildCandidates(run, item)
  local anchor = anchorOf(run)
  local mconns = sab.Connections(item.macro)
  local size = sab.sizes[item.macro]
  local spur = run.spur
  local chain = item.reach and spur and spur.owner == item.owner and spur.tipIdx or nil
  local tip = (not item.reach) and spur and spur.owner == item and spur.tipIdx or nil
  local prefer = item.connectors and run.lastPlacedIdx
  local outwardOnly = item.outer or item.reach
  local list, free, outward = {}, 0, 0
  for _, f in ipairs(run.conns) do
    if not f.used then
      free = free + 1
      if dot(f.dir, { f.pos[1] - anchor[1], f.pos[2] - anchor[2], f.pos[3] - anchor[3] }) > 0 then outward = outward + 1 end
    end
  end
  -- a module with no connection to spare on the last free one would leave the items after it nowhere to go;
  -- an outer one on the last outward one would leave no place to grow a connector from
  item.closes = not item.isConnector and run.next < #run.items
      and (free + #mconns - 2 <= 0 or (item.outer and outward + #mconns - 2 <= 0))
  for _, f in ipairs(run.conns) do
    local accept = not f.used
    if accept and outwardOnly then accept = dot(f.dir, { f.pos[1] - anchor[1], f.pos[2] - anchor[2], f.pos[3] - anchor[3] }) > 0 end
    if accept then
      for _, m in ipairs(mconns) do
        local key = f.macro .. "|" .. f.name .. "|" .. item.macro .. "|" .. m.name
        if not sab.incompatible[key] then
          for _, roll in ipairs(ROLLS) do
            local pose = sab.PoseForWorld(f.pos, f.dir, m, roll)
            local c = { pose.pos.x, pose.pos.y, pose.pos.z }
            if size then
              local cc = rotate({ size.cX, size.cY, size.cZ }, pose.rows)
              c = { c[1] + cc[1], c[2] + cc[2], c[3] + cc[3] }
            end
            local dx, dy, dz = c[1] - anchor[1], c[2] - run.levelY, c[3] - anchor[3]
            local flat = dx * dx + dz * dz
            local score = math.floor(math.abs(dy) / run.levelH + 0.5) * W_LEVEL + (item.reach and -flat or flat + dy * dy)
            if chain and f.entryIdx == chain and dot(f.dir, spur.dir) > STRAIGHT then
              score = score - 4e15
            elseif tip and f.entryIdx == tip then
              score = score - 2e15 - (dot(f.dir, spur.dir) > STRAIGHT and 1e15 or 0)
            elseif prefer and f.entryIdx == prefer then
              score = score - 1e15
            end
            list[#list + 1] = { f = f, m = m, key = key, pose = pose, score = score, roll = roll }
          end
        end
      end
    end
  end
  table.sort(list, function(a, b) return a.score < b.score end)
  item.candidates, item.cursor, item.skips = list, 1, nil
  local first = (chain and string.format(", straight on from entry %d", chain))
      or (tip and string.format(", spur tip %d first", tip)) or (prefer and string.format(", entry %d first", prefer)) or (item.reach and ", reaching outward" or "")
  sab.Debug("%s: %d candidates, %d module connections, anchor %.0f %.0f %.0f%s", item.macro, #list, #mconns, anchor[1], anchor[2], anchor[3], first)
end

-- The Lua pre-check: inside the plot, clear of every placed box but the one it attaches to and of every
-- approach zone; a new zoned module's own zones clear of every body.
local function boxOk(run, item, cand)
  local size = sab.sizes[item.macro]
  if not size then return true end
  local box = worldBox(size, { cand.pose.pos.x, cand.pose.pos.y, cand.pose.pos.z }, cand.pose.rows)
  if not inside(box, run.plot) then
    -- the candidate needing the least plot growth, for growing only the faces it crosses
    local grow = 0
    for i = 1, 3 do grow = grow + math.max(0, run.plot.min[i] - box.min[i]) + math.max(0, box.max[i] - run.plot.max[i]) end
    if not item.plotNeed or grow < item.plotNeed.grow then item.plotNeed = { grow = grow, box = box } end
    return false, "plot"
  end
  -- the approach zones of the piers, dock areas and build modules: none entered, a new one's own zones clear of every body
  if inZone(run, box) then return false, "block" end
  if item.column then
    for _, z in ipairs(zoneBoxes(item.macro, { cand.pose.pos.x, cand.pose.pos.y, cand.pose.pos.z }, cand.pose.rows)) do
      for _, b in pairs(run.boxes) do
        if overlaps(z, b, ZONE_MARGIN) then return false, "block" end
      end
    end
  end
  for idx, b in pairs(run.boxes) do
    if idx ~= cand.f.entryIdx and overlaps(box, b, -5) then return false, "overlap" end
  end
  -- an item the grid left out, at its bill position: clear of what the grid still builds
  local R = item.early and run.reserve
  if R then
    for _, z in ipairs(R.zones) do
      if overlaps(box, z, ZONE_MARGIN) then return false, "reserved" end
    end
    for _, b in ipairs(R.bodies) do
      if overlaps(box, b, -5) then return false, "reserved" end
    end
    if item.column then
      for _, z in ipairs(zoneBoxes(item.macro, { cand.pose.pos.x, cand.pose.pos.y, cand.pose.pos.z }, cand.pose.rows)) do
        for _, b in ipairs(R.bodies) do
          if overlaps(z, b, ZONE_MARGIN) then return false, "reserved" end
        end
      end
    end
  end
  return true
end

local function skip(item, reason)
  item.skips = item.skips or { plot = 0, block = 0, overlap = 0, reserved = 0, closes = 0, incompatible = 0, elsewhere = 0, rejected = 0, refused = 0 }
  item.skips[reason] = item.skips[reason] + 1
end

local function addPlacement(run, editor, added, cand)
  local pose = checkedPose(editor, added)
  if not pose then return end
  addEntry(run, added.idx, added.macro, pose)
  run.lastPlacedIdx = added.idx
  cand.f.used = true
  for _, c in ipairs(connectionsOf(added.idx, added.macro, pose, { [added.connection] = true })) do
    run.conns[#run.conns + 1] = c
  end
end

local function samePair(snap, cand)
  return snap.snapped and snap.entryIdx == cand.f.entryIdx and snap.connection == cand.m.name and snap.predecessorConnection == cand.f.name
end

-- The drop of a candidate the editor calls valid: "placed", "changed", or nil when the editor refuses it.
local function dropCandidate(run, item, editor, cand, at)
  local menu = sab.menu
  dropFloating(editor)
  local count = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false))
  if count <= run.countBefore then
    skip(item, "refused")
    sab.Trace("%s: drop refused on entry %d %s / %s", item.macro, cand.f.entryIdx, cand.f.name, cand.m.name)
    return nil
  end
  local added = sab.ReadPlanLast()
  menu.floatingNewModule = nil
  if count ~= run.countBefore + 1 or added.macro ~= item.macro then return "changed" end
  run.planCount = count
  run.placed = run.placed + 1
  applyDefaultLoadout(added)
  addPlacement(run, editor, added, cand)
  notePlaced(run, item, added.idx, cand)
  sab.Debug("placed %s as entry %d: %s on entry %d %s (%s) at %.0f %.0f %.0f, candidate %d", item.macro, added.idx,
    added.connection, added.predecessorIdx, added.predecessorConnection, cand.f.macro, added.offset.x, added.offset.y, added.offset.z, at)
  if cand.roll ~= 0 then sab.Debug("  (roll %.0f deg)", math.deg(cand.roll)) end
  return "placed"
end

-- One frame of attempts for a pack item: "placed", "more", "exhausted" or "changed" (a drop not of this item).
local function tryCandidates(run, item, editor)
  local tries, checks = 0, 0
  while tries < TRIES_PER_FRAME and checks < CHECKS_PER_FRAME do
    local cand = item.candidates[item.cursor]
    if not cand then return "exhausted" end
    item.cursor = item.cursor + 1
    checks = checks + 1
    local ok, reason = boxOk(run, item, cand)
    if item.closes then ok, reason = false, "closes" end
    if cand.tested then
      ok = false
    elseif not ok then
      skip(item, reason)
    end
    if ok then
      tries = tries + 1
      cand.tested = true
      sab.WriteFloating(editor, cand.pose.pos, cand.pose.rows)
      local snap = sab.Snap(editor)
      if samePair(snap, cand) then
        if snap.valid then
          local r = dropCandidate(run, item, editor, cand, item.cursor - 1)
          if r then return r end
        else
          skip(item, "rejected")
          sab.Trace("%s: entry %d %s / %s rejected by the editor", item.macro, cand.f.entryIdx, cand.f.name, cand.m.name)
        end
      elseif snap.snapped then
        -- a nearer pair won the snap; the pair itself may still mate
        skip(item, "elsewhere")
        sab.Trace("%s: entry %d %s / %s snapped to entry %d %s / %s instead", item.macro, cand.f.entryIdx, cand.f.name, cand.m.name,
          snap.entryIdx, tostring(snap.predecessorConnection), tostring(snap.connection))
      else
        sab.incompatible[cand.key] = true
        skip(item, "incompatible")
        sab.Trace("%s: %s / %s on %s incompatible", item.macro, cand.f.name, cand.m.name, cand.f.macro)
      end
    end
  end
  return "more"
end

-- what the vanilla drop handler does after a mouse-driven placement; "last" selects the newest plan row
local function refreshPlanTable(placed)
  local menu = sab.menu
  menu.storePlanTableState()
  ---@diagnostic disable-next-line: inject-field
  if placed then menu.selectedRows.plan = "last" end
  menu.refreshPlan()
  menu.displayMenu()
end

local function advance(run)
  run.next = run.next + 1
  run.phase = "begin"
  if tonumber(C.GetNumBuildMapConstructionPlan(sab.menu.holomap, false)) > run.countBefore then sab.planRefresh = true end
end

-- The drop phase of a pack item; the module stays floated across frames while candidates remain.
local function packStep(run, item)
  local menu = sab.menu
  local editor = sab.Editor()
  if not (editor and sab.HasFloating(editor)) then
    C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
    menu.floatingNewModule = nil
    run.failed = run.failed + 1
    sab.Error(editor and "%s is not floating any more" or "no editor for %s", item.macro)
    advance(run)
    return
  end
  if not item.candidates then
    buildCandidates(run, item)
    run.searches = run.searches + 1
  end
  local result = tryCandidates(run, item, editor)
  if result == "more" or result == "changed" then return end
  if result == "placed" then
    advance(run)
    return
  end
  local s, total = item.skips or {}, #item.candidates
  local function skipsText()
    return string.format("%d candidates: plot %d, block %d, overlap %d, reserved %d, closes %d, incompatible %d, elsewhere %d, rejected %d, refused %d", total,
      s.plot or 0, s.block or 0, s.overlap or 0, s.reserved or 0, s.closes or 0, s.incompatible or 0, s.elsewhere or 0, s.rejected or 0, s.refused or 0)
  end
  C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
  menu.floatingNewModule = nil
  local need = item.plotNeed
  item.candidates, item.plotNeed = nil, nil
  if (s.plot or 0) > 0 and need and sab.FitPlot(need.box, false) then
    sab.Debug("%s: no place among %s; retrying in the grown plot", item.macro, skipsText())
    run.phase = "begin"
    return
  end
  -- no place clear of the grid's layout yet: after everything else, where the grid has no plans left
  if item.early then
    sab.Debug("%s: no place among %s; deferred to the end", item.macro, skipsText())
    item.early = nil
    table.remove(run.items, run.next)
    run.items[#run.items + 1] = item
    run.phase = "begin"
    return
  end
  if run.kit and not item.isConnector and (item.spurs or 0) < MAX_SPURS then
    local chain, why = spurFor(run, item)
    if chain then
      item.spurs = (item.spurs or 0) + 1
      for i = #chain, 1, -1 do table.insert(run.items, run.next, chain[i]) end
      sab.Debug("%s: no place among %s; a spur %s first (%d of %d)", item.macro, skipsText(), why, item.spurs, MAX_SPURS)
      run.phase = "begin"
      return
    end
    sab.Trace("%s: no spur (%s)", item.macro, tostring(why))
  end
  local connector = run.connector
  if connector and not item.isConnector and (item.connectors or 0) < MAX_REACH then
    item.connectors = (item.connectors or 0) + 1
    if item.connectors == 1 then run.spur = nil end
    table.insert(run.items, run.next, { macro = connector.macro, pack = true, isConnector = true, reach = true, turn = item.turn, owner = item })
    sab.Debug("%s: no place among %s; growing %s outward first (%d of %d)", item.macro, skipsText(), connector.macro, item.connectors, MAX_REACH)
    run.phase = "begin"
    return
  end
  run.failed = run.failed + 1
  sab.Debug("%s: no place found among %s", item.macro, skipsText())
  advance(run)
end

-- The connection module blueprint of the race with the most snap connections (a cross where there is one);
-- any race when race is nil.
local function connectorOfRace(race)
  local best, bestCount
  for _, m in ipairs(owned("moduletypes_other")) do
    if IsMacroClass(m, "connectionmodule") then
      local mr = GetMacroData(m, "makerraceid")
      -- a generic module (empty race list) fits any race
      local fits = race == nil
      for _, r in ipairs(type(mr) == "table" and mr or { mr }) do
        if r == race then fits = true end
      end
      if fits then
        local count = #sab.Connections(m)
        if not best or count > bestCount or (count == bestCount and m < best) then best, bestCount = m, count end
      end
    end
  end
  return best
end

-- The connector for a bill without one: the target's module race, else the macro's maker race, else a race
-- already in the plan, else any.
local function defaultConnector(moduleRace, macro)
  local found = moduleRace and connectorOfRace(moduleRace)
  if found then return found end
  local race = raceOf(macro)
  found = race and connectorOfRace(race)
  if found then return found end
  for _, e in ipairs(sab.ReadPlan()) do
    race = raceOf(e.macro)
    found = race and connectorOfRace(race)
    if found then return found end
  end
  return connectorOfRace(nil)
end

-- *** the run ***
-- A run is a list of items, one placement per two menu updates at least. An item is { macro, pack = true }
-- for the packer, { macro, pair = { entryIdx, predecessorConnection, connection } } for a chosen pair, or
-- { macro, pos = { x, y, z } in the plan's frame, rows = rotation or nil, entryIdx = the entry the snap
-- must land on or nil, free = drop without a snap } for a pose.

-- Station Build Order's mode locks every other plan edit: no run starts and the panel stays folded meanwhile.
local SBO_PAGE = 1972092455
local function reorderMode()
  return StationBuildOrder ~= nil and StationBuildOrder.mode ~= nil
end

-- A bill { { macro, count } } becomes pack items: inner modules first, largest first, then the outer ones.
-- A bill whose entries carry a turn (planner.Turns) keeps its order: it is the build order.
-- A connector in the bill sets the type the packer grows outward with instead of being an item.
-- opts.grid: the grid layout, on a non-empty plan only when its crosses stand on a grid.
-- The bill's rows as run items, one per module; the bill's connector; its last turn.
local function billItems(bill, quiet)
  local items, connector, turns = {}, nil, 0
  for _, b in ipairs(bill) do
    local count = tonumber(b.count) or 1
    if type(b.macro) ~= "string" or b.macro == "" then
      if not quiet then sab.Debug("bill row without a macro skipped") end
    elseif IsMacroClass(b.macro, "connectionmodule") then
      connector = { macro = b.macro }
    else
      local size = sab.sizes[b.macro]
      for _ = 1, count do
        items[#items + 1] = { macro = b.macro, pack = true, outer = outerClass(b.macro), column = columnClass(b.macro), turn = b.turn,
          group = b.group or groupOf(b.macro), volume = size and size.maxX * size.maxY * size.maxZ or 0 }
      end
      turns = math.max(turns, b.turn or 0)
    end
  end
  return items, connector, turns
end

-- Connection geometry: every connector (spurs), on the grid route every item's too.
local function wantConns(items, gridRoute)
  local function want(m)
    if m and not sab.macroConns[m] then sab.macroConns[m] = sab.Connections(m) end
  end
  for _, m in ipairs(owned("moduletypes_other")) do
    if IsMacroClass(m, "connectionmodule") then want(m) end
  end
  if gridRoute then
    for _, it in ipairs(items) do want(it.macro) end
  end
end

function sab.StartBill(bill, opts)
  local menu = sab.menu
  if not (menu and menu.shown and menu.holomap ~= 0) then
    sab.Error("the build menu is not open")
    return false
  end
  local items, connector, turns = billItems(bill)
  if not items[1] then
    sab.Debug("the bill has no module to place")
    return false
  end
  local gridRoute = opts and opts.grid or false
  if turns == 0 then
    table.sort(items, function(a, b)
      if (a.outer ~= nil) ~= (b.outer ~= nil) then return a.outer == nil end
      return a.volume > b.volume
    end)
  elseif not gridRoute then
    innerFirst(items)
  end
  if not connector then
    local macro = defaultConnector(opts and opts.moduleRace, items[1].macro)
    if macro then connector = { macro = macro } end
  end
  local empty = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false)) == 0
  if empty and not gridRoute then
    local centre = C.GetBuildPlotCenterOffset(menu.container)
    items[1].pack, items[1].free, items[1].pos = nil, true, { x = centre.x, y = centre.y, z = centre.z }
  end
  local started = sab.StartRun(items, connector, turns > 0 and turns or nil, gridRoute, opts)
  if started and sab.run then sab.run.restartBill = { bill = bill, opts = opts } end
  return started
end

-- gridRoute: read every module's connection geometry too, then pack on the grid (StartBill).
-- opts.stopOnFail: the run stops at its first failed placement. opts.packOnly: a grid run stops once packed (layout
-- experiments). opts.roomShape: the room check's footprint ("WxD"), packed first.
function sab.StartRun(items, connector, turns, gridRoute, opts)
  if sab.run then
    sab.Error("a run is already active")
    return false
  end
  if reorderMode() then
    sab.Debug("run refused: Station Build Order's build order mode is on")
    return false
  end
  local menu = sab.menu
  if not (menu and menu.shown and menu.holomap ~= 0) then
    sab.Error("the build menu is not open")
    return false
  end
  local editor = sab.Editor()
  if not editor then
    sab.Error("the editor is not reachable")
    return false
  end
  if not macroDataOk() then
    sab.Error("the Extra UI API cannot read module data on this build")
    return false
  end
  -- growth no plan holds any more is undone before the run reads the plot
  local box = optimizeBox(false)
  if box then plot.shrinkGrowth("a new run", box) end
  local run = { items = items, next = 1, phase = "begin", placed = 0, failed = 0, connector = connector, turns = turns,
    stopOnFail = opts and opts.stopOnFail, packOnly = opts and opts.packOnly, moduleRace = opts and opts.moduleRace,
    subdivide = opts and opts.subdivide, roomShape = opts and opts.roomShape, started = getElapsedTime(), frames = 0, searchFrames = 0, searches = 0 }
  readPlanState(run, editor)
  if engineLost then return false end
  local cs = connector and sab.sizes[connector.macro]
  run.levelY, run.levelH = anchorOf(run)[2], cs and 2 * cs.maxY or 400
  run.planCount = tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false))
  run.fromEmpty = run.n == 0
  run.gridRoute = gridRoute
  run.layout = gridRoute and sab.Layout() or nil
  if run.layout == "few" then run.standKey = sab.StandKey(sab.ReadPlan()) end
  wantConns(items, gridRoute)
  if run.layout == "few" and opts and opts.plain then
    local plain, _, last = billItems(opts.plain)
    run.plain = { items = plain, turns = last > 0 and last or nil }
    wantConns(plain, true)
  end
  run.probed = getElapsedTime()
  finishLayout(run)
  sab.run = run
  sab.panelDirty = true
  sab.Debug("run started: %d items, %d entries, %d connections, connector %s%s", #items, run.n, #run.conns,
    connector and connector.macro or "none", gridRoute and ", grid" or "")
  return true
end

-- *** the dock room ***
-- Before a run, the docks the faces outside the block take: grid.Room over frames on the run's own setup, no plot
-- change; the panel's job restarts when the plan or the editor's plan changes and pauses while a run is on; the map
-- dialog's runs on an empty station; a new plot's run waits for its own (StartPending). Its fit reaches the plan as
-- target.room (TargetSpec). sab.room = { key, station, co, result }, dropped with the build menu.

-- A run's grid setup for the bill without the run: items, plan state, kit, seed or detached root, root pier; nil
-- when the run would pack without the grid. spot: an empty station, no editor read (the map dialog).
local function dryRun(bill, moduleRace, spot)
  local editor = not spot and sab.Editor() or nil
  if not ((spot or editor) and macroDataOk()) then return nil end
  local items = billItems(bill, true)
  if not items[1] then return nil end
  local run = { items = items, moduleRace = moduleRace, gridRoute = true, dry = true, n = 0 }
  if editor then
    readPlanState(run, editor)
    if engineLost then return nil end
  else
    sab.plotLimit = plot.limits(true)
  end
  run.fromEmpty = run.n == 0
  wantConns(items, true)
  pickKit(run)
  if not run.kit then return nil end
  if run.fromEmpty then
    newStationRoot(run)
  elseif not upgradeGrid(run) then
    return nil
  end
  return run
end

-- The run sab.direct searches ahead for; nil when the bill has no turns.
function sab.FewRun(bill, opts, spot)
  if not macroDataOk() then return nil end
  local items, _, last = billItems(bill, true)
  if not items[1] or last == 0 then return nil end
  local run = { items = items, moduleRace = opts.moduleRace, started = getElapsedTime(), n = 0 }
  if spot then
    sab.plotLimit = plot.limits(true)
  else
    local editor = sab.Editor()
    if not editor then return nil end
    readPlanState(run, editor)
    if engineLost then return nil end
    run.standKey = sab.StandKey(sab.ReadPlan())
  end
  run.fromEmpty = run.n == 0
  wantConns(items, true)
  if opts.plain then
    local plain, _, turns = billItems(opts.plain, true)
    run.plain = { items = plain, turns = turns > 0 and turns or nil }
    wantConns(plain, true)
  end
  return run
end

local function searchAhead(spec, plan, spot)
  if sab.run or sab.pendingTarget or not spot and not (sab.menu and sab.menu.shown and sab.menu.holomap ~= 0) then return end
  if not plan.adds or sab.Layout() ~= "few" then return sab.direct.Ahead(nil) end
  local bill, plain = sab.planner.Bills(spec, plan)
  sab.direct.Ahead(bill, { moduleRace = spec.moduleRace, plain = plain, standKey = not spot and sab.StandKey(sab.ReadPlan()) or nil }, spot)
end

-- A plan's room job, every dock kind at its whole need, so the player's counts and the cap leave it as it is; a new
-- one when the plan, race or the editor's plan changed, none without a dock. An empty plan's room is any station's,
-- so the map dialog's (spot) carries to the plot placed from it. True when sab.room's result is this plan's.
local function roomJob(station, spec, plan, spot)
  local counts, docks = {}, false
  for macro, n in pairs(plan.counts or {}) do counts[macro] = n end
  for _, d in pairs(plan.docking or {}) do
    counts[d.macro] = d.max > d.have and d.max - d.have or nil
    docks = docks or d.max > d.have
  end
  local entries = spot and {} or sab.ReadPlan()
  -- few connectors has no faces to fill: its layout takes every dock or does not come about
  local layout = sab.Layout()
  docks = docks and layout ~= "few"
  local parts = { #entries > 0 and tostring(station) or "empty", tostring(spec.moduleRace), "shape " .. layout,
    "limit " .. table.concat(plot.limits(spot), " ") }
  for macro, n in pairs(counts) do parts[#parts + 1] = macro .. "=" .. n end
  table.sort(parts)
  -- a moved or turned module changes the faces
  for _, e in ipairs(entries) do
    local o = e.offset
    parts[#parts + 1] = string.format("%s@%.0f,%.0f,%.0f,%.2f,%.2f,%.2f", e.macro, o.x, o.y, o.z, o.yaw, o.pitch, o.roll)
  end
  if #entries > 0 then parts[#parts + 1] = "plot " .. plot.facesText(plot.extents()) end
  local key = table.concat(parts, ";")
  local R = sab.room
  if R and R.key == key then
    R.station = station
    return R.result ~= nil
  end
  local bill = docks and sab.planner.Turns(setmetatable({ counts = counts }, { __index = plan })) or nil
  local race = spec.moduleRace
  -- the setup runs in the job's first frame: a slider drag replaces the job before it costs a frame
  local progress = {}
  ---@async
  local function job()
    local run = dryRun(bill, race, spot)
    if not run then return nil end
    run.roomProgress = progress
    return sab.grid.Room(run)
  end
  sab.room = { key = key, station = station, co = bill and coroutine.create(job) or nil, progress = progress }
  return false
end

-- The panel plan's room job, or the map dialog's (spot); a pending new plot's own job stays.
function sab.RoomUpdate(ctx, spec, plan, spot)
  local menu = sab.menu
  if sab.run or sab.pendingTarget then return true end
  if not (plan and (spot or menu and menu.shown and menu.holomap ~= 0)) then return false end
  return roomJob(ctx.station, spec, plan, spot)
end

-- The room job is over: the panel's target tabs and the map dialog redraw, their Run and OK wait for it; the bill
-- tab shows none of it and keeps an open dropdown.
function sab.RoomOver()
  if sab.tab ~= "bill" then sab.panelDirty = true end
  if sab.dialog then sab.dialogDirty = true end
end

-- One frame of the room job.
function sab.RoomStep()
  local R = sab.room
  if not (R and R.co) then return end
  sab.grid.budget = math.min(sab.grid.checksPerFrame, sab.grid.roomChecks)
  sab.mute = true
  local ok, result = coroutine.resume(R.co)
  sab.mute = nil
  if ok and coroutine.status(R.co) ~= "dead" then return end
  R.co, R.result = nil, ok and result or nil
  sab.RoomOver()
  if not ok then
    sab.Error("dock room failed: %s", tostring(result))
  elseif result then
    local cut = {}
    for macro, n in pairs(result.want) do
      if (result.fit[macro] or 0) < n then cut[#cut + 1] = string.format("%s %d of %d", macro, result.fit[macro] or 0, n) end
    end
    sab.Debug("dock room: footprint %s, %s", tostring(result.shape), #cut > 0 and table.concat(cut, ", ") or "every dock fits")
  end
end

-- The room job is still checking: the panel's Run and the dialog's OK stay inactive.
function sab.RoomChecking()
  return sab.room ~= nil and sab.room.co ~= nil
end

-- The room job's bar: docks tried over every footprint; the setup before the first counts as nothing.
function sab.RoomProgress()
  local p = sab.room and sab.room.progress
  if not (p and p.shapes and p.docks and p.docks > 0) then return 0, 1 end
  return (p.shape - 1) * p.docks + p.dock, p.shapes * p.docks
end

-- failed: the run stopped on an error; the panel's result line says so
function sab.StopRun(reason, failed)
  local run = sab.run
  if not run then return end
  local menu = sab.menu
  if run.phase == "drop" then
    C.RemoveFloatingSequenceFromConstructionPlan(menu.holomap)
    menu.floatingNewModule = nil
  end
  -- the drag a dragged float started ends here, as vanilla's mouse-up ends it
  C.StopPanMap(menu.holomap)
  sab.run = nil
  -- the player's module overlap setting again
  menu.applySettings()
  sab.Debug("run %s: %d placed, %d failed, %d docks left out", reason or "finished", run.placed, run.failed, run.skipped or 0)
  local now = getElapsedTime()
  sab.Debug("run times: probe %.1f s, pack %.1f s, placement %.1f s in %d frames, %d of them in %d editor searches", run.probed - run.started,
    run.packed and run.packed - run.probed or 0, run.placing and now - run.placing or 0, run.frames, run.searchFrames, run.searches)
  if run.placed > 0 then
    -- a plan this run started from nothing gets a plot fitted to it on each side
    local box = run.fromEmpty and sab.PlanBox()
    if box then sab.FitPlot(box, true) end
    plot.finish()
  end
  plot.flush()
  sab.lastRun = { placed = run.placed, failed = run.failed, error = failed or nil, skipped = (run.skipped or 0) > 0 and run.skipped or nil, skippedBays = run.skippedBays,
    stopped = reason ~= nil and reason ~= "finished", plain = run.plainTaken }
  -- the panel folds to its title and this result until expanded
  sab.expanded, sab.panelDirty = false, true
  sab.planRefresh = nil
  refreshPlanTable(run.placed > 0)
end

-- A layout that did not work out: nothing placed, no other layout taken; the panel stays open with the reason (result, for progressText) and
-- names the others.
function sab.StopLayout(reason, result, failed)
  local run = sab.run
  sab.StopRun(reason, failed)
  result.placed, result.failed, result.error = 0, 0, failed or nil
  if run and run.layout then
    result.others = sab.OtherLayouts(run)
    sab.expanded = true
  end
  sab.lastRun, sab.panelDirty = result, true
end

-- the names of the layouts the run did not take; a new station without a six-armed connector (run.kit) has only few connectors
function sab.OtherLayouts(run)
  local names = {}
  for _, l in ipairs(sab.Layouts(run.layout)) do
    if run.kit or not run.fromEmpty or l.id == "few" then names[#names + 1] = l.name end
  end
  return table.concat(names, ", ")
end

-- The items and the plan count as the placement begins; a restart puts each item table back as it was (pairs
-- reference the tables).
local function keepStart(run)
  local items, fields = {}, {}
  for i, it in ipairs(run.items) do
    items[i] = it
    local f = {}
    for k, v in pairs(it) do f[k] = v end
    fields[it] = f
  end
  run.start = { items = items, fields = fields, count = tonumber(C.GetNumBuildMapConstructionPlan(sab.menu.holomap, false)) }
end

-- Every entry the run added, the last first.
local function removePlaced(run)
  local holomap = sab.menu.holomap
  for idx = tonumber(C.GetNumBuildMapConstructionPlan(holomap, false)) - 1, run.start.count, -1 do
    C.RemoveItemFromConstructionMap2(holomap, idx, false)
  end
  run.planCount = tonumber(C.GetNumBuildMapConstructionPlan(holomap, false))
end

-- The placement once more from its start: the run's entries out, every item as it was; false without the editor.
local function restartPlacement(run)
  local editor = sab.Editor()
  if not editor then return false end
  removePlaced(run)
  local S = run.start
  run.items = {}
  for i, it in ipairs(S.items) do
    for k in pairs(it) do it[k] = nil end
    for k, v in pairs(S.fields[it]) do it[k] = v end
    run.items[i] = it
  end
  -- without it the standing modules are read as at the start: they do not move its faces
  run.plot = nil
  readPlanState(run, editor)
  run.next, run.placed, run.failed, run.spur, run.lastPlacedIdx, run.phase = 1, 0, 0, nil, nil, "begin"
  sab.planRefresh = true
  return true
end

-- A layout packed on the finer cell that the editor refuses: the run's entries out, the same bill packed again
-- on the 400 m cell.
local function fallBackToCoarse(run, item)
  local rb, expanded = run.restartBill, sab.expanded
  removePlaced(run)
  run.placed = 0
  sab.StopRun("the layout is packed again on the 400 m cell")
  -- the second pass shows its progress as the first did
  local result = sab.lastRun
  sab.expanded, sab.lastRun = expanded, nil
  local opts = {}
  for k, v in pairs(rb.opts or {}) do opts[k] = v end
  opts.subdivide = 1
  if not sab.StartBill(rb.bill, opts) then
    sab.expanded, sab.lastRun = false, result
    result.failedTwice = GetMacroData(item.macro, "name")
  end
end

-- One step per menu update.
-- A pair or free item that landed joins the run's boxes and free connections, as a pack item does in addPlacement.
local function registerEntry(run, item)
  local editor = sab.Editor()
  local added = sab.ReadPlanLast()
  if not (editor and added) then return end
  local pose = checkedPose(editor, added)
  if not pose then return end
  addEntry(run, added.idx, added.macro, pose)
  for _, f in ipairs(run.conns) do
    if f.entryIdx == added.predecessorIdx and f.name == added.predecessorConnection then f.used = true end
  end
  for _, c in ipairs(connectionsOf(added.idx, added.macro, pose, { [added.connection] = true })) do
    run.conns[#run.conns + 1] = c
  end
  run.lastPlacedIdx = added.idx
  notePlaced(run, item, added.idx, nil)
end

-- chained: placements already made in this frame (up to PER_FRAME)
function sab.Tick(chained)
  local run = sab.run
  if not run then return end
  local menu = sab.menu
  if not (menu.shown and menu.holomap ~= 0) then
    sab.run = nil
    sab.Debug("run aborted: the build menu closed")
    return
  end
  if run.stopOnFail and run.failed > 0 then
    sab.StopRun("stopped at the first failure")
    return
  end
  if engineLost then
    sab.StopRun("engine access lost", true)
    return
  end
  -- an entry added, removed or replaced by the player (list pick, undo, plan load) leaves the run's state stale
  if tonumber(C.GetNumBuildMapConstructionPlan(menu.holomap, false)) ~= run.planCount then
    sab.StopRun("the plan changed outside the run")
    sab.lastRun.changed = true
    return
  end
  -- the valid flag is the run's collision check: on whatever vanilla's module overlap setting says
  C.SetConstructionMapCollisionDetection(menu.holomap, true)
  if run.phase == "pack" then
    sab.grid.Step(run)
    return
  end
  if run.phase == "confirm" then return end
  if not run.placing then
    run.placing = getElapsedTime()
    keepStart(run)
  end
  if not chained then run.frames = run.frames + 1 end
  if run.phase == "begin" then
    local item = run.items[run.next]
    if not item then
      sab.StopRun("finished")
      return
    end
    beginPlacement(run, item)
    if item.pack or item.dragged then return end
  end
  local item = run.items[run.next]
  if item.pack then
    run.searchFrames = run.searchFrames + 1
    packStep(run, item)
    return
  end
  local placed, retry = finishPlacement(run, item)
  if retry then return end
  if not placed then
    if (item.floatRetries or 0) < FLOAT_RETRIES then
      -- the same item again next frame from a new float, dragged unless free; what is placed stays
      run.failed = run.failed - 1
      item.floatRetries, item.validRetries, item.validTrail, item.validRefused = (item.floatRetries or 0) + 1, nil, nil, nil
      run.phase = "begin"
      sab.Debug("%s failed, again from a new float (%d of %d)", item.macro, item.floatRetries, FLOAT_RETRIES)
      return
    end
    if (run.packR or 1) > 1 and run.restartBill then
      sab.Debug("%s: the editor refuses the layout on the %d x finer cell, the %d placed entries come out, the bill is packed again on the 400 m cell",
        item.macro, run.packR, run.placed)
      fallBackToCoarse(run, item)
      return
    end
    -- the editor refuses some valid placements for a while: everything out and once more from the start
    if not run.restarted then
      sab.Debug("%s failed every retry: the %d placed entries come out, the placement starts over", item.macro, run.placed)
      run.restarted = true
      if restartPlacement(run) then return end
      sab.StopRun("the editor is not reachable for the restart", true)
      return
    end
    removePlaced(run)
    run.placed = 0
    sab.StopLayout("stopped at a failure for the second time, every placed entry removed", { failedTwice = GetMacroData(item.macro, "name") })
    return
  end
  registerEntry(run, item)
  advance(run)
  chained = (chained or 0) + 1
  -- one per frame: the next item floats in the frame of this drop
  if sab.run == run and (PER_FRAME <= 1 or chained < PER_FRAME) then return sab.Tick(chained) end
end

-- *** panel ***
-- An own frame on a layer the build menu leaves free, rebuilt with the menu's info frame and when the
-- bill changes. The progress text and the button states are cell functions, so a run needs no rebuild.

local PANEL_LAYER = 3
-- during a run the panel's function cells refresh this often; vanilla's frame update sets every one of them each frame
local PANEL_UPDATE_DT = 0.5
local PAGE = 1972092448
-- the left-bar categories of the build menu with vanilla's names
local CATEGORIES = {
  { mode = "moduletypes_production", text = 2421 },
  { mode = "moduletypes_build", text = 2439 },
  { mode = "moduletypes_storage", text = 2422 },
  { mode = "moduletypes_habitation", text = 2451 },
  { mode = "moduletypes_welfare", text = 9620 },
  { mode = "moduletypes_dock", text = 2452 },
  { mode = "moduletypes_defence", text = 2424 },
  { mode = "moduletypes_processing", text = 9621 },
  { mode = "moduletypes_other", text = 2453 },
  { mode = "moduletypes_venture", text = 2454 },
}

-- { mode, macro, count } rows, kept across menu openings; the last run for the progress line
sab.bill = {}
sab.lastRun = nil
sab.panelDirty = nil
-- "wares", "ships" or "bill"; the Wares and Ships tabs edit one target, derived from the station on each menu
-- opening (formTarget), unset choices default from the catalogue
sab.tab = "wares"
-- the panel opens as its title bar only
sab.expanded = false
-- goals: the added ware targets; new: the editor of the next one. bays: build module macro -> { count, last (the
-- count the rates were fitted to), rates: size -> { rate (ships per hour, nil until fitted), hours, max, set (the
-- player moved it below its max) } }, the station's and the added ones in bayOrder, newBay the editor's. special:
-- the special resource modules { macro, count }, newSpecial the editor's. Unset choices and the race are filled
-- from the catalogue on the first panel build (targetChoices). station: the station it was derived for, planKey: its
-- plan then (sab.PlanKey). exclude: macro -> true, producers the player unchecked in the plan list.
local function defaultTarget()
  return { goals = {}, new = {}, bays = {}, bayOrder = {}, special = {}, docks = {}, exclude = {}, fullCycle = false, workforce = true, selfSufficient = false, moduleRace = "any" }
end
sab.target = defaultTarget()
-- the goal and bay lists show at most this many rows before they scroll
local MAX_GOAL_ROWS = 5
-- top rows of the scrolling target tables per form, kept over rebuilds
sab.topRows = {}
-- slider tops above what the station has: producer modules of a ware target, build modules, special resource modules
local MAX_ADD_MODULES = 100
local MAX_BAYS = 10
local MAX_SPECIAL = 10
-- ship size -> vanilla's size text on page 1001; the order of the Ships rows, sizes without one after by name
local SIZE_TEXTS = { xs = 52, s = 51, m = 50, l = 49, xl = 48 }
-- storage per ware in hours of its flow; nil in a target takes the kept value, else the planner's default
local MAX_STORAGE_HOURS = 24

-- the option's Storage hours (config storageHours); nil before the options are written
local function keptStorageHours()
  local h = tonumber(sab.cfg.storageHours)
  return h and math.max(1, math.min(MAX_STORAGE_HOURS, math.floor(h))) or nil
end

-- The station's plan as one string: the form keeps the player's targets while it stays the same.
function sab.PlanKey()
  if not sab.menu or sab.menu.holomap == 0 then return nil end
  local parts = {}
  for i, e in ipairs(sab.ReadPlan()) do
    parts[i] = string.format("%s %.0f %.0f %.0f", e.macro, e.offset.x, e.offset.y, e.offset.z)
  end
  return table.concat(parts, "|")
end

function sab.ResetTarget()
  sab.target, sab.lastRun = defaultTarget(), nil
  sab.panelDirty = true
end

-- an added ware goal takes its ware and producer group
local function goalTaken(ware, group)
  for _, g in ipairs(sab.target.goals) do
    if g.ware == ware and g.group == group then return true end
  end
  return false
end

-- count: the wanted modules of the editor's ware and producer group, one above what the station has
function sab.AddGoal(count)
  local n = sab.target.new
  if not n.ware or goalTaken(n.ware, n.group) then return end
  table.insert(sab.target.goals, { kind = "ware", ware = n.ware, group = n.group, modules = count or 1 })
end
-- the map dialog (07c): the last right-clicked sector spot, the open dialog, the target handed to the next build menu
sab.lastSpot = nil
sab.dialog = nil
sab.pendingTarget = nil

local function option(id, text, tip) return { id = id, text = tostring(text), icon = "", displayremoveoption = false, mouseovertext = tip } end

local function sortedByText(options)
  table.sort(options, function(a, b) return a.text < b.text end)
  return options
end

-- A ship size's label: vanilla's size text, else the class suffix in capitals.
local function sizeLabel(size)
  return SIZE_TEXTS[size] and ReadText(1001, SIZE_TEXTS[size]) or string.upper(size)
end

-- Ship sizes in the Ships rows' order: vanilla's from the smallest, the others after by name.
local function sortedSizes(sizes)
  local list = {}
  for _, size in ipairs(sizes or {}) do list[#list + 1] = size end
  table.sort(list, function(a, b)
    local ra, rb = SIZE_TEXTS[a] or 0, SIZE_TEXTS[b] or 0
    if ra ~= rb then return ra > rb end
    return a < b
  end)
  return list
end

-- The build modules of a macro the station has, planned ones included.
local function baysOf(ctx, macro)
  return sab.planner.ModuleCount(ctx.station, macro)
end

-- Adds the owned bay kinds the station has, built or planned, after the target's bays. One the player has not changed (count still
-- read) follows the station's.
local function stationBays(t, cat, ctx)
  for _, e in ipairs(cat.build) do
    local b, have = t.bays[e.macro], baysOf(ctx, e.macro)
    if not b and have > 0 then
      t.bays[e.macro] = { count = have, read = have, rates = {} }
      t.bayOrder[#t.bayOrder + 1] = e.macro
    elseif b and b.read == b.count and have ~= b.read then
      local set = false
      for _, s in pairs(b.rates) do set = set or s.set end
      if have > 0 then
        b.count, b.read = have, have
      elseif set then
        b.read = nil
      else
        t.bays[e.macro] = nil
        for i, m in ipairs(t.bayOrder) do
          if m == e.macro then table.remove(t.bayOrder, i) break end
        end
      end
    end
  end
end

-- The Wares and Ships tabs' choice lists from the owned blueprints; an unset or no longer owned choice takes the
-- default. The bay editor offers the owned bay kinds not in the target.
local function targetChoices(cat, ctx)
  local t = sab.target
  -- special modules' products are no ware goal: those modules have their own section
  local wares, seen, specials, added = {}, {}, {}, {}
  for _, s in ipairs(t.special) do added[s.macro] = true end
  for _, group in ipairs({ "production", "processing" }) do
    for _, e in ipairs(cat[group]) do
      if e.byHand and not added[e.macro] then specials[#specials + 1] = option(e.macro, e.name) end
      for _, p in ipairs(not e.byHand and e.products or {}) do
        if not seen[p.ware] then
          seen[p.ware] = true
          wares[#wares + 1] = p.ware
        end
      end
    end
  end
  sortedByText(specials)
  if not (t.newSpecial and cat.byMacro[t.newSpecial] and not added[t.newSpecial]) then t.newSpecial = specials[1] and specials[1].id end
  local habitats, races, makers, moduleRaces = {}, {}, {}, {}
  for _, e in ipairs(cat.habitation) do if not e.huge then habitats[e.race] = (habitats[e.race] or 0) + 1 end end
  for _, group in ipairs({ "production", "processing", "storage", "dock" }) do
    for _, e in ipairs(cat[group]) do
      for r in pairs(e.huge and {} or e.races) do makers[r] = true end
    end
  end
  -- every race, met or not (GetLibrary lists the met ones only); a race without owned modules stays out
  local raceSet, makerSet = {}, {}
  local n = C.GetNumAllRaces()
  local buf = ffi.new(RACES, n)
  n = C.GetAllRaces(buf, n)
  for i = 0, n - 1 do
    local id, name = ffi.string(buf[i].id), ffi.string(buf[i].name)
    if habitats[id] then races[#races + 1], raceSet[id] = option(id, name), true end
    if makers[id] then moduleRaces[#moduleRaces + 1], makerSet[id] = option(id, name), true end
  end
  sortedByText(races); sortedByText(moduleRaces)
  table.insert(moduleRaces, 1, option("any", ReadText(PAGE, 151)))
  if not raceSet[t.race] then t.race = sab.planner.WorkforceRace(cat, raceSet) end
  if not makerSet[t.moduleRace] then t.moduleRace = "any" end
  -- one line per ware, or one per producer group when its equal modules form several ("ware / module", fastest
  -- first); goalOf: line id -> { ware, group }
  local race = t.moduleRace ~= "any" and t.moduleRace or nil
  local lines, goalOf = {}, {}
  for _, w in ipairs(wares) do
    local name = sab.planner.Ware(w).name
    local offered = {}
    for _, g in ipairs(sab.planner.ProducerGroups(cat, w, race)) do
      if g.offered then offered[#offered + 1] = g end
    end
    if #offered <= 1 then
      lines[#lines + 1] = { option = option(w, name), name = name, rank = 0 }
      goalOf[w] = { ware = w, group = offered[1] and offered[1].sig }
    else
      for i, g in ipairs(offered) do
        local id = w .. "#" .. g.key
        lines[#lines + 1] = { option = option(id, name .. " / " .. g.rep.name), name = name, rank = i }
        goalOf[id] = { ware = w, group = g.sig }
      end
    end
  end
  table.sort(lines, function(a, b)
    if a.name ~= b.name then return a.name < b.name end
    return a.rank < b.rank
  end)
  -- the editor offers the lines no added goal takes
  local free = {}
  for _, l in ipairs(lines) do
    local c = goalOf[l.option.id]
    if not goalTaken(c.ware, c.group) then free[#free + 1] = l.option end
  end
  local new = t.new
  local c = new.choice and goalOf[new.choice]
  if not (c and not goalTaken(c.ware, c.group)) then new.choice = free[1] and free[1].id end
  c = new.choice and goalOf[new.choice]
  new.ware, new.group = c and c.ware, c and c.group

  stationBays(t, cat, ctx)
  local bays, rank = {}, {}
  for _, e in ipairs(cat.build) do
    if not t.bays[e.macro] then
      bays[#bays + 1] = option(e.macro, e.name)
      -- fabrication before maintenance, each from the smallest ships up, a kind without known sizes last
      local builds = e.builds and #e.builds > 0
      local first = sortedSizes(builds and e.builds or e.supplies)[1]
      rank[e.macro] = (builds and 0 or first and 1000 or 2000) - (SIZE_TEXTS[first] or 0)
    end
  end
  table.sort(bays, function(a, b)
    if rank[a.id] ~= rank[b.id] then return rank[a.id] < rank[b.id] end
    return a.text < b.text
  end)
  if not (t.newBay and cat.byMacro[t.newBay] and not t.bays[t.newBay]) then t.newBay = bays[1] and bays[1].id end
  return { wares = free, goalOf = goalOf, specials = specials, races = races, moduleRaces = moduleRaces, bays = bays }
end

-- Where a target is planned: the build menu's station, or a sector spot before the station exists.
function sab.PanelContext()
  local menu = sab.menu
  return { set = menu.set, station = menu.container ~= 0 and menu.container or nil }
end

-- The ware's modules and production on the panel's station now; none on a spot before the station exists.
local function currentOf(ctx, ware)
  if not (ctx.station and ware) then return { modules = 0, production = 0, net = 0, extra = 0 } end
  return sab.planner.Current(ctx.station, ware)
end

-- What a ware goal starts from, and the plan adds above: the station's modules of its producer group, built and
-- planned; without a group (a ware only converters make) its net output in modules, the low end whole.
local function goalHave(ctx, ware, group)
  if not (ctx.station and ware) then return 0, 0 end
  if group then
    local n = sab.planner.GroupCount(ctx.station, ctx.set, ware, group)
    return n, n
  end
  local extra = sab.planner.Current(ctx.station, ware).extra
  return math.max(0, math.floor(extra + 1e-6)), extra
end

-- The form's target: derived from the panel's station when the panel first shows on it, again once the build
-- menu has loaded the station's plan and on an expand after the plan changed; the empty one on a spot or after Reset without a station.
local function formTarget(ctx)
  local t = sab.target
  local planRead = ctx.station ~= nil and sab.menu.holomap ~= 0
  if t.station == ctx.station and (t.planRead or not planRead) then return t end
  t = defaultTarget()
  t.station, t.planRead, t.planKey = ctx.station, planRead, planRead and sab.PlanKey() or nil
  if ctx.station then
    local d = sab.planner.Derive(ctx.station, ctx.set)
    t.goals, t.special = d.goals, d.special
    t.fullCycle, t.workforce, t.selfSufficient, t.race = d.fullCycle, d.workforce, d.selfSufficient, d.race
    sab.Debug("target derived for %s: %d goals, %d special, full cycle %s, workforce %s, self-sufficient %s, race %s",
      tostring(ctx.station), #d.goals, #d.special, tostring(d.fullCycle), tostring(d.workforce), tostring(d.selfSufficient), tostring(d.race))
  end
  sab.target = t
  return t
end

-- A bay kind's rate sizes: those it fabricates, else those it resupplies (true: a maintenance bay).
local function bayKindSizes(e)
  if not e then return {}, false end
  if e.builds and #e.builds > 0 then return sortedSizes(e.builds), false end
  return sortedSizes(e.supplies), true
end

-- Fits the ships per hour to the bays, per bay kind: a size's max is the whole ships its bays build or resupply in
-- the time the kind's other sizes leave. When the bay count changed, a rate the player has not moved off its
-- default follows it: a fabrication rate takes the free time split evenly among those, topped up to its max; a
-- resupply rate RESUPPLY_SHARE of what the bays resupply of its size alone. A rate the player set stays, cut to
-- its max.
local RESUPPLY_SHARE = 0.1
local function fitShipRates(t, cat, spec)
  for _, macro in ipairs(t.bayOrder) do
    local b, e = t.bays[macro], cat.byMacro[macro]
    local sizes, resupply = bayKindSizes(e)
    local rates = b.rates
    for _, size in ipairs(sizes) do
      rates[size] = rates[size] or {}
      rates[size].hours = sab.planner.ShipHours(size, macro, spec)
    end
    local function maxOf(size)
      local free = b.count
      for _, o in ipairs(sizes) do
        if o ~= size then free = free - (rates[o].rate or 0) * rates[o].hours end
      end
      local h = rates[size].hours
      return h > 0 and math.max(0, math.floor(free / h + 1e-6)) or 0
    end
    local follow, free = {}, b.count
    for _, size in ipairs(sizes) do
      local s = rates[size]
      if s.rate == nil or (b.last ~= b.count and not s.set) then
        follow[#follow + 1] = size
        s.rate = 0
      else
        free = free - s.rate * s.hours
      end
    end
    for _, size in ipairs(sizes) do
      local s = rates[size]
      s.default = resupply and (s.hours > 0 and math.floor(RESUPPLY_SHARE * b.count / s.hours + 1e-6) or 0) or nil
    end
    for _, size in ipairs(follow) do
      local s = rates[size]
      s.rate = s.default or (s.hours > 0 and math.max(0, math.floor(free / #follow / s.hours + 1e-6)) or 0)
    end
    if not resupply then
      for _, size in ipairs(follow) do rates[size].rate = maxOf(size) end
    end
    for _, size in ipairs(sizes) do
      local s = rates[size]
      s.max = maxOf(size)
      s.rate = math.min(s.rate, s.max)
    end
    b.last = b.count
  end
end

-- A ware goal's modules are its producer group's, the station's own counted (goalHave); the station's use of the
-- ware is planned on top; the bays and the special modules count the station's own; ships built or resupplied per hour per bay and size
-- fitted to the bays (fitShipRates); special modules only under full cycle. The plan adds the difference; the spec keeps the form's
-- order.
function sab.TargetSpec(ctx)
  local t = formTarget(ctx)
  local cat = sab.planner.Catalogue(ctx.set, true)
  -- a run before the form was ever built (eval, a collapsed panel) still needs the race
  if not t.race then targetChoices(cat, ctx) end
  stationBays(t, cat, ctx)
  fitShipRates(t, cat, { set = ctx.set, station = ctx.station, moduleRace = t.moduleRace ~= "any" and t.moduleRace or nil, workforce = t.workforce })
  local goals = {}
  for _, g in ipairs(t.goals) do
    local _, have = goalHave(ctx, g.ware, g.group)
    goals[#goals + 1] = { kind = "ware", ware = g.ware, group = g.group, modules = math.max(0, (g.modules or 1) - have) }
  end
  local ships, resupplies, shipBays = {}, {}, {}
  for _, macro in ipairs(t.bayOrder) do
    local b, e = t.bays[macro], cat.byMacro[macro]
    local count = b.count or 0
    local sizes, resupply = bayKindSizes(e)
    if #sizes > 0 then
      shipBays[macro] = count
      for _, size in ipairs(sizes) do
        local entry = { size = size, rate = b.rates[size] and b.rates[size].rate or 0, buildMacro = macro }
        if resupply then resupplies[#resupplies + 1] = entry else ships[#ships + 1] = entry end
      end
    else
      local have = baysOf(ctx, macro)
      goals[#goals + 1] = { kind = "ship", buildMacro = macro, count = math.max(0, count - have), bays = math.max(count, have),
        repair = e ~= nil and e.builds ~= nil }
    end
  end
  local special = {}
  for _, s in ipairs(t.fullCycle and t.special or {}) do
    special[#special + 1] = { macro = s.macro, count = math.max(0, s.count - sab.planner.ModuleCount(ctx.station, s.macro)) }
  end
  local R = sab.room
  return { set = ctx.set, station = ctx.station, sunlight = ctx.sunlight, goals = goals, ships = ships, resupplies = resupplies, shipBays = shipBays, special = special,
    fullCycle = t.fullCycle, workforce = t.workforce, selfSufficient = t.fullCycle and t.workforce and t.selfSufficient,
    race = t.race, moduleRace = t.moduleRace ~= "any" and t.moduleRace or nil, storageHours = t.storageHours or keptStorageHours(), docks = t.docks, exclude = t.exclude,
    room = R and R.result and R.station == ctx.station and R.result.fit or nil,
    roomShape = R and R.result and R.station == ctx.station and R.result.shape or nil }
end

function sab.RunTarget()
  local spec = sab.planner and sab.TargetSpec(sab.PanelContext())
  if not spec then return end
  local ok, started = pcall(sab.planner.Run, spec)
  if not ok then
    sab.Error("plan failed: %s", tostring(started))
    return
  end
  if started then sab.panelDirty = true end
end

local function categoryOptions()
  local options = {}
  for _, cat in ipairs(CATEGORIES) do
    local macros = sab.menu.modules[cat.mode]
    if macros and #macros > 0 then
      options[#options + 1] = { id = cat.mode, text = ReadText(1001, cat.text), icon = "", displayremoveoption = false }
    end
  end
  return options
end

local function moduleOptions(mode)
  local options = {}
  for _, macro in ipairs(sab.menu.modules[mode] or {}) do
    local name, makericon = GetMacroData(macro, "name", "makericon")
    local prefix = ""
    if type(makericon) == "table" then
      for _, icon in ipairs(makericon) do prefix = prefix .. "\27[" .. icon .. "]" end
    end
    options[#options + 1] = { id = macro, text = prefix .. " " .. tostring(name), icon = "", displayremoveoption = false }
  end
  return options
end

function sab.AddBillRow()
  local options = categoryOptions()
  if #options == 0 then return end
  local last = sab.bill[#sab.bill]
  local mode = last and last.mode or options[1].id
  sab.bill[#sab.bill + 1] = { mode = mode, macro = (sab.menu.modules[mode] or {})[1], count = 1 }
  sab.lastRun, sab.panelDirty = nil, true
end

function sab.RouteOk()
  return sab.Editor() ~= nil and macroDataOk()
end

function sab.RunBill()
  local bill = {}
  for _, row in ipairs(sab.bill) do
    if row.macro then bill[#bill + 1] = { macro = row.macro, count = row.count } end
  end
  if #bill == 0 then return end
  if sab.StartBill(bill) then sab.panelDirty = true end
end

-- a stop's reason with the layouts left to try
local function withOthers(text, others)
  if not others or others == "" then return text end
  return text .. ". " .. string.format(tostring(ReadText(PAGE, 175)), others)
end

-- What to do with a run's modules; a confirmed or cancelled plan needs nothing more.
local function nextSteps(last)
  if last.placed == 0 or not sab.menu.haschanges then return "" end
  local text = ". " .. string.format(tostring(ReadText(PAGE, 181)), tostring(ReadText(1001, 7919)))
  if last.stopped then text = text .. ". " .. string.format(tostring(ReadText(PAGE, 183)), tostring(ReadText(1001, 7918))) end
  return text
end

-- the docks, piers and build modules left out, the build modules by name
local function skippedText(last)
  if not last.skipped then return "" end
  local text = ". " .. string.format(tostring(ReadText(PAGE, 169)), last.skipped)
  return last.skippedBays and text .. ". " .. string.format(tostring(ReadText(PAGE, 217)), last.skippedBays) or text
end

local function placedText(last)
  local line = string.format(tostring(ReadText(PAGE, last.stopped and 182 or 179)), last.placed)
  if last.failed > 0 then line = line .. ", " .. string.format(tostring(ReadText(PAGE, 180)), last.failed) end
  if last.plain then line = line .. ". " .. tostring(ReadText(PAGE, 235)) end
  return line .. skippedText(last) .. nextSteps(last)
end

-- Text id with the numbers of the docks, piers and build modules without room, the build modules by name.
local function noRoomText(id, noRoom)
  local text = string.format(tostring(ReadText(PAGE, id)), noRoom[1], noRoom[2], plot.limitText())
  return noRoom.bays and text .. (id == 164 and ". " or " ") .. string.format(tostring(ReadText(PAGE, 217)), noRoom.bays) or text
end

local function resultText(last)
  if last.declined then return ReadText(PAGE, 143) end
  if last.noLayout then return ReadText(PAGE, last.noKit and 178 or 174) end
  if last.large then return ReadText(PAGE, 177) end
  if last.failedTwice then return string.format(tostring(ReadText(PAGE, 163)), last.failedTwice) end
  if last.tooLarge then return string.format(tostring(ReadText(PAGE, 147)), last.tooLarge, plot.kmText(last.limit)) end
  if last.noRoom then return noRoomText(164, last.noRoom) end
  if not (last.error or last.changed) then return last.stopped and last.placed == 0 and ReadText(PAGE, 211) or placedText(last) end
  local line = string.format(tostring(ReadText(PAGE, last.error and 167 or 154)), last.placed, last.failed)
  return line .. skippedText(last) .. nextSteps(last)
end

-- a result the player has to act on: another layout, a larger plot, a look at the log
local function isWarning(last)
  return last ~= nil and (last.others ~= nil or last.error ~= nil or last.changed ~= nil or last.tooLarge ~= nil or last.noRoom ~= nil or last.failedTwice ~= nil or last.failed > 0)
end

-- a run's placed modules and all it has to place, what the station had before left out
local function placedOf(run)
  return run.placed, run.placed + run.failed + math.max(0, #run.items - run.next + 1)
end

local function progressText()
  local run = sab.run
  if run then
    if run.phase == "pack" then return ReadText(PAGE, 189) end
    local text = string.format(tostring(ReadText(PAGE, run.gridRoute and 190 or 191)), placedOf(run))
    return run.failed > 0 and text .. ", " .. string.format(tostring(ReadText(PAGE, 180)), run.failed) or text
  end
  if not sab.Editor() then return ReadText(PAGE, 108) end
  if not macroDataOk() then return ReadText(PAGE, 153) end
  local last = sab.lastRun
  return last and withOthers(resultText(last), last.others) or ""
end

-- Whether the Ships tab has nothing to offer: no bay blueprint and none planned.
local function noBays(form, choices) return form == "ships" and choices ~= nil and #choices.bays == 0 and #sab.target.bayOrder == 0 end

-- Whether a plan places a module: a ship rate the station already covers adds none.
local function placesAny(plan) return plan ~= nil and plan.adds and #sab.planner.Bill(plan) > 0 end

-- Whether the module list has more than connection modules, which only set the type a run grows with.
local function listPlaces()
  for _, row in ipairs(sab.bill) do
    if row.macro and not IsMacroClass(row.macro, "connectionmodule") then return true end
  end
  return false
end

-- why Run is off on a form: nothing chosen yet, nothing above what the station has, or nothing left to place; nil when the bill has a module
local function idleHint(form, plan, choices)
  if form == "bill" then return #sab.bill == 0 and ReadText(PAGE, 187) or not listPlaces() and ReadText(PAGE, 236) or nil end
  if plan and plan.adds and #sab.planner.Bill(plan) == 0 then
    if next(plan.excluded or {}) then return ReadText(PAGE, 233) end
    if plan.noHabitat then return ReadText(PAGE, 234) end
    return ReadText(PAGE, 188)
  end
  if noBays(form, choices) then return ReadText(PAGE, 232) end
  if plan == nil or plan.adds then return nil end
  local t = sab.target
  if #t.goals == 0 and #t.bayOrder == 0 and #t.special == 0 then return ReadText(PAGE, form == "ships" and 186 or 185) end
  return ReadText(PAGE, 188)
end

-- the item in work and how far its candidate list is; the plot offer while it waits
local function progressDetail()
  local run = sab.run
  local o = run and run.phase == "confirm" and run.offer
  if o and o.noRoom then return noRoomText(168, o.noRoom) end
  if o and o.large then
    local text = string.format(tostring(ReadText(PAGE, 176)), o.large[1], o.large[2], o.large[3])
    if o.price > 0 then
      text = text .. " " .. string.format(tostring(ReadText(PAGE, 208)), ConvertMoneyString(o.price, false, true, 0, true) .. " " .. ReadText(1001, 101)) .. "."
    end
    local others = sab.OtherLayouts(run)
    return others == "" and text or text .. " " .. string.format(tostring(ReadText(PAGE, 175)), others)
  end
  if o then
    return string.format(tostring(ReadText(PAGE, 142)), plot.kmText(o.size.x / 1000), plot.kmText(o.size.y / 1000), plot.kmText(o.size.z / 1000),
      ConvertMoneyString(o.price, false, true, 0, true) .. " " .. ReadText(1001, 101))
  end
  local item = run and run.items[run.next]
  if not item then return "" end
  local p = run.phase == "pack" and run.packProgress
  if p and p.dock then return string.format(tostring(ReadText(PAGE, 139)), p.dock, p.docks) end
  if p and p.packs <= 1 then return string.format(tostring(ReadText(PAGE, 212)), p.module, p.modules) end
  if p then return string.format(tostring(ReadText(PAGE, 136)), p.pack, p.packs, p.module, p.modules) end
  -- grid and pair items snap to a planned connection: no candidate list to count
  local name = GetMacroData(item.macro, "name")
  local text = item.candidates and string.format(tostring(ReadText(PAGE, 131)), name, item.cursor - 1, #item.candidates) or tostring(name)
  if item.turn and run.turns then text = string.format(tostring(ReadText(PAGE, 132)), item.turn, run.turns) .. ", " .. text end
  return text
end

-- the bar: packed modules over every layout, docks with a place found, then the placed modules
local function progressValues()
  local run = sab.run
  if not run then return 0, 1 end
  local p = run.phase == "pack" and run.packProgress
  if p and p.dock then return p.dock - 1, math.max(1, p.docks) end
  -- the pack still prepares
  if run.phase == "pack" and not p then return 0, 1 end
  if p then
    -- a layout past the usual number or a repeated one never takes the bar back
    local total = math.max(1, p.packs * p.modules)
    p.share = math.max(p.share or 0, ((p.pack - 1) * p.modules + p.module) / total)
    return p.share * total, total
  end
  local placed, total = placedOf(run)
  return placed, math.max(1, total)
end

local function progressDone()
  return (progressValues())
end

local function progressTotal()
  local _, total = progressValues()
  return total
end

-- Input rows of a 4-column form table; a change marks the owning frame dirty through `dirty`; tip: the tooltip of the label and its input.
local function rowKit(ftable, idle, buttonHeight, dirty)
  local kit = {}
  function kit.input(label, span, tip)
    local row = ftable:addRow(true, {})
    row[1]:setColSpan(span or 1):createText(label, { minRowHeight = buttonHeight, mouseOverText = tip })
    return row
  end
  -- span 2 leaves the last column to a checkbox
  function kit.dropdown(row, options, current, onChange, active, tip, span)
    row[2]:setColSpan(span or 3):createDropDown(options, { startOption = current or "", height = buttonHeight,
      active = idle and #options > 0 and active ~= false, mouseOverText = tip })
    row[2].handlers.onDropDownConfirmed = function(_, id)
      if id ~= current then onChange(id); dirty() end
    end
  end
  -- a dropdown that shows its caption and adds what is picked
  function kit.adder(row, options, caption, onPick, active, tip)
    row[2]:setColSpan(3):createDropDown(options, { startOption = "", textOverride = caption, height = buttonHeight,
      active = idle and #options > 0 and active ~= false, mouseOverText = tip })
    row[2].handlers.onDropDownConfirmed = function(_, id) onPick(id); dirty() end
  end
  function kit.checkbox(row, checked, active, onChange, tip)
    row[4]:createCheckBox(checked, { height = buttonHeight, width = buttonHeight, active = idle and active, mouseOverText = tip })
    row[4].handlers.onClick = function(_, value) onChange(value); dirty() end
  end
  return kit
end

-- A 4-column form table: label, wide input, a narrow column, a checkbox column; scrolls above maxHeight, `reserve`
-- keeps room for the scroll bar so it never cuts the last column; label: the first column's share in percent.
local function formTable(frame, tabOrder, y, buttonHeight, maxHeight, reserve, label)
  local ftable = frame:addTable(4, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = reserve == true, y = y, maxVisibleHeight = maxHeight })
  ftable:setColWidthPercent(1, label or 30)
  ftable:setColWidth(3, Helper.scaleX(50), false)
  ftable:setColWidth(4, Helper.scaleY(buttonHeight), false)
  return ftable
end

-- A held slider holds the panel's redraws (the dock room's result) until it is let go.
local function heldSlider(cell)
  cell.handlers.onSliderCellActivated = function() sab.sliding = true end
  cell.handlers.onSliderCellDeactivated = function() sab.sliding = nil end
end

-- While the room job checks, a row over the buttons: its line and its bar; returns the next y.
function sab.RoomBar(frame, tabOrder, y, buttonHeight)
  if not sab.RoomChecking() then return y end
  local rtable = frame:addTable(2, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = false, y = y })
  rtable:setColWidthPercent(2, 40)
  local row = rtable:addRow(false, {})
  row[1]:createText(ReadText(PAGE, 172), { halign = "left", minRowHeight = buttonHeight })
  local function done() return (sab.RoomProgress()) end
  local function total()
    local _, n = sab.RoomProgress()
    return n
  end
  row[2]:createStatusBar({ current = done, start = done, max = total, cellBGColor = Color["row_background"], valueColor = Color["slider_value"],
    posChangeColor = Color["statusbar_diff_neg_default"], markerColor = Color["statusbar_marker_hidden"],
    height = Helper.scaleY(Helper.standardTextHeight), y = Helper.scaleY((buttonHeight - Helper.standardTextHeight) / 2), scaling = false })
  return rtable.properties.y + rtable:getVisibleHeight() + Helper.borderSize
end

-- The licence due on the plot with its Buy button, as vanilla's plot panel shows it; returns the next y.
local function feeTable(frame, tabOrder, y, buttonHeight)
  local fee = sab.PlotFee()
  if not fee then return y end
  local poor = GetPlayerMoney() < fee and ReadText(1026, 3222) or nil
  local ftable = frame:addTable(2, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = false, y = y })
  local row = ftable:addRow(true, {})
  row[1]:createText(ReadText(PAGE, 166) .. ReadText(1001, 120) .. " " .. ConvertMoneyString(fee, false, true, 0, true) .. " " .. ReadText(1001, 101),
    { halign = "left", minRowHeight = buttonHeight })
  row[2]:createButton({ height = buttonHeight, active = function() return GetPlayerMoney() >= fee end, mouseOverText = poor }):setText(ReadText(1001, 9233), { halign = "center" })
  row[2].handlers.onClick = sab.BuyPlot
  return ftable.properties.y + ftable:getVisibleHeight() + Helper.borderSize
end

-- The scroll positions of a form's goal and plan tables, read before its frame is rebuilt.
local function saveTopRows(key)
  local tables = sab.formTables and sab.formTables[key]
  if not tables then return end
  local tops = {}
  for name, ftable in pairs(tables) do
    if ftable.id then tops[name] = GetTopRow(ftable.id) end
  end
  sab.topRows[key] = tops
end

-- The goal's slider text: the ware, with its group's module when the editor lists the ware per group, and its net
-- now and planned (a shortfall the plan fills counts as filled); the name is cut where all of it takes more than room
-- pixels, true then with the whole text.
local function goalText(g, ok, plan, ctx, cat, race, room)
  local current = currentOf(ctx, g.ware)
  local lack = ok and ((plan.lacks or {}).wares or {})[g.ware] or 0
  local planned = ok and current.net + (plan.produced[g.ware] or 0) - (plan.consumed[g.ware] or 0) + lack or current.net
  local name = sab.planner.Ware(g.ware).name
  if g.group then
    local offered, mine = 0, nil
    for _, grp in ipairs(sab.planner.ProducerGroups(cat, g.ware, race)) do
      if grp.offered then offered = offered + 1 end
      if grp.sig == g.group then mine = grp end
    end
    if offered > 1 or not (mine and mine.offered) then
      local _, e = sab.planner.GroupCount(ctx.station, ctx.set, g.ware, g.group)
      e = mine and mine.rep or e
      if e then name = name .. " / " .. e.name end
    end
  end
  local values = ": " .. string.format(tostring(ReadText(PAGE, 140)), string.format("%+d", math.floor(current.net + 0.5)),
    string.format("%+d", math.floor(planned + 0.5)))
  local font, size = Helper.standardFont, Helper.scaleFont(Helper.standardFont, Helper.standardFontSize)
  local short = TruncateText(tostring(name), font, size, math.max(1, room - C.GetTextWidth(values, font, size)))
  return short .. values, short ~= name and name .. values or nil
end

-- The special resource modules in the settings table: one row to add a kind, then per kind a slider from the station's count up to
-- MAX_SPECIAL more (released at the lowest value it is removed), its text the total output. Active under full cycle only: they feed
-- converters of goal and ship wares.
local function specialRows(ftable, kit, idle, buttonHeight, ctx, dirty, cat, t, options)
  if #options == 0 and #t.special == 0 then return end
  local tip = ReadText(PAGE, 197)
  kit.adder(kit.input(ReadText(PAGE, 155), nil, tip), options, ReadText(PAGE, 156), function(id)
    table.insert(t.special, { macro = id, count = sab.planner.ModuleCount(ctx.station, id) + 1 })
  end, t.fullCycle, tip)
  for _, s in ipairs(t.special) do
    local e = cat.byMacro[s.macro] or { name = tostring(s.macro), products = {} }
    local low = sab.planner.ModuleCount(ctx.station, s.macro)
    s.count = math.max(low, math.min(low + MAX_SPECIAL, s.count))
    local outputs = {}
    for _, p in ipairs(e.products or {}) do
      outputs[#outputs + 1] = sab.planner.Ware(p.ware).name .. " " .. string.format(tostring(ReadText(PAGE, 123)), math.floor(p.rate * s.count + 0.5))
    end
    local row = ftable:addRow(true, {})
    row[1]:setColSpan(4):createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = low, minSelect = low, max = low + MAX_SPECIAL,
      start = s.count, step = 1, hideMaxValue = true, readOnly = not (idle and t.fullCycle), mouseOverText = ReadText(PAGE, 157) })
        :setText(e.name .. ": " .. table.concat(outputs, ", "))
    heldSlider(row[1])
    row[1].handlers.onSliderCellChanged = function(_, value) s.count = value end
    row[1].handlers.onSliderCellConfirm = function()
      if s.count <= low then
        for j, h in ipairs(t.special) do
          if h == s then table.remove(t.special, j); break end
        end
      end
      dirty()
    end
  end
end

-- A slider's name with what the station has of it.
local function withPresent(name, have)
  return have == 0 and tostring(name) or string.format(tostring(ReadText(PAGE, 159)), name, have)
end

-- The Ships form from y down: the row that adds a bay kind,
-- then per bay kind the station has or the player added a slider of its bays (from the station's count up to
-- MAX_BAYS more; an added kind released at the lowest value is removed), under a fabrication bay per ship size it
-- builds a slider of ships per hour up to what those bays build, under a maintenance bay one of resupplies per hour
-- per size it supplies (fitShipRates). The bay rows scroll past maxRows; key, tables and tops as in
-- addTargetTables.
local function addShipRows(frame, tabOrder, y, idle, buttonHeight, ctx, dirty, t, cat, choices, ok, plan, key, tables, tops, maxRows)
  if #choices.bays == 0 and #t.bayOrder == 0 then return tabOrder, y end
  local etable = formTable(frame, tabOrder, y, buttonHeight)
  tabOrder = tabOrder + 1
  local kit = rowKit(etable, idle, buttonHeight, dirty)
  kit.adder(kit.input(ReadText(1001, 2439)), choices.bays, ReadText(PAGE, 156), function(id)
    t.bays[id] = { count = baysOf(ctx, id) + 1, rates = {} }
    t.bayOrder[#t.bayOrder + 1] = id
    sab.baysToEnd = key
  end)
  local row
  y = etable.properties.y + etable:getVisibleHeight() + Helper.borderSize
  if #t.bayOrder == 0 then return tabOrder, y end

  -- per bay kind the sizes with a fitted rate, each a row under the kind's own
  local sizesOf, resupplyOf, rows = {}, {}, #t.bayOrder
  for _, macro in ipairs(t.bayOrder) do
    local list, sizes = {}, nil
    sizes, resupplyOf[macro] = bayKindSizes(cat.byMacro[macro])
    for _, size in ipairs(sizes) do
      if t.bays[macro].rates[size] and t.bays[macro].rates[size].max then list[#list + 1] = size end
    end
    sizesOf[macro], rows = list, rows + #list
  end
  local stable = formTable(frame, tabOrder, y, buttonHeight, maxRows * (Helper.scaleY(buttonHeight) + Helper.borderSize), rows > maxRows)
  tabOrder = tabOrder + 1
  for _, macro in ipairs(t.bayOrder) do
    local b, e, have = t.bays[macro], cat.byMacro[macro], baysOf(ctx, macro)
    b.count = math.max(have, math.min(have + MAX_BAYS, b.count))
    row = stable:addRow(true, {})
    row[1]:setColSpan(4):createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = have, minSelect = have, max = have + MAX_BAYS,
      start = b.count, step = 1, hideMaxValue = true, readOnly = not idle, mouseOverText = have == 0 and ReadText(PAGE, 157) or nil })
        :setText(withPresent(e and e.name or macro, have))
    heldSlider(row[1])
    row[1].handlers.onSliderCellChanged = function(_, value) b.count = value end
    row[1].handlers.onSliderCellConfirm = function()
      if have == 0 and b.count == 0 then
        t.bays[macro] = nil
        for j, m in ipairs(t.bayOrder) do
          if m == macro then table.remove(t.bayOrder, j); break end
        end
      end
      dirty()
    end
    local resupply = resupplyOf[macro]
    local built = ok and (resupply and plan.resupplies or plan.ships)[macro] or {}
    for _, size in ipairs(sizesOf[macro]) do
      local s, ps = b.rates[size], built[size]
      row = stable:addRow(true, {})
      row[1]:setColSpan(4):createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = 0, minSelect = 0, max = math.max(1, s.max),
        start = s.rate, step = 1, hideMaxValue = s.max == 0, readOnly = not idle or s.max == 0 })
          :setText(string.format(tostring(ReadText(PAGE, resupply and 162 or 158)), sizeLabel(size), string.format("%.1f", ps and ps.now or 0)))
      heldSlider(row[1])
      row[1].handlers.onSliderCellChanged = function(_, value) s.rate, s.set = value, value ~= (s.default or s.max) end
      row[1].handlers.onSliderCellConfirm = dirty
    end
  end
  -- a kind just added shows at the bottom
  if sab.baysToEnd == key then
    sab.baysToEnd = nil
    stable:setTopRow(math.max(1, rows - maxRows + 1))
  elseif tops.bays then
    stable:setTopRow(tops.bays)
  end
  tables.bays = stable
  return tabOrder, stable.properties.y + stable:getVisibleHeight() + Helper.borderSize
end

-- The plan's docking (planDocks); a dock count the player set keeps the plan's rescale, another macro it was not carried
-- to or none drops it. Without a plan nothing changes.
local function syncDocks(t, plan)
  if not plan then return {} end
  local docking = plan.docking or {}
  t.docks = t.docks or {}
  for kind, d in pairs(t.docks) do
    local p = docking[kind]
    if p and (p.macro == d.macro or p.from == d.macro) then d.macro, d.count, d.max = p.macro, p.asked or p.count, p.max else t.docks[kind] = nil end
  end
  return docking
end

-- One debug line per changed panel plan: its size, the station's shortfalls behind it, the research use and the
-- storage the station's spare capacity takes.
function sab.LogPanelPlan(ctx, plan)
  if sab.debugLevel == "none" then return end
  local lacks, short, research, credit, modules = plan.lacks or {}, {}, {}, {}, 0
  for w, n in pairs(lacks.wares or {}) do
    local c = sab.planner.Current(ctx.station, w)
    short[#short + 1] = string.format("%s %d (makes %d, uses %d)", w, n, c.production, c.consumption)
  end
  for w, n in pairs(ctx.station and sab.planner.ResearchUse(ctx.station) or {}) do research[#research + 1] = string.format("%s %d", w, n) end
  for transport, m3 in pairs(plan.storageCredit or {}) do credit[#credit + 1] = string.format("%s %d of %d", transport, m3, plan.storage[transport]) end
  table.sort(short)
  table.sort(research)
  table.sort(credit)
  for _, n in pairs(plan.counts or {}) do modules = modules + n end
  local line = string.format("panel plan for %s: %d modules to add, workforce short %d; shortfalls /h: %s; research use /h (%s): %s; storage m3 held by spare capacity: %s",
    tostring(ctx.station), modules, lacks.workforce or 0, #short > 0 and table.concat(short, ", ") or "none",
    sab.countResearch and "counted" or "left out", #research > 0 and table.concat(research, ", ") or "none",
    #credit > 0 and table.concat(credit, ", ") or "none")
  if line == sab.lastPlanLine then return end
  sab.lastPlanLine = line
  sab.Debug("%s", line)
end

-- The target of a form, its choice lists and its plan; key "panel" or "dialog". plan is the error text when not ok.
local function prepareTarget(ctx, key)
  local form = { t = formTarget(ctx), cat = sab.planner.Catalogue(ctx.set, true) }
  form.choices = targetChoices(form.cat, ctx)
  local spec = sab.TargetSpec(ctx)
  local ok, plan = pcall(sab.planner.Plan, spec)
  if type(plan) == "table" then
    local rok, fresh = pcall(sab.RoomUpdate, ctx, spec, plan, key == "dialog")
    if not rok then
      sab.Error("dock room update failed: %s", tostring(fresh))
    elseif spec.room and not fresh then
      -- the room was another plan's
      spec.room = nil
      ok, plan = pcall(sab.planner.Plan, spec)
    end
  end
  -- only now the plan is the one a run takes; without one no search
  local aok, err = pcall(searchAhead, spec, ok and type(plan) == "table" and plan or {}, key == "dialog")
  if not aok then sab.Error("search ahead failed: %s", tostring(err)) end
  form.ok, form.plan = ok, plan
  form.docking = syncDocks(form.t, ok and plan or nil)
  if ok then
    sab.planError = nil
    sab.LogPanelPlan(ctx, plan)
  elseif sab.planError ~= tostring(plan) then
    sab.planError = tostring(plan)
    sab.Error("no plan: %s", sab.planError)
  end
  return form
end

-- wares that are mined, never made by a module
local minable
local function isMinable(ware)
  if not minable then
    minable = {}
    local n = C.GetNumWares("minable", false, "", "")
    local buf = ffi.new("const char*[?]", n)
    n = C.GetWares(buf, n, "minable", false, "", "")
    for i = 0, tonumber(n) - 1 do minable[ffi.string(buf[i])] = true end
  end
  return minable[ware] == true
end

-- What a module's build wares cost: the game's estimate at the station's buy prices, without a station at the maximum prices a new one starts with.
local function modulePrice(storage, macro)
  if storage then return tonumber(C.GetEstimatedBuildPrice(storage, macro)) end
  local ware, sum = GetMacroData(macro, "ware"), 0
  for _, r in ipairs(ware and GetWareData(ware, "resources") or {}) do
    sum = sum + r.amount * GetWareData(r.ware, "maxprice")
  end
  return sum
end

-- The least the bill costs to build: the layout's connection modules, equipment and a licence come on top. 0 when unknown.
local function buildCost(ctx, bill)
  local ok, cost = pcall(function()
    local storage = ctx.station and sab.menu.buildstorage ~= 0 and sab.menu.buildstorage or nil
    local sum = 0
    for _, b in ipairs(bill) do
      if not b.excluded then sum = sum + b.count * modulePrice(storage, b.macro) end
    end
    return sum
  end)
  return ok and cost or 0
end
sab.BuildCost = buildCost

-- The preview's lines in one scrolling table under a fixed header with the number of modules, their cost and build time: the warnings, the modules with their
-- "make it" boxes, the workforce and the hourly balance. Returns the y below it.
local function previewTable(frame, tabOrder, y, height, idle, buttonHeight, ctx, dirty, form, tables, tops)
  local t, cat, plan = form.t, form.cat, form.plan
  local ptable = formTable(frame, tabOrder, y, buttonHeight, height, true)
  tables.planned = ptable
  local bill, total = form.ok and sab.planner.Bill(plan, true) or {}, 0
  for _, b in ipairs(bill) do total = total + (b.excluded and 0 or b.count) end
  local header = ptable:addRow(false, { fixed = true })
  header[1]:setColSpan(4):createText(total > 0 and string.format(tostring(ReadText(PAGE, 184)), total) or ReadText(PAGE, 122), Helper.subHeaderTextProperties)
  local cost = buildCost(ctx, bill)
  if cost > 0 then
    local money = ConvertMoneyString(cost, false, true, 0, true) .. " " .. ReadText(1001, 101)
    ptable:addRow(false, { fixed = true })[1]:setColSpan(4):createText(string.format(tostring(ReadText(PAGE, 213)), money), { mouseOverText = ReadText(PAGE, 214) })
  end
  local storage = ctx.station and sab.menu.buildstorage ~= 0 and sab.menu.buildstorage or nil
  local known, seconds = pcall(sab.planner.BuildSeconds, bill, storage)
  if known and seconds > 0 then
    local time = ConvertTimeString(seconds, ReadText(1001, 207))
    ptable:addRow(false, { fixed = true })[1]:setColSpan(4):createText(string.format(tostring(ReadText(PAGE, 215)), time), { mouseOverText = ReadText(PAGE, 216) })
  end
  local function line(text, color)
    ptable:addRow(true, {})[1]:setColSpan(4):createText(text, { color = color, wordwrap = true })
  end
  if not form.ok then
    line(ReadText(PAGE, 125), Color["text_warning"])
    return ptable.properties.y + ptable:getVisibleHeight() + Helper.borderSize
  end

  for _, warning in ipairs(plan.warnings) do line(warning, Color["text_warning"]) end
  local unknown, isUnknown = {}, {}
  for _, w in ipairs(plan.imports) do
    if not isMinable(w) then unknown[#unknown + 1], isUnknown[w] = sab.planner.Ware(w).name, true end
  end
  table.sort(unknown)
  if #unknown > 0 then line(string.format(tostring(ReadText(PAGE, 207)), table.concat(unknown, ", ")), Color["text_warning"]) end
  -- a producer of a non-goal ware can be unchecked: its ware is bought, its row stays with the count it would take
  local optional = plan.optional or {}
  local row
  for _, b in ipairs(bill) do
    row = ptable:addRow(true, {})
    row[1]:createText(tostring(b.count) .. " x", { halign = "right" })
    if optional[b.macro] or b.excluded then
      local macro, tip = b.macro, ReadText(PAGE, 200)
      row[2]:setColSpan(2):createText(cat.byMacro[macro].name, { mouseOverText = tip })
      row[4]:createCheckBox(not t.exclude[macro], { height = Helper.standardTextHeight, width = Helper.standardTextHeight, active = idle, mouseOverText = tip })
      row[4].handlers.onClick = function(_, checked)
        t.exclude[macro] = (not checked) or nil
        dirty()
      end
    else
      row[2]:setColSpan(3):createText(cat.byMacro[b.macro].name, {})
    end
  end
  if plan.lacks and plan.lacks.any then
    local names = {}
    for w in pairs(plan.lacks.wares) do names[#names + 1] = sab.planner.Ware(w).name end
    table.sort(names)
    if plan.lacks.workforce > 0 and not plan.noHabitat then names[#names + 1] = tostring(ReadText(PAGE, 120)) end
    if #names > 0 then line(string.format(tostring(ReadText(PAGE, 146)), table.concat(names, ", "))) end
  end
  if plan.adds then
    local function m3(n) return ConvertIntegerString(math.floor(n), true, 0, true) end
    line(string.format(tostring(ReadText(PAGE, 124)), plan.workforce, plan.workforceCapacity, math.floor(plan.workforceFraction * 100 + 0.5),
      m3(plan.flow.import), m3(plan.flow.export)))
  end
  if sab.planner.UsesSunlight(cat, plan) then line(ReadText(1001, 2412) .. ": " .. math.floor(plan.sunlight * 100 + 0.5) .. "%") end
  local wares = {}
  -- processed wares (raw scrap) come by tug, never by trade
  for w in pairs(plan.consumed) do
    if math.abs((plan.produced[w] or 0) - plan.consumed[w]) >= 1 and not sab.planner.Ware(w).processed then wares[#wares + 1] = w end
  end
  table.sort(wares, function(a, b) return sab.planner.Ware(a).name < sab.planner.Ware(b).name end)
  -- all the station then uses more of than it makes, its own balance now included
  local bought, all = {}, {}
  for w in pairs(plan.consumed) do all[w] = true end
  if ctx.station and plan.adds then sab.planner.UsedWares(ctx.station, ctx.set, all) end
  for w in pairs(all) do
    local net = (plan.produced[w] or 0) - (plan.consumed[w] or 0)
    if ctx.station then net = net + sab.planner.Current(ctx.station, w).net + (plan.lacks and plan.lacks.wares[w] or 0) end
    if net <= -1 and not isUnknown[w] and not sab.planner.Ware(w).processed then bought[#bought + 1] = sab.planner.Ware(w).name end
  end
  table.sort(bought)
  if #bought > 0 then line(string.format(tostring(ReadText(PAGE, 206)), table.concat(bought, ", "))) end
  for _, w in ipairs(wares) do
    row = ptable:addRow(true, {})
    row[1]:setColSpan(2):createText(sab.planner.Ware(w).name, {})
    row[3]:setColSpan(2):createText(string.format(tostring(ReadText(PAGE, 123)), string.format("%+d", (plan.produced[w] or 0) - plan.consumed[w])), { halign = "right" })
  end
  if tops.planned then ptable:setTopRow(tops.planned) end
  return ptable.properties.y + ptable:getVisibleHeight() + Helper.borderSize
end

-- The heights the form's scrolling parts get in the room from y to bottom: rows of the goals or bays and pixels of the settings. The
-- preview keeps its header, the cost, the build time and PREVIEW_ROWS lines first, then the goals give way down to two rows, then the settings scroll.
local PREVIEW_ROWS = 6
local function shareRoom(room, listRows, settingRows, otherHeight, rowHeight)
  local textRow = Helper.scaleY(Helper.standardTextHeight) + Helper.borderSize
  -- a scrolling table with fixed rows is not drawn below those and the widget's 35 pixels of scroll bar
  local least = Helper.scaleY(Helper.subHeaderHeight) + 2 * Helper.borderSize + 2 * textRow + math.max(PREVIEW_ROWS * textRow, 40)
  local free = room - otherHeight - least
  local list = math.min(listRows, MAX_GOAL_ROWS)
  list = math.max(math.min(list, 2), math.min(list, math.floor(free / rowHeight) - settingRows))
  local settings = math.max(math.min(3, settingRows), math.min(settingRows, math.floor(free / rowHeight) - list))
  return math.max(1, list), settings, least
end

-- The target form from y down: the Wares form (the row that adds a ware goal, the added goals under their header, one slider row
-- each, its value the count from the station's own up, released there it is removed) or the Ships form (addShipRows, alike); the
-- shared settings with the special resource modules and `extraRows(kit)`, the docking, the preview (scrolls down to `bottom`).
-- form: prepareTarget's, key names it for its scroll positions, tab is "wares" or "ships". Returns the plan (nil when the planner
-- fails), the next tab order and the y below the tables.
local function addTargetTables(frame, tabOrder, y, bottom, idle, buttonHeight, ctx, dirty, form, extraRows, key, tab)
  local t, cat, choices, ok, plan, docking = form.t, form.cat, form.choices, form.ok, form.plan, form.docking
  local tops = sab.topRows[key] or {}
  local tables = {}
  sab.formTables = sab.formTables or {}
  sab.formTables[key] = tables
  local row

  local rowHeight = Helper.scaleY(buttonHeight) + Helper.borderSize
  local headerHeight = Helper.scaleY(Helper.subHeaderHeight) + Helper.borderSize
  local textRow = Helper.scaleY(Helper.standardTextHeight) + Helper.borderSize
  -- the tables of fixed height: the row that adds, the goals' header, the docking
  local others = rowHeight + (tab ~= "ships" and #t.goals > 0 and headerHeight or 0)
  if docking.area or docking.pier then others = others + headerHeight end
  for _, d in pairs(docking) do others = others + rowHeight + (d.room and d.room < d.max and 2 * textRow or 0) end
  local listRows = #t.goals
  if tab == "ships" then
    listRows = 0
    for _, macro in ipairs(t.bayOrder) do listRows = listRows + 1 + #(bayKindSizes(cat.byMacro[macro])) end
  end
  local settingRows = 6 + (extraRows and 1 or 0) + ((#choices.specials > 0 or #t.special > 0) and 1 or 0) + #t.special
  local maxRows, maxSettings, least = shareRoom(bottom - y, listRows, settingRows, others, rowHeight)

  if tab == "ships" then
    tabOrder, y = addShipRows(frame, tabOrder, y, idle, buttonHeight, ctx, dirty, t, cat, choices, ok, plan, key, tables, tops, maxRows)
  else
    local ftable = formTable(frame, tabOrder, y, buttonHeight)
    tabOrder = tabOrder + 1
    local kit = rowKit(ftable, idle, buttonHeight, dirty)
    kit.adder(kit.input(ReadText(PAGE, 114)), choices.wares, ReadText(PAGE, 145), function(id)
      local c, n = choices.goalOf[id], t.new
      if not c then return end
      n.choice, n.ware, n.group = id, c.ware, c.group
      -- a new goal starts one module above what the station has of its group
      sab.AddGoal(goalHave(ctx, n.ware, n.group) + 1)
      sab.goalsToEnd = key
    end)
    y = ftable.properties.y + ftable:getVisibleHeight() + Helper.borderSize
  end

  if tab ~= "ships" and #t.goals > 0 then
    local gtable = formTable(frame, tabOrder, y, buttonHeight, headerHeight + maxRows * rowHeight, #t.goals > maxRows)
    tabOrder = tabOrder + 1
    local header = gtable:addRow(false, { fixed = true })
    header[1]:setColSpan(4):createText(string.format(tostring(ReadText(PAGE, 152)), #t.goals), Helper.subHeaderTextProperties)
    local race = t.moduleRace ~= "any" and t.moduleRace or nil
    for _, g in ipairs(t.goals) do
      -- never below what the station has, built or planned
      local low = goalHave(ctx, g.ware, g.group)
      local top = low + MAX_ADD_MODULES
      g.modules = math.max(low, math.min(top, g.modules or 1))
      row = gtable:addRow(true, {})
      local cell = row[1]:setColSpan(4)
      -- the arrows of a slider take some three row heights, its number stands at the right
      local room = cell:getWidth() - 3 * Helper.scaleY(buttonHeight)
          - C.GetTextWidth("  " .. top, Helper.standardFont, Helper.scaleFont(Helper.standardFont, Helper.standardFontSize))
      local line, whole = goalText(g, ok, plan, ctx, cat, race, room)
      local tip = tostring(ReadText(PAGE, 144))
      cell:createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = low, minSelect = low, max = top,
        start = g.modules, step = 1, hideMaxValue = true, readOnly = not idle, mouseOverText = whole and whole .. "\n" .. tip or tip }):setText(line)
      heldSlider(row[1])
      row[1].handlers.onSliderCellChanged = function(_, value) g.modules = value end
      row[1].handlers.onSliderCellConfirm = function()
        if g.modules <= low then
          for j, h in ipairs(t.goals) do
            if h == g then table.remove(t.goals, j); break end
          end
        end
        dirty()
      end
    end
    -- a goal just added shows at the bottom (row 1 is the fixed header)
    if sab.goalsToEnd == key then
      sab.goalsToEnd = nil
      gtable:setTopRow(math.max(2, #t.goals - maxRows + 2))
    elseif tops.goals then
      gtable:setTopRow(tops.goals)
    end
    tables.goals = gtable
    y = gtable.properties.y + gtable:getVisibleHeight() + Helper.borderSize
  end

  local stable = formTable(frame, tabOrder, y, buttonHeight, maxSettings < settingRows and maxSettings * rowHeight or nil, maxSettings < settingRows)
  tabOrder = tabOrder + 1
  tables.settings = stable
  local kit = rowKit(stable, idle, buttonHeight, dirty)
  local input, dropdown, checkbox = kit.input, kit.dropdown, kit.checkbox
  local tip = ReadText(PAGE, 196)
  dropdown(input(ReadText(PAGE, 150), nil, tip), choices.moduleRaces, t.moduleRace, function(id) t.moduleRace = id end, nil, tip)
  local layouts = {}
  for _, l in ipairs(sab.Layouts()) do layouts[#layouts + 1] = option(l.id, l.name, l.tip) end
  tip = ReadText(PAGE, 90014)
  dropdown(input(ReadText(PAGE, 90010), nil, tip), layouts, sab.Layout(), function(id)
    sab.stationShape = id
    sab.WriteConfig("stationShape", id)
  end, nil, tip)
  tip = ReadText(PAGE, 193)
  checkbox(input(ReadText(PAGE, 119), 3, tip), t.fullCycle, true, function(v) t.fullCycle = v end, tip)
  tip = ReadText(PAGE, 194)
  row = input(ReadText(PAGE, 120), nil, tip)
  dropdown(row, choices.races, t.race, function(id) t.race = id end, t.workforce, tip, 2)
  checkbox(row, t.workforce, true, function(v) t.workforce = v end, tip)
  tip = ReadText(PAGE, 195)
  checkbox(input(ReadText(PAGE, 121), 3, tip), t.selfSufficient, t.fullCycle and t.workforce, function(v) t.selfSufficient = v end, tip)
  row = stable:addRow(true, {})
  row[1]:setColSpan(4):createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = 1, minSelect = 1, max = MAX_STORAGE_HOURS,
    start = t.storageHours or keptStorageHours() or sab.planner.storageHours, step = 1, readOnly = not idle, mouseOverText = ReadText(PAGE, 198) })
      :setText(ReadText(PAGE, 148))
  heldSlider(row[1])
  ---@diagnostic disable-next-line: inject-field
  row[1].handlers.onSliderCellChanged = function(_, value) t.storageHours = value end
  row[1].handlers.onSliderCellConfirm = dirty
  if extraRows then extraRows(kit) end
  specialRows(stable, kit, idle, buttonHeight, ctx, dirty, cat, t, choices.specials)
  if maxSettings < settingRows and tops.settings then stable:setTopRow(tops.settings) end
  y = stable.properties.y + stable:getVisibleHeight() + Helper.borderSize

  -- dock areas and piers from the station's own up to what the trade needs, selectable up to the room; back at the
  -- plan's own count a slider follows it again
  if docking.area or docking.pier then
    local dtable = formTable(frame, tabOrder, y, buttonHeight)
    tabOrder = tabOrder + 1
    local header = dtable:addRow(false, {})
    header[1]:setColSpan(4):createText(ReadText(PAGE, 218), Helper.subHeaderTextProperties)
    for _, kind in ipairs({ "area", "pier" }) do
      local d = docking[kind]
      if d then
        local value, most = d.count, d.room or d.max
        row = dtable:addRow(true, {})
        row[1]:setColSpan(4):createSliderCell({ height = buttonHeight, valueColor = Color["slider_value"], min = d.have, minSelect = d.have, max = d.max,
          maxSelect = most, start = d.count, step = 1, hideMaxValue = d.max == 0, readOnly = not idle or most == d.have, mouseOverText = ReadText(PAGE, 199) })
            :setText(withPresent(cat.byMacro[d.macro].name, d.have))
        heldSlider(row[1])
        row[1].handlers.onSliderCellChanged = function(_, v) value = v end
        row[1].handlers.onSliderCellConfirm = function()
          t.docks[kind] = value ~= d.start and { macro = d.macro, count = value, max = d.max } or nil
          dirty()
        end
      end
    end
    -- where the faces outside the block take fewer docks than the trade needs
    for _, kind in ipairs({ "area", "pier" }) do
      local d = docking[kind]
      if d and d.room and d.room < d.max then
        row = dtable:addRow(false, {})
        row[1]:setColSpan(4):createText(string.format(tostring(ReadText(PAGE, 170)), cat.byMacro[d.macro].name, d.room, d.max), { wordwrap = true })
      end
    end
    y = dtable.properties.y + dtable:getVisibleHeight() + Helper.borderSize
  end

  y = previewTable(frame, tabOrder, y, math.max(least, bottom - y), idle, buttonHeight, ctx, dirty, form, tables, tops)
  return ok and plan or nil, tabOrder + 1, y
end

local function tabRow(frame, tabOrder, y, buttonHeight, tabs, current, onSelect)
  local ttable = frame:addTable(#tabs, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = false, y = y })
  local row = ttable:addRow(true, {})
  for i, tab in ipairs(tabs) do
    local isCurrent = tab.id == current
    row[i]:createButton({ height = buttonHeight, bgColor = Color[isCurrent and "slider_value" or "row_title_background"], mouseOverText = tab.tip })
        :setText(tab.text, { halign = "center", font = isCurrent and Helper.standardFontBold or Helper.standardFont })
    if not isCurrent then row[i].handlers.onClick = function() onSelect(tab.id) end end
  end
  return ttable.properties.y + ttable:getVisibleHeight() + Helper.borderSize
end

-- The tabs of the target, each with its number of kinds; both forms edit one target.
local function targetTabs()
  local function text(id, n) return ReadText(1001, id) .. (n > 0 and " (" .. n .. ")" or "") end
  local tip = ReadText(PAGE, 203)
  return { { id = "wares", text = text(1600, #sab.target.goals), tip = tip }, { id = "ships", text = text(6, #sab.target.bayOrder), tip = tip } }
end

-- One line of text over the form.
local function messageRow(frame, tabOrder, y, buttonHeight, text, color)
  local mtable = frame:addTable(1, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = false, y = y })
  local row = mtable:addRow(true, {})
  row[1]:createText(text, { halign = "left", minRowHeight = buttonHeight, wordwrap = true, color = color })
  return mtable.properties.y + mtable:getVisibleHeight() + Helper.borderSize
end

-- The Bill tab: the manual rows.
local function addBillRows(ftable, idle, buttonHeight)
  local menu = sab.menu
  local header = ftable:addRow(false, {})
  header[1]:createText(ReadText(PAGE, 101), Helper.subHeaderTextProperties)
  header[2]:createText(ReadText(1001, 56), Helper.subHeaderTextProperties)
  header[3]:setColSpan(2):createText(ReadText(PAGE, 102), Helper.subHeaderTextProperties)

  local catOptions = categoryOptions()
  for i, entry in ipairs(sab.bill) do
    local row = ftable:addRow(true, {})
    row[1]:createDropDown(catOptions, { startOption = entry.mode, height = buttonHeight, active = idle })
    row[1].handlers.onDropDownConfirmed = function(_, id)
      if id ~= entry.mode then
        entry.mode = id
        entry.macro = (menu.modules[id] or {})[1]
        sab.lastRun, sab.panelDirty = nil, true
      end
    end
    row[2]:createDropDown(moduleOptions(entry.mode), { startOption = entry.macro or "", height = buttonHeight, active = idle })
    row[2].handlers.onDropDownConfirmed = function(_, id)
      if id ~= entry.macro then
        entry.macro = id
        sab.lastRun, sab.panelDirty = nil, true
      end
    end
    row[3]:createEditBox({ height = buttonHeight, active = idle }):setText(tostring(entry.count), { halign = "center" })
    row[3].handlers.onEditBoxDeactivated = function(_, text, textchanged)
      if textchanged then
        entry.count = math.max(1, math.min(99, math.floor(tonumber(text) or 1)))
        sab.lastRun, sab.panelDirty = nil, true
      end
    end
    row[4]:createButton({ height = buttonHeight, active = idle, mouseOverText = ReadText(1001, 6702) }):setText("X", { halign = "center" })
    row[4].handlers.onClick = function()
      table.remove(sab.bill, i)
      sab.lastRun, sab.panelDirty = nil, true
    end
  end
  return #catOptions > 0
end

function sab.DisplayPanel()
  local menu = sab.menu
  if not (menu.shown and menu.titleData and menu.titleData.width) then return end
  -- a build from vanilla's displayMenu covers a pending dirty flag; its sliders are new, none is held
  sab.panelDirty, sab.sliding = nil, nil
  saveTopRows("panel")
  if sab.listOpen then
    if sab.formTables then sab.formTables.panel = nil end
    sab.panelTables, sab.panelFrame = nil, nil
    Helper.clearFrame(menu, PANEL_LAYER)
    return
  end
  Helper.clearDataForRefresh(menu, PANEL_LAYER)
  local idle = sab.run == nil
  local buttonHeight = Helper.standardButtonHeight
  local target = sab.tab ~= "bill" and sab.planner ~= nil

  local width = math.floor(menu.titleData.width * 0.6)
  local x = menu.titleData.offsetX + menu.titleData.width - width
  local y = menu.titleData.offsetY + menu.titleData.height + 2 * Helper.borderSize
  local frame = Helper.createFrameHandle(menu, {
    layer = PANEL_LAYER, standardButtons = {}, width = width, x = x, y = y, autoFrameHeight = true,
  })
  frame:setBackground("solid", { color = Color["frame_background_semitransparent"] })
  sab.panelFrame = frame

  -- the head: the title bar opens and folds the panel, a small arrow at its right end; expanded, the tab buttons under it
  local head = frame:addTable(3, { tabOrder = 1, highlightMode = "off", reserveScrollBar = false })
  head:setColWidth(3, Helper.scaleY(buttonHeight), false)
  local title = head:addRow(true, { bgColor = Color["row_title_background"] })
  local function toggle()
    sab.expanded = not sab.expanded
    -- the player's targets stay while the station's plan is the one they were made for, else they are read from it again
    if sab.expanded and not (sab.target.planKey and sab.target.planKey == sab.PlanKey()) then sab.target.station = nil end
    sab.panelDirty = true
  end
  local tip = (not sab.expanded and reorderMode()) and ReadText(SBO_PAGE, 115) or ReadText(PAGE, sab.expanded and 127 or 126)
  local function canToggle() return sab.expanded or not reorderMode() end
  title[1]:setColSpan(2):createButton({ height = buttonHeight, bgColor = Color["row_title_background"], active = canToggle, mouseOverText = tip })
      :setText(ReadText(PAGE, 100), { halign = "center", font = Helper.titleFont, fontsize = Helper.standardFontSize })
  title[3]:createButton({ height = buttonHeight, width = buttonHeight, bgColor = Color["row_title_background"], active = canToggle, mouseOverText = tip })
      :setIcon(sab.expanded and "widget_arrow_up_01" or "widget_arrow_down_01")
  title[1].handlers.onClick, title[3].handlers.onClick = toggle, toggle
  -- the focus lights the arrow, not the whole bar
  head:setSelectedCol(3)
  local contentY = head.properties.y + head:getVisibleHeight() + Helper.borderSize
  local resultColor = isWarning(sab.lastRun) and Color["text_warning"] or nil
  if not sab.expanded then
    if sab.lastRun and idle then contentY = messageRow(frame, 2, contentY, buttonHeight, progressText, resultColor) end
    if idle then feeTable(frame, 3, contentY, buttonHeight) end
    frame:display()
    return
  end

  local function dirty()
    sab.lastRun, sab.panelDirty = nil, true
  end
  local offer = sab.run and sab.run.phase == "confirm" and sab.run.offer
  local ctx = target and sab.PanelContext()
  local form = idle and ctx and prepareTarget(ctx, "panel")
  if idle and sab.planner then
    -- the tabs' counts, also before their first look at this station
    if not target then
      local here = sab.PanelContext()
      stationBays(formTarget(here), sab.planner.Catalogue(here.set), here)
    end
    local tabs = targetTabs()
    table.insert(tabs, { id = "bill", text = ReadText(PAGE, 110), tip = ReadText(PAGE, 204) })
    contentY = tabRow(frame, 2, contentY, buttonHeight, tabs, sab.tab, function(id)
      sab.tab = id
      sab.panelDirty = true
    end)
  end
  -- one message under the tabs: a run's progress or question, the last result, else why Run is off; during a run the form is hidden so
  -- the map stays in view
  if offer then
    contentY = messageRow(frame, 3, contentY, buttonHeight, progressDetail, Color["text_warning"])
  elseif not idle then
    local status = frame:addTable(1, { tabOrder = 3, highlightMode = "off", reserveScrollBar = false, y = contentY })
    local prow = status:addRow(true, {})
    prow[1]:createText(progressText, { halign = "left", minRowHeight = buttonHeight, wordwrap = true })
    prow = status:addRow(true, {})
    prow[1]:createStatusBar({ current = progressDone, start = progressDone, max = progressTotal, cellBGColor = Color["row_background"],
      valueColor = Color["slider_value"], posChangeColor = Color["statusbar_diff_neg_default"], markerColor = Color["statusbar_marker_hidden"],
      width = width - 2 * Helper.borderSize, height = Helper.scaleY(Helper.standardTextHeight), x = Helper.borderSize, scaling = false })
    prow = status:addRow(true, {})
    prow[1]:createText(progressDetail, { halign = "left", minRowHeight = buttonHeight, wordwrap = true })
    contentY = status.properties.y + status:getVisibleHeight() + Helper.borderSize
  elseif progressText() ~= "" and not (sab.lastRun and not isWarning(sab.lastRun) and sab.Editor() and macroDataOk() and noBays(sab.tab, form and form.choices)) then
    contentY = messageRow(frame, 3, contentY, buttonHeight, progressText, resultColor)
  else
    local hint = idleHint(sab.tab, form and form.ok and form.plan or nil, form and form.choices)
    if hint then contentY = messageRow(frame, 3, contentY, buttonHeight, hint) end
  end

  local canAdd, plan, tabOrder = false, nil, 4
  if idle then
    -- below: the licence still due, the room check's bar, the buttons
    local bottom = Helper.viewHeight - y - Helper.frameBorder - (sab.PlotFee() and 3 or 2) * (Helper.scaleY(buttonHeight) + Helper.borderSize)
    if form then
      plan, tabOrder, contentY = addTargetTables(frame, tabOrder, contentY, bottom, idle, buttonHeight, ctx, dirty, form, nil, "panel", sab.tab)
    else
      local ftable = formTable(frame, tabOrder, contentY, buttonHeight, bottom - contentY, nil, 38)
      tabOrder = tabOrder + 1
      canAdd = addBillRows(ftable, idle, buttonHeight)
      contentY = ftable.properties.y + ftable:getVisibleHeight() + Helper.borderSize
    end
    contentY = feeTable(frame, tabOrder, contentY, buttonHeight)
    tabOrder = tabOrder + 1
    if target then
      contentY = sab.RoomBar(frame, tabOrder, contentY, buttonHeight)
      tabOrder = tabOrder + 1
    end
  end

  local btable = frame:addTable(12, { tabOrder = tabOrder, highlightMode = "off", reserveScrollBar = false, y = contentY })
  local row = btable:addRow(true, {})
  local col = 1
  local function button(span, text, active, onClick, mouseOverText)
    row[col]:setColSpan(span):createButton({ height = buttonHeight, active = active, mouseOverText = mouseOverText }):setText(text, { halign = "center" })
    row[col].handlers.onClick = onClick
    col = col + span
  end
  if offer then
    -- Continue (docks left out, a larger plot) or Buy licence; the offer table is the same across both questions
    local question = offer.noRoom ~= nil or offer.large ~= nil
    button(6, ReadText(1001, question and 9235 or 9233), function() return offer.noRoom ~= nil or offer.large ~= nil or GetPlayerMoney() >= offer.price end,
      function() sab.AnswerPlot(true) end, not question and GetPlayerMoney() < offer.price and ReadText(1026, 3222) or nil)
    button(6, ReadText(1001, 64), true, function() sab.AnswerPlot(false) end)
  elseif not idle then
    button(12, ReadText(PAGE, 104), true, function() sab.StopRun("stopped") end)
  elseif target then
    -- nothing to add: every goal is at what the station has
    local adds = placesAny(plan)
    button(4, ReadText(PAGE, 103), function() return adds and sab.run == nil and not sab.RoomChecking() and sab.RouteOk() end, sab.RunTarget,
      not adds and plan and idleHint(sab.tab, plan, form.choices) or sab.RoomChecking() and ReadText(PAGE, 192) or nil)
    button(4, ReadText(PAGE, 105), sab.CanOptimizePlot(), sab.OptimizePlot, ReadText(PAGE, 201))
    button(4, ReadText(1001, 3318), true, sab.ResetTarget, ReadText(PAGE, 202))
  else
    button(3, ReadText(1001, 3106), canAdd, sab.AddBillRow)
    button(3, ReadText(1001, 5706), #sab.bill > 0, function()
      sab.bill = {}
      sab.lastRun, sab.panelDirty = nil, true
    end)
    button(3, ReadText(PAGE, 103), function() return sab.run == nil and listPlaces() and sab.RouteOk() end, sab.RunBill, idleHint("bill") or ReadText(PAGE, 205))
    button(3, ReadText(PAGE, 105), sab.CanOptimizePlot(), sab.OptimizePlot, ReadText(PAGE, 201))
  end

  frame:display()
end

-- *** map dialog (07c) ***
-- The Interact Menu API entry on an empty sector spot (MD cue Plot_Menu_Item) raises StationArchitect.PlotDialog;
-- the spot itself is taken from the interact menu at its open. OK reserves the plot there, sets the station-wide
-- options and opens the build menu, which starts the run from sab.pendingTarget.

local DIALOG_LAYER = 3 -- the map draws on 2, 4, 5 and 6
local LOADOUTS = { { 0, 7990 }, { 0.1, 7910 }, { 0.5, 7911 }, { 1.0, 7912 }, { -1, 7968 } }

local function dialogContext(d)
  return { set = "factory", sunlight = GetComponentData(d.sector, "sunlight") }
end

function sab.OpenPlotDialog()
  local menu, spot = sab.mapMenu, sab.lastSpot
  if not (sab.planner and menu and menu.shown and spot) then
    sab.Debug("plot dialog: no planner, map or spot")
    return
  end
  sab.dialog = { sector = spot.sector, x = spot.x, y = spot.y, z = spot.z, loadout = 1.0, form = "wares" }
  sab.target = defaultTarget()
  sab.dialogDirty = true
end

function sab.CloseDialog()
  -- a slider held as the frame goes is never released
  sab.dialog, sab.dialogFrame, sab.sliding = nil, nil, nil
  if not sab.pendingTarget then sab.direct.Ahead(nil) end
  Helper.clearFrame(sab.mapMenu, DIALOG_LAYER)
end

function sab.DisplayDialog()
  local menu, d = sab.mapMenu, sab.dialog
  if not (d and menu.shown) then return end
  sab.sliding = nil
  saveTopRows("dialog")
  Helper.clearDataForRefresh(menu, DIALOG_LAYER)
  local buttonHeight = Helper.standardButtonHeight
  local width = math.floor(Helper.viewWidth * 0.3)
  local x = math.floor((Helper.viewWidth - width) / 2)
  local y = math.floor(Helper.viewHeight * 0.1)
  local frame = Helper.createFrameHandle(menu, {
    layer = DIALOG_LAYER, standardButtons = {}, width = width, x = x, y = y, autoFrameHeight = true,
  })
  -- the map's names and icons shine through the semitransparent one
  frame:setBackground("solid", { color = Color["frame_background_black"] })
  sab.dialogFrame = frame
  local function dirty() sab.dialogDirty = true end

  local ttable = frame:addTable(1, { tabOrder = 1, highlightMode = "off", reserveScrollBar = false })
  local title = ttable:addRow(false, { bgColor = Color["row_title_background"] })
  title[1]:createText(string.format(tostring(ReadText(PAGE, 130)), tostring(GetComponentData(d.sector, "name"))), Helper.headerRowCenteredProperties)

  local ctx = dialogContext(d)
  local form = prepareTarget(ctx, "dialog")
  local formY = tabRow(frame, 2, ttable.properties.y + ttable:getVisibleHeight() + Helper.borderSize, buttonHeight,
    targetTabs(), d.form, function(id)
      d.form = id
      dirty()
    end)
  local hint = idleHint(d.form, form.ok and form.plan or nil, form.choices)
  if hint then formY = messageRow(frame, 3, formY, buttonHeight, hint) end
  -- the room bar and the buttons
  local bottom = Helper.viewHeight - y - Helper.frameBorder - 2 * (Helper.scaleY(buttonHeight) + Helper.borderSize)
  local plan, tabOrder, nextY = addTargetTables(frame, 4, formY, bottom, true, buttonHeight, ctx, dirty, form, function(kit)
    local loadouts = {}
    for _, l in ipairs(LOADOUTS) do loadouts[#loadouts + 1] = option(l[1], ReadText(1001, l[2])) end
    local tip = ReadText(1001, 7967)
    kit.dropdown(kit.input(ReadText(PAGE, 210), nil, tip), loadouts, d.loadout, function(id) d.loadout = tonumber(id) end, nil, tip)
  end, "dialog", d.form)

  nextY = sab.RoomBar(frame, tabOrder, nextY, buttonHeight)
  local btable = frame:addTable(2, { tabOrder = tabOrder + 1, highlightMode = "off", reserveScrollBar = false, y = nextY })
  local row = btable:addRow(true, {})
  local adds = placesAny(plan)
  row[1]:createButton({ height = buttonHeight, active = adds and not sab.RoomChecking(),
    mouseOverText = not adds and plan and idleHint(d.form, plan, form.choices) or ReadText(PAGE, sab.RoomChecking() and 192 or 209) }):setText(ReadText(1001, 9231), { halign = "center" })
  row[1].handlers.onClick = sab.ConfirmDialog
  row[2]:createButton({ height = buttonHeight }):setText(ReadText(1001, 64), { halign = "center" })
  row[2].handlers.onClick = sab.CloseDialog
  frame:display()
end

-- OK: the map's own plot placement (the Plots tab's "Create plot"), the smallest plot on the cursor; the click
-- validates and reserves it as vanilla does, and plotPlaced picks the station up. The run grows the plot.
function sab.ConfirmDialog()
  local menu, d = sab.mapMenu, sab.dialog
  if not d then return end
  local spec = sab.TargetSpec(dialogContext(d))
  local ok, plan = pcall(sab.planner.Plan, spec)
  if not ok then
    sab.Error("plan failed: %s", tostring(plan))
    return
  end
  sab.pendingTarget = { spec = spec, loadout = d.loadout, form = d.form, since = getElapsedTime() }
  sab.CloseDialog()
  menu.infoTableMode = "plots"
  menu.currentsector = d.sector
  menu.updatePlotData("plots_new", true)
  menu.storeCurrentPlots()
  menu.mode = "selectbuildlocation"
  menu.clearSelectedComponents()
  C.ShowBuildPlotPlacementMap(menu.holomap, d.sector)
  local km = PLOT_STEP / 1000
  menu.plotData.size = { x = km, y = km, z = km }
  menu.plotData.dimensions = { posX = km, negX = 0, posY = km, negY = 0, posZ = km, negZ = 0 }
  menu.refreshInfoFrame()
  menu.buttonNewPlot()
  sab.Debug("plot placement started: %d m, loadout %s", PLOT_STEP, tostring(d.loadout))
end

-- The map's click reserved the plot: the loadout level, then vanilla's own "Initiate construction".
local function plotPlaced(station)
  local menu, p = sab.mapMenu, sab.pendingTarget
  station = ConvertStringTo64Bit(tostring(station))
  C.SetStationModuleLoadoutLevel(station, p.loadout)
  ---@diagnostic disable-next-line: assign-type-mismatch
  p.station, p.since = station, getElapsedTime()
  -- the build menu keeps the dialog's goals for the new station
  sab.target.station, sab.target.planRead = station, true
  sab.Debug("plot reserved: station %s, loadout %s", tostring(station), tostring(p.loadout))
  menu.plotInitiateConstruction(station)
end

-- The build menu opened on the reserved plot: its dock room first (the map dialog's, when done), a frame at a time,
-- then the planned run with the docks capped at the room.
function sab.StartPending()
  local menu, p = sab.menu, sab.pendingTarget
  if not p.station then return end
  if p.waiting then
    if menu.container ~= p.station then
      sab.pendingTarget = nil
      sab.Debug("pending target dropped: the build menu left station %s", tostring(p.station))
      return
    end
    if sab.room and sab.room.co then
      sab.RoomStep()
      return
    end
  else
    if getElapsedTime() - p.since > 30 then
      sab.pendingTarget = nil
      sab.Debug("pending target dropped: the build menu did not open on station %s in time", tostring(p.station))
      return
    end
    if menu.container ~= p.station then return end
    if not sab.RouteOk() then
      sab.pendingTarget = nil
      sab.Error("pending target dropped: the route is unavailable on this build")
      return
    end
    ---@diagnostic disable-next-line: inject-field
    p.spec.station, p.spec.set = menu.container, menu.set
    ---@diagnostic disable-next-line: assign-type-mismatch
    p.waiting = true
    if not roomJob(p.station, p.spec, sab.planner.Plan(p.spec)) and sab.room.co then return end
  end
  sab.pendingTarget = nil
  local R = sab.room
  ---@diagnostic disable-next-line: inject-field
  p.spec.room = R and R.station == p.station and R.result and R.result.fit or nil
  ---@diagnostic disable-next-line: inject-field
  p.spec.roomShape = R and R.station == p.station and R.result and R.result.shape or nil
  ---@diagnostic disable-next-line: assign-type-mismatch
  sab.expanded, sab.tab = true, p.form
  -- a run that places nothing leaves the plan as it is, and with it the dialog's targets
  if sab.target.station == p.station then sab.target.planKey = sab.PlanKey() end
  if sab.planner.Run(p.spec) then sab.panelDirty = true end
end

local function findMenu(name)
  for _, menu in ipairs(Menus) do
    if menu.name == name then return menu end
  end
end

-- The map's right-click opens the interact menu through Helper.openInteractMenu -> Helper.interactMenuCallbacks.show,
-- a reference to menu.showInteractMenu taken at registration; onShowMenu is the engine's own path and never runs here.
local function hookInteractMenu()
  local menu = findMenu("InteractMenu")
  if not menu then
    sab.Error("menu InteractMenu not found")
    return
  end
  local callbacks = Helper.interactMenuCallbacks
  local show = callbacks and callbacks.show or menu.showInteractMenu
  local function wrapped(...)
    show(...)
    local sector, offset = menu.offsetcomponent, menu.offset
    if sector and sector ~= 0 and offset and C.IsComponentClass(sector, "sector") then
      sab.lastSpot = { sector = ConvertStringTo64Bit(tostring(sector)), x = offset.x, y = offset.y, z = offset.z }
    else
      sab.lastSpot = nil
    end
  end
  menu.showInteractMenu = wrapped
  if callbacks then callbacks.show = wrapped end
end

local function hookMapMenu()
  local menu = findMenu("MapMenu")
  if not menu then
    sab.Error("menu MapMenu not found")
    return
  end
  sab.mapMenu = menu
  local onUpdate = menu.onUpdate
  menu.onUpdate = function(...)
    onUpdate(...)
    -- the dialog's dock room, on through the plot placement
    local R, pending = sab.room, sab.pendingTarget
    if R and R.co and menu.shown and (sab.dialog or pending and not pending.station) then
      local ok, err = pcall(sab.RoomStep)
      if not ok then
        sab.Error("dock room step failed: %s", tostring(err))
        R.co = nil
        sab.RoomOver()
      end
    end
    if menu.shown and (sab.dialog or pending and not pending.station) then sab.direct.AheadStep() end
    if sab.dialogDirty and menu.shown and not sab.sliding then
      sab.dialogDirty = nil
      local ok, err = pcall(sab.DisplayDialog)
      if not ok then sab.Error("dialog failed: %s", tostring(err)) end
    elseif sab.dialogFrame and menu.shown and sab.RoomChecking() then
      -- the room bar's function cells
      local ok, err = pcall(sab.dialogFrame.update, sab.dialogFrame)
      if not ok then sab.Error("dialog update failed: %s", tostring(err)) end
    end
    -- the placement: vanilla's click reserves the plot and makes it the current one (active off, component set);
    -- active off without a plot is a right click or Escape, another mode is another tab
    local p, pd = sab.pendingTarget, menu.plotData
    if p and not p.station and menu.shown and not (menu.mode == "selectbuildlocation" and pd and pd.active) then
      local station = menu.mode == "selectbuildlocation" and pd and pd.component or nil
      if station and station ~= 0 and station ~= "plots_new" and GetComponentData(ConvertStringTo64Bit(tostring(station)), "isplayerowned") then
        local ok, err = pcall(plotPlaced, station)
        if not ok then
          sab.pendingTarget = nil
          sab.Error("plot placement failed: %s", tostring(err))
        end
      else
        sab.pendingTarget = nil
        sab.direct.Ahead(nil)
        sab.Debug("pending target dropped: the plot placement was left")
      end
    end
  end
  local viewCreated = menu.viewCreated
  menu.viewCreated = function(layer, ...)
    if layer == DIALOG_LAYER then
      sab.dialogTables = { ... }
      return
    end
    return viewCreated(layer, ...)
  end
  local cleanup = menu.cleanup
  menu.cleanup = function(...)
    sab.dialog, sab.dialogDirty, sab.dialogFrame, sab.dialogTables, sab.sliding = nil, nil, nil, nil, nil
    if sab.formTables then sab.formTables.dialog = nil end
    sab.topRows.dialog = nil
    if sab.pendingTarget and not sab.pendingTarget.station then sab.pendingTarget = nil end
    if not sab.pendingTarget and sab.room and not sab.room.station then sab.room = nil end
    if not sab.pendingTarget then sab.direct.Ahead(nil) end
    return cleanup(...)
  end
  local onCloseElement = menu.onCloseElement
  -- a third argument is a forced close: the view is gone, the map must close, cleanup drops the dialog
  menu.onCloseElement = function(dueToClose, layer, ...)
    if sab.dialog and select("#", ...) == 0 then
      sab.CloseDialog()
      return
    end
    return onCloseElement(dueToClose, layer, ...)
  end
end

-- *** build menu hooks ***

local function closeList(menu)
  Helper.closeDropDownOptions(menu.titlebartable, 1, 2)
  menu.noupdate = false
end

local function listOver()
  if sab.listOpen then sab.listOpen, sab.panelDirty = nil, true end
end

-- A saved plan would replace the station a run builds on: the title bar's list of plans is off meanwhile. Set at every update, vanilla
-- makes a new list when a plan is saved.
local function lockPlans(menu)
  local on = sab.run ~= nil
  if not on and not sab.plansLocked then return end
  local starts = on and not sab.plansLocked
  sab.plansLocked = on and (sab.plansLocked or ReadText(PAGE, 173))
  local list = not menu.loadoutMode and menu.titlebartable and GetCellContent(menu.titlebartable, 1, 2)
  if not list then return end
  if starts then
    closeList(menu)
    listOver()
  end
  C.SetDropDownActive(list, not on)
  C.SetMouseOverText(list, sab.plansLocked or "")
end

-- The title bar's list (saved plans, in the loadout editor loadouts) opens where the panel is, and the panel's layer is in front of it: the
-- panel is away while the list is open.
-- 8.00 does not say when the list closes without a choice: there it is closed when the mouse leaves it. Opened by keyboard it stays open,
-- and the panel away, until the mouse moves.
local function watchList(menu)
  local list = menu.titlebartable and GetCellContent(menu.titlebartable, 1, 2) or nil
  if list ~= sab.titleList then
    listOver()
    sab.titleList = list
    if not list then return end
    local scripts, layer = menu.dropdownScriptMap or {}, nil
    for _, entry in ipairs(scripts) do
      -- 9.00 only, there every list has it
      if entry.type == "onDropDownDeactivated" then sab.listCloses = true end
      if entry.tableobj == menu.titlebartable then layer = entry.layer end
    end
    -- in vanilla's own table too: it takes them off with the list
    local function watch(event, script)
      SetScript(list, event, script)
      if layer then table.insert(scripts, { layer = layer, tableobj = menu.titlebartable, row = 1, col = 2, type = event, script = script }) end
    end
    watch("onDropDownActivated", function()
      sab.listOpen, sab.panelDirty = true, true
      sab.listMouse = { GetLocalMousePosition() }
    end)
    watch(sab.listCloses and "onDropDownDeactivated" or "onDropDownConfirmed", listOver)
  end
  if not sab.listOpen or sab.listCloses then return end
  local x, y = GetLocalMousePosition()
  if not x then return end
  local moved = x ~= sab.listMouse[1] or y ~= sab.listMouse[2]
  local bar = menu.titleData
  x, y = x + Helper.viewWidth / 2 - bar.offsetX, Helper.viewHeight / 2 - y - bar.offsetY
  -- vanilla shows at most 20 and scrolls the rest
  local options, width = math.min(C.GetNumDropDownOptions(list), 20), C.GetDropDownOptionWidth(list)
  -- the list's title cell: in the loadout editor over six columns, and wider than the list once a loadout is saved
  local cell = bar.dropdownWidth + (menu.loadoutMode and 5 * (bar.height + Helper.borderSize) or 0)
  if x >= bar.nameWidth and x <= (width > 0 and bar.nameWidth + Helper.borderSize + math.max(width, cell) or bar.width) and y >= 0 and y <= (options + 1) * (bar.height + 2 * Helper.borderSize) then
    sab.listOpen = "mouse"
    return
  end
  if sab.listOpen ~= "mouse" and not moved then return end
  closeList(menu)
  listOver()
end

local function hookMenu()
  for _, menu in ipairs(Menus) do
    if menu.name == MENU_NAME then
      sab.menu = menu
      break
    end
  end
  if not sab.menu then
    sab.Error("menu %s not found", MENU_NAME)
    return
  end
  local menu = sab.menu
  local onUpdate = menu.onUpdate
  menu.onUpdate = function(...)
    onUpdate(...)
    if sab.run then
      local ok, err = pcall(sab.Tick)
      if not ok then
        sab.Error("tick failed: %s", tostring(err))
        -- drop the float, end the drag and show the result as a normal stop does
        local stopped, why = pcall(sab.StopRun, "tick failed")
        if not stopped then sab.Error("stop after a failed tick failed: %s", tostring(why)) end
        sab.run = nil
      end
      if sab.planRefresh and menu.shown and not sab.run then
        sab.planRefresh = nil
        refreshPlanTable(true)
      end
    elseif sab.pendingTarget and menu.shown and menu.holomap ~= 0 then
      local ok, err = pcall(sab.StartPending)
      if not ok then
        sab.Error("pending start failed: %s", tostring(err))
        sab.pendingTarget = nil
      end
    elseif sab.room and sab.room.co and menu.shown and menu.holomap ~= 0 then
      local ok, err = pcall(sab.RoomStep)
      if not ok then
        sab.Error("dock room step failed: %s", tostring(err))
        sab.room.co = nil
        sab.RoomOver()
      end
    end
    -- only where the panel follows a changed plan
    if menu.shown and menu.holomap ~= 0 and sab.expanded and sab.tab ~= "bill" and not sab.run and not sab.pendingTarget then
      sab.direct.AheadStep()
    end
    if menu.shown then
      local ok, err = pcall(lockPlans, menu)
      if not ok then sab.Error("the list of saved plans could not be switched: %s", tostring(err)) end
      ok, err = pcall(watchList, menu)
      if not ok then sab.Error("the title bar's list could not be watched: %s", tostring(err)) end
    end
    if sab.panelDirty and menu.shown and not sab.sliding then
      sab.panelDirty = nil
      local ok, err = pcall(sab.DisplayPanel)
      if not ok then sab.Error("panel failed: %s", tostring(err)) end
    end
    -- function cells (progress, button states) are re-evaluated only by the frame's own update, as vanilla does per frame
    local now = getElapsedTime()
    if sab.panelFrame and menu.shown and (not sab.run or now - (sab.panelUpdated or 0) >= PANEL_UPDATE_DT) then
      sab.panelUpdated = now
      local ok, err = pcall(sab.panelFrame.update, sab.panelFrame)
      if not ok then
        sab.Error("panel update failed: %s", tostring(err))
        sab.panelFrame = nil
      end
    end
  end
  local dropdownLoad = menu.dropdownLoad
  menu.dropdownLoad = function(...)
    if sab.run then
      menu.noupdate = false
      return
    end
    return dropdownLoad(...)
  end
  -- the panel goes up before the info frame, so vanilla's frame keeps the focus it expects
  local displayMenu = menu.displayMenu
  menu.displayMenu = function(...)
    local ok, err = pcall(sab.DisplayPanel)
    if not ok then sab.Error("panel failed: %s", tostring(err)) end
    return displayMenu(...)
  end
  local viewCreated = menu.viewCreated
  menu.viewCreated = function(layer, ...)
    if layer == PANEL_LAYER then
      sab.panelTables = { ... }
      return
    end
    return viewCreated(layer, ...)
  end
  -- a confirmed plan keeps its plot: the growth is the station's
  local buttonConfirm = menu.buttonConfirm
  menu.buttonConfirm = function(...)
    if sab.plotGrowth and sab.plotGrowth.container == menu.container then sab.plotGrowth = nil end
    return buttonConfirm(...)
  end
  local buttonCancelConfirm = menu.buttonCancelConfirm
  -- shrunk first: vanilla's cancel rebuilds the map, which draws the plot as it is then
  menu.buttonCancelConfirm = function(...)
    plot.shrinkGrowth("plan cancelled")
    -- its modules leave the plan
    sab.lastRun = nil
    buttonCancelConfirm(...)
    plot.stale = nil
  end
  local cleanup = menu.cleanup
  menu.cleanup = function(...)
    -- unconfirmed changes are thrown away with the menu, and the growth they needed with them
    local discarded = menu.haschanges
    sab.run, plot.stale = nil, nil
    if discarded then plot.shrinkGrowth("build menu closed") end
    sab.run, sab.lastRun, sab.panelDirty, sab.panelTables, sab.panelFrame, sab.plansLocked = nil, nil, nil, nil, nil, nil
    sab.formTables, sab.topRows, sab.room, sab.sliding = nil, {}, nil, nil
    sab.direct.Ahead(nil)
    sab.titleList, sab.listOpen = nil, nil
    -- a new plot's run waiting for its dock room goes with the menu
    if sab.pendingTarget and sab.pendingTarget.waiting then sab.pendingTarget = nil end
    sab.expanded = false
    sab.target = defaultTarget()
    return cleanup(...)
  end
  local onCloseElement = menu.onCloseElement
  -- Escape (or a close) while a run is on: the run stops, vanilla then handles the close as usual
  menu.onCloseElement = function(...)
    if sab.run then sab.StopRun("stopped by Escape or a close") end
    return onCloseElement(...)
  end
end

local PAIRED = { posX = "negX", negX = "posX", posY = "negY", negY = "posY", posZ = "negZ", negZ = "posZ" }

-- The end of a slider: its size now where the opposite side alone is past the limit, vanilla offers that side's size again there.
local function sliderEnd(menu, slider, value, most)
  local data, pair = menu.plotData, PAIRED[slider.dimension]
  local other = data and data.dimensions and pair and data.dimensions[pair]
  if other and other > plot.vanillaLimit() and most == other then return value end
  return math.max(most, value)
end

-- The plot sliders of the game's menus end at its limit: on a larger plot they would start past their end, which breaks
-- the menu. There they reach to the size as it is, and down to the station: vanilla had cut that end to the limit too.
local function fitSlider(menu, slider, scale, least, most)
  if type(scale.start) ~= "number" or type(scale[most]) ~= "number" then return end
  if scale.max < scale.start then scale.max = scale.start end
  local cut = scale.start > scale[most]
  scale[most] = sliderEnd(menu, slider, scale.start, scale[most])
  if not cut then return end
  local data = menu.plotData
  local reach = data and data.permanent and data.minimumdimensions and data.minimumdimensions[slider.dimension] or 0
  scale[least] = math.max(scale[least] or 0, math.min(reach, scale.start))
end

local function hookPlotSliders(menu, create)
  if not menu then return end
  local function wrap(name, call)
    local vanilla = menu[name]
    if vanilla then menu[name] = function(...) return call(vanilla, ...) end end
  end
  wrap(create, function(vanilla, ...)
    vanilla(...)
    for _, slider in ipairs(menu.plotsliders or {}) do fitSlider(menu, slider, slider.cell.properties, "minSelect", "maxSelect") end
  end)
  -- helper name for the length of the call
  local function through(name, own)
    return function(vanilla, ...)
      local before = Helper[name]
      Helper[name] = own(before)
      local ok, err = pcall(vanilla, ...)
      Helper[name] = before
      if not ok then error(err, 0) end
    end
  end
  wrap("updatePlotSliders", through("setSliderCellValue", function(set)
    -- one call per slider, in their order
    local i = 0
    return function(tableobj, row, col, value, most)
      i = i + 1
      return set(tableobj, row, col, value, most and sliderEnd(menu, menu.plotsliders[i], value, most))
    end
  end))
  -- 8.00 only
  wrap("updatePlotWidgets", through("createSliderCell", function(make)
    -- one call per slider, in their order
    local i = 0
    return function(...)
      local scale = select(9, ...)
      i = i + 1
      local slider = menu.plotsliders[i]
      if slider and type(scale) == "table" then fitSlider(menu, slider, scale, "minselect", "maxselect") end
      return make(...)
    end
  end))
end

local function init()
  RegisterEvent("StationArchitect.ConfigChanged", sab.ReadConfig)
  RegisterEvent("StationArchitect.PlotDialog", sab.OpenPlotDialog)
  sab.ReadConfig()
  -- before a map opens: UI Extensions raises the limit while a station with a larger plot is selected
  plot.vanillaLimit()
  hookMenu()
  hookInteractMenu()
  hookMapMenu()
  hookPlotSliders(sab.menu, "displayPlotSize")
  hookPlotSliders(sab.mapMenu, "createPlotMode")
  sab.Debug("initialised")
end

-- reachable from a console eval while the panel does not exist yet
StationArchitect = sab

Register_OnLoad_Init(init)

-- Station Architect: dense grid layout. Crosses joined arm to arm make a grid of cells; every module is a
-- block of cells in one of its poses (any connection on any cross arm, four rolls), packed into one footprint
-- floor by floor; crosses form the shortest tree to every module, a module's free connection carries a cross or
-- another module directly; straight runs of bare crosses become struts. Sizes, connections and lengths come
-- from the game at run time.
---@diagnostic disable-next-line: unresolved-require
local ffi = require("ffi")
local C = ffi.C

local sab = StationArchitect
local grid = {}
sab.grid = grid

local yield = coroutine.yield

local DIRS = { [0] = { 0, 0, 0 }, { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }
local OPPOSITE = { 2, 1, 4, 3, 6, 5 }
local ROLLS = { 0, math.pi / 2, math.pi, 3 * math.pi / 2 }
-- the base budget of work units per frame follows the measured frame towards TARGET_DT, within the bounds; a value
-- set from outside above MAX_CHECKS is kept as it is
local CHECKS_PER_FRAME, MIN_CHECKS, MAX_CHECKS, TARGET_DT = 12000, 500, 100000, 0.15
grid.checksPerFrame = CHECKS_PER_FRAME
-- the room check's most per frame: it runs while the panel is worked, a pack's tuned budget would stall it
grid.roomChecks = CHECKS_PER_FRAME
-- every PROBE_EVERY-th frame runs MIN_CHECKS only: SLOW_PROBES probe frames in a row over BACKGROUND_DT long are the
-- game in the background (a frame costs its floor whatever the Lua does), where the other frames run BOOST_CHECKS
local BACKGROUND_DT, BOOST_CHECKS, PROBE_EVERY, SLOW_PROBES = 0.125, 100000, 8, 3
grid.budget = CHECKS_PER_FRAME
-- new crosses a module may need to reach the tree
local MAX_PATH = 4
-- a place within the block's height is looked for at one new cross first, then two, up to MAX_PATH: a longer path
-- only where the short one would raise the block. When the best short layout leaves an item out, takes more connectors
-- than it has items or ends over a floor above the estimated height, its shape is packed plain too, the better one
-- kept (eval switch: false = plain only)
grid.shortPaths = true
-- a short pack whose top passes the estimated height by more floors than this stops, and the later shapes pack plain only
grid.shortRise = 3
-- a new station on a root pier gets a footprint whose long side lays its longest module flat beside the root
-- column, while that side stays within this share of the plot limit (eval switch: nil turns it off)
grid.flatShare = 0.5
-- the room check chains each dock to the block as the pack does; the pack starts on the room check's footprint
-- (eval switches)
grid.roomChains = true
grid.roomShapeFirst = true
-- footprint estimate: grid cells per module cell
local FILL = 1.6
-- a box may reach this share of a cell past its face
local EPS = 0.05
-- a box reaching deeper than this into a cell leans into it; two boxes meet past twice this (sab.BoxesClear's margin)
local LEAN = 0.25
-- the clearance a body keeps to an approach zone
local ZONE_MARGIN = sab.geo.zoneMargin
-- occupancy cells per cross cell along each axis: modules pack at u / R, crosses keep whole cells; a layout the
-- editor refuses at R 2 is packed again at R 1 (sab.Tick)
grid.subdivide = 2
-- a new cross costs as much as a floor: fewer connectors over a denser block
local W_TOP, W_COST, W_CONTACT, W_CENTRE = 1000, 1000, 6, 1
-- the level (the floor a module's box bottom lies in) first: above every other term, so a level fills before any
-- pose a level higher is taken
local W_LEVEL = 1e6
-- eval override for layout experiments on "long": a list of new-cross costs, each packed
---@type number[]?
grid.costs = nil
-- footprint variants packed: steps to the estimated side, x-to-z side ratios at the same area, in this order;
-- the first shape with nothing failed is built, else the one with the fewest failed, then the fewest connectors.
-- Deep first: piers lie along z under the block, a block long in z keeps them inside the plan box
---@type number[]
grid.footprintSteps = { 0 }
---@type number[]
grid.footprintRatios = { 1 / 2, 2, 1 }
-- side multipliers of each shape
---@type number[]
grid.footprintScales = { 1 }
-- the root crosses stand above the deepest hanging pose, so the bottom row carries modules below itself too
grid.sandwich = true
-- the block's base: "cube" = square, "box" = up to grid.baseRatio times as long as wide, both the least plot first;
-- "long" = the footprints of grid.footprintRatios. grid.shape: eval override of the player's option
---@type string?
grid.shape = nil
-- "few" (sab.direct) has no base of its own: what the plan asks of the shape is the cube's
function grid.Shape()
  local shape = grid.shape or sab.stationShape or "cube"
  return shape == "few" and "cube" or shape
end
grid.baseRatio = { cube = 1, box = 2.5 }
-- the estimated floors: the claimed cells per floor times the first, the second on top; a block higher than its base is wide
-- (the root of its area) times grid.baseTall comes last
grid.baseFloors, grid.baseTall = { 1.7, 1 }, 1.3
-- a plot counts this much more per time its longest side is longer than its shortest past a cube
grid.baseCube = { cube = 0.3, box = 0.1 }
-- the ranked bases the room check's bar counts; the bases packed turn by turn and (largestFirst) largest first: after a pack that leaves
-- nothing out another one only when it is expected to save packPrice of the best one's worth per million work units (0: whenever it may
-- save any, math.huge: one pack), the others while every layout leaves an item out, within baseMost work units
grid.baseRooms, grid.baseTries, grid.largestFirst, grid.packPrice, grid.baseMost = 6, 2, true, 0.3, 3e6
-- the work units of the ranking past its first base, in the pack and (roomMost) in the room check while docks are left out;
-- the share of the base the docks' cells may fill (over 1: rows reach past it); the power a share of docks left out weighs by
grid.roomUnits, grid.roomMost, grid.rowFill, grid.dockWeight = 3e5, 9e5, 1.25, 4
-- the floors a pack is expected to take on a base: modules and aimCrosses crosses a module fill this share of its cells, spread by the
-- power floorSpread. Sides up to aimApart km apart make a base too; of those that leave no more docks out than the best one by the
-- estimated floors the least plot over the floors expected goes first
grid.aim, grid.aimCrosses, grid.floorSpread, grid.aimApart = 0.62, 1.3, 14, 2
-- the pack takes the room check's places of the same docks on the same bases over
grid.keepRooms = true
-- whether a pier may stand on end at a side face, as with "long"
grid.pierUpright = false
-- the km3 of plot a connector saved is worth
grid.connectorKm3 = 1
-- the root cross no higher than this share of the estimated floors (nil: over the deepest hanging pose, as "long")
grid.rootShare = 0.4
-- the lid: modules keep under the floors a perfect pack would need, a floor more each time one finds no place there
grid.lid = true
-- the floors a layout may stand over the plot limit before its pack is stopped (closing up may lower it)
grid.overSpare = 5
-- the share of its cells a plot at the limit takes modules in at most (large stations reach 0.6, crosses included)
grid.mostFill = 0.75
-- a finished layout closes up to the next lower whole kilometre of plot, in height and at its sides, while modules and crosses
-- take no more than closeFill of the cells left; a module takes the place of others closeOusts times at most, closePatience
-- times without fewer cells waiting, all within closeUnits work units
grid.close, grid.closeFill, grid.closeOusts, grid.closePatience, grid.closeUnits = true, 0.7, 10, 4, 1e5
-- then modules on crosses of their own move to where they need fewer
grid.tidy = true
-- an upgrade keeps the standing dock row under the block (off: its floor becomes the block's lowest)
grid.seedRow = true
-- a module reaching under floor 0 and the dock row keep clear of each other by the box
grid.rowLean = true
-- docks without an entry to the row open one: a path of crosses down to floor 0
grid.openRow = true

-- Score weights from eval, for layout experiments: { top, cost, contact, centre }, nil keeps a weight; a cost
-- packs that cost only, costs = { ... } sets the list.
function grid.SetWeights(w)
  W_TOP, W_CONTACT, W_CENTRE = w.top or W_TOP, w.contact or W_CONTACT, w.centre or W_CENTRE
  if w.cost then grid.costs = { w.cost } end
  if w.costs then grid.costs = w.costs end
  return { top = W_TOP, costs = grid.costs, contact = W_CONTACT, centre = W_CENTRE }
end

local function dirIndex(v)
  for i, d in ipairs(DIRS) do
    if v[1] * d[1] + v[2] * d[2] + v[3] * d[3] > 0.99 then return i end
  end
  return nil
end

-- the axis a DIRS index runs along; cells are u[axis] long there (a cross's arms differ per axis)
local function axisOf(di)
  local d = DIRS[di]
  return d[1] ~= 0 and 1 or d[2] ~= 0 and 2 or 3
end

-- The occupancy cells a pose fills and the cross cells they lie in, one by one: made when the pose is first placed, few of a macro's are.
local function cellsOf(pose, R)
  if not pose.cells then
    local cells, ccells, lo, hi, clo, chi, wrap = {}, {}, pose.lo, pose.hi, pose.clo, pose.chi, pose.wrap
    for x = lo[1], hi[1] do
      for y = lo[2], hi[2] do
        for z = lo[3], hi[3] do
          if not (wrap and x >= 0 and x < R and y >= 0 and y < R and z >= 0 and z < R) then cells[#cells + 1] = { x, y, z } end
        end
      end
    end
    for x = clo[1], chi[1] do
      for y = clo[2], chi[2] do
        for z = clo[3], chi[3] do ccells[#ccells + 1] = { x, y, z } end
      end
    end
    pose.cells, pose.ccells = cells, ccells
  end
  return pose
end

-- Whether two poses on one arm fill the same cells, with the same box and ports: evaluate sees one place.
local function sameCells(a, b)
  for i = 1, 3 do
    if a.lo[i] ~= b.lo[i] or a.hi[i] ~= b.hi[i] or a.tlo[i] ~= b.tlo[i] or a.thi[i] ~= b.thi[i] or a.ftlo[i] ~= b.ftlo[i] or a.fthi[i] ~= b.fthi[i]
        or math.floor(a.box.min[i] * 100 + 0.5) ~= math.floor(b.box.min[i] * 100 + 0.5) or math.floor(a.box.max[i] * 100 + 0.5) ~= math.floor(b.box.max[i] * 100 + 0.5) then
      return false
    end
  end
  if #a.ports ~= #b.ports then return false end
  for _, p in ipairs(a.ports) do
    local found = false
    for _, q in ipairs(b.ports) do
      found = found or p.di == q.di and p.node[1] == q.node[1] and p.node[2] == q.node[2] and p.node[3] == q.node[3]
    end
    if not found then return false end
  end
  return true
end

-- Every pose of a macro on a cross at the origin: the occupancy cells it fills (cross cell n holds occupancy
-- cells R*n .. R*n+R-1), the cross cells they lie in, and its other connections that end on a cross position of
-- the grid (a port carries a cross or a module there). wraps: a body may enter the cross's own cells up to its far
-- arm's tip (wrap), those cells stay the cross's. first: stop at the first pose.
-- boxOnly: no cells, cross cells or ports (the dock stage tests boxes); charge(n): the work of a pose built
local function buildPoses(g, macro, dedupe, wraps, first, boxOnly, charge)
  local geo, list, seen = sab.geo, {}, { {}, {}, {}, {}, {}, {} }
  local conns, size = sab.macroConns[macro], sab.sizes[macro]
  if not (conns and size) then return list end
  local u, a, R = g.u, g.a, g.R or 1
  for _, c in ipairs(conns) do
    for di, d in ipairs(DIRS) do
      for _, roll in ipairs(ROLLS) do
        local pose = sab.PoseForWorld({ a[1] * d[1], a[2] * d[2], a[3] * d[3] }, d, c, roll)
        local p = { pose.pos.x, pose.pos.y, pose.pos.z }
        local box = geo.worldBox(size, p, pose.rows)
        local lo, hi, tlo, thi, ftlo, fthi, clo, chi = {}, {}, {}, {}, {}, {}, {}, {}
        for i = 1, 3 do
          local h = u[i] / R
          local eps = EPS * h
          lo[i] = math.floor((box.min[i] + eps) / h + R / 2)
          hi[i] = math.floor((box.max[i] - eps) / h + R / 2)
          clo[i], chi[i] = math.floor(lo[i] / R), math.floor(hi[i] / R)
          -- cross cells the box enters past sab.BoxesClear's margin: no cross may stand there
          tlo[i] = math.floor((box.min[i] + 2 * LEAN) / u[i] + 0.5)
          thi[i] = math.floor((box.max[i] - 2 * LEAN) / u[i] + 0.5)
          -- occupancy cells it enters past LEAN: it leans into those beyond its own
          ftlo[i] = math.floor((box.min[i] + LEAN) / h + R / 2)
          fthi[i] = math.floor((box.max[i] - LEAN) / h + R / 2)
        end
        local enters = lo[1] <= R - 1 and hi[1] >= 0 and lo[2] <= R - 1 and hi[2] >= 0 and lo[3] <= R - 1 and hi[3] >= 0
        local ax = axisOf(di)
        local wrap = enters and wraps and (d[ax] > 0 and box.min[ax] or -box.max[ax]) >= 1 - a[ax]
        if not enters or wrap then
          local into = (d[ax] > 0 and box.min[ax] or -box.max[ax]) < a[ax] - 2 * LEAN
          local ports, odd, count = {}, {}, 0
          if not boxOnly then
            count = (hi[1] - lo[1] + 1) * (hi[2] - lo[2] + 1) * (hi[3] - lo[3] + 1)
            if wrap then
              -- less those of the cross it wraps
              local own = 1
              for i = 1, 3 do own = own * (math.min(hi[i], R - 1) - math.max(lo[i], 0) + 1) end
              count = count - own
            end
            for _, c2 in ipairs(conns) do
              if c2.name ~= c.name then
                local q, dq = geo.rotate(c2.pos, pose.rows), geo.unit(geo.rotate(c2.dir, pose.rows))
                local pdi = dirIndex(dq)
                local n, aligned = {}, pdi ~= nil
                for i = 1, 3 do
                  local w = p[i] + q[i] + a[i] * dq[i]
                  n[i] = math.floor(w / u[i] + 0.5)
                  if math.abs(w - n[i] * u[i]) > 1 then aligned = false end
                end
                if aligned then ports[#ports + 1] = { name = c2.name, node = n, di = pdi } else odd[#odd + 1] = { p[1] + q[1], p[2] + q[2], p[3] + q[3] } end
              end
            end
          end
          if charge then charge(60 + 8 * #ports) end
          local sx, sy, sz = hi[1] - lo[1] + 1, hi[2] - lo[2] + 1, hi[3] - lo[3] + 1
          -- top and outer faces, in cross cell units, bound the score before any cell is checked
          local new = { conn = c.name, di = di, roll = roll, pos = p, rows = pose.rows, count = count, clo = clo, chi = chi, ports = ports, odd = odd, wrap = wrap or nil, into = into or nil,
            span = { chi[1] - clo[1] + 1, chi[2] - clo[2] + 1, chi[3] - clo[3] + 1 }, lo = lo, hi = hi, tlo = tlo, thi = thi,
            ftlo = ftlo, fthi = fthi, box = box, top = hi[2] / R, faces = 2 * (sx * sy + sy * sz + sx * sz) / (R * R) }
          -- dedupe: a roll or mirrored connection of a symmetric module repeats a pose, evaluate sees the same cells,
          -- box and ports (the dock stage keeps them, its zones turn with the rows)
          local twin = false
          for i = 1, dedupe and #seen[di] or 0 do twin = twin or sameCells(seen[di][i], new) end
          if not twin then
            seen[di][#seen[di] + 1] = new
            list[#list + 1] = new
            if first then return list end
          end
        end
      end
    end
  end
  return list
end

local function key(g, x, y, z) return (y * g.sz + z) * g.sx + x end
local function fkey(g, x, y, z) return (y * g.fz + z) * g.fx + x end

-- Per floor, the cells x..x1, z..z1 (a cell by itself without) changed in sum s (1 occupancy, 2 crosses, 3 lean) on floors y0..y1
-- since the sums were rebuilt, as one rectangle.
local function markDirty(g, s, x, y0, z, y1, x1, z1)
  local D = g.dirty[s]
  if not D then
    D = {}
    g.dirty[s] = D
  end
  x, z, x1, z1 = math.max(0, x), math.max(0, z), math.min(g.fx - 1, x1 or x), math.min(g.fz - 1, z1 or z)
  for y = math.max(0, y0), y1 or y0 do
    local c = D[y]
    if not c then
      D[y] = { x, z, x1, z1 }
    else
      c[1], c[2], c[3], c[4] = math.min(c[1], x), math.min(c[2], z), math.max(c[3], x1), math.max(c[4], z1)
    end
  end
end

local function free(g, x, y, z)
  return x >= 0 and x < g.sx and z >= 0 and z < g.sz and y >= 0 and g.occ[key(g, x, y, z)] == nil
end

-- A free connection on the face of node x, y, z towards di: a cross arm or a module's free connection on
-- either side.
local NONE = {}
local function faceTaken(g, x, y, z, di)
  local d, op = DIRS[di], OPPOSITE[di]
  local mx, my, mz = x + d[1], y + d[2], z + d[3]
  local inN = x >= 0 and x < g.sx and z >= 0 and z < g.sz and y >= 0
  local inM = mx >= 0 and mx < g.sx and mz >= 0 and mz < g.sz and my >= 0
  local X = inN and g.crosses[key(g, x, y, z)]
  if X and not X.arms[di] then return true end
  local Y = inM and g.crosses[key(g, mx, my, mz)]
  if Y and not Y.arms[op] then return true end
  for _, p in ipairs(inM and g.portAt[key(g, mx, my, mz)] or NONE) do
    if p.di == di and not p.used then return true end
  end
  for _, p in ipairs(inN and g.portAt[key(g, x, y, z)] or NONE) do
    if p.di == op and not p.used then return true end
  end
  return false
end

-- The step by which a new cross may enter a cell: 0 any, 1..6 with its back to that face alone (a free connection meets it there),
-- -1 none. Kept in g.cells until something changes beside the cell.
local function cellOf(g, x, y, z, k)
  local c = g.cells[k]
  if c then return c end
  c = -1
  if not (g.occ[k] or g.touched[k]) then
    c = 0
    local own, crosses, portAt, sx, sz = g.portAt[k], g.crosses, g.portAt, g.sx, g.sz
    for di = 1, 6 do
      -- as faceTaken reads a cell without a cross
      local d, op = DIRS[di], OPPOSITE[di]
      local mx, my, mz, taken = x + d[1], y + d[2], z + d[3], false
      if mx >= 0 and mx < sx and mz >= 0 and mz < sz and my >= 0 then
        local m = (my * sz + mz) * sx + mx
        local Y, list = crosses[m], portAt[m]
        taken = Y and not Y.arms[op]
        for i = 1, list and not taken and #list or 0 do taken = taken or list[i].di == di and not list[i].used end
      end
      for i = 1, own and not taken and #own or 0 do taken = taken or own[i].di == op and not own[i].used end
      if taken then
        if c ~= 0 then c = -1 break end
        c = di
      end
    end
  end
  g.cells[k] = c
  return c
end

-- The cell one step from node n may read otherwise now: nothing known of it any more; without a step n itself.
local function stale(g, n, di)
  local d = DIRS[di] or DIRS[0]
  local x, y, z = n[1] + d[1], n[2] + d[2], n[3] + d[3]
  if x >= 0 and x < g.sx and z >= 0 and z < g.sz and y >= 0 then g.cells[key(g, x, y, z)] = nil end
end

-- The nodes lo..hi may read otherwise to a pose that reaches them.
local function changed(g, lo, hi)
  local C = g.changes
  C.n = C.n + 1
  C[C.n] = { lo, hi }
end

-- Something hangs on arm di of cross X from now on, or on a port.
local function takeArm(g, X, di)
  X.arms[di] = true
  stale(g, X.node, di)
end
local function takePort(g, port)
  port.used = true
  stale(g, port.node, 0)
end

-- Cells lo..hi take no new cross, keys in own aside; how many bodies say so.
local function markTouched(g, lo, hi, own)
  local touched, cells, sx, z0, z1 = g.touched, g.cells, g.sx, math.max(0, lo[3]), math.min(g.sz - 1, hi[3])
  for x = math.max(0, lo[1]), math.min(sx - 1, hi[1]) do
    for y = math.max(0, lo[2]), hi[2] do
      local k = key(g, x, y, z0)
      for _ = z0, z1 do
        if not own[k] then touched[k], cells[k] = (touched[k] or 0) + 1, -1 end
        k = k + sx
      end
    end
  end
end

-- Records M in the occupancy cells its box enters (t0..t1) past its own claim (c0..c1).
local function markLean(g, t0, t1, c0, c1, M)
  for x = math.max(0, t0[1]), math.min(g.fx - 1, t1[1]) do
    for y = math.max(0, t0[2]), t1[2] do
      for z = math.max(0, t0[3]), math.min(g.fz - 1, t1[3]) do
        if x < c0[1] or x > c1[1] or y < c0[2] or y > c1[2] or z < c0[3] or z > c1[3] then
          local k = fkey(g, x, y, z)
          local L = g.lean[k]
          if not L then L = {} g.lean[k] = L end
          L[#L + 1] = M
          markDirty(g, 3, x, y, z)
        end
      end
    end
  end
end

-- Standing body or zone M in the occupancy cells lo..hi: the first in a cell claims it, the others lean into it. The cells.
local function claimCells(g, lo, hi, M)
  local focc, fx, x0, x1, y0, z0, z1 = g.focc, g.fx, math.max(0, lo[1]), math.min(g.fx - 1, hi[1]), math.max(0, lo[2]), math.max(0, lo[3]), math.min(g.fz - 1, hi[3])
  if x0 > x1 or z0 > z1 or y0 > hi[2] then return 0 end
  for x = x0, x1 do
    for y = y0, hi[2] do
      local k = fkey(g, x, y, z0)
      for _ = z0, z1 do
        local o = focc[k]
        if not o then
          focc[k] = M
        elseif o ~= M then
          g.lean[k] = g.lean[k] or {}
          table.insert(g.lean[k], M)
          markDirty(g, 3, x, y, math.floor(k / fx) % g.fz)
        end
        k = k + fx
      end
    end
  end
  markDirty(g, 1, x0, y0, z0, hi[2], x1, z1)
  return (x1 - x0 + 1) * (hi[2] - y0 + 1) * (z1 - z0 + 1)
end

-- Zone cells lo..hi of standing module M on the floors y0..y1: claimed, or without M only closed to new crosses. The cells.
local function claimLane(g, lo, hi, M, y0, y1)
  lo, hi = { lo[1], math.max(lo[2], y0), lo[3] }, { hi[1], math.min(hi[2], y1), hi[3] }
  if not M then
    markTouched(g, lo, hi, NONE)
    return 0
  end
  local occ, sx, R, z0, z1 = g.occ, g.sx, g.R, math.max(0, lo[3]), math.min(g.sz - 1, hi[3])
  for x = math.max(0, lo[1]), math.min(sx - 1, hi[1]) do
    for y = math.max(0, lo[2]), hi[2] do
      local k = key(g, x, y, z0)
      for _ = z0, z1 do
        if not occ[k] then occ[k] = M end
        k = k + sx
      end
    end
  end
  return claimCells(g, { R * lo[1], R * lo[2], R * lo[3] }, { R * hi[1] + R - 1, R * hi[2] + R - 1, R * hi[3] + R - 1 }, M)
end

-- The standing zones (g.lanes) reach the floors g.laneTop at first: higher as the layout rises, the search looks at no floor three
-- modules over its top.
local function raiseLanes(g)
  local top = math.max(g.top, g.free) + 4 * g.tallest + 4
  if not g.lanes or top <= g.laneTop then return end
  top = top + 2 * g.tallest
  for _, L in ipairs(g.lanes) do claimLane(g, L.lo, L.hi, L.M, g.laneTop + 1, top) end
  g.laneTop = top
end

-- the units since the last yield, of every layout and room check together: small ones in a row share a frame's budget
local sliceWork = 0

---@async
local function work(g, n, tag)
  sliceWork = sliceWork + n
  g.workBy[tag] = (g.workBy[tag] or 0) + n
  if sliceWork > grid.budget then
    sliceWork = 0
    g.frames = (g.frames or 0) + 1
    -- the slice's units per caller, matched to the frame's length logged by grid.Step
    local parts = {}
    for t, u in pairs(g.workBy) do
      parts[#parts + 1] = t .. "=" .. u
      g.workTotal[t] = (g.workTotal[t] or 0) + u
    end
    sab.Trace("grid: slice in frame %d: %s", grid.stepN or 0, table.concat(parts, " "))
    g.workBy = {}
    yield()
  end
end

-- profiling: with grid.phases set (and the budget fixed huge from eval) every phase starts in a frame of its own,
-- so the frame's length logged by grid.Step is the phase's cost; the idle frame before it is the floor to subtract
---@async
local function phase(name)
  if not grid.phases then return end
  yield()
  sab.Trace("grid: phase idle in frame %d", grid.stepN or 0)
  yield()
  sab.Trace("grid: phase %s in frame %d", name, grid.stepN or 0)
end

-- A macro's pose lists on the current lattice, kept for the session (game data only). A g with a budget charges
-- the build to it.
local poseCache = { lattice = nil, lists = {} }
---@async
local function poses(g, macro, dedupe, wraps, boxOnly)
  local u, a = g.u, g.a
  local lattice = string.format("%.3f %.3f %.3f %.3f %.3f %.3f %d", u[1], u[2], u[3], a[1], a[2], a[3], g.R or 1)
  if poseCache.lattice ~= lattice then poseCache.lattice, poseCache.lists = lattice, {} end
  local k = macro .. (dedupe and "|d" or "|") .. (wraps and "w" or "") .. (boxOnly and "b" or "")
  local list = poseCache.lists[k]
  if not list then
    ---@async
    local function charge(n) work(g, n, "poses") end
    list = buildPoses(g, macro, dedupe, wraps, nil, boxOnly, g.workBy and charge)
    if sab.macroConns[macro] and sab.sizes[macro] then poseCache.lists[k] = list end
  end
  return list
end

-- The bill position a parent stands at: a module's, or that of what a cross chain hangs on; emit places a
-- module after its parent, so a module takes no parent later in the bill.
local function parentSeq(parent)
  if parent.kind == "cross" then return parent.cross.seq or 0 end
  if parent.kind == "port" then return parent.module.seq or 0 end
  return 0
end

local function addCross(g, node, parent)
  local k = key(g, node[1], node[2], node[3])
  local X = { node = node, key = k, slot = k, arms = {}, parent = parent, modules = 0, seq = parentSeq(parent) }
  g.crosses[k], g.crossN = X, g.crossN + 1
  g.occ[k] = X
  for di = 0, 6 do stale(g, node, di) end
  local R = g.R
  for x = R * node[1], R * node[1] + R - 1 do
    for y = R * node[2], R * node[2] + R - 1 do
      for z = R * node[3], R * node[3] + R - 1 do g.focc[fkey(g, x, y, z)] = X end
    end
  end
  for s = 1, 2 do markDirty(g, s, R * node[1], R * node[2], R * node[3], R * node[2] + R - 1, R * node[1] + R - 1, R * node[3] + R - 1) end
  if node[2] > g.top then g.top = node[2] end
  return X
end

-- The crosses in one order as long as none joins them.
local function crossList(g)
  if g.listN ~= g.crossN then
    local list = {}
    for _, X in pairs(g.crosses) do list[#list + 1] = X end
    g.list, g.listN = list, g.crossN
  end
  return g.list
end

-- The free cells a new cross may take, by their steps to the tree: a flood from the free arms and ports of items up to seq on the
-- floors ylo..yhi, a step deeper on demand (deepen). F.k, x, y, z: the cells in turn, those d steps away from F.first[d] up to before
-- F.first[d + 1]; F.from: the step to a cell from the one before, F.on: the cross or the port it hangs on, false past the first.
-- One g has one flood, the next takes its tables.
---@async
local function flood(g, ylo, yhi, seq)
  local F = g.flood
  if not F then
    F = { k = {}, x = {}, y = {}, z = {}, from = {}, on = {}, seen = {}, stamp = 0 }
    g.flood = F
  end
  F.stamp, F.first, F.reach, F.lo, F.hi = F.stamp + 1, { 1 }, 1, math.max(0, ylo), math.min(yhi, g.lid - 1)
  local ks, xs, ys, zs, from, on, seen, stamp = F.k, F.x, F.y, F.z, F.from, F.on, F.seen, F.stamp
  local cells, list, lo, hi, sx, sz, n, sources = g.cells, crossList(g), F.lo, F.hi, g.sx, g.sz, 0, 0
  local occ, touched = g.occ, g.touched
  for i = 1, #list do
    local X = list[i]
    local at = X.node
    if not X.shut and at[2] >= lo - 1 and at[2] <= hi + 1 and (X.seq or 0) <= seq then
      local arms, shut = X.arms, true
      for di = 1, 6 do
        if not arms[di] then
          local d = DIRS[di]
          local x, y, z = at[1] + d[1], at[2] + d[2], at[3] + d[3]
          if x >= 0 and x < sx and z >= 0 and z < sz and y >= 0 then
            local k = (y * sz + z) * sx + x
            local c = cells[k] or cellOf(g, x, y, z, k)
            shut = shut and c == -1 and (occ[k] or touched[k])
            if (c == 0 or c == OPPOSITE[di]) and y >= lo and y <= hi and seen[k] ~= stamp then
              n = n + 1
              seen[k], from[k], on[k], ks[n], xs[n], ys[n], zs[n] = stamp, di, X, k, x, y, z
            end
          end
        end
      end
      -- no cell beside a free arm is ever free again
      X.shut, sources = shut and true or false, sources + 6
    end
  end
  for _, M in ipairs(g.modules) do
    if (M.seq or 0) <= seq then
      for _, pt in ipairs(M.ports) do
        local x, y, z = pt.node[1], pt.node[2], pt.node[3]
        if not pt.used and y >= lo and y <= hi then
          local k = (y * sz + z) * sx + x
          local c = cells[k] or cellOf(g, x, y, z, k)
          sources = sources + 1
          if (c == 0 or c == OPPOSITE[pt.di]) and seen[k] ~= stamp then
            pt.module, n = M, n + 1
            seen[k], from[k], on[k], ks[n], xs[n], ys[n], zs[n] = stamp, pt.di, pt, k, x, y, z
          end
        end
      end
    end
  end
  F.first[2] = n + 1
  work(g, math.floor(sources / 4) + 4, "distances")
  return F
end

---@async
local function deepen(g, F, reach)
  local ks, xs, ys, zs, from, on, seen, stamp, first = F.k, F.x, F.y, F.z, F.from, F.on, F.seen, F.stamp, F.first
  local cells, lo, hi, sx, sz = g.cells, F.lo, F.hi, g.sx, g.sz
  while F.reach < reach and first[F.reach] < first[F.reach + 1] do
    local head, last = first[F.reach], first[F.reach + 1] - 1
    local n = last
    for i = head, last do
      local px, py, pz = xs[i], ys[i], zs[i]
      for di = 1, 6 do
        local d = DIRS[di]
        local x, y, z = px + d[1], py + d[2], pz + d[3]
        if y >= lo and y <= hi and x >= 0 and x < sx and z >= 0 and z < sz then
          local k = (y * sz + z) * sx + x
          if seen[k] ~= stamp then
            local c = cells[k] or cellOf(g, x, y, z, k)
            if c == 0 or c == OPPOSITE[di] then
              n = n + 1
              seen[k], from[k], on[k], ks[n], xs[n], ys[n], zs[n] = stamp, di, false, k, x, y, z
            end
          end
        end
      end
    end
    F.reach = F.reach + 1
    first[F.reach + 1] = n + 1
    work(g, math.floor(3 * (last - head + 1) / 2), "distances")
  end
end

-- The steps to the tree from every free cell of the floors ylo..yhi, by its key, and the flood they are from.
---@async
local function distances(g, ylo, yhi, seq)
  local F, dist = flood(g, ylo, yhi, seq), {}
  deepen(g, F, g.maxPath)
  for d = 1, F.reach do
    for i = F.first[d], F.first[d + 1] - 1 do dist[F.k[i]] = d end
  end
  work(g, 2 * F.first[F.reach + 1], "distances")
  return dist, F
end

-- The cells of a new path of flood F from node back to the tree, nearest the node first.
local function pathOf(g, F, node)
  local cells, n = {}, node
  while true do
    local k = key(g, n[1], n[2], n[3])
    local di, on = F.from[k], F.on[k]
    local d = DIRS[di]
    cells[#cells + 1] = { n, on and on.arms and { kind = "cross", cross = on, di = di } or on and { kind = "port", module = on.module, port = on }
    or { kind = "new", node = { n[1] - d[1], n[2] - d[2], n[3] - d[3] }, di = di } }
    if on then return cells end
    n = cells[#cells][2].node
  end
end

-- Running sums of occupancy cells per floor, so a box of them is counted in four lookups a floor. A floor's sum
-- covers the cells below its index on both axes, so after a commit only the floors it touched are rebuilt, from
-- their own lowest changed cell (g.dirty) on: counted anew over the changed cells, past them the same is added to
-- a row or a column. A floor without a table is empty.
---@async
local function rebuildSums(g)
  raiseLanes(g)
  local w, h = g.fx + 1, g.R * (g.top + g.tallest + 2)
  local fx, fz = g.fx, g.fz
  if not g.sums then
    g.sums, g.csums, g.lsums, g.dirty, g.highSums = {}, {}, {}, {}, { {}, {}, {} }
    local plane, floor = fx * fz, math.floor
    for s, t in ipairs({ { g.focc }, { g.focc, "arms" }, { g.lean } }) do
      local D, field = {}, t[2]
      g.dirty[s] = D
      for k, o in pairs(t[1]) do
        if not field or o[field] then
          local y = floor(k / plane)
          local z = floor((k - y * plane) / fx)
          local x, c = k - y * plane - z * fx, D[y]
          if not c then
            D[y] = { x, z, x, z }
          else
            if x < c[1] then c[1] = x end
            if z < c[2] then c[2] = z end
            if x > c[3] then c[3] = x end
            if z > c[4] then c[4] = z end
          end
        end
      end
    end
  end
  local cells, past, gain = 0, 0, {}
  -- T over the cells where src holds a value (with field, only one that has it)
  local sums = { { g.sums, g.focc }, { g.csums, g.focc, "arms" }, { g.lsums, g.lean } }
  for s, t in ipairs(sums) do
    local T, src, field = t[1], t[2], t[3]
    -- a floor no box is asked for yet (boxSum) is counted when the layout comes near it
    local high, near = g.highSums[s], {}
    for y, c in pairs(g.dirty[s] or NONE) do
      local before = high[y]
      if before then c = { math.min(c[1], before[1]), math.min(c[2], before[2]), math.max(c[3], before[3]), math.max(c[4], before[4]) } end
      if y >= h then high[y] = c else near[y], high[y] = c, nil end
    end
    for y = g.sumH or 0, h - 1 do
      if high[y] then near[y], high[y] = high[y], nil end
    end
    for y, c in pairs(near) do
      local P, i0, k0, i1, k1, row = T[y], c[1] + 1, c[2] + 1, c[3] + 1, c[4] + 1, nil
      cells, past = cells + (k1 - k0 + 1) * (i1 - i0 + 1), past + (P and (fz - k0 + 1) * (fx - i0 + 1) or w * (fz + 1))
      if not P then
        -- nothing before the rectangle, its own sums past it
        P = {}
        for i = 0, k0 * w - 1 do P[i] = 0 end
        for k = k0, k1 do
          local at, line = k * w, (y * fz + k - 1) * fx - 1
          row = 0
          for i = at, at + i0 - 1 do P[i] = 0 end
          for i = i0, i1 do
            local o = src[line + i]
            if o and (not field or o[field]) then row = row + 1 end
            P[at + i] = P[at + i - w] + row
          end
          row = P[at + i1]
          for i = at + i1 + 1, at + fx do P[i] = row end
        end
        for i = (k1 + 1) * w, (fz + 1) * w - 1 do P[i] = P[i - w] end
        T[y] = P
      else
        local more = 0
        for k = k0, k1 do
          local at, line = k * w, (y * fz + k - 1) * fx - 1
          local up = at - w
          local left = P[at + i0 - 1] - P[up + i0 - 1]
          row = 0
          for i = i0, i1 do
            local o = src[line + i]
            if o and (not field or o[field]) then row = row + 1 end
            local v = P[up + i] + left + row
            more = v - P[at + i]
            gain[i], P[at + i] = more, v
          end
          for i = at + i1 + 1, more ~= 0 and at + fx or 0 do P[i] = P[i] + more end
        end
        -- the rows past the rectangle gain what its last one did
        local any = false
        for i = i0, i1 do any = any or gain[i] ~= 0 end
        for k = k1 + 1, any and fz or 0 do
          local at = k * w
          for i = i0, i1 do P[at + i] = P[at + i] + gain[i] end
          for i = at + i1 + 1, at + fx do P[i] = P[i] + more end
        end
      end
    end
  end
  g.sumH, g.dirty = h, {}
  work(g, math.floor(cells / 3 + past / 30), "sums")
end

-- Occupied occupancy cells in the box x0..x1, y0..y1, z0..z1 (inside the footprint, y0 >= 0); sums: g.csums
-- counts cross cells only (R^3 per cross), g.lsums cells a module box leans into.
local function boxSum(g, x0, x1, y0, y1, z0, z1, sums)
  if y1 >= g.sumH then y1 = g.sumH - 1 end
  local S, w = sums or g.sums, g.fx + 1
  local i1, k1 = x1 + 1, z1 + 1
  local a, b, c, d = k1 * w + i1, k1 * w + x0, z0 * w + i1, z0 * w + x0
  local n = 0
  for y = y0, y1 do
    local P = S[y]
    if P then n = n + P[a] - P[b] - P[c] + P[d] end
  end
  return n
end

local function inBox(x, y, z, x0, x1, y0, y1, z0, z1)
  return x >= x0 and x <= x1 and y >= y0 and y <= y1 and z >= z0 and z <= z1
end

-- Module M (not on) has a box that overlaps x0..x1, y0..y1, z0..z1 in grid metres.
local function meets(M, on, x0, x1, y0, y1, z0, z1)
  local b = M and M ~= on and M.box
  return b and x0 < b.max[1] and x1 > b.min[1] and y0 < b.max[2] and y1 > b.min[2] and z0 < b.max[3] and z1 > b.min[3]
end

-- Whether box b, moved by x, y, z, reaches more than m out of the block, under floor 0 or past a side: no cell records it there.
local function leansOut(g, b, x, y, z, m)
  local F = g.dock.F
  return b.min[2] + y + m < F.min[2] or b.min[1] + x + m < F.min[1] or b.min[3] + z + m < F.min[3] or b.max[1] + x - m > F.max[1] or b.max[3] + z - m > F.max[3]
end

-- Whether a box in grid metres meets a cross of the dock row or a dock (on aside).
local function meetsRow(g, on, x0, x1, y0, y1, z0, z1)
  for _, list in ipairs({ g.dock.boxes, g.dock.bodies }) do
    for _, b in ipairs(list) do
      if b ~= (on and on.box) and x0 < b.max[1] and x1 > b.min[1] and y0 < b.max[2] and y1 > b.min[2] and z0 < b.max[3] and z1 > b.min[3] then return true end
    end
  end
  return false
end

local function crossAt(g, x, y, z)
  return x >= 0 and x < g.sx and z >= 0 and z < g.sz and y >= 0 and g.crosses[key(g, x, y, z)] ~= nil
end

-- floors up to g.free (a seed block's top) cost nothing: an upgrade fills the block's height before rising
local function topCost(g, y)
  return y > g.free and (y - g.free) * W_TOP or 0
end

-- y0: the box bottom in occupancy cells
local function levelCost(g, y0)
  return math.floor(y0 / g.R) * W_LEVEL
end

-- counts why a pose was refused, for the no-place line
local function refuse(g, why)
  local W = g.why
  if W then W[why] = (W[why] or 0) + 1 end
  g.whyTotal[why], g.refusal = (g.whyTotal[why] or 0) + 1, why
  return nil
end

-- The key of a place in grid metres, to 2 m; the offset keeps round coordinates off the edges.
local function spotKey(x, y, z)
  return ((math.floor(x / 2 + 0.29) + 65536) * 131072 + math.floor(y / 2 + 0.29) + 65536) * 131072 + math.floor(z / 2 + 0.29) + 65536
end

-- g.spots: per place the modules and docks with a connection there that carries nothing the lattice knows of.
local function addSpot(g, k, M)
  local L = g.spots[k]
  if L then L[#L + 1] = M else g.spots[k] = { M } end
end

-- Whether a pose at node stands in its partner, on or (nil) its own cross: the editor takes such a body from the snap partner alone.
local function standsIn(g, node, pose, on)
  if not on then return pose.into end
  local b, x, y, z, m = pose.box, node[1] * g.u[1], node[2] * g.u[2], node[3] * g.u[3], 2 * LEAN
  return meets(on, nil, b.min[1] + x + m, b.max[1] + x - m, b.min[2] + y + m, b.max[2] + y - m, b.min[3] + z + m, b.max[3] + z - m)
end

-- A pose's cells are a box: free test and contacts (occupied or off-grid neighbours) from the running sums. The score, its part
-- without the new crosses and the distance to the centre, that distance; nil and whether that stays so: a layout only gains bodies.
-- apart: the pose's own cells are free, the path is the caller's to test.
---@async
local function evaluate(g, node, pose, cost, path, on, apart)
  work(g, apart and 15 or 10, "evaluate")
  local R = g.R
  local x0, x1 = R * node[1] + pose.lo[1], R * node[1] + pose.hi[1]
  local y0, y1 = R * node[2] + pose.lo[2], R * node[2] + pose.hi[2]
  local z0, z1 = R * node[3] + pose.lo[3], R * node[3] + pose.hi[3]
  local nx, nz = g.fx, g.fz
  if x0 < 0 or z0 < 0 or y0 < 0 or x1 >= nx or z1 >= nz then return refuse(g, "off the block") end
  if y1 >= R * g.lid then return refuse(g, "over the lid") end
  local taken = apart and 0 or boxSum(g, x0, x1, y0, y1, z0, z1)
  if pose.wrap and taken > 0 then
    -- the cross it wraps holds its own cells
    local b = { R * node[1], R * node[2], R * node[3] }
    taken = taken - boxSum(g, math.max(x0, b[1]), math.min(x1, b[1] + R - 1), math.max(y0, b[2]), math.min(y1, b[2] + R - 1),
      math.max(z0, b[3]), math.min(z1, b[3] + R - 1), g.csums)
  end
  if taken > 0 then return refuse(g, "cells taken") end
  -- cross cells the box enters (tx, in cross cells), occupancy cells it leans into (lx)
  local tx0, tx1 = node[1] + pose.tlo[1], node[1] + pose.thi[1]
  local ty0, ty1 = node[2] + pose.tlo[2], node[2] + pose.thi[2]
  local tz0, tz1 = node[3] + pose.tlo[3], node[3] + pose.thi[3]
  local crosses = boxSum(g, math.max(0, R * tx0), math.min(nx - 1, R * tx1 + R - 1), math.max(0, R * ty0), R * ty1 + R - 1,
    math.max(0, R * tz0), math.min(nz - 1, R * tz1 + R - 1), g.csums) / (R * R * R)
  local lx0, lx1 = math.max(0, R * node[1] + pose.ftlo[1]), math.min(nx - 1, R * node[1] + pose.fthi[1])
  local ly0, ly1 = math.max(0, R * node[2] + pose.ftlo[2]), R * node[2] + pose.fthi[2]
  local lz0, lz1 = math.max(0, R * node[3] + pose.ftlo[3]), math.min(nz - 1, R * node[3] + pose.fthi[3])
  -- modules in or leaning into the cells the box leans into, and modules leaning into its own cells: the boxes
  -- themselves must not meet, the module it hangs on aside
  local leaning = boxSum(g, lx0, lx1, ly0, ly1, lz0, lz1) > boxSum(g, lx0, lx1, ly0, ly1, lz0, lz1, g.csums)
  local ownLean = boxSum(g, x0, x1, y0, y1, z0, z1, g.lsums)
  local leaned = ownLean > 0
  local shared = boxSum(g, lx0, lx1, ly0, ly1, lz0, lz1, g.lsums) > ownLean
  if leaning or leaned or shared then
    local b, u, m = pose.box, g.u, 2 * LEAN
    local bx0, bx1 = b.min[1] + node[1] * u[1] + m, b.max[1] + node[1] * u[1] - m
    local by0, by1 = b.min[2] + node[2] * u[2] + m, b.max[2] + node[2] * u[2] - m
    local bz0, bz1 = b.min[3] + node[3] * u[3] + m, b.max[3] + node[3] * u[3] - m
    if leaning or shared then
      for x = lx0, lx1 do
        for y = ly0, math.min(ly1, g.sumH - 1) do
          for z = lz0, lz1 do
            if x < x0 or x > x1 or y < y0 or y > y1 or z < z0 or z > z1 then
              local k = fkey(g, x, y, z)
              if leaning and meets(g.focc[k], on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet"), true end
              for _, M in ipairs(shared and g.lean[k] or NONE) do
                if meets(M, on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet"), true end
              end
            end
          end
        end
      end
    end
    if leaned then
      for x = x0, x1 do
        for y = y0, math.min(y1, g.sumH - 1) do
          for z = z0, z1 do
            local L = g.lean[fkey(g, x, y, z)]
            if L then
              for _, M in ipairs(L) do
                if meets(M, on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet"), true end
              end
            end
          end
        end
      end
    end
  end
  if crosses > 0 then
    -- the attach cross is the module's to touch
    if crossAt(g, node[1], node[2], node[3]) and inBox(node[1], node[2], node[3], tx0, tx1, ty0, ty1, tz0, tz1) then
      crosses = crosses - 1
    end
    if crosses > 0 then return refuse(g, "a cross in the box"), true end
  end
  -- a cross or another free connection on one of its other connections closes a loop the editor refuses in
  -- some rolls
  for _, pt in ipairs(pose.ports) do
    local px, py, pz, d = node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3], DIRS[pt.di]
    if crossAt(g, px, py, pz) or faceTaken(g, px - d[1], py - d[2], pz - d[3], pt.di) then
      return refuse(g, "a port faces a cross or a free connection")
    end
    for i = 2, #(path or {}) do
      local n = path[i][1]
      if n[1] == node[1] + pt.node[1] and n[2] == node[2] + pt.node[2] and n[3] == node[3] + pt.node[3] then return refuse(g, "a port on the path") end
    end
  end
  -- path[1] is the new cross it hangs on
  for i = 2, #(path or NONE) do
    local n = path[i][1]
    if inBox(n[1], n[2], n[3], tx0, tx1, ty0, ty1, tz0, tz1) then return refuse(g, "the path in the box") end
  end
  -- an upgrade's approach zones block only the cells they enter: the box itself keeps clear of them
  local zones = g.zones
  if zones then
    local b, u, m = pose.box, g.u, ZONE_MARGIN
    local bx0, bx1 = b.min[1] + node[1] * u[1] - m, b.max[1] + node[1] * u[1] + m
    local by0, by1 = b.min[2] + node[2] * u[2] - m, b.max[2] + node[2] * u[2] + m
    local bz0, bz1 = b.min[3] + node[3] * u[3] - m, b.max[3] + node[3] * u[3] + m
    for _, Z in ipairs(zones) do
      if bx0 < Z.max[1] and bx1 > Z.min[1] and by0 < Z.max[2] and by1 > Z.min[2] and bz0 < Z.max[3] and bz1 > Z.min[3] then
        g.laneRefused = g.laneRefused + 1
        return refuse(g, "an approach zone"), true
      end
    end
  end
  -- a body standing in its partner: no other module's connection at one of its own, the editor may take that one for the snap partner. Both
  -- ways: of two such the bill may build the one placed later first
  if pose.odd[1] then
    local inside = standsIn(g, node, pose, on)
    for _, q in ipairs((inside or g.inside) and pose.odd or NONE) do
      for _, M in ipairs(g.spots[spotKey(node[1] * g.u[1] + q[1], node[2] * g.u[2] + q[2], node[3] * g.u[3] + q[3])] or NONE) do
        if M ~= on and (inside or M.inside) then return refuse(g, "a second snap partner"), true end
      end
    end
  end
  -- a box may reach EPS out of the block: clear of the row's crosses and of the docks there by the box
  if grid.rowLean then
    local b, x, y, z, m = pose.box, node[1] * g.u[1], node[2] * g.u[2], node[3] * g.u[3], 2 * LEAN
    if leansOut(g, b, x, y, z, m) and meetsRow(g, on, b.min[1] + x + m, b.max[1] + x - m, b.min[2] + y + m, b.max[2] + y - m, b.min[3] + z + m, b.max[3] + z - m) then
      return refuse(g, "boxes meet"), true
    end
  end
  local sx, sy, sz = x1 - x0 + 1, y1 - y0 + 1, z1 - z0 + 1
  local contacts = boxSum(g, x0, x1, y1 + 1, y1 + 1, z0, z1)
  contacts = contacts + (x0 == 0 and sy * sz or boxSum(g, x0 - 1, x0 - 1, y0, y1, z0, z1))
  contacts = contacts + (x1 == nx - 1 and sy * sz or boxSum(g, x1 + 1, x1 + 1, y0, y1, z0, z1))
  contacts = contacts + (z0 == 0 and sx * sy or boxSum(g, x0, x1, y0, y1, z0 - 1, z0 - 1))
  contacts = contacts + (z1 == nz - 1 and sx * sy or boxSum(g, x0, x1, y0, y1, z1 + 1, z1 + 1))
  contacts = contacts + (y0 == 0 and sx * sz or boxSum(g, x0, x1, y0 - 1, y0 - 1, z0, z1))
  -- in cross cell units, as at R = 1
  local cx, cz = (x0 + x1 - nx + 1) / (2 * R), (z0 + z1 - nz + 1) / (2 * R)
  local level, contact, off = levelCost(g, y0) + topCost(g, y1 / R), contacts / (R * R) * W_CONTACT, math.sqrt(cx * cx + cz * cz) * W_CENTRE
  return level + cost * W_COST - contact + off, level - contact, off
end

-- A path (pathOf) joins the tree from the tree outward, each new cross on its parent; the last cross. bare: like the spine's,
-- out of the plot while nothing hangs on them.
local function layPath(g, path, bare)
  local X
  for i = #path, 1, -1 do
    local n, ref = path[i][1], path[i][2]
    local parent
    if ref.kind == "cross" then
      takeArm(g, ref.cross, ref.di)
      parent = { kind = "cross", cross = ref.cross, di = ref.di }
    elseif ref.kind == "port" then
      takePort(g, ref.port)
      parent = { kind = "port", module = ref.module, port = ref.port }
    else
      local P = g.crosses[key(g, ref.node[1], ref.node[2], ref.node[3])]
      takeArm(g, P, ref.di)
      parent = { kind = "cross", cross = P, di = ref.di }
    end
    X = addCross(g, n, parent)
    if parent.kind == "cross" then takeArm(g, X, OPPOSITE[parent.di]) end
    X.spine = bare
  end
  g.newCrosses = g.newCrosses + #path
  -- the path and what it hangs on
  local last = path[#path][2]
  local at = (last.cross or last.port).node
  local lo, hi = { at[1], at[2], at[3] }, { at[1], at[2], at[3] }
  for _, step in ipairs(path) do
    for i = 1, 3 do lo[i], hi[i] = math.min(lo[i], step[1][i]), math.max(hi[i], step[1][i]) end
  end
  changed(g, lo, hi)
  return X
end

---@async
local function commit(g, rec, best)
  local node, pose, R = best.node, best.pose, g.R
  g.commits = g.commits + 1
  cellsOf(pose, R)
  local f = { R * node[1], R * node[2], R * node[3] }
  for _, off in ipairs(pose.cells) do
    g.focc[fkey(g, f[1] + off[1], f[2] + off[2], f[3] + off[3])] = rec
  end
  markDirty(g, 1, f[1] + pose.lo[1], f[2] + pose.lo[2], f[3] + pose.lo[3], f[2] + pose.hi[2], f[1] + pose.hi[1], f[3] + pose.hi[3])
  for _, off in ipairs(pose.ccells) do
    local x, y, z = node[1] + off[1], node[2] + off[2], node[3] + off[3]
    local k = key(g, x, y, z)
    g.occ[k], g.cells[k] = g.occ[k] or rec, -1
    if y > g.top then g.top = y end
  end
  local own = {}
  for _, pt in ipairs(pose.ports) do
    local x, y, z = node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3]
    if free(g, x, y, z) then own[key(g, x, y, z)] = true end
  end
  local t0 = { node[1] + pose.tlo[1], node[2] + pose.tlo[2], node[3] + pose.tlo[3] }
  local t1 = { node[1] + pose.thi[1], node[2] + pose.thi[2], node[3] + pose.thi[3] }
  markTouched(g, t0, t1, own)
  rec.own, rec.t0, rec.t1 = own, t0, t1
  markLean(g, { f[1] + pose.ftlo[1], f[2] + pose.ftlo[2], f[3] + pose.ftlo[3] }, { f[1] + pose.fthi[1], f[2] + pose.fthi[2], f[3] + pose.fthi[3] },
    { f[1] + pose.lo[1], f[2] + pose.lo[2], f[3] + pose.lo[3] }, { f[1] + pose.hi[1], f[2] + pose.hi[2], f[3] + pose.hi[3] }, rec)
  if pose.wrap then
    -- the wrapped cross's cells it enters: another body wrapping that cross meets it box to box
    local none = { math.huge, math.huge, math.huge }
    markLean(g, { f[1] + math.max(0, pose.lo[1]), f[2] + math.max(0, pose.lo[2]), f[3] + math.max(0, pose.lo[3]) },
      { f[1] + math.min(R - 1, pose.hi[1]), f[2] + math.min(R - 1, pose.hi[2]), f[3] + math.min(R - 1, pose.hi[3]) }, none, none, rec)
  end
  local attach
  if best.kind == "port" then
    takePort(g, best.port)
    attach = { kind = "port", module = best.module, port = best.port }
  else
    local X = best.cross
    if best.kind == "root" then
      X = addCross(g, node, { kind = "root" })
      g.root = X
    elseif best.kind == "new" then
      X = layPath(g, best.path)
    end
    takeArm(g, X, best.di)
    X.modules = X.modules + 1
    attach = { kind = "cross", cross = X, di = best.di }
  end
  rec.attach, rec.pose, rec.node = attach, pose, node
  if pose.reach then
    local lo, hi, d = pose.reach[1], pose.reach[2], DIRS[pose.di]
    changed(g, { node[1] + math.min(lo[1], d[1]), node[2] + math.min(lo[2], d[2]), node[3] + math.min(lo[3], d[3]) },
      { node[1] + math.max(hi[1], d[1]), node[2] + math.max(hi[2], d[2]), node[3] + math.max(hi[3], d[3]) })
  end
  rec.seq = math.max(rec.item.seq or 0, parentSeq(attach))
  local u = g.u
  rec.box = { min = { pose.box.min[1] + node[1] * u[1], pose.box.min[2] + node[2] * u[2], pose.box.min[3] + node[3] * u[3] },
    max = { pose.box.max[1] + node[1] * u[1], pose.box.max[2] + node[2] * u[2], pose.box.max[3] + node[3] * u[3] } }
  -- reaching out of the block: the dock stage tests it as a body, as a standing one (frame)
  if grid.rowLean and leansOut(g, rec.box, 0, 0, 0, 2 * LEAN) then g.dock.bodies[#g.dock.bodies + 1] = rec.box end
  -- ports out of the footprint are kept apart: docks hang there after the pack
  rec.ports, rec.outPorts = {}, {}
  for _, pt in ipairs(pose.ports) do
    local n = { node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3] }
    local inside = n[1] >= 0 and n[1] < g.sx and n[3] >= 0 and n[3] < g.sz and n[2] >= 0
    local list = inside and rec.ports or rec.outPorts
    local port = best.ports and best.ports[pt.name] or { name = pt.name, node = n, di = pt.di }
    list[#list + 1] = port
    if inside then
      local k = key(g, n[1], n[2], n[3])
      g.portAt[k] = g.portAt[k] or {}
      table.insert(g.portAt[k], port)
      stale(g, n, 0)
      stale(g, n, OPPOSITE[pt.di])
    end
  end
  rec.inside = standsIn(g, node, pose, attach.kind == "port" and attach.module or nil) or nil
  g.inside = g.inside or rec.inside
  for _, q in ipairs(pose.odd) do addSpot(g, spotKey(node[1] * u[1] + q[1], node[2] * u[2] + q[2], node[3] * u[3] + q[3]), rec) end
  g.modules[#g.modules + 1] = rec
  phase("sums")
  rebuildSums(g)
end

-- Whether the arm or port the last climb of keepsAccess began at still leads straight up, the column clear of the placement.
---@async
local function climbsAgain(g, best, seq)
  local W = g.climb
  local X, pt = W and W[5], W and W[6]
  if not W or X and X.arms[OPPOSITE[W[4]]] or pt and pt.used or seq and ((X or W[7]).seq or 0) > seq then return false end
  local x, y, z, back, top = W[1], W[2], W[3], W[4], g.top
  local pose, n = best.pose, best.node
  if pose.reach then
    local lo, hi = pose.reach[1], pose.reach[2]
    if x >= n[1] + lo[1] - 1 and x <= n[1] + hi[1] + 1 and z >= n[3] + lo[3] - 1 and z <= n[3] + hi[3] + 1 then return false end
    top = math.max(top, n[2] + hi[2])
  elseif pose.count then
    return false
  end
  for _, step in ipairs(best.path or NONE) do
    local p = step[1]
    if math.abs(p[1] - x) <= 1 and math.abs(p[3] - z) <= 1 then return false end
    top = math.max(top, p[2])
  end
  if best.kind == "root" and math.abs(n[1] - x) <= 1 and math.abs(n[3] - z) <= 1 then return false end
  work(g, 4 * (top - y + 2), "access")
  for h = y, top + 1 do
    local c = cellOf(g, x, h, z, key(g, x, h, z))
    if c ~= 0 and c ~= back then return false end
    back = 4
  end
  g.climbs = g.climbs + 1
  return true
end

-- After this placement, can the tree still reach the free space above everything? A placement that closes
-- the last way up leaves every later module without a place. seq: only the tree an item at that bill position may hang on.
---@async
local function keepsAccess(g, best, seq)
  if climbsAgain(g, best, seq) then return true end
  local node, pose = best.node, best.pose
  local taken, top, nx, nz = {}, g.top, g.sx, g.sz
  local crossNodes = {}
  local function take(x, y, z)
    taken[key(g, x, y, z)] = true
    if y > top then top = y end
  end
  -- the free arms of the crosses the placement adds, by cell
  local armsFree = {}
  local function newCross(n, used)
    local arms = {}
    for di = 1, 6 do arms[di] = not used[di] end
    armsFree[key(g, n[1], n[2], n[3])] = arms
  end
  if pose.count then cellsOf(pose, g.R) end
  for _, off in ipairs(pose.ccells) do take(node[1] + off[1], node[2] + off[2], node[3] + off[3]) end
  if best.kind == "root" then
    take(node[1], node[2], node[3])
    crossNodes[1] = node
    newCross(node, { [best.di] = true })
  elseif best.kind == "new" then
    local path = best.path
    for i, step in ipairs(path) do
      take(step[1][1], step[1][2], step[1][3])
      crossNodes[#crossNodes + 1] = step[1]
      local ref, used = step[2], {}
      used[OPPOSITE[ref.kind == "port" and ref.port.di or ref.di]] = true
      used[i > 1 and path[i - 1][2].di or best.di] = true
      newCross(step[1], used)
    end
  end
  local ownPorts = {}
  for _, pt in ipairs(pose.ports) do
    ownPorts[#ownPorts + 1] = { node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3], pt.di }
  end
  -- faceTaken as it reads once the placement is committed
  local function faceBlocked(x, y, z, di)
    if faceTaken(g, x, y, z, di) then return true end
    local d = DIRS[di]
    local mx, my, mz = x + d[1], y + d[2], z + d[3]
    if mx >= 0 and mx < nx and mz >= 0 and mz < nz and my >= 0 then
      local A = armsFree[key(g, mx, my, mz)]
      if A and A[OPPOSITE[di]] then return true end
    end
    for _, p in ipairs(ownPorts) do
      if (p[4] == di and p[1] == mx and p[2] == my and p[3] == mz) or (p[4] == OPPOSITE[di] and p[1] == x and p[2] == y and p[3] == z) then
        return true
      end
    end
    return false
  end
  -- the module's touched cells as commit marks them: no new cross may stand there either
  local own, touched = {}, {}
  for _, pt in ipairs(pose.ports) do own[key(g, node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3])] = true end
  for x = math.max(0, node[1] + pose.tlo[1]), math.min(nx - 1, node[1] + pose.thi[1]) do
    for y = math.max(0, node[2] + pose.tlo[2]), node[2] + pose.thi[2] do
      for z = math.max(0, node[3] + pose.tlo[3]), math.min(nz - 1, node[3] + pose.thi[3]) do
        local k = key(g, x, y, z)
        if not own[k] then touched[k] = true end
      end
    end
  end
  -- the way up must be one distances can grow new crosses along
  local seen, queue, head = {}, {}, 1
  -- a cell the flood may enter from back; "above" ends the search
  local function enter(x, y, z, back)
    if x < 0 or x >= nx or z < 0 or z >= nz or y < 0 then return false end
    local k = key(g, x, y, z)
    if g.occ[k] or taken[k] or seen[k] or g.touched[k] or touched[k] then return false end
    for di = 1, 6 do
      if di ~= back and faceBlocked(x, y, z, di) then return false end
    end
    return y > top and "above" or k
  end
  local function push(x, y, z, back)
    local k = enter(x, y, z, back)
    if k == "above" then return true end
    if k then
      seen[k] = true
      queue[#queue + 1] = { x, y, z }
    end
    return false
  end
  local sources = {}
  local function source(x, y, z, back, X, pt, M) sources[#sources + 1] = { x, y, z, back, X, pt, M } end
  for _, X in pairs(g.crosses) do
    local n = X.node
    for di = 1, (not seq or (X.seq or 0) <= seq) and 6 or 0 do
      local d = DIRS[di]
      if not X.arms[di] then source(n[1] + d[1], n[2] + d[2], n[3] + d[3], OPPOSITE[di], X) end
    end
  end
  for _, n in ipairs(crossNodes) do
    for di, d in ipairs(DIRS) do source(n[1] + d[1], n[2] + d[2], n[3] + d[3], OPPOSITE[di]) end
  end
  for _, M in ipairs(g.modules) do
    for _, pt in ipairs((not seq or (M.seq or 0) <= seq) and M.ports or NONE) do
      if not pt.used then source(pt.node[1], pt.node[2], pt.node[3], OPPOSITE[pt.di], nil, pt, M) end
    end
  end
  for _, pt in ipairs(pose.ports) do
    source(node[1] + pt.node[1], node[2] + pt.node[2], node[3] + pt.node[3], OPPOSITE[pt.di])
  end
  -- a straight climb from a source reaches above the top in a few cells where the flood would first wade
  -- through the whole open surface a layer at a time
  for _, s in ipairs(sources) do
    local x, y, z, back = s[1], s[2], s[3], s[4]
    while true do
      local k = enter(x, y, z, back)
      if k == "above" then
        g.climbs, g.climb = g.climbs + 1, (s[5] or s[6]) and s or g.climb
        return true
      end
      if not k then break end
      y, back = y + 1, 4
      work(g, 1, "access")
    end
  end
  for _, s in ipairs(sources) do
    if push(s[1], s[2], s[3], s[4]) then return true end
  end
  while queue[head] do
    local q = queue[head]
    head = head + 1
    for di, d in ipairs(DIRS) do
      if push(q[1] + d[1], q[2] + d[2], q[3] + d[3], OPPOSITE[di]) then return true end
    end
    work(g, 6, "access")
  end
  return false
end

-- *** the memory of the arms ***
-- What a macro finds on an arm of a node stays true until the layout changes within the reach of its poses there (g.changes): the pose
-- that scores best, or a score none is under. A pose refused for good leaves the arm's list, an arm without any is dead (false).
local byArm, place
do
  -- A pose list by arm, the lowest level and top first: per arm the reach of its poses, their most faces, the occupancy cells past the arm all of
  -- them cover (nil: they share none); over all the most faces, the least top and bottom.
  function byArm(g, list)
    local K = list.byArm
    if K and K.contact == W_CONTACT then return K end
    local R, u = g.R, g.u
    K = { contact = W_CONTACT, faces = 0, top = math.huge, lo = math.huge }
    for i, pose in ipairs(list) do
      pose.i, pose.level = i, math.floor(pose.lo[2] / R)
      -- the cross cells it touches: claimed, leaned into, its connections'
      local lo, hi = { 0, 0, 0 }, { 0, 0, 0 }
      local function take(k, a, b) lo[k], hi[k] = math.min(lo[k], a, b), math.max(hi[k], a, b) end
      for k = 1, 3 do
        take(k, math.floor(math.min(pose.lo[k], pose.ftlo[k]) / R), math.floor(math.max(pose.hi[k], pose.fthi[k]) / R))
        take(k, pose.tlo[k], pose.thi[k])
        for _, pt in ipairs(pose.ports) do take(k, pt.node[k], pt.node[k] - DIRS[pt.di][k]) end
        for _, q in ipairs(pose.odd) do take(k, math.floor(q[k] / u[k] + 0.49), math.floor(q[k] / u[k] + 0.51)) end
      end
      pose.reach = { lo, hi }
      local A = K[pose.di]
      if not A then
        A = { faces = 0, lo = { 0, 0, 0 }, hi = { 0, 0, 0 } }
        K[pose.di] = A
        A.core = { { -math.huge, -math.huge, -math.huge }, { math.huge, math.huge, math.huge } }
      end
      for k = 1, 3 do
        local d, c0, c1 = DIRS[pose.di][k], A.core[1], A.core[2]
        -- from the first cell past the arm on: a body may reach back into the cross it wraps
        c0[k], c1[k] = math.max(c0[k], d > 0 and R or pose.lo[k]), math.min(c1[k], d < 0 and -1 or pose.hi[k])
      end
      A[#A + 1] = pose
      A.faces = math.max(A.faces, pose.faces)
      for k = 1, 3 do
        -- and those its contacts are counted in
        A.lo[k] = math.min(A.lo[k], lo[k], math.floor((pose.lo[k] - 1) / R))
        A.hi[k] = math.max(A.hi[k], hi[k], math.floor((pose.hi[k] + 1) / R))
      end
      K.faces, K.top, K.lo = math.max(K.faces, pose.faces), math.min(K.top, pose.top), math.min(K.lo, pose.lo[2])
    end
    for di = 1, 6 do
      if K[di] then
        local c0, c1 = K[di].core[1], K[di].core[2]
        if c0[1] > c1[1] or c0[2] > c1[2] or c0[3] > c1[3] then K[di].core = nil end
        table.sort(K[di], function(a, b)
          if a.level ~= b.level then return a.level < b.level end
          if a.top ~= b.top then return a.top < b.top end
          return a.i < b.i
        end)
      end
    end
    list.byArm = K
    return K
  end

  -- What the level and the top of a pose cost on a node of floor y; its score is under that by its faces at most.
  local function floorCost(g, y, pose) return (y + pose.level) * W_LEVEL + topCost(g, y + pose.top) end

  -- Whether nothing changed in the reach A of an arm on node n since it was looked at.
  local function still(g, A, n, arm)
    local C = g.changes
    if arm.at < C.n then
      local x, y, z, lo, hi = n[1], n[2], n[3], A.lo, A.hi
      for i = arm.at + 1, C.n do
        local a, b = C[i][1], C[i][2]
        if a[1] <= x + hi[1] and b[1] >= x + lo[1] and a[2] <= y + hi[2] and b[2] >= y + lo[2] and a[3] <= z + hi[3] and b[3] >= z + lo[3] then return false end
      end
      arm.at = C.n
    end
    return true
  end

  -- Whether a path of new crosses keeps clear of the pose at its end and of that one's connections; path[1] is the cross it hangs on.
  local function clearOf(g, path, node, pose)
    for i = 2, #path do
      local n = path[i][1]
      local x, y, z = n[1] - node[1], n[2] - node[2], n[3] - node[3]
      if inBox(x, y, z, pose.tlo[1], pose.thi[1], pose.tlo[2], pose.thi[2], pose.tlo[3], pose.thi[3]) then return refuse(g, "the path in the box") end
      for _, pt in ipairs(pose.ports) do
        if x == pt.node[1] and y == pt.node[2] and z == pt.node[3] then return refuse(g, "a port on the path") end
      end
    end
    return true
  end

  -- The best pose of a list (sorted by byArm) on an arm of node, the first of the macro's on a tie: { pose, total, part, off } (evaluate), nil
  -- when there is none or, some left aside, none with a score up to most. Then the poses not refused for good, nil when all are, whether one was left aside
  -- for scoring over most, whether the lid kept one out. usable: some are out for this item alone.
  ---@async
  local function bestOn(g, A, list, node, cost, on, most, usable)
    local R, lid, fx, fz = g.R, g.R * g.lid, g.fx, g.fz
    local y, add, ox, oy, oz = node[2], cost * W_COST, R * node[1], R * node[2], R * node[3]
    local kept, open, lidded, best, n = list, false, false, nil, #list
    local rest = n + 1
    for i = 1, n do
      local pose = list[i]
      local base = floorCost(g, y, pose) + add
      if base - A.faces * W_CONTACT > most then
        open, rest = true, i
        break
      end
      local lo, hi, gone = pose.lo, pose.hi, false
      local x0, x1, y0, y1, z0, z1 = ox + lo[1], ox + hi[1], oy + lo[2], oy + hi[2], oz + lo[3], oz + hi[3]
      if x0 < 0 or z0 < 0 or y0 < 0 or x1 >= fx or z1 >= fz or on and pose.wrap then
        gone = true
      elseif y1 >= lid then
        lidded = true
      else
        local taken = boxSum(g, x0, x1, y0, y1, z0, z1)
        if pose.wrap and taken > 0 then
          -- the cross it wraps holds its own cells
          taken = taken - boxSum(g, math.max(x0, ox), math.min(x1, ox + R - 1), math.max(y0, oy), math.min(y1, oy + R - 1), math.max(z0, oz), math.min(z1, oz + R - 1), g.csums)
        end
        if taken > 0 then
          gone = true
        elseif base - pose.faces * W_CONTACT > most then
          open = true
        elseif not usable or usable(pose) then
          local total, part, off = evaluate(g, node, pose, cost, nil, on, true)
          if not total then
            gone = part
          elseif not best or total < best.total or total == best.total and pose.i < best.pose.i then
            best, most = { pose = pose, total = total, part = part, off = off }, math.min(most, total)
          end
        end
      end
      if gone and kept == list then
        kept = {}
        for k = 1, i - 1 do kept[k] = list[k] end
      elseif not gone and kept ~= list then
        kept[#kept + 1] = pose
      end
    end
    for k = rest, kept ~= list and n or 0 do kept[#kept + 1] = list[k] end
    -- one over the limit is the best only when none was left aside
    if best and best.total > most and open then best = nil end
    work(g, 2 * rest, "arms")
    return best, kept[1] and kept, open, lidded
  end

  -- What no pose of an arm's list on a node of floor y scores under, new crosses aside; math.huge while the lid keeps all of them out.
  local function lowOf(g, A, list, y)
    local under = g.R * (g.lid - y)
    for i = 1, #list do
      if list[i].hi[2] < under then return floorCost(g, y, list[i]) - A.faces * W_CONTACT end
    end
    return math.huge
  end

  -- The same for the whole macro of memory V by arm, the least at 0.
  local function floorLows(g, V, y)
    local F = V.floors[y]
    if not F then
      F = { [0] = math.huge }
      for di = 1, 6 do
        F[di] = V.K[di] and lowOf(g, V.K[di], V.K[di], y) or math.huge
        F[0] = math.min(F[0], F[di])
      end
      V.floors[y] = F
    end
    return F
  end

  -- Which of two cells a walk over a table of all of them meets first: the best place where the scores are the same.
  local function firstOf(a, b)
    for k in pairs({ [a] = true, [b] = true }) do return k end
  end

  -- One arm of node for the search S: S.best beaten is replaced, with tie also by the first of two equal places. slot: the key of the node;
  -- X: its cross, or M and pt: the module and its port, else the node is cost new crosses away. Returns what no score on the arm is under,
  -- those aside.
  ---@async
  local function tryArm(g, S, node, slot, di, cost, tie, X, M, pt)
    local V = S.V
    -- a port's node may be a free cell too: its own
    local arms, id = V.arms, pt or slot * 8 + di
    local arm, A = arms[id], V.K[di]
    if arm == false or not A then
      arms[id] = false
      return math.huge
    end
    local add, best, y = cost * W_COST, S.best, node[2]
    local most = best and best.score or math.huge
    if arm and arm.lid ~= g.lid then
      if arm.lidded or g.lid < arm.lid then arm.at = -1 end
      arm.lid, arm.low = g.lid, lowOf(g, A, arm.list, y)
    end
    local low = arm and arm.low or floorLows(g, V, y)[di]
    if low == math.huge or low + add > most or low + add == most and not tie then return low end
    -- looked at before, with none under the score of then: there may be one under this
    local known = arm and arm.at >= 0 and still(g, A, node, arm)
    if known and not arm.best and not (arm.over == math.huge or arm.cost == cost and most <= arm.over or arm.over + (cost - arm.cost) * W_COST - 1 > most) then known = false end
    if not known then
      if not arm and A.core then
        -- dead at once when one of the cells all its poses take is
        local c0, c1, ox, oy, oz = A.core[1], A.core[2], g.R * node[1], g.R * y, g.R * node[3]
        local x0, x1, y0, z0, z1 = ox + c0[1], ox + c1[1], oy + c0[2], oz + c0[3], oz + c1[3]
        if x0 < 0 or x1 >= g.fx or y0 < 0 or z0 < 0 or z1 >= g.fz or boxSum(g, x0, x1, y0, oy + c1[2], z0, z1) > 0 then
          arms[id] = false
          return math.huge
        end
      end
      local b, list, open, lidded = bestOn(g, A, arm and arm.list or A, node, cost, M, most)
      if not list then
        arms[id] = false
        return math.huge
      end
      arm = arm or { lid = g.lid }
      arms[id] = arm
      arm.best, arm.list, arm.at, arm.lidded, arm.over, arm.cost, arm.low = b, list, g.changes.n, lidded, open and most or math.huge, cost, lowOf(g, A, list, y)
    end
    local b = arm.best
    if not b then return arm.low end
    local total = b.part + add + b.off
    if total > most or total == most and not (tie and firstOf(slot, best.slot) == slot) then return arm.low end
    local way, banned = nil, S.rec.banned
    if cost > 1 then
      if S.wayTo ~= slot then S.wayTo, S.way = slot, pathOf(g, S.flood, node) end
      way = S.way
    end
    if banned[b.pose] or way and not clearOf(g, way, node, b.pose) then
      b = bestOn(g, A, arm.list, node, cost, M, most, function(pose)
        return not (banned[pose] and banned[pose][key(g, node[1], y, node[3])]) and (not way or clearOf(g, way, node, pose))
      end)
      if not b or b.total > most or b.total == most and not (tie and firstOf(slot, best.slot) == slot) then return arm.low end
      total = b.total
    end
    S.best = { score = total, kind = X and "cross" or pt and "port" or S.flood and "new" or "root", node = node, slot = slot, di = di, pose = b.pose, path = way, cross = X, module = M, port = pt }
    return arm.low
  end

  -- A search for one item on one state of the layout: the arms and ports of the tree, the best place on them in S.best. any: the first one
  -- found will do.
  ---@async
  local function seek(g, rec, wide, any)
    local seq, V = rec.seqLimit or rec.item.seq or math.huge, g.memory[rec.poses]
    if not V then
      V = { K = byArm(g, rec.poses), arms = {} }
      g.memory[rec.poses] = V
    end
    if V.lid ~= g.lid then V.lid, V.lows, V.hung, V.floors = g.lid, {}, {}, {} end
    rec.banned = rec.banned or {}
    local S = { V = V, rec = rec, seq = seq, any = any, reach = 0, top = -1 }
    -- a seed without crosses grows from its ports only
    if not g.root and not g.seeded then
      for x = 0, g.sx - 1 do
        for z = 0, g.sz - 1 do
          for di = 1, 6 do tryArm(g, S, { x, g.rootY, z }, key(g, x, g.rootY, z), di, 1) end
        end
      end
      return S
    end
    local ylo, yhi = math.max(0, g.floor - g.tallest), math.max(g.floor, g.free) + g.tallest
    -- wide: every band the floor loop of findUnder reaches, in one pass
    if wide then yhi = math.max(yhi, math.max(g.top + g.tallest + 1, g.free) + g.tallest) end
    S.ylo, S.yhi = ylo, yhi
    local list, lows, arms = crossList(g), V.lows, V.arms
    for i = 1, #list do
      local X = list[i]
      local n = X.node
      local y = n[2]
      if y >= ylo and y <= yhi and (X.seq or 0) <= seq then
        local low = lows[X] or floorLows(g, V, y)[0]
        if low < (S.best and S.best.score or math.huge) then
          local id, taken = X.slot * 8, X.arms
          low = math.huge
          for di = 1, 6 do
            if not taken[di] and arms[id + di] ~= false then
              local l = tryArm(g, S, n, X.slot, di, 0, false, X)
              if l < low then low = l end
            end
          end
          lows[X] = low
          if any and S.best then return S end
        end
      end
    end
    local ports = 0
    for _, M in ipairs(g.modules) do
      for _, pt in ipairs((M.seq or 0) <= seq and M.ports or NONE) do
        if not pt.used and arms[pt] ~= false and pt.node[2] >= ylo and pt.node[2] <= yhi then
          local d, n = DIRS[pt.di], pt.node
          ports = ports + 1
          tryArm(g, S, { n[1] - d[1], n[2] - d[2], n[3] - d[3] }, 0, pt.di, 0, false, nil, M, pt)
          if any and S.best then return S end
        end
      end
    end
    work(g, math.floor((#list + ports) / 2), "place")
    -- no new-cross node above S.top can beat the best so far
    S.top = yhi
    local best, K = S.best, V.K
    if best then
      local room = best.score + K.faces * W_CONTACT - W_COST
      S.top = room > 0 and math.min(yhi, math.floor(g.free - K.top + room / W_TOP)) or -1
      -- no node whose lowest pose starts above the best's level beats it
      local level = math.floor((g.R * best.node[2] + best.pose.lo[2]) / g.R)
      S.top = math.min(S.top, math.floor((g.R * (level + 1) - 1 - K.lo) / g.R))
    end
    return S
  end

  -- The search goes on over the free cells up to reach new crosses away; far: the most it will be asked for, whose paths go that much higher.
  ---@async
  local function seekOn(g, S, reach, far)
    if reach < 1 or S.any and S.best or S.top < (S.ylo or 0) then return end
    S.flood = S.flood or flood(g, S.ylo, math.min(S.yhi, S.top + far - 1, g.lid - 1), S.seq)
    deepen(g, S.flood, reach)
    local F, V = S.flood, S.V
    local arms, lows, hung, floors, first, top, cells = V.arms, V.lows, V.hung, V.floors, F.first, S.top, 0
    for d = S.reach + 1, math.min(reach, F.reach) do
      local add = d * W_COST
      for i = first[d], first[d + 1] - 1 do
        local y = F.y[i]
        if y <= top then
          -- the arm to the tree is another one when that has grown: what the others hold is not known then
          local k, best = F.k[i], S.best
          local used = OPPOSITE[F.from[k]]
          local low = hung[k] == used and lows[k] or (floors[y] or floorLows(g, V, y))[0]
          local tie = best and best.kind == "new"
          if low < math.huge and (not best or low + add < best.score or tie and low + add == best.score) then
            local node = { F.x[i], y, F.z[i] }
            low = math.huge
            for di = 1, 6 do
              if di ~= used and arms[k * 8 + di] ~= false then
                local l = tryArm(g, S, node, k, di, d, tie and S.best == best)
                if l < low then low = l end
              end
            end
            lows[k], hung[k] = low, used
            if S.any and S.best then return end
          end
        end
      end
      cells = cells + first[d + 1] - first[d]
    end
    S.reach = reach
    work(g, math.floor(cells / 2), "place")
    if S.best and S.best.kind == "new" and not S.best.path then S.best.path = pathOf(g, F, S.best.node) end
  end

  -- The best place for one module: on a free cross arm, on a free port of a placed module, or on a new cross a short path away; lowest
  -- attach level first, then lowest top, fewest new crosses, most contact, nearest the footprint centre. wide: on every floor the loop
  -- of findUnder reaches; short: at the nearest path limit whose best place keeps the block's top; any: one place will do.
  ---@async
  function place(g, rec, wide, short, any)
    local cap = g.maxPath
    local S = seek(g, rec, wide, any)
    for p = short and cap > 1 and cap <= MAX_PATH and (g.root or g.seeded) and 1 or cap, cap do
      seekOn(g, S, p, cap)
      local best = S.best
      if best and p < cap then
        local top = math.floor((g.R * best.node[2] + best.pose.hi[2]) / g.R)
        for _, step in ipairs(best.path or NONE) do top = math.max(top, step[1][2]) end
        if top <= g.top then
          g.shortHits = g.shortHits + 1
          break
        end
      end
    end
    return S.best
  end
end

-- Straight runs of crosses that carry nothing but the run become struts when the game has a strut set that
-- spans the run exactly. The connectors saved, and the way back.
local function exactSpan(lengths, need)
  local best
  local function try(i, sum, picked)
    if math.abs(sum - need) < 1 then
      if not best or #picked < #best then
        best = {}
        for k, v in ipairs(picked) do best[k] = v end
      end
      return
    end
    if sum > need or #picked >= 4 or (best and #picked >= #best) then return end
    for j = i, #lengths do
      picked[#picked + 1] = lengths[j]
      try(j, sum + lengths[j], picked)
      picked[#picked] = nil
    end
  end
  try(1, 0, {})
  return best
end

local function compress(g, kit)
  local kids = {}
  for _, X in pairs(g.crosses) do
    if X.parent.kind == "cross" then
      local P = X.parent.cross
      kids[P] = kids[P] or {}
      kids[P][#kids[P] + 1] = X
    end
  end
  -- a bare cross inside a straight run: hangs on a cross, carries one cross straight on and nothing else
  local function inline(P)
    local k = kids[P]
    return P.parent.kind == "cross" and P.modules == 0 and k ~= nil and #k == 1 and k[1].parent.di == P.parent.di
  end
  local saved, before, gone = 0, {}, {}
  for _, X in pairs(g.crosses) do
    if not inline(X) and X.parent.kind == "cross" and inline(X.parent.cross) then
      local run, P, di = {}, X.parent.cross, X.parent.di
      while inline(P) do
        run[#run + 1] = P
        P = P.parent.cross
      end
      -- P anchors the run; run[#run] hangs on it, run[1] carries X
      for j = #run, 1, -1 do
        local lengths = exactSpan(kit.lengths, j * g.u[axisOf(di)])
        if lengths and #lengths < j then
          for i = #run - j + 1, #run do run[i].removed = true end
          local child = (j < #run) and run[#run - j] or X
          before[child] = child.parent
          child.parent = { kind = "cross", cross = P, di = di, struts = lengths }
          saved = saved + j - #lengths
          break
        end
      end
    end
  end
  for k, X in pairs(g.crosses) do
    if X.removed then g.crosses[k], gone[k], g.listN = nil, X, nil end
  end
  return saved, function()
    for X, parent in pairs(before) do X.parent = parent end
    for k, X in pairs(gone) do g.crosses[k], X.removed, g.listN = X, nil, nil end
  end
end

-- *** docking ***
-- Piers, dock areas and build modules are grid items placed in bill order, each hung on the dock row: crosses
-- one cell under the block, chained from the tree through nodes outside it. A body and its approach zones stay
-- outside the block prism, the body clear of every other dock's zones and the row, a zone clear of every body, by
-- box. Spots lie under the block in rows across the first dock's width from the root column, the nearest free
-- one taken; the bottom full, the faces of grid.pierFaces in turn, a third only when needed; the top carries none.
-- A new station's root is the row cross under the lattice centre, the bill's first pier beneath it, a column of
-- crosses up to the floor the lattice grows from.

-- nodes outside the block within this many cells of it may carry a chain cross
local DOCK_REACH = 4
-- the editor's largest snap radius: a detached layout's root keeps out of it
local SNAP_REACH = 2000
-- the vertical faces that carry docks once the bottom is full, in turn; the first one's opposite comes third, so
-- one face stays free for growth (DIRS indices)
---@type integer[]
grid.pierFaces = { 1, 5 }
local IDENTITY = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }
-- the dock row's floor, in cross cells
local ROW = -1

-- a number for any node round the block
local function nkey(n) return ((n[2] + 1024) * 4096 + n[3] + 1024) * 4096 + n[1] + 1024 end

local function shifted(b, o)
  return { min = { b.min[1] + o[1], b.min[2] + o[2], b.min[3] + o[3] }, max = { b.max[1] + o[1], b.max[2] + o[2], b.max[3] + o[3] } }
end

-- overlap past sab.BoxesClear's margin
local function hit(a, b)
  for i = 1, 3 do
    if a.min[i] + 2 * LEAN >= b.max[i] or a.max[i] - 2 * LEAN <= b.min[i] then return false end
  end
  return true
end

local function nearZone(a, z)
  for i = 1, 3 do
    if a.min[i] >= z.max[i] + ZONE_MARGIN or a.max[i] <= z.min[i] - ZONE_MARGIN then return false end
  end
  return true
end

local function union(a, b)
  return { min = { math.min(a.min[1], b.min[1]), math.min(a.min[2], b.min[2]), math.min(a.min[3], b.min[3]) },
    max = { math.max(a.max[1], b.max[1]), math.max(a.max[2], b.max[2]), math.max(a.max[3], b.max[3]) } }
end

-- Whole km a length takes on a plot axis, the margin of a face included.
local function kmOf(len) return math.max(0, math.ceil((len + 10) / 1000 - 0.001)) end

-- The same from the station to a face that stands at km: the face itself while the length ends inside it.
local function faceKm(len, km) return len + 10 <= km * 1000 + 1 and km or math.max(kmOf(len), km) end

-- The km a length needs, never past a face that stands round it: one at half a kilometre stays.
local function needKm(len, km) return km and len + 10 <= km * 1000 + 1 and math.min(kmOf(len), km) or kmOf(len) end

-- The plot's km on axis i for lo..hi (grid metres) with what stands and the faces that stand: no upgrade moves one in.
local function seededKm(g, i, lo, hi)
  local at, own, faces = g.at[i], g.own, g.faces
  return faceKm(math.max(hi, own.max[i]) + at, faces.pos[i]) + faceKm(-math.min(lo, own.min[i]) - at, faces.neg[i])
end

-- Whether the plot of the block, the docks so far and box b passes the limit: a new station finds its place in it, a
-- standing one keeps its own, the faces whole km from its position. Where the cells round what stands pass it, only what stands counts.
local function pastPlot(g, b)
  local D, F = g.dock, g.dock.F
  if D.all then b = union(D.all, b) end
  for i = 1, 3 do
    local flo, fhi = F.min[i], i == 2 and g.top * g.u[2] + g.a[2] or F.max[i]
    local lo, hi = b.min[i], b.max[i]
    if g.own then
      if seededKm(g, i, flo, fhi) <= sab.plotLimit[i] then lo, hi = math.min(lo, flo), math.max(hi, fhi) end
      if seededKm(g, i, lo, hi) > sab.plotLimit[i] then return true end
    elseif kmOf(math.max(hi, fhi) - math.min(lo, flo) + 10) > sab.plotLimit[i] then
      return true
    end
  end
  return false
end

-- Whether box b, moved by o, touches a box of list as hit has it, near: as nearZone has it, and the tests made. The box touched the last
-- time (list.last) comes first: a place beside one refused mostly meets the same.
local function movedTouches(b, o, list, near, own)
  local n = #list
  if n == 0 then return false, 0 end
  local m = near and ZONE_MARGIN or 0
  local e = near and 0 or 2 * LEAN
  local x0, y0, z0 = b.min[1] + o[1] + e, b.min[2] + o[2] + e, b.min[3] + o[3] + e
  local x1, y1, z1 = b.max[1] + o[1] - e, b.max[2] + o[2] - e, b.max[3] + o[3] - e
  local last = list.last
  for k = last and last <= n and 0 or 1, n do
    local at = k > 0 and k or last
    local lo, hi = list[at].min, list[at].max
    if not (x0 >= hi[1] + m or x1 <= lo[1] - m or y0 >= hi[2] + m or y1 <= lo[2] - m or z0 >= hi[3] + m or z1 <= lo[3] - m)
        and not (own and math.abs(lo[1] - own.min[1]) < 1 and math.abs(lo[2] - own.min[2]) < 1 and math.abs(lo[3] - own.min[3]) < 1) then
      list.last = at
      return true, k + 1
    end
  end
  return false, n
end

-- Whether box touches a box of list, and the tests made.
local function touchesAny(touch, box, list)
  for k = 1, #list do
    if touch(box, list[k]) then return true, k end
  end
  return false, #list
end

-- The body and approach zone boxes of a pose around the node it hangs on; returns its zones pointing out of face fi.
local function dockShape(macro, pose, fi)
  if not pose.body then
    pose.body = pose.box
    pose.zones = sab.geo.zoneBoxes(macro, pose.pos, pose.rows)
    pose.out = {}
  end
  if not pose.out[fi] then
    local d, n = DIRS[fi], 0
    for _, z in ipairs(pose.zones) do
      if z.dir[1] * d[1] + z.dir[2] * d[2] + z.dir[3] * d[3] > 0.99 then n = n + 1 end
    end
    pose.out[fi] = n
  end
  return pose.out[fi]
end

-- Cells between two short piers on axis i: the body of such a pier reaches into its own lane, so none of its kind may
-- stand beside it in the lane's width; 0 for a pier longer than half that width, the middle is its best place.
local function laneCells(g, macro, i)
  if not sab.sizes[macro] then return 0 end
  local body, long, apart = sab.geo.worldBox(sab.sizes[macro], { 0, 0, 0 }, IDENTITY), 0, 0
  for k = 1, 3 do long = math.max(long, body.max[k] - body.min[k]) end
  for _, z in ipairs(sab.geo.zoneBoxes(macro, { 0, 0, 0 }, IDENTITY)) do
    local di = dirIndex(z.dir)
    for k = 1, 3 do
      local half = di and k ~= axisOf(di) and (z.max[k] - z.min[k]) / 2 or 0
      if long < half and nearZone(body, z) then apart = math.max(apart, half + (body.max[k] - body.min[k]) / 2 + ZONE_MARGIN) end
    end
  end
  return math.ceil(apart / g.u[i])
end

-- The layout's dock state: the block prism, the faces in turn, the row's crosses and boxes, the docks' bodies and zones.
local function dockInit(g, kit)
  local u, a = g.u, g.a
  local cs = sab.sizes[kit.cross.macro]
  -- a cross keeps to its cell, its arms on every face: a model box reaching past them is loose (8.00), in any rotation
  local cb = cs and sab.geo.worldBox(cs, { 0, 0, 0 }, IDENTITY) or { min = { -a[1], -a[2], -a[3] }, max = { a[1], a[2], a[3] } }
  for i = 1, 3 do cb.min[i], cb.max[i] = math.max(cb.min[i], -a[i]), math.min(cb.max[i], a[i]) end
  local F = { min = { -a[1], -a[2], -a[3] }, max = { (g.sx - 1) * u[1] + a[1], math.huge, (g.sz - 1) * u[3] + a[3] } }
  local faces = { 4 }
  for _, fi in ipairs(grid.pierFaces) do faces[#faces + 1] = fi end
  faces[#faces + 1] = OPPOSITE[grid.pierFaces[1]]
  g.dock = { crossBox = cb, F = F, prism = { F }, bound = F, faces = faces, c = { math.floor((g.sx - 1) / 2), ROW, math.floor((g.sz - 1) / 2) },
    crosses = {}, boxes = {}, bodies = {}, zones = {}, nodes = {}, faced = {}, poses = {}, poseOf = {}, dead = {}, ranks = {}, total = 0, failed = 0, newCrosses = 0 }
  g.docks = {}
  -- the root pier stands half its lane's width off the middle: up to four of them fit under a small block
  for _, i in ipairs(g.pierItem and { 1, 3 } or NONE) do
    local n, s = laneCells(g, g.pierItem.macro, i), i == 1 and g.sx or g.sz
    if n < s then g.dock.c[i] = g.dock.c[i] - math.floor(n / 2) end
  end
end

-- A cross outside the block, keyed by name (cell keys serve the block only); under the block its up arm stays the
-- block's.
local function addOutsideCross(g, node, parent)
  local D, u = g.dock, g.u
  -- slot: a number no cell key takes
  local slot = -1 - ((node[2] + 2 * DOCK_REACH) * (g.sz + 2 * DOCK_REACH) + node[3] + DOCK_REACH) * (g.sx + 2 * DOCK_REACH) - node[1] - DOCK_REACH
  local X = { node = node, key = "out:" .. node[1] .. "," .. node[2] .. "," .. node[3], slot = slot, arms = {}, parent = parent, modules = 0, seq = parentSeq(parent), outside = true }
  if node[2] == ROW and node[1] >= 0 and node[1] < g.sx and node[3] >= 0 and node[3] < g.sz then X.arms[3] = true end
  g.crosses[X.key], g.crossN = X, g.crossN + 1
  D.crosses[nkey(node)] = X
  D.boxes[#D.boxes + 1] = shifted(D.crossBox, { node[1] * u[1], node[2] * u[2], node[3] * u[3] })
  D.boxes[#D.boxes].stands = parent.kind == "existing"
  return X
end

-- A new station rooted on a pier: the root on the row under the lattice centre, the pier to hang beneath it, a
-- column of crosses up to the root floor.
local function spine(g)
  local c = g.dock.c
  local prev = addOutsideCross(g, c, { kind = "root" })
  g.root = prev
  g.dock.reserved = true
  for y = 0, g.rootY do
    local X = addCross(g, { c[1], y, c[3] }, { kind = "cross", cross = prev, di = 3 })
    prev.arms[3], X.arms[4], X.spine = true, true, true
    prev = X
  end
end

-- Whether a chain cross may stand at n: on the row or below it, or above it past a face of grid.pierFaces, within
-- reach, its box clear of every dock body and zone.
---@async
local function dockNode(g, n)
  local D, x, y, z = g.dock, n[1], n[2], n[3]
  if x < -DOCK_REACH or x >= g.sx + DOCK_REACH or z < -DOCK_REACH or z >= g.sz + DOCK_REACH or y <= ROW - DOCK_REACH or y > g.top then return false end
  if y > ROW then
    local past = false
    for _, fi in ipairs(grid.pierFaces) do
      local d = DIRS[fi]
      if (d[1] > 0 and x >= g.sx) or (d[1] < 0 and x < 0) or (d[3] > 0 and z >= g.sz) or (d[3] < 0 and z < 0) then past = true end
    end
    if not past then return false end
  end
  local name = nkey(n)
  if D.crosses[name] or D.faced[name] then return false end
  -- a layout only gains bodies and zones: a blocked node stays blocked, a free one meets the new ones alone
  local seen, tests = D.nodes[name] or { 0, 0, 0 }, 1
  if seen ~= NONE and (seen[1] < #D.bodies or seen[2] < #D.zones or g.zones and seen[3] < #g.zones) then
    local b = shifted(D.crossBox, { x * g.u[1], y * g.u[2], z * g.u[3] })
    for i, list in ipairs({ D.bodies, D.zones, g.zones or NONE }) do
      for k = seen[i] + 1, #list do
        tests = tests + 1
        if (i == 1 and hit or nearZone)(b, list[k]) then seen = NONE break end
      end
      if seen == NONE then break end
      seen[i] = #list
    end
    D.nodes[name] = seen
  end
  work(g, tests, "dockNode")
  return seen ~= NONE
end

-- The nodes a chain may start on, one step from the tree, with the step: a module's free connection pointing onto
-- the row, a floor cross's free down arm, an outside cross's free arm; a free down connection higher in the block
-- over free cells, through a column of new crosses to floor 0 (an upgrade's block may have no floor cross). Items
-- up to seq.
local function entries(g, seq)
  local D, list = g.dock, { chains = {} }
  local function add(n, ref, column)
    if not D.crosses[nkey(n)] then list[#list + 1] = { node = n, ref = ref, column = column, deep = column and #column or 0 } end
  end
  local function down(n, ref)
    local column = {}
    for y = n[2], 0, -1 do
      local x, z = n[1], n[3]
      if x < 0 or x >= g.sx or z < 0 or z >= g.sz then return end
      local k = key(g, x, y, z)
      local c = cellOf(g, x, y, z, k)
      if c == -1 and (g.occ[k] or g.touched[k]) or c > 4 or c == 1 or c == 2 then return end
      for di = 1, c == -1 and 6 or 0 do
        if di ~= 3 and di ~= 4 and faceTaken(g, x, y, z, di) then return end
      end
      column[#column + 1] = { x, y, z }
    end
    add({ n[1], ROW, n[3] }, ref, column)
  end
  for _, M in ipairs(g.modules) do
    if (M.seq or 0) <= seq then
      for _, pt in ipairs(M.outPorts) do
        if not pt.used and pt.node[2] == ROW then add(pt.node, { kind = "port", module = M, port = pt, di = pt.di }) end
      end
      for _, pt in ipairs(M.ports) do
        if not pt.used and pt.di == 4 then down(pt.node, { kind = "port", module = M, port = pt, di = 4 }) end
      end
    end
  end
  for _, X in pairs(g.crosses) do
    if (X.seq or 0) <= seq then
      local n = X.node
      for di, d in ipairs(DIRS) do
        if not X.arms[di] and (X.outside or (n[2] == 0 and di == 4)) then add({ n[1] + d[1], n[2] + d[2], n[3] + d[3] }, { kind = "cross", cross = X, di = di }) end
      end
      if not X.outside and n[2] > 0 and not X.arms[4] then down({ n[1], n[2] - 1, n[3] }, { kind = "cross", cross = X, di = 4 }) end
    end
  end
  return list
end

-- Opens a way down to a free floor cell over the row where nothing of the tree does, a root cross for a bill of docks alone;
-- spot: to the cell nearest to this row node in any case. False when an entry is there already or the way is closed.
---@async
local function openRow(g, seq, spot)
  if not grid.openRow or not spot and #entries(g, seq) > 0 then return false end
  if not g.root and #g.modules == 0 then
    g.root = addCross(g, { g.dock.c[1], 0, g.dock.c[3] }, { kind = "root" })
    changed(g, g.root.node, g.root.node)
    rebuildSums(g)
    return true
  end
  local reach = g.maxPath
  g.maxPath = g.sx + g.sz + g.tallest
  local dist, F = distances(g, 0, g.top, seq)
  g.maxPath = reach
  local cell, least, crosses
  for x = 0, g.sx - 1 do
    for z = 0, g.sz - 1 do
      local d = dist[key(g, x, 0, z)]
      local r = d and d + (spot and 1000 * (math.abs(x - spot[1]) + math.abs(z - spot[3])) or 0)
      if r and (not least or r < least) and dockNode(g, { x, ROW, z }) then cell, least, crosses = { x, 0, z }, r, d end
    end
  end
  if not cell then return false end
  layPath(g, pathOf(g, F, cell), true)
  g.commits = g.commits + 1
  rebuildSums(g)
  sab.Debug("grid: %d crosses down to floor 0 for the docks%s", crosses, spot and ", at their own place" or "")
  return true
end

-- The chain of new crosses from the hang node m to the nearest entry: in to the row node n, along the row one axis
-- at a time; nil when a node is blocked. Nodes from m inward, the step back from each, the entry's column.
---@async
local function chainTo(g, E, m, n)
  if not dockNode(g, m) then return nil end
  -- the four nearest entries; the frame's budget pays the scan, the layout's own count does not
  sliceWork = sliceWork + #E / 16
  local near, mx, my, mz, count, worst = {}, m[1], m[2], m[3], 0, math.huge
  for j = 1, #E do
    local e = E[j]
    local p = e.node
    local dx, dy, dz = p[1] - mx, p[2] - my, p[3] - mz
    local d = (dx < 0 and -dx or dx) + (dy < 0 and -dy or dy) + (dz < 0 and -dz or dz) + e.deep
    if d < worst or count < 4 then
      local i = count + 1
      while i > 1 and near[i - 1].d > d do
        near[i] = near[i - 1]
        i = i - 1
      end
      if i <= 4 then near[i] = { e = e, d = d } end
      near[5], count = nil, math.min(count + 1, 4)
      worst = count == 4 and near[4].d or math.huge
    end
  end
  for t = 1, #near do
    local e = near[t].e
    local goal = e.node
    local function there(p) return p[1] == goal[1] and p[2] == goal[2] and p[3] == goal[3] end
    for _, first in ipairs({ 1, 3 }) do
      local seq, done, blocked = { m }, there(m), false
      ---@async
      local function walk(axis, to)
        while not (done or blocked) and seq[#seq][axis] ~= to do
          local p = seq[#seq]
          local q = { p[1], p[2], p[3] }
          q[axis] = p[axis] + (to > p[axis] and 1 or -1)
          seq[#seq + 1] = q
          done, blocked = there(q), not dockNode(g, q)
        end
      end
      walk(2, n[2])
      walk(first, goal[first])
      walk(first == 1 and 3 or 1, goal[first == 1 and 3 or 1])
      if done and not blocked then
        local from = {}
        for i, q in ipairs(seq) do
          if i < #seq then
            local r = seq[i + 1]
            from[nkey(q)] = { kind = "new", node = r, di = dirIndex({ q[1] - r[1], q[2] - r[2], q[3] - r[3] }) }
          elseif e.column then
            from[nkey(q)] = { kind = "new", node = e.column[#e.column], di = 4 }
          else
            from[nkey(q)] = e.ref
          end
        end
        return seq, from, e
      end
    end
  end
  return nil
end

-- Cells out from a row spot the pose's node must stand for its body and each approach zone across the prism to clear the block
-- prism on face fi; row: a pier's lanes also clear the dock row and a cell of docks hung on it, when a chain reaches that far.
local function depthOf(g, fi, n, pose, row)
  local d, F, u = DIRS[fi], g.dock.F, g.u
  local ax = axisOf(fi)
  local at = n[ax] * u[ax]
  local function need(b, margin)
    return d[ax] < 0 and (at + b.max[ax] + margin - F.min[ax]) / u[ax] or (F.max[ax] + margin - b.min[ax] - at) / u[ax]
  end
  local k, clear = need(pose.body, 1), 0
  for _, z in ipairs(pose.zones) do
    local across = true
    for i = 1, 3 do
      if i ~= ax and (n[i] * u[i] + z.min[i] >= F.max[i] + ZONE_MARGIN or n[i] * u[i] + z.max[i] <= F.min[i] - ZONE_MARGIN) then across = false end
    end
    if across then
      local out = need(z, ZONE_MARGIN)
      k = math.max(k, out)
      if row then clear = math.max(clear, out + 2) end
    end
  end
  k, clear = math.max(0, math.ceil(k - 1e-6)), math.ceil(clear - 1e-6)
  return clear > k and clear < DOCK_REACH and clear or k
end

-- The spot nodes of face fi, the nearest the root column first, both sides in turn: under the block, rows across
-- axis w (the first dock's width) by rows along the other; past a vertical face, along it on the row.
local function spots(g, fi)
  local D, list = g.dock, {}
  local function sides(i) return i == 0 and { 1 } or { 1, -1 } end
  -- past the reach no chain stands
  local function add(n)
    if n[1] >= -DOCK_REACH and n[1] < g.sx + DOCK_REACH and n[3] >= -DOCK_REACH and n[3] < g.sz + DOCK_REACH then list[#list + 1] = n end
  end
  if fi == 4 then
    local w = D.w or 1
    local l = w == 1 and 3 or 1
    local nw, nl = w == 1 and g.sx or g.sz, l == 1 and g.sx or g.sz
    for j = 0, nl do
      for _, sj in ipairs(sides(j)) do
        for i = 0, nw do
          for _, si in ipairs(sides(i)) do
            local n = { D.c[1], ROW, D.c[3] }
            n[w], n[l] = n[w] + si * i, n[l] + sj * j
            add(n)
          end
        end
      end
    end
  else
    local d = DIRS[fi]
    local along = d[1] ~= 0 and 3 or 1
    local n0 = { D.c[1], ROW, D.c[3] }
    if d[1] > 0 then n0[1] = g.sx elseif d[1] < 0 then n0[1] = -1 elseif d[3] > 0 then n0[3] = g.sz else n0[3] = -1 end
    for t = 0, along == 1 and g.sx or g.sz do
      for _, s in ipairs(sides(t)) do
        local n = { n0[1], ROW, n0[3] }
        n[along] = n[along] + s * t
        add(n)
      end
    end
  end
  return list
end

-- The places of a dock's connections, the one it hangs by (own) aside, at in grid metres.
local function dockSpots(macro, at, rows, own)
  local list = {}
  for _, c in ipairs(sab.macroConns[macro] or NONE) do
    if c.name ~= own then
      local p = sab.geo.rotate(c.pos, rows)
      list[#list + 1] = spotKey(at[1] + p[1], at[2] + p[2], at[3] + p[3])
    end
  end
  return list
end

-- Whether the pose hung at m, out from the row spot n on face fi, passes: the body outside the prism and within the
-- face's bound, a chain to the tree, body and zones clear of everything standing and the chain, the zones outside
-- the prism, the plot cap.
---@async
local function dockFits(g, fi, n, m, pose, E)
  local D, u = g.dock, g.u
  local o = { m[1] * u[1], m[2] * u[2], m[3] * u[3] }
  local b = pose.body
  if movedTouches(b, o, D.prism) then return refuse(g, "in the block"), true end
  if fi ~= 4 or D.w then
    local B = D.bound
    for _, i in ipairs(fi == 4 and { 1, 3 } or { DIRS[fi][1] ~= 0 and 3 or 1 }) do
      if b.min[i] + o[i] + 1 < B.min[i] or b.max[i] + o[i] - 1 > B.max[i] then return refuse(g, "past the bound") end
    end
  end
  local X, path, from, entry = D.crosses[nkey(m)], nil, nil, nil
  if X and X.arms[fi] then return refuse(g, "the arm taken"), true end
  -- what stands stays: the zones clear of the block, the body and they of it first, then of the crosses the place needs
  for _, z in ipairs(pose.zones) do
    if movedTouches(z, o, D.prism, true) then return refuse(g, "a zone in the block"), true end
  end
  local found, k = movedTouches(b, o, D.bodies)
  local tests, why = k, "the body at a body"
  local own = pose.wrap and shifted(D.crossBox, o)
  if not found then found, k = movedTouches(b, o, D.boxes, nil, own) tests = tests + k why = "the body at a cross" end
  if not found then found, k = movedTouches(b, o, D.zones, true) tests = tests + k why = "the body in a zone" end
  if not found and g.zones then found, k = movedTouches(b, o, g.zones, true) tests = tests + k end
  for _, z in ipairs(pose.zones) do
    if found then break end
    found, k = movedTouches(z, o, D.bodies, true)
    tests, why = tests + k, "a zone at a body"
    if not found then found, k = movedTouches(z, o, D.boxes, true) tests = tests + k why = "a zone at a cross" end
  end
  work(g, math.floor(tests / 2) + 4, "dockFits")
  if found then return refuse(g, why), true end
  if not X and not g.roomOnly then
    -- the way to the tree is the same for every pose at this node
    k = nkey(m) * 8 + fi
    if not E.chains[k] then E.chains[k] = { chainTo(g, E, m, n) } end
    path, from, entry = unpack(E.chains[k])
    if not path then return refuse(g, "no chain") end
  end
  local boxes = {}
  for i, p in ipairs(path or NONE) do boxes[i] = shifted(D.crossBox, { p[1] * u[1], p[2] * u[2], p[3] * u[3] }) end
  if movedTouches(b, o, boxes, nil, own) then return refuse(g, "the body at a cross") end
  local body, zones = shifted(b, o), {}
  for i, z in ipairs(pose.zones) do
    if movedTouches(z, o, boxes, true) then return refuse(g, "a zone at a cross") end
    zones[i] = shifted(z, o)
  end
  -- a stacked pier stands in its partner's lane: no connection of this dock at one of its free ones, the editor may take that
  -- one for the snap partner and then refuses the pier
  for _, p in ipairs(dockSpots(g.dockMacro, { o[1] + pose.pos[1], o[2] + pose.pos[2], o[3] + pose.pos[3] }, pose.rows, pose.conn)) do
    for _, M in ipairs(g.spots[p] or NONE) do
      if M.attach and M.attach.kind == "pier" or M.inside then return refuse(g, "a second snap partner"), true end
    end
  end
  -- the body and the crosses it needs
  local all = X and body or union(body, shifted(D.crossBox, o))
  for _, b in ipairs(boxes) do all = union(all, b) end
  if pastPlot(g, all) then return refuse(g, "past the plot cap") end
  return { node = m, spot = n, di = fi, face = fi, pose = pose, body = body, all = all, zones = zones, cross = X, path = path, from = from, entry = entry }
end

-- A macro's snap connections on opposite body faces pointing apart: { out, back } hangs a like module by back on
-- a placed one's out, flush, the same facing.
local function snapPairs(macro)
  local geo, conns, list = sab.geo, sab.macroConns[macro] or NONE, {}
  for i, a in ipairs(conns) do
    local da = geo.unit(a.dir)
    for j, b in ipairs(conns) do
      if i ~= j then
        local db = geo.unit(b.dir)
        local apart = da[1] * db[1] + da[2] * db[2] + da[3] * db[3] < -0.99
        local behind = (b.pos[1] - a.pos[1]) * da[1] + (b.pos[2] - a.pos[2]) * da[2] + (b.pos[3] - a.pos[3]) * da[3] < -1
        if apart and behind then list[#list + 1] = { out = a, back = b } end
      end
    end
  end
  return list
end

local function rowsAlike(a, b)
  for i = 1, 3 do
    if a[i][1] * b[i][1] + a[i][2] * b[i][2] + a[i][3] * b[i][3] < 0.999 then return false end
  end
  return true
end

-- A pier stacked on placed pier R: R's body and zones shifted by o. The editor's approach-zone test exempts the
-- snap partner alone, both ways (the engine read in part 58): the body clear of every other dock's zones, its
-- zones clear of every other body; a third like pier in the first one's lanes fails here, as it does in the editor.
---@async
local function stackFits(g, R, body, o)
  local D, u, F, fi = g.dock, g.u, g.dock.F, R.face
  if hit(body, F) then return refuse(g, "in the block") end
  if fi ~= 4 or D.w then
    local B = D.bound
    for _, i in ipairs(fi == 4 and { 1, 3 } or { DIRS[fi][1] ~= 0 and 3 or 1 }) do
      if body.min[i] + 1 < B.min[i] or body.max[i] - 1 > B.max[i] then return refuse(g, "past the bound") end
    end
  end
  local skip = { [R.box] = true }
  for _, z in ipairs(R.zones or NONE) do skip[z] = true end
  local function touchesOther(touch, box, list)
    local n = 0
    for k = 1, #list do
      if not skip[list[k]] then
        n = n + 1
        if touch(box, list[k]) then return true, n end
      end
    end
    return false, n
  end
  local found, k = touchesOther(hit, body, D.bodies)
  local tests, why = k, "the body at a body"
  if not found then found, k = touchesAny(hit, body, D.boxes) tests = tests + k why = "the body at a cross" end
  if not found then found, k = touchesOther(nearZone, body, D.zones) tests = tests + k why = "the body in a zone" end
  if not found and g.zones then found, k = touchesAny(nearZone, body, g.zones) tests = tests + k end
  local zones = {}
  for i, z in ipairs(R.zones or NONE) do
    if found then break end
    local zb = shifted(z, o)
    zones[i] = zb
    found, why = nearZone(zb, F), "a zone in the block"
    if not found then found, k = touchesOther(nearZone, zb, D.bodies) tests = tests + k why = "a zone at a body" end
    if not found then found, k = touchesAny(nearZone, zb, D.boxes) tests = tests + k why = "a zone at a cross" end
  end
  work(g, tests + 4, "stackFits")
  if found then return refuse(g, why) end
  if pastPlot(g, body) then return refuse(g, "past the plot cap") end
  return { node = R.node, di = 0, face = fi, pose = R.pose, body = body, all = body, zones = zones, stack = R }
end

-- The nodes the connections of a pier stacked at pose q face, the one it hangs by (back) aside; nil where a free arm of a
-- cross meets one: the editor may take that cross for the snap partner, and the lane of the pier beside then refuses the place.
local function facedNodes(g, macro, q, back)
  local list = {}
  for _, c in ipairs(sab.macroConns[macro] or NONE) do
    local p, d = sab.geo.rotate(c.pos, q.rows), sab.geo.rotate(sab.geo.unit(c.dir), q.rows)
    local di = c ~= back and dirIndex({ -d[1], -d[2], -d[3] })
    if di then
      local n, off = {}, 0
      for i, k in ipairs({ "x", "y", "z" }) do
        local at = q.pos[k] + p[i] + d[i] * g.a[i]
        n[i] = math.floor(at / g.u[i] + 0.5)
        off = math.max(off, math.abs(at - n[i] * g.u[i]))
      end
      local X = off < 1 and (g.dock.crosses[nkey(n)] or crossAt(g, n[1], n[2], n[3]) and g.crosses[key(g, n[1], n[2], n[3])])
      if X and not X.arms[di] then return nil end
      if off < 1 and not X then list[#list + 1] = nkey(n) end
    end
  end
  return list
end

-- The pier's place on a placed like pier's free opposed snap, the same facing (the roll that repeats the partner's
-- rows); none when no partner, snap or roll gives one.
---@async
local function stackOn(g, it)
  local macro = it.macro
  local snaps = snapPairs(macro)
  if #snaps == 0 then return nil end
  for _, R in ipairs(g.docks) do
    if R.item.macro == macro and R.box then
      local P, at = R.pose, R.at
      R.used = R.used or { [P.conn] = true }
      for _, sp in ipairs(snaps) do
        if not R.used[sp.out.name] then
          for _, roll in ipairs(ROLLS) do
            work(g, 4, "stackOn")
            local q = sab.PoseForPair({ x = at[1], y = at[2], z = at[3], rows = P.rows }, sp.out, sp.back, roll)
            if rowsAlike(q.rows, P.rows) then
              local o = { q.pos.x - at[1], q.pos.y - at[2], q.pos.z - at[3] }
              local faced = facedNodes(g, macro, q, sp.back)
              local best = faced and stackFits(g, R, shifted(R.box, o), o) or not faced and refuse(g, "a stack at a cross") or nil
              for _, k in ipairs(best and dockSpots(macro, { q.pos.x, q.pos.y, q.pos.z }, q.rows, sp.back.name) or NONE) do
                for _, M in ipairs(best and g.spots[k] or NONE) do
                  if M ~= R then best = refuse(g, "a second snap partner") end
                end
              end
              if best then
                best.conn, best.own, best.roll, best.faced, best.at = sp.out.name, sp.back.name, roll, faced, { q.pos.x, q.pos.y, q.pos.z }
                return best
              end
              break
            end
          end
        end
      end
    end
  end
  return nil
end

-- The first spot that fits one dock on the first face with one: the macro's pose there first, then the most zones outward, the
-- thinnest first; the root pier takes the root's spot. own: dockRoom's place for it or on the pier it stacks on, or none.
---@async
local function dockPlace(g, it, own)
  local D = g.dock
  local macro = it.macro
  g.dockMacro = macro
  local list = D.poses[macro]
  if not list then
    list = poses(g, macro, nil, nil, true)
    -- a dock whose body reaches back over its own cross in every pose
    if #list == 0 then list = poses(g, macro, nil, true, true) end
    for i, pose in ipairs(list) do pose.no = i end
    D.poses[macro] = list
  end
  local E = g.roomOnly and NONE or entries(g, it.seq or math.huge)
  local pier = IsMacroClass(macro, "pier")
  local flat = pier and not grid.pierUpright and grid.Shape() ~= "long"
  -- the macro's poses on face fi in turn, the first spot with one not refused for good: kept while the face's bound stays
  local function rank(fi, rk)
    local fixed, ax, K = D.poseOf[fi] and D.poseOf[fi][macro], axisOf(fi), D.ranks[rk]
    if K and K.fixed == fixed and K.bound == D.bound and K.w == D.w then return K end
    local ranked = {}
    for _, pose in ipairs(list) do
      if pose.di == fi then
        local out, b = dockShape(macro, pose, fi), pose.body
        if not (flat and fi ~= 4 and b.max[2] - b.min[2] > math.max(b.max[1] - b.min[1], b.max[3] - b.min[3])) then
          ranked[#ranked + 1] = { pose = pose, out = out, thick = b.max[ax] - b.min[ax], i = #ranked }
        end
      end
    end
    table.sort(ranked, function(a, b)
      if (a.pose == fixed) ~= (b.pose == fixed) then return a.pose == fixed end
      if a.out ~= b.out then return a.out > b.out end
      if a.thick ~= b.thick then return a.thick < b.thick end
      return a.i < b.i
    end)
    K = { fixed = fixed, bound = D.bound, w = D.w, axes = (fi ~= 4 or D.w) and (fi == 4 and { 1, 3 } or { DIRS[fi][1] ~= 0 and 3 or 1 }) or NONE, from = 1, at = spots(g, fi) }
    -- a pose wider than the face's bound fits no spot of it, another the spots between lo and hi
    for _, r in ipairs(ranked) do
      local fits, b = true, r.pose.body
      r.lo, r.hi = {}, {}
      for _, i in ipairs(K.axes) do
        if b.max[i] - b.min[i] - 2 > D.bound.max[i] - D.bound.min[i] then fits = false end
        r.lo[i], r.hi[i] = (D.bound.min[i] - 1 - b.min[i]) / g.u[i] - 1e-6, (D.bound.max[i] + 1 - b.max[i]) / g.u[i] + 1e-6
      end
      if fits then K[#K + 1] = r else refuse(g, "wider than the bound") end
    end
    D.ranks[rk] = K
    return K
  end
  ---@async
  local function search(rootOnly)
    for _, fi in ipairs(D.faces) do
      local rk = macro .. fi
      local ranked, d = rank(fi, rk), DIRS[fi]
      local bound, at = ranked.axes, rootOnly and { D.c } or ranked.at
      local resume = not rootOnly and not D.reserved and D.resume
      -- the places refused for good: a layout only gains bodies and zones
      local dead = D.dead[rk] or {}
      D.dead[rk] = dead
      for s = rootOnly and 1 or math.max(resume and resume[rk] or 1, ranked.from), #at do
        local n = at[s]
        if not (D.reserved and fi == 4 and n[1] == D.c[1] and n[3] == D.c[3]) then
          local tests, open = #ranked, false
          for i = 1, #ranked do
            local r = ranked[i]
            local id = (r.pose.no * 256 + n[1]) * 256 + n[3]
            local k = dead[id] and DOCK_REACH or 0
            for _, a in ipairs(bound) do
              if n[a] < r.lo[a] or n[a] > r.hi[a] then k = DOCK_REACH end
            end
            if k == 0 then
              tests = tests + 4
              k = depthOf(g, fi, n, r.pose, pier and fi == 4)
              dead[id] = k >= DOCK_REACH or nil
            end
            if k < DOCK_REACH then
              local best, stays = dockFits(g, fi, n, { n[1] + k * d[1], n[2] + k * d[2], n[3] + k * d[3] }, r.pose, E)
              dead[id], open = stays, open or not stays
              if best then
                work(g, math.floor(tests / 2), "dockSpot")
                if resume then resume[rk] = s end
                return best
              end
            end
          end
          work(g, math.floor(tests / 2), "dockSpot")
          if not open and not rootOnly and s == ranked.from then ranked.from = s + 1 end
        end
      end
      if resume then resume[rk] = #at + 1 end
      if rootOnly then return nil end
      local why = {}
      for k, v in pairs(g.why) do why[#why + 1] = string.format("%s %d", k, v) end
      table.sort(why)
      sab.Trace("grid: %s: no spot on face %d (so far %s)", macro, fi, table.concat(why, ", "))
    end
    return nil
  end
  if g.pierItem == it and D.reserved then
    D.reserved = nil
    local best = search(true)
    if best then
      best.underRoot = true
      return best
    end
    sab.Debug("grid: %s has no pose under the root, it docks as the others", macro)
  end
  local h = g.hints and g.hints[it]
  if pier and not (own and not h.stack) then
    local best = stackOn(g, it)
    if best or own then return best end
  end
  -- dockRoom's place for it first, now with its chain
  if h and not h.stack then
    local best = dockFits(g, h.face, h.spot, h.node, h.pose, E)
    if best or own then return best end
  end
  return search(false)
end

-- The tree rooted at cross X instead: the parents from it up to the old root turn round. A root pier hung on a chain
-- below the row stands free on its own cross, the chain grows up from it.
local function rootAt(g, X)
  local par = X.parent
  X.parent, g.root = { kind = "root" }, X
  while par.kind == "cross" do
    local P, di = par.cross, par.di
    par, P.parent = P.parent, { kind = "cross", cross = X, di = OPPOSITE[di] }
    X = P
  end
end

-- Dock rec joins the docks: at in grid metres, hung by its connection own.
local function addDock(g, rec, at, own)
  rec.at = at
  for _, k in ipairs(dockSpots(rec.item.macro, at, rec.pose.rows, own)) do addSpot(g, k, rec) end
  g.docks[#g.docks + 1] = rec
end

-- The chosen place joins the tree: new crosses from the tree outward, the dock on the last one.
---@async
local function dockCommit(g, rec, best)
  local D, it, u = g.dock, rec.item, g.u
  -- the nodes round its body and its crosses, down from the entry
  local lo, hi, e = {}, {}, best.entry
  local top = e and (e.ref.cross or e.ref.port).node
  for i = 1, 3 do
    lo[i], hi[i] = math.floor(best.all.min[i] / u[i] - 0.5), math.ceil(best.all.max[i] / u[i] + 0.5)
    if top then lo[i], hi[i] = math.min(lo[i], top[i], e.node[i]), math.max(hi[i], top[i], e.node[i]) end
  end
  changed(g, lo, hi)
  if best.stack then
    local R = best.stack
    R.used[best.conn] = true
    rec.attach = { kind = "pier", rec = R, conn = best.conn, own = best.own, roll = best.roll }
    rec.pose, rec.node, rec.box, rec.zones, rec.dock, rec.face, rec.used = best.pose, best.node, best.body, best.zones, true, best.face, { [best.own] = true }
    D.bodies[#D.bodies + 1] = best.body
    for _, z in ipairs(best.zones) do D.zones[#D.zones + 1] = z end
    D.all = D.all and union(D.all, best.all) or best.all
    D.stacked = (D.stacked or 0) + 1
    for _, k in ipairs(best.faced) do D.faced[k] = true end
    addDock(g, rec, best.at, best.own)
    return
  end
  local X = best.cross
  -- an entry's column: block crosses from the tree down to floor 0
  ---@type table<string, table>
  local column = {}
  for i, n in ipairs(e and e.column or NONE) do
    local parent
    if i > 1 then
      local P = column[nkey(e.column[i - 1])]
      takeArm(g, P, 4)
      parent = { kind = "cross", cross = P, di = 4 }
    elseif e.ref.kind == "port" then
      takePort(g, e.ref.port)
      parent = { kind = "port", module = e.ref.module, port = e.ref.port }
    else
      takeArm(g, e.ref.cross, 4)
      parent = { kind = "cross", cross = e.ref.cross, di = 4 }
    end
    local Y = addCross(g, n, parent)
    takeArm(g, Y, 3)
    column[nkey(n)] = Y
    D.newCrosses = D.newCrosses + 1
  end
  -- the column's cells are the block's: the next module's box test reads the sums
  if e and e.column and #e.column > 0 then
    g.commits = g.commits + 1
    rebuildSums(g)
  end
  if best.path then
    for i = #best.path, 1, -1 do
      local n = best.path[i]
      local ref = best.from[nkey(n)]
      local parent
      if ref.kind == "port" then
        takePort(g, ref.port)
        parent = { kind = "port", module = ref.module, port = ref.port }
      else
        local P = ref.kind == "cross" and ref.cross or column[nkey(ref.node)] or D.crosses[nkey(ref.node)]
        takeArm(g, P, ref.di)
        parent = { kind = "cross", cross = P, di = ref.di }
      end
      X = addOutsideCross(g, n, parent)
      takeArm(g, X, OPPOSITE[ref.di])
    end
    D.newCrosses = D.newCrosses + #best.path
  end
  -- dockRoom's pass hangs a dock on no cross
  if X then
    takeArm(g, X, best.di)
    X.modules = X.modules + 1
    rec.attach = { kind = "cross", cross = X, di = best.di }
  end
  rec.pose, rec.node, rec.box, rec.zones, rec.dock, rec.face = best.pose, best.node, best.body, best.zones, true, best.face
  D.bodies[#D.bodies + 1] = best.body
  for _, z in ipairs(best.zones) do D.zones[#D.zones + 1] = z end
  D.all = D.all and union(D.all, best.all) or best.all
  D.poseOf[best.face] = D.poseOf[best.face] or {}
  D.poseOf[best.face][it.macro] = D.poseOf[best.face][it.macro] or best.pose
  if best.face == 4 and not D.w then
    local b = best.body
    D.w = (b.max[1] - b.min[1] <= b.max[3] - b.min[3]) and 1 or 3
    D.bound = union(D.bound, b)
    -- the spot order under the block and every face's bound change: earlier spots are no longer refused
    if D.resume then D.resume = {} end
  end
  -- only a pier under the root anchors the station; one that docked elsewhere is emitted from its own spot
  if g.pierItem == it and best.underRoot then
    g.rootPier = { item = it, pose = best.pose, body = best.body }
    if X then rootAt(g, X) end
  end
  local n, p = best.node, best.pose.pos
  addDock(g, rec, { n[1] * u[1] + p[1], n[2] * u[2] + p[2], n[3] * u[3] + p[3] }, best.pose.conn)
end

-- The kept layout's boxes in the grid frame, for the plot box, a detached offset and the placer's reserve: every
-- cross, module and dock body, every approach zone.
local function dockState(g, kit)
  local u, D = g.u, g.dock
  local cs = sab.sizes[kit.cross.macro]
  local S = { solid = {}, bodies = D.bodies, zones = {}, crossBox = D.crossBox }
  -- grid frame to station frame: the root cross's origin sits at g.origin less its centre offset
  S.shift = { g.origin[1] - (cs and cs.cX or 0), g.origin[2] - (cs and cs.cY or 0), g.origin[3] - (cs and cs.cZ or 0) }
  local seen = {}
  for _, v in pairs(g.occ) do
    -- crosses, those a strut replaced included
    if v.arms and not seen[v] then
      seen[v] = true
      local b = shifted(D.crossBox, { v.node[1] * u[1], v.node[2] * u[2], v.node[3] * u[3] })
      -- nothing hangs on it (yet): emit leaves it out, the plot needs no room for it
      b.bare = v.spine and not (g.onChain or NONE)[v]
      b.fixed = v.spine == true or v == g.root or v.parent.kind == "existing"
      b.stands = v.parent and v.parent.kind == "existing"
      S.solid[#S.solid + 1] = b
    end
  end
  for _, b in ipairs(D.boxes) do S.solid[#S.solid + 1] = b end
  for _, M in ipairs(g.modules) do S.solid[#S.solid + 1] = M.box end
  for _, z in ipairs(g.zones or NONE) do S.zones[#S.zones + 1] = z end
  for _, z in ipairs(D.zones) do S.zones[#S.zones + 1] = z end
  return S
end

-- Every body the layout places (crosses, modules, docks) in one station-frame box, with those that stand as far as the plot goes.
local function layoutBox(D)
  local all, stands
  for _, list in ipairs({ D.solid, D.bodies }) do
    for _, b in ipairs(list) do
      if b.stands then
        stands = stands and union(stands, b) or b
      elseif not b.bare then
        all = all and union(all, b) or b
      end
    end
  end
  all = all and shifted(all, D.shift)
  stands = stands and sab.InPlot(shifted(stands, D.shift))
  return all and stands and union(all, stands) or all or stands
end

-- Run items in build order: the bill order, each module after the crosses and modules it hangs on.
local function emit(g, run, D)
  local geo, kit = sab.geo, run.kit
  local items, crossItem = {}, {}
  local u = g.u
  local function world(n)
    return { g.origin[1] + n[1] * u[1], g.origin[2] + n[2] * u[2], g.origin[3] + n[3] * u[3] }
  end
  -- a plan cross keeps its own arm names
  local function armName(X, di) return X and X.armNames and X.armNames[di] or geo.armOf(kit.cross.conns, DIRS[di]).name end
  for X, it in pairs(g.existing or {}) do crossItem[X] = it end
  local emitModule
  local function emitCross(X)
    if crossItem[X] then return crossItem[X] end
    local par, it = X.parent, nil
    if par.kind == "root" then
      local p, s = world(X.node), sab.sizes[kit.cross.macro]
      local R = X == g.root and g.rootPier
      if R then
        local pier, q = R.item, R.pose.pos
        pier.pack, pier.free, pier.alone, pier.rows, pier.emitted = nil, true, true, R.pose.rows, true
        pier.pos = { x = p[1] - (s and s.cX or 0) + q[1], y = p[2] - (s and s.cY or 0) + q[2], z = p[3] - (s and s.cZ or 0) + q[3] }
        items[#items + 1] = pier
        it = { macro = kit.cross.macro, pair = { entryIdx = pier, predecessorConnection = R.pose.conn, connection = armName(nil, 4) },
          isConnector = true, after = pier }
      else
        it = { macro = kit.cross.macro, free = true, alone = run.detached, isConnector = true,
          pos = { x = p[1] - (s and s.cX or 0), y = p[2] - (s and s.cY or 0), z = p[3] - (s and s.cZ or 0) } }
      end
    else
      local base, conn, di
      if par.kind == "cross" then
        base, conn, di = emitCross(par.cross), armName(par.cross, par.di), par.di
      else
        base, conn, di = emitModule(par.module), par.port.name, par.port.di
      end
      local prev, prevConn = base, conn
      for _, len in ipairs(par.struts or {}) do
        local s = geo.strutFor(kit, len, DIRS[di][2] ~= 0)
        local st = { macro = s.macro, pair = { entryIdx = prev, predecessorConnection = prevConn, connection = s.near },
          isConnector = true, after = prev }
        items[#items + 1] = st
        prev, prevConn = st, s.far
      end
      it = { macro = kit.cross.macro, pair = { entryIdx = prev, predecessorConnection = prevConn, connection = armName(nil, OPPOSITE[di]) },
        isConnector = true, after = prev }
    end
    items[#items + 1] = it
    crossItem[X] = it
    return it
  end
  emitModule = function(M)
    local it = M.item
    if it.emitted then return it end
    local base, conn, own, roll
    if M.attach.kind == "pier" then
      base, conn, own, roll = emitModule(M.attach.rec), M.attach.conn, M.attach.own, M.attach.roll
    elseif M.attach.kind == "cross" then
      base, conn = emitCross(M.attach.cross), armName(M.attach.cross, M.attach.di)
    else
      base, conn = emitModule(M.attach.module), M.attach.port.name
    end
    it.pack = nil
    it.pair = { entryIdx = base, predecessorConnection = conn, connection = own or M.pose.conn }
    it.roll, it.after, it.emitted = roll or M.pose.roll, base, true
    for _, st in ipairs(items) do if st.turn == nil then st.turn = it.turn end end
    items[#items + 1] = it
    return it
  end
  -- a dock dropped free keeps its turn; a dock without room stays out (the plot offer asks whether to go on);
  -- an item outside the grid keeps its bill position, clear of the layout's bodies and approach zones
  -- (run.reserve, station frame), else the placer defers it to the end
  if g.root then emitCross(g.root) end
  for _, it in ipairs(run.items) do
    if g.dockLost[it] then
      -- left out
    elseif it.gridRec then
      emitModule(it.gridRec)
    elseif it.free and it.pos and not it.emitted then
      it.emitted = true
      items[#items + 1] = it
    elseif not it.emitted then
      it.early = true
      items[#items + 1] = it
    end
  end
  for _, st in ipairs(items) do st.turn = st.turn or (run.items[1] and run.items[1].turn) end
  local cs = sab.sizes[kit.cross.macro]
  local sh = { g.origin[1] - (cs and cs.cX or 0), g.origin[2] - (cs and cs.cY or 0), g.origin[3] - (cs and cs.cZ or 0) }
  local bodies, zones = {}, {}
  for _, list in ipairs({ D.solid, D.bodies }) do
    for _, b in ipairs(list) do bodies[#bodies + 1] = shifted(b, sh) end
  end
  for _, z in ipairs(D.zones) do zones[#zones + 1] = shifted(z, sh) end
  run.reserve = { bodies = bodies, zones = zones }
  return items
end

local NO_PLACEMENT = { node = { 0, 0, 0 }, kind = "port", pose = { ccells = {}, ports = {}, tlo = { 0, 0, 0 }, thi = { -1, -1, -1 } } }

-- Whether the tree reaches the free space above everything now; approach zones over the whole footprint close it
-- for good, and then no placement can close it.
---@async
local function openAbove(g)
  if g.openAt ~= g.commits then g.openAt, g.open = g.commits, keepsAccess(g, NO_PLACEMENT) end
  return g.open
end

-- Lowest floor first; a placement that closes the way up is banned and the next best taken. A failure
-- leaves the floor where it was.
---@async
local function findUnder(g, rec)
  -- a macro starts where its last one found a place: the bands below held nothing for it
  local macro = rec.item.macro
  g.floor = math.max(g.floor, g.floorOf[macro] or 0)
  local floor = g.floor
  local checked = false
  while true do
    local best = place(g, rec, false, g.short)
    if best then
      phase("access")
      if keepsAccess(g, best) or not openAbove(g) then
        g.floorOf[macro] = g.floor
        return best
      end
      local k = key(g, best.node[1], best.node[2], best.node[3])
      rec.banned[best.pose] = rec.banned[best.pose] or {}
      rec.banned[best.pose][k] = true
      g.banned = g.banned + 1
    elseif not checked and not place(g, rec, true, nil, true) then
      -- no place in any band the loop would reach
      g.floor = floor
      return nil
    elseif g.floor <= g.top + g.tallest then
      checked = true
      -- up to a seed block's top the band's upper edge stays, a higher floor only narrows it: nothing new to find
      g.floor = math.max(g.floor, g.free) + 1
    else
      g.floor = floor
      return nil
    end
  end
end

-- findUnder, then with a long path, then the lid a floor higher, until the item finds a place; without one the lid
-- stays where it was.
---@async
local function findPlace(g, rec)
  local lid, rises = g.lid, g.lidRises
  while true do
    local best = findUnder(g, rec)
    if not best and g.lid < math.huge and g.maxPath == MAX_PATH then
      g.maxPath = g.sx + g.sz + g.tallest
      best = findUnder(g, rec)
      g.maxPath = MAX_PATH
    end
    if best then return best end
    if g.lid > g.top + g.tallest + 2 then
      g.lid, g.lidRises = lid, rises
      return nil
    end
    g.lid, g.lidRises = g.lid + 1, g.lidRises + 1
  end
end

-- The connectors emit places: the new crosses and struts on the chain of a module or a dock, the root included; a
-- spine cross nothing hangs on stays out. Their number, the entries of every chain.
local function chainConnectors(g)
  local seen, n = {}, 0
  local walkModule
  local function walkCross(X)
    while X and not seen[X] do
      seen[X] = true
      local par = X.parent
      if par.kind ~= "existing" then n = n + 1 + #(par.struts or {}) end
      if par.kind ~= "cross" and par.module then walkModule(par.module) end
      X = par.kind == "cross" and par.cross or nil
    end
  end
  walkModule = function(M)
    local a = M and not seen[M] and M.attach
    if not a then return end
    seen[M] = true
    if a.kind == "cross" then walkCross(a.cross) else walkModule(a.rec or a.module) end
  end
  for _, list in ipairs({ g.modules, g.docks }) do
    for _, M in ipairs(list) do walkModule(M) end
  end
  walkCross(g.root)
  return n, seen
end

-- What a plot of these km per axis counts for: its km3, more the further it is from a cube; past the limit nothing is built.
local function plotCount(x, y, z)
  local limit = sab.plotLimit
  if x > limit[1] or y > limit[2] or z > limit[3] then return math.huge end
  return x * y * z * (1 + (grid.baseCube[grid.Shape()] or 0) * (math.max(x, y, z) / math.max(math.min(x, y, z), 1) - 1))
end

-- The plot's km per axis round a layout's box: a new station finds its place in the plot, a standing one counts from its position,
-- a detached grid stands a cell off the station, on the x or z side that counts least (a pier's lane goes down).
local function plotKm(run, u, S, box)
  local km = {}
  if not (run.detached and run.standing) then
    local faces = S and S.faces
    for i = 1, 3 do
      km[i] = S and needKm(box.max[i], faces and faces.pos[i]) + needKm(-box.min[i], faces and faces.neg[i]) or kmOf(box.max[i] - box.min[i] + 10)
    end
    return km
  end
  local st, least = sab.InPlot(run.standing), nil
  for axis = 1, 3, 2 do
    for side = -1, 1, 2 do
      local n = {}
      for i = 1, 3 do
        local half, at = (box.max[i] - box.min[i]) / 2, (st.min[i] + st.max[i]) / 2
        if i == axis then at = side > 0 and st.max[i] + u[i] + half or st.min[i] - u[i] - half end
        n[i] = kmOf(math.max(st.max[i], at + half)) + kmOf(-math.min(st.min[i], at - half))
      end
      local count = plotCount(n[1], n[2], n[3])
      if not least or count < least then km, least = n, count end
    end
  end
  return km
end

-- *** closing ***
-- A layout that stands a little past a whole kilometre of plot is closed up: the walls and the lid of the block move in to the next
-- lower kilometre, what stood past them comes out and finds a place within. One without a place takes that of others, which
-- look for a new one in their turn. A layout is only ever replaced by one worth more.
local tighten
do
  -- the places looked at whose bodies would have to leave; how much heavier a module gets each time it had to
  local FOUND, OUST_AGAIN = 12, 3

  -- Cross X out while nothing hangs on it, then the one it hung on; those in stay are kept, log lists the others.
  local function prune(g, X, stay, log)
    local R = g.R
    while X and X ~= g.root and X.modules == 0 and not (X.spine or X.outside or X.parent.kind == "existing") and not stay[X] and g.crosses[X.key] do
      local par, arms, n = X.parent, 0, X.node
      for _ in pairs(X.arms) do arms = arms + 1 end
      if arms > (par.kind == "cross" and 1 or 0) then return end
      g.crosses[X.key], g.occ[X.key], g.listN, log[#log + 1] = nil, nil, nil, X
      for x = R * n[1], R * n[1] + R - 1 do
        for y = R * n[2], R * n[2] + R - 1 do
          for z = R * n[3], R * n[3] + R - 1 do g.focc[fkey(g, x, y, z)] = nil end
        end
      end
      for s = 1, 2 do markDirty(g, s, R * n[1], R * n[2], R * n[3], R * n[2] + R - 1, R * n[1] + R - 1, R * n[3] + R - 1) end
      if par.kind == "port" then par.port.used = nil else par.cross.arms[par.di] = nil end
      X = par.kind == "cross" and par.cross or nil
    end
  end

  -- Module rec out of the layout, as if it had never been placed; its place, as commit takes it.
  local function takeOut(g, rec, stay, log)
    local node, pose, at, R, u = rec.node, rec.pose, rec.attach, g.R, g.u
    local f = { R * node[1], R * node[2], R * node[3] }
    for _, off in ipairs(pose.cells) do g.focc[fkey(g, f[1] + off[1], f[2] + off[2], f[3] + off[3])] = nil end
    markDirty(g, 1, f[1] + pose.lo[1], f[2] + pose.lo[2], f[3] + pose.lo[3], f[2] + pose.hi[2], f[1] + pose.hi[1], f[3] + pose.hi[3])
    for _, off in ipairs(pose.ccells) do
      local x, y, z = node[1] + off[1], node[2] + off[2], node[3] + off[3]
      local k, other = key(g, x, y, z), nil
      if g.occ[k] == rec then
        -- another body may stand in the rest of the cross cell
        for i = R * x, R * x + R - 1 do
          for j = R * y, R * y + R - 1 do
            for l = R * z, R * z + R - 1 do other = other or g.focc[fkey(g, i, j, l)] end
          end
        end
        g.occ[k] = other
      end
    end
    for x = math.max(0, rec.t0[1]), math.min(g.sx - 1, rec.t1[1]) do
      for y = math.max(0, rec.t0[2]), rec.t1[2] do
        for z = math.max(0, rec.t0[3]), math.min(g.sz - 1, rec.t1[3]) do
          local k = key(g, x, y, z)
          if not rec.own[k] then g.touched[k] = g.touched[k] > 1 and g.touched[k] - 1 or nil end
        end
      end
    end
    for x = math.max(0, f[1] + pose.ftlo[1]), math.min(g.fx - 1, f[1] + pose.fthi[1]) do
      for y = math.max(0, f[2] + pose.ftlo[2]), f[2] + pose.fthi[2] do
        for z = math.max(0, f[3] + pose.ftlo[3]), math.min(g.fz - 1, f[3] + pose.fthi[3]) do
          local k = fkey(g, x, y, z)
          local L = g.lean[k]
          for i = L and #L or 0, 1, -1 do
            if L[i] == rec then table.remove(L, i) end
          end
          if L then
            g.lean[k] = L[1] and L or nil
            markDirty(g, 3, x, y, z)
          end
        end
      end
    end
    for _, port in ipairs(rec.ports) do
      local L = g.portAt[key(g, port.node[1], port.node[2], port.node[3])]
      for i = #L, 1, -1 do
        if L[i] == port then table.remove(L, i) end
      end
    end
    for _, q in ipairs(pose.odd) do
      local k = spotKey(node[1] * u[1] + q[1], node[2] * u[2] + q[2], node[3] * u[3] + q[3])
      local L = g.spots[k]
      for i = #L, 1, -1 do
        if L[i] == rec then table.remove(L, i) end
      end
      if not L[1] then g.spots[k] = nil end
    end
    for _, list in ipairs({ g.modules, g.dock.bodies }) do
      for i = #list, 1, -1 do
        if list[i] == rec or list[i] == rec.box then table.remove(list, i) end
      end
    end
    if at.kind == "port" then
      at.port.used = nil
    else
      at.cross.arms[at.di], at.cross.modules = nil, at.cross.modules - 1
      prune(g, at.cross, stay, log)
    end
    rec.attach, rec.banned = nil, {}
    local held = {}
    for _, ports in ipairs({ rec.ports, rec.outPorts }) do
      for _, pt in ipairs(ports) do held[pt.name] = pt end
    end
    return { rec = rec, node = node, pose = pose, kind = at.kind, cross = at.cross, module = at.module, port = at.port, di = at.di, ports = held }
  end

  -- What takeOut and prune took out goes back, the last first.
  ---@async
  local function putBack(g, was, log)
    local R = g.R
    for i = #log, 1, -1 do
      local X = log[i]
      local n, par = X.node, X.parent
      g.crosses[X.key], g.occ[X.key], g.listN = X, X, nil
      for x = R * n[1], R * n[1] + R - 1 do
        for y = R * n[2], R * n[2] + R - 1 do
          for z = R * n[3], R * n[3] + R - 1 do g.focc[fkey(g, x, y, z)] = X end
        end
      end
      for s = 1, 2 do markDirty(g, s, R * n[1], R * n[2], R * n[3], R * n[2] + R - 1, R * n[1] + R - 1, R * n[3] + R - 1) end
      if par.kind == "port" then par.port.used = true else par.cross.arms[par.di] = true end
    end
    for i = #was, 1, -1 do commit(g, was[i].rec, was[i]) end
  end

  -- What the searches keep holds while a layout only gains bodies: after some came out nothing is known any more.
  local function forget(g)
    g.memory, g.cells, g.changes, g.listN, g.climb, g.fullTo = {}, {}, { n = 0 }, nil, nil, nil
    for _, X in pairs(g.crosses) do X.shut = nil end
    local D = g.dock
    D.nodes, D.dead, D.ranks = {}, {}, {}
    g.floorOf, g.floor, g.commits = {}, 0, g.commits + 1
  end

  -- After modules came out: the top floor, the sums, every search from the start.
  ---@async
  local function settle(g)
    g.top = g.seedTop
    for _, X in pairs(g.crosses) do g.top = math.max(g.top, X.node[2]) end
    for _, M in ipairs(g.modules) do
      if not M.existing then g.top = math.max(g.top, M.node[2] + math.floor(M.pose.hi[2] / g.R)) end
    end
    forget(g)
    rebuildSums(g)
  end

  -- The modules, docks and crosses that hang on each module and cross.
  ---@async
  local function kidsOf(g)
    local kids, n = {}, 0
    for _, list in ipairs({ g.modules, g.docks, g.crosses }) do
      for _, C in pairs(list) do
        local a = C.attach or C.parent
        local P = a and (a.cross or a.module or a.rec)
        if P then
          kids[P] = kids[P] or {}
          table.insert(kids[P], C)
        end
        n = n + 1
      end
    end
    work(g, n, "close")
    return kids
  end

  -- T and all that hangs on it, T first; nil when something of it has to stay: a dock, a standing body, the root's column.
  local function hangers(g, kids, T)
    local list, i = { T }, 1
    while list[i] do
      local P = list[i]
      if P.existing or P.dock or P == g.root or P.outside or P.spine or P.parent and P.parent.kind == "existing" then return nil end
      for _, C in ipairs(kids[P] or NONE) do list[#list + 1] = C end
      i = i + 1
    end
    return list
  end

  -- The places for rec under the lid others have to leave for, the least volume first: each with what comes out (out), what the place
  -- hangs on (stay).
  ---@async
  local function fitIn(g, rec)
    local R, fx, fz, lid, seq, found, K, most, tests = g.R, g.fx, g.fz, g.R * g.lid, rec.item.seq or math.huge, {}, byArm(g, rec.poses), math.huge, 0
    -- arm di of node: X its cross, or M and pt the module and its port, else cost new crosses away over the flood F
    ---@async
    local function consider(node, di, cost, X, M, pt, F)
      local A, ox, oy, oz = K[di], R * node[1], R * node[2], R * node[3]
      local c = A and A.core
      tests = tests + 1
      if tests > 500 then
        work(g, tests, "fitIn")
        tests = 0
      end
      -- the cells all its poses take are more than any of the places found needs
      if not A or c and most < math.huge and cost + boxSum(g, math.max(0, ox + c[1][1]), math.min(fx - 1, ox + c[2][1]), math.max(0, oy + c[1][2]), oy + c[2][2],
            math.max(0, oz + c[1][3]), math.min(fz - 1, oz + c[2][3])) >= most then return end
      for i = 1, #A do
        local pose = A[i]
        local lo, hi = pose.lo, pose.hi
        local x0, x1, y0, y1, z0, z1 = ox + lo[1], ox + hi[1], oy + lo[2], oy + hi[2], oz + lo[3], oz + hi[3]
        if x0 >= 0 and z0 >= 0 and y0 >= 0 and x1 < fx and z1 < fz and y1 < lid and not (pose.wrap and pt) then
          tests = tests + 1
          local taken = boxSum(g, x0, x1, y0, y1, z0, z1)
          if pose.wrap and taken > 0 then
            taken = taken - boxSum(g, math.max(x0, ox), math.min(x1, ox + R - 1), math.max(y0, oy), math.min(y1, oy + R - 1), math.max(z0, oz), math.min(z1, oz + R - 1), g.csums)
          end
          if taken + cost < most then
            local path = F and pathOf(g, F, node)
            -- a body in the way may leave, nothing else changes
            local yields = taken > 0 or not evaluate(g, node, pose, cost, path, M) and (g.refusal == "boxes meet" or g.refusal == "a cross in the box")
            for k = 2, path and #path or 0 do
              local n = path[k][1]
              if inBox(n[1] - node[1], n[2] - node[2], n[3] - node[3], pose.tlo[1], pose.thi[1], pose.tlo[2], pose.thi[2], pose.tlo[3], pose.thi[3]) then yields = false end
            end
            if yields then
              local e, k = { score = taken + cost, kind = X and "cross" or pt and "port" or "new", node = node, di = di, pose = pose, cost = cost, cells = { x0, x1, y0, y1, z0, z1 },
                path = path, cross = X, module = M, port = pt }, #found + 1
              while k > 1 and found[k - 1].score > e.score do
                found[k] = found[k - 1]
                k = k - 1
              end
              found[k], found[FOUND + 1] = e, nil
              most = found[FOUND] and found[FOUND].score or most
            end
          end
        end
      end
    end
    for _, X in pairs(g.crosses) do
      if not X.outside and (X.seq or 0) <= seq then
        for di = 1, 6 do
          if not X.arms[di] then consider(X.node, di, 0, X) end
        end
      end
    end
    for _, M in ipairs(g.modules) do
      for _, pt in ipairs((M.seq or 0) <= seq and M.ports or NONE) do
        local n, d = pt.node, DIRS[pt.di]
        if not pt.used then consider({ n[1] - d[1], n[2] - d[2], n[3] - d[3] }, pt.di, 0, nil, M, pt) end
      end
    end
    local F = flood(g, 0, g.lid, seq)
    deepen(g, F, g.sx + g.sz + g.tallest)
    for d = 1, F.reach do
      if d >= most then break end
      for i = F.first[d], F.first[d + 1] - 1 do
        local node, back = { F.x[i], F.y[i], F.z[i] }, OPPOSITE[F.from[F.k[i]]]
        for di = 1, 6 do
          if di ~= back then consider(node, di, d, nil, nil, nil, F) end
        end
      end
    end
    work(g, tests, "fitIn")
    local kids, ranked = kidsOf(g), {}
    for _, e in ipairs(found) do
      local out, seen, stay, volume = {}, {}, {}, 0
      local a = e.path and e.path[#e.path][2] or e
      while a do
        local P = a.cross or a.module
        if P then stay[P] = true end
        a = P and (P.parent or P.attach)
      end
      local function leave(T)
        if not out or seen[T] or T == e.cross then return end
        for _, C in ipairs(hangers(g, kids, T) or { g.root }) do
          if C == g.root or stay[C] then
            out = nil
            return
          elseif not seen[C] then
            seen[C], out[#out + 1] = true, C
            -- one that had to leave before weighs more: no two take each other's place in turn
            volume = volume + (C.item and C.volume * (1 + OUST_AGAIN * (C.ousted or 0)) or 0)
          end
        end
      end
      local c, b, u, m = e.cells, e.pose.box, g.u, 2 * LEAN
      for x = c[1], c[2] do
        for y = c[3], c[4] do
          for z = c[5], c[6] do
            local M = g.focc[fkey(g, x, y, z)]
            if M then leave(M) end
          end
        end
      end
      local x, y, z = e.node[1] * u[1], e.node[2] * u[2], e.node[3] * u[3]
      for _, M in ipairs(g.modules) do
        if meets(M, e.module, b.min[1] + x + m, b.max[1] + x - m, b.min[2] + y + m, b.max[2] + y - m, b.min[3] + z + m, b.max[3] + z - m) then leave(M) end
      end
      for _, X in pairs(g.crosses) do
        local n = X.node
        if not X.outside and inBox(n[1] - e.node[1], n[2] - e.node[2], n[3] - e.node[3], e.pose.tlo[1], e.pose.thi[1], e.pose.tlo[2], e.pose.thi[2], e.pose.tlo[3], e.pose.thi[3]) then leave(X) end
      end
      work(g, 20, "fitIn")
      if out and out[1] then
        e.out, e.stay, e.volume = out, stay, volume + e.cost / 2
        ranked[#ranked + 1] = e
      end
    end
    table.sort(ranked, function(p, q)
      if p.volume ~= q.volume then return p.volume < q.volume end
      return p.score < q.score
    end)
    return ranked
  end

  -- The work units of a layout so far.
  local function unitsOf(g)
    local n = 0
    for _, list in ipairs({ g.workBy, g.workTotal }) do
      for _, units in pairs(list) do n = n + units end
    end
    return n
  end

  -- Every module of the list out into places under the lid, the largest first; false when one is left without. ousts: how often one may
  -- take the place of others; most: the layout's work units to give up at.
  ---@async
  local function refill(g, out, ousts, most)
    local count, least, since = 0, math.huge, 0
    while out[1] do
      table.sort(out, function(a, b)
        if a.volume ~= b.volume then return a.volume > b.volume end
        return a.item.seq < b.item.seq
      end)
      local rec = table.remove(out, 1)
      g.floor = 0
      local best = place(g, rec, false, g.short)
      if not best then
        -- on a path of any length
        g.maxPath = g.sx + g.sz + g.tallest
        best = place(g, rec, true)
        g.maxPath = MAX_PATH
      end
      if not best then
        local ranked = fitIn(g, rec)
        count = count + 1
        for _, e in ipairs(count <= ousts and since < grid.closePatience and not (most and unitsOf(g) > most) and ranked or NONE) do
          local was, log = {}, {}
          for i = #e.out, 1, -1 do
            if e.out[i].item then was[#was + 1] = takeOut(g, e.out[i], e.stay, log) end
          end
          rebuildSums(g)
          -- the new path's cells may meet no free connection that came free
          local open = true
          for _, step in ipairs(e.path or NONE) do
            local n, ref = step[1], step[2]
            for di = 1, 6 do
              if di ~= OPPOSITE[ref.kind == "port" and ref.port.di or ref.di] and faceTaken(g, n[1], n[2], n[3], di) then open = false end
            end
          end
          if open and evaluate(g, e.node, e.pose, e.cost, e.path, e.module) then
            best = e
            for i = #was, 1, -1 do
              local M = was[i].rec
              out[#out + 1], M.ousted = M, (M.ousted or 0) + 1
            end
            settle(g)
            break
          end
          putBack(g, was, log)
        end
        if not best then
          out[#out + 1] = rec
          return false
        end
        local waiting = 0
        for _, M in ipairs(out) do waiting = waiting + M.volume end
        since = waiting < least and 0 or since + 1
        least = math.min(least, waiting)
      end
      commit(g, rec, best)
    end
    return true
  end

  local STATE, LISTS = { "focc", "occ", "touched", "crosses" }, { "lean", "portAt", "spots" }
  -- A layout's state, for restore.
  ---@async
  local function snapshot(g)
    local S, n = { recs = {}, arms = {}, top = g.top, lid = g.lid, within = g.within, laneTop = g.laneTop }, 0
    local function copy(t)
      local c = {}
      for k, v in pairs(t) do
        c[k] = v
        n = n + 1
      end
      return c
    end
    for _, name in ipairs(STATE) do S[name] = copy(g[name]) end
    for _, name in ipairs(LISTS) do
      S[name] = {}
      for k, v in pairs(g[name]) do S[name][k] = copy(v) end
    end
    for _, X in pairs(g.crosses) do S.arms[X] = { copy(X.arms), X.modules } end
    for _, M in ipairs(g.modules) do
      local used = {}
      for _, list in ipairs({ M.ports, M.outPorts }) do
        for _, pt in ipairs(list) do used[pt] = pt.used or false end
      end
      S.recs[M] = { M.attach, M.pose, M.node, M.seq, M.box, M.ports, M.outPorts, M.own, M.t0, M.t1, M.inside, used }
    end
    S.modules, S.bodies = copy(g.modules), copy(g.dock.bodies)
    work(g, math.ceil(n / 10), "close")
    return S
  end

  local function restore(g, S)
    for _, list in ipairs({ STATE, LISTS }) do
      for _, name in ipairs(list) do g[name] = S[name] end
    end
    for X, a in pairs(S.arms) do X.arms, X.modules = a[1], a[2] end
    for M, r in pairs(S.recs) do
      M.attach, M.pose, M.node, M.seq, M.box, M.ports, M.outPorts, M.own, M.t0, M.t1, M.inside = unpack(r, 1, 11)
      for pt, used in pairs(r[12]) do pt.used = used or nil end
    end
    g.modules, g.dock.bodies, g.top, g.lid, g.within, g.laneTop = S.modules, S.bodies, S.top, S.lid, S.within, S.laneTop
    -- the sums anew with the next change
    g.sums = nil
    forget(g)
  end

  -- Modules on crosses of their own move to a free arm or connection, or to where fewer new ones do. The crosses saved.
  ---@async
  local function tidy(g)
    local list, saved = {}, 0
    for _, M in ipairs(g.modules) do
      if not M.existing and M.attach.kind == "cross" then list[#list + 1] = M end
    end
    table.sort(list, function(a, b)
      if a.volume ~= b.volume then return a.volume < b.volume end
      return a.item.seq < b.item.seq
    end)
    for _, M in ipairs(list) do
      local X, own, free = M.attach.cross, {}, true
      for _, ports in ipairs({ M.ports, M.outPorts }) do
        for _, pt in ipairs(ports) do free = free and not pt.used end
      end
      -- the crosses that go with it
      while free and X and X ~= g.root and X.modules == (own[1] and 0 or 1) and not (X.spine or X.outside or X.parent.kind == "existing") do
        local arms = X.parent.kind == "cross" and -2 or -1
        for _ in pairs(X.arms) do arms = arms + 1 end
        if arms > 0 then break end
        own[#own + 1], X = X, X.parent.cross
      end
      if own[1] then
        -- the search takes its body for standing, its crosses and connections for gone
        local at
        for i, C in ipairs(g.modules) do at = C == M and i or at end
        table.remove(g.modules, at)
        local function show(on)
          for _, C in ipairs(own) do
            g.crosses[C.key] = on and C or nil
            for di = 0, 6 do stale(g, C.node, di) end
            changed(g, C.node, C.node)
          end
          g.listN = nil
        end
        show(false)
        -- a path of no crosses: free arms and connections alone
        g.maxPath = #own - 1
        local best = place(g, M, true)
        g.maxPath = MAX_PATH
        show(true)
        table.insert(g.modules, at, M)
        local cost = best and (best.kind == "new" and #best.path or 0)
        if cost and cost < #own then
          local log = {}
          local was = takeOut(g, M, NONE, log)
          settle(g)
          if evaluate(g, best.node, best.pose, cost, best.path, best.module) then
            commit(g, M, best)
            saved = saved + #own - cost
          else
            putBack(g, { was }, log)
          end
        end
      end
    end
    return saved
  end

  -- A body in the cells past the block's walls.
  local WALL = { existing = true }
  local function wallIn(g, a, from, to)
    local lo, hi, R = { 0, 0, 0 }, { g.fx - 1, math.ceil(g.R * g.lid) - 1, g.fz - 1 }, g.R
    lo[a], hi[a] = from, to
    for x = lo[1], hi[1] do
      for y = lo[2], hi[2] do
        for z = lo[3], hi[3] do
          local k, c = fkey(g, x, y, z), key(g, math.floor(x / R), math.floor(y / R), math.floor(z / R))
          g.focc[k], g.occ[c] = g.focc[k] or WALL, g.occ[c] or WALL
        end
      end
    end
    markDirty(g, 1, lo[1], lo[2], lo[3], hi[2], hi[1], hi[3])
  end

  -- What a layout counts for with its connectors, its plot count, box and km per axis, and the box of what cannot move.
  ---@async
  local function measure(g, run)
    local kit, S = run.kit, run.seed
    local _, undo = compress(g, kit)
    local n
    n, g.onChain = chainConnectors(g)
    undo()
    g.origin = g.origin or { 0, 0, 0 }
    local D = dockState(g, kit)
    local M, own = { box = layoutBox(D), shift = D.shift }, {}
    for _, rec in ipairs(g.modules) do own[rec.box] = not rec.existing end
    for _, list in ipairs({ D.solid, D.bodies }) do
      for _, b in ipairs(list) do
        if not own[b] and not b.bare and b.fixed ~= false then M.fixed = M.fixed and union(M.fixed, b) or b end
      end
    end
    M.fixed = M.fixed and shifted(M.fixed, D.shift)
    M.km = plotKm(run, kit.cell, S, M.box)
    M.count = plotCount(M.km[1], M.km[2], M.km[3])
    M.worth = M.count + n * grid.connectorKm3
    work(g, #D.solid + #D.bodies, "close")
    return M
  end

  -- The moves that save a kilometre on axis a from side s (1 the low, 2 the high one): { a, s, to, count, fill }, to the last occupancy cell
  -- left open there, fill the share of the cells modules and crosses then take; nil when nothing is saved.
  local function inward(g, run, M, a, s, cells)
    local u, R, open = g.u, g.R, g.within
    local to, km = open[s][a], nil
    repeat
      to = to + (s == 1 and 1 or -1)
      local face = ((s == 1 and to or to + 1) / R - 0.5) * u[a] + M.shift[a]
      if s == 1 and face > M.fixed.min[a] + 1 or s == 2 and face < M.fixed.max[a] - 1 then return nil end
      -- a body may reach EPS out of its cells
      local b = shifted(M.box, { 0, 0, 0 })
      if s == 1 then b.min[a] = math.max(b.min[a], face - EPS * u[a] / R) else b.max[a] = math.min(b.max[a], face + EPS * u[a] / R) end
      km = plotKm(run, u, run.seed, b)
    until km[a] < M.km[a]
    local room, count = 1, plotCount(km[1], km[2], km[3])
    for i = 1, 3 do room = room * (i == a and math.abs(open[3 - s][i] - to) + 1 or open[2][i] - open[1][i] + 1) end
    return count < M.count and { a = a, s = s, to = to, count = count, fill = cells / room } or nil
  end

  -- Closes a finished layout up and saves it connectors.
  ---@async
  function tighten(g, run)
    if not g.root and #g.modules + #g.docks == 0 then return end
    local R, M, tried, before = g.R, measure(g, run), {}, unitsOf(g)
    if not M.fixed then return end
    -- the cells a layout may take without a kilometre more: the whole base, up to the top the plot has room for
    local top = R * (g.top + 1) - 1
    while plotKm(run, g.u, run.seed, union(M.box, { min = M.box.min, max = { M.box.max[1], ((top + 2) / R - 0.5 + EPS / R) * g.u[2] + M.shift[2], M.box.max[3] } }))[2] <= M.km[2] do top = top + 1 end
    g.within = { { 0, 0, 0 }, { g.fx - 1, top, g.fz - 1 } }
    while grid.close do
      local cells, moves = 0, {}
      for _, rec in ipairs(g.modules) do cells = cells + (rec.pose.count or 0) end
      for _, X in pairs(g.crosses) do cells = cells + (X.outside and 0 or R * R * R) end
      for i, e in ipairs({ { 2, 2 }, { 1, 2 }, { 1, 1 }, { 3, 2 }, { 3, 1 } }) do
        local m = inward(g, run, M, e[1], e[2], cells)
        if m and m.fill <= grid.closeFill and not tried[i] then
          m.i, moves[#moves + 1] = i, m
        end
      end
      table.sort(moves, function(p, q)
        if p.count ~= q.count then return p.count < q.count end
        if p.fill ~= q.fill then return p.fill < q.fill end
        return p.i < q.i
      end)
      local e = moves[1]
      if not e or unitsOf(g) - before > grid.closeUnits then break end
      tried[e.i] = true
      -- what stands past the new wall, with all that hangs on it
      local a, open, out, seen, kids = e.a, { { unpack(g.within[1]) }, { unpack(g.within[2]) } }, {}, {}, kidsOf(g)
      open[e.s][a] = e.to
      local function leave(T)
        local list = hangers(g, kids, T)
        for _, P in ipairs(list or NONE) do
          if not seen[P] then seen[P], out[#out + 1] = true, P end
        end
        return list ~= nil
      end
      local movable = true
      for _, rec in ipairs(g.modules) do
        local at = not rec.existing and R * rec.node[a]
        if at and (at + rec.pose.lo[a] < open[1][a] or at + rec.pose.hi[a] > open[2][a]) then movable = leave(rec) and movable end
      end
      for _, X in pairs(g.crosses) do
        local at = R * X.node[a]
        if not (X.outside or X.spine and not g.onChain[X]) and (at < open[1][a] or at + R - 1 > open[2][a]) then movable = leave(X) and movable end
      end
      if movable then
        local kept, list, way = snapshot(g), {}, openAbove(g)
        for i = #out, 1, -1 do
          local rec = out[i]
          if rec.item then
            takeOut(g, rec, NONE, {})
            list[#list + 1] = rec
          end
        end
        for _, rec in ipairs(g.modules) do rec.ousted = 0 end
        for _, rec in ipairs(list) do rec.ousted = 0 end
        g.lid = (open[2][2] + 1) / R
        if a ~= 2 then wallIn(g, a, e.s == 1 and g.within[1][a] or e.to + 1, e.s == 1 and e.to - 1 or g.within[2][a]) end
        g.within = open
        settle(g)
        local n, done = #list, refill(g, list, grid.closeOusts, before + grid.closeUnits)
        local N = done and (not way or openAbove(g)) and measure(g, run)
        local better = N and N.worth < M.worth
        sab.Debug("grid: axis %d closed up from side %d, %.0f%% full: %d modules out, %s, counts for %.0f, before %.0f", a, e.s, 100 * e.fill, n, done and "all placed" or #list .. " without a place",
          N and N.worth or 0, M.worth)
        if better then M, tried = N, {} else restore(g, kept) end
      end
    end
    if grid.tidy then
      local kept = snapshot(g)
      g.lid = (g.within[2][2] + 1) / R
      settle(g)
      local way, saved = openAbove(g), tidy(g)
      local N = saved > 0 and (not way or openAbove(g)) and measure(g, run)
      if N and N.worth < M.worth then M = N else restore(g, kept) end
      sab.Debug("grid: %d crosses saved by other places, counts for %.0f", saved, M.worth)
    end
    for _, t in ipairs({ g.focc, g.occ }) do
      for k, o in pairs(t) do
        if o == WALL then t[k] = nil end
      end
    end
    sab.Debug("grid: closed up in %.3f M units, the pack took %.3f", (unitsOf(g) - before) / 1e6, before / 1e6)
  end
end

-- *** upgrades ***
-- A plan whose kit crosses stand on one lattice (axis-aligned, whole cells apart) seeds the grid: the lattice
-- holding most of them, its block (crosses and modules, columns aside) inside every footprint, every other entry
-- an obstacle. Free arms and free connections ending on a lattice node are the attach points.

local function axisAligned(rows)
  for i = 1, 3 do
    for j = 1, 3 do
      local v = math.abs(rows[i][j])
      if v > 1e-3 and math.abs(v - 1) > 1e-3 then return false end
    end
  end
  return true
end

-- Whether a turned cross still fills the cell u: a Terran one on its side does not.
local function fillsCell(rows, u)
  for i = 1, 3 do
    if math.abs(math.abs(rows[1][i]) * u[1] + math.abs(rows[2][i]) * u[2] + math.abs(rows[3][i]) * u[3] - u[i]) > 1 then return false end
  end
  return true
end

-- Cells a world box reaches more than eps metres into (nil: EPS of the cell), relative to the lattice cross at c0.
local function cellRange(box, c0, u, eps)
  local lo, hi = {}, {}
  for i = 1, 3 do
    local e = eps or EPS * u[i]
    lo[i] = math.floor((box.min[i] - c0[i] + e) / u[i] + 0.5)
    hi[i] = math.floor((box.max[i] - c0[i] - e) / u[i] + 0.5)
  end
  return lo, hi
end

local function onLattice(p, c0, u)
  local r = {}
  for i = 1, 3 do
    local f = (p[i] - c0[i]) / u[i]
    r[i] = math.floor(f + 0.5)
    if math.abs(f - r[i]) * u[i] > 1 then return nil end
  end
  return r
end

-- A plan without kit crosses: the lattice of a cross on a free connection, the one most free connections land
-- on; a cross there must keep clear of every body and approach zone. but: the lattice that has left a bill without a place, one
-- off it with a straight way up out of the station then.
local function looseLattice(run, a, cc, but)
  -- whether a cross with its arms at p, drawn out to height top, keeps clear
  local function clear(p, top)
    local box = { min = { p[1] - a[1], p[2] - a[2], p[3] - a[3] }, max = { p[1] + a[1], math.max(p[2], top) + a[2], p[3] + a[3] } }
    for idx, b in pairs(run.boxes) do
      if hit(box, b) then return false end
      for _, z in ipairs(run.zones[idx] or NONE) do
        if hit(box, z) then return false end
      end
    end
    return true
  end
  local cands, top, u = {}, -math.huge, run.kit.cell
  for _, b in pairs(but and run.boxes or NONE) do top = math.max(top, b.max[2]) end
  for _, f in ipairs(run.conns) do
    local pose = run.poses[f.entryIdx]
    local di = not f.used and pose and axisAligned(pose.rows) and dirIndex(f.dir)
    if di then
      local p = { f.pos[1] + a[1] * f.dir[1], f.pos[2] + a[2] * f.dir[2], f.pos[3] + a[3] * f.dir[3] }
      if clear(p, p[2]) then cands[#cands + 1] = { p = p, idx = f.entryIdx, name = f.name, up = but and not onLattice(p, but.o0, u) and clear(p, top) } end
    end
  end
  table.sort(cands, function(x, y) return x.idx < y.idx or (x.idx == y.idx and x.name < y.name) end)
  local best, most = nil, 0
  for _, A in ipairs(cands) do
    local n = 0
    for _, B in ipairs((A.up or not but) and cands or NONE) do
      if onLattice(B.p, A.p, u) then n = n + 1 end
    end
    if n > most then best, most = A, n end
  end
  if not best then return nil end
  sab.Debug("grid: no kit cross on the plan; %d of %d clear free connections on the lattice of %s's %s", most, #cands, run.macros[best.idx], best.name)
  return { o = best.p, c = { best.p[1] + cc[1], best.p[2] + cc[2], best.p[3] + cc[3] } }
end

-- run.seed for pack, false when the plan has no lattice with a free attach point. loose: the lattice from the
-- free connections (looseLattice, but: not that seed's), every entry an obstacle.
function grid.Seed(run, loose, but)
  run.seed = nil
  local geo, kit = sab.geo, run.kit
  local u, a = kit.cell, kit.arms
  local cs = sab.sizes[kit.cross.macro]
  local cc = cs and { cs.cX, cs.cY, cs.cZ } or { 0, 0, 0 }
  local ids = {}
  for idx in pairs(run.macros) do ids[#ids + 1] = idx end
  table.sort(ids)
  local centres = {}
  for _, idx in ipairs(ids) do
    local pose = run.poses[idx]
    if not loose and run.macros[idx] == kit.cross.macro and pose and axisAligned(pose.rows) and fillsCell(pose.rows, u) and not (run.stacked and run.stackedIdx[idx]) then
      local c = geo.rotate(cc, pose.rows)
      centres[#centres + 1] = { idx = idx, c = { pose.x + c[1], pose.y + c[2], pose.z + c[3] }, o = { pose.x, pose.y, pose.z } }
    end
  end
  local ref, members
  for _, A in ipairs(centres) do
    local list = {}
    for _, B in ipairs(centres) do
      local r = onLattice(B.c, A.c, u)
      if r then list[#list + 1] = { idx = B.idx, r = r } end
    end
    if not members or #list > #members then ref, members = A, list end
  end
  if loose then
    ref, members = looseLattice(run, a, cc, but), {}
    if not ref then
      sab.Debug("grid: no free connection keeps a cross clear of the station")
      return false
    end
  elseif not members then
    sab.Debug("grid: no %s on the plan", kit.cross.macro)
    return false
  end
  local c0 = ref.c
  -- modules, ports and zones count from where the arms meet (the cross's origin), as poses() does
  local o0 = ref.o
  local byEntry = {}
  for _, f in ipairs(run.conns) do
    byEntry[f.entryIdx] = byEntry[f.entryIdx] or {}
    table.insert(byEntry[f.entryIdx], f)
  end
  local S = { c0 = c0, o0 = o0, cc = cc, crosses = {}, row = {}, entries = {}, lo = { math.huge, math.huge, math.huge }, hi = { -math.huge, -math.huge, -math.huge } }
  local attach, cells = 0, {}
  local function block(lo, hi)
    for x = lo[1], hi[1] do
      for y = lo[2], hi[2] do
        for z = lo[3], hi[3] do
          cells[x .. "," .. y .. "," .. z] = true
          local n = { x, y, z }
          for i = 1, 3 do
            if n[i] < S.lo[i] then S.lo[i] = n[i] end
            if n[i] > S.hi[i] then S.hi[i] = n[i] end
          end
        end
      end
    end
  end
  local lattice, docks, rowY = {}, {}, nil
  for _, m in ipairs(members) do lattice[m.idx] = true end
  -- on a stacked station only the lattice's own part sizes the block and offers ports; the stack is an obstacle
  local ownPart = {}
  for _, m in ipairs(members) do ownPart[run.comp[m.idx] or m.idx] = true end
  for _, idx in ipairs(ids) do
    local box, pose, macro = run.boxes[idx], run.poses[idx], run.macros[idx]
    if not lattice[idx] and box and pose then
      -- docks and their approach zones are kept clear to the metre, as the dock stage keeps them
      local column = geo.column(macro)
      local lo, hi = cellRange(box, o0, u, column and 1 or nil)
      local tlo, thi = cellRange(box, o0, u, 2 * LEAN)
      local E = { idx = idx, macro = macro, pos = { pose.x, pose.y, pose.z }, rows = pose.rows, lo = lo, hi = hi, tlo = tlo, thi = thi, box = box, zones = run.zones[idx], ports = {}, spots = {}, zoneCells = {},
        column = column }
      if column then docks[#docks + 1] = box end
      for _, z in ipairs(E.zones or {}) do
        local zlo, zhi = cellRange(z, o0, u, 1)
        E.zoneCells[#E.zoneCells + 1] = { zlo, zhi }
      end
      local own = not run.stacked or ownPart[run.comp[idx] or idx]
      for _, f in ipairs(byEntry[idx] or {}) do
        local di = own and not f.used and dirIndex(f.dir)
        local r = di and onLattice({ f.pos[1] + a[1] * f.dir[1], f.pos[2] + a[2] * f.dir[2], f.pos[3] + a[3] * f.dir[3] }, o0, u)
        if r then
          E.ports[#E.ports + 1] = { name = f.name, r = r, di = di }
          attach = attach + 1
        end
        if not f.used and (column or not r) then E.spots[#E.spots + 1] = { f.pos[1] - o0[1], f.pos[2] - o0[2], f.pos[3] - o0[3] } end
      end
      if own and not (column or IsMacroClass(macro, "connectionmodule")) then block(lo, hi) end
      S.entries[#S.entries + 1] = E
    end
  end
  -- the highest cross with a dock on its down arm stands on the dock row: a pier may hang on a chain below it
  local function carriesDock(m)
    for _, f in ipairs(byEntry[m.idx] or {}) do
      if f.used and dirIndex(f.dir) == 4 then
        local at = { min = { f.pos[1] - 2, f.pos[2] - 2, f.pos[3] - 2 }, max = { f.pos[1] + 2, f.pos[2] + 2, f.pos[3] + 2 } }
        for _, b in ipairs(docks) do if hit(at, b) then return true end end
      end
    end
    return false
  end
  for _, m in ipairs(members) do
    if grid.seedRow and (not rowY or m.r[2] > rowY) and carriesDock(m) then rowY = m.r[2] end
  end
  -- floor 0: the lowest floor a module or a cross over the row reaches; the crosses under it stay the dock stage's
  local floor0 = rowY and math.min(rowY + 1, S.lo[2])
  -- a block with modules, but no free arm or port over the row for the bill's modules: the row is its floor
  local function open(r) return r[2] >= floor0 and not cells[r[1] .. "," .. r[2] .. "," .. r[3]] end
  local grows = true
  for _, it in ipairs(floor0 and S.lo[1] <= S.hi[1] and run.items or NONE) do grows = grows and (it.isConnector or it.column) end
  for _, E in ipairs(grows and NONE or S.entries) do
    for _, p in ipairs(E.column and NONE or E.ports) do grows = grows or open(p.r) end
  end
  for _, m in ipairs(grows and NONE or members) do
    for _, f in ipairs(m.r[2] >= floor0 and byEntry[m.idx] or NONE) do
      local d = not f.used and DIRS[dirIndex(f.dir)]
      grows = grows or d and open({ m.r[1] + d[1], m.r[2] + d[2], m.r[3] + d[3] })
    end
  end
  if not grows then floor0 = nil end
  for _, m in ipairs(members) do
    local X = { idx = m.idx, macro = kit.cross.macro, r = m.r, armNames = {}, used = {} }
    for _, f in ipairs(byEntry[m.idx] or {}) do
      local di = dirIndex(f.dir)
      if di then
        X.armNames[di] = f.name
        if f.used then X.used[di] = true else attach = attach + 1 end
      end
    end
    if floor0 and m.r[2] < floor0 then
      S.row[#S.row + 1] = X
    else
      S.crosses[#S.crosses + 1] = X
      block(m.r, m.r)
    end
  end
  -- docks only: the block opens over the row
  if S.lo[1] > S.hi[1] and S.row[1] then
    local r = S.row[1].r
    block({ r[1], floor0, r[3] }, { r[1], floor0, r[3] })
    S.docksOnly = true
  end
  if attach == 0 or S.lo[1] > S.hi[1] then
    sab.Debug("grid: the lattice of %d %s has no free arm or port", #S.crosses, kit.cross.macro)
    return false
  end
  S.loose = loose
  S.size = { S.hi[1] - S.lo[1] + 1, S.hi[2] - S.lo[2] + 1, S.hi[3] - S.lo[3] + 1 }
  S.cells = 0
  for _ in pairs(cells) do S.cells = S.cells + 1 end
  sab.Debug("grid: upgrade on the lattice of %d of %d crosses, %d other entries, block %d x %d x %d cells, %d attach points",
    #S.crosses, #centres, #S.entries, S.size[1], S.size[2], S.size[3], attach)
  run.seed = S
  return true
end

-- Cross cells whose cross, arms on every face, would come within ZONE_MARGIN of zone Z take no new cross.
local function laneRange(g, Z)
  local u, a, lo, hi = g.u, g.a, {}, {}
  for i = 1, 3 do
    lo[i] = math.floor((Z.min[i] - ZONE_MARGIN - a[i]) / u[i]) + 1
    hi[i] = math.ceil((Z.max[i] + ZONE_MARGIN + a[i]) / u[i]) - 1
  end
  return lo, hi
end

-- The plan's entries in a new grid: the block on floor 0, in the middle of the footprint unless its base says where
-- (S.before), the origin on the lattice.
local function seedGrid(g, S)
  local u = g.u
  local before = S.before or { math.floor((g.sx - S.size[1]) / 2), math.floor((g.sz - S.size[3]) / 2) }
  local d = { before[1] - S.lo[1], -S.lo[2], before[2] - S.lo[3] }
  g.origin = { S.c0[1] - d[1] * u[1], S.c0[2] - d[2] * u[2], S.c0[3] - d[3] * u[3] }
  g.existing, g.zones, g.seedAt = {}, {}, d
  g.at = { S.o0[1] - d[1] * u[1], S.o0[2] - d[2] * u[2], S.o0[3] - d[3] * u[3] }
  for _, E in ipairs(S.crosses) do
    local X = addCross(g, { E.r[1] + d[1], E.r[2] + d[2], E.r[3] + d[3] }, { kind = "existing" })
    X.armNames = E.armNames
    for di in pairs(E.used) do X.arms[di] = true end
    g.existing[X] = { macro = E.macro, placedIdx = E.idx }
    g.root = g.root or X
  end
  -- the dock stage's frame: the root cross's origin at g.origin less its centre offset
  local shift = { S.cc[1] - g.origin[1], S.cc[2] - g.origin[2], S.cc[3] - g.origin[3] }
  local function mark(lo, hi, M)
    local occ, sx, z0, z1 = g.occ, g.sx, math.max(0, lo[3] + d[3]), math.min(g.sz - 1, hi[3] + d[3])
    for x = math.max(0, lo[1] + d[1]), math.min(sx - 1, hi[1] + d[1]) do
      for y = math.max(0, lo[2] + d[2]), hi[2] + d[2] do
        local k = key(g, x, y, z0)
        for _ = z0, z1 do
          if not occ[k] then occ[k] = M end
          k = k + sx
        end
        if z0 <= z1 and y > g.top then g.top = y end
      end
    end
  end
  local R, count = g.R, 0
  -- an approach zone blocks its cells but is no body: a 100 km lane upward must not raise the layout's top
  g.lanes, g.laneTop = {}, S.size[2]
  for _, E in ipairs(S.entries) do g.laneTop = math.max(g.laneTop, E.hi[2] + d[2], E.thi[2] + d[2]) end
  g.laneTop = g.laneTop + 4 * g.tallest + 4
  local function lane(lo, hi, M)
    count = count + claimLane(g, lo, hi, M, 0, g.laneTop)
    if hi[2] > g.laneTop then g.lanes[#g.lanes + 1] = { lo = lo, hi = hi, M = M } end
  end
  for _, E in ipairs(S.entries) do
    local M = { item = { macro = E.macro, placedIdx = E.idx, emitted = true }, node = { 0, 0, 0 }, ports = {}, outPorts = {}, existing = true, column = E.column,
      pose = { pos = { E.pos[1] + shift[1], E.pos[2] + shift[2], E.pos[3] + shift[3] }, rows = E.rows } }
    -- the box in grid metres: node 0 at 0
    M.box = { min = {}, max = {}, stands = true }
    for i = 1, 3 do
      M.box.min[i] = E.box.min[i] - S.o0[i] + d[i] * u[i]
      M.box.max[i] = E.box.max[i] - S.o0[i] + d[i] * u[i]
    end
    g.own = g.own and union(g.own, M.box) or M.box
    -- in occupancy cells: the claim (docks to the metre, as the cross cells), the cells entered past LEAN
    local flo, fhi, ftlo, fthi = {}, {}, {}, {}
    for i = 1, 3 do
      local h = u[i] / R
      local e = E.column and 1 or EPS * h
      flo[i], fhi[i] = math.floor((M.box.min[i] + e) / h + R / 2), math.floor((M.box.max[i] - e) / h + R / 2)
      ftlo[i], fthi[i] = math.floor((M.box.min[i] + LEAN) / h + R / 2), math.floor((M.box.max[i] - LEAN) / h + R / 2)
    end
    mark(E.lo, E.hi, M)
    count = count + claimCells(g, flo, fhi, M)
    for _, zc in ipairs(E.zoneCells) do
      lane({ zc[1][1] + d[1], zc[1][2] + d[2], zc[1][3] + d[3] }, { zc[2][1] + d[1], zc[2][2] + d[2], zc[2][3] + d[3] }, M)
    end
    local own = {}
    for _, pt in ipairs(E.ports) do
      local n = { pt.r[1] + d[1], pt.r[2] + d[2], pt.r[3] + d[3] }
      local inside = n[1] >= 0 and n[1] < g.sx and n[3] >= 0 and n[3] < g.sz and n[2] >= 0
      local list = inside and M.ports or M.outPorts
      local port = { name = pt.name, node = n, di = pt.di }
      list[#list + 1] = port
      if inside then
        local k = key(g, n[1], n[2], n[3])
        own[k] = true
        g.portAt[k] = g.portAt[k] or {}
        table.insert(g.portAt[k], port)
      end
    end
    for _, p in ipairs(E.spots) do addSpot(g, spotKey(p[1] + d[1] * u[1], p[2] + d[2] * u[2], p[3] + d[3] * u[3]), M) end
    local t0 = { E.tlo[1] + d[1], E.tlo[2] + d[2], E.tlo[3] + d[3] }
    local t1 = { E.thi[1] + d[1], E.thi[2] + d[2], E.thi[3] + d[3] }
    markTouched(g, t0, t1, own)
    markLean(g, ftlo, fthi, flo, fhi, M)
    for _, z in ipairs(E.zones or {}) do
      local Z = shifted(z, shift)
      g.zones[#g.zones + 1] = Z
      lane(laneRange(g, Z))
    end
    g.modules[#g.modules + 1] = M
  end
  g.free = S.size[2] - 1
  g.seeded = true
  work(g, math.floor(count * 4 / 3), "seed")
end

-- The standing dock row joins the dock stage: free arms take the next docks, chains and, over a docks-only plan, the block.
local function seedRow(g, S)
  local d = g.seedAt
  for _, E in ipairs(S.row) do
    local X = addOutsideCross(g, { E.r[1] + d[1], E.r[2] + d[2], E.r[3] + d[3] }, { kind = "existing" })
    X.armNames = E.armNames
    for di in pairs(E.used) do X.arms[di] = true end
    if S.docksOnly then X.arms[3] = E.used[3] end
    g.existing[X] = { macro = E.macro, placedIdx = E.idx }
    g.root = g.root or X
  end
end

-- An empty layout frame of the footprint: the seed's entries, the dock state, a new station's spine.
local function frame(kit, sx, sz, tallest, seed, R, rootY, pierItem, short)
  local g = { short = short, u = kit.cell, a = kit.arms, R = R, sx = sx, sz = sz, fx = R * sx, fz = R * sz, tallest = tallest, rootY = rootY or 0, pierItem = pierItem, occ = {}, focc = {}, dirty = {},
    crosses = {}, crossN = 0, cells = {}, memory = {}, changes = { n = 0 }, modules = {}, touched = {}, lean = {}, portAt = {}, spots = {}, top = 0, lid = math.huge, lidRises = 0, floor = 0, floorOf = {}, free = 0, workBy = {}, workTotal = {}, whyTotal = {}, climbs = 0, frames = 0, newCrosses = 0, maxPath = MAX_PATH, shortHits = 0, banned = 0, failed = {}, dockLost = {}, commits = 0, laneRefused = 0,
    started = getElapsedTime() }
  if seed then seedGrid(g, seed) end
  dockInit(g, kit)
  if seed then seedRow(g, seed) end
  -- the crosses that stand count for the plot too
  for X in pairs(g.existing or NONE) do
    local b = shifted(g.dock.crossBox, { X.node[1] * g.u[1], X.node[2] * g.u[2], X.node[3] * g.u[3] })
    g.own = g.own and union(g.own, b) or b
  end
  g.faces = seed and seed.faces
  if g.own then g.own = shifted(sab.InPlot(shifted(g.own, g.at)), { -g.at[1], -g.at[2], -g.at[3] }) end
  -- a standing dock under the block or past the footprint, a strut of the row, a module leaning out have no occupancy cell
  -- there: the dock stage tests their bodies
  for _, M in ipairs(g.modules) do
    if M.existing and (M.column or grid.rowLean and leansOut(g, M.box, 0, 0, 0, LEAN)) then g.dock.bodies[#g.dock.bodies + 1] = M.box end
  end
  if pierItem and not g.root then spine(g) end
  g.seedTop = g.top
  return g
end

-- The bill's docks the faces outside the block take, per macro: the root pier, the build modules, every other pier,
-- then every dock area, on an empty frame (chains to any floor cell, or none with grid.roomChains off: an upper
-- bound); a macro's first miss ends its count, a miss commits nothing.
---@async
local function dockRoom(kit, base, sx, sz, tallest, seed, R, rootY, pierItem, progress)
  local g = frame(kit, sx, sz, tallest, seed, R, rootY, pierItem)
  if grid.roomChains then
    -- a cross with a free down arm on every free floor cell: chains as in the pack, entries anywhere under the block; beside
    -- a standing block only where a way of crosses leads, lanes may wall a corner of the base in
    g.maxPath = math.huge
    local way = seed and grid.openRow and distances(g, 0, g.top + g.tallest, math.huge)
    -- no way down at all: the pack takes a detached grid, the docks count on the whole base
    if way and not next(way) then way = nil end
    for x = 0, sx - 1 do
      for z = 0, sz - 1 do
        local k = key(g, x, 0, z)
        if not g.occ[k] and (not way or way[k]) then addCross(g, { x, 0, z }, { kind = "room" }) end
      end
    end
  else
    g.roomOnly = true
  end
  -- [macro .. face]: the spot of the macro's last fit there; nothing placed here frees a spot, so earlier ones stay refused
  g.dock.resume = {}
  local fit, missed, hints = {}, {}, {}
  local function passOf(it)
    return it == pierItem and 1 or IsMacroClass(it.macro, "buildmodule") and 2 or IsMacroClass(it.macro, "pier") and 3 or 4
  end
  for pass = 1, 4 do
    for _, b in ipairs(base) do
      local macro = b.dock and b.item.macro
      local here = macro and passOf(b.item) == pass
      if here and progress then progress.dock = progress.dock + 1 end
      if here and not missed[macro] then
        g.why = {}
        local best = dockPlace(g, b.item)
        if best then
          dockCommit(g, { item = b.item }, best)
          fit[macro] = (fit[macro] or 0) + 1
          hints[b.item] = best
        else
          missed[macro] = true
        end
      end
    end
  end
  -- the poses are built once a session: what the ranking spends does not hang on whether they were
  local units = 0
  for _, by in ipairs({ g.workBy, g.workTotal }) do
    for tag, n in pairs(by) do units = units + (tag == "poses" and 0 or n) end
  end
  return { fit = fit, hints = hints, poses = g.dock.poses, bound = g.dock.bound, faced = g.dock.faced, frames = g.frames, units = units, box = g.dock.all, origin = g.origin }
end

-- One layout of every module at the current weights. R: occupancy cells per cross cell; rootY: the root cross's floor; room:
-- dockRoom's result, docks past its counts left out; lid: the floors modules keep to while they can; beaten: stops one that cannot win;
-- close: what a finished one goes through.
---@async
local function layout(kit, base, sx, sz, tallest, progress, seed, R, rootY, pierItem, short, cap, room, lid, beaten, close)
  local g = frame(kit, sx, sz, tallest, seed, R, rootY, pierItem, short)
  local seenTop, seenFailed = g.top, 0
  g.lid = lid and math.max(lid, g.top + 1) or math.huge
  rebuildSums(g)
  local cut = {}
  if room then
    g.dock.poses, g.dock.bound, g.frames, g.hints = room.poses, grid.openRow and room.bound or g.dock.bound, room.frames, room.hints
    for k in pairs(room.faced) do g.dock.faced[k] = true end
    local kept, over = {}, {}
    for _, b in ipairs(base) do
      local macro = b.dock and not IsMacroClass(b.item.macro, "buildmodule") and b.item.macro
      if macro then
        kept[macro] = (kept[macro] or 0) + 1
        if kept[macro] > (room.fit[macro] or 0) then
          cut[b] = true
          over[macro] = (over[macro] or 0) + 1
        end
      end
    end
    for macro in pairs(over) do
      sab.Debug("grid: footprint %d x %d: the faces outside the block take %d of %d %s", sx, sz, room.fit[macro] or 0, kept[macro], macro)
    end
  end
  -- a dock without a place is tried again after its turn's last module, on the tree that turn grew; room.own: the docks
  -- first, each at the room check's place for it, one without after all
  local order, late, retried, slot = {}, {}, {}, 0
  local first = room and room.own
  for _, b in ipairs(base) do
    local list = first and not b.dock and late or order
    list[#list + 1] = b
  end
  for _, b in ipairs(late) do order[#order + 1] = b end
  while slot < #order do
    slot = slot + 1
    local b = order[slot]
    progress.module = math.min(slot, #base)
    local rec = { item = b.item, poses = b.poses, volume = b.volume }
    g.why = {}
    local best
    if b.dock then
      local D = g.dock
      if not retried[b] then D.total = D.total + 1 end
      phase("dock")
      local hint, seq = g.hints and g.hints[b.item], b.item.seq or math.huge
      local own = first and hint
      best = not cut[b] and dockPlace(g, b.item, own) or nil
      if own and not best and hint.spot and openRow(g, seq, hint.spot) then best = dockPlace(g, b.item, own) end
      local last = slot
      while not best and not cut[b] and not retried[b] and order[last + 1] and (base.mixed or first or (order[last + 1].item.turn or 0) == (b.item.turn or 0)) do last = last + 1 end
      if not best and not cut[b] and last == slot then
        if own then best = dockPlace(g, b.item) end
        if not best and openRow(g, seq) then best = dockPlace(g, b.item) end
        -- no chain leaves the entries there are: one more at the room check's place for it
        if not best and hint and hint.spot and not own and openRow(g, seq, hint.spot) then best = dockPlace(g, b.item) end
      end
      if not best and last > slot then
        retried[b] = true
        table.insert(order, last + 1, b)
        sab.Trace("grid: %s tried again after its turn's last module", b.item.macro)
      elseif best then
        dockCommit(g, rec, best)
        if best.stack then
          sab.Trace("grid: %s stacked on %s (%s on %s, roll %.0f), no cross", b.item.macro, best.stack.item.macro, best.own, best.conn, math.deg(best.roll))
        else
          sab.Trace("grid: %s on face %d at %d %d %d arm %d, %d new crosses", b.item.macro, best.face, best.node[1], best.node[2], best.node[3], best.di, best.path and #best.path or 0)
        end
      else
        g.failed[#g.failed + 1] = b.item.macro
        g.dockLost[b.item] = true
        g.missed = g.missed or hint ~= nil and not cut[b]
        D.failed = D.failed + 1
        if not cut[b] then
          local why = {}
          for k, v in pairs(g.why) do why[#why + 1] = string.format("%s %d", k, v) end
          table.sort(why)
          sab.Debug("grid: no place for %s outside the block: %d poses, %s", b.item.macro, #(D.poses[b.item.macro] or NONE), table.concat(why, ", "))
        end
      end
      best = true
    else
      best = findPlace(g, rec)
    end
    if not best then
      -- last resort: a path as long as the way out needs, then on the tree of any item up to its turn's end
      -- (emit places such a parent first)
      g.maxPath = g.sx + g.sz + g.tallest
      best = findPlace(g, rec)
      if not best and b.turnEnd and b.turnEnd > (rec.item.seq or 0) then
        rec.seqLimit = b.turnEnd
        best = findPlace(g, rec)
        rec.seqLimit = nil
        if best then g.relaxed = (g.relaxed or 0) + 1 end
      end
      g.maxPath = MAX_PATH
    end
    if best == true then
      -- a dock, done above
    elseif best then
      phase("commit")
      commit(g, rec, best)
      sab.Trace("grid: %s on %s at %d %d %d, %d cells, cost %d", rec.item.macro, best.kind, best.node[1], best.node[2], best.node[3], best.pose.count, best.kind == "new" and #best.path or 0)
    else
      g.failed[#g.failed + 1] = rec.item.macro
      local why = {}
      for k, v in pairs(g.why) do why[#why + 1] = string.format("%s %d", k, v) end
      table.sort(why)
      sab.Debug("grid: cost %g: no place for %s (bill %s): %d poses, top %d, floor %d, way up %s, from its tree %s; %s", W_COST, rec.item.macro,
        tostring(rec.item.seq), #rec.poses, g.top, g.floor, tostring(openAbove(g)), tostring(keepsAccess(g, NO_PLACEMENT, rec.item.seq)), table.concat(why, ", "))
    end
    -- the next item starts at the lowest floor that still has a free cell; a full one stays full
    g.floor = g.fullTo or 0
    while g.floor < g.top do
      local open = false
      for x = 0, g.sx - 1 do
        for z = 0, g.sz - 1 do
          if not g.occ[key(g, x, g.floor, z)] then open = true break end
        end
        if open then break end
      end
      if open then break end
      g.floor = g.floor + 1
    end
    g.fullTo = g.floor
    if beaten and (g.top > seenTop or #g.failed > seenFailed) then
      seenTop, seenFailed = g.top, #g.failed
      if beaten(g) then
        g.over = true
        sab.Debug("grid: footprint %d x %d stopped at item %d of %d, top %d, %d left out: %s", g.sx, g.sz, math.min(slot, #base), #base, g.top, #g.failed, g.high and "over the plot limit" or "the best stays ahead")
        for t, n in pairs(g.workBy) do g.workTotal[t] = (g.workTotal[t] or 0) + n end
        return g
      end
    end
    -- a short pack this far over the estimate loses to the plain one: stop it here
    if cap and g.top > cap then
      g.over = true
      sab.Debug("grid: footprint %d x %d, short paths: top %d passes the cap %d at item %d of %d, %d frames, %.1f s",
        g.sx, g.sz, g.top, cap, math.min(slot, #base), #base, g.frames, getElapsedTime() - g.started)
      return g
    end
  end
  if close and #g.failed == 0 then close(g) end
  local crosses = 0
  for _ in pairs(g.crosses) do crosses = crosses + 1 end
  g.saved = compress(g, kit)
  g.connectors, g.onChain = chainConnectors(g)
  -- the used box, in cross cells
  local lo, hi, modCells = { math.huge, math.huge, math.huge }, { -1, -1, -1 }, 0
  for k in pairs(g.focc) do
    local x, y, z = k % g.fx, math.floor(k / (g.fx * g.fz)), math.floor(k / g.fx) % g.fz
    if x < lo[1] then lo[1] = x end
    if x > hi[1] then hi[1] = x end
    if y < lo[2] then lo[2] = y end
    if y > hi[2] then hi[2] = y end
    if z < lo[3] then lo[3] = z end
    if z > hi[3] then hi[3] = z end
  end
  for _, M in ipairs(g.modules) do modCells = modCells + (M.pose.count or 0) / (R * R * R) end
  g.used = { (hi[1] - lo[1] + 1) / R, (hi[2] - lo[2] + 1) / R, (hi[3] - lo[3] + 1) / R }
  g.box = g.used[1] * g.used[2] * g.used[3]
  g.cost = W_COST
  local D = g.dock
  g.dockFailed, g.dockTotal = D.failed, D.total
  sab.Debug("grid: footprint %d x %d, cost %g: %d placed, %d failed, connectors %d (%d crosses, %d saved by struts, %d places on a short path), used %.1f x %.1f x %.1f km, module cells %.0f%%, %d placements refused for closing the way up, %d on a later item's tree, %d poses at an approach zone, %d of %d docks on the row, %d row crosses, %d frames, %.1f s",
    g.sx, g.sz, W_COST, #g.modules + #g.docks, #g.failed, g.connectors, crosses, g.saved, g.shortHits, g.used[1] * g.u[1] / 1000, g.used[2] * g.u[2] / 1000, g.used[3] * g.u[3] / 1000,
    100 * modCells / g.box, g.banned, g.relaxed or 0, g.laneRefused, D.total - D.failed, D.total, D.newCrosses, g.frames, getElapsedTime() - g.started)
  local units, names = {}, {}
  for t, u in pairs(g.workBy) do g.workTotal[t] = (g.workTotal[t] or 0) + u end
  for t, u in pairs(g.workTotal) do names[#names + 1] = t units[t] = u end
  table.sort(names, function(a, b) return units[a] > units[b] end)
  for i, t in ipairs(names) do names[i] = string.format("%s %.2f M", t, units[t] / 1e6) end
  sab.Debug("grid: work units by caller: %s", table.concat(names, ", "))
  local whys, refused = {}, 0
  for why, k in pairs(g.whyTotal) do whys[#whys + 1] = why refused = refused + k end
  table.sort(whys, function(a, b) return g.whyTotal[a] > g.whyTotal[b] end)
  for i, why in ipairs(whys) do whys[i] = string.format("%s %d", why, g.whyTotal[why]) end
  sab.Debug("grid: pose evaluations: %d, %d refused, way up by a climb %d times: %s",
    math.floor((g.workTotal.evaluate or 0) / 15), refused, g.climbs, table.concat(whys, ", "))
  return g
end

-- A layout's worth to the search of cube and box: what its plot counts for, a connector as grid.connectorKm3 km3 of it.
local function worth(g) return g.plotCount + g.connectors * grid.connectorKm3 end

-- Fewest failed modules, then cube and box by their worth; "long" by the lower of two layouts over a floor apart, then fewest
-- connectors, then the smallest box.
local function better(a, b)
  if not b then return true end
  if a.left ~= b.left then return a.left < b.left end
  if a.plotCount and b.plotCount then
    local wa, wb = worth(a), worth(b)
    if wa ~= wb then return wa < wb end
    return a.boxKm3 < b.boxKm3
  end
  if math.abs(a.top - b.top) > 1 then return a.top < b.top end
  if a.connectors ~= b.connectors then return a.connectors < b.connectors end
  return a.box < b.box
end

local AXIS_NAMES = { "x", "y", "z" }

-- Where a detached layout stands, and the work units that took: out along the axis that grows the plot least, its bodies, its zones
-- and its free root clear of the station. km: the plot's per axis; nil when every side is blocked.
---@async
local function beside(g, D, run)
  local u, limit = g.u, sab.plotLimit
  local cap = math.max(limit[1], limit[2], limit[3]) * 1000
  local st, zones, seen = run.standing, {}, {}
  for _, list in pairs(run.zones) do
    for _, z in ipairs(list) do
      local k = string.format("%.0f %.0f %.0f %.0f %.0f %.0f", z.min[1], z.min[2], z.min[3], z.max[1], z.max[2], z.max[3])
      if not seen[k] then
        seen[k] = true
        zones[#zones + 1] = z
      end
    end
  end
  if not st then return nil, 0 end
  local keep = { min = { st.min[1] - u[1], st.min[2] - u[2], st.min[3] - u[3] }, max = { st.max[1] + u[1], st.max[2] + u[2], st.max[3] + u[3] } }
  local R = SNAP_REACH
  local reach = { min = { st.min[1] - R, st.min[2] - R, st.min[3] - R }, max = { st.max[1] + R, st.max[2] + R, st.max[3] + R } }
  local n = g.root and g.root.node
  local root = g.rootPier and g.rootPier.body or n and shifted(D.crossBox, { n[1] * u[1], n[2] * u[2], n[3] * u[3] })
  local bodies, L, units = {}, nil, 0
  for _, list in ipairs({ D.solid, D.bodies }) do
    for _, b in ipairs(list) do
      bodies[#bodies + 1] = b
      L = L and union(L, b) or b
    end
  end
  -- nothing found a place
  if not L then return nil, units end
  ---@async
  local function clear(o)
    local tests = math.ceil((#bodies * (#zones + 1) + #D.zones) / 6)
    units = units + tests
    work(g, tests, "detach")
    if root and hit(shifted(root, o), reach) then return false, "the root in snap reach" end
    for _, b in ipairs(bodies) do
      local s = shifted(b, o)
      if hit(s, keep) then return false, "a body at the station" end
      for _, z in ipairs(zones) do if nearZone(s, z) then return false, "a body in a station zone" end end
    end
    for _, z in ipairs(D.zones) do if hit(shifted(z, o), keep) then return false, "an own zone at the station" end end
    return true
  end
  -- centred on the station, across the side moved in between the plot's faces that stand where it fits there
  local stands = sab.InPlot(st)
  local mid, base, faces = {}, {}, sab.PlotFaces(stands)
  for i = 1, 3 do
    mid[i] = (st.min[i] + st.max[i]) / 2 - (L.min[i] + L.max[i]) / 2
    local lo, hi = 10 - faces.neg[i] * 1000 - L.min[i], faces.pos[i] * 1000 - 10 - L.max[i]
    base[i] = lo <= hi and math.max(lo, math.min(hi, mid[i])) or mid[i]
  end
  local best
  -- below or above: clear of approach lanes that block every side
  for _, side in ipairs({ { 1, 1 }, { 1, -1 }, { 3, 1 }, { 3, -1 }, { 2, -1 }, { 2, 1 } }) do
    local i, s = side[1], side[2]
    -- from the boxes just apart on the axis, outward until clear
    local t = (L.max[i] - L.min[i] + keep.max[i] - keep.min[i]) / 2
    local o = { base[1], base[2], base[3] }
    o[i] = mid[i] + s * t
    local ok, why = clear(o)
    while t <= cap and not ok do
      t = t + u[i] / 4
      o[i] = mid[i] + s * t
      ok, why = clear(o)
    end
    if t > cap then
      sab.Debug("grid: detached layout %s%s blocked up to the plot cap: %s", s > 0 and "+" or "-", AXIS_NAMES[i], why)
    else
      local f = sab.PlotFaces(union(stands, shifted(L, o)))
      local km3 = f.uncapped[1] * f.uncapped[2] * f.uncapped[3]
      local fits = f.uncapped[1] <= limit[1] and f.uncapped[2] <= limit[2] and f.uncapped[3] <= limit[3]
      if not best or (fits and not best.fits) or (fits == best.fits and km3 < best.km3) then
        best = { o = o, km3 = km3, km = f.uncapped, fits = fits, axis = i, side = s, t = t }
      end
    end
  end
  return best, units
end

-- The kept detached layout moves to its place; false without one.
---@async
local function detach(g, D, run)
  if not run.standing then return true end
  local best = g.side or beside(g, D, run)
  if not best then return false end
  local delta = { best.o[1] - D.shift[1], best.o[2] - D.shift[2], best.o[3] - D.shift[3] }
  for i = 1, 3 do
    g.origin[i] = g.origin[i] + delta[i]
    D.shift[i] = best.o[i]
  end
  for _, it in ipairs(run.items) do
    if it.free and it.pos then it.pos = { x = it.pos.x + delta[1], y = it.pos.y + delta[2], z = it.pos.z + delta[3] } end
  end
  sab.Debug("grid: detached layout %s%s, %.1f km off the station's centre, plot %d km3", best.side > 0 and "+" or "-",
    AXIS_NAMES[best.axis], best.t / 1000, best.km3)
  return true
end

-- The pack items a cross { cell, arms } gives no pose (the packer hangs them outside the grid): count, macros.
function grid.Misfits(cross, items, R)
  local probe, fits, n, names = { u = cross.cell, a = cross.arms, R = R or grid.subdivide }, {}, 0, {}
  for _, it in ipairs(items) do
    local m = it.macro
    if not it.isConnector and not it.column and sab.macroConns[m] and sab.sizes[m] and not IsMacroClass(m, "buildmodule") then
      if fits[m] == nil then
        fits[m] = #buildPoses(probe, m, false, true, true) > 0
        if not fits[m] then names[#names + 1] = m end
      end
      if not fits[m] then n = n + 1 end
    end
  end
  return n, names
end

-- The mean of count(floors) over the floors a pack takes: want of them, spread by grid.floorSpread, least at least.
local function meanCount(count, want, least)
  local floors, sum, last = least, 0, 0
  while true do
    local share, c = 1 / (1 + (want / (floors + 0.5)) ^ grid.floorSpread), count(floors)
    if share > 0.95 or c == math.huge then return sum + (1 - last) * c end
    sum, last, floors = sum + (share - last) * c, share, floors + 1
  end
end

-- The bases for the block, { x, z, want, extra, floors, rootY, tall, count, plain }, the least plot first, in turn with the docks (count) and
-- without (plain): sides that fill their plot km, square up to grid.baseRatio, and per side the partner nearest to a square; behind
-- them (extra) every pair up to grid.aimApart km apart. want: the floors a pack is expected to take. modules: how many the bill has.
local function bases(run, u, claimed, minSide, S, deepest, modules)
  local ratio, cap = grid.baseRatio[grid.Shape()] or 1, sab.plotLimit
  -- the docks under the block, their one approach direction down, else flat: the longest, the deepest with its row cell and
  -- the base cells they take together, the standing ones' too
  local long, band, row, lying = 0, 0, 0, {}
  local function lies(macro)
    local d, s = lying[macro], sab.sizes[macro]
    if not d and s then
      local down
      for _, z in ipairs(sab.geo.zoneBoxes(macro, { 0, 0, 0 }, IDENTITY)) do
        local di = dirIndex(z.dir) or 3
        down = (not down or down == di) and di or 3
      end
      local e, i = { 2 * s.maxX, 2 * s.maxY, 2 * s.maxZ }, axisOf(down or 3)
      local a, b = e[i % 3 + 1], e[(i + 1) % 3 + 1]
      a, b = math.min(a, b), math.max(a, b)
      d = { long = b, deep = u[2] + e[i], cells = math.max(1, math.ceil(a / u[1] - EPS)) * math.max(1, math.ceil(b / u[3] - EPS)) }
      lying[macro] = d
    end
    return d
  end
  for _, it in ipairs(run.items) do
    local d = not it.isConnector and (it.column or IsMacroClass(it.macro, "buildmodule")) and lies(it.macro)
    if d then long, band, row = math.max(long, d.long), math.max(band, d.deep), row + d.cells end
  end
  local own
  for _, E in ipairs(S and S.entries or NONE) do
    own = own and union(own, E.box) or E.box
    local d = E.column and lies(E.macro)
    if d then row = row + d.cells end
  end
  own = own and sab.InPlot(own)
  -- km of the plot on axis i for the block's cells from first (lattice) on: a new station finds its place in the plot
  local function km(i, first, count, under, least)
    if not S then return kmOf(math.max(count * u[i] + under, least) + 10) end
    local lo = S.o0[i] + (first - 0.5) * u[i]
    local hi = lo + count * u[i]
    lo = lo - under
    if own then lo, hi = math.min(lo, own.min[i]), math.max(hi, own.max[i]) end
    return needKm(hi, S.faces and S.faces.pos[i]) + needKm(-lo, S.faces and S.faces.neg[i])
  end
  -- the cells of a side before a standing block: where the side takes the fewest km, nearest to its middle
  local function before(i, count)
    local free, at, fewest = S and count - S.size[i] or 0, 0, math.huge
    for n = 0, free do
      local k = km(i, S and S.lo[i] - n or 0, count, 0, 0)
      if k < fewest or k == fewest and math.abs(2 * n - free) < math.abs(2 * at - free) then at, fewest = n, k end
    end
    return at
  end
  local function side(i, count, least)
    return km(i, S and S.lo[i] - before(i, count) or 0, count, 0, least)
  end
  local function stops(i)
    local list, count = {}, math.max(minSide, S and S.size[i] or 0)
    while true do
      local k = side(i, count, 0)
      if k > cap[i] and list[1] then return list end
      local last = list[#list]
      if last and last.km == k then last.count = count else list[#list + 1] = { count = count, km = k } end
      count = count + 1
    end
  end
  local xs, zs = stops(1), stops(3)
  local function nearest(list, len, cell)
    local best
    for _, e in ipairs(list) do
      if not best or math.abs(e.count * cell - len) < math.abs(best.count * cell - len) then best = e end
    end
    return best
  end
  local out = {}
  for _, x in ipairs(xs) do
    for _, z in ipairs(zs) do
      local X, Z = x.count * u[1], z.count * u[3]
      local usual = math.max(X, Z) <= ratio * math.min(X, Z) + 1 or nearest(zs, X, u[3]) == z or nearest(xs, Z, u[1]) == x
      if usual or math.abs(x.km - z.km) <= grid.aimApart then
        local floors = math.max(math.ceil(grid.baseFloors[1] * claimed / (x.count * z.count) + grid.baseFloors[2]), S and S.size[2] or 1)
        -- docks a base has no room for under it stand out at its sides
        local wider = grid.rowFill and math.max(1, math.sqrt(row / (grid.rowFill * x.count * z.count))) or 1
        local high = km(2, S and S.lo[2] or 0, floors, band, 0)
        out[#out + 1] = { x.count, z.count, want = (claimed + grid.aimCrosses * modules) / (grid.aim * x.count * z.count), extra = not usual, floors = floors, tall = floors * u[2] > grid.baseTall * math.sqrt(X * Z), before = S and { before(1, x.count), before(3, z.count) },
          rootY = grid.rootShare and math.min(deepest, math.floor(floors * grid.rootShare)) or deepest,
          count = plotCount(side(1, math.ceil(x.count * wider - EPS), 0), high, side(3, math.ceil(z.count * wider - EPS), long)),
          plain = plotCount(side(1, x.count, 0), high, side(3, z.count, long)) }
      end
    end
  end
  local function sorted(list, by)
    table.sort(list, function(a, b)
      if a.tall ~= b.tall then return b.tall end
      if a[by] ~= b[by] then return a[by] < b[by] end
      if a[1] * a[2] ~= b[1] * b[2] then return a[1] * a[2] > b[1] * b[2] end
      return a[1] < b[1]
    end)
    return list
  end
  local list, seen = {}, {}
  for pass = 1, 2 do
    local plain, own = {}, {}
    for _, e in ipairs(out) do
      if e.extra == (pass == 2) then plain[#plain + 1], own[#own + 1] = e, e end
    end
    sorted(plain, "plain")
    sorted(own, "count")
    for i = 1, #own do
      for _, e in ipairs({ plain[i], own[i] }) do
        if not seen[e] then
          seen[e] = true
          list[#list + 1] = e
        end
      end
    end
  end
  return list
end

-- The pack's inputs from the run's items, kit and seed: the base list (each item's poses and volume, docks by body
-- volume), the estimated side, the footprint shapes, the floors, the root floor.
---@async
local function prepare(run)
  local kit = run.kit
  local probe = { u = kit.cell, a = kit.arms, R = run.subdivide or grid.subdivide, workBy = {}, workTotal = {} }
  local base, cells, spanXZ, tallest, below, longest, byMacro, turnEnd = {}, 0, 1, 1, 0, 0, {}, {}
  -- the box of all that stands (plotKm)
  run.standing = nil
  for _, b in pairs(run.boxes or NONE) do run.standing = run.standing and union(run.standing, b) or b end
  for i, it in ipairs(run.items) do turnEnd[it.turn or 0] = i end
  for i, it in ipairs(run.items) do
    it.gridRec, it.seq = nil, i
    if not it.isConnector and not it.column and not IsMacroClass(it.macro, "buildmodule") then
      local m = byMacro[it.macro]
      if not m then
        local ps, minCells, minSpan = poses(probe, it.macro, true, true), math.huge, math.huge
        for _, p in ipairs(ps) do
          local v = p.count / (probe.R * probe.R * probe.R)
          if v < minCells then minCells = v end
          local s = math.max(p.span[1], p.span[3])
          if s < minSpan then minSpan = s end
          if p.span[2] > tallest then tallest = p.span[2] end
          if -p.lo[2] > below then below = -p.lo[2] end
          longest = math.max(longest, p.span[1], p.span[2], p.span[3])
        end
        m = { poses = ps, volume = minCells, span = minSpan }
        byMacro[it.macro] = m
      end
      if #m.poses > 0 then
        base[#base + 1] = { item = it, poses = m.poses, volume = m.volume, turnEnd = turnEnd[it.turn or 0] }
        cells = cells + m.volume
        if m.span > spanXZ then spanXZ = m.span end
      elseif not run.dry then
        sab.Debug("grid: %s has no pose on the grid (no connections or size), packed outside", it.macro)
      end
    elseif not it.isConnector and sab.macroConns[it.macro] and sab.sizes[it.macro] then
      -- a dock: its body volume in cells ranks it in its turn
      local s = sab.sizes[it.macro]
      base[#base + 1] = { item = it, dock = true, volume = 8 * s.maxX * s.maxY * s.maxZ / (probe.u[1] * probe.u[2] * probe.u[3]) }
    end
  end
  local S = run.seed
  if S then S.faces = run.standing and sab.PlotFaces(sab.InPlot(run.standing)) or { pos = { 0, 0, 0 }, neg = { 0, 0, 0 } } end
  local s, minSide = math.ceil((cells * FILL + (S and S.cells or 0)) ^ (1 / 3)), spanXZ + 2
  -- the root pier first (a larger dock would cover its spot), then turn by turn, largest first: the early turns'
  -- small modules find the low lattice still theirs
  local pierItem = run.rootPier
  local function sorted(list, mixed)
    table.sort(list, function(a, b)
      if (a.item == pierItem) ~= (b.item == pierItem) then return a.item == pierItem end
      if not mixed and (a.item.turn or 0) ~= (b.item.turn or 0) then return (a.item.turn or 0) < (b.item.turn or 0) end
      if a.volume ~= b.volume then return a.volume > b.volume end
      if a.item.macro ~= b.item.macro then return a.item.macro < b.item.macro end
      return a.item.seq < b.item.seq
    end)
    return list
  end
  sorted(base)
  local deepest = grid.sandwich and math.ceil(below / probe.R) or 0
  if grid.Shape() ~= "long" then
    -- the whole bill largest first: big modules of the late turns find the low floors, the bill index still orders the tree
    local mixed = { mixed = true }
    local modules = 0
    for i, b in ipairs(base) do
      mixed[i] = b
      modules = modules + (b.dock and 0 or 1)
    end
    base.largest = sorted(mixed, true)
    local shapes = bases(run, probe.u, cells + (S and S.cells or 0), minSide, S, deepest, modules)
    return { kit = kit, probe = probe, base = base, cells = cells, s = shapes[1][1], shapes = shapes, tallest = tallest, below = below, S = S, height = shapes[1].floors, rootY = deepest,
      compact = true }
  end
  -- footprints: the estimated side changed by each step, then stretched to each long-to-short ratio at the same area
  local shapes, seen = {}, {}
  for _, scale in ipairs(grid.footprintScales) do
    for _, step in ipairs(grid.footprintSteps) do
      for _, ratio in ipairs(grid.footprintRatios) do
        local side = (s + step) * scale
        local sx = math.max(minSide, math.floor(side * math.sqrt(ratio) + 0.5), S and S.size[1] or 0)
        local sz = math.max(minSide, math.floor(side / math.sqrt(ratio) + 0.5), S and S.size[3] or 0)
        -- the root column splits the long side: each half takes the longest module flat, the short side keeps the area
        local long = 2 * longest + 1
        if grid.flatShare and not S and run.rootPier and math.max(sx, sz) < long
            and long * probe.u[sx > sz and 1 or 3] <= grid.flatShare * sab.plotLimit[sx > sz and 1 or 3] * 1000 then
          local short = math.max(minSide, math.floor(side * side / long + 0.5))
          if sx > sz then sx, sz = long, short else sx, sz = short, long end
        end
        if not seen[sx .. "x" .. sz] then
          seen[sx .. "x" .. sz] = true
          shapes[#shapes + 1] = { sx, sz }
        end
      end
    end
  end
  -- the floors the estimate gives the block; a seed's own are there already
  return { kit = kit, probe = probe, base = base, cells = cells, s = s, shapes = shapes, tallest = tallest, below = below, S = S,
    height = math.max(s, S and S.size[2] or 0), rootY = deepest }
end

local roomOf
do
  -- What dockRoom's result hangs on beside the base: the kit, the docks in their order, the standing station.
  local function roomKey(run, P)
    local u, a, S, t = P.probe.u, P.probe.a, P.S, {}
    local function add(...) t[#t + 1] = string.format(...) end
    local function box(b) add("%.1f %.1f %.1f %.1f %.1f %.1f", b.min[1], b.min[2], b.min[3], b.max[1], b.max[2], b.max[3]) end
    add("%s %s %s %s %s", table.concat(sab.plotLimit, " "), tostring(grid.pierUpright), tostring(grid.roomChains), tostring(grid.openRow), tostring(grid.seedRow))
    add("%s %s %.1f %.1f %.1f %.1f %.1f %.1f %d %d %s", grid.Shape(), P.kit.cross.macro, u[1], u[2], u[3], a[1], a[2], a[3], P.probe.R, P.tallest, run.rootPier and run.rootPier.macro or "")
    for _, b in ipairs(P.base) do if b.dock then t[#t + 1] = b.item.macro .. (b.item == run.rootPier and "!" or "") end end
    for _, list in ipairs(S and { S.crosses, S.row } or NONE) do
      for _, X in ipairs(list) do
        add("%d %d %d", X.r[1], X.r[2], X.r[3])
        for di = 1, 6 do if X.used[di] then add("%d", di) end end
      end
    end
    if S then
      add("%.1f %.1f %.1f %s %s", S.o0[1], S.o0[2], S.o0[3], tostring(S.docksOnly), tostring(S.loose))
      add("%s %s", table.concat(S.faces.pos, " "), table.concat(S.faces.neg, " "))
    end
    for _, E in ipairs(S and S.entries or NONE) do
      t[#t + 1] = E.macro
      box(E.box)
      for _, p in ipairs(E.ports) do add("%d %d %d %d", p.r[1], p.r[2], p.r[3], p.di) end
      for _, z in ipairs(E.zones or NONE) do box(z) end
    end
    return table.concat(t, ",")
  end

  -- The rooms of the last docks and station checked, a dock's place by its number in the bill.
  local keptRooms = {}

  -- dockRoom's result for P, or the one the check before the run has left for the same docks and station.
  ---@async
  local function dockRoomOnce(run, P, shape, rootY, progress)
    local function room() return dockRoom(P.kit, P.base, shape[1], shape[2], P.tallest, P.S, P.probe.R, rootY, run.rootPier, progress) end
    if not grid.keepRooms then return room() end
    P.roomKey = P.roomKey or roomKey(run, P)
    if keptRooms.key ~= P.roomKey then keptRooms = { key = P.roomKey, rooms = {} } end
    local rooms = keptRooms.rooms
    local at = shape.before or NONE
    local name = string.format("%dx%d %d %s %s", shape[1], shape[2], rootY or 0, tostring(at[1]), tostring(at[2]))
    local docks, R = {}, rooms[name]
    for _, b in ipairs(P.base) do if b.dock then docks[#docks + 1] = b.item end end
    if not R then
      local r = room()
      R = { places = {} }
      for k, v in pairs(r) do R[k] = v end
      R.hints = nil
      for i, it in ipairs(docks) do
        local h = r.hints[it]
        if h then R.places[i] = { face = h.face, spot = h.spot, node = h.node, pose = h.pose, stack = h.stack and true or nil } end
      end
      rooms[name] = R
      return r, r.units
    end
    local r = { hints = {} }
    for k, v in pairs(R) do if k ~= "places" then r[k] = v end end
    r.fit = {}
    for m, n in pairs(R.fit) do r.fit[m] = n end
    for i, it in ipairs(docks) do r.hints[it] = R.places[i] end
    return r, 0
  end

  -- dockRoom's result on a shape of P, each counted once; left: the bill's docks it leaves out, bays: the build modules of them.
  ---@async
  function roomOf(run, P, shape, progress)
    P.rooms = P.rooms or {}
    local name = shape[1] .. "x" .. shape[2]
    local room = P.rooms[name]
    if not room then
      if P.S then P.S.before = shape.before end
      local units
      room, units = dockRoomOnce(run, P, shape, shape.rootY or P.rootY, progress)
      room.left, room.bays = 0, 0
      for _, b in ipairs(P.base) do
        if b.dock then
          room.left = room.left + 1
          if IsMacroClass(b.item.macro, "buildmodule") then room.bays = room.bays + 1 end
        end
      end
      for macro, n in pairs(room.fit) do
        room.left = room.left - n
        if IsMacroClass(macro, "buildmodule") then room.bays = room.bays - n end
      end
      P.rooms[name], P.units = room, (P.units or 0) + (units or room.units)
    end
    return room
  end
end

-- A room of base e without docks: where a standing block puts the grid's origin (seedGrid).
local function blockOnly(P, e)
  local S, u, room = P.S, P.probe.u, {}
  if S then
    room.origin = { S.c0[1] - (e.before[1] - S.lo[1]) * u[1], S.c0[2] + S.lo[2] * u[2], S.c0[3] - (e.before[2] - S.lo[3]) * u[3] }
  end
  return room
end

-- What the plot of base e with its docks counts for when the block takes so many floors.
local function countOf(run, P, e, room, floors)
  local u, a, S = P.probe.u, P.probe.a, P.S
  local box = { min = { -a[1], -a[2], -a[3] }, max = { (e[1] - 1) * u[1] + a[1], (floors - 1) * u[2] + a[2], (e[2] - 1) * u[3] + a[3] } }
  if room.box then box = union(box, room.box) end
  if S then
    if not S.all then
      for _, E in ipairs(S.entries) do S.all = S.all and union(S.all, E.box) or E.box end
      S.all = S.all and sab.InPlot(S.all)
    end
    box = shifted(box, room.origin)
    if S.all then box = union(box, S.all) end
  end
  local km = plotKm(run, u, S, box)
  return plotCount(km[1], km[2], km[3])
end

-- The floors base e needs at least.
local function leastFloors(P, e)
  local S = P.S
  return math.max(math.ceil((P.cells + (S and S.cells or 0)) / (e[1] * e[2])), S and S.size[2] or 1)
end

-- The plot of base e over all the floors a pack may take; room as in countOf.
---@async
local function meanOf(run, P, e, room)
  work(P.probe, 10, "rank")
  return meanCount(function(floors) return countOf(run, P, e, room, floors) end, e.want, leastFloors(P, e))
end

local function byMean(p, q)
  if p.mean ~= q.mean then return p.mean < q.mean end
  return p.i < q.i
end

-- Puts the base first whose plot over all the floors a pack may take is the least, among those that leave no more docks and build
-- modules out than ranked's first; a base of rest that may be it gets its docks checked too, within half of grid.roomUnits.
---@async
local function expected(run, P, ranked, rest, units, held)
  local left, bays, top = ranked[1].left, ranked[1].bays, math.huge
  local function add(e, i)
    e.i, e.mean, e.fits = i, meanOf(run, P, e, roomOf(run, P, e)), e.bays <= bays and e.left <= left
    if e.fits then top = math.min(top, e.mean) end
  end
  for i, e in ipairs(ranked) do add(e, i) end
  for i, e in ipairs(rest) do
    local lost, out = held(e)
    e.i, e.mean = i, (out > bays or lost > left) and math.huge or meanOf(run, P, e, blockOnly(P, e))
  end
  table.sort(rest, byMean)
  while rest[1] and rest[1].mean < top and units < grid.roomUnits / 2 do
    local e = table.remove(rest, 1)
    local room = roomOf(run, P, e)
    e.left, e.bays, units = room.left, room.bays, units + room.units
    ranked[#ranked + 1] = e
    add(e, #ranked)
  end
  table.sort(ranked, function(p, q)
    if p.fits ~= q.fits then return p.fits end
    if p.fits then return byMean(p, q) end
    return p.i < q.i
  end)
end

-- Ranks the bases by the plot of block and docks, more for docks left out: for grid.roomUnits work units, for most while docks
-- are left out, for grid.baseMost while a build module is. A base that cannot win is passed over. P.first: the best one by the
-- estimated floors.
---@async
local function rankBases(run, P, most)
  local shapes, docks = P.shapes, 0
  for _, b in ipairs(P.base) do if b.dock then docks = docks + 1 end end
  if docks == 0 then
    P.first = shapes[1]
    for i, e in ipairs(shapes) do e.i, e.mean = i, meanOf(run, P, e, blockOnly(P, e)) end
    table.sort(shapes, byMean)
    return
  end
  local ranked, rest, least, bays, units, top = {}, {}, math.huge, math.huge, 0, math.huge
  -- what the docks a base leaves out make its plot count for; none in place counts as half a dock
  local function weight(left) return (docks / math.max(0.5, docks - left)) ^ grid.dockWeight end
  -- the docks and build modules a base leaves out at least, taking that a bottom no larger than a tried one holds no more than that did
  local function held(e)
    local left, lost = 0, 0
    for _, r in ipairs(ranked) do
      if r[1] * r[2] >= e[1] * e[2] then left, lost = math.max(left, r.left), math.max(lost, r.bays) end
    end
    return left, lost
  end
  local function hopeless(e)
    local left, lost = held(e)
    return lost > 0 or (e.plain or 0) * weight(left) >= top
  end
  local queue = {}
  for _, e in ipairs(shapes) do
    if not e.extra then queue[#queue + 1] = e end
  end
  -- the next base in line; while every ranked one leaves a build module out, the middle one of those with a larger bottom
  local function nextBase()
    local larger, area = {}, 0
    for _, r in ipairs(bays > 0 and ranked or NONE) do area = math.max(area, r[1] * r[2]) end
    for i, e in ipairs(area > 0 and queue or NONE) do
      if e[1] * e[2] > area and e.plain < math.huge then larger[#larger + 1] = i end
    end
    table.sort(larger, function(i, k)
      local p, q = queue[i][1] * queue[i][2], queue[k][1] * queue[k][2]
      return p < q or p == q and i < k
    end)
    return table.remove(queue, larger[math.ceil(#larger / 2)] or 1)
  end
  local progress = run.roomProgress
  while #queue > 0 do
    local n = #ranked
    local over = n > 0 and units >= (bays > 0 and grid.baseMost or least > 0 and most or grid.roomUnits)
    local e = over and table.remove(queue, 1) or nextBase()
    if over or n > 0 and hopeless(e) then
      rest[#rest + 1] = e
    else
      -- the bar follows the first grid.baseRooms bases and stands full over the rest
      local bar = n < grid.baseRooms and progress or nil
      if bar then bar.shape, bar.shapes, bar.dock = n + 1, math.min(#shapes, grid.baseRooms), 0 end
      local room = roomOf(run, P, e, bar)
      e.count, e.i, e.left, e.bays = countOf(run, P, e, room, e.floors) * weight(room.left), n, room.left, room.bays
      least, units = math.min(least, room.left), units + room.units
      if room.bays < bays then bays, top = room.bays, math.huge end
      if room.bays == bays then top = math.min(top, e.count) end
      ranked[n + 1] = e
    end
  end
  table.sort(ranked, function(p, q)
    if p.bays ~= q.bays then return p.bays < q.bays end
    if p.tall ~= q.tall then return q.tall end
    if p.count ~= q.count then return p.count < q.count end
    return p.i < q.i
  end)
  for _, e in ipairs(shapes) do if e.extra then rest[#rest + 1] = e end end
  P.first = ranked[1]
  expected(run, P, ranked, rest, units, held)
  local t = {}
  for i, e in ipairs(ranked) do
    shapes[i] = e
    t[i] = string.format("%dx%d %.0f%s", e[1], e[2], e.mean, e.left > 0 and " -" .. e.left or "")
  end
  for i, e in ipairs(rest) do shapes[#ranked + i] = e end
  sab.Debug("grid: bases ranked with their docks (%.2f M units): %s", units / 1e6, table.concat(t, ", "))
end

-- The docks the best ranked base takes, for "long" the shape that takes the most: { fit = { [macro] = n }, want = { [macro] = n },
-- shape = "WxD" }. run.roomProgress, when set, follows it: { shape, shapes, dock, docks }.
---@async
function grid.Room(run)
  local P = prepare(run)
  local want, total, best = {}, 0, nil
  for _, b in ipairs(P.base) do
    if b.dock then
      want[b.item.macro] = (want[b.item.macro] or 0) + 1
      total = total + 1
    end
  end
  local progress = run.roomProgress
  if progress then progress.shapes, progress.docks = #P.shapes, total end
  if P.compact then
    rankBases(run, P, grid.roomMost)
    local e = P.shapes[1]
    best = { fit = roomOf(run, P, e).fit, shape = e[1] .. "x" .. e[2] }
  end
  for i, shape in ipairs(best and NONE or P.shapes) do
    if progress then progress.shape, progress.dock = i, 0 end
    local room = dockRoom(P.kit, P.base, shape[1], shape[2], P.tallest, P.S, P.probe.R, P.rootY, run.rootPier, progress)
    local n = 0
    for _, c in pairs(room.fit) do n = n + c end
    if not best or n > best.n then best = { n = n, fit = room.fit, shape = shape[1] .. "x" .. shape[2] } end
    if n >= total then break end
  end
  local fit = best and best.fit or {}
  for macro in pairs(want) do fit[macro] = fit[macro] or 0 end
  return { fit = fit, want = want, shape = best and best.shape }
end

-- Packs the best ranked bases of cube and box, else each footprint once per new-cross cost in grid.costs, and keeps the best
-- layout. again: a second lattice of a station's free connections, false when that leaves an item out too.
---@async
local function pack(run, again)
  local started = getElapsedTime()
  local P = prepare(run)
  local kit, probe, base, cells, s, shapes, tallest, S, height, rootY = P.kit, P.probe, P.base, P.cells, P.s, P.shapes, P.tallest, P.S, P.height, P.rootY
  run.packR = probe.R
  -- the room check's footprint first: a bill capped at its counts that fits there packs once
  local wx, wz = tostring(run.roomShape or ""):match("^(%d+)x(%d+)$")
  if wx and grid.roomShapeFirst then
    local e = not P.compact and { tonumber(wx), tonumber(wz) } or nil
    for i = #shapes, 1, -1 do
      if shapes[i][1] == tonumber(wx) and shapes[i][2] == tonumber(wz) then e = table.remove(shapes, i) end
    end
    if e then table.insert(shapes, 1, e) end
  end
  local costs = grid.costs or { W_COST }
  sab.Debug("grid: cell %.0f x %.0f x %.0f m in %d^3 occupancy cells, estimated footprint %d x %d cells, %d footprints, %d modules, %.0f module cells, poses %.1f s",
    probe.u[1], probe.u[2], probe.u[3], probe.R, s, s, #shapes, #base, cells, getElapsedTime() - started)
  -- the layouts with the fewest failed modules
  local cands = {}
  local frames, packs, slot, wCost = 0, 0, 0, W_COST
  local centre = C.GetBuildPlotCenterOffset(sab.menu.container)
  -- cube and box pack a few layouts, as long as they are worth it: those are the total the panel shows
  local usual = P.compact and math.min(#shapes, grid.baseTries) * (grid.largestFirst and 2 or 1) or #shapes * #costs
  -- another lattice or a detached grid packs again: the bar stays where it was
  run.packProgress = { pack = 1, packs = usual, module = 0, modules = #base, share = run.packProgress and run.packProgress.share }
  local units = 0
  local function best()
    local g = cands[1]
    for _, c in ipairs(cands) do
      if better(c, g) then g = c end
    end
    return g
  end
  -- What the plot fitted to the layout so far counts for, docks included, whatever plot stands there now, its km per axis
  -- and the km3 of its box. The faces that stand count for the limit only: no upgrade moves one in.
  local stands = S and S.faces
  local function plotOf(g)
    local box, km3 = layoutBox(dockState(g, kit)), 1
    if not box then return 0, { 0, 0, 0 }, 0 end
    for i = 1, 3 do km3 = km3 * (box.max[i] - box.min[i]) / 1000 end
    local km = plotKm(run, kit.cell, S, box)
    for i = 1, 3 do
      if stands and faceKm(box.max[i], stands.pos[i]) + faceKm(-box.min[i], stands.neg[i]) > sab.plotLimit[i] then return math.huge, km, km3 end
    end
    return plotCount(km[1], km[2], km[3]), km, km3
  end
  -- the height in km the plot of layout g comes to at least: its top now, or the floors its cells fill, less grid.overSpare floors the
  -- closing up may take off
  local function heightOf(g)
    local F, floors = g.dock.F, math.max(g.top, math.ceil((cells + g.newCrosses) / (g.sx * g.sz)) - 1) - grid.overSpare
    local hi = math.max(floors, 0) * g.u[2] + g.a[2]
    if g.own then return seededKm(g, 2, g.own.min[2], hi) end
    return kmOf(hi - F.min[2] + 10)
  end
  -- whether the layout under way is out of the running: an item left out where the best has none or another lattice or a detached grid
  -- would take over, or a plot that counts for more than the best's with its connectors
  local function beaten(g)
    local km = P.compact and heightOf(g) or 0
    if km > sab.plotLimit[2] then
      g.high = km
      return true
    end
    local b = best()
    if b and #g.failed > 0 and S and S.loose then return true end
    if not b or b.left > 0 then return false end
    if #g.failed > 0 then return true end
    g.origin = g.origin or { 0, 0, 0 }
    return plotOf(g) >= worth(b)
  end
  local own = false
  ---@async
  local function packOne(shape, short, list)
    -- the module count restarts with the pack: its setup runs frames before the first module
    run.packProgress.module = 0
    local sx, sz = shape[1], shape[2]
    local lid = grid.lid and math.ceil((cells + (S and S.cells or 0)) / (sx * sz)) or nil
    local room = roomOf(run, P, shape)
    room.own = own
    if S then S.before = shape.before end
    local g = layout(kit, list or base, sx, sz, tallest, run.packProgress, S, probe.R, shape.rootY or rootY, run.rootPier, short,
      short and not P.compact and height + grid.shortRise or nil, room, lid, P.compact and beaten or nil,
      P.compact and (grid.close or grid.tidy) and function(g) tighten(g, run) end or nil)
    g.base = shape
    frames, packs = frames + g.frames, packs + 1
    for _, n in pairs(g.workTotal) do units = units + n end
    if g.over then return g end
    -- a seeded grid keeps the lattice's origin
    if not S then
      local H = g.top + 1
      g.origin = { centre.x - (g.sx - 1) * g.u[1] / 2, centre.y - (H - 1) * g.u[2] / 2, centre.z - (g.sz - 1) * g.u[3] / 2 }
    end
    if P.compact then
      local count, km, km3 = plotOf(g)
      if run.detached and run.standing then
        -- the lanes of both may hold it further off the station than plotKm takes it
        local at, tests = beside(g, dockState(g, kit), run)
        units, g.side = units + tests, at
        km = at and at.km or km
        count = at and plotCount(km[1], km[2], km[3]) or math.huge
      end
      g.plotCount, g.plotKm3, g.boxKm3 = count, km[1] * km[2] * km[3], km3
      sab.Debug("grid: base %d x %d, %s: %d floors estimated, lid %s, %d rises, top floor %d, plot %d km3 + %d connectors", sx, sz, list == base.largest and "largest first" or "turn by turn", shape.floors or 0,
        tostring(lid), g.lidRises, g.top, g.plotKm3, g.connectors)
    end
    -- past the plot limit the run places nothing
    g.left = #g.failed + (g.plotCount == math.huge and #base or 0)
    if not cands[1] or g.left < cands[1].left then
      cands = { g }
    elseif g.left == cands[1].left then
      cands[#cands + 1] = g
    end
    -- a dock left out that the room check has a place for: once more, from here on every dock at that place first
    if g.missed and not own and grid.openRow then
      own = true
      return packOne(shape, short, list)
    end
    return g
  end
  -- the plot a pack of base e is expected to save, as a share of the best one's worth; room: dockRoom's result for e, or none for the
  -- most it can be
  local function gainOf(e, room)
    local b = best()
    return (b.plotCount - meanCount(function(floors) return math.min(b.plotCount, countOf(run, P, e, room, floors)) end, e.want, leastFloors(P, e))) / worth(b)
  end
  -- the packs' units with those of the room checks past the ranking
  local ranking = 0
  local function spent() return P.compact and units + (P.units or 0) - ranking >= grid.baseMost end
  -- the estimate is the same for every shape: once a short pack rises over the cap, the rest pack plain only
  local shortPaths = grid.shortPaths
  -- more modules than the largest plot takes at grid.mostFill: no layout is tried. high: the km the layouts stopped at the limit
  -- would need at least
  local limit = sab.plotLimit
  local high = math.ceil(cells * probe.u[1] * probe.u[2] * probe.u[3] / (grid.mostFill * limit[1] * limit[3]) / 1e9)
  if high > limit[2] then
    sab.Debug("grid: %d modules of %.0f cells would need %d km of height on the largest base", #base, cells, high)
    run.tooLarge = high
    return true
  end
  high = math.huge
  -- cube and box: the first bases in both orders, past them, as long as every layout leaves an item out, those that leave fewer
  -- docks out
  if P.compact then
    rankBases(run, P, grid.roomUnits)
    ranking = P.units or 0
    -- the best ranked base turn by turn; with nothing left out the base and order expected to save the most follow while that is worth
    -- their time, else the next that may leave fewer items out; on a station's free connections alone, where a detached grid is the
    -- way out, only P.first past them
    local left, cost, n, at = {}, 0, 0, 1
    for i, e in ipairs(shapes) do
      left[#left + 1] = { e, base, i <= grid.baseTries }
      if i <= grid.baseTries and grid.largestFirst then left[#left + 1] = { e, base.largest, true } end
    end
    while at do
      local s, before = table.remove(left, at), units
      n, at = n + 1, nil
      run.packProgress.pack, run.packProgress.packs = n, math.max(n, usual)
      local g = packOne(s[1], true, s[2])
      if not g.over then cost = math.max(cost, units - before) end
      if g.high then high = math.min(high, g.high) end
      local failed, most = cands[1] and cands[1].left or 0, grid.packPrice * cost / 1e6
      -- every layout stopped at the limit: the widest base is the last to try
      if not cands[1] then
        local area = s[1][1] * s[1][2]
        for i, s in ipairs(left) do
          if s[1][1] * s[1][2] > area then at, area = i, s[1][1] * s[1][2] end
        end
      end
      for i, s in ipairs(cands[1] and left or NONE) do
        if failed > 0 then
          if spent() then break end
          local may = s[3] or S and S.loose and s[1] == P.first
          if may or not (S and S.loose) and roomOf(run, P, s[1]).left < failed then at = i break end
        elseif s[3] and gainOf(s[1], blockOnly(P, s[1])) > most then
          -- a base without a place for a dock or a build module does not beat one that leaves nothing out
          local room = roomOf(run, P, s[1])
          local gain = room.left == 0 and gainOf(s[1], room) or 0
          if gain > most then at, most = i, gain end
        end
      end
    end
    shapes = {}
  end
  for _, shape in ipairs(shapes) do
    for _, cost in ipairs(costs) do
      W_COST = cost
      slot = slot + 1
      run.packProgress.pack = slot
      if shortPaths and packOne(shape, true).over then shortPaths = false end
      if not shortPaths then packOne(shape, false) end
    end
    -- a shape with nothing failed ends the search: the later shapes save connectors at best, at a full pack each
    if cands[1].left == 0 then break end
  end
  -- the best short layout leaves an item out, takes more connectors than items or rises a floor over the estimate:
  -- its shape plain too
  local b = best()
  if b and b.short and (b.left > 0 and not spent() or not P.compact and (b.connectors > #base or b.top > height + 1)) then
    W_COST = b.cost
    packOne(b.base, false)
  end
  W_COST = wCost
  -- docks past the room check's counts stay out on any grid
  local lost = S and S.loose and (not cands[1] and #base or cands[1].left) or 0
  for _, macro in ipairs(S and not S.loose and cands[1] and cands[1].failed or NONE) do
    if not sab.geo.column(macro) then lost = lost + 1 end
  end
  if lost > 0 and again then return false end
  if lost > 0 then
    run.roomShape = nil
    if P.compact and S.loose and grid.Seed(run, true, S) and pack(run, true) then return true end
    sab.Debug("grid: %d modules find no place on the station's free connections, a detached grid instead", lost)
    run.seed = nil
    sab.DetachedRoot(run)
    return pack(run)
  end
  if not cands[1] then
    run.tooLarge = high
    return true
  end
  ---@type table
  local g = best()
  ---@type table
  local D = dockState(g, run.kit)
  grid.lastDocks = D
  for _, M in ipairs(g.modules) do M.item.gridRec = M end
  for _, M in ipairs(g.docks) do M.item.gridRec = M end
  local box = layoutBox(D)
  -- no box: every item is left to the packer
  if box and run.detached then
    if not detach(g, D, run) then error("no side of the station keeps the layout clear within the plot cap", 0) end
    box = layoutBox(D)
  end
  -- per axis, the shift that fits the layout into the plot's faces, else onto whole km faces, when that saves plot km
  if box and not S and not run.detached then
    local shift = sab.PlotShift(box)
    for i = 1, 3 do
      if shift[i] ~= 0 then
        g.origin[i] = g.origin[i] + shift[i]
        box.min[i], box.max[i] = box.min[i] + shift[i], box.max[i] + shift[i]
        sab.Debug("grid: shifted %.0f m on axis %d to save plot km", shift[i], i)
      end
    end
  end
  run.plotBox = box
  sab.Debug("grid: kept footprint %d x %d, cost %g, %s: %d modules, %d failed, %d connectors, %.1f x %.1f x %.1f km, %d frames for %d packs",
    g.sx, g.sz, g.cost, g.short and "short paths first" or "plain paths", #g.modules + #g.docks, #g.failed, g.connectors, g.used[1] * g.u[1] / 1000, g.used[2] * g.u[2] / 1000, g.used[3] * g.u[3] / 1000, frames, packs)
  run.grid = g
  grid.last = g
  run.items = emit(g, run, D)
  run.next = 1
  return true
end

-- Pack in the background, one budget of checks per frame.
function grid.Start(run)
  run.packer = coroutine.create(pack)
  run.phase = "pack"
end

function grid.Step(run)
  local now = getElapsedTime()
  local n = (run.stepN or 0) + 1
  -- the frame length seen now is that of the previous frame; after a probe frame it tells the background
  -- (the first frame also carries the run's start and the panel redraw: it is never measured)
  local function probe(i) return i <= 3 or (i - 1) % PROBE_EVERY == 0 end
  if n >= 3 and probe(n - 1) then
    run.slowProbes = now - run.stepAt > BACKGROUND_DT and (run.slowProbes or 0) + 1 or 0
    run.background = run.slowProbes >= SLOW_PROBES
    sab.Trace("grid: a probe frame took %.3f s, %s", now - run.stepAt, run.background and "background" or "foreground")
  end
  -- every frame's length, by the budget it ran
  if n >= 3 then
    run.stepTimes = run.stepTimes or { base = {}, boost = {} }
    local list = run.stepBoost and run.stepTimes.boost or run.stepTimes.base
    local dt = now - run.stepAt
    list[#list + 1] = dt
    sab.Trace("grid: frame %d took %.3f s, %s budget %d", n - 1, dt, run.stepBoost and "boosted" or probe(n - 1) and "probe" or "base", grid.budget)
    if not run.stepBoost and not probe(n - 1) and grid.checksPerFrame <= MAX_CHECKS then
      local want = grid.checksPerFrame * TARGET_DT / math.max(dt, 0.01)
      grid.checksPerFrame = math.floor(math.max(MIN_CHECKS, math.min(MAX_CHECKS, (grid.checksPerFrame + want) / 2)))
    end
  end
  run.stepN, run.stepAt = n, now
  grid.stepN = n
  local fixed = grid.checksPerFrame > MAX_CHECKS
  run.stepBoost = not fixed and not probe(n) and run.background == true
  grid.budget = fixed and grid.checksPerFrame or run.stepBoost and BOOST_CHECKS or probe(n) and MIN_CHECKS or grid.checksPerFrame
  local ok, err = coroutine.resume(run.packer, run)
  if not ok then
    sab.Error("grid layout failed: %s", tostring(err))
    sab.StopLayout("grid layout failed", {}, true)
    return
  end
  if coroutine.status(run.packer) == "dead" then
    run.packed = getElapsedTime()
    local function stats(list)
      table.sort(list)
      local sum = 0
      for _, dt in ipairs(list) do sum = sum + dt end
      return #list, #list > 0 and sum / #list or 0, list[math.ceil(#list / 2)] or 0, list[#list] or 0
    end
    local T = run.stepTimes or { base = {}, boost = {} }
    local nb, mb, medb, maxb = stats(T.base)
    local nx, mx, medx, maxx = stats(T.boost)
    sab.Debug("grid: pack frames: %d at the base budget (mean %.3f s, median %.3f, max %.3f), %d boosted (mean %.3f s, median %.3f, max %.3f)",
      nb, mb, medb, maxb, nx, mx, medx, maxx)
  end
  if coroutine.status(run.packer) == "dead" and run.noLayout then
    run.packer = nil
    sab.StopLayout(run.noKit and "no cross blueprint" or "no few connectors layout", { noLayout = true, noKit = run.noKit })
    return
  end
  if coroutine.status(run.packer) == "dead" and run.tooLarge then
    run.packer = nil
    sab.StopLayout("the layout is past the plot limit", { tooLarge = "> " .. run.tooLarge - 1, limit = sab.plotLimit[2] })
    return
  end
  if coroutine.status(run.packer) == "dead" and run.packOnly then
    run.packer = nil
    sab.StopRun("packed only")
    return
  end
  if coroutine.status(run.packer) == "dead" then
    run.packer = nil
    sab.OfferPlot(run)
  end
end

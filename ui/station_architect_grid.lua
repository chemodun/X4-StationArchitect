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

local DIRS = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }
local OPPOSITE = { 2, 1, 4, 3, 6, 5 }
local ROLLS = { 0, math.pi / 2, math.pi, 3 * math.pi / 2 }
-- the base budget of work units per frame follows the measured frame towards TARGET_DT, within the bounds; a value
-- set from outside above MAX_CHECKS is kept as it is
local CHECKS_PER_FRAME, MIN_CHECKS, MAX_CHECKS, TARGET_DT = 12000, 500, 200000, 0.15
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
-- eval override for layout experiments: a list of new-cross costs, each packed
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
-- the lid: modules keep under the floors a perfect pack would need, a floor more each time one finds no place there
grid.lid = true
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

-- Every pose of a macro on a cross at the origin: the occupancy cells it fills (cross cell n holds occupancy
-- cells R*n .. R*n+R-1), the cross cells they lie in, and its other connections that end on a cross position of
-- the grid (a port carries a cross or a module there). wraps: a body may enter the cross's own cells up to its far
-- arm's tip (wrap), those cells stay the cross's. first: stop at the first pose.
-- boxOnly: no cells, cross cells or ports (the dock stage tests boxes); charge(n): the work of a pose built
local function buildPoses(g, macro, dedupe, wraps, first, boxOnly, charge)
  local geo, list, seen = sab.geo, {}, {}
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
          local cells, ccells, ports, odd = {}, {}, {}, {}
          if not boxOnly then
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
          if charge then charge(5 + math.floor((#cells + #ccells) * 5 / 4)) end
          local sx, sy, sz = hi[1] - lo[1] + 1, hi[2] - lo[2] + 1, hi[3] - lo[3] + 1
          -- dedupe: a roll or mirrored connection of a symmetric module repeats a pose, evaluate sees the same cells,
          -- box and ports (the dock stage keeps them, its zones turn with the rows)
          local sig
          if dedupe then
            local parts, keys = { tostring(di) }, {}
            for i = 1, 3 do
              parts[#parts + 1] = string.format("%d %d %d %d %d %d %d %d", lo[i], hi[i], tlo[i], thi[i], ftlo[i], fthi[i],
                math.floor(box.min[i] * 100 + 0.5), math.floor(box.max[i] * 100 + 0.5))
            end
            for _, pt in ipairs(ports) do keys[#keys + 1] = pt.node[1] .. "," .. pt.node[2] .. "," .. pt.node[3] .. "," .. pt.di end
            table.sort(keys)
            sig = table.concat(parts, "|") .. "#" .. table.concat(keys, ";")
          end
          if not (sig and seen[sig]) then
            if sig then seen[sig] = true end
            -- top and outer faces, in cross cell units, bound the score before any cell is checked
            list[#list + 1] = { conn = c.name, di = di, roll = roll, pos = p, rows = pose.rows, cells = cells, ccells = ccells, ports = ports, odd = odd, wrap = wrap or nil,
              span = { chi[1] - clo[1] + 1, chi[2] - clo[2] + 1, chi[3] - clo[3] + 1 }, lo = lo, hi = hi, tlo = tlo, thi = thi,
              ftlo = ftlo, fthi = fthi, box = box, top = hi[2] / R, faces = 2 * (sx * sy + sy * sz + sx * sz) / (R * R) }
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

-- Per floor, the lowest x and z changed in sum s (1 occupancy, 2 crosses, 3 lean) on floors y0..y1 since the sums
-- were rebuilt.
local function markDirty(g, s, x, y0, z, y1)
  local D = g.dirty[s]
  if not D then
    D = {}
    g.dirty[s] = D
  end
  x, z = math.max(0, x), math.max(0, z)
  for y = math.max(0, y0), y1 or y0 do
    local c = D[y]
    if not c then
      D[y] = { x, z }
    else
      c[1], c[2] = math.min(c[1], x), math.min(c[2], z)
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

-- Cells lo..hi take no new cross, keys in own aside.
local function markTouched(g, lo, hi, own)
  for x = math.max(0, lo[1]), math.min(g.sx - 1, hi[1]) do
    for y = math.max(0, lo[2]), hi[2] do
      for z = math.max(0, lo[3]), math.min(g.sz - 1, hi[3]) do
        local k = key(g, x, y, z)
        if not own[k] then g.touched[k] = true end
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

---@async
local function work(g, n, tag)
  g.work = g.work + n
  g.workBy[tag] = (g.workBy[tag] or 0) + n
  if g.work > grid.budget then
    g.work = 0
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
    list = buildPoses(g, macro, dedupe, wraps, nil, boxOnly, g.work and charge)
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
  local X = { node = node, key = k, arms = {}, parent = parent, modules = 0, seq = parentSeq(parent) }
  g.crosses[k] = X
  g.occ[k] = X
  local R = g.R
  for x = R * node[1], R * node[1] + R - 1 do
    for y = R * node[2], R * node[2] + R - 1 do
      for z = R * node[3], R * node[3] + R - 1 do g.focc[fkey(g, x, y, z)] = X end
    end
  end
  markDirty(g, 1, R * node[1], R * node[2], R * node[3], R * node[2] + R - 1)
  markDirty(g, 2, R * node[1], R * node[2], R * node[3], R * node[2] + R - 1)
  if node[2] > g.top then g.top = node[2] end
  return X
end

-- Steps to the tree from every free cell within reach: crosses (through a free arm) and free ports are the sources.
---@async
local function distances(g, ylo, yhi, seq)
  local dist, from, queue, head = {}, {}, {}, 1
  yhi = math.min(yhi, g.lid - 1)
  local function push(x, y, z, d, ref)
    if y < ylo or y > yhi or not free(g, x, y, z) then return end
    local k = key(g, x, y, z)
    if dist[k] or g.touched[k] then return end
    -- no arm but the one to its parent may meet another free connection
    local back = OPPOSITE[ref.kind == "port" and ref.port.di or ref.di]
    for di = 1, 6 do
      if di ~= back and faceTaken(g, x, y, z, di) then return end
    end
    dist[k], from[k] = d, ref
    queue[#queue + 1] = { x, y, z, d }
  end
  for _, X in pairs(g.crosses) do
    local n = X.node
    if n[2] >= ylo - 1 and n[2] <= yhi + 1 and (X.seq or 0) <= seq then
      for di, d in ipairs(DIRS) do
        if not X.arms[di] then push(n[1] + d[1], n[2] + d[2], n[3] + d[3], 1, { kind = "cross", cross = X, di = di }) end
      end
    end
  end
  for _, M in ipairs(g.modules) do
    if (M.seq or 0) <= seq then
      for _, pt in ipairs(M.ports) do
        if not pt.used then push(pt.node[1], pt.node[2], pt.node[3], 1, { kind = "port", module = M, port = pt }) end
      end
    end
  end
  while queue[head] do
    local q = queue[head]
    head = head + 1
    if q[4] < g.maxPath then
      for di, d in ipairs(DIRS) do
        local x, y, z = q[1] + d[1], q[2] + d[2], q[3] + d[3]
        if y >= ylo and y <= yhi and free(g, x, y, z) and not dist[key(g, x, y, z)] then
          push(x, y, z, q[4] + 1, { kind = "new", node = { q[1], q[2], q[3] }, di = di })
        end
      end
    end
    work(g, 6, "distances")
  end
  return dist, from
end

-- The cells of a new path from node back to the tree, nearest the node first.
local function pathOf(g, from, node)
  local cells, n = {}, node
  while true do
    local k = key(g, n[1], n[2], n[3])
    cells[#cells + 1] = { n, from[k] }
    local ref = from[k]
    if ref.kind ~= "new" then return cells end
    n = ref.node
  end
end

-- Running sums of occupancy cells per floor, so a box of them is counted in four lookups a floor. A floor's sum
-- covers the cells below its index on both axes, so after a commit only the floors it touched are rebuilt, from
-- their own lowest changed cell (g.dirty) on. A floor without a table is empty.
---@async
local function rebuildSums(g)
  local w, h = g.fx + 1, g.R * (g.top + g.tallest + 2)
  local fx, fz = g.fx, g.fz
  if not g.sums then
    g.sums, g.csums, g.lsums, g.dirty = {}, {}, {}, {}
    local plane = fx * fz
    for k, o in pairs(g.focc) do
      local y = math.floor(k / plane)
      markDirty(g, 1, 0, y, 0)
      if o.arms then markDirty(g, 2, 0, y, 0) end
    end
    for k in pairs(g.lean) do markDirty(g, 3, 0, math.floor(k / plane), 0) end
  end
  local cells = 0
  -- T over the cells where src holds a value (with field, only one that has it)
  local sums = { { g.sums, g.focc }, { g.csums, g.focc, "arms" }, { g.lsums, g.lean } }
  for s, t in ipairs(sums) do
    local T, src, field = t[1], t[2], t[3]
    for y, c in pairs(g.dirty[s] or NONE) do
      local P, i0, k0 = T[y], c[1] + 1, c[2] + 1
      if not P then
        P, i0, k0 = {}, 0, 0
        T[y] = P
      end
      for k = k0, fz do
        local at, up = k * w, (k - 1) * w
        for i = i0, fx do
          local v = 0
          if i > 0 and k > 0 then
            local o = src[(y * fz + k - 1) * fx + i - 1]
            v = (o and (not field or o[field]) and 1 or 0) + P[at + i - 1] + P[up + i] - P[up + i - 1]
          end
          P[at + i] = v
        end
      end
      cells = cells + (fz - k0 + 1) * (fx - i0 + 1)
    end
  end
  g.sumH, g.dirty = h, {}
  work(g, cells, "sums")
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
  g.whyTotal[why] = (g.whyTotal[why] or 0) + 1
  return nil
end

-- The key of a place in grid metres, to 2 m; the offset keeps round coordinates off the edges.
local function spotKey(x, y, z)
  return math.floor(x / 2 + 0.29) .. "," .. math.floor(y / 2 + 0.29) .. "," .. math.floor(z / 2 + 0.29)
end

-- A pose's cells are a box: free test and contacts (occupied or off-grid neighbours) from the running sums.
---@async
local function evaluate(g, node, pose, cost, path, on)
  work(g, 10, "evaluate")
  local R = g.R
  local x0, x1 = R * node[1] + pose.lo[1], R * node[1] + pose.hi[1]
  local y0, y1 = R * node[2] + pose.lo[2], R * node[2] + pose.hi[2]
  local z0, z1 = R * node[3] + pose.lo[3], R * node[3] + pose.hi[3]
  local nx, nz = g.fx, g.fz
  if x0 < 0 or z0 < 0 or y0 < 0 or x1 >= nx or z1 >= nz then return refuse(g, "off the block") end
  if y1 >= R * g.lid then return refuse(g, "over the lid") end
  local taken = boxSum(g, x0, x1, y0, y1, z0, z1)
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
              if leaning and meets(g.focc[k], on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet") end
              for _, M in ipairs(shared and g.lean[k] or NONE) do
                if meets(M, on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet") end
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
                if meets(M, on, bx0, bx1, by0, by1, bz0, bz1) then return refuse(g, "boxes meet") end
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
    if crosses > 0 then return refuse(g, "a cross in the box") end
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
        return refuse(g, "an approach zone")
      end
    end
  end
  -- the editor takes a body inside its partner's from the snap partner alone: no other module's connection at one of its own
  if on and pose.odd[1] then
    local b, x, y, z, m = pose.box, node[1] * g.u[1], node[2] * g.u[2], node[3] * g.u[3], 2 * LEAN
    if meets(on, nil, b.min[1] + x + m, b.max[1] + x - m, b.min[2] + y + m, b.max[2] + y - m, b.min[3] + z + m, b.max[3] + z - m) then
      for _, q in ipairs(pose.odd) do
        if (g.spots[spotKey(x + q[1], y + q[2], z + q[3])] or on) ~= on then return refuse(g, "a second snap partner") end
      end
    end
  end
  -- a box may reach EPS out of the block: clear of the row's crosses and of the docks there by the box
  if grid.rowLean then
    local b, x, y, z, m = pose.box, node[1] * g.u[1], node[2] * g.u[2], node[3] * g.u[3], 2 * LEAN
    if leansOut(g, b, x, y, z, m) and meetsRow(g, on, b.min[1] + x + m, b.max[1] + x - m, b.min[2] + y + m, b.max[2] + y - m, b.min[3] + z + m, b.max[3] + z - m) then
      return refuse(g, "boxes meet")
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
  return levelCost(g, y0) + topCost(g, y1 / R) + cost * W_COST - contacts / (R * R) * W_CONTACT + math.sqrt(cx * cx + cz * cz) * W_CENTRE
end

-- A path (pathOf) joins the tree from the tree outward, each new cross on its parent; the last cross. bare: like the spine's,
-- out of the plot while nothing hangs on them.
local function layPath(g, path, bare)
  local X
  for i = #path, 1, -1 do
    local n, ref = path[i][1], path[i][2]
    local parent
    if ref.kind == "cross" then
      ref.cross.arms[ref.di] = true
      parent = { kind = "cross", cross = ref.cross, di = ref.di }
    elseif ref.kind == "port" then
      ref.port.used = true
      parent = { kind = "port", module = ref.module, port = ref.port }
    else
      local P = g.crosses[key(g, ref.node[1], ref.node[2], ref.node[3])]
      P.arms[ref.di] = true
      parent = { kind = "cross", cross = P, di = ref.di }
    end
    X = addCross(g, n, parent)
    if parent.kind == "cross" then X.arms[OPPOSITE[parent.di]] = true end
    X.spine = bare
  end
  g.newCrosses = g.newCrosses + #path
  return X
end

---@async
local function commit(g, rec, best)
  local node, pose, R = best.node, best.pose, g.R
  g.commits = g.commits + 1
  local f = { R * node[1], R * node[2], R * node[3] }
  for _, off in ipairs(pose.cells) do
    g.focc[fkey(g, f[1] + off[1], f[2] + off[2], f[3] + off[3])] = rec
  end
  markDirty(g, 1, f[1] + pose.lo[1], f[2] + pose.lo[2], f[3] + pose.lo[3], f[2] + pose.hi[2])
  for _, off in ipairs(pose.ccells) do
    local x, y, z = node[1] + off[1], node[2] + off[2], node[3] + off[3]
    g.occ[key(g, x, y, z)] = g.occ[key(g, x, y, z)] or rec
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
    best.port.used = true
    attach = { kind = "port", module = best.module, port = best.port }
  else
    local X = best.cross
    if best.kind == "root" then
      X = addCross(g, node, { kind = "root" })
      g.root = X
    elseif best.kind == "new" then
      X = layPath(g, best.path)
    end
    X.arms[best.di] = true
    X.modules = X.modules + 1
    attach = { kind = "cross", cross = X, di = best.di }
  end
  rec.attach, rec.pose, rec.node = attach, pose, node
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
    local port = { name = pt.name, node = n, di = pt.di }
    list[#list + 1] = port
    if inside then
      local k = key(g, n[1], n[2], n[3])
      g.portAt[k] = g.portAt[k] or {}
      table.insert(g.portAt[k], port)
    end
  end
  for _, q in ipairs(pose.odd) do g.spots[spotKey(node[1] * u[1] + q[1], node[2] * u[2] + q[2], node[3] * u[3] + q[3])] = rec end
  g.modules[#g.modules + 1] = rec
  phase("sums")
  rebuildSums(g)
end

-- After this placement, can the tree still reach the free space above everything? A placement that closes
-- the last way up leaves every later module without a place. seq: only the tree an item at that bill position may hang on.
---@async
local function keepsAccess(g, best, seq)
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
  local function source(x, y, z, back) sources[#sources + 1] = { x, y, z, back } end
  for _, X in pairs(g.crosses) do
    local n = X.node
    for di = 1, (not seq or (X.seq or 0) <= seq) and 6 or 0 do
      local d = DIRS[di]
      if not X.arms[di] then source(n[1] + d[1], n[2] + d[2], n[3] + d[3], OPPOSITE[di]) end
    end
  end
  for _, n in ipairs(crossNodes) do
    for di, d in ipairs(DIRS) do source(n[1] + d[1], n[2] + d[2], n[3] + d[3], OPPOSITE[di]) end
  end
  for _, M in ipairs(g.modules) do
    for _, pt in ipairs((not seq or (M.seq or 0) <= seq) and M.ports or NONE) do
      if not pt.used then source(pt.node[1], pt.node[2], pt.node[3], OPPOSITE[pt.di]) end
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
        g.climbs = g.climbs + 1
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

-- The best place for one module: on a free cross arm, on a free port of a placed module, or on a new cross
-- a short path away; lowest attach level first, then lowest top, fewest new crosses, most contact, nearest the
-- footprint centre.
---@async
local function place(g, rec, wide)
  phase("setup")
  if not rec.byDi then
    rec.byDi, rec.bound, rec.minTop, rec.minLo, rec.banned, rec.union = { {}, {}, {}, {}, {}, {} }, math.huge, math.huge, math.huge, {}, {}
    for _, pose in ipairs(rec.poses) do
      table.insert(rec.byDi[pose.di], pose)
      rec.minTop = math.min(rec.minTop, pose.top)
      rec.minLo = math.min(rec.minLo, pose.lo[2])
      rec.bound = math.min(rec.bound, -pose.faces * W_CONTACT)
      -- per arm direction: the box all its poses lie in, the fewest cells one needs, whether each covers the first
      -- occupancy cell past the arm on the cross's centre line (f)
      local d, R = DIRS[pose.di], g.R
      local f, covers = {}, true
      for i = 1, 3 do
        f[i] = d[i] > 0 and R or d[i] < 0 and -1 or math.floor((R - 1) / 2)
        covers = covers and pose.lo[i] <= f[i] and f[i] <= pose.hi[i]
      end
      local U = rec.union[pose.di]
      if not U then
        U = { lo = { pose.lo[1], pose.lo[2], pose.lo[3] }, hi = { pose.hi[1], pose.hi[2], pose.hi[3] }, vmin = #pose.cells, facing = covers, f = f }
        rec.union[pose.di] = U
      end
      for i = 1, 3 do U.lo[i], U.hi[i] = math.min(U.lo[i], pose.lo[i]), math.max(U.hi[i], pose.hi[i]) end
      if #pose.cells < U.vmin then U.vmin = #pose.cells end
      U.facing = U.facing and covers
    end
  end
  local best
  local banned = rec.banned
  local seq = rec.seqLimit or rec.item.seq or math.huge
  -- cells are only ever taken and the block never grows, so a pose refused by those two tests at a node stays
  -- refused for the pack, and an arm whose every pose is refused so is dead for the shape: both are remembered
  local dead = g.dead[rec.poses]
  if not dead then
    dead = {}
    g.dead[rec.poses] = dead
  end
  ---@async
  local function consider(kind, node, di, cost, extra)
    local nk = node[1] >= 0 and node[1] < g.sx and node[3] >= 0 and node[3] < g.sz and node[2] >= 0 and key(g, node[1], node[2], node[3])
    local ak = nk and nk * 8 + di
    if ak and dead[ak] then
      g.deadHits = g.deadHits + 1
      return
    end
    local W = g.why
    if W then
      W.nodes = (W.nodes or 0) + 1
      if node[2] > (W.maxY or -1) then W.maxY = node[2] end
    end
    -- no pose on this arm fits when the cell facing it is taken (all cover it) or the free cells in the box of all
    -- its poses are fewer than the smallest pose needs
    local U = rec.union[di]
    local R, nx, nz = g.R, g.fx, g.fz
    if U then
      if U.facing and g.focc[fkey(g, R * node[1] + U.f[1], R * node[2] + U.f[2], R * node[3] + U.f[3])] then
        if ak then dead[ak] = true end
        return
      end
      local x0, x1 = math.max(0, R * node[1] + U.lo[1]), math.min(g.fx - 1, R * node[1] + U.hi[1])
      local y0, y1 = math.max(0, R * node[2] + U.lo[2]), R * node[2] + U.hi[2]
      local z0, z1 = math.max(0, R * node[3] + U.lo[3]), math.min(g.fz - 1, R * node[3] + U.hi[3])
      if x0 > x1 or y0 > y1 or z0 > z1 then
        if ak then dead[ak] = true end
        return
      end
      work(g, 1, "place")
      if (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1) - boxSum(g, x0, x1, y0, y1, z0, z1) < U.vmin then
        if ak then dead[ak] = true end
        return
      end
    end
    -- a wrapping body hangs on a cross only
    local off, taken, open = 0, 0, 0
    for _, pose in ipairs(rec.byDi[di]) do
      local dp = g.deadPose[pose]
      if nk and dp and dp[nk] then
        g.deadHits = g.deadHits + 1
      elseif not (pose.wrap and kind == "port") and (not best or levelCost(g, R * node[2] + pose.lo[2]) + topCost(g, node[2] + pose.top) + cost * W_COST - pose.faces * W_CONTACT < best.score)
          and not (banned[pose] and banned[pose][key(g, node[1], node[2], node[3])]) then
        -- the two refusals nearly every pose ends in, without the call
        local x0, x1 = R * node[1] + pose.lo[1], R * node[1] + pose.hi[1]
        local y0, y1 = R * node[2] + pose.lo[2], R * node[2] + pose.hi[2]
        local z0, z1 = R * node[3] + pose.lo[3], R * node[3] + pose.hi[3]
        local isOff = x0 < 0 or z0 < 0 or y0 < 0 or x1 >= nx or z1 >= nz
        if not isOff and y1 >= R * g.lid then
          -- over the lid: the lid rises, so the pose is not dead
          open = open + 1
        elseif isOff or (not pose.wrap and boxSum(g, x0, x1, y0, y1, z0, z1) > 0) then
          if isOff then off = off + 1 else taken = taken + 1 end
          if nk then
            if not dp then
              dp = {}
              g.deadPose[pose] = dp
            end
            dp[nk] = true
          end
        else
          open = open + 1
          local score = evaluate(g, node, pose, cost, extra and extra.path, extra and extra.module)
          if score and (not best or score < best.score) then
            best = { score = score, kind = kind, node = node, di = di, pose = pose }
            if extra then for k, v in pairs(extra) do best[k] = v end end
          end
        end
      else
        open = open + 1
      end
    end
    if ak and open == 0 then dead[ak] = true end
    if W then
      W["off the block"], W["cells taken"] = (W["off the block"] or 0) + off, (W["cells taken"] or 0) + taken
    end
    if off + taken > 0 then work(g, off + taken, "skip") end
  end
  -- a seed without crosses grows from its ports only
  if not g.root and not g.seeded then
    for x = 0, g.sx - 1 do
      for z = 0, g.sz - 1 do
        for di = 1, 6 do consider("root", { x, g.rootY, z }, di, 1) end
      end
    end
    return best
  end
  local ylo, yhi = math.max(0, g.floor - g.tallest), math.max(g.floor, g.free) + g.tallest
  -- wide: every band the floor loop of findPlace reaches, in one pass
  if wide then yhi = math.max(yhi, math.max(g.top + g.tallest + 1, g.free) + g.tallest) end
  phase("arms")
  for _, X in pairs(g.crosses) do
    local n = X.node
    if n[2] >= ylo and n[2] <= yhi and (X.seq or 0) <= seq then
      for di = 1, 6 do
        if not X.arms[di] then consider("cross", n, di, 0, { cross = X }) end
      end
    end
  end
  for _, M in ipairs(g.modules) do
    for _, pt in ipairs((M.seq or 0) <= seq and M.ports or NONE) do
      if not pt.used and pt.node[2] >= ylo and pt.node[2] <= yhi then
        local d = DIRS[pt.di]
        consider("port", { pt.node[1] - d[1], pt.node[2] - d[2], pt.node[3] - d[3] }, pt.di, 0, { module = M, port = pt })
      end
    end
  end
  -- no new-cross node above yTop can beat the best so far; its paths reach at most maxPath - 1 floors higher
  local yTop = yhi
  if best then
    local room = best.score - rec.bound - W_COST
    yTop = room > 0 and math.min(yhi, math.floor(g.free - rec.minTop + room / W_TOP)) or -1
    -- no node whose lowest pose starts above the best's level beats it
    local level = math.floor((g.R * best.node[2] + best.pose.lo[2]) / g.R)
    yTop = math.min(yTop, math.floor((g.R * (level + 1) - 1 - rec.minLo) / g.R))
  end
  if yTop >= ylo then
    phase("distances")
    local dist, from = distances(g, ylo, math.min(yhi, yTop + g.maxPath - 1), seq)
    phase("new")
    for k, d in pairs(dist) do
      local q = from[k]
      local n
      if q.kind == "new" then
        local p = q.node
        local dd = DIRS[q.di]
        n = { p[1] + dd[1], p[2] + dd[2], p[3] + dd[3] }
      elseif q.kind == "cross" then
        local p, dd = q.cross.node, DIRS[q.di]
        n = { p[1] + dd[1], p[2] + dd[2], p[3] + dd[3] }
      else
        n = q.port.node
      end
      if not best or levelCost(g, g.R * n[2] + rec.minLo) + topCost(g, n[2] + rec.minTop) + rec.bound + d * W_COST < best.score then
        local path = pathOf(g, from, n)
        local back = path[1][2]
        local usedArm = back.kind ~= "port" and OPPOSITE[back.di] or (back.kind == "port" and OPPOSITE[back.port.di])
        for di = 1, 6 do
          if di ~= usedArm then consider("new", n, di, d, { path = path }) end
        end
      end
    end
  end
  return best
end

-- Straight runs of crosses that carry nothing but the run become struts when the game has a strut set that
-- spans the run exactly.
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
  local saved = 0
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
          child.parent = { kind = "cross", cross = P, di = di, struts = lengths }
          saved = saved + j - #lengths
          break
        end
      end
    end
  end
  for k, X in pairs(g.crosses) do
    if X.removed then g.crosses[k] = nil end
  end
  return saved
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

local function nkey(n) return n[1] .. "," .. n[2] .. "," .. n[3] end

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

-- Whether the plot of the block, the docks so far and box b passes the limit: a new station finds its place in it, a
-- standing one keeps its own, the faces whole km from its position.
local function pastPlot(g, b)
  local D, F = g.dock, g.dock.F
  b = union(D.all and union(D.all, b) or b, { min = F.min, max = { F.max[1], g.top * g.u[2] + g.a[2], F.max[3] } })
  for i = 1, 3 do
    local lo, hi = b.min[i], b.max[i]
    if g.own then
      lo, hi = math.min(lo, g.own.min[i]) + g.at[i], math.max(hi, g.own.max[i]) + g.at[i]
      if kmOf(hi) + kmOf(-lo) > sab.maxPlotKm then return true end
    elseif kmOf(hi - lo + 10) > sab.maxPlotKm then
      return true
    end
  end
  return false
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
  g.dock = { crossBox = cb, F = F, bound = F, faces = faces, c = { math.floor((g.sx - 1) / 2), ROW, math.floor((g.sz - 1) / 2) },
    crosses = {}, boxes = {}, bodies = {}, zones = {}, nodes = {}, faced = {}, poses = {}, poseOf = {}, dead = {}, total = 0, failed = 0, newCrosses = 0 }
  g.docks = {}
end

-- A cross outside the block, keyed by name (cell keys serve the block only); under the block its up arm stays the
-- block's.
local function addOutsideCross(g, node, parent)
  local D, u = g.dock, g.u
  local X = { node = node, key = "out:" .. nkey(node), arms = {}, parent = parent, modules = 0, seq = parentSeq(parent), outside = true }
  if node[2] == ROW and node[1] >= 0 and node[1] < g.sx and node[3] >= 0 and node[3] < g.sz then X.arms[3] = true end
  g.crosses[X.key] = X
  D.crosses[nkey(node)] = X
  D.boxes[#D.boxes + 1] = shifted(D.crossBox, { node[1] * u[1], node[2] * u[2], node[3] * u[3] })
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
  if seen ~= NONE then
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
    if not D.crosses[nkey(n)] then list[#list + 1] = { node = n, ref = ref, column = column } end
  end
  local function down(n, ref)
    local column = {}
    for y = n[2], 0, -1 do
      local x, z = n[1], n[3]
      if not free(g, x, y, z) or g.touched[key(g, x, y, z)] then return end
      for di = 1, 6 do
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
    rebuildSums(g)
    return true
  end
  local reach = g.maxPath
  g.maxPath = g.sx + g.sz + g.tallest
  local dist, from = distances(g, 0, g.top, seq)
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
  layPath(g, pathOf(g, from, cell), true)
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
  -- the four nearest entries
  local near = {}
  for _, e in ipairs(E) do
    local d = math.abs(e.node[1] - m[1]) + math.abs(e.node[2] - m[2]) + math.abs(e.node[3] - m[3]) + (e.column and #e.column or 0)
    local i = #near + 1
    while i > 1 and near[i - 1].d > d do
      near[i] = near[i - 1]
      i = i - 1
    end
    if i <= 4 then near[i] = { e = e, d = d } end
    near[5] = nil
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

-- Cells out from a row spot the pose's node must stand for its body, and each approach zone across the prism, to
-- clear the block prism on face fi.
local function depthOf(g, fi, n, pose)
  local d, F, u = DIRS[fi], g.dock.F, g.u
  local ax = axisOf(fi)
  local at = n[ax] * u[ax]
  local function need(b, margin)
    return d[ax] < 0 and (at + b.max[ax] + margin - F.min[ax]) / u[ax] or (F.max[ax] + margin - b.min[ax] - at) / u[ax]
  end
  local k = need(pose.body, 1)
  for _, z in ipairs(pose.zones) do
    local across = true
    for i = 1, 3 do
      if i ~= ax and (n[i] * u[i] + z.min[i] >= F.max[i] + ZONE_MARGIN or n[i] * u[i] + z.max[i] <= F.min[i] - ZONE_MARGIN) then across = false end
    end
    if across then k = math.max(k, need(z, ZONE_MARGIN)) end
  end
  return math.max(0, math.ceil(k - 1e-6))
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

-- Whether the pose hung at m, out from the row spot n on face fi, passes: the body outside the prism and within the
-- face's bound, a chain to the tree, body and zones clear of everything standing and the chain, the zones outside
-- the prism, the plot cap.
---@async
local function dockFits(g, fi, n, m, pose, E)
  local D, u, F = g.dock, g.u, g.dock.F
  local o = { m[1] * u[1], m[2] * u[2], m[3] * u[3] }
  local body = shifted(pose.body, o)
  if hit(body, F) then return refuse(g, "in the block"), true end
  if fi ~= 4 or D.w then
    local B = D.bound
    for _, i in ipairs(fi == 4 and { 1, 3 } or { DIRS[fi][1] ~= 0 and 3 or 1 }) do
      if body.min[i] + 1 < B.min[i] or body.max[i] - 1 > B.max[i] then return refuse(g, "past the bound") end
    end
  end
  local X, path, from, entry = D.crosses[nkey(m)], nil, nil, nil
  if X then
    if X.arms[fi] then return refuse(g, "the arm taken"), true end
  elseif not g.roomOnly then
    -- the way to the tree is the same for every pose at this node
    local k = nkey(m) .. "/" .. fi
    if not E.chains[k] then E.chains[k] = { chainTo(g, E, m, n) } end
    path, from, entry = unpack(E.chains[k])
    if not path then return refuse(g, "no chain") end
  end
  local boxes = {}
  for i, p in ipairs(path or NONE) do boxes[i] = shifted(D.crossBox, { p[1] * u[1], p[2] * u[2], p[3] * u[3] }) end
  local found, k = touchesAny(hit, body, D.bodies)
  local tests, why, chain = k, "the body at a body", false
  if not found then found, k = touchesAny(hit, body, D.boxes) tests = tests + k why = "the body at a cross" end
  if not found then found, k = touchesAny(hit, body, boxes) tests = tests + k chain = found end
  if not found then found, k = touchesAny(nearZone, body, D.zones) tests = tests + k why = "the body in a zone" end
  if not found and g.zones then found, k = touchesAny(nearZone, body, g.zones) tests = tests + k end
  local zones = {}
  for i, z in ipairs(pose.zones) do
    if found then break end
    local zb = shifted(z, o)
    zones[i] = zb
    found, why = nearZone(zb, F), "a zone in the block"
    if not found then found, k = touchesAny(nearZone, zb, D.bodies) tests = tests + k why = "a zone at a body" end
    if not found then found, k = touchesAny(nearZone, zb, D.boxes) tests = tests + k why = "a zone at a cross" end
    if not found then found, k = touchesAny(nearZone, zb, boxes) tests = tests + k chain = found end
  end
  work(g, tests + 4, "dockFits")
  if found then return refuse(g, why), not chain end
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
                if (g.spots[k] or R) ~= R then best = refuse(g, "a second snap partner") end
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
  local list = D.poses[macro]
  if not list then
    list = poses(g, macro, nil, nil, true)
    for i, pose in ipairs(list) do pose.no = i end
    D.poses[macro] = list
  end
  local E = g.roomOnly and NONE or entries(g, it.seq or math.huge)
  ---@async
  local function search(rootOnly)
    for _, fi in ipairs(D.faces) do
      local ranked, fixed, ax = {}, D.poseOf[fi] and D.poseOf[fi][macro], axisOf(fi)
      for _, pose in ipairs(list) do
        if pose.di == fi then
          local out = dockShape(macro, pose, fi)
          ranked[#ranked + 1] = { pose = pose, out = out, thick = pose.body.max[ax] - pose.body.min[ax], i = #ranked }
        end
      end
      table.sort(ranked, function(a, b)
        if (a.pose == fixed) ~= (b.pose == fixed) then return a.pose == fixed end
        if a.out ~= b.out then return a.out > b.out end
        if a.thick ~= b.thick then return a.thick < b.thick end
        return a.i < b.i
      end)
      local d = DIRS[fi]
      -- a pose wider than the face's bound fits no spot of it, another the spots between lo and hi
      local bound = (fi ~= 4 or D.w) and (fi == 4 and { 1, 3 } or { DIRS[fi][1] ~= 0 and 3 or 1 }) or NONE
      if bound[1] then
        local B, kept = D.bound, {}
        for _, r in ipairs(ranked) do
          local fits, b = true, r.pose.body
          r.lo, r.hi = {}, {}
          for _, i in ipairs(bound) do
            if b.max[i] - b.min[i] - 2 > B.max[i] - B.min[i] then fits = false end
            r.lo[i], r.hi[i] = (B.min[i] - 1 - b.min[i]) / g.u[i] - 1e-6, (B.max[i] + 1 - b.max[i]) / g.u[i] + 1e-6
          end
          if fits then kept[#kept + 1] = r else refuse(g, "wider than the bound") end
        end
        ranked = kept
      end
      local at = rootOnly and { D.c } or spots(g, fi)
      local resume, rk = not rootOnly and not D.reserved and D.resume, macro .. fi
      -- the places refused for good: a layout only gains bodies and zones
      local dead = D.dead[rk] or {}
      D.dead[rk] = dead
      for s = resume and resume[rk] or 1, #at do
        local n = at[s]
        if not (D.reserved and fi == 4 and n[1] == D.c[1] and n[3] == D.c[3]) then
          work(g, #ranked, "dockSpot")
          for _, r in ipairs(ranked) do
            local id = (r.pose.no * 256 + n[1]) * 256 + n[3]
            local k = dead[id] and DOCK_REACH or 0
            for _, i in ipairs(bound) do
              if n[i] < r.lo[i] or n[i] > r.hi[i] then k = DOCK_REACH end
            end
            if k == 0 then
              work(g, 4, "dockSpot")
              k = depthOf(g, fi, n, r.pose)
            end
            if k < DOCK_REACH then
              local best, stays = dockFits(g, fi, n, { n[1] + k * d[1], n[2] + k * d[2], n[3] + k * d[3] }, r.pose, E)
              dead[id] = stays
              if best then
                if resume then resume[rk] = s end
                return best
              end
            end
          end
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
  if IsMacroClass(macro, "pier") and not (own and not h.stack) then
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
  for _, k in ipairs(dockSpots(rec.item.macro, at, rec.pose.rows, own)) do g.spots[k] = rec end
  g.docks[#g.docks + 1] = rec
end

-- The chosen place joins the tree: new crosses from the tree outward, the dock on the last one.
---@async
local function dockCommit(g, rec, best)
  local D, it = g.dock, rec.item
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
  local e = best.entry
  for i, n in ipairs(e and e.column or NONE) do
    local parent
    if i > 1 then
      local P = column[nkey(e.column[i - 1])]
      P.arms[4] = true
      parent = { kind = "cross", cross = P, di = 4 }
    elseif e.ref.kind == "port" then
      e.ref.port.used = true
      parent = { kind = "port", module = e.ref.module, port = e.ref.port }
    else
      e.ref.cross.arms[4] = true
      parent = { kind = "cross", cross = e.ref.cross, di = 4 }
    end
    local Y = addCross(g, n, parent)
    Y.arms[3] = true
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
        ref.port.used = true
        parent = { kind = "port", module = ref.module, port = ref.port }
      else
        local P = ref.kind == "cross" and ref.cross or column[nkey(ref.node)] or D.crosses[nkey(ref.node)]
        P.arms[ref.di] = true
        parent = { kind = "cross", cross = P, di = ref.di }
      end
      X = addOutsideCross(g, n, parent)
      X.arms[OPPOSITE[ref.di]] = true
    end
    D.newCrosses = D.newCrosses + #best.path
  end
  -- dockRoom's pass hangs a dock on no cross
  if X then
    X.arms[best.di] = true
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
  local n, p, u = best.node, best.pose.pos, g.u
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
      S.solid[#S.solid + 1] = b
    end
  end
  for _, b in ipairs(D.boxes) do S.solid[#S.solid + 1] = b end
  for _, M in ipairs(g.modules) do S.solid[#S.solid + 1] = M.box end
  for _, z in ipairs(g.zones or NONE) do S.zones[#S.zones + 1] = z end
  for _, z in ipairs(D.zones) do S.zones[#S.zones + 1] = z end
  return S
end

-- Every body the layout places (crosses, modules, docks) in one station-frame box.
local function layoutBox(D)
  local all
  for _, list in ipairs({ D.solid, D.bodies }) do
    for _, b in ipairs(list) do
      if not b.bare then all = all and union(all, b) or b end
    end
  end
  return all and shifted(all, D.shift)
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

-- place() at the shortest path limit whose best place keeps the block's top.
---@async
local function placeShort(g, rec)
  local cap = g.maxPath
  if g.short and cap > 1 and cap <= MAX_PATH and (g.root or g.seeded) then
    for p = 1, cap - 1 do
      g.maxPath = p
      local best = place(g, rec)
      g.maxPath = cap
      if best then
        local top = math.floor((g.R * best.node[2] + best.pose.hi[2]) / g.R)
        for _, step in ipairs(best.path or NONE) do top = math.max(top, step[1][2]) end
        if top <= g.top then
          g.shortHits = g.shortHits + 1
          return best
        end
      end
    end
  end
  return place(g, rec)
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
    local best = placeShort(g, rec)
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
    elseif not checked and not place(g, rec, true) then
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
-- on; a cross there must keep clear of every body and approach zone.
local function looseLattice(run, a, cc)
  local cands = {}
  for _, f in ipairs(run.conns) do
    local pose = run.poses[f.entryIdx]
    local di = not f.used and pose and axisAligned(pose.rows) and dirIndex(f.dir)
    if di then
      local p = { f.pos[1] + a[1] * f.dir[1], f.pos[2] + a[2] * f.dir[2], f.pos[3] + a[3] * f.dir[3] }
      local box = { min = { p[1] - a[1], p[2] - a[2], p[3] - a[3] }, max = { p[1] + a[1], p[2] + a[2], p[3] + a[3] } }
      local clear = true
      for idx, b in pairs(run.boxes) do
        if hit(box, b) then clear = false break end
        for _, z in ipairs(run.zones[idx] or {}) do
          if hit(box, z) then clear = false break end
        end
        if not clear then break end
      end
      if clear then cands[#cands + 1] = { p = p, idx = f.entryIdx, name = f.name } end
    end
  end
  table.sort(cands, function(x, y) return x.idx < y.idx or (x.idx == y.idx and x.name < y.name) end)
  local best, most = nil, 0
  for _, A in ipairs(cands) do
    local n = 0
    for _, B in ipairs(cands) do
      if onLattice(B.p, A.p, run.kit.cell) then n = n + 1 end
    end
    if n > most then best, most = A, n end
  end
  if not best then return nil end
  sab.Debug("grid: no kit cross on the plan; %d of %d clear free connections on the lattice of %s's %s", most, #cands, run.macros[best.idx], best.name)
  return { o = best.p, c = { best.p[1] + cc[1], best.p[2] + cc[2], best.p[3] + cc[3] } }
end

-- run.seed for pack, false when the plan has no lattice with a free attach point. loose: the lattice from the
-- free connections (looseLattice), every entry an obstacle.
function grid.Seed(run, loose)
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
    ref, members = looseLattice(run, a, cc), {}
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
local function laneTouched(g, Z)
  local u, a, lo, hi = g.u, g.a, {}, {}
  for i = 1, 3 do
    lo[i] = math.floor((Z.min[i] - ZONE_MARGIN - a[i]) / u[i]) + 1
    hi[i] = math.ceil((Z.max[i] + ZONE_MARGIN + a[i]) / u[i]) - 1
  end
  markTouched(g, lo, hi, NONE)
end

-- The plan's entries in a new grid: the block centred in the footprint on floor 0, the origin on the lattice.
local function seedGrid(g, S)
  local u = g.u
  local d = { math.floor((g.sx - S.size[1]) / 2) - S.lo[1], -S.lo[2], math.floor((g.sz - S.size[3]) / 2) - S.lo[3] }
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
  -- an approach zone blocks its cells but is no body: a 100 km lane upward must not raise the layout's top
  local function mark(lo, hi, M, zone)
    for x = math.max(0, lo[1] + d[1]), math.min(g.sx - 1, hi[1] + d[1]) do
      for y = math.max(0, lo[2] + d[2]), hi[2] + d[2] do
        for z = math.max(0, lo[3] + d[3]), math.min(g.sz - 1, hi[3] + d[3]) do
          local k = key(g, x, y, z)
          if not g.occ[k] then g.occ[k] = M end
          if not zone and y > g.top then g.top = y end
        end
      end
    end
  end
  local R = g.R
  local function fmark(lo, hi, M)
    for x = math.max(0, lo[1]), math.min(g.fx - 1, hi[1]) do
      for y = math.max(0, lo[2]), hi[2] do
        for z = math.max(0, lo[3]), math.min(g.fz - 1, hi[3]) do
          local k = fkey(g, x, y, z)
          -- two standing bodies in one cell: the first claims it, the others lean into it
          if not g.focc[k] then
            g.focc[k] = M
          elseif g.focc[k] ~= M then
            g.lean[k] = g.lean[k] or {}
            table.insert(g.lean[k], M)
          end
        end
      end
    end
  end
  for _, E in ipairs(S.entries) do
    local M = { item = { macro = E.macro, placedIdx = E.idx, emitted = true }, node = { 0, 0, 0 }, ports = {}, outPorts = {}, existing = true, column = E.column,
      pose = { pos = { E.pos[1] + shift[1], E.pos[2] + shift[2], E.pos[3] + shift[3] }, rows = E.rows, cells = {} } }
    -- the box in grid metres: node 0 at 0
    M.box = { min = {}, max = {} }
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
    fmark(flo, fhi, M)
    for _, zc in ipairs(E.zoneCells) do
      mark(zc[1], zc[2], M, true)
      fmark({ R * (zc[1][1] + d[1]), R * (zc[1][2] + d[2]), R * (zc[1][3] + d[3]) },
        { R * (zc[2][1] + d[1]) + R - 1, R * (zc[2][2] + d[2]) + R - 1, R * (zc[2][3] + d[3]) + R - 1 }, M)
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
    for _, p in ipairs(E.spots) do g.spots[spotKey(p[1] + d[1] * u[1], p[2] + d[2] * u[2], p[3] + d[3] * u[3])] = M end
    local t0 = { E.tlo[1] + d[1], E.tlo[2] + d[2], E.tlo[3] + d[3] }
    local t1 = { E.thi[1] + d[1], E.thi[2] + d[2], E.thi[3] + d[3] }
    markTouched(g, t0, t1, own)
    markLean(g, ftlo, fthi, flo, fhi, M)
    for _, z in ipairs(E.zones or {}) do
      local Z = shifted(z, shift)
      g.zones[#g.zones + 1] = Z
      laneTouched(g, Z)
    end
    g.modules[#g.modules + 1] = M
  end
  g.free = S.size[2] - 1
  g.seeded = true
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

-- An empty layout frame of the footprint: the seed's entries, the dock state, a new station's spine.
local function frame(kit, sx, sz, tallest, seed, R, rootY, pierItem, short)
  local g = { short = short, u = kit.cell, a = kit.arms, R = R, sx = sx, sz = sz, fx = R * sx, fz = R * sz, tallest = tallest, rootY = rootY or 0, pierItem = pierItem, occ = {}, focc = {}, dirty = {},
    crosses = {}, modules = {}, touched = {}, lean = {}, portAt = {}, spots = {}, top = 0, lid = math.huge, lidRises = 0, floor = 0, floorOf = {}, free = 0, work = 0, workBy = {}, workTotal = {}, whyTotal = {}, dead = {}, deadPose = {}, deadHits = 0, climbs = 0, frames = 0, newCrosses = 0, maxPath = MAX_PATH, shortHits = 0, banned = 0, failed = {}, dockLost = {}, commits = 0, laneRefused = 0,
    started = getElapsedTime() }
  if seed then seedGrid(g, seed) end
  dockInit(g, kit)
  if seed then seedRow(g, seed) end
  -- a standing dock under the block or past the footprint, a strut of the row, a module leaning out have no occupancy cell
  -- there: the dock stage tests their bodies
  for _, M in ipairs(g.modules) do
    if M.existing and (M.column or grid.rowLean and leansOut(g, M.box, 0, 0, 0, LEAN)) then g.dock.bodies[#g.dock.bodies + 1] = M.box end
  end
  if pierItem and not g.root then spine(g) end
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
  return { fit = fit, hints = hints, poses = g.dock.poses, bound = g.dock.bound, faced = g.dock.faced, frames = g.frames }
end

-- One layout of every module at the current weights. R: occupancy cells per cross cell; rootY: the root cross's floor; room:
-- dockRoom's result, docks past its counts left out; lid: the floors modules keep to while they can.
---@async
local function layout(kit, base, sx, sz, tallest, progress, seed, R, rootY, pierItem, short, cap, room, lid)
  local g = frame(kit, sx, sz, tallest, seed, R, rootY, pierItem, short)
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
      while not best and not cut[b] and not retried[b] and order[last + 1] and (first or (order[last + 1].item.turn or 0) == (b.item.turn or 0)) do last = last + 1 end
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
      sab.Trace("grid: %s on %s at %d %d %d, %d cells, cost %d", rec.item.macro, best.kind, best.node[1], best.node[2], best.node[3], #best.pose.cells, best.kind == "new" and #best.path or 0)
    else
      g.failed[#g.failed + 1] = rec.item.macro
      local why = {}
      for k, v in pairs(g.why) do why[#why + 1] = string.format("%s %d", k, v) end
      table.sort(why)
      sab.Debug("grid: cost %g: no place for %s (bill %s): %d poses, top %d, floor %d, way up %s, from its tree %s; %s", W_COST, rec.item.macro,
        tostring(rec.item.seq), #rec.poses, g.top, g.floor, tostring(openAbove(g)), tostring(keepsAccess(g, NO_PLACEMENT, rec.item.seq)), table.concat(why, ", "))
    end
    -- the next item starts at the lowest floor that still has a free cell
    g.floor = 0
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
    -- a short pack this far over the estimate loses to the plain one: stop it here
    if cap and g.top > cap then
      g.over = true
      sab.Debug("grid: footprint %d x %d, short paths: top %d passes the cap %d at item %d of %d, %d frames, %.1f s",
        g.sx, g.sz, g.top, cap, math.min(slot, #base), #base, g.frames, getElapsedTime() - g.started)
      return g
    end
  end
  local crosses = 0
  for _ in pairs(g.crosses) do crosses = crosses + 1 end
  g.saved = compress(g, kit)
  g.connectors, g.onChain = chainConnectors(g)
  -- the used box, in cross cells
  local lo, hi, modCells = { math.huge, math.huge, math.huge }, { -1, -1, -1 }, 0
  for k in pairs(g.focc) do
    local c = { k % g.fx, math.floor(k / (g.fx * g.fz)), math.floor(k / g.fx) % g.fz }
    for i = 1, 3 do
      if c[i] < lo[i] then lo[i] = c[i] end
      if c[i] > hi[i] then hi[i] = c[i] end
    end
  end
  for _, M in ipairs(g.modules) do modCells = modCells + #M.pose.cells / (R * R * R) end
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
  sab.Debug("grid: pose evaluations: %d, %d refused, %d dead arm or pose hits, way up by a climb %d times: %s",
    (g.workTotal.evaluate or 0) / 10, refused, g.deadHits, g.climbs, table.concat(whys, ", "))
  return g
end

-- Fewest failed modules, then the lower of two layouts over a floor apart, then fewest connectors, then the
-- smallest box.
local function better(a, b)
  if not b then return true end
  if #a.failed ~= #b.failed then return #a.failed < #b.failed end
  if math.abs(a.top - b.top) > 1 then return a.top < b.top end
  if a.connectors ~= b.connectors then return a.connectors < b.connectors end
  return a.box < b.box
end

local AXIS_NAMES = { "x", "y", "z" }

-- A detached layout moves out along an axis from the station: its bodies a cell off the station's and clear of
-- its approach zones, its free root out of snap reach, its own zones clear of the station; the side growing the
-- plot least wins.
---@async
local function detach(g, D, run)
  local u, cap = g.u, sab.maxPlotKm * 1000
  local st, zones, seen = nil, {}, {}
  for _, b in pairs(run.boxes) do st = st and union(st, b) or b end
  for _, list in pairs(run.zones) do
    for _, z in ipairs(list) do
      local k = string.format("%.0f %.0f %.0f %.0f %.0f %.0f", z.min[1], z.min[2], z.min[3], z.max[1], z.max[2], z.max[3])
      if not seen[k] then
        seen[k] = true
        zones[#zones + 1] = z
      end
    end
  end
  if not st then return true end
  local keep = { min = { st.min[1] - u[1], st.min[2] - u[2], st.min[3] - u[3] }, max = { st.max[1] + u[1], st.max[2] + u[2], st.max[3] + u[3] } }
  local R = SNAP_REACH
  local reach = { min = { st.min[1] - R, st.min[2] - R, st.min[3] - R }, max = { st.max[1] + R, st.max[2] + R, st.max[3] + R } }
  local n = g.root and g.root.node
  local root = g.rootPier and g.rootPier.body or n and shifted(D.crossBox, { n[1] * u[1], n[2] * u[2], n[3] * u[3] })
  local bodies, L = {}, nil
  for _, list in ipairs({ D.solid, D.bodies }) do
    for _, b in ipairs(list) do
      bodies[#bodies + 1] = b
      L = L and union(L, b) or b
    end
  end
  ---@async
  local function clear(o)
    work(g, #bodies * (#zones + 1) + #D.zones, "detach")
    if root and hit(shifted(root, o), reach) then return false, "the root in snap reach" end
    for _, b in ipairs(bodies) do
      local s = shifted(b, o)
      if hit(s, keep) then return false, "a body at the station" end
      for _, z in ipairs(zones) do if nearZone(s, z) then return false, "a body in a station zone" end end
    end
    for _, z in ipairs(D.zones) do if hit(shifted(z, o), keep) then return false, "an own zone at the station" end end
    return true
  end
  local base = {}
  for i = 1, 3 do base[i] = (st.min[i] + st.max[i]) / 2 - (L.min[i] + L.max[i]) / 2 end
  local best
  -- below or above: clear of approach lanes that block every side
  for _, side in ipairs({ { 1, 1 }, { 1, -1 }, { 3, 1 }, { 3, -1 }, { 2, -1 }, { 2, 1 } }) do
    local i, s = side[1], side[2]
    -- from the boxes just apart on the axis, outward until clear
    local t = (L.max[i] - L.min[i] + keep.max[i] - keep.min[i]) / 2
    local o = { base[1], base[2], base[3] }
    o[i] = base[i] + s * t
    local ok, why = clear(o)
    while t <= cap and not ok do
      t = t + u[i] / 4
      o[i] = base[i] + s * t
      ok, why = clear(o)
    end
    if t > cap then
      sab.Debug("grid: detached layout %s%s blocked up to the plot cap: %s", s > 0 and "+" or "-", AXIS_NAMES[i], why)
    else
      local f = sab.PlotFaces(union(st, shifted(L, o)))
      local km3 = f.uncapped[1] * f.uncapped[2] * f.uncapped[3]
      local fits = f.uncapped[1] <= sab.maxPlotKm and f.uncapped[2] <= sab.maxPlotKm and f.uncapped[3] <= sab.maxPlotKm
      if not best or (fits and not best.fits) or (fits == best.fits and km3 < best.km3) then
        best = { o = o, km3 = km3, fits = fits, axis = i, side = s, t = t }
      end
    end
  end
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

-- The pack's inputs from the run's items, kit and seed: the base list (each item's poses and volume, docks by body
-- volume), the estimated side, the footprint shapes, the floors, the root floor.
---@async
local function prepare(run)
  local kit = run.kit
  local probe = { u = kit.cell, a = kit.arms, R = run.subdivide or grid.subdivide, work = 0, workBy = {}, workTotal = {} }
  local base, cells, spanXZ, tallest, below, longest, byMacro, turnEnd = {}, 0, 1, 1, 0, 0, {}, {}
  for i, it in ipairs(run.items) do turnEnd[it.turn or 0] = i end
  for i, it in ipairs(run.items) do
    it.gridRec, it.seq = nil, i
    if not it.isConnector and not it.column and not IsMacroClass(it.macro, "buildmodule") then
      local m = byMacro[it.macro]
      if not m then
        local ps, minCells, minSpan = poses(probe, it.macro, true, true), math.huge, math.huge
        for _, p in ipairs(ps) do
          local v = #p.cells / (probe.R * probe.R * probe.R)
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
  local s, minSide = math.ceil((cells * FILL + (S and S.cells or 0)) ^ (1 / 3)), spanXZ + 2
  -- the root pier first (a larger dock would cover its spot), then turn by turn, largest first: the early turns'
  -- small modules find the low lattice still theirs
  local pierItem = run.rootPier
  table.sort(base, function(a, b)
    if (a.item == pierItem) ~= (b.item == pierItem) then return a.item == pierItem end
    if (a.item.turn or 0) ~= (b.item.turn or 0) then return (a.item.turn or 0) < (b.item.turn or 0) end
    if a.volume ~= b.volume then return a.volume > b.volume end
    if a.item.macro ~= b.item.macro then return a.item.macro < b.item.macro end
    return a.item.seq < b.item.seq
  end)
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
            and long * probe.u[sx > sz and 1 or 3] <= grid.flatShare * sab.maxPlotKm * 1000 then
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
    height = math.max(s, S and S.size[2] or 0), rootY = grid.sandwich and math.ceil(below / probe.R) or 0 }
end

-- The docks the faces outside the block take on the shape that takes the most (dockRoom on each of the pack's
-- shapes, all fitting ends the search): { fit = { [macro] = n }, want = { [macro] = n }, shape = "WxD" }.
-- run.roomProgress, when set, follows it: { shape, shapes, dock, docks }.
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
  for i, shape in ipairs(P.shapes) do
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

-- Packs once per new-cross cost in grid.costs and keeps the best layout.
---@async
local function pack(run)
  local started = getElapsedTime()
  local P = prepare(run)
  local kit, probe, base, cells, s, shapes, tallest, S, height, rootY = P.kit, P.probe, P.base, P.cells, P.s, P.shapes, P.tallest, P.S, P.height, P.rootY
  run.packR = probe.R
  -- the room check's footprint first: a bill capped at its counts that fits there packs once
  local wx, wz = tostring(run.roomShape or ""):match("^(%d+)x(%d+)$")
  if wx and grid.roomShapeFirst then
    local rx, rz = tonumber(wx), tonumber(wz)
    for i = #shapes, 1, -1 do
      if shapes[i][1] == rx and shapes[i][2] == rz then table.remove(shapes, i) end
    end
    table.insert(shapes, 1, { rx, rz })
  end
  local costs = grid.costs or { W_COST }
  sab.Debug("grid: cell %.0f x %.0f x %.0f m in %d^3 occupancy cells, estimated footprint %d x %d cells, %d footprints, %d modules, %.0f module cells, poses %.1f s",
    probe.u[1], probe.u[2], probe.u[3], probe.R, s, s, #shapes, #base, cells, getElapsedTime() - started)
  -- the layouts with the fewest failed modules
  local cands = {}
  local frames, packs, slot, wCost = 0, 0, 0, W_COST
  local centre = C.GetBuildPlotCenterOffset(sab.menu.container)
  run.packProgress = { pack = 0, packs = #shapes * #costs, module = 0, modules = #base }
  local rooms = {}
  local own = false
  ---@async
  local function packOne(sx, sz, short)
    -- the module count restarts with the pack: its setup runs frames before the first module
    run.packProgress.module = 0
    local shape = sx .. "x" .. sz
    rooms[shape] = rooms[shape] or dockRoom(kit, base, sx, sz, tallest, S, probe.R, rootY, run.rootPier)
    rooms[shape].own = own
    local lid = grid.lid and math.ceil((cells + (S and S.cells or 0)) / (sx * sz)) or nil
    local g = layout(kit, base, sx, sz, tallest, run.packProgress, S, probe.R, rootY, run.rootPier, short,
      short and height + grid.shortRise or nil, rooms[shape], lid)
    frames, packs = frames + g.frames, packs + 1
    if g.over then return g end
    -- a seeded grid keeps the lattice's origin
    if not S then
      local H = g.top + 1
      g.origin = { centre.x - (g.sx - 1) * g.u[1] / 2, centre.y - (H - 1) * g.u[2] / 2, centre.z - (g.sz - 1) * g.u[3] / 2 }
    end
    if not cands[1] or #g.failed < #cands[1].failed then
      cands = { g }
    elseif #g.failed == #cands[1].failed then
      cands[#cands + 1] = g
    end
    -- a dock left out that the room check has a place for: once more, from here on every dock at that place first
    if g.missed and not own and grid.openRow then
      own = true
      return packOne(sx, sz, short)
    end
    return g
  end
  local function best()
    local g = cands[1]
    for _, c in ipairs(cands) do
      if better(c, g) then g = c end
    end
    return g
  end
  -- the estimate is the same for every shape: once a short pack rises over the cap, the rest pack plain only
  local shortPaths = grid.shortPaths
  for _, shape in ipairs(shapes) do
    for _, cost in ipairs(costs) do
      W_COST = cost
      slot = slot + 1
      run.packProgress.pack = slot
      if shortPaths and packOne(shape[1], shape[2], true).over then shortPaths = false end
      if not shortPaths then packOne(shape[1], shape[2], false) end
    end
    -- a shape with nothing failed ends the search: the later shapes save connectors at best, at a full pack each
    if #cands[1].failed == 0 then break end
  end
  -- the best short layout leaves an item out, takes more connectors than items or rises a floor over the estimate:
  -- its shape plain too
  local b = best()
  if b.short and (#b.failed > 0 or b.connectors > #base or b.top > height + 1) then
    W_COST = b.cost
    packOne(b.sx, b.sz, false)
  end
  W_COST = wCost
  -- docks past the room check's counts stay out on any grid
  local lost = S and S.loose and #cands[1].failed or 0
  for _, macro in ipairs(S and not S.loose and cands[1].failed or NONE) do
    if not sab.geo.column(macro) then lost = lost + 1 end
  end
  if lost > 0 then
    sab.Debug("grid: %d modules find no place on the station's free connections, a detached grid instead", lost)
    run.seed = nil
    if sab.DetachedRoot(run) then return pack(run) end
    run.seed = S
  end
  ---@type table
  local g = best()
  ---@type table
  local D = dockState(g, run.kit)
  grid.lastDocks = D
  for _, M in ipairs(g.modules) do M.item.gridRec = M end
  for _, M in ipairs(g.docks) do M.item.gridRec = M end
  if run.detached and not detach(g, D, run) then error("no side of the station keeps the layout clear within the plot cap", 0) end
  local box = layoutBox(D)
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
    sab.StopRun("grid layout failed", true)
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

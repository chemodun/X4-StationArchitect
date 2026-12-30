-- Station Architect: the "few connectors" layout. Modules snap onto each other and onto those of a standing station, a connector stands only
-- where nothing else holds. Sizes, connections, approach zones and the connectors come from the game at run time.
---@diagnostic disable-next-line: unresolved-require
local ffi = require("ffi")
local C = ffi.C

local sab = StationArchitect
local direct = {}
sab.direct = direct

local abs, min, max, floor, ceil, huge, exp = math.abs, math.min, math.max, math.floor, math.ceil, math.huge, math.exp

-- The packer: modules carry each other, connectors only where nothing else holds. The skeleton (modules with two and more connections) first, the
-- one-ended ones by best fit, then small groups are cut out and rebuilt under a falling limit of connectors.
-- case = { items = { { macro, count, turn } }, modules = { [macro] = { box = { c, h }, snaps = { { name, pos, dir } }, zones = { { min, max } }, connector } } };
-- BUDGET: km3 of plot, TOTAL: work units, most: the plot limit in km, tick(done, total): called while it works, weights: overrides of P.
-- case.stand = { nodes = { { macro, pos, rows, shut, idx } }, km, spare, lo, hi }: a standing station, its modules stay (shut: connections taken) and
-- carry the new ones; lo, hi: how far the plot reaches, spare: the km it may still grow, past: a module stands beyond it, per axis.
-- Returns the nodes in build order (nil: none), the work done and the plot it went for. Same input, same result.
local band, bxor = bit.band, bit.bxor
local BIT = {} -- a lone bit's number
for i = 0, 31 do BIT[bit.lshift(1, i)] = i end
---@async
local function crossesOf(nodes)
  local n = 0
  for _, node in ipairs(nodes) do
    if node.pose.m.conn and not node.fixed then n = n + 1 end
  end
  return n
end

function direct.Pack(case, BUDGET, TOTAL, most, tick, weights)
  local W = 0
  local P = {
    -- a place's cost: growth of the box, distance from its centre, free connections it blocks and leaves open, an early connection for a late
    -- module, chance, an approach lane through the block
    grow = 2, dist = 0.25, block = 1, own = 0.8, turn = 1.5, noise = 0.6, lane = 0.05,
    -- a layout's cost: a connector and a missing module (cc, miss2; miss outside a start), box, free connections; the weight of a module by
    -- volume and of a pier, and what it gains while it stays out
    cc = 0.2, miss2 = 1, miss = 2, box = 0.5, free = 0.05, vw = 0.3, lw = 4, up = 0.1,
    -- a round: modules cut out (ruin), the most with what they carry (cap; at the share wide 40), the share that forces a module in (ep) or
    -- moves one (mv), its tries and the most it may cut, tries for an arm of two connectors, connections left out by chance (blink)
    ruin = 7, cap = 11, wide = 0.02, ep = 0.2, mv = 0.25, etry = 30, emax = 12, arm = 1, blink = 0.02,
    -- the search: starts and shapes, each one's share of the work, the temperature from t0 to t2 over ph, the first limit of connectors (times the
    -- lower bound), its fall, the share without success that raises it, the share after which the plot grows, the share spent on at the lower bound, rounds between two roots
    starts = 8, shapes = 3, share = 0.02, t0 = 0.6, t2 = 0.35, ph = 0.02, lim0 = 1.5, drop = 0.35, stall = 0.02, widen = 0.4, stay = 0.02, rr = 500, big = 4,
    -- beat: connectors another plan needs; no search when the lower bound is above that (from sureFrom on times sure, never reached in tests), and it
    -- ends at the share tell when it is far from that
    beat = nil, sure = 1.5, sureFrom = 5, tell = 0.3, crossesOf = crossesOf,
    -- stay on a standing station: often no connector at all from the start, the work goes into the plot
    stayStand = 0.15,
    -- on a standing station: a place past its plot, a layout's cost for each km the plot grows and the most of it, less than a connector
    past = 1, out = 0.25, outMost = 0.9,
    -- the caches' most: nodes put down, candidates, poses
    log = 2000, cands = 15000, poses = 60000,
    -- warm: the layout of a similar station to start from (direct.last), its share of the work
    warm = nil, warmShare = 0.4,
  }
  local stand = case.stand
  if stand then P.stay = P.stayStand end
  for k, v in pairs(weights or {}) do
    P[k] = v
  end
  local function rest() tick(W, TOTAL) end
  local seed = P.seed or 4711
  local function rnd()
    seed = seed * 16807 % 2147483647
    return seed / 2147483647
  end
  local function ri(n) return floor(rnd() * n) + 1 end
  local function clean(v)
    for k = 1, 3 do
      local r = floor(v[k] + 0.5)
      if abs(v[k] - r) < 1e-4 then v[k] = r end
    end
    local l = (v[1] ^ 2 + v[2] ^ 2 + v[3] ^ 2) ^ 0.5
    return { v[1] / l + 0, v[2] / l + 0, v[3] / l + 0 }
  end
  local function crossp(a, b) return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] } end
  local function upOf(d) return abs(d[2]) > 0.9 and { 0, 0, 1 } or { 0, 1, 0 } end
  local function frame(d, u) -- rows d, u', d x u'
    local t = d[1] * u[1] + d[2] * u[2] + d[3] * u[3]
    u = clean({ u[1] - t * d[1], u[2] - t * d[2], u[3] - t * d[3] })
    return { d, u, clean(crossp(d, u)) }
  end
  local M, macros = {}, {}
  for m in pairs(case.modules) do
    macros[#macros + 1] = m
  end
  table.sort(macros)
  for _, m in ipairs(macros) do
    local d = case.modules[m]
    local e = { name = m, conn = d.connector and true or false, own = not d.standing, box = d.box, zones = {}, snaps = {} }
    for i, z in ipairs(d.zones) do
      e.zones[i] = {
        c = { (z.min[1] + z.max[1]) / 2, (z.min[2] + z.max[2]) / 2, (z.min[3] + z.max[3]) / 2 },
        h = { (z.max[1] - z.min[1]) / 2, (z.max[2] - z.min[2]) / 2, (z.max[3] - z.min[3]) / 2 },
        side = z.side,
      }
      e.deck = e.deck or z.side ~= nil
    end
    for i, s in ipairs(d.snaps) do
      local f = clean({ s.dir[1], s.dir[2], s.dir[3] })
      e.snaps[i] = { name = s.name, pos = s.pos, dir = f, fr = frame(f, upOf(f)) }
    end
    e.deg = e.deck and 1 or #e.snaps -- a deck hangs on one side, the others stay open
    e.vol = 8 * d.box.h[1] * d.box.h[2] * d.box.h[3] / 1e9
    M[m] = e
  end
  local function rot(v, r)
    return v[1] * r[1][1] + v[2] * r[2][1] + v[3] * r[3][1], v[1] * r[1][2] + v[2] * r[2][2] + v[3] * r[3][2], v[1] * r[1][3] + v[2] * r[2][3] + v[3] * r[3][3]
  end
  local function turned(c, h, r, o)
    local x, y, z = rot(c, r)
    local a = abs(r[1][1]) * h[1] + abs(r[2][1]) * h[2] + abs(r[3][1]) * h[3]
    local b = abs(r[1][2]) * h[1] + abs(r[2][2]) * h[2] + abs(r[3][2]) * h[3]
    local d = abs(r[1][3]) * h[1] + abs(r[2][3]) * h[2] + abs(r[3][3]) * h[3]
    return { x - a - o[1], y - b - o[2], z - d - o[3], x + a - o[1], y + b - o[2], z + d - o[3] }
  end
  -- key of a joint: direction and the up axis modulo quarter rolls
  local function jkey(d, u)
    local b, bu
    local w = clean(crossp(d, u))
    for _, c in ipairs({ u, w, { -u[1], -u[2], -u[3] }, { -w[1], -w[2], -w[3] } }) do
      local k = string.format("%.3f,%.3f,%.3f", c[1] + 0, c[2] + 0, c[3] + 0):gsub("%-0%.000", "0.000")
      if not b or k > b then
        b, bu = k, c
      end
    end
    return string.format("%.3f,%.3f,%.3f|", d[1], d[2], d[3]):gsub("%-0%.000", "0.000") .. b, bu
  end
  local JN = 0 -- poses made
  local PROBE_W, PROBE_L = 190, 385
  local JG, joints = 0, {} -- key -> { dir, up, poses = { macro -> list } }
  local function joint(d, u)
    local k, bu = jkey(d, u)
    local j = joints[k]
    if not j then
      j = { d = d, u = bu, poses = {} }
      joints[k] = j
    end
    return j
  end
  local function mkpose(m, own, R, shut)
    local e = M[m]
    local o = own and { rot(e.snaps[own].pos, R) } or { 0, 0, 0 }
    local p = { m = e, own = own, R = R, off = o, b = turned(e.box.c, e.box.h, R, o), z = {}, s = {}, ns = #e.snaps }
    for _, z in ipairs(e.zones) do
      local open = true -- but for the side it hangs on; the root's neighbour takes its first connection
      for i, s in ipairs(z.side and e.snaps or {}) do
        local held = i == (own or 1)
        if shut then held = shut[i] end
        if held and z.side[1] * s.dir[1] + z.side[2] * s.dir[2] + z.side[3] * s.dir[3] >= 0.5 then open = false end
      end
      if open then p.z[#p.z + 1] = turned(z.c, z.h, R, o) end
    end
    for i, s in ipairs(e.snaps) do
      local x, y, z = rot(s.pos, R)
      local d, u = clean({ rot(s.dir, R) }), clean({ rot(s.fr[2], R) })
      x, y, z = x - o[1], y - o[2], z - o[3]
      local cx, cy, cz, hl = x + d[1] * (PROBE_L + 5) / 2, y + d[2] * (PROBE_L + 5) / 2, z + d[3] * (PROBE_L + 5) / 2, (PROBE_L - 5) / 2
      local hx, hy, hz = abs(d[1]) * hl + (1 - abs(d[1])) * PROBE_W, abs(d[2]) * hl + (1 - abs(d[2])) * PROBE_W, abs(d[3]) * hl + (1 - abs(d[3])) * PROBE_W
      p.s[i] = { x = x, y = y, z = z, d = d, u = u, pb = { cx - hx, cy - hy, cz - hz, cx + hx, cy + hy, cz + hz } }
    end
    return p
  end
  local function sig(p)
    local t = {}
    for i, s in ipairs(p.s) do
      if i ~= p.own then t[#t + 1] = string.format("%.0f,%.0f,%.0f,%.2f,%.2f,%.2f", s.x, s.y, s.z, s.d[1], s.d[2], s.d[3]) end
    end
    table.sort(t)
    for _, l in ipairs({ { p.b }, p.z }) do
      for _, b in ipairs(l) do
        for k = 1, 6 do
          t[#t + 1] = string.format("%.0f", b[k])
        end
      end
    end
    return (table.concat(t, ";"):gsub("%-0([,;%.])", "0%1"))
  end
  local function posesOf(j, m)
    local l = j.poses[m]
    if l then return l end
    l = {}
    j.poses[m] = l
    local seen, f = {}, { -j.d[1], -j.d[2], -j.d[3] }
    for own, s in ipairs(M[m].snaps) do
      local u = j.u
      for _ = 1, 4 do
        local W, L, R = frame(f, u), s.fr, { {}, {}, {} }
        for a = 1, 3 do
          for b = 1, 3 do
            local v = L[1][a] * W[1][b] + L[2][a] * W[2][b] + L[3][a] * W[3][b]
            local r = floor(v + 0.5)
            if abs(v - r) < 1e-7 then v = r + 0 end
            R[a][b] = v
          end
        end
        local p = mkpose(m, own, R)
        local k = sig(p)
        if not seen[k] then
          seen[k] = true
          l[#l + 1] = p
          JN = JN + 1
        end
        u = W[3]
      end
    end
    return l
  end

  local X1, Y1, Z1, X2, Y2, Z2, N, node = {}, {}, {}, {}, {}, {}, 0, {}
  local zx1, zy1, zz1, zx2, zy2, zz2, zn, ZN = {}, {}, {}, {}, {}, {}, {}, 0
  local pool, conns = {}, 0
  local bb = { 0, 0, 0, 0, 0, 0 }
  local LOG, LN = {}, 0 -- every node ever put down, for the caches
  -- bodies by slabs of 1 km, as bit sets of 32 slots a word: LO.. those that begin in a slab or before it, HI.. those that end in it or after
  local modules = 0
  for _, it in ipairs(case.items) do modules = modules + (it.count or 1) end
  if stand then modules = modules + #stand.nodes end
  local SLABS, WORDS = 24, max(64, ceil(modules / 8)) -- room for four times the modules
  local LOX, LOY, LOZ, HIX, HIY, HIZ, slots, slotted, NS = {}, {}, {}, {}, {}, {}, {}, {}, 0
  for i = 0, SLABS * WORDS do
    LOX[i], LOY[i], LOZ[i], HIX[i], HIY[i], HIZ[i] = 0, 0, 0, 0, 0, 0
  end
  local function slab(v)
    v = floor(v / 1000) + SLABS / 2
    return (v < 0 and 0 or v >= SLABS and SLABS - 1 or v) * WORDS
  end
  local function mark(n, v) -- v: the slot's bit, negative to take it out
    local w, top = n.word, (SLABS - 1) * WORDS
    for b = slab(n.x1) + w, top + w, WORDS do LOX[b] = LOX[b] + v end
    for b = slab(n.y1) + w, top + w, WORDS do LOY[b] = LOY[b] + v end
    for b = slab(n.z1) + w, top + w, WORDS do LOZ[b] = LOZ[b] + v end
    for b = w, slab(n.x2) + w, WORDS do HIX[b] = HIX[b] + v end
    for b = w, slab(n.y2) + w, WORDS do HIY[b] = HIY[b] + v end
    for b = w, slab(n.z2) + w, WORDS do HIZ[b] = HIZ[b] + v end
  end
  local function take(n)
    local s = slots[#slots]
    if s then
      slots[#slots] = nil
    else
      s, NS = NS, NS + 1
    end
    slotted[s], n.slot, n.word = n, s, floor(s / 32)
    mark(n, 2 ^ (s % 32))
  end
  local function give(n)
    mark(n, -2 ^ (n.slot % 32))
    slotted[n.slot] = nil
    slots[#slots + 1] = n.slot
  end
  local function add(n)
    N = N + 1
    take(n)
    node[N], n.i = n, N
    LN = LN + 1
    LOG[LN] = n
    X1[N], Y1[N], Z1[N], X2[N], Y2[N], Z2[N] = n.x1, n.y1, n.z1, n.x2, n.y2, n.z2
    for _, z in ipairs(n.pose.z) do
      ZN = ZN + 1
      zn[ZN] = n
      zx1[ZN], zy1[ZN], zz1[ZN], zx2[ZN], zy2[ZN], zz2[ZN] =
        n.x + z[1] - 10, n.y + z[2] - 10, n.z + z[3] - 10, n.x + z[4] + 10, n.y + z[5] + 10, n.z + z[6] + 10
    end
    if n.par then
      n.par.used[n.ps] = n
      n.par.kids = n.par.kids + 1
    end
    if n.pose.m.conn and not n.fixed then conns = conns + 1 end
  end
  local function del(n)
    local i, l = n.i, N
    node[i], X1[i], Y1[i], Z1[i], X2[i], Y2[i], Z2[i] = node[l], X1[l], Y1[l], Z1[l], X2[l], Y2[l], Z2[l]
    node[i].i = i
    node[l] = nil
    N = N - 1
    n.i = nil
    give(n)
    if #n.pose.z > 0 then
      local w = 0
      for r = 1, ZN do
        if zn[r] ~= n then
          w = w + 1
          zn[w], zx1[w], zy1[w], zz1[w], zx2[w], zy2[w], zz2[w] = zn[r], zx1[r], zy1[r], zz1[r], zx2[r], zy2[r], zz2[r]
        end
      end
      ZN = w
    end
    if n.par then
      n.par.used[n.ps] = nil
      n.par.kids = n.par.kids - 1
    end
    if n.pose.m.conn then conns = conns - 1 end
  end
  local function mk(pose, x, y, z, par, ps, item, turn)
    local b = pose.b
    local n = {
      pose = pose,
      x = x,
      y = y,
      z = z,
      x1 = x + b[1],
      y1 = y + b[2],
      z1 = z + b[3],
      x2 = x + b[4],
      y2 = y + b[5],
      z2 = z + b[6],
      par = par,
      ps = ps,
      used = {},
      c = {},
      pw = {},
      kids = 0,
      item = item,
      turn = turn,
      zoned = #pose.z > 0,
    }
    if pose.own then n.used[pose.own] = par end
    return n
  end
  local function bounds()
    local a, b, c, d, e, f = huge, huge, huge, -huge, -huge, -huge
    for i = 1, N do
      if X1[i] < a then a = X1[i] end
      if Y1[i] < b then b = Y1[i] end
      if Z1[i] < c then c = Z1[i] end
      if X2[i] > d then d = X2[i] end
      if Y2[i] > e then e = Y2[i] end
      if Z2[i] > f then f = Z2[i] end
    end
    bb[1], bb[2], bb[3], bb[4], bb[5], bb[6] = a, b, c, d, e, f
  end
  -- plot shapes inside the budget, the ones with most room per surface first; asked: the budget, or the least the longest modules need
  local shapes, DX, DY, DZ, asked = {}, 0, 0, 0, BUDGET
  do
    local need = { 0, 0, 0 } -- the longest, middle and shortest side any module asks for
    for _, it in ipairs(case.items) do
      local h = M[it.macro].box.h
      local d = { 2 * h[1], 2 * h[2], 2 * h[3] }
      table.sort(d)
      for k = 1, 3 do
        need[k] = max(need[k], ceil((d[k] + 20.1) / 1000))
      end
    end
    local B = max(BUDGET, need[1] * need[2] * need[3])
    local km = stand and stand.km or need
    most = max(most, km[1], km[2], km[3])
    B = max(B, km[1] * km[2] * km[3])
    repeat
      for a = km[1], most do
        for b = stand and km[2] or max(a, need[2]), most do
          local c = min(most, floor(B / (a * b) + 1e-9))
          local d = { a, b, c }
          table.sort(d)
          if c >= (stand and km[3] or max(b, need[3])) and d[1] >= need[1] and d[2] >= need[2] and d[3] >= need[3] then
            shapes[#shapes + 1] = { a, b, c, v = (a * b * c) ^ 2 / (a * b + b * c + a * c) }
          end
        end
      end
      asked = B
      B = B * 1.2 -- round a standing station the longest new module may need more
    until #shapes > 0 or not stand or B > 2 * most ^ 3
    table.sort(shapes, function(p, q)
      if p.v ~= q.v then return p.v > q.v end
      if p[1] ~= q[1] then return p[1] < q[1] end
      return p[2] < q[2]
    end)
  end
  if #shapes == 0 then return nil, W, asked end
  local function grown(k, lo, hi) -- km the plot grows on an axis for the new modules; what stands may reach past it
    if stand.past[k] then
      local a, b = k == 1 and X1 or k == 2 and Y1 or Z1, k == 1 and X2 or k == 2 and Y2 or Z2
      for i = 1, N do
        if not node[i].fixed then lo, hi = min(lo, a[i]), max(hi, b[i]) end
      end
    else
      lo, hi = min(bb[k], lo), max(bb[k + 3], hi)
    end
    -- as plot.change counts: a face that moves ends on a whole km from the station's position
    local c, sum = stand.centre[k], 0
    if hi > stand.hi[k] then
      local face = (stand.hi[k] + 9 + c) / 1000
      sum = max(face, ceil((hi + 10 + c) / 1000 - 0.001)) - face
    end
    if lo < stand.lo[k] then
      local face = (9 - stand.lo[k] - c) / 1000
      sum = sum + max(face, ceil((10 - lo - c) / 1000 - 0.001)) - face
    end
    return sum
  end
  local function inPlot(x1, y1, z1, x2, y2, z2)
    local small = max(bb[4], x2) - min(bb[1], x1) <= DX and max(bb[5], y2) - min(bb[2], y1) <= DY and max(bb[6], z2) - min(bb[3], z1) <= DZ
    if not stand then return small end
    local a, b, c = grown(1, x1, x2), grown(2, y1, y2), grown(3, z1, z2)
    if a + b + c == 0 then return true end -- the plot it has is free to use
    return small and a <= stand.spare[1] and b <= stand.spare[2] and c <= stand.spare[3]
  end

  -- does the body stand free? q = partner index (skipped), lim = partner overlap allowed
  local last = 1
  local function bodyHit(x1, y1, z1, x2, y2, z2, q)
    W = W + 1 + N / 32
    x1, y1, z1, x2, y2, z2 = x1 + 0.45, y1 + 0.45, z1 + 0.45, x2 - 0.45, y2 - 0.45, z2 - 0.45
    local i = last
    if i <= N and x1 < X2[i] and x2 > X1[i] and y1 < Y2[i] and y2 > Y1[i] and z1 < Z2[i] and z2 > Z1[i] and i ~= q then return i end
    local a, b, c, d, e, f = slab(x2), slab(y2), slab(z2), slab(x1), slab(y1), slab(z1)
    local hit
    for w = 0, floor((NS - 1) / 32) do
      local m = band(LOX[a + w], HIX[d + w], LOZ[c + w], HIZ[f + w], LOY[b + w], HIY[e + w])
      while m ~= 0 do
        local low = band(m, -m)
        m = bxor(m, low)
        i = slotted[w * 32 + BIT[low]].i
        if (not hit or i < hit) and i ~= q and x1 < X2[i] and x2 > X1[i] and y1 < Y2[i] and y2 > Y1[i] and z1 < Z2[i] and z2 > Z1[i] then hit = i end
      end
    end
    last = hit or last
    return hit
  end
  -- candidates: every pose of a macro on one connection of a node, with the node last seen in its way
  local function staticOk(p, x, y, z, par)
    local b, cross = p.b, p.m.conn or par.pose.m.conn
    if cross then return true end
    local x1, y1, z1, x2, y2, z2 = x + b[1], y + b[2], z + b[3], x + b[4], y + b[5], z + b[6]
    if min(min(x2, par.x2) - max(x1, par.x1), min(y2, par.y2) - max(y1, par.y1), min(z2, par.z2) - max(z1, par.z1)) > 4.9 then return false end
    if p.m == par.pose.m then return true end
    for _, w in ipairs(par.pose.z) do
      if
        x1 < par.x + w[4] + 10
        and x2 > par.x + w[1] - 10
        and y1 < par.y + w[5] + 10
        and y2 > par.y + w[2] - 10
        and z1 < par.z + w[6] + 10
        and z2 > par.z + w[3] - 10
      then
        return false
      end
    end
    for _, w in ipairs(p.z) do
      if
        par.x1 < x + w[4] + 10
        and par.x2 > x + w[1] - 10
        and par.y1 < y + w[5] + 10
        and par.y2 > y + w[2] - 10
        and par.z1 < z + w[6] + 10
        and par.z2 > z + w[3] - 10
      then
        return false
      end
    end
    return true
  end
  local function jointOf(s)
    if s.jg ~= JG then
      s.j, s.jg = joint(s.d, s.u), JG
    end
    return s.j
  end
  local CN = 0 -- candidates made since the caches were last dropped
  local function candsOf(n, k, macro)
    local t = n.c[k]
    if not t then
      t = {}
      n.c[k] = t
    end
    local l = t[macro]
    if l then return l end
    -- the poses that go with the carrier's own: the same for every node of its pose
    local s = n.pose.s[k]
    if s.fg ~= JG then s.f, s.fg = {}, JG end
    local ok = s.f[macro]
    if not ok then
      ok = {}
      s.f[macro] = ok
      for _, p in ipairs(posesOf(jointOf(s), macro)) do
        if staticOk(p, n.x + s.x, n.y + s.y, n.z + s.z, n) then ok[#ok + 1] = p end
      end
    end
    local x, y, z = n.x + s.x, n.y + s.y, n.z + s.z
    l = {}
    t[macro] = l
    for i = 1, #ok do
      local p = ok[i]
      local b = p.b
      l[i] = { x + b[1], y + b[2], z + b[3], x + b[4], y + b[5], z + b[6], p, -1e9, false, false }
    end
    CN = CN + #ok
    return l
  end
  local function lanes(c, m) -- does the standing node m stand in a lane of the candidate c
    local p = c[7]
    local b = p.b
    local x, y, z = c[1] - b[1], c[2] - b[2], c[3] - b[3]
    for _, w in ipairs(p.z) do
      if
        m.x1 < x + w[4] + 10
        and m.x2 > x + w[1] - 10
        and m.y1 < y + w[5] + 10
        and m.y2 > y + w[2] - 10
        and m.z1 < z + w[6] + 10
        and m.z2 > z + w[3] - 10
      then
        return true
      end
    end
    return false
  end
  local function clash(c, m) -- candidate c against the standing node m
    local x1, y1, z1, x2, y2, z2 = c[1], c[2], c[3], c[4], c[5], c[6]
    if x1 + 0.45 < m.x2 and x2 - 0.45 > m.x1 and y1 + 0.45 < m.y2 and y2 - 0.45 > m.y1 and z1 + 0.45 < m.z2 and z2 - 0.45 > m.z1 then return true end
    if m.zoned then
      for _, w in ipairs(m.pose.z) do
        if x1 < m.x + w[4] + 10 and x2 > m.x + w[1] - 10 and y1 < m.y + w[5] + 10 and y2 > m.y + w[2] - 10 and z1 < m.z + w[6] + 10 and z2 > m.z + w[3] - 10 then
          return true
        end
      end
    end
    return c[7].z[1] ~= nil and lanes(c, m)
  end
  local function fits(c, par) -- a candidate whose blocker is gone
    local x1, y1, z1, x2, y2, z2 = c[1], c[2], c[3], c[4], c[5], c[6]
    if LN - c[8] < N then
      for i = c[8] + 1, LN do
        local m = LOG[i]
        if m.i and m ~= par and (m.zoned or c[7].z[1] or x1 + 0.45 < m.x2 and x2 - 0.45 > m.x1) and clash(c, m) then
          c[9] = m
          return false
        end
      end
    else
      local i = bodyHit(x1, y1, z1, x2, y2, z2, par.i or 0)
      if i then
        c[9] = node[i]
        return false
      end
      if c[7].z[1] then
        for i = 1, N do
          if node[i] ~= par and clash(c, node[i]) then
            c[9] = node[i]
            return false
          end
        end
      else
        for i = 1, ZN do
          if x1 < zx2[i] and x2 > zx1[i] and y1 < zy2[i] and y2 > zy1[i] and z1 < zz2[i] and z2 > zz1[i] and zn[i] ~= par then
            c[9] = zn[i]
            return false
          end
        end
      end
    end
    c[8] = LN
    return inPlot(x1, y1, z1, x2, y2, z2)
  end

  local ends, EN = {}, 0
  local function probeFree(n, k)
    local w = n.pw[k]
    if w and w.i then return false end
    local b = n.pose.s[k].pb
    local i = bodyHit(n.x + b[1], n.y + b[2], n.z + b[3], n.x + b[4], n.y + b[5], n.z + b[6], n.i)
    if i then
      n.pw[k] = node[i]
      return false
    end
    return true
  end
  -- a deck offers nothing further: it hangs on its one connection, as the root on its first
  local function addEnds(n)
    local deck = n.pose.m.deck
    if deck and (n.par or n.fixed and not n.lone) then return end
    for k, s in ipairs(n.pose.s) do
      if not n.used[k] and not (n.shut and n.shut[k]) and not (deck and k > 1) then
        EN = EN + 1
        ends[EN] = { n = n, k = k, x = n.x + s.x, y = n.y + s.y, z = n.z + s.z, b = s.pb, ok = probeFree(n, k), turn = n.turn }
      end
    end
  end
  local function buildEnds()
    EN = 0
    for i = 1, N do
      addEnds(node[i])
    end
    for i = EN + 1, #ends do
      ends[i] = nil
    end
  end
  local function afterAdd(n)
    local w = 0
    for i = 1, EN do
      local e = ends[i]
      if not e.n.used[e.k] then
        w = w + 1
        ends[w] = e
        if e.ok then
          local b, m = e.b, e.n
          if m.x + b[1] < n.x2 and m.x + b[4] > n.x1 and m.y + b[2] < n.y2 and m.y + b[5] > n.y1 and m.z + b[3] < n.z2 and m.z + b[6] > n.z1 then
            e.ok = false
          end
        end
      end
    end
    for i = w + 1, EN do
      ends[i] = nil
    end
    EN = w
    addEnds(n)
    bb[1], bb[2], bb[3], bb[4], bb[5], bb[6] = min(bb[1], n.x1), min(bb[2], n.y1), min(bb[3], n.z1), max(bb[4], n.x2), max(bb[5], n.y2), max(bb[6], n.z2)
  end
  local TURNS = 1
  local function score(p, e, x, y, z, turn)
    W = W + EN / 8
    local b = p.b
    local x1, y1, z1, x2, y2, z2 = x + b[1], y + b[2], z + b[3], x + b[4], y + b[5], z + b[6]
    -- free connections must not meet others by chance
    for k, s in ipairs(p.s) do
      if k ~= p.own then
        local sx, sy, sz = x + s.x, y + s.y, z + s.z
        for i = 1, EN do
          local o = ends[i]
          if o ~= e and abs(o.x - sx) + abs(o.y - sy) + abs(o.z - sz) < 21 then return nil end
        end
      end
    end
    local dx, dy, dz = bb[4] - bb[1], bb[5] - bb[2], bb[6] - bb[3]
    local v0 = dx * dy * dz
    local v1 = (max(bb[4], x2) - min(bb[1], x1)) * (max(bb[5], y2) - min(bb[2], y1)) * (max(bb[6], z2) - min(bb[3], z1))
    local s = P.grow * (v1 - v0) / 1e9 / BUDGET
      + P.dist * (abs((x1 + x2 - bb[1] - bb[4]) / dx) + abs((y1 + y2 - bb[2] - bb[5]) / dy) + abs((z1 + z2 - bb[3] - bb[6]) / dz))
    for i = 1, EN do
      local o = ends[i]
      if o.ok and o ~= e then
        local b, m = o.b, o.n
        if m.x + b[1] < x2 and m.x + b[4] > x1 and m.y + b[2] < y2 and m.y + b[5] > y1 and m.z + b[3] < z2 and m.z + b[6] > z1 then s = s + P.block end
      end
    end
    for k, q in ipairs(p.s) do
      if k ~= p.own then
        local w = q.pb
        if not bodyHit(x + w[1], y + w[2], z + w[3], x + w[4], y + w[5], z + w[6]) then s = s - P.own end
      end
    end
    for _, w in ipairs(p.z) do
      local a, c, d = min(bb[4], x + w[4]) - max(bb[1], x + w[1]), min(bb[5], y + w[5]) - max(bb[2], y + w[2]), min(bb[6], z + w[6]) - max(bb[3], z + w[3])
      if a > 0 and c > 0 and d > 0 then s = s + P.lane * a * c * d / 1e9 end
    end
    if stand then
      local lo, hi = stand.lo, stand.hi
      if x1 < lo[1] or y1 < lo[2] or z1 < lo[3] or x2 > hi[1] or y2 > hi[2] or z2 > hi[3] then s = s + P.past end
    end
    return s + P.turn * (turn - e.turn) / TURNS + P.noise * rnd()
  end

  local conMulti = {}
  do
    local seen = {}
    local best = 0
    for _, m in ipairs(macros) do
      if M[m].conn and M[m].own then best = max(best, #M[m].snaps) end
    end
    for _, m in ipairs(macros) do
      if M[m].conn and M[m].own and #M[m].snaps >= min(best, 4) then
        local k = sig(mkpose(m, nil, { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }))
        if not seen[k] then
          seen[k] = true
          conMulti[#conMulti + 1] = m
        end
      end
    end
  end
  local conAll = {} -- every connector of two and more connections, one of a shape
  do
    local seen = {}
    for _, m in ipairs(macros) do
      if M[m].conn and M[m].own and #M[m].snaps >= 2 then
        local k = sig(mkpose(m, nil, { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }))
        if not seen[k] then
          seen[k] = true
          conAll[#conAll + 1] = m
        end
      end
    end
  end
  local open = 0 -- connections a standing station offers
  for _, f in ipairs(stand and stand.nodes or {}) do
    f.pose = mkpose(f.macro, nil, f.rows, f.shut)
    for k = 1, M[f.macro].deck and 0 or f.pose.ns do
      if not f.shut[k] then open = open + 1 end
    end
  end
  -- nothing but docks no module hangs on: each takes one, as a dock that starts a new station
  for _, f in ipairs(stand and open == 0 and stand.nodes or {}) do
    local lone = M[f.macro].deck
    for k = 1, f.pose.ns do
      if f.shut[k] then lone = false end
    end
    if lone then f.lone, f.pose, open = true, mkpose(f.macro, nil, f.rows), open + 1 end
  end
  if stand and open == 0 then return nil, W, asked end
  do -- without a connector that branches, modules with too few connections never make one station
    local branch, n, ends = false, 0, 0
    for _, m in ipairs(conAll) do
      branch = branch or #M[m].snaps > 2
    end
    for _, it in ipairs(case.items) do
      n, ends = n + it.count, ends + it.count * M[it.macro].deg
    end
    if not branch and ends + open < 2 * (stand and n or n - 1) then return nil, W, asked end
  end
  local jr -- journal of added nodes
  local LIMIT, CC, MISS = huge, 1, P.miss -- connectors allowed, weight of a connector and of a missing module
  local function place(p, e, item, turn)
    local n = mk(p, e.x, e.y, e.z, e.n, e.k, item, turn)
    add(n)
    afterAdd(n)
    jr[#jr + 1] = n
    return n
  end
  local HASTE = false -- stop at the first complete plan
  local over = false -- true while the plot is larger than asked for
  local function insert(it, any, on)
    local bs, bp, be
    if over and it.deg < 3 and not any and not (stand and modules == #stand.nodes + 1) then -- never close the last way to go on
      local c = 0
      for i = 1, EN do
        if ends[i].turn <= it.turn and ends[i].ok then c = c + 1 end
      end
      if c < 4 then return false end
    end
    for i = 1, EN do
      local e = ends[i]
      rest()
      if e.turn <= it.turn and (not on or e.n == on) and rnd() > P.blink then
        local l, n = candsOf(e.n, e.k, it.macro), e.n
        W = W + #l
        for i = 1, #l do
          local c = l[i]
          local w = c[9]
          if not (w and w.i) and fits(c, n) then
            local s = score(c[7], e, e.x, e.y, e.z, it.turn)
            if s and (not bs or s < bs) then
              bs, bp, be = s, c[7], e
            end
          end
        end
      end
    end
    if bs then
      place(bp, be, it, it.turn)
      return true
    end
  end
  -- a connector on some end that then takes the module
  local function insertCon(it, tries, on)
    local bs, bn, be, bq, bk
    for t = 1, min(tries, EN) do
      rest()
      local e = ends[tries >= EN and t or ri(EN)]
      if e.turn <= it.turn and (not on or e.n == on) then
        for _, m in ipairs(conMulti) do
          for _, c in ipairs(candsOf(e.n, e.k, m)) do
            W = W + 1
            local p, w = c[7], c[9]
            if not (w and w.i) and fits(c, e.n) then
              local s
              local n = c[10]
              if not n then
                n = mk(p, e.x, e.y, e.z, e.n, e.k, nil, e.turn)
                c[10] = n
              end
              for k = 1, p.ns do
                if k ~= p.own then
                  local l, at = candsOf(n, k, it.macro), p.s[k]
                  for i = 1, #l do
                    local q = l[i]
                    w = q[9]
                    W = W + 1
                    if not (w and w.i) and fits(q, n) then
                      s = s or score(p, e, e.x, e.y, e.z, it.turn) or huge
                      if s == huge or (bs and s > bs + 0.5) then break end
                      local s2 = score(q[7], e, n.x + at.x, n.y + at.y, n.z + at.z, it.turn)
                      if s2 and (not bs or s + s2 < bs) then
                        bs, bn, be, bq, bk = s + s2, n, e, q[7], k
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
    if bs then
      add(bn)
      afterAdd(bn)
      jr[#jr + 1] = bn
      for i = 1, EN do
        local e = ends[i]
        if e.n == bn and e.k == bk then
          place(bq, e, it, it.turn)
          break
        end
      end
      return true
    end
  end

  -- an arm of two connectors for a module that finds no place on one
  local function insertArm(it, tries)
    if #conAll == 0 then return end
    for _ = 1, tries do
      local e = ends[ri(EN)]
      if e and e.turn <= it.turn then
        local l = candsOf(e.n, e.k, conAll[ri(#conAll)])
        local c = l[ri(#l)]
        if c then W = W + 1 end
        if c and not (c[9] and c[9].i) and fits(c, e.n) then
          W = W + EN / 4
          local n = mk(c[7], e.x, e.y, e.z, e.n, e.k, nil, e.turn)
          add(n)
          afterAdd(n)
          jr[#jr + 1] = n
          if insert(it, true, n) or conns < LIMIT and insertCon(it, EN, n) then return true end
          del(n)
          jr[#jr] = nil
          bounds()
          buildEnds()
        end
      end
    end
  end
  local items = {}
  for _, it in ipairs(case.items) do
    for _ = 1, it.count do
      local e = M[it.macro]
      items[#items + 1] =
        { macro = it.macro, item = it.item, turn = it.turn, id = #items + 1, deg = e.deg, vol = e.vol, lane = #e.zones > 0 and e.deg == 1, w = 1 }
      local q = items[#items]
      q.w0 = q.lane and P.lw or 1 + q.vol * P.vw
      q.w = q.w0
      TURNS = max(TURNS, it.turn)
    end
  end
  local function openCount()
    local c = 0
    for i = 1, EN do
      if ends[i].ok then c = c + 1 end
    end
    return c
  end
  local function soft() -- the part besides connectors and missing modules
    local out = stand and min(P.outMost, P.out * (grown(1, huge, -huge) + grown(2, huge, -huge) + grown(3, huge, -huge))) or 0
    return out + P.box * (bb[4] - bb[1]) * (bb[5] - bb[2]) * (bb[6] - bb[3]) / 1e9 / BUDGET - P.free * openCount()
  end
  local function energy()
    local u = 0
    for _, it in ipairs(pool) do
      u = u + it.w
    end
    return CC * conns + MISS * u + soft()
  end
  local best -- { cost, lines }
  -- fewest connectors the count of connections allows, turn by turn
  local LOW = 0
  do
    local big, n, d = 3, 0, 0
    for _, m in ipairs(conMulti) do
      big = max(big, #M[m].snaps)
    end
    for t = 1, TURNS do
      for _, it in ipairs(items) do
        if it.turn == t then
          n, d = n + 1, d + it.deg
        end
      end
      LOW = max(LOW, ceil((2 * (stand and n or n - 1) - d - open) / (big - 2)))
    end
  end
  if P.beat and LOW * (LOW >= P.sureFrom and P.sure or 1) > P.beat then return nil, -1 end
  -- the search: fewest connectors of a complete plan in this run, share of the work at the last change of LIMIT, when a plan first had the fewest
  -- possible (it ends P.stay later: done)
  local goal = { mine = huge, since = 0 }
  function goal.pick() -- any module, on a standing station mostly a new one
    local n = node[ri(N)]
    for _ = 1, stand and 8 or 0 do
      if n.par then break end
      n = node[ri(N)]
    end
    return n
  end
  local function chance() -- free connections of two modules that nearly meet
    local c = 0
    for i = 1, EN do
      local a = ends[i]
      for j = i + 1, EN do
        local b = ends[j]
        if a.n ~= b.n and abs(a.x - b.x) + abs(a.y - b.y) + abs(a.z - b.z) < 20.5 then c = c + 1 end
      end
    end
    return c
  end
  local function save(c)
    c = c + (over and 1000 + DX * DY * DZ / 1e9 or 0)
    if best and c >= best.cost then return end
    c = c + 0.3 * chance()
    if best and c >= best.cost then return end
    -- the bill's order, each module right after what it hangs on
    local order, l, put = {}, {}, {}
    for i = 1, N do
      order[i] = node[i]
    end
    table.sort(order, function(a, b)
      if a.turn ~= b.turn then return a.turn < b.turn end
      local p, q = a.item and a.item.id or huge, b.item and b.item.id or huge
      if p ~= q then return p < q end
      return a.i < b.i
    end)
    local function emit(n)
      if put[n] then return end
      put[n] = true
      if n.par then emit(n.par) end
      l[#l + 1] = n
    end
    for _, n in ipairs(order) do
      emit(n)
    end
    best = { cost = c, l = l }
    if #items == 1 and not stand then goal.done = true end
    if stand then
      -- fits: no connector and the plot stays; no larger than what stands either: nothing to gain
      goal.fits = conns == 0 and grown(1, huge, -huge) + grown(2, huge, -huge) + grown(3, huge, -huge) == 0
      best.fits, best.conns, goal.done = goal.fits, conns, goal.fits
      for k = 1, 3 do
        if ceil((bb[k + 3] - bb[k] + 20.1) / 1000 - 0.0001) > stand.km[k] then goal.done = false end
      end
    end
  end

  local root
  for _, it in ipairs(items) do
    if it.turn == items[1].turn or it.turn < (root and root.turn or huge) then
      if not root or it.turn < root.turn or (it.turn == root.turn and it.deg > root.deg) then root = it end
    end
  end

  local function recreate(first)
    bounds()
    buildEnds()
    -- skeleton by turn, then leaves by turn, lanes and big ones first; noise in the order
    local mode = rnd()
    for _, it in ipairs(pool) do
      local k = it.deg >= 2 and (first and it.turn * 10 - it.deg or it.turn * 3 - it.deg * 2 - it.vol * P.big + rnd() * 12)
        or 1000 + it.turn * 3 - (it.lane and 4 or 0) - it.vol * 4 + rnd() * (first and 1 or 12)
      if mode < 0.15 and not first then k = rnd() end
      if it.lane then k = it.turn * 3 - 100 + (first and 0 or rnd() * 100) end
      if over and first then k = it.turn * 100 - it.deg - it.vol * 3 + (it.lane and 50 or 0) + rnd() * 3 end
      it.key = k
    end
    table.sort(pool, function(a, b)
      if a.key ~= b.key then return a.key < b.key end
      return a.id < b.id
    end)
    local left = {}
    for _, it in ipairs(pool) do
      rest()
      if not insert(it) then
        if
          not (conns < LIMIT and insertCon(it, first and 1000 or 12))
          and not (over and insert(it, true))
          and not (conns < LIMIT - 1 and insertArm(it, over and 60 or first and 10 or P.arm))
        then
          left[#left + 1] = it
        end
      end
    end
    pool = left
  end
  local E, esoft

  local gone
  local stamp, CAP = 0, 12
  local sub
  local function cut(n) -- n and everything it carries
    for k, c in pairs(n.used) do
      if c ~= n.par and c.i then cut(c) end
    end
    del(n)
    gone[#gone + 1] = n
    if n.item then pool[#pool + 1] = n.item end
  end
  function sub(n) -- size of what hangs on n, not counted twice
    if n.mark == stamp then return 0 end
    n.mark = stamp
    local c = 1
    for k, m in pairs(n.used) do
      if m ~= n.par then c = c + sub(m) end
    end
    return c
  end
  local function tryCut(n) -- only while the whole cut stays small
    stamp = stamp + 1
    if #gone + sub(n) <= CAP then cut(n) end
  end
  local olist, oc
  local function out(m)
    if m and m.fixed then
      oc = huge
    elseif m and m.mark ~= stamp then
      oc = oc + sub(m)
      olist[#olist + 1] = m
    end
  end
  -- put a module where it wants to be and cut what stands in its way
  local function eject(it, tries)
    local bc, bn, bk, bp, bl
    for _ = 1, tries do
      W = W + 2 + N / 16
      local n = node[ri(N)]
      local k = ri(#n.pose.s)
      if n.turn <= it.turn and k <= n.pose.ns and k ~= n.pose.own and not (n.pose.m.deck and (n.par or n.fixed and not n.lone or k > 1)) and not (n.shut and n.shut[k]) then
        local s = n.pose.s[k]
        local l = posesOf(jointOf(s), it.macro)
        local p = l[ri(#l)]
        local x, y, z, b, q = n.x + s.x, n.y + s.y, n.z + s.z, p.b, n.i
        local x1, y1, z1, x2, y2, z2 = x + b[1], y + b[2], z + b[3], x + b[4], y + b[5], z + b[6]
        local cross = n.pose.m.conn
        local ok = inPlot(x1, y1, z1, x2, y2, z2)
        if ok and not cross and min(min(x2, X2[q]) - max(x1, X1[q]), min(y2, Y2[q]) - max(y1, Y1[q]), min(z2, Z2[q]) - max(z1, Z1[q])) > 4.9 then ok = false end
        if ok then
          stamp = stamp + 1
          olist, oc = {}, 0
          local free = cross or it.macro == n.pose.m.name
          out(n.used[k])
          x1, y1, z1, x2, y2, z2 = x1 + 0.45, y1 + 0.45, z1 + 0.45, x2 - 0.45, y2 - 0.45, z2 - 0.45
          for i = 1, N do
            if i ~= q and x1 < X2[i] and x2 > X1[i] and y1 < Y2[i] and y2 > Y1[i] and z1 < Z2[i] and z2 > Z1[i] then out(node[i]) end
          end
          for i = 1, ZN do
            if x1 < zx2[i] and x2 > zx1[i] and y1 < zy2[i] and y2 > zy1[i] and z1 < zz2[i] and z2 > zz1[i] and not (free and zn[i] == n) then out(zn[i]) end
          end
          for _, w in ipairs(p.z) do
            local a, c1, d, e, f, g = x + w[1] - 10, y + w[2] - 10, z + w[3] - 10, x + w[4] + 10, y + w[5] + 10, z + w[6] + 10
            for i = 1, N do
              if a < X2[i] and e > X1[i] and c1 < Y2[i] and f > Y1[i] and d < Z2[i] and g > Z1[i] and not (free and i == q) then out(node[i]) end
            end
          end
          if n.mark ~= stamp and (not bc or oc < bc) then
            bc, bn, bk, bp, bl = oc, n, k, p, olist
          end
        end
      end
    end
    if not bc or bc > P.emax then return end
    for _, m in ipairs(bl) do
      if m.i then cut(m) end
    end
    for i, o in ipairs(pool) do
      if o == it then
        table.remove(pool, i)
        break
      end
    end
    local s = bn.pose.s[bk]
    local n = mk(bp, bn.x + s.x, bn.y + s.y, bn.z + s.z, bn, bk, it, it.turn)
    n.new = true
    add(n)
    jr[#jr + 1] = n
    return true
  end
  local iter, squeeze = 0, false
  local function wipe()
    for i = N, 1, -1 do
      local n = node[i]
      n.i = nil
      give(n)
      n.used = {}
      if n.pose.own then n.used[n.pose.own] = n.par end
      n.kids = 0
      node[i] = nil
    end
    N, ZN, conns = 0, 0, 0
  end
  local function fresh(no, any)
    wipe()
    pool = {}
    local d = { unpack(shapes[1 + (no - 1) % min(P.shapes, #shapes)]) }
    for i = stand and 1 or 3, 2, -1 do
      local j = ri(i)
      d[i], d[j] = d[j], d[i]
    end
    DX, DY, DZ = d[1] * 1000 - 20.1, d[2] * 1000 - 20.1, d[3] * 1000 - 20.1
    LIMIT, CC, MISS, squeeze, goal.mine, goal.since = ceil(LOW * P.lim0) + 2, P.cc, P.miss2, false, huge, W / TOTAL
    for _, it in ipairs(items) do
      it.w = it.w0
      if stand or it ~= root then pool[#pool + 1] = it end
    end
    for _, f in ipairs(stand and stand.nodes or {}) do
      local n = mk(f.pose, f.pos[1], f.pos[2], f.pos[3], nil, nil, nil, 1)
      n.fixed, n.shut, n.idx, n.lone = true, f.shut, f.idx, f.lone
      add(n)
    end
    if not stand then add(mk(mkpose(root.macro, nil, { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }), 0, 0, 0, nil, nil, root, root.turn)) end
    if any then
      DX, DY, DZ, LIMIT = most * 1000 - 20.1, most * 1000 - 20.1, most * 1000 - 20.1, huge
    end
    jr = {}
    recreate(true)
    E, esoft = energy(), soft()
    if #pool == 0 then
      save(conns + soft())
      if conns <= LOW and not over then goal.lowAt = goal.lowAt or W / TOTAL end
    end
  end
  local function keep() -- the state as it stands
    local s =
      { nodes = {}, pool = {}, w = {}, E = E, esoft = esoft, LIMIT = LIMIT, CC = CC, MISS = MISS, squeeze = squeeze, mine = goal.mine, dims = { DX, DY, DZ } }
    local function walk(n)
      s.nodes[#s.nodes + 1] = n
      n.c, n.pw = {}, {}
      for k = 1, n.pose.ns do
        local c = n.used[k]
        if c and c ~= n.par then walk(c) end
      end
    end
    for i = 1, N do
      if not node[i].par then walk(node[i]) end
    end
    for i, it in ipairs(pool) do
      s.pool[i] = it
    end
    for i, it in ipairs(items) do
      s.w[i] = it.w
    end
    s.rank = min(goal.mine, 1000) + (E < huge and E / 10 or 0.9)
    return s
  end
  local function load(s)
    wipe()
    for _, n in ipairs(s.nodes) do
      n.c, n.pw = {}, {}
      add(n)
    end
    pool = {}
    for i, it in ipairs(s.pool) do
      pool[i] = it
    end
    for i, it in ipairs(items) do
      it.w = s.w[i]
    end
    E, esoft, LIMIT, CC, MISS, squeeze = s.E, s.esoft, s.LIMIT, s.CC, s.MISS, s.squeeze
    DX, DY, DZ = s.dims[1], s.dims[2], s.dims[3]
    goal.mine, goal.since = s.mine, W / TOTAL
  end
  -- hang the same tree on the turn 1 module that leaves the smallest branches
  local function reroot()
    if stand then return end
    local low = huge
    for i = 1, N do
      low = min(low, node[i].turn)
    end
    stamp = stamp + 1
    local r, size = nil, {}
    local function count(n)
      local c = 1
      for k = 1, n.pose.ns do
        local m = n.used[k]
        if m and m ~= n.par then c = c + count(m) end
      end
      size[n] = c
      return c
    end
    for i = 1, N do
      if not node[i].par then r = node[i] end
    end
    count(r)
    local old = r
    while true do
      local b
      for k = 1, r.pose.ns do
        local m = r.used[k]
        if m and m ~= r.par and m.turn == low and size[m] * 2 > N and (not b or size[m] > size[b]) then b = m end
      end
      if not b then break end
      r = b
    end
    while r ~= old and r.pose.m.conn do
      r = r.par
    end
    if r == old then return end
    local list = {}
    local function walk(n, from, par, ps) -- n seen from its neighbour 'from'
      local c
      if from == n.par and from then
        c = mk(n.pose, n.x, n.y, n.z, par, ps, n.item, n.turn)
      else
        local own
        for k = 1, n.pose.ns do
          if from and n.used[k] == from then own = k end
        end
        local s = own and n.pose.s[own]
        local p = mkpose(n.pose.m.name, own, n.pose.R)
        if own then
          c = mk(p, n.x + s.x, n.y + s.y, n.z + s.z, par, ps, n.item, n.turn)
        else
          local o = n.pose.off
          c = mk(p, n.x - o[1], n.y - o[2], n.z - o[3], nil, nil, n.item, n.turn)
        end
      end
      list[#list + 1] = c
      for k = 1, n.pose.ns do
        local m = n.used[k]
        if m and m ~= from then walk(m, n, c, k) end
      end
    end
    walk(r)
    wipe()
    for _, n in ipairs(list) do
      add(n)
    end
  end
  -- search from the standing state between two shares of the time
  local function run(from, to)
    while true do
      local t = W / TOTAL
      if t >= to or goal.done or HASTE and best then break end
      local now = t
      if goal.lowAt and now - goal.lowAt > P.stay then
        goal.done = true
        break
      end
      if P.beat and now > P.tell then
        if not best or P.crossesOf(best.l) > 1.5 * P.beat + 4 then
          goal.done = true
          break
        end
        P.beat = nil
      end
      if HASTE then LIMIT = huge end
      t = (t - from) / P.ph
      if not best or over then -- no plan yet: first any number of connectors, then a larger plot
        if now > 0.25 and not over and LIMIT < huge then LIMIT = huge end
        if now > P.widen and now - goal.since > 0.03 and #pool > 0 then
          over, goal.since = true, now
          if DX <= DY and DX <= DZ then
            DX = min(DX + 1000, most * 1000 - 20.1)
          elseif DY <= DZ then
            DY = min(DY + 1000, most * 1000 - 20.1)
          else
            DZ = min(DZ + 1000, most * 1000 - 20.1)
          end
        end
      end
      if now - goal.since > P.stall and LIMIT < goal.mine - 1 then
        LIMIT, goal.since = LIMIT + 1, now
      end
      iter = iter + 1
      rest()
      if iter % P.rr == 0 then reroot() end
      if LN > P.log or CN > P.cands then
        LOG, LN, CN = {}, 0, 0
        if JN > P.poses then
          -- standing poses still point at the old joints
          for _, j in pairs(joints) do
            j.poses = {}
          end
          JG, JN, joints = JG + 1, 0, {}
        end
        for i = 1, N do
          LN = LN + 1
          LOG[LN] = node[i]
          node[i].c = {}
        end
      end
      local Tm = P.t0 * (P.t2 / P.t0) ^ min(1, t)
      jr, gone = {}, {}
      local oldpool, r, econ = {}, rnd(), conns
      for i, it in ipairs(pool) do
        oldpool[i] = it
      end
      local want = 1 + ri(P.ruin)
      CAP = rnd() < P.wide and 40 or P.cap
      bounds()
      if #pool > 0 and rnd() < P.ep then
        if eject(pool[ri(#pool)], P.etry) then
          want, r = ri(3) - 1, 0.5
        end
      elseif rnd() < P.mv then
        local n = goal.pick()
        if n.item and n.par and n.kids == 0 then
          cut(n)
          if eject(n.item, P.etry) then
            want, r = ri(3) - 1, 0.5
          end
        end
      end
      while squeeze and conns > LIMIT do -- one connector less from here on: give up the one that carries least
        local bn, bc
        stamp = stamp + 1
        for i = 1, N do
          local n = node[i]
          if n.pose.m.conn and not n.fixed then
            stamp = stamp + 1
            local c = sub(n)
            if not bc or c < bc then
              bn, bc = n, c
            end
          end
        end
        if bn then cut(bn) end
        r = 1
        want = 0
        E = huge
      end
      squeeze = false
      if r < 0.25 and conns > 0 then
        local c, pick = 0, ri(conns)
        for i = 1, N do
          if node[i].pose.m.conn and not node[i].fixed then
            c = c + 1
            if c == pick then
              tryCut(node[i])
              break
            end
          end
        end
      end
      if r < 0.65 then -- around a point
        local s = goal.pick()
        local cx, cy, cz = (s.x1 + s.x2) / 2, (s.y1 + s.y2) / 2, (s.z1 + s.z2) / 2
        local l = {}
        for i = 1, N do
          local n = node[i]
          if n.par then
            local d = max(X1[i] - cx, cx - X2[i], 0) + max(Y1[i] - cy, cy - Y2[i], 0) + max(Z1[i] - cz, cz - Z2[i], 0)
            l[#l + 1] = { d + rnd() * 600 + n.kids * 300, n, i }
          end
        end
        table.sort(l, function(a, b)
          if a[1] ~= b[1] then return a[1] < b[1] end
          return a[3] < b[3]
        end)
        for _, e in ipairs(l) do
          if #gone >= want then break end
          if e[2].i then tryCut(e[2]) end
        end
      else
        for _ = 1, max(want, 1) do
          if want == 0 then break end
          local n = goal.pick()
          if n.par and (n.kids == 0 or rnd() < 0.2) then tryCut(n) end
          if #gone > want then break end
        end
      end
      -- connectors that carry nothing
      local again = true
      while again do
        again = false
        for i = N, 1, -1 do
          local n = node[i]
          if n and n.par and n.pose.m.conn and n.kids == 0 then
            cut(n)
            again = true
          end
        end
      end
      recreate(false)
      if iter % 50 == 0 then -- what stays out for long gets heavier
        local put = {}
        for _, it in ipairs(pool) do
          put[it] = true
        end
        for _, it in ipairs(items) do
          it.w = put[it] and min(it.w + P.up, 4 * it.w0) or max(it.w0, it.w - P.up / 4)
        end
        local u = 0
        for _, it in ipairs(oldpool) do
          u = u + it.w
        end
        E = CC * econ + MISS * u + esoft
      end
      local e2 = energy()
      if e2 <= E or rnd() < exp((E - e2) / Tm) then
        E, esoft = e2, soft()
        for _, n in ipairs(jr) do
          n.new = nil
        end
        for _, n in ipairs(gone) do
          if not n.i then
            n.c, n.pw = {}, {}
          end
        end
        if #pool == 0 then
          save(conns + soft())
          if conns <= LOW and not over then goal.lowAt = goal.lowAt or now end
          if conns < goal.mine and conns > 0 then
            goal.mine, goal.since = conns, now
            LIMIT = max(LOW, conns - max(1, floor((conns - LOW) * P.drop + 0.5)))
            for _, it in ipairs(items) do
              it.w = it.w0
            end
            squeeze = true
          end
        end
      else
        for i = #jr, 1, -1 do
          if jr[i].i then del(jr[i]) end
        end
        for i = #gone, 1, -1 do
          if not gone[i].new then add(gone[i]) end
        end
        for _, n in ipairs(jr) do
          if not n.i then
            n.c, n.pw = {}, {}
          end
        end
        pool = oldpool
      end
    end
  end

  -- start from the layout of a similar station: its modules by macro and turn, the new ones go in, the usual rounds; nil without a layout, and
  -- whether the old one was taken as it is
  local function warmStart(old)
    local free, taken, count = {}, {}, {}
    for _, it in ipairs(items) do
      free[it.macro] = free[it.macro] or {}
      table.insert(free[it.macro], it)
    end
    for _, l in pairs(free) do
      table.sort(l, function(a, b)
        if a.turn ~= b.turn then return a.turn < b.turn end
        return a.id < b.id
      end)
    end
    local to, order = {}, {}
    for i, n in ipairs(old) do
      if n.id then order[#order + 1] = i end
    end
    table.sort(order, function(a, b)
      a, b = old[a], old[b]
      if a.turn ~= b.turn then return a.turn < b.turn end
      return a.id < b.id
    end)
    for _, i in ipairs(order) do
      local m = old[i].macro
      count[m] = (count[m] or 0) + 1
      to[i] = free[m] and free[m][count[m]]
    end
    local made = {}
    wipe()
    for i, n in ipairs(old) do -- each one after what it hangs on
      local it, par = to[i], n.par and made[n.par]
      if (not n.par or par) and M[n.macro] and not (n.id and not it) and not (it and par and it.turn < par.turn) then
        made[i] = mk(mkpose(n.macro, n.own, n.R), n.x, n.y, n.z, par, n.ps, it, it and it.turn or par and par.turn or n.turn)
        add(made[i])
        if it then taken[it] = true end
      end
    end
    if N == 0 then return nil end
    local same = N == #old
    for i = N, 1, -1 do -- connectors that carry nothing
      local n = node[i]
      while n and n.par and n.pose.m.conn and n.kids == 0 do
        local par = n.par
        del(n)
        n = par
      end
    end
    bounds()
    local d = {}
    for k = 1, 3 do
      d[k] = ceil((bb[k + 3] - bb[k] + 20.1) / 1000 - 0.0001)
      if d[k] > most then return nil end
    end
    while true do -- the room the budget leaves, on the shortest side
      local k = d[1] <= d[2] and d[1] <= d[3] and 1 or d[2] <= d[3] and 2 or 3
      if d[k] >= most or d[1] * d[2] * d[3] / d[k] * (d[k] + 1) > BUDGET then break end
      d[k] = d[k] + 1
    end
    DX, DY, DZ = d[1] * 1000 - 20.1, d[2] * 1000 - 20.1, d[3] * 1000 - 20.1
    LIMIT, CC, MISS, squeeze, goal.mine, goal.since = conns + 2, P.cc, P.miss2, false, huge, W / TOTAL
    pool, jr = {}, {}
    for _, it in ipairs(items) do
      it.w = it.w0
      if not taken[it] then pool[#pool + 1] = it end
    end
    same = same and #pool == 0
    recreate(false)
    E, esoft = energy(), soft()
    if #pool == 0 then save(conns + soft()) end
    if not same then run(-1, P.warmShare) end
    return best and best.l, same
  end
  if P.warm then
    local l, same = warmStart(P.warm)
    return l, W, asked, same
  end

  local spare
  over, HASTE = true, true
  for _ = 1, 3 do
    fresh(1, true)
    if best then break end
  end
  if not best then run(0, 0.25) end
  spare, best, over, HASTE = best, nil, false, false
  local runs = {}
  local b0 = W / TOTAL
  for s = 1, P.starts do
    if goal.fits and W > TOTAL / 4 then goal.done = true end -- only a smaller box is left to win
    if goal.done or stand and s > 1 and (W > TOTAL or not (best or spare)) then break end
    local f = W / TOTAL
    fresh(s)
    run(f, b0 + s * P.share)
    runs[s] = keep()
    if stand and #items == 1 and (best or spare) then goal.done = true end -- every place of the one module is tried
  end
  local function order()
    for i, r in ipairs(runs) do
      r.no = r.no or i
    end
    table.sort(runs, function(a, b)
      if a.rank ~= b.rank then return a.rank < b.rank end
      return a.no < b.no
    end)
  end
  if not goal.done and not (stand and not (best or spare)) then
    order()
    local at = b0 + P.starts * P.share
    for s = 1, min(#runs, floor(P.starts / 2)) do
      load(runs[s])
      run(at - 1, at + P.share)
      at = at + P.share
      local r = keep()
      r.no = runs[s].no
      runs[s] = r
    end
    order()
    if runs[1] then load(runs[1]) end
    run(at - 1, 0.985)
  end
  if not best or spare and (spare.fits and not best.fits or stand and #items == 1 and spare.conns < best.conns) then best = spare end
  return best and best.l, W, asked
end
-- *** the run ***

direct.unitsPerModule, direct.unitsLeast, direct.unitsMost = 5e5, 2e7, 5e7
-- a finished layout is the start of the next one when at most this share of the modules differs; the share of a full search that one gets
direct.warmDiffer, direct.warmShare = 0.1, 0.4
direct.last = {} -- one for the plan, one for the same without extra-large modules
-- the plot asked for, as times the modules' own volume; a layout over plotAccept times that is the player's question
direct.plotFill, direct.plotAccept = 4.2, 1.35
direct.plotFillStand = 3 -- on a standing station, it fills some of its own room; one far over that is searched again with plotFill

function direct.Wanted(run) return run.layout == "few" end

-- The game keeps a dock's lane free for some hundred metres only and says nothing of the berths that open to its sides: ships stay stuck
-- between the modules there. A lane reaches laneReach metres out and is laneRoom wider to each side, and the sides of a deck stay open for
-- deckReach metres from half its height to deckRoom above it, but for the side it hangs on (side = the direction). The long lanes of the piers
-- stay as they are.
direct.laneReach, direct.laneRoom, direct.deckReach, direct.deckRoom = 20000, 200, 1500, 200
function direct.OpenLanes(zones, box)
  local list, deck, one = {}, nil, true
  for i, z in ipairs(zones) do
    local lo, hi, out = { z.min[1], z.min[2], z.min[3] }, { z.max[1], z.max[2], z.max[3] }, 1
    for k = 2, 3 do
      if abs(z.dir[k]) > abs(z.dir[out]) then out = k end
    end
    local sign = z.dir[out] < 0 and -1 or 1
    if hi[out] - lo[out] < direct.laneReach then
      if sign > 0 then hi[out] = lo[out] + direct.laneReach else lo[out] = hi[out] - direct.laneReach end
      for k = 1, 3 do
        if k ~= out then lo[k], hi[k] = lo[k] - direct.laneRoom, hi[k] + direct.laneRoom end
      end
      one = one and (deck == nil or deck == out * sign)
      deck = deck or out * sign
    end
    list[i] = { min = lo, max = hi, dir = z.dir }
  end
  -- lanes to several sides: no deck
  if deck and one then
    local out, sign = abs(deck), deck < 0 and -1 or 1
    for k = 1, 3 do
      for way = -1, 1, 2 do
        if k ~= out then
          local side = { 0, 0, 0 }
          side[k] = way
          local lo, hi = {}, {}
          for a = 1, 3 do
            lo[a], hi[a] = box.c[a] - box.h[a], box.c[a] + box.h[a]
          end
          if sign > 0 then lo[out], hi[out] = box.c[out], hi[out] + direct.deckRoom else lo[out], hi[out] = lo[out] - direct.deckRoom, box.c[out] end
          if way > 0 then lo[k], hi[k] = hi[k], hi[k] + direct.deckReach else lo[k], hi[k] = lo[k] - direct.deckReach, lo[k] end
          list[#list + 1] = { min = lo, max = hi, dir = side, side = side }
        end
      end
    end
  end
  return list
end

local IDENTITY = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 } }

-- What the packer needs of a macro; nil without a size or a connection (one that stands needs none).
local function moduleData(macro, connector, stands)
  local s, conns = sab.sizes[macro], sab.Connections(macro)
  if not s or #conns == 0 and not stands then return nil end
  local d = { box = { c = { s.cX, s.cY, s.cZ }, h = { s.maxX, s.maxY, s.maxZ } }, snaps = {}, zones = {}, connector = connector }
  for i, c in ipairs(conns) do
    d.snaps[i] = { name = c.name, pos = c.pos, dir = sab.geo.unit(c.dir) }
  end
  if sab.geo.column(macro) then d.zones = direct.OpenLanes(sab.geo.zoneBoxes(macro, { 0, 0, 0 }, IDENTITY), d.box) end
  return d
end

-- The owned connectors: the race's own when they can branch, else every one.
local function connectors(race)
  local own, all, branches = {}, {}, false
  for _, m in ipairs(sab.geo.owned("moduletypes_other")) do
    local d = IsMacroClass(m, "connectionmodule") and #sab.Connections(m) >= 2 and moduleData(m, true)
    if d then
      all[m] = d
      if race ~= nil and sab.geo.raceOf(m) == race then
        own[m] = d
        branches = branches or #d.snaps >= 3
      end
    end
  end
  return branches and own or all
end

-- The standing station for the packer (case.stand), round its own centre, its macros added to the case; nil when one has no size. A stacked
-- station's entries at its origin offer no connection.
local function standing(run, case)
  local list, shut, lo, hi = {}, {}, { huge, huge, huge }, { -huge, -huge, -huge }
  local stand = { nodes = list, km = {}, spare = {}, lo = {}, hi = {}, past = {}, centre = {}, volume = 0 }
  for idx, macro in pairs(run.macros) do
    if not case.modules[macro] then
      local d = moduleData(macro, IsMacroClass(macro, "connectionmodule"), true)
      if not d then
        sab.Debug("few connectors: %s stands there and has no size", macro)
        return nil
      end
      d.standing = d.connector -- the player may own no blueprint of it
      case.modules[macro] = d
    end
    local b, h = run.boxes[idx], case.modules[macro].box.h
    for i = 1, 3 do
      lo[i], hi[i] = min(lo[i], b.min[i]), max(hi[i], b.max[i])
    end
    stand.volume = stand.volume + 8 * h[1] * h[2] * h[3] / 1e9
    list[#list + 1], shut[idx] = { macro = macro, idx = idx }, {}
  end
  table.sort(list, function(a, b) return a.idx < b.idx end)
  for _, c in ipairs(run.conns) do
    if c.used or run.stacked and run.stackedIdx[c.entryIdx] then shut[c.entryIdx][c.name] = true end
  end
  for i = 1, 3 do
    local a, b, c = run.plot.min[i], run.plot.max[i], floor((lo[i] + hi[i]) / 2)
    stand.centre[i], stand.km[i] = c, ceil((hi[i] - lo[i] + 20.1) / 1000 - 0.0001)
    -- as plot.change counts: a face holds up to 9 m before it
    stand.lo[i], stand.hi[i], stand.spare[i] = a + 9 - c, b - 9 - c, floor((sab.plotLimit[i] - (b - a) / 1000) * 1000 + 0.5) / 1000
    stand.past[i] = lo[i] < a + 9 or hi[i] > b - 9
  end
  for _, n in ipairs(list) do
    local p, c = run.poses[n.idx], stand.centre
    n.pos, n.rows, n.shut = { p.x - c[1], p.y - c[2], p.z - c[3] }, p.rows, {}
    for i, s in ipairs(case.modules[n.macro].snaps) do
      n.shut[i] = shut[n.idx][s.name] or false
    end
  end
  return stand
end

-- The packer's case of the run's bill and the modules' volume in km3; nil when a module can not take part.
local function caseOf(run, items)
  local case, volume = { items = {}, modules = connectors(run.moduleRace or sab.LeadRace(items)) }, 0
  for _, it in ipairs(items) do
    if not it.isConnector then
      local d = case.modules[it.macro] or moduleData(it.macro)
      if not d then
        sab.Debug("few connectors: %s has no size or connection", it.macro)
        return nil
      end
      case.modules[it.macro] = d
      case.items[#case.items + 1] = { macro = it.macro, count = 1, turn = it.turn or 1, item = it }
      volume = volume + 8 * d.box.h[1] * d.box.h[2] * d.box.h[3] / 1e9
    end
  end
  if #case.items == 0 then return nil end
  if not run.fromEmpty then
    case.stand = standing(run, case)
    if not case.stand then return nil end
  end
  return case, volume
end

-- The roll (radians) sab.PoseForPair needs to turn a module onto node n's rows.
local function rollOf(n)
  local geo, par, own = sab.geo, n.par, n.pose.m.snaps[n.pose.own]
  local at = par.pose.m.snaps[n.ps]
  local base = sab.PoseForPair({ x = 0, y = 0, z = 0, rows = par.pose.R }, at, own, 0).rows
  local axis = geo.unit(geo.rotate(at.dir, par.pose.R))
  local side = abs(own.dir[1]) < 0.9 and { 1, 0, 0 } or { 0, 1, 0 }
  local along = side[1] * own.dir[1] + side[2] * own.dir[2]
  for i = 1, 3 do
    side[i] = side[i] - along * own.dir[i]
  end
  local a, b = geo.rotate(side, base), geo.rotate(side, n.pose.R)
  local s = axis[1] * (a[2] * b[3] - a[3] * b[2]) + axis[2] * (a[3] * b[1] - a[1] * b[3]) + axis[3] * (a[1] * b[2] - a[2] * b[1])
  return math.atan2(s, a[1] * b[1] + a[2] * b[2] + a[3] * b[3])
end

-- The nodes as the run's items, moved to the plot: each on its carrier, the root dropped free. What stands (nodes.centre) stays and is no item.
local function emit(run, nodes)
  local box, new = { min = { huge, huge, huge }, max = { -huge, -huge, -huge } }, {}
  for _, n in ipairs(nodes) do
    if not n.fixed then new[#new + 1] = n end
  end
  for _, n in ipairs(new) do
    local lo, hi = { n.x1, n.y1, n.z1 }, { n.x2, n.y2, n.z2 }
    for i = 1, 3 do
      box.min[i], box.max[i] = min(box.min[i], lo[i]), max(box.max[i], hi[i])
    end
  end
  local centre = C.GetBuildPlotCenterOffset(sab.menu.container)
  local o = nodes.centre or { centre.x, centre.y, centre.z }
  for i = 1, 3 do
    if not nodes.centre then o[i] = o[i] - (box.min[i] + box.max[i]) / 2 end
    box.min[i], box.max[i] = box.min[i] + o[i], box.max[i] + o[i]
  end
  for i, s in ipairs(nodes.centre and {} or sab.PlotShift(box)) do
    o[i], box.min[i], box.max[i] = o[i] + s, box.min[i] + s, box.max[i] + s
  end
  local items, itemOf, crosses = {}, {}, 0
  for i, n in ipairs(new) do
    local it, m, off = n.item and n.item.item or { macro = n.pose.m.name, isConnector = true }, n.pose.m, n.pose.off
    it.pack, it.gridRec = nil, nil
    if n.par then
      local base = itemOf[n.par]
      it.pair = { entryIdx = base or n.par.idx, predecessorConnection = n.par.pose.m.snaps[n.ps].name, connection = m.snaps[n.pose.own].name }
      it.roll, it.after = rollOf(n), base
    else
      it.free, it.rows, it.pos = true, n.pose.R, { x = n.x - off[1] + o[1], y = n.y - off[2] + o[2], z = n.z - off[3] + o[3] }
    end
    it.turn = it.turn or n.turn
    if it.isConnector then crosses = crosses + 1 end
    items[i], itemOf[n] = it, it
  end
  run.items, run.next, run.plotBox = items, 1, box
  return crosses
end

-- The plot of the nodes: km per side.
local function plotOf(nodes)
  local lo, hi, km = { huge, huge, huge }, { -huge, -huge, -huge }, {}
  for _, n in ipairs(nodes) do
    local a, b = { n.x1, n.y1, n.z1 }, { n.x2, n.y2, n.z2 }
    for i = 1, 3 do
      lo[i], hi[i] = min(lo[i], a[i]), max(hi[i], b[i])
    end
  end
  for i = 1, 3 do
    km[i] = ceil((hi[i] - lo[i] + 20) / 1000 - 0.001)
  end
  return km, km[1] * km[2] * km[3]
end

-- Whether an upgrade's new modules stay inside the plot the station has.
local function inOwnPlot(nodes, stand)
  for _, n in ipairs(nodes) do
    if not n.fixed then
      local a, b = { n.x1, n.y1, n.z1 }, { n.x2, n.y2, n.z2 }
      for i = 1, 3 do
        if a[i] < stand.lo[i] or b[i] > stand.hi[i] then return false end
      end
    end
  end
  return true
end

-- What the next search needs of a layout.
local function remember(nodes)
  local l, no = {}, {}
  for i, n in ipairs(nodes) do
    local p = n.pose
    no[n] = i
    l[i] = { macro = p.m.name, id = n.item and n.item.id, turn = n.turn, own = p.own, R = p.R, x = n.x, y = n.y, z = n.z, par = n.par and no[n.par], ps = n.ps }
  end
  return l
end

-- True when only few modules differ.
local function similar(last, items)
  local n, all, differ = {}, 0, 0
  for _, it in ipairs(items) do
    n[it.macro] = (n[it.macro] or 0) + 1
    all = all + 1
  end
  for _, q in ipairs(last) do
    if q.id then n[q.macro] = (n[q.macro] or 0) - 1 end
  end
  for _, c in pairs(n) do
    differ = differ + abs(c)
  end
  return differ <= max(1, all * direct.warmDiffer)
end

-- One plan's layout, or nil: { nodes, crosses, km, km3, room }; beat: the connectors another one needs.
---@async
local function pack(run, items, beat)
  local case, volume = caseOf(run, items)
  if not case then return nil end
  local limit, count, progress = sab.plotLimit, #case.items, run.packProgress
  local last, budget, weights, stand = 0, max(1, volume * direct.plotFill), { beat = beat, warmShare = direct.warmShare }, case.stand
  local function room(fill) return fill * volume + max(fill * stand.volume, stand.km[1] * stand.km[2] * stand.km[3]) end
  if stand then budget = room(direct.plotFillStand) end
  for k, v in pairs(direct.weights or {}) do
    weights[k] = v
  end
  progress.module, progress.modules = 0, count
  local function search(warm)
    last, weights.warm = 0, warm
    return direct.Pack(
      case,
      budget,
      max(direct.unitsLeast, min(direct.unitsMost, count * direct.unitsPerModule)),
      min(limit[1], limit[2], limit[3]),
      function(done, total)
        if done - last > sab.grid.budget then
          last = done
          progress.module = min(count, floor(count * done / (warm and total * weights.warmShare or total)))
          coroutine.yield()
        end
      end,
      weights
    )
  end
  local nodes, units, asked, warm, same
  local before = not stand and direct.last[progress.pack]
  if before and similar(before, case.items) then
    nodes, units, asked, same = search(before)
    if nodes and select(2, plotOf(nodes)) > max(budget, asked) * direct.plotAccept then nodes = nil end
    warm = nodes ~= nil
    if not warm and units ~= -1 then
      sab.Debug("few connectors: nothing from the last layout, the full search")
      direct.last[progress.pack], progress.share = nil, nil -- the bar starts again
    end
  end
  if not nodes and units ~= -1 then
    nodes, units, asked = search(nil)
    local km3 = stand and nodes and not inOwnPlot(nodes, stand) and select(2, plotOf(nodes))
    if km3 and km3 > max(budget, asked) * direct.plotAccept then
      sab.Debug("few connectors: %d km3 where %.0f were asked for, once more with more room", km3, budget)
      local first, wanted, went = nodes, budget, asked
      budget = room(direct.plotFill)
      nodes, units, asked = search(nil)
      if not nodes or select(2, plotOf(nodes)) >= km3 then nodes, asked = first, max(wanted, went) end
    end
  end
  if not nodes then
    if units == -1 then sab.Debug("few connectors: %d modules will hardly do with %d connectors, no search", count, beat) end
    return nil
  end
  local km, km3 = plotOf(nodes)
  -- one far over the plot is no start for the next
  if not stand then direct.last[progress.pack] = km3 <= max(budget, asked) * direct.plotAccept and remember(nodes) or nil end
  nodes.centre = stand and stand.centre
  local crosses = crossesOf(nodes)
  sab.Debug(
    "few connectors%s: %d modules, %d connectors, plot %d x %d x %d = %d km3 (%.0f asked for), %.0f M units, %.1f s, %.0f MB of Lua",
    warm and " from the last layout" or "",
    count,
    crosses,
    km[1],
    km[2],
    km[3],
    km3,
    budget,
    units / 1e6,
    getElapsedTime() - run.started,
    collectgarbage("count") / 1024
  )
  return { nodes = nodes, crosses = crosses, km = km, km3 = km3, same = warm and same, room = max(budget, asked) }
end

-- all that decides a comparison: modules with their turns, the connectors at hand, the plot, what stands
local function keyOf(run)
  local key, names = { run.standKey or "" }, {}
  for _, items in ipairs({ run.items, run.plain and run.plain.items }) do
    local case = caseOf(run, items)
    if not case then return nil end
    for _, it in ipairs(case.items) do
      key[#key + 1] = it.macro .. ":" .. it.turn
    end
    key[#key + 1] = "|"
    for macro in pairs(case.modules) do
      names[macro] = true
    end
  end
  local l = {}
  for macro in pairs(names) do
    l[#l + 1] = macro
  end
  table.sort(l)
  return table.concat(key, " ") .. table.concat(l, " ") .. table.concat(sab.plotLimit, " ")
end

-- The layout over frames, nil without one.
-- A plan with extra-large modules is compared with the one without: they stay only for fewer connectors, or as many on a smaller plot.
---@async
local function compare(run)
  run.packProgress = { pack = 1, packs = run.plain and 2 or 1, module = 0, modules = #run.items }
  local best = pack(run, run.items)
  if not run.plain then return best end
  local key = keyOf(run)
  if best and best.same and key and key == direct.lost then return best end
  run.packProgress.pack = 2
  local plain = pack(run, run.plain.items, best and best.crosses)
  if plain and (not best or plain.crosses < best.crosses or plain.crosses == best.crosses and plain.km3 <= best.km3) then
    sab.Debug("few connectors: the extra-large modules save no connector, left out")
    plain.plain, direct.lost = true, nil
    return plain
  end
  direct.lost = key -- the same plan again needs no second search
  return best
end

-- direct.none: the last plan that has no layout; the search is the same every time, so it is not repeated
---@async
local function compareOnce(run)
  local best = compare(run)
  direct.none = not best and keyOf(run) or nil
  return best
end

-- The search ahead: it starts when the shown plan has stood for aheadWait seconds and takes so many units a frame, between
-- aheadLeast and aheadMost, that a frame gets at most aheadSlow times as long as in the wait; the run of the same plan goes on with it.
direct.aheadWait, direct.aheadLeast, direct.aheadMost, direct.aheadSlow = 1, 1000, 12000, 1.1
-- bill, opts: what the run would get; nil drops it
function direct.Ahead(bill, opts, spot)
  if not bill then
    direct.ahead = nil
    return
  end
  local sig = { tostring(opts.moduleRace), tostring(spot), opts.standKey or "" }
  for _, l in ipairs({ bill, opts.plain }) do
    for _, b in ipairs(l) do
      sig[#sig + 1] = tostring(b.macro) .. "*" .. tostring(b.count) .. ":" .. tostring(b.turn)
    end
    sig[#sig + 1] = "|"
  end
  sig = table.concat(sig, " ")
  if direct.ahead and direct.ahead.sig == sig then return end
  direct.ahead = { sig = sig, bill = bill, opts = opts, spot = spot, since = getElapsedTime() }
end

function direct.AheadStep()
  local a, now = direct.ahead, getElapsedTime()
  if not a or a.over or sab.run or sab.sliding then return end
  local frame = a.at and now - a.at
  a.at = now
  if now - a.since < direct.aheadWait then
    -- the panel was drawn just before: only the second half counts
    if frame and now - a.since > direct.aheadWait / 2 then a.frames, a.time = (a.frames or 0) + 1, (a.time or 0) + frame end
    return
  end
  if not a.co then
    a.run = sab.FewRun(a.bill, a.opts, a.spot)
    a.key = a.run and keyOf(a.run)
    a.over = not a.key or a.key == direct.none
    if a.over then return end
    a.co = coroutine.create(compareOnce)
  end
  local usual = a.frames and a.time / a.frames
  if usual and frame then
    a.frame = (a.frame or usual) * 0.9 + min(frame, 2 * usual) * 0.1
    a.units = max(direct.aheadLeast, min(direct.aheadMost, (a.units or direct.aheadMost / 4) * (a.frame > usual * direct.aheadSlow and 0.96 or 1.03)))
  end
  sab.grid.budget = a.units or direct.aheadLeast
  local ok, result = coroutine.resume(a.co, a.run)
  if not ok then
    sab.Error("few connectors: the search ahead failed: %s", tostring(result))
    direct.ahead = { sig = a.sig, over = true }
  elseif coroutine.status(a.co) == "dead" then
    a.over, a.result = true, result
    sab.Debug("few connectors: the search ahead is over after %.1f s", getElapsedTime() - a.since)
  end
end

-- What the search ahead has for this run, finished here; nil when it was for another plan
---@async
local function takeAhead(run)
  local a = direct.ahead
  direct.ahead = nil
  if not (a and a.co and a.key == keyOf(run)) then return nil end
  sab.Debug("few connectors: goes on with the search ahead, %s", a.over and "it is over" or "still running")
  while not a.over do
    local ok, result = coroutine.resume(a.co, a.run)
    if not ok then
      sab.Error("few connectors: the search ahead failed: %s", tostring(result))
      return nil
    end
    run.packProgress = a.run.packProgress
    if coroutine.status(a.co) == "dead" then
      a.over, a.result = true, result
    else
      coroutine.yield()
    end
  end
  local best, to = a.result, {}
  if not best then return nil end
  for _, l in ipairs({ { a.run.items, run.items }, run.plain and { a.run.plain.items, run.plain.items } }) do
    for i, it in ipairs(l[1]) do
      to[it] = l[2][i]
    end
  end
  for _, n in ipairs(best.nodes) do
    if n.item then n.item.item = to[n.item.item] end
  end
  return best
end

-- Without a layout the run stops (run.noLayout), one that needs far more plot than asked for is a question (run.largePlot).
---@async
local function layout(run)
  local best = takeAhead(run)
  if not best then
    local key = keyOf(run)
    if not key or key ~= direct.none then best = compareOnce(run) end
  end
  if not best then
    run.noLayout = true
    return
  end
  if best.plain then
    run.turns, run.plainTaken = run.plain.turns, true
  end
  emit(run, best.nodes)
  if best.km3 > best.room * direct.plotAccept then run.largePlot = best.km end
end

-- Pack in the background; grid.Step runs it.
function direct.Start(run)
  run.packer, run.phase = coroutine.create(layout), "pack"
end

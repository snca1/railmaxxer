-- Railmaxxer: junctions (turnouts / switches).
--
-- A junction lives on the BRANCH railroad, at its start or end (r.jStart / r.jEnd):
--   { parentId, s, dir, side, number, lined }
--   s       arc length on the parent where the switch points start (PS, "point of switch")
--   dir     +1 / -1: the turnout opens toward increasing / decreasing s on the parent
--   side    +1 / -1: the branch diverges to the right / left of that direction of travel
--   number  turnout (frog) number: 8, 10, 15, 20
--   lined   'main' or 'diverging': which way the switch points are thrown (looks only)
--
-- The turnout lead (points, closure curve, frog) is fixed geometry laid out in the parent's own curvilinear frame, so
-- turnouts on curved track become curved turnouts. The branch's pinned node sits at the end of the lead (just past
-- the frog); the branch spline continues from there with a matching tangent.
--
-- Around each junction the parent's ties become long switch ties reaching under the branch, with a tie plate under
-- every rail; the branch's own ties are dropped where they would overlap them. The switch point rails are shifted to
-- lie against (or stand open from) the stock rails, and guard rails are added opposite the frog.

local M = {}

local track = require('editor/railroadTool/track')

local sqrt, floor, ceil, min, max, abs, cos, sin, atan, rad = math.sqrt, math.floor, math.ceil, math.min, math.max, math.abs, math.cos, math.sin, math.atan, math.rad
local FT = 0.3048

M.G = 0.75485              -- track centre to rail centre (standard gauge 4' 8.5" + head width)
M.HEAD = 0.0746            -- rail head width
M.HW = M.HEAD + 0.004      -- closed switch point: rail centres this far apart
M.THROW = 0.12             -- open switch point: gap at the tip (4.75")
M.FLANGEWAY = 0.048        -- guard rail flangeway (1 7/8")
M.GUARD_LEN = 15 * FT      -- guard rail length
M.TIE_HALF = 8.5 * FT / 2  -- normal tie half length
M.TIE_HALF_W = 9 * 0.0254 / 2
M.Q = 2 * M.TIE_HALF + 0.03 -- branch offset where the two tracks' own ties clear each other
M.PLATE_MERGE = 0.30       -- rails closer than this share one tie plate
M.LEAD_TAIL = 2.5          -- straight past the frog before the branch spline takes over

-- Straight-switch turnouts, AREMA-like: switch point length and angle; closure curve radius follows from the frog.
M.TURNOUTS = {
  { n = 8,  name = '#8  (yard, ~10 mph)',      alpha = rad(2.65), Lp = 16.5 * FT },
  { n = 10, name = '#10 (yard / industry, ~15 mph)', alpha = rad(1.77), Lp = 16.5 * FT },
  { n = 15, name = '#15 (main line, ~30 mph)', alpha = rad(1.13), Lp = 26 * FT },
  { n = 20, name = '#20 (main line, ~45 mph)', alpha = rad(0.75), Lp = 39 * FT },
}
M.DEFAULT_NUMBER = 10

local geoCache = {}

-- Turnout geometry in the parent's local frame: x along, y toward the branch side.
function M.turnout(number)
  local def
  for _, d in ipairs(M.TURNOUTS) do if d.n == number then def = d end end
  def = def or M.TURNOUTS[2]
  if geoCache[def.n] then return geoCache[def.n] end
  local theta = 2 * atan(1 / (2 * def.n))
  local alpha, Lp = def.alpha, def.Lp
  local dF = 2 * M.G
  local c = (dF - alpha * Lp) / ((alpha + theta) * 0.5)
  local R = c / (theta - alpha)
  local uCurveEnd = Lp + c
  local function heading(u)
    if u <= Lp then return alpha elseif u <= uCurveEnd then return alpha + (u - Lp) / R else return theta end
  end
  local pts = { { x = 0, y = 0, h = alpha, u = 0 } }
  local x, y, u, du = 0, 0, 0, 0.25
  local uF, xF
  while u < 500 do
    local hm = heading(u + du * 0.5)
    x, y, u = x + cos(hm) * du, y + sin(hm) * du, u + du
    pts[#pts + 1] = { x = x, y = y, h = heading(u), u = u }
    if not uF and y >= dF then uF, xF = u, x end
    if uF and u >= uF + M.LEAD_TAIL then break end
  end
  local g = { n = def.n, name = def.name, theta = theta, alpha = alpha, Lp = Lp, R = R, pts = pts,
    uFrog = uF, xFrog = xF, xEnd = x, yEnd = y, uEnd = u }
  geoCache[def.n] = g
  return g
end

-- Branch centreline offset from the parent at along-distance x.
function M.yAt(geo, x)
  if x <= 0 then return 0 end
  local pts = geo.pts
  if x >= geo.xEnd then return geo.yEnd + (x - geo.xEnd) * math.tan(geo.theta) end
  local lo, hi = 1, #pts
  while hi - lo > 1 do
    local mid = floor((lo + hi) * 0.5)
    if pts[mid].x <= x then lo = mid else hi = mid end
  end
  local a, b = pts[lo], pts[hi]
  local t = (x - a.x) / max(1e-9, b.x - a.x)
  return a.y + (b.y - a.y) * t
end

------------------------------------------------------------------------------------------------------------------------
-- Junction placement
------------------------------------------------------------------------------------------------------------------------
-- Keep the lead inside the parent. Returns false if the parent is too short for this turnout.
function M.clampS(j, ppath)
  local geo = M.turnout(j.number)
  local L = ppath.length
  local sMin, sMax
  if j.dir > 0 then sMin, sMax = 0, L - geo.xEnd else sMin, sMax = geo.xEnd, L end
  if sMax < sMin then return false end
  j.s = min(sMax, max(sMin, j.s or 0))
  return true
end

-- World points of the turnout lead (PS -> lead end), plus up vectors, the leaving tangent and the geometry.
-- dh lifts the lead so the branch's rails sit at the parent's rail height.
function M.leadWorld(j, ppath, dh)
  local geo = M.turnout(j.number)
  if not M.clampS(j, ppath) then return nil end
  local ls = j.dir * j.side
  local pts, ups = {}, {}
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local gp = geo.pts
  local step = 2 -- 0.5 m
  for i = 1, #gp, step do
    local g = gp[i]
    track.frameAt(ppath, j.s + j.dir * g.x, P, T, U, R)
    pts[#pts + 1] = vec3(P.x + R.x * ls * g.y + U.x * dh, P.y + R.y * ls * g.y + U.y * dh, P.z + R.z * ls * g.y + U.z * dh)
    ups[#ups + 1] = vec3(U)
  end
  if (#gp - 1) % step ~= 0 then
    local g = gp[#gp]
    track.frameAt(ppath, j.s + j.dir * g.x, P, T, U, R)
    pts[#pts + 1] = vec3(P.x + R.x * ls * g.y + U.x * dh, P.y + R.y * ls * g.y + U.y * dh, P.z + R.z * ls * g.y + U.z * dh)
    ups[#ups + 1] = vec3(U)
  end
  local n = #pts
  local tan = (pts[n] - pts[n - 1]):normalized()
  return pts, ups, tan, geo
end

-- Junction that puts the lead end at point q, leaving in direction leave (from the junction into the branch).
-- Keeps number / lined from `base` if given.
function M.fromEnd(ppath, q, leave, base)
  local sQ, lat = track.project(ppath, q)
  local P, T, U, R = track.frameAt(ppath, sQ)
  local dir = (T.x * leave.x + T.y * leave.y) >= 0 and 1 or -1
  local side
  if abs(lat) > 1.0 then
    side = (lat > 0 and 1 or -1) * dir
  else
    local cr = R.x * leave.x + R.y * leave.y
    side = (cr >= 0 and 1 or -1) * dir
  end
  local j = { s = 0, dir = dir, side = side, number = base and base.number or M.DEFAULT_NUMBER, lined = base and base.lined or 'main' }
  local geo = M.turnout(j.number)
  j.s = sQ - dir * geo.xEnd
  if not M.clampS(j, ppath) then return nil end
  return j
end

------------------------------------------------------------------------------------------------------------------------
-- Rail modifications (switch points, frogs, guard rails) for every railroad of a cluster
------------------------------------------------------------------------------------------------------------------------
-- A railroad's rails are its two base rails (side -1 / +1, at side * G) minus `cuts`, plus extra `pieces`:
--   cuts    { side, s0, s1 }                    base rail removed over [s0, s1]
--   tapers  { side, s0, s1, fn(s) -> k }        base rail head planed on its field side (k = remaining width, 0..1)
--   pieces  { side, s0, s1, fn(s) -> shift, taper(s) -> k }   extra rail around side * G (switch point + wing rail)
--   shifts  { side, s0, s1, fn(s) -> shift }    sideways shift of a base rail
--   guards  { lat, s0, s1, flare }              guard rails
--
-- Turnout rails, in the parent's frame (x along the parent from the points, y toward the branch):
--   * Straight point rail (parent's rail on the branch side, A): starts at the points as a thin blade lying against
--     the curved stock rail and is planed on its field side until the stock rail has moved a rail head away. It runs
--     on as the straight closure rail; at the frog throat it bends out (the knuckle) and becomes the wing rail beside
--     the branch side of the frog point, ending in a flare.
--   * Curved point rail (branch's rail on the parent side, B): the same, mirrored: point, curved closure rail, wing
--     rail beside the main side of the frog point.
--   * Frog point (V): the two rails that leave the frog (A and B again) start at the frog nose, each planed on the
--     side facing the other until they are a full rail apart.
--   Flangeways of FLANGEWAY (1 7/8") separate the wing rails from the frog point; wheels cross the gaps between them.
M.NOSE = 0.016            -- frog point width at its nose
M.GAP = 0.004             -- closed switch point to stock rail
M.K_POINT = 0.08          -- switch point tip: remaining head width (~6 mm)
M.K_NOSE = 0.12           -- frog point rails at the nose
M.WING_FLARE = 0.05       -- wing rail end flare
M.FLARE_LEN = 0.6

-- Branch's inner rail (the one toward the parent) in the parent frame, sampled along the lead: { x, y, u }.
local function innerTable(geo)
  if geo.inner then return geo.inner end
  local t = {}
  for i, p in ipairs(geo.pts) do
    t[i] = { x = p.x + M.G * sin(p.h), y = p.y - M.G * cos(p.h), u = p.u }
  end
  geo.inner = t
  return t
end

-- Inner rail point where field `f` ('x' or 'y') has value v; straight at the frog angle past the end of the lead.
local function innerAt(geo, f, v)
  local t = innerTable(geo)
  local n = #t
  if v <= t[1][f] then return t[1].x, t[1].y, t[1].u end
  if v >= t[n][f] then
    local e = t[n]
    local c, s = cos(geo.theta), sin(geo.theta)
    local d = (f == 'x') and (v - e.x) / c or (v - e.y) / s
    return e.x + c * d, e.y + s * d, e.u + d
  end
  local lo, hi = 1, n
  while hi - lo > 1 do
    local mid = floor((lo + hi) * 0.5)
    if t[mid][f] <= v then lo = mid else hi = mid end
  end
  local a, b = t[lo], t[hi]
  local k = (v - a[f]) / max(1e-9, b[f] - a[f])
  return a.x + (b.x - a.x) * k, a.y + (b.y - a.y) * k, a.u + (b.u - a.u) * k
end

-- Branch centreline at arc length u: y offset and heading.
local function centreAtU(geo, u)
  local pts = geo.pts
  if u <= 0 then return 0, geo.alpha end
  if u >= geo.uEnd then return geo.yEnd + (u - geo.uEnd) * sin(geo.theta), geo.theta end
  local f = u / 0.25 + 1
  local i = floor(f)
  local a, b = pts[i], pts[min(#pts, i + 1)]
  local k = f - i
  return a.y + (b.y - a.y) * k, a.h + (b.h - a.h) * k
end

-- Frog layout of a turnout (cached).
function M.frog(geo)
  if geo.frog then return geo.frog end
  local tanT = math.tan(geo.theta)
  local yN = M.G - M.HEAD + M.NOSE
  local xN, _, uN = innerAt(geo, 'y', yN)
  local run = max(1.5, 0.12 / tanT)
  local fr = {
    xN = xN, uN = uN,                                  -- frog nose (parent x, branch u)
    Lt = (2 * M.HEAD - M.NOSE) / tanT,                 -- length over which the frog point rails are planed
    xW = xN + run + M.FLARE_LEN, uW = uN + run + M.FLARE_LEN, -- wing rail ends
    xK = (innerAt(geo, 'y', M.G - M.HEAD - M.FLANGEWAY)), -- knuckle (throat)
  }
  geo.frog = fr
  return fr
end

local function clamp01(v) return v < 0 and 0 or (v > 1 and 1 or v) end
local function throwAt(x, geo) return M.THROW * max(0, 1 - x / geo.Lp) end
local function flareAt(x, xEnd)
  local e = xEnd - x
  if e >= M.FLARE_LEN then return 0 end
  return M.WING_FLARE * (1 - clamp01(e / M.FLARE_LEN))
end
-- Planing of a switch point: the field side lies against the stock rail, which is dist away (centre to centre).
local function pointK(dist) return min(1, max(M.K_POINT, (dist - M.GAP) / M.HEAD)) end

-- Adds the turnout's rail modifications to mods[parentId] and mods[branchId].
function M.addRailMods(j, branch, bpath, isEnd, mods)
  local geo = M.turnout(j.number)
  local fr = M.frog(geo)
  local pm, bm = mods[j.parentId], mods[branch.id]
  local sP = j.dir * j.side            -- parent's inner rail (the one the branch crosses), in parent frame
  local innerB = isEnd and j.side or -j.side -- branch's inner rail, in branch frame
  local Lb = bpath.length
  local function ps(x) return j.s + j.dir * x end
  local function pRange(x0, x1) local a, b = ps(x0), ps(x1); return min(a, b), max(a, b) end
  local function px(s) return (s - j.s) * j.dir end
  local function bs(u) return isEnd and (Lb - u) or u end
  local function bRange(u0, u1) local a, b = bs(u0), bs(u1); return min(a, b), max(a, b) end
  local function bu(s) return isEnd and (Lb - s) or s end
  local vTaper = function(d) return M.K_NOSE + (1 - M.K_NOSE) * clamp01(d / fr.Lt) end
  local yWing = M.G - M.HEAD - M.FLANGEWAY

  -- parent (A): base rail cut from the points to the frog nose, frog point rail planed after the nose
  local a0, a1 = pRange(0, fr.xN)
  pm.cuts[#pm.cuts + 1] = { side = sP, s0 = a0, s1 = a1 }
  a0, a1 = pRange(fr.xN, fr.xN + fr.Lt)
  pm.tapers[#pm.tapers + 1] = { side = sP, s0 = a0, s1 = a1, fn = function(s) return vTaper(px(s) - fr.xN) end }
  -- A: switch point, straight closure rail, wing rail
  a0, a1 = pRange(0, fr.xW)
  pm.pieces[#pm.pieces + 1] = { side = sP, s0 = a0, s1 = a1,
    fn = function(s)
      local x = px(s)
      local _, yb = innerAt(geo, 'x', x)
      local d = max(0, yb + M.HEAD + M.FLANGEWAY - M.G) + flareAt(x, fr.xW)
      if j.lined == 'diverging' then d = d - throwAt(x, geo) end
      return sP * d
    end,
    taper = function(s) return pointK(M.yAt(geo, px(s))) end }

  -- branch (B): the same in the branch's frame
  local b0, b1 = bRange(0, fr.uN)
  bm.cuts[#bm.cuts + 1] = { side = innerB, s0 = b0, s1 = b1 }
  b0, b1 = bRange(fr.uN, fr.uN + fr.Lt)
  bm.tapers[#bm.tapers + 1] = { side = innerB, s0 = b0, s1 = b1, fn = function(s) return vTaper(bu(s) - fr.uN) end }
  b0, b1 = bRange(0, fr.uW)
  bm.pieces[#bm.pieces + 1] = { side = innerB, s0 = b0, s1 = b1,
    fn = function(s)
      local u = bu(s)
      local y, h = centreAtU(geo, u)
      local d = max(0, (y - yWing) / cos(h) - M.G) + flareAt(u, fr.uW)
      if j.lined ~= 'diverging' then d = d - throwAt(u, geo) end
      return innerB * d
    end,
    taper = function(s) return pointK((centreAtU(geo, bu(s)))) end }

  -- guard rails opposite the frog, on the two outer (stock) rails
  local off = M.G - (M.HEAD + M.FLANGEWAY)
  local half = M.GUARD_LEN * 0.5
  local sF = ps(geo.xFrog)
  pm.guards[#pm.guards + 1] = { lat = -sP * off, s0 = sF - half, s1 = sF + half, flare = sP }
  local bF = bs(geo.uFrog)
  bm.guards[#bm.guards + 1] = { lat = innerB * off, s0 = bF - half, s1 = bF + half, flare = -innerB }
end

function M.newMods() return { shifts = {}, guards = {}, cuts = {}, tapers = {}, pieces = {} } end

-- Does anything change the rails of this railroad between s0 and s1?
function M.affects(mods, s0, s1)
  if not mods then return false end
  for _, key in ipairs({ 'shifts', 'cuts', 'tapers', 'pieces' }) do
    for _, e in ipairs(mods[key]) do if e.s1 >= s0 and e.s0 <= s1 then return true end end
  end
  return false
end

-- Parts of base rail `side` inside [a, b] that are not cut: list of { a, b }.
function M.baseIntervals(mods, side, a, b)
  local out = { { a, b } }
  for _, c in ipairs(mods and mods.cuts or {}) do
    if c.side == side then
      local nxt = {}
      for _, iv in ipairs(out) do
        if c.s1 <= iv[1] or c.s0 >= iv[2] then nxt[#nxt + 1] = iv
        else
          if c.s0 > iv[1] then nxt[#nxt + 1] = { iv[1], c.s0 } end
          if c.s1 < iv[2] then nxt[#nxt + 1] = { c.s1, iv[2] } end
        end
      end
      out = nxt
    end
  end
  local keep = {}
  for _, iv in ipairs(out) do if iv[2] - iv[1] > 1e-3 then keep[#keep + 1] = iv end end
  return keep
end

function M.isCut(mods, side, s)
  for _, c in ipairs(mods and mods.cuts or {}) do
    if c.side == side and s > c.s0 and s < c.s1 then return true end
  end
  return false
end

-- Planing of base rail `side` at s (1 = full head).
function M.baseTaper(mods, side, s)
  local k = 1
  for _, e in ipairs(mods and mods.tapers or {}) do
    if e.side == side and s >= e.s0 and s <= e.s1 then k = min(k, e.fn(s)) end
  end
  return k
end

-- Shift function for one railroad's base rails (nil when it has none in [s0, s1]).
function M.shiftFn(mods, s0, s1)
  if not mods or #mods.shifts == 0 then return nil end
  local list = {}
  for _, e in ipairs(mods.shifts) do if e.s1 >= s0 and e.s0 <= s1 then list[#list + 1] = e end end
  if #list == 0 then return nil end
  return function(side, s)
    local d = 0
    for i = 1, #list do
      local e = list[i]
      if e.side == side and s >= e.s0 and s <= e.s1 then d = d + e.fn(s) end
    end
    return d
  end
end

-- Lateral shift of one base rail (side -1 / +1) at s, from a railroad's mods.
function M.railShift(mods, side, s)
  if not mods then return 0 end
  local d = 0
  for _, e in ipairs(mods.shifts) do
    if e.side == side and s >= e.s0 and s <= e.s1 then d = d + e.fn(s) end
  end
  return d
end

-- Lateral positions (railroad frame) of every rail at s: base rails that are not cut, plus pieces.
function M.railLats(mods, s, out)
  out = out or {}
  for side = -1, 1, 2 do
    if not M.isCut(mods, side, s) then out[#out + 1] = side * M.G + M.railShift(mods, side, s) end
  end
  for _, p in ipairs(mods and mods.pieces or {}) do
    if s >= p.s0 and s <= p.s1 then out[#out + 1] = p.side * M.G + p.fn(s) end
  end
  return out
end

------------------------------------------------------------------------------------------------------------------------
-- Tie layout for a cluster
------------------------------------------------------------------------------------------------------------------------
-- Plan-view rectangles: centre (cx, cy), unit length axis (ax, ay), half length hl, half width hw.
local function overlap(a, b)
  local dx, dy = b.cx - a.cx, b.cy - a.cy
  local axes = { a.ax, a.ay, -a.ay, a.ax, b.ax, b.ay, -b.ay, b.ax }
  for k = 1, 7, 2 do
    local nx, ny = axes[k], axes[k + 1]
    local ra = a.hl * abs(a.ax * nx + a.ay * ny) + a.hw * abs(-a.ay * nx + a.ax * ny)
    local rb = b.hl * abs(b.ax * nx + b.ay * ny) + b.hw * abs(-b.ay * nx + b.ax * ny)
    if abs(dx * nx + dy * ny) >= ra + rb then return false end
  end
  return true
end
M.overlap = overlap

-- members: list of { r = railroad, rt = runtime } of one cluster (every railroad joined by junctions).
-- Fills per member: rt.stations (normal ties that survive), rt.longTies, rt.plates, rt.mods.
function M.layout(members, find, runtimeOf)
  local byId, mods = {}, {}
  for _, m in ipairs(members) do
    byId[m.r.id] = m
    mods[m.r.id] = M.newMods()
    m.rt.stations = m.rt.path and track.tieStations(m.r, m.rt.path) or {}
    m.rt.longTies, m.rt.plates = {}, {}
  end
  -- junctions in this cluster
  local juncs = {}
  for _, m in ipairs(members) do
    for _, key in ipairs({ 'jStart', 'jEnd' }) do
      local j = m.r[key]
      local pm = j and byId[j.parentId]
      if pm and pm.rt.path and m.rt.path and m.rt.lead and m.rt.lead[key] then
        juncs[#juncs + 1] = { j = j, branch = m, parent = pm, isEnd = key == 'jEnd' }
        M.addRailMods(j, m.r, m.rt.path, key == 'jEnd', mods)
      end
    end
  end
  for _, m in ipairs(members) do m.rt.mods = mods[m.r.id] end
  if #juncs == 0 then return end

  local H, W = M.TIE_HALF, M.TIE_HALF_W
  local placedLong = {}
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local axis = vec3()

  -- rails of railroad x crossing the tie line (o, axis) at t, s on x
  local function railsOf(xm, t, s, xtan, out)
    local Px, Tx, Ux, Rx = track.frameAt(xm.rt.path, s)
    local sinb = abs(axis.x * xtan.y - axis.y * xtan.x)
    if sinb < 0.2 then return end
    local sg = (Rx.x * axis.x + Rx.y * axis.y) >= 0 and 1 or -1
    for _, lat in ipairs(M.railLats(mods[xm.r.id], s)) do
      out[#out + 1] = { t = t + sg * lat / sinb, dx = Tx.x, dy = Tx.y }
    end
  end

  for _, jn in ipairs(juncs) do
    local pm, bm, j = jn.parent, jn.branch, jn.j
    local geo = M.turnout(j.number)
    local ppath, bpath = pm.rt.path, bm.rt.path
    local hP = pm.r.trackHeight or 0
    -- branch arc range to search for crossings (the lead and well beyond)
    local Lb = bpath.length
    local reach = geo.uEnd + 80
    local bLo, bHi = jn.isEnd and (Lb - reach) or 0, jn.isEnd and Lb or reach
    local keep = {}
    for _, st in ipairs(pm.rt.stations) do
      local x = (st.s - j.s) * j.dir
      local isLong = false
      if x >= -1.0 and x <= reach then
        track.frameAt(ppath, st.s, P, T, U, R)
        axis:set(R.x, R.y, 0); axis:normalize()
        local tB, sB, tanB = track.lineHit(bpath, P, axis, M.Q, bLo, bHi)
        if not tB and x >= 0 and x <= 2.0 then tB, sB, tanB = 0, jn.isEnd and Lb or 0, vec3(T.x, T.y, 0) end
        if tB then
          isLong = true
          local lo, hi = -H, H
          local rails = {}
          railsOf(pm, 0, st.s, vec3(T.x, T.y, 0):normalized(), rails)
          lo, hi = min(lo, tB - H), max(hi, tB + H)
          railsOf(bm, tB, sB, tanB, rails)
          local used = { [pm.r.id] = true, [bm.r.id] = true }
          -- reach across any other cluster track whose own ties this long tie would collide with
          for _ = 1, 2 do
            for _, om in ipairs(members) do
              if not used[om.r.id] and om.rt.path then
                local tO, sO, tanO = track.lineHit(om.rt.path, P, axis, 9.0)
                if tO and tO - H - 0.05 < hi and tO + H + 0.05 > lo then
                  used[om.r.id] = true
                  lo, hi = min(lo, tO - H), max(hi, tO + H)
                  railsOf(om, tO, sO, tanO, rails)
                end
              end
            end
          end
          local lt = { s = st.s, lo = lo, hi = hi, rails = rails, hP = hP,
            rect = { cx = P.x + axis.x * (lo + hi) * 0.5, cy = P.y + axis.y * (lo + hi) * 0.5, ax = axis.x, ay = axis.y,
              hl = (hi - lo) * 0.5, hw = W * 0.98 } }
          local clash = false
          for _, o in ipairs(placedLong) do if overlap(o.rect, lt.rect) then clash = true break end end
          if not clash then
            placedLong[#placedLong + 1] = lt
            pm.rt.longTies[#pm.rt.longTies + 1] = lt
          end
        end
      end
      if not isLong then keep[#keep + 1] = st end
    end
    pm.rt.stations = keep
  end

  -- drop normal ties (any member) that overlap a long tie; grid for speed
  local cell = 8
  local grid = {}
  local function key(ix, iy) return ix * 100003 + iy end
  for _, lt in ipairs(placedLong) do
    local r = lt.rect
    local ext = r.hl + 1
    for ix = floor((r.cx - ext) / cell), floor((r.cx + ext) / cell) do
      for iy = floor((r.cy - ext) / cell), floor((r.cy + ext) / cell) do
        local k = key(ix, iy)
        grid[k] = grid[k] or {}
        table.insert(grid[k], lt)
      end
    end
  end
  local rect = { hl = H, hw = W * 0.98 }
  for _, m in ipairs(members) do
    if m.rt.path then
      local keep = {}
      for _, st in ipairs(m.rt.stations) do
        track.frameAt(m.rt.path, st.s, P, T, U, R)
        local ca, sa = cos(st.yaw), sin(st.yaw)
        local axx, axy = R.x * ca + T.x * sa, R.y * ca + T.y * sa
        local l = sqrt(axx * axx + axy * axy)
        rect.ax, rect.ay = axx / l, axy / l
        rect.cx, rect.cy = P.x + R.x * st.dx, P.y + R.y * st.dx
        local cands = grid[key(floor(rect.cx / cell), floor(rect.cy / cell))]
        local hit = false
        if cands then for _, lt in ipairs(cands) do if overlap(lt.rect, rect) then hit = true break end end end
        if not hit then keep[#keep + 1] = st end
      end
      m.rt.stations = keep
    end
  end

  -- tie plates of the long ties (rails closer than PLATE_MERGE share one plate)
  for _, m in ipairs(members) do
    for _, lt in ipairs(m.rt.longTies) do
      table.sort(lt.rails, function(a, b) return a.t < b.t end)
      local plates, i = {}, 1
      local rails = lt.rails
      while i <= #rails do
        local k = i
        while k + 1 <= #rails and rails[k + 1].t - rails[k].t < M.PLATE_MERGE do k = k + 1 end
        local st, dx, dy = 0, 0, 0
        for q = i, k do st = st + rails[q].t; dx = dx + rails[q].dx; dy = dy + rails[q].dy end
        local cnt = k - i + 1
        local t = st / cnt
        if t > lt.lo + 0.1 and t < lt.hi - 0.1 then plates[#plates + 1] = { t = t, dx = dx / cnt, dy = dy / cnt } end
        i = k + 1
      end
      lt.plates = plates
    end
  end
end

-- World placements (key, X, Y, Z axes, position) for a railroad's long ties and their plates.
-- Long tie keys are 'ltie_<decimetres>' (+ '_nc' variants without collision), plates 'tieplate'.
function M.longTiePlacements(r, rt, out)
  out = out or {}
  local path = rt.path
  if not path then return out end
  local nc = (r.tieCollision == false or r.ballast ~= false) and 'nc' or '' -- same rule as baker.tiesCollide
  for _, lt in ipairs(rt.longTies or {}) do
    local P, T, U, R = track.frameAt(path, lt.s)
    local h = lt.hP or (r.trackHeight or 0)
    local len = lt.hi - lt.lo
    local dm = ceil(len * 10 - 1e-6)
    local c = (lt.lo + lt.hi) * 0.5
    out[#out + 1] = { key = 'ltie_' .. nc .. dm, X = vec3(R), Y = vec3(T), Z = vec3(U),
      pos = P + R * c + U * h, length = dm / 10 }
    for _, pl in ipairs(lt.plates or {}) do
      local Y = vec3(pl.dx, pl.dy, 0)
      Y = Y - U * Y:dot(U)
      if Y:squaredLength() < 1e-8 then Y = vec3(T) end
      Y:normalize()
      if Y:dot(T) < 0 then Y = -Y end
      local X = Y:cross(U); X:normalize()
      out[#out + 1] = { key = 'tieplate', X = X, Y = Y, Z = vec3(U), pos = P + R * pl.t + U * h }
    end
  end
  return out
end

return M

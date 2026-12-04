-- Railmaxxer: road (grade) crossings.
--
-- A crossing lives on its railroad (r.crossings), anchored at a world point near the track centre, so it stays put on
-- the road when the track is edited:
--   { pos = {x, y, z}, width, skew, surface, signs }
--   width    crossing width measured across the road (m): road width plus shoulders
--   skew     angle between the road and a line square to the track (degrees, + toward increasing s on the right)
--   surface  'concrete' | 'asphalt' | 'timber'
--   signs    crossbuck signs on both approaches
--
-- Baked, a crossing is one shape (its surface panels, with collision) plus a crossbuck sign per approach. The panels
-- sit on the ties with their top just below the rail heads; flangeways are left open on the gauge side of each rail.

local M = {}

local track = require('editor/railroadTool/track')
local junction = require('editor/railroadTool/junction')

local abs, min, max, floor, ceil, cos, sin, tan, rad, deg, sqrt, atan2 =
  math.abs, math.min, math.max, math.floor, math.ceil, math.cos, math.sin, math.tan, math.rad, math.deg, math.sqrt, math.atan2

M.RAIL_TOP = 0.2047       -- rail top above track height
M.FLANGE = 0.064          -- crossing flangeway (2 1/2")
M.FLANGE_COL = 0.038      -- in the collision mesh the flangeway is only this deep (tyres don't catch in it)
M.FIELD = 0.6             -- panel width outside each rail
M.SKIRT = 0.3             -- outer panel edges reach this far below the ties, so they meet the ground
M.SIGN_DIST = 4.6         -- crossbuck from the track centre, along the road
M.SIGN_SIDE = 0.6         -- crossbuck beyond the crossing edge
M.RAMP = 3.0              -- default approach ramp: from the panel edge down to the ground, across the track
M.RAMP_MAT = 'm_asphalt_new_01'
M.SURFACES = {
  { key = 'concrete', name = 'Concrete panels', mat = 'm_concrete_plain_01', uv = 2.0 },
  { key = 'asphalt',  name = 'Asphalt',         mat = 'm_asphalt_new_01',    uv = 3.0 },
  { key = 'timber',   name = 'Timber planks',   mat = 'ut_bld_wood_old',     uv = 1.2 },
}
M.SIGN_MAT, M.METAL_MAT = 'rr_crossbuck', 'metal_galvanized'
M.SIGN_SHAPE_KEY = 'crossbuck'

function M.surface(key)
  for _, s in ipairs(M.SURFACES) do if s.key == key then return s end end
  return M.SURFACES[1]
end

function M.new(pos)
  return { pos = { pos.x, pos.y, pos.z }, width = 8.0, skew = 0, surface = 'concrete', signs = true, ramp = M.RAMP }
end

local function vecOf(t) return vec3(t[1] or t.x or 0, t[2] or t.y or 0, t[3] or t.z or 0) end

-- Arc length of a crossing on its railroad's path (nil if the anchor is far from the track).
function M.stationOf(path, c)
  local s, _, d = track.project(path, vecOf(c.pos))
  if d > 15 then return nil end
  return s
end

------------------------------------------------------------------------------------------------------------------------
-- Mesh helpers (accumulators compatible with baker.panelDae)
------------------------------------------------------------------------------------------------------------------------
local function newAcc() return { _order = {} } end
local function accFor(acc, material)
  local a = acc[material]
  if not a then
    a = { material = material, V = {}, N = {}, UV = {}, C = {}, I = {} }
    acc[material] = a
    acc._order[#acc._order + 1] = material
  end
  return a
end
M.newAcc = newAcc

-- Quad a b c d (counter-clockwise seen from outside), flat normal, uvs { u1, v1, ..., u4, v4 }.
local function quad(acc, mat, a, b, c, d, uv, nrm)
  local e = accFor(acc, mat)
  local n = nrm
  if not n then
    n = (b - a):cross(c - a)
    if n:squaredLength() < 1e-12 then n = (c - a):cross(d - a) end
    if n:squaredLength() < 1e-12 then return end
    n:normalize()
  end
  local base = #e.V / 3
  for k, p in ipairs({ a, b, c, d }) do
    local q = #e.V
    e.V[q + 1], e.V[q + 2], e.V[q + 3] = p.x, p.y, p.z
    e.N[q + 1], e.N[q + 2], e.N[q + 3] = n.x, n.y, n.z
    local w = #e.UV
    e.UV[w + 1], e.UV[w + 2] = uv and uv[2 * k - 1] or 0, uv and uv[2 * k] or 0
    local cc = #e.C
    e.C[cc + 1], e.C[cc + 2], e.C[cc + 3] = 1, 1, 1
  end
  local I = e.I
  local m = #I
  I[m + 1], I[m + 2], I[m + 3], I[m + 4], I[m + 5], I[m + 6] = base, base + 1, base + 2, base, base + 2, base + 3
end

-- Triangle, wound so its normal points along `want`.
local function tri(acc, mat, a, b, c, want)
  local n = (b - a):cross(c - a)
  if n:squaredLength() < 1e-12 then return end
  if want and n:dot(want) < 0 then b, c = c, b; n = -n end
  n:normalize()
  local e = accFor(acc, mat)
  local base = #e.V / 3
  for _, p in ipairs({ a, b, c }) do
    local q = #e.V
    e.V[q + 1], e.V[q + 2], e.V[q + 3] = p.x, p.y, p.z
    e.N[q + 1], e.N[q + 2], e.N[q + 3] = n.x, n.y, n.z
    local w = #e.UV
    -- planar projection on the axis plane most square to the face
    local ax, ay, az = abs(n.x), abs(n.y), abs(n.z)
    local u, v
    if az >= ax and az >= ay then u, v = p.x, p.y elseif ax >= ay then u, v = p.y, p.z else u, v = p.x, p.z end
    e.UV[w + 1], e.UV[w + 2] = u / 3, v / 3
    local cc = #e.C
    e.C[cc + 1], e.C[cc + 2], e.C[cc + 3] = 1, 1, 1
  end
  local m = #e.I
  e.I[m + 1], e.I[m + 2], e.I[m + 3] = base, base + 1, base + 2
end

-- Quad with one normal per corner (smooth shading).
local function quadN(acc, mat, ps, ns, uv)
  local e = accFor(acc, mat)
  local base = #e.V / 3
  for k = 1, 4 do
    local p, n = ps[k], ns[k]
    local q = #e.V
    e.V[q + 1], e.V[q + 2], e.V[q + 3] = p.x, p.y, p.z
    e.N[q + 1], e.N[q + 2], e.N[q + 3] = n.x, n.y, n.z
    local w = #e.UV
    e.UV[w + 1], e.UV[w + 2] = uv[2 * k - 1], uv[2 * k]
    local cc = #e.C
    e.C[cc + 1], e.C[cc + 2], e.C[cc + 3] = 1, 1, 1
  end
  local I = e.I
  local m = #I
  I[m + 1], I[m + 2], I[m + 3], I[m + 4], I[m + 5], I[m + 6] = base, base + 1, base + 2, base, base + 2, base + 3
end

------------------------------------------------------------------------------------------------------------------------
-- Crossing panels
------------------------------------------------------------------------------------------------------------------------
-- Lateral strips: { l0, l1, skirt0, skirt1 } (skirt: that edge reaches down into the ground).
function M.strips()
  local G, hh = junction.G, junction.HEAD * 0.5
  local gin = G - hh - M.FLANGE
  local fin, fout = G + hh + 0.004, G + hh + M.FIELD
  return {
    { -fout, -fin, true, false },
    { -gin, gin, false, false },
    { fin, fout, false, true },
  }
end

-- Frame of a crossing: centre station sc, half length along the track hs, skew tangent kt.
local function frameOf(path, c, sc)
  local phi = rad(max(-60, min(60, c.skew or 0)))
  local hs = (c.width or 8) * 0.5 / cos(phi)
  return sc, hs, tan(phi)
end

-- Builds { lods = { { size, acc } }, col = acc, origin } for one crossing.
function M.buildPanels(r, path, c, sc)
  local h = r.trackHeight or 0
  local sf = M.surface(c.surface)
  local mat, us = sf.mat, sf.uv
  local L = path.length
  local _, hs, kt = frameOf(path, c, sc)
  local origin = track.frameAt(path, sc)
  origin = vec3(origin)
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local function pt(s, l, z)
    track.frameAt(path, max(0, min(L, s)), P, T, U, R)
    return vec3(P.x + R.x * l + U.x * z - origin.x, P.y + R.y * l + U.y * z - origin.y, P.z + R.z * l + U.z * z - origin.z)
  end
  local zt = h + M.RAIL_TOP - 0.004
  local zb = h
  local zs = h - M.SKIRT
  local n = max(2, ceil(2 * hs / 0.5))
  local vis, col = newAcc(), newAcc()
  for _, st in ipairs(M.strips()) do
    local l0, l1 = st[1], st[2]
    local b0, b1 = st[3] and zs or zb, st[4] and zs or zb
    local function sAt(l, t) return sc + l * kt + t * hs end
    for i = 0, n - 1 do
      local t0, t1 = -1 + 2 * i / n, -1 + 2 * (i + 1) / n
      local sa0, sa1, sb0, sb1 = sAt(l0, t0), sAt(l0, t1), sAt(l1, t0), sAt(l1, t1)
      -- top (u across, v along)
      local a, b, cc, d = pt(sa0, l0, zt), pt(sb0, l1, zt), pt(sb1, l1, zt), pt(sa1, l0, zt)
      local uvTop = { l0 / us, (sa0 - sc) / us, l1 / us, (sb0 - sc) / us, l1 / us, (sb1 - sc) / us, l0 / us, (sa1 - sc) / us }
      for _, acc in ipairs({ vis, col }) do quad(acc, mat, a, b, cc, d, uvTop) end
      -- side at l1 (outward +R) and at l0 (outward -R)
      local p1, p2, p3, p4 = pt(sb0, l1, b1), pt(sb1, l1, b1), pt(sb1, l1, zt), pt(sb0, l1, zt)
      local uvS1 = { (sb0 - sc) / us, b1 / us, (sb1 - sc) / us, b1 / us, (sb1 - sc) / us, zt / us, (sb0 - sc) / us, zt / us }
      for _, acc in ipairs({ vis, col }) do quad(acc, mat, p1, p2, p3, p4, uvS1) end
      p1, p2, p3, p4 = pt(sa1, l0, b0), pt(sa0, l0, b0), pt(sa0, l0, zt), pt(sa1, l0, zt)
      local uvS0 = { (sa1 - sc) / us, b0 / us, (sa0 - sc) / us, b0 / us, (sa0 - sc) / us, zt / us, (sa1 - sc) / us, zt / us }
      for _, acc in ipairs({ vis, col }) do quad(acc, mat, p1, p2, p3, p4, uvS0) end
      -- bottom (collision only)
      quad(col, mat, pt(sa0, l0, b0), pt(sa1, l0, b0), pt(sb1, l1, b1), pt(sb0, l1, b1))
    end
    -- ends: t = -1 (outward -T) and t = +1 (outward +T)
    local sa, sb = sAt(l0, -1), sAt(l1, -1)
    local e1, e2, e3, e4 = pt(sb, l1, b1), pt(sb, l1, zt), pt(sa, l0, zt), pt(sa, l0, b0)
    local uvE = { l1 / us, b1 / us, l1 / us, zt / us, l0 / us, zt / us, l0 / us, b0 / us }
    for _, acc in ipairs({ vis, col }) do quad(acc, mat, e1, e2, e3, e4, uvE) end
    sa, sb = sAt(l0, 1), sAt(l1, 1)
    e1, e2, e3, e4 = pt(sa, l0, b0), pt(sa, l0, zt), pt(sb, l1, zt), pt(sb, l1, b1)
    uvE = { l0 / us, b0 / us, l0 / us, zt / us, l1 / us, zt / us, l1 / us, b1 / us }
    for _, acc in ipairs({ vis, col }) do quad(acc, mat, e1, e2, e3, e4, uvE) end
  end
  -- collision only: the flangeways are filled up to FLANGE_COL below the panel top. A deep 2 1/2" slot catches the
  -- point nodes of BeamNG tyres; this shallow one doesn't, and still leaves room for a train wheel's flange.
  do
    local G, hh = junction.G, junction.HEAD * 0.5
    local gin = G - hh - M.FLANGE
    local zf = zt - M.FLANGE_COL
    for _, lr in ipairs({ { -(G - hh), -gin }, { gin, G - hh } }) do
      local l0, l1 = lr[1], lr[2]
      local function sAt(l, t) return sc + l * kt + t * hs end
      for i = 0, n - 1 do
        local t0, t1 = -1 + 2 * i / n, -1 + 2 * (i + 1) / n
        quad(col, mat, pt(sAt(l0, t0), l0, zf), pt(sAt(l1, t0), l1, zf), pt(sAt(l1, t1), l1, zf), pt(sAt(l0, t1), l0, zf))
      end
    end
  end
  -- approach ramps: from the outer panel edge down to the ground, on both sides of the track
  local ramp = c.ramp == nil and M.RAMP or c.ramp
  if ramp > 0.05 then
    local rmat = (sf.key == 'asphalt') and mat or M.RAMP_MAT
    local fout = M.strips()[3][2]
    local up = vec3(0, 0, 1)
    local function ground(s, l)
      local q = pt(s, l, 0)
      local w = q + origin
      local zg = core_terrain and core_terrain.getTerrainHeight and core_terrain.getTerrainHeight(w)
      if zg and zg > -1e5 then q.z = zg - 0.03 - origin.z else q = pt(s, l, h - 0.1) end
      return q
    end
    for _, sd in ipairs({ -1, 1 }) do
      local li, lo = sd * fout, sd * (fout + ramp)
      local function sAt(l, t) return sc + l * kt + t * hs end
      local rn = max(2, ceil(2 * hs / 0.5))
      for i = 0, rn - 1 do
        local t0, t1 = -1 + 2 * i / rn, -1 + 2 * (i + 1) / rn
        local a, b = pt(sAt(li, t0), li, zt), pt(sAt(li, t1), li, zt)
        local cc, d = ground(sAt(lo, t1), lo), ground(sAt(lo, t0), lo)
        for _, acc in ipairs({ vis, col }) do
          tri(acc, rmat, a, cc, b, up)
          tri(acc, rmat, a, d, cc, up)
        end
      end
      -- ends of the ramp, down to the ground
      for _, t in ipairs({ -1, 1 }) do
        local A = pt(sAt(li, t), li, zt)
        local B = ground(sAt(lo, t), lo)
        local C = ground(sAt(li, t), li)
        local _, T = track.frameAt(path, max(0, min(L, sAt(li, t))))
        local want = vec3(T) * t
        for _, acc in ipairs({ vis, col }) do tri(acc, rmat, A, B, C, want) end
      end
    end
  end
  return { lods = { { size = 2, acc = vis } }, col = col, origin = origin }
end

------------------------------------------------------------------------------------------------------------------------
-- Crossbuck sign (US R15-1): two 48" x 9" blades crossed at 90 degrees on a galvanized post.
-- Object frame: the sign faces -Y, +Z up, post at the origin, ground at z = 0.
------------------------------------------------------------------------------------------------------------------------
local BLADE_L, BLADE_H, BLADE_T = 48 * 0.0254, 9 * 0.0254, 0.004
local SIGN_Z = 2.70
local POST_R, POST_TOP, POST_BOT = 0.03, 3.08, -0.6

local function addPost(acc, sides)
  local mat = M.METAL_MAT
  for k = 0, sides - 1 do
    local a0, a1 = 2 * math.pi * k / sides, 2 * math.pi * (k + 1) / sides
    local n0, n1 = vec3(cos(a0), sin(a0), 0), vec3(cos(a1), sin(a1), 0)
    local p0, p1 = n0 * POST_R, n1 * POST_R
    local u0, u1 = k / sides * 0.2, (k + 1) / sides * 0.2
    quadN(acc, mat, { p0 + vec3(0, 0, POST_BOT), p1 + vec3(0, 0, POST_BOT), p1 + vec3(0, 0, POST_TOP), p0 + vec3(0, 0, POST_TOP) },
      { n0, n1, n1, n0 }, { u0, POST_BOT, u1, POST_BOT, u1, POST_TOP, u0, POST_TOP })
  end
  -- top cap: a fan around the post's axis
  local e = accFor(acc, mat)
  local base = #e.V / 3
  for k = 0, sides do
    local a = 2 * math.pi * k / sides
    local x, y = (k < sides) and cos(a) * POST_R or 0, (k < sides) and sin(a) * POST_R or 0
    local q = #e.V
    e.V[q + 1], e.V[q + 2], e.V[q + 3] = x, y, POST_TOP
    e.N[q + 1], e.N[q + 2], e.N[q + 3] = 0, 0, 1
    local w = #e.UV
    e.UV[w + 1], e.UV[w + 2] = x, y
    local cc = #e.C
    e.C[cc + 1], e.C[cc + 2], e.C[cc + 3] = 1, 1, 1
  end
  for k = 0, sides - 1 do
    local m = #e.I
    e.I[m + 1], e.I[m + 2], e.I[m + 3] = base + sides, base + k, base + (k + 1) % sides
  end
end

-- Blade centred at c, long axis a, up axis u (both in the XZ plane), front face toward -Y. vLo / vHi: texture strip.
local function addBlade(acc, c, a, u, vLo, vHi)
  local hl, hh, ht = BLADE_L * 0.5, BLADE_H * 0.5, BLADE_T * 0.5
  local fy, by = vec3(0, -ht, 0), vec3(0, ht, 0)
  local c1, c2, c3, c4 = c - a * hl - u * hh, c + a * hl - u * hh, c + a * hl + u * hh, c - a * hl + u * hh
  -- front: seen from -Y, a points to the viewer's right
  quad(acc, M.SIGN_MAT, c1 + fy, c2 + fy, c3 + fy, c4 + fy, { 0, vLo, 1, vLo, 1, vHi, 0, vHi }, vec3(0, -1, 0))
  -- back and edges
  quad(acc, M.METAL_MAT, c2 + by, c1 + by, c4 + by, c3 + by, { 1, 0, 0, 0, 0, 0.2, 1, 0.2 }, vec3(0, 1, 0))
  local corners = { c1, c2, c3, c4 }
  for k = 1, 4 do
    local p, q = corners[k], corners[k % 4 + 1]
    quad(acc, M.METAL_MAT, p + by, q + by, q + fy, p + fy, { 0, 0, 1, 0, 1, 0.01, 0, 0.01 })
  end
end

local function addBlades(acc)
  local s = 1 / sqrt(2)
  -- RAILROAD: upper left to lower right, in front; CROSSING: lower left to upper right
  -- texture: 1024 x 512, RAILROAD in rows 0-191, CROSSING in rows 192-383
  addBlade(acc, vec3(0, -0.052, SIGN_Z), vec3(s, 0, -s), vec3(s, 0, s), 0.625, 1.0)
  addBlade(acc, vec3(0, -0.044, SIGN_Z), vec3(s, 0, s), vec3(-s, 0, s), 0.25, 0.625)
end

function M.crossbuckPanel()
  local panel = { lods = {}, col = newAcc() }
  for k, d in ipairs({ { size = 200, sides = 12 }, { size = 40, sides = 6 }, { size = 6, sides = 4 } }) do
    local acc = newAcc()
    addPost(acc, d.sides)
    addBlades(acc)
    panel.lods[k] = { size = d.size, acc = acc }
  end
  -- collision: the post
  local w = 0.05
  local c = panel.col
  local zb, zt = POST_BOT, POST_TOP
  local p = { vec3(-w, -w, 0), vec3(w, -w, 0), vec3(w, w, 0), vec3(-w, w, 0) }
  for k = 1, 4 do
    local a, b = p[k], p[k % 4 + 1]
    quad(c, M.METAL_MAT, a + vec3(0, 0, zb), b + vec3(0, 0, zb), b + vec3(0, 0, zt), a + vec3(0, 0, zt))
  end
  quad(c, M.METAL_MAT, p[1] + vec3(0, 0, zt), p[2] + vec3(0, 0, zt), p[3] + vec3(0, 0, zt), p[4] + vec3(0, 0, zt))
  return panel
end

------------------------------------------------------------------------------------------------------------------------
-- Sign placement, preview, fitting to a road
------------------------------------------------------------------------------------------------------------------------
local function groundZ(p, fallback)
  local z = core_terrain and core_terrain.getTerrainHeight and core_terrain.getTerrainHeight(p)
  if z and z > -1e5 then return z end
  return fallback
end

-- Road direction at a crossing (unit, horizontal) and its right-hand side.
local function roadAxes(path, c, sc)
  local P, T, U, R = track.frameAt(path, sc)
  local phi = rad(max(-60, min(60, c.skew or 0)))
  local rd = R * cos(phi) + T * sin(phi)
  rd.z = 0
  rd:normalize()
  local right = rd:cross(vec3(0, 0, 1))
  return P, rd, right
end

-- { pos, Y, Z } for each crossbuck: Y is the object's +Y (pointing away from the traffic it faces).
function M.signPlacements(r, path, c, sc)
  local out = {}
  if c.signs == false then return out end
  local P, rd, right = roadAxes(path, c, sc)
  local side = (c.width or 8) * 0.5 + M.SIGN_SIDE
  for _, d in ipairs({ 1, -1 }) do
    -- traffic travelling along d * rd approaches from the -d side; the sign stands on its right, facing it
    local dir = rd * d
    local p = P - dir * M.SIGN_DIST + right * d * side
    p.z = groundZ(p, P.z)
    out[#out + 1] = { pos = p, Y = dir, Z = vec3(0, 0, 1) }
  end
  return out
end

-- Debug lines for the editor preview: panel outlines and sign markers.
function M.previewLines(r, path, c, sc, out)
  out = out or {}
  local h = (r.trackHeight or 0) + M.RAIL_TOP
  local L = path.length
  local _, hs, kt = frameOf(path, c, sc)
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local function pt(s, l)
    track.frameAt(path, max(0, min(L, s)), P, T, U, R)
    return P + R * l + U * h
  end
  local n = max(2, ceil(2 * hs / 1.0))
  for _, st in ipairs(M.strips()) do
    for _, l in ipairs({ st[1], st[2] }) do
      local prev
      for i = 0, n do
        local p = pt(sc + l * kt - hs + 2 * hs * i / n, l)
        if prev then out[#out + 1] = { prev, p } end
        prev = p
      end
    end
    for _, t in ipairs({ -1, 1 }) do
      out[#out + 1] = { pt(sc + st[1] * kt + t * hs, st[1]), pt(sc + st[2] * kt + t * hs, st[2]) }
    end
  end
  for _, sg in ipairs(M.signPlacements(r, path, c, sc)) do
    local base, top = sg.pos, sg.pos + vec3(0, 0, SIGN_Z)
    local x = sg.Y:cross(sg.Z) * 0.45
    out[#out + 1] = { base, top + vec3(0, 0, 0.4) }
    out[#out + 1] = { top - x - vec3(0, 0, 0.45), top + x + vec3(0, 0, 0.45) }
    out[#out + 1] = { top - x + vec3(0, 0, 0.45), top + x - vec3(0, 0, 0.45) }
  end
  return out
end

-- Finds a DecalRoad crossing the track near station s. Returns { s, pos, width, skew, name } or nil.
function M.fitRoad(path, s, reach)
  reach = reach or 25
  local P0, T0 = track.frameAt(path, s)
  local tx, ty = T0.x, T0.y
  local tl = sqrt(tx * tx + ty * ty)
  if tl < 1e-6 then return nil end
  tx, ty = tx / tl, ty / tl
  local best
  for _, name in ipairs(scenetree.findClassObjects('DecalRoad') or {}) do
    local o = scenetree.findObject(name)
    local ok, n = pcall(function() return o:getEdgeCount() end)
    if ok and n and n >= 2 then
      for i = 0, n - 2 do
        local a, b = o:getMiddleEdgePosition(i), o:getMiddleEdgePosition(i + 1)
        -- intersect segment a-b with the line P0 + T0 * t (plan view)
        local dx, dy = b.x - a.x, b.y - a.y
        local den = dx * ty - dy * tx
        if abs(den) > 1e-6 then
          local wx, wy = a.x - P0.x, a.y - P0.y
          local t = (dx * wy - dy * wx) / den   -- along the track line
          local q = (tx * wy - ty * wx) / den   -- along the segment
          if q >= 0 and q <= 1 and abs(t) <= reach and abs((a.z + (b.z - a.z) * q) - P0.z) < 6 then
            if not best or abs(t) < abs(best.t) then
              local wl = (o:getLeftEdgePosition(i) - o:getRightEdgePosition(i)):length()
              local wr = (o:getLeftEdgePosition(i + 1) - o:getRightEdgePosition(i + 1)):length()
              best = { t = t, name = name, width = wl + (wr - wl) * q,
                hit = vec3(a.x + dx * q, a.y + dy * q, a.z + (b.z - a.z) * q), dir = vec3(dx, dy, 0):normalized() }
            end
          end
        end
      end
    end
  end
  if not best then return nil end
  local sH = track.project(path, best.hit)
  local P, T, U, R = track.frameAt(path, sH)
  local rd = best.dir
  local cphi, sphi = rd.x * R.x + rd.y * R.y, rd.x * T.x + rd.y * T.y
  if cphi < 0 then cphi, sphi = -cphi, -sphi end
  local skew = deg(atan2(sphi, cphi))
  return { s = sH, pos = vec3(P), width = best.width + 1.0, skew = max(-60, min(60, skew)), name = best.name }
end

return M

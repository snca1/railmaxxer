-- Railmaxxer: level assets, bent-rail panel baking (COLLADA writer) and clean-up of unused baked files.
--
-- Level layout written by the tool (so the level works for players who do NOT have this mod):
--   /levels/<level>/art/shapes/railmaxxer/rr_tie.dae            tie + plates + spikes (3 LODs + collision)
--   /levels/<level>/art/shapes/railmaxxer/rr_rail_39ft.dae      the straight 39 ft twin-rail asset (3 LODs + collision)
--   /levels/<level>/art/shapes/railmaxxer/main.materials.json   rr_rail_top (shiny railhead), rr_crossbuck, rr_ballast (stock
--                                                               gravel textures); every other material is a stock
--                                                               global BeamNG material, so nothing else ships.
--   /levels/<level>/art/shapes/railmaxxer/rr_tie_v1..4.dae      weathering variants of the tie, written by the tool from
--                                                               the mod's mesh data (planted as forest items on bake)
--   /levels/<level>/art/forest/managedItemData.json             railmaxxer_tie_v1..4 forest item data (added on save)
--   /levels/<level>/art/shapes/railmaxxer/baked/*.dae           baked track panels (bent rails, optionally with the ties)
--   /levels/<level>/art/shapes/railmaxxer/railroads.json        the railroad splines, so they can be edited again later
--   /levels/<level>/art/shapes/railmaxxer/rr_crossbuck.dae      crossbuck sign (written by the tool), with its texture
--                                                               rr_crossbuck.color.png and material rr_crossbuck

local M = {}

local track = require('editor/railroadTool/track')
local junction = require('editor/railroadTool/junction')
local ground = require('editor/railroadTool/ground')

local floor, min, max, cos, sin, abs, fmt = math.floor, math.min, math.max, math.cos, math.sin, math.abs, string.format
local concat = table.concat

local MOD_ASSETS = '/railmaxxer_assets/'
local ASSET_FILES = {
  { src = 'rr_tie.dae', dst = 'rr_tie.dae' },
  { src = 'rr_rail_39ft.dae', dst = 'rr_rail_39ft.dae' },
  { src = 'rr_crossbuck.color.png', dst = 'rr_crossbuck.color.png' },
  { src = 'rr_materials.json', dst = 'main.materials.json' },
}
local WOOD_MAT = 'ut_bld_wood_old'
local HALF_HEAD = junction.HEAD * 0.5
local FINE = 1 / 6 -- rails near junctions use the rail compressed to 1/6 of its length (rings every 16.5 cm)

M.RAIL_LENGTH = 39 * 0.3048
M.LOD_SIZES = { 300, 100, 2 }   -- panel detail sizes (px); level k uses rail LOD k and tie LOD k

local meshData = nil

------------------------------------------------------------------------------------------------------------------------
-- Paths
------------------------------------------------------------------------------------------------------------------------
function M.levelDir()
  local p = editor and editor.getLevelPath and editor.getLevelPath() or nil
  if not p or p == '' then
    local mf = getMissionFilename and getMissionFilename() or ''
    p = mf:match('^(.*/)') or ''
  end
  if p ~= '' and p:sub(-1) ~= '/' then p = p .. '/' end
  if p ~= '' and p:sub(1, 1) ~= '/' then p = '/' .. p end
  return p
end

function M.assetDir() return M.levelDir() .. 'art/shapes/railmaxxer/' end
function M.bakedDir() return M.assetDir() .. 'baked/' end
function M.tieShapePath() return M.assetDir() .. 'rr_tie.dae' end
function M.railShapePath() return M.assetDir() .. 'rr_rail_39ft.dae' end
function M.dataFile() return M.assetDir() .. 'railroads.json' end
function M.hasLevel() return M.levelDir() ~= '' end

------------------------------------------------------------------------------------------------------------------------
-- Copy the mod's assets into the level (only what is missing or changed). Returns number of files written.
------------------------------------------------------------------------------------------------------------------------
function M.ensureLevelAssets(force)
  if not M.hasLevel() then return 0, 'no level loaded' end
  local dir = M.assetDir()
  if not FS:directoryExists(dir) then FS:directoryCreate(dir, true) end
  local n, matsChanged = 0, false
  for _, f in ipairs(ASSET_FILES) do
    local src, dst = MOD_ASSETS .. f.src, dir .. f.dst
    if FS:fileExists(src) then
      local data = readFile(src)
      -- texture paths in the material file point into this level's folder
      if data and f.dst:find('materials') then data = data:gsub('"(rr_[%w_]+%.color%.png)"', '"' .. dir .. '%1"') end
      local need = force or not FS:fileExists(dst)
      if not need then need = (data ~= readFile(dst)) end
      if need then
        if data and writeFile(dst, data) then
          n = n + 1
          if f.dst:find('materials') then matsChanged = true end
        end
      end
    else
      log('W', 'railmaxxer', 'mod asset missing: ' .. src)
    end
  end
  if matsChanged and loadJsonMaterialsFile then loadJsonMaterialsFile(dir .. 'main.materials.json') end
  return n
end

------------------------------------------------------------------------------------------------------------------------
-- Mesh data (exported from Blender alongside the .dae files, see tools/rr_build.py)
------------------------------------------------------------------------------------------------------------------------
function M.getMeshData()
  if meshData then return meshData end
  local tie = jsonReadFile(MOD_ASSETS .. 'tie_meshdata.json')
  local rail = jsonReadFile(MOD_ASSETS .. 'rail_meshdata.json')
  if not tie or not rail then
    log('E', 'railmaxxer', 'mesh data missing from ' .. MOD_ASSETS)
    return nil
  end
  meshData = { tie = tie, rail = rail, railLength = rail.length or M.RAIL_LENGTH }
  return meshData
end

------------------------------------------------------------------------------------------------------------------------
-- Panel geometry
------------------------------------------------------------------------------------------------------------------------
local function accFor(acc, material)
  local a = acc[material]
  if not a then
    a = { material = material, V = {}, N = {}, UV = {}, C = {}, I = {} }
    acc[material] = a
    acc._order[#acc._order + 1] = material
  end
  return a
end

local function newAcc() return { _order = {} } end

-- Rail part bent along the path between s0 and s1 (the straight asset's length is stretched to fit).
-- xoff moves the part sideways; shiftFn(side, s) adds a per-rail sideways shift (switch points, guard rail flares).
-- taperFn(s) planes a single rail (centred on x = 0, field side toward fieldSign) down to k of its head width,
-- keeping the gauge face where it is.
local function addRailPart(acc, part, path, s0, s1, L, h, ox, oy, oz, frameCache, xoff, shiftFn, taperFn, fieldSign)
  local d = accFor(acc, part.material)
  local V, N, UV, C, I = d.V, d.N, d.UV, d.C, d.I
  local base = #V / 3
  local v, n, uv, c = part.v, part.n, part.uv, part.c
  local k = (s1 - s0) / L
  local halfL = L * 0.5
  local nv = #v / 3
  xoff = xoff or 0
  for j = 0, nv - 1 do
    local x, y, z = v[3 * j + 1] + xoff, v[3 * j + 2], v[3 * j + 3]
    local key = floor(y * 10000 + 0.5)
    local fr = frameCache[key]
    if not fr then
      local sv = s0 + (y + halfL) * k
      local P, T, U, R = track.frameAt(path, sv)
      fr = { P, T, U, R, sv, taperFn and taperFn(sv) or 1 }
      frameCache[key] = fr
    end
    local P, T, U, R = fr[1], fr[2], fr[3], fr[4]
    local k = fr[6]
    if k < 1 then
      local a = -HALF_HEAD
      local fx = (x - xoff) * fieldSign
      x = xoff + (a + (fx - a) * k) * fieldSign
    end
    if shiftFn then x = x + shiftFn(x < 0 and -1 or 1, fr[5]) end
    local zz = z + h
    local q = #V
    V[q + 1] = P.x + R.x * x + U.x * zz - ox
    V[q + 2] = P.y + R.y * x + U.y * zz - oy
    V[q + 3] = P.z + R.z * x + U.z * zz - oz
    if n then
      local nx, ny, nz = n[3 * j + 1], n[3 * j + 2], n[3 * j + 3]
      N[q + 1] = R.x * nx + T.x * ny + U.x * nz
      N[q + 2] = R.y * nx + T.y * ny + U.y * nz
      N[q + 3] = R.z * nx + T.z * ny + U.z * nz
    end
    local r = #UV
    if uv then UV[r + 1] = uv[2 * j + 1]; UV[r + 2] = uv[2 * j + 2] else UV[r + 1] = 0; UV[r + 2] = 0 end
    local w = #C
    if c then C[w + 1] = c[3 * j + 1]; C[w + 2] = c[3 * j + 2]; C[w + 3] = c[3 * j + 3]
    else C[w + 1] = 1; C[w + 2] = 1; C[w + 3] = 1 end
  end
  local idx = part.i
  local m = #I
  for j = 1, #idx do I[m + j] = idx[j] + base end
end

-- Rigid tie (not bent) at station st.
local function addTiePart(acc, part, path, st, h, ox, oy, oz)
  local d = accFor(acc, part.material)
  local V, N, UV, C, I = d.V, d.N, d.UV, d.C, d.I
  local base = #V / 3
  local P, T, U, R = track.frameAt(path, st.s)
  local ca, sa = cos(st.yaw), sin(st.yaw)
  -- yaw about U
  local Tx, Ty, Tz = T.x * ca - R.x * sa, T.y * ca - R.y * sa, T.z * ca - R.z * sa
  local Rx, Ry, Rz = R.x * ca + T.x * sa, R.y * ca + T.y * sa, R.z * ca + T.z * sa
  local px, py, pz = P.x + R.x * st.dx - ox, P.y + R.y * st.dx - oy, P.z + R.z * st.dx - oz
  local isWood = part.material == WOOD_MAT
  local shade, uoff = isWood and st.shade or 1, isWood and st.uoff or 0
  local v, n, uv, c = part.v, part.n, part.uv, part.c
  local nv = #v / 3
  for j = 0, nv - 1 do
    local x, y, z = v[3 * j + 1], v[3 * j + 2], v[3 * j + 3] + h
    local q = #V
    V[q + 1] = px + Rx * x + Tx * y + U.x * z
    V[q + 2] = py + Ry * x + Ty * y + U.y * z
    V[q + 3] = pz + Rz * x + Tz * y + U.z * z
    if n then
      local nx, ny, nz = n[3 * j + 1], n[3 * j + 2], n[3 * j + 3]
      N[q + 1] = Rx * nx + Tx * ny + U.x * nz
      N[q + 2] = Ry * nx + Ty * ny + U.y * nz
      N[q + 3] = Rz * nx + Tz * ny + U.z * nz
    end
    local r = #UV
    if uv then UV[r + 1] = uv[2 * j + 1] + uoff; UV[r + 2] = uv[2 * j + 2] else UV[r + 1] = 0; UV[r + 2] = 0 end
    local w = #C
    if c then
      C[w + 1] = min(1, c[3 * j + 1] * shade); C[w + 2] = min(1, c[3 * j + 2] * shade); C[w + 3] = min(1, c[3 * j + 3] * shade)
    else
      C[w + 1] = shade; C[w + 2] = shade; C[w + 3] = shade
    end
  end
  local idx = part.i
  local m = #I
  for j = 1, #idx do I[m + j] = idx[j] + base end
end

------------------------------------------------------------------------------------------------------------------------
-- Ballast bed
------------------------------------------------------------------------------------------------------------------------
-- A gravel bed under the ties with sloped shoulders down to the ground (or a bridge deck). Its collision top is level
-- with the tie plates (the rail base), so the rails stand on a continuous surface: with the track lifted off the
-- ground there would otherwise be open cribs between floating ties, and tyre nodes dropped into them under the rail
-- foot and got stuck. The visible top is a little lower, so the tie tops show.
M.BALLAST_MAT = 'rr_ballast'
M.BALLAST_HALF = 1.45    -- half width of the ballast top (ties are 8'6", 1.295 m half)
local BAL_SLOPE = 1.5    -- shoulder: run per metre of drop
local BAL_VIS = 0.03     -- visible top below the tie top
local PLATE_T = 0.019    -- tie plate thickness: the rail base is this far above the tie top
local BAL_STEP = 2.0     -- cross-section spacing along the track (m)
local BAL_UV = 2.0       -- texture repeat (m), projected from above in world space
local BAL_EMBED = 0.4    -- the shoulder runs on this far past where it meets the ground (0.27 m deeper), so dips
                         -- in the ground between cross-sections leave no gap under its edge
-- run (m out from the top edge) at which the ground is looked at; the last one is the deepest shoulder (3 m drop)
local BAL_RUNS = { 0, 0.15, 0.3, 0.5, 0.75, 1.0, 1.5, 2.25, 3.0, 4.5 }

-- Lateral offset and height (in the track frame) of the shoulder toe on one side.
local function ballastToe(P, U, R, side, zTop)
  local prevRun, prevGap = 0, nil
  for _, run in ipairs(BAL_RUNS) do
    local lat = side * (M.BALLAST_HALF + run)
    local z = zTop - run / BAL_SLOPE
    local wx, wy, wz = P.x + R.x * lat + U.x * z, P.y + R.y * lat + U.y * z, P.z + R.z * lat + U.z * z
    local g = ground.groundAt(wx, wy, wz + 2, wz - 4)
    local gap = g and (wz - g) or math.huge
    if gap <= 0 then
      local f = (prevGap and prevGap > 0 and prevGap < math.huge) and prevGap / (prevGap - gap) or 0
      local r = prevRun + (run - prevRun) * f + BAL_EMBED
      return side * (M.BALLAST_HALF + r), zTop - r / BAL_SLOPE
    end
    prevRun, prevGap = run, gap
  end
  local r = BAL_RUNS[#BAL_RUNS]
  return side * (M.BALLAST_HALF + r), zTop - r / BAL_SLOPE
end

-- Adds triangle a, b, c (local positions) to d, facing up (or along `face` when given), flat shaded, with world-space
-- planar UVs so neighbouring shapes and overlapping beds (turnouts) line up.
local function addTri(d, a, b, c, up, ox, oy)
  local e1x, e1y, e1z = b[1] - a[1], b[2] - a[2], b[3] - a[3]
  local e2x, e2y, e2z = c[1] - a[1], c[2] - a[2], c[3] - a[3]
  local nx, ny, nz = e1y * e2z - e1z * e2y, e1z * e2x - e1x * e2z, e1x * e2y - e1y * e2x
  local l = math.sqrt(nx * nx + ny * ny + nz * nz)
  if l < 1e-9 then return end
  nx, ny, nz = nx / l, ny / l, nz / l
  if nx * up.x + ny * up.y + nz * up.z < 0 then b, c = c, b; nx, ny, nz = -nx, -ny, -nz end
  local V, N, UV, C, I = d.V, d.N, d.UV, d.C, d.I
  for _, p in ipairs({ a, b, c }) do
    local q, r, w = #V, #UV, #C
    V[q + 1], V[q + 2], V[q + 3] = p[1], p[2], p[3]
    N[q + 1], N[q + 2], N[q + 3] = nx, ny, nz
    UV[r + 1], UV[r + 2] = (p[1] + ox) / BAL_UV, (p[2] + oy) / BAL_UV
    C[w + 1], C[w + 2], C[w + 3] = 1, 1, 1
    I[#I + 1] = q / 3
  end
end

-- Cross-sections of the bed between s0 and s1: { pts = { Lt, Le, Re, Rt } (visible), col = { Lt, Lc, Rc, Rt }, U, T }.
local function ballastSections(path, s0, s1, h, ox, oy, oz)
  local n = max(1, math.ceil((s1 - s0) / BAL_STEP - 1e-6))
  local out = {}
  for k = 0, n do
    local s = s0 + (s1 - s0) * k / n
    local P, T, U, R = track.frameAt(path, s)
    local function at(lat, z) return { P.x + R.x * lat + U.x * z - ox, P.y + R.y * lat + U.y * z - oy, P.z + R.z * lat + U.z * z - oz } end
    local zv, zc = h - BAL_VIS, h + PLATE_T
    local ll, lz = ballastToe(P, U, R, -1, zv)
    local rl, rz = ballastToe(P, U, R, 1, zv)
    local Lt, Rt = at(ll, lz), at(rl, rz)
    out[#out + 1] = {
      vis = { Lt, at(-M.BALLAST_HALF, zv), at(M.BALLAST_HALF, zv), Rt },
      col = { Lt, at(-M.BALLAST_HALF, zc), at(M.BALLAST_HALF, zc), Rt },
      U = vec3(U), T = vec3(T),
    }
  end
  return out
end

local function addBallast(acc, secs, key, capStart, capEnd, ox, oy)
  local d = accFor(acc, M.BALLAST_MAT)
  for k = 1, #secs - 1 do
    local A, B, up = secs[k][key], secs[k + 1][key], secs[k].U
    for j = 1, 3 do
      addTri(d, A[j], A[j + 1], B[j + 1], up, ox, oy)
      addTri(d, A[j], B[j + 1], B[j], up, ox, oy)
    end
  end
  -- end faces where the track starts or stops
  for _, e in ipairs({ capStart and { secs[1], -1 } or false, capEnd and { secs[#secs], 1 } or false }) do
    if e then
      local p, face = e[1][key], e[1].T * e[2]
      addTri(d, p[1], p[2], p[3], face, ox, oy)
      addTri(d, p[1], p[3], p[4], face, ox, oy)
    end
  end
end

-- Ties only collide when there is no ballast bed: the bed's collision covers them, and boxes under it only give a
-- stray tyre node something to catch on.
function M.tiesCollide(spline) return spline.tieCollision ~= false and spline.ballast == false end

-- How ties are baked: 'forest' (instanced forest items, default), 'static' (one TSStatic each) or 'merged' (into the
-- panel files). Railroads saved before tieMode existed used the mergeTies flag.
function M.tieMode(spline)
  if spline.tieMode then return spline.tieMode end
  return spline.mergeTies == false and 'static' or 'merged'
end

-- Build one panel: { lods = { {size, acc}, ... }, col = acc, origin = vec3 }
-- One rail of the twin-rail asset (the right one), re-centred on x = 0: used for guard rails.
local singleCache = nil
local function filterSide(part, keepRight, recentre)
  local v, n, uv, c, idx = part.v, part.n, part.uv, part.c, part.i
  local map, out = {}, { material = part.material, v = {}, n = n and {} or nil, uv = uv and {} or nil, c = c and {} or nil, i = {} }
  local function keepVert(j) local x = v[3 * j + 1]; return keepRight and x > 0 or (not keepRight and x < 0) end
  for t = 1, #idx - 2, 3 do
    local a, b, cc = idx[t], idx[t + 1], idx[t + 2]
    if keepVert(a) and keepVert(b) and keepVert(cc) then
      for _, j in ipairs({ a, b, cc }) do
        if not map[j] then
          local q = #out.v / 3
          map[j] = q
          out.v[#out.v + 1] = v[3 * j + 1] + recentre; out.v[#out.v + 1] = v[3 * j + 2]; out.v[#out.v + 1] = v[3 * j + 3]
          if n then out.n[#out.n + 1] = n[3 * j + 1]; out.n[#out.n + 1] = n[3 * j + 2]; out.n[#out.n + 1] = n[3 * j + 3] end
          if uv then out.uv[#out.uv + 1] = uv[2 * j + 1]; out.uv[#out.uv + 1] = uv[2 * j + 2] end
          if c then out.c[#out.c + 1] = c[3 * j + 1]; out.c[#out.c + 1] = c[3 * j + 2]; out.c[#out.c + 1] = c[3 * j + 3] end
        end
        out.i[#out.i + 1] = map[j]
      end
    end
  end
  return out
end

-- Scale a part along axis ai (1 = x, 2 = y) by k. The texture keeps its density: on each face direction, whichever
-- UV channel follows that axis is moved by the same amount the vertex moved.
local function stretchAxis(part, k, ai)
  local v, n, uv = part.v, part.n, part.uv
  local nv = #v / 3
  local o1, o2 = (ai == 1) and 2 or 1, 3
  local function group(j)
    if not n then return 0 end
    local na, nb, nc = abs(n[3 * j + ai]), n[3 * j + o1], n[3 * j + o2]
    if na >= abs(nb) and na >= abs(nc) then return 0 end -- end caps: no uv change
    if abs(nb) >= abs(nc) then return nb > 0 and 1 or 2 end
    return nc > 0 and 3 or 4
  end
  local fit = {}
  if uv then
    for j = 0, nv - 1 do
      local g = group(j)
      if g ~= 0 then
        local f = fit[g] or { n = 0, sx = 0, sxx = 0, su = 0, sxu = 0, sv = 0, sxv = 0 }
        fit[g] = f
        local x, a, b = v[3 * j + ai], uv[2 * j + 1], uv[2 * j + 2]
        f.n, f.sx, f.sxx = f.n + 1, f.sx + x, f.sxx + x * x
        f.su, f.sxu, f.sv, f.sxv = f.su + a, f.sxu + x * a, f.sv + b, f.sxv + x * b
      end
    end
    for _, f in pairs(fit) do
      local den = f.n * f.sxx - f.sx * f.sx
      if f.n > 2 and abs(den) > 1e-9 then
        f.du, f.dv = (f.n * f.sxu - f.sx * f.su) / den, (f.n * f.sxv - f.sx * f.sv) / den
      else
        f.du, f.dv = 0, 0
      end
    end
  end
  local out = { material = part.material, v = {}, n = n, c = part.c, i = part.i, uv = uv and {} or nil }
  for j = 0, nv - 1 do
    local x = v[3 * j + ai]
    local x2 = x * k
    out.v[3 * j + 1], out.v[3 * j + 2], out.v[3 * j + 3] = v[3 * j + 1], v[3 * j + 2], v[3 * j + 3]
    out.v[3 * j + ai] = x2
    if uv then
      local f = fit[group(j)]
      local a, b = uv[2 * j + 1], uv[2 * j + 2]
      if f then a, b = a + (x2 - x) * f.du, b + (x2 - x) * f.dv end
      out.uv[2 * j + 1], out.uv[2 * j + 2] = a, b
    end
  end
  return out
end

-- Each rail of the twin-rail asset on its own, centred on x = 0 and compressed to FINE of its length, for every LOD
-- and the collision mesh: { [-1] = { lods = { parts... }, col = parts }, [1] = ..., length = m }.
local fineCache = nil
function M.fineRails(md)
  if fineCache and fineCache.md == md then return fineCache end
  local G = junction.G
  local f = { md = md, length = md.railLength * FINE }
  for side = -1, 1, 2 do
    local e = { lods = {}, col = {} }
    for k, l in ipairs(md.rail.lods) do
      e.lods[k] = {}
      for _, part in ipairs(l.parts) do e.lods[k][#e.lods[k] + 1] = stretchAxis(filterSide(part, side > 0, -side * G), FINE, 2) end
    end
    for _, part in ipairs(md.rail.col) do e.col[#e.col + 1] = stretchAxis(filterSide(part, side > 0, -side * G), FINE, 2) end
    f[side] = e
  end
  fineCache = f
  return f
end

function M.singleRail(md)
  if singleCache and singleCache.md == md then return singleCache end
  local G = junction.G
  local s = { md = md, lods = {}, col = {} }
  for k, l in ipairs(md.rail.lods) do
    s.lods[k] = {}
    for _, part in ipairs(l.parts) do s.lods[k][#s.lods[k] + 1] = filterSide(part, true, -G) end
  end
  for _, part in ipairs(md.rail.col) do s.col[#s.col + 1] = filterSide(part, true, -G) end
  singleCache = s
  return s
end

-- `into`: an earlier result to add this panel to (several rail panels share one baked shape, see mgr.startBake).
function M.buildPanel(spline, path, panel, stations, md, mods, into)
  local h = spline.trackHeight or 0
  local L = md.railLength
  local origin = into and into.origin or vec3((track.frameAt(path, panel.s0)))
  local ox, oy, oz = origin.x, origin.y, origin.z
  local frameCache = {}
  local inPanel = {}
  if M.tieMode(spline) == 'merged' then
    for i = 1, #stations do
      local s = stations[i].s
      if s >= panel.s0 and (s < panel.s1 or (panel.isLast and s <= panel.s1)) then inPanel[#inPanel + 1] = stations[i] end
    end
  end
  -- switch point shifts and guard rails (junctions)
  local shiftFn = mods and junction.shiftFn(mods, panel.s0, panel.s1)
  local guards = {}
  for _, g in ipairs(mods and mods.guards or {}) do
    local mid = (g.s0 + g.s1) * 0.5
    if mid >= panel.s0 and (mid < panel.s1 or panel.isLast) then guards[#guards + 1] = g end
  end
  local single = #guards > 0 and M.singleRail(md) or nil
  local function addGuards(acc, partsOf)
    for _, g in ipairs(guards) do
      local cache = {}
      local flare = function(_, s)
        local e = min(s - g.s0, g.s1 - s)
        if e < 0.6 then return g.flare * 0.05 * (1 - max(0, e) / 0.6) end
        return 0
      end
      for _, part in ipairs(partsOf) do addRailPart(acc, part, path, g.s0, g.s1, L, h, ox, oy, oz, cache, g.lat, flare) end
    end
  end
  -- near junctions every rail is built on its own from the fine rail: base rails minus cuts, plus pieces
  local fine = mods and junction.affects(mods, panel.s0, panel.s1) and M.fineRails(md) or nil
  local runs = {}
  if fine then
    for side = -1, 1, 2 do
      local tp = function(s) return junction.baseTaper(mods, side, s) end
      local sf = function(_, s) return junction.railShift(mods, side, s) end
      for _, iv in ipairs(junction.baseIntervals(mods, side, panel.s0, panel.s1)) do
        runs[#runs + 1] = { side = side, a = iv[1], b = iv[2], shift = sf, taper = tp }
      end
    end
    for _, p in ipairs(mods.pieces) do
      local a, b = max(p.s0, panel.s0), min(p.s1, panel.s1)
      if b - a > 1e-3 then
        runs[#runs + 1] = { side = p.side, a = a, b = b, shift = function(_, s) return p.fn(s) end, taper = p.taper }
      end
    end
  end
  local Lf = fine and fine.length
  local function addRuns(acc, partsOf)
    for _, run in ipairs(runs) do
      local n = max(1, floor((run.b - run.a) / Lf + 0.5))
      local step = (run.b - run.a) / n
      for q = 0, n - 1 do
        local cache = {}
        local a = run.a + q * step
        for _, part in ipairs(partsOf(run.side)) do
          addRailPart(acc, part, path, a, a + step, Lf, h, ox, oy, oz, cache, run.side * junction.G, run.shift, run.taper, run.side)
        end
      end
    end
  end
  -- ballast bed: one set of cross-sections (they sample the ground) for every LOD and the collision
  local secs = spline.ballast ~= false and ballastSections(path, panel.s0, panel.s1, h, ox, oy, oz) or nil
  local capS = panel.isFirst and not spline.isLoop
  local capE = panel.isLast and not spline.isLoop
  local lods = into and into.lods or {}
  for k = 1, #M.LOD_SIZES do
    local acc = into and into.lods[k].acc or newAcc()
    local rl = md.rail.lods[min(k, #md.rail.lods)]
    if fine then
      addRuns(acc, function(side) local e = fine[side].lods; return e[min(k, #e)] end)
    else
      for _, part in ipairs(rl.parts) do addRailPart(acc, part, path, panel.s0, panel.s1, L, h, ox, oy, oz, frameCache, 0, shiftFn) end
    end
    if single then addGuards(acc, single.lods[min(k, #single.lods)]) end
    local tl = md.tie.lods[min(k, #md.tie.lods)]
    for t = 1, #inPanel do
      for _, part in ipairs(tl.parts) do addTiePart(acc, part, path, inPanel[t], h, ox, oy, oz) end
    end
    if secs then addBallast(acc, secs, 'vis', capS, capE, ox, oy) end
    lods[k] = { size = M.LOD_SIZES[k], acc = acc }
  end
  local col = into and into.col or newAcc()
  if spline.railCollision ~= false then
    if fine then
      addRuns(col, function(side) return fine[side].col end)
    else
      for _, part in ipairs(md.rail.col) do addRailPart(col, part, path, panel.s0, panel.s1, L, h, ox, oy, oz, frameCache, 0, shiftFn) end
    end
    if single then addGuards(col, single.col) end
  end
  if M.tiesCollide(spline) then
    for t = 1, #inPanel do
      for _, part in ipairs(md.tie.col) do addTiePart(col, part, path, inPanel[t], h, ox, oy, oz) end
    end
  end
  if secs then addBallast(col, secs, 'col', capS, capE, ox, oy) end
  return { lods = lods, col = col, origin = origin, numTies = (into and into.numTies or 0) + #inPanel }
end

------------------------------------------------------------------------------------------------------------------------
-- COLLADA writer (same layout as the BeamNG DAE Exporter output: base00 > start01 > <name>_a<size> + Colmesh-1)
------------------------------------------------------------------------------------------------------------------------
local function geometryXml(out, gid, acc)
  -- merge all material parts into one vertex pool, one <triangles> per material. Every input shares offset 0, so a
  -- corner is one index instead of four, and positions are written to the millimetre (local to the panel origin):
  -- together that keeps a 39 ft panel file small.
  local P, N, T, Cc, tris = {}, {}, {}, {}, {}
  local vbase = 0
  for _, mname in ipairs(acc._order) do
    local d = acc[mname]
    local V, NN, UV, C, I = d.V, d.N, d.UV, d.C, d.I
    local nv = #V / 3
    for j = 0, nv - 1 do
      P[#P + 1] = fmt('%.3f %.3f %.3f', V[3 * j + 1], V[3 * j + 2], V[3 * j + 3])
      N[#N + 1] = fmt('%.3f %.3f %.3f', NN[3 * j + 1] or 0, NN[3 * j + 2] or 0, NN[3 * j + 3] or 1)
      T[#T + 1] = fmt('%.4f %.4f', UV[2 * j + 1] or 0, UV[2 * j + 2] or 0)
      Cc[#Cc + 1] = fmt('%.3f %.3f %.3f 1', C[3 * j + 1] or 1, C[3 * j + 2] or 1, C[3 * j + 3] or 1)
    end
    if #I >= 3 then
      local p = {}
      for j = 1, #I do p[j] = I[j] + vbase end
      tris[#tris + 1] = { mat = mname, n = floor(#I / 3), p = concat(p, ' ') }
    end
    vbase = vbase + nv
  end
  if vbase == 0 then return false end
  local nv = vbase
  local function src(id, arr, count, stride, params)
    out[#out + 1] = '<source id="' .. gid .. '-' .. id .. '"><float_array id="' .. gid .. '-' .. id .. '-a" count="' .. count .. '">' .. concat(arr, ' ') .. '</float_array>'
    out[#out + 1] = '<technique_common><accessor source="#' .. gid .. '-' .. id .. '-a" count="' .. nv .. '" stride="' .. stride .. '">' .. params .. '</accessor></technique_common></source>\n'
  end
  local XYZ = '<param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/>'
  out[#out + 1] = '<geometry id="' .. gid .. '-mesh" name="' .. gid .. '"><mesh>\n'
  src('pos', P, nv * 3, 3, XYZ)
  src('nrm', N, nv * 3, 3, XYZ)
  src('uv', T, nv * 2, 2, '<param name="S" type="float"/><param name="T" type="float"/>')
  src('col', Cc, nv * 4, 4, '<param name="R" type="float"/><param name="G" type="float"/><param name="B" type="float"/><param name="A" type="float"/>')
  out[#out + 1] = '<vertices id="' .. gid .. '-vtx"><input semantic="POSITION" source="#' .. gid .. '-pos"/></vertices>\n'
  for _, t in ipairs(tris) do
    out[#out + 1] = '<triangles material="' .. t.mat .. '-material" count="' .. t.n .. '">'
    out[#out + 1] = '<input semantic="VERTEX" source="#' .. gid .. '-vtx" offset="0"/><input semantic="NORMAL" source="#' .. gid .. '-nrm" offset="0"/>'
    out[#out + 1] = '<input semantic="TEXCOORD" source="#' .. gid .. '-uv" offset="0" set="0"/><input semantic="COLOR" source="#' .. gid .. '-col" offset="0" set="0"/>\n'
    out[#out + 1] = '<p>' .. t.p .. '</p></triangles>\n'
  end
  out[#out + 1] = '</mesh></geometry>\n'
  return true
end

local ID = '1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1'
local function nodeXml(out, name, gid, mats, pad)
  out[#out + 1] = pad .. '<node id="' .. name .. '" name="' .. name .. '" type="NODE"><matrix sid="transform">' .. ID .. '</matrix>\n'
  out[#out + 1] = pad .. '<instance_geometry url="#' .. gid .. '-mesh" name="' .. name .. '"><bind_material><technique_common>\n'
  for _, m in ipairs(mats) do
    out[#out + 1] = pad .. '<instance_material symbol="' .. m .. '-material" target="#' .. m .. '-material"><bind_vertex_input semantic="UVMap" input_semantic="TEXCOORD" input_set="0"/></instance_material>\n'
  end
  out[#out + 1] = pad .. '</technique_common></bind_material></instance_geometry></node>\n'
end

function M.panelDae(panel, prefix)
  prefix = prefix or 'track'
  local mats, seen = {}, {}
  local function addMats(acc) for _, m in ipairs(acc._order) do if not seen[m] then seen[m] = true; mats[#mats + 1] = m end end end
  for _, l in ipairs(panel.lods) do addMats(l.acc) end
  addMats(panel.col)
  local out = {
    '<?xml version="1.0" encoding="utf-8"?>\n<COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">\n',
    '<asset><contributor><authoring_tool>Railmaxxer railroad tool</authoring_tool></contributor><unit name="meter" meter="1"/><up_axis>Z_UP</up_axis></asset>\n',
    '<library_effects>\n',
  }
  for _, m in ipairs(mats) do
    out[#out + 1] = '<effect id="' .. m .. '-effect"><profile_COMMON><technique sid="common"><lambert><diffuse><color sid="diffuse">1 1 1 1</color></diffuse></lambert></technique></profile_COMMON></effect>\n'
  end
  out[#out + 1] = '</library_effects>\n<library_materials>\n'
  for _, m in ipairs(mats) do
    out[#out + 1] = '<material id="' .. m .. '-material" name="' .. m .. '"><instance_effect url="#' .. m .. '-effect"/></material>\n'
  end
  out[#out + 1] = '</library_materials>\n<library_geometries>\n'
  local nodes = {}
  for _, l in ipairs(panel.lods) do
    local gid = prefix .. '_a' .. l.size
    if geometryXml(out, gid, l.acc) then nodes[#nodes + 1] = { name = gid, gid = gid, mats = l.acc._order } end
  end
  if #panel.col._order > 0 and geometryXml(out, 'Colmesh-1', panel.col) then
    nodes[#nodes + 1] = { name = 'Colmesh-1', gid = 'Colmesh-1', mats = panel.col._order }
  end
  out[#out + 1] = '</library_geometries>\n<library_visual_scenes><visual_scene id="Scene" name="Scene">\n'
  out[#out + 1] = '<node id="base00" name="base00" type="NODE"><matrix sid="transform">' .. ID .. '</matrix>\n'
  out[#out + 1] = ' <node id="start01" name="start01" type="NODE"><matrix sid="transform">' .. ID .. '</matrix>\n'
  for _, nd in ipairs(nodes) do nodeXml(out, nd.name, nd.gid, nd.mats, '  ') end
  out[#out + 1] = ' </node>\n <node id="collision-1" name="collision-1" type="NODE"><matrix sid="transform">' .. ID .. '</matrix></node>\n'
  out[#out + 1] = '</node>\n</visual_scene></library_visual_scenes>\n<scene><instance_visual_scene url="#Scene"/></scene>\n</COLLADA>\n'
  return concat(out)
end

------------------------------------------------------------------------------------------------------------------------
-- Scene objects
------------------------------------------------------------------------------------------------------------------------
function M.makeStatic(group, name, shapePath, pos, rotQuat, collides, canSave, railroadId)
  local o = createObject('TSStatic')
  o:setField('shapeName', 0, shapePath)
  o:setField('collisionType', 0, collides and 'Collision Mesh' or 'None')
  o:setField('decalType', 0, collides and 'Collision Mesh' or 'None')
  o.canSave = canSave and true or false
  o:registerObject(Sim.getUniqueName(name))
  M.noteLoaded(shapePath)
  if rotQuat then
    o:setPosRot(pos.x, pos.y, pos.z, rotQuat.x, rotQuat.y, rotQuat.z, rotQuat.w)
  else
    o:setPosition(pos)
  end
  if railroadId then o:setDynDataFieldbyName('railroadId', 0, tostring(railroadId)) end
  if group then group:addObject(o) end
  return o
end

-- Rotation for a tie at a station (object +Y along the track, +Z up).
function M.tieRotation(path, st, P, T, U, R)
  P, T, U, R = track.frameAt(path, st.s, P, T, U, R)
  local ca, sa = cos(st.yaw), sin(st.yaw)
  local dir = vec3(T.x * ca - R.x * sa, T.y * ca - R.y * sa, T.z * ca - R.z * sa)
  return quatFromDir(dir, U), P, R, U
end

------------------------------------------------------------------------------------------------------------------------
-- Forest ties. Forest items are instanced, so thousands of ties cost almost nothing on disk or in draw calls. Per-tie
-- colour variation comes from a few weathering variants of the tie shape, written into the level by the tool.
------------------------------------------------------------------------------------------------------------------------
M.TIE_VARIANTS = {
  { shade = 1.00, uoff = 0.00 },
  { shade = 0.87, uoff = 0.31 },
  { shade = 0.74, uoff = 0.57 },
  { shade = 0.61, uoff = 0.83 },
}
M.FOREST_PREFIX = 'railmaxxer_'

-- Shape keys (file rr_<key>.dae in the level, forest item data railmaxxer_<key>):
--   tie_v1..tie_v4 / tie_nc1..4   tie weathering variants (with / without collision)
--   ltie_<dm> / ltie_nc<dm>       long switch tie, <dm> decimetres long, wood only (plates are separate)
--   tieplate                      one tie plate with its spikes
function M.shapePath(key) return M.assetDir() .. 'rr_' .. key .. '.dae' end
function M.itemName(key) return M.FOREST_PREFIX .. key end
function M.tieKey(k, collide) return 'tie_' .. (collide and 'v' or 'nc') .. k end
function M.tieVariantPath(k, collide) return M.shapePath(M.tieKey(k, collide)) end
function M.tieVariantName(k, collide) return M.itemName(M.tieKey(k, collide)) end

-- Variant closest to a station's shade.
function M.tieVariantFor(st)
  local best, bd = 1, math.huge
  for k, v in ipairs(M.TIE_VARIANTS) do
    local d = math.abs((st.shade or 1) - v.shade)
    if d < bd then best, bd = k, d end
  end
  return best
end

local straightPath = nil
local function unitPath()
  if not straightPath then
    straightPath = { pts = { vec3(0, -1, 0), vec3(0, 1, 0) }, ups = { vec3(0, 0, 1), vec3(0, 0, 1) },
      tans = { vec3(0, 1, 0), vec3(0, 1, 0) }, cum = { 0, 2 }, n = 2, length = 2 }
  end
  return straightPath
end

-- DAE text of one tie variant (same LODs as rr_tie.dae; collision mesh only when collide).
function M.tieVariantDae(k, collide)
  local md = M.getMeshData()
  if not md then return nil end
  local v = M.TIE_VARIANTS[k]
  local st = { s = 1, dx = 0, yaw = 0, shade = v.shade, uoff = v.uoff }
  local panel = { lods = {}, col = newAcc() }
  for i, l in ipairs(md.tie.lods) do
    local acc = newAcc()
    for _, part in ipairs(l.parts) do addTiePart(acc, part, unitPath(), st, 0, 0, 0, 0) end
    panel.lods[i] = { size = l.size, acc = acc }
  end
  if collide then
    for _, part in ipairs(md.tie.col) do addTiePart(panel.col, part, unitPath(), st, 0, 0, 0, 0) end
  end
  return M.panelDae(panel, 'tie')
end

local WOODISH = { [WOOD_MAT] = true, lod_vertcol = true }

-- Stretch a tie part along x by k (see stretchAxis).
local function stretchPart(part, k) return stretchAxis(part, k, 1) end

-- Long switch tie of length len (m): the tie's wood stretched, no plates.
function M.longTieDae(len, collide)
  local md = M.getMeshData()
  if not md then return nil end
  local k = len / (2 * junction.TIE_HALF)
  local v = M.TIE_VARIANTS[2]
  local st = { s = 1, dx = 0, yaw = 0, shade = v.shade, uoff = v.uoff }
  local panel = { lods = {}, col = newAcc() }
  for i, l in ipairs(md.tie.lods) do
    local acc = newAcc()
    for _, part in ipairs(l.parts) do
      if WOODISH[part.material] then addTiePart(acc, stretchPart(part, k), unitPath(), st, 0, 0, 0, 0) end
    end
    panel.lods[i] = { size = l.size, acc = acc }
  end
  if collide then
    for _, part in ipairs(md.tie.col) do addTiePart(panel.col, stretchPart(part, k), unitPath(), st, 0, 0, 0, 0) end
  end
  return M.panelDae(panel, 'ltie')
end

-- One tie plate with spikes (the left plate of the tie, re-centred on x = 0). No collision.
function M.plateDae()
  local md = M.getMeshData()
  if not md then return nil end
  local st = { s = 1, dx = 0, yaw = 0, shade = 1, uoff = 0 }
  local panel = { lods = {}, col = newAcc() }
  for i, l in ipairs(md.tie.lods) do
    local acc = newAcc()
    for _, part in ipairs(l.parts) do
      if not WOODISH[part.material] then addTiePart(acc, filterSide(part, false, junction.G), unitPath(), st, 0, 0, 0, 0) end
    end
    panel.lods[i] = { size = l.size, acc = acc }
  end
  return M.panelDae(panel, 'plate')
end

function M.shapeDae(key)
  local k = key:match('^tie_v(%d+)$')
  if k then return M.tieVariantDae(tonumber(k), true) end
  k = key:match('^tie_nc(%d+)$')
  if k then return M.tieVariantDae(tonumber(k), false) end
  k = key:match('^ltie_nc(%d+)$')
  if k then return M.longTieDae(tonumber(k) / 10, false) end
  k = key:match('^ltie_(%d+)$')
  if k then return M.longTieDae(tonumber(k) / 10, true) end
  if key == 'tieplate' then return M.plateDae() end
  if key == 'crossbuck' then return M.panelDae(require('editor/railroadTool/crossing').crossbuckPanel(), 'crossbuck') end
  return nil
end

-- Writes the shape file for a key if it is missing or out of date. Returns its path.
local shapeChecked = {}
function M.ensureShape(key)
  local path = M.shapePath(key)
  if shapeChecked[path] then return path end
  local dae = M.shapeDae(key)
  if dae and readFile(path) ~= dae then writeFile(path, dae) end
  shapeChecked[path] = true
  return path
end
function M.resetShapeCache() table.clear(shapeChecked) end

local function forestObject()
  local forest = core_forest and core_forest.getForestObject()
  if not forest then
    forest = worldEditorCppApi.createObject('Forest')
    if not forest then return nil end
    forest:registerObject('')
    forest:setName('theForest')
    scenetree.MissionGroup:addObject(forest)
    if editor.setDirty then editor.setDirty() end
  end
  return forest, forest:getData()
end
M.forestObject = forestObject

-- Writes the variant shape (if missing or changed) and returns its ForestItemData, creating it when needed.
-- New item data goes to the level's managedItemData.json when the level is saved (see M.saveItemData).
local itemDataMade = {}
function M.ensureTieItemData(k, collide) return M.ensureItemData(M.tieKey(k, collide)) end
function M.ensureItemData(key)
  local path, name = M.ensureShape(key), M.itemName(key)
  local obj = scenetree.findObject(name)
  if obj then
    if obj:getField('shapeFile', '') ~= path then
      obj:setField('shapeFile', '', path)
      scenetree.dataBlockPersistMan:setDirty(obj, obj:getFileName())
      itemDataMade[name] = true
    end
    return obj
  end
  local id = editor.createDataBlock(name, 'ForestItemData', nil, editor.levelPath .. 'art/forest/managedItemData.json')
  obj = scenetree.findObjectById(id)
  if not obj then return nil end
  obj:setName(name)
  obj:setInternalName(name)
  obj:setField('shapeFile', '', path)
  scenetree.dataBlockPersistMan:setDirty(obj, obj:getFileName())
  itemDataMade[name] = true
  return obj
end

-- Writes every railmaxxer forest item type into the level's managedItemData.json. All of them, every time: a list of
-- the ones made in this session would be lost when the tool reloads, and a level saved without them loses its ties.
function M.saveItemData()
  local n = 0
  local file = M.levelDir() .. 'art/forest/managedItemData.json'
  local pm = scenetree.dataBlockPersistMan
  for _, name in ipairs(scenetree.findClassObjects('ForestItemData') or {}) do
    local obj = scenetree.findObject(name)
    local nm = obj and obj:getName() or ''
    if nm:sub(1, #M.FOREST_PREFIX) == M.FOREST_PREFIX then
      local f = obj:getFileName()
      if not f or f == '' then f = file end
      pm:setDirty(obj, f)
      pm:saveDirtyObject(obj)
      n = n + 1
    end
  end
  table.clear(itemDataMade)
  return n
end

-- Plant ties as forest items: normal ties at the stations, plus `extras` placements { key, X, Y, Z, pos }
-- (long switch ties and their plates). Returns the flat position list {x, y, z, ...} used to find them again.
function M.plantForestTies(spline, path, stations, extras)
  local forest, fd = forestObject()
  if not fd then return nil, 'could not create a Forest object' end
  local collide = M.tiesCollide(spline)
  local datas = {}
  for k = 1, #M.TIE_VARIANTS do datas[k] = M.ensureTieItemData(k, collide) end
  local h = spline.trackHeight or 0
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local c0, c1, c3 = vec3(), vec3(), vec3()
  local mtx = MatrixF(true)
  local out = {}
  local function plant(data)
    if data and fd:createNewItem(data, mtx, 1) then
      local q = #out
      out[q + 1] = floor(c3.x * 1000 + 0.5) / 1000
      out[q + 2] = floor(c3.y * 1000 + 0.5) / 1000
      out[q + 3] = floor(c3.z * 1000 + 0.5) / 1000
    end
  end
  for _, st in ipairs(stations) do
    track.frameAt(path, st.s, P, T, U, R)
    local ca, sa = cos(st.yaw), sin(st.yaw)
    c1:set(T.x * ca - R.x * sa, T.y * ca - R.y * sa, T.z * ca - R.z * sa)
    c0:set(R.x * ca + T.x * sa, R.y * ca + T.y * sa, R.z * ca + T.z * sa)
    c3:set(P.x + R.x * st.dx + U.x * h, P.y + R.y * st.dx + U.y * h, P.z + R.z * st.dx + U.z * h)
    mtx:setColumn(0, c0); mtx:setColumn(1, c1); mtx:setColumn(2, U); mtx:setColumn(3, c3)
    plant(datas[M.tieVariantFor(st)])
  end
  local extraData = {}
  for _, e in ipairs(extras or {}) do
    extraData[e.key] = extraData[e.key] or M.ensureItemData(e.key)
    c3:set(e.pos)
    mtx:setColumn(0, e.X); mtx:setColumn(1, e.Y); mtx:setColumn(2, e.Z); mtx:setColumn(3, c3)
    plant(extraData[e.key])
  end
  editor.forestDirty = true
  if forest.enableCollision then forest:enableCollision() end
  return out
end

-- Remove the railmaxxer ties at the given positions. Returns how many were removed.
function M.removeForestTies(list)
  if not list or #list < 3 then return 0 end
  local forest = core_forest and core_forest.getForestObject()
  if not forest then return 0 end
  local fd = forest:getData()
  local pos = vec3()
  local n, pre = 0, M.FOREST_PREFIX
  for j = 1, #list - 2, 3 do
    pos:set(list[j], list[j + 1], list[j + 2])
    for _, item in ipairs(fd:getItemsCircle(pos, 0.05) or {}) do
      local d = item:getData()
      local nm = d and d:getName() or ''
      if nm:sub(1, #pre) == pre and vec3(item:getPosition()):squaredDistance(pos) < 0.0025 then
        fd:removeItem(item)
        n = n + 1
        break
      end
    end
  end
  if n > 0 then
    editor.forestDirty = true
    if forest.enableCollision then forest:enableCollision() end
  end
  return n
end

------------------------------------------------------------------------------------------------------------------------
-- Clean-up: baked files that neither the scene nor the saved level files reference.
------------------------------------------------------------------------------------------------------------------------
local function norm(p) p = (p or ''):lower():gsub('\\', '/'); if p:sub(1, 1) ~= '/' then p = '/' .. p end; return p end

function M.findUnusedBaked()
  local dir = M.bakedDir()
  if not FS:directoryExists(dir) then return {}, 0 end
  local files = FS:findFiles(dir, '*.dae', 0, false, false) or {}
  local used = {}
  -- 1) the live scene
  for _, name in ipairs(scenetree.findClassObjects('TSStatic') or {}) do
    local o = scenetree.findObject(name)
    if o then used[norm(o:getField('shapeName', 0))] = true end
  end
  for _, id in ipairs(scenetree.findClassObjects('TSStatic') or {}) do
    local o = scenetree.findObjectById and scenetree.findObjectById(tonumber(id) or -1)
    if o then used[norm(o:getField('shapeName', 0))] = true end
  end
  -- 2) the level files as saved on disk (a bake that has not been saved yet must not orphan the saved level)
  local lvl = M.levelDir()
  for _, f in ipairs(FS:findFiles(lvl, '*.level.json', -1, true, false) or {}) do
    local txt = readFile(f)
    if txt then
      for p in txt:gmatch('"shapeName"%s*:%s*"([^"]+)"') do used[norm(p)] = true end
    end
  end
  local unused = {}
  for _, f in ipairs(files) do
    if not used[norm(f)] then unused[#unused + 1] = f end
  end
  return unused, #files
end

------------------------------------------------------------------------------------------------------------------------
-- Deleting baked files safely.
--
-- Deleting a shape file the game has loaded while it is running makes the engine react to the change on disk; deleting
-- hundreds of them at once hung the GPU and crashed the game. So the tool remembers which baked shapes it placed (or
-- found in the scene) since the game started. Files the game never loaded are deleted right away; the others go on a
-- pending list in the level folder and are deleted the next time the level loads after a restart, if nothing uses them.
------------------------------------------------------------------------------------------------------------------------
local SESSION_FILE = '/temp/railmaxxer/loaded_shapes.json'
local session -- { id = game process start (s), files = { [normalized path] = true } }

-- The game process start time, to tell one game run from the next (os.clock is the time since the process started).
local function processId() return math.floor((os.time() - os.clock()) / 30 + 0.5) end

local function getSession()
  if session then return session end
  -- kept in the global table as well: it survives reloading the tool, but not a game restart
  session = rawget(_G, '__railmaxxerLoadedShapes')
  if session then return session end
  local id = processId()
  local d = FS:fileExists(SESSION_FILE) and jsonReadFile(SESSION_FILE) or nil
  if d and d.id and math.abs(d.id - id) <= 1 and type(d.files) == 'table' then
    session = { id = d.id, files = {} }
    for _, f in ipairs(d.files) do session.files[f] = true end
  else
    session = { id = id, files = {} }
  end
  rawset(_G, '__railmaxxerLoadedShapes', session)
  return session
end

local sessionDirty = false
local function saveSession()
  if not sessionDirty or not session then return end
  if not FS:directoryExists('/temp/railmaxxer') then FS:directoryCreate('/temp/railmaxxer', true) end
  local list = {}
  for f in pairs(session.files) do list[#list + 1] = f end
  jsonWriteFile(SESSION_FILE, { id = session.id, files = list }, false)
  sessionDirty = false
end

-- Record that the game has loaded this shape file in this run.
function M.noteLoaded(path)
  if not path or path == '' then return end
  local s, k = getSession(), norm(path)
  if not s.files[k] then s.files[k] = true; sessionDirty = true end
end
function M.flushLoaded() saveSession() end

-- Record every railmaxxer shape the scene uses right now (they are loaded).
function M.noteSceneShapes()
  for _, name in ipairs(scenetree.findClassObjects('TSStatic') or {}) do
    local o = scenetree.findObject(name)
    local sh = o and o:getField('shapeName', 0) or ''
    if sh:find('railmaxxer', 1, true) then M.noteLoaded(sh) end
  end
  saveSession()
end

function M.isLoadedThisRun(path) return getSession().files[norm(path)] == true end

local function pendingFile() return M.assetDir() .. 'pending_delete.json' end

local function readPending()
  local d = FS:fileExists(pendingFile()) and jsonReadFile(pendingFile()) or nil
  return (d and type(d.files) == 'table') and d.files or {}
end

local function writePending(list)
  if #list == 0 then
    if FS:fileExists(pendingFile()) then FS:removeFile(pendingFile()) end
  else
    jsonWriteFile(pendingFile(), { files = list }, true)
  end
end

local function removeNow(f)
  local ok = FS:fileExists(f) and FS:removeFile(f)
  local cd = f:gsub('%.dae$', '.cdae')
  if FS:fileExists(cd) then FS:removeFile(cd) end
  local tmp = '/temp' .. f:gsub('%.dae$', '.cdae')
  if FS:fileExists(tmp) then FS:removeFile(tmp) end
  return ok
end

-- Deletes the files the game has not loaded in this run; the rest are deleted at the next level load after a restart.
-- Returns deleted now, deferred.
function M.deleteFiles(list)
  local now, later = 0, 0
  local pend = readPending()
  local have = {}
  for _, f in ipairs(pend) do have[norm(f)] = true end
  for _, f in ipairs(list) do
    if M.isLoadedThisRun(f) then
      if not have[norm(f)] then pend[#pend + 1] = f; have[norm(f)] = true end
      later = later + 1
    elseif removeNow(f) then
      now = now + 1
    end
  end
  writePending(pend)
  return now, later
end

-- At level load: delete pending files that this run has not loaded and nothing uses. Returns how many were deleted.
function M.processPending()
  local pend = readPending()
  if #pend == 0 then return 0 end
  M.noteSceneShapes()
  local unused = {}
  for _, f in ipairs(M.findUnusedBaked()) do unused[norm(f)] = true end
  local keep, n = {}, 0
  for _, f in ipairs(pend) do
    if not FS:fileExists(f) then
      -- already gone
    elseif unused[norm(f)] and not M.isLoadedThisRun(f) then
      if removeNow(f) then n = n + 1 end
    else
      keep[#keep + 1] = f
    end
  end
  writePending(keep)
  if n > 0 then log('I', 'railmaxxer', string.format('deleted %d old baked file(s) queued for deletion', n)) end
  return n
end

function M.pendingCount() return #readPending() end

return M

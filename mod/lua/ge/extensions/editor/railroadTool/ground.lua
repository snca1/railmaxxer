-- Railmaxxer: keeps the track on the ground.
--
-- Between two nodes the spline runs in a straight line (in height), so over a bump in the terrain or a bridge deck it
-- goes underground. This lifts the spline's height profile so the ties are never buried more than halfway in the
-- terrain and rest on top of objects (bridge decks, mesh roads, platforms), and keeps the lift smooth so the rails get
-- gentle vertical curves instead of kinks. It only ever raises the track; where the ground is lower the track keeps its height.

local M = {}

local min, max, floor, ceil, sqrt = math.min, math.max, math.floor, math.ceil, math.sqrt
local NEG = -math.huge

M.TIE_H = 7 * 0.0254   -- tie thickness (the tie top is at spline + trackHeight)
M.TIE_HALF = 1.2       -- terrain is sampled at the centre and this far either side (ties are 8'6" long)
M.STEP = 1.0           -- sample spacing along the track (m)
M.RISE = 2.5           -- objects are looked for up to this far above the track; higher ones (overpasses) are ignored
M.MIN_OBJ_LEN = 3.0    -- object tops shorter than this along the track (fences, posts, kerbs) are not ground
M.CURVE_R = 250        -- vertical curve radius of the lifted parts (m)
M.WINDOW = 60          -- how far (m) a lift blends out along the track at most
M.MARGIN = 0.02       -- extra height, for bumps between samples
M.END_BLEND = 20       -- an end joined to a turnout keeps its height; the lift blends in over this length (m)

------------------------------------------------------------------------------------------------------------------------
-- Ground sampling (cached: the same spline gives the same sample positions, so only edited parts are sampled again)
------------------------------------------------------------------------------------------------------------------------
local cache, cacheN = {}, 0
local groundObj = {} -- object id -> counts as ground

function M.clearCache()
  cache, cacheN, groundObj = {}, 0, {}
end

local function isGround(obj)
  if not obj then return false end
  local id = obj.getId and obj:getId()
  if id and groundObj[id] ~= nil then return groundObj[id] end
  local cls = obj.getClassName and obj:getClassName() or ''
  if cls == 'TerrainBlock' then return 'terrain' end
  local ok = cls == 'MeshRoad' or cls == 'GroundPlane'
  if cls == 'TSStatic' then
    -- the tool's own objects (preview ties, other baked track) are not ground
    ok = not tostring(obj:getField('shapeName', 0) or ''):find('railmaxxer', 1, true)
  end
  if id then groundObj[id] = ok end
  return ok
end

local tmpA, tmpB = vec3(), vec3()

local function terrainAt(x, y)
  tmpA:set(x, y, 0)
  return core_terrain and core_terrain.getTerrainHeight(tmpA) or nil
end

-- Highest object top between `top` and `bottom` at x, y that counts as ground, or nil. Terrain is not an object here
-- (it is sampled on its own); the search stops at it.
local function surfaceAt(x, y, top, bottom)
  local key = floor(x * 4) .. '_' .. floor(y * 4) .. '_' .. floor(top * 2)
  local c = cache[key]
  if c ~= nil then return c or nil end
  local z, found = top, nil
  for _ = 1, 5 do
    tmpA:set(x, y, z)
    tmpB:set(x, y, bottom)
    local hit = Engine.castRay(tmpA, tmpB, true, false)
    if not hit or not hit.pt then break end
    local hz = hit.pt.z
    local gr = isGround(hit.obj)
    if gr == 'terrain' then break end
    if gr and (not hit.norm or hit.norm.z > 0.5) then found = hz break end
    z = hz - 0.02
    if z <= bottom then break end
  end
  if cacheN > 400000 then M.clearCache() end
  cache[key] = found or false
  cacheN = cacheN + 1
  return found
end

-- Ground height at x, y: the higher of the terrain and an object top that counts as ground between `top` and
-- `bottom`, or nil when there is neither (used for the toe of the ballast shoulders).
function M.groundAt(x, y, top, bottom)
  local t = terrainAt(x, y)
  if t and (t ~= t or t < -1e6) then t = nil end
  local o = surfaceAt(x, y, top, bottom)
  if t and o then return max(t, o) end
  return t or o
end

------------------------------------------------------------------------------------------------------------------------
-- Profile
------------------------------------------------------------------------------------------------------------------------
-- pts: the spline's dense points (vec3), changed in place. h: track height (tie top above the spline).
-- fixStart / fixEnd: that end joins a turnout lead and keeps its height.
-- Returns the largest lift (m).
function M.liftProfile(pts, h, fixStart, fixEnd)
  local n = #pts
  if n < 2 or not Engine or not Engine.castRay then return 0 end
  local cum = { 0 }
  for i = 2, n do
    local a, b = pts[i - 1], pts[i]
    cum[i] = cum[i - 1] + sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
  end
  local L = cum[n]
  if L < 0.5 then return 0 end
  local m = max(1, ceil(L / M.STEP))
  local ds = L / m
  local clear = M.TIE_H * 0.5 - (h or 0) + M.MARGIN -- spline above the terrain with the ties half buried
  local clearObj = M.TIE_H - (h or 0) + 0.005         -- spline above an object top with the ties resting on it

  -- 1. samples: the straight-line height, terrain across the tie, and object tops at the centre
  local line, terr, obj = {}, {}, {}
  local j = 1
  local half = M.TIE_HALF
  for k = 0, m do
    local s = k * ds
    while j < n - 1 and cum[j + 1] < s do j = j + 1 end
    local a, b = pts[j], pts[j + 1]
    local seg = cum[j + 1] - cum[j]
    local t = seg > 1e-9 and (s - cum[j]) / seg or 0
    local x, y, z = a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t
    local tx, ty = b.x - a.x, b.y - a.y
    local tl = sqrt(tx * tx + ty * ty)
    if tl < 1e-9 then tx, ty, tl = 0, 1, 1 end
    local rx, ry = ty / tl, -tx / tl
    local g = NEG
    for d = -1, 1 do
      local th = terrainAt(x + rx * half * d, y + ry * half * d)
      if th and th > g then g = th end
    end
    local base = g > NEG and max(z, g) or z
    line[k], terr[k] = z, g
    obj[k] = surfaceAt(x, y, base + M.RISE, min(z, base) - 4) or NEG
  end

  -- 2. objects shorter than MIN_OBJ_LEN along the track are not ground (opening: min then max over the window)
  local hw = max(1, floor(M.MIN_OBJ_LEN * 0.5 / ds + 0.5))
  local ero = {}
  for k = 0, m do
    local v = obj[k]
    for q = max(0, k - hw), min(m, k + hw) do if obj[q] < v then v = obj[q] end end
    ero[k] = v
  end
  local req, anyLift = {}, false
  for k = 0, m do
    local v = ero[k]
    for q = max(0, k - hw), min(m, k + hw) do if ero[q] > v then v = ero[q] end end
    local need = max(terr[k] > NEG and terr[k] + clear or NEG, v > NEG and v + clearObj or NEG)
    req[k] = max(line[k], need)
    if req[k] > line[k] + 1e-4 then anyLift = true end
  end
  if not anyLift then return 0 end

  -- 3. smooth lift: closing with a parabola (vertical curve radius CURVE_R), then a light smoothing that never goes
  --    below what is needed. A closing never goes below the input, and keeps straight grades straight.
  local W = max(1, floor(M.WINDOW / ds))
  local a = ds * ds / (2 * M.CURVE_R)
  local dil, out = {}, {}
  for k = 0, m do
    local v = req[k]
    for q = max(0, k - W), min(m, k + W) do
      local d = q - k
      local c = req[q] - a * d * d
      if c > v then v = c end
    end
    dil[k] = v
  end
  for k = 0, m do
    local v = dil[k]
    for q = max(0, k - W), min(m, k + W) do
      local d = q - k
      local c = dil[q] + a * d * d
      if c < v then v = c end
    end
    out[k] = v
  end
  local sw = max(1, floor(3 / ds + 0.5))
  for _ = 1, 3 do
    local nxt = {}
    for k = 0, m do
      local sum, wsum = 0, 0
      for q = max(0, k - sw), min(m, k + sw) do
        local w = sw + 1 - math.abs(q - k)
        sum, wsum = sum + out[q] * w, wsum + w
      end
      nxt[k] = max(req[k], sum / wsum)
    end
    out = nxt
  end

  -- 4. lift per sample; ends joined to a turnout keep their height
  local lift, maxLift = {}, 0
  for k = 0, m do
    local v = max(0, out[k] - line[k])
    local s = k * ds
    if fixStart then v = v * min(1, s / M.END_BLEND) end
    if fixEnd then v = v * min(1, (L - s) / M.END_BLEND) end
    lift[k] = v
    if v > maxLift then maxLift = v end
  end

  -- 5. apply to the spline points
  for i = 1, n do
    local f = cum[i] / ds
    local k0 = min(m - 1, floor(f))
    local t = f - k0
    local v = lift[k0] + (lift[k0 + 1] - lift[k0]) * t
    if v > 0 then
      local p = pts[i]
      p.z = p.z + v
    end
  end
  return maxLift
end

return M

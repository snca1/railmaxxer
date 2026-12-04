-- Railmaxxer: track geometry helpers.
-- A "path" is the railroad centreline resampled from the spline's divPoints, with arc length, smooth tangents and the
-- (cant / superelevation) up vectors interpolated from the node normals. Every placement (live ties, baked panels)
-- reads frames from the same path, so the preview and the bake always agree.

local M = {}

local sqrt, floor, min, max, abs, atan2, cos, sin, rad = math.sqrt, math.floor, math.min, math.max, math.abs, math.atan2, math.cos, math.sin, math.rad
local globalUp = vec3(0, 0, 1)

-- Build a path from a list of points and up vectors (consecutive duplicates are dropped).
function M.buildPathFromPoints(dp, nm)
  local pts, ups, cum, tans = {}, {}, {}, {}
  local last
  for i = 1, #dp do
    local p = dp[i]
    if not last or p:squaredDistance(last) > 1e-8 then
      pts[#pts + 1] = vec3(p)
      local u = nm and nm[i]
      ups[#ups + 1] = (u and u:squaredLength() > 1e-8) and vec3(u):normalized() or vec3(globalUp)
      last = p
    end
  end
  local n = #pts
  if n < 2 then return nil end
  cum[1] = 0
  for i = 2, n do cum[i] = cum[i - 1] + pts[i]:distance(pts[i - 1]) end
  for i = 1, n do
    local a, b = pts[max(1, i - 1)], pts[min(n, i + 1)]
    local t = b - a
    if t:squaredLength() < 1e-12 then t = vec3(0, 1, 0) end
    tans[i] = t:normalized()
  end
  return { pts = pts, ups = ups, tans = tans, cum = cum, n = n, length = cum[n] }
end

-- Build a path from a spline whose derived geometry (divPoints / normals) is up to date.
function M.buildPath(spline)
  return M.buildPathFromPoints(spline.divPoints or {}, spline.normals or {})
end

-- Closest point of the path to p, in plan view. Returns s, signed lateral offset (+ = right of travel), plan distance.
function M.project(path, p)
  local best, bs, bl = math.huge, 0, 0
  local pts, cum = path.pts, path.cum
  for i = 1, path.n - 1 do
    local a, b = pts[i], pts[i + 1]
    local ex, ey = b.x - a.x, b.y - a.y
    local L2 = ex * ex + ey * ey
    local t = 0
    if L2 > 1e-12 then t = min(1, max(0, ((p.x - a.x) * ex + (p.y - a.y) * ey) / L2)) end
    local qx, qy = a.x + ex * t, a.y + ey * t
    local d2 = (p.x - qx) ^ 2 + (p.y - qy) ^ 2
    if d2 < best then
      best = d2
      bs = cum[i] + (cum[i + 1] - cum[i]) * t
      local L = sqrt(L2)
      -- right of travel = (ey, -ex)
      bl = L > 1e-9 and ((p.x - qx) * ey - (p.y - qy) * ex) / L or 0
      if abs(bl) < 1e-9 then bl = 0 end
      bl = (bl >= 0 and 1 or -1) * sqrt(d2)
    end
  end
  return bs, bl, sqrt(best)
end

-- Plan-view intersection of the line o + t*a (a = unit 2D axis) with the path, |t| <= tmax.
-- Returns t, s on the path, and the path's unit tangent there (or nil). The hit nearest t = 0 wins.
function M.lineHit(path, o, a, tmax, sLo, sHi)
  local pts, cum = path.pts, path.cum
  local bestT, bestS, bi
  local reach = tmax + 2
  for i = 1, path.n - 1 do
    if (not sLo or cum[i + 1] >= sLo) and (not sHi or cum[i] <= sHi) then
      local p, q = pts[i], pts[i + 1]
      local mx, my = (p.x + q.x) * 0.5 - o.x, (p.y + q.y) * 0.5 - o.y
      local half = (cum[i + 1] - cum[i]) * 0.5
      if mx * mx + my * my < (reach + half) ^ 2 then
        local ex, ey = q.x - p.x, q.y - p.y
        local den = a.x * ey - a.y * ex
        if abs(den) > 1e-9 then
          local wx, wy = p.x - o.x, p.y - o.y
          local t = (wx * ey - wy * ex) / den
          local u = (wx * a.y - wy * a.x) / den
          if u >= 0 and u <= 1 and abs(t) <= tmax and (not bestT or abs(t) < abs(bestT)) then
            bestT, bestS, bi = t, cum[i] + (cum[i + 1] - cum[i]) * u, i
          end
        end
      end
    end
  end
  if not bestT then return nil end
  local p, q = pts[bi], pts[bi + 1]
  local tx, ty = q.x - p.x, q.y - p.y
  local l = sqrt(tx * tx + ty * ty)
  return bestT, bestS, vec3(tx / l, ty / l, 0)
end

local function findSeg(path, s)
  local cum, n = path.cum, path.n
  if s <= 0 then return 1, 0 end
  if s >= cum[n] then return n - 1, 1 end
  local lo, hi = 1, n
  while hi - lo > 1 do
    local mid = floor((lo + hi) * 0.5)
    if cum[mid] <= s then lo = mid else hi = mid end
  end
  local L = cum[lo + 1] - cum[lo]
  return lo, (L > 1e-9) and (s - cum[lo]) / L or 0
end

-- Frame at arc length s: position P, unit tangent T (forward), unit up U (perpendicular to T), right R = T x U.
-- Writes into the given vec3s (allocated if nil) and returns them.
function M.frameAt(path, s, P, T, U, R)
  P, T, U, R = P or vec3(), T or vec3(), U or vec3(), R or vec3()
  local i, t = findSeg(path, s)
  local a, b = path.pts[i], path.pts[i + 1]
  P:set(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)
  local ta, tb = path.tans[i], path.tans[i + 1]
  T:set(ta.x + (tb.x - ta.x) * t, ta.y + (tb.y - ta.y) * t, ta.z + (tb.z - ta.z) * t)
  T:normalize()
  local ua, ub = path.ups[i], path.ups[i + 1]
  U:set(ua.x + (ub.x - ua.x) * t, ua.y + (ub.y - ua.y) * t, ua.z + (ub.z - ua.z) * t)
  local d = U:dot(T)
  U:set(U.x - T.x * d, U.y - T.y * d, U.z - T.z * d)
  if U:squaredLength() < 1e-10 then U:set(globalUp) end
  U:normalize()
  R:setCross(T, U)
  R:normalize()
  return P, T, U, R
end

-- Small deterministic RNG (so a seed always gives the same tie layout in the preview and in the bake).
function M.rng(seed)
  local state = (floor(seed or 0) * 1103515245 + 12345) % 2147483648
  if state == 0 then state = 1 end
  return function()
    state = (state * 48271) % 2147483647
    return state / 2147483647
  end
end

-- Tie stations along the path: { s, dx (lateral, m), yaw (rad), shade (0.75..1), uoff (0..1) }, skipped ties removed.
function M.tieStations(spline, path)
  local out = {}
  if not path then return out end
  local sp = max(0.2, spline.tieSpacing or 0.4953)
  local rnd = M.rng((spline.seed or 0) + 7)
  local jPos, jLat, jYaw = spline.tieJitterSpacing or 0, spline.tieJitterLateral or 0, rad(spline.tieJitterYaw or 0)
  local skip = (spline.tieMissingPct or 0) * 0.01
  local L = path.length
  local s = sp * 0.5
  while s <= L - sp * 0.25 do
    local r1, r2, r3, r4, r5, r6 = rnd(), rnd(), rnd(), rnd(), rnd(), rnd()
    if r6 >= skip then
      out[#out + 1] = {
        s = min(L, max(0, s + (r1 * 2 - 1) * jPos)),
        dx = (r2 * 2 - 1) * jLat,
        yaw = (r3 * 2 - 1) * jYaw,
        shade = 1.0 - r4 * (spline.tieShadeVar or 0.25),
        uoff = r5,
      }
    end
    s = s + sp
  end
  return out
end

-- Panel layout: list of { s0, s1 }. 'even' = every panel the same length (close to the nominal rail length);
-- 'exact' = full-length panels plus one shorter closing panel.
function M.panels(spline, path)
  local out = {}
  if not path then return out end
  local L, P = path.length, max(1.0, spline.panelLength or 11.8872)
  if spline.panelFit == 'exact' then
    local s = 0
    while s < L - 1e-3 do
      out[#out + 1] = { s0 = s, s1 = min(L, s + P) }
      s = s + P
    end
  else
    local n = max(1, floor(L / P + 0.5))
    local pl = L / n
    for i = 1, n do out[#out + 1] = { s0 = (i - 1) * pl, s1 = i * pl } end
  end
  return out
end

-- Curvature / grade statistics: minimum radius (m), US degree of curve (arc definition), maximum grade (%).
function M.stats(path)
  if not path or path.length < 1 then return nil end
  local L = path.length
  local step, half = 5.0, 10.0
  local minR, maxGrade = math.huge, 0
  local Pa, Pb, Pc = vec3(), vec3(), vec3()
  local tmp1, tmp2, tmp3 = vec3(), vec3(), vec3()
  local s = 0
  while s <= L do
    local sa, sc = max(0, s - half), min(L, s + half)
    if sc - sa > 1 then
      M.frameAt(path, sa, Pa, tmp1, tmp2, tmp3)
      M.frameAt(path, s, Pb, tmp1, tmp2, tmp3)
      M.frameAt(path, sc, Pc, tmp1, tmp2, tmp3)
      -- plan-view circumradius
      local ax, ay, bx, by, cx, cy = Pa.x, Pa.y, Pb.x, Pb.y, Pc.x, Pc.y
      local ab = sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
      local bc = sqrt((cx - bx) ^ 2 + (cy - by) ^ 2)
      local ca = sqrt((ax - cx) ^ 2 + (ay - cy) ^ 2)
      local cross = abs((bx - ax) * (cy - ay) - (by - ay) * (cx - ax))
      if cross > 1e-6 then
        local R = ab * bc * ca / (2 * cross)
        if R < minR then minR = R end
      end
      local hd = ca
      if hd > 1 then
        local g = abs(Pc.z - Pa.z) / hd * 100
        if g > maxGrade then maxGrade = g end
      end
    end
    s = s + step
  end
  local degCurve = (minR < math.huge) and (5729.578 / (minR / 0.3048)) or 0
  return { minRadius = minR, degCurve = degCurve, maxGrade = maxGrade }
end

return M

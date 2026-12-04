-- Railmaxxer: railroad (spline) manager. Holds the railroads, keeps their derived geometry and live tie preview up to
-- date, handles undo/redo snapshots and saves/loads the railroads with the level.

local M = {}

local buffer = require('string.buffer')
local geom = require('editor/toolUtilities/geom')
local util = require('editor/toolUtilities/util')
local track = require('editor/railroadTool/track')
local baker = require('editor/railroadTool/baker')
local junction = require('editor/railroadTool/junction')
local crossing = require('editor/railroadTool/crossing')
local ground = require('editor/railroadTool/ground')

local min, max, floor, abs = math.min, math.max, math.floor, math.abs
local JKEYS = { 'jStart', 'jEnd' }

M.toolPrefix = 'Railroad'
M.editModeKey = 'railroadToolEditMode'
M.maxPreviewTies = 6000
M.defaultWidth = 4.0

local IN, FT = 0.0254, 0.3048

-- Presets (tie spacing is centre to centre)
M.presets = {
  { key = 'mainline', name = 'US mainline (19.5" ties)', tieSpacing = 19.5 * IN, panelLength = 39 * FT,
    tieJitterSpacing = 0.5 * IN, tieJitterLateral = 0.75 * IN, tieJitterYaw = 0.5, tieMissingPct = 0, tieShadeVar = 0.25 },
  { key = 'branch', name = 'US branch line (21" ties)', tieSpacing = 21 * IN, panelLength = 39 * FT,
    tieJitterSpacing = 1.0 * IN, tieJitterLateral = 1.25 * IN, tieJitterYaw = 1.0, tieMissingPct = 0, tieShadeVar = 0.35 },
  { key = 'industrial', name = 'US industrial / yard (24" ties)', tieSpacing = 24 * IN, panelLength = 39 * FT,
    tieJitterSpacing = 2.0 * IN, tieJitterLateral = 2.0 * IN, tieJitterYaw = 2.0, tieMissingPct = 0, tieShadeVar = 0.45 },
  { key = 'abandoned', name = 'Abandoned / neglected', tieSpacing = 22 * IN, panelLength = 39 * FT,
    tieJitterSpacing = 3.0 * IN, tieJitterLateral = 3.0 * IN, tieJitterYaw = 4.0, tieMissingPct = 6, tieShadeVar = 0.55 },
}

local railroads = {}   -- list of railroad splines
local idMap = {}       -- id -> index
local runtime = {}     -- id -> { path, stations, panels, stats, ties = {TSStatic...}, railPts }
local loadedLevel = nil

------------------------------------------------------------------------------------------------------------------------
function M.getRailroads() return railroads end
function M.getSplineMap() return idMap end
function M.getRuntime(id) return runtime[id] end
local function recomputeMap() util.computeIdToIdxMap(railroads, idMap) end
M.recomputeMap = recomputeMap
function M.find(id) local i = idMap[id]; return i and railroads[i] or nil end

local function applyPreset(r, key)
  for _, p in ipairs(M.presets) do
    if p.key == key then
      for k, v in pairs(p) do if k ~= 'key' and k ~= 'name' then r[k] = v end end
      r.preset = key
      return
    end
  end
end
M.applyPreset = applyPreset

local function uniqueName()
  local i = #railroads + 1
  while true do
    local nm = 'Railroad ' .. i
    local taken = false
    for _, r in ipairs(railroads) do if r.name == nm then taken = true break end end
    if not taken then return nm end
    i = i + 1
  end
end

local function newRailroad(name)
  local r = {
    name = name or uniqueName(),
    id = Engine.generateUUID(),
    isDirty = true, isLoop = false, isLink = false,
    nodes = {}, widths = {}, nmls = {},
    divPoints = {}, divWidths = {}, tangents = {}, binormals = {}, normals = {}, discMap = {},
    isEnabled = true,              -- false while baked (locked)
    isBaked = false, bakeNo = 0, groupName = nil,
    isConformToTerrain = false,
    keepOnGround = true,           -- lift the track over terrain and objects so ties are at most half buried
    roadLength = 0,
    trackHeight = 0.03,            -- tie top above the spline (tie mostly buried in the ground / ballast)
    panelFit = 'even',
    tieMode = 'forest',            -- 'forest' (instanced forest items), 'static' (TSStatic each) or 'merged' (in the panels)
    railCollision = true, tieCollision = true,
    ballast = true,                -- gravel bed under the ties (baked), with collision level with the rail base
    seed = 0,
    terraWidth = 6.0, -- roadbed width used by Terraform
  }
  applyPreset(r, 'mainline')
  return r
end

function M.addRailroad(name)
  baker.ensureLevelAssets()
  local r = newRailroad(name)
  railroads[#railroads + 1] = r
  recomputeMap()
  return r, #railroads
end

------------------------------------------------------------------------------------------------------------------------
-- Live preview (ties as transient TSStatics, rails drawn as lines)
------------------------------------------------------------------------------------------------------------------------
local function previewFolder(r)
  local rt = runtime[r.id]
  if rt and rt.folderId then
    local f = scenetree.findObjectById(rt.folderId)
    if f then return f end
  end
  local f = createObject('SimGroup')
  f:registerObject(Sim.getUniqueName('RailroadPreview_' .. r.name:gsub('[^%w]', '_')))
  f.canSave = false
  scenetree.MissionGroup:addObject(f)
  runtime[r.id] = runtime[r.id] or {}
  runtime[r.id].folderId = f:getId()
  return f
end

local function clearPreview(r)
  local rt = runtime[r.id]
  if not rt then return end
  if rt.ties then
    for _, o in ipairs(rt.ties) do if o and simObjectExists(o) then o:delete() end end
    rt.ties = nil
  end
  if rt.extraPools then
    for _, pool in pairs(rt.extraPools) do
      for _, o in ipairs(pool) do if o and simObjectExists(o) then o:delete() end end
    end
    rt.extraPools = nil
  end
  rt.tieLast = nil
  if rt.folderId then
    local f = scenetree.findObjectById(rt.folderId)
    if f then f:delete() end
    rt.folderId = nil
  end
end
M.clearPreview = clearPreview

local function updatePreviewTies(r, rt)
  rt.ties = rt.ties or {}
  local pool = rt.ties
  for i = #pool, 1, -1 do
    if not (pool[i] and simObjectExists(pool[i])) then table.remove(pool, i); rt.tieLast = nil end
  end
  local st = rt.stations or {}
  local n = min(#st, M.maxPreviewTies)
  rt.previewCapped = #st > n
  local shape = baker.tieShapePath()
  if #pool < n then
    local folder = previewFolder(r)
    for i = #pool + 1, n do
      pool[i] = baker.makeStatic(folder, 'RailroadTie_' .. i, shape, vec3(0, 0, 0), nil, false, false, r.id)
    end
  end
  for i = #pool, n + 1, -1 do pool[i]:delete(); pool[i] = nil end
  local P, T, U, R = vec3(), vec3(), vec3(), vec3()
  local h = r.trackHeight or 0
  -- only move the objects whose transform changed (a junction edit re-lays every tie of the cluster)
  rt.tieLast = rt.tieLast or {}
  local last = rt.tieLast
  for i = n + 1, #last do last[i] = nil end
  for i = 1, n do
    local s = st[i]
    local q
    q, P, R, U = baker.tieRotation(rt.path, s, P, T, U, R)
    local x = P.x + R.x * s.dx + U.x * h
    local y = P.y + R.y * s.dx + U.y * h
    local z = P.z + R.z * s.dx + U.z * h
    local l = last[i]
    if not l or abs(l[1] - x) > 1e-4 or abs(l[2] - y) > 1e-4 or abs(l[3] - z) > 1e-4 or abs(l[4] - q.x) > 1e-5
      or abs(l[5] - q.y) > 1e-5 or abs(l[6] - q.z) > 1e-5 or abs(l[7] - q.w) > 1e-5 then
      pool[i]:setPosRot(x, y, z, q.x, q.y, q.z, q.w)
      last[i] = { x, y, z, q.x, q.y, q.z, q.w }
    end
  end
  -- long switch ties and tie plates (one pool of objects per shape)
  local extras = junction.longTiePlacements(r, rt)
  rt.extraPools = rt.extraPools or {}
  local want = {}
  for _, e in ipairs(extras) do want[e.key] = (want[e.key] or 0) + 1 end
  for key, pool2 in pairs(rt.extraPools) do
    local w = want[key] or 0
    for i = #pool2, w + 1, -1 do if simObjectExists(pool2[i]) then pool2[i]:delete() end; pool2[i] = nil end
  end
  local used = {}
  for _, e in ipairs(extras) do
    local pool2 = rt.extraPools[e.key] or {}
    rt.extraPools[e.key] = pool2
    local i = (used[e.key] or 0) + 1
    used[e.key] = i
    if not pool2[i] or not simObjectExists(pool2[i]) then
      pool2[i] = baker.makeStatic(previewFolder(r), 'RailroadSwitchTie', baker.ensureShape(e.key), vec3(0, 0, 0), nil, false, false, r.id)
    end
    local q = quatFromDir(e.Y, e.Z)
    pool2[i]:setPosRot(e.pos.x, e.pos.y, e.pos.z, q.x, q.y, q.z, q.w)
  end
end

-- Rail head lines for the preview: one polyline per rail piece (every 1 m, 0.25 m around junctions).
local function updateRailLines(r, rt)
  local path = rt.path
  local lines, guards = {}, {}
  if path then
    local h = (r.trackHeight or 0) + 0.019 + 0.1857
    local G = junction.G
    local mods = rt.mods
    local L = path.length
    local P, T, U, R = vec3(), vec3(), vec3(), vec3()
    local function line(a, b, latFn, stepFine)
      local pts = {}
      local function addAt(s)
        track.frameAt(path, s, P, T, U, R)
        pts[#pts + 1] = P + R * latFn(s) + U * h
      end
      local s = a
      while s < b do
        addAt(s)
        local step = 1.0
        if stepFine or junction.affects(mods, s - 1, s + 1) then step = 0.25 end
        s = s + step
      end
      addAt(b)
      lines[#lines + 1] = pts
    end
    for side = -1, 1, 2 do
      for _, iv in ipairs(junction.baseIntervals(mods, side, 0, L)) do
        line(iv[1], iv[2], function(s) return side * G + junction.railShift(mods, side, s) end)
      end
    end
    for _, p in ipairs(mods and mods.pieces or {}) do
      line(max(0, p.s0), min(L, p.s1), function(s) return p.side * G + p.fn(s) end, true)
    end
    for _, g in ipairs(mods and mods.guards or {}) do
      local a = track.frameAt(path, max(0, g.s0))
      local _, _, Ua, Ra = track.frameAt(path, max(0, g.s0))
      local b, _, Ub, Rb = track.frameAt(path, min(L, g.s1))
      guards[#guards + 1] = { a + Ra * g.lat + Ua * h, b + Rb * g.lat + Ub * h }
    end
  end
  rt.railLines, rt.guardLines = lines, guards
  -- road crossings
  local cl = {}
  if path then
    for _, c in ipairs(r.crossings or {}) do
      local sc = crossing.stationOf(path, c)
      if sc then crossing.previewLines(r, path, c, sc, cl) end
    end
  end
  rt.crossLines = cl
end

local function refreshPreview(r, rt)
  if r.isEnabled and rt.path then
    updatePreviewTies(r, rt)
    updateRailLines(r, rt)
  else
    clearPreview(r)
    rt.railLines, rt.guardLines, rt.crossLines = {}, {}, {}
  end
end

------------------------------------------------------------------------------------------------------------------------
-- Junction helpers
------------------------------------------------------------------------------------------------------------------------
function M.parentOf(r, key)
  local j = r[key]
  return j and M.find(j.parentId) or nil
end

-- Every railroad joined to r through junctions (r included).
function M.cluster(r)
  local out, seen, queue = {}, { [r.id] = true }, { r }
  while #queue > 0 do
    local c = table.remove(queue)
    out[#out + 1] = c
    for _, key in ipairs(JKEYS) do
      local p = M.parentOf(c, key)
      if p and not seen[p.id] then seen[p.id] = true; queue[#queue + 1] = p end
    end
    for _, b in ipairs(railroads) do
      if not seen[b.id] then
        for _, key in ipairs(JKEYS) do
          if b[key] and b[key].parentId == c.id then seen[b.id] = true; queue[#queue + 1] = b; break end
        end
      end
    end
  end
  return out
end

-- True if `a` is (transitively) a parent of `r`.
function M.isAncestor(a, r, depth)
  depth = depth or 0
  if depth > 30 then return true end
  for _, key in ipairs(JKEYS) do
    local p = M.parentOf(r, key)
    if p and (p == a or M.isAncestor(a, p, depth + 1)) then return true end
  end
  return false
end

-- Junctions touching r: { branch, key, j, parent } for r's own ends and for branches leaving r.
function M.junctionsOf(r)
  local out = {}
  for _, key in ipairs(JKEYS) do
    if r[key] then out[#out + 1] = { branch = r, key = key, j = r[key], parent = M.find(r[key].parentId) } end
  end
  for _, b in ipairs(railroads) do
    if b ~= r then
      for _, key in ipairs(JKEYS) do
        if b[key] and b[key].parentId == r.id then out[#out + 1] = { branch = b, key = key, j = b[key], parent = r } end
      end
    end
  end
  return out
end

------------------------------------------------------------------------------------------------------------------------
-- Geometry
------------------------------------------------------------------------------------------------------------------------
local function hermite(r, i0, i1, P0, m0, P1, m1)
  local n = i1 - i0
  if n < 1 then return end
  for k = 0, n do
    local t = k / n
    local t2, t3 = t * t, t * t * t
    local a, b, c, d = 2 * t3 - 3 * t2 + 1, t3 - 2 * t2 + t, -2 * t3 + 3 * t2, t3 - t2
    local p = r.divPoints[i0 + k]
    p:set(P0.x * a + m0.x * b + P1.x * c + m1.x * d, P0.y * a + m0.y * b + P1.y * c + m1.y * d, P0.z * a + m0.z * b + P1.z * c + m1.z * d)
    if r.isConformToTerrain then util.vertRaycast(p) end
  end
end

local function natTan(r, i)
  local dp = r.divPoints
  local a, b = dp[max(1, i - 1)], dp[min(#dp, i + 1)]
  local t = b - a
  if t:squaredLength() < 1e-12 then return vec3(0, 1, 0) end
  return t:normalized()
end

-- Bend the spline's end segment(s) so the branch leaves the turnout lead with the lead's tangent.
local function blendEnds(r, leads)
  local dm, n = r.discMap, #r.nodes
  local both = n == 2 and leads.jStart and leads.jEnd
  if leads.jStart and dm[1] and dm[2] then
    local i0, i1 = dm[1], dm[2]
    local P0, P1 = vec3(r.divPoints[i0]), vec3(r.divPoints[i1])
    local Lc = P0:distance(P1)
    local m1 = both and (-leads.jEnd.tan * Lc) or (natTan(r, i1) * Lc)
    hermite(r, i0, i1, P0, leads.jStart.tan * Lc, P1, m1)
  end
  if leads.jEnd and not both and dm[n - 1] and dm[n] then
    local i0, i1 = dm[n - 1], dm[n]
    local P0, P1 = vec3(r.divPoints[i0]), vec3(r.divPoints[i1])
    local Lc = P0:distance(P1)
    hermite(r, i0, i1, P0, natTan(r, i0) * Lc, P1, -leads.jEnd.tan * Lc)
  end
end

-- Builds the spline geometry and track path of one railroad (parents must already be built).
local function buildGeometry(r)
  local rt = runtime[r.id] or {}
  runtime[r.id] = rt
  rt.lead = {}
  if #r.nodes < 2 then
    table.clear(r.divPoints); table.clear(r.divWidths); table.clear(r.normals); table.clear(r.binormals); table.clear(r.tangents)
    rt.path, rt.stations, rt.panels, rt.stats = nil, {}, {}, nil
    r.roadLength = 0
    return
  end
  -- turnout leads; the branch's end node is pinned to the end of its lead
  local leads = {}
  for _, key in ipairs(JKEYS) do
    local j = r[key]
    local pinKey = key == 'jStart' and 'pinStart' or 'pinEnd'
    local p = j and M.find(j.parentId)
    local prt = p and runtime[p.id]
    if p and p ~= r and prt and prt.path then
      local node = r.nodes[key == 'jStart' and 1 or #r.nodes]
      local last = rt[pinKey]
      if last and node:squaredDistance(last) > 0.0025 and r.isEnabled then
        -- the user dragged the pinned node: slide the turnout along the parent, or let go when dragged far away
        local sQ, lat = track.project(prt.path, node)
        if abs(lat) > 15 then
          r[key], j = nil, nil
          p.isDirty = true -- its switch ties go back to normal ties
        else
          j.s = sQ - j.dir * junction.turnout(j.number).xEnd
        end
      end
      if j then
        local pts, ups, tan, geo = junction.leadWorld(j, prt.path, (p.trackHeight or 0) - (r.trackHeight or 0))
        if pts then
          node:set(pts[#pts])
          rt[pinKey] = vec3(node)
          leads[key] = { pts = pts, ups = ups, tan = tan, geo = geo }
        end
      end
    end
    if not leads[key] then rt[pinKey] = nil end
  end
  if r.isConformToTerrain then
    geom.catmullRomConformToTerrain(r, 8, nil)
  else
    geom.catmullRomFree(r, 8, nil, 0.75)
  end
  if leads.jStart or leads.jEnd then blendEnds(r, leads) end
  rt.lift = 0
  if r.keepOnGround ~= false then
    local ok, lift = pcall(ground.liftProfile, r.divPoints, r.trackHeight or 0, leads.jStart ~= nil, leads.jEnd ~= nil)
    if ok then rt.lift = lift else log('E', 'railmaxxer', 'keep on ground: ' .. tostring(lift)) end
  end
  local dp, nm = {}, {}
  if leads.jStart then
    for i, p in ipairs(leads.jStart.pts) do dp[#dp + 1] = p; nm[#nm + 1] = leads.jStart.ups[i] end
  end
  for i, p in ipairs(r.divPoints) do dp[#dp + 1] = p; nm[#nm + 1] = r.normals[i] end
  if leads.jEnd then
    local l = leads.jEnd
    for i = #l.pts, 1, -1 do dp[#dp + 1] = l.pts[i]; nm[#nm + 1] = l.ups[i] end
  end
  rt.path = track.buildPathFromPoints(dp, nm)
  rt.lead = leads
  rt.panels = track.panels(r, rt.path)
  rt.stats = track.stats(rt.path)
  r.roadLength = rt.path and rt.path.length or 0
end

-- Lay out the ties of a cluster (switch ties at junctions) and refresh the previews.
local function layoutCluster(r)
  local members = {}
  for _, c in ipairs(M.cluster(r)) do
    runtime[c.id] = runtime[c.id] or {}
    members[#members + 1] = { r = c, rt = runtime[c.id] }
  end
  junction.layout(members)
  for _, m in ipairs(members) do refreshPreview(m.r, m.rt) end
  return members
end

local function rebuild(r)
  buildGeometry(r)
  layoutCluster(r)
end
M.rebuild = rebuild

function M.updateDirty()
  local any = false
  for _, r in ipairs(railroads) do if r.isDirty then any = true break end end
  if not any then return end
  -- a dirty parent makes its branches dirty (their leads follow it)
  local changed = true
  while changed do
    changed = false
    for _, r in ipairs(railroads) do
      if not r.isDirty then
        for _, key in ipairs(JKEYS) do
          local p = M.parentOf(r, key)
          if p and p.isDirty then r.isDirty = true; changed = true end
        end
      end
    end
  end
  local built, rebuilt = {}, {}
  local function build(r, depth)
    if built[r.id] or depth > 30 then return end
    built[r.id] = true
    for _, key in ipairs(JKEYS) do
      local p = M.parentOf(r, key)
      if p and p.isDirty then build(p, depth + 1) end
    end
    r.isDirty = false
    buildGeometry(r)
    rebuilt[#rebuilt + 1] = r
  end
  for _, r in ipairs(railroads) do if r.isDirty then build(r, 0) end end
  local done = {}
  for _, r in ipairs(rebuilt) do
    if not done[r.id] then
      for _, m in ipairs(layoutCluster(r)) do done[m.r.id] = true end
    end
  end
end

-- Debug-draw the rail heads of every railroad being edited, plus junction markers.
local colSel, colDull, colJoint = ColorF(0.85, 0.85, 0.9, 1), ColorF(0.55, 0.45, 0.35, 0.8), ColorF(1, 0.6, 0.1, 1)
local colJunc, colGuard = ColorF(1, 0.85, 0.1, 1), ColorF(0.6, 0.8, 1, 1)
local colCross = ColorF(1, 1, 1, 0.9)
function M.drawRails(selIdx)
  for i, r in ipairs(railroads) do
    local rt = runtime[r.id]
    if r.isEnabled and rt and rt.railLines then
      local c = (i == selIdx) and colSel or colDull
      for _, ln in ipairs(rt.railLines) do
        for j = 1, #ln - 1 do debugDrawer:drawLine(ln[j], ln[j + 1], c) end
      end
      for _, g in ipairs(rt.guardLines or {}) do debugDrawer:drawLine(g[1], g[2], colGuard) end
      for _, g in ipairs(rt.crossLines or {}) do debugDrawer:drawLine(g[1], g[2], colCross) end
      if i == selIdx and rt.path and rt.panels then
        local P, T, U, Rr = vec3(), vec3(), vec3(), vec3()
        local h = (r.trackHeight or 0) + 0.21
        for _, pn in ipairs(rt.panels) do
          track.frameAt(rt.path, pn.s1, P, T, U, Rr)
          debugDrawer:drawLine(P - Rr * 1.0 + U * h, P + Rr * 1.0 + U * h, colJoint)
        end
      end
      -- junction markers: point of switch and frog
      for key, l in pairs(rt.lead or {}) do
        local h = vec3(0, 0, (r.trackHeight or 0) + 0.3)
        debugDrawer:drawSphere(l.pts[1] + h, 0.35, colJunc)
        local gp = l.geo
        local fi = max(1, min(#l.pts, floor(gp.uFrog / 0.5) + 1))
        debugDrawer:drawSphere(l.pts[fi] + h, 0.2, colJunc)
      end
    end
  end
end

-- Draw a turnout lead (ghost) given as world points.
function M.drawGhost(pts, col)
  col = col or colJunc
  local h = vec3(0, 0, 0.25)
  for i = 1, #pts - 1 do debugDrawer:drawLine(pts[i] + h, pts[i + 1] + h, col) end
  if pts[1] then debugDrawer:drawSphere(pts[1] + h, 0.35, col) end
end

------------------------------------------------------------------------------------------------------------------------
-- Copies / undo
------------------------------------------------------------------------------------------------------------------------
local derived = { 'divPoints', 'divWidths', 'tangents', 'binormals', 'normals', 'discMap' }

function M.deepCopy(r)
  local saved = {}
  for _, k in ipairs(derived) do saved[k] = r[k]; r[k] = {} end
  local ft = r.forestTies; r.forestTies = nil   -- bake bookkeeping, not part of undo snapshots
  local copy = buffer.decode(buffer.encode(r))
  for _, k in ipairs(derived) do r[k] = saved[k] end
  r.forestTies = ft
  return copy
end

function M.deepCopyState()
  local out = {}
  for i = 1, #railroads do out[i] = M.deepCopy(railroads[i]) end
  return out
end

local bakeFields = { isEnabled = true, isBaked = true, bakeNo = true, groupName = true, forestTies = true }

local function applySnapshot(r, data)
  for k, v in pairs(data) do
    if not bakeFields[k] and k ~= 'id' then r[k] = v end
  end
  for _, k in ipairs(derived) do r[k] = r[k] or {} end
  r.isDirty = true
end

local function singleCore(data)
  if not data then return end
  local r = M.find(data.id)
  if r then
    -- the old and the new junction cluster both need their ties laid out again
    for _, c in ipairs(M.cluster(r)) do c.isDirty = true end
    applySnapshot(r, data)
  end
end
function M.singleUndo(d) singleCore(d.old) end
function M.singleRedo(d) singleCore(d.new) end

local function transCore(list)
  local current = {}
  for _, r in ipairs(railroads) do current[r.id] = r end
  local keep = {}
  local newList = {}
  for i, data in ipairs(list or {}) do
    local cur = current[data.id]
    local r
    if cur then
      r = cur
      applySnapshot(r, data)
      keep[r.id] = true
    else
      r = buffer.decode(buffer.encode(data))
      for _, k in ipairs(derived) do r[k] = {} end
      if r.isBaked and r.groupName and not scenetree.findObject(r.groupName) then r.isBaked = false; r.isEnabled = true end
      r.isDirty = true
    end
    newList[i] = r
  end
  -- railroads that disappear: drop their preview (baked groups stay in the level)
  for id, r in pairs(current) do
    if not keep[id] then clearPreview(r); runtime[id] = nil end
  end
  table.clear(railroads)
  for i, r in ipairs(newList) do railroads[i] = r end
  recomputeMap()
end
function M.transUndo(d) transCore(d.old) end
function M.transRedo(d) transCore(d.new) end

-- Forget junctions whose parent is r (their branches become free-standing).
local function dropJunctionsTo(r)
  for _, b in ipairs(railroads) do
    for _, key in ipairs(JKEYS) do
      if b[key] and b[key].parentId == r.id then b[key] = nil; b.isDirty = true end
    end
  end
end

function M.removeRailroad(idx)
  local r = railroads[idx]
  if not r then return end
  for _, c in ipairs(M.cluster(r)) do c.isDirty = true end
  dropJunctionsTo(r)
  clearPreview(r)
  runtime[r.id] = nil
  table.remove(railroads, idx)
  recomputeMap()
end

function M.joinRailroads(i1, n1, i2, n2)
  local a, b = railroads[i1], railroads[i2]
  if not a or not b then return end
  local nodes, widths, nmls = geom.joinSplineGeometry(a.nodes, a.widths, a.nmls, n1, b.nodes, b.widths, b.nmls, n2)
  if not nodes then return end
  a.nodes, a.widths, a.nmls, a.isLoop, a.isDirty = nodes, widths, nmls, false, true
  -- the joined ends are no longer ends: their junctions go
  a.jStart, a.jEnd = nil, nil
  -- road crossings are anchored in the world, so they carry over as they are
  for _, c in ipairs(b.crossings or {}) do
    a.crossings = a.crossings or {}
    a.crossings[#a.crossings + 1] = c
  end
  M.removeRailroad(i2)
end

------------------------------------------------------------------------------------------------------------------------
-- Tools: drop to terrain, smooth grade, parallel track, reverse
------------------------------------------------------------------------------------------------------------------------
function M.dropToTerrain(r)
  for _, n in ipairs(r.nodes) do util.vertRaycast(n, nil, 0) end
  r.isDirty = true
end

function M.smoothGrade(r, passes)
  local nodes = r.nodes
  local n = #nodes
  if n < 3 then return end
  -- distance-weighted smoothing of node heights, ends fixed
  for _ = 1, passes or 3 do
    local z = {}
    for i = 1, n do z[i] = nodes[i].z end
    for i = 2, n - 1 do
      local d1 = nodes[i]:distance(nodes[i - 1])
      local d2 = nodes[i]:distance(nodes[i + 1])
      local lin = z[i - 1] + (z[i + 1] - z[i - 1]) * d1 / max(1e-3, d1 + d2)
      nodes[i].z = z[i] * 0.5 + lin * 0.5
    end
  end
  r.isDirty = true
end

function M.reverse(r)
  local function rev(t) local o = {}; for i = #t, 1, -1 do o[#o + 1] = t[i] end; return o end
  r.nodes, r.widths, r.nmls = rev(r.nodes), rev(r.widths), rev(r.nmls)
  -- this railroad's own junctions swap ends; turnouts on it keep their place
  r.jStart, r.jEnd = r.jEnd, r.jStart
  local rt = runtime[r.id]
  if rt then rt.pinStart, rt.pinEnd = rt.pinEnd, rt.pinStart end
  local L = rt and rt.path and rt.path.length
  if L then
    for _, b in ipairs(railroads) do
      for _, key in ipairs(JKEYS) do
        local j = b[key]
        if j and j.parentId == r.id then j.s = L - j.s; j.dir = -j.dir; b.isDirty = true end
      end
    end
  end
  r.isDirty = true
end

-- Copy a railroad's settings (not its shape) to another.
local function copySettings(from, to)
  for k, v in pairs(from) do
    if type(v) ~= 'table' and type(v) ~= 'cdata' and not bakeFields[k] and k ~= 'id' and k ~= 'name' and k ~= 'isDirty'
      and k ~= 'roadLength' then
      to[k] = v
    end
  end
  to.seed = (from.seed or 0) + 1
end
M.copySettings = copySettings

-- New railroad offset sideways by `dist` metres (positive = right of the direction of travel).
function M.addParallel(r, dist)
  local rt = runtime[r.id]
  if not rt or not rt.path or #r.nodes < 2 then return nil end
  local p = M.addRailroad(r.name .. (dist > 0 and ' R' or ' L'))
  copySettings(r, p)
  local n = #r.nodes
  for i = 1, n do
    local a, b = r.nodes[max(1, i - 1)], r.nodes[min(n, i + 1)]
    local t = b - a; t.z = 0
    if t:squaredLength() < 1e-8 then t = vec3(0, 1, 0) end
    t:normalize()
    local right = vec3(t.y, -t.x, 0)
    p.nodes[i] = r.nodes[i] + right * dist
    p.widths[i] = r.widths[i]
    p.nmls[i] = vec3(r.nmls[i])
  end
  p.isDirty = true
  return p
end

------------------------------------------------------------------------------------------------------------------------
-- Junctions: placing turnouts and crossovers, connecting railroad ends to other tracks
------------------------------------------------------------------------------------------------------------------------
-- Nearest editable railroad to pos (plan distance <= maxDist), excluding `skip` (a railroad or a set of ids).
function M.nearestTrack(pos, maxDist, skip)
  local best, bd, bs, bl
  for _, r in ipairs(railroads) do
    local rt = runtime[r.id]
    local skipped = skip and (skip == r or (type(skip) == 'table' and skip[r.id]))
    if not skipped and r.isEnabled and rt and rt.path then
      local s, lat, d = track.project(rt.path, pos)
      if d <= (maxDist or 6) and (not bd or d < bd) then best, bd, bs, bl = r, d, s, lat end
    end
  end
  return best, bs, bl, bd
end

-- Turnout under the mouse: on the nearest track, diverging toward the side the mouse is on, opening away from the camera.
function M.pickTurnout(pos, camF, number, flipDir)
  local p, s, lat = M.nearestTrack(pos, 6)
  if not p then return nil end
  local path = runtime[p.id].path
  local _, T = track.frameAt(path, s)
  local dir = (T.x * camF.x + T.y * camF.y) >= 0 and 1 or -1
  if flipDir then dir = -dir end
  local side = (lat >= 0 and 1 or -1) * dir
  local j = { parentId = p.id, s = s, dir = dir, side = side, number = number or junction.DEFAULT_NUMBER, lined = 'main' }
  local pts, ups, tan = junction.leadWorld(j, path, 0)
  if not pts then return nil end
  return { parent = p, j = j, pts = pts, tan = tan }
end

function M.addTurnout(pick, branchLength)
  local p, j = pick.parent, pick.j
  local b = M.addRailroad(p.name .. ' turnout')
  copySettings(p, b)
  local e = pick.pts[#pick.pts]
  local L = branchLength or 40
  b.nodes = { vec3(e), e + pick.tan * L }
  b.widths = { M.defaultWidth, M.defaultWidth }
  b.nmls = { vec3(0, 0, 1), vec3(0, 0, 1) }
  b.jStart = { parentId = p.id, s = j.s, dir = j.dir, side = j.side, number = j.number, lined = 'main' }
  b.isDirty = true
  return b
end

-- Crossover under the mouse: a turnout on the nearest track plus a matching one on the next track on that side.
function M.pickCrossover(pos, camF, number, flipDir)
  local a = M.pickTurnout(pos, camF, number, flipDir)
  if not a then return nil end
  local p, j = a.parent, a.j
  local ppath = runtime[p.id].path
  -- the other track: first one hit sideways from the turnout's frog, on the diverging side
  local geo = junction.turnout(j.number)
  local P, T, U, R = track.frameAt(ppath, j.s + j.dir * geo.xFrog)
  local ax = R * (j.dir * j.side); ax.z = 0; ax:normalize()
  local o = P + ax * 8.5
  local target, tBest
  for _, q in ipairs(railroads) do
    local qrt = runtime[q.id]
    if q ~= p and q.isEnabled and qrt and qrt.path then
      local t = track.lineHit(qrt.path, o, ax, 6.5)
      if t and (not tBest or t < tBest) then target, tBest = q, t end
    end
  end
  if not target then return nil end
  local qpath = runtime[target.id].path
  -- run straight on from A's lead end until the lead of B can take over
  local eA, tan = a.pts[#a.pts], a.tan
  local eB
  for d = 0, 300, 0.5 do
    local x = eA + tan * d
    local _, lat = track.project(qpath, x)
    if abs(lat) <= geo.yEnd then eB = x break end
  end
  if not eB then return nil end
  local jB = junction.fromEnd(qpath, eB, -tan, j)
  if not jB then return nil end
  jB.parentId = target.id
  local ptsB = junction.leadWorld(jB, qpath, 0)
  if not ptsB then return nil end
  return { parent = p, j = j, pts = a.pts, tan = tan, target = target, jB = jB, ptsB = ptsB }
end

function M.addCrossover(pick)
  local p, j = pick.parent, pick.j
  local b = M.addRailroad(p.name .. ' crossover')
  copySettings(p, b)
  local eA, eB = pick.pts[#pick.pts], pick.ptsB[#pick.ptsB]
  b.nodes = { vec3(eA), vec3(eB) }
  b.widths = { M.defaultWidth, M.defaultWidth }
  b.nmls = { vec3(0, 0, 1), vec3(0, 0, 1) }
  b.jStart = { parentId = p.id, s = j.s, dir = j.dir, side = j.side, number = j.number, lined = 'main' }
  local jb = pick.jB
  b.jEnd = { parentId = pick.target.id, s = jb.s, dir = jb.dir, side = jb.side, number = jb.number, lined = 'main' }
  b.isDirty = true
  return b
end

-- Connect one end of railroad b (key 'jStart' / 'jEnd') to the nearest other track with a turnout.
function M.connectEnd(b, key, maxDist, number)
  local n = #b.nodes
  if n < 2 then return nil, 'the railroad needs two nodes' end
  local node = key == 'jStart' and b.nodes[1] or b.nodes[n]
  local nxt = key == 'jStart' and b.nodes[2] or b.nodes[n - 1]
  local skip = { [b.id] = true }
  for _, r in ipairs(railroads) do if M.isAncestor(b, r) then skip[r.id] = true end end
  local p = M.nearestTrack(node, maxDist or 20, skip)
  if not p then return nil, 'no editable track near that end' end
  local leave = nxt - node; leave.z = 0
  if leave:squaredLength() < 1e-6 then return nil, 'end segment too short' end
  leave:normalize()
  local j = junction.fromEnd(runtime[p.id].path, node, leave, { number = number or junction.DEFAULT_NUMBER, lined = 'main' })
  if not j then return nil, 'the track is too short for a turnout there' end
  j.parentId = p.id
  b[key] = j
  local rt = runtime[b.id]
  if rt then rt[key == 'jStart' and 'pinStart' or 'pinEnd'] = nil end
  b.isDirty = true
  return p
end

function M.detach(b, key)
  for _, c in ipairs(M.cluster(b)) do c.isDirty = true end
  b[key] = nil
  local rt = runtime[b.id]
  if rt then rt[key == 'jStart' and 'pinStart' or 'pinEnd'] = nil end
  b.isDirty = true
end

------------------------------------------------------------------------------------------------------------------------
-- Bake / unbake
------------------------------------------------------------------------------------------------------------------------
local function bakedGroup(r)
  if r.groupName then
    local g = scenetree.findObject(r.groupName)
    if g then return g end
  end
  return nil
end
M.bakedGroup = bakedGroup

------------------------------------------------------------------------------------------------------------------------
-- Road crossings
------------------------------------------------------------------------------------------------------------------------
-- Crossing on railroad r at station s; lined up with a DecalRoad that crosses the track there, if there is one.
function M.crossingAt(r, s)
  local rt = runtime[r.id]
  if not rt or not rt.path then return nil end
  local fit = crossing.fitRoad(rt.path, s, 12)
  local P = track.frameAt(rt.path, fit and fit.s or s)
  local c = crossing.new(P)
  if fit then c.width, c.skew, c.road = fit.width, fit.skew, fit.name end
  return c, fit
end

function M.addCrossing(r, s)
  local c, fit = M.crossingAt(r, s)
  if not c then return nil end
  r.crossings = r.crossings or {}
  r.crossings[#r.crossings + 1] = c
  r.isDirty = true
  return c, fit
end

-- Re-fit a crossing to the road under it (keeps it if there is none).
function M.fitCrossing(r, c)
  local rt = runtime[r.id]
  if not rt or not rt.path then return false end
  local s = crossing.stationOf(rt.path, c)
  if not s then return false end
  local fit = crossing.fitRoad(rt.path, s, 25)
  if not fit then return false end
  c.pos = { fit.pos.x, fit.pos.y, fit.pos.z }
  c.width, c.skew, c.road = fit.width, fit.skew, fit.name
  r.isDirty = true
  return true
end

-- Baking adds scene objects slowly on purpose. Every object added makes the renderer rebuild its GPU instance buffer,
-- which in a big level is over 100 MB of video memory; adding one object every frame piled those buffers up faster
-- than the GPU released them and crashed the game on long railroads. So rail panels are merged into one shape per
-- PANELS_PER_OBJECT (fewer objects), all shape files are written first, and objects are added one per frame with
-- SPAWN_GAP frames in between (small objects such as separate ties in batches of SMALL_BATCH).
M.PANELS_PER_OBJECT = 8          -- ~95 m of track per baked shape
M.PANELS_PER_OBJECT_MERGED = 2   -- when ties are merged into the panels (big files)
M.SPAWN_GAP = 10
M.SMALL_BATCH = 40

-- Returns a job table the UI steps a little every frame (stepBake) until it is done, or cancels (cancelBake).
function M.startBake(r)
  if not r or #r.nodes < 2 then return nil, 'needs at least two nodes' end
  local md = baker.getMeshData()
  if not md then return nil, 'mesh data missing (is the Railmaxxer mod installed?)' end
  baker.ensureLevelAssets()
  if r.isDirty then r.isDirty = false; rebuild(r) end
  local rt = runtime[r.id]
  if not rt or not rt.path then return nil, 'no track geometry' end
  local panels = rt.panels
  if #panels > 0 then panels[1].isFirst = true; panels[#panels].isLast = true end
  local dir = baker.bakedDir()
  if not FS:directoryExists(dir) then FS:directoryCreate(dir, true) end
  -- remove the previous bake of this railroad from the scene (its files stay until 'Clean up'), and the editing
  -- preview, so the scene is as light as it can be while the new objects go in
  local old = bakedGroup(r)
  if old then old:delete() end
  baker.removeForestTies(r.forestTies)
  r.forestTies = nil
  clearPreview(r)
  rt.railLines, rt.guardLines, rt.crossLines = {}, {}, {}
  r.isEnabled = false -- not editable while it bakes (cancelBake makes it editable again)
  r.bakeNo = (r.bakeNo or 0) + 1
  local short = r.id:gsub('[^%w]', ''):sub(1, 8)
  -- never write over files of an earlier bake: the game may have them loaded (changing them under it can crash it)
  while FS:fileExists(string.format('%srr_%s_b%d_p0001.dae', dir, short, r.bakeNo))
    or FS:fileExists(string.format('%srr_%s_b%d_x01.dae', dir, short, r.bakeNo)) do
    r.bakeNo = r.bakeNo + 1
  end
  local g = createObject('SimGroup')
  local gname = Sim.getUniqueName('Railroad_' .. r.name:gsub('[^%w]', '_'))
  g:registerObject(gname)
  g.canSave = true
  g:setDynDataFieldbyName('railroadId', 0, r.id)
  scenetree.MissionGroup:addObject(g)
  r.groupName = gname
  -- rail panels grouped into shapes
  local per = baker.tieMode(r) == 'merged' and M.PANELS_PER_OBJECT_MERGED or M.PANELS_PER_OBJECT
  local chunks = {}
  for k, pn in ipairs(panels) do
    if (k - 1) % per == 0 then chunks[#chunks + 1] = {} end
    table.insert(chunks[#chunks], pn)
  end
  local job = { r = r, rt = rt, md = md, panels = panels, chunks = chunks, i = 0, total = #chunks, group = g,
    short = short, dir = dir, tiesDone = false, files = {}, spawn = {}, spawned = 0, wait = 0, small = 0 }
  return job
end

-- Progress of a bake job: fraction and a line of text.
function M.bakeProgress(job)
  if job.i < job.total then
    return 0.6 * job.i / max(1, job.total), string.format('Baking %s: track shapes %d / %d', job.r.name, job.i, job.total)
  end
  local n = #job.spawn
  return 0.6 + 0.4 * job.spawned / max(1, n), string.format('Baking %s: placing objects %d / %d', job.r.name, job.spawned, n)
end

-- Process the job for up to `budgetMs`. Returns true when finished.
function M.stepBake(job, budgetMs)
  local t0 = os.clock()
  local r, rt = job.r, job.rt
  -- 1. track shapes: build and write the files (no scene objects yet)
  while job.i < job.total do
    job.i = job.i + 1
    local shape
    for _, pn in ipairs(job.chunks[job.i]) do
      shape = baker.buildPanel(r, rt.path, pn, rt.stations, job.md, rt.mods, shape)
    end
    local file = string.format('%srr_%s_b%d_p%04d.dae', job.dir, job.short, r.bakeNo, job.i)
    writeFile(file, baker.panelDae(shape))
    job.files[#job.files + 1] = file
    job.spawn[#job.spawn + 1] = { name = 'RailroadPanel_' .. job.i, shape = file, pos = shape.origin, collide = true }
    shape = nil
    if (os.clock() - t0) * 1000 > (budgetMs or 30) then return false end
  end
  -- 2. ties (forest items are planted at once: the forest is one object), extras and road crossings
  if not job.tiesDone then
    job.tiesDone = true
    local mode = baker.tieMode(r)
    local extras = junction.longTiePlacements(r, rt)
    if mode == 'forest' then
      local list, err = baker.plantForestTies(r, rt.path, rt.stations, extras)
      if not list then log('E', 'railmaxxer', 'forest ties: ' .. tostring(err)) end
      r.forestTies = list
    elseif mode == 'static' then
      local shape = baker.tieShapePath()
      local P, T, U, R = vec3(), vec3(), vec3(), vec3()
      local h = r.trackHeight or 0
      for i, st in ipairs(rt.stations) do
        local q
        q, P, R, U = baker.tieRotation(rt.path, st, P, T, U, R)
        local pos = vec3(P.x + R.x * st.dx + U.x * h, P.y + R.y * st.dx + U.y * h, P.z + R.z * st.dx + U.z * h)
        job.spawn[#job.spawn + 1] = { name = 'RailroadTie_' .. i, shape = shape, pos = pos, rot = q,
          collide = baker.tiesCollide(r), small = true }
      end
    end
    if mode ~= 'forest' then
      -- switch ties and plates are separate objects in the other modes
      for i, e in ipairs(extras) do
        local collide = e.key:sub(1, 5) == 'ltie_' and baker.tiesCollide(r)
        job.spawn[#job.spawn + 1] = { name = (collide and 'RailroadSwitchTie_' or 'RailroadTiePlate_') .. i,
          shape = baker.ensureShape(e.key), pos = e.pos, rot = quatFromDir(e.Y, e.Z), collide = collide, small = true }
      end
    end
    return false
  end
  if not job.crossDone then
    job.crossDone = true
    local signShape
    for k, c in ipairs(r.crossings or {}) do
      local sc = crossing.stationOf(rt.path, c)
      if sc then
        local panel = crossing.buildPanels(r, rt.path, c, sc)
        local file = string.format('%srr_%s_b%d_x%02d.dae', job.dir, job.short, r.bakeNo, k)
        writeFile(file, baker.panelDae(panel, 'crossing'))
        job.files[#job.files + 1] = file
        job.spawn[#job.spawn + 1] = { name = 'RailroadCrossing_' .. k, shape = file, pos = panel.origin, collide = true }
        for q, sg in ipairs(crossing.signPlacements(r, rt.path, c, sc)) do
          if not signShape then
            signShape = baker.ensureShape(crossing.SIGN_SHAPE_KEY)
            -- pick up the sign texture if it was only just copied into the level
            local m = scenetree.findObject(crossing.SIGN_MAT)
            if m then m:reload() end
          end
          job.spawn[#job.spawn + 1] = { name = string.format('RailroadCrossbuck_%d_%d', k, q), shape = signShape,
            pos = sg.pos, rot = quatFromDir(sg.Y, sg.Z), collide = true, small = true }
        end
      end
    end
    return false
  end
  -- 3. add the objects to the scene, spaced out over frames
  while job.spawned < #job.spawn do
    if job.wait > 0 then job.wait = job.wait - 1; return false end
    job.spawned = job.spawned + 1
    local e = job.spawn[job.spawned]
    baker.makeStatic(job.group, e.name, e.shape, e.pos, e.rot, e.collide, true, r.id)
    if e.small then
      job.small = job.small + 1
      if job.small >= M.SMALL_BATCH then job.small = 0; job.wait = M.SPAWN_GAP; return false end
    else
      job.small = 0
      job.wait = M.SPAWN_GAP
      return false
    end
  end
  r.isBaked = true
  r.isEnabled = false
  baker.flushLoaded()
  be:reloadCollision()
  M.save()
  if editor.setDirty then editor.setDirty() end
  editor.refreshSceneTreeWindow()
  return true
end

-- Stops a bake part way: removes what it put in the scene and the files it wrote; the railroad is editable again.
function M.cancelBake(job)
  local r = job.r
  if job.group and job.group.delete then job.group:delete() end
  baker.removeForestTies(r.forestTies)
  r.forestTies = nil
  baker.flushLoaded()
  -- files the game has loaded are deleted at the next level load after a restart (deleting them now can crash it)
  baker.deleteFiles(job.files)
  r.groupName = nil
  r.isBaked = false
  r.isEnabled = true
  r.isDirty = true
  be:reloadCollision()
  M.save()
  if editor.setDirty then editor.setDirty() end
  editor.refreshSceneTreeWindow()
end

function M.unbake(r)
  local g = bakedGroup(r)
  if g then g:delete() end
  baker.removeForestTies(r.forestTies)
  r.forestTies = nil
  r.groupName = nil
  r.isBaked = false
  r.isEnabled = true
  r.isDirty = true
  be:reloadCollision()
  M.save()
  if editor.setDirty then editor.setDirty() end
  editor.refreshSceneTreeWindow()
end

function M.deleteRailroad(idx)
  local r = railroads[idx]
  if not r then return end
  local g = bakedGroup(r)
  if g then g:delete() end
  baker.removeForestTies(r.forestTies)
  be:reloadCollision()
  M.removeRailroad(idx)
  M.save()
end

------------------------------------------------------------------------------------------------------------------------
-- Save / load (railroads.json in the level's railmaxxer folder)
------------------------------------------------------------------------------------------------------------------------
local skipSave = { divPoints = true, divWidths = true, tangents = true, binormals = true, normals = true, discMap = true,
  isDirty = true, ribPoints = true, barPoints = true }

local function toPlain(v)
  if type(v) == 'cdata' or (type(v) == 'table' and v.x and v.y and v.z and getmetatable(v)) then
    return { v.x, v.y, v.z }
  end
  if type(v) == 'table' then
    local o = {}
    for k, x in pairs(v) do o[k] = toPlain(x) end
    return o
  end
  return v
end

function M.save()
  if not baker.hasLevel() then return false end
  -- don't leave an empty railroads.json in levels that never had a railroad
  if #railroads == 0 and not FS:fileExists(baker.dataFile()) then return true end
  local list = {}
  for _, r in ipairs(railroads) do
    local o = {}
    for k, v in pairs(r) do if not skipSave[k] then o[k] = toPlain(v) end end
    list[#list + 1] = o
  end
  local dir = baker.assetDir()
  if not FS:directoryExists(dir) then FS:directoryCreate(dir, true) end
  return jsonWriteFile(baker.dataFile(), { version = 1, railroads = list }, true)
end

local function toVec(t) return vec3(t[1] or t.x or 0, t[2] or t.y or 0, t[3] or t.z or 0) end

function M.load()
  local lvl = baker.levelDir()
  loadedLevel = lvl
  for _, r in ipairs(railroads) do clearPreview(r) end
  table.clear(railroads); table.clear(runtime)
  local d = jsonReadFile(baker.dataFile())
  if d and d.railroads then
    for _, o in ipairs(d.railroads) do
      local r = newRailroad(o.name)
      for k, v in pairs(o) do if k ~= 'nodes' and k ~= 'nmls' then r[k] = v end end
      r.nodes, r.nmls = {}, {}
      for i, n in ipairs(o.nodes or {}) do r.nodes[i] = toVec(n) end
      for i, n in ipairs(o.nmls or {}) do r.nmls[i] = toVec(n) end
      r.widths = o.widths or {}
      for i = 1, #r.nodes do r.widths[i] = r.widths[i] or M.defaultWidth; r.nmls[i] = r.nmls[i] or vec3(0, 0, 1) end
      for _, k in ipairs(derived) do r[k] = {} end
      -- a baked railroad whose objects are gone from the scene is editable again
      if r.isBaked and not (r.groupName and scenetree.findObject(r.groupName)) then r.isBaked = false end
      r.isEnabled = not r.isBaked
      r.isDirty = true
      railroads[#railroads + 1] = r
    end
  end
  recomputeMap()
  -- the shapes the scene uses are loaded: remember them, so they are never deleted while the game runs
  pcall(baker.noteSceneShapes)
  -- old baked files queued for deletion: safe to remove now if this game run never loaded them
  local ok, err = pcall(baker.processPending)
  if not ok then log('E', 'railmaxxer', 'pending deletes: ' .. tostring(err)) end
end

function M.ensureLoaded()
  local lvl = baker.levelDir()
  if lvl ~= '' and lvl ~= loadedLevel and scenetree.MissionGroup then M.load() end
end

function M.clearAll()
  for _, r in ipairs(railroads) do clearPreview(r) end
  table.clear(railroads); table.clear(runtime); table.clear(idMap)
  loadedLevel = nil
  ground.clearCache()
end

-- Forget the ground samples (after the terrain or objects under a track changed) and rebuild every editable railroad.
function M.resampleGround()
  ground.clearCache()
  for _, r in ipairs(railroads) do if not r.isBaked then r.isDirty = true end end
end

return M

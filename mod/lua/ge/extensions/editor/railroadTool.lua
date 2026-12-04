-- Railmaxxer: railroad spline tool for the BeamNG World Editor.
-- Works like Mesh Spline (same node input: click to add, drag, Alt for the gizmo, Del to delete) but only builds
-- railroads: wooden ties placed at US spacing live while you edit, and twin rails bent along the spline when you Bake.

local M = {}

local mgr = require('editor/railroadTool/mgr')
local baker = require('editor/railroadTool/baker')
local track = require('editor/railroadTool/track')
local input = require('editor/toolUtilities/splineInput')
local rSpline = require('editor/toolUtilities/render/spline')
local util = require('editor/toolUtilities/util')

local terraOk, terra = pcall(require, 'editor/terraform/terraform')
local panOk, panCamera = pcall(require, 'editor/toolUtilities/panCamera')

local im = ui_imgui
local min, max, floor, abs = math.min, math.max, math.floor, math.abs
local IN, FT = 0.0254, 0.3048

local winName = 'railroadTool'
local isActive = false
local selIdx, selNode = 1, 1
local isGizmoActive, isLockShape = false, false
local out = { spline = 1, node = 1, isGizmoActive = false, isLockShape = false }
local bakeQueue, bakeJob = {}, nil
local bakeRun = {} -- ids baked so far in the current run of the queue (a cancel unbakes them again)
local statusMsg, statusTime = nil, 0
local cleanupList, cleanupTotal = nil, 0
local confirmDeleteIdx = nil
local parallelFt = 14.0
local nameBuf = im.ArrayChar(128)
local nameBufFor = nil
local junction = require('editor/railroadTool/junction')
local crossing = require('editor/railroadTool/crossing')
local pickMode, newNumber = nil, junction.DEFAULT_NUMBER  -- pickMode: nil | 'turnout' | 'crossover' | 'crossing'
local crossGhost = nil -- { id, s, c } cached while placing a road crossing
local wasDragging = false
local escapeKey = im.GetKeyIndex(im.Key_Escape)
local colYellow = im.ImVec4(1, 0.85, 0.3, 1)

input.registerSplineTool(mgr.toolPrefix, mgr.getRailroads, function() return mgr.editModeKey end, mgr.deepCopy, mgr.deepCopyState, 'editor_railroadTool')

local function setStatus(msg) statusMsg, statusTime = msg, 6.0 end

function M.setSelectedSplineIdx(i) selIdx = i end
function M.setSelectedNodeIdx(i) selNode = i end

------------------------------------------------------------------------------------------------------------------------
-- UI helpers
------------------------------------------------------------------------------------------------------------------------
local function commitSingle(name, pre, r)
  editor.history:commitAction(name, { old = pre, new = mgr.deepCopy(r) }, mgr.singleUndo, mgr.singleRedo, true)
end
local function commitTrans(name, pre)
  editor.history:commitAction(name, { old = pre, new = mgr.deepCopyState() }, mgr.transUndo, mgr.transRedo, true)
end

-- Float slider bound to r[key], with undo on release. `scale` converts stored metres to display units.
local sliderPre = {}
local function sliderF(r, label, key, lo, hi, scale, fmt, tip)
  scale = scale or 1
  local v = im.FloatPtr((r[key] or 0) * scale)
  im.PushItemWidth(-150)
  local changed = im.SliderFloat(label, v, lo, hi, fmt or '%.2f')
  im.PopItemWidth()
  if tip then im.tooltip(tip) end
  if im.IsItemActivated() then sliderPre[key] = mgr.deepCopy(r) end
  if changed then
    r[key] = v[0] / scale
    r.isDirty = true
    r.preset = 'custom'
  end
  if im.IsItemDeactivatedAfterEdit() and sliderPre[key] then
    commitSingle('Railroad: ' .. label, sliderPre[key], r)
    sliderPre[key] = nil
  end
end

local function checkbox(r, label, key, tip)
  local v = im.BoolPtr(r[key] ~= false)
  if im.Checkbox(label, v) then
    local pre = mgr.deepCopy(r)
    r[key] = v[0]
    r.isDirty = true
    commitSingle('Railroad: ' .. label, pre, r)
  end
  if tip then im.tooltip(tip) end
end

local function fmtLen(m)
  if m >= 1609.344 then return string.format('%.0f m  (%.2f mi)', m, m / 1609.344) end
  return string.format('%.0f m  (%.0f ft)', m, m / FT)
end

------------------------------------------------------------------------------------------------------------------------
-- Window
------------------------------------------------------------------------------------------------------------------------
local function railroadList(rails)
  im.Text('Railroads')
  if im.BeginListBox('##rrList', im.ImVec2(-1, min(8, max(3, #rails + 1)) * im.GetTextLineHeightWithSpacing())) then
    for i, r in ipairs(rails) do
      local status = r.isBaked and '[baked]' or '[editing]'
      local label = string.format('%s  %s  %s##rr%d', r.name, status, fmtLen(r.roadLength or 0), i)
      if im.Selectable1(label, i == selIdx) then selIdx = i; selNode = 1 end
    end
    im.EndListBox()
  end
end

local function cancelBakes()
  local n = 0
  if bakeJob then
    local ok, err = pcall(mgr.cancelBake, bakeJob)
    if not ok then log('E', 'railmaxxer', 'cancel bake: ' .. tostring(err)) end
    n = n + 1
  end
  for _, id in ipairs(bakeRun) do
    local r = mgr.find(id)
    if r and r.isBaked then mgr.unbake(r); n = n + 1 end
  end
  bakeQueue, bakeJob, bakeRun = {}, nil, {}
  setStatus(string.format('Bake cancelled. %d railroad(s) are editable again.', n))
end

local function bakeSection(r, rt)
  im.Separator()
  if bakeJob then
    local frac, txt = mgr.bakeProgress(bakeJob)
    im.ProgressBar(frac, im.ImVec2(-1, 0), txt)
    if #bakeQueue > 0 then im.TextDisabled(string.format('%d more railroad(s) queued.', #bakeQueue)) end
    if im.Button('Cancel bake', im.ImVec2(-1, 26)) then cancelBakes() end
    im.tooltip('Stops baking and puts everything back as it was before BAKE:\n' ..
      'the objects and files of this bake are removed and the railroads are editable again.')
    return
  end
  if r.isBaked then
    im.TextColored(im.ImVec4(0.5, 0.9, 0.5, 1), 'Baked: rails bent and saved into the level.')
    if im.Button('Edit railroad (unbake)', im.ImVec2(-1, 30)) then
      local n = 0
      for _, c in ipairs(mgr.cluster(r)) do if c.isBaked then mgr.unbake(c); n = n + 1 end end
      setStatus(n > 1 and string.format('%d railroads joined by junctions are editable again. Bake when done.', n)
        or 'Railroad is editable again. Bake when done. Old baked files can be removed with "Clean up".')
    end
    im.tooltip('Removes the baked panels from the scene and brings back the editable spline and tie preview.\n' ..
      'Railroads joined to this one by junctions are unbaked with it.')
  else
    local can = #r.nodes >= 2
    if not can then im.BeginDisabled() end
    im.PushStyleColor2(im.Col_Button, im.ImVec4(0.75, 0.35, 0.1, 1))
    if im.Button('BAKE RAILROAD', im.ImVec2(-1, 34)) then
      for _, c in ipairs(mgr.cluster(r)) do
        if not c.isBaked and #c.nodes >= 2 then bakeQueue[#bakeQueue + 1] = c.id end
      end
    end
    im.PopStyleColor()
    if not can then im.EndDisabled() end
    im.tooltip('Bends the 39 ft rail along the spline, writes the track panels into the level folder and places them.\n' ..
      'Railroads joined to this one by junctions are baked with it.\n' ..
      'The level then works for players without this mod. Save the level afterwards.')
  end
end

local function settingsSection(r, rt)
  local disabled = r.isBaked
  if disabled then im.BeginDisabled() end

  -- Name
  if nameBufFor ~= r.id then ffi.copy(nameBuf, r.name); nameBufFor = r.id end
  im.PushItemWidth(-150)
  if im.InputText('Name', nameBuf, 128, im.InputTextFlags_EnterReturnsTrue) then
    local pre = mgr.deepCopy(r)
    r.name = ffi.string(nameBuf)
    commitSingle('Rename Railroad', pre, r)
  end
  -- Preset
  local cur = 'Custom'
  for _, p in ipairs(mgr.presets) do if p.key == r.preset then cur = p.name end end
  if im.BeginCombo('Preset', cur) then
    for _, p in ipairs(mgr.presets) do
      if im.Selectable1(p.name, p.key == r.preset) then
        local pre = mgr.deepCopy(r)
        mgr.applyPreset(r, p.key)
        r.isDirty = true
        commitSingle('Railroad Preset', pre, r)
      end
    end
    im.EndCombo()
  end
  im.PopItemWidth()
  im.tooltip('US standard: 7" x 9" x 8\'6" ties at 19.5" centres on mainline track.')

  if im.CollapsingHeader1('Ties', im.TreeNodeFlags_DefaultOpen) then
    sliderF(r, 'Spacing (in)', 'tieSpacing', 14, 36, 1 / IN, '%.1f"', 'Centre-to-centre tie spacing. US mainline 19.5", branch 21", yard 24".')
    im.TextDisabled(string.format('  = %.3f m, %d ties per 39 ft rail', r.tieSpacing or 0, floor(39 * FT / (r.tieSpacing or 0.5) + 0.5)))
    sliderF(r, 'Spacing jitter (in)', 'tieJitterSpacing', 0, 4, 1 / IN, '%.2f"', 'Random along-track variation so ties are not perfectly even.')
    sliderF(r, 'Sideways jitter (in)', 'tieJitterLateral', 0, 4, 1 / IN, '%.2f"', 'Random side-to-side offset of each tie.')
    sliderF(r, 'Skew jitter (deg)', 'tieJitterYaw', 0, 6, 1, '%.1f', 'Random skew of each tie.')
    sliderF(r, 'Missing ties (%)', 'tieMissingPct', 0, 30, 1, '%.0f%%', 'Leave out a share of ties (abandoned / neglected track).')
    sliderF(r, 'Colour variation', 'tieShadeVar', 0, 0.6, 1, '%.2f', 'Darkness variation between baked ties (forest ties pick the closest of 4 weathering variants).')
    local seed = im.IntPtr(r.seed or 0)
    im.PushItemWidth(-150)
    if im.InputInt('Random seed', seed) then
      local pre = mgr.deepCopy(r); r.seed = seed[0]; r.isDirty = true; commitSingle('Railroad Seed', pre, r)
    end
    im.PopItemWidth()
  end

  if im.CollapsingHeader1('Rails & track', im.TreeNodeFlags_DefaultOpen) then
    sliderF(r, 'Track height (m)', 'trackHeight', -0.2, 1.0, 1, '%.3f',
      'Height of the tie tops above the spline. Ties are 7" deep, so a small value buries them in the ground like ballasted track.')
    sliderF(r, 'Rail length (ft)', 'panelLength', 20, 80, 1 / FT, '%.0f ft', 'Length of one rail panel. US jointed rail is 39 ft.')
    if im.RadioButton1('Even panels', r.panelFit ~= 'exact') then
      local pre = mgr.deepCopy(r); r.panelFit = 'even'; r.isDirty = true; commitSingle('Railroad Panel Fit', pre, r)
    end
    im.tooltip('All panels the same length, as close to the rail length as fits the spline.')
    im.SameLine()
    if im.RadioButton1('Exact length + closure rail', r.panelFit == 'exact') then
      local pre = mgr.deepCopy(r); r.panelFit = 'exact'; r.isDirty = true; commitSingle('Railroad Panel Fit', pre, r)
    end
    im.tooltip('Full-length rails, with one shorter closure rail at the end.')
    im.Text('Baked ties as:')
    local mode = r.tieMode or (r.mergeTies == false and 'static' or 'merged')
    local modes = {
      { 'forest', 'Forest items', 'Instanced forest items (default): tiny files, fast to draw, 4 weathering variants.\nThey show up in the Forest Editor too.' },
      { 'merged', 'In rail panels', 'Ties are written into each baked track panel file (exact per-tie colour, large files).' },
      { 'static', 'Separate objects', 'Every tie is its own TSStatic (easy to move one by hand, many objects).' },
    }
    for i, m in ipairs(modes) do
      if i > 1 then im.SameLine() end
      if im.RadioButton1(m[2], mode == m[1]) then
        local pre = mgr.deepCopy(r); r.tieMode = m[1]; commitSingle('Railroad Tie Mode', pre, r)
      end
      im.tooltip(m[3])
    end
    checkbox(r, 'Rail collision', 'railCollision', 'Rails collide (vehicles can drive on them / bump over them).')
    checkbox(r, 'Tie collision', 'tieCollision', 'Ties collide. Only without the ballast bed: its collision covers the ties.')
    checkbox(r, 'Ballast bed', 'ballast',
      'A gravel bed under the ties, with sloped shoulders down to the ground (baked only).\n' ..
      'Its collision is level with the rail base, so tyres roll over the track instead of dropping between the ties.')
  end

  if im.CollapsingHeader1('Shape & terrain') then
    if im.Button('Drop nodes to ground') then
      local pre = mgr.deepCopy(r); mgr.dropToTerrain(r); commitSingle('Railroad Drop To Ground', pre, r)
    end
    im.tooltip('Moves every node down (or up) onto the surface below it.')
    im.SameLine()
    if im.Button('Smooth grade') then
      local pre = mgr.deepCopy(r); mgr.smoothGrade(r, 4); commitSingle('Railroad Smooth Grade', pre, r)
    end
    im.tooltip('Evens out node heights so the grade changes gradually (ends stay put).')
    im.SameLine()
    if im.Button('Reverse') then
      local pre = mgr.deepCopy(r); mgr.reverse(r); commitSingle('Railroad Reverse', pre, r)
    end
    checkbox(r, 'Keep on the ground', 'keepOnGround',
      'Between nodes the track runs straight, so it can cut through bumps, dunes or a bridge deck.\n' ..
      'This lifts it smoothly so the ties are never more than half buried in the terrain, and rest on top of\n' ..
      'objects (bridges, mesh roads). It only raises the track; objects more than 2.5 m above it (overpasses)\n' ..
      'and objects shorter than 3 m along the track (fences, posts) are ignored.')
    local lift = rt and rt.lift or 0
    if r.keepOnGround ~= false and lift > 0.005 then
      im.SameLine(); im.TextDisabled(string.format('(raised up to %.2f m)', lift))
    end
    if r.keepOnGround ~= false then
      if im.SmallButton('Re-check ground') then mgr.resampleGround() end
      im.tooltip('Samples the ground again, after you moved the terrain or objects under the track.')
    end
    checkbox(r, 'Follow terrain exactly', 'isConformToTerrain',
      'Glue the whole track to the terrain height. Usually leave this off and use "Drop nodes to ground" + "Smooth grade",\nor Terraform the ground to the track.')
    if terraOk and terra and terra.terraformButtons then
      sliderF(r, 'Roadbed width (m)', 'terraWidth', 3, 20, 1, '%.1f', 'Width of the flattened roadbed when terraforming.')
      local canTerra = r.isEnabled and #r.nodes > 1
      terra.terraformButtons(r, canTerra, { doi = 20, margin = 1.0, falloff = 3.0, roughness = 0, scale = 0, smooth = 2 },
        'Railroad', editor.icons, { blueB = im.ImVec4(0.2, 0.5, 0.9, 1), blueD = im.ImVec4(0.2, 0.3, 0.4, 1) }, im.ImVec2(28, 28))
      im.SameLine(); im.Text('Terraform roadbed / restore')
    end
  end

  if disabled then im.EndDisabled() end
end

local function statsSection(r, rt)
  if not rt or not rt.path then return end
  im.Separator()
  local st = rt.stats
  im.Text(string.format('Length: %s', fmtLen(r.roadLength or 0)))
  im.Text(string.format('Ties: %d    Rail panels: %d', #(rt.stations or {}), #(rt.panels or {})))
  if rt.longTies and #rt.longTies > 0 then im.Text(string.format('Switch ties: %d', #rt.longTies)) end
  if rt.panels and #rt.panels > 0 then
    local pl = rt.panels[1].s1 - rt.panels[1].s0
    im.TextDisabled(string.format('Panel length: %.2f m (%.1f ft)', pl, pl / FT))
  end
  if st then
    local radCol = st.minRadius < 100 and im.ImVec4(1, 0.4, 0.3, 1) or (st.minRadius < 175 and im.ImVec4(1, 0.8, 0.3, 1) or im.ImVec4(0.7, 0.9, 0.7, 1))
    if st.minRadius < math.huge then
      im.TextColored(radCol, string.format('Sharpest curve: R %.0f m  (%.1f deg curve)', st.minRadius, st.degCurve))
      im.tooltip('US mainline is usually under 6 deg (R > 290 m); industrial spurs can reach ~12 deg (R ~ 145 m).\nBelow ~R 100 m real equipment cannot run.')
    else
      im.Text('Straight track')
    end
    local gCol = st.maxGrade > 3 and im.ImVec4(1, 0.4, 0.3, 1) or (st.maxGrade > 2 and im.ImVec4(1, 0.8, 0.3, 1) or im.ImVec4(0.7, 0.9, 0.7, 1))
    im.TextColored(gCol, string.format('Steepest grade: %.2f %%%%', st.maxGrade))
    im.tooltip('US mainline grades are mostly under 1 - 2 %; above ~3 % is rare.')
  end
  if rt.previewCapped then
    im.TextColored(im.ImVec4(1, 0.8, 0.3, 1), string.format('Preview shows the first %d ties; the bake includes all.', mgr.maxPreviewTies))
  end
end

local function numberCombo(label, number)
  local picked
  im.PushItemWidth(-150)
  if im.BeginCombo(label, junction.turnout(number).name) then
    for _, d in ipairs(junction.TURNOUTS) do
      if im.Selectable1(d.name, d.n == number) then picked = d.n end
    end
    im.EndCombo()
  end
  im.PopItemWidth()
  return picked
end

local function indexOf(rails, r) for i, x in ipairs(rails) do if x == r then return i end end end

local function junctionSection(r, rails)
  if not im.CollapsingHeader1('Junctions & turnouts', im.TreeNodeFlags_DefaultOpen) then return end
  local n = numberCombo('New turnout size', newNumber)
  if n then newNumber = n end
  im.tooltip('Frog number of new turnouts. US yards and industry use #8 - #10; main lines #15 - #20 (longer, faster).')
  if pickMode == 'turnout' or pickMode == 'crossover' then
    im.TextColored(colYellow, pickMode == 'turnout' and 'Click a track to place the turnout.'
      or 'Click a track beside another one to place a crossover.')
    im.TextWrapped('The branch leaves on the side of the track you point at and opens away from the camera; hold Shift to flip it. Esc or right-click cancels.')
    if im.Button('Cancel') then pickMode = nil end
  else
    if im.Button('Add turnout...') then pickMode = 'turnout' end
    im.tooltip('Pick a spot on any editable track: a new branch railroad starts there through a turnout.')
    im.SameLine()
    if im.Button('Add crossover...') then pickMode = 'crossover' end
    im.tooltip('Pick a spot on a track next to a parallel one: two turnouts joined by a short crossover track.')
  end
  if r.isEnabled and #r.nodes >= 2 then
    local first = true
    for _, key in ipairs({ 'jStart', 'jEnd' }) do
      if not r[key] then
        if not first then im.SameLine() end
        first = false
        if im.Button(key == 'jStart' and 'Connect start to track' or 'Connect end to track') then
          local pre = mgr.deepCopy(r)
          local p, err = mgr.connectEnd(r, key, 20, newNumber)
          if p then
            commitSingle('Connect Railroad To Track', pre, r)
            setStatus(string.format('Connected to "%s" with a #%d turnout.', p.name, newNumber))
          else
            setStatus('Could not connect: ' .. tostring(err))
          end
        end
        im.tooltip('Joins this end to the nearest track (within 20 m) with a turnout. The end node snaps to the turnout.')
      end
    end
  end
  im.TextDisabled('Tip: drag an end node onto another track to connect it;')
  im.TextDisabled('drag a connected end node to slide its turnout.')

  local list = mgr.junctionsOf(r)
  for i, jn in ipairs(list) do
    local j, b, p = jn.j, jn.branch, jn.parent
    im.PushID1('junc' .. i)
    im.Separator()
    im.Text(string.format('#%d turnout, %s hand', j.number, j.side > 0 and 'right' or 'left'))
    im.TextDisabled(string.format('  %s  ->  %s', p and p.name or '(missing track)', b.name))
    im.TextDisabled(string.format('  points at %.1f m along %s', j.s or 0, p and p.name or '?'))
    local can = b.isEnabled and (not p or p.isEnabled)
    if not can then im.BeginDisabled() end
    local nn = numberCombo('Size', j.number)
    if nn and nn ~= j.number then
      local pre = mgr.deepCopy(b); j.number = nn; b.isDirty = true; commitSingle('Turnout Size', pre, b)
    end
    if im.Button(j.lined == 'diverging' and 'Points: lined for branch' or 'Points: lined for main') then
      local pre = mgr.deepCopy(b)
      j.lined = j.lined == 'diverging' and 'main' or 'diverging'
      b.isDirty = true
      commitSingle('Throw Switch', pre, b)
    end
    im.tooltip('Which way the switch points are thrown (looks only).')
    im.SameLine()
    if im.Button('Detach') then
      local pre = mgr.deepCopy(b)
      mgr.detach(b, jn.key)
      commitSingle('Detach Turnout', pre, b)
    end
    im.tooltip('Removes the turnout; the branch railroad stays where it is.')
    if not can then im.EndDisabled() end
    local other = (b == r) and p or b
    if other then
      im.SameLine()
      if im.Button('Select ' .. ((b == r) and 'main track' or 'branch')) then
        selIdx = indexOf(rails, other) or selIdx; selNode = 1
      end
    end
    im.PopID()
  end
end

-- Slider for a field of a road crossing, with undo on release.
local crossPre = {}
local function crossSlider(r, c, id, label, key, lo, hi, fmt, tip, dflt)
  local cur = c[key]
  if cur == nil then cur = dflt or 0 end
  local v = im.FloatPtr(cur)
  im.PushItemWidth(-150)
  local changed = im.SliderFloat(label, v, lo, hi, fmt)
  im.PopItemWidth()
  if tip then im.tooltip(tip) end
  if im.IsItemActivated() then crossPre[id] = mgr.deepCopy(r) end
  if changed then c[key] = v[0]; c.road = nil; r.isDirty = true end
  if im.IsItemDeactivatedAfterEdit() and crossPre[id] then
    commitSingle('Road Crossing: ' .. label, crossPre[id], r)
    crossPre[id] = nil
  end
end

local function goToPoint(p)
  local cam = p + vec3(-14, -14, 10)
  local q = quatFromDir((p - cam):normalized(), vec3(0, 0, 1))
  core_camera.setPosRot(0, cam.x, cam.y, cam.z, q.x, q.y, q.z, q.w)
end

local function crossingSection(r)
  if not im.CollapsingHeader1('Road crossings') then return end
  if pickMode == 'crossing' then
    im.TextColored(colYellow, 'Click a track where a road crosses it.')
    im.TextWrapped('If a decal road crosses the track there, the crossing lines up with it (position, width and angle). Esc or right-click cancels.')
    if im.Button('Cancel##cross') then pickMode = nil end
  else
    if im.Button('Add road crossing...') then pickMode = 'crossing' end
    im.tooltip('Pick a spot on a track: crossing panels flush with the rail tops, flangeways, and crossbuck signs.')
  end
  local list = r.crossings or {}
  if #list == 0 then
    im.TextDisabled('No road crossings on this railroad.')
    return
  end
  local rt = mgr.getRuntime(r.id)
  local can = r.isEnabled
  local removeIdx
  for i, c in ipairs(list) do
    im.PushID1('cross' .. i)
    im.Separator()
    local sc = rt and rt.path and crossing.stationOf(rt.path, c)
    im.Text(string.format('Crossing %d  %s', i, sc and string.format('at %.0f m', sc) or '(away from the track)'))
    if c.road then im.SameLine(); im.TextDisabled('(fitted to ' .. tostring(c.road) .. ')') end
    if not can then im.BeginDisabled() end
    crossSlider(r, c, i .. 'w', 'Width', 'width', 3, 40, '%.1f m', 'Width across the road: the road plus its shoulders.')
    crossSlider(r, c, i .. 'k', 'Angle', 'skew', -60, 60, '%.0f deg', 'Angle between the road and a line square to the track.')
    crossSlider(r, c, i .. 'r', 'Approach ramps', 'ramp', 0, 10, '%.1f m',
      'Asphalt ramps from the crossing panels down to the ground on both sides of the track (0 = none),\nso cars can drive up onto the rail-top level.', crossing.RAMP)
    im.PushItemWidth(-150)
    local cur = crossing.surface(c.surface)
    if im.BeginCombo('Surface', cur.name) then
      for _, sf in ipairs(crossing.SURFACES) do
        if im.Selectable1(sf.name, sf.key == cur.key) and sf.key ~= cur.key then
          local pre = mgr.deepCopy(r); c.surface = sf.key; r.isDirty = true; commitSingle('Road Crossing Surface', pre, r)
        end
      end
      im.EndCombo()
    end
    im.PopItemWidth()
    local sv = im.BoolPtr(c.signs ~= false)
    if im.Checkbox('Crossbuck signs', sv) then
      local pre = mgr.deepCopy(r); c.signs = sv[0]; r.isDirty = true; commitSingle('Road Crossing Signs', pre, r)
    end
    im.tooltip('A RAILROAD CROSSING crossbuck on the right of each approach.')
    if im.Button('Fit to road') then
      local pre = mgr.deepCopy(r)
      if mgr.fitCrossing(r, c) then
        commitSingle('Fit Road Crossing', pre, r)
        setStatus('Crossing lined up with road "' .. tostring(c.road) .. '".')
      else
        setStatus('No decal road crosses the track near this crossing.')
      end
    end
    im.tooltip('Line the crossing up with the decal road that crosses the track here.')
    im.SameLine()
    if im.Button('Delete##cross') then removeIdx = i end
    if not can then im.EndDisabled() end
    im.SameLine()
    if im.Button('Go to##cross') then goToPoint(vec3(c.pos[1], c.pos[2], c.pos[3])) end
    im.PopID()
  end
  if removeIdx then
    local pre = mgr.deepCopy(r)
    table.remove(list, removeIdx)
    r.isDirty = true
    commitSingle('Delete Road Crossing', pre, r)
  end
end

local function maintenanceSection()
  if im.CollapsingHeader1('Level files & clean up') then
    im.TextWrapped('Assets are copied into this level, so players without the mod see the railroad:')
    im.TextDisabled(baker.assetDir())
    if im.Button('Re-copy assets to level') then
      local n = baker.ensureLevelAssets(true)
      setStatus(string.format('Copied %d asset file(s) into the level.', n or 0))
    end
    im.SameLine()
    if im.Button('Clean up unused baked rails') then
      cleanupList, cleanupTotal = baker.findUnusedBaked()
      im.OpenPopup('Railmaxxer clean up')
    end
    im.tooltip('Finds baked track files in this level that no object uses any more (old bakes) and offers to delete them.\n' ..
      'Files used by the scene OR by the saved level files are always kept.')
    if im.Button('Bake all editing railroads') then
      for _, r in ipairs(mgr.getRailroads()) do if not r.isBaked and #r.nodes > 1 then bakeQueue[#bakeQueue + 1] = r.id end end
    end
  end
  if im.BeginPopupModal('Railmaxxer clean up', nil, im.WindowFlags_AlwaysAutoResize) then
    if cleanupList and #cleanupList > 0 then
      im.Text(string.format('%d of %d baked track file(s) are not used by the scene or the saved level.', #cleanupList, cleanupTotal))
      im.Text('Delete them? This cannot be undone.')
      if im.Button('Delete unused files', im.ImVec2(180, 0)) then
        local now, later = baker.deleteFiles(cleanupList)
        setStatus(later > 0
          and string.format('Deleted %d unused baked file(s). %d more were loaded by the game in this session; they are ' ..
            'deleted the next time this level loads after a restart (deleting them now can crash the game).', now, later)
          or string.format('Deleted %d unused baked file(s).', now))
        cleanupList = nil
        im.CloseCurrentPopup()
      end
      im.SameLine()
    else
      im.Text(string.format('Nothing to clean: all %d baked file(s) are in use.', cleanupTotal or 0))
    end
    if im.Button('Close', im.ImVec2(100, 0)) then cleanupList = nil; im.CloseCurrentPopup() end
    im.EndPopup()
  end
end

local function helpSection()
  if im.CollapsingHeader1('How to use') then
    im.TextWrapped(
      '1. Click "New railroad" (or just click the ground when none is selected).\n' ..
      '2. Click on the ground to add nodes; drag nodes to move them; click the line to insert a node.\n' ..
      '3. Alt toggles the gizmo: move nodes in 3D, or rotate them to add superelevation (cant) in curves.\n' ..
      '4. Del removes the selected node. Ctrl+Z / Ctrl+Y undo and redo.\n' ..
      '5. Ties appear live at US spacing; rails are previewed as lines (orange ticks = rail joints).\n' ..
      '6. Press BAKE to bend the 39 ft rails into track panels and plant the ties (as forest items by default).\n' ..
      '   Then save the level (Ctrl+S): that writes the objects, the forest and the tie item data.\n' ..
      '7. To change a baked railroad: select it, "Edit railroad (unbake)", edit, bake again.\n' ..
      '   Old baked files: "Clean up unused baked rails".\n' ..
      '8. Junctions: "Add turnout..." and click a track, or drag a railroad\'s end node onto another track.\n' ..
      '   Drag the connected end node to slide the turnout; drag it far away to disconnect.\n' ..
      '   "Add crossover..." joins two parallel tracks. Railroads joined by junctions bake together.\n' ..
      '9. Road crossings: "Add road crossing..." and click the track where a road crosses it. A decal road\n' ..
      '   there sets the width and angle; crossbuck signs go on the right of each approach.')
  end
end

local function toolWindow()
  if not editor.beginWindow(winName, 'Railroad (Railmaxxer)') then editor.endWindow(); return end
  local rails = mgr.getRailroads()
  selIdx = max(1, min(#rails, selIdx))

  if im.Button('New railroad') then
    local pre = mgr.deepCopyState()
    mgr.addRailroad()
    selIdx, selNode = #rails, 1
    commitTrans('Add Railroad', pre)
  end
  im.tooltip('Start a new railroad, then click on the ground to place its nodes.')
  local r = rails[selIdx]
  if r then
    im.SameLine()
    if im.Button('Delete') then confirmDeleteIdx = selIdx; im.OpenPopup('Delete railroad?') end
    im.SameLine()
    if im.Button('Go to') and #r.divPoints > 1 then
      if not (panOk and panCamera.gotoPoints and panCamera.gotoPoints(r.divPoints)) then util.goToSpline(r.divPoints) end
    end
    im.SameLine()
    if not r.isBaked then
      local lockTxt = isLockShape and 'Shape: rigid' or 'Shape: free'
      if im.Button(lockTxt) then isLockShape = not isLockShape end
      im.tooltip('Rigid: dragging a node moves the whole railroad.')
    end
  end
  if im.BeginPopupModal('Delete railroad?', nil, im.WindowFlags_AlwaysAutoResize) then
    local dr = rails[confirmDeleteIdx or 0]
    if dr then
      im.Text('Delete "' .. dr.name .. '"' .. (dr.isBaked and ' and its baked track in the scene?' or '?'))
      if dr.isBaked then im.TextDisabled('(The baked files stay on disk until "Clean up unused baked rails".)') end
      if im.Button('Delete', im.ImVec2(100, 0)) then
        if dr.isBaked then
          mgr.deleteRailroad(confirmDeleteIdx)
        else
          local pre = mgr.deepCopyState()
          mgr.removeRailroad(confirmDeleteIdx)
          commitTrans('Delete Railroad', pre)
          mgr.save()
        end
        confirmDeleteIdx = nil
        im.CloseCurrentPopup()
      end
      im.SameLine()
    end
    if im.Button('Cancel', im.ImVec2(100, 0)) then confirmDeleteIdx = nil; im.CloseCurrentPopup() end
    im.EndPopup()
  end

  railroadList(rails)
  r = rails[selIdx]
  if r then
    local rt = mgr.getRuntime(r.id)
    bakeSection(r, rt)
    statsSection(r, rt)
    im.Separator()
    settingsSection(r, rt)
    junctionSection(r, rails)
    crossingSection(r)
    -- parallel track (outside the disabled block so a baked railroad can be paralleled too)
    if #r.nodes > 1 and im.CollapsingHeader1('Parallel track') then
      local v = im.FloatPtr(parallelFt)
      im.PushItemWidth(-150)
      if im.SliderFloat('Track centres (ft)', v, 11, 30, '%.1f ft') then parallelFt = v[0] end
      im.PopItemWidth()
      im.tooltip('US main tracks are usually 13 - 15 ft apart, centre to centre.')
      if im.Button('+ Parallel track left') then
        local pre = mgr.deepCopyState()
        if mgr.addParallel(r, -parallelFt * FT) then selIdx = #rails; commitTrans('Add Parallel Railroad', pre) end
      end
      im.SameLine()
      if im.Button('+ Parallel track right') then
        local pre = mgr.deepCopyState()
        if mgr.addParallel(r, parallelFt * FT) then selIdx = #rails; commitTrans('Add Parallel Railroad', pre) end
      end
      im.tooltip(string.format('New railroad %.1f ft (centre to centre) beside this one.', parallelFt))
    end
  elseif bakeJob then
    bakeSection(bakeJob.r) -- keep the progress and Cancel button in view
  else
    im.TextWrapped('No railroads yet. Click "New railroad", or click on the ground to start one.')
  end
  im.Separator()
  maintenanceSection()
  helpSection()
  if statusMsg then
    im.Separator()
    im.TextWrapped(statusMsg)
  end
  editor.endWindow()
end

------------------------------------------------------------------------------------------------------------------------
-- Bake queue
------------------------------------------------------------------------------------------------------------------------
local function runBakes()
  if not bakeJob and #bakeQueue > 0 then
    local id = table.remove(bakeQueue, 1)
    local r = mgr.find(id)
    if r then
      local job, err = mgr.startBake(r)
      if job then bakeJob = job else setStatus('Bake failed: ' .. tostring(err)) end
    end
  end
  if bakeJob then
    local ok, done = pcall(mgr.stepBake, bakeJob, 25)
    if not ok then
      log('E', 'railmaxxer', 'bake failed: ' .. tostring(done))
      cancelBakes() -- take back the half-done bake and the rest of the group, so nothing is left half baked
      setStatus('Bake failed: ' .. tostring(done))
    elseif done then
      bakeRun[#bakeRun + 1] = bakeJob.r.id
      setStatus(string.format('Baked "%s": %d track shapes, %d objects. Save the level to keep it.',
        bakeJob.r.name, bakeJob.total, #bakeJob.spawn))
      bakeJob = nil
    end
  end
  if not bakeJob and #bakeQueue == 0 then bakeRun = {} end
end

------------------------------------------------------------------------------------------------------------------------
-- Editor hooks
------------------------------------------------------------------------------------------------------------------------
local function onEditorGui(dt)
  mgr.ensureLoaded()
  mgr.updateDirty()
  runBakes()
  if statusMsg then statusTime = statusTime - (dt or 0.016); if statusTime < -60 then statusMsg = nil end end

  local rails = mgr.getRailroads()
  if not isActive then
    rSpline.renderShells(rails)
    return
  end
  toolWindow()

  if panOk and panCamera.isOn and panCamera.isOn() then panCamera.drive(input.isDragging()) end

  -- Placing a turnout / crossover: ghost under the mouse, click to place. The spline input is paused meanwhile.
  if pickMode then
    if im.IsKeyPressed(escapeKey) or im.IsMouseClicked(1) then
      pickMode = nil
    elseif not im.GetIO().WantCaptureMouse then
      local pos = util.mouseOnMapPos()
      if pos then
        local camF = core_camera.getForward()
        local flip = editor.keyModifiers and editor.keyModifiers.shift
        local pick
        if pickMode == 'crossing' then
          local p, s = mgr.nearestTrack(pos, 8)
          local rtp = p and mgr.getRuntime(p.id)
          if p and rtp and rtp.path then
            if not crossGhost or crossGhost.id ~= p.id or abs(crossGhost.s - s) > 0.5 then
              crossGhost = { id = p.id, s = s, c = mgr.crossingAt(p, s) }
            end
            local c = crossGhost.c
            local sc = c and crossing.stationOf(rtp.path, c)
            if sc then
              local col = ColorF(1, 0.85, 0.1, 1)
              for _, ln in ipairs(crossing.previewLines(p, rtp.path, c, sc)) do debugDrawer:drawLine(ln[1], ln[2], col) end
            end
          else
            crossGhost = nil
          end
          if im.IsMouseClicked(0) then
            if p and crossGhost then
              local pre = mgr.deepCopy(p)
              local c, fit = mgr.addCrossing(p, s)
              if c then
                commitSingle('Add Road Crossing', pre, p)
                selIdx = indexOf(rails, p) or selIdx
                setStatus(fit and ('Added a road crossing lined up with road "' .. tostring(fit.name) .. '".')
                  or 'Added a road crossing. Set its width and angle in "Road crossings".')
              end
              pickMode, crossGhost = nil, nil
            else
              setStatus('No editable track there.')
            end
          end
          mgr.drawRails(selIdx)
          return
        end
        if pickMode == 'turnout' then pick = mgr.pickTurnout(pos, camF, newNumber, flip)
        else pick = mgr.pickCrossover(pos, camF, newNumber, flip) end
        if pick then
          mgr.drawGhost(pick.pts)
          if pick.ptsB then
            mgr.drawGhost(pick.ptsB)
            debugDrawer:drawLine(pick.pts[#pick.pts] + vec3(0, 0, 0.25), pick.ptsB[#pick.ptsB] + vec3(0, 0, 0.25), ColorF(1, 0.85, 0.1, 1))
          end
        end
        if im.IsMouseClicked(0) then
          if pick then
            local pre = mgr.deepCopyState()
            local b = pickMode == 'turnout' and mgr.addTurnout(pick) or mgr.addCrossover(pick)
            selIdx, selNode = #rails, 1
            commitTrans(pickMode == 'turnout' and 'Add Turnout' or 'Add Crossover', pre)
            setStatus(pickMode == 'turnout' and ('Added a turnout: "' .. b.name .. '". Click the ground to extend the branch.')
              or ('Added crossover "' .. b.name .. '".'))
            pickMode = nil
          else
            setStatus(pickMode == 'turnout' and 'No editable track there.' or 'No editable track with a parallel track beside it there.')
          end
        end
      end
    end
    mgr.drawRails(selIdx)
    return
  end

  -- Dropping an end node onto another track connects it with a turnout.
  local dragging = input.isDragging()
  if wasDragging and not dragging then
    local r = rails[selIdx]
    if r and r.isEnabled and #r.nodes >= 2 and (selNode == 1 or selNode == #r.nodes) then
      local key = selNode == 1 and 'jStart' or 'jEnd'
      if not r[key] then
        local skip = { [r.id] = true }
        local p, s = mgr.nearestTrack(r.nodes[selNode], 1.5, skip)
        local prt = p and mgr.getRuntime(p.id)
        if p and prt and prt.path and s > 3 and s < prt.path.length - 3 and not mgr.isAncestor(r, p) then
          local pre = mgr.deepCopy(r)
          if mgr.connectEnd(r, key, 2.0, newNumber) then
            commitSingle('Connect Railroad To Track', pre, r)
            setStatus(string.format('Connected to "%s" with a #%d turnout (drag the end node to slide it).', p.name, newNumber))
          end
        end
      end
    end
  end
  wasDragging = dragging

  -- Clicking the ground with no railroad selected starts a new one.
  local sel = rails[selIdx]
  if (not sel or not sel.isEnabled) and im.IsMouseClicked(0) and not im.GetIO().WantCaptureMouse and util.isMouseHoveringOverTerrain() then
    local hit = input.getBestHitTarget and input.getBestHitTarget(sel, util.mouseOnMapPos(), false, false)
    if not hit then
      local pre = mgr.deepCopyState()
      local r = mgr.addRailroad()
      r.nodes[1] = vec3(util.mouseOnMapPos())
      r.widths[1] = mgr.defaultWidth
      r.nmls[1] = vec3(0, 0, 1)
      selIdx, selNode = #rails, 1
      commitTrans('Start Railroad', pre)
      return
    end
  end

  out.spline, out.node, out.isGizmoActive, out.isLockShape = selIdx, selNode, isGizmoActive, isLockShape
  local conform = sel and sel.isConformToTerrain
  input.handleSplineEvents(rails, out,
    true, conform, false, false, false, false, true, isLockShape,
    mgr.defaultWidth,
    mgr.deepCopy, mgr.deepCopyState, nil, nil, nil, mgr.joinRailroads,
    mgr.singleUndo, mgr.singleRedo, mgr.transUndo, mgr.transRedo)
  selIdx, selNode, isGizmoActive, isLockShape = out.spline, out.node, out.isGizmoActive, out.isLockShape

  if rails[selIdx] then
    rSpline.handleSplineRendering(rails, selIdx, selNode, isGizmoActive, true, isLockShape, true, false, 100.0)
  end
  mgr.drawRails(selIdx)
end

local function onActivate()
  mgr.ensureLoaded()
  baker.ensureLevelAssets()
  editor.clearObjectSelection()
  editor.showWindow(winName)
  isActive = true
  if panOk and panCamera.configure then
    panCamera.configure({ focusProvider = function() local r = mgr.getRailroads()[selIdx]; return r and r.divPoints end })
  end
end

local function onDeactivate()
  pickMode = nil
  editor.hideWindow(winName)
  if panOk and panCamera.close then panCamera.close() end
  isActive = false
end

local function onEditorInitialized()
  editor.editModes[mgr.editModeKey] = {
    displayName = 'Railroad',
    onUpdate = nop,
    onActivate = onActivate,
    onDeactivate = onDeactivate,
    icon = editor.icons.tb_close_track or editor.icons.roadRefPath or editor.icons.road,
    iconTooltip = 'Railroad (Railmaxxer)',
    auxShortcuts = {},
    hideObjectIcons = true,
  }
  editor.registerWindow(winName, im.ImVec2(380, 760))
end

local function onEditorBeforeSaveLevel()
  mgr.save()
  baker.saveItemData()
end

-- The Forest Editor normally saves the forest; do it here as well in case it is not loaded.
local function onEditorAfterSaveLevel()
  if editor.forestDirty then
    local forest = core_forest and core_forest.getForestObject()
    if forest then forest:saveForest(); editor.forestDirty = false end
  end
end

-- Lua reload: save, and remove the transient preview objects (they are rebuilt from railroads.json).
local function onSerialize()
  if bakeJob then pcall(mgr.cancelBake, bakeJob) end -- a half-done bake can't be picked up again after a reload
  bakeQueue, bakeJob, bakeRun = {}, nil, {}
  pcall(mgr.save)
  mgr.clearAll()
  return {}
end

local function onClientEndMission()
  mgr.clearAll()
  bakeQueue, bakeJob, bakeRun = {}, nil, {}
end

M.onEditorGui = onEditorGui
M.onEditorInitialized = onEditorInitialized
M.onEditorBeforeSaveLevel = onEditorBeforeSaveLevel
M.onEditorAfterSaveLevel = onEditorAfterSaveLevel
M.onSerialize = onSerialize
M.onClientEndMission = onClientEndMission
-- for scripts and the console: queue railroads (ids) for baking, see what is running, cancel
M.queueBake = function(ids) for _, id in ipairs(ids) do bakeQueue[#bakeQueue + 1] = id end end
M.bakeState = function()
  if not bakeJob then return { running = false, queued = #bakeQueue, status = statusMsg } end
  local frac, txt = mgr.bakeProgress(bakeJob)
  return { running = true, queued = #bakeQueue, frac = frac, text = txt, status = statusMsg }
end
M.cancelBakes = function() cancelBakes() end

return M

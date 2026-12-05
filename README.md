# Railmaxxer: railroad tool for the BeamNG World Editor

Railmaxxer draws railroads the way Mesh Spline draws meshes. You click a spline on the ground and wooden ties appear live at US spacing. **Bake** then bends the 39 ft rail along the spline and writes the track into the level. Everything the track needs is copied into the level folder, so players who don't have this mod still see it.

## Install

1. Download **[railmaxxer.zip](https://github.com/snca1/railmaxxer/releases/latest/download/railmaxxer.zip)** from the [latest release](https://github.com/snca1/railmaxxer/releases/latest).
2. Drop the zip, still zipped, into `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\`.
3. Start BeamNG, or reload mods if it is already running.

To update, download the new `railmaxxer.zip` and let it overwrite the old one.

In the World Editor the tool sits on the edit-mode toolbar as **Railroad** (the track icon). Its window is **Railroad (Railmaxxer)**.

**From source:** copy `mod/` to `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\unpacked\railmaxxer`, or run `tools/deploy.ps1`, which mirrors it there. Remove the zip first so the two copies don't clash.

## Use

1. Click **New railroad**, or simply click the ground while no railroad is selected.
2. Click the ground to add nodes. Drag a node to move it, click the line to insert one, and press Del to remove the selected node. Ctrl+Z / Ctrl+Y undo and redo.
3. Alt switches to the gizmo: move nodes in 3D, or rotate a node to add superelevation (cant) in a curve.
4. While you edit:
   - ties show up live;
   - the rail heads are drawn as lines;
   - orange ticks mark the rail joints;
   - the window shows length, tie and panel counts, minimum radius / degree of curve and maximum grade, in amber or red when they are tight for real track.
5. Press **BAKE RAILROAD**, then save the level (Ctrl+S). A progress bar shows how far the bake is; **Cancel bake** stops it and puts the railroads back as they were (see [Baking](#baking)).
6. To change a baked railroad, select it, click **Edit railroad (unbake)**, edit, and bake again.

### Settings

| Section | What it does |
|---|---|
| Preset | US mainline (19.5" ties, the default), US branch line (21"), US industrial / yard (24"), Abandoned (uneven, 6% of ties missing). |
| Ties | Spacing in inches, along-track / sideways / skew jitter, missing ties %, colour variation, random seed. |
| Rails & track | Track height, rail length (39 ft default), even panels or exact length + closure rail, how baked ties are stored, rail and tie collision, ballast bed. |
| Shape & terrain | Keep on the ground (on by default), drop nodes to ground, smooth grade, reverse direction, rigid or free shape, follow terrain, and terraform a roadbed under the track. |
| Parallel track | Adds a second track left or right, at 14 ft centres by default (US double track). |
| Level files & clean up | Re-copy assets to the level, clean up unused baked rails, bake all railroads. |

### Keeping the track on the ground

Between two nodes the spline runs in a straight line, so over a dune, a bump or a bridge deck it would cut through the ground. **Keep on the ground** (Shape & terrain, on by default) lifts the track's height profile so:

- **On terrain** the ties are never more than half buried. The terrain is checked across the whole tie length, every metre along the track.
- **On objects** (bridge decks, mesh roads, platforms, any TSStatic with a top surface) the ties rest on top.

The lift is smooth (vertical curves of about 250 m radius), so the rails don't kink. It only ever raises the track: where the ground is lower, the track keeps its straight grade, as on a fill. The nodes themselves don't move; the window shows how far the track was raised.

What is not counted as ground:

- objects more than 2.5 m above the track, such as overpasses;
- objects shorter than 3 m along the track, such as fences, posts and kerbs;
- the tool's own ties and track.

An end joined to a turnout keeps the turnout's height and blends into the lift over 20 m.

The ground is sampled once and remembered. After you move terrain or objects under a track, click **Re-check ground**.

### Ballast and driving over the track

Baked track gets a gravel **ballast bed** (Rails & track > Ballast bed, on by default). It fills the space between and under the ties to just below the tie tops, and its shoulders slope down (1 : 1.5) until they meet the terrain or an object such as a bridge deck. Where the ground is far below, they stop 3 m down. The edit preview doesn't show it.

The collision is made for vehicles crossing or driving along the track:

- **Bed.** The bed's collision is a solid surface level with the rail base, across the whole tie length. Even where the track is raised off the ground, there are no gaps between ties for a tyre to drop into.
- **Rails.** Each rail collides as a smooth hump about 77 cm wide: the rail top at its real height, with 28° ramps down to the bed on both sides. The ramps carry on 15 cm below the bed, so a tyre node sliding along the bed meets a ramp instead of slipping under the hump's edge. A tyre's collision points are about 12 cm apart, so a bare 7.5 cm rail head slips in between them, and the tyre straddles the rail and wedges on it. Sharp rail edges also burst tyres. The hump avoids both, and tyres roll over the rails like a speed bump.
- **Ties.** With the bed on, ties don't collide: the bed covers them, and boxes under it would only give a stray tyre node something to catch on. Shoulder toes run about 27 cm into the ground, so dips between the 2 m cross-sections leave no gap under their edge.

Close up, a tyre crossing a rail rides slightly above the visible ballast, on the ramps. There is no flangeway in this collision, so it can't guide the flanged wheels of a train.

### Baking

A bake runs in two phases so the editor stays responsive and the graphics card isn't overloaded:

1. **Track shapes.** The rails are bent and written to files, eight 39 ft panels (about 95 m of track) per shape. No objects go into the scene yet.
2. **Placing objects.** The shapes, crossings and signs are added to the scene one at a time, about every 10 frames.

Each object added to the scene makes the renderer rebuild a GPU buffer for every object in the level. In a big level that buffer is over 100 MB, so adding objects quickly can run the graphics card out of memory and crash the game. That is why the tool merges panels and adds objects slowly. An 800 m railroad becomes about 9 objects plus one forest of ties.

**Cancel bake** removes everything the current bake added (objects, forest ties, and the files it wrote; files the game already loaded are deleted after the next restart), and unbakes railroads already finished in the same run (for example the other railroads of a junction group). The railroads are editable again afterwards. Reloading Lua during a bake cancels it the same way.

### How baked ties are stored

| Mode | Notes |
|---|---|
| **Forest items** (default) | Instanced, cheap to draw, tiny on disk. Each tie uses one of four weathering variants. You can also see them in the Forest Editor. |
| In rail panels | Ties are merged into the baked track shapes (two panels per shape). Colour can vary per tie, but the files are large (about 1.8 MB per 39 ft). |
| Separate objects | One TSStatic per tie, easy to nudge by hand, but many objects. They are added 40 at a time, so baking a long railroad takes a while; avoid this mode on long track in big levels. |

### Cleaning up old bakes

Every bake writes new track shape files (`rr_<id>_b<bake>_p<shape>.dae`), so an older bake stays valid until you save the level.

- **Clean up unused baked rails** lists the baked files that neither the current scene nor the saved level files use, and deletes them after you confirm.
- Files the game has loaded since it started (for example the previous bake you just replaced) are not deleted straight away. Deleting loaded shape files while the game runs makes it reload them, and deleting hundreds at once can hang the graphics driver and crash the game. These files go on a list (`pending_delete.json`) and are deleted the next time the level loads after a game restart, if nothing uses them then. **Cancel bake** works the same way.
- Don't delete baked files by hand while the game is running, for the same reason.
- Unbaking or deleting a railroad also removes its forest ties.

## Junctions (turnouts and crossovers)

Open the **Junctions & turnouts** section of the tool window.

| Action | How |
|---|---|
| **Add turnout...** | Click a spot on any track. A new branch railroad starts there through a turnout. The branch leaves on the side you point at and opens away from the camera; hold Shift to flip it. Esc or right-click cancels. |
| **Add crossover...** | Click a track beside a parallel one (for example one made with **Parallel track**). You get two turnouts joined by a short crossover track. |
| **Connect start / end to track** | Joins the selected railroad's free end to the nearest track (within 20 m) with a turnout. You can also drag an end node onto another track: let go within 1.5 m of it and it connects. |
| Slide | Drag the branch's pinned end node along the main track to move the turnout. |
| Detach | Click **Detach** in the junction list, or drag the pinned node more than 15 m sideways. |
| Size | Change the frog number per junction. |
| Points | Switch between lined for the main track and lined for the branch. |

**Sizes (frog number)**

| Size | Typical use |
|---|---|
| #8, #10 | Yards and industry. #10 is the default. |
| #15, #20 | Main lines: longer and faster. |

**What a junction builds**

- **Geometry.** The turnout follows AREMA-style geometry: straight switch points, a closure curve and the frog angle. On a curved main track it curves with it.
- **Branch track.** The branch is its own railroad. Its end node is pinned to the end of the turnout lead, so it leaves with the right heading.
- **Switch ties.**
  - Under the turnout, the main track's ties become long switch ties that carry both tracks.
  - Through a crossover they span both parallel tracks without a break.
  - Normal ties that would overlap them are dropped.
  - Each switch tie gets one tie plate per rail; rails closer than 30 cm share a plate.
- **Switch points.**
  - Each point rail starts as a thin blade (about 6 mm) lying against its stock rail.
  - Its field side is planed back to full width over the first few metres.
  - The closed point lies against the stock rail; the open one stands 4¾" clear at the tip.
- **Frog.**
  - The two closure rails run into the frog throat, bend out at the knuckle and become wing rails.
  - The wing rails flare at their ends.
  - The frog point (V) starts at a 16 mm nose; its two rails are planed where they meet.
  - 1⅞" flangeways run between the wing rails and the point, so wheels have a gap to pass through.
  - Rails near a junction are built from a finer copy of the rail (a ring every 16.5 cm) so the planing and bends stay smooth.
- **Guard rails.** 15 ft guard rails are placed opposite the frog, flared at the ends.

**Baking.** Railroads joined by junctions bake and unbake together. BAKE on any of them does the whole group.

**Limitations**

- There is no switch stand.
- The frog is two rails meeting, not a cast frog with a separate casting shape.
- Before baking, the rails show as lines and the ties as the real switch ties.

## Road crossings

Open the **Road crossings** section of the tool window.

1. Click **Add road crossing...**, then click the track where a road crosses it. A yellow outline shows where it will go. Esc or right-click cancels.
2. If a decal road crosses the track there, the crossing lines up with it: centred on the road, at the road's angle, as wide as the road plus 0.5 m each side. Otherwise it is square to the track and 8 m wide.
3. Adjust it in the list:

| Setting | What it does |
|---|---|
| Width | Width across the road (3 - 40 m). |
| Angle | Skew between the road and a line square to the track (-60° to 60°). |
| Approach ramps | Asphalt ramps from the panel edge down to the ground on both sides of the track (0 - 10 m, default 3 m; 0 turns them off). |
| Surface | Concrete panels (default), asphalt or timber planks. |
| Crossbuck signs | A RAILROAD CROSSING crossbuck on the right of each approach. |
| Fit to road | Lines the crossing up again with the decal road under it. |
| Delete / Go to | Removes the crossing, or moves the camera to it. |

**What a crossing builds**

- **Panels.**
  - The panels sit on the ties with their top 4 mm below the rail heads, so the road surface is flush with the rails.
  - A 2½" flangeway stays open on the gauge side of each rail.
  - The panels extend 0.6 m outside each rail, and their outer edges reach into the ground.
- **Ramps.** The asphalt ramps carry the road from the panels down to the terrain, so you don't have to raise the road or terrain to rail height.
- **Collision.** The panels and ramps have collision and are drivable. In the collision mesh the flangeways are only 38 mm deep, so tyres roll across them; you still see the full-depth gap.
- **Signs.**
  - The crossbucks are standard 48" x 9" blades on a galvanized post.
  - They stand 4.6 m from the track centre, 0.6 m beyond the edge of the crossing.
  - Each sign is placed on the terrain.

**How it is stored.** Each crossing is anchored to a point on the track, so it stays on its road when you reshape the railroad. When you join two railroads, their crossings carry over. A crossing bakes with its railroad into one shape (`baked/rr_<id>_b<bake>_x<k>.dae`), plus one TSStatic per sign.

## What goes into the level

```
levels/<level>/art/shapes/railmaxxer/
  rr_tie.dae, rr_rail_39ft.dae     straight assets (LODs + collision)
  rr_tie_v1..v4.dae                tie weathering variants (forest ties)
  rr_ltie_<len>.dae, rr_tieplate.dae   switch ties (by length in 10 cm steps) and their plates
  rr_crossbuck.dae, rr_crossbuck.color.png   crossbuck sign and its lettering
  main.materials.json              rr_rail_top (the shiny railhead), rr_crossbuck (the sign face), rr_ballast
  railroads.json                   the splines, so railroads stay editable
  pending_delete.json              old baked files to delete at the next level load (only while there are any)
  baked/*.dae                      bent track panels and road crossings
levels/<level>/art/forest/managedItemData.json   railmaxxer_tie_v1..v4, railmaxxer_ltie_*, railmaxxer_tieplate (written on level save)
levels/<level>/forest/railmaxxer_tie_*.forest4.json   tie instances (written on level save)
```

## Assets

| Asset | Details |
|---|---|
| Tie | 8'6" x 9" x 7" timber tie with tie plates and spikes. LODs: 228 / 36 / 12 triangles (`_a80 / _a25 / _a2`), box collision. |
| Rail | 39 ft (11.887 m), two 136 lb-class rails at standard gauge (4' 8½"), centred on the track. LODs: 1240 / 384 / 184 triangles (`_a300 / _a100 / _a2`), 208-triangle collision: a smooth 77 cm hump per rail (see Ballast and driving over the track). |
| Baked track shape | Bends the rail LODs along the spline, eight 39 ft panels per shape, with the ballast bed (cross-sections every 2 m, about 36 triangles per 39 ft per LOD, and the same in collision). About 218 KB per 39 ft with forest ties (1.8 MB with merged ties). |
| Crossbuck | US R15-1: two 48" x 9" blades (RAILROAD / CROSSING) on a 2⅜" galvanized post. LODs: 12 / 6 / 4-sided post (`_a200 / _a40 / _a6`), post collision. The lettering texture is rendered in Blender (Bahnschrift) at 1024 x 512. |

### Materials

| Surface | Material |
|---|---|
| Rail web, base and sides, tie plates, spikes | Stock `ind_metal_rust`, with vertex tint for the darker rail. |
| Ties | Stock `ut_bld_wood_old`, with vertex tint. |
| Lowest LOD | Stock `lod_vertcol`. |
| Railhead (crown and gauge corner) | `rr_rail_top`, custom: polished steel, metallic 1, roughness 0.22. |
| Crossing panels | Stock `m_concrete_plain_01`, `m_asphalt_new_01` (also the ramps) or `ut_bld_wood_old`. |
| Ballast bed | `rr_ballast`, custom, using the stock gravel textures of `m_dirt_road_gravels` (opaque, ground model `GRAVEL`). |
| Crossbuck face | `rr_crossbuck`, custom: `rr_crossbuck.color.png`, roughness 0.45. |
| Crossbuck back and post | Stock `metal_galvanized`. |

Stock materials ship no texture files. The crossbuck lettering is the only texture the tool copies into the level.

### Built in Blender

Source files are `blender/rr_tie.blend` and `blender/rr_rail_39ft.blend`. `tools/rr_build.py` rebuilds both assets and exports the DAEs and the mesh data the baker reads.

`tools/rr_rail_collision.py` writes the rail collision (into `rail_meshdata.json` and `rr_rail_39ft.dae`) without Blender, and owns its profile. Run it after a rebuild with `rr_build.py`, which exports only a placeholder rail-shaped collision.

`tools/rr_crossbuck_texture.py` renders the crossbuck lettering texture. The tool builds the crossbuck mesh and the crossing panels itself (`crossing.lua`).

### Not included

- **A baked dirt layer.** The look comes from stock rust and old wood plus tie colour variation.

# Railmaxxer asset builder (run inside Blender through exec).
#   exec(open(r"<project>/tools/rr_build.py", encoding="utf-8").read())
#   build_tie()    -> rr_tie model  (tie_a80 / tie_a25 / tie_a2 + Colmesh-1)
#   build_rail()   -> rr_rail_39ft  (rail_a300 / rail_a100 / rail_a2 + Colmesh-1)
#   export_meshdata(path, key)       -> writes the LOD + collision mesh data the in-game baker bends
#
# Conventions shared with the Lua tool (lua/ge/extensions/editor/railroadTool/*):
#   +Y = along the track, +X = right, +Z = up. Origin = track centreline at the TOP OF THE TIE (z = 0).
#   Ties hang below z = 0, tie plates sit on z = 0, the rail base sits on the plates (z = PLATE_T).
#   The rail asset is centred on y = 0 (y in [-L/2, +L/2]).
import bpy, bmesh, math, json, os
from mathutils import Vector

IN, FT = 0.0254, 0.3048
D = dict(
    gauge=56.5 * IN,          # US standard gauge 4' 8.5"
    head_w=0.0746,            # 136RE head width 2-15/16"
    rail_h=0.1857,            # 136RE height 7-5/16"
    base_w=0.1524,            # 136RE base 6"
    web_t=0.0175,
    plate_t=0.019,            # 3/4" tie plate
    plate_x=14 * IN,          # 14" across the track
    plate_y=7.75 * IN,        # 7-3/4" along the track
    shoulder_w=0.016, shoulder_h=0.012,
    tie_l=8.5 * FT, tie_w=9 * IN, tie_h=7 * IN,   # 7" x 9" x 8'6" mainline crosstie
    rail_len=39 * FT,         # standard US jointed rail length
    rail_segs=12,
)
D['rail_x'] = D['gauge'] / 2 + D['head_w'] / 2   # rail centreline offset from track centre

TINT_WOOD = "#4b4239"   # weathered creosote tie
TINT_RAIL = "#57402f"   # rusty rail web / base
TINT_PLATE = "#4a3528"  # tie plates and spikes
WOOD_MAT, RUST_MAT, TOP_MAT = "ut_bld_wood_old", "ind_metal_rust", "rr_rail_top"

# 136RE-like half profile (x from rail centre, z from rail base), bottom centre -> top centre.
PROFILE_HI = [(0, 0), (0.0762, 0), (0.0762, 0.011), (0.030, 0.027), (0.0125, 0.038), (0.0087, 0.050),
              (0.0087, 0.118), (0.0135, 0.131), (0.0373, 0.139), (0.0373, 0.170), (0.0345, 0.1805),
              (0.024, 0.1848), (0, 0.1857)]
PROFILE_MID = [(0, 0), (0.0762, 0), (0.0762, 0.012), (0.0087, 0.045), (0.0087, 0.125), (0.0373, 0.139),
               (0.0373, 0.176), (0, 0.1857)]
PROFILE_LO = [(0, 0), (0.07, 0), (0.0087, 0.06), (0.0087, 0.13), (0.037, 0.14), (0.037, 0.1857), (0, 0.1857)]
# Collision: tools/rr_rail_collision.py owns the collision profile (a wide hump per rail) and writes it into the
# exported files; run it after a rebuild. This symmetric rail-shaped profile is only the Blender placeholder.
PROFILE_COL = [(0, 0), (0.0762, 0), (0.0762, 0.012), (0.0373, 0.050), (0.0373, 0.1857), (0, 0.1857)]


def ring_from_half(half):
    """Full closed ring (x, z) from a half profile that starts on the bottom axis and ends on the top axis."""
    right = list(half)
    left = [(-x, z) for (x, z) in reversed(half[1:-1])]
    return right + left


# ---------------------------------------------------------------- scene / tree helpers
def model_collection(name):
    col = bpy.data.collections.get(name)
    if col is None:
        col = bpy.data.collections.new(name)
        bpy.context.scene.collection.children.link(col)
    return col


def tree(colname):
    col = model_collection(colname)
    base = bpy.data.objects.get('base00')
    if base is None:
        base = bpy.data.objects.new('base00', None); col.objects.link(base)
    start = bpy.data.objects.get('start01')
    if start is None:
        start = bpy.data.objects.new('start01', None); col.objects.link(start)
        start.parent = base
    if bpy.data.objects.get('collision-1') is None:
        c = bpy.data.objects.new('collision-1', None); col.objects.link(c); c.parent = base
    return col, base, start


def mat(name):
    m = bpy.data.materials.get(name)
    if m is None:
        m = oem_use(name) if name != TOP_MAT else None
    if m is None and name == TOP_MAT:
        m = bpy.data.materials.new(TOP_MAT)
        m.use_nodes = True
        bsdf = m.node_tree.nodes.get('Principled BSDF')
        bsdf.inputs['Base Color'].default_value = (0.60, 0.60, 0.62, 1.0)
        bsdf.inputs['Metallic'].default_value = 1.0
        bsdf.inputs['Roughness'].default_value = 0.22
    return m


def new_obj(name, bm, mats, col, start):
    old = bpy.data.objects.get(name)
    if old is not None:
        me_old = old.data; bpy.data.objects.remove(old); bpy.data.meshes.remove(me_old)
    me = bpy.data.meshes.new(name)
    bm.to_mesh(me); bm.free()
    for m in mats:
        me.materials.append(m)
    ob = bpy.data.objects.new(name, me)
    col.objects.link(ob)
    ob.parent = start
    ob.matrix_parent_inverse = start.matrix_world.inverted()
    return ob


def sharpen(bm, deg=30.0):
    lim = math.radians(deg)
    for f in bm.faces:
        f.smooth = True
    for e in bm.edges:
        if len(e.link_faces) != 2:
            e.smooth = False
        else:
            e.smooth = e.link_faces[0].normal.angle(e.link_faces[1].normal, 0.0) < lim


def box_uv(bm, uvl, rep=2.0, along='x', u_off=0.0):
    """Box-project UVs at `rep` metres per repeat; `along` is the axis the grain / texture U follows."""
    for f in bm.faces:
        n = f.normal
        ax = max(range(3), key=lambda i: abs(n[i]))
        for l in f.loops:
            p = l.vert.co
            if along == 'x':
                if ax == 0: u, v = p.y, p.z
                elif ax == 1: u, v = p.x, p.z
                else: u, v = p.x, p.y
            else:  # along y
                if ax == 0: u, v = p.y, p.z
                elif ax == 1: u, v = p.x, p.z
                else: u, v = p.y, p.x
            l[uvl].uv = (u / rep + u_off, v / rep)


def add_box(bm, lo, hi, mat_index=0):
    (x0, y0, z0), (x1, y1, z1) = lo, hi
    vs = [bm.verts.new(c) for c in ((x0, y0, z0), (x1, y0, z0), (x1, y1, z0), (x0, y1, z0),
                                     (x0, y0, z1), (x1, y0, z1), (x1, y1, z1), (x0, y1, z1))]
    idx = [(0, 3, 2, 1), (4, 5, 6, 7), (0, 1, 5, 4), (1, 2, 6, 5), (2, 3, 7, 6), (3, 0, 4, 7)]
    fs = [bm.faces.new([vs[i] for i in q]) for q in idx]
    for f in fs: f.material_index = mat_index
    return vs, fs


def extrude_profile_y(bm, ring_xz, y0, y1, x_off=0.0, z_off=0.0, mat_index=0, segs=1, side_mats=None):
    """Closed prism: ring (x,z) swept along Y from y0 to y1 in `segs` sections. Caps are n-gons (triangulated later).
    side_mats(i) -> material index for the side face that starts at ring vertex i (optional)."""
    n = len(ring_xz)
    rings = []
    for k in range(segs + 1):
        y = y0 + (y1 - y0) * k / segs
        rings.append([bm.verts.new((x + x_off, y, z + z_off)) for (x, z) in ring_xz])
    for k in range(segs):
        a, b = rings[k], rings[k + 1]
        for i in range(n):
            j = (i + 1) % n
            f = bm.faces.new((a[i], a[j], b[j], b[i]))
            f.material_index = side_mats(i) if side_mats else mat_index
    c0 = bm.faces.new(list(reversed(rings[0]))); c0.material_index = mat_index
    c1 = bm.faces.new(rings[-1]); c1.material_index = mat_index
    return rings


def finish_bm(bm):
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=1e-6)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bmesh.ops.triangulate(bm, faces=[f for f in bm.faces if len(f.verts) > 4], quad_method='BEAUTY', ngon_method='BEAUTY')
    bm.normal_update()


def mesh_check(ob):
    bm = bmesh.new(); bm.from_mesh(ob.data)
    nm = sum(1 for e in bm.edges if not e.is_manifold)
    bd = sum(1 for e in bm.edges if e.is_boundary)
    za = sum(1 for f in bm.faces if f.calc_area() < 1e-9)
    vol = bm.calc_volume(signed=True)
    tris = sum(len(f.verts) - 2 for f in bm.faces)
    bm.free()
    return dict(tris=tris, nonmanifold=nm, boundary=bd, zero_area=za, volume=round(vol, 6))


# ---------------------------------------------------------------- tie
def _tie_body(bm, uvl, bevel, mat_index=0):
    L, W, H = D['tie_l'], D['tie_w'], D['tie_h']
    res = bmesh.ops.create_cube(bm, size=1.0)
    vs = res['verts']
    for v in vs:
        v.co.x *= L; v.co.y *= W; v.co.z = (v.co.z + 0.5) * H - H   # z in [-H, 0]
    if bevel > 0:
        edges = list({e for v in vs for e in v.link_edges})
        bmesh.ops.bevel(bm, geom=edges, offset=bevel, segments=1, affect='EDGES', profile=0.5)
    for f in bm.faces:
        f.material_index = mat_index


def _plate(bm, cx, mat_index, shoulders=True):
    a, t = D['plate_x'] / 2, D['plate_t']
    si, sw, hs = D['base_w'] / 2 + 0.002, D['shoulder_w'], D['shoulder_h']
    if shoulders:
        ring = [(-a, 0), (a, 0), (a, t), (si + sw, t), (si + sw, t + hs), (si, t + hs), (si, t), (-si, t),
                (-si, t + hs), (-si - sw, t + hs), (-si - sw, t), (-a, t)]
    else:
        ring = [(-a, 0), (a, 0), (a, t), (-a, t)]
    extrude_profile_y(bm, ring, -D['plate_y'] / 2, D['plate_y'] / 2, x_off=cx, mat_index=mat_index)


def _spikes(bm, cx, mat_index):
    t, hs = D['plate_t'], D['shoulder_h']
    xs = D['base_w'] / 2 + 0.002 + D['shoulder_w'] / 2           # over the shoulder
    for sx in (-1, 1):
        for sy in (-1, 1):
            x = cx + sx * (xs - 0.004)                           # nudge toward the rail so the head laps the flange
            y = sy * 0.055
            add_box(bm, (x - 0.015, y - 0.012, t + hs), (x + 0.015, y + 0.012, t + hs + 0.011), mat_index)


def build_tie():
    col, base, start = tree('rr_tie')
    wood, rust, vc = mat(WOOD_MAT), mat(RUST_MAT), oem_use('lod_vertcol')
    out = {}
    # LOD0: bevelled tie, double-shoulder plates, 8 spike heads
    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _tie_body(bm, uvl, 0.008, 0)
    for cx in (-D['rail_x'], D['rail_x']):
        _plate(bm, cx, 1, True); _spikes(bm, cx, 1)
    finish_bm(bm); box_uv(bm, uvl, 2.0, 'x'); sharpen(bm)
    out['tie_a80'] = new_obj('tie_a80', bm, [wood, rust], col, start)
    # LOD1: plain tie box + flat plates
    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _tie_body(bm, uvl, 0.0, 0)
    for cx in (-D['rail_x'], D['rail_x']):
        _plate(bm, cx, 1, False)
    finish_bm(bm); box_uv(bm, uvl, 2.0, 'x'); sharpen(bm)
    out['tie_a25'] = new_obj('tie_a25', bm, [wood, rust], col, start)
    # LOD2: one box, vertex colour
    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _tie_body(bm, uvl, 0.0, 0)
    finish_bm(bm); box_uv(bm, uvl, 2.0, 'x'); sharpen(bm)
    out['tie_a2'] = new_obj('tie_a2', bm, [vc], col, start)
    # Collision: the tie body (plates and spikes sit under the rails)
    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _tie_body(bm, uvl, 0.0, 0)
    finish_bm(bm)
    out['Colmesh-1'] = new_obj('Colmesh-1', bm, [wood], col, start)
    out['Colmesh-1'].display_type = 'WIRE'
    return {k: mesh_check(v) for k, v in out.items()}


# ---------------------------------------------------------------- rail
def _rail_side_mats(ring, gauge_sign, top_z, corner=True):
    """Side faces on the running surface (and the gauge corner) get material 1 (shiny); the rest 0 (rust)."""
    n = len(ring)
    def f(i):
        (x0, z0), (x1, z1) = ring[i], ring[(i + 1) % n]
        if z0 >= top_z and z1 >= top_z:
            return 1
        if corner and min(z0, z1) >= 0.165 and (x0 * gauge_sign > 0.02 and x1 * gauge_sign > 0.02):
            return 1          # gauge corner, polished by wheel flanges
        return 0
    return f


def _rails(bm, half, segs, top_z, corner, mat_rust=0, mat_top=1, vertcol=False):
    ring = ring_from_half(half)
    L = D['rail_len']
    for side in (-1, 1):
        cx = side * D['rail_x']
        gauge_sign = -side      # the gauge face looks toward the track centre
        sm = _rail_side_mats(ring, gauge_sign, top_z, corner) if not vertcol else None
        extrude_profile_y(bm, ring, -L / 2, L / 2, x_off=cx, z_off=D['plate_t'], mat_index=mat_rust,
                          segs=segs, side_mats=sm)


def rail_uv(bm, uvl):
    """U along the rail (2 m per repeat), V around the profile."""
    for f in bm.faces:
        n = f.normal
        for l in f.loops:
            p = l.vert.co
            if abs(n.y) > 0.9:   # end caps
                l[uvl].uv = (p.x / 2.0, p.z / 2.0)
            else:
                l[uvl].uv = ((p.y + D['rail_len'] / 2) / 2.0, (abs(p.x - math.copysign(D['rail_x'], p.x)) + p.z) / 2.0)


def build_rail():
    col, base, start = tree('rr_rail_39ft')
    rust, top, vc = mat(RUST_MAT), mat(TOP_MAT), oem_use('lod_vertcol')
    out = {}
    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _rails(bm, PROFILE_HI, D['rail_segs'], 0.180, True)
    finish_bm(bm); rail_uv(bm, uvl); sharpen(bm, 35.0)
    out['rail_a300'] = new_obj('rail_a300', bm, [rust, top], col, start)

    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _rails(bm, PROFILE_MID, D['rail_segs'] // 2, 0.176, False)
    finish_bm(bm); rail_uv(bm, uvl); sharpen(bm, 35.0)
    out['rail_a100'] = new_obj('rail_a100', bm, [rust, top], col, start)

    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _rails(bm, PROFILE_LO, D['rail_segs'] // 4, 0.185, False, vertcol=True)
    finish_bm(bm); rail_uv(bm, uvl); sharpen(bm, 35.0)
    out['rail_a2'] = new_obj('rail_a2', bm, [vc], col, start)

    bm = bmesh.new(); uvl = bm.loops.layers.uv.new('UVMap')
    _rails(bm, PROFILE_COL, D['rail_segs'], 99.0, False)
    finish_bm(bm)
    out['Colmesh-1'] = new_obj('Colmesh-1', bm, [rust], col, start)
    out['Colmesh-1'].display_type = 'WIRE'
    return {k: mesh_check(v) for k, v in out.items()}


# ---------------------------------------------------------------- vertex colour LODs
def _hex_lin(h):
    h = h.lstrip('#'); c = [int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    return [x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4 for x in c]


def fill_vertcol(ob, face_lin_fn):
    me = ob.data
    attr = me.color_attributes.get('Col') or me.color_attributes.new('Col', 'BYTE_COLOR', 'CORNER')
    me.color_attributes.active_color = attr
    me.color_attributes.render_color_index = list(me.color_attributes).index(attr)
    for poly in me.polygons:
        c = face_lin_fn(ob, poly)
        for li in poly.loop_indices:
            attr.data[li].color = (c[0], c[1], c[2], 1.0)


# ---------------------------------------------------------------- mesh data for the in-game baker
def _obj_parts(ob):
    """Per material: unique (pos, normal, uv, colour) vertices + triangle indices, Blender winding (CCW)."""
    me = ob.data
    me.calc_loop_triangles()
    cn = me.corner_normals
    uvd = me.uv_layers.active.data if me.uv_layers.active else None
    cattr = me.color_attributes.get('Col')
    parts = {}
    for lt in me.loop_triangles:
        mi = lt.material_index
        mname = me.materials[mi].get('bng_mapTo') or me.materials[mi].name if me.materials else 'default'
        P = parts.setdefault(mi, {'material': mname, 'v': [], 'n': [], 'uv': [], 'c': [], 'i': [], '_map': {}})
        for li in lt.loops:
            vi = me.loops[li].vertex_index
            co = me.vertices[vi].co
            n = cn[li].vector
            uv = uvd[li].uv if uvd else (0.0, 0.0)
            c = cattr.data[li].color_srgb if cattr else (1.0, 1.0, 1.0, 1.0)
            key = (round(co.x, 5), round(co.y, 5), round(co.z, 5), round(n.x, 3), round(n.y, 3), round(n.z, 3),
                   round(uv[0], 4), round(uv[1], 4), round(c[0], 3), round(c[1], 3), round(c[2], 3))
            idx = P['_map'].get(key)
            if idx is None:
                idx = len(P['v']) // 3
                P['_map'][key] = idx
                P['v'] += [round(co.x, 5), round(co.y, 5), round(co.z, 5)]
                P['n'] += [round(n.x, 4), round(n.y, 4), round(n.z, 4)]
                P['uv'] += [round(uv[0], 5), round(uv[1], 5)]
                P['c'] += [round(c[0], 4), round(c[1], 4), round(c[2], 4)]
            P['i'].append(idx)
    out = []
    for mi in sorted(parts):
        P = parts[mi]; del P['_map']; out.append(P)
    return out


def export_meshdata(key, lod_names, col_name='Colmesh-1'):
    """Mesh data dict for one model: {'lods':[{'size':S,'parts':[...]}], 'col':[...]}"""
    lods = []
    for nm in lod_names:
        ob = bpy.data.objects[nm]
        size = int(nm.rsplit('_a', 1)[1])
        lods.append({'size': size, 'parts': _obj_parts(ob)})
    col = _obj_parts(bpy.data.objects[col_name])
    for p in col:
        p.pop('uv', None); p.pop('c', None)
    return {'key': key, 'lods': lods, 'col': col}

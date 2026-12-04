# Writes the rail collision mesh (both rails of the 39 ft panel) into:
#   mod/railmaxxer_assets/rail_meshdata.json   'col' part, which the in-game baker bends along the track
#   mod/railmaxxer_assets/rr_rail_39ft.dae     Colmesh-1 of the straight asset
# without Blender. tools/rr_build.py uses the same profile (PROFILE_COL), so a full rebuild gives the same result.
#
# The collision profile is a wide, smooth hump per rail, not the rail's own shape. BeamNG tyres collide only through
# their nodes, which on a big tyre are ~12 cm apart: a 7.5 cm rail head slips in between two nodes, the tyre straddles
# the rail and wedges on it ("sucked into the mesh"), and sharp edges (a rail head corner, a flangeway step) cut tyres
# that run along them, which deflates them. So each rail's collision is the head top at its real height with 28-degree
# ramps down to the ballast bed on both sides: ~0.85 m wide, no vertical faces, no sharp corners. (No flangeway: wheel
# flanges of a train would not be guided. The ballast bed in baker.lua is level with the rail base, under the humps.)
#
# Run: python tools/rr_rail_collision.py
import json
import math
import os
import re

IN, FT = 0.0254, 0.3048
GAUGE, HEAD_W, PLATE_T = 56.5 * IN, 0.0746, 0.019
RAIL_X = GAUGE / 2 + HEAD_W / 2
RAIL_LEN, SEGS = 39 * FT, 12
HEAD_HALF, RAIL_H = 0.0373, 0.1857          # rail head half width, rail height above its base
RAMP = 0.35                                 # ramp run from the rail top down to the base (28 degrees)
SINK = 0.15                                 # the ramps carry on this far below the rail base (= the ballast bed top)
TOE = HEAD_HALF + RAMP * (RAIL_H + SINK) / RAIL_H
# profile ring, x from the rail centre toward the gauge side (mirrored per rail), z from the rail base.
# The hump reaches below the bed: a tyre node sliding on the bed (pressed a few mm into it under load) meets the ramp
# instead of slipping under the hump's lower edge into it.
PROFILE_COL = [
    (-TOE, -SINK),
    (TOE, -SINK),
    (HEAD_HALF, RAIL_H),
    (-HEAD_HALF, RAIL_H),
]
CAP_CENTRE = (0.0, 0.0)  # every corner of the profile is visible from here (checked in build)

HERE = os.path.dirname(os.path.abspath(__file__))
ASSETS = os.path.join(HERE, '..', 'mod', 'railmaxxer_assets')


def ring_from_half(half):
    return list(half) + [(-x, z) for (x, z) in reversed(half[1:-1])]


def sub(a, b): return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def cross(a, b): return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def dot(a, b): return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def norm(a):
    l = math.sqrt(dot(a, a)) or 1.0
    return (a[0] / l, a[1] / l, a[2] / l)


def build():
    """Flat-shaded triangles: list of (p0, p1, p2, normal), facing outward."""
    tris = []

    def add(a, b, c):
        tris.append((a, b, c, norm(cross(sub(b, a), sub(c, a)))))

    for side in (-1, 1):
        cx = side * RAIL_X
        g = -side  # the gauge side of this rail points toward the track centre
        ring = [(g * x, z) for (x, z) in PROFILE_COL]
        n = len(ring)
        # orientation of the ring in the x-z plane (x right, z up): positive area = counter-clockwise
        area = sum(ring[i][0] * ring[(i + 1) % n][1] - ring[(i + 1) % n][0] * ring[i][1] for i in range(n))
        ccw = area > 0
        c2 = (g * CAP_CENTRE[0], CAP_CENTRE[1])
        for i in range(n):  # the fan centre must see every edge from the same side (star-shaped profile)
            a, b = ring[i], ring[(i + 1) % n]
            cr = (a[0] - c2[0]) * (b[1] - c2[1]) - (a[1] - c2[1]) * (b[0] - c2[0])
            assert (cr > 0) == ccw and abs(cr) > 1e-9, 'cap centre does not see edge %d' % i
        zc = PLATE_T + CAP_CENTRE[1]
        rings = []
        for k in range(SEGS + 1):
            y = -RAIL_LEN / 2 + RAIL_LEN * k / SEGS
            rings.append([(round(cx + x, 5), round(y, 5), round(PLATE_T + z, 5)) for (x, z) in ring])
        for k in range(SEGS):
            a, b = rings[k], rings[k + 1]
            for i in range(n):
                j = (i + 1) % n
                if ccw:
                    add(a[i], b[j], a[j]); add(a[i], b[i], b[j])
                else:
                    add(a[i], a[j], b[j]); add(a[i], b[j], b[i])
        for r, first in ((rings[0], True), (rings[-1], False)):  # end caps, fanned from a centre point
            ctr = (round(cx + c2[0], 5), r[0][1], round(zc, 5))
            for i in range(n):
                p, q = r[i], r[(i + 1) % n]
                if ccw == first:
                    add(ctr, p, q)
                else:
                    add(ctr, q, p)
    return tris


def write_meshdata(tris):
    path = os.path.join(ASSETS, 'rail_meshdata.json')
    d = json.load(open(path, encoding='utf-8'))
    v, nrm, idx = [], [], []
    for (a, b, c, nn) in tris:
        for p in (a, b, c):
            idx.append(len(v) // 3)
            v.extend(p)
            nrm.extend(round(x, 5) for x in nn)
    mat = d['col'][0].get('material', 'ind_metal_rust') if d.get('col') else 'ind_metal_rust'
    d['col'] = [{'material': mat, 'v': v, 'n': nrm, 'i': idx}]
    with open(path, 'w', encoding='utf-8') as f:
        json.dump(d, f, separators=(',', ':'))
    return len(tris)


def write_dae(tris):
    path = os.path.join(ASSETS, 'rr_rail_39ft.dae')
    s = open(path, encoding='utf-8').read()
    m = re.search(r'<geometry id="Colmesh-1-mesh".*?</geometry>', s, re.S)
    mat = re.search(r'<triangles material="([^"]+)"', m.group(0)).group(1)
    pos, pidx = [], {}
    nrms = []
    p_out = []
    for (a, b, c, nn) in tris:
        ni = len(nrms)
        nrms.append(nn)
        for p in (a, b, c):
            if p not in pidx:
                pidx[p] = len(pos)
                pos.append(p)
            p_out += [pidx[p], ni]
    f = lambda x: ('%.5f' % x).rstrip('0').rstrip('.') if x != 0 else '0'
    pa = ' '.join(f(c) for p in pos for c in p)
    na = ' '.join(f(c) for p in nrms for c in p)
    geo = (
        '<geometry id="Colmesh-1-mesh" name="Colmesh-1"><mesh>\n'
        '<source id="Colmesh-1-mesh-positions"><float_array id="Colmesh-1-mesh-positions-array" count="%d">%s</float_array>'
        '<technique_common><accessor source="#Colmesh-1-mesh-positions-array" count="%d" stride="3">'
        '<param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>\n'
        '<source id="Colmesh-1-mesh-normals"><float_array id="Colmesh-1-mesh-normals-array" count="%d">%s</float_array>'
        '<technique_common><accessor source="#Colmesh-1-mesh-normals-array" count="%d" stride="3">'
        '<param name="X" type="float"/><param name="Y" type="float"/><param name="Z" type="float"/></accessor></technique_common></source>\n'
        '<vertices id="Colmesh-1-mesh-vertices"><input semantic="POSITION" source="#Colmesh-1-mesh-positions"/></vertices>\n'
        '<triangles material="%s" count="%d">'
        '<input semantic="VERTEX" source="#Colmesh-1-mesh-vertices" offset="0"/>'
        '<input semantic="NORMAL" source="#Colmesh-1-mesh-normals" offset="1"/>'
        '<p>%s</p></triangles>\n</mesh></geometry>'
    ) % (len(pos) * 3, pa, len(pos), len(nrms) * 3, na, len(nrms), mat, len(tris), ' '.join(map(str, p_out)))
    s = s[:m.start()] + geo + s[m.end():]
    with open(path, 'w', encoding='utf-8') as fh:
        fh.write(s)


def check(tris):
    """Closed and outward: every edge used once each way, positive volume."""
    edges = {}
    vol = 0.0
    for (a, b, c, _) in tris:
        for u, w in ((a, b), (b, c), (c, a)):
            edges[(u, w)] = edges.get((u, w), 0) + 1
        vol += dot(a, cross(b, c)) / 6
    open_e = sum(1 for (u, w) in edges if (w, u) not in edges)
    dup = sum(n - 1 for n in edges.values() if n > 1)
    return open_e, dup, vol


if __name__ == '__main__':
    t = build()
    o, dup, vol = check(t)
    print('triangles %d, open edges %d, duplicate edges %d, volume %.4f m3' % (len(t), o, dup, vol))
    assert o == 0 and dup == 0 and vol > 0
    write_meshdata(t)
    write_dae(t)
    print('wrote rail_meshdata.json col and rr_rail_39ft.dae Colmesh-1')

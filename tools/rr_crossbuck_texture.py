# Renders the crossbuck lettering texture (mod/railmaxxer_assets/rr_crossbuck.color.png) in Blender.
# Run it in Blender's Python console or with: blender --background --python tools/rr_crossbuck_texture.py
# It works in a temporary scene and removes it again; nothing is saved to the open .blend file.
#
# Layout (1024 x 512, 48" x 9" blades at 21.33 px/in): RAILROAD in rows 0-191, CROSSING in rows 192-383, rest white.
# The crossbuck mesh (crossing.lua) maps the blades to v 0.625-1.0 and 0.25-0.625.
import os
import bmesh
import bpy

HERE = os.path.dirname(os.path.abspath(__file__)) if '__file__' in globals() else os.getcwd()
OUT = os.path.join(HERE, '..', 'mod', 'railmaxxer_assets', 'rr_crossbuck.color.png')
FONT = r'C:\Windows\Fonts\bahnschrift.ttf'


def main():
    win = bpy.context.window
    orig = win.scene if win else None
    sc = bpy.data.scenes.new('crossbuck_tex')
    if win:
        win.scene = sc

    def rect(name, w, h, x, y, z, col):
        me = bpy.data.meshes.new(name)
        bm = bmesh.new()
        vs = [bm.verts.new((x - w / 2, y - h / 2, z)), bm.verts.new((x + w / 2, y - h / 2, z)),
              bm.verts.new((x + w / 2, y + h / 2, z)), bm.verts.new((x - w / 2, y + h / 2, z))]
        bm.faces.new(vs)
        bm.to_mesh(me)
        bm.free()
        o = bpy.data.objects.new(name, me)
        o.color = col
        sc.collection.objects.link(o)
        return o

    font = bpy.data.fonts.load(FONT)
    texts = []
    for k, (word, yc) in enumerate((('RAILROAD', 7.5), ('CROSSING', -1.5))):
        rect('frame%d' % k, 47.5, 8.5, 0, yc, 0.0, (0, 0, 0, 1))     # black border
        rect('field%d' % k, 46.75, 7.75, 0, yc, 0.01, (1, 1, 1, 1))  # white field
        cu = bpy.data.curves.new('t%d' % k, 'FONT')
        cu.body, cu.font = word, font
        cu.align_x, cu.align_y = 'CENTER', 'CENTER'
        cu.size, cu.space_character = 8.0, 1.08
        o = bpy.data.objects.new('t%d' % k, cu)
        o.color = (0, 0, 0, 1)
        o.location = (0, yc, 0.02)
        sc.collection.objects.link(o)
        texts.append((o, yc))

    dg = bpy.context.evaluated_depsgraph_get()
    dg.update()
    for o, yc in texts:  # letters 5.6" tall, at most 42" wide, centred on the blade
        ev = o.evaluated_get(dg)
        me = ev.to_mesh()
        xs = [v.co.x for v in me.vertices]
        ys = [v.co.y for v in me.vertices]
        w, h = max(xs) - min(xs), max(ys) - min(ys)
        cx, cy = (max(xs) + min(xs)) / 2, (max(ys) + min(ys)) / 2
        ev.to_mesh_clear()
        sy = 5.6 / h
        sx = min(sy, 42.0 / w)
        o.scale = (sx, sy, 1)
        o.location = (-cx * sx, yc - cy * sy, 0.02)

    cam_d = bpy.data.cameras.new('cam')
    cam_d.type, cam_d.ortho_scale = 'ORTHO', 48.0
    cam = bpy.data.objects.new('cam', cam_d)
    cam.location = (0, 0, 10)
    sc.collection.objects.link(cam)
    sc.camera = cam
    world = bpy.data.worlds.new('w')
    world.color = (1, 1, 1)
    sc.world = world
    sc.render.engine = 'BLENDER_WORKBENCH'
    sc.display.shading.light, sc.display.shading.color_type = 'FLAT', 'OBJECT'
    sc.display.render_aa = '32'
    sc.view_settings.view_transform = 'Standard'
    sc.render.resolution_x, sc.render.resolution_y, sc.render.resolution_percentage = 1024, 512, 100
    sc.render.image_settings.file_format, sc.render.image_settings.color_mode = 'PNG', 'RGB'
    sc.render.filepath = os.path.abspath(OUT)
    bpy.ops.render.render(write_still=True, scene=sc.name)

    if win and orig:
        win.scene = orig
    for o in list(sc.collection.objects):
        bpy.data.objects.remove(o)
    bpy.data.scenes.remove(sc)
    print('wrote', os.path.abspath(OUT))


main()

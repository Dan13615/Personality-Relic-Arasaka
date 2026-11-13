# Ajoute un squelette (armature) au modèle 3D de Capri, calcule les poids, et la met debout de face.
# Enregistre aussi palette.png (les couleurs du modèle) et capri_poses.json (sa pose flottante d'origine).
# Lancer (plus simple : ./Scripts/build-3d.sh) :
#   Blender -b --factory-startup --python-exit-code 1 --python rig.py -- <modele.glb> <sortie.blend>
import bpy, bmesh, sys, os, mathutils
from mathutils import Vector as V
src, out = sys.argv[sys.argv.index('--')+1:][:2]

for o in list(bpy.data.objects): bpy.data.objects.remove(o)
bpy.ops.import_scene.gltf(filepath=src)
mesh = [o for o in bpy.data.objects if o.type == 'MESH'][0]
out_dir = os.path.dirname(os.path.abspath(out))

# La palette de couleurs, rangée dans le modèle (image « Untitled-1 ») : on l'enregistre telle quelle
# (octets d'origine) pour l'app, qui la plaque sur le modèle 3D (voir Model3D.swift).
palette = bpy.data.images.get("Untitled-1")
if palette is None or palette.packed_file is None:
    raise RuntimeError("palette introuvable dans le modèle (image « Untitled-1 »)")
with open(os.path.join(out_dir, "palette.png"), "wb") as f:
    f.write(palette.packed_file.data)
mesh.name = "Capri"

# Articulations (mètres). Capri regarde vers -Y ; sa droite (.R) est du côté -X.
B = {
 # nom: (tête, queue, parent)
 "root":       ((-0.10, 0.06, 0.00), (-0.10, 0.06, 0.30), None),
 "hips":       ((-0.09, 0.08, 0.86), (-0.08, 0.07, 1.02), "root"),
 "spine":      ((-0.08, 0.07, 1.02), (-0.08, 0.05, 1.22), "hips"),
 "chest":      ((-0.08, 0.05, 1.22), (-0.09, 0.02, 1.40), "spine"),
 "neck":       ((-0.09, 0.02, 1.40), (-0.12,-0.02, 1.49), "chest"),
 "head":       ((-0.12,-0.02, 1.49), (-0.12,-0.02, 1.85), "neck"),
 "hair":       ((-0.08, 0.05, 1.75), (-0.02, 0.30, 2.15), "head"),
 "shoulder.R": ((-0.12, 0.02, 1.38), (-0.27, 0.03, 1.37), "chest"),
 "upper_arm.R":((-0.27, 0.03, 1.37), (-0.45, 0.17, 1.03), "shoulder.R"),
 "forearm.R":  ((-0.45, 0.17, 1.03), (-0.66, 0.05, 0.72), "upper_arm.R"),
 "hand.R":     ((-0.66, 0.05, 0.72), (-0.77, 0.04, 0.61), "forearm.R"),
 "shoulder.L": ((-0.05, 0.02, 1.38), ( 0.14, 0.05, 1.37), "chest"),
 "upper_arm.L":(( 0.14, 0.05, 1.37), ( 0.31, 0.18, 1.06), "shoulder.L"),
 "forearm.L":  (( 0.31, 0.18, 1.06), ( 0.46, 0.12, 0.74), "upper_arm.L"),
 "hand.L":     (( 0.46, 0.12, 0.74), ( 0.62, 0.12, 0.64), "forearm.L"),
 "thigh.R":    ((-0.17, 0.12, 0.82), (-0.20,-0.33, 0.67), "hips"),
 "shin.R":     ((-0.20,-0.33, 0.67), (-0.24, 0.04, 0.30), "thigh.R"),
 "foot.R":     ((-0.24, 0.04, 0.30), (-0.24,-0.06, 0.06), "shin.R"),
 "thigh.L":    (( 0.00, 0.10, 0.90), ( 0.10,-0.42, 1.02), "hips"),
 "shin.L":     (( 0.10,-0.42, 1.02), (-0.48,-0.55, 0.60), "thigh.L"),
 "foot.L":     ((-0.48,-0.55, 0.60), (-0.60,-0.62, 0.48), "shin.L"),
}
connected = {"spine","chest","neck","head","upper_arm.R","forearm.R","hand.R","upper_arm.L","forearm.L","hand.L","shin.R","foot.R","shin.L","foot.L"}

arm_data = bpy.data.armatures.new("CapriRig")
rig = bpy.data.objects.new("CapriRig", arm_data)
bpy.context.scene.collection.objects.link(rig)
bpy.context.view_layer.objects.active = rig
bpy.ops.object.mode_set(mode='EDIT')
for name, (h, t, p) in B.items():
    eb = arm_data.edit_bones.new(name)
    eb.head, eb.tail = V(h), V(t)
for name, (h, t, p) in B.items():
    eb = arm_data.edit_bones[name]
    if p:
        eb.parent = arm_data.edit_bones[p]
        eb.use_connect = name in connected
    # Roll : l'axe Z local de chaque os pointe vers l'avant de Capri (-Y), pour des rotations lisibles.
    eb.align_roll(V((0, -1, 0)) if abs(eb.vector.normalized().y) < 0.9 else V((0, 0, 1)))
arm_data.edit_bones["root"].use_deform = False
bpy.ops.object.mode_set(mode='OBJECT')

# Poids automatiques (« bone heat ») : le calcul échoue sur le maillage importé, car chaque
# sommet y est dupliqué aux coutures. On le fait donc sur une copie « soudée » (sommets fusionnés),
# puis on recopie les poids sur le vrai maillage (sommet le plus proche).
proxy = mesh.copy(); proxy.data = mesh.data.copy(); proxy.name = "WeightProxy"
bpy.context.scene.collection.objects.link(proxy)
pbm = bmesh.new(); pbm.from_mesh(proxy.data)
bmesh.ops.delete(pbm, geom=[f for f in pbm.faces if f.material_index == 2], context='FACES')  # sans le contour
bmesh.ops.remove_doubles(pbm, verts=pbm.verts, dist=0.0005)
pbm.to_mesh(proxy.data); pbm.free()
bpy.ops.object.select_all(action='DESELECT')
proxy.select_set(True); rig.select_set(True)
bpy.context.view_layer.objects.active = rig
bpy.ops.object.parent_set(type='ARMATURE_AUTO')
for b in arm_data.bones:
    if b.use_deform and b.name not in mesh.vertex_groups: mesh.vertex_groups.new(name=b.name)
bpy.ops.object.select_all(action='DESELECT')
mesh.select_set(True); bpy.context.view_layer.objects.active = mesh
mod = mesh.modifiers.new("transfer", 'DATA_TRANSFER')
mod.object = proxy; mod.use_vert_data = True; mod.data_types_verts = {'VGROUP_WEIGHTS'}
mod.vert_mapping = 'NEAREST'; mod.layers_vgroup_select_src = 'ALL'; mod.layers_vgroup_select_dst = 'NAME'
bpy.ops.object.modifier_apply(modifier=mod.name)
bpy.data.objects.remove(proxy)
mesh.parent = rig
am = mesh.modifiers.new("Armature", 'ARMATURE'); am.object = rig

# Repérer les îlots (morceaux séparés) du maillage pour les corriger.
bm = bmesh.new(); bm.from_mesh(mesh.data)
# Les sommets dupliqués (coutures d'UV) au même endroit : on les regroupe par position.
def key(co): return (round(co.x, 4), round(co.y, 4), round(co.z, 4))
groups = {}
for v in bm.verts: groups.setdefault(key(v.co), []).append(v.index)
parent = list(range(len(bm.verts)))
def find(i):
    while parent[i] != i: parent[i] = parent[parent[i]]; i = parent[i]
    return i
def union(a, b): parent[find(a)] = find(b)
for idx in groups.values():
    for i in idx[1:]: union(idx[0], i)
for e in bm.edges: union(e.verts[0].index, e.verts[1].index)
islands = {}
for v in bm.verts: islands.setdefault(find(v.index), []).append(v.index)
all_islands = list(islands.values())   # gardés pour le visage, plus bas (l'ordre des sommets ne change plus)
co = [mesh.matrix_world @ v.co for v in bm.verts]
body = max(islands.values(), key=len)
bodyset = set()
# le corps et son contour (même taille) sont les deux plus gros îlots
sizes = sorted(islands.values(), key=len, reverse=True)
for isl in sizes[:2]: bodyset.update(isl)

vg = {g.name: g for g in mesh.vertex_groups}
bones = {b.name: (rig.matrix_world @ b.head_local, rig.matrix_world @ b.tail_local) for b in arm_data.bones if b.use_deform}
def seg_dist(p, a, b):
    ab = b - a; t = max(0, min(1, (p - a).dot(ab) / ab.length_squared)); return (a + ab * t - p).length
def nearest_bone(p, allowed=None):
    return min((n for n in bones if allowed is None or n in allowed), key=lambda n: seg_dist(p, *bones[n]))
def set_only(i, weights):
    for g in mesh.vertex_groups: g.remove([i])
    for n, w in weights.items():
        if w > 0: vg[n].add([i], w, 'REPLACE')

stats = {"rigid_islands": 0, "hair_verts": 0, "fixed_unweighted": 0}
for root_i, isl in islands.items():
    if set(isl) & bodyset: continue
    c = sum((co[i] for i in isl), V()) / len(isl)
    stats["rigid_islands"] += 1
    if c.z > 1.3:   # cheveux, yeux, visage : suivent la tête, et les mèches hautes suivent l'os « hair »
        for i in isl:
            h = max(0.0, min(1.0, (co[i].z - 1.65) / 0.45)) if c.z > 1.6 or (co[i]-c).length > 0.1 else 0.0
            set_only(i, {"head": 1 - h, "hair": h}); stats["hair_verts"] += 1
    else:           # éclats flottants, lames : rigides sur l'os le plus proche
        b = nearest_bone(c)
        # La longue pointe rouge devant le genou gauche prolonge la cuisse : elle la suit (sinon,
        # une fois debout, elle sortirait à l'horizontale du tibia).
        if c.y < -0.55 and 0.8 < c.z < 1.15: b = "thigh.L"
        for i in isl: set_only(i, {b: 1.0})
# Sommets du corps sans poids (si le calcul automatique a échoué) : os le plus proche.
for i in bodyset:
    v = mesh.data.vertices[i]
    if sum(g.weight for g in v.groups) < 0.01:
        set_only(i, {nearest_bone(co[i]): 1.0}); stats["fixed_unweighted"] += 1
print("RIGSTATS", stats, "groups", len(mesh.vertex_groups))

# ---------------------------------------------------------------------------
# Nouvelle pose de repos : DEBOUT et la tête DE FACE.
# Le modèle d'origine flotte, une jambe repliée, la tête tournée de ~60° vers sa droite. On plie le
# squelette jusqu'à la pose debout (en visant des directions), on « cuit » cette déformation dans le
# maillage, puis on en fait la nouvelle pose de repos : toutes les animations partent de là.
# La pose flottante d'origine n'est pas perdue : on la retrouve en angles (capri_poses.json).
import json, math
from mathutils import Matrix, Quaternion as Q
old_rest = {b.name: b.matrix_local.copy() for b in arm_data.bones}
bpy.ops.object.select_all(action='DESELECT')
rig.select_set(True); bpy.context.view_layer.objects.active = rig
bpy.ops.object.mode_set(mode='POSE')
P = rig.pose.bones
for pb in P:
    pb.rotation_mode = 'QUATERNION'; pb.rotation_quaternion = (1, 0, 0, 0); pb.location = (0, 0, 0)

def upd(): bpy.context.view_layer.update()
def rest_rel(b): return (b.parent.matrix_local.inverted() @ b.matrix_local) if b.parent else b.matrix_local.copy()
def m0(pb):
    """Matrice de l'os (repère de l'armature) si sa propre rotation était nulle."""
    upd()
    return (pb.parent.matrix if pb.parent else Matrix.Identity(4)) @ rest_rel(pb.bone)
def aim(name, direction):
    """Tourne l'os pour qu'il pointe dans `direction` (repère de l'armature), par la plus petite rotation."""
    pb = P[name]; M = m0(pb); mq = M.to_quaternion()
    rw = M.col[1].to_3d().normalized().rotation_difference(V(direction).normalized())
    pb.rotation_quaternion = mq.inverted() @ rw @ mq
def turn(name, axis, degrees):
    """Ajoute une rotation autour d'un axe du monde (ex. (0,0,1) = tourner la tête)."""
    pb = P[name]; M = m0(pb); mq = M.to_quaternion()
    pb.rotation_quaternion = mq.inverted() @ Q(V(axis), math.radians(degrees)) @ mq @ pb.rotation_quaternion

aim("thigh.R", (0.02, -0.03, -1)); aim("shin.R", (0, 0.03, -1)); aim("foot.R", (0, -0.55, -0.83))
aim("thigh.L", (0.06, -0.03, -1)); aim("shin.L", (0, 0.03, -1)); aim("foot.L", (0, -0.55, -0.83))
aim("upper_arm.R", (-0.3, 0.02, -0.95)); aim("forearm.R", (-0.15, -0.12, -0.98))
aim("upper_arm.L", (0.3, 0.02, -0.95)); aim("forearm.L", (0.15, -0.12, -0.98))
turn("neck", (0, 0, 1), 20); turn("head", (0, 0, 1), 38)     # ~58° : son visage nous regarde

# Ses deux jambes n'ont pas la même longueur dans le modèle (la gauche était repliée) : tendue, la
# gauche descend ~10 cm plus bas que la droite. On plie un peu son genou gauche (pose déhanchée)
# jusqu'à ce que ses deux pieds touchent le sol à la même hauteur.
def foot_bottom(side):
    """Le point le plus bas de son pied (ou tibia) `side`, dans la pose actuelle (maillage du corps seulement)."""
    upd()
    depsgraph = bpy.context.evaluated_depsgraph_get()
    evaluated = mesh.evaluated_get(depsgraph)
    deformed = evaluated.to_mesh()
    wanted = {mesh.vertex_groups[n].index for n in (f"foot.{side}", f"shin.{side}")}
    lowest = None
    for i in bodyset:
        groups_i = mesh.data.vertices[i].groups
        if groups_i and max(groups_i, key=lambda g: g.weight).group in wanted:
            z = deformed.vertices[i].co.z
            lowest = z if lowest is None else min(lowest, z)
    evaluated.to_mesh_clear()
    return lowest
def bend_left_knee(a):
    aim("thigh.L", (0.06, -math.sin(a), -math.cos(a))); aim("shin.L", (0, math.sin(a), -math.cos(a)))
    aim("foot.L", (0, -0.55, -0.83))
right_floor = foot_bottom("R")
low, high = 0.0, math.radians(45)
for _ in range(14):                # recherche par dichotomie de l'angle du genou
    mid = (low + high) / 2
    bend_left_knee(mid)
    if foot_bottom("L") < right_floor: low = mid
    else: high = mid
bend_left_knee(high)
print("KNEE", round(math.degrees(high), 1), "deg, pieds", round(foot_bottom("L"), 3), round(right_floor, 3))
upd()
stand_pose = {pb.name: pb.matrix.copy() for pb in P}     # la pose debout, dans les anciens axes des os
bpy.ops.object.mode_set(mode='OBJECT')

# « Cuire » la pose debout dans le maillage, puis en faire la pose de repos du squelette.
bpy.ops.object.select_all(action='DESELECT')
mesh.select_set(True); bpy.context.view_layer.objects.active = mesh
bpy.ops.object.modifier_apply(modifier=am.name)
bpy.ops.object.select_all(action='DESELECT')
rig.select_set(True); bpy.context.view_layer.objects.active = rig
bpy.ops.object.mode_set(mode='POSE')
bpy.ops.pose.select_all(action='SELECT')
bpy.ops.pose.armature_apply(selected=False)

# Debout, ses pieds passent sous le sol : on la remonte pour qu'ils touchent z = 0. On ne regarde que
# le corps (pas les lames détachées, plus longues que ses pieds) : ce sont ses pieds qui touchent le sol.
lift = -min(mesh.data.vertices[i].co.z for i in bodyset)
mesh.data.transform(Matrix.Translation((0, 0, lift)))
bpy.ops.object.mode_set(mode='EDIT')
arm_data.transform(Matrix.Translation((0, 0, lift)))   # tous les os d'un coup (bouger os par os décale les os reliés)
root_bone = arm_data.edit_bones["root"]                # root reste au sol : c'est le pivot des tours sur elle-même
root_bone.head.z -= lift; root_bone.tail.z -= lift
for eb in arm_data.edit_bones:
    # Axes locaux réguliers pour lire les angles : Z vers l'avant de Capri (voir anims.py).
    eb.align_roll(V((0, -1, 0)) if abs(eb.vector.normalized().y) < 0.9 else V((0, 0, 1)))
bpy.ops.object.mode_set(mode='OBJECT')
am = mesh.modifiers.new("Armature", 'ARMATURE'); am.object = rig

# La pose flottante d'origine, exprimée dans ce nouveau squelette (angles XYZ en degrés).
bpy.ops.object.mode_set(mode='POSE')
float_pose = {}
for pb in P:      # les parents passent avant leurs enfants
    pb.rotation_mode = 'QUATERNION'
    # La déformation « debout → flottante » de cet os (dans le monde), appliquée à son nouveau repos.
    standing_to_float = old_rest[pb.name].to_quaternion() @ stand_pose[pb.name].to_quaternion().inverted()
    target = standing_to_float @ pb.bone.matrix_local.to_quaternion()
    q = m0(pb).to_quaternion().inverted() @ target
    pb.rotation_quaternion = q
    float_pose[pb.name] = [round(math.degrees(a), 2) for a in q.to_euler('XYZ')]
for pb in P:
    pb.rotation_quaternion = (1, 0, 0, 0); pb.rotation_mode = 'XYZ'; pb.rotation_euler = (0, 0, 0)
bpy.ops.object.mode_set(mode='OBJECT')
# ---------------------------------------------------------------------------
# Le visage : un os par œil et un pour la bouche, enfants de la tête. L'app les anime elle-même
# (clignements, expressions selon l'humeur, bouche qui bouge quand elle parle) en les écrasant ou
# en les étirant. Chaque os est vertical : écraser son axe Y ferme l'œil.
# Ces noms sont un contrat avec l'app : l'export USD les renomme eye_R, eye_L et mouth, et
# Model3D.swift les cherche sous ces noms.
#
# Les pièces sont repérées par la position de leur centre DANS LE MODÈLE D'ORIGINE (capri_source.glb,
# avant toute pose, positions `co` du premier passage) : ça ne dépend ni de la pose debout, ni de
# l'angle de sa tête, ni de la hauteur dont on l'a remontée. Seul un autre modèle obligerait à les
# re-mesurer. Chaque partie doit trouver exactement 4 morceaux : 2 pleins (ex. l'iris et le contour
# noir de l'œil) et leurs 2 contours violets (matériau n° 2). Sinon on s'arrête avec un message clair.
FACE = {
    # nom : (centre dans le modèle d'origine, rayon de recherche en mètres)
    "eye.R": ((-0.296, -0.1181, 1.5717), 0.035),   # son œil droit (à ta gauche)
    "eye.L": ((-0.2008, -0.2727, 1.5247), 0.035),  # son œil gauche (à ta droite)
    "mouth": ((-0.2268, -0.1521, 1.4603), 0.03),   # la bouche en zigzag blanc
}
outline_verts = set()
for poly in mesh.data.polygons:
    if poly.material_index == 2: outline_verts.update(poly.vertices)
face_verts, face_fill = {}, {}
for name, (source_center, radius) in FACE.items():
    found = []
    for isl in all_islands:
        if len(isl) > 600: continue
        c = sum((co[i] for i in isl), V()) / len(isl)          # position d'origine (l'ordre des sommets n'a pas changé)
        if (c - V(source_center)).length < radius: found.append(isl)
    outlines = [isl for isl in found if isl[0] in outline_verts]
    if len(found) != 4 or len(outlines) != 2:
        raise RuntimeError(f"FACE {name} : {len(found)} morceaux trouvés ({len(outlines)} contours) au lieu de 4 (dont 2 contours). "
                           "Le modèle d'origine a changé : re-mesurer les centres de FACE dans rig.py.")
    face_verts[name] = [i for isl in found for i in isl]
    face_fill[name] = [i for isl in found if isl[0] not in outline_verts for i in isl]
bpy.ops.object.select_all(action='DESELECT')
rig.select_set(True); bpy.context.view_layer.objects.active = rig
bpy.ops.object.mode_set(mode='EDIT')
for name in FACE:
    # L'os part du centre des pièces pleines : l'œil se ferme sur lui-même, sans glisser.
    pivot = sum((mesh.data.vertices[i].co for i in face_fill[name]), V()) / len(face_fill[name])
    eb = arm_data.edit_bones.new(name)
    eb.head = pivot; eb.tail = pivot + V((0, 0, 0.05))
    eb.parent = arm_data.edit_bones["head"]
    eb.align_roll(V((0, -1, 0)))
bpy.ops.object.mode_set(mode='OBJECT')
for name, verts in face_verts.items():
    g = mesh.vertex_groups.new(name=name)
    for i in verts:
        for other in mesh.vertex_groups:
            if other.name != name: other.remove([i])
    g.add(verts, 1.0, 'REPLACE')
print("FACE", {name: len(verts) for name, verts in face_verts.items()})

poses_path = os.path.join(out_dir, "capri_poses.json")
json.dump({"lift": round(lift, 4), "float": float_pose}, open(poses_path, "w"), indent=1)
print("STAND lift", round(lift, 3), "->", poses_path)
bpy.ops.wm.save_as_mainfile(filepath=out)

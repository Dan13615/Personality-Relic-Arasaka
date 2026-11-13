# Crée les animations de Capri (toutes à la suite sur une seule timeline) et exporte le modèle en USDZ.
# Lancer (plus simple : ./Scripts/build-3d.sh animations) :
#   Blender -b --factory-startup capri_anim.blend --python-exit-code 1 --python anims.py -- <sortie.usdz> <clips.json>
#
# Pose de repos (tous les angles à 0) : Capri DEBOUT, DE FACE, bras le long du corps.
# Repères pour lire les angles (degrés, rotation locale de chaque os, ordre X puis Y puis Z) :
#   X positif = vers l'AVANT : bras levé devant, jambe levée devant, colonne penchée, tête qui baisse.
#               Sur un tibia, X négatif plie le genou (le pied part en arrière).
#   Y = torsion autour de l'os. Tête / cou : Y positif = elle regarde vers SA gauche (ta droite).
#   Z = sur le côté. Bras gauche (.L) : Z positif = levé sur le côté ; bras droit (.R) : Z négatif.
#       Sur un avant-bras, le même signe plie le coude vers le haut. Tête : Z = penchée sur le côté.
#   "loc" : déplacement de tout le corps (x, y, z) en mètres, z = vers le haut. Ses pieds sont à z = 0.
# Attention : ses cheveux sont énormes. Une tête trop baissée (X > ~12) cache son visage,
# et un bras levé au-dessus de ~130° passe derrière.
import bpy, sys, json, math, os
out_usdz, out_json = sys.argv[sys.argv.index('--')+1:][:2]
FPS = 30
sc = bpy.context.scene
sc.render.fps = FPS
# Les clés sont des courbes de Bézier « auto » (réglage par défaut de Blender) : on le fixe ici pour que
# le résultat ne dépende pas des préférences de la personne qui lance le script.
bpy.context.preferences.edit.keyframe_new_interpolation_type = 'BEZIER'
bpy.context.preferences.edit.keyframe_new_handle_type = 'AUTO_CLAMPED'
rig = bpy.data.objects['CapriRig']
P = rig.pose.bones
for pb in P: pb.rotation_mode = 'XYZ'

# La pose flottante d'origine du modèle (calculée par rig.py) et la hauteur dont on l'a remontée.
poses = json.load(open(os.path.join(os.path.dirname(bpy.data.filepath), "capri_poses.json")))
LIFT = poses["lift"]
FLOAT = {k: tuple(v) for k, v in poses["float"].items() if k not in ("neck", "head", "hair")}  # tête : de face

def key_pose(frame, pose):
    """Pose complète à cette image : chaque os non cité revient à sa position de repos."""
    for pb in P:
        pb.rotation_euler = tuple(math.radians(a) for a in pose.get(pb.name, (0, 0, 0)))
        pb.keyframe_insert('rotation_euler', frame=frame)
        if pb.name == "root":
            loc = pose.get("loc", (0, 0, 0))
            # l'os root est vertical : son Y local = haut du monde, Z local = avant (-Y monde), X = +X monde
            pb.location = (loc[0], loc[2], -loc[1])
            pb.keyframe_insert('location', frame=frame)

def add(*poses):
    """Additionne des poses (os par os, angle par angle). Attention : un os déjà présent dans la pose de
    base s'ADDITIONNE (ex. base -125° + (0, 0, 15) = -110°) ; il n'est pas remplacé."""
    out = {}
    for p in poses:
        for k, v in p.items():
            out[k] = tuple(a + b for a, b in zip(out.get(k, (0, 0, 0)), v))
    return out

def mirror(pose):
    """La même pose en miroir : gauche ↔ droite."""
    out = {}
    for k, v in pose.items():
        if k == "loc":
            out[k] = (-v[0], v[1], v[2]); continue
        name = k.replace(".L", ".TMP").replace(".R", ".L").replace(".TMP", ".R")
        out[name] = (v[0], -v[1], -v[2])
    return out

CLIPS = {}
def clip(name, seconds, keys, loop=True):
    """keys : liste de (fraction 0..1 du clip, pose). Pour une boucle, la dernière pose = la première."""
    CLIPS[name] = dict(seconds=seconds, keys=keys, loop=loop)

ARMS_DOWN = {"upper_arm.R": (0, 0, -4), "upper_arm.L": (0, 0, 4), "forearm.R": (10, 0, 0), "forearm.L": (10, 0, 0)}

# --- Debout, sa pose de présentation (comme dans l'anime) : bien droite, jambes serrées sur la pointe
#     des pieds, mains dans le dos, menton levé. Elle regarde autour d'elle, puis se penche vers toi
#     en penchant la tête, l'air taquin (ses gros plans dans la série).
B = {"thigh.R": (0, 0, 3), "thigh.L": (0, 0, -3), "upper_arm.R": (-22, 0, 8), "upper_arm.L": (-22, 0, -8),
     "forearm.R": (10, 0, 45), "forearm.L": (10, 0, -45), "head": (-8, 0, 0)}
clip("stand", 5.0, [
    (0.00, add(B)),
    (0.15, add(B, {"neck": (0, 8, 0), "head": (-4, 22, -4), "hips": (0, 0, -3), "chest": (0, 4, 0), "hair": (4, 0, -5)})),
    (0.32, add(B, {"neck": (0, -8, 0), "head": (-2, -22, 4), "hips": (0, 0, 3), "chest": (0, -4, 0), "hair": (4, 0, 5)})),
    (0.48, add(B, {"spine": (10, 0, 0), "chest": (8, 0, 0), "neck": (-4, 0, 6), "head": (-10, 6, 18), "hips": (0, 0, -3), "hair": (-6, 0, 8)})),
    (0.62, add(B, {"spine": (10, 0, 0), "chest": (8, 0, 0), "neck": (-4, 0, -6), "head": (-10, -6, -18), "hips": (0, 0, 3), "hair": (-6, 0, -8)})),
    (0.78, add(B, {"head": (-14, 0, 0), "chest": (-3, 0, 0), "hair": (6, 0, 0)})),
    (0.90, add(B, {"head": (-4, 0, 8)})),
    (1.00, add(B)),
])

# --- Marche (pour ses déplacements ; l'app la tourne vers là où elle va) ------------------------
W0 = {"thigh.L": (26, 0, 0), "shin.L": (-4, 0, 0), "foot.L": (-12, 0, 0),
      "thigh.R": (-20, 0, 0), "shin.R": (-18, 0, 0), "foot.R": (22, 0, 0),
      "upper_arm.R": (20, 0, -4), "forearm.R": (18, 0, 0), "upper_arm.L": (-18, 0, 4), "forearm.L": (6, 0, 0),
      "hips": (0, 7, 0), "chest": (0, -8, 0), "head": (0, 4, 0), "hair": (-4, 0, 0), "loc": (0, 0, -0.06)}
W1 = {"thigh.L": (-2, 0, 0), "shin.L": (-4, 0, 0), "thigh.R": (16, 0, 0), "shin.R": (-50, 0, 0), "foot.R": (18, 0, 0),
      "upper_arm.R": (2, 0, -4), "upper_arm.L": (2, 0, 4), "forearm.R": (10, 0, 0), "forearm.L": (10, 0, 0),
      "head": (-3, 0, 0), "hair": (4, 0, 0), "loc": (0, 0, 0.0)}
clip("walk", 1.0, [(0, W0), (0.25, W1), (0.5, mirror(W0)), (0.75, mirror(W1)), (1, W0)])

# --- Vol (ses déplacements, comme dans l'anime : elle ne marche pas, elle file) : sa pose flottante,
#     penchée vers l'avant, bras grands ouverts vers l'arrière, cheveux qui traînent.
FL = add({k: v for k, v in FLOAT.items() if not k.startswith(("upper_arm", "forearm", "hand"))},
         {"loc": (0, 0, -LIFT + 0.45), "spine": (14, 0, 0), "chest": (6, 0, 0), "head": (-12, 0, 0),
          "upper_arm.R": (-30, 0, -70), "upper_arm.L": (-30, 0, 70), "forearm.R": (0, 0, -10), "forearm.L": (0, 0, 10),
          "hair": (-12, 0, 0)})
clip("fly", 1.6, [
    (0.0, add(FL)),
    (0.5, add(FL, {"loc": (0, 0, 0.07), "upper_arm.R": (-8, 0, -10), "upper_arm.L": (-8, 0, 10), "thigh.L": (-10, 0, 0),
                   "shin.R": (12, 0, 0), "head": (0, 10, 6), "hair": (-6, 0, 4)})),
    (1.0, add(FL)),
])

# --- Allongée sur le ventre, menton dans les mains, les pieds qui battent en l'air (son plan de la
#     série où elle se prélasse par terre). De biais (30°) pour qu'on voie ses jambes, la tête tournée
#     vers toi. Largeur mesurée : 1,67 m, ça tient dans le cadre de l'app (2,52 m de large).
LI = {"root": (80, 30, 0), "loc": (-0.95, 0, 0.05), "spine": (-15, 0, 0), "chest": (-10, 0, 0), "neck": (-40, -12, 0), "head": (-35, -16, 0),
      "upper_arm.L": (75, 0, -10), "upper_arm.R": (75, 0, 10), "forearm.L": (100, 0, 0), "forearm.R": (100, 0, 0)}
clip("lie", 2.4, [
    (0.0, add(LI, {"shin.L": (-140, 0, 0), "shin.R": (-95, 0, 0), "head": (0, 0, 8), "hair": (0, 0, -6)})),
    (0.5, add(LI, {"shin.L": (-95, 0, 0), "shin.R": (-140, 0, 0), "head": (0, 0, -8), "hair": (0, 0, 6)})),
    (1.0, add(LI, {"shin.L": (-140, 0, 0), "shin.R": (-95, 0, 0), "head": (0, 0, 8), "hair": (0, 0, -6)})),
])

# --- Assise au bord de l'écran, les jambes qui pendent et se balancent ------------------------
# (ses hanches sont à 0,86 m dans le modèle d'origine, plus LIFT : on les descend à 16 cm du sol)
SIT = {"loc": (0, 0, -(0.86 + LIFT - 0.16)), "thigh.R": (85, 0, -6), "thigh.L": (85, 0, 6), "foot.R": (25, 0, 0), "foot.L": (25, 0, 0),
       "spine": (-6, 0, 0), "upper_arm.R": (-25, 0, -18), "upper_arm.L": (-25, 0, 18), "forearm.R": (10, 0, 0), "forearm.L": (10, 0, 0)}
clip("sit", 2.4, [
    (0.0, add(SIT, {"shin.L": (-65, 0, 0), "shin.R": (-95, 0, 0), "neck": (0, 6, 4), "head": (-4, 14, 10), "hair": (0, 0, -6)})),
    (0.5, add(SIT, {"shin.L": (-95, 0, 0), "shin.R": (-65, 0, 0), "neck": (0, -6, -4), "head": (-4, -14, -10), "hair": (0, 0, 6)})),
    (1.0, add(SIT, {"shin.L": (-65, 0, 0), "shin.R": (-95, 0, 0), "neck": (0, 6, 4), "head": (-4, 14, 10), "hair": (0, 0, -6)})),
])

# --- Lévitation dans sa pose d'origine (jambes repliées), le visage vers toi -------------------
# (dans l'anime, quand elle flotte, elle écarte grand les bras)
F = add({k: v for k, v in FLOAT.items() if not k.startswith(("upper_arm", "forearm"))},
        {"loc": (0, 0, -LIFT + 0.35), "upper_arm.R": (0, 0, -78), "upper_arm.L": (0, 0, 78), "forearm.R": (0, 0, -12), "forearm.L": (0, 0, 12)})
clip("float", 3.0, [
    (0.00, add(F)),
    (0.25, add(F, {"loc": (0, 0, 0.04), "head": (4, -18, -6), "neck": (0, -6, 0), "hair": (4, 0, 6)})),
    (0.50, add(F, {"loc": (0, 0, 0.08), "head": (-8, 16, 8), "neck": (0, 6, 0), "upper_arm.R": (6, 0, -8), "upper_arm.L": (6, 0, 8),
                   "thigh.L": (-8, 0, 0), "shin.R": (10, 0, 0), "hair": (6, 0, -6)})),
    (0.75, add(F, {"loc": (0, 0, 0.04), "head": (0, 0, 10), "hair": (-4, 0, 0)})),
    (1.00, add(F)),
])

# --- Elle pirate : tape sur un clavier invisible, regarde ses mains puis lève les yeux vers toi ---
H = {"upper_arm.R": (48, 0, 10), "upper_arm.L": (48, 0, -10), "forearm.R": (72, 0, 0), "forearm.L": (72, 0, 0), "spine": (6, 0, 0)}
hack_keys = []
for i in range(13):
    t = i / 12
    look_up = 0.45 <= t <= 0.75
    head = {"head": (-4, 8, 6), "neck": (0, 4, 0)} if look_up else {"head": (12, -4 if i % 4 < 2 else 4, 0), "neck": (6, 0, 0)}
    hands = {"hand.R": (-14, 0, 0), "hand.L": (10, 0, 0)} if i % 2 == 0 else {"hand.R": (10, 0, 0), "hand.L": (-14, 0, 0)}
    if i == 12: head, hands = ({"head": (12, -4, 0), "neck": (6, 0, 0)}, {"hand.R": (-14, 0, 0), "hand.L": (10, 0, 0)})
    hack_keys.append((t, add(H, head, hands)))
clip("hack", 2.4, hack_keys)

# --- Danse (quand elle jongle) : petits rebonds, un bras en l'air puis l'autre ------------------
D0 = {"upper_arm.R": (10, 0, -105), "forearm.R": (0, 0, -35), "upper_arm.L": (0, 0, 22), "forearm.L": (20, 0, 0),
      "hips": (0, 0, 8), "chest": (0, 0, -6), "neck": (0, 0, -4), "head": (0, 10, -12), "hair": (0, 0, 10),
      "thigh.R": (12, 0, 0), "shin.R": (-24, 0, 0), "thigh.L": (6, 0, 0), "shin.L": (-12, 0, 0), "loc": (0, 0, -0.05)}
D1 = {"upper_arm.R": (5, 0, -60), "upper_arm.L": (5, 0, 60), "head": (-8, 0, 0), "loc": (0, 0, 0.10)}
clip("dance", 1.2, [(0, D0), (0.25, D1), (0.5, mirror(D0)), (0.75, mirror(D1)), (1, D0)])

# --- Un tour complet sur elle-même (remplace l'équilibre sur les mains) ------------------------
SP = {"upper_arm.R": (0, 0, -75), "upper_arm.L": (0, 0, 75), "head": (-6, 0, 0)}
clip("spin", 1.6, [
    (0.0, add(SP, {"root": (0, 0, 0)})),
    (0.5, add(SP, {"root": (0, 180, 0), "loc": (0, 0, 0.15), "thigh.L": (20, 0, 0), "shin.L": (-40, 0, 0), "hair": (0, 0, 12)})),
    (1.0, add(SP, {"root": (0, 360, 0)})),
], loop=False)

# --- Endormie : elle flotte dans sa pose d'origine, la tête qui tombe doucement -----------------
Z = add(FLOAT, {"loc": (0, 0, -LIFT + 0.18), "neck": (18, 0, 10), "head": (20, 0, 12), "spine": (8, 0, 0),
                "upper_arm.R": (12, 0, 0), "upper_arm.L": (12, 0, 0)})
clip("sleep", 4.0, [(0, Z), (0.5, add(Z, {"spine": (-4, 0, 0), "chest": (-3, 0, 0), "head": (8, 0, 4), "loc": (0, 0, 0.02)})), (1, Z)])

# --- Perplexe : elle se gratte la tête et la penche d'un côté puis de l'autre --------------------
C = {"upper_arm.R": (25, 0, -115), "forearm.R": (0, 0, -125), "hand.R": (0, 0, -20),
     "upper_arm.L": (-10, 0, 28), "forearm.L": (75, 0, -35), "hips": (0, 0, -4)}
clip("confused", 2.0, [
    (0.00, add(C, {"neck": (0, 0, 8), "head": (0, -10, 14), "hair": (0, 0, -8)})),
    (0.25, add(C, {"forearm.R": (0, 0, 15), "neck": (0, 0, 8), "head": (0, -10, 14)})),   # +15° : elle se gratte
    (0.50, add(C, {"neck": (0, 0, -6), "head": (0, 12, -14), "hair": (0, 0, 8)})),
    (0.75, add(C, {"forearm.R": (0, 0, 15), "neck": (0, 0, -6), "head": (0, 12, -14)})),
    (1.00, add(C, {"neck": (0, 0, 8), "head": (0, -10, 14), "hair": (0, 0, -8)})),
])

# --- Contente (caresse, amour) : bras en V, sauts, tête qui balance -----------------------------
J = {"upper_arm.R": (12, 0, -118), "upper_arm.L": (12, 0, 118), "forearm.R": (0, 0, -25), "forearm.L": (0, 0, 25)}
J0 = add(J, {"loc": (0, 0, -0.04), "thigh.R": (10, 0, 0), "shin.R": (-20, 0, 0), "thigh.L": (10, 0, 0), "shin.L": (-20, 0, 0),
             "head": (-10, 0, 12), "hair": (6, 0, -6)})
clip("happy", 1.0, [
    (0.0, J0),
    (0.5, add(J, {"loc": (0, 0, 0.16), "thigh.R": (30, 0, 0), "shin.R": (-60, 0, 0), "head": (-14, 0, -12),
                  "upper_arm.R": (0, 0, -8), "upper_arm.L": (0, 0, 8), "hair": (-6, 0, 6)})),
    (1.0, J0),
])

# --- Se débat : bras et jambes qui gigotent, la tête qui dit non ---------------------------------
G = {"upper_arm.R": (40, 0, -75), "forearm.R": (0, 0, -30), "upper_arm.L": (-25, 0, 95), "forearm.L": (0, 0, 45),
     "thigh.R": (35, 0, 0), "shin.R": (-60, 0, 0), "thigh.L": (-20, 0, 0), "shin.L": (-10, 0, 0),
     "neck": (0, 8, 0), "head": (0, 28, 8), "spine": (0, 0, 8), "hair": (0, 0, -12), "loc": (0, 0, 0.1)}
clip("struggle", 0.5, [(0, G), (0.5, mirror(G)), (1, G)])

# --- Tenue par la souris : bras ballants, jambes qui pendent et gigotent, elle regarde en bas ----
Dg = {"upper_arm.R": (20, 0, -25), "upper_arm.L": (20, 0, 25), "forearm.R": (25, 0, 0), "forearm.L": (25, 0, 0)}
clip("dangle", 1.6, [
    (0.0, add(Dg, {"thigh.L": (14, 0, 0), "shin.L": (-14, 0, 0), "thigh.R": (-6, 0, 0), "head": (10, 14, 0), "neck": (6, 0, 0)})),
    (0.5, add(Dg, {"thigh.R": (14, 0, 0), "shin.R": (-14, 0, 0), "thigh.L": (-6, 0, 0), "head": (10, -14, 0), "neck": (6, 0, 0)})),
    (1.0, add(Dg, {"thigh.L": (14, 0, 0), "shin.L": (-14, 0, 0), "thigh.R": (-6, 0, 0), "head": (10, 14, 0), "neck": (6, 0, 0)})),
])

# --- Coucou de la main (quand elle sort du bas de l'écran) ---------------------------------------
Wv = {"upper_arm.R": (0, 0, -100), "upper_arm.L": (-5, 0, 22), "forearm.L": (60, 0, -30), "hips": (0, 0, 4)}
clip("wave", 1.4, [
    (0.00, add(Wv, {"forearm.R": (0, 0, -80), "hand.R": (0, 0, -10), "neck": (0, 0, -6), "head": (0, 8, -12)})),
    (0.25, add(Wv, {"forearm.R": (0, 0, -40), "hand.R": (0, 0, 15), "neck": (0, 0, -4), "head": (0, 4, -8)})),
    (0.50, add(Wv, {"forearm.R": (0, 0, -80), "hand.R": (0, 0, -10), "neck": (0, 0, -6), "head": (0, 8, -12)})),
    (0.75, add(Wv, {"forearm.R": (0, 0, -40), "hand.R": (0, 0, 15), "neck": (0, 0, -4), "head": (0, 4, -8)})),
    (1.00, add(Wv, {"forearm.R": (0, 0, -80), "hand.R": (0, 0, -10), "neck": (0, 0, -6), "head": (0, 8, -12)})),
])

# ---------------------------------------------------------------------------
# Tout poser sur la timeline, avec 2 images d'écart entre deux clips.
#
# Deux images « témoins » encadrent les clips (la toute première et la toute dernière), avec un
# déplacement de 1 mm. Pourquoi : l'export USD n'écrit les positions qu'à partir de la première image
# où elles changent, et SceneKit fait alors démarrer cette courbe à 0 s : toute l'animation de position
# (s'asseoir, sauter…) se retrouvait décalée de plusieurs secondes. Avec les témoins, elle couvre
# toute la timeline, de la première à la dernière image.
if rig.animation_data: rig.animation_data_clear()
WITNESS = {"loc": (0, 0, 0.001)}
key_pose(1, WITNESS)
table = {}
frame = 3
for name, c in CLIPS.items():
    n = round(c["seconds"] * FPS)
    for t, pose in c["keys"]:
        key_pose(frame + round(t * n), pose)
    table[name] = {"start": (frame - 1) / FPS, "end": (frame - 1 + n) / FPS, "loop": c["loop"]}
    frame += n + 2
key_pose(frame, WITNESS)
sc.frame_start, sc.frame_end = 1, frame
rig.animation_data.action.name = "CapriClips"

# Raccords : les clips ne sont séparés que de 2 images. Avec des tangentes automatiques, la première et
# la dernière clé d'un clip prendraient leur pente sur le clip VOISIN (à-coups au bouclage, et modifier
# un clip changerait le mouvement de son voisin). On fixe donc à la main la pente de ces deux clés :
# la même aux deux bouts d'une boucle (elle repart à la même vitesse), nulle pour un clip qui ne boucle pas.
def fcurves_of(action):
    try:
        from bpy_extras import anim_utils
        return anim_utils.action_get_channelbag_for_slot(action, rig.animation_data.action_slot).fcurves
    except Exception:
        return action.fcurves
for name, c in CLIPS.items():
    first = round(table[name]["start"] * FPS) + 1
    last = round(table[name]["end"] * FPS) + 1
    for fc in fcurves_of(rig.animation_data.action):
        keys = list(fc.keyframe_points)
        frames = [round(k.co.x) for k in keys]
        if first not in frames or last not in frames: continue
        i0, iN = frames.index(first), frames.index(last)
        if iN - i0 < 2: continue
        k0, k1, kM, kN = keys[i0], keys[i0 + 1], keys[iN - 1], keys[iN]
        slope = 0.0
        if c["loop"]:
            v0, v1, vM = k0.co.y, k1.co.y, kM.co.y
            if min(v1, vM) <= v0 <= max(v1, vM):     # sinon le raccord est un sommet de la courbe : pente nulle
                slope = (v1 - vM) / ((k1.co.x - k0.co.x) + (kN.co.x - kM.co.x))
        for k, gap_before, gap_after in ((k0, k1.co.x - k0.co.x, k1.co.x - k0.co.x), (kN, kN.co.x - kM.co.x, kN.co.x - kM.co.x)):
            k.handle_left_type = k.handle_right_type = 'ALIGNED'
            k.handle_left = (k.co.x - gap_before / 3, k.co.y - slope * gap_before / 3)
            k.handle_right = (k.co.x + gap_after / 3, k.co.y + slope * gap_after / 3)

bpy.ops.wm.save_mainfile()
result = bpy.ops.wm.usd_export(filepath=out_usdz, export_animation=True, export_armatures=True, only_deform_bones=False,
                               export_materials=True, generate_preview_surface=True, selected_objects_only=False)
if result != {'FINISHED'}:
    raise RuntimeError(f"export USD échoué : {result}")
json.dump({"fps": FPS, "clips": table}, open(out_json, "w"), indent=2)
print("CLIPS", json.dumps(table))

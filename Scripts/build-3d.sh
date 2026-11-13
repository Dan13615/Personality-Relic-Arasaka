#!/bin/bash
# Refait Capri 3D avec Blender (sans ouvrir sa fenêtre), puis copie le résultat dans l'app.
#
#   ./Scripts/build-3d.sh              squelette + poids (rig.py), puis animations + export (anims.py)
#   ./Scripts/build-3d.sh animations   seulement les animations : garde capri_rigged.blend tel quel
#                                      (utile si tu as retouché les poids à la main dans Blender)
#
# Ensuite : ./Scripts/run.sh pour relancer Capri, et menu Skin → 3D.
#
# Si Blender ou un des scripts échoue, on s'arrête (sans rien copier dans l'app) et on affiche la fin
# de son journal. Blender est lancé avec ses réglages d'usine (--factory-startup) : le résultat ne
# dépend pas de tes préférences ni de ton fichier de démarrage.
set -euo pipefail
cd "$(dirname "$0")/.."
BLENDER="${BLENDER:-/Applications/Blender.app/Contents/MacOS/Blender}"
D=Assets/3d

command -v "$BLENDER" >/dev/null || { echo "✗ Blender introuvable : $BLENDER (indique son chemin avec BLENDER=...)" >&2; exit 1; }

# Lance Blender ; en cas d'échec, montre la fin du journal et arrête tout.
# --python-exit-code 1 (avant --python) : sans lui, Blender sort « sans erreur » même quand le script plante.
LOG="$(mktemp -t capri-blender)"
run_blender() {
    if ! "$BLENDER" -b --factory-startup "$@" >"$LOG" 2>&1; then
        tail -40 "$LOG" >&2
        echo "✗ Blender a échoué (journal complet : $LOG)" >&2
        exit 1
    fi
}

# Les fichiers à copier dans l'app : on les efface d'abord, pour être sûr de ne copier que ce que
# CE lancement a produit.
OUTS=("$D/capri.usdz" "$D/capri_clips.json")
rm -f "${OUTS[@]}"
if [ "${1:-}" != "animations" ]; then
    echo "▸ Squelette, poids et pose debout (rig.py)"
    rm -f "$D/palette.png"
    run_blender --python-exit-code 1 --python "$D/rig.py" -- "$D/capri_source.glb" "$D/capri_rigged.blend"
    grep -E "RIGSTATS|KNEE|STAND|FACE" "$LOG" || true
    OUTS+=("$D/palette.png")    # seul rig.py l'écrit ; sinon l'app garde sa palette actuelle
fi

echo "▸ Animations et export USDZ (anims.py)"
cp "$D/capri_rigged.blend" "$D/capri_anim.blend"
run_blender "$D/capri_anim.blend" --python-exit-code 1 --python "$D/anims.py" -- "$D/capri.usdz" "$D/capri_clips.json"
grep -E "CLIPS" "$LOG" | cut -c1-120 || true

echo "▸ Copie dans les ressources de l'app"
for f in "${OUTS[@]}"; do
    [ -s "$f" ] || { echo "✗ $f manquant : rien n'est copié dans l'app" >&2; exit 1; }
done
cp "${OUTS[@]}" Sources/Capri/Resources/Model3D/
rm -f "$D"/*.blend1 "$LOG"
echo "✓ Fini. Relance Capri avec ./Scripts/run.sh"

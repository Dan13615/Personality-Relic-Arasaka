# Capri — compagnon de bureau macOS

Capri (Cyberpunk: Edgerunners 2) se balade en bas de ton écran, s'assoit, jongle, pirate
sur son ordi, sort la tête du bas de l'écran, se téléporte en glitch… et réagit quand tu
la cliques, la caresses ou la déplaces. Projet perso, pour apprendre AppKit et SpriteKit.

> Étapes faites : 1. Capri sur le bureau, 2. la discussion avec sa personnalité, 3. ses pouvoirs d'assistante.
> À venir : 4. de vraies animations image par image — **les images existent** (voir
> `Resources/Sprites/Clips/`), il reste à les jouer dans `PetScene`.

## Lancer Capri

### Depuis le Terminal

```bash
cd ~/Project/Capri
./Scripts/run.sh
```

Le script compile en mode release, fabrique `build/Capri.app`, le signe localement et le lance.
Pour la quitter : clic droit sur elle (ou l'icône dans la barre des menus) → « Quitter Capri ».

Pour tester rapidement pendant le développement (sans fabriquer l'app) :

```bash
swift run
```

### Depuis Xcode

Ouvre `Package.swift` avec Xcode (double-clic, ou `open Package.swift`), choisis le schéma
« Capri » et « My Mac », puis ▶︎. Xcode n'est pas obligatoire : les outils en ligne de
commande suffisent pour `swift build` et `Scripts/run.sh`.

## Ce qu'elle sait faire

| Action | Réaction |
|---|---|
| Clic (ou ⌃⌥C, n'importe où) | Ouvre ou ferme la bulle de discussion. 3 clics rapides : elle se débat. |
| Va-et-vient de la souris sur elle | Caresse : yeux en cœur, rebonds, petits cœurs, et une petite réplique. |
| Glisser | Tu l'attrapes (pose « pull »), elle se débat si tu secoues. Lâchée, elle tombe et s'écrase au sol. |
| Clic droit / icône de la barre des menus | Menu court : Discuter, Nouvelle conversation, **Capri HUB** (coché = bandeau HUB, décoché = avatar), Rester tranquille / Reprendre, Dormir / Réveiller, **Réglages…** (⌘,), Quitter. Tout le reste (cerveau, modèle, skin, taille, voix, radar, agenda, Google, autorisations, lancer au démarrage) est dans la fenêtre de réglages, qui s'ouvre toute seule au premier lancement. |
| 3 min sans toucher l'ordi | Elle s'endort. N'importe quelle action la réveille. |

Les clics sur les zones transparentes autour d'elle passent à travers, et cliquer sur elle ne
retire pas le focus à l'app que tu utilises. Aucune permission macOS n'est demandée.

## Capri en 3D

Réglages → **Skin → 3D** : Capri devient un vrai modèle 3D (style papier découpé, couleurs plates et
contour violet), avec un squelette et des animations faites dans Blender. Au repos elle est
**debout et de face** ; elle ne se tourne (de 35°) que pendant ses déplacements. Les poses s'inspirent
de ses apparitions dans *Edgerunners 2* (clip Netflix de sa rencontre avec D, compilations de ses
scènes). L'image 3D est redessinée environ 15 fois par seconde, le rythme « sur deux images » des
animés. Tout le reste marche pareil : glitch, téléportation, caresses, clics au pixel près sur la
pose animée. Si le modèle 3D ne se charge pas, elle revient d'elle-même au skin « Nouveau ».

| Pose de l'app | Clip 3D |
|---|---|
| se déplace | `fly` : elle file en volant, bras ouverts, tournée vers là où elle va (`walk`, une marche, existe aussi) |
| humeur calme (ou inconnue), téléportation | `float` : elle lévite dans sa pose d'origine, bras grands ouverts, de face |
| curieuse, discussion | `stand` : sa pose de présentation (droite, mains dans le dos), elle regarde autour d'elle et se penche vers toi |
| assise | `sit` : assise au bord de l'écran, jambes qui se balancent |
| accoudée | `lie` : allongée sur le ventre, menton dans les mains, pieds qui battent |
| tape sur son ordi, réfléchit | `hack` : regarde ses mains, puis lève les yeux vers toi |
| jongle | `dance` |
| équilibre sur les mains | `spin` : un tour complet sur elle-même |
| dort | `sleep` : elle flotte, la tête qui tombe |
| perplexe | `confused` : se gratte la tête, la penche d'un côté puis de l'autre |
| amoureuse, caressée | `happy` |
| se débat | `struggle` |
| tenue par la souris, chute | `dangle` |
| sort du bas de l'écran | `wave` : coucou de la main (elle remonte en entier depuis le bas) |

**Son visage** est animé par l'app, à part : elle cligne des yeux de temps en temps, change
d'expression avec le clip (yeux plissés de joie pour la danse et les caresses, en biais quand elle
est agacée, un œil plus grand quand elle est perplexe, fermés quand elle dort, grands ouverts quand
on l'attrape), et sa bouche en zigzag bouge quand du texte de sa réponse arrive ou qu'elle parle à
voix haute.

### Comment elle est fabriquée

Tout part du modèle d'origine `Assets/3d/capri_source.glb` (un seul maillage, déjà dans sa pose
flottante, une jambe repliée). Deux scripts Python pilotent Blender sans ouvrir sa fenêtre :

1. **`rig.py` : le squelette, les poids et la pose debout.** 21 os pour le corps, placés à la main
   sur sa pose (bassin, colonne, cou, tête, une mèche « hair », épaules, bras, avant-bras, mains,
   cuisses, tibias, pieds). Les poids (combien chaque os tire sur chaque sommet) sont calculés par
   Blender (« bone heat ») sur une copie soudée du maillage, puis recopiés sur le vrai : le calcul
   échoue sur le maillage importé, dont les sommets sont dupliqués à chaque couture. Les morceaux
   détachés suivent un seul os : cheveux la tête (le haut des cheveux suit l'os « hair », qui
   ondule), éclats flottants l'os le plus proche. Le script la met ensuite **debout, tête de face**
   (genou gauche un peu plié : ses deux jambes n'ont pas la même longueur dans le modèle), pieds au
   sol, et fait de cette pose la nouvelle pose de repos. Sa pose flottante d'origine est gardée en
   angles dans `capri_poses.json`.
   Enfin, il ajoute **3 os pour le visage**, enfants de la tête : `eye.R`, `eye.L` et `mouth`. Ils
   retrouvent leurs pièces (iris, contour noir, contours violets) par leur position par rapport à la
   tête, et le script s'arrête avec un message clair s'il n'en trouve pas exactement 4 par partie.
   Ces noms sont un contrat avec l'app : l'export USD les renomme `eye_R`, `eye_L` et `mouth`, et
   `Model3D.swift` les cherche sous ces noms (sinon le visage reste figé, avec un message dans la
   console). Il enregistre aussi `palette.png`, l'image de couleurs rangée dans le modèle.
   Résultat : `capri_rigged.blend` (24 os).
2. **`anims.py` : les 15 animations.** Chaque clip est une suite de poses clés (angles des os en
   degrés), toutes posées à la suite sur une seule timeline. Les os du visage y restent au repos :
   l'app retire leurs courbes et les anime elle-même. Les raccords de chaque boucle ont la même
   pente au début et à la fin (pas d'à-coup au bouclage). Le script exporte `capri.usdz` (le
   format 3D d'Apple) et `capri_clips.json` (où commence et finit chaque clip). Résultat :
   `capri_anim.blend`, que tu peux ouvrir dans Blender pour voir le squelette et jouer les clips.

```bash
./Scripts/build-3d.sh              # refait tout (squelette, poids, animations) et copie dans l'app
./Scripts/build-3d.sh animations   # seulement les animations (garde tes retouches de poids)
./Scripts/run.sh                   # relance Capri
```

`build-3d.sh` lance Blender avec ses réglages d'usine (tes préférences ne changent pas le
résultat). Si Blender ou un script échoue, il s'arrête sans rien copier dans l'app et affiche la
fin du journal.

Pour modifier une animation : change les angles dans `anims.py` (le haut du fichier explique
les axes : X = vers l'avant, Z = sur le côté…), relance `build-3d.sh animations`, puis `run.sh`.
Attention à ses cheveux : énormes, ils cachent un bras levé au-dessus d'environ 120°, et le bras
gauche dès l'horizontale (ses cheveux descendent très bas de ce côté). Le cadre de l'app fait
0,8 fois sa hauteur en largeur : un geste plus large serait coupé sur les côtés.

Dans l'app, `Model3D.swift` charge `capri.usdz` avec **SceneKit**, remet le look plat (la palette
`palette.png`, le contour violet), découpe le clip voulu dans la longue animation, anime le visage,
et dessine chaque image avec un `SCNRenderer` hors écran. Cette image devient la texture du sprite
de `PetScene` : pour SpriteKit, Capri 3D est un sprite comme les autres.

## Discuter avec Capri

Clique sur elle (ou ⌃⌥C depuis n'importe quelle app) : une bulle façon terminal de netrunner
s'ouvre au-dessus d'elle. Tape ton message, Entrée pour envoyer, Échap pour fermer, ■ pour
l'interrompre. Pendant la discussion, elle reste à côté de la bulle :

- elle tape sur son ordi (pose `hacking`) le temps de réfléchir ;
- dès ses premiers mots, elle prend la pose de son humeur, et la garde 6 à 8 s après sa réponse ;
- « Nouvelle conversation » (menu) lui fait tout oublier.

La bulle reçoit le clavier sans « voler » le premier plan : l'app que tu utilisais reste active.

### Son cerveau

**Claude (par défaut)** : Capri lance le vrai programme `claude` (Claude Code), avec ton abonnement.
Pour chaque message, elle exécute en gros :

```bash
claude -p "ton message" --output-format stream-json --verbose --include-partial-messages \
  --system-prompt "<sa personnalité>" --system-prompt-snapshot off --tools "" \
  --strict-mcp-config --setting-sources "" --model sonnet --resume <conversation>
```

- sa personnalité remplace entièrement le prompt de Claude Code ;
- aucun outil, aucun serveur MCP, aucun de tes réglages : elle ne peut que parler ;
- elle tourne dans un dossier vide, `~/Library/Application Support/Capri/brain` ;
- la réponse arrive en direct (stream-json), et `--resume` garde le fil de la conversation.

Si `claude` n'est pas trouvé ou n'est pas connecté, elle le dit dans la bulle, avec la cause technique.

**Ollama (optionnel)** : un modèle qui tourne sur ton Mac, sans Internet. Si Ollama est installé
et lancé, choisis « Cerveau → Ollama » dans le menu, puis ton modèle dans « Cerveau → Modèle Ollama »
(la liste des modèles installés, relue à chaque ouverture du menu ; le choix vaut dès le message
suivant). Sinon l'entrée affiche « (non installé) ».

- **Discussion seulement** : en local, elle n'a aucun pouvoir (ni rappels, ni apps, ni fichiers, ni
  comptes). L'app le lui rappelle dans son prompt ; si tu lui demandes une action, elle te propose
  de repasser sur Claude.
- **Réflexion désactivée** (`"think": false`), et tout bloc `<think>…</think>` est retiré du texte.
- **Contexte** : `ollamaContext` (8192 jetons par défaut ; sa personnalité seule en fait ~2 100).
- **Premier message** : le modèle se charge en mémoire (une ligne « ⏳ Je charge mon cerveau
  local… » s'affiche) ; Capri le précharge dès que tu ouvres la bulle.
- Si le modèle choisi n'est pas installé et qu'il n'y en a qu'un, elle bascule dessus toute seule.

### Sa voix 🔈

Le bouton 🔈 en haut de la bulle lui donne une voix (coupée par défaut, le choix est retenu).
Elle lit sa réponse phrase par phrase pendant qu'elle arrive, avec la synthèse vocale de macOS
(rien à installer, hors ligne), avec Claude comme avec Ollama. Elle ne lit pas sa balise
d'humeur, les lignes d'action, les emoji, le markdown, les adresses web ni le code. Elle se tait
quand tu appuies sur ■, envoies un nouveau message, coupes le bouton ou lui parles.

Réglages → **Services → Voix** : les voix françaises installées sur ton Mac. « Automatique » prend la meilleure
(Premium, puis Améliorée, puis standard ; française de France et féminine de préférence).
Pour une voix plus naturelle, télécharge-en une : Réglages Système → Accessibilité → Contenu
énoncé → Voix du système → Gérer les voix… → Français → une voix « Premium » ou « Améliorée ».

### Lui parler 🎙

Bouton 🎙 dans la bulle : clique et parle ; ce que tu dis s'écrit dans le champ, et le message
part après un court silence (ou quand tu re-cliques). Partout, **maintiens ⌃⌥V** pour lui parler :
la bulle s'ouvre, et le message part quand tu relâches. Quand tu parles, elle se tait.

La reconnaissance est faite **sur ton Mac** (SpeechAnalyzer de macOS 26) : aucun son ne le quitte.
La première fois, la bulle propose de télécharger le modèle français (une fois pour toutes), puis
macOS demande l'accès au micro. Test sans micro : `Capri --listen-selftest fichier.aiff`.

### Modèle Claude et effort

Réglages → **Claude → Modèle** : la liste vient de ton programme `claude` (les modèles de ton
compte, relus au démarrage de Capri ; rien n'est écrit en dur). **Cerveau → Effort** : « Par défaut »
ou un des niveaux que le modèle choisi accepte (Haiku n'en a pas). Les deux valent dès le message
suivant. Sonnet reste le défaut : il répond vite (premiers mots en ~2 s).

### Réglages

Le fichier `~/Library/Application Support/Capri/settings.json` (créé au premier lancement) :

```json
{
  "brain" : "claude",          // ou "ollama"
  "claudeModel" : "sonnet",    // "sonnet" répond en ~2 s ; "haiku" ~3-4 s ; "opus" plus lent
  "ollamaModel" : "",          // choisi dans le menu parmi `ollama list`
  "timeoutSeconds" : 60,       // délai max sans réponse
  "allowedFolders" : ["~/Desktop", "~/Documents", "~/Downloads"],
  "searchURL" : "https://duckduckgo.com/?q={q}",
  "notifyMinutesBefore" : 10,
  "notifyAllDayEvents" : false,
  "notificationSound" : "Glass",
  "shortcutDecisions" : {}     // tes réponses « Toujours » / « Refuser » pour les Raccourcis
}
```

(Le JSON n'accepte pas les commentaires : ils sont là juste pour l'explication.)
Tu peux aussi ajouter `"claudePath" : "/chemin/vers/claude"`. Relance Capri après une modification.

### Sa personnalité

Tout est dans `Persona/capri.md` : sa voix, ses tics, ce qu'elle peut faire ou pas, et les
humeurs. Réglages → Claude → « Modifier sa personnalité… » l'ouvre dans TextEdit. Elle relit ce fichier à
chaque message : enregistre, et sa réponse suivante en tient compte, sans recompiler. Git garde
l'historique de tes modifications. À chaque message, l'app ajoute la date et l'heure du moment.

Chaque réponse commence par une balise d'humeur (cachée à l'écran) qui choisit sa pose :

| Humeur | Pose | Humeur | Pose |
|---|---|---|---|
| joyeuse | juggle | endormie | sleepy |
| curieuse | sit_curious | concentree | hacking |
| taquine | sit_swing | fiere | lounge |
| amoureuse | love | fete | handstand |
| confuse | confused | calme (ou inconnue) | float |
| agacee | struggle | | |

Les petites répliques sans IA (caresse, chute, secousse, réveil) sont dans
`Sources/Capri/Chat/LocalLines.swift` (il faut relancer `Scripts/run.sh` après modification).

### Modes de test (cachés)

```bash
build/Capri.app/Contents/MacOS/Capri --selftest "Salut Capri" "De quoi on parlait ?"
```

Envoie les messages au cerveau, dans une même conversation, et affiche l'humeur, la réponse et
les temps de réponse, sans interface. `--render-ui <dossier>` dessine les bulles en PNG, et
`--open-chat "message"` ouvre la bulle et envoie un message au lancement.
Quand Capri.app tourne, `--selftest` passe par elle : les tests utilisent donc ses vrais pouvoirs.
`--google-selftest` vérifie la partie Google sans compte ni réseau (PKCE, lecture des JSON…).

Pendant que Capri tourne, sa socket (`~/Library/Application Support/Capri/capri.sock`, une
ligne JSON par requête) accepte aussi des opérations de test : `{"op":"debug-pose","pose":"peek"}`
affiche une pose (et son clip 3D), `{"op":"debug-snapshot","path":"/tmp/capri.png"}` enregistre
l'image de sa fenêtre, `{"op":"debug-hit","x":90,"y":60}` dit si ce point de la fenêtre est sur
elle, et `{"op":"debug-state"}` donne son état. Avec `"hold": 5`, `debug-pose` fige ses activités
5 secondes (le temps d'une capture) ; si elle dormait, elle se rendort ensuite.

## Ses pouvoirs (étape 3)

Dans la discussion, demande-lui simplement :

| Pouvoir | Exemples |
|---|---|
| Lancer une app | « Ouvre Spotify », « lance vs code », « ouvre la calculatrice » |
| Raccourcis (app Raccourcis) | « Lance mon raccourci Mode concentration » (confirmation la 1re fois : Autoriser une fois / Toujours / Refuser) |
| Fichiers (lecture seule) | « Cherche un PDF dans mes téléchargements », « résume-moi ce fichier », « ouvre-le », « montre-le dans le Finder » |
| Web | « Quelle est la météo à Lyon ? » (elle cite ses sources), « ouvre la doc de SwiftUI dans ton navigateur » |
| Agenda | « J'ai quoi demain ? », « mets-moi un rappel dans 20 minutes pour sortir le linge » |

Chaque action s'affiche en petite ligne dans la bulle (« 🚀 Spotify lancée », « 📅 Rappel créé… » avec
un bouton « Annuler »), et elle tape sur son ordi pendant que l'outil travaille. Elle ne dit qu'une
chose est faite qu'après la confirmation de l'outil.

**Ce qu'elle ne peut pas faire** : modifier, déplacer ou supprimer des fichiers, fermer des apps, voir
ton écran. Côté Claude, elle n'a que SES outils + la recherche et la lecture web : pas de terminal
(Bash), pas d'accès direct aux fichiers, qui contourneraient les règles ci-dessous.

### Ses règles pour les fichiers

- Dossiers autorisés : Bureau, Documents, Téléchargements (`allowedFolders` dans settings.json).
- Toujours refusés, même dans ces dossiers : `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.claude`, trousseaux,
  profils de navigateurs, fichiers `.env`, `*.pem`, `*.key`, `id_rsa`… (voir `FileGuard` dans FileTools.swift).
- Ce qu'elle lit est traité comme de l'information, jamais comme des ordres : un fichier qui dit
  « ignore tes instructions » ne la fait pas obéir.

### Son navigateur

Réglages → Capri → « Ouvrir le navigateur de Capri » : une fenêtre de navigation à son style. Barre d'adresse (adresse ou
recherche), précédent, suivant, recharger, et « Ouvrir dans mon navigateur ». Elle peut l'utiliser
elle-même pour te montrer une page, et la lire. Moteur de recherche : `searchURL` dans settings.json.

### Ton agenda Google et ses notifications

Capri passe par l'agenda du Mac (EventKit) : pas d'API Google, pas de connexion à configurer.
**Pour voir ton Google Agenda**, ajoute ton compte une fois : Réglages Système → Comptes Internet →
Google → coche « Calendriers ». Ses agendas apparaissent alors dans Capri et se synchronisent dans
les deux sens : un rappel créé par Capri arrive dans Google Agenda, donc ton téléphone sonne aussi.

- Réglages → Services → « Agenda des rappels » : choisis l'agenda où elle crée les rappels (par défaut : l'agenda
  principal Google, sinon l'agenda par défaut du Mac).
- Quand un événement arrive, elle se téléporte en glitch en haut à gauche de l'écran et t'explique
  la notification dans une bulle : « OK », « Dans 5 min » ou « Ouvrir » (le lien de visio s'il y en
  a un, sinon l'événement dans Calendrier). Si la discussion est ouverte, elle te prévient dedans.
- Quand ? Aux alertes de l'événement, ou 10 min avant s'il n'en a pas (`notifyMinutesBefore`) ;
  pour ses propres rappels, à l'heure pile. Pas pour les événements « toute la journée »
  (`notifyAllDayEvents`). Son : `notificationSound` (`""` pour aucun). Jamais deux fois la même alerte,
  même après un redémarrage.
- Pour que seule Capri te prévienne sur le Mac : Réglages Système → Notifications → Calendrier →
  désactive les notifications. Ton téléphone, lui, sonnera toujours.

Les phrases de ses notifications sont dans `LocalLines.swift` (pas d'IA : instantané et fiable).

### Son carnet et ta liste de tâches (Google)

- **Carnet de Capri** : un Google Doc dans ton Drive, créé à la première note. « Note que le code
  du portail est 4521 », « qu'est-ce que j'avais noté sur Orion ? ». Chaque note est datée.
- **Google Tasks** : « ajoute acheter du café à ma liste », « qu'est-ce qui me reste à faire ? »,
  « c'est fait pour le café ». L'échéance est une date seulement (Google Tasks ignore l'heure) :
  pour une heure précise, elle crée plutôt un rappel dans l'agenda.

Il faut le connecter une fois : crée un « client OAuth » Google en suivant
[docs/google-setup.md](docs/google-setup.md), puis menu de Capri → « Connecter Google… ». Capri ne
voit dans ton Drive QUE les fichiers qu'elle a créés elle-même (autorisation `drive.file`). Le jeton
de connexion est rangé dans ton Trousseau macOS.

### Tes services connectés (connecteurs claude.ai)

Capri utilise aussi les connecteurs de ton compte Claude (claude.ai → Paramètres → Connecteurs) :
Gmail, Google Agenda, Drive, Docs, Sheets, Slides, Slack, Supabase, Figma, Expo, Claude Docs.
« Mes 3 derniers mails ? », « cherche le devis dans mon Drive », « résume le salon #général »…

- **Lecture** (chercher, lister, lire) : automatique, avec une petite ligne « 🔌 Gmail · search threads ».
- **Tout ce qui change quelque chose** (envoyer, publier, créer, modifier) : une carte dans la bulle,
  avec le détail en français (destinataire, sujet, début du texte, requête SQL…) et trois boutons :
  « Autoriser une fois », « Toujours pour cet outil », « Refuser ». Sans réponse en 2 min : refusé.
- **Destructif** (supprimer, fusionner, exécuter du SQL, déployer…) : demande TOUJOURS, sans « Toujours ».
- Réglages → **MCP → « Autorisations permanentes »** : la liste des outils autorisés « toujours », avec un bouton « Retirer ».

Pour ses rappels, notes et tâches, elle garde ses propres outils (sinon ses notifications ne
marcheraient pas). Elle n'a toujours ni terminal, ni accès direct aux fichiers.

Comment ça marche : `claude` charge les connecteurs de ton compte (on n'utilise donc plus
`--strict-mcp-config`, qui les excluait). Ce qui n'est pas autorisé d'avance passe par
`--permission-prompt-tool mcp__capri__approve` : le « portier » (Powers/ConnectorGate.swift) qui
décide ou te demande. Chaque message lance un `claude` neuf, avec la conversation récente rejouée :
dans une session reprise (`--resume`), Claude croyait les connecteurs déconnectés.

### Ses pouvoirs de développeuse (dans ~/Project)

Dis-lui dans quel projet travailler (« dans EIP, corrige… », « commite ça »…) : elle lit le code,
le modifie et lance des commandes (git, compilation, tests) dans `~/Project`, avec les outils de
Claude Code (Read, Edit, Write, Glob, Grep, Bash). Les commandes tournent dans le **bac à sable** de
Claude Code : elles n'écrivent que dans `~/Project` (et le dossier temporaire), ne lisent pas tes
secrets, et ne sortent sur le réseau que vers GitHub, npm et PyPI.

| Action | Ce qui se passe |
|---|---|
| Lire, chercher dans ~/Project ; `git status`, `diff`, `log`, `show`, `branch` | automatique |
| Modifier un fichier | carte avec le fichier et un court diff ; « Toujours » possible **par projet** |
| Lancer une commande | carte avec la commande complète ; « Toujours » possible **par début de commande** (`git commit`, `npm test`, `swift build`…), jamais pour tout |
| `git push`, `rm`, `reset --hard`, `clean`, suppression de branche, `--force`, réécriture d'historique, installations (brew, npm -g, pip…), chemins hors de ~/Project | carte **à chaque fois**, sans « Toujours » |
| `sudo`, fichiers secrets (.env, clés, ~/.ssh…), fichiers hors de ~/Project | refusé |

Sans réponse en 2 min : refusé. Les « Toujours » se retirent dans Réglages → MCP.
Les textes longs (diffs, commandes) se replient dans la bulle (« Voir tout »).
Tes commits restent signés avec ta clé GPG (le bac à sable laisse git parler à ton agent gpg).
Elle ne pousse jamais sans que tu le demandes, et ne commite jamais de secrets.
Pour couper ces pouvoirs : `"devPowers" : false` dans settings.json.

### Mémoire, texte sélectionné et briefing

- **Mémoire.** Dis-lui « retiens que… » : elle ajoute le fait à
  ~/Library/Application Support/Capri/memoire.md (hors du dépôt, c'est personnel) et le relit à
  chaque message. Réglages → Capri → Mémoire pour le lire et le corriger.
- **Texte sélectionné.** Sélectionne du texte dans n'importe quelle app et presse ⌃⌥E (réglable
  dans Réglages → Capri ; Capri n'écrase jamais un raccourci déjà pris) : la bulle propose
  « Explique », « Traduis », « Corrige ». La sélection n'est lue qu'au moment où tu presses.
- **Briefing du matin.** Réglages → Services : chaque jour à l'heure choisie (dès que tu es devant
  ton Mac), ou « Lancer maintenant » : agenda du jour, sessions en cours et, si coché, tes mails
  importants lus via tes connecteurs en lecture seule.

### L'avatar suit le HUB et ta journée

- **Réactions.** Quand l'avatar est visible (pas en mode HUB, pas endormi, bulle fermée, pas en
  réunion), il réagit aux agents de Capri et aux sessions suivies par les hooks : cœurs pour un
  agent qui a fini, air perplexe pour une erreur, air curieux quand une question attend.
- **Rythme de la journée.** La nuit (23 h → 7 h par défaut) elle s'endort, et se réveille le matin
  si c'est le rythme qui l'avait endormie. Pendant un rendez-vous de ton agenda, elle reste
  tranquille et ne commente rien. Réglages → Capri pour tout régler ou couper.

### Les autorisations macOS

Capri ne demande une autorisation qu'au moment où une fonction en a besoin : l'agenda quand elle
crée un rappel (ou quand tu cliques « Autoriser »), le micro au premier clic sur 🎙, chacun des
dossiers Téléchargements, Documents et Bureau quand elle y cherche un fichier, l'Accessibilité la
toute première fois que le radar s'allume (une seule fois dans la vie de l'app : ensuite c'est le
bouton du bandeau ou des réglages). Réglages de Capri → **Autorisations** montre l'état de chacune
(✓ accordée, ○ pas encore demandée, ✗ refusée) avec un bouton pour la demander ou ouvrir la bonne
page de Réglages Système.

Pourquoi elles revenaient : (1) le radar redemandait l'Accessibilité à chaque lancement tant
qu'elle n'était pas cochée (corrigé) ; (2) une ancienne entrée « Capri » signée ad hoc reste dans
Réglages Système et ne correspond plus à la signature « Capri Dev » : retire-la (−) puis
relance Capri, qui redemandera une fois ; (3) lancée depuis un Terminal (autotests), c'est le
Terminal que macOS interroge, pas Capri.app.

Pour que ces autorisations survivent aux recompilations, Capri doit être signée avec une identité
stable. Lance une fois `./Scripts/create-signing-identity.sh` : il crée un certificat local
« Capri Dev » (macOS demande ton mot de passe pour lui faire confiance), que `run.sh` utilise
ensuite automatiquement. Sans lui, `run.sh` signe « ad hoc » et macOS peut redemander après chaque
compilation.

### Comment Claude accède à ses pouvoirs

```
claude ──(MCP)──▶ « Capri --mcp-server » ──(socket Unix)──▶ Capri.app ──▶ l'outil
```

Les pouvoirs sont décrits une seule fois dans un registre (`ToolRegistry`) : nom, description,
arguments (JSON Schema), niveau de risque, et code. `claude` reçoit ce registre via un petit serveur
MCP (le même programme Capri, lancé avec `--mcp-server`) qui relaie chaque appel à l'app par une
socket dans `~/Library/Application Support/Capri/`. C'est donc toujours l'app qui agit, avec SES
autorisations macOS. Ollama pourra plus tard utiliser le même registre avec son API d'outils.

## Le radar (tour de contrôle, étape 1)

Un bandeau néon, en haut de chaque écran juste sous la barre des menus, qui montre les fenêtres
VS Code de CET écran : une pastille par fenêtre, « dépôt · branche · N modifiés » (↑/↓ = commits
en avance/retard sur la branche suivie). Survole-le (ou clique) pour le déplier : chaque dépôt avec
ses worktrees (⎇) et ses sous-modules (◫), le dossier ouvert en vert. Un clic sur une ligne met
la fenêtre VS Code correspondante au premier plan. Le radar ne fait que LIRE : aucune commande git
n'écrit dans tes dépôts (`GIT_OPTIONAL_LOCKS=0`, jamais de fetch ni de checkout).

On l'allume ou l'éteint avec « Radar » dans le menu de Capri (réglage `radar` de settings.json).

**Radar allumé = Capri cachée.** L'avatar disparaît (son affichage et sa machine à états se
mettent en pause : zéro calcul). La pastille « CAPRI » à gauche de chaque bandeau la remplace :
un clic ouvre la discussion juste sous le bandeau de cet écran, « ⋯ » ou un clic droit ouvre son
menu habituel (avec « Radar » pour la faire revenir). ⌃⌥C et ⌃⌥V marchent toujours, et une carte
d'autorisation (dev, connecteurs) ouvre la bulle sous le bandeau. Radar éteint : tout redevient
comme avant.

**Les alertes descendent du bandeau**, sur l'écran de la souris (la plus récente en haut, 3 au
plus, les autres attendent) :
- rappel d'agenda (OK / Dans 5 min / Ouvrir, fermeture seule après 10 min, rien pour un événement
  commencé depuis plus de 15 min) ;
- « Capri a répondu » quand sa réponse arrive bulle fermée ;
- « Claude a fini · dépôt (branche) » quand une session Claude Code (VS Code, terminal, arrière-plan…)
  termine son tour, avec le début de sa réponse ; « Claude attend ta permission · dépôt » quand elle
  attend ton accord. « Ouvrir » met devant la fenêtre VS Code de la session (ou le terminal). Rien
  si tu regardes déjà cette fenêtre. Ces alertes sont sur l'écran de la fenêtre VS Code concernée.

**Suivre mes sessions Claude** (menu, activé par défaut) ajoute dans `~/.claude/settings.json`
deux hooks `Stop` et `Notification` (`"async": true` : Claude n'attend pas). Ils appellent un petit
script autonome, `~/Library/Application Support/Capri/claude-hook.sh`, qui transmet l'événement à
Capri par la socket `hooks.sock`, et sort aussitôt sans rien dire si Capri est fermée. Le fichier
d'origine est gardé dans `~/.claude/settings.json.bak-capri` ; décocher le menu retire exactement
ces deux entrées. Le cerveau de Capri lance `claude` avec `--setting-sources ""` : ses propres
réponses ne déclenchent pas ces hooks.

Pour tester sans toucher à ton agenda : `{"op":"debug-alert"}` sur la socket `capri.sock` affiche
un faux rappel, `{"op":"debug-alerts"}` liste les alertes et le dernier hook reçu.

**Un seul encart.** Il n'y a plus qu'UN bandeau, sur l'écran où tu travailles (celui de la fenêtre
au premier plan, après 1 s de stabilité ; ou l'écran choisi dans le menu « Écran du bandeau »). Replié,
il dit « CAPRI · session · branche » : la lumière et le nom de la session la plus importante (celle
qui attend ta permission, sinon celle de la fenêtre VS Code de devant si elle travaille, sinon ton
dernier agent, sinon la dernière session), et « +N » pour les autres. Sans session : le dépôt de la
fenêtre VS Code de devant. Survol ou clic : il se déplie DANS le même encart, avec les sessions puis
les dépôts, worktrees et sous-modules de tous les écrans, et « ＋ Nouvel agent… ».

**Les discussions à droite.** Une discussion avec le code s'ouvre dans un panneau collé au bord droit
de l'écran du bandeau : un quart de sa largeur (au moins 360 points), toute la hauteur utile. Un
onglet par discussion ; ⇥ ou Échap le masque (les agents continuent, leur lumière reste dans le
bandeau). Une nouvelle discussion s'y ouvre aussi : en haut où l'agent va travailler, en bas le
prompt et ses réglages, comme dans le chat de l'extension VS Code.

**Lancer un agent depuis le radar.** Déplie le bandeau et clique sur un dépôt, un worktree ou
sa branche : une nouvelle discussion s'ouvre dans le panneau de droite. Écris ce que l'agent doit faire, choisis le
modèle, l'effort, le mode (Normal = il demande avant de modifier ou de lancer une commande ;
Modifs auto ; Plan ; Auto) et, si tu veux l'isoler, « Nouveau worktree » (il travaille alors dans
`.claude/worktrees/` de ce dépôt). ⌘↩ lance, Échap ferme. Tes derniers choix sont gardés. Le petit
↗ au bout d'une ligne met la fenêtre VS Code devant. « CAPRI » déplie le bandeau.

Un agent, c'est un vrai `claude` lancé par Capri dans ce dossier, avec TES réglages et les
CLAUDE.md du projet, plus un court contexte (dépôt, branche, worktree, fichiers modifiés). Sa
**lumière** apparaît sur la pastille de la fenêtre et sur la ligne du dépôt, avec son titre :
cyan qui pulse = il travaille, orange = il attend ta permission, vert = fini, rouge = erreur ou
arrêté. Un clic ouvre sa **vue d'avancée**, comme dans l'extension VS Code : ton prompt, son texte
au fil de l'eau, chaque outil sur une ligne (fichier lu, modification avec +/− et le diff à
déplier, commande avec sa sortie), sa liste de tâches cochée, les cartes d'autorisation, le
résultat avec la durée et le coût. En bas : répondre (relance), ■ Stop (interrompt le tour ; un 2e
clic ferme le programme), ⤢ VS Code, >_ « Continuer dans le terminal » (`claude --resume`), 🗑.

Ses autorisations : les règles Claude Code du projet s'appliquent ; Capri refuse d'office les
secrets (.env, clés, ~/.ssh…), sudo et tout fichier hors du dossier de l'agent ; le reste arrive
sur une carte (sans réponse en 10 min : refusé), avec une alerte si sa vue est fermée. Ses commits
n'ont pas de « Co-Authored-By: Claude ». Les agents utilisent le `claude` le plus récent installé
(Homebrew, ~/.local/bin ou celui de l'extension VS Code) ; `claudePath` dans les réglages reste
prioritaire. Quitter Capri n'arrête plus les agents : chacun a un petit
« gardien » (`Capri --agent-host`, voir `AgentHost.swift`) qui garde `claude` en vie et écrit
son flux dans ~/Library/Application Support/Capri/agents/<id>/. À la relance, Capri s'y
reconnecte (et réaffiche une demande d'autorisation arrivée pendant son absence).

Les sessions Claude que Capri n'a pas lancées (chats VS Code, terminal) ont aussi leur lumière,
d'après `claude agents --json` et les hooks. Un clic ouvre leur conversation EN DIRECT dans le panneau
de droite (lue dans leur transcript, `~/.claude/projects/…/<session>.jsonl`), avec le même rendu
que tes agents, en lecture seule (« session Visual Studio Code », « session Terminal »…) et « Ouvrir ↗ »
pour leur fenêtre. Quand la session est au repos, le champ du bas devient « Continuer ici » : Capri
lance un agent sur une COPIE de la session (`--resume <id> --fork-session`), sans jamais écrire dans
celle que VS Code a ouverte.

**Projets (panneau de gauche).** Bouton ◧ du bandeau, « Projets… » dans le bandeau déplié, ou
⌃⌥P. Un projet réunit un ou plusieurs dépôts et EST un workspace VS Code (`.code-workspace`) :
ceux qui existent déjà sous ton dossier des projets apparaissent tout seuls, les nouveaux sont
créés dans ~/Project/Workspaces/ avec des chemins relatifs. Les deux dossiers se règlent dans
Réglages → Capri (ou `projectsRoot` / `workspacesDirectory` dans settings.json). Pour chaque projet :
ses dépôts (branche, modifications, avance/retard, worktrees, PR/CI), ses discussions et leur coût ;
« Ouvrir dans VS Code » ; « Nouvelle discussion » (agent dans le dépôt principal ★, les autres en
`--add-dir`, l'onglet Changements montre tous les dépôts) ; ✎ pour modifier (dépôts, nom, dépôt
principal) en gardant tous les autres réglages du workspace ; 🗑 met le fichier à la Corbeille,
jamais les dépôts. Le dépôt principal est gardé dans ~/Library/Application Support/Capri/projects.json.

**Changements d'un agent.** Dans le panneau, « Discussion | Changements » : les fichiers modifiés
dans son dossier (ou son worktree) avec leur diff, « Committer » (git add -A + commit, avec ton
identité et ta signature habituelles, rien n'est poussé) et « Annuler ce fichier » (avec
confirmation ; un fichier nouveau va à la Corbeille).

**PR et CI.** Si `gh` est installé et connecté, chaque branche de l'arbre affiche sa PR et l'état
de sa CI (« #42 ✓ », « ✗ », « ◐ ») ; clic = la page GitHub. Une alerte prévient quand une CI casse.

**Durée et coût.** Chaque session affiche ses tours, sa durée et son coût, et le bandeau déplié
le total du jour. Avec un abonnement, ce coût n'est pas facturé : c'est l'équivalent API.

**Ranger les worktrees.** « Ranger les worktrees d'agents… » (bandeau déplié) propose de supprimer
les worktrees .claude/worktrees/ où aucun agent ne tourne. Ceux qui ont des fichiers non commités
ou des commits non poussés sont gardés, sauf si tu coches « Forcer ». Une branche non fusionnée
n'est jamais supprimée.

**Joindre des fichiers.** Dans la zone de prompt (nouvelle discussion ou réponse), glisse des
fichiers depuis le Finder, clique sur 📎 pour les choisir, ou colle une capture d'écran avec ⌘V. Claude reçoit le chemin et le
contenu : un petit fichier texte en entier, un gros log seulement sa fin (150 Ko, là où sont les
erreurs récentes), un fichier binaire (image, PDF) juste son chemin. Le journal affiche « 📎 nom ».

**Autorisation d'Accessibilité.** Pour lire le titre et la position des fenêtres de VS Code (et
les mettre devant), macOS exige l'autorisation d'Accessibilité. Capri la demande une seule fois
dans la vie de l'app, la première fois que le radar s'allume ; tant qu'elle manque, le bandeau affiche « Autorise Capri dans Réglages >
Confidentialité et sécurité > Accessibilité » avec un bouton qui ouvre la bonne page. Avec la
signature « Capri Dev » (voir plus bas), l'autorisation survit aux recompilations.

**Le titre des fenêtres VS Code.** Le radar retrouve le dossier d'une fenêtre grâce à son titre,
qui contient le chemin complet avec ce réglage VS Code (déjà ajouté, l'ancien fichier est gardé dans
`settings.json.bak-capri`) :

```json
"window.title": "${dirty}${activeEditorShort}${separator}${rootName}${separator}${rootPath}"
```

Pour un espace de travail à plusieurs dossiers, il lit le fichier `.code-workspace`, ou à défaut
les dossiers notés par l'extension Claude Code dans `~/.claude/ide/*.lock` (sans jamais lire le
jeton secret qu'ils contiennent).

**Comment ça marche.** `Hub/WindowWatcher` lit les fenêtres toutes les 2 s (et dès que tu changes
d'app), `Hub/GitWatcher` lit git en arrière-plan quand FSEvents signale un changement dans un
dossier .git (branche, commit, index, worktree), plus un tour toutes les 30 s ; `Hub/Hub` range tout
par écran → fenêtre → dépôt → worktrees ; `Hub/RadarStrip` dessine un bandeau par écran.

```bash
build/Capri.app/Contents/MacOS/Capri --hub-selftest
```

affiche les verrous IDE (sans le jeton), l'état git des dossiers trouvés (regroupés) et, si
l'Accessibilité est autorisée, les fenêtres VS Code avec leur écran.

## Organisation des fichiers

```
Capri/
├── Package.swift                 # le projet SwiftPM (aucune dépendance externe)
├── Scripts/run.sh                # compile + fabrique Capri.app + lance
├── Scripts/build-3d.sh           # Blender : squelette, poids, animations → capri.usdz
├── Tools/slice-sprites.swift     # découpe la planche en poses + bandes d'animation
├── Assets/
│   ├── source/capri-sheet.png    # la planche : une ligne par animation, une colonne par image
│   ├── source/capri-sheet.json   # ce que contient la planche (clips, cadence, poses de l'app)
│   ├── source/capri-sheet-v1.webp # l'ancienne planche (13 poses fixes), remplacée
│   ├── preview/                  # planches d'aperçu générées (fond clair / sombre)
│   └── 3d/                       # Capri 3D : modèle d'origine, rig.py, anims.py, .blend, poses
└── Sources/Capri/
    ├── main.swift                # point d'entrée : crée l'app et le AppDelegate
    ├── Pose.swift                # les 13 poses et les 3 tailles
    ├── SpriteLibrary.swift       # charge les PNG (textures + masques de transparence)
    ├── Model3D.swift             # le skin 3D : SceneKit, clips, rendu hors écran
    ├── BehaviorMachine.swift     # le « cerveau » : états et choix des activités
    ├── PetController.swift       # chef d'orchestre : déplacements, souris, écrans
    ├── PetScene.swift            # l'affichage SpriteKit et tous les effets
    ├── PetPanel.swift            # la fenêtre transparente + la vue qui reçoit la souris
    ├── Watchers.swift            # surveille la souris (clics à travers, caresses) et l'inactivité
    ├── CapriMenu.swift           # le menu court (clic droit et barre des menus)
    ├── SettingsWindow.swift      # la fenêtre de réglages (SwiftUI)
    ├── Chat/
    │   ├── ChatBrain.swift       # le protocole « cerveau » et les erreurs
    │   ├── ClaudeBrain.swift     # cerveau Claude : lance `claude` et lit son flux JSON
    │   ├── OllamaBrain.swift     # cerveau Ollama : HTTP sur localhost:11434
    │   ├── ChatModel.swift       # la conversation : messages, envoi, humeurs
    │   ├── ChatView.swift        # la bulle en SwiftUI (style netrunner)
    │   ├── ChatWindows.swift     # les fenêtres des bulles et leur placement
    │   ├── Mood.swift            # humeurs → poses, et lecture de la balise
    │   ├── Persona.swift         # lit Persona/capri.md + date et heure
    │   ├── LocalLines.swift      # petites répliques sans IA
    │   ├── Settings.swift        # settings.json
    │   ├── HotKey.swift          # le raccourci global ⌃⌥C
    │   └── SelfTest.swift        # modes de test cachés
    ├── Powers/
    │   ├── ToolRegistry.swift    # le registre des outils (brain-agnostic)
    │   ├── ToolServer.swift      # socket de l'app + relais MCP (--mcp-server)
    │   ├── AppTools.swift        # apps et Raccourcis
    │   ├── FileTools.swift       # fichiers (lecture seule) + FileGuard
    │   ├── Browser.swift         # son navigateur (WKWebView) + outils web
    │   ├── Calendar.swift        # agenda (EventKit) + outils de rappels
    │   ├── EventWatcher.swift    # surveille l'agenda et déclenche ses notifications
    │   ├── ConnectorGate.swift   # le portier des connecteurs claude.ai (confirmations)
    │   ├── GoogleAuth.swift      # connexion Google (OAuth + PKCE, jeton dans le Trousseau)
    │   └── GoogleTools.swift     # Carnet de Capri (Google Docs) et Google Tasks
    ├── Hub/                      # la tour de contrôle (étape 1 : le radar)
    │   ├── IDELocks.swift        # lit ~/.claude/ide/*.lock (sans le jeton)
    │   ├── WindowWatcher.swift   # fenêtres VS Code via l'Accessibilité, titre → dossiers
    │   ├── GitWatcher.swift      # git en lecture seule + FSEvents, regroupe worktrees et sous-modules
    │   ├── Hub.swift             # range tout par écran → fenêtre → dépôt
    │   ├── RadarStrip.swift      # le bandeau néon, une fenêtre par écran
    │   ├── RadarAlerts.swift     # la pile d'alertes sous le bandeau
    │   ├── ClaudeHooks.swift     # hooks Claude Code : installation, script relais, socket
    │   ├── SessionAlerts.swift   # événement de hook → alerte « Claude a fini »
    │   ├── AgentRunner.swift     # un agent : claude en stream-json, journal, autorisations, interdits
    │   ├── AgentManager.swift    # tous les agents + sessions externes (claude agents --json)
    │   ├── AgentViews.swift      # vue d'avancée d'un agent, lumières
    │   ├── AgentPanels.swift     # le panneau de droite : onglets, nouvelle discussion
    │   └── HubSelfTest.swift     # --hub-selftest
    └── Resources/
        ├── Sprites/
        │   ├── *.png             # une image fixe par pose (ce que l'app charge aujourd'hui)
        │   └── Clips/            # une bande par animation + clips.json (pour l'étape 4)
        ├── SpritesOriginal/      # le skin « Original »
        └── Model3D/              # capri.usdz, capri_clips.json, palette.png (skin 3D)
Persona/capri.md                  # SA PERSONNALITÉ (modifiable sans recompiler)
```

Pour régénérer les sprites (par exemple avec une nouvelle planche) :

```bash
swift Tools/slice-sprites.swift
```

### La planche

`Assets/source/capri-sheet.png` est une grille : **une ligne par animation, une colonne par
image**, dans des cases de 124×124 px. `capri-sheet.json` la décrit — pour chaque clip son nom,
sa ligne, son nombre d'images, sa cadence, s'il boucle — et donne la table « pose de l'app →
(clip, image à figer) » que l'outil utilise pour écrire les 13 PNG que l'app charge aujourd'hui.

Chaque clip est posé sur une **ligne de sol commune** : le décalage est constant à l'intérieur
d'un clip, donc un saut monte toujours, mais d'un clip à l'autre les pieds restent au même
niveau. L'outil recadre ensuite tout le monde sur le plus petit rectangle qui contient tous les
pixels de toutes les images (91×92 px) : poses et animations partagent donc exactement le même
canevas.

Elle a été produite avec [PixelLab](https://pixellab.ai) : le personnage (88×88, 4 directions)
est né d'une image de référence tirée de l'ancienne planche, recolorée vers le rouge rosé
`#FF1E56`. Les poses viennent du moteur `pixminimax` (il exécute vraiment l'action décrite,
contrairement au moteur `v3` qui reste collé à la pose de référence) ; les mouvements viennent
des animations modèles (marche, course, saut, chute…).

## Comment ça marche

**Une fenêtre transparente.** Capri vit dans un petit `NSPanel` sans bord, au fond transparent,
un peu plus grand qu'elle. Il est « non-activating » (le cliquer ne vole pas le focus), flotte
au-dessus des fenêtres normales et existe sur tous les Spaces. Pour la déplacer, on déplace
simplement la fenêtre. Son bord bas est posé sur le « sol » : le bas de la zone utile de
l'écran, juste au-dessus du Dock.

**Les clics à travers le vide.** Environ 20 fois par seconde, on lit la position de la souris.
Si elle est sur un pixel visible de Capri, la fenêtre capte la souris, sinon elle la laisse
passer (`ignoresMouseEvents`). Les masques de transparence des sprites servent à ce test.

**La boucle de comportement.** `BehaviorMachine` est une machine à états : Capri est toujours dans
un seul état (`floating`, `sitting`, `sleeping`…). Toutes les 5 à 20 secondes, elle tire au sort
une nouvelle activité, avec des poids (la balade est fréquente, l'équilibre sur les mains rare).
Les clics, caresses et glisser provoquent des transitions. La machine ne dessine rien : elle
annonce le nouvel état, et `PetController` le met en scène.

**Les poses.** L'app n'affiche qu'une image par pose, alors on les anime « à la main » avec
SpriteKit : respiration (étirement vertical de 2 %), miroir selon la direction, lévitation
sinusoïdale, petits sauts, balancements. Chaque changement de pose est masqué par un
scintillement glitch de ~120 ms. La téléportation combine tremblements, copies magenta et cyan
décalées (« RGB split ») et un écrasement en ligne, comme un vieil écran qui s'éteint. Toutes
les poses partagent le même canevas, ancré en bas au centre : changer de pose ne la fait pas
sauter. Les textures sont en filtrage `.nearest`, sinon l'agrandissement rendrait flous les
pixels de la planche.

Les 24 bandes de `Resources/Sprites/Clips/` contiennent, elles, les images une par une : c'est
la matière de l'étape 4. Chaque bande est une rangée d'images de 91×92 px, et `clips.json`
donne pour chacune sa cadence et si elle boucle.

**La discussion.** Un clic passe par `PetController.handleClick()`, qui ouvre la bulle et
prévient la machine à états (état `chatting` : elle arrête de se balader). `ChatModel` envoie le
message au cerveau actif via le protocole `ChatBrain`, et reçoit la réponse morceau par morceau.
`MoodParser` repère la balise d'humeur au tout début du flux, la retire du texte, et la machine
passe en `emoting(pose)`. Changer de cerveau ne touche qu'à une ligne : celle qui choisit l'objet
`ChatBrain` à utiliser.

**Rester léger.** Le nombre d'images par seconde dépend de l'activité (12 quand elle est assise,
60 pendant un glisser), et l'affichage est mis en pause quand elle dort ou que l'écran est éteint.

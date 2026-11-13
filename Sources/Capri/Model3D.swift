import AppKit
import Metal
import SceneKit
import simd

/// Capri en 3D : le modèle riggé dans Blender (voir `Assets/3d`), animé par SceneKit, le moteur 3D d'Apple.
///
/// Le fichier `capri.usdz` contient le maillage, le squelette (24 os : 21 pour le corps, plus les deux
/// yeux et la bouche), les poids, et UNE seule longue animation : tous les clips mis bout à bout.
/// `capri_clips.json` dit où commence et finit chacun (en secondes). Ici on découpe dans cette longue
/// animation le clip à jouer. Le visage (yeux, bouche), lui, est animé par l'app : voir « Visage ».
///
/// Comment elle arrive à l'écran : à chaque image, `SCNRenderer` dessine la scène 3D dans une image
/// (fond transparent), qui devient la texture du sprite de `PetScene`. Pour SpriteKit, Capri 3D
/// n'est donc qu'un sprite comme les autres : glitch, fantômes colorés et clic au pixel près marchent tels quels.
///
///     scène SceneKit
///     ├─ caméra orthographique (pas de perspective : rendu « dessin animé » plat)
///     └─ turn            pivote pour regarder à gauche / à droite
///        └─ upright      le modèle vient de Blender où Z est vers le haut ; SceneKit veut Y
///           └─ maillage + squelette
@MainActor
final class Capri3D {
    private let scene3D = SCNScene()
    private let renderer: SCNRenderer
    private let cameraNode = SCNNode()
    private let turn = SCNNode()
    private var rigNode: SCNNode?
    /// La longue animation importée (tous les clips bout à bout), et où commence / finit chaque clip.
    private var fullAnimation: SCNAnimation?
    private var clips: [String: ClipFile.Clip] = [:]
    private(set) var currentClip: String?
    /// La clé du lecteur en cours : unique à chaque lecture (« sit#12 »). Ainsi, revenir à un clip qui
    /// est encore en train de s'effacer ne remplace pas ce lecteur-là (la pose sauterait au repos).
    private var currentKey: String?
    private var playCount = 0
    /// Le côté vers lequel elle va, et si elle est en train de se déplacer (alors elle s'y tourne).
    private var facingRight = true
    /// Vrai pendant ses déplacements (état « floating » du contrôleur) : elle se tourne vers sa destination.
    var isMoving = false { didSet { if isMoving != oldValue { updateTurn(animated: true) } } }
    /// L'angle demandé au pivot (on le retient : une rotation animée met une image à démarrer).
    private var turnTarget: CGFloat = 0
    /// La dernière image dessinée, et son masque d'opacité (calculé seulement quand on en a besoin).
    private(set) var lastImage: CGImage?
    private var lastMask: SpriteLibrary.AlphaMask?

    // Le visage (voir « Visage » plus bas) : les os des yeux et de la bouche, animés par l'app.
    private var eyeL: SCNNode?
    private var eyeR: SCNNode?
    private var mouth: SCNNode?
    private var restEyeL = simd_quatf(angle: 0, axis: SIMD3(0, 0, 1))
    private var restEyeR = simd_quatf(angle: 0, axis: SIMD3(0, 0, 1))
    private var face = Face()                     // l'expression affichée (elle rejoint doucement la cible)
    private var lastFaceTime: TimeInterval?
    private var nextBlink: TimeInterval = 0
    private var blinkClosedAt: TimeInterval?      // début de l'image « yeux fermés » du clignement en cours
    /// Vrai pendant qu'elle te répond (texte qui arrive ou voix) : sa bouche bouge.
    var isTalking = false

    /// Hauteur de scène visible, en mètres de Blender : debout, Capri mesure 2,92 m (avec ses cheveux !),
    /// on garde un peu de marge au-dessus pour ses sauts.
    nonisolated static let visibleHeight: CGFloat = 3.15
    /// Largeur / hauteur du cadre : 0,8, mesuré pour ses clips les plus larges (bras écartés en vol,
    /// en danse ou en tournant : jusqu'à 0,76). Plus étroit, ses mains seraient coupées par le bord.
    nonisolated static let aspect: CGFloat = 0.8
    /// Images 3D par seconde : environ 15, le rythme des animés japonais (une image dessinée pour deux affichées).
    nonisolated static let framesPerSecond: Double = 15

    private struct ClipFile: Decodable {
        struct Clip: Decodable { let start: Double; let end: Double; let loop: Bool }
        let clips: [String: Clip]
    }

    init?(bundle: Bundle) {
        guard let url = bundle.url(forResource: "capri", withExtension: "usdz", subdirectory: "Model3D"),
              let loaded = try? SCNScene(url: url, options: nil) else {
            NSLog("Capri : modèle 3D introuvable ou illisible")
            return nil
        }
        renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)

        // Blender : Z vers le haut, Capri regarde vers -Y. SceneKit : Y vers le haut, la caméra regarde vers -Z.
        // Une rotation de -90° autour de X fait les deux d'un coup : Capri nous regarde.
        let upright = SCNNode()
        upright.eulerAngles.x = -.pi / 2
        for child in loaded.rootNode.childNodes { upright.addChildNode(child) }
        turn.addChildNode(upright)
        scene3D.rootNode.addChildNode(turn)
        scene3D.background.contents = NSColor.clear

        // Caméra orthographique : les objets ne rapetissent pas avec la distance, comme dans un dessin.
        let camera = SCNCamera()
        camera.usesOrthographicProjection = true
        camera.orthographicScale = Double(Self.visibleHeight / 2)   // demi-hauteur visible
        camera.zNear = 0.1
        camera.zFar = 50
        cameraNode.camera = camera
        // Centrée sur Capri (un peu à gauche du 0 de Blender), le bas du cadre au niveau de ses pieds.
        cameraNode.position = SCNVector3(-0.08, Self.visibleHeight / 2, 10)
        scene3D.rootNode.addChildNode(cameraNode)

        renderer.scene = scene3D
        renderer.pointOfView = cameraNode
        renderer.autoenablesDefaultLighting = false

        // `SCNScene(url:)` rend une scène vide (sans erreur) pour un fichier abîmé : on vérifie qu'on a bien
        // un maillage et des animations, sinon on renonce (l'app reviendra au skin pixel art).
        var hasGeometry = false
        scene3D.rootNode.enumerateHierarchy { node, stop in
            if node.geometry != nil { hasGeometry = true; stop.pointee = true }
        }
        guard hasGeometry else {
            NSLog("Capri : modèle 3D sans maillage")
            return nil
        }
        fixMaterials(bundle: bundle)
        guard loadClips(bundle: bundle) else { return nil }
        findFace()
    }

    // MARK: - Rendu

    /// Dessine Capri à l'instant `time` (en secondes, qui avance toujours), en `pixels` de large × haut.
    func render(time: TimeInterval, pixels: CGSize) -> CGImage? {
        guard pixels.width >= 1, pixels.height >= 1 else { return nil }
        updateFace(time: time)
        let image = renderer.snapshot(atTime: time, with: pixels, antialiasingMode: .multisampling4X)
        lastImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        lastMask = nil
        return lastImage
    }

    /// Le masque d'opacité de la dernière image (pour savoir si la souris est sur elle).
    var mask: SpriteLibrary.AlphaMask? {
        if lastMask == nil, let lastImage { lastMask = SpriteLibrary.alphaMask(of: lastImage) }
        return lastMask
    }

    // MARK: - Apparence

    /// Le look « papier découpé » : couleurs plates, sans ombre ni lumière.
    /// Dans Blender, le corps est un shader d'émission qui lit une petite palette, l'image rangée dans
    /// le modèle d'origine (rig.py l'enregistre dans palette.png). L'export USD ne garde pas ce montage,
    /// alors on le refait ici.
    private func fixMaterials(bundle: Bundle) {
        let palette = bundle.url(forResource: "palette", withExtension: "png", subdirectory: "Model3D")
            .flatMap { NSImage(contentsOf: $0) }
        scene3D.rootNode.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry else { return }
            for material in geometry.materials {
                material.lightingModel = .constant          // pas d'éclairage : la couleur telle quelle
                material.emission.contents = nil
                if material.name == "Paper_Outline_Black" {
                    // Le contour violet : une copie du corps un peu gonflée, aux faces retournées.
                    // On ne dessine que ses faces « de dos » : il dépasse juste autour de la silhouette.
                    material.diffuse.contents = NSColor(red: 0.48, green: 0, blue: 1, alpha: 1)
                    material.isDoubleSided = false
                } else {
                    material.diffuse.contents = palette
                    material.diffuse.magnificationFilter = .nearest
                }
            }
        }
    }

    // MARK: - Animations

    /// Récupère la longue animation importée et la table des clips. Faux si l'une des deux manque.
    private func loadClips(bundle: Bundle) -> Bool {
        scene3D.rootNode.enumerateHierarchy { node, stop in
            if !node.animationKeys.isEmpty { rigNode = node; stop.pointee = true }
        }
        guard let rigNode, let key = rigNode.animationKeys.first,
              let full = rigNode.animationPlayer(forKey: key)?.animation,
              let url = bundle.url(forResource: "capri_clips", withExtension: "json", subdirectory: "Model3D"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ClipFile.self, from: data) else {
            NSLog("Capri : animations 3D introuvables")
            return false
        }
        rigNode.removeAllAnimations()
        fullAnimation = full
        clips = file.clips
        play("stand")
        return true
    }

    /// Fabrique l'animation d'un seul clip, découpée dans la longue animation.
    ///
    /// L'astuce Core Animation : on met toute l'animation dans un groupe qui ne dure que le clip,
    /// et on la « recule » de `start` secondes (beginTime négatif) : le groupe n'en joue que le morceau voulu.
    /// On la refabrique à chaque fois : réutiliser le même objet d'une lecture à l'autre figeait Capri
    /// dans sa pose de repos (bug constaté).
    private func makeAnimation(_ clip: ClipFile.Clip, from full: SCNAnimation) -> SCNAnimation {
        let whole = Self.withoutFace(CAAnimation(scnAnimation: full))
        whole.beginTime = -clip.start
        let group = CAAnimationGroup()
        group.animations = [whole]
        group.duration = clip.end - clip.start
        group.repeatCount = clip.loop ? .infinity : 1
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        let animation = SCNAnimation(caAnimation: group)
        animation.blendInDuration = 0.25    // fondu entre deux clips : pas de saut brusque
        animation.blendOutDuration = 0.25
        animation.isRemovedOnCompletion = false
        animation.fillsForward = true
        return animation
    }

    /// Joue un clip (« float », « sit », « wave »…). Ne fait rien s'il joue déjà.
    ///
    /// Un seul lecteur à la fois sur le squelette : même en pause, un lecteur resté sur le nœud
    /// continue de peser sur la pose (bug constaté). On retire donc l'ancien (en fondu) et on ajoute le nouveau,
    /// sous une clé neuve : si on revient au clip qui s'efface encore, les deux lectures coexistent le temps du fondu.
    func play(_ name: String) {
        guard name != currentClip, let rigNode, let full = fullAnimation, let clip = clips[name] else { return }
        if let currentKey { rigNode.removeAnimation(forKey: currentKey, blendOutDuration: 0.25) }
        playCount += 1
        let key = "\(name)#\(playCount)"
        currentClip = name
        currentKey = key
        let player = SCNAnimationPlayer(animation: makeAnimation(clip, from: full))
        rigNode.addAnimationPlayer(player, forKey: key)
        player.play()
    }

    /// Retire de l'animation importée les courbes des os du visage (yeux, bouche) : c'est l'app qui les
    /// anime (sinon l'animation, qui les garde immobiles, écraserait nos expressions à chaque image).
    private static func withoutFace(_ animation: CAAnimation) -> CAAnimation {
        guard let group = animation as? CAAnimationGroup, let parts = group.animations else { return animation }
        let kept = parts.filter { part in
            let path = (part as? CAPropertyAnimation)?.keyPath ?? ""
            return !(path.hasPrefix("/eye_") || path.hasPrefix("/mouth"))
        }
        let copy = CAAnimationGroup()
        copy.animations = kept
        copy.duration = group.duration
        return copy
    }

    // MARK: - Visage

    /// Une expression : comment on déforme les yeux et la bouche (1 = forme d'origine).
    struct Face {
        var open: Float = 1         // ouverture des yeux (0,1 = fermés, 0,4 = plissés de joie, 1,2 = grands ouverts)
        var width: Float = 1        // largeur des yeux
        var slant: Float = 0        // inclinaison en degrés : positive = sourcils froncés (colère), négative = air triste
        var leftOpen: Float = 1     // ouverture de son œil gauche en plus (perplexe : un œil plus grand que l'autre)
        var mouthWidth: Float = 1   // bouche plus large = sourire
        var mouthOpen: Float = 1    // bouche plus haute = bouche ouverte

        func mixed(toward target: Face, by t: Float) -> Face {
            func m(_ a: Float, _ b: Float) -> Float { a + (b - a) * t }
            return Face(open: m(open, target.open), width: m(width, target.width), slant: m(slant, target.slant),
                        leftOpen: m(leftOpen, target.leftOpen), mouthWidth: m(mouthWidth, target.mouthWidth),
                        mouthOpen: m(mouthOpen, target.mouthOpen))
        }
    }

    /// L'expression qui va avec chaque clip (ses humeurs passent par les clips : joyeuse → danse, etc.).
    static func face(for clip: String?) -> Face {
        switch clip {
        case "dance", "wave": return Face(open: 0.4, mouthWidth: 1.35, mouthOpen: 1.4)           // ^^ joyeuse
        case "happy": return Face(open: 0.35, mouthWidth: 1.3, mouthOpen: 1.6)                    // amoureuse, caressée
        case "spin": return Face(open: 0.45, mouthWidth: 1.2, mouthOpen: 1.8)                     // la fête
        case "sit": return Face(open: 0.6, slant: 10, mouthWidth: 1.25)                           // taquine
        case "lie": return Face(open: 0.55, slant: -5, mouthWidth: 1.2)                           // fière, sûre d'elle
        case "hack": return Face(open: 0.7, slant: 6)                                             // concentrée
        case "float": return Face(open: 0.85)                                                     // calme
        case "confused": return Face(open: 0.6, leftOpen: 1.9, mouthWidth: 0.8)                  // perplexe : un œil plus grand
        case "struggle": return Face(open: 0.6, slant: 18, mouthOpen: 1.8)                        // agacée
        case "sleep": return Face(open: 0.08)                                                     // endormie
        case "dangle": return Face(open: 1.2, width: 1.15, mouthOpen: 2.0)                        // surprise : on l'attrape !
        default: return Face()                                                                    // debout, en vol, en marche
        }
    }

    /// Repère les os du visage dans le squelette importé. L'export USD de Blender remplace « . » par « _ » :
    /// eye.L devient eye_L. Ces noms sont un contrat avec rig.py (et avec `withoutFace`).
    private func findFace() {
        eyeL = scene3D.rootNode.childNode(withName: "eye_L", recursively: true)
        eyeR = scene3D.rootNode.childNode(withName: "eye_R", recursively: true)
        mouth = scene3D.rootNode.childNode(withName: "mouth", recursively: true)
        if let eyeL { restEyeL = eyeL.simdOrientation }
        if let eyeR { restEyeR = eyeR.simdOrientation }
        if eyeL == nil || eyeR == nil || mouth == nil { NSLog("Capri : os du visage introuvables (modèle 3D ancien ?)") }
    }

    /// Met à jour le visage pour l'image à l'instant `time` : expression du clip, clignements, bouche qui parle.
    private func updateFace(time: TimeInterval) {
        guard let eyeL, let eyeR, let mouth else { return }
        let dt = Float(min(max(time - (lastFaceTime ?? time), 0), 0.2))
        lastFaceTime = time
        // L'expression rejoint la cible en ~0,2 s : pas de saut d'un visage à l'autre.
        face = face.mixed(toward: Self.face(for: currentClip), by: min(1, dt * 10))

        // Clignement : toutes les 2,5 à 6 s. On ne dessine qu'environ 15 images par seconde : un clignement
        // « continu » tomberait souvent entre deux images. On garde donc les yeux FERMÉS sur au moins une
        // image dessinée (et 60 ms), puis une image à moitié ouverte, puis ouverts.
        var blink: Float = 1
        if nextBlink == 0 { nextBlink = time + .random(in: 1.5...4) }
        if time >= nextBlink {
            if let closedAt = blinkClosedAt {
                if time - closedAt < 0.06 {
                    blink = 0.1
                } else if time - closedAt < 0.13 {
                    blink = 0.5
                } else {
                    blinkClosedAt = nil
                    nextBlink = time + .random(in: 2.5...6)
                }
            } else {
                blinkClosedAt = time
                blink = 0.1
            }
        }
        if face.open < 0.3 { blink = 1 }   // yeux déjà (presque) fermés : pas de clignement

        // Elle parle : la bouche s'ouvre et se ferme (deux rythmes mêlés, pour ne pas faire métronome).
        // Calcul en Double sur un temps ramené à 10 min : un Float perdrait en précision après des jours.
        var talk: Float = 0
        if isTalking {
            let t = time.truncatingRemainder(dividingBy: 600)
            talk = Float(0.9 * abs(sin(t * 2 * .pi * 3.7)) + 0.5 * abs(sin(t * 2 * .pi * 5.3 + 1.1)))
        }

        let open = face.open * blink
        eyeR.simdScale = SIMD3(face.width, open, 1)
        eyeL.simdScale = SIMD3(face.width, open * face.leftOpen, 1)
        // Inclinaison dans le plan du visage (axe Z de l'os = vers l'avant). Les deux yeux en miroir.
        eyeL.simdOrientation = restEyeL * simd_quatf(angle: face.slant * .pi / 180, axis: SIMD3(0, 0, 1))
        eyeR.simdOrientation = restEyeR * simd_quatf(angle: -face.slant * .pi / 180, axis: SIMD3(0, 0, 1))
        mouth.simdScale = SIMD3(face.mouthWidth, face.mouthOpen + talk, 1)
    }

    /// Le côté vers lequel elle va. En 3D, pas de miroir : elle reste DE FACE, et ne se tourne
    /// vers sa destination (de 35°) que pendant ses déplacements (`isMoving`).
    func face(right: Bool, animated: Bool = true) {
        facingRight = right
        updateTurn(animated: animated)
    }

    private func updateTurn(animated: Bool) {
        let angle: CGFloat = isMoving ? (facingRight ? 0.6 : -0.6) : 0
        if animated {
            // On compare à l'angle DEMANDÉ (et pas à l'angle actuel) : une rotation lancée ne bouge qu'à
            // l'image suivante, et un aller-retour rapide serait sinon perdu.
            guard angle != turnTarget else { return }
            turnTarget = angle
            turn.runAction(.rotateTo(x: 0, y: angle, z: 0, duration: 0.3, usesShortestUnitArc: true), forKey: "turn")
        } else {
            turnTarget = angle
            turn.removeAction(forKey: "turn")
            turn.eulerAngles.y = angle
        }
    }
}

extension Pose {
    /// Le clip 3D qui joue le rôle de chaque pose 2D. Presque tous sont debout et de face.
    /// Exception gérée par PetScene : pendant un déplacement, la pose `.float` joue « fly » (elle file en volant).
    var clip3D: String {
        switch self {
        case .float: return "float"         // lévitation calme (en déplacement, PetScene joue « fly » à la place)
        case .sitCurious: return "stand"    // debout, pose de présentation, elle se penche vers toi (aussi en discussion)
        case .sitSwing: return "sit"        // assise au bord de l'écran, les jambes qui pendent
        case .lounge: return "lie"          // allongée sur le ventre, les pieds qui battent
        case .sleepy: return "sleep"
        case .confused: return "confused"
        case .love: return "happy"
        case .struggle: return "struggle"
        case .pull: return "dangle"
        case .peek: return "wave"
        case .juggle: return "dance"
        case .hacking: return "hack"
        case .handstand: return "spin"
        }
    }
}

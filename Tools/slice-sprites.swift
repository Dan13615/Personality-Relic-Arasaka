// Outil de découpe de la planche de sprites de Capri.
//
// Usage (depuis la racine du projet) :
//   swift Tools/slice-sprites.swift
//
// Il lit Assets/source/capri-sheet.png et sa description Assets/source/capri-sheet.json,
// puis écrit :
//   - Sources/Capri/Resources/Sprites/<pose>.png       une image fixe par pose (ce que l'app charge)
//   - Sources/Capri/Resources/Sprites/Clips/<clip>.png une bande horizontale par animation
//   - Sources/Capri/Resources/Sprites/Clips/clips.json le détail des bandes (images, cadence, boucle)
//   - Assets/preview/contact-sheet-{light,dark}.png    deux planches de contrôle
//
// Pourquoi un script séparé ? Le découpage se fait une seule fois, hors de l'app :
// l'app charge des PNG propres, elle n'a pas à refaire ce travail à chaque lancement.
// Si un jour tu remplaces la planche par une autre, tu relances juste ce script.
//
// La planche vient de PixelLab : chaque ligne est une animation, chaque colonne une image.
// Les cases sont déjà transparentes et alignées sur un même canevas — il n'y a donc plus de
// fond gris à retirer, contrairement à la première planche (voir README).

import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

// MARK: - Description de la planche

/// Une animation sur la planche : sa ligne, son nombre d'images, sa cadence.
struct Clip: Decodable {
    let name: String
    let row: Int
    let frames: Int
    let fps: Int
    let loop: Bool
    let direction: String
}

/// Le fichier JSON posé à côté de la planche.
struct SheetInfo: Decodable {
    let cellWidth: Int
    let cellHeight: Int
    let clips: [Clip]
    /// Pose de l'app -> (nom du clip, index de l'image à figer).
    let poses: [String: PoseRef]
}

struct PoseRef: Decodable {
    let clip: String
    let frame: Int
}

/// Marge transparente conservée autour du cadrage commun.
let canvasPadding = 2

// MARK: - Image en mémoire

/// Une image RGBA toute simple : 4 octets par pixel, ligne 0 en haut.
struct Bitmap {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    func index(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }
    func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[index(x, y) + 3] }

    /// Recopie un rectangle de `source` à la position (dx, dy).
    mutating func blit(_ source: Bitmap, from rect: (x: Int, y: Int, w: Int, h: Int), to dx: Int, _ dy: Int) {
        for y in 0..<rect.h {
            let sy = rect.y + y, ty = dy + y
            guard sy >= 0, sy < source.height, ty >= 0, ty < height else { continue }
            for x in 0..<rect.w {
                let sx = rect.x + x, tx = dx + x
                guard sx >= 0, sx < source.width, tx >= 0, tx < width else { continue }
                let s = source.index(sx, sy), d = index(tx, ty)
                for c in 0..<4 { pixels[d + c] = source.pixels[s + c] }
            }
        }
    }
}

func loadBitmap(_ url: URL) -> Bitmap {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fatalError("Impossible de lire \(url.path)")
    }
    var bitmap = Bitmap(width: image.width, height: image.height)
    bitmap.pixels.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bitmap
}

func makeCGImage(_ bitmap: Bitmap) -> CGImage {
    var copy = bitmap.pixels
    return copy.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: bitmap.width, height: bitmap.height,
                                bitsPerComponent: 8, bytesPerRow: bitmap.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }
}

func savePNG(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

// MARK: - Cadrage commun

/// Le rectangle qui contient tous les pixels visibles de toutes les images.
/// Toutes les poses et toutes les animations partagent ce cadrage : changer d'image
/// ne fait donc jamais « sauter » Capri.
func unionBounds(_ frames: [Bitmap]) -> (x: Int, y: Int, w: Int, h: Int) {
    var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
    for frame in frames {
        for y in 0..<frame.height {
            for x in 0..<frame.width where frame.alpha(x, y) > 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
    }
    guard maxX >= 0 else { fatalError("Planche entièrement transparente") }
    let pad = canvasPadding
    minX = max(0, minX - pad); minY = max(0, minY - pad)
    maxX += pad; maxY += pad
    return (minX, minY, maxX - minX + 1, maxY - minY + 1)
}

// MARK: - Planche d'aperçu

func contactSheet(_ sprites: [(String, Bitmap)], background: CGColor) -> CGImage {
    let columns = 5, cell = (w: sprites[0].1.width + 16, h: sprites[0].1.height + 16)
    let rows = (sprites.count + columns - 1) / columns
    let width = columns * cell.w, height = rows * cell.h
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(background)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .none
    for (i, (_, bitmap)) in sprites.enumerated() {
        let col = i % columns, row = i / columns
        let rect = CGRect(x: col * cell.w + 8, y: height - (row + 1) * cell.h + 8,
                          width: bitmap.width, height: bitmap.height)
        // Cadre du canevas + repère d'ancrage, pour vérifier l'alignement.
        context.setStrokeColor(CGColor(red: 0.5, green: 0.5, blue: 0.9, alpha: 0.5))
        context.stroke(rect)
        context.setFillColor(CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: rect.midX - 1, y: rect.minY - 4, width: 2, height: 4))
        context.draw(makeCGImage(bitmap), in: rect)
    }
    return context.makeImage()!
}

// MARK: - Programme principal

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let sheetURL = root.appendingPathComponent("Assets/source/capri-sheet.png")
let infoURL  = root.appendingPathComponent("Assets/source/capri-sheet.json")
let spritesDir = root.appendingPathComponent("Sources/Capri/Resources/Sprites")
let clipsDir   = spritesDir.appendingPathComponent("Clips")
let previewDir = root.appendingPathComponent("Assets/preview")
for dir in [spritesDir, clipsDir, previewDir] {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
}

print("Lecture de \(sheetURL.path)")
let sheet = loadBitmap(sheetURL)
let info = try JSONDecoder().decode(SheetInfo.self, from: Data(contentsOf: infoURL))

// 1. Découpe toutes les cases de la grille.
var framesByClip: [String: [Bitmap]] = [:]
for clip in info.clips {
    var frames: [Bitmap] = []
    for i in 0..<clip.frames {
        var cell = Bitmap(width: info.cellWidth, height: info.cellHeight)
        cell.blit(sheet, from: (x: i * info.cellWidth, y: clip.row * info.cellHeight,
                                w: info.cellWidth, h: info.cellHeight), to: 0, 0)
        frames.append(cell)
    }
    framesByClip[clip.name] = frames
}

// 2. Un seul cadrage pour tout le monde.
let bounds = unionBounds(framesByClip.values.flatMap { $0 })
print("cadrage commun : \(bounds.w)×\(bounds.h) px (dans des cases de \(info.cellWidth)×\(info.cellHeight))")

func cropped(_ frame: Bitmap) -> Bitmap {
    var out = Bitmap(width: bounds.w, height: bounds.h)
    out.blit(frame, from: bounds, to: 0, 0)
    return out
}

// 3. Une bande horizontale par animation.
for clip in info.clips {
    let frames = framesByClip[clip.name]!.map(cropped)
    var strip = Bitmap(width: bounds.w * frames.count, height: bounds.h)
    for (i, frame) in frames.enumerated() {
        strip.blit(frame, from: (x: 0, y: 0, w: bounds.w, h: bounds.h), to: i * bounds.w, 0)
    }
    savePNG(makeCGImage(strip), to: clipsDir.appendingPathComponent("\(clip.name).png"))
}
print("\(info.clips.count) bandes d'animation écrites dans \(clipsDir.path)")

// 4. Le manifeste des bandes, pour l'app quand elle jouera les animations.
struct ClipOut: Encodable {
    let name: String, frames: Int, fps: Int, loop: Bool, direction: String
    let frameWidth: Int, frameHeight: Int
}
let manifest = info.clips.map {
    ClipOut(name: $0.name, frames: $0.frames, fps: $0.fps, loop: $0.loop, direction: $0.direction,
            frameWidth: bounds.w, frameHeight: bounds.h)
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(manifest).write(to: clipsDir.appendingPathComponent("clips.json"))

// 5. Une image fixe par pose : c'est ce que l'app charge aujourd'hui.
var poseSprites: [(String, Bitmap)] = []
for (pose, ref) in info.poses.sorted(by: { $0.key < $1.key }) {
    guard let frames = framesByClip[ref.clip], ref.frame < frames.count else {
        print("  ⚠︎ pose \(pose) : clip \(ref.clip) image \(ref.frame) introuvable")
        continue
    }
    let bitmap = cropped(frames[ref.frame])
    savePNG(makeCGImage(bitmap), to: spritesDir.appendingPathComponent("\(pose).png"))
    poseSprites.append((pose, bitmap))
}
print("\(poseSprites.count) poses écrites (\(bounds.w)×\(bounds.h) px) dans \(spritesDir.path)")

// 6. Les planches de contrôle.
savePNG(contactSheet(poseSprites, background: CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)),
        to: previewDir.appendingPathComponent("contact-sheet-light.png"))
savePNG(contactSheet(poseSprites, background: CGColor(red: 0.10, green: 0.10, blue: 0.14, alpha: 1)),
        to: previewDir.appendingPathComponent("contact-sheet-dark.png"))
print("Aperçus écrits dans \(previewDir.path)")

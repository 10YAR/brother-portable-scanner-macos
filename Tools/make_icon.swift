// Dessine l'icône de l'app (1024 × 1024) : une feuille qui traverse un scanner portable.
//
//   swift Tools/make_icon.swift chemin/vers/icone.png
//
// Lancé par Tools/make_icon.sh, qui fabrique ensuite Resources/AppIcon.icns.

import AppKit
import CoreGraphics
import ImageIO

let size = 1024
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write("usage: swift make_icon.swift sortie.png\n".data(using: .utf8)!)
    exit(64)
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    exit(1)
}

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fillGradient(_ path: CGPath, top: CGColor, bottom: CGColor, in rect: CGRect) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.maxY),
                           end: CGPoint(x: rect.midX, y: rect.minY), options: [])
    ctx.restoreGState()
}

// --- Fond : carré arrondi bleu, aux proportions des icônes macOS (marge de 100 px).
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = rounded(tile, 186)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0, 0, 0, 0.32))
ctx.addPath(tilePath)
ctx.setFillColor(color(0.16, 0.45, 0.92))
ctx.fillPath()
ctx.restoreGState()
fillGradient(tilePath, top: color(0.36, 0.70, 1.00), bottom: color(0.09, 0.33, 0.84), in: tile)

// --- Feuille blanche, avec quelques lignes de texte.
let paper = CGRect(x: 322, y: 236, width: 380, height: 580)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 22, color: color(0, 0.10, 0.35, 0.35))
ctx.addPath(rounded(paper, 20))
ctx.setFillColor(color(1, 1, 1))
ctx.fillPath()
ctx.restoreGState()

func textLine(y: CGFloat, width: CGFloat, strong: Bool = false) {
    let rect = CGRect(x: paper.minX + 46, y: y, width: width, height: strong ? 26 : 18)
    ctx.addPath(rounded(rect, rect.height / 2))
    ctx.setFillColor(strong ? color(0.20, 0.42, 0.85) : color(0.74, 0.80, 0.90))
    ctx.fillPath()
}
// Partie haute (pas encore numérisée)
textLine(y: 742, width: 170, strong: true)
textLine(y: 696, width: 288)
textLine(y: 658, width: 250)
textLine(y: 620, width: 288)
textLine(y: 582, width: 200)
// Partie basse (déjà passée dans le scanner)
textLine(y: 372, width: 288)
textLine(y: 334, width: 230)
textLine(y: 296, width: 270)

// --- Scanner : barre sombre que la feuille traverse.
let body = CGRect(x: 176, y: 428, width: 672, height: 124)
let bodyPath = rounded(body, 40)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 26, color: color(0, 0.05, 0.25, 0.45))
ctx.addPath(bodyPath)
ctx.setFillColor(color(0.16, 0.18, 0.22))
ctx.fillPath()
ctx.restoreGState()
fillGradient(bodyPath, top: color(0.30, 0.33, 0.39), bottom: color(0.11, 0.12, 0.16), in: body)

// Reflet sur le dessus du boîtier
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
ctx.addPath(rounded(CGRect(x: body.minX + 30, y: body.maxY - 16, width: body.width - 60, height: 8), 4))
ctx.setFillColor(color(1, 1, 1, 0.16))
ctx.fillPath()
ctx.restoreGState()

// Fente lumineuse de numérisation
let slot = CGRect(x: 236, y: 480, width: 478, height: 16)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 26, color: color(0.30, 1.00, 0.80, 0.95))
ctx.addPath(rounded(slot, 8))
ctx.setFillColor(color(0.55, 1.00, 0.86))
ctx.fillPath()
ctx.restoreGState()

// Voyant
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 12, color: color(1, 1, 1, 0.7))
ctx.addEllipse(in: CGRect(x: 764, y: 474, width: 28, height: 28))
ctx.setFillColor(color(0.95, 0.97, 1.0))
ctx.fillPath()
ctx.restoreGState()

// --- Écriture du PNG
guard let image = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, "public.png" as CFString, 1, nil) else {
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
exit(CGImageDestinationFinalize(dest) ? 0 : 1)

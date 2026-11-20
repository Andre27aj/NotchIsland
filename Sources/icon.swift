// Dessine le logo NotchIsland en 1024×1024 → swift icon.swift sortie.png
import AppKit

let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

// Fond : squircle sombre bleu nuit
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let bg = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
NSGradient(colors: [c(44, 52, 78), c(12, 14, 24)])!.draw(in: bg, angle: -90)

// Halo vert derrière l'île
NSGraphicsContext.saveGraphicsState()
bg.addClip()
let glow = NSGradient(colors: [c(30, 215, 96, 0.45), c(30, 215, 96, 0)])!
glow.draw(fromCenter: NSPoint(x: 512, y: 600), radius: 0, toCenter: NSPoint(x: 512, y: 600), radius: 420, options: [])
NSGraphicsContext.restoreGraphicsState()

// L'île (notch)
let pill = NSRect(x: 512 - 290, y: 512 - 30, width: 580, height: 190)
let pillPath = NSBezierPath(roundedRect: pill, xRadius: 95, yRadius: 95)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = c(0, 0, 0, 0.6)
shadow.shadowOffset = NSSize(width: 0, height: -14)
shadow.shadowBlurRadius = 40
shadow.set()
NSColor.black.setFill()
pillPath.fill()
NSGraphicsContext.restoreGraphicsState()

// Pochette (petit carré dégradé à gauche)
let art = NSRect(x: pill.minX + 50, y: pill.midY - 50, width: 100, height: 100)
NSGradient(colors: [c(255, 90, 140), c(150, 70, 255)])!
    .draw(in: NSBezierPath(roundedRect: art, xRadius: 24, yRadius: 24), angle: -45)

// Onde (5 barres) à droite
let heights: [CGFloat] = [56, 104, 140, 92, 60]
let barW: CGFloat = 26, gap: CGFloat = 20
var x = pill.maxX - 50 - (barW * 5 + gap * 4)
let barGrad = NSGradient(colors: [c(30, 215, 96), c(90, 240, 200)])!
for h in heights {
    let r = NSRect(x: x, y: pill.midY - h / 2, width: barW, height: h)
    barGrad.draw(in: NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2), angle: 90)
    x += barW + gap
}

// Liseré lumineux en haut du squircle
NSGraphicsContext.saveGraphicsState()
c(255, 255, 255, 0.08).setStroke()
bg.lineWidth = 4
bg.stroke()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

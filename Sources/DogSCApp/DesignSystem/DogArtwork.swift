import AppKit

// A single silhouette at all scales. Draw in a 1000-unit, top-left coordinate
// space. The head is cut out of the counter of the D (even-odd winding).
enum DogArtwork {
    static let eye = CGPoint(x: 550, y: 463)

    static func outer() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 146, y: 246))
        p.addCurve(to: .init(x: 260, y: 130), control1: .init(x: 146, y: 163), control2: .init(x: 181, y: 130))
        p.addLine(to: .init(x: 477, y: 130))
        p.addCurve(to: .init(x: 879, y: 498), control1: .init(x: 718, y: 130), control2: .init(x: 879, y: 275))
        p.addCurve(to: .init(x: 477, y: 870), control1: .init(x: 879, y: 723), control2: .init(x: 717, y: 870))
        p.addLine(to: .init(x: 260, y: 870))
        p.addCurve(to: .init(x: 146, y: 754), control1: .init(x: 181, y: 870), control2: .init(x: 146, y: 837))
        p.closeSubpath()
        return p
    }

    static func profile() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 351, y: 403))
        p.addCurve(to: .init(x: 342, y: 248), control1: .init(x: 329, y: 331), control2: .init(x: 331, y: 277))
        p.addQuadCurve(to: .init(x: 370, y: 237), control: .init(x: 349, y: 227))
        p.addCurve(to: .init(x: 489, y: 356), control1: .init(x: 410, y: 257), control2: .init(x: 466, y: 313))
        p.addCurve(to: .init(x: 609, y: 437), control1: .init(x: 541, y: 361), control2: .init(x: 573, y: 378))
        p.addQuadCurve(to: .init(x: 638, y: 457), control: .init(x: 618, y: 453))
        p.addLine(to: .init(x: 718, y: 469))
        p.addQuadCurve(to: .init(x: 744, y: 505), control: .init(x: 752, y: 475))
        p.addCurve(to: .init(x: 595, y: 618), control1: .init(x: 723, y: 588), control2: .init(x: 672, y: 618))
        p.addLine(to: .init(x: 552, y: 618))
        p.addQuadCurve(to: .init(x: 620, y: 750), control: .init(x: 548, y: 704))
        p.addCurve(to: .init(x: 146, y: 742), control1: .init(x: 516, y: 796), control2: .init(x: 244, y: 819))
        p.addCurve(to: .init(x: 294, y: 536), control1: .init(x: 256, y: 708), control2: .init(x: 274, y: 610))
        p.addQuadCurve(to: .init(x: 245, y: 569), control: .init(x: 272, y: 560))
        p.addCurve(to: .init(x: 351, y: 403), control1: .init(x: 293, y: 509), control2: .init(x: 289, y: 462))
        p.closeSubpath()
        return p
    }

    static func silhouette() -> CGPath {
        let p = CGMutablePath()
        p.addPath(outer())
        p.addPath(profile())
        return p
    }

    static func iris(radius: CGFloat = 25) -> CGPath {
        CGPath(ellipseIn: CGRect(x: eye.x - radius, y: eye.y - radius, width: 2*radius, height: 2*radius),
               transform: nil)
    }

    static func ear() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 366, y: 300))
        p.addQuadCurve(to: .init(x: 442, y: 361), control: .init(x: 415, y: 324))
        p.addQuadCurve(to: .init(x: 379, y: 404), control: .init(x: 404, y: 370))
        p.addQuadCurve(to: .init(x: 366, y: 300), control: .init(x: 361, y: 357))
        return p
    }

    static func nose() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 709, y: 473))
        p.addCurve(to: .init(x: 742, y: 525), control1: .init(x: 692, y: 512), control2: .init(x: 710, y: 524))
        p.addLine(to: .init(x: 770, y: 473))
        p.addLine(to: .init(x: 710, y: 458))
        p.closeSubpath()
        return p
    }

    static func farEar() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 407, y: 371))
        p.addQuadCurve(to: .init(x: 498, y: 278), control: .init(x: 423, y: 312))
        p.addQuadCurve(to: .init(x: 527, y: 291), control: .init(x: 517, y: 266))
        p.addQuadCurve(to: .init(x: 513, y: 385), control: .init(x: 535, y: 325))
        p.closeSubpath()
        return p
    }

    static func collar() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .init(x: 146, y: 742))
        p.addCurve(to: .init(x: 552, y: 618), control1: .init(x: 302, y: 785), control2: .init(x: 482, y: 704))
        p.addQuadCurve(to: .init(x: 620, y: 750), control: .init(x: 548, y: 704))
        p.addCurve(to: .init(x: 146, y: 742), control1: .init(x: 517, y: 801), control2: .init(x: 243, y: 819))
        p.closeSubpath()
        return p
    }
}



extension DogArtwork {
    static func paint(_ g: CGContext, theme: DogLight, detail: Bool = true,
                      eyeAmount: Double = 1) {
        let ink = Printer(g, theme)
        let body = outer()
        let light = profile()
        g.saveGState()
        ink.wash(body, [.dusk, .midnight, .depth], from: (328, 121), to: (647, 825))
        g.addPath(body)
        g.clip()
        if detail {
            ink.wash(farEar(), [.air, .azure], from: (376, 257), to: (529, 461))
        }
        ink.wash(light, [.snow, .frost], from: (374, 225), to: (587, 687))
        if detail {
            ink.wash(ear(), [.frost, .air], from: (334, 298), to: (451, 409))
            ink.wash(nose(), [.dusk, .midnight, .depth], from: (328, 121), to: (647, 825))
            g.saveGState()
            g.addPath(light)
            g.clip()
            ink.wash(collar(), [.air, .azure, .fold], from: (261, 625), to: (596, 814))
            g.restoreGState()
        }
        if eyeAmount > 0 {
            g.addPath(iris(radius: (detail ? 26.5 : 36) * eyeAmount))
            g.setFillColor(theme.pigment(.midnight).cgColor)
            g.fillPath()
        }
        g.restoreGState()
    }

    struct Printer {
        let g: CGContext
        let palette: DogLight
        init(_ context: CGContext, _ theme: DogLight) {
            g = context
            palette = theme
        }
        static let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func wash(_ path: CGPath, _ stops: [DogLight.Pigment],
                  from: (CGFloat, CGFloat), to: (CGFloat, CGFloat)) {
            let colors = stops.map { palette.pigment($0).cgColor }
            guard let gradient = CGGradient(colorsSpace: Self.space, colors: colors as CFArray, locations: nil) else { return }
            g.saveGState()
            g.addPath(path)
            g.clip(using: .evenOdd)
            g.drawLinearGradient(gradient, start: .init(x: from.0, y: from.1), end: .init(x: to.0, y: to.1),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            g.restoreGState()
        }
    }
}

/// Pigments belong to the illustration. Only small interface marks inherit
/// the user's text and focus colours.
enum DogLight {
    case day, night
    var dark: Bool { self == .night }

    enum Pigment: UInt32 {
        case snow = 0xFFFFFF, frost = 0xE1F0FF, air = 0x9BCFFF, azure = 0x3187F5
        case fold = 0x2158AA, dusk = 0x263B56, midnight = 0x0D1930, depth = 0x050E20
    }
    func pigment(_ tone: Pigment) -> NSColor { SkyInk.rgb(tone.rawValue) }

    func resolved(_ ink: NSColor) -> NSColor {
        var result = ink
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            result = ink.usingColorSpace(.sRGB) ?? ink
        }
        return result
    }
}

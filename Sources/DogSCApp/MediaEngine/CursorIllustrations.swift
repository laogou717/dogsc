import AppKit
import RecorderCore

/// The tip and the artwork live in the same 112 pt, top-left coordinate
/// system. The picker, paused frame, live surface and export use this image.
enum CursorIllustrations: String, CaseIterable {
    case orbit, glove, puppy, rabbit, lantern, fir, pencil, arcade

    private var spec: (name: String, x: Double, y: Double, ink: UInt32) {
        switch self {
        case .orbit: ("纸飞机", 17, 17, 0x3273FF)
        case .glove: ("手套", 33, 14, 0x4368EB)
        case .puppy: ("小狗", 22, 15, 0x287DF4)
        case .rabbit: ("棉兔", 27, 14, 0xF0648D)
        case .lantern: ("迎春", 23, 16, 0xF03D36)
        case .fir: ("圣诞", 47, 14, 0x18A67A)
        case .pencil: ("铅笔", 15, 15, 0xF19520)
        case .arcade: ("像素", 20, 14, 0x8554F7)
        }
    }

    var id: CursorAssetID { CursorAssetID(rawValue: "dogsc.ink." + rawValue) }

    func asset() -> ResolvedCursorAsset {
        let size: CGFloat = 112
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.saveGState()
            defer { c.restoreGState() }
            c.translateBy(x: rect.minX, y: rect.maxY)
            c.scaleBy(x: rect.width / size, y: -rect.height / size)
            let scale = hypot(c.ctm.a, c.ctm.b)
            c.setShadow(offset: CGSize(width: 0, height: -3 * scale), blur: 5 * scale,
                        color: NSColor.black.withAlphaComponent(0.22).cgColor)
            c.beginTransparencyLayer(auxiliaryInfo: nil)
            c.setLineJoin(.round)
            c.setLineCap(.round)
            draw(c)
            c.endTransparencyLayer()
            return true
        }
        return ResolvedCursorAsset(id: id, displayName: spec.name, image: image,
            metrics: CursorAssetMetrics(hotspot: CursorAssetPoint(x: spec.x / size, y: spec.y / size),
                intrinsicSize: CursorAssetSize(width: size, height: size),
                clickColor: HexColor(rgb24: spec.ink), scaleReferenceHeight: 94),
            vectorSource: nil)
    }

    private func draw(_ c: CGContext) {
        let navy: UInt32 = 0x142444, milk: UInt32 = 0xFFFFFF, ink = spec.ink
        func color(_ rgb: UInt32) -> CGColor {
            CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        // Two coordinates give a line, four a quadratic control and endpoint.
        func shape(_ fill: UInt32?, _ stroke: UInt32?, _ width: CGFloat, _ nodes: [[CGFloat]]) {
            c.beginPath()
            for (index, p) in nodes.enumerated() {
                if index == 0 { c.move(to: .init(x: p[0], y: p[1])) }
                else if p.count == 2 { c.addLine(to: .init(x: p[0], y: p[1])) }
                else { c.addQuadCurve(to: .init(x: p[2], y: p[3]), control: .init(x: p[0], y: p[1])) }
            }
            if let fill { c.closePath(); c.setFillColor(color(fill)) }
            if let stroke { c.setStrokeColor(color(stroke)); c.setLineWidth(width) }
            c.drawPath(using: fill == nil ? .stroke : stroke == nil ? .fill : .fillStroke)
        }
        func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ fill: UInt32, _ edge: UInt32? = nil) {
            let rect = CGRect(x: x - rx, y: y - ry, width: 2 * rx, height: 2 * ry)
            c.setFillColor(color(fill))
            c.fillEllipse(in: rect)
            if let edge {
                c.setStrokeColor(color(edge))
                c.setLineWidth(4)
                c.strokeEllipse(in: rect)
            }
        }
        switch self {
        case .orbit:
            shape(ink, milk, 7, [[16,20],[13,13,21,16],[94,44],[100,48,92,51],[59,59],[49,91],[45,99,41,90]])
            shape(0x76D7FF, nil, 0, [[17,17],[92,47],[55,53]])
            shape(0x1741B1, nil, 0, [[55,53],[45,92],[59,59],[92,48]])
            shape(nil, milk, 3, [[22,21],[55,53]])
        case .glove:
            shape(milk, navy, 4.5, [[41,82],[16,60,22,53],[26,47,39,55],[26,25],[22,13,33,13],
                [38,13,42,23],[50,41],[53,29,65,37],[73,30,80,42],[89,38,93,56],[96,71,81,85],[49,89]])
            shape(nil, navy, 3.5, [[50,40],[54,49]])
            shape(nil, navy, 3.5, [[65,37],[68,46]])
            shape(nil, navy, 3.5, [[80,42],[81,47]])
            shape(ink, navy, 4, [[44,80],[82,76],[88,76,88,88],[88,93,80,93],[46,96],[39,96,39,86],[39,81,44,80]])
            oval(77,85,3,3,milk)
        case .puppy:
            shape(0x72B4FF, navy, 4, [[45,38],[75,17,74,29],[73,54]])
            shape(milk, navy, 4.5, [[23,48],[14,10,24,15],[46,22,52,33],[72,33,78,51],
                [98,53,94,61],[89,78,68,78],[59,94,35,94],[10,90,15,80],[24,69,23,48]])
            shape(ink,nil,0,[[17,82],[46,85,68,72],[56,95,31,91],[20,89,17,82]])
            shape(0xA1D5FF,nil,0,[[27,26],[38,31,41,37],[30,43]])
            oval(62,51,5,5,navy)
            oval(89,59,6,5,navy)
            oval(49,61,7,4,0xFFC2B4)
        case .rabbit:
            shape(0xFFFAF2,navy,4,[[32,47],[11,15,27,14],[39,12,49,43],[53,5,70,17],[79,24,67,45],
                [97,53,91,76],[86,96,54,95],[17,97,15,74],[12,56,32,47]])
            shape(nil,0xFFADC3,6,[[28,26],[35,38]])
            shape(nil,0xFFADC3,6,[[64,26],[60,38]])
            for x: CGFloat in [37,68] { oval(x,65,4.4,5.5,navy) }
            for x: CGFloat in [27,79] { oval(x,75,7,4,0xFFB3BF) }
            oval(52,69,4,3,ink)
            shape(nil,navy,3,[[45,75],[48,79,52,73],[56,79,60,75]])
        case .lantern:
            let gold: UInt32 = 0xFFCF55
            c.translateBy(x: 23, y: 16)
            c.rotate(by: -0.65)
            shape(nil, milk, 10, [[0,1],[0,87]])
            shape(nil, 0xB81625, 6, [[0,1],[0,87]])
            shape(gold,0xB32827,3, [[-13,11],[13,11],[13,71],[-13,71]])
            oval(0,41,36,27,0xD61D29,milk)
            oval(0,41,25,27,ink,gold)
            oval(0,41,11,26,ink)
            shape(gold,nil,0,[[0,24],[5,36],[17,41],[5,46],[0,58],[-5,46],[-17,41],[-5,36]])
            oval(0,79,6,6,gold)
            oval(0,1,5,5,0xBC1E29)
        case .fir:
            c.translateBy(x:47,y:14)
            c.rotate(by:-0.19)
            shape(0x086854,milk,5,[[0,2],[26,34],[15,34],[33,55],[22,55],[39,74],[8,74],[8,83],
                [-8,83],[-8,74],[-39,74],[-22,55],[-33,55],[-15,34],[-26,34]])
            shape(ink,nil,0,[[0,4],[26,34],[14,34],[29,52],[0,57],[-28,51],[-14,34],[-26,34]])
            shape(0x65D6A6,nil,0,[[0,3],[24,33],[0,37],[-24,33]])
            shape(0xFFD24C,milk,2,[[0,-5],[5,4],[15,6],[8,13],[9,23],[0,18],[-9,23],[-8,13],[-15,6],[-5,4]])
            oval(-11,42,5,5,milk)
            oval(10,54,6,6,0xFF554E)
            oval(-14,66,5,5,0xFFCF55)
        case .pencil:
            shape(0xFFCE4A,navy,4,[[15,15],[43,22],[94,73],[94,81,80,93],[74,96,69,91],[22,43]])
            shape(0xFFE5B9,navy,3,[[15,15],[43,22],[22,43]])
            shape(navy,nil,0,[[14,14],[29,17],[18,29]])
            shape(nil,0xFFF4AD,6,[[44,32],[75,63]])
            shape(0xFF887B,navy,3,[[56,78],[78,56],[93,71],[97,76,86,87],[76,98,70,92]])
            shape(milk,navy,3,[[54,76],[76,54],[83,61],[61,83]])
        case .arcade:
            c.setLineJoin(.miter)
            shape(0xD3C7FF,navy,5,[[20,14],[32,14],[32,24],[44,24],[44,34],[56,34],[56,44],[68,44],
                [68,54],[80,54],[80,64],[60,64],[60,76],[70,76],[70,94],[50,94],[50,83],[42,83],
                [42,69],[33,69],[33,80],[20,80]])
            shape(ink,nil,0,[[25,53],[74,57],[74,61],[57,61],[57,79],[67,79],[67,91],[53,91],[53,80],
                [45,80],[45,66],[30,66],[30,77],[25,77]])
            shape(milk,nil,0,[[24,18],[29,18],[29,28],[39,28],[39,34],[24,34]])
        }
    }
}

extension CursorIllustrations {
    /// Roles share a small optical grid. The fingertip (or the insertion
    /// point) is the hotspot, independently of the theme's arrow silhouette.
    static func contextualAssets() -> [ResolvedCursorAsset] {
        let themes = [CursorAssetID.roundedArrow, .roundedArrowWhite] + allCases.map(\.id)
        return themes.flatMap { id in
            let theme = allCases.first { $0.id == id }
            let accent = theme?.spec.ink ?? 0x1560CF
            return CursorAssetID.contextualRoles.map { role in
                let tip = role == .systemPointingHand ? CGPoint(x: 42, y: 15) : CGPoint(x: 56, y: 56)
                let image = NSImage(size: NSSize(width: 112, height: 112), flipped: false) { rect in
                    guard let c = NSGraphicsContext.current?.cgContext else { return false }
                    c.saveGState()
                    defer { c.restoreGState() }
                    c.translateBy(x: rect.minX, y: rect.maxY)
                    c.scaleBy(x: rect.width / 112, y: -rect.height / 112)
                    let scale = hypot(c.ctm.a, c.ctm.b)
                    c.setShadow(offset: CGSize(width: 0, height: -5 * scale), blur: 12 * scale,
                                color: CGColor(gray: 0, alpha: 0.27))
                    c.beginTransparencyLayer(auxiliaryInfo: nil)
                    drawRole(role, theme: theme, whiteArrow: id == .roundedArrowWhite, accent: accent, in: c)
                    c.endTransparencyLayer()
                    return true
                }
                return ResolvedCursorAsset(id: id.resolving(recorded: role), displayName: role.rawValue, image: image,
                    metrics: CursorAssetMetrics(hotspot: .init(x: tip.x / 112, y: tip.y / 112),
                        intrinsicSize: .init(width: 112, height: 112), clickColor: HexColor(rgb24: accent),
                        scaleReferenceHeight: 94), vectorSource: nil)
            }
        }
    }

    private static func drawRole(_ role: CursorAssetID, theme: Self?, whiteArrow: Bool, accent: UInt32, in c: CGContext) {
        let dark = RoundedPointerOutline.navy
        let rimWidth = RoundedPointerOutline.rimWidth
        let white = CGColor(gray: 1, alpha: 1)
        let tint = CGColor(srgbRed: CGFloat(accent >> 16) / 255, green: CGFloat(accent >> 8 & 255) / 255,
                           blue: CGFloat(accent & 255) / 255, alpha: 1)
        let ink = whiteArrow ? white : (theme == nil ? dark : tint)
        let rim = whiteArrow ? dark : white
        let darkHand = theme == nil && !whiteArrow
        c.setLineCap(theme == .arcade ? .square : .round)
        c.setLineJoin(theme == .arcade ? .miter : .round)
        func stroke(_ path: CGPath, _ color: CGColor, _ width: CGFloat) {
            c.addPath(path)
            c.setStrokeColor(color)
            c.setLineWidth(width)
            c.strokePath()
        }
        func accentLine(_ path: CGPath, _ width: CGFloat) {
            stroke(path, rim, width + 2 * rimWidth)
            stroke(path, ink, width)
        }
        let path = CGMutablePath()
        func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: .init(x: x, y: y)) }
        func line(_ x: CGFloat, _ y: CGFloat) { path.addLine(to: .init(x: x, y: y)) }
        func turn(_ cx: CGFloat, _ cy: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            path.addQuadCurve(to: .init(x: x, y: y), control: .init(x: cx, y: cy))
        }
        switch role {
        case .systemIBeam:
            move(56, 25); line(56, 87)
            move(40, 19); turn(52, 19, 56, 25); turn(60, 19, 72, 19)
            move(40, 93); turn(52, 93, 56, 87); turn(60, 93, 72, 93)
            accentLine(path, 7)
        case .systemCrosshair:
            move(56, 18); line(56, 40); move(56, 72); line(56, 94)
            move(18, 56); line(40, 56); move(72, 56); line(94, 56)
            path.addEllipse(in: CGRect(x: 52, y: 52, width: 8, height: 8))
            accentLine(path, 6)
        case .systemNotAllowed:
            path.addEllipse(in: CGRect(x: 24, y: 24, width: 64, height: 64))
            move(34, 34); line(78, 78)
            accentLine(path, 9)
        default:
            let pointing = role == .systemPointingHand
            let open = role == .systemOpenHand
            let cuff: CGFloat = open || pointing ? 82 : 78
            let edge = darkHand ? white : dark
            // A single silhouette keeps the outside contour continuous into
            // the cuff. Only the interior lines use a centred stroke.
            move(41, cuff)
            turn(33, cuff - 6, 18, 59)
            turn(14, 53, 19, 49); turn(23, 46, 29, 51); line(35, 56)
            if pointing {
                line(35, 22); turn(35, 15, 42, 15); turn(49, 15, 49, 22); line(49, 39)
                turn(57, 32, 64, 40); turn(73, 35, 79, 45)
                turn(92, 42, 92, 56)
            } else if open {
                line(25, 30); turn(22, 23, 29, 20); turn(35, 18, 38, 25); line(47, 46)
                line(45, 20); turn(45, 13, 52, 13); turn(59, 13, 59, 20); line(60, 44)
                line(65, 24); turn(67, 16, 74, 18); turn(80, 20, 78, 28); line(75, 50)
                line(84, 37); turn(88, 31, 94, 35); turn(99, 38, 96, 46); line(92, 58)
            } else {
                line(34, 42); turn(34, 29, 49, 34); turn(57, 26, 64, 34)
                turn(74, 30, 79, 39); turn(92, 35, 92, 52)
            }
            turn(92, cuff - 12, 80, cuff)
            turn(82, cuff + 2, 82, cuff + 6)
            turn(82, cuff + 12, 76, cuff + 12); line(45, cuff + 12)
            turn(39, cuff + 12, 39, cuff + 6); turn(39, cuff + 2, 41, cuff)
            path.closeSubpath()
            stroke(path, edge, 2 * rimWidth)
            c.addPath(path)
            c.setFillColor(darkHand ? dark : white)
            c.fillPath()
            if theme != nil {
                c.saveGState()
                c.addPath(path)
                c.clip()
                c.setFillColor(ink)
                c.fill(CGRect(x: 39, y: cuff, width: 43, height: 12))
                c.restoreGState()
            }
            let seams = CGMutablePath()
            seams.move(to: .init(x: 41, y: cuff))
            seams.addLine(to: .init(x: 80, y: cuff))
            if !open {
                for (x, y): (CGFloat, CGFloat) in [(49, pointing ? 39 : 34), (64, pointing ? 40 : 34), (79, pointing ? 45 : 39)] {
                    seams.move(to: .init(x: x, y: y))
                    seams.addLine(to: .init(x: x + 0.5, y: y + (pointing ? 9 : 13)))
                }
            }
            stroke(seams, edge, rimWidth)
            if theme == .puppy || theme == .rabbit {
                c.setFillColor(tint)
                for (x, y, r): (Int, Int, Int) in [(61, 68, 6), (53, 60, 3), (61, 56, 3), (69, 60, 3)] {
                    c.fillEllipse(in: CGRect(x: x-r, y: y-r, width: 2*r, height: 2*r))
                }
            }
        }
    }
}

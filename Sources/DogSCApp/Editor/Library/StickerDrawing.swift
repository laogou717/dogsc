import AppKit
import CoreText
import RecorderCore

/// Native geometry is drawn in the same coordinate space for shelf previews,
/// the inspector and the transparent, project-owned still. No font icons.
struct StickerDrawing {
    let symbol: StickerSymbol
    let design: StickerDesign
    private let c: CGContext
    private let size: CGSize
    private var w: CGFloat { size.width }
    private var h: CGFloat { size.height }

    enum Issue: LocalizedError {
        case invalid, drawing, text, steps
        var errorDescription: String? {
            switch self {
            case .invalid: appLocalized("贴图已不可用，请重新选择。")
            case .drawing: appLocalized("无法生成贴图，请检查项目位置。")
            case .text: appLocalized("编号支持 1 到 3 位数字，气泡文字最多 24 个字符。")
            case .steps: appLocalized("编号格式不正确，请用空格分隔 1 至 3 个编号，每个编号最多 3 位。")
            }
        }
    }

    private static func bounds(_ s: StickerSymbol) -> CGSize {
        switch s {
        case .arrowFine: .init(width: 160, height: 76)
        case .arrowStraight, .arrowDashed, .arrowBoth: .init(width: 160, height: 72)
        case .arrowBold, .arrowOutline, .arrowFast, .arrowUp: .init(width: 160, height: 96)
        case .arrowArc, .arrowBend, .arrowLoop, .arrowReturn, .arrowWave, .arrowSweep,
             .arrowElbow, .arrowDown, .arrowTurn, .arrowTrend, .arrowFork, .arrowRoute: .init(width: 144, height: 96)
        case .box, .dashedBox, .circle, .corners, .handles, .dashedCircle, .scribble: .init(width: 160, height: 96)
        case .underline, .marker, .swipe, .dashes, .dotted: .init(width: 180, height: 28)
        case .loop, .doubleLine, .wave, .zigzag: .init(width: 180, height: 44)
        case .message: .init(width: 168, height: 78)
        case .note: .init(width: 142, height: 88)
        default: .init(width: 100, height: 100)
        }
    }

    static func render(_ design: StickerDesign, pixels: Int = 1280) throws -> CGImage {
        guard let s = StickerSymbol(rawValue: design.symbol), design.stretch.isFinite,
              (0.4...3).contains(design.stretch), (1...4096).contains(pixels) else { throw Issue.invalid }
        let size = bounds(s)
        let aspect = size.width * design.stretch / size.height
        let width = min(pixels, max(1, Int((CGFloat(pixels) * aspect).rounded())))
        let height = min(pixels, max(1, Int((CGFloat(pixels) / aspect).rounded())))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Issue.drawing }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: CGFloat(width) / size.width, y: -CGFloat(height) / size.height)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setShouldSmoothFonts(false)
        let drawing = Self(symbol: s, design: design, c: ctx, size: size)
        drawing.draw()
        guard let image = ctx.makeImage() else { throw Issue.drawing }
        return image
    }

    private func draw() {
        c.saveGState()
        if design.mirrored {
            c.translateBy(x: w, y: 0)
            c.scaleBy(x: -1, y: 1)
        }
        color(design.ink)
        switch symbol.info.collection {
        case .arrow: arrow()
        case .pointer: pointer()
        case .mark: mark()
        case .line: line()
        case .number: number()
        case .chat: chat()
        case .demo: demo()
        case .fun, .mine: break
        }
        c.restoreGState()
    }

    private func color(_ ink: HexColor) {
        let rgb = ink.components
        c.setStrokeColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        c.setFillColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }

    private var contrast: HexColor {
        let rgb = design.ink.components
        return 0.2126 * rgb.red + 0.7152 * rgb.green + 0.0722 * rgb.blue > 0.66 ? .black : .white
    }

    private func finish(_ stroke: CGFloat) {
        if stroke > 0 {
            c.setLineWidth(stroke)
            c.strokePath()
        } else { c.fillPath() }
    }

    private func path(_ xy: [CGFloat], _ stroke: CGFloat = 0, close: Bool = false) {
        c.beginPath()
        c.move(to: .init(x: xy[0], y: xy[1]))
        for i in stride(from: 2, to: xy.count, by: 2) {
            c.addLine(to: .init(x: xy[i], y: xy[i+1]))
        }
        if close || stroke == 0 { c.closePath() }
        finish(stroke)
    }

    private func solid(_ xy: [CGFloat], edge: CGFloat = 4) {
        path(xy)
        path(xy, edge, close: true)
    }

    private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat, _ stroke: CGFloat = 0) {
        c.addPath(CGPath(roundedRect: .init(x: x, y: y, width: width, height: height),
                         cornerWidth: radius, cornerHeight: radius, transform: nil))
        finish(stroke)
    }

    private func disk(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ stroke: CGFloat = 0) {
        c.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        finish(stroke)
    }

    private func move(_ x: CGFloat, _ y: CGFloat) { c.move(to: .init(x: x, y: y)) }
    private func to(_ x: CGFloat, _ y: CGFloat) { c.addLine(to: .init(x: x, y: y)) }
    private func curve(_ a: CGFloat, _ b: CGFloat, _ u: CGFloat, _ v: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        c.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: u, y: v))
    }

    private func label(_ text: String, ink: HexColor, center: CGPoint, width: CGFloat, height: CGFloat) {
        guard !text.isEmpty, text.count <= 24, text.utf8.count <= 256 else { return }
        let rgb = ink.components
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 100, weight: .bold),
            .foregroundColor: NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(string)
        let box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard box.width > 0, box.height > 0 else { return }
        let scale = min(width / box.width, height / box.height)
        c.saveGState()
        c.translateBy(x: center.x, y: center.y)
        c.scaleBy(x: design.mirrored ? -scale : scale, y: -scale)
        c.textPosition = CGPoint(x: -box.midX, y: -box.midY)
        CTLineDraw(line, c)
        c.restoreGState()
    }

    private func arrow() {
        switch symbol {
        case .arrowFine:
            path([6,65,124,34], 8)
            solid([80,7,154,23,98,69], edge: 6)
        case .arrowStraight, .arrowDashed, .arrowBoth:
            c.saveGState()
            if symbol == .arrowDashed { c.setLineDash(phase: 0, lengths: [9,20]) }
            path([10,36,146,36], 12)
            c.restoreGState()
            path([120,8,151,36,120,64], 12)
            if symbol == .arrowBoth { path([40,8,9,36,40,64], 12) }
        case .arrowBold, .arrowOutline:
            let polygon: [CGFloat] = [7,56,92,23,87,7,153,13,108,62,102,47,17,89]
            if symbol == .arrowOutline { path(polygon, 9, close: true) }
            else { solid(polygon, edge: 8) }
        case .arrowUp:
            path([10,85,146,13,84,11], 13)
            path([146,13,118,70], 13)
        case .arrowFast:
            path([10,41,15,84], 10)
            path([30,38,36,81], 11)
            solid([50,35,88,30,85,8,153,42,97,90,94,71,55,76], edge: 7)
        case .arrowArc, .arrowBend:
            move(8,87); curve(10,43,40,29,115,29); finish(10)
            if symbol == .arrowArc { solid([96,5,138,28,100,55], edge: 5) }
            else { path([108,7,136,29,108,53], 10) }
        case .arrowLoop:
            move(61,88); to(61,30); curve(61,-2,7,0,7,25); curve(7,46,28,48,49,48)
            to(134,48); finish(9)
            path([110,26,136,48,110,70], 9)
        case .arrowReturn:
            move(77,85); to(39,85); curve(-3,85,-3,27,39,27); to(115,27); finish(10)
            solid([102,5,138,27,102,50])
        case .arrowWave:
            move(8,42); curve(46,-28,82,128,135,31); finish(10)
            path([101,28,135,28,135,63], 10)
        case .arrowSweep:
            move(9,81); curve(42,46,52,46,85,48); to(83,69); to(137,31); to(80,5)
            to(82,22); curve(41,26,18,44,9,81); c.closePath(); c.drawPath(using: .fillStroke)
        case .arrowElbow:
            path([12,85,12,31,135,31], 11)
            path([107,8,135,31,107,55], 11)
        case .arrowDown:
            path([11,12,108,12,108,64], 11)
            solid([80,54,136,54,108,89])
        case .arrowTurn:
            path([10,86,10,49,69,49,69,24,132,24], 10)
            path([110,6,135,24,110,43], 10)
        case .arrowTrend:
            path([8,85,55,39,81,63,133,12], 10)
            path([99,11,134,11,134,46], 10)
        case .arrowFork:
            path([72,86,72,48,33,12,12,33], 10)
            path([33,12,33,51], 10)
            path([72,48,111,12,132,33], 10)
            path([111,12,111,51], 10)
        case .arrowRoute:
            disk(16,77,13)
            move(17,77); to(54,77); curve(88,77,52,27,86,27); to(135,27); finish(10)
            path([112,8,136,27,112,46], 10)
        default: break
        }
    }

    private func pointer() {
        switch symbol {
        case .pointer, .pointerOutline, .pointerBlue, .click:
            let outline: [CGFloat] = [15,11,88,42,58,50,84,78,69,91,43,61,34,88]
            if symbol == .click {
                path([7,49,12,43], 7); path([49,6,44,12], 7); path([15,88,19,76], 7)
            }
            if symbol == .pointerOutline { path(outline, 7, close: true) }
            else { solid(outline, edge: 5) }
        case .textCursor:
            path([23,10,77,10], 10); path([50,10,50,90], 10); path([23,90,77,90], 10)
            path([36,50,64,50], 8)
        case .crosshair:
            for index in 0...1 {
                let a: CGFloat = index == 0 ? 23 : 77
                let b: CGFloat = index == 0 ? 6 : 94
                path([a,50,b,50], 8); path([50,a,50,b], 8)
            }
            disk(50,50,32,8); disk(50,50,7)
        case .move:
            c.translateBy(x: 50, y: 50)
            for _ in 0..<4 {
                path([0,0,0,-42], 7); path([-14,-28,0,-42,14,-28], 7)
                c.rotate(by: .pi / 2)
            }
        case .hand, .tap, .point, .grab, .handRight:
            if symbol == .handRight { c.translateBy(x: 100, y: 0); c.rotate(by: .pi / 2) }
            if symbol == .tap {
                path([18,25,9,25], 6); path([23,13,16,6], 6); path([56,13,63,6], 6)
                path([59,25,69,25], 6)
                c.translateBy(x: 4, y: 14); c.scaleBy(x: 0.87, y: 0.87)
            }
            let tip: CGFloat = symbol == .grab ? 27 : 8
            move(33,59); to(33,tip+8)
            curve(33,tip-3,48,tip-3,48,tip+8); to(48,39)
            curve(48,27,62,27,62,39); to(62,43)
            curve(62,32,76,32,76,43); to(76,49)
            curve(76,38,89,38,89,49); to(89,64)
            curve(89,98,46,104,29,82); to(12,58)
            curve(5,48,19,39,26,50); to(33,59)
            c.closePath()
            if symbol == .point || symbol == .handRight {
                finish(0)
            } else {
                move(48,39); to(48,46)
                move(62,43); to(62,50)
                move(76,49); to(76,55)
                finish(7)
            }
        default: break
        }
    }

    private func heart() {
        move(50,90)
        curve(-32,37,23,-14,50,25); curve(77,-14,132,37,50,90)
        finish(0)
    }

    private func mark() {
        let dashed = symbol == .dashedBox || symbol == .dashedCircle
        if dashed { c.setLineDash(phase: 0, lengths: [18,16]) }
        switch symbol {
        case .box, .dashedBox, .square: rect(7,7,w-14,h-14,17,8)
        case .ring, .circle, .dashedCircle, .dots:
            if symbol == .dots { c.setLineDash(phase: 0, lengths: [0.1,15.05]) }
            c.addEllipse(in: .init(x: 7, y: 7, width: w-14, height: h-14))
            finish(8)
        case .corners:
            for x in [CGFloat(7), w-7] {
                for y in [CGFloat(7), h-7] {
                    path([x < w/2 ? x+27 : x-27,y,x,y,x,y < h/2 ? y+24 : y-24], 9)
                }
            }
        case .handles:
            rect(10,10,140,76,0,5)
            for x in [10,150] as [CGFloat] {
                for y in [10,86] as [CGFloat] {
                    color(design.ink); rect(x-9,y-9,18,18,5)
                    color(contrast); rect(x-4,y-4,8,8,2)
                }
            }
        case .locate:
            disk(50,50,43,5); disk(50,50,31,5); disk(50,50,11)
        case .star:
            var points: [CGFloat] = []
            for i in 0..<10 {
                let a = CGFloat(i) * .pi / 5
                let radius: CGFloat = i.isMultiple(of: 2) ? 46 : 22
                points += [50+radius*sin(a),52-radius*cos(a)]
            }
            solid(points, edge: 5)
        case .heart: heart()
        default: break
        }
    }

    private func line() {
        switch symbol {
        case .underline: path([7,21,173,7], 11)
        case .dashes, .dotted:
            c.setLineDash(phase: 0, lengths: symbol == .dashes ? [16,14] : [0.1,15])
            path([6,14,174,14], 10)
        case .marker, .swipe:
            c.setAlpha(0.72)
            if symbol == .marker { path([11,17,169,11], 20) }
            else { solid([11,5,178,2,169,22,2,26], edge: 2) }
        case .loop:
            move(6,33); curve(122,21,129,3,102,5)
            curve(62,8,42,47,174,22); finish(7)
        case .doubleLine:
            move(6,22); curve(41,13,103,7,173,8); finish(8)
            path([26,37,154,22], 6)
        case .scribble:
            move(133,21); curve(60,-17,-34,56,24,82)
            curve(54,96,135,83,152,49); curve(171,7,62,8,20,52); finish(6)
        case .wave:
            move(5,22)
            for i in 0..<4 {
                let x = CGFloat(5+i*42), y: CGFloat = i.isMultiple(of: 2) ? 1 : 43
                curve(x+14,y,x+28,y,x+42,22)
            }
            finish(8)
        case .zigzag: path([6,34,42,8,65,34,97,8,122,34,174,9], 8)
        case .pencil:
            solid([9,90,16,64,62,18,82,38,36,84])
            solid([70,11,78,4,96,22,89,29])
            color(contrast); path([21,65,34,78], 5)
        case .pen:
            path([10,90,21,41,43,32,68,57,59,79], 6, close: true)
            solid([44,22,61,5,95,39,78,56])
            path([12,88,37,63], 5)
            disk(39,61,7)
        default: break
        }
    }

    private func number() {
        let text = design.text ?? String(symbol.rawValue.suffix(1))
        let hollow = symbol.rawValue.hasPrefix("ring")
        let index = symbol.rawValue.hasPrefix("index")
        if hollow { disk(50,50,44,7) }
        else if index { rect(3,13,94,74,37) }
        else if symbol.rawValue.hasPrefix("tile") { rect(4,4,92,92,19) }
        else { disk(50,50,47) }
        label(text, ink: hollow ? design.ink : contrast, center: .init(x: 50,y: 50),
              width: 68, height: index ? 40 : 48)
    }

    private func chat() {
        switch symbol {
        case .speech, .speechOutline, .conversation:
            move(22,76); curve(-13,46,11,8,51,8)
            curve(109,8,110,84,50,84); to(40,83); to(16,94); c.closePath()
            finish(symbol == .speechOutline ? 6 : 0)
            if symbol != .speechOutline { color(contrast) }
            if symbol == .conversation { path([28,39,72,39], 6); path([28,54,56,54], 6) }
            else { for x: CGFloat in [31,50,69] { disk(x,46,5) } }
        case .message, .note:
            let message = symbol == .message
            rect(2,2,w-4,message ? 59 : h-4,message ? 14 : 6)
            if message { solid([21,56,21,75,43,56], edge: 2) }
            else { c.saveGState(); c.setAlpha(0.24); color(.black); path([w-21,h-4,w-21,h-21,w-4,h-21]); c.restoreGState() }
            label(design.text ?? "", ink: contrast, center: CGPoint(x: w/2, y: message ? 31 : 43),
                  width: w-25, height: message ? 29 : 38)
        case .quote:
            for x: CGFloat in [6,55] {
                rect(x,11,38,42,9)
                move(x+33,44); curve(x+33,65,x+29,75,x+8,84); finish(10)
            }
        case .tip, .question:
            disk(50,50,46)
            label(symbol == .tip ? "!" : "?", ink: contrast, center: .init(x: 50,y: 50), width: 40, height: 54)
        case .like:
            disk(50,50,46)
            c.translateBy(x: 20, y: 21)
            c.scaleBy(x: 0.6, y: 0.6)
            color(contrast)
            heart()
        case .idea: bulb()
        case .check:
            disk(50,50,46); color(contrast); path([26,51,43,68,76,33], 10)
        case .pin:
            move(50,97); curve(43,88,14,59,14,39); curve(14,-8,86,-8,86,39)
            curve(86,59,57,88,50,97); finish(0)
            color(contrast); disk(50,39,15)
        default: break
        }
    }

    private func bulb() {
        disk(50,43,28)
        rect(35,68,30,13,6); rect(40,85,20,10,5)
        for angle: CGFloat in [-90,-45,0,45,90] {
            let a = angle * .pi / 180
            path([50+35*sin(a),43-35*cos(a),50+40*sin(a),43-40*cos(a)], 6)
        }
    }

    private func demo() {
        switch symbol {
        case .magnifier:
            path([60,60,91,91], 10); disk(42,42,39)
            color(contrast); path([42,25,42,59], 7); path([25,42,59,42], 7)
        case .target:
            disk(50,50,35,9); disk(50,50,7)
            path([5,50,20,50], 7); path([80,50,95,50], 7)
            path([50,5,50,20], 7); path([50,80,50,95], 7)
        case .soften:
            disk(50,50,43,8); path([50,7,50,93], 7)
            for y: CGFloat in [23,36,50,64,77] {
                let dx = sqrt(42*42-(y-50)*(y-50))
                path([50,y,50+dx,y], 6)
            }
        case .inspect:
            disk(45,45,19,8); path([59,59,74,74], 8)
            c.translateBy(x: 50, y: 50)
            for _ in 0..<4 { path([-43,-22,-43,-43,-22,-43], 8); c.rotate(by: .pi/2) }
        case .pointAt:
            solid([9,8,90,36,62,48,91,78,77,92,48,62,36,90], edge: 7)
        case .screenSearch:
            path([37,65,6,65,6,12,94,12,94,44], 8)
            path([28,65,28,83], 8); path([15,83,41,83], 8)
            disk(69,67,17,8); path([81,79,94,92], 8)
        case .light:
            disk(50,50,24)
            c.translateBy(x: 50, y: 50)
            for _ in 0..<8 { path([0,34,0,44], 7); c.rotate(by: .pi/4) }
        case .contrast:
            disk(50,50,43,7)
            c.addArc(center: CGPoint(x: 50,y: 50), radius: 31, startAngle: -.pi/2, endAngle: .pi/2, clockwise: false)
            c.closePath(); finish(0)
        case .grid:
            for v: CGFloat in [23,77] {
                path([v,6,v,94], 8); path([6,v,94,v], 8)
            }
        case .highlight, .dottedFrame:
            c.setLineDash(phase: 0, lengths: symbol == .highlight ? [16,17] : [6,14])
            rect(7,7,86,86,16,8)
        case .screen:
            rect(6,9,88,64,8,8); path([50,74,50,89], 8); path([32,90,68,90], 8)
            path([32,30,32,55], 7); path([50,42,50,55], 7); path([68,34,68,55], 7)
        default: break
        }
    }
}

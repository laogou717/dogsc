import CoreGraphics

/// Shared geometry for hover, lock and free selection. Always emit four
/// subpaths of identical topology so Core Animation can interpolate them.
enum FramingGuides {
    static func brackets(in box: CGRect, length: CGFloat, radius: CGFloat, closed: Bool = false) -> CGPath {
        let path = CGMutablePath()
        guard box.width > 0, box.height > 0 else { return path }
        let arm = min(length, min(box.width, box.height) * 0.32)
        let bend = min(arm * 0.65, radius)
        let xArm = closed ? box.width / 2 : arm
        let yArm = closed ? box.height / 2 : arm
        for dx: CGFloat in [1, -1] {
            for dy: CGFloat in [1, -1] {
                let x = dx > 0 ? box.minX : box.maxX
                let y = dy > 0 ? box.minY : box.maxY
                path.move(to: CGPoint(x: x + dx * xArm, y: y))
                path.addLine(to: CGPoint(x: x + dx * bend, y: y))
                path.addQuadCurve(to: CGPoint(x: x, y: y + dy * bend), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x, y: y + dy * yArm))
            }
        }
        return path
    }

    static func handles(in rect: CGRect, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addPath(brackets(in: rect, length: 13 * scale, radius: 2 * scale))
        if rect.width > 58 * scale {
            for y in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: rect.midX - 6 * scale, y: y))
                path.addLine(to: CGPoint(x: rect.midX + 6 * scale, y: y))
            }
        }
        if rect.height > 58 * scale {
            for x in [rect.minX, rect.maxX] {
                path.move(to: CGPoint(x: x, y: rect.midY - 6 * scale))
                path.addLine(to: CGPoint(x: x, y: rect.midY + 6 * scale))
            }
        }
        return path
    }

    static func thirds(in rect: CGRect) -> CGPath {
        let grid = CGMutablePath()
        guard rect.width > 110, rect.height > 86 else { return grid }
        for fraction: CGFloat in [1 / 3, 2 / 3] {
            let x = rect.minX + rect.width * fraction
            let y = rect.minY + rect.height * fraction
            grid.move(to: CGPoint(x: x, y: rect.minY))
            grid.addLine(to: CGPoint(x: x, y: rect.maxY))
            grid.move(to: CGPoint(x: rect.minX, y: y))
            grid.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return grid
    }
}

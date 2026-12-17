import SwiftUI

/// A single silent demonstration, scoped to the current hint. It only draws
/// into the card and never touches the actual selection, playhead or history.
struct EditorLesson: View {
    enum Example { case library, monitor, inspector, timeline, trim, assistant, deliver }
    let step: Example
    let title: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var run = 0
    @State private var t = 0.0
    var body: some View {
        Button {
            run += 1
        } label: {
            LessonArt(step: step, t: reduceMotion ? 0.7 : t)
                .background(EditorTheme.controlWell)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(appLocalized("重播小演示"))
        .accessibilityLabel(String(format: appLocalized("重播「%@」演示"), appLocalized(title)))
        .task(id: "\(run).\(reduceMotion)") {
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) { t = 0 }
            guard !reduceMotion else { return }
            try? await Task.sleep(for: .seconds(0.25))
            if !Task.isCancelled {
                withAnimation(.linear(duration: 3.3)) { t = 1 }
            }
        }
    }
}

private struct LessonArt: View, Animatable {
    let step: EditorLesson.Example
    nonisolated var t: Double
    nonisolated var animatableData: Double {
        get { t }
        set { t = newValue }
    }

    func ramp(_ begin: Double, _ end: Double) -> Double {
        let u = min(max((t - begin) / (end - begin), 0), 1)
        return u * u * (3 - 2 * u)
    }
    var body: some View {
        Canvas { g, size in
            g.scaleBy(x: size.width / 284, y: size.height / 68)
            let accent = EditorTheme.focus
            let bring = ramp(0.20, 0.71)
            let press = ramp(0.08, 0.20) - ramp(0.72, 0.86)
            let lift = sin(Double.pi * bring)
            func fill(_ rect: CGRect, _ r: CGFloat, _ color: Color) {
                g.fill(Path(roundedRect: rect, cornerRadius: r), with: .color(color))
            }
            func cursor(_ point: CGPoint, _ highlight: Color? = nil) {
                let palette = highlight ?? accent
                let d = press * 6
                g.fill(
                    Path(ellipseIn: CGRect(x: point.x - d, y: point.y - d, width: 2 * d, height: 2 * d)),
                    with: .color(palette.opacity(0.28)))
                g.drawLayer { thumb in
                    thumb.translateBy(x: point.x, y: point.y)
                    let k = 0.92 - press * 0.09
                    thumb.scaleBy(x: k, y: k)
                    let p = Path { p in
                        p.move(to: .zero)
                        p.addLine(to: .init(x: 1.5, y: 16))
                        p.addLine(to: .init(x: 5.2, y: 12))
                        p.addLine(to: .init(x: 9, y: 18))
                        p.addLine(to: .init(x: 12, y: 16.1))
                        p.addLine(to: .init(x: 8, y: 10))
                        p.addLine(to: .init(x: 14.2, y: 9))
                        p.closeSubpath()
                    }
                    thumb.stroke(p, with: .color(Color.white), style: StrokeStyle(lineWidth: 2.8, lineJoin: .round))
                    thumb.fill(p, with: .color(highlight ?? Color.black))
                }
            }
            func picture(
                _ scene: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 65, _ h: CGFloat = 34,
                selected: Bool = false
            ) {
                guard w > 0.5 else { return }
                let r = CGRect(x: x, y: y, width: w, height: h)
                let path = Path(roundedRect: r, cornerRadius: 4)
                // A small vector landscape, so the lesson never decodes a movie
                // or samples the editor's assets while a project is loading.
                let daylight = DogLight.day
                let sky = daylight.pigment(scene == 3 ? .dusk : scene == 5 ? .air : .frost)
                let ridge = daylight.pigment(scene == 3 ? .azure : scene == 5 ? .fold : .air)
                g.drawLayer { tile in
                    tile.clip(to: path)
                    tile.fill(path, with: .color(Color(nsColor: sky)))
                    let sun = CGRect(x: x + w * (scene == 5 ? 0.66 : 0.23), y: y + h * 0.15,
                                     width: h * 0.30, height: h * 0.30)
                    tile.fill(Path(ellipseIn: sun), with: .color(.white))
                    tile.fill(Path(ellipseIn: .init(x: x - w * 0.6, y: y + h * 0.40, width: 1.55 * w, height: h * 1.5)),
                              with: .color(Color(nsColor: ridge)))
                    let base = CGRect(x: x + w * 0.23, y: y + h * 0.61, width: w * 1.3, height: h)
                    tile.fill(Path(ellipseIn: base), with: .color(Color(nsColor: daylight.pigment(.midnight)).opacity(0.78)))
                }
                if selected {
                    g.stroke(
                        Path(roundedRect: r.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 5.4),
                        with: .color(accent), lineWidth: 1.8)
                }
            }
            func key(_ name: String, _ x: Double, _ y: Double, _ progress: Double) {
                let box = CGRect(x: x, y: y + 2 * progress, width: 23, height: 21)
                fill(box, 5, progress > 0.5 ? accent : EditorTheme.panelRaised)
                g.draw(
                    Text(name).font(.system(size: 12, weight: .medium))
                        .foregroundColor(progress > 0.5 ? EditorTheme.onAccentFill : EditorTheme.primaryText),
                    at: CGPoint(x: box.midX, y: box.midY))
            }
            switch step {
            case .library:
                picture(5, 12, 15, 60, 38)
                fill(CGRect(x: 86, y: 9, width: 1, height: 50), 0, EditorTheme.chrome(0.16))
                let push = ramp(0.51, 0.85)
                picture(2, 121 + 70 * push, 17, 68)
                if push > 0.1 {
                    fill(CGRect(x: 117, y: 14, width: 2.5, height: 41), 1, accent.opacity(push * (1 - ramp(0.76, 1))))
                }
                let x = 12 + 109 * bring
                picture(5, x, 15 + 2 * bring - 8 * lift, 60 + 6 * bring, 38 - 4 * bring, selected: t > 0.1)
                cursor(.init(x: x + 34, y: 35 - 8 * lift))
            case .monitor:
                picture(2, 57, 6, 170, 56)
                let x = 174 - 88 * bring
                let y = 40 - 11 * lift
                let photo = Path(ellipseIn: CGRect(x: x - 14, y: y - 14, width: 28, height: 28))
                g.drawLayer { lens in
                    lens.clip(to: photo)
                    lens.fill(photo, with: .color(EditorTheme.panelRaised))
                    lens.fill(Path(ellipseIn: .init(x: x - 5, y: y - 8, width: 10, height: 11)), with: .color(EditorTheme.primaryText))
                    lens.fill(
                        Path(ellipseIn: .init(x: x - 12, y: y + 4, width: 24, height: 15)), with: .color(EditorTheme.primaryText))
                }
                g.stroke(photo, with: .color(accent), lineWidth: 1.8)
                cursor(.init(x: x + 5, y: y + 1))
            case .inspector:
                let indent = bring * 12
                fill(CGRect(x: 24, y: 8, width: 100, height: 52), 5, EditorTheme.chrome(0.15))
                picture(3, 24 + indent, 8 + indent * 0.55, 100 - 2 * indent, 52 - 1.1 * indent)
                fill(CGRect(x: 142, y: 11, width: 1, height: 46), 0, EditorTheme.chrome(0.16))
                for y: Double in [22, 43] {
                    let x = y == 22 ? 181 + bring * 48 : 198
                    fill(CGRect(x: 162, y: y, width: 96, height: 3), 2, EditorTheme.chrome(0.15))
                    fill(CGRect(x: 162, y: y, width: x - 162, height: 3), 2, accent)
                    g.fill(
                        Path(ellipseIn: .init(x: x - 5, y: y - 4, width: 11, height: 11)), with: .color(EditorTheme.panelRaised))
                }
                cursor(.init(x: 181 + bring * 48, y: 22))
            case .timeline:
                let move = ramp(0.37, 0.66)
                picture(5, 24, 17, 71)
                picture(3, 184 - 80 * move, 17, 74)
                picture(2, 104 + 80 * bring, 17 - 7 * press, 74, 34, selected: true)
                cursor(.init(x: 130 + 80 * bring, y: 34 - 7 * press))
            case .trim:
                let cut = ramp(0.16, 0.27)
                let remove = ramp(0.6, 0.84)
                let edge = 127 - 34 * ramp(0.32, 0.55)
                picture(5, 16, 17, edge - 16)
                if remove < 1 {
                    picture(3, edge + 5 * cut, 17 + remove * 65, 131 - edge + 38 * remove, 34, selected: t > 0.4)
                }
                picture(2, 140 - (140 - edge - 5) * remove, 17, 47)
                fill(CGRect(x: edge, y: 10, width: 2, height: 48), 1, accent)
                key("S", 207, 7, ramp(0.11, 0.19) - ramp(0.22, 0.34))
                key("D", 237, 7, ramp(0.53, 0.63) - ramp(0.66, 0.78))
                key("Q", 207, 37, 0)
                key("W", 237, 37, 0)
            case .assistant:
                let motion = ramp(0.3, 0.63)
                for n in 0...2 {
                    let shift = n == 0 ? 0.0 : motion * 19
                    let w = n == 0 ? 75 - motion * 19 : 75
                    let x = 27 + Double(n) * 81 - shift
                    picture([5, 4, 3][n], x, 24, w, 31)
                    fill(CGRect(x: x, y: 12, width: w - 12, height: 7), 2, n == 0 ? accent.opacity(0.55) : EditorTheme.chrome(0.15))
                }
                cursor(.init(x: 101 - 19 * motion + 101 * ramp(0.62, 0.9), y: 30 - lift * 9), accent)
            case .deliver:
                let center = CGPoint(x: 50, y: 34)
                let progress = 0.27 + bring * 0.73
                g.stroke(
                    Path(ellipseIn: CGRect(x: 32, y: 16, width: 36, height: 36)), with: .color(EditorTheme.chrome(0.16)), lineWidth: 4)
                var p = Path()
                p.addArc(
                    center: center, radius: 18, startAngle: .degrees(-90),
                    endAngle: .degrees(-90 + progress * 360), clockwise: false)
                g.stroke(p, with: .color(accent), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                for n in 0...6 {
                    let x = 89.0 + Double(n) * 24
                    fill(
                        CGRect(x: x, y: 29, width: 20, height: 10), 2.5,
                        Double(n + 1) / 7 <= progress ? accent : EditorTheme.chrome(0.15))
                }
            }
        }
    }
}

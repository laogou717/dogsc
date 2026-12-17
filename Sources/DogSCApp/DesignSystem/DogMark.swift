import AppKit
import SwiftUI

// Small marks have an optically enlarged eye and a single knockout. Use
// the illustrated version at larger sizes, including the launch handoff.
struct DogMark: View {
    var size: CGFloat = 24
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Canvas { g, _ in
            if size <= 25 {
                g.scaleBy(x: size / 912, y: size / 912)
                g.translateBy(x: -56, y: -44)
                g.fill(Path(DogArtwork.silhouette()), with: .color(EditorTheme.primaryText), style: FillStyle(eoFill: true))
                g.fill(Path(DogArtwork.iris(radius: 42)), with: .color(EditorTheme.focus))
            } else {
                g.withCGContext { ctx in
                    ctx.scaleBy(x: size/1000, y: size/1000)
                    DogArtwork.paint(ctx, theme: colorScheme == .dark ? .night : .day, detail: size > 40)
                }
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

extension DogMark {
    @MainActor
    static func menuBarImage(description: String) -> NSImage {
        // Knock out the portrait. macOS supplies the right contrast on
        // every wallpaper, including when the menu is selected.
        let side: CGFloat = 17
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: side / 912, y: side / 912)
            context.translateBy(x: -56, y: -44)
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(DogArtwork.silhouette())
            context.drawPath(using: .eoFill)
            context.addPath(DogArtwork.iris(radius: 48))
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}

struct DogSignature: View {
    let size: CGFloat
    var body: some View {
        Text("DogSC").font(.system(size: size, weight: .bold, design: .rounded))
            .tracking(-0.05 * size).fixedSize()
    }
}

enum DogLanding {
    static let card = CGSize(width: 874, height: 520)
    static let left: CGFloat = -205
    static let top: CGFloat = -5
    static let side: CGFloat = 320
    static func scale(in size: CGSize) -> CGFloat {
        min(1, size.width / card.width, size.height / card.height)
    }
}

// Only reacts while a hand is nearby. Both pieces are vector geometry;
// the dog and its eye never have to be redrawn at the screen refresh rate.
struct DogPortrait: View {
    @State private var tilt = CGPoint.zero
    @State private var hot = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [EditorTheme.focus.opacity(colorScheme == .dark ? 0.16 : 0.10), EditorTheme.focus.opacity(0)],
                                     center: .center, startRadius: 10, endRadius: 206))
                .frame(width: 416, height: 416)
                .offset(x: 10 + tilt.x * -9, y: 10 + tilt.y * -9)
            DogMark(size: DogLanding.side)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.13), radius: 15, y: hot ? 19 : 10)
                .overlay {
                    RadialGradient(colors: [Color.white.opacity(hot ? 0.105 : 0), .clear],
                                   center: UnitPoint(x: 0.50 + tilt.x * 0.39, y: 0.50 + tilt.y * 0.39),
                                   startRadius: 0, endRadius: 126)
                        .allowsHitTesting(false)
                        .mask {
                            Canvas { g, _ in
                                g.scaleBy(x: DogLanding.side/1000, y: DogLanding.side/1000)
                                g.fill(Path(DogArtwork.silhouette()), with: .color(EditorTheme.primaryText), style: FillStyle(eoFill: true))
                            }
                        }
                }
                .rotation3DEffect(.degrees(tilt.x * 4.6), axis: (0, 1, 0), perspective: 0.45)
                .rotation3DEffect(.degrees(tilt.y * -4.3), axis: (1, 0, 0), perspective: 0.45)
                .offset(x: 4 * tilt.x, y: 4 * tilt.y - (hot ? 4 : 0))
        }
        .frame(width: DogLanding.side, height: DogLanding.side)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard !reduceMotion else { return }
            switch phase {
            case .active(let p):
                withAnimation(SpringMotion.standard) {
                    hot = true
                    tilt = .init(x: p.x * 2 / DogLanding.side - 1, y: p.y * 2 / DogLanding.side - 1)
                }
            case .ended:
                withAnimation(SpringMotion.envelope) { hot = false; tilt = .zero }
            }
        }.accessibilityHidden(true)
    }
}

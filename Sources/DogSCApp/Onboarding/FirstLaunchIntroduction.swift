import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class PermissionOnboardingPresentation: ObservableObject {
    @Published var isIntroAnimating = false
    @Published var isTourReady = false
    @Published var isOpeningProject = false
    struct ProjectIssue {
        let name: String
        let message: String
    }
    @Published var openError: ProjectIssue?
    @Published var showsAccess = false
    @Published var showsSteps = false
    @Published var settingsUnavailable = false
    @Published var lastSettings: RequiredRecordingPermissionKind? {
        didSet { if settingsUnavailable { settingsUnavailable = false } }
    }
}

/// Only the film covers the display. Its last frame matches DogPortrait in
/// the ordinary, movable welcome window. No Space or screen capture involved.
@MainActor
final class FirstLaunchIntroduction {
    static let seenKey = "permissions.soft-light-introduction-seen"
    private let film = FirstLight()
    private let presentation: PermissionOnboardingPresentation
    var isPresenting: Bool { film.active }

    init(presentation: PermissionOnboardingPresentation) {
        self.presentation = presentation
    }

    func play(over destination: NSWindow, markSeen: Bool = true, completion: @escaping () -> Void) {
        cancel()
        let theme: DogLight = destination.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .night : .day
        presentation.isIntroAnimating = true
        destination.contentView?.layoutSubtreeIfNeeded()
        let land = { [weak destination] in
            guard let destination, !destination.isVisible else { return }
            destination.alphaValue = 1
            destination.orderFront(nil)
            destination.displayIfNeeded()
        }
        film.show(on: destination, theme: theme, pace: SpringMotion.reducesMotion ? 0 : 1, landing: land) {
            [weak self, weak destination] in
            guard let self, let destination else { return }
            self.presentation.isIntroAnimating = false
            if markSeen { UserDefaults.standard.set(true, forKey: Self.seenKey) }
            land()
            destination.contentView?.layoutSubtreeIfNeeded()
            destination.displayIfNeeded()
            if NSApp.isActive { destination.makeKeyAndOrderFront(nil) }
            completion()
        }
    }

    func cancel() {
        film.cancel()
        presentation.isIntroAnimating = false
    }
}

private final class StageCanvas: NSView {
    override var isFlipped: Bool { true }
}

private final class StageWindow: NSPanel {
    var skip: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && [53, 36, 49].contains(event.keyCode) {
            skip()
        } else if event.type == .leftMouseDown {
            skip()
        } else {
            super.sendEvent(event)
        }
    }
}

/// One finite sequence. Vector shapes and the wordmark are prepared once,
/// then Core Animation composites everything, including the flight to the card.
@MainActor private final class FirstLight {
    private var panel: StageWindow?
    private var playback: Task<Void, Never>?
    private var observers = [NSObjectProtocol]()
    private var finished: (() -> Void)?
    var window: NSWindow? { panel }
    var active: Bool { panel != nil }
    private static let length = 3.58

    func show(on window: NSWindow, theme: DogLight, pace: Double,
              landing: @escaping () -> Void, done: @escaping () -> Void) {
        finish()
        guard pace > 0, let screen = window.screen ?? NSScreen.main else { landing(); done(); return }
        let frame = screen.frame
        let bounds = CGRect(origin: .zero, size: frame.size)
        let stage = StageWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        stage.backgroundColor = .clear
        stage.isOpaque = false
        stage.isReleasedWhenClosed = false
        stage.isRestorable = false
        stage.hasShadow = false
        stage.animationBehavior = .none
        stage.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        stage.collectionBehavior = [.fullScreenAuxiliary, .transient, .moveToActiveSpace, .ignoresCycle]
        stage.setAccessibilityLabel(appLocalized("DogSC 开场，点按或按 Esc 跳过"))
        stage.skip = { [weak self] in self?.finish() }
        panel = stage
        finished = done

        let host = StageCanvas(frame: bounds)
        let root = CALayer()
        root.frame = bounds
        root.contentsScale = screen.backingScaleFactor
        root.isGeometryFlipped = true
        host.layer = root
        host.wantsLayer = true
        stage.contentView = host
        let tree = CALayer()
        tree.frame = bounds
        tree.contentsScale = screen.backingScaleFactor
        let ratio = DogLanding.scale(in: window.frame.size)
        let goal = CGPoint(x: window.frame.midX - frame.minX + DogLanding.left * ratio,
                           y: frame.maxY - window.frame.midY + DogLanding.top * ratio)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let film = SequenceArt(canvas: tree, theme: theme, scale: screen.backingScaleFactor, timing: pace)
        film.arrange(at: goal, side: DogLanding.side * ratio)
        stage.makeKeyAndOrderFront(nil)
        stage.displayIfNeeded()
        root.addSublayer(tree)
        tree.beginTime = root.convertTime(CACurrentMediaTime(), from: nil)
        CATransaction.commit()

        let density = screen.backingScaleFactor
        for event in [NSApplication.didResignActiveNotification, NSApplication.didChangeScreenParametersNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    if event == NSApplication.didChangeScreenParametersNotification,
                       let current = self?.panel?.screen,
                       current.frame == frame, current.backingScaleFactor == density {
                        return
                    }
                    self?.finish()
                }
            })
        }
        playback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.51 * pace))
            guard !Task.isCancelled else { return }
            landing()
            try? await Task.sleep(for: .seconds((Self.length - 2.51) * pace))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    func cancel() {
        finished = nil
        finish()
    }

    func finish() {
        guard let panel else { return }
        self.panel = nil
        playback?.cancel()
        playback = nil
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        let end = finished
        finished = nil
        end?()
        panel.orderOut(nil)
        panel.contentView?.layer?.removeAllAnimations()
        panel.contentView = nil
    }
}

private struct SequenceArt {
    let canvas: CALayer
    let theme: DogLight
    let scale: CGFloat
    let timing: Double
    private var bounds: CGRect { canvas.bounds }
    private let ease = CAMediaTimingFunction(controlPoints: 0.18, 0.78, 0.19, 1)
    private let coast = CAMediaTimingFunction(controlPoints: 0.63, 0.02, 0.18, 1)
    private let soft = CAMediaTimingFunction(controlPoints: 0.34, 0, 0.30, 1)
    private let straight = CAMediaTimingFunction(name: .linear)

    func layer(_ parent: CALayer, box: CGRect, tint: CGColor? = nil) -> CALayer {
        let l = CALayer()
        l.frame = box
        l.contentsScale = scale
        l.backgroundColor = tint
        parent.addSublayer(l)
        return l
    }

    // All key times are on one clock, even if initial layout takes more than one frame.
    func move(_ target: CALayer, _ key: String, _ samples: [(Double, Any)],
              _ curves: [CAMediaTimingFunction] = []) {
        let a = CAKeyframeAnimation(keyPath: key)
        let first = samples.first!.0
        let duration = samples.last!.0 - first
        a.beginTime = max(0.00001, first * timing)
        a.duration = duration * timing
        a.keyTimes = samples.map { NSNumber(value: ($0.0 - first) / duration) }
        a.values = samples.map { $0.1 }
        a.timingFunctions = (0..<(samples.count - 1)).map { $0 < curves.count ? curves[$0] : ease }
        a.fillMode = .both
        a.isRemovedOnCompletion = false
        target.add(a, forKey: key)
    }

    func arrange(at goal: CGPoint, side: CGFloat) {
        let hero = min(420, max(238, min(bounds.width, bounds.height) * 0.34))
        let center = CGPoint(x: bounds.midX, y: bounds.midY - hero * 0.12)
        let base = layer(canvas, box: bounds)
        // A single, soft field falls away to reveal the live window underneath.
        let sky = CAGradientLayer()
        sky.frame = bounds
        sky.colors = (theme.dark ? [DogLight.Pigment.depth, .midnight, .dusk] : [.snow, .frost, .air])
            .map { theme.pigment($0).cgColor }
        sky.startPoint = .init(x: 0.35, y: 0)
        sky.endPoint = .init(x: 0.65, y: 1.22)
        base.addSublayer(sky)
        let bloom = CAGradientLayer()
        bloom.type = .radial
        let halo = min(bounds.height * 1.5, bounds.width)
        bloom.bounds = CGRect(x: 0, y: 0, width: halo, height: halo)
        bloom.position = center
        bloom.colors = [theme.pigment(theme.dark ? .azure : .snow).withAlphaComponent(theme.dark ? 0.37 : 0.97).cgColor,
                        theme.pigment(theme.dark ? .azure : .snow).withAlphaComponent(0).cgColor]
        bloom.startPoint = .init(x: 0.5, y: 0.5)
        bloom.endPoint = .init(x: 1, y: 1)
        base.addSublayer(bloom)
        move(bloom, "transform.scale", [(0, 0.12), (1.6, 1.03), (3.3, 1.33)], [soft, soft])
        move(base, "opacity", [(0, 0), (0.24, 1), (2.51, 1), (3.40, 0)], [ease, straight, soft])

        let assembly = layer(canvas, box: CGRect(x: 0, y: 0, width: hero, height: hero))
        assembly.position = center
        let pupil = CGPoint(x: hero * DogArtwork.eye.x / 1000, y: hero * DogArtwork.eye.y / 1000)
        let pin = CGPoint(x: center.x + hero * 0.5 - pupil.x, y: bounds.midY + hero * 0.5 - pupil.y)
        let way = CGPoint(x: goal.x + (center.x - goal.x) * 0.39, y: goal.y - hero * 0.061)
        move(assembly, "position", [(0, pin), (0.42, pin), (1.66, center), (2.39, center),
                                    (2.93, way), (3.43, goal)], [straight, soft, straight,
                                    .init(controlPoints: 0.65, 0, 0.78, 0.54), .init(controlPoints: 0.16, 0.42, 0.24, 1)])
        move(assembly, "transform.scale", [(0, 1), (2.41, 1), (3.4, side / hero)], [straight, coast])

        // The record dot is the eye. Its local coordinates stay fixed as
        // the paper leaves fan out, lock together and land on the next page.
        for i in 0..<2 {
            let trace = CAShapeLayer()
            let r = hero * (i == 0 ? 0.45 : 0.51)
            trace.path = CGPath(ellipseIn: .init(x: -r, y: -r, width: r*2, height: r*2), transform: nil)
            trace.position = pupil
            trace.fillColor = nil
            trace.strokeColor = theme.resolved(SkyInk.focus).cgColor
            trace.lineWidth = i == 0 ? 1.25 : 0.65
            trace.lineCap = .round
            trace.contentsScale = scale
            assembly.addSublayer(trace)
            let dt = Double(i) * 0.1
            move(trace, "transform.scale", [(0.24+dt, 0.05), (1.62+dt, 1.18)], [soft])
            move(trace, "transform.rotation", [(0.2, -1.5), (1.9, 2.2)], [soft])
            move(trace, "strokeEnd", [(0.24, 0.02), (1.21, 1)])
            move(trace, "strokeStart", [(0.75, 0), (1.86, 1)], [soft])
            move(trace, "opacity", [(0.20, 0), (0.36, 0.4), (1.55, 0)], [ease, soft])
        }

        var matrix = CGAffineTransform(scaleX: hero / 1000, y: hero / 1000)
        let dPath = DogArtwork.outer().copy(using: &matrix)!
        for i in (1...3).reversed() {
            let leaf = CAShapeLayer()
            leaf.path = dPath
            leaf.fillColor = theme.pigment([.midnight, .dusk, .azure, .air][i]).cgColor
            leaf.frame = assembly.bounds
            leaf.contentsScale = scale
            leaf.position = assembly.bounds.centerPoint
            assembly.addSublayer(leaf)
            let depth = Double(i)
            let t = 0.43 + Double(3 - i) * 0.076
            let pivot = CGPoint(x: hero * (0.5 - depth * 0.080), y: hero * (0.5 + depth * 0.036))
            move(leaf, "opacity", [(t, 0), (t+0.11, 0.96), (1.48, 0.96), (1.75, 0)])
            move(leaf, "transform.scale", [(t, 0.05), (t+0.61, 1-depth*0.018), (1.74, 0.988)], [ease, soft])
            move(leaf, "position", [(t, pupil), (t+0.49, pivot), (1.74, assembly.bounds.centerPoint)], [ease, soft])
            move(leaf, "transform.rotation", [(t, -0.76), (t+0.46, -0.043*depth), (1.70, 0)], [ease, soft])
        }

        let portrait = layer(assembly, box: assembly.bounds)
        portrait.contents = makePortrait(side: max(hero, side))
        portrait.shadowColor = NSColor.black.withAlphaComponent(theme.dark ? 0.42 : 0.17).cgColor
        portrait.shadowOffset = .init(width: 0, height: 12)
        portrait.shadowRadius = 19
        portrait.shadowPath = dPath
        portrait.shadowOpacity = 1
        move(portrait, "opacity", [(0.64, 0), (0.91, 1)])
        move(portrait, "transform.scale", [(0.64, 0.11), (1.38, 1.023), (1.83, 1)], [ease, soft])
        move(portrait, "transform.rotation", [(0.64, -0.32), (1.31, 0.019), (1.82, 0)], [ease, soft])
        let shine = CAGradientLayer()
        shine.frame = portrait.bounds
        shine.colors = [0, 0.20, 0].map { theme.pigment(.snow).withAlphaComponent($0).cgColor }
        let mask = CAShapeLayer()
        mask.frame = portrait.bounds
        mask.path = DogArtwork.silhouette().copy(using: &matrix)
        mask.fillRule = .evenOdd
        mask.contentsScale = scale
        shine.mask = mask
        portrait.addSublayer(shine)
        move(shine, "startPoint", [(1.21, CGPoint(x: -0.65, y: 0.40)), (2.27, CGPoint(x: 1.21, y: 0.40))], [soft])
        move(shine, "endPoint", [(1.21, CGPoint(x: -0.26, y: 0.57)), (2.27, CGPoint(x: 1.60, y: 0.57))], [soft])

        let r = hero * 0.0265
        let dot = layer(assembly, box: .init(x: pupil.x-r, y: pupil.y-r, width: 2*r, height: 2*r),
                        tint: theme.pigment(.midnight).cgColor)
        dot.cornerRadius = r
        move(dot, "transform.scale", [(0.1, 0), (0.34, 1.19), (0.56, 0.85), (1.21, 1)], [ease, soft, soft])
        move(dot, "backgroundColor", [(0.21, theme.resolved(SkyInk.focus).cgColor), (1.17, theme.pigment(.midnight).cgColor)], [soft])
        move(dot, "opacity", [(0.08, 0), (0.2, 1)])

        let text = CATextLayer()
        let pt = hero * 0.14
        let normal = NSFont.systemFont(ofSize: pt, weight: .bold)
        let font = normal.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: pt) } ?? normal
        let attributed = NSAttributedString(string: "DogSC", attributes:
                [.font: font, .foregroundColor: theme.resolved(SkyInk.title), .kern: -pt * 0.05])
        text.contentsScale = scale
        text.alignmentMode = .center
        text.string = attributed
        text.bounds = .init(origin: .zero, size: .init(width: ceil(attributed.size().width) + 8, height: pt * 1.38))
        let baseline = center.y + hero * 0.545
        text.position = .init(x: center.x, y: baseline)
        canvas.addSublayer(text)
        move(text, "position.y", [(1.16, baseline + 24), (1.85, baseline), (2.38, baseline), (2.72, baseline - 11)],
             [ease, straight, soft])
        move(text, "opacity", [(1.16, 0), (1.77, 1), (2.36, 1), (2.69, 0)], [ease, straight, soft])
    }

    func makePortrait(side: CGFloat) -> CGImage? {
        let n = Int(ceil(side * scale))
        guard let g = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                                space: DogArtwork.Printer.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        g.translateBy(x: 0, y: CGFloat(n))
        g.scaleBy(x: CGFloat(n) / 1000, y: -CGFloat(n) / 1000)
        DogArtwork.paint(g, theme: theme, eyeAmount: 0)
        return g.makeImage()
    }
}
private extension CGRect {
    var centerPoint: CGPoint { .init(x: midX, y: midY) }
}

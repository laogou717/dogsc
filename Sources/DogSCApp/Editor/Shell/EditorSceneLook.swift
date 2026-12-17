import Foundation
import RecorderCore

/// The grid offers starting compositions, not snapshots of another take.
/// Only the composed values and a stable identifier travel with the segment.
enum EditorSceneLook: UInt8, CaseIterable, Identifiable, Sendable {
    case native = 1, presentation, vertical, square, cinema, walkthrough

    var id: UUID { UUID(uuid: (0x44, 0x6f, 0x67, 0x53, 0x43, 0x51, 0x49, 0x43, 0x8c, 0x4b, 0x4c, 0x4f, 0x4f, 0x4b, 0, rawValue)) }

    static func find(_ id: UUID?) -> Self? {
        guard let id else { return nil }
        return allCases.first { $0.id == id }
    }

    var title: String {
        switch self {
        case .native: appLocalized("原生")
        case .presentation: appLocalized("演示")
        case .vertical: appLocalized("竖屏")
        case .square: appLocalized("方寸")
        case .cinema: appLocalized("黑白")
        case .walkthrough: appLocalized("讲解")
        }
    }

    var ratio: CanvasAspectRatio {
        switch self {
        case .native, .presentation: .landscape
        case .vertical: .portrait
        case .square: .square
        case .cinema: .cinema
        case .walkthrough: .standard
        }
    }

    var includesInset: Bool { self == .presentation || self == .square }

    private var treatment: (background: BackgroundPatternPreset, detail: Double, margin: Double, radius: Double) {
        switch self {
        case .native: (.obsidianGrid, 0, 0, 0)
        case .presentation: (.architecturalDots, 0.54, 104, 21)
        case .vertical: (.midnightDots, 0.48, 65, 32)
        case .square: (.engineeringWhiteGrid, 0.44, 103, 25)
        case .cinema: (.obsidianGrid, 0, 76, 0)
        case .walkthrough: (.isometricMesh, 0.32, 130, 18)
        }
    }

    func applying(to baseline: RecorderProject, cameraOnly: Bool) -> RecorderProject {
        let style = treatment
        var result = baseline
        var canvas = baseline.canvas
        canvas.aspectRatio = ratio
        canvas.backgroundSource = .pattern(style.background)
        canvas.patternScale = 1
        canvas.patternOpacity = style.detail
        canvas.backgroundBlur = 0
        canvas.padding = style.margin
        canvas.contentPosition = .init(x: 0.5, y: 0.5)
        canvas.contentScale = 1
        canvas.screenFrame = .none
        canvas.cornerRadius = style.radius
        canvas.borderWidth = 0
        canvas.insetOpacity = 0
        canvas.shadowStrength = style.radius > 0 ? 0.26 : 0
        canvas.pictureColor = PictureColor(look: self == .cinema ? .monochrome : .natural)
        result.canvas = canvas
        // In a camera-only take the camera IS the footage. Its arrangement,
        // mirror and subject framing must never turn into a hidden inset.
        if !cameraOnly {
            result.camera.isHidden = !includesInset
            result.camera.isFullscreen = false
            if includesInset {
                result.camera.shape = .circle
                result.camera.size = self == .square ? 0.24 : 0.19
                result.camera.position = .init(x: 0.88, y: 0.86)
                result.camera.borderWidth = 3
                result.camera.shadowStrength = 0.18
            }
        }
        return result
    }

    func preset(for project: RecorderProject, cameraOnly: Bool) -> EditorStylePreset {
        let appearance = applying(to: project, cameraOnly: cameraOnly)
        return EditorStylePreset(id: id, name: title, project: appearance)
    }
}

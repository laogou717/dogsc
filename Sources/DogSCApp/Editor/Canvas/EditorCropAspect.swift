import Foundation
import RecorderCore
import SwiftUI

/// Aspect constraint for the crop draft. It is tool state, not document
/// state: the committed crop is still a plain `NormalizedCrop`, so a locked
/// ratio never leaks into the project or undo history.
enum EditorCropAspect: Hashable, Sendable {
    case free
    case original
    case fixed(Double, title: String)

    static let widescreen = Self.fixed(16 / 9, title: "16:9")
    static let vertical = Self.fixed(9 / 16, title: "9:16")
    static let square = Self.fixed(1, title: "1:1")
    static let classic = Self.fixed(4 / 3, title: "4:3")
    static let presets: [Self] = [.free, .original, .widescreen, .vertical, .square, .classic]

    @MainActor
    static func initial(for canvas: CanvasStyle) -> Self {
        // A source or a previous selection can be exactly 16:9 even when
        // the user explicitly chose adaptive framing.
        guard let ratio = canvas.resolvedFixedAspectRatio else { return .free }
        for case let .fixed(value, title) in presets where value == ratio {
            return .fixed(value, title: title)
        }
        return .fixed(ratio, title: EditorCanvasRatioSelector.title(for: canvas))
    }

    var title: String {
        switch self {
        case .free: "自由"
        case .original: "原始"
        case let .fixed(_, title): title
        }
    }

    var help: String {
        switch self {
        case .free: "自由裁切"
        case .original: "原始比例"
        default: title
        }
    }

    /// Width ÷ height in pixels, or nil when free.
    func pixelRatio(source: CGSize) -> Double? {
        switch self {
        case .free: nil
        case .original: Double(max(source.width, 1) / max(source.height, 1))
        case let .fixed(ratio, _): ratio
        }
    }

    /// The ratio in normalized crop space (width ÷ height of a
    /// `NormalizedCrop` whose pixels have `pixelRatio`).
    func normalizedRatio(source: CGSize) -> Double? {
        pixelRatio(source: source).map {
            $0 * Double(max(source.height, 1)) / Double(max(source.width, 1))
        }
    }
}

/// Tool state belongs to this document. Opening the inspector midway through a
/// gesture must not rematch its ratio or disturb a different document.
@MainActor @Observable
final class EditorCropSession {
    private(set) var sourceID: UUID?
    private(set) var segmentID: UUID?
    private(set) var segmentNumber = 1
    private(set) var occurrences = 1
    private(set) var isSegmentOnly = false
    private(set) var start: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var sourceSize: CGSize = .zero
    private var initialRatio: Double = 1
    private var automaticallyFollows = false

    var aspect: EditorCropAspect = .free
    private(set) var aspectChoices = EditorCropAspect.presets
    var showsGrid = true
    var isPreviewing = false
    var followsCrop = false

    // A pointer stroke only changes geometry over the raw source. Replacing
    // the imported source or the segment array on each sample would also
    // wake the document inspector, preview and scene caches.
    struct Stroke {
        let interactionID: UUID
        let origin: NormalizedCrop
        var box: NormalizedCrop
        var cancelled = false
    }
    private(set) var stroke: Stroke?
    var liveCrop: NormalizedCrop? { stroke?.box }

    func startStroke(in store: EditorStore) {
        guard stroke == nil, store.cropPresentation.isActive, let id = store.interaction?.id else { return }
        let origin = crop(in: store).clamped()
        stroke = .init(interactionID: id, origin: origin, box: origin)
    }

    func finishStroke(in store: EditorStore? = nil) {
        guard let stroke else { return }
        self.stroke = nil
        guard let store, store.interaction?.id == stroke.interactionID, !stroke.cancelled,
              stroke.box != stroke.origin else { return }
        update(stroke.box, in: store)
    }

    @discardableResult
    func cancelStroke(in store: EditorStore) -> Bool {
        guard var stroke, stroke.interactionID == store.interaction?.id else { return false }
        guard !stroke.cancelled else { return true }
        stroke.cancelled = true
        stroke.box = stroke.origin
        self.stroke = stroke
        return true
    }

    var offersChoice: Bool { segmentID != nil && occurrences > 1 }
    var canFollow: Bool { !offersChoice || !isSegmentOnly }

    func begin(target: ResolvedRecordingSegment, segments: [ResolvedRecordingSegment],
               in store: EditorStore, sourceSize: CGSize, primarySize: CGSize) {
        store.beginInteraction(tool: .crop, selection: .crop, commandScope: .project)
        let project = store.project
        self.sourceSize = sourceSize
        stroke = nil
        sourceID = target.media == nil ? target.sourceID : nil
        segmentID = target.id
        segmentNumber = (segments.firstIndex(where: { $0.id == target.id }) ?? 0) + 1
        start = target.outputStart
        duration = target.outputDuration
        occurrences = target.media == nil ? project.segmentCount(forSourceID: target.sourceID) : 1
        isSegmentOnly = target.media != nil || target.crop != nil
        let initialCrop = crop(in: store).clamped()
        aspect = .initial(for: project.canvas)
        aspectChoices = EditorCropAspect.presets
        if !aspectChoices.contains(aspect) { aspectChoices.append(aspect) }
        showsGrid = true
        isPreviewing = false
        initialRatio = EditorWorkspaceGeometry.aspectRatio(canvas: project.canvas, sourceSize: primarySize)
        automaticallyFollows = project.canvas.aspectRatio == .adaptive && sourceID == RecordingSource.primaryID
        let sourceRatio = sourceSize.width / max(sourceSize.height, 1) * initialCrop.width / initialCrop.height
        followsCrop = (automaticallyFollows && !isSegmentOnly)
            || (occurrences == segments.count && target.crop == nil && abs(initialRatio - sourceRatio) < 0.003)
        if let ratio = aspect.normalizedRatio(source: sourceSize) {
            let box = EditorCropGeometry.initialSelection(initialCrop, ratio: ratio, source: sourceSize)
            if box != initialCrop { update(box, in: store) }
        }
    }

    func choose(_ option: EditorCropAspect, draft: Binding<NormalizedCrop>) {
        guard option != aspect else { return }
        aspect = option
        guard let ratio = option.normalizedRatio(source: sourceSize) else { return }
        withAnimation(SpringMotion.standard) {
            draft.wrappedValue = EditorCropGeometry.fitted(ratio: ratio, around: draft.wrappedValue.clamped())
        }
    }

    func togglePreview() {
        withAnimation(SpringMotion.fade) { isPreviewing.toggle() }
    }

    func nudge(_ key: UInt16, large: Bool, in store: EditorStore) {
        guard store.cropPresentation.isActive else { return }
        let dx = (large ? 10.0 : 1.0) / max(1, sourceSize.width)
        let dy = (large ? 10.0 : 1.0) / max(1, sourceSize.height)
        var box = crop(in: store)
        switch key {
        case 123: box.x = max(0, box.x - dx)
        case 124: box.x = min(1 - box.width, box.x + dx)
        case 125: box.y = min(1 - box.height, box.y + dy)
        case 126: box.y = max(0, box.y - dy)
        default: return
        }
        guard box != crop(in: store) else { return }
        update(box, in: store)
    }

    /// Add the canvas decision only at confirmation, to the same draft and
    /// undo item as the crop. A free canvas already follows the main source.
    func finishFraming(in store: EditorStore) {
        finishStroke(in: store)
        guard store.cropPresentation.isActive, canFollow else { return }
        let box = crop(in: store).clamped()
        let natural = automaticallyFollows && !isSegmentOnly
        guard followsCrop != natural else { return }
        let width = followsCrop ? box.width * sourceSize.width : initialRatio
        let height = followsCrop ? box.height * sourceSize.height : 1
        let ratio = width / max(height, 0.001)
        guard ratio.isFinite, ratio > 0 else { return }
        let previous = store.project.canvas
        let proposed = store.previewProject.canvas
        let base = natural
            ? EditorWorkspaceGeometry.aspectRatio(canvas: proposed, sourceSize: sourceSize)
            : previous.resolvedFixedAspectRatio ?? initialRatio
        guard abs(base - ratio) > 0.000001 else { return }
        store.updateInteraction { project in
            let fixed = CanvasAspectRatio.allCases.first { option in
                guard option != .custom, option != .adaptive else { return false }
                var probe = proposed
                probe.aspectRatio = option
                return abs((probe.resolvedFixedAspectRatio ?? 0) - ratio) < 0.000001
            }
            project.canvas.aspectRatio = fixed ?? .custom
            if fixed == nil {
                project.canvas.customAspectRatio = CanvasCustomAspectRatio(width: width, height: height)
            }
        }
    }


    /// The rectangle the session is editing, read from whichever owner the
    /// current scope names.
    func crop(in store: EditorStore) -> NormalizedCrop {
        if isSegmentOnly, let segmentID,
           let segment = store.previewProject.timeline.recordingSegment(id: segmentID) {
            return store.previewProject.resolvedCrop(for: segment)
        }
        return sourceCrop(in: store.previewProject)
    }

    /// The original screen's crop lives on the canvas, even for an older
    /// package created before recording sources had their own manifest.
    private func sourceCrop(in project: RecorderProject) -> NormalizedCrop {
        if sourceID == RecordingSource.primaryID { return project.canvas.crop }
        return sourceID.flatMap { project.source($0)?.crop } ?? .full
    }

    func update(_ crop: NormalizedCrop, in store: EditorStore) {
        if let stroke {
            guard !stroke.cancelled, stroke.interactionID == store.interaction?.id else { return }
            let box = crop.clamped()
            if stroke.box != box { self.stroke?.box = box }
            return
        }
        store.updateInteraction { project in
            if isSegmentOnly, let segmentID {
                project.setSegmentCrop(crop, forSegmentID: segmentID)
            } else if let sourceID {
                // One crop per recording: every occurrence of the source,
                // styled or not, follows the same rectangle.
                project.setCrop(crop, for: sourceID)
            }
        }
    }

    /// Changing the scope moves where the rectangle is written, not the
    /// rectangle itself: narrowing hands the recording back the crop it had
    /// when the session opened, widening drops the clip's own rectangle.
    func setSegmentOnly(_ value: Bool, in store: EditorStore) {
        guard offersChoice, let segmentID, isSegmentOnly != value else { return }
        finishStroke(in: store)
        let draft = crop(in: store)
        let committed = sourceCrop(in: store.project)
        isSegmentOnly = value
        store.updateInteraction { project in
            if value {
                project.setSegmentCrop(draft, forSegmentID: segmentID)
                if let sourceID { project.setCrop(committed, for: sourceID) }
            } else {
                project.setSegmentCrop(nil, forSegmentID: segmentID)
                if let sourceID { project.setCrop(draft, for: sourceID) }
            }
        }
    }
}

/// Pure crop geometry in normalized source space (origin top-left).
enum EditorCropGeometry {
    /// Anchor a fresh rectangle at the press, in any direction. Measure both
    /// ends in source space so the monitor's scale never changes the crop.
    static func drawn(from start: CGPoint, to end: CGPoint, in bounds: CGSize,
                      source: CGSize, ratio: Double?) -> NormalizedCrop {
        func unit(_ n: CGFloat, _ limit: CGFloat) -> Double { min(max(n / max(1, limit), 0), 1) }
        let x = unit(start.x, bounds.width), y = unit(start.y, bounds.height)
        let dx = unit(end.x, bounds.width) - x, dy = unit(end.y, bounds.height) - y
        var width = max(minimumFraction(for: source.width), abs(dx))
        var height = max(minimumFraction(for: source.height), abs(dy))
        if let ratio, ratio.isFinite, ratio > 0 {
            let room = min(dx < 0 ? x : 1 - x, (dy < 0 ? y : 1 - y) * ratio)
            // At a source edge shift the minimum box inward instead of
            // allowing one side of a constrained rectangle to collapse.
            let minimum = max(minimumFraction(for: source.width), minimumFraction(for: source.height) * ratio)
            width = min(1, ratio, max(minimum, min(max(width, height * ratio), room)))
            height = width / ratio
        }
        let crop = NormalizedCrop(
            x: min(max(dx < 0 ? x - width : x, 0), 1 - width),
            y: min(max(dy < 0 ? y - height : y, 0), 1 - height),
            width: width, height: height)
        return ratio == nil ? aligned(crop, source: source) : crop.clamped()
    }

    /// Fit the lock before the first drag. Preserve an existing crop exactly
    /// when it matches, otherwise keep its center and trim only the excess.
    static func initialSelection(_ crop: NormalizedCrop, ratio: Double, source: CGSize) -> NormalizedCrop {
        guard abs(crop.width - crop.height * ratio) > 1e-10 else { return crop }
        let width = min(crop.width, crop.height * ratio)
        let minimum = max(minimumFraction(for: source.width), minimumFraction(for: source.height) * ratio)
        return fitted(ratio: ratio, around: crop, width: max(width, minimum))
    }

    static func fitted(ratio: Double, around crop: NormalizedCrop, width requested: Double = 1) -> NormalizedCrop {
        let ratio = max(ratio, 0.001)
        let width = min(requested, 1, ratio)
        let height = width / ratio
        let centerX = crop.x + crop.width / 2
        let centerY = crop.y + crop.height / 2
        return NormalizedCrop(
            x: min(max(centerX - width / 2, 0), 1 - width),
            y: min(max(centerY - height / 2, 0), 1 - height),
            width: width,
            height: height
        )
    }

    static func resized(
        _ origin: NormalizedCrop,
        handle: CropHandle,
        dx: Double,
        dy: Double,
        ratio: Double?,
        source: CGSize,
        shift: Bool = false
    ) -> NormalizedCrop {
        let minimumWidth = minimumFraction(for: source.width)
        let minimumHeight = minimumFraction(for: source.height)
        let movesLeft = [.topLeft, .left, .bottomLeft].contains(handle)
        let movesRight = [.topRight, .right, .bottomRight].contains(handle)
        let movesTop = [.topLeft, .top, .topRight].contains(handle)
        let movesBottom = [.bottomLeft, .bottom, .bottomRight].contains(handle)
        let corner = (movesLeft || movesRight) && (movesTop || movesBottom)
        if let lock = ratio ?? (shift && corner ? origin.width / max(origin.height, 0.0001) : nil) {
            return lockedResize(origin, handle: handle, dx: dx, dy: dy, ratio: max(lock, 0.001),
                                minimumWidth: minimumWidth, minimumHeight: minimumHeight)
        }

        // Snap just the moving edge. An earlier ratio crop can have
        // subpixel margins that must survive a trim on the other axis.
        func snap(_ value: Double, _ pixels: CGFloat) -> Double {
            let count = max(1, pixels.rounded())
            return (value * count).rounded() / count
        }
        var box = origin
        let right = origin.x + origin.width
        let bottom = origin.y + origin.height
        if movesLeft {
            box.x = min(max(snap(origin.x + dx, source.width), 0), right - minimumWidth)
            box.width = right - box.x
        } else if movesRight {
            box.width = max(min(snap(right + dx, source.width), 1) - origin.x, minimumWidth)
        }
        if movesTop {
            box.y = min(max(snap(origin.y + dy, source.height), 0), bottom - minimumHeight)
            box.height = bottom - box.y
        } else if movesBottom {
            box.height = max(min(snap(bottom + dy, source.height), 1) - origin.y, minimumHeight)
        }
        return box.clamped()
    }

    /// Corners keep the opposite corner fixed and follow whichever axis the
    /// pointer moved further along; edges keep the opposite edge fixed and
    /// grow the other axis about its centre.
    private static func lockedResize(
        _ origin: NormalizedCrop,
        handle: CropHandle,
        dx: Double,
        dy: Double,
        ratio: Double,
        minimumWidth: Double,
        minimumHeight: Double
    ) -> NormalizedCrop {
        let left = origin.x
        let top = origin.y
        let right = origin.x + origin.width
        let bottom = origin.y + origin.height
        let minWidth = max(minimumWidth, minimumHeight * ratio)

        switch handle {
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let growsRight = handle == .topRight || handle == .bottomRight
            let growsDown = handle == .bottomLeft || handle == .bottomRight
            let byWidth = origin.width + (growsRight ? dx : -dx)
            let byHeight = (origin.height + (growsDown ? dy : -dy)) * ratio
            var width = abs(byWidth - origin.width) >= abs(byHeight - origin.width) ? byWidth : byHeight
            let maxWidth = min(growsRight ? 1 - left : right, (growsDown ? 1 - top : bottom) * ratio)
            width = min(max(width, min(minWidth, maxWidth)), maxWidth)
            let height = width / ratio
            return NormalizedCrop(
                x: growsRight ? left : right - width,
                y: growsDown ? top : bottom - height,
                width: width,
                height: height
            )
        case .left, .right:
            let proposed = origin.width + (handle == .right ? dx : -dx)
            let maxWidth = min(handle == .right ? 1 - left : right, ratio)
            let width = min(max(proposed, min(minWidth, maxWidth)), maxWidth)
            let height = width / ratio
            let centerY = origin.y + origin.height / 2
            return NormalizedCrop(
                x: handle == .right ? left : right - width,
                y: min(max(centerY - height / 2, 0), 1 - height),
                width: width,
                height: height
            )
        case .top, .bottom:
            let proposed = origin.height + (handle == .bottom ? dy : -dy)
            let maxHeight = min(handle == .bottom ? 1 - top : bottom, 1 / ratio)
            let minHeight = minWidth / ratio
            let height = min(max(proposed, min(minHeight, maxHeight)), maxHeight)
            let width = height * ratio
            let centerX = origin.x + origin.width / 2
            return NormalizedCrop(
                x: min(max(centerX - width / 2, 0), 1 - width),
                y: handle == .bottom ? top : bottom - height,
                width: width,
                height: height
            )
        }
    }

    /// Keep the sum of the two displayed margins and the selected pixels
    /// equal to the original dimension, including non-integral drag endpoints.
    static func pixelSize(_ crop: NormalizedCrop, source: CGSize) -> CGSize {
        let box = crop.clamped()
        func extent(_ raw: CGFloat, _ leading: Double, _ trailing: Double) -> CGFloat {
            let size = max(raw.rounded(), 1)
            return max(1, size - (leading * size).rounded() - (trailing * size).rounded())
        }
        return CGSize(width: extent(source.width, box.left, box.right),
                      height: extent(source.height, box.top, box.bottom))
    }

    static func pixelSizeText(_ crop: NormalizedCrop, source: CGSize) -> String {
        let size = pixelSize(crop, source: source)
        return "\(Int(size.width)) × \(Int(size.height))"
    }

    static func minimumFraction(for pixels: CGFloat) -> Double {
        let dimension = max(pixels.rounded(), 1)
        return min(0.5, max(24, ceil(0.02 * dimension)) / dimension)
    }

    static func aligned(_ crop: NormalizedCrop, source: CGSize) -> NormalizedCrop {
        let box = crop.clamped()
        let width = max(1, source.width.rounded()), height = max(1, source.height.rounded())
        let size = pixelSize(box, source: source)
        return NormalizedCrop(x: (box.x * width).rounded() / width,
                              y: (box.y * height).rounded() / height,
                              width: size.width / width, height: size.height / height).clamped()
    }
}

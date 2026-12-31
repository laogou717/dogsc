import AppKit
import ImageIO
import RecorderCore

extension StickerClip {
    /// The compositor sizes an image from width alone. Preserve the visible
    /// height when widening a mark, unless the edit also specifies a width.
    mutating func setDrawing(_ next: StickerDesign, explicitWidth: Bool = false) throws {
        let checked = try next.checked()
        if !explicitWidth, let previous = design, previous.stretch > 0, previous.stretch != checked.stretch {
            width = min(1.5, max(0.02, width * checked.stretch / previous.stretch))
        }
        design = checked
        relativePath = checked.artworkPath(width: width)
    }

    var annotationTitle: String? {
        if let kind = design?.inkKind, let motion = design?.motion {
            let title = kind == .bubble ? design?.text : nil
            return (title ?? appLocalized(kind.name)) + " · " + appLocalized(motion.style.name)
        }
        guard let design, let symbol = StickerSymbol(rawValue: design.symbol) else { return nil }
        if let text = design.text, !text.isEmpty {
            if symbol.info.collection == .number { return appLocalized("步骤编号") + " " + text }
            return text
        }
        return appLocalized(symbol.info.name)
    }
}

extension StickerDesign {
    func checked() throws -> Self {
        if let motion {
            guard let kind = inkKind, motion.isValid, stretch == 1,
                  !mirrored || [.marker, .underline].contains(kind) else { throw StickerDrawing.Issue.invalid }
            guard kind.hasText else {
                guard text == nil else { throw StickerDrawing.Issue.text }
                return self
            }
            var copy = self
            let cleaned = (text ?? "").components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= 24, cleaned.utf8.count <= 256 else {
                throw StickerDrawing.Issue.text
            }
            if kind == .steps {
                let values = cleaned.split(whereSeparator: { $0.isWhitespace })
                guard (1...3).contains(values.count), values.allSatisfy({
                    $0.count <= 3 && $0.utf8.allSatisfy { (48...57).contains($0) }
                }) else { throw StickerDrawing.Issue.steps }
                copy.text = values.joined(separator: " ")
            } else { copy.text = cleaned }
            return copy
        }
        guard let item = StickerSymbol(rawValue: symbol), stretch.isFinite,
              (0.4...3).contains(stretch), item.canStretch || stretch == 1,
              item.canMirror || !mirrored else { throw StickerDrawing.Issue.invalid }
        var copy = self
        if item.design.text != nil {
            let clean = (text ?? "").components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf8.count <= 256, clean.count <= 24,
                  item.info.collection != .number ||
                    (clean.count <= 3 && clean.utf8.allSatisfy { (48...57).contains($0) })
            else { throw StickerDrawing.Issue.text }
            copy.text = clean
        } else if text != nil { throw StickerDrawing.Issue.text }
        return copy
    }

    var artworkPath: String { artworkPath(width: inkKind?.defaultWidth ?? 1) }

    func artworkPath(width: Double) -> String {
        if let m = motion {
            // Delay, duration and the approach path don't change the still.
            let geometry = [width, m.height, m.stroke, m.radius, m.bend, m.head].map { String($0) }.joined(separator: "|")
            let key = "ink1|\(symbol)|\(m.style.rawValue)|\(ink.hexString)|\(mirrored)|\(geometry)|\(text ?? "")"
            return "assets/mark-" + EditorStickerLibrary.digest(Data(key.utf8)) + ".png"
        }
        let key = "1|\(symbol)|\(ink.hexString)|\(mirrored)|\(stretch)|\(text ?? "")"
        return "assets/mark-" + EditorStickerLibrary.digest(Data(key.utf8)) + ".png"
    }
}

/// All sticker placements use the same transaction. Validate the edit and
/// track locks before publishing a file. Never rewrite a sibling's artwork.
@MainActor
private enum StickerAsset {
    case drawing(StickerDesign, width: Double)
    case motif(String)
    case imported(String, URL)

    var path: String {
        switch self {
        case let .drawing(design, width): design.artworkPath(width: width)
        case let .motif(key): "assets/motif-\(key).png"
        case let .imported(key, _): "assets/sticker-\(key).png"
        }
    }

    func write(to package: URL) throws {
        let url = try ProjectStore.destinationForArtwork(path, in: package)
        if FileManager.default.fileExists(atPath: url.path),
           url.resolvingSymlinksInPath().path == url.path,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetStatus(source) == .statusComplete { return }
        let data: Data
        switch self {
        case let .drawing(design, width):
            if design.inkKind != nil {
                guard let poster = InkRenderer.thumbnail(design, width: width, pixels: 960) else {
                    throw StickerDrawing.Issue.drawing
                }
                data = try EditorStickerLibrary.png(poster)
                break
            }
            let symbol = StickerSymbol(rawValue: design.symbol)
            let size = (symbol?.canStretch == true || design.text != nil) ? 1600 : 960
            data = try EditorStickerLibrary.png(StickerDrawing.render(design, pixels: size))
        case let .motif(key):
            guard FolderMotif.byID[key] != nil,
                  let image = FolderArtwork.subject(key).cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { throw StickerDrawing.Issue.invalid }
            data = try EditorStickerLibrary.png(image)
        case let .imported(key, file):
            data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard EditorStickerLibrary.digest(data) == key else { throw StickerDrawing.Issue.invalid }
        }
        try data.write(to: url, options: .atomic)
    }
}

extension EditorStore {
    @discardableResult
    func addShelfSticker(_ id: String, at time: Double, duration: Double,
                         position: NormalizedPoint? = nil, layer: Int? = nil, end: Double? = nil,
                         width: Double? = nil, opacity: Double = 1, ink: HexColor? = nil, text: String? = nil,
                         package: URL? = ProjectFiles.package) throws -> StickerClip {
        let library = stickerShelf.library
        guard let package, let item = library.item(id), time.isFinite, duration.isFinite, duration > 0
        else { throw StickerDrawing.Issue.invalid }
        let start = end == nil ? min(max(0, time), max(0, duration - 0.25)) : time
        let stop = end ?? min(start + 3, duration)
        guard start >= 0, stop.isFinite, stop > start, stop <= duration else { throw StickerDrawing.Issue.invalid }
        let timing = OverlayTiming(startTime: start, duration: stop - start)
        if let layer, trackLocks.tracks.contains(.layer(layer)) {
            throw LockedTimelineEdit(track: .layer(layer))
        }
        let asset: StickerAsset
        var design: StickerDesign?
        let span = width ?? item.width
        switch item.source {
        case .symbol, .ink:
            guard var original = item.drawingDesign else { throw StickerDrawing.Issue.invalid }
            if let kind = original.inkKind {
                original.motion?.duration = min(kind.defaultDuration, (stop - start) * 0.8)
            }
            if let ink { original.ink = ink }
            if let text { original.text = text }
            let checked = try original.checked()
            asset = .drawing(checked, width: span)
            design = checked
        case let .motif(key): asset = .motif(key)
        case let .imported(key): asset = .imported(key, try library.file(key))
        }
        guard design != nil || (ink == nil && text == nil) else { throw StickerDrawing.Issue.invalid }
        var timeline = project.timeline
        var clip = StickerClip(
            timing: timing, relativePath: asset.path,
            position: position ?? Self.stickerPosition(in: timeline, at: start),
            width: span, rotationDegrees: design?.inkKind?.initialRotation ?? 0, opacity: opacity,
            cornerRadius: 0, shadowOpacity: 0, shadowOffsetY: 0, animation: .none,
            enterDuration: min(0.22, timing.duration / 4), exitDuration: min(0.16, timing.duration / 4),
            backdropBlur: 0, layerIndex: timeline.visualLayer(for: timing, preferring: layer)
        )
        clip.design = design
        timeline.stickerClips.append(clip)
        if design == nil, !timeline.mediaAssets.contains(where: { $0.path == clip.relativePath }) {
            timeline.mediaAssets.append(MediaAsset(path: clip.relativePath, kind: .image, name: item.title))
        }
        try publishSticker(asset, timeline: timeline, package: package, action: "添加贴图")
        selection = .sticker(clip.id)
        return clip
    }

    func editStickerDesign(id: UUID, package: URL? = ProjectFiles.package,
                           change: (inout StickerDesign) -> Void) throws {
        var timeline = project.timeline
        guard let package, let index = timeline.stickerClips.firstIndex(where: { $0.id == id }),
              var design = timeline.stickerClips[index].design else { throw StickerDrawing.Issue.invalid }
        change(&design)
        try timeline.stickerClips[index].setDrawing(design)
        guard let final = timeline.stickerClips[index].design,
              final != project.timeline.stickerClips[index].design else { return }
        try publishSticker(.drawing(final, width: timeline.stickerClips[index].width),
                           timeline: timeline, package: package, action: "修改标注")
    }

    /// A batch of agent patches may also re-time or split other layers. Publish
    /// only the final distinct drawings, after validating the entire command.
    func publishTimelineEdit(_ timeline: ProjectTimeline, package: URL?, action: String) throws {
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else { return }
        // Cross-project paste keeps the design but assigns a local overlay
        // filename. Only an existing reference to the actual destination path
        // means the drawing can be reused without publishing its PNG.
        let knownPaths = Set(project.timeline.stickerClips.map(\.relativePath))
        let changed = timeline.stickerClips.filter { $0.design != nil && !knownPaths.contains($0.relativePath) }
        try apply(command, actionName: action, registersUndo: true) {
            var written = Set<String>()
            for clip in changed where written.insert(clip.relativePath).inserted {
                guard let package, let design = clip.design else { throw StickerDrawing.Issue.invalid }
                try StickerAsset.drawing(design.checked(), width: clip.width).write(to: package)
            }
        }
    }

    /// A live gesture only changes geometry. Materialize a new backwards-
    /// compatible poster once, with the same command and undo boundary.
    func publishInkChangesIfNeeded(_ command: ProjectCommand, actionName: String) throws -> Bool {
        guard case let .replaceTimeline(before, after) = command,
              after.stickerClips.contains(where: { $0.design?.inkKind != nil }) else { return false }
        var timeline = after
        let originals = Dictionary(before.stickerClips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for (i, clip) in after.stickerClips.enumerated() {
            guard let design = clip.design, design.inkKind != nil, let old = originals[clip.id],
                  old.design != design || old.width != clip.width else { continue }
            try timeline.stickerClips[i].setDrawing(design, explicitWidth: true)
            changed = true
        }
        guard changed else { return false }
        try publishTimelineEdit(timeline, package: ProjectFiles.package, action: actionName)
        return true
    }

    private func publishSticker(_ asset: StickerAsset, timeline: ProjectTimeline,
                                package: URL, action: String) throws {
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else { return }
        try apply(command, actionName: appLocalized(action), registersUndo: true) {
            try asset.write(to: package)
        }
    }
}

extension EditorView {
    func placeShelfSticker(_ id: String, at point: NormalizedPoint? = nil) {
        guard !isCropping else { return }
        guard mediaSession.outputDuration > 0 else {
            hostActions.reportError(appLocalized("请先在主轨道添加画面，再添加贴图。"))
            return
        }
        do {
            let clip = try editorStore.addShelfSticker(id, at: overlayInsertionTime,
                                                        duration: mediaSession.outputDuration, position: point)
            EditorAssetMonitor.shared.returnToProgramme()
            playbackController.pause(revealingPlayhead: false)
            performShelfCommand(.inspect(.sticker(clip.id), at: clip.timing.startTime))
        } catch { hostActions.reportError(appErrorDescription(error)) }
    }
}

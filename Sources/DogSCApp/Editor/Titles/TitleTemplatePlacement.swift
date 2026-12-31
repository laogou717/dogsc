import AppKit
import RecorderCore

struct TitleTemplatePlacement {
    let selection: EditorSelection
    let items: Set<EditorSelection>
    let start: Double
    let previewTime: Double
}

extension TitleTemplateAssets {
    /// Restore vertical order across graphic and title rows. A requested
    /// layer can be reused only when every overlapping member still fits.
    @MainActor
    func insertOverlays(into timeline: inout ProjectTimeline, at time: Double,
                        layer: Int?, locks: [TimelineTrackLock]) -> [EditorSelection] {
        let clips = parts.filter { !$0.primary }.map(\.clip)
        var selected = [EditorSelection]()
        var all: [(Int, Int, UUID)] = stickers.map { ($0.layerIndex, 0, $0.id) }
        all += clips.map { ($0.layerIndex, 1, $0.id) }
        let ordered = all.sorted { ($0.0, $0.1, $0.2.uuidString) < ($1.0, $1.1, $1.2.uuidString) }
        let first = ordered.first?.0 ?? 0
        var lastLayer: Int?
        func shifted(_ timing: OverlayTiming) -> OverlayTiming {
            .init(startTime: timing.startTime + time, duration: timing.duration)
        }
        for (original, kind, sourceID) in ordered {
            let preferred = layer.map { $0 + original - first }
            func level(_ timing: OverlayTiming) -> Int {
                let index = timeline.visualLayer(for: timing, preferring: preferred)
                // A lower layer can be bumped up by a collision in the destination.
                // In that case later items cannot pass underneath it.
                let n = max(lastLayer ?? index, index)
                let safe = timeline.visualLayer(for: timing, preferring: n)
                lastLayer = safe
                return safe
            }
            if kind == 0, var s = stickers.first(where: { $0.id == sourceID }) {
                s.id = UUID()
                s.timing = shifted(s.timing)
                s.layerIndex = level(s.timing)
                timeline.stickerClips.append(s)
                selected.append(.sticker(s.id))
            } else if var c = clips.first(where: { $0.id == sourceID }) {
                c.id = UUID()
                c.timing = shifted(c.timing)
                c.layerIndex = level(c.timing)
                timeline.animationClips.append(c)
                selected.append(.animation(c.id))
            }
        }
        for var audio in sounds.sorted(by: { $0.lane < $1.lane }) {
            audio.id = UUID()
            audio.timing = shifted(audio.timing)
            audio.lane = AudioDropPlacement.lane(for: audio.timing, preferred: nil,
                clips: timeline.audioClips, locks: locks)
            timeline.audioClips.append(audio)
            selected.append(.audioClip(audio.id))
        }
        return selected
    }
}

extension EditorStore {
    @discardableResult
    func addTitleTemplate(_ draft: TitleTemplate, at time: TimeInterval, onMain: Bool? = nil,
                          layer: Int? = nil, sourceDurations: [UUID: TimeInterval],
                          session: EditorMediaSession? = nil) async throws -> TitleTemplatePlacement {
        guard let package = ProjectFiles.package, time.isFinite, layer.map({ (-10000...10000).contains($0) }) != false
        else { throw TitleIssue.changed }
        let revision = projectRevision
        func checkTarget() throws {
            try Task.checkCancellation()
            guard ProjectFiles.package == package, projectRevision == revision, interaction == nil,
                  !cropPresentation.isActive else { throw TitleIssue.changed }
        }
        try checkTarget()
        let template = try draft.placedOnMain(onMain)
        let map = try TimelineMap(sourceSequence: project.timeline.sourceSequence, sourceDurations: sourceDurations)
        guard template.primary != nil || template.duration <= map.outputDuration + 0.000_001 else {
            throw TitleIssue.noSpace
        }
        let start = template.primary != nil ? RecordingProjectImport.insertionTime(time, map: map)
            : min(max(time, 0), max(0, map.outputDuration - template.duration))
        var photos = [UUID: String]()
        if let session, map.outputDuration > 0 {
            for part in template.motions where part.needsPhoto {
                let when = start + (template.primary == nil ? part.clip.timing.startTime : 0)
                if let still = await session.thumbnail(atOutputTime: min(when, max(0, map.outputDuration - 1/30)),
                    maximumSize: CGSize(width: 1920, height: 1080)) {
                    photos[part.clip.id] = await Task.detached { TitleSceneAssets.jpeg(still) }.value
                }
                try checkTarget()
            }
        }
        let assets = try await Task.detached(priority: .userInitiated) { [photos] in
            try TitleTemplateAssets(template, photos: photos)
        }.value
        try checkTarget()
        var standIn: URL?
        defer { if let standIn { try? FileManager.default.removeItem(at: standIn) } }
        var timeline = project.timeline
        var placed = [EditorSelection]()
        if let main = assets.parts.first(where: \.primary) {
            let c = main.clip
            let length = c.timing.duration * c.playbackRate
            let file = try await StillVideoMaker.makeSolid(color: CGColor(gray: 0, alpha: 1),
                into: package.appendingPathComponent("Inserted", isDirectory: true), duration: c.timeOffset + length + 0.1)
            standIn = file
            try checkTarget()
            var media = InsertedMedia(path: ProjectFiles.portable(file.path), fileDuration: c.timeOffset + length,
                name: template.name, usesFrameStyle: false, motionPath: c.sourcePath,
                properties: c.properties, soundPath: c.soundtrack?.path)
            media.cameraSlot = c.cameraSlot
            media.titleSceneID = c.titleSceneID
            media.elementEdits = c.elementEdits
            media.transferSound = c.soundtrack
            media.transferSound?.isMuted = nil
            let id = UUID()
            var style = SegmentSceneStyle(project: project)
            style.canvas.contentPosition = .init(x: main.framing?.x ?? 0.5, y: main.framing?.y ?? 0.5)
            style.canvas.contentScale = main.framing?.scale ?? 1
            let segment = RecordingSegment(id: id, sourceStart: c.timeOffset, sourceDuration: length,
                playbackRate: c.playbackRate, media: media, sceneStyle: style)
            let mix = PrimarySegmentAudioOverrides(systemVolume: c.soundtrack?.volume,
                isSystemMuted: c.soundtrack?.isMuted == true ? true : nil)
            timeline = try ProjectTimelineEditing.insertPrimarySegments(in: timeline, segments: [segment],
                audioOverrides: mix.isEmpty ? [:] : [id: mix], atOutputTime: start, sourceDurations: sourceDurations,
                splitEffectsAtInsertion: true, snapsToBoundaries: false)
            placed.append(.primarySegment(id))
        }
        placed += assets.insertOverlays(into: &timeline, at: start, layer: layer, locks: trackLocks.tracks)
        guard let first = placed.first, let command = ProjectCommand.replacingTimeline(in: project, with: timeline)
        else { throw TitleIssue.empty }
        try apply(command, actionName: appLocalized("添加标题模板"), registersUndo: true) {
            try assets.publish(in: package)
        }
        standIn = nil
        selection = first
        groupSelection = placed.count > 1 ? Set(placed) : []
        return .init(selection: first, items: Set(placed), start: start, previewTime: start + template.poster)
    }
}

extension TitleTemplatePlacement {
    var primaryIDs: Set<UUID> {
        Set(items.compactMap { if case .primarySegment(let id) = $0 { id } else { nil } })
    }
}

extension EditorStore {
    func placeSavedTitle(_ id: UUID, digest: String, at time: Double, onMain: Bool? = nil,
                         layer: Int? = nil, sourceDurations: [UUID: Double],
                         session: EditorMediaSession? = nil) async throws -> TitleTemplatePlacement {
        let revision = projectRevision
        let original = ProjectFiles.package
        let entry = try titleLibrary.entry(id)
        guard entry.digest == digest else { throw TitleIssue.changed }
        let template = try await titleLibrary.load(entry)
        guard revision == projectRevision, original == ProjectFiles.package else { throw TitleIssue.changed }
        return try await addTitleTemplate(template, at: time, onMain: onMain, layer: layer,
                                          sourceDurations: sourceDurations, session: session)
    }
}

extension EditorView {
    func placeSavedTitle(_ id: UUID, digest: String, onMain: Bool?) {
        let time = playbackController.outputTime
        let durations = mediaSession.sourceDurations
        playbackController.pause(revealingPlayhead: false)
        EditorAssetMonitor.shared.returnToProgramme()
        Task { @MainActor in
            do {
                let result = try await editorStore.placeSavedTitle(id, digest: digest, at: time, onMain: onMain,
                    sourceDurations: durations, session: mediaSession)
                performShelfCommand(.inspect(result.selection, at: result.previewTime))
                if result.items.count > 1 {
                    editorStore.selectedPrimarySegmentIDs = result.primaryIDs
                    editorStore.groupSelection = result.items
                }
            } catch is CancellationError {}
            catch { hostActions.reportError(appErrorDescription(error)) }
        }
    }
}

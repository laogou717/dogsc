import Foundation
import RecorderCore

struct TitleWorkshopRequest: Identifiable {
    struct Occurrence {
        let target: MotionElementTarget
        let revision: UInt64
        let package: URL
        let still: String?
        let detached: Bool
    }

    let id = UUID()
    let template: TitleTemplate
    var entry: TitleTemplateLibrary.Entry?
    var occurrence: Occurrence?
    var startsInText = false
}

extension MotionElementTarget {
    func titlePath(in timeline: ProjectTimeline) -> String? {
        switch self {
        case .mainTrack(let id):
            guard let media = timeline.recordingSegment(id: id)?.media, media.isDesignedTitle else { return nil }
            return media.motionPath
        case .overlay(let id):
            guard let clip = timeline.animationClips.first(where: { $0.id == id }), clip.isDesignedTitle else { return nil }
            return clip.sourcePath
        }
    }

    func detached(in timeline: ProjectTimeline) -> Bool {
        guard case let .mainTrack(id) = self else { return false }
        return timeline.primarySegmentAudioOverrides[id]?.videoAudio?.detachedGroup != nil
    }
}

extension EditorStore {
    func presentTitle(_ template: TitleTemplate) {
        guard titleWorkshop == nil else { return }
        titleWorkshopLoad = nil
        titleWorkshop = .init(template: template)
    }

    func openTitle(_ entry: TitleTemplateLibrary.Entry, asCopy: Bool = false) {
        loadWorkshop {
            let template = try await self.titleLibrary.load(entry)
            return .init(template: template, entry: asCopy ? nil : entry)
        }
    }

    func saveTitleSelection(_ targets: Set<EditorSelection>) {
        loadWorkshop {
            let template = try await self.captureTitle(targets)
            return .init(template: template)
        }
    }

    func editTitle(_ target: MotionElementTarget, text: Bool = false) {
        loadWorkshop {
            let draft = try await self.captureTitle([target.selection])
            guard let package = ProjectFiles.package, draft.isSingleDesign,
                  let path = target.titlePath(in: self.project.timeline) else { throw TitleIssue.changed }
            let revision = self.projectRevision
            let url = ProjectFiles.url(path)
            var still: String?
            if draft.motions[0].needsPhoto {
                still = try await Task.detached {
                    let page = try TitleTemplate.boundedFile(url, limit: TitleTemplate.maximumBytes)
                    return TitleDesign.frozenPicture(in: String(decoding: page, as: UTF8.self))
                }.value
            }
            guard self.projectRevision == revision, ProjectFiles.package == package else { throw TitleIssue.changed }
            let occurrence = TitleWorkshopRequest.Occurrence(target: target, revision: revision, package: package,
                still: still, detached: target.detached(in: self.project.timeline))
            return .init(template: draft, occurrence: occurrence, startsInText: text)
        }
    }

    private func loadWorkshop(_ fetch: @escaping @MainActor () async throws -> TitleWorkshopRequest) {
        guard titleWorkshop == nil else { return }
        let token = UUID()
        titleWorkshopLoad = token
        Task { @MainActor in
            defer { if titleWorkshopLoad == token { titleWorkshopLoad = nil } }
            do {
                let result = try await fetch()
                guard titleWorkshopLoad == token, titleWorkshop == nil else { return }
                titleWorkshop = result
            } catch is CancellationError {} catch {
                if titleWorkshopLoad == token { reportError?(appErrorDescription(error)) }
            }
        }
    }

    /// Modify only this occurrence, with its existing trim, layer, ID,
    /// placement, timing and detached audio ownership. This operation never
    /// changes either a saved library entry or another use of the same page.
    func replaceTitle(_ draft: TitleTemplate, occurrence: TitleWorkshopRequest.Occurrence) async throws {
        let target = occurrence.target
        func verify() throws {
            try Task.checkCancellation()
            guard ProjectFiles.package == occurrence.package, occurrence.revision == projectRevision,
                  !cropPresentation.isActive, interaction == nil, draft.isSingleDesign,
                  target.titlePath(in: project.timeline) != nil else { throw TitleIssue.changed }
        }
        try verify()
        let assets = try await Task.detached(priority: .userInitiated) {
            let id = draft.motions[0].clip.id
            let photos = occurrence.still.map { [id: $0] } ?? [:]
            return try TitleTemplateAssets(draft, photos: photos)
        }.value
        try verify()
        var clip = assets.parts[0].clip
        // Built-ins follow the edited text on the timeline until the user
        // explicitly names this occurrence. Saved presets keep their name.
        func preserveAutomaticName(_ old: [String: AnimationPropertyValue]) {
            if let scene = clip.titleScene, old[TitleDesign.nameKey] == nil,
               draft.name == TitleTemplate.suggestedName(scene.timelineLabel(old)) {
                clip.properties.removeValue(forKey: TitleDesign.nameKey)
            }
        }
        var timeline = project.timeline
        switch target {
        case let .overlay(id):
            guard id == clip.id, let i = timeline.animationClips.firstIndex(where: { $0.id == id }),
                  timeline.animationClips[i].titleSceneID == clip.titleSceneID else { throw TitleIssue.changed }
            preserveAutomaticName(timeline.animationClips[i].properties)
            timeline.animationClips[i].sourcePath = clip.sourcePath
            timeline.animationClips[i].properties = clip.properties
            timeline.animationClips[i].soundtrack = clip.soundtrack
        case let .mainTrack(id):
            guard id == clip.id, case var .edited(segments) = timeline.sourceSequence,
                  let i = segments.firstIndex(where: { $0.id == id }), var media = segments[i].media,
                  media.titleSceneID == clip.titleSceneID else { throw TitleIssue.changed }
            preserveAutomaticName(media.properties)
            media.motionPath = clip.sourcePath
            media.properties = clip.properties
            if let name = clip.personalTitleName { media.name = name }
            if !target.detached(in: timeline) {
                var mix = timeline.primarySegmentAudioOverrides[id] ?? .init()
                mix.isSystemMuted = clip.soundtrack?.isMuted == true ? true : nil
                mix.systemVolume = clip.soundtrack?.volume
                timeline.primarySegmentAudioOverrides[id] = mix.isEmpty ? nil : mix
                media.soundPath = clip.soundtrack?.path
                media.transferSound = clip.soundtrack
                media.transferSound?.isMuted = nil
            }
            segments[i].media = media
            timeline.sourceSequence = .edited(segments)
        }
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else { return }
        try apply(command, actionName: appLocalized("编辑动态标题"), registersUndo: true) {
            try assets.publish(in: occurrence.package)
        }
    }
}

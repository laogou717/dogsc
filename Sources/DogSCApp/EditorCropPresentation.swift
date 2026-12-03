import RecorderCore

/// The three editor surfaces that change while a crop draft is active.
/// Keeping these as distinct values makes presentation drift testable while
/// resolving all of them atomically from the same `EditorStore.interaction`.
enum EditorCropToolbarMode: Equatable, Sendable {
    case standardControls
    case cropControls
}

enum EditorCropInspectorMode: Equatable, Sendable {
    case selectedInspector
    case cropInspector
}

enum EditorCropCanvasMode: Equatable, Sendable {
    case composition
    case cropEditor
}

enum EditorCropToolbarAction: CaseIterable, Equatable, Sendable {
    case changeCanvasAspectRatio
    case beginCrop
    case openScreenAppearance
    case resetCrop
    case cancelCrop
    case confirmCrop
}

/// Pure presentation adapter for crop mode. It owns no independent Boolean or
/// draft: `EditorInteractionDraft` remains the only source of truth.
struct EditorCropPresentation: Equatable, Sendable {
    let toolbarMode: EditorCropToolbarMode
    let inspectorMode: EditorCropInspectorMode
    let canvasMode: EditorCropCanvasMode

    init(interaction: EditorInteractionDraft?) {
        guard interaction?.tool == .crop,
              interaction?.selection == .crop
        else {
            toolbarMode = .standardControls
            inspectorMode = .selectedInspector
            canvasMode = .composition
            return
        }

        toolbarMode = .cropControls
        inspectorMode = .cropInspector
        canvasMode = .cropEditor
    }

    var isActive: Bool {
        toolbarMode == .cropControls
    }

    /// A synchronous gate used both by visible controls and their actions. It
    /// prevents a queued standard action from mutating state after crop mode
    /// has already begun, without introducing focus state, debounce, or delay.
    func permits(_ action: EditorCropToolbarAction) -> Bool {
        switch toolbarMode {
        case .standardControls:
            switch action {
            case .changeCanvasAspectRatio, .beginCrop, .openScreenAppearance:
                return true
            case .resetCrop, .cancelCrop, .confirmCrop:
                return false
            }
        case .cropControls:
            switch action {
            case .resetCrop, .cancelCrop, .confirmCrop:
                return true
            case .changeCanvasAspectRatio, .beginCrop, .openScreenAppearance:
                return false
            }
        }
    }
}

extension EditorStore {
    var cropPresentation: EditorCropPresentation {
        EditorCropPresentation(interaction: interaction)
    }
}

extension EditorCropPresentation {
    static func rawFrameProject(_ project: RecorderProject) -> RecorderProject {
        var cropProject = project
        cropProject.canvas = CanvasStyle(
            aspectRatio: .adaptive,
            backgroundSource: .safeFallback,
            padding: 0,
            contentScale: 1,
            contentPosition: NormalizedPoint(x: 0.5, y: 0.5),
            crop: .full,
            cornerRadius: 0,
            borderWidth: 0,
            borderColor: .black,
            shadowStrength: 0,
            backgroundBlur: 0,
            insetOpacity: 0
        )
        // The player already supplies the selected source's oriented pixels.
        // Replaying its authored sequence here reapplies imported-source framing
        // and occurrence crops underneath handles expressed in raw pixels.
        cropProject.timeline = ProjectTimeline()
        cropProject.additionalSources = []
        cropProject.capture.source = .display
        cropProject.openingSequence.isEnabled = false
        cropProject.camera.isHidden = true
        cropProject.cursorStyle.assetID = .hidden
        return cropProject
    }
}

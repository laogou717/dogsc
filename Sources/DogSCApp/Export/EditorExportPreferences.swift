import Foundation
import Observation
import RecorderCore

/// Keep scrubbing through format choices out of project autosave, undo, and
/// the idle writer. Only Apply (or proceeding to Export) commits the draft.
@MainActor @Observable
final class EditorExportPreferenceSession {
    @MainActor @Observable
    final class Draft {
        let original: ExportSettings
        let baseline: ExportSettings
        let session: EditorSessionID
        var settings: ExportSettings {
            didSet {
                if isDefault || !canRemember { remember = false }
            }
        }
        var remember = false
        var canRemember: Bool { OutputFrameRate.exportProductChoices.contains(settings.frameRate) }
        var isDefault: Bool {
            var effective = settings
            effective.videoCodec = settings.videoCodec ?? .h264
            return effective == baseline
        }
        var changed: Bool { settings != original || remember }

        init(store: EditorStore, defaults: UserDefaults) {
            original = store.project.exportSettings
            settings = original
            session = store.sessionID
            baseline = RecordingDefaults(defaults).exportSettings
        }

        var codec: ExportVideoCodec {
            get { settings.videoCodec ?? .h264 }
            // Preserve the legacy nil representation if the user changes back.
            set { settings.videoCodec = newValue == .h264 && original.videoCodec == nil ? nil : newValue }
        }

        func useDefault() {
            settings = baseline
            codec = baseline.videoCodec ?? .h264
            remember = false
        }
    }

    let companion = EditorPopoverCompanion()
    private(set) var draft: Draft?
    var isPresented: Bool { draft != nil }

    func present(store: EditorStore, defaults: UserDefaults = .standard) {
        guard !isPresented else { return }
        draft = Draft(store: store, defaults: defaults)
    }

    func cancel() { draft = nil }

    @discardableResult
    func apply(to store: EditorStore, defaults: UserDefaults = .standard) -> Bool {
        guard let item = draft else { return true }
        defer { cancel() }
        guard item.session == store.sessionID, store.project.exportSettings == item.original else {
            store.reportError?(appLocalized("导出设置已变化，请重新打开导出偏好。"))
            return false
        }
        do {
            if item.original != item.settings { try store.replaceExportSettings(with: item.settings) }
            if item.remember && item.canRemember {
                RecordingDefaults.rememberExport(item.settings, in: defaults)
            }
            return true
        } catch {
            store.reportError?(appErrorDescription(error))
            return false
        }
    }
}

extension ExportSettings {
    var preferenceDescription: String {
        let size = appLocalized(resolution == .source ? "原始" : resolution.rawValue)
        return [size, frameRate.label, (videoCodec ?? .h264).displayName, appLocalized(quality.displayName)]
            .joined(separator: " · ")
    }
}

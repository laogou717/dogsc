import Combine
import Foundation

@MainActor
final class RecordingProjectEditor {
    private(set) var model: AppModel?
    var onPresentationChange: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private var phaseObservation: AnyCancellable?
    private var isCrossingSaveBarrier = false

    var presentedModel: AppModel? {
        guard model?.phase == .editor else { return nil }
        return model
    }

    func adopt(_ editor: AppModel) -> Bool {
        guard model == nil, !isCrossingSaveBarrier, editor.detachRecorderForEditing() else { return false }
        observe(editor)
        return true
    }

    func openProject(at url: URL, playheadHistory: EditorPlayheadHistory) {
        guard !isCrossingSaveBarrier else { return }
        if let model {
            guard model.phase == .editor, !model.editorMediaIsBusy else {
                onFailure?("请先完成当前项目的打开、保存或导出操作。")
                return
            }
            model.requestOpenProject(at: url)
            return
        }

        let editor = AppModel(workspace: ProjectWorkspace(), purpose: .editing, playheadHistory: playheadHistory)
        observe(editor)
        editor.requestOpenProject(at: url)
    }

    private func observe(_ editor: AppModel) {
        model = editor
        phaseObservation = editor.$phase
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak editor] _ in
                guard let self, let editor, self.model === editor else { return }
                if editor.phase == .setup {
                    if let message = editor.errorMessage { self.onFailure?(message) }
                    self.releaseModel()
                }
                self.onPresentationChange?()
            }
    }

    func closeForReplacement() async -> Bool {
        guard let editor = model else { return true }
        await editor.projectRenameTask?.value
        guard model === editor, canCrossSaveBarrier(editor) else { return false }
        isCrossingSaveBarrier = true
        defer { isCrossingSaveBarrier = false }
        let snapshot = editor.project
        editor.recorderTransitionStage = .savingProject
        editor.phase = .finishing
        do {
            guard try await editor.workspace.flushAndInvalidate(snapshot) != nil else {
                throw CocoaError(.fileWriteUnknown)
            }
            editor.closeProject(resumingLiveInputs: false)
            releaseModel()
            onPresentationChange?()
            return true
        } catch {
            restoreEditor(editor, error: error)
            return false
        }
    }

    func flushForTermination() async -> Bool {
        guard let editor = model else { return true }
        await editor.finishingTask?.value
        await editor.projectOpenTask?.value
        await editor.projectRenameTask?.value
        if model == nil || (editor.phase == .setup && editor.currentSession == nil) { return true }
        guard model === editor else { return false }
        guard canCrossSaveBarrier(editor) else { return false }
        isCrossingSaveBarrier = true
        defer { isCrossingSaveBarrier = false }
        let saved = await editor.flushEditorForTermination()
        if !saved, let message = editor.errorMessage {
            onFailure?(message)
        }
        return saved
    }

    func shutdown() {
        releaseModel()
        onPresentationChange = nil
        onFailure = nil
    }

    private func canCrossSaveBarrier(_ editor: AppModel) -> Bool {
        guard !isCrossingSaveBarrier,
              editor.phase == .editor,
              editor.currentSession != nil,
              !editor.projectTransitionInProgress,
              !editor.editorMediaIsBusy, !editor.editorAutomationIsBusy else {
            onFailure?("请先完成当前项目的打开、保存或导出操作。")
            return false
        }
        return true
    }

    private func restoreEditor(_ editor: AppModel, error: Error) {
        let message = String(format: appLocalized("保存项目失败：%@"), error.localizedDescription)
        editor.errorMessage = message
        editor.recorderTransitionStage = .idle
        editor.phase = .editor
        onFailure?(message)
    }

    private func releaseModel() {
        phaseObservation = nil
        model?.shutdownForApplicationTermination()
        model = nil
    }
}

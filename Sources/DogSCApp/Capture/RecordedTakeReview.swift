import AVFoundation
import RecorderCore
import SwiftUI

extension AppModel {
    /// A previous editor can still own ProjectFiles.package while a new
    /// capture is waiting in the corner. Resolve this copy against its own
    /// session. Never change the active document to audition a finished take.
    var sourceForReview: RecordingSource? {
        guard let recordingURL else { return nil }
        var source = project.source(RecordingSource.primaryID)
            ?? RecordingSource(id: RecordingSource.primaryID, name: project.title,
                               media: .init(screen: .init(relativePath: recordingURL.path)), capture: project.capture)
        source.media.screen.relativePath = recordingURL.path
        func local(_ track: ProjectMediaReference?, _ url: URL?) -> ProjectMediaReference? {
            guard var reference = track else { return nil }
            let resolved = url ?? currentSession.flatMap {
                ProjectStore.resolve(relativePath: reference.relativePath, session: $0)
            }
            guard let resolved else { return nil }
            reference.relativePath = resolved.path
            return reference
        }
        source.media.microphone = local(source.media.microphone, microphoneRecordingURL)
        source.media.camera = local(source.media.camera, cameraRecordingURL)
        return source
    }
}

/// The take opens on a still. The composition is loaded on demand and
/// belongs to this card alone, even if an editor is open behind it.
struct RecordedTakeReview: View {
    let model: AppModel
    @ObservedObject var playback: EditorAssetPreviewPlayback
    let poster: CGImage?
    let loading: Bool
    let metadata: String
    let width: CGFloat
    @State private var waiting = false

    private var playing: Bool { playback.isPlaying }
    private var title: String { appLocalized(playing ? "暂停" : waiting ? "取消" : "播放") }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Rectangle().fill(EditorTheme.controlWell)
                if let style = playback.recordingCameraStyle {
                    RecordingSourcePicture(playback: playback, style: style)
                } else if let poster {
                    Image(decorative: poster, scale: 1).resizable().scaledToFit()
                } else if loading {
                    ProgressView().controlSize(.small)
                } else {
                    AppLineIcon(kind: .film, size: 20).foregroundStyle(EditorTheme.tertiaryText)
                }
                if let message = playback.loadError {
                    Text(message).font(.appUI(size: 12, weight: .medium)).lineLimit(3)
                        .foregroundStyle(.white).padding(10).background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
                        .padding()
                }
            }
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(appLocalized("录制画面预览"))
            .accessibilityAction { toggle() }

            HStack(spacing: 10) {
                Button(action: toggle) {
                    Group {
                        if waiting {
                            ProgressView().controlSize(.small)
                        } else {
                            RecorderGlyph(playing ? .pause : .play, 15)
                                .foregroundStyle(EditorTheme.panelRaised)
                        }
                    }
                    .frame(width: 30, height: 30)
                    .background(waiting ? EditorTheme.controlWell : EditorTheme.primaryText, in: Circle())
                }
                .buttonStyle(RecorderPlainPressButtonStyle())
                .accessibilityLabel(title).help(title)
                .keyboardShortcut(.space, modifiers: [])
                if playback.duration > 0 {
                    Text(clock(playback.time)).monospacedDigit()
                    EditorAssetPreviewProgress(playback: playback)
                    Text(clock(playback.duration)).monospacedDigit()
                } else {
                    Text(metadata).monospacedDigit().lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .font(.appUI(size: 12, weight: .medium))
            .foregroundStyle(EditorTheme.secondaryText)
            .padding(.horizontal, 2).frame(height: 46)
        }
        .onChange(of: playback.duration) { _, value in
            guard waiting, value > 0 else { return }
            waiting = false
            playback.play()
        }
        .onChange(of: playback.loadError) { _, error in if error != nil { waiting = false } }
        .onDisappear { waiting = false }
    }

    private func toggle() {
        if waiting {
            waiting = false
            playback.unload()
        } else if playback.duration > 0, playback.loadError == nil {
            playback.toggle()
        } else if let source = model.sourceForReview {
            waiting = true
            playback.loadRecording(source, audio: model.project.audio, camera: model.project.camera)
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let value = seconds.isFinite ? Int(max(0, seconds)) : 0
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
}

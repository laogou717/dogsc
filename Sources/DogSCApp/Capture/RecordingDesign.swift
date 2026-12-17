import AppKit
import SwiftUI

enum RecordingDesign {
    static let ink = EditorTheme.primaryText
    static let secondary = EditorTheme.secondaryText
    static let tertiary = EditorTheme.tertiaryText
    static let panel = EditorTheme.panelSurface
    static let raised = EditorTheme.panelRaised
    static let accent = EditorTheme.accent
    static let accentSoft = EditorTheme.selectionWash
    static let line = EditorTheme.hairline
    static let fill = EditorTheme.cardFill
    static let fill2 = EditorTheme.chrome(0.08)
    static let sourceColors = [accent, secondary, ink]
}
private struct RecordingDesignControlsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var recordingDesignControls: Bool {
        get { self[RecordingDesignControlsKey.self] }
        set { self[RecordingDesignControlsKey.self] = newValue }
    }
}

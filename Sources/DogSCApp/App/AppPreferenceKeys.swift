import Foundation
import RecorderCore

enum CaptureDevicePreferenceKey {
    static let cameraEnabled = "capture.camera.enabled"
    static let cameraID = "capture.camera.device-id"
    static let cameraName = "capture.camera.device-name"
    static let systemAudioEnabled = "capture.system-audio.enabled"
    static let systemAudioScope = "capture.system-audio.scope"
    static let microphoneEnabled = "capture.microphone.enabled"
    static let microphoneID = "capture.microphone.device-id"
    static let microphoneName = "capture.microphone.device-name"
}

enum LegacyMotionDefaultsUpgrade {
    static func upgraded(_ motion: MotionStyle) -> MotionStyle {
        var result = motion
        let tolerance = 0.000_001
        if abs(motion.screenSpringMass - 1) < tolerance,
           abs(motion.screenSpringStiffness - 180) < tolerance,
           abs(motion.screenSpringDamping - 24) < tolerance {
            result.screenSpringMass = 2.4
            result.screenSpringStiffness = 210
            result.screenSpringDamping = 42
        }
        if abs(motion.cursorSpringMass - 1) < tolerance,
           abs(motion.cursorSpringStiffness - 260) < tolerance,
           abs(motion.cursorSpringDamping - 30) < tolerance {
            result.cursorSpringMass = 2.8
            result.cursorSpringStiffness = 450
            result.cursorSpringDamping = 66
        }
        if motion.defaultZoomEasing == .cubic,
           abs(motion.defaultZoomTransitionDuration - 0.55) < tolerance {
            result.defaultZoomEasing = .spring
            result.defaultZoomTransitionDuration = 0.7
        } else if motion.defaultZoomEasing == .spring,
                  abs(motion.defaultZoomTransitionDuration - 0.6) < tolerance {
            result.defaultZoomTransitionDuration = 0.7
        }
        return result
    }
}

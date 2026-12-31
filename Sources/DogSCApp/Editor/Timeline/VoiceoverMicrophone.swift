import Foundation

enum VoiceoverMicrophone: Hashable {
    case recorder, system, device(String)

#if !DOGSC_HEADLESS_ONLY
    func resolved(in inputs: [CaptureDeviceInfo], recorderID: String?) -> CaptureDeviceInfo? {
        switch self {
        case .system: return nil
        case .recorder: return inputs.first { $0.id == recorderID }
        case let .device(id):
            return inputs.first { $0.id == id } ?? inputs.first { $0.id == recorderID }
        }
    }
#endif
}

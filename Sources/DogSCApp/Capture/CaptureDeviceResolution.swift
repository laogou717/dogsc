import Foundation

enum CaptureInputDeviceRole: String, CaseIterable, Hashable, Sendable {
    case camera
    case microphone
    case iosDevice
}

struct CaptureInputDeviceDescriptor: Equatable, Sendable {
    let role: CaptureInputDeviceRole
    let uniqueID: String
}

enum CaptureInputDeviceRequest: Equatable, Sendable {
    case automatic(role: CaptureInputDeviceRole)
    case exact(role: CaptureInputDeviceRole, uniqueID: String)

    init(role: CaptureInputDeviceRole, selectedUniqueID: String?) {
        if let selectedUniqueID {
            self = .exact(role: role, uniqueID: selectedUniqueID)
        } else {
            self = .automatic(role: role)
        }
    }

    var role: CaptureInputDeviceRole {
        switch self {
        case let .automatic(role), let .exact(role, _): role
        }
    }

    var requestedUniqueID: String? {
        switch self {
        case .automatic: nil
        case let .exact(_, uniqueID): uniqueID
        }
    }
}

enum CaptureInputDeviceResolutionError: LocalizedError, Equatable, Sendable {
    case cameraUnavailable(requestedUniqueID: String?)
    case microphoneUnavailable(requestedUniqueID: String?)
    case iosDeviceUnavailable(requestedUniqueID: String?)

    init(role: CaptureInputDeviceRole, requestedUniqueID: String?) {
        switch role {
        case .camera:
            self = .cameraUnavailable(requestedUniqueID: requestedUniqueID)
        case .microphone:
            self = .microphoneUnavailable(requestedUniqueID: requestedUniqueID)
        case .iosDevice:
            self = .iosDeviceUnavailable(requestedUniqueID: requestedUniqueID)
        }
    }

    var errorDescription: String? {
        switch self {
        case let .cameraUnavailable(requestedUniqueID):
            requestedUniqueID == nil
                ? "没有找到可用的摄像头。"
                : "所选摄像头已断开或不可用，请重新选择。"
        case let .microphoneUnavailable(requestedUniqueID):
            requestedUniqueID == nil
                ? "没有找到可用的麦克风。"
                : "所选麦克风已断开或不可用，请重新选择。"
        case let .iosDeviceUnavailable(requestedUniqueID):
            requestedUniqueID == nil
                ? "请先选择要录制的 iPhone 或 iPad。"
                : "所选 iPhone 或 iPad 已断开或不可用，请重新选择。"
        }
    }
}

enum CaptureInputDeviceResolutionPolicy {
    static func resolve(
        _ request: CaptureInputDeviceRequest,
        candidates: [CaptureInputDeviceDescriptor],
        defaultUniqueID: String?
    ) throws -> CaptureInputDeviceDescriptor {
        let roleCandidates = candidates.filter { $0.role == request.role }

        switch request {
        case let .exact(_, uniqueID):
            guard let exact = roleCandidates.first(where: { $0.uniqueID == uniqueID }) else {
                throw CaptureInputDeviceResolutionError(
                    role: request.role,
                    requestedUniqueID: uniqueID
                )
            }
            return exact

        case let .automatic(role):
            guard role != .iosDevice,
                  let defaultUniqueID,
                  let defaultDevice = roleCandidates.first(where: {
                      $0.uniqueID == defaultUniqueID
                  }) else {
                throw CaptureInputDeviceResolutionError(
                    role: role,
                    requestedUniqueID: nil
                )
            }
            return defaultDevice
        }
    }
}

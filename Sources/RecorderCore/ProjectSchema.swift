import Foundation

public enum ProjectSchema {
    public static let minimumSupportedVersion = 23
    public static let currentVersion = 28

    static func validateForDecoding(_ version: Int) throws {
        guard version >= minimumSupportedVersion else {
            throw ProjectSchemaError.unsupportedLegacyVersion(
                found: version,
                minimumSupported: minimumSupportedVersion
            )
        }
        guard version <= currentVersion else {
            throw ProjectSchemaError.unsupportedFutureVersion(
                found: version,
                current: currentVersion
            )
        }
    }

    static func validateForEncoding(_ version: Int) throws {
        guard version >= minimumSupportedVersion else {
            throw ProjectSchemaError.refusingToEncodeUnsupportedVersion(
                found: version,
                supportedRange: minimumSupportedVersion...currentVersion
            )
        }
        guard version <= currentVersion else {
            throw ProjectSchemaError.refusingToEncodeFutureVersion(
                found: version,
                current: currentVersion
            )
        }
    }
}

public enum ProjectSchemaError: Error, Equatable, Sendable {
    case unsupportedLegacyVersion(found: Int, minimumSupported: Int)
    case unsupportedFutureVersion(found: Int, current: Int)
    case refusingToEncodeUnsupportedVersion(found: Int, supportedRange: ClosedRange<Int>)
    case refusingToEncodeFutureVersion(found: Int, current: Int)
}

extension ProjectSchemaError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .unsupportedLegacyVersion(found, minimumSupported):
            return "项目版本 \(found) 过旧；当前应用最低支持版本 \(minimumSupported)。"
        case let .unsupportedFutureVersion(found, current):
            return "项目版本 \(found) 来自更新的应用；当前应用只支持到版本 \(current)，为避免损坏项目已停止打开。"
        case let .refusingToEncodeUnsupportedVersion(found, supportedRange):
            return "拒绝写入项目版本 \(found)；可写入版本范围为 \(supportedRange.lowerBound)...\(supportedRange.upperBound)。"
        case let .refusingToEncodeFutureVersion(found, current):
            return "拒绝用当前应用覆盖未来项目版本 \(found)；当前应用只支持到版本 \(current)。"
        }
    }
}

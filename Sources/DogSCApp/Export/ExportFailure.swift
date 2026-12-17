import Foundation
import RecorderCore

/// Display the local error as received, but build shareable diagnostics only
/// from known fields. Framework descriptions and userInfo can contain paths.
struct ExportFailure: Equatable {
    let message: String
    let diagnostics: String?

    init(_ message: String) {
        self.message = message
        diagnostics = nil
    }

    init(error: Error, settings: ExportSettings, kind: ExportOutputKind,
         range: MediaTimeRange?, stage: ExportStage = .preparing, progress: Double = 0) {
        message = error.localizedDescription
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
        var lines = [
            "DogSC \(version) (\(build)) · macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            "stage=\(stage) progress=\(Int(fraction * 100))%",
            "output=\(kind.fileExtension) scope=\(range == nil ? "full" : "selection")"
        ]
        if kind == .video {
            let codec = settings.videoCodec?.rawValue ?? "auto"
            lines.append("codec=\(codec) fps=\(settings.frameRate.rawValue) resolution=\(settings.resolution) quality=\(settings.quality.rawValue)")
        }
        lines.append("error=" + Self.errorCodes(error))
        diagnostics = lines.joined(separator: "\n")
    }

    private static func errorCodes(_ error: Error) -> String {
        let knownDomains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain,
                            "AVFoundationErrorDomain", "NSURLErrorDomain", "MTLCommandBufferErrorDomain"]
        var codes = [String]()
        var current: NSError? = error as NSError
        for _ in 0..<4 {
            guard let value = current else { break }
            let domain = knownDomains.contains(value.domain) ? value.domain : "other"
            codes.append("\(domain)(\(value.code))")
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        if let request = error as? EditorExportRequestError {
            switch request {
            case let .missingAssetFile(role, _), let .missingAssetReference(role):
                return "missing-asset.\(role.rawValue)"
            case let .assetVersionChanged(role, _): return "asset-changed.\(role.rawValue)"
            case .outputCollidesWithInput: return "output-collision"
            default: return "request." + codes.joined(separator: " / ")
            }
        }
        if let failure = error as? VideoExporterError {
            switch failure {
            case let .unreadableAsset(role, _, _): return "unreadable.\(role.rawValue)"
            case let .missingAssetFile(role, _), let .missingAssetReference(role): return "missing.\(role.rawValue)"
            case let .missingMediaTrack(role, media), let .cannotReadMediaTrack(role, media):
                return "track.\(role.rawValue).\(media.rawValue)"
            case let .unusableMediaRange(role): return "duration.\(role.rawValue)"
            case let .invalidVideoGeometry(role): return "geometry.\(role.rawValue)"
            case .noAudioToExport: return "no-audio"
            case .cannotCreateSession: return "session"
            case .cancelled: return "cancelled"
            case .exportFailed: return "export-failed"
            }
        }
        return codes.joined(separator: " / ")
    }
}

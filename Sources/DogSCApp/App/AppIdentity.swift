import Foundation

/// Runtime identity of the installed bundle. Local development and a formal
/// release intentionally use different display names and bundle identifiers;
/// user-facing chrome must therefore read the bundle instead of hard-coding
/// the release name.
enum AppIdentity {
    static var isApplication: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        return id == "cn.laogou.dogsc" || id == "cn.laogou.dogsc.dev"
    }

    static var displayName: String {
        let configured = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleDisplayName"
        ) as? String
        let trimmed = configured?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? "DogSC"
    }
}

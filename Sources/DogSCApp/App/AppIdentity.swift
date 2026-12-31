import Foundation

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

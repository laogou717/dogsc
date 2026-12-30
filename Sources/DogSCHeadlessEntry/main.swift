import AppKit
import Foundation

// Entry point for the standalone zero-Xcode `dogsc-headless` binary.
// Routes directly into `HeadlessSessionHost` with `.prohibited` activation policy.
@MainActor
private func bootstrapHeadless() -> Never {
    var args = CommandLine.arguments
    if !HeadlessSessionHost.shouldHandle(args) {
        args.append("--headless-help")
    }
    HeadlessSessionHost.run(arguments: args)
}

MainActor.assumeIsolated {
    bootstrapHeadless()
}

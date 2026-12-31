import AppKit
import Foundation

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

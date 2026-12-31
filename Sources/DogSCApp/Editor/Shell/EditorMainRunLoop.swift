import Foundation

enum EditorMainRunLoop {
    nonisolated static func perform(_ action: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { action() }
        }
    }
}

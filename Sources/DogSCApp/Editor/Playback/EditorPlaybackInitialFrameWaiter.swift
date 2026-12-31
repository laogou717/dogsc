import AVFoundation

@MainActor
final class InitialFrameMediaDataWaiter: NSObject,
    AVPlayerItemOutputPullDelegate,
    @unchecked Sendable
{
    enum Outcome: Sendable { case ready, timedOut, cancelled }

    private let output: AVPlayerItemVideoOutput
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var resolvedValue: Outcome?

    init(output: AVPlayerItemVideoOutput) {
        self.output = output
        super.init()
    }

    func wait(
        for itemTime: CMTime,
        timeout: Duration,
        advanceInterval: TimeInterval = 0.005
    ) async -> Outcome {
        if let resolvedValue { return resolvedValue }
        guard !Task.isCancelled, continuation == nil else { return .cancelled }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let resolvedValue {
                    continuation.resume(returning: resolvedValue)
                    return
                }
                (output.delegate as? InitialFrameMediaDataWaiter)?.finish(.cancelled)
                self.continuation = continuation
                output.setDelegate(self, queue: .main)
                output.requestNotificationOfMediaDataChange(
                    withAdvanceInterval: max(advanceInterval, 0)
                )
                if output.hasNewPixelBuffer(forItemTime: itemTime) {
                    finish(.ready)
                    return
                }
                timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self?.finish(.timedOut)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(.cancelled)
            }
        }
    }

    nonisolated func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
        Task { @MainActor [weak self] in
            self?.finish(.ready)
        }
    }

    private func finish(_ value: Outcome) {
        guard resolvedValue == nil else { return }
        let ownsDelegate = output.delegate === self
        let result: Outcome = ownsDelegate ? value : .cancelled
        resolvedValue = result
        timeoutTask?.cancel()
        timeoutTask = nil
        if ownsDelegate { output.setDelegate(nil, queue: nil) }
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(returning: result)
    }
}

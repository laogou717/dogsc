import Accelerate
import AVFoundation
import os

/// Time-indexed peaks, not buffered audio. The writer queue publishes a few
/// peaks per packet. A redraw reads only the part visible in the timeline.
final class VoiceoverWaveform: Sendable {
    static let rate = 100.0
    private let maximumDuration: TimeInterval

    init(maximumDuration: TimeInterval = .infinity) {
        self.maximumDuration = maximumDuration
    }

    private struct History {
        var peaks: [Float] = []
        var lastSignal: TimeInterval?
        var receivedDuration: TimeInterval = 0
    }
    private let history = OSAllocatedUnfairLock(initialState: History())
    var lastSignal: TimeInterval? { history.withLock { $0.lastSignal } }

    // A single silent packet is normal on a cold device. Require a real
    // stream of zeroes, not an elapsed wall-clock timeout or a low RMS.
    var hasSilentPreroll: Bool {
        history.withLock { $0.lastSignal == nil && $0.receivedDuration >= 0.25 }
    }

    func reset() { history.withLock { $0 = History() } }

    func append(_ sample: CMSampleBuffer) {
        let start = sample.presentationTimeStamp.seconds
        let frames = sample.numSamples
        guard start.isFinite, start >= 0, frames > 0,
              let format = sample.formatDescription?.audioStreamBasicDescription,
              format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate > 0 else { return }
        let rate = format.mSampleRate
        let end = start + Double(frames) / rate
        // Reject clock jumps before allocating storage for an apparent
        // multi-hour hole. The transport watchdog handles discontinuities.
        guard end.isFinite, end <= maximumDuration, end * Self.rate < Double(Int.max) else { return }
        // Use the retimed PTS, including holes where the writer dropped a
        // packet. A boundary bin can contain parts of two adjacent packets.
        let lower = Int(floor(start * Self.rate))
        let upper = Int(ceil(end * Self.rate))
        guard upper > lower else { return }
        var peaks = [Float](repeating: 0, count: upper - lower)
        do {
            try sample.withAudioBufferList { buffers, _ in
                for buffer in buffers {
                    let channels = Int(buffer.mNumberChannels)
                    guard let base = buffer.mData, channels > 0,
                          Int(buffer.mDataByteSize) >= frames * channels * Int(format.mBitsPerChannel / 8) else { continue }
                    var first = 0
                    for bin in lower..<upper {
                        let limit = min(frames, Int(ceil((Double(bin + 1) / Self.rate - start) * rate - 1e-6)))
                        guard limit > first else { continue }
                        let offset = first * channels
                        let length = (limit - first) * channels
                        var peak: Float = 0
                        if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
                            vDSP_maxmgv(base.assumingMemoryBound(to: Float.self) + offset, 1, &peak, vDSP_Length(length))
                        } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 {
                            let data = base.assumingMemoryBound(to: Int16.self) + offset
                            for i in 0..<length { peak = max(peak, abs(Float(data[i]))) }
                            peak /= 32768
                        }
                        peaks[bin - lower] = max(peaks[bin - lower], peak)
                        first = limit
                    }
                }
            }
        } catch { return }
        history.withLock { [peaks] state in
            state.receivedDuration += Double(frames) / rate
            if upper > state.peaks.count {
                state.peaks.append(contentsOf: repeatElement(0, count: upper - state.peaks.count))
            }
            for (offset, peak) in peaks.enumerated() where peak > 0 {
                let index = lower + offset
                state.peaks[index] = max(state.peaks[index], peak)
                state.lastSignal = min(end, Double(index + 1) / Self.rate)
            }
        }
    }

    func peaks(from start: TimeInterval, to end: TimeInterval) -> [Float] {
        guard start.isFinite, end.isFinite, end > start, end > 0, end * Self.rate < Double(Int.max) else { return [] }
        let lower = Int(floor(max(start, 0) * Self.rate))
        let upper = Int(ceil(end * Self.rate))
        guard upper > lower else { return [] }
        return history.withLock { state in
            let available = min(upper, state.peaks.count)
            guard available > lower else { return [] }
            return Array(state.peaks[lower..<available])
        }
    }

    /// Check the decoded take, not a device meter or the size of an AAC
    /// container. Skip preroll and never count sound past the programme end.
    /// A normal take stops scanning at the first non-silent block.
    static func verify(file: URL, sourceStart: TimeInterval, duration: TimeInterval, hadSignal: Bool) async throws {
        guard duration >= 0.25 else { throw VoiceoverError.short }
        try await Task.detached(priority: .userInitiated) {
            let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = audio.processingFormat
            let start = AVAudioFramePosition((sourceStart * format.sampleRate).rounded(.up))
            let end = min(audio.length, AVAudioFramePosition(((sourceStart + duration) * format.sampleRate).rounded(.down)))
            guard end > start else { throw VoiceoverError.short }
            guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
                  let data = block.floatChannelData else { throw VoiceoverError.unreadable }
            audio.framePosition = start
            var remaining = end - start
            while remaining > 0 {
                try audio.read(into: block, frameCount: AVAudioFrameCount(min(remaining, Int64(block.frameCapacity))))
                guard block.frameLength > 0 else { throw VoiceoverError.unreadable }
                for channel in 0..<Int(format.channelCount) {
                    var peak: Float = 0
                    vDSP_maxmgv(data[channel], 1, &peak, vDSP_Length(block.frameLength))
                    if peak.isFinite && peak > 0.000_000_1 { return }
                }
                remaining -= Int64(block.frameLength)
            }
            throw hadSignal ? VoiceoverError.unreadable : VoiceoverError.silent
        }.value
    }
}

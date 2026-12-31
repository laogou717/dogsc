import AVFoundation

enum RealtimeAACWriterSettings {
    static var stereo48k: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
    }
}

final class RealtimeAudioSampleNormalizer {
    let description: CMAudioFormatDescription
    private let target: AVAudioFormat
    private let failureMessage: String
    private var converter: AVAudioConverter?

    init(
        _ description: CMAudioFormatDescription,
        failureMessage: String = "无法转换麦克风音频格式"
    ) {
        self.description = description
        self.failureMessage = failureMessage
        target = AVAudioFormat(cmAudioFormatDescription: description)
    }

    func normalize(_ sample: CMSampleBuffer) throws -> CMSampleBuffer? {
        guard let incoming = sample.formatDescription else { throw formatError }
        if CFEqual(incoming, description) {
            converter = nil
            return sample
        }
        let input = AVAudioFormat(cmAudioFormatDescription: incoming)
        let count = sample.numSamples
        guard count > 0, count <= Int(Int32.max),
              input.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              input.sampleRate > 0 else { throw formatError }
        if input.isEqual(target), let data = sample.dataBuffer {
            converter = nil
            var result: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil,
                dataBuffer: data, formatDescription: description, sampleCount: count,
                presentationTimeStamp: sample.presentationTimeStamp, packetDescriptions: nil,
                sampleBufferOut: &result) == noErr, let result else { throw formatError }
            return result
        }
        if converter?.inputFormat.isEqual(input) != true {
            converter = AVAudioConverter(from: input, to: target)
            converter?.primeMethod = .none
        }
        guard let converter,
              let pcm = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(count))
        else { throw formatError }
        pcm.frameLength = pcm.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0,
            frameCount: Int32(count), into: pcm.mutableAudioBufferList) == noErr else { throw formatError }
        let capacity = ceil(Double(count) * target.sampleRate / input.sampleRate) + 32
        guard capacity.isFinite, capacity <= Double(UInt32.max),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(capacity))
        else { throw formatError }
        var offered = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            if offered { status.pointee = .noDataNow; return nil }
            offered = true
            status.pointee = .haveData
            return pcm
        }
        guard status != .error else { throw conversionError ?? formatError as NSError }
        guard output.frameLength > 0 else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(target.sampleRate.rounded())),
            presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
            sampleCount: Int(output.frameLength), sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &result) == noErr, let result,
            CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil, flags: 0, bufferList: output.audioBufferList) == noErr,
            CMSampleBufferSetDataReady(result) == noErr else { throw formatError }
        return result
    }

    private var formatError: MicrophoneRecorderError {
        .recordingFailed(failureMessage)
    }
}

typealias MicrophoneSampleNormalizer = RealtimeAudioSampleNormalizer

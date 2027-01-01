import AVFoundation
import SystemConfiguration

enum PocketCamera {
    static let id = "dogsc.rtmp.pocket3"
    static let device = CaptureDeviceInfo(id: id, name: "Pocket 3 · RTMP")
    static var address: String? {
        guard let store = SCDynamicStoreCreate(nil, "DogSC" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let name = global["PrimaryInterface"] as? String,
              let config = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString) as? [String: Any],
              let ip = (config["Addresses"] as? [String])?.first else { return nil }
        let bytes = ip.split(separator: ".").compactMap { UInt8($0) }
        guard bytes.count == 4, bytes[0] == 10 || bytes.starts(with: [192, 168])
            || (bytes[0] == 172 && (16...31).contains(bytes[1])) else { return nil }
        return "rtmp://\(ip):19358/live/pocket3"
    }

    static var executable: String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg",
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ffmpeg").path]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

// One reader per publisher. Samples are immutable after leaving the reader.
final class PocketReceiver: @unchecked Sendable {
    private struct Frame: @unchecked Sendable {
        let sample: CMSampleBuffer
    }

    private let process = Process()
    private let pipe = Pipe()

    func start(executable: String, address: String, queue: DispatchQueue,
               frame: @escaping @Sendable (CMSampleBuffer) -> Void,
               ended: @escaping @Sendable () -> Void) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [
            "-nostdin", "-loglevel", "error", "-listen", "1", "-f", "flv",
            "-probesize", "32768", "-analyzeduration", "100000", "-i", address,
            "-an", "-vf", "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2",
            "-pix_fmt", "bgra", "-fps_mode", "passthrough", "-f", "rawvideo", "-"
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // Timestamp at arrival even while the writer is warming up. Limit
            // queued frames so a slow encoder cannot accumulate seconds of lag.
            let slots = DispatchSemaphore(value: 8)
            while let sample = readFrame() {
                guard slots.wait(timeout: .now()) == .success else { continue }
                let incoming = Frame(sample: sample)
                queue.async {
                    defer { slots.signal() }
                    frame(incoming.sample)
                }
            }
            queue.async(execute: ended)
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    private func readFrame() -> CMSampleBuffer? {
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image) == 0,
              let image, CVPixelBufferGetBytesPerRow(image) == 1920 * 4,
              CVPixelBufferLockBaseAddress(image, []) == 0 else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { return nil }
        var offset = 0
        let size = 1920 * 1080 * 4
        while offset < size {
            let n = Darwin.read(pipe.fileHandleForReading.fileDescriptor, base + offset, size - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            offset += n
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                                                            formatDescriptionOut: &format) == 0,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }
}

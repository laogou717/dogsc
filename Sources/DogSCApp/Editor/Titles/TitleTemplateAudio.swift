import AVFoundation
import Foundation
import RecorderCore

extension TitleScene {
    /// A user can change the built-in cue independently of the drawing.
    /// Identify it by bytes even on a blank title or after track transfers.
    private static let soundsByContent: [String: TitleScene] = {
        var table = [String: TitleScene]()
        for scene in TitleScene.allCases {
            if let data = try? Data(contentsOf: scene.soundURL) {
                table[EditorStickerLibrary.digest(data)] = scene
            }
        }
        return table
    }()

    /// Published names start with the drawing's role. Only the digest
    /// identifies the currently attached cue, which can be changed separately.
    static func cue(publishedPath path: String) -> TitleScene? {
        let file = path as NSString
        guard file.pathExtension == "m4a", file.lastPathComponent.hasPrefix("title-"),
              let digest = (file.lastPathComponent as NSString).deletingPathExtension.split(separator: "-").last,
              digest.utf8.count == 64 else { return nil }
        return soundsByContent[String(digest)]
    }

    static func cue(for bytes: Data, preferring scene: TitleScene?) -> TitleScene? {
        if let scene, (try? Data(contentsOf: scene.soundURL)) == bytes { return scene }
        return soundsByContent[EditorStickerLibrary.digest(bytes)]
    }
}

extension TitleTemplate {
    /// A timeline sound can be a short excerpt of a long (or private)
    /// recording. Package just the selected source frames, never the file
    /// behind it. Keep rate, fades and mix on the independently editable clip.
    static func excerpt(_ url: URL, start: Double, length: Double) throws -> Data {
        guard url.isFileURL, start >= 0, start.isFinite, length > 0, length <= 3600,
              let input = try? AVAudioFile(forReading: url) else { throw TitleIssue.audio }
        let format = input.processingFormat
        let rate = format.sampleRate
        guard (8000...384000).contains(rate), (1...8).contains(format.channelCount),
              start < Double(input.length) / rate else { throw TitleIssue.audio }
        let first = AVAudioFramePosition((start * rate).rounded())
        let end = min(input.length, AVAudioFramePosition(((start + length) * rate).rounded()))
        guard end > first else { throw TitleIssue.audio }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: destination) }
        let limit: AVAudioFrameCount = 16384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: limit) else { throw TitleIssue.audio }
        do {
            let output = try AVAudioFile(forWriting: destination, settings: [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitDepthHintKey: 24
            ])
            input.framePosition = first
            var remaining = end - first
            while remaining > 0 {
                try Task.checkCancellation()
                let frames = AVAudioFrameCount(min(Int64(limit), remaining))
                try input.read(into: buffer, frameCount: frames)
                guard buffer.frameLength > 0 else { throw TitleIssue.audio }
                try output.write(from: buffer)
                remaining -= AVAudioFramePosition(buffer.frameLength)
                var progress = destination
                progress.removeAllCachedResourceValues()
                if let count = try? progress.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   count > maximumAssetBytes { throw TitleIssue.tooLarge }
            }
        }
        let bytes = try boundedFile(destination)
        guard let check = try? AVAudioFile(forReading: destination), abs(check.length - (end - first)) <= 1 else {
            throw TitleIssue.audio
        }
        return bytes
    }
}

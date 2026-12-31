import AppKit
import AVFoundation
import Combine
import CoreImage
import Observation
import os
import QuartzCore
import RecorderCore

enum EditorPlaybackLifecycle: Equatable {
    case empty
    case preparing
    case ready(generation: UInt64)
    case failed(String)
}

struct EditorPlaybackMediaEndpoints {
    static let pixelBufferAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String:
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    let generation: UInt64
    let screenOutput: AVPlayerItemVideoOutput
    let cameraOutput: AVPlayerItemVideoOutput?
}

struct EditorPlaybackRenderTick: Equatable, Sendable {
    let mediaGeneration: UInt64
    let discontinuityID: UInt64
    let outputTime: TimeInterval
    let itemTime: CMTime
    let cameraIsAvailable: Bool
    let isPlaying: Bool
    var sourceFrame: EditorPlaybackSourceFrame? = nil
}

struct EditorPlaybackClockPolicy {
    static func frameLookupTime(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let end = max(duration - min(0.000_001, max(duration, 0) / 2), 0)
        return min(max(time.isFinite ? time : 0, 0), end)
    }

    static func clampedTime(_ time: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard time.isFinite else { return 0 }
        return min(max(time, 0), max(duration, 0))
    }

    static func playbackTime(playerTime: TimeInterval, rate: Double,
                             displayTime: TimeInterval? = nil, duration: TimeInterval,
                             maximumLead: TimeInterval = 1.0 / 30.0) -> TimeInterval? {
        guard rate.isFinite, rate > 0, playerTime.isFinite else { return nil }
        if let displayTime, displayTime.isFinite, displayTime >= 0,
           displayTime >= playerTime, displayTime - playerTime <= maximumLead {
            return clampedTime(displayTime, duration: duration)
        }
        guard playerTime >= 0 else { return nil }
        return clampedTime(playerTime, duration: duration)
    }

}

struct EditorScrubSeekCoalescer: Equatable {
    private(set) var pendingTarget: TimeInterval?

    mutating func update(_ target: TimeInterval) {
        pendingTarget = target
    }

    mutating func takePending() -> TimeInterval? {
        defer { pendingTarget = nil }
        return pendingTarget
    }

    mutating func cancel() {
        pendingTarget = nil
    }
}

enum EditorCameraSyncAction: Equatable {
    case pauseAndHide
    case waitForPendingSeek
    case seek(TimeInterval, tolerance: TimeInterval)
    case matchRate(Float)
    case none
}

struct EditorCameraSyncPolicy {
    static func action(
        outputTime: TimeInterval,
        isAvailable: Bool,
        cameraTime: TimeInterval,
        masterRate: Float,
        cameraRate: Float,
        cameraFrameRate: Double,
        hasPendingSeek: Bool,
        force: Bool
    ) -> EditorCameraSyncAction {
        guard isAvailable else { return .pauseAndHide }
        guard !hasPendingSeek || force else { return .waitForPendingSeek }
        let safeCameraFrameRate = max(cameraFrameRate, 1)
        let tolerance = max(1.5 / safeCameraFrameRate, 0.040)
        if force || !cameraTime.isFinite || abs(cameraTime - outputTime) > tolerance {
            return .seek(outputTime, tolerance: tolerance / 2)
        }
        if masterRate == 0 {
            return cameraRate == 0 ? .none : .matchRate(0)
        }
        return cameraRate == masterRate ? .none : .matchRate(masterRate)
    }
}

@MainActor
protocol EditorPlaybackTransport: AnyObject {
    var item: AVPlayerItem? { get }
    var currentTimeSeconds: TimeInterval { get }
    var playbackRate: Float { get }
    var playbackClockIsAdvancing: Bool { get }
    func playTransport()
    func playTransportImmediately(atRate rate: Float)
    func playTransport(
        at itemTime: CMTime,
        hostTime: CMTime,
        rate: Float
    )
    func pauseTransport()
    func cancelPendingSeeks()
    func seek(
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    )
    func prerollTransport(atRate rate: Float) async -> Bool
}

extension AVPlayer: EditorPlaybackTransport {
    var item: AVPlayerItem? { currentItem }
    var currentTimeSeconds: TimeInterval { currentTime().seconds }
    var playbackRate: Float { rate }
    var playbackClockIsAdvancing: Bool { timeControlStatus == .playing }

    func playTransport() {
        automaticallyWaitsToMinimizeStalling = true
        play()
    }
    func playTransportImmediately(atRate rate: Float) { playImmediately(atRate: rate) }
    func playTransport(at itemTime: CMTime, hostTime: CMTime, rate: Float) {
        playAligned(rate, time: itemTime, host: hostTime)
    }
    func pauseTransport() {
        cancelPendingPrerolls()
        pause()
        automaticallyWaitsToMinimizeStalling = false
    }
    func cancelPendingSeeks() { currentItem?.cancelPendingSeeks() }

    func prerollTransport(atRate rate: Float) async -> Bool {
        guard status == .readyToPlay, currentItem?.status == .readyToPlay,
              self.rate == 0, !automaticallyWaitsToMinimizeStalling else { return false }
        return await withCheckedContinuation { continuation in
            preroll(atRate: rate) { continuation.resume(returning: $0) }
        }
    }
}

extension EditorPlaybackTransport {
    func seekTransport(
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            seek(
                to: time,
                toleranceBefore: toleranceBefore,
                toleranceAfter: toleranceAfter
            ) { continuation.resume(returning: $0) }
        }
    }
}

@MainActor
@Observable
final class EditorPlaybackRestingClock {
    private(set) var time: TimeInterval = 0
    func publish(_ value: TimeInterval) {
        if abs(value - time) > 0.000_5 { time = value }
    }
}

@MainActor
@Observable
final class EditorPlaybackFrameClock {
    var revision: UInt64 = 0
    var isDecodingCamera = false
}

import CoreImage
import Foundation
@preconcurrency import Vision

struct CameraBeautyFrame: Sendable {
    struct Identity: Equatable, Sendable {
        let sourceID: UUID?
        let mediaGeneration: UInt64
        let discontinuityID: UInt64
    }
    let tracker: CameraBeautyTracker
    let time: TimeInterval
    var sourceID: UUID? = nil
    var mediaGeneration: UInt64 = 0
    var discontinuityID: UInt64 = 0
    var identity: Identity {
        Identity(sourceID: sourceID, mediaGeneration: mediaGeneration, discontinuityID: discontinuityID)
    }
}

/// Geometry and strength only: never blend successive image recipes, which
/// would retain a growing chain of camera buffers and blur moving faces.
struct CameraBeautyContinuity {
    struct Track {
        let id: UUID
        var region: CameraBeautyRenderer.FaceRegion
        var target: CameraBeautyRenderer.FaceRegion
        var lastDetection: TimeInterval
    }
    private(set) var tracks: [Track] = []
    private var lastTime: TimeInterval?

    mutating func update(at time: TimeInterval, detected: [CameraBeautyRenderer.FaceRegion]?,
                         tracked: [UUID: CGRect] = [:]) -> [Track] {
        let firstFrame = lastTime == nil
        let dt = max(time - (lastTime ?? time - 1.0 / 30), 0)
        lastTime = time
        for index in tracks.indices {
            if let bounds = tracked[tracks[index].id] {
                tracks[index].target = Self.remap(tracks[index].target, to: bounds)
            }
        }
        var unmatched = Set(tracks.indices)
        for region in detected ?? [] {
            let match = unmatched.min { Self.distance(tracks[$0].target.bounds, region.bounds)
                < Self.distance(tracks[$1].target.bounds, region.bounds) }
            if let index = match, Self.distance(tracks[index].target.bounds, region.bounds) < 0.9 {
                unmatched.remove(index)
                var next = Self.remap(tracks[index].target, to: region.bounds)
                for slot in region.protectedRegions.indices {
                    let feature = region.protectedRegions[slot]
                    if slot >= next.protectedRegions.count { next.protectedRegions.append(feature) }
                    else if !feature.isNull { next.protectedRegions[slot] = feature }
                }
                if !region.contourPoints.isEmpty {
                    next.contourPoints = region.contourPoints
                }
                for slot in region.protectedPolygons.indices {
                    let poly = region.protectedPolygons[slot]
                    if slot >= next.protectedPolygons.count { next.protectedPolygons.append(poly) }
                    else if !poly.isEmpty { next.protectedPolygons[slot] = poly }
                }
                next.roll = region.roll
                tracks[index].target = next
                tracks[index].lastDetection = time
            } else {
                var next = region
                // A fresh paused/seek frame must show the requested strength
                // immediately; only a later reacquisition needs a fade-in.
                next.opacity = firstFrame ? 1 : 0
                tracks.append(Track(id: UUID(), region: next, target: region, lastDetection: time))
            }
        }
        for index in tracks.indices {
            tracks[index].region = Self.stabilize(tracks[index].region, toward: tracks[index].target, dt: dt)
            // Brief occlusion keeps the effect; prolonged loss fades it away.
            let age = time - tracks[index].lastDetection
            let target = min(max(1 - (age - 0.4) / 0.3, 0), 1)
            let current = tracks[index].region.opacity
            let step = dt / 0.12
            tracks[index].region.opacity = current + min(max(target - current, -step), step)
        }
        tracks.removeAll { time - $0.lastDetection > 0.7 && $0.region.opacity <= 0.001 }
        return tracks
    }

    private static func stabilize(_ old: CameraBeautyRenderer.FaceRegion,
                                  toward target: CameraBeautyRenderer.FaceRegion, dt: Double) -> CameraBeautyRenderer.FaceRegion {
        let a = old.bounds, b = target.bounds
        let size = max(a.width, a.height, 0.001)
        let movement = hypot(a.midX - b.midX, a.midY - b.midY)
        // Lock tightly to head motion (~22ms base, snapping faster on rapid turns)
        // while keeping a small stationary deadband so still faces never pump.
        let positionAlpha = 1 - exp(-dt / (0.022 / (1 + movement / size * 45)))
        let sizeAlpha = 1 - exp(-dt / 0.055)
        let rollAlpha = 1 - exp(-dt / 0.030)
        func approach(_ from: Double, _ to: Double, alpha: Double, tolerance: Double) -> Double {
            abs(to - from) <= tolerance ? from : from + (to - from) * alpha
        }
        let width = approach(a.width, b.width, alpha: sizeAlpha, tolerance: a.width * 0.008)
        let height = approach(a.height, b.height, alpha: sizeAlpha, tolerance: a.height * 0.008)
        let x = approach(a.midX, b.midX, alpha: positionAlpha, tolerance: size * 0.004)
        let y = approach(a.midY, b.midY, alpha: positionAlpha, tolerance: size * 0.004)
        let bounds = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
        var result = remap(old, to: bounds)
        result.roll = approach(old.roll, target.roll, alpha: rollAlpha, tolerance: 0.008)
        let previousMapped = result.protectedRegions
        // Landmark slots are stable (left eye, right eye, brows, lips). Smooth
        // in face-local coordinates with fast convergence so eyes/lips never lag
        // behind the face during turns or nods.
        let featureAlpha = 1 - exp(-dt / 0.025)
        func localPoint(_ pt: CGPoint, in face: CGRect) -> CGPoint {
            CGPoint(x: (pt.x - face.minX) / max(face.width, 0.0001),
                    y: (pt.y - face.minY) / max(face.height, 0.0001))
        }
        func worldPoint(_ local: CGPoint, in face: CGRect) -> CGPoint {
            CGPoint(x: face.minX + local.x * face.width,
                    y: face.minY + local.y * face.height)
        }
        func smoothPoints(_ oldPts: [CGPoint], toward targetPts: [CGPoint]) -> [CGPoint] {
            guard !targetPts.isEmpty else { return [] }
            guard oldPts.count == targetPts.count else {
                return targetPts.map { worldPoint(localPoint($0, in: b), in: bounds) }
            }
            return zip(oldPts, targetPts).map { oldPt, targetPt in
                let lo = localPoint(oldPt, in: a)
                let lt = localPoint(targetPt, in: b)
                let nextLocal = CGPoint(
                    x: approach(lo.x, lt.x, alpha: featureAlpha, tolerance: 0.006),
                    y: approach(lo.y, lt.y, alpha: featureAlpha, tolerance: 0.006)
                )
                return worldPoint(nextLocal, in: bounds)
            }
        }
        if !target.contourPoints.isEmpty {
            result.contourPoints = smoothPoints(old.contourPoints, toward: target.contourPoints)
        }
        if !target.protectedPolygons.isEmpty {
            result.protectedPolygons = target.protectedPolygons.enumerated().map { slot, poly in
                let prev = slot < old.protectedPolygons.count ? old.protectedPolygons[slot] : []
                guard !poly.isEmpty else {
                    return slot < result.protectedPolygons.count ? result.protectedPolygons[slot] : []
                }
                return smoothPoints(prev, toward: poly)
            }
        }
        result.protectedRegions = target.protectedRegions.enumerated().map { slot, feature in
            let previous = slot < old.protectedRegions.count ? old.protectedRegions[slot] : .null
            guard !feature.isNull else {
                return slot < previousMapped.count ? previousMapped[slot] : .null
            }
            func local(_ rect: CGRect, in face: CGRect) -> CGRect {
                CGRect(x: (rect.minX - face.minX) / face.width, y: (rect.minY - face.minY) / face.height,
                       width: rect.width / face.width, height: rect.height / face.height)
            }
            var value = local(feature, in: b)
            if !previous.isNull {
                let oldValue = local(previous, in: a)
                value = CGRect(
                    x: approach(oldValue.minX, value.minX, alpha: featureAlpha, tolerance: 0.008),
                    y: approach(oldValue.minY, value.minY, alpha: featureAlpha, tolerance: 0.008),
                    width: approach(oldValue.width, value.width, alpha: featureAlpha, tolerance: 0.008),
                    height: approach(oldValue.height, value.height, alpha: featureAlpha, tolerance: 0.008))
            }
            return CGRect(x: bounds.minX + value.minX * bounds.width, y: bounds.minY + value.minY * bounds.height,
                          width: value.width * bounds.width, height: value.height * bounds.height)
        }
        return result
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> Double {
        let size = max(a.width, a.height, b.width, b.height, 0.001)
        return hypot(a.midX - b.midX, a.midY - b.midY) / size
            + abs(log(max(b.width, 0.001) / max(a.width, 0.001))) * 0.3
    }

    private static func remap(_ region: CameraBeautyRenderer.FaceRegion, to bounds: CGRect) -> CameraBeautyRenderer.FaceRegion {
        let old = region.bounds
        guard old.width > 0, old.height > 0 else { return region }
        func mapPoint(_ pt: CGPoint) -> CGPoint {
            CGPoint(
                x: bounds.minX + (pt.x - old.minX) / old.width * bounds.width,
                y: bounds.minY + (pt.y - old.minY) / old.height * bounds.height
            )
        }
        var result = region
        result.bounds = bounds
        result.contourPoints = region.contourPoints.map(mapPoint)
        result.protectedPolygons = region.protectedPolygons.map { $0.map(mapPoint) }
        result.protectedRegions = region.protectedRegions.map {
            guard !$0.isNull else { return .null }
            return CGRect(x: bounds.minX + ($0.minX - old.minX) / old.width * bounds.width,
                   y: bounds.minY + ($0.minY - old.minY) / old.height * bounds.height,
                   width: $0.width / old.width * bounds.width, height: $0.height / old.height * bounds.height)
        }
        return result
    }
}

/// One owner per live processor, preview surface or export job. All Vision
/// state is serialized; source changes and seeks cannot borrow another face.
final class CameraBeautyTracker: @unchecked Sendable {
    static let maximumTrackingGap: TimeInterval = 0.3
    private let lock = NSLock()
    private let runsDetectionAsynchronously: Bool
    private let analysisQueue = DispatchQueue(
        label: "cn.laogou.dogsc.camera-beauty-vision",
        qos: .utility
    )
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var sequence = VNSequenceRequestHandler()
    private var requests: [UUID: VNTrackObjectRequest] = [:]
    private var trackingBounds: [UUID: CGRect] = [:]
    private var continuity = CameraBeautyContinuity()
    private var identity: CameraBeautyFrame.Identity?
    private var extent = CGRect.zero
    private var lastTime: TimeInterval?
    private var lastDetection = -Double.infinity
    private var lastSource: CIImage?
    private var lastRegions: [CameraBeautyRenderer.FaceRegion] = []
    private var epoch: UInt64 = 0
    private var asyncAnalysisInFlight = false
    private var cachedMaskExtent = CGRect.zero
    private var cachedMaskRegions: [CameraBeautyRenderer.FaceRegion] = []
    private var cachedMask: CIImage?
    private struct AsyncVisionJob: @unchecked Sendable {
        let epoch: UInt64
        let shouldDetect: Bool
        let frameTime: TimeInterval
        let image: CIImage
        let requests: [UUID: VNTrackObjectRequest]
        let previousBounds: [UUID: CGRect]
        let trackTargets: [UUID: CGRect]
        let sequence: VNSequenceRequestHandler
        let context: CIContext
    }

    private let detect: (CIImage, CIContext) -> [CameraBeautyRenderer.FaceRegion]

    init(
        runsDetectionAsynchronously: Bool = false,
        detect: @escaping (CIImage, CIContext) -> [CameraBeautyRenderer.FaceRegion] = CameraBeautyRenderer.detectFaces
    ) {
        self.runsDetectionAsynchronously = runsDetectionAsynchronously
        self.detect = detect
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        clear()
    }

    private func clear() {
        epoch &+= 1
        sequence = VNSequenceRequestHandler()
        requests = [:]
        trackingBounds = [:]
        continuity = CameraBeautyContinuity()
        identity = nil
        lastTime = nil
        lastDetection = -.infinity
        lastSource = nil
        lastRegions = []
        cachedMaskExtent = .zero
        cachedMaskRegions = []
        cachedMask = nil
    }

    /// Returns a cached blurred face mask when the tracked face geometry has
    /// not changed (e.g. paused slider drags or a steady face), avoiding per-frame
    /// CPU `CGContext` mask rasterization.
    func faceMask(for source: CIImage, frame: CameraBeautyFrame) -> CIImage? {
        let resolved = regions(for: source, frame: frame)
        guard !resolved.isEmpty else { return nil }
        lock.lock()
        if cachedMaskExtent == source.extent,
           cachedMaskRegions.count == resolved.count,
           zip(cachedMaskRegions, resolved).allSatisfy({ $0.isMaskEquivalent(to: $1) }),
           let cached = cachedMask {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let mask = CameraBeautyRenderer.faceMask(extent: source.extent, regions: resolved) else {
            return nil
        }
        lock.lock()
        cachedMaskExtent = source.extent
        cachedMaskRegions = resolved
        cachedMask = mask
        lock.unlock()
        return mask
    }

    func regions(for source: CIImage, frame: CameraBeautyFrame) -> [CameraBeautyRenderer.FaceRegion] {
        lock.lock()
        guard frame.time.isFinite else {
            clear()
            lock.unlock()
            return []
        }
        let isDiscontinuity = identity != frame.identity || extent != source.extent
            || lastTime.map({ frame.time < $0 || frame.time - $0 > Self.maximumTrackingGap }) == true
        if isDiscontinuity {
            clear()
        }
        identity = frame.identity
        extent = source.extent
        lastTime = frame.time
        if lastSource === source {
            let regions = lastRegions
            lock.unlock()
            return regions
        }
        // During continuous live preview playback, keep renderQueue free of
        // 15-35ms Vision calls: interpolate smoothly on-frame while at most one
        // background analysis job updates landmarks/tracking asynchronously.
        // When no face is currently visible, back off detection from 25 Hz to
        // 4 Hz so an empty webcam view does not burn CPU/ANE continuously.
        if runsDetectionAsynchronously, !isDiscontinuity {
            let faces = continuity.update(at: frame.time, detected: nil, tracked: [:])
            lastSource = source
            lastRegions = faces.map(\.region)
            let result = lastRegions
            let detectionInterval: TimeInterval = lastRegions.isEmpty ? 0.25 : 0.04
            let shouldDetect = frame.time - lastDetection >= detectionInterval
            let needsWork = shouldDetect || !requests.isEmpty
            if !asyncAnalysisInFlight, needsWork {
                asyncAnalysisInFlight = true
                let job = AsyncVisionJob(
                    epoch: epoch,
                    shouldDetect: shouldDetect,
                    frameTime: frame.time,
                    image: CameraBeautyRenderer.analysisImage(source),
                    requests: requests,
                    previousBounds: trackingBounds,
                    trackTargets: Dictionary(
                        uniqueKeysWithValues: continuity.tracks.map { ($0.id, $0.target.bounds) }
                    ),
                    sequence: sequence,
                    context: context
                )
                lock.unlock()
                analysisQueue.async { [weak self] in
                    guard let self else { return }
                    let (tracked, resetSequence) = Self.performTracking(
                        requests: job.requests,
                        previousBounds: job.previousBounds,
                        trackTargets: job.trackTargets,
                        sequence: job.sequence,
                        image: job.image
                    )
                    let detected = job.shouldDetect ? self.detect(job.image, job.context) : nil
                    self.lock.lock()
                    self.asyncAnalysisInFlight = false
                    if self.epoch == job.epoch {
                        if resetSequence {
                            self.sequence = VNSequenceRequestHandler()
                            self.requests = [:]
                            self.trackingBounds = [:]
                        } else {
                            for (id, bounds) in tracked.updatedBounds {
                                self.trackingBounds[id] = bounds
                            }
                        }
                        if job.shouldDetect {
                            self.lastDetection = job.frameTime
                        }
                        let updatedFaces = self.continuity.update(
                            at: max(job.frameTime, self.lastTime ?? job.frameTime),
                            detected: detected,
                            tracked: tracked.remappedTargets
                        )
                        self.syncTrackRequestsLocked(for: updatedFaces)
                        self.lastRegions = updatedFaces.map(\.region)
                    }
                    self.lock.unlock()
                }
                return result
            }
            lock.unlock()
            return result
        }

        let image = CameraBeautyRenderer.analysisImage(source)
        let trackTargets = Dictionary(
            uniqueKeysWithValues: continuity.tracks.map { ($0.id, $0.target.bounds) }
        )
        let (tracked, resetSequence) = Self.performTracking(
            requests: requests,
            previousBounds: trackingBounds,
            trackTargets: trackTargets,
            sequence: sequence,
            image: image
        )
        if resetSequence {
            sequence = VNSequenceRequestHandler()
            requests = [:]
            trackingBounds = [:]
        } else {
            for (id, bounds) in tracked.updatedBounds {
                trackingBounds[id] = bounds
            }
        }
        var detected: [CameraBeautyRenderer.FaceRegion]?
        if frame.time - lastDetection >= 0.04 {
            detected = detect(image, context)
            lastDetection = frame.time
        }
        let faces = continuity.update(at: frame.time, detected: detected, tracked: tracked.remappedTargets)
        syncTrackRequestsLocked(for: faces)
        lastSource = source
        lastRegions = faces.map(\.region)
        let result = lastRegions
        lock.unlock()
        return result
    }

    private func syncTrackRequestsLocked(for faces: [CameraBeautyContinuity.Track]) {
        let ids = Set(faces.map(\.id))
        requests = requests.filter { ids.contains($0.key) }
        trackingBounds = trackingBounds.filter { ids.contains($0.key) }
        for face in faces where requests[face.id] == nil {
            let request = VNTrackObjectRequest(
                detectedObjectObservation: VNDetectedObjectObservation(boundingBox: face.region.bounds)
            )
            request.trackingLevel = runsDetectionAsynchronously ? .fast : .accurate
            requests[face.id] = request
        }
    }

    private static func performTracking(
        requests: [UUID: VNTrackObjectRequest],
        previousBounds: [UUID: CGRect],
        trackTargets: [UUID: CGRect],
        sequence: VNSequenceRequestHandler,
        image: CIImage
    ) -> ((remappedTargets: [UUID: CGRect], updatedBounds: [UUID: CGRect]), resetSequence: Bool) {
        guard !requests.isEmpty else { return (([:], [:]), false) }
        var remappedTargets: [UUID: CGRect] = [:]
        var updatedBounds: [UUID: CGRect] = [:]
        do {
            try sequence.perform(Array(requests.values), on: image, orientation: .up)
            for (id, request) in requests {
                if let observation = request.results?.first as? VNDetectedObjectObservation,
                   observation.confidence >= 0.5 {
                    let bounds = observation.boundingBox
                    if let previous = previousBounds[id], let targetBounds = trackTargets[id] {
                        let dx = bounds.midX - previous.midX
                        let dy = bounds.midY - previous.midY
                        if hypot(dx, dy) < max(targetBounds.width, targetBounds.height) * 0.35 {
                            remappedTargets[id] = targetBounds.offsetBy(dx: dx, dy: dy)
                        }
                    }
                    updatedBounds[id] = bounds
                    request.inputObservation = observation
                }
            }
            return ((remappedTargets, updatedBounds), false)
        } catch {
            return (([:], [:]), true)
        }
    }
}

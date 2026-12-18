import AVFoundation
import Foundation
import RecorderCore
import SwiftUI

struct TimelineWaveformSlot: Identifiable, Equatable {
    let id: UUID
    let x: CGFloat
    let width: CGFloat
    let sourceOffset: CGFloat
    var selected = false

    /// Leave the grip and the clip's coloured edge clear of the waveform.
    func mask(height: CGFloat, origin: CGFloat, expanded: Bool = false) -> Path {
        let clearGrip = expanded && selected && width >= TimelineTrimGrip.minimumInsideWidth
        let desired: CGFloat = clearGrip ? 9 : selected ? 3.1 : EditorTimelineClipGeometry.halfGap
        let inset = min(desired, max(0, (width - 0.5) / 2))
        let rect = CGRect(x: origin + inset, y: 2, width: max(width - 2 * inset, 0.5),
                          height: max(height - (selected ? 4.5 : 3), 1))
        return Path(roundedRect: rect, cornerRadius: 4)
    }
}

/// Both committed and draft waveforms use the same immutable audio placement.
/// Pixel sampling reads cached PCM peaks; it never reloads the recording.
struct EditorTimelineMergedWaveform: View {
    let system: [UUID: EditorTimelineWaveformData]
    let microphone: [UUID: EditorTimelineWaveformData]
    let systemPlan: TimelineMediaPlan?
    let microphonePlan: TimelineMediaPlan?
    let systemGains: [EditorTimelineWaveformGainRange]
    let microphoneGains: [EditorTimelineWaveformGainRange]
    /// Clips inserted on the main track that carry their own sound (an HTML
    /// motion's effects, an inserted video), mapped through the primary plan.
    var inserted: [WaveformEnvelopeChannel] = []
    let width: CGFloat
    let height: CGFloat
    let outputStart: TimeInterval
    let outputDuration: TimeInterval
    let expanded: Bool
    var slots: [TimelineWaveformSlot]? = nil
    var reordering = false
    var timelineEnvelope: WaveformEnvelopeModel?

    var request: WaveformEnvelopeRequest {
        var channels: [WaveformEnvelopeChannel] = []
        if let systemPlan {
            for id in system.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                if let data = system[id] { channels.append(.init(data: data, plan: systemPlan, gains: systemGains, sourceID: id)) }
            }
        }
        if let microphonePlan {
            for id in microphone.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                if let data = microphone[id] { channels.append(.init(data: data, plan: microphonePlan, gains: microphoneGains, sourceID: id)) }
            }
        }
        channels.append(contentsOf: inserted)
        return .init(channels: channels, count: WaveformEnvelopeRequest.sampleCount(for: width),
                     start: outputStart, duration: outputDuration)
    }

    var body: some View {
        WaveformEnvelopeCanvas(request: request, slots: slots, reordering: reordering,
                               expansion: expanded ? 1 : 0, timelineEnvelope: timelineEnvelope)
            .equatable()
            .frame(width: width, height: height)
            .animation(SpringMotion.fade, value: expanded)
            .allowsHitTesting(false)
    }
}

/// Drawing consumes a prepared envelope only. A compatible cached window is
/// projected by media time during zoom/scroll while the worker refines it.
private struct WaveformEnvelopeCanvas: View, @MainActor Animatable, @MainActor Equatable {
    @StateObject private var envelope: WaveformEnvelopeModel

    init(request: WaveformEnvelopeRequest, slots: [TimelineWaveformSlot]?, reordering: Bool,
         expansion: CGFloat, timelineEnvelope: WaveformEnvelopeModel?) {
        self.request = request
        self.slots = slots
        self.reordering = reordering
        self.expansion = expansion
        // The main lane shares its last rendered peaks with live zoom. A
        // lifted/reordered selection has a different time map and its own model.
        _envelope = StateObject(wrappedValue: timelineEnvelope ?? WaveformEnvelopeModel())
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.request == rhs.request && lhs.expansion == rhs.expansion
            && lhs.slots == rhs.slots && lhs.reordering == rhs.reordering
    }

    let request: WaveformEnvelopeRequest
    let slots: [TimelineWaveformSlot]?
    let reordering: Bool
    var expansion: CGFloat
    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }
    var body: some View {
        let ink = EditorTheme.secondaryText
        let inverted = EditorTheme.onAccentFill
        let expanded = expansion > 0.01
        let prepared = envelope.displayed
        // Keep the worker and its previous samples alive across a drag. Even
        // with many visible clips the envelope is built once, not per clip.
        GeometryReader { geometry in
            let size = geometry.size
            let path = outline(prepared, size: size)
            if let slots, reordering, !path.isEmpty {
                ForEach(slots) { slot in
                    Canvas { context, _ in
                        context.clip(to: slot.mask(height: size.height, origin: 0, expanded: expanded))
                        context.translateBy(x: -(slot.x + slot.sourceOffset), y: 0)
                        context.fill(path, with: .color(slot.selected ? inverted : ink))
                    }
                    .frame(width: slot.width, height: size.height)
                    .timelineSlotOffset(x: slot.x, reordering: true)
                    .transition(.identity)
                }
            } else {
                Canvas { context, _ in
                    guard !path.isEmpty else { return }
                    guard let slots else {
                        // Only the lifted group paints without slots.
                        context.fill(path, with: .color(inverted))
                        return
                    }
                    var normal = Path(), selected = Path()
                    for slot in slots {
                        let mask = slot.mask(height: size.height, origin: slot.x, expanded: expanded)
                        if slot.selected { selected.addPath(mask) } else { normal.addPath(mask) }
                    }
                    if !normal.isEmpty {
                        var unselected = context
                        unselected.clip(to: normal)
                        unselected.fill(path, with: .color(ink))
                    }
                    if !selected.isEmpty {
                        context.clip(to: selected)
                        context.fill(path, with: .color(inverted))
                    }
                }
            }
        }
        .onChange(of: request, initial: true) { _, request in envelope.update(request) }
    }

    private func outline(_ prepared: WaveformEnvelopeResult?, size: CGSize) -> Path {
        guard let prepared, !prepared.samples.isEmpty,
              prepared.request.duration > 0, request.duration > 0 else { return Path() }
        let origin = (prepared.request.start - request.start) / request.duration
        let span = prepared.request.duration / request.duration
        let shape = WaveformEnvelopeShape(samples: prepared.samples, expansion: expansion)
        return shape.path(in: CGRect(x: 0, y: 0, width: span * size.width, height: size.height))
            .offsetBy(dx: origin * size.width, dy: 0)
    }
}

struct WaveformEnvelopeChannel: Equatable, Sendable {
    let data: EditorTimelineWaveformData
    let plan: TimelineMediaPlan
    let gains: [EditorTimelineWaveformGainRange]
    /// Set for an inserted clip's own sound: only slices playing that file
    /// read these samples (the plan is the whole primary plan).
    var mediaAudioPath: String?
    var sourceID: UUID?
    /// A reattached soundtrack may contain several independently trimmed
    /// parts. Each belongs to one occurrence, even when the file is reused.
    var linked: [UUID: [AudioClip]] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data.version == rhs.data.version && lhs.data.sourceRange == rhs.data.sourceRange
            && lhs.plan == rhs.plan && lhs.gains == rhs.gains && lhs.mediaAudioPath == rhs.mediaAudioPath
            && lhs.sourceID == rhs.sourceID && lhs.linked == rhs.linked
    }

    func amplitude(at time: TimeInterval, slice: TimelineMediaSlice) -> Double {
        guard sourceID == nil || slice.sourceID == sourceID else { return 0 }
        if !linked.isEmpty, let parts = linked[slice.segmentID] {
            var loudest = 0.0
            for part in parts where !part.isMuted && part.volume > 0
                && time >= part.timing.startTime && time < part.timing.endTime {
                let position = part.sourceStart + (time - part.timing.startTime) * part.playbackRate
                let peak = EditorTimelineWaveformPresentation.peak(samples: data.samples,
                    duration: data.sourceRange.duration, atTrackTime: position)
                loudest = max(loudest, min(peak * data.displayGain, 1) * min(part.volume, 1))
            }
            return loudest
        }
        let gain = EditorTimelineWaveformPresentation.volumeGain(at: time, ranges: gains)
        guard gain > 0 else { return 0 }
        if let mediaAudioPath {
            guard slice.media?.ownAudioPath == mediaAudioPath else { return 0 }
        }
        let peak = EditorTimelineWaveformPresentation.peak(samples: data.samples,
            sourceRange: data.sourceRange, slice: slice, sourceID: sourceID, atOutputTime: time)
        guard peak.isFinite, peak > 0.001 else { return 0 }
        return min(peak * data.displayGain, 1) * gain
    }
}

struct WaveformEnvelopeRequest: Equatable, Sendable {
    static func sampleCount(for width: CGFloat) -> Int { min(max(Int(ceil(width / 2)), 2), 4096) }

    let channels: [WaveformEnvelopeChannel]
    let count: Int
    let start: TimeInterval
    let duration: TimeInterval

    func sample(isCancelled: () -> Bool = { Task.isCancelled }) -> [Double]? {
        guard !channels.isEmpty else { return [] }
        // Sources in one lane share a media plan. Resolve each drawing time
        // once per plan instead of copying/searching the full slice placement
        // separately for every source and every inserted sound.
        var groups: [(plan: TimelineMediaPlan, channels: [WaveformEnvelopeChannel])] = []
        for channel in channels {
            if let index = groups.firstIndex(where: { $0.plan == channel.plan }) {
                groups[index].channels.append(channel)
            } else {
                groups.append((channel.plan, [channel]))
            }
        }
        var values = [Double](repeating: 0, count: count)
        let step = duration / Double(count)
        for index in values.indices {
            if index.isMultiple(of: 128), isCancelled() { return nil }
            // Take the peak across each drawing cell, not just its midpoint.
            // Both sources contribute to one envelope; their own timing and
            // mute/volume settings are respected before the visual merge.
            for fraction in [0.2, 0.5, 0.8] {
                let time = start + (Double(index) + fraction) * step
                for group in groups {
                    guard let slice = group.plan.slice(atOutputTime: time) else { continue }
                    for channel in group.channels {
                        values[index] = max(values[index], channel.amplitude(at: time, slice: slice))
                    }
                }
            }
        }
        return values
    }
}

struct WaveformEnvelopeShape: Shape {
    let samples: [Double]
    var expansion: CGFloat
    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard samples.count > 1 else { return Path() }
        let progress = min(max(expansion, 0), 1)
        let band = EditorTimelineClipGeometry.waveformBand(in: rect)
        let center = band.midY + (rect.height * 0.50 - band.midY) * progress
        let compactAmplitude = band.height * 0.38
        let amplitude = compactAmplitude + (rect.height * 0.30 - compactAmplitude) * progress
        let step = rect.width / CGFloat(samples.count - 1)
        func peakHeight(at index: Int) -> CGFloat {
            // Boosted audio must stay inside the compact band. The expanded
            // endpoint keeps its existing envelope and display gain unchanged.
            let compactPeak = min(samples[index], 1)
            let peak = compactPeak + (samples[index] - compactPeak) * Double(progress)
            return CGFloat(peak) * amplitude
        }
        var path = Path()
        var runStart: Int?
        func closeRun(at end: Int) {
            guard let start = runStart else { return }
            path.addLine(to: CGPoint(x: min((CGFloat(end) + 0.5) * step, rect.width), y: center))
            for index in stride(from: end, through: start, by: -1) {
                path.addLine(to: CGPoint(x: CGFloat(index) * step,
                                        y: center + peakHeight(at: index)))
            }
            path.closeSubpath()
            runStart = nil
        }
        for index in samples.indices {
            guard samples[index] > 0.0001 else {
                if runStart != nil { closeRun(at: max(index - 1, 0)) }
                continue
            }
            let x = CGFloat(index) * step
            if runStart == nil {
                runStart = index
                path.move(to: CGPoint(x: max(x - step / 2, 0), y: center))
            }
            path.addLine(to: CGPoint(x: x, y: center - peakHeight(at: index)))
        }
        if runStart != nil { closeRun(at: samples.count - 1) }
        // The compact strip has a continuous zero line through rests, even
        // between decaying peaks. No channels means no path (guard above).
        // Keep silence empty in the expanded waveform editor.
        if progress < 1 {
            let half = band.height * 0.009 * (1 - progress)
            path.addRect(CGRect(x: 0, y: center - half, width: rect.width, height: 2 * half))
        }
        return path
    }
}

extension WaveformEnvelopeChannel {
    /// Reuse the playback placement rules with the *displayed* slices, so a
    /// live trim, reorder or rate change doesn't wait for a new composition.
    static func mainTrack(plan: TimelineMediaPlan, project: RecorderProject,
                          inputs: [String: EditorMediaInput],
                          waveforms: [String: EditorTimelineWaveformData]) -> [Self] {
        guard !inputs.isEmpty, !waveforms.isEmpty else { return [] }
        let timeline = project.timeline
        var gains: [EditorTimelineWaveformGainRange] = []
        var linked: [String: [UUID: [AudioClip]]] = [:]
        for slice in plan.slices {
            let settings = timeline.primarySegmentAudioOverrides[slice.segmentID]
            if let attachment = settings?.videoAudio {
                guard case .linked = attachment else { continue }
                let parts = timeline.linkedPrimaryAudio(for: slice.segmentID,
                    timing: .init(startTime: slice.outputStart, duration: slice.duration),
                    sourceStart: slice.sourceStart, rate: slice.sourceTimeScale, audio: project.audio)
                for part in parts {
                    linked[part.sourcePath, default: [:]][slice.segmentID, default: []].append(part)
                }
            } else if let media = slice.media {
                let gain = settings?.isSystemMuted == true ? 0 : settings?.systemVolume ?? media.transferSound?.volume ?? 1
                gains.append(.init(startTime: slice.outputStart, endTime: slice.outputEnd, gain: gain))
            }
        }
        return waveforms.keys.sorted().compactMap { path in
            guard let data = waveforms[path], inputs[path]?.version == data.version else { return nil }
            return Self(data: data, plan: plan, gains: gains, mediaAudioPath: path, linked: linked[path] ?? [:])
        }
    }
}

enum EditorTimelineInsertedWaveformLoader {
    /// Decodes (or reads from the shared cache) each inserted file's sound.
    /// Files without an audio track are simply absent.
    static func load(
        inputs: [String: EditorMediaInput],
        cached: [String: EditorTimelineWaveformData],
        cache: EditorTimelineWaveformCache = .shared
    ) async -> [String: EditorTimelineWaveformData] {
        var result: [String: EditorTimelineWaveformData] = [:]
        for (path, input) in inputs {
            guard !Task.isCancelled else { break }
            if let previous = cached[path], previous.version == input.version {
                result[path] = previous
                continue
            }
            guard let track = try? await AVURLAsset(url: input.url).loadTracks(withMediaType: .audio).first,
                  let range = try? await track.load(.timeRange), range.start.isNumeric, range.duration.isNumeric,
                  let sourceRange = MediaTimeRange(start: range.start.seconds, duration: range.duration.seconds)
            else { continue }
            if let data = await EditorTimelineWaveformLoader.load(input: input, sourceRange: sourceRange,
                                                                  cached: nil, cache: cache) {
                result[path] = data
            }
        }
        return result
    }
}

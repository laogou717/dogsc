import AVFoundation
import RecorderCore
import SwiftUI

/// Read only. Opening the project through the editor here would move its recent
/// entry, repair media and replace the running editor's package-relative root.
struct ProjectTrace: Sendable {
    struct Piece: Sendable {
        var start: Double
        var end: Double
        var source: Double
        var rate: Double
        var video: URL?
        var image: URL?
        var audio: URL?
        var offset: Double
    }
    struct Cue: Sendable {
        let time: Double
        let title: String
    }
    let created: Date
    let duration: Double
    let parts: [Piece]
    let markers: [Cue]
    let zooms: [ClosedRange<Double>]
    let empty: Bool
    let fps: Int

    static func load(_ url: URL) async throws -> Self {
        let item = try ProjectStore.loadProject(at: url, readOnly: true)
        return try await make(item.project, session: item.session)
    }

    static func make(_ project: RecorderProject, session: RecordingSession) async throws -> Self {
        let sources = Dictionary(uniqueKeysWithValues: project.sources.map { ($0.id, $0.media) })
        func local(_ path: String?) -> URL? {
            path.flatMap { ProjectStore.resolveMediaPath($0, session: session) }
        }
        let empty = project.awaitingFirstImport
        var lengths = [UUID: Double]()
        if !empty {
            switch project.timeline.sourceSequence {
            case .fullRecording:
                if let url = local(project.media?.screen.relativePath),
                   let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first {
                    lengths[RecordingSource.primaryID] = try await track.load(.timeRange).duration.seconds
                }
            case .edited(let segments):
                // An edited project already records all retained source bounds.
                for s in segments where s.media == nil {
                    lengths[s.resolvedSourceID] = max(lengths[s.resolvedSourceID] ?? 0, s.sourceEnd)
                }
            }
        }
        let map = empty ? nil : try TimelineMap(sourceSequence: project.timeline.sourceSequence, sourceDurations: lengths)
        var resolved = [String: URL]()
        func resolve(_ path: String?) -> URL? {
            guard let path else { return nil }
            if let url = resolved[path] { return url }
            let url = local(path)
            resolved[path] = url
            return url
        }
        let pieces = (map?.segments ?? []).map { s -> Piece in
            let media = s.media
            let manifest = media == nil ? sources[s.sourceID] : nil
            let mic = manifest?.microphone
            let video = resolve(media?.path ?? manifest?.screen.relativePath)
            return Piece(start: s.outputStart, end: s.outputEnd, source: s.sourceStart, rate: s.playbackRate,
                         video: video, image: resolve(media?.imagePath),
                         audio: media == nil ? (resolve(mic?.relativePath) ?? video) : resolve(media?.ownAudioPath),
                         offset: (mic?.sourceStartTime ?? 0) - (mic?.startOffset ?? 0))
        }
        var cues = [Cue]()
        if let map {
            for marker in project.recordingMarkers {
                for position in map.outputPositions(for: marker) {
                    cues.append(Cue(time: position.time, title: marker.name ?? "#\(marker.number)"))
                }
            }
        }
        return Self(created: project.createdAt, duration: map?.outputDuration ?? 0,
                    parts: pieces, markers: cues.sorted { $0.time < $1.time },
                    zooms: project.zoomAnimations.compactMap { $0.startTime < $0.endTime ? $0.startTime...$0.endTime : nil },
                    empty: empty, fps: project.exportSettings.frameRate.rawValue)
    }

    func frame(at time: Double) async -> CGImage? {
        guard let part = parts.first(where: { $0.end > time }) ?? parts.last else { return nil }
        if let photo = part.image, let source = CGImageSourceCreateWithURL(photo as CFURL, nil) {
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 500] as CFDictionary)
        }
        guard let video = part.video else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 512, height: 320)
        let instant = part.source + max(0, min(time, part.end - 0.035) - part.start) * part.rate
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        return try? await generator.image(at: CMTime(seconds: instant, preferredTimescale: 600)).image
    }

    /// Decode audio only on expansion. Project through each cut's source clock
    /// instead of stretching the unedited recording across the new runtime.
    func peaks(count: Int) async -> [Double] {
        var output = Array(repeating: 0.0, count: count)
        guard duration > 0 else { return [] }
        let groups = Dictionary(grouping: parts, by: \.audio)
        for (url, pieces) in groups {
            guard !Task.isCancelled else { return [] }
            guard let url, let data = try? await MediaAnalyzer.waveformWithRange(url, sampleCount: 3600),
                  !data.samples.isEmpty, data.range.duration > 0 else { continue }
            for p in pieces {
                let lo = max(0, Int(p.start / duration * Double(count)))
                let hi = min(count, Int(ceil(p.end / duration * Double(count))))
                for i in lo..<max(lo, hi) {
                    let t = (Double(i) + 0.5) * duration / Double(count)
                    let fraction = (p.source + (t - p.start) * p.rate + p.offset - data.range.start) / data.range.duration
                    guard fraction >= 0, fraction < 1 else { continue }
                    output[i] = data.samples[Int(fraction * Double(data.samples.count))]
                }
            }
        }
        return output
    }

    static func clock(_ time: Double) -> String {
        let t = Int(max(0, min(time.isFinite ? time : 0, 86_400_000)))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            : String(format: "%02d:%02d", t / 60, t % 60)
    }
}

struct LibraryTraceView: View {
    let trace: ProjectTrace
    let position: Double
    var expanded = false
    var miniature = false
    @State private var frames: [Int: CGImage] = [:]
    @State private var peaks: [Double] = []
    private let sampleCount = 11

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let focus = EditorTheme.focus
            let dim = EditorTheme.tertiaryText
            let seconds = max(0.01, trace.duration)
            func x(_ t: Double) -> CGFloat { w * min(1, max(0, t / seconds)) }
            let px = x(position)
            let y: CGFloat = expanded ? 26 : 8
            let band: CGFloat = expanded ? 42 : miniature ? 6 : 10
            func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: Color, _ r: CGFloat = 0) {
                guard width > 0 else { return }
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: r), with: .color(color))
            }
            var end: CGFloat = -1
            for mark in trace.markers {
                let left = x(mark.time)
                guard left > end, !expanded || abs(left - px) > 35 else { continue }
                bar(left, 0, expanded ? 5 : 3, expanded ? 10 : 5, dim, 1)
                end = left + 4
                if expanded {
                    let room = min(105, (left < px ? px - 32 : w) - left - 10)
                    if room > 32 {
                        ctx.draw(Text(verbatim: mark.title).font(.appUI(size: 11)).foregroundColor(EditorTheme.bodyText),
                                 in: CGRect(x: left+9, y: -2, width: room, height: 16))
                        end = left + room + 11
                    }
                }
            }
            if expanded {
                let step = w / Double(sampleCount)
                for i in 0..<sampleCount {
                    let rect = CGRect(x: step * Double(i), y: y, width: step - 2, height: band)
                    let path = Path(roundedRect: rect, cornerRadius: 5)
                    ctx.fill(path, with: .color(EditorTheme.controlWell))
                    if let frame = frames[i] {
                        var crop = ctx
                        crop.clip(to: path)
                        let scale = max(rect.width / Double(frame.width), band / Double(frame.height))
                        let sw = CGFloat(frame.width) * scale, sh = CGFloat(frame.height) * scale
                        crop.draw(Image(decorative: frame, scale: 1), in: CGRect(x: rect.midX-sw/2, y: rect.midY-sh/2, width: sw, height: sh))
                    }
                }
                for (i, peak) in peaks.enumerated() where peak > 0 {
                    let value = 10 * min(1, sqrt(peak))
                    bar(w * Double(i) / Double(peaks.count), y+band+13-value, 1.3, value*2, dim)
                }
            } else {
                for (i, part) in trace.parts.enumerated() {
                    let left = x(part.start), length = max(1, x(part.end) - left - 1.5)
                    bar(left, y, length, band, dim.opacity(i.isMultiple(of: 2) ? 0.46 : 0.33), 2)
                    bar(left, y, min(length, px-left), band, focus.opacity(0.52), 2)
                }
            }
            if !miniature {
                for span in trace.zooms {
                    let a = x(span.lowerBound), b = x(span.upperBound), d = min(16, (b-a)/4)
                    var p = Path()
                    p.move(to: CGPoint(x:a, y:h-2))
                    p.addCurve(to: .init(x:a+d, y:h-9), control1: .init(x:a+d*0.6, y:h-2), control2: .init(x:a+d*0.45, y:h-9))
                    p.addLine(to: .init(x:b-d, y:h-9))
                    p.addCurve(to: .init(x:b, y:h-2), control1: .init(x:b-d*0.45, y:h-9), control2: .init(x:b-d*0.6, y:h-2))
                    ctx.stroke(p, with: .color(focus.opacity(0.76)), lineWidth: 1.15)
                }
            }
            if expanded {
                let left = min(w-56, max(0, px-28))
                bar(left, 0, 56, 18, focus, 5)
                ctx.draw(Text(verbatim: ProjectTrace.clock(position)).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(EditorTheme.onAccentFill), at: CGPoint(x:left+28, y:9))
            }
            bar(px-0.75, y-4, 1.5, h-y+4, focus)
            bar(px-3, y-6, 6, 7, focus, 2)
        }
        .frame(height: expanded ? 108 : miniature ? 17 : 33)
        .task(id: expanded) {
            guard expanded else { return }
            for n in 0..<sampleCount {
                if Task.isCancelled { return }
                if frames[n] == nil { frames[n] = await trace.frame(at: trace.duration * (Double(n) + 0.5) / Double(sampleCount)) }
            }
        }
        .task(id: expanded) {
            if expanded && peaks.isEmpty { peaks = await trace.peaks(count: 390) }
        }
    }
}

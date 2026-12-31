import AppKit
import AVFoundation
import Observation
import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

/// A private working copy with its own undo history. Text, motion and sound
/// stay out of the project until the user chooses Apply.
@MainActor @Observable
final class TitleWorkshopModel {
    let request: TitleWorkshopRequest
    private(set) var draft: TitleTemplate
    var selected: UUID?
    private(set) var time: Double
    // An initial still is useful for editing. The first Play must nevertheless
    // include the entrance and its cue. An explicit seek always wins.
    private var showingPoster = true
    private(set) var showsSelectionPose = true
    var busy = false
    var problem: String?
    var playing = false
    var showSound = false
    var textFocus: String?
    var previewRatio: Double
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored private var undoStates = [Snapshot]()
    @ObservationIgnored private var redoStates = [Snapshot]()
    @ObservationIgnored private var lastChange: (String, Double)?
    @ObservationIgnored private var editingContinuously = false
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var audio: [AVAudioPlayer] = []

    private struct Snapshot {
        let draft: TitleTemplate
        let selected: UUID?
    }

    init(request: TitleWorkshopRequest, aspect: Double) {
        self.request = request
        draft = request.template
        time = request.template.poster
        previewRatio = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9
        if draft.isSingleDesign {
            let design = draft.motions[0].design
            if design?.scene == nil {
                selected = design?.textLayers.first?.id ?? design?.layers.last?.id
            }
            if request.startsInText {
                if let field = design?.scene?.definition.fields.first { textFocus = field.name }
                else if let first = design?.textLayers.first {
                    selected = first.id
                    textFocus = first.key
                }
            }
        }
    }

    static let ratios = [16.0 / 9, 9 / 16.0, 1, 4 / 3.0, 3 / 4.0]
    static func ratioName(_ ratio: Double) -> String {
        for (w, h) in [(16, 9), (9, 16), (1, 1), (4, 3), (3, 4)] where abs(ratio - Double(w) / Double(h)) < 0.001 {
            return "\(w):\(h)"
        }
        return ratio.formatted(.number.precision(.fractionLength(0...3))) + ":1"
    }

    func fitLayers(to ratio: Double?) {
        guard canDesign else { return }
        modify {
            $0.motions[0].design?.style.layerAspect = ratio.map { max(0.05, min(20, $0)) }
            if ratio == nil {
                $0.motions[0].design?.style.layerX = nil
                $0.motions[0].design?.style.layerY = nil
            }
        }
    }

    var isOccurrence: Bool { request.occurrence != nil }
    var canDesign: Bool { draft.isSingleDesign }
    var motion: TitleTemplate.Motion? { canDesign ? draft.motions.first : nil }
    var design: TitleDesign? { motion?.design }
    var selectedLayer: TitleDesign.Layer? { design?.layers.first { $0.id == selected } }
    var dirty: Bool { draft != request.template }

    /// An uninterrupted pointer gesture is always one undo step, even
    /// when the pointer rests on the canvas for a while.
    func continuousEdit(_ active: Bool) {
        editingContinuously = active
        lastChange = nil
    }

    /// Count shared images and audio only once. Consecutive drags share
    /// their data, while replacing a large picture repeatedly must be bounded.
    private func trimHistory(including updated: TitleTemplate) {
        var seen = Set(updated.files.keys)
        var bytes = 0
        for index in undoStates.indices.reversed() {
            for (key, data) in undoStates[index].draft.files where seen.insert(key).inserted {
                bytes += data.count
            }
            if bytes > 64 * 1024 * 1024 || undoStates.count - index > 60 {
                undoStates.removeFirst(index + 1)
                return
            }
        }
    }

    func modify(_ key: String? = nil, _ change: (inout TitleTemplate) throws -> Void) {
        guard !busy else { return }
        do {
            var updated = draft
            try change(&updated)
            updated.pruneFiles()
            guard updated != draft else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let merges = key.map { $0 == lastChange?.0 && (editingContinuously || now - (lastChange?.1 ?? 0) < 0.55) } ?? false
            if !merges {
                undoStates.append(.init(draft: draft, selected: selected))
                trimHistory(including: updated)
            }
            lastChange = key.map { ($0, now) }
            redoStates.removeAll()
            pause()
            draft = updated
            showsSelectionPose = true
            time = showingPoster ? draft.poster : min(time, draft.duration)
            canUndo = true
            canRedo = false
            problem = nil
        } catch { problem = appErrorDescription(error) }
    }

    func history(redo: Bool) {
        guard !busy, let previous = redo ? redoStates.popLast() : undoStates.popLast() else { return }
        pause()
        continuousEdit(false)
        let current = Snapshot(draft: draft, selected: selected)
        if redo { undoStates.append(current) } else { redoStates.append(current) }
        draft = previous.draft
        selected = previous.selected
        showsSelectionPose = true
        time = showingPoster ? draft.poster : min(time, draft.duration)
        problem = nil
        canRedo = !redoStates.isEmpty
        canUndo = !undoStates.isEmpty
    }

    func style<T>(_ key: WritableKeyPath<TitleDesign.Style, T>, default fallback: T) -> Binding<T> {
        Binding(get: { self.design?.style[keyPath: key] ?? fallback }, set: { value in
            self.modify("style.\(key)") { $0.motions[0].design?.style[keyPath: key] = value }
        })
    }

    func optionalStyle<T: Equatable>(_ key: WritableKeyPath<TitleDesign.Style, T?>, default fallback: T) -> Binding<T> {
        Binding(get: { self.design?.style[keyPath: key] ?? fallback }, set: { value in
            self.modify("picture.\(key)") {
                $0.motions[0].design?.style[keyPath: key] = value == fallback ? nil : value
            }
        })
    }

    func property<T>(_ key: WritableKeyPath<TitleDesign.Layer, T>, of source: TitleDesign.Layer) -> Binding<T> {
        Binding(get: {
            self.design?.layers.first { $0.id == source.id }?[keyPath: key] ?? source[keyPath: key]
        }, set: { value in
            self.changeLayer(source.id, key: "\(key)") { $0[keyPath: key] = value }
        })
    }

    func changeLayer(_ id: UUID, key: String, apply: (inout TitleDesign.Layer) -> Void) {
        guard let i = design?.layers.firstIndex(where: { $0.id == id }) else { return }
        modify(id.uuidString + key) { apply(&$0.motions[0].design!.layers[i]) }
    }

    func choose(_ id: UUID?) {
        showsSelectionPose = true
        showSound = false
        if id != selected {
            textFocus = nil
            lastChange = nil
            pause()
            selected = id
        }
    }

    /// Leave a newly inserted label readable. Prefer the closest clear row,
    /// without relocating existing content or preventing intentional overlap.
    private func availableRow(for item: TitleDesign.Layer) -> Double {
        let others = (design?.layers ?? []).filter { $0.kind == .text || $0.kind == .image }
        let candidates = [0.5, 0.72, 0.28, 0.84, 0.16, 0.62, 0.38]
        return candidates.first { y in
            y > item.height / 2 && y < 1 - item.height / 2 &&
            others.allSatisfy {
                abs($0.x - item.x) > ($0.width + item.width) / 2 ||
                abs($0.y - y) >= ($0.height + item.height) / 2 + 0.015
            }
        } ?? item.y
    }

    func insert(_ layer: TitleDesign.Layer, image: Data? = nil, arrange: Bool = true) {
        guard canDesign else { return }
        modify {
            guard ($0.motions[0].design?.layers.count ?? 0) < 32 else { throw TitleIssue.tooLarge }
            var item = layer
            if arrange, item.kind == .text || item.kind == .image { item.y = availableRow(for: item) }
            if let image { item.asset = try $0.add(image, type: "png") }
            if arrange && (item.kind == .box || item.kind == .ellipse) {
                $0.motions[0].design?.layers.insert(item, at: 0)
            } else {
                $0.motions[0].design?.layers.append(item)
            }
        }
        if design?.layers.contains(where: { $0.id == layer.id }) == true {
            choose(layer.id)
            textFocus = layer.kind == .text ? layer.key : nil
        }
    }

    func duplicate(_ layer: TitleDesign.Layer) {
        var copy = layer
        copy.id = UUID()
        copy.x = min(0.95, copy.x + 0.04)
        copy.y = min(0.95, copy.y + 0.05)
        insert(copy, arrange: false)
    }

    func move(_ id: UUID, up: Bool) {
        guard let layers = design?.layers, let index = layers.firstIndex(where: { $0.id == id }) else { return }
        let next = index + (up ? 1 : -1)
        guard layers.indices.contains(next) else { return }
        modify { $0.motions[0].design?.layers.swapAt(index, next) }
    }

    func remove(_ id: UUID) {
        modify { $0.motions[0].design?.layers.removeAll { $0.id == id } }
        if selected == id { choose(nil) }
    }

    func sceneField(_ field: TitleScene.Field) -> Binding<String> {
        Binding(get: { field.text(in: self.motion?.clip.properties ?? [:]) }, set: { value in
            self.modify("field." + field.name) {
                let text = field.normalized(value)
                $0.motions[0].clip.properties[field.name] = text == field.sample ? nil : .string(text)
            }
        })
    }

    enum ImageSlot {
        case add, layer(UUID), main, badge(String)
    }

    func loadImage(_ slot: ImageSlot) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        pause()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadData({ try TitleTemplate.picture(url) }) { self.setImage($0, slot: slot) }
    }

    private func loadData(_ read: @escaping @Sendable () throws -> Data, then: @escaping @MainActor (Data) -> Void) {
        busy = true
        Task {
            do {
                let bytes = try await Task.detached(priority: .userInitiated, operation: read).value
                busy = false
                then(bytes)
            } catch {
                busy = false
                problem = appErrorDescription(error)
            }
        }
    }

    func setImage(_ image: Data?, slot: ImageSlot) {
        guard canDesign else { return }
        if case .add = slot, let image {
            var layer = TitleDesign.Layer.make(.image)
            layer.radius = 0
            insert(layer, image: image)
            return
        }
        modify { value in
            let key = try image.map { try value.add($0, type: "png") }
            switch slot {
            case .main:
                value.motions[0].design?.style.picture = key
                if key == nil {
                    value.motions[0].design?.style.fitPicture = nil
                    value.motions[0].design?.style.pictureX = nil
                    value.motions[0].design?.style.pictureY = nil
                    value.motions[0].design?.style.pictureZoom = nil
                }
            case let .badge(i): value.motions[0].design?.style.badges[i] = key
            case let .layer(id):
                if let i = value.motions[0].design?.layers.firstIndex(where: { $0.id == id }), let key {
                    value.motions[0].design?.layers[i].asset = key
                }
            case .add: break
            }
        }
    }

    func addSticker(_ item: StickerShelfItem, library: EditorStickerLibrary) {
        do {
            let image: CGImage
            switch item.source {
            case let .symbol(symbol):
                image = try StickerDrawing.render(symbol.design)
            case let .ink(kind, style):
                guard let cg = InkRenderer.thumbnail(kind.design(style), width: item.width, pixels: 1280) else {
                    throw TitleIssue.image
                }
                var layer = TitleDesign.Layer.make(.image)
                layer.radius = 0
                if kind.hasEndpoints || kind == .marker { layer.entrance = .wipe }
                layer.enter = kind.defaultDuration
                insert(layer, image: try EditorStickerLibrary.png(cg))
                return
            case let .motif(id):
                guard let cg = FolderArtwork.subject(id).cgImage(forProposedRect: nil, context: nil, hints: nil)
                else { throw TitleIssue.image }
                image = cg
            case let .imported(key):
                let url = try library.file(key)
                loadData({ try TitleTemplate.picture(url) }) { self.setImage($0, slot: .add) }
                return
            }
            setImage(try EditorStickerLibrary.png(image), slot: .add)
        } catch { problem = appErrorDescription(error) }
    }

    func chooseSound(_ scene: TitleScene?) {
        modify { value in
            let volume = value.motions[0].clip.soundtrack?.volume ?? 1
            value.motions[0].clip.soundtrack = scene.map { .init(path: $0.soundKey, volume: volume) }
        }
    }

    func loadSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = TitleTemplate.audioTypes.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        pause()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadData({ try TitleTemplate.sound(url) }) { bytes in
            self.modify { value in
                let volume = value.motions[0].clip.soundtrack?.volume ?? 1
                let key = try value.add(bytes, type: url.pathExtension.lowercased())
                value.motions[0].clip.soundtrack = .init(path: key, volume: volume)
            }
        }
    }

    func pause() {
        playback?.cancel()
        playback = nil
        playing = false
        for player in audio { player.stop() }
        audio.removeAll()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        pause()
        showingPoster = false
        showsSelectionPose = false
        time = min(max(0, seconds), draft.duration)
    }

    func play(restart: Bool = false) {
        pause()
        if restart || showingPoster || time >= draft.duration - 0.035 { time = 0 }
        showingPoster = false
        showsSelectionPose = false
        let zero = time
        struct Cue {
            var player: AVAudioPlayer
            var begin, end, gain, fadeIn, fadeOut: Double
        }
        var cues: [Cue] = []
        func cue(path: String, timing: OverlayTiming, offset: Double, rate: Double, volume: Double,
                 fadeIn: Double, fadeOut: Double) throws {
            guard timing.endTime > zero, volume > 0 else { return }
            let player: AVAudioPlayer
            if let source = TitleScene(soundKey: path) {
                player = try AVAudioPlayer(contentsOf: source.soundURL)
            } else if let data = draft.files[path] {
                player = try AVAudioPlayer(data: data)
            } else { throw TitleIssue.audio }
            let local = max(0, zero - timing.startTime)
            guard offset + local * rate < player.duration else { return }
            player.currentTime = offset + local * rate
            player.volume = Float(fadeIn > 0 ? 0 : min(1, volume))
            player.enableRate = true
            player.rate = Float(min(2, max(0.5, rate)))
            player.prepareToPlay()
            cues.append(Cue(player: player, begin: timing.startTime, end: timing.endTime,
                            gain: volume, fadeIn: fadeIn, fadeOut: fadeOut))
        }
        do {
            for part in draft.motions {
                let c = part.clip
                if let sound = c.soundtrack, sound.isMuted != true {
                    try cue(path: sound.path, timing: c.timing, offset: c.timeOffset, rate: c.playbackRate,
                            volume: sound.volume, fadeIn: sound.fadeIn, fadeOut: sound.fadeOut)
                }
            }
            for c in draft.sounds where !c.isMuted {
                try cue(path: c.sourcePath, timing: c.timing, offset: c.sourceStart, rate: c.playbackRate,
                        volume: c.volume, fadeIn: c.fadeIn, fadeOut: c.fadeOut)
            }
        } catch { problem = appErrorDescription(error) }
        audio = cues.map(\.player)
        for cue in cues {
            cue.player.play(atTime: cue.player.deviceCurrentTime + max(0, cue.begin - zero))
        }
        playing = true
        let start = CACurrentMediaTime()
        playback = Task { @MainActor [weak self, cues] in
            while !Task.isCancelled, let self {
                self.time = min(self.draft.duration, zero + CACurrentMediaTime() - start)
                if self.time >= self.draft.duration {
                    self.pause()
                    return
                }
                for cue in cues where self.time >= cue.begin {
                    if self.time >= cue.end {
                        if cue.player.isPlaying { cue.player.stop() }
                    } else {
                        let into = cue.fadeIn > 0 ? (self.time - cue.begin) / cue.fadeIn : 1
                        let out = cue.fadeOut > 0 ? (cue.end - self.time) / cue.fadeOut : 1
                        cue.player.volume = Float(cue.gain * min(1, into, out))
                    }
                }
                do { try await Task.sleep(for: .milliseconds(17)) } catch { return }
            }
        }
    }
}

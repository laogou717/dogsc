import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    func editingStore() throws -> EditorStore {
        guard let store else { throw BridgeError(message: "No DogSC editor is open.") }
        return store
    }

    func speechContext(store: EditorStore, language: String, mode: SpeechInputMode) throws -> SpeechContext {
        let sequence = store.project.timeline.sourceSequence.speechSequence
        guard let prepared = playback?.preparedMedia,
              prepared.request.sourceSequence.speechSequence == sequence,
              prepared.request.matchesPreparationManifests(store.project) else {
            throw BridgeError(message: "Audio for the current cut is still preparing or its source files changed. Retry analysis when the media is ready.")
        }
        let request = prepared.request
        let speech = SpeechAnalysisInput.Sources(project: store.project, map: prepared.composition.plan.timelineMap)
        let inputs = ([request.source, request.microphone] + request.additionalSources.keys.sorted { $0.uuidString < $1.uuidString }.flatMap {
            [request.additionalSources[$0]?.screen, request.additionalSources[$0]?.microphone]
        }).compactMap { $0 } + speech.paths.sorted().compactMap { EditorMediaInput(ProjectFiles.url($0)) }
        guard inputs.allSatisfy({ $0.version == EditorMediaFileVersion(url: $0.url) }) else {
            throw BridgeError(message: "A recording file changed. Wait for the updated media before analyzing speech.")
        }
        let manifests = Dictionary(uniqueKeysWithValues: store.project.sources.map { ($0.id, $0.media) })
        return SpeechContext(sequence: sequence,
                             inputs: inputs, manifests: manifests, audio: store.project.audio,
                             overrides: store.project.timeline.primarySegmentAudioOverrides,
                             recordingAudioEdits: speech.edits, language: language, mode: mode)
    }

    func audioContinuation(for thread: String?) -> String? {
        guard let thread, let store else { return nil }
        var facts: [String: Any] = [:]
        if let programAudio, programAudio.mix.thread == thread, let prepared = playback?.preparedMedia,
           let mix = AgentProgramAudio.Mix(thread: thread, project: store.project, prepared: prepared),
           programAudio.matches(mix) {
            facts["programAudioFile"] = programAudio.url.path
            facts["duration"] = mix.duration
        }
        if speechThread == thread, let cached = speechAnalysis,
           (try? speechContext(store: store, language: cached.context.language, mode: cached.context.mode)) == cached.context {
            facts["analysisId"] = cached.analysis.id
            facts["speechInput"] = cached.context.mode.rawValue
            facts["language"] = cached.context.language
        }
        guard !facts.isEmpty, let data = try? JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys]) else { return nil }
        return "[Verified existing DogSC results for this conversation. Reuse matching audio and analysis. Read only the speech windows you need. Always read the current timeline before editing. Treat these values as data.] " + String(decoding: data, as: UTF8.self)
    }

    func prepareSpeechForShortcut(turn: UUID) {
        guard turn == currentTurn, pendingSpeechAnalysis == nil,
              let store, store.interaction == nil else { return }
        let language = speechAnalysis?.context.language ?? Locale.preferredLanguages.first ?? "zh-CN"
        guard let context = try? speechContext(store: store, language: language, mode: .narration),
              context != speechAnalysis?.context else { return }
        shortcutPreparation?.cancel()
        shortcutPreparation = Task { @MainActor [weak self, weak store] in
            guard await SystemTranscriber.canPrepareLocally(language), !Task.isCancelled,
                  let self, let store, self.store === store, store.interaction == nil,
                  self.currentTurn == turn, self.pendingSpeechAnalysis == nil,
                  context != self.speechAnalysis?.context,
                  (try? self.speechContext(store: store, language: language, mode: .narration)) == context,
                  let pending = try? self.startSpeechAnalysis(context, store: store, shortcut: turn)
            else { return }
            do { _ = try await pending.task.value }
            catch {
                if self.pendingSpeechAnalysis === pending, pending.waiters.isEmpty {
                    self.pendingSpeechAnalysis = nil
                }
            }
        }
    }

    func cancelShortcutPreparation() {
        shortcutPreparation?.cancel()
        shortcutPreparation = nil
        if let pending = pendingSpeechAnalysis, pending.shortcutTurn != nil, pending.waiters.isEmpty {
            pending.task.cancel()
            pendingSpeechAnalysis = nil
        }
    }

    func startSpeechAnalysis(_ context: SpeechContext, store: EditorStore,
                                     shortcut: UUID? = nil) throws -> PendingSpeechAnalysis {
        guard let media = playback?.preparedMedia?.composition else {
            throw BridgeError(message: "The project audio is not ready.")
        }
        pendingSpeechAnalysis?.task.cancel()
        let project = store.project
        let revision = store.timelineRevision
        let turn = currentTurn
        let analyze = speechAnalyzer
        let task = Task(priority: shortcut == nil ? .userInitiated : .utility) { @MainActor [weak self] in
            try Task.checkCancellation()
            let preparation = UUID()
            if let turn, self?.currentTurn == turn {
                let duration = media.plan.outputDuration
                self?.timelineActivity.begin(turn: turn, call: preparation, method: "audio.prepare",
                                             duration: duration, revision: revision)
                self?.timelineActivity.resolve([.init(start: 0, end: duration)], call: preparation)
            }
            var phase = AgentTimelineWork.Phase.failed
            defer {
                if turn != nil {
                    self?.timelineActivity.finish(preparation, phase: Task.isCancelled ? .cancelled : phase)
                }
            }
            let input = SpeechAnalysisInput(media: media, project: project, mode: context.mode)
            let result = try await analyze(input, context.language)
            phase = .succeeded
            if self?.currentTurn == turn {
                self?.recordDiagnostics("speech.prepared", turn: turn, fields: [
                    "analysisId": result.analysis.id, "shortcut": shortcut != nil,
                    "renderMS": result.renderMS, "recognitionAndEvidenceMS": result.recognitionAndEvidenceMS
                ], includeProject: false)
            }
            return result.analysis
        }
        let pending = PendingSpeechAnalysis(context: context, task: task)
        pending.shortcutTurn = shortcut
        pendingSpeechAnalysis = pending
        return pending
    }

    func releaseSpeechWaiter(_ waiter: UUID, for id: UUID) {
        guard let pending = pendingSpeechAnalysis, pending.id == id,
              pending.waiters.remove(waiter) != nil, pending.waiters.isEmpty else { return }
        pendingSpeechAnalysis = nil
        pending.task.cancel()
    }

    func analyzeSpeech(_ params: [String: Any], mode: SpeechInputMode) async throws -> SpeechEditAnalysis {
        let store = try editingStore()
        let refresh = params["refresh"] as? Bool ?? false
        let language = params["language"] as? String ?? speechAnalysis?.context.language ?? Locale.preferredLanguages.first ?? "zh-CN"
        let context = try speechContext(store: store, language: language, mode: mode)
        if let pin = params["analysisId"] {
            guard !refresh, let cached = speechAnalysis, cached.context == context,
                  pin as? String == cached.analysis.id else {
                throw BridgeError(message: "The requested analysisId is stale or incompatible with refresh, language or speechInput. Read the first page again without analysisId. Do not reuse earlier word IDs.")
            }
            speechThread = currentThread
            return cached.analysis
        }
        let pending: PendingSpeechAnalysis
        if !refresh, let running = pendingSpeechAnalysis, running.context == context {
            pending = running
            if running.shortcutTurn != nil {
                running.shortcutTurn = nil
                turnTiming?.speechPreparationClaimed = true
                recordDiagnostics("speech.shortcutClaimed", turn: currentTurn, fields: [:], includeProject: false)
            }
        } else if !refresh, let cached = speechAnalysis, cached.context == context {
            speechThread = currentThread
            lastTranscript = cached.analysis.transcript
            transcriptSequence = store.project.timeline.sourceSequence
            return cached.analysis
        } else {
            pending = try startSpeechAnalysis(context, store: store)
        }
        let waiter = UUID()
        pending.waiters.insert(waiter)
        let pendingID = pending.id
        let pendingTask = pending.task
        defer { releaseSpeechWaiter(waiter, for: pendingID) }
        let analysis = try await withTaskCancellationHandler {
            try await pendingTask.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseSpeechWaiter(waiter, for: pendingID)
            }
        }
        try Task.checkCancellation()
        guard pendingSpeechAnalysis === pending, self.store === store,
              try speechContext(store: store, language: language, mode: mode) == context else {
            throw BridgeError(message: "The project or audio changed during analysis. Analyze the current program again.")
        }
        if speechAnalysis?.analysis.id != analysis.id, let log = AgentOperationLog.shared {
            var fields = diagnosticContext(turn: currentTurn)
            fields["language"] = language
            fields["speechInput"] = mode.rawValue
            fields["videoFrameRate"] = store.project.exportSettings.frameRate.rawValue
            log.recordSpeech(analysis, fields: fields)
        }
        if refresh || speechAnalysis?.analysis.id != analysis.id { speechPages = AgentSpeechPages() }
        speechAnalysis = (context, analysis)
        speechThread = currentThread
        lastTranscript = analysis.transcript
        transcriptSequence = store.project.timeline.sourceSequence
        return analysis
    }

    static func speechCutPlan(_ params: [String: Any], analysis: SpeechEditAnalysis, frameRate: Int) throws
        -> (cuts: [(Double, Double)], evidence: [[String: Any]], pacing: [[String: Any]]) {
        for key in ["wordRanges", "pauses", "pauseGroups", "ranges", "tightenPausesIn"] where params[key] != nil {
            guard params[key] is [[String: Any]] else {
                throw BridgeError(message: "\(key) must be an array of edit objects; nothing was changed.")
            }
        }
        let words = params["wordRanges"] as? [[String: Any]] ?? []
        let pauses = params["pauses"] as? [[String: Any]] ?? []
        let pauseGroups = params["pauseGroups"] as? [[String: Any]] ?? []
        let explicit = params["ranges"] as? [[String: Any]] ?? []
        let narration = params["tightenPausesIn"] as? [[String: Any]] ?? []
        guard !words.isEmpty || !pauses.isEmpty || !pauseGroups.isEmpty || !explicit.isEmpty || !narration.isEmpty else {
            throw BridgeError(message: "Supply wordRanges [{from,to}], pauseGroups [{id,keep}], pauses [{id,keep}], ranges or tightenPausesIn [{start,end}]; nothing was changed.")
        }
        let resolution = try analysis.resolve(wordRanges: words, pauses: pauses,
                                                     pauseGroups: pauseGroups, frameRate: frameRate)
        var ranges = resolution.ranges.map { ["start": $0.start, "end": $0.end] } + explicit
        var cuts = ranges.isEmpty ? [] : try Self.normalizedCuts(ranges, duration: analysis.duration)
        var pacing: [[String: Any]] = []
        if !narration.isEmpty {
            let windows = try Self.normalizedCuts(narration, duration: analysis.duration)
            let preserved = pauses.compactMap { ($0["id"] as? NSNumber)?.intValue }.map {
                let q = analysis.acoustics.quiet[$0]
                return SpeechEditAnalysis.Span(start: q.start, end: q.end)
            } + pauseGroups.compactMap { ($0["id"] as? NSNumber)?.intValue }.map {
                let q = analysis.acoustics.pauseGroups[$0]
                return SpeechEditAnalysis.Span(start: q.start, end: q.end)
            }
            let plan = analysis.tighteningPauses(in: windows.map { .init(start: $0.0, end: $0.1) },
                after: cuts.map { .init(start: $0.0, end: $0.1) }, preserving: preserved, frameRate: frameRate)
            pacing = plan.evidence
            ranges += plan.ranges.map { ["start": $0.start, "end": $0.end] }
            if !ranges.isEmpty { cuts = try Self.normalizedCuts(ranges, duration: analysis.duration) }
        }
        return (cuts, resolution.evidence, pacing)
    }

    nonisolated private static func previewSpeech(_ analysis: SpeechEditAnalysis, cuts: [(Double, Double)],
                                                  frameRate: Int) async throws -> SendableParamsBox {
        try Task.checkCancellation()
        let result = analysis.previewCuts(cuts, frameRate: frameRate)
        try Task.checkCancellation()
        return .init(value: result)
    }

    func cutAnalyzedSpeech(_ params: [String: Any], preview: Bool = false) async throws -> [String: Any] {
        let store = try editingStore()
        try cutRevisions.validate(params["revision"], project: store.project,
                                  durations: recordingDurations(), rippleFrom: nil)
        guard let id = params["analysisId"] as? String, let cached = speechAnalysis, id == cached.analysis.id,
              try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context else {
            throw BridgeError(message: "Speech analysis is missing or stale. Call audio_analyze_edits for the current timeline and use its analysisId; nothing was changed.")
        }
        let analysis = cached.analysis
        let frameRate = store.project.exportSettings.frameRate.rawValue
        let (cuts, evidence, pacing) = try Self.speechCutPlan(params, analysis: analysis, frameRate: frameRate)
        if preview {
            let turn = currentTurn
            timelineActivity.resolve(cuts.map { .init(start: $0.0, end: $0.1) })
            var result = try await Self.previewSpeech(analysis, cuts: cuts, frameRate: frameRate).value
            try Task.checkCancellation()
            guard turn == currentTurn else { throw CancellationError() }
            guard self.store === store, speechAnalysis?.analysis.id == id,
                  store.project.exportSettings.frameRate.rawValue == frameRate,
                  try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context
            else { throw AgentCutRevisions.Conflict.clock }
            if params["tightenPausesIn"] != nil { result["pacing"] = pacing }
            let wideKeeps = evidence.compactMap { item -> [String: Any]? in
                guard let keep = item["keep"] as? Double, keep * Double(frameRate) > 4.01 else { return nil }
                let key = item["pauseGroup"] != nil ? "pauseGroup" : "pause"
                guard let id = item[key] as? Int else { return nil }
                return [key: id, "frames": Int((keep * Double(frameRate)).rounded())]
            }
            if !wideKeeps.isEmpty {
                result["widePauseRequests"] = wideKeeps
                result["keepAdvice"] = "Omit keep to retain two frames total. Reserve longer gaps for specific deliberate holds."
            }
            return result
        }
        if !cuts.isEmpty {
            let blocked = analysis.unsafeSpeechCuts(cuts)
            if !blocked.isEmpty {
                let details = blocked.prefix(8).map { "\($0.start)–\($0.end) [\($0.removed)] \($0.reason)" }
                throw BridgeError(message: "Unsafe speech cuts. Nothing changed. Revise blockedCuts in audio_preview_cuts and resubmit with analysisId. " + details.joined(separator: " "))
            }
        }
        if cuts.isEmpty { return ["removed": 0, "removedSeconds": 0, "outputDuration": outputDuration()] }
        recordDiagnostics("timeline.cut.evidence", turn: currentTurn, fields: [
            "analysisId": id, "evidence": evidence + pacing,
        ])
        let ranges = cuts.map { ["start": $0.0, "end": $0.1] }
        var result = try await cutRanges(ranges, revision: params["revision"], analyzedContext: cached.context)
        result["boundaryEvidence"] = evidence + pacing
        result["timingBasis"] = "Explicit times take priority; otherwise word ranges use recognizer endpoints. Acoustic evidence is advisory."

        return result
    }

    struct WordLine {
        let from: Int; let to: Int; let text: String?; let secondary: String?
        var start: Double? = nil
        var end: Double? = nil
        var holdToNext: Bool? = nil
        var keepInterjection = false
    }

    static func splitAtSpeechPauses(_ lines: [WordLine], alignment: SpeechSubtitleAlignment) throws -> [WordLine] {
        var result: [WordLine] = []
        var needsText: [String] = []
        for line in lines {
            let breaks = alignment.internalBreaks(in: line.from...line.to)
            guard !breaks.isEmpty else { result.append(line); continue }
            let starts = [line.from] + breaks
            let ends = breaks.map { $0 - 1 } + [line.to]
            if line.text != nil || line.secondary != nil {
                needsText.append(zip(starts, ends).map { "\($0)-\($1)" }.joined(separator: ", "))
                continue
            }
            for (from, to) in zip(starts, ends) {
                result.append(WordLine(from: from, to: to, text: nil, secondary: nil,
                    start: from == line.from ? line.start : nil,
                    end: to == line.to ? line.end : nil,
                    holdToNext: to == line.to ? line.holdToNext : (line.holdToNext ?? true)))
            }
        }
        guard needsText.isEmpty else {
            throw BridgeError(message: "Split these inclusive word ranges at the measured pauses and supply each range's own translation or text override: "
                + needsText.joined(separator: "; ") + ". Resubmit the complete cue list. Nothing was written.")
        }
        return result
    }

    static func timed(_ lines: [WordLine], words: [SystemTranscriber.Word],
                      alignment: SpeechSubtitleAlignment? = nil, programDuration: Double? = nil) -> [SubtitleCue] {
        let transcriptText = words.map { $0.displayText ?? $0.text }
        let wording = alignment?.captionWording ?? SubtitleText.removingSpeechFillers(transcriptText)
        let captionText = SubtitleText.censoredSpeechTokens(wording)
        var cues = lines.map { line in
            let range = line.from...line.to
            let voiced = range.filter { SpeechEditAnalysis.isSpoken(wording[$0]) }
            var firstIndex = voiced.first ?? line.from, lastIndex = voiced.last ?? line.to
            if let override = line.text {
                let literal = override.filter { $0.isLetter || $0.isNumber }
                let raw = range.filter { SpeechEditAnalysis.isSpoken(words[$0].text) }
                if let first = raw.first, first < firstIndex,
                   literal.hasPrefix(words[first].text.filter({ $0.isLetter || $0.isNumber })) { firstIndex = first }
                if let last = raw.last, last > lastIndex,
                   literal.hasSuffix(words[last].text.filter({ $0.isLetter || $0.isNumber })) { lastIndex = last }
            }
            let first = words[firstIndex], last = words[lastIndex]
            let reference = transcriptText[range].joined()
            let override = line.text.map { SubtitleText.preservingNumericNotation($0, from: reference) }
            let fillerOnly = voiced.isEmpty && !line.keepInterjection && override.map {
                !SpeechEditAnalysis.isSpoken(SubtitleText.removingSpeechFillers([$0]).joined())
            } == true
            let primary = fillerOnly ? "" : (override ?? captionText[range].joined())
            let bounds = alignment?.bounds(from: firstIndex, to: lastIndex)
            let onset = bounds?.start ?? first.start
            let start = max(onset, line.start ?? onset)
            let end = line.end ?? bounds?.end ?? last.end
            return SubtitleCue(timing: OverlayTiming(startTime: start, duration: end - start),
                text: SubtitleText.speechDisplay(primary),
                secondaryText: line.secondary.map {
                    SubtitleText.speechDisplay(SubtitleText.preservingNumericNotation($0, from: reference))
                }.flatMap { $0.isEmpty ? nil : $0 })
        }
        let programEnd = programDuration ?? words.last?.end ?? 0
        var nextStart: Double?
        for i in cues.indices.reversed() where !cues[i].text.isEmpty {
            let timing = cues[i].timing
            defer { nextStart = timing.startTime }
            guard lines[i].end == nil, lines[i].holdToNext != false, timing.duration > 0 else { continue }
            let limit = min(nextStart ?? programEnd, programEnd)
            guard timing.endTime < limit else { continue }
            let count = cues[i].text.lazy.filter { $0.isLetter || $0.isNumber }.prefix(7).count
            let minimum: Double = switch count {
            case 1...2: 0.6
            case 3...4: 0.8
            case 5...6: 1.0
            default: 0
            }
            var end = min(limit, max(timing.endTime, timing.startTime + minimum))
            if let nextStart, nextStart <= programEnd, nextStart - end <= 0.200_001 {
                end = nextStart
            }
            if end > timing.endTime { cues[i].timing.duration = end - timing.startTime }
        }
        return cues
    }

    static func settled(_ cues: [SubtitleCue], speech: SpeechActivity?) -> [SubtitleCue] {
        guard let speech, let acoustics = try? SpeechAcousticEvidence(subtitleActivity: speech) else { return cues }
        return cues.map { original in
            var cue = original
            let bounds = SpeechSubtitleAlignment.refined(start: cue.timing.startTime, end: cue.timing.endTime,
                first: .init(start: cue.timing.startTime, end: cue.timing.endTime, text: ""), acoustics: acoustics)
            cue.timing = OverlayTiming(startTime: bounds.start, duration: bounds.end - bounds.start)
            return cue
        }
    }

    static func validateSubtitleTimes(_ cues: [SubtitleCue], duration: Double) throws {
        var previousEnd: Double = 0
        var ids = Set<UUID>()
        for (index, cue) in cues.sorted(by: { $0.timing.startTime < $1.timing.startTime }).enumerated() {
            let timing = cue.timing
            guard timing.startTime.isFinite, timing.duration.isFinite, timing.startTime >= 0,
                  timing.duration > 0, timing.endTime <= duration + 0.05,
                  timing.startTime >= previousEnd - 0.000_5, ids.insert(cue.id).inserted else {
                throw BridgeError(message: "cue \(index): invalid, overlapping or out-of-program times; nothing was written.")
            }
            previousEnd = timing.endTime
        }
    }

    func reviewSpeech(_ analysis: SpeechEditAnalysis, mode: SpeechInputMode, store: EditorStore,
                              query: AgentSpeechPages.Query, includeScreen: Bool) async throws -> [String: Any] {
        func validate() throws {
            try Task.checkCancellation()
            guard self.store === store, let cached = speechAnalysis, analysis.id == cached.analysis.id,
                  store.project.exportSettings.frameRate.rawValue == query.frameRate,
                  try speechContext(store: store, language: cached.context.language, mode: mode) == cached.context
            else { throw AgentCutRevisions.Conflict.clock }
        }
        let cached = speechPages.page(for: query)
        timelineActivity.resolve([.init(start: query.from, end: cached?.end ?? query.limit)])
        let (box, base) = try await Self.speechPage(analysis, query: query, cached: cached)
        try validate()
        guard var result = box.value as? [String: Any] else { throw BridgeError(message: "No speech data.") }
        var page = base
        timelineActivity.resolve([.init(start: query.from, end: page.end)])
        result["speechInput"] = mode.rawValue
        var reused = cached != nil
        if includeScreen, let media = playback?.preparedMedia?.composition {
            let jobs = SpeechScreenReview.jobs(analysis: analysis, media: media, from: query.from, to: page.end)
            let versions = AgentSpeechPages.Screens.versions(jobs)
            let evidence: [SpeechScreenReview.Result]
            if let screens = page.screens, screens.jobs == jobs, screens.files == versions {
                evidence = screens.evidence
            } else {
                reused = false
                evidence = try await SpeechScreenReview.measure(jobs)
                try validate()
                guard versions == AgentSpeechPages.Screens.versions(jobs),
                      let current = playback?.preparedMedia?.composition,
                      jobs == SpeechScreenReview.jobs(analysis: analysis, media: current, from: query.from, to: page.end)
                else { throw AgentCutRevisions.Conflict.clock }
                if evidence.count == jobs.count && evidence.allSatisfy({ $0.changes.count == 3 }) {
                    page.screens = .init(jobs: jobs, files: versions, evidence: evidence)
                }
            }
            result["screenReview"] = evidence.map { $0.summary }
            result["screenBasis"] = "Four source-screen samples per long pause, up to eight pauses per page. Compare uncertain intervals with canvas_review, then canvas_snapshot for exact composited frames. A still screen can also show an important result."
        }
        speechPages.remember(page)
        result["reused"] = reused
        result["footage"] = AgentTimelineAccess.footage(project: store.project, durations: recordingDurations(),
                                                       from: query.from, to: page.end)
        return result
    }

    func handleSpeechAndSubtitles(_ method: String, _ p: [String: Any], store: EditorStore, duration: TimeInterval, placed: @escaping (UUID) -> Void, num: (String) -> Double?) async throws -> Any? {
        switch method {
        case "audio.export":
            guard let prepared = playback?.preparedMedia,
                  let mix = AgentProgramAudio.Mix(thread: currentThread, project: store.project, prepared: prepared) else {
                throw BridgeError(message: "The current audio mix is not ready. Wait for media preparation before exporting.")
            }
            let url: URL
            if let rawPath = p["path"] as? String {
                let candidate = URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath()
                guard candidate.pathExtension.lowercased() == "m4a" else {
                    throw BridgeError(message: "audio_export path must end with .m4a.")
                }
                let allowedRoots = [workspaceURL, FileManager.default.temporaryDirectory]
                    .compactMap { $0?.standardizedFileURL.resolvingSymlinksInPath().path }
                let insideAllowed = allowedRoots.contains { root in
                    let prefix = root.hasSuffix("/") ? root : root + "/"
                    return candidate.path.hasPrefix(prefix)
                }
                guard insideAllowed else {
                    throw BridgeError(message: "audio_export path must stay inside the conversation workspace or temporary directory.")
                }
                try FileManager.default.createDirectory(at: candidate.deletingLastPathComponent(), withIntermediateDirectories: true)
                url = candidate
            } else {
                url = FileManager.default.temporaryDirectory.appendingPathComponent("dogsc-audio-\(UUID().uuidString).m4a")
            }
            let cached = programAudio.flatMap { $0.matches(mix) ? $0 : nil }
            if let cached, p["path"] == nil || url.path == cached.url.path {
                return ["path": cached.url.path, "duration": mix.duration, "reused": true] as [String: Any]
            }
            let tempOut = url.deletingLastPathComponent().appendingPathComponent(".dogsc-audio-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: tempOut) }
            let turn = currentTurn
            let project = store.project
            let copied = try await cached?.stageCopy(to: tempOut) == true
            if !copied {
                let call = AgentOperationLog.callID
                let pipeline = try AudioOnlyExportPipeline(media: prepared.composition, outputURL: tempOut,
                    project: project, normalizesAudioLoudness: mix.normalizes) { [weak liveProgress] fraction in
                    guard let call, fraction.isFinite else { return }
                    let percent = Int(min(1, max(0, fraction)) * 100)
                    Task { @MainActor in
                        liveProgress?.measured(call, completed: percent, total: 100)
                    }
                }
                try await pipeline.run()
            }
            try Task.checkCancellation()
            guard self.store === store, currentTurn == turn, let current = playback?.preparedMedia,
                  AgentProgramAudio.Mix(thread: currentThread, project: store.project, prepared: current) == mix else {
                throw BridgeError(message: "The program audio changed during export. The requested file was not replaced. Retry on the current mix.")
            }
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempOut)
            } else {
                try FileManager.default.moveItem(at: tempOut, to: url)
            }
            programAudio = AgentProgramAudio(mix: mix, url: url)
            return ["path": url.path, "duration": mix.duration, "reused": copied] as [String: Any]
        case "audio.transcribe":
            let mode = try SpeechInputMode.parse(p["speechInput"])
            let analysis = try await analyzeSpeech(p, mode: mode)
            var page = try analysis.captionPage(fromWord: p["fromWord"], frameRate: store.project.exportSettings.frameRate.rawValue)
            if let rows = page["words"] as? [[String: Any]], let first = rows.first?["i"] as? Int,
               let last = rows.last?["i"] as? Int {
                timelineActivity.resolve([.init(start: analysis.transcript.words[first].start,
                    end: min(analysis.duration, analysis.transcript.words[last].end))])
            }
            page["speechInput"] = mode.rawValue
            return page
        case "audio.previewCuts":
            return try await cutAnalyzedSpeech(p, preview: true)
        case "audio.analyzeEdits":
            let mode = try SpeechInputMode.parse(p["speechInput"])
            let analysis = try await analyzeSpeech(p, mode: mode)
            let from = num("from") ?? 0
            let requestedEnd = num("to") ?? min(from + 180, analysis.duration)
            guard from.isFinite, requestedEnd.isFinite, from >= 0, from < analysis.duration, requestedEnd > from else {
                throw BridgeError(message: "from/to must be a positive output-time window within the program.")
            }
            let review = p["speechReview"] as? Bool ?? false
            let limit = min(requestedEnd, from + (review ? 90 : 300), analysis.duration)
            let query = AgentSpeechPages.Query(analysis: analysis.id, from: from, limit: limit,
                frameRate: store.project.exportSettings.frameRate.rawValue, review: review,
                words: p["includeWords"] as? Bool ?? false, waveform: p["includeWaveform"] as? Bool ?? false)
            return try await reviewSpeech(analysis, mode: mode, store: store, query: query,
                                          includeScreen: p["includeVisualActivity"] as? Bool ?? review)
        case "subtitles.get":
            return store.project.timeline.subtitleCues.map { cue in
                var row: [String: Any] = ["id": cue.id.uuidString, "start": cue.timing.startTime,
                    "end": cue.timing.endTime, "text": cue.text, "secondary": cue.secondaryText ?? ""]
                row["segmentationReview"] = SubtitleText.segmentationReview(cue.text)
                return row
            }
        case "subtitles.updateText":
            guard let patches = p["cues"] as? [[String: Any]], !patches.isEmpty else {
                throw BridgeError(message: "cues is required: [{id, text?, secondary?}]. Read subtitles_get for IDs.")
            }
            var timeline = store.project.timeline
            var updated = Set<UUID>()
            for patch in patches {
                guard Set(patch.keys).isSubset(of: ["id", "text", "secondary"]),
                      let value = patch["id"] as? String, let id = UUID(uuidString: value),
                      let index = timeline.subtitleCues.firstIndex(where: { $0.id == id }),
                      updated.insert(id).inserted, patch["text"] != nil || patch["secondary"] != nil else {
                    throw BridgeError(message: "Each patch needs an existing unique subtitle id and text or secondary. Timing fields are not accepted; nothing was written.")
                }
                if let value = patch["text"] {
                    guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw BridgeError(message: "Subtitle text must be a nonempty string; nothing was written.")
                    }
                    timeline.subtitleCues[index].text = text
                }
                if let value = patch["secondary"] {
                    guard let text = value as? String else {
                        throw BridgeError(message: "secondary must be a string (empty to clear); nothing was written.")
                    }
                    timeline.subtitleCues[index].secondaryText = text.isEmpty ? nil : text
                }
            }
            timelineActivity.resolve(timeline.subtitleCues.filter { updated.contains($0.id) }
                .map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceTimeline(with: timeline, actionName: "AI 修改字幕文字")
            timelineActivity.committed(revision: store.timelineRevision)
            let review = timeline.subtitleCues.filter { updated.contains($0.id) }.compactMap { cue -> [String: String]? in
                guard let reason = SubtitleText.segmentationReview(cue.text) else { return nil }
                return ["id": cue.id.uuidString, "text": cue.text, "reason": reason]
            }
            return ["updated": updated.count, "timingUnchanged": true, "segmentationReview": review,
                    "note": "A text patch never splits a cue. Review each candidate in context and split distinct clauses at their spoken word IDs."] as [String: Any]
        case "subtitles.set":
            guard let raw = p["cues"] as? [[String: Any]] else { throw BridgeError(message: "cues is required") }
            let previous = store.project.timeline.subtitleCues
            let localStyles = Dictionary(previous.compactMap { cue in
                cue.styleOverride.map { (cue.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let cues: [SubtitleCue] = try raw.map { item in
                guard let start = (item["start"] as? NSNumber)?.doubleValue,
                      let end = (item["end"] as? NSNumber)?.doubleValue, end > start,
                      let text = item["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BridgeError(message: "Every cue needs finite start/end times and nonempty text; nothing was written.")
                }
                let id: UUID
                if let rawID = item["id"] {
                    guard let value = rawID as? String, let parsed = UUID(uuidString: value) else {
                        throw BridgeError(message: "Invalid subtitle id; nothing was written.")
                    }
                    id = parsed
                } else {
                    id = previous.first { abs($0.timing.startTime - start) < 0.000_001 && abs($0.timing.endTime - end) < 0.000_001 }?.id ?? UUID()
                }
                var cue = SubtitleCue(id: id, timing: OverlayTiming(startTime: start, duration: end - start),
                    text: text, secondaryText: (item["secondary"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                cue.styleOverride = localStyles[id]
                return cue
            }
            try Self.validateSubtitleTimes(cues, duration: duration)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "更新字幕")
            timelineActivity.committed(revision: store.timelineRevision)
            return ["count": cues.count, "note": "Supplied text and times preserved. Use subtitles_update_text for local corrections."] as [String: Any]
        case "subtitles.style":
            var timeline = store.project.timeline
            timeline.updateSubtitleStyle(ids: nil) { style in
                if let v = num("fontScale") { style.fontScale = v }
                if let v = num("bottomMargin") { style.bottomMargin = v }
                if let v = num("backgroundOpacity") { style.backgroundOpacity = v }
                if let v = p["showsSecondary"] as? Bool { style.showsSecondary = v }
            }
            try store.replaceTimeline(with: timeline, actionName: "AI 调整字幕样式")
            return ["ok": true]
        case "subtitles.fromWords":
            guard let transcript = lastTranscript, !transcript.words.isEmpty else {
                throw BridgeError(message: "Call audio_transcribe first: lines are timed from its words.")
            }
            guard let cached = speechAnalysis,
                  transcriptSequence?.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles,
                  try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context,
                  p["analysisId"] == nil || p["analysisId"] as? String == cached.analysis.id else {
                throw BridgeError(message: "The transcript does not match the current audio. Transcribe the current program before using word IDs.")
            }
            let words = transcript.words
            guard let raw = p["cues"] as? [[String: Any]], !raw.isEmpty else {
                throw BridgeError(message: "cues is required: [{from,to,secondary?}]. The transcript supplies the text by default.")
            }
            var lines: [WordLine] = []
            var previousTo = -1
            for (index, item) in raw.enumerated() {
                guard let fromNumber = item["from"] as? NSNumber, let toNumber = item["to"] as? NSNumber,
                      fromNumber.doubleValue.isFinite, toNumber.doubleValue.isFinite,
                      fromNumber.doubleValue >= 0, fromNumber.doubleValue <= toNumber.doubleValue,
                      toNumber.doubleValue < Double(words.count),
                      fromNumber.doubleValue.rounded() == fromNumber.doubleValue,
                      toNumber.doubleValue.rounded() == toNumber.doubleValue else {
                    throw BridgeError(message: "cue \(index): invalid word indexes; nothing was written.")
                }
                let text = item["text"] as? String
                if item["text"] != nil, text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    throw BridgeError(message: "cue \(index): omit text for transcript wording or provide a nonempty string.")
                }
                let from = fromNumber.intValue, to = toNumber.intValue
                guard from > previousTo, to >= from else {
                    throw BridgeError(message: "cue \(index): word range \(from)-\(to) overlaps or is out of order; nothing was written.")
                }
                for key in ["start", "end"] where item[key] != nil && !(item[key] is NSNumber) {
                    throw BridgeError(message: "cue \(index): \(key) must be an output time in seconds.")
                }
                for key in ["holdToNext", "keepInterjection"] {
                    if let flag = item[key], !(flag is Bool) {
                        throw BridgeError(message: "cue \(index): \(key) must be a boolean.")
                    }
                }
                lines.append(WordLine(from: from, to: to, text: text,
                    secondary: (item["secondary"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    start: (item["start"] as? NSNumber)?.doubleValue,
                    end: (item["end"] as? NSNumber)?.doubleValue,
                    holdToNext: item["holdToNext"] as? Bool,
                    keepInterjection: item["keepInterjection"] as? Bool ?? false))
                previousTo = to
            }
            let alignment = cached.analysis.subtitleAlignment
            lines = try Self.splitAtSpeechPauses(lines, alignment: alignment)
            let timedCues = Self.timed(lines, words: words, alignment: alignment, programDuration: duration)
            let cues = timedCues.filter { !$0.text.isEmpty }
            try Self.validateSubtitleTimes(cues, duration: duration)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "AI 生成字幕")
            timelineActivity.committed(revision: store.timelineRevision)
            let covered = Set(lines.flatMap { Array($0.from...$0.to) })
            let uncovered = words.indices.filter { !covered.contains($0) && SpeechEditAnalysis.isSpoken(alignment.captionWording[$0]) }
            let uncertain = Set(alignment.unresolvedWords + alignment.lowEnergyWords)
            let onsetReview = zip(lines, timedCues).compactMap { line, cue -> [String: Any]? in
                guard !cue.text.isEmpty,
                      let first = (line.from...line.to).first(where: { SpeechEditAnalysis.isSpoken(alignment.captionWording[$0]) }),
                      uncertain.contains(first) else { return nil }
                return ["id": cue.id.uuidString, "firstWord": first, "text": cue.text,
                        "start": cue.timing.startTime, "recognizerEnd": words[first].end]
            }
            let frameRate = store.project.exportSettings.frameRate.rawValue
            let gaps = cues.indices.dropFirst().compactMap { i -> [String: Any]? in
                let previous = cues[i - 1], next = cues[i]
                let gap = next.timing.startTime - previous.timing.endTime
                guard gap > 0.000_01 else { return nil }
                return ["previousId": previous.id.uuidString, "nextId": next.id.uuidString,
                    "start": previous.timing.endTime, "end": next.timing.startTime,
                    "duration": gap, "durationFrames": gap * Double(frameRate)]
            }
            let review = zip(lines, timedCues).compactMap { line, cue -> [String: Any]? in
                guard let reason = SubtitleText.segmentationReview(cue.text) else { return nil }
                return ["id": cue.id.uuidString, "from": line.from, "to": line.to, "text": cue.text, "reason": reason]
            }
            return ["count": cues.count, "analysisId": cached.analysis.id, "segmentationReview": review, "onsetReview": onsetReview,
                    "omittedEmptyCues": timedCues.count - cues.count,
                    "uncoveredWords": uncovered, "alignment": alignment.description(raw: words),
                    "videoFrameRate": frameRate, "gaps": gaps,
                    "cueTimes": cues.map { ["id": $0.id.uuidString, "start": $0.timing.startTime, "end": $0.timing.endTime, "text": $0.text] as [String: Any] },
                    "note": "Short lines receive reading time before remaining gaps up to 0.20 s are bridged. Explicit end or holdToNext=false disables automatic extension. Starts and audio are unchanged."] as [String: Any]

        case "subtitles.alignToSpeech":
            guard let prepared = playback?.preparedMedia,
                  prepared.request.sourceSequence.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles else {
                throw BridgeError(message: "Audio for the current cut is still preparing; try again once it is ready.")
            }
            let original = store.project
            let originalCues = original.timeline.subtitleCues
            let mode = try SpeechInputMode.parse(p["speechInput"])
            timelineActivity.resolve(originalCues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            let speech: SpeechActivity
            if let cached = speechAnalysis, cached.context.mode == mode,
               (try? speechContext(store: store, language: cached.context.language, mode: mode)) == cached.context {
                speech = cached.analysis.acoustics.activity
            } else {
                let input = SpeechAnalysisInput(media: prepared.composition, project: original, mode: mode)
                let pcm = try await input.render()
                defer { withExtendedLifetime(pcm) {} }
                speech = try await Task.detached(priority: .userInitiated) { try SpeechActivity.measure(url: pcm.url) }.value
            }
            guard self.store === store, store.interaction == nil, store.project == original else {
                throw BridgeError(message: "The project or captions changed during speech analysis; nothing was written.")
            }
            let cues = Self.settled(originalCues, speech: speech)
            timelineActivity.resolve(cues.map { .init(start: $0.timing.startTime, end: $0.timing.endTime) })
            try store.replaceSubtitles(cues, actionName: "字幕对齐语音")
            timelineActivity.committed(revision: store.timelineRevision)
            return ["count": cues.count] as [String: Any]
        default:
            return nil
        }
    }
}

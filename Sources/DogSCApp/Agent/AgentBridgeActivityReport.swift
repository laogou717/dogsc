import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    func recordDiagnostics(_ event: String, turn: UUID?, fields: [String: Any], includeProject: Bool = true) {
        guard let log = AgentOperationLog.shared else { return }
        let context = diagnosticContext(turn: turn).merging(fields) { _, value in value }
        log.record(event, fields: context, project: includeProject ? store?.project : nil)
    }

    func diagnosticContext(turn: UUID?) -> [String: Any] {
        var fields: [String: Any] = [
            "turnId": turn?.uuidString as Any? ?? NSNull(),
            "projectPath": projectPackageURL()?.path as Any? ?? NSNull(),
            "projectTitle": store?.project.title as Any? ?? NSNull(),
            "playhead": playback?.outputTime as Any? ?? NSNull(),
            "outputDuration": outputDuration(),
        ]
        if let callID = AgentOperationLog.callID { fields["callId"] = callID.uuidString }
        return fields
    }

    func report(_ method: String, _ params: [String: Any], _ result: Any, call: UUID) {
        let summary: String? = switch method {
        case "subtitles.set": String(format: appLocalized("写入了 %lld 条字幕"), Int64((result as? [String: Any])?["count"] as? Int ?? 0))
        case "subtitles.updateText": appLocalized("AI 修改字幕文字")
        case "subtitles.style": appLocalized("调整了字幕样式")
        case "timeline.insertBlack": appLocalized("在主轨道插入了黑场")
        case "timeline.cut": String(format: appLocalized("剪掉了 %lld 处"), Int64((result as? [String: Any])?["removed"] as? Int ?? 0))
        case "timeline.remove": String(format: appLocalized("删除了 %lld 个片段"), Int64((result as? [String: Any])?["removed"] as? Int ?? 0))
        case "marker.add":
            appLocalized((result as? [String: Any])?["added"] as? Bool == true ? "添加了时间线标记" : "此处已有相同标记")
        case "zoom.add": appLocalized("添加了一段缩放")
        case "motion3d.add": appLocalized("添加了一段 3D 运镜")
        case "highlight.add": appLocalized((params["style"] as? String) == "blur" ? "添加了一处柔化" : "添加了一处聚光")
        case "settings.get": appLocalized("查看了全片设置")
        case "app.help": appLocalized("查看了使用说明")
        case "template.read": appLocalized("查看了动效模板")
        case "settings.set": appLocalized("调整了全片设置")
        case "timeline.get": appLocalized("查看了时间线")
        case "pointer.events": appLocalized("查看了鼠标点击")
        case "sound.create": String(format: appLocalized("制作了音效 %@"), (params["name"] as? String) ?? "")
        case "sound.download": appLocalized("下载了音效")
        case "html.create": String(format: appLocalized("创作了动效 %@"), (params["name"] as? String) ?? "")
        case "html.update": appLocalized((result as? [String: Any])?["unchanged"] as? Bool == true
                                         ? "动效无需更改" : "更新了动效")
        case "html.preview": appLocalized((result as? [String])?.isEmpty == true
                                          ? "未能生成动效预览" : "预览了动效画面")
        case "canvas.snapshot": appLocalized("查看了画面")
        case "canvas.review": String(format: appLocalized("已对照 %lld 帧原片"),
            Int64((result as? [String: Any])?["available"] as? Int ?? 0))
        case "timeline.inspect": appLocalized("查看了时间线")
        case "timeline.update": appLocalized("AI 编辑")
        case "timeline.addSticker": appLocalized("添加贴图")
        case "timeline.addAudio": appLocalized((params["kind"] as? String) == "effect" ? "添加了一段音效" : "添加了一段音乐")
        case "media.import": appLocalized("导入了素材")
        case "image.download": appLocalized("导入了素材")
        case "timeline.addVideo": appLocalized("添加了一段视频")
        case "audio.export": appLocalized((result as? [String: Any])?["reused"] as? Bool == true
                                          ? "复用了节目音频" : "导出了节目音频")
        case "audio.transcribe": String(format: appLocalized("转写了音频，共 %lld 段"), Int64(((result as? [String: Any])?["phrases"] as? [Any])?.count ?? 0))
        case "audio.previewCuts": appLocalized("预览了剪辑后的口播")
        case "audio.analyzeEdits": appLocalized((result as? [String: Any])?["reused"] as? Bool == true
                                               ? "复用了口播分析" : "分析了语音与停顿")
        case "subtitles.fromWords": String(format: appLocalized("按语音时间写入了 %lld 条字幕"), Int64((result as? [String: Any])?["count"] as? Int ?? 0))
        case "subtitles.alignToSpeech": appLocalized("把字幕对齐到了语音")
        case "project.summary": appLocalized("读取了项目信息")
        case "subtitles.get": appLocalized("读取了现有字幕")
        case "media.list": appLocalized("查看了素材箱")
        default: nil
        }
        guard let summary else { return }
        if let stepHandler {
            let data = result as? [String: Any]
            let images: [String]?
            switch method {
            case "html.preview": images = (result as? [String])?.prefix(6).map { $0 }
            case "canvas.review", "canvas.snapshot": images = (data?["path"] as? String).map { [$0] }
            default: images = nil
            }
            let detail = timelineActivity.active.first { $0.call == call }?.historyDetail
                ?? Self.stepDetail(method, params, result)
            let frames = (data?["frames"] as? [[String: Any]])?.compactMap { frame -> Double? in
                guard frame["unavailable"] as? Bool != true else { return nil }
                return frame["time"] as? Double
            }
            stepHandler(AgentChatModel.Step(title: summary, detail: detail,
                                            time: Self.stepTime(method, params, result), done: images?.isEmpty != true,
                                            images: images, method: method,
                                            frameCount: frames?.count, firstFrame: frames?.min(), lastFrame: frames?.max()))
        } else {
            activityHandler?(summary)
        }
    }

    static func motionSummary(_ t: ProjectTimeline) -> [[String: Any]] {
        func edits(_ e: [String: MotionElementEdit]) -> [String: Any] {
            e.mapValues { edit in
                var d: [String: Any] = [:]
                if edit.dx != 0 || edit.dy != 0 { d["movedBy"] = ["x": edit.dx, "y": edit.dy] }
                if edit.hidden { d["hidden"] = true }
                if let text = edit.text { d["text"] = text }
                if let family = edit.fontFamily { d["fontFamily"] = family }
                if let weight = edit.fontWeight { d["fontWeight"] = weight }
                return d
            }
        }
        var result: [[String: Any]] = []
        var start: TimeInterval = 0
        if case let .edited(segments) = t.sourceSequence {
            for segment in segments {
                if let media = segment.media, let path = media.motionPath {
                    let attached = media.soundPath != nil || media.transferSound != nil
                    var item: [String: Any] = ["placement": "main", "segmentId": segment.id.uuidString, "path": ProjectFiles.resolve(path),
                                              "start": start, "duration": segment.outputDuration, "userEdits": edits(media.elementEdits),
                                              "hasSoundtrack": attached]
                    if segment.sourceStart != 0 { item["sourceStart"] = segment.sourceStart }
                    if segment.playbackRate != 1 { item["playbackRate"] = segment.playbackRate }
                    if attached {
                        let audio = t.primarySegmentAudioOverrides[segment.id]
                        item["soundVolume"] = audio?.isSystemMuted == true ? 0 : (audio?.systemVolume ?? media.transferSound?.volume ?? 1)
                    }
                    result.append(item)
                }
                start += segment.outputDuration
            }
        }
        for clip in t.animationClips where HTMLMotion.isHTMLMotion(clip.sourcePath) {
            var item: [String: Any] = ["placement": "overlay", "clipId": clip.id.uuidString, "path": ProjectFiles.resolve(clip.sourcePath),
                                       "start": clip.timing.startTime, "duration": clip.timing.duration,
                                       "x": clip.position.x, "y": clip.position.y, "width": clip.width,
                                       "userEdits": edits(clip.elementEdits), "hasSoundtrack": clip.soundtrack != nil]
            item["soundVolume"] = clip.soundtrack?.volume
            if let slot = clip.cameraSlot { item["cameraSlot"] = try? AgentTimelineAccess.object(slot) }
            if clip.timeOffset != 0 { item["sourceStart"] = clip.timeOffset }
            if clip.playbackRate != 1 { item["playbackRate"] = clip.playbackRate }
            result.append(item)
        }
        return result
    }

    func motionStart(_ params: [String: Any], length: Double, duration: Double, store: EditorStore) throws -> Double {
        guard let raw = params["speechAnchor"] else {
            return min(max((params["start"] as? NSNumber)?.doubleValue ?? playback?.outputTime ?? 0, 0), duration)
        }
        guard params["placement"] as? String == "overlay", params["start"] == nil,
              let anchor = raw as? [String: Any], let analysisID = anchor["analysisId"] as? String,
              let number = anchor["word"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let index = Int(exactly: number.doubleValue) else {
            throw BridgeError(message: "An overlay speechAnchor needs analysisId and integer word ID in place of start.")
        }
        guard let cached = speechAnalysis, cached.analysis.id == analysisID,
              try speechContext(store: store, language: cached.context.language, mode: cached.context.mode) == cached.context,
              cached.analysis.transcript.words.indices.contains(index) else {
            throw BridgeError(message: "Read word times for the current edit before placing a speech-anchored motion.")
        }
        let word = cached.analysis.transcript.words[index]
        guard SpeechEditAnalysis.isSpoken(word.text) else { throw BridgeError(message: "Choose a spoken word for the anchor.") }
        var localTime = 0.0
        if let supplied = anchor["localTime"] {
            guard let value = supplied as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
                throw BridgeError(message: "localTime must be a number in seconds.")
            }
            localTime = value.doubleValue
        }
        let start = word.start - localTime
        guard localTime.isFinite, localTime >= 0, localTime < length, word.start < duration,
              EditorStore.animationStart(start, outputDuration: duration) == start else {
            throw BridgeError(message: "The visual beat must fit inside the placed overlay and edited program. Adjust the HTML entrance or clip duration.")
        }
        return start
    }

    static func insertedSegment(motionPath: String, at time: TimeInterval, in timeline: ProjectTimeline) -> UUID? {
        guard case let .edited(segments) = timeline.sourceSequence else { return nil }
        let wanted = ProjectFiles.resolve(motionPath)
        var start: TimeInterval = 0
        for segment in segments {
            if let path = segment.media?.motionPath, ProjectFiles.resolve(path) == wanted, abs(start - time) <= 1.0 / 600 {
                return segment.id
            }
            start += segment.outputDuration
        }
        return nil
    }

    static func insertedOverlay(motionPath: String, at time: TimeInterval, in timeline: ProjectTimeline) -> AnimationClip? {
        let wanted = ProjectFiles.resolve(motionPath)
        return timeline.animationClips.first {
            ProjectFiles.resolve($0.sourcePath) == wanted && abs($0.timing.startTime - time) <= 1.0 / 600
        }
    }

    static func insertedAudio(path: String, at time: TimeInterval, kind: AudioClipKind, in timeline: ProjectTimeline) -> AudioClip? {
        let wanted = AssetLibrary.fileKey(ProjectFiles.resolve(path))
        return timeline.audioClips.first {
            $0.kind == kind && AssetLibrary.fileKey(ProjectFiles.resolve($0.sourcePath)) == wanted
                && abs($0.timing.startTime - time) <= 1.0 / 600
        }
    }

    func splitTime(for cue: SubtitleCue, atCharacter offset: Int) -> TimeInterval {
        let chars = Array(cue.text)
        let count = max(chars.count, 1)
        let clampedOffset = min(max(offset, 0), count)
        let lower = cue.timing.startTime + 0.15, upper = cue.timing.endTime - 0.15
        let byShare = cue.timing.startTime + cue.timing.duration * Double(clampedOffset) / Double(count)
        func clamp(_ t: TimeInterval) -> TimeInterval { upper > lower ? min(max(t, lower), upper) : byShare }
        guard let store, let transcript = lastTranscript,
              transcriptSequence?.withoutSceneStyles == store.project.timeline.sourceSequence.withoutSceneStyles else {
            return clamp(byShare)
        }
        let words = transcript.words.filter { $0.end > cue.timing.startTime - 0.05 && $0.start < cue.timing.endTime + 0.05 }
        guard !words.isEmpty else { return clamp(byShare) }
        func significant(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        let before = chars.prefix(clampedOffset).filter(significant).count
        var seen = 0
        for (index, word) in words.enumerated() {
            let length = word.text.filter(significant).count
            guard length > 0 else { continue }
            if seen + length > before {
                var t = word.start
                if seen < before {
                    t = word.start + (word.end - word.start) * Double(before - seen) / Double(length)
                } else if index > 0 {
                    let previous = words[index - 1]
                    if word.start - previous.end > 0.08 { t = previous.end + (word.start - previous.end) * 0.6 }
                }
                return clamp(t)
            }
            seen += length
        }
        return clamp(byShare)
    }

    static func stepTime(_ method: String, _ p: [String: Any], _ result: Any) -> Double? {
        switch method {
        case "html.create":
            return (result as? [String: Any])?["start"] as? Double
        case "timeline.addAudio", "timeline.addVideo", "timeline.addSticker", "timeline.insertBlack",
             "zoom.add", "motion3d.add", "highlight.add", "marker.add":
            return (p["start"] as? NSNumber)?.doubleValue ?? 0
        case "canvas.snapshot":
            return (result as? [String: Any])?["time"] as? Double
        case "sound.create":
            return (p["start"] as? NSNumber)?.doubleValue
        default: return nil
        }
    }

    static func stepDetail(_ method: String, _ p: [String: Any], _ result: Any) -> String? {
        func n(_ key: String) -> Double? { (p[key] as? NSNumber)?.doubleValue }
        switch method {
        case "timeline.addAudio", "timeline.addVideo", "timeline.insertBlack":
            let start = n("start") ?? 0
            if let d = n("duration") { return span(start, start + d) }
            return clock(start)
        case "marker.add":
            guard let start = n("start") else { return nil }
            return n("end").map { span(start, $0) } ?? clock(start)
        case "app.help": return p["topic"] as? String
        case "html.create":
            guard let data = result as? [String: Any], let start = data["start"] as? Double,
                  let length = data["duration"] as? Double else { return nil }
            return span(start, start + length)
        case "media.import":
            return ((p["paths"] as? [String]) ?? []).map { ($0 as NSString).lastPathComponent }.prefix(3).joined(separator: "、")
        case "subtitles.style":
            return p.keys.sorted().joined(separator: " · ")
        default:
            return nil
        }
    }

}

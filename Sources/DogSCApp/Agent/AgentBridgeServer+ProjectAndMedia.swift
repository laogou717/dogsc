import AppKit
import AVFoundation
import CoreImage
import DogSCAgentProtocol
import Foundation
import Network
import os
import RecorderCore

extension AgentBridgeServer {
    struct SettingsPayload: Encodable {
        let canvas: CanvasStyle
        let camera: CameraStyle
        let audio: AudioStyle
        let motion: MotionStyle
        let cursorStyle: CursorStyle
        let exportSettings: ExportSettings
    }

    func settingsJSON() throws -> [String: Any] {
        let project = try editingStore().project
        let payload = SettingsPayload(
            canvas: project.canvas,
            camera: project.camera,
            audio: project.audio,
            motion: project.motion,
            cursorStyle: project.cursorStyle,
            exportSettings: project.exportSettings
        )
        let data = try JSONEncoder().encode(payload)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func applySettings(_ patch: [String: Any]) throws -> [String: Any] {
        let store = try editingStore()
        let unknown = patch.keys.filter { !Self.settingKeys.contains($0) }
        guard unknown.isEmpty else {
            throw BridgeError(message: "Unknown settings: \(unknown.joined(separator: ", ")). Allowed: \(Self.settingKeys.joined(separator: ", ")).")
        }
        let data = try JSONEncoder().encode(store.project)
        guard var all = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        func merge(_ base: Any?, _ change: Any) -> Any {
            guard let b = base as? [String: Any], let c = change as? [String: Any] else { return change }
            var out = b
            for (k, v) in c { out[k] = merge(b[k], v) }
            return out
        }
        for (key, value) in patch { all[key] = merge(all[key], value) }
        let merged = try JSONSerialization.data(withJSONObject: all)
        let next: RecorderProject
        do { next = try JSONDecoder().decode(RecorderProject.self, from: merged) }
        catch { throw BridgeError(message: "That patch does not fit the settings shape: \(error.localizedDescription)") }
        if let reencoded = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(next)) as? [String: Any] {
            var dropped: [String] = []
            func verifyKeys(_ patchNode: [String: Any], against modelNode: [String: Any], prefix: String) {
                for (key, value) in patchNode {
                    let path = prefix.isEmpty ? key : "\(prefix).\(key)"
                    guard let existing = modelNode[key] else {
                        dropped.append(path)
                        continue
                    }
                    if let subPatch = value as? [String: Any], let subModel = existing as? [String: Any] {
                        verifyKeys(subPatch, against: subModel, prefix: path)
                    }
                }
            }
            verifyKeys(patch, against: reencoded, prefix: "")
            if !dropped.isEmpty {
                throw BridgeError(message: "Unknown setting field(s): \(dropped.joined(separator: ", ")). Read settings_get to inspect valid keys.")
            }
        }
        do { try ProjectValidator.validate(next) }
        catch { throw BridgeError(message: "Refused: \(error.localizedDescription)") }
        try store.replaceProject(with: next, actionName: "AI 调整全片设置")
        return try settingsJSON()
    }

    static func specialistGuide(for topic: String) -> String? {
        let lower = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let help = ["使用说明", "怎么", "如何", "在哪", "哪里", "快捷键", "面板", "按钮", "菜单",
                    "how ", "where ", "manual", "shortcut", "panel", "menu"]
        if help.contains(where: lower.contains) { return nil }
        if ["包装", "动效", "音效", "配乐", "配音", "环境声", "生成音频", "motion", "packaging",
            "sound", "audiogen", "voiceover", "music", "sfx"].contains(where: lower.contains) {
            return "Skill-MotionPackaging"
        }
        if ["口播", "speech", "停顿", "去废话", "剪辑规范"].contains(where: lower.contains) {
            return "Skill-SpeechCut"
        }
        if ["字幕", "subtitle", "caption"].contains(where: lower.contains) { return "Skill-Subtitles" }
        if lower.contains("模板") {
            return "Skill-MotionPackaging"
        }
        return nil
    }

    static func appHelp(topic: String?) -> [String: Any] {
        func readResource(_ name: String) -> String? {
            Bundle.main.url(forResource: name, withExtension: "md", subdirectory: "Agent")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        let rawTopic = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let name = specialistGuide(for: rawTopic), let doc = readResource(name) {
            return ["guide": doc, "source": "\(name).md"]
        }
        let guide = readResource("DogSC-Guide") ?? ""
        guard !rawTopic.isEmpty else {
            return ["guide": guide, "specialistTopics": ["口播剪辑", "字幕", "动效包装"]]
        }
        let sections = guide.components(separatedBy: "\n## ").filter { $0.localizedCaseInsensitiveContains(rawTopic) }
        return ["guide": sections.isEmpty ? guide : sections.map { "## " + $0 }.joined(separator: "\n")]
    }

    func handleProjectAndMedia(_ method: String, _ p: [String: Any], store: EditorStore, duration: TimeInterval, placed: @escaping (UUID) -> Void, num: (String) -> Double?) async throws -> Any? {
        switch method {
        case "methods":
            return Self.methods.map { ["name": $0.name, "summary": $0.summary] }
        case "project.summary":
            let folders = try outputFolders(create: false).mapValues(\.path)
            let t = store.project.timeline
            let motions = Self.motionSummary(t)
            let durations = recordingDurations()
            let map = try? TimelineMap(sourceSequence: t.sourceSequence, sourceDurations: durations)
            let assets = try projectAssets()
            assets.reload()
            let usage = AgentTimelineAccess.motionUsage(motions, entries: assets.entries)
            return [
                "projectPath": projectPackageURL()?.standardizedFileURL.path ?? "",
                "workspace": workspaceURL?.path ?? "",
                "canvas": canvasSize().map { ["width": Int($0.width), "height": Int($0.height),
                                              "htmlViewport": ["width": Int(HTMLMotionRenderer.viewport(for: $0).width),
                                                               "height": Int(HTMLMotionRenderer.viewport(for: $0).height)]] as [String: Any] } ?? [:],
                "library": AssetLibrary.shared.folder.path,
                "sharedMediaFolder": AssetLibrary.sharedMediaFolder.path,
                "assetFolders": folders,
                "libraryFolders": folders,
                "title": store.project.title,
                "outputDuration": duration,
                "footage": AgentTimelineAccess.footage(project: store.project, durations: durations),
                "markers": AgentTimelineAccess.markerRows(store.project, map: map),
                "playhead": playback?.outputTime ?? 0,
                "animations": t.animationClips.count,
                "audioClips": t.audioClips.count,
                "stickers": t.stickerClips.count,
                "subtitles": t.subtitleCues.count,
                "media": store.projectBinAssets.count,
                "motions": motions,
                "motionUsage": usage,
            ] as [String: Any]
        case "media.list":
            let scope = p["scope"] as? String ?? "project"
            guard ["project", "shared", "library", "all"].contains(scope) else { throw BridgeError(message: "scope is project, shared, library or all.") }
            let kind = p["kind"] as? String
            var rows: [[String: Any]] = []
            if scope == "project" || scope == "all" {
                rows += store.projectBinAssets.filter { kind == nil || $0.kind.rawValue == kind }.map {
                    ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue, "path": ProjectFiles.resolve($0.path),
                     "scope": "project", "projectPath": ProjectFiles.portable(ProjectFiles.resolve($0.path)),
                     "missing": !ProjectFiles.exists($0.path)] as [String: Any]
                }
            }
            if scope == "shared" || scope == "all" {
                let shared = AssetLibrary.sharedMedia
                shared.reload()
                rows += shared.entries.filter { kind == nil || $0.kind.rawValue == kind }.map { entry in
                    var row: [String: Any] = ["id": entry.id.uuidString, "name": entry.name, "kind": entry.kind.rawValue,
                        "path": entry.path, "scope": "shared", "missing": false, "downloaded": entry.remoteSource != nil]
                    if let source = entry.remoteSource { row["sourceURL"] = source.pageURL }
                    return row
                }
            }
            if scope == "library" || scope == "all" {
                AssetLibrary.shared.reload()
                rows += AssetLibrary.shared.entries.filter { $0.favorite && (kind == nil || $0.kind.rawValue == kind) }.map {
                    ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue, "path": $0.path,
                     "scope": "library", "favorite": $0.favorite, "generated": $0.generated, "missing": !$0.exists] as [String: Any]
                }
            }
            return rows
        case "media.import":
            try AgentProjectCommands.validateTarget(p, current: projectPackageURL())
            guard let paths = p["paths"] as? [String], !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
                throw BridgeError(message: "Provide local media file paths.")
            }
            let files = paths.map(ProjectFiles.url)
            guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
                throw BridgeError(message: "One or more media paths are missing. No files imported.")
            }
            guard files.allSatisfy({ $0.pathExtension.lowercased() == "dogscproject" ||
                MediaAssetKind.kind(forExtension: $0.pathExtension) != nil || AssetLibrary.isSharedMedia($0) }) else {
                throw BridgeError(message: "Unsupported media type. No files imported.")
            }
            let imported = store.importMediaAssets(files, keepingInProject: true)
            let expected = files.filter { $0.pathExtension.lowercased() != "dogscproject" }.count
            guard imported.count == expected,
                  imported.allSatisfy({ asset in store.project.timeline.mediaAssets.contains { $0.id == asset.id } }) else {
                throw BridgeError(message: "Not all files could be imported. Check media_list before continuing.")
            }
            return imported.map { $0.id.uuidString }
        case "image.download":
            guard let raw = p["url"] as? String, let page = p["sourceURL"] as? String else {
                throw BridgeError(message: "Supply a direct image url and its sourceURL.")
            }
            let url = try RemoteSoundDownloader.remoteURL(raw)
            _ = try RemoteSoundDownloader.remoteURL(page)
            let package = ProjectFiles.package
            let local = try projectAssets()
            let library = AssetLibrary.sharedMedia
            func existing(in catalog: AssetLibrary, digest: String? = nil) -> AssetLibrary.Entry? {
                catalog.reload()
                return catalog.entries.first { entry in
                    guard entry.kind == .image, entry.exists, let source = entry.remoteSource else { return false }
                    return source.url == raw || source.sha256 == digest
                }
            }
            let entry: AssetLibrary.Entry
            if let cached = existing(in: library) { entry = cached }
            else if let projectImage = existing(in: local) {
                entry = try library.keepCopy(of: URL(fileURLWithPath: projectImage.path), kind: .image,
                                             name: projectImage.name, remote: projectImage.remoteSource)
            }
            else {
                let image = try await RemoteImageDownload.fetch(url)
                try Task.checkCancellation()
                guard self.store === store, package == ProjectFiles.package else {
                    throw BridgeError(message: "The open project changed during the download.")
                }
                if let cached = existing(in: library, digest: image.digest) { entry = cached }
                else {
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension(image.suffix)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    try image.bytes.write(to: temp)
                    let label = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let base = label.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent
                    entry = try library.keepCopy(of: temp, kind: .image, name: (base.isEmpty ? "Image" : base) + "." + image.suffix,
                        remote: .init(url: raw, pageURL: page, licenseURL: nil, sha256: image.digest))
                }
            }
            let asset = try store.importAssetForPlacement(entry.path)
            return ["assetId": asset.id.uuidString, "path": ProjectFiles.resolve(asset.path), "projectPath": asset.path,
                    "sharedPath": entry.path,
                    "sourceURL": entry.remoteSource?.pageURL ?? page]
        case "sound.download":
            guard let url = p["url"] as? String, let page = p["sourceURL"] as? String,
                  let license = p["licenseURL"] as? String else {
                throw BridgeError(message: "url, sourceURL and verified CC0 licenseURL are required.")
            }
            guard RemoteSoundDownloader.isCC0(license) else { throw BridgeError(message: "Only CC0 sounds are supported.") }
            _ = try RemoteSoundDownloader.remoteURL(url)
            _ = try RemoteSoundDownloader.remoteURL(page)
            let package = ProjectFiles.package
            let local = try projectAssets()
            let library = AssetLibrary.sharedMedia
            library.reload()
            let result: RemoteSoundImport.Result
            let length: Double
            if let existing = RemoteSoundImport.existing(url: url, library: library) {
                result = .init(entry: existing, reused: true)
                length = try await AVURLAsset(url: URL(fileURLWithPath: existing.path)).load(.duration).seconds
            } else if let existing = RemoteSoundImport.existing(url: url, library: local) {
                let shared = try library.keepCopy(of: URL(fileURLWithPath: existing.path), kind: .audio,
                                                  name: existing.name, remote: existing.remoteSource)
                result = .init(entry: shared, reused: true)
                length = try await AVURLAsset(url: URL(fileURLWithPath: shared.path)).load(.duration).seconds
            } else {
                let download = try await RemoteSoundDownloader.shared.download(url: url, sourceURL: page, licenseURL: license)
                defer { try? FileManager.default.removeItem(at: download.file) }
                try Task.checkCancellation()
                guard self.store === store, package == ProjectFiles.package else { throw BridgeError(message: "The project changed during the download; try again in the current project.") }
                length = download.duration
                result = try RemoteSoundImport.save(download, name: p["name"] as? String, library: library)
            }
            try Task.checkCancellation()
            guard self.store === store, package == ProjectFiles.package else { throw BridgeError(message: "The project changed during the download; try again in the current project.") }
            let owned = try local.keepCopy(of: URL(fileURLWithPath: result.entry.path), kind: .audio,
                                           name: result.entry.name, remote: result.entry.remoteSource)
            let assetID = try RemoteSoundImport.register(owned, store: store)
            return ["path": owned.path, "sharedPath": result.entry.path, "assetId": assetID.uuidString, "duration": length,
                    "reused": result.reused, "license": "CC0", "sourceURL": result.entry.remoteSource?.pageURL ?? page] as [String: Any]
        case "sound.create":
            guard let raw = p["events"], JSONSerialization.isValidJSONObject(raw) else {
                throw BridgeError(message: "events is required: [{type, at, duration?, volume?, pitch?, pan?}]")
            }
            let events = try JSONDecoder().decode([SoundSynth.Event].self, from: JSONSerialization.data(withJSONObject: raw))
            let rawName = (p["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = AssetLibrary.sanitized(rawName.isEmpty ? "音效" : rawName)
            let library = try projectAssets()
            let folder = library.folder(for: .audio)
            var url = folder.appendingPathComponent(name).appendingPathExtension("m4a")
            var copy = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(name) \(copy)").appendingPathExtension("m4a"); copy += 1
            }
            let destination = url
            let length = try await Task.detached(priority: .userInitiated) {
                try SoundSynth.render(events, to: destination)
            }.value
            library.addGenerated(url)
            store.importMediaAssets([url])
            var result: [String: Any] = ["path": url.path, "duration": length]
            if let start = num("start") {
                let id = try store.addAudioClip(sourcePath: ProjectFiles.portable(url.path), kind: .effect,
                                                at: start, outputDuration: duration)
                if let v = num("volume") {
                    var timeline = store.project.timeline
                    if let i = timeline.audioClips.firstIndex(where: { $0.id == id }) {
                        timeline.audioClips[i].volume = v
                        try store.replaceTimeline(with: timeline, actionName: "AI 调整音效")
                    }
                }
                placed(id)
                result["clipId"] = id.uuidString
            }
            return result
        case "settings.get":
            return try settingsJSON()
        case "settings.set":
            guard let patch = p["patch"] as? [String: Any] else { throw BridgeError(message: "patch (object) is required.") }
            return try applySettings(patch)
        case "app.help":
            return Self.appHelp(topic: p["topic"] as? String)
        default:
            return nil
        }
    }
}

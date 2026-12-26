import Foundation

/// Source-level hints for comparing different files. Never execute an HTML
/// document, render a frame, or reject artwork because of a possible match.
actor AgentMotionPatterns {
    struct Placement: Sendable {
        let path: String
        let start: Double
        let duration: Double
        let x: Double
        let y: Double
        let width: Double

        init?(_ motion: [String: Any]) {
            guard let path = motion["path"] as? String, let start = motion["start"] as? Double else { return nil }
            self.path = path
            self.start = start
            duration = motion["duration"] as? Double ?? 0
            x = motion["x"] as? Double ?? 0.5
            y = motion["y"] as? Double ?? 0.5
            width = motion["width"] as? Double ?? 1
        }
    }

    /// Close neighbours are review points, not evidence of a bad cut. Include
    /// the same asset twice if it really is placed back-to-back. Ignore a
    /// background layer that spans both sides of the cut.
    static func joins(_ clips: [Placement], involving path: String? = nil) -> [[String: Double]] {
        let ordered = clips.filter { $0.duration > 0 }.sorted { $0.start < $1.start }
        var active: [Placement] = []
        var result: [[String: Double]] = []
        for next in ordered {
            active.removeAll { $0.start + $0.duration < next.start - 0.5 }
            for previous in active where previous.start < next.start {
                let end = previous.start + previous.duration
                // A travelling camera can carry a handoff for a second or
                // more. Allow longer overlaps on long scenes, while keeping
                // simultaneous sustained layers out of the list.
                let handoff = min(2, max(0.5, min(previous.duration, next.duration) * 0.25))
                guard end < next.start + next.duration, end <= next.start + handoff,
                      path == nil || previous.path == path || next.path == path else { continue }
                result.append(["leftEnd": end, "rightStart": next.start, "gap": next.start - end])
                if result.count == 48 { return result }
            }
            active.append(next)
        }
        return result
    }

    struct Match: Sendable, Equatable {
        let starts: [Double]
        var layout: String?
        var similarEntrance = false

        var json: [String: Any] {
            var result: [String: Any] = ["starts": Array(starts.prefix(16)), "count": starts.count,
                                         "similarEntrance": similarEntrance]
            if let layout { result["layout"] = layout }
            return result
        }
    }

    private struct Frame {
        let x, y, width, height: Double
        func layout(at clip: Placement) -> String? {
            let w = width * clip.width, h = height * clip.width
            guard w > 0.08, h > 0.04, w < 0.92 || h < 0.88 else { return nil }
            let cx = clip.x + (x - 0.5) * clip.width
            let cy = clip.y + (y - 0.5) * clip.width
            let horizontal = cx < 0.33 ? "left" : cx > 0.67 ? "right" : "center"
            let vertical = cy < 0.29 ? "top" : cy > 0.71 ? "bottom" : "middle"
            let shape = w > h * 2 ? "strip" : h > w * 1.3 ? "portrait" : "panel"
            return "\(vertical)-\(horizontal) \(shape)"
        }
    }

    private struct Sample {
        let frame: Frame?
        let entrance: String?
    }
    private struct Cached {
        let modified: Date
        let size: Int
        let viewport: CGSize
        let sample: Sample
    }
    private var cache: [String: Cached] = [:]

    func matches(_ clips: [Placement], involving path: String? = nil,
                 viewport: CGSize = CGSize(width: 1920, height: 1080)) -> [Match] {
        guard clips.count > 1 else { return [] }
        var layouts: [String: [Int]] = [:], entrances: [String: [Int]] = [:]
        var samples: [String: Sample] = [:]
        for (i, clip) in clips.enumerated() {
            if Task.isCancelled { return [] }
            guard let sample = samples[clip.path] ?? read(clip.path, viewport: viewport) else { continue }
            samples[clip.path] = sample
            let frame = sample.frame ?? Frame(x: 0.5, y: 0.5, width: 1, height: 1)
            if let layout = frame.layout(at: clip) { layouts[layout, default: []].append(i) }
            if let entrance = sample.entrance { entrances[entrance, default: []].append(i) }
        }
        // Coalesce matching evidence by occurrence, not by filename or title.
        var groups: [[Int]: Match] = [:]
        for (layout, indices) in layouts where indices.count > 1 {
            groups[indices] = Match(starts: indices.map { clips[$0].start }.sorted(), layout: layout)
        }
        for indices in entrances.values where indices.count > 1 {
            groups[indices, default: Match(starts: indices.map { clips[$0].start }.sorted())].similarEntrance = true
        }
        return groups.compactMap { indices, group in
            if let path, !indices.contains(where: { clips[$0].path == path }) { return nil }
            return group
        }.sorted {
            if $0.starts != $1.starts { return $0.starts.lexicographicallyPrecedes($1.starts) }
            return ($0.layout ?? "") < ($1.layout ?? "")
        }
    }

    private func read(_ path: String, viewport: CGSize) -> Sample? {
        let url = URL(fileURLWithPath: path)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
                                                            .ubiquitousItemDownloadingStatusKey]),
              info.isRegularFile == true, info.ubiquitousItemDownloadingStatus != .notDownloaded,
              let size = info.fileSize, size <= 2_097_152, let modified = info.contentModificationDate else { return nil }
        if let value = cache[path], value.modified == modified, value.size == size, value.viewport == viewport { return value.sample }
        guard let html = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let sample = Sample(frame: Self.frame(in: html, canvas: viewport), entrance: Self.entrance(in: html))
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[path] = Cached(modified: modified, size: size, viewport: viewport, sample: sample)
        return sample
    }

    /// Inspect only the outer wrappers, taking position and size from nested
    /// elements when necessary. A shared theme or an invisible stage is not a card.
    private static func frame(in html: String, canvas: CGSize) -> Frame? {
        let header = String(html.prefix(65_536)).lowercased()
        guard let body = header.range(of: #"<body\b[^>]*>"#, options: .regularExpression) else { return nil }
        let head = String(header[..<body.lowerBound])
        let opening = String(header[body.upperBound...].prefix(4096))
        var viewport = (w: Double(canvas.width), h: Double(canvas.height))
        var position: [String: String] = [:]
        let tags = opening.matches(of: /<(?:div|section|article|aside|main|header|footer|figure)\b([^>]{0,1024})>/)
        for tag in tags.prefix(5) {
            let attributes = String(tag.1)
            func attribute(_ name: String) -> String {
                guard let range = attributes.range(of: #"(?:^|\s)"# + name + #"\s*=\s*["'][^"']*["']"#,
                                                    options: .regularExpression) else { return "" }
                return String(attributes[range].dropLast().drop(while: { $0 != "\"" && $0 != "'" }).dropFirst())
            }
            var declarations = ""
            let selectors = attribute("class").split(separator: " ").map { "." + $0 } + ["#" + attribute("id")]
            for selector in selectors.prefix(8) where selector.count > 1 && selector.count < 90 {
                let escaped = NSRegularExpression.escapedPattern(for: selector)
                if let rule = head.range(of: escaped + #"\s*\{[^}]*\}"#, options: .regularExpression) {
                    declarations += head[rule].drop(while: { $0 != "{" }).dropFirst().dropLast() + ";"
                }
            }
            declarations += attribute("style")
            var css: [String: String] = [:]
            for item in declarations.split(separator: ";") {
                let pair = item.split(separator: ":", maxSplits: 1)
                if pair.count == 2 { css[pair[0].trimmingCharacters(in: .whitespacesAndNewlines)] = pair[1].trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            func px(_ raw: String?, _ axis: Double) -> Double? {
                guard let raw else { return nil }
                if raw.hasSuffix("%") { return Double(raw.dropLast()).map { $0 * axis / 100 } }
                if raw.hasSuffix("vw") { return Double(raw.dropLast(2)).map { $0 * canvas.width / 100 } }
                if raw.hasSuffix("vh") { return Double(raw.dropLast(2)).map { $0 * canvas.height / 100 } }
                if raw.hasSuffix("px") { return Double(raw.dropLast(2)) }
                return raw == "0" ? 0 : nil
            }
            if let w = px(css["width"], viewport.w), let h = px(css["height"], viewport.h), w > 0, h > 0 {
                let framed = ["border-radius", "box-shadow", "border", "background", "background-color"].contains { css[$0] != nil }
                if !framed && position.isEmpty && min(w, h) >= 720 {
                    viewport = (w, h)
                    continue
                }
                if framed {
                    let combined = position.merging(css, uniquingKeysWith: { _, newer in newer })
                    let x = px(combined["left"], viewport.w).map { $0 + w/2 }
                        ?? px(combined["right"], viewport.w).map { viewport.w - $0 - w/2 }
                    let y = px(combined["top"], viewport.h).map { $0 + h/2 }
                        ?? px(combined["bottom"], viewport.h).map { viewport.h - $0 - h/2 }
                    guard x != nil || y != nil else { return nil }
                    return Frame(x: (x ?? viewport.w/2) / viewport.w, y: (y ?? viewport.h/2) / viewport.h,
                                 width: w / viewport.w, height: h / viewport.h)
                }
            }
            if css["position"] == "absolute" || css["left"] != nil || css["top"] != nil { position = css }
        }
        return nil
    }

    /// Compare the first authored actions, excluding the shared motion library,
    /// setup code, art/text, time constants and the viewport scaling boilerplate.
    private static func entrance(in html: String) -> String? {
        guard let seek = html.range(of: #"\bseek\s*(?::\s*function\s*)?\([^)]{0,60}\)\s*\{"#,
                                    options: .regularExpression) else { return nil }
        var start = seek.upperBound
        // A chapter can forward its local clock to an entirely different
        // renderer. "render(offset + t)" and a subsequent seek(0) provide
        // no evidence about what actually enters the frame.
        let opening = html[start...].prefix(180)
        if let call = opening.prefixMatch(of: /\s*(?:return\s+)?([a-zA-Z_$][a-zA-Z0-9_$]*)\s*\([^;{}]{0,100}\)\s*;?\s*\}/) {
            let name = NSRegularExpression.escapedPattern(for: String(call.1))
            let declaration = #"(?:\bfunction\s+\#(name)\s*|\b(?:const|let|var)\s+\#(name)\s*=\s*(?:function\s*)?)\([^)]{0,80}\)\s*(?:=>\s*)?\{"#
            let lower = html.range(of: "<script", options: .backwards, range: html.startIndex..<seek.lowerBound)?.lowerBound ?? html.startIndex
            let upper = html.range(of: "</script>", range: start..<html.endIndex)?.lowerBound ?? html.endIndex
            guard let renderer = html.range(of: declaration, options: .regularExpression, range: lower..<upper) else { return nil }
            start = renderer.upperBound
        }
        let body = String(html[start...].prefix(1300)).components(separatedBy: "</script>").first ?? ""
        let actions = body.split(separator: ";").filter {
            !$0.contains("innerWidth") && !$0.contains("innerHeight") && !$0.contains("=>") && !$0.contains("dogsc.seek(")
        }
        let key = actions.prefix(2).joined(separator: ";")
            .replacingOccurrences(of: #"\s+|\d*\.?\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"["'][^"']*["']"#, with: "_", options: .regularExpression)
        guard key.count >= 22, key.contains("(") || key.contains(".style.") else { return nil }
        return String(key.prefix(120))
    }
}

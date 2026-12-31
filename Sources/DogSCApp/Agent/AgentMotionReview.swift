import AppKit
import RecorderCore

/// Evidence for the author, not a score or a reason to reject a valid edit.
/// Ordinary summaries and playback never execute any additional page scripts.
@MainActor
final class AgentMotionReview {
    private struct Scene: Equatable {
        let url: URL
        let viewport: CGSize
        let duration, offset, speed: Double
        let x, y, width: Double
        let properties: [String: AnimationPropertyValue]
        let edits: [String: MotionElementEdit]
        let modified: Date
        let bytes: Int
    }

    // A revision is immutable. Include instance overrides, trim, rate and canvas
    // in the key so copied clips need not have the same results as the original.
    private struct Entry {
        let scene: Scene
        let report: [String: Any]
    }
    private var cache: [UUID: Entry] = [:]

    private struct Composition {
        var full = 0, lower = 0, classified = 0

        mutating func include(_ report: [String: Any]) {
            switch report["layout"] as? String {
            case "fullFrame": full += 1
            case "lowerHalf": lower += 1
            case "overlay": break
            default: return
            }
            classified += 1
        }

        var notes: [String] {
            guard classified >= 3 else { return [] }
            var notes: [String] = []
            if full == 0 {
                notes.append("No full-frame stage in \(classified) classified HTML placements. For multi-section narration check the composite and build a full-screen sequence where appropriate.")
            }
            if lower * 3 >= classified * 2 {
                notes.append("\(lower) of \(classified) use the lower half. Check whether key actions are confined to small overlays.")
            }
            return notes
        }
    }

    func report(for motions: [[String: Any]], in timeline: ProjectTimeline, viewport: CGSize,
                path: String? = nil, instance: String? = nil,
                willMeasure: ((Double, Double) -> Void)? = nil) async -> [String: Any]? {
        var variants: [UUID: ([String: AnimationPropertyValue], [String: MotionElementEdit])] = [:]
        for clip in timeline.animationClips {
            variants[clip.id] = (clip.properties, clip.elementEdits)
        }
        if case let .edited(segments) = timeline.sourceSequence {
            for segment in segments {
                if let media = segment.media, media.motionPath != nil {
                    variants[segment.id] = (media.properties, media.elementEdits)
                }
            }
        }
        cache = cache.filter { variants[$0.key] != nil }
        var selected = Composition(), reviewed = Composition()
        var unresolved: [Double] = []
        var details: [[String: Any]] = []
        var count = 0
        let deadline = ContinuousClock.now + .seconds(10)
        for motion in motions {
            guard let file = motion["path"] as? String,
                  let identifier = (motion["clipId"] ?? motion["segmentId"]) as? String,
                  let id = UUID(uuidString: identifier),
                  let start = motion["start"] as? Double,
                  let length = motion["duration"] as? Double, length > 0 else { continue }
            if Task.isCancelled { return nil }
            // Warn while a series is being authored, without re-running any
            // other page on create/update. Only unchanged cached instances count.
            let requested = (path == nil || file == path) && (instance == nil || identifier == instance)
            guard requested || cache[id] != nil else { continue }
            if requested { count += 1 }
            let url = URL(fileURLWithPath: file)
            guard let (properties, edits) = variants[id],
                  let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey]),
                  info.ubiquitousItemDownloadingStatus != .notDownloaded,
                  let bytes = info.fileSize, bytes <= 4_194_304, let modified = info.contentModificationDate else {
                if requested { unresolved.append(start) }
                continue
            }
            let scene = Scene(url: url, viewport: viewport, duration: length,
                              offset: motion["sourceStart"] as? Double ?? 0, speed: motion["playbackRate"] as? Double ?? 1,
                              x: motion["x"] as? Double ?? 0.5, y: motion["y"] as? Double ?? 0.5,
                              width: motion["width"] as? Double ?? 1, properties: properties, edits: edits,
                              modified: modified, bytes: bytes)
            let result: [String: Any]
            if let entry = cache[id], entry.scene == scene {
                result = entry.report
            } else {
                guard requested else { continue }
                guard ContinuousClock.now < deadline else { unresolved.append(start); continue }
                willMeasure?(start, length)
                guard let measured = await Self.measure(scene) else {
                    unresolved.append(start)
                    continue
                }
                result = measured
                if (cache.count < 256 || cache[id] != nil),
                   (measured["warnings"] as? [String])?.contains("measurementBudgetExceeded") != true {
                    cache[id] = Entry(scene: scene, report: measured)
                }
            }
            reviewed.include(result)
            guard requested else { continue }
            selected.include(result)
            if path != nil || result["warnings"] != nil || result["hold"] != nil {
                var detail = result
                detail["start"] = start
                detail["id"] = identifier
                details.append(detail)
            }
        }
        guard count > 0 else { return nil }
        var summary: [String: Any] = ["placements": count, "classified": selected.classified,
                                      "fullFrame": selected.full, "lowerHalf": selected.lower]
        let notes = reviewed.notes
        if !notes.isEmpty { summary["composition"] = notes }
        if !unresolved.isEmpty {
            summary["unchecked"] = unresolved.count
            summary["uncheckedStarts"] = Array(unresolved.prefix(24))
        }
        if !details.isEmpty {
            summary["scenes"] = Array(details.prefix(32))
            if details.count > 32 { summary["additionalScenes"] = details.count - 32 }
        }
        return summary
    }

    // An author may supply an asynchronous seek which never resolves. Keep
    // review bounded, independent of the lifetime of the preview and exporter.
    private static func measure(_ scene: Scene) async -> [String: Any]? {
        let renderer = HTMLMotionRenderer(orderedWindows: false, reviewOnly: true)
        defer { renderer.close() }
        var measured: [String: Any]?
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<Void, Never>? = continuation
            let timer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                pending?.resume()
                pending = nil
            }
            Task { @MainActor in
                let result = await renderer.review(path: scene.url.path, viewport: scene.viewport,
                    properties: scene.properties, edits: scene.edits, script: script,
                    arguments: ["duration": scene.duration, "offset": scene.offset, "speed": scene.speed,
                                "px": scene.x, "py": scene.y, "scale": scene.width])
                timer.cancel()
                guard pending != nil else { return }
                measured = result
                pending?.resume()
                pending = nil
            }
        }
        return measured
    }

    static let script = #"""
    // Runs only in a private review page. Bound work even for very long placements.
    const count = Math.min(180, Math.max(12, Math.ceil(duration * 10)));
    const dt = duration / count, w = innerWidth, h = innerHeight;
    const flags = new Set(), badMasks = new Set(), textRange = document.createRange();
    const controls = window.dogsc;
    const color = s => s && s !== 'none' && s !== 'transparent' && !/^rgba\([^)]*,\s*0(?:\.0+)?\)$/.test(s);
    const solid = s => color(s) && !s.startsWith('rgba(') && !s.startsWith('url(');
    let lastMask = '', prev = new Map(), lastUnits = new Map(), visible = 0, low = 0, stage = 0, move = 0, fade = 0;
    let still = 0, longest = 0, end = 0, off = 0;
    const started = performance.now();
    function result() {
      const warnings = Array.from(flags);
      if (badMasks.size) warnings.push("clipPath has no width/height. Animate its rect instead: " + [...badMasks].slice(0,5).join(", "));
      if (!visible) warnings.push("noVisibleContent");
      if (!flags.has('verifyRasterFrames') && visible > 0 && !move && fade) warnings.push("opacityOnly");
      if (!flags.has('verifyRasterFrames') && visible > 0 && !move && !fade) warnings.push("noObservedChange");
      if (!flags.has('verifyRasterFrames') && duration >= 4 && move && move < count * .25 && longest*dt >= 1.5) warnings.push("littleMovement");
      return {
        samples:count+1, observedMotion: +(move / count).toFixed(2),
        layout: !visible || flags.has('verifyRasterFrames') ? 'unknown' : stage >= Math.ceil((count+1)*.18) ? 'fullFrame'
          : low / visible > .63 ? 'lowerHalf' : 'overlay',
        ...(longest * dt >= 1.5 ? {hold:[+(end-longest*dt).toFixed(2),+end.toFixed(2)]} : {}),
        ...(warnings.length ? {warnings} : {})
      };
    }
    for (let i=0; i<=count; i++) {
      if (performance.now()-started>650) return {warnings:["measurementBudgetExceeded"]};
      const t = offset + Math.min(i*dt, duration*.99999)*speed;
      try {
        if (typeof controls?.seek === 'function') await controls.seek(t);
      } catch {
        return {warnings:["seekFailed"], localTime:+(i*dt).toFixed(3)};
      }
      for (const a of document.getAnimations()) { a.pause(); a.currentTime=t*1000; }
      const elements = document.querySelectorAll('html,body,body *');
      if (elements.length>1100) return {warnings:["complexDOM"]};
      for (const m of document.querySelectorAll('clipPath[width],clipPath[height]')) badMasks.add(m.id.replace(/[^\w.-]/g,'').slice(0,48)||'clipPath');
      const alpha = new Map(), now = new Map(), units = new Map();
      let spatial=false, fades=false, full=false, upper=false, outside=false;
      const mask = Array.from(document.querySelectorAll("clipPath,mask"), m => m.innerHTML).join("");
      if (i && mask!==lastMask) spatial=true;
      lastMask=mask;
      for (const node of elements) {
        const tag = node.localName;
        if (['script','style','link','meta','defs','clipPath','mask','symbol','pattern','filter','linearGradient','radialGradient'].includes(tag)) continue;
        const a=node===document.documentElement ? 1 : (alpha.get(node.parentElement)||0);
        if (a<.05) continue;
        const css=getComputedStyle(node), opacity=a*Number(css.opacity);
        if (opacity<.05 || css.display==='none') continue;
        alpha.set(node,opacity);
        if (css.visibility!=='visible' || tag==='g') continue;
        const svg = node.namespaceURI==='http://www.w3.org/2000/svg' && tag!=='svg';
        const text = (tag==='text' || tag==='tspan' || !svg) && Array.from(node.childNodes).some(c=>c.nodeType===3 && c.nodeValue.trim());
        if (svg && (tag==='text' || tag==='tspan') && !text) continue;
        const bg = svg ? css.fill : css.backgroundColor;
        const image = ['img','image','video','canvas'].includes(tag) || css.backgroundImage!=='none';
        if (!(text || image || color(bg) || (svg ? color(css.stroke) : parseFloat(css.borderTopWidth)>0))) continue;
        // CSS propagates the root or body's background to the viewport even
        // on pages where every child is absolutely positioned.
        const canvasBg = node===document.documentElement || (node===document.body &&
          !color(getComputedStyle(document.documentElement).backgroundColor) && getComputedStyle(document.documentElement).backgroundImage==='none');
        let r=node.getBoundingClientRect();
        // Split units have extra padding for shadows. Use the glyph box for
        // bounds, or an aligned first word can look off-screen.
        if (text && !svg && node.classList.contains('dogsc-unit')) {
          textRange.selectNodeContents(node);
          r=textRange.getBoundingClientRect();
        }
        const l=px+((canvasBg?0:r.left)/w-.5)*scale, top=py+((canvasBg?0:r.top)/h-.5)*scale;
        const width=(canvasBg?1:r.width/w)*scale, height=(canvasBg?1:r.height/h)*scale;
        if (l+width<=0 || l>=1 || top+height<=0 || top>=1) continue;
        const cover = l<=.015 && top<=.015 && l+width>=.985 && top+height>=.985;
        if (cover && opacity>.9 && (tag==='rect' || !svg) && (solid(bg) || ['img','image','video'].includes(tag) || css.backgroundImage!=='none')) full=true;
        if (tag==='canvas' || tag==='video') flags.add("verifyRasterFrames");
        if (node.matches('img, image') && !node.getAttribute('href')?.startsWith('data:') && !node.getAttribute('src')?.startsWith('data:')) flags.add("verifyExternalImage");
        if (text && opacity>.8 && (l<-.01 || l+width>1.01 || top<-.01 || top+height>1.01)) outside=true;
        if (text && opacity>.5 && /^\s*[\[【(（]?\s*(待补(?:录屏|样片|画面|素材|实拍)|placeholder\b|insert (?:footage|clip) here\b)/i.test(node.textContent)) {
          flags.add('visiblePlaceholder');
        }
        if (text && (node.classList.contains('dogsc-unit') || tag==='tspan')) {
          const line = node.parentElement;
          units.set(line,(units.get(line)||0)+1);
        }
        if (!text && width<.014 && height<.055) continue; // blinking caret or small ornament
        if (!cover && top<.5) upper=true;
        const shape = svg ? [node.getAttribute('d'),node.getAttribute('points'),css.strokeDasharray,css.strokeDashoffset].join('|') : '';
        const ink = text ? node.textContent.slice(0,160) : '';
        const old=prev.get(node);
        if (old) {
          if (Math.abs(old.opacity-opacity)>.025) fades=true;
          if (opacity>.16 && Math.max(Math.abs(l-old.l),Math.abs(top-old.top),Math.abs(width-old.width),Math.abs(height-old.height))>.003) spatial=true;
          if (shape!==old.shape || ink!==old.ink || css.clipPath!==old.clip || css.transform!==old.transform) spatial=true;
        }
        now.set(node,{l,top,width,height,shape,ink,opacity,clip:css.clipPath,transform:css.transform});
      }
      // Layout stays fixed for a typewriter. Count actually visible glyphs,
      // not the complete, already laid-out textContent of the line.
      for (const [line,n] of units) {
        if (lastUnits.has(line) && lastUnits.get(line)!==n) spatial=true;
      }
      lastUnits=units;
      off = outside ? off+1 : 0;
      if (off>=3 && (off-1)*dt>.32) flags.add("textOutsideFrame");
      if (now.size) {visible++;if (!upper) low++;if (full) stage++;}
      if (i>0) {
        if (spatial) move++;
        else if (fades) fade++;
        still = now.size && !spatial && !fades && now.size===prev.size ? still+1 : 0;
        if (still>longest) {longest=still;end=i*dt;}
      }
      prev=now;
    }
    return result();

    """#
}

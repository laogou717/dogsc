import AppKit

struct CaptureWindowSurface: Equatable {
    let id: UInt32
    let frame: CGRect

    @MainActor
    static func onScreen() -> [Self] {
        let descriptions = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let top = CGDisplayBounds(CGMainDisplayID()).height
        return descriptions.compactMap { description in
            guard (description[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (description[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0 > 0.01,
                  let id = (description[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != getpid()
                    || CaptureEditorWindows.shared.includes(id),
                  let bounds = description[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 0, rect.height > 0 else { return nil }
            return Self(id: id, frame: CGRect(x: rect.minX, y: top - rect.maxY,
                                              width: rect.width, height: rect.height))
        }
    }

    static func navigable(_ stack: [Self], catalog: [CaptureWindowInfo],
                          screens: [CGRect]) -> [UInt32] {
        let allowed = Set(catalog.map(\.id))
        var result: [UInt32] = []
        for (index, item) in stack.enumerated() where allowed.contains(item.id) {
            var pieces = screens.map { $0.intersection(item.frame) }.filter { !$0.isEmpty }
            for occluder in stack[..<index] {
                if pieces.isEmpty { break }
                guard occluder.frame.intersects(item.frame) else { continue }
                pieces = pieces.flatMap { part -> [CGRect] in
                    let cut = part.intersection(occluder.frame)
                    guard !cut.isEmpty else { return [part] }
                    return [
                        CGRect(x: part.minX, y: part.minY, width: part.width, height: cut.minY - part.minY),
                        CGRect(x: part.minX, y: cut.maxY, width: part.width, height: part.maxY - cut.maxY),
                        CGRect(x: part.minX, y: cut.minY, width: cut.minX - part.minX, height: cut.height),
                        CGRect(x: cut.maxX, y: cut.minY, width: part.maxX - cut.maxX, height: cut.height),
                    ].filter { $0.width >= 2 && $0.height >= 2 }
                }
            }
            if !pieces.isEmpty { result.append(item.id) }
        }
        return result
    }
}

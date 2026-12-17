import AppKit
import CoreText
import CryptoKit
import RecorderCore

extension TitleCard.Face {
    var name: String {
        switch self {
        case .bold: "醒目"
        case .spaced: "疏排"
        case .chapter: "章节"
        case .serif: "衬线"
        }
    }

    var sample: TitleCard {
        switch self {
        case .bold: TitleCard(text: "STUDIO", face: self)
        case .spaced: TitleCard(text: appLocalized("片名"), face: self)
        case .chapter: TitleCard(text: appLocalized("01  /  开场"), face: self)
        case .serif: TitleCard(text: appLocalized("尾声"), face: self)
        }
    }

    var tracking: CGFloat {
        switch self {
        case .bold: -0.025
        case .spaced: 0.24
        case .chapter: 0.02
        case .serif: 0.08
        }
    }

    func font(_ size: CGFloat) -> NSFont {
        switch self {
        case .bold: return .systemFont(ofSize: size, weight: .black)
        case .spaced: return .systemFont(ofSize: size, weight: .semibold)
        case .chapter: return .monospacedSystemFont(ofSize: size, weight: .bold)
        case .serif:
            return NSFont(name: "STSongti-SC-Bold", size: size)
                ?? NSFont(name: "Georgia-Bold", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .bold)
        }
    }
}

/// Save one transparent image per distinct title, only at the commit boundary.
/// A copied or split title never mutates its sibling's pixels. The same asset
/// travels through preview, undo, export, recovery and older DogSC releases.
enum EditorTitleArtwork {
    static func normalized(_ value: TitleCard) throws -> TitleCard {
        var card = value
        card.text = value.text.components(separatedBy: .newlines)
            .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.text.isEmpty, card.text.utf8.count <= 1024, card.text.count <= 96 else {
            throw TitleIssue.length
        }
        return card
    }

    static func path(for card: TitleCard) -> String {
        let signature = "v1|\(card.face.rawValue)|\(card.ink.hexString)|\(card.text)"
        let digest = SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined()
        return "assets/title-\(digest).png"
    }

    private enum TitleIssue: LocalizedError {
        case length, artwork
        var errorDescription: String? {
            switch self {
            case .length: appLocalized("请输入 1 到 96 个字符作为标题。")
            case .artwork: appLocalized("标题未能生成，请检查项目位置后重试。")
            }
        }
    }

    static func render(_ card: TitleCard) throws -> CGImage {
        let em: CGFloat = 240
        let ink = card.ink.components
        let attributed = NSAttributedString(string: card.text, attributes: [
            .font: card.face.font(em),
            .kern: em * card.face.tracking,
            .foregroundColor: NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        // Use actual glyph extents, including fallback CJK faces, emoji and
        // overhanging accents. Keep short single-glyph titles from filling the canvas.
        let shape = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard shape.width > 0, shape.height > 0, shape.width.isFinite, shape.height.isFinite else {
            throw TitleIssue.length
        }
        let width = max(shape.width + em * 0.32, em * 3.2)
        let height = max(shape.height + em * 0.32, em * 1.18)
        let scale = min(1, 2880 / width, 1024 / height)
        let w = Int(ceil(width * scale)), h = Int(ceil(height * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw TitleIssue.artwork }
        context.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        context.scaleBy(x: scale, y: scale)
        context.setShouldSmoothFonts(false)
        context.textPosition = CGPoint(x: -shape.midX, y: -shape.midY)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { throw TitleIssue.artwork }
        return image
    }

    static func write(_ card: TitleCard, in package: URL) throws {
        let root = package.standardizedFileURL.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(path(for: card))
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              folder.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path
        else { throw TitleIssue.artwork }
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        if fm.fileExists(atPath: url.path), url.resolvingSymlinksInPath().path == url.path,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetStatus(source) == .statusComplete { return }
        let bitmap = NSBitmapImageRep(cgImage: try render(card))
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw TitleIssue.artwork }
        try data.write(to: url, options: .atomic)
    }
}

extension StickerClip {
    var titlePreviewTime: TimeInterval {
        timing.startTime + min(timing.duration / 2, enterDuration + 0.08)
    }
}

extension EditorStore {
    @discardableResult
    func addTitle(_ value: TitleCard, at time: Double, duration: Double, layer: Int? = nil,
                  package: URL? = ProjectFiles.package) throws -> StickerClip {
        let title = try EditorTitleArtwork.normalized(value)
        guard duration.isFinite, duration > 0, time.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        let start = min(max(time, 0), max(0, duration - 0.25))
        let timing = OverlayTiming(startTime: start, duration: min(3, duration - start))
        var timeline = project.timeline
        var clip = StickerClip(
            timing: timing, relativePath: EditorTitleArtwork.path(for: title),
            width: title.face == .chapter ? 0.34 : 0.43,
            cornerRadius: 0, shadowOpacity: 0.34, shadowRadius: 9, shadowOffsetY: 3,
            animation: .fade, enterDuration: min(0.21, timing.duration / 4),
            exitDuration: min(0.16, timing.duration / 4), backdropBlur: 0,
            layerIndex: layer ?? timeline.visualLayer(for: timing)
        )
        clip.titleCard = title
        timeline.stickerClips.append(clip)
        try publishTitle(title, timeline: timeline, package: package, action: "添加标题")
        selection = .sticker(clip.id)
        return clip
    }

    func editTitle(id: UUID, package: URL? = ProjectFiles.package, change: (inout TitleCard) -> Void) throws {
        var timeline = project.timeline
        guard let index = timeline.stickerClips.firstIndex(where: { $0.id == id }),
              var title = timeline.stickerClips[index].titleCard else { return }
        change(&title)
        title = try EditorTitleArtwork.normalized(title)
        guard timeline.stickerClips[index].titleCard != title else { return }
        timeline.stickerClips[index].titleCard = title
        timeline.stickerClips[index].relativePath = EditorTitleArtwork.path(for: title)
        try publishTitle(title, timeline: timeline, package: package, action: "修改标题")
    }

    private func publishTitle(_ title: TitleCard, timeline: ProjectTimeline, package: URL?, action: String) throws {
        guard let package else { throw CocoaError(.fileNoSuchFile) }
        guard let command = ProjectCommand.replacingTimeline(in: project, with: timeline) else { return }
        try apply(command, actionName: appLocalized(action), registersUndo: true) {
            try EditorTitleArtwork.write(title, in: package)
        }
    }
}

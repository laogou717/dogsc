import SwiftUI
import ImageIO

// Shared DogMD sticker atlas coordinates and folder silhouette. Only bundled
// artwork is shared. User photos belong to this application's library.
@MainActor
enum FolderArtwork {
    static let base: URL = {
        let bundled = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("Support/FolderArt")
        #if DEBUG
        // SwiftPM tests have no application bundle.
        if !FileManager.default.fileExists(atPath: bundled.path) {
            return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Support/FolderArt")
        }
        #endif
        return bundled
    }()
    static let badges = ["film", "pico", "tiny", "spark", "sun", "bolt", "sound", "off"]
    private static var photos: URL {
        URL.applicationSupportDirectory.appendingPathComponent(Bundle.main.bundleIdentifier ?? "DogSC")
            .appendingPathComponent("FolderPictures", isDirectory: true)
    }

    static func store(_ image: NSImage) throws -> UUID {
        let id = UUID()
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        guard let data = image.tiffRepresentation,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = thumbnail(source, pixels: 780),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileReadCorruptFile) }
        try png.write(to: photos.appendingPathComponent(id.uuidString + ".png"), options: .atomic)
        return id
    }

    static func photo(_ id: UUID) -> NSImage? {
        if let hit = cache.object(forKey: id.uuidString as NSString) { return hit }
        guard let image = NSImage(contentsOf: photos.appendingPathComponent(id.uuidString + ".png")) else { return nil }
        cache.setObject(image, forKey: id.uuidString as NSString)
        return image
    }

    static func discard(_ id: UUID) {
        cache.removeObject(forKey: id.uuidString as NSString)
        try? FileManager.default.removeItem(at: photos.appendingPathComponent(id.uuidString + ".png"))
    }

    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 72 * 1024 * 1024
        c.countLimit = 256
        return c
    }()
    private static let sheets = NSCache<NSString, NSImage>()

    static func resource(_ path: String) -> NSImage {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        guard let image = NSImage(contentsOf: base.appendingPathComponent(path)) else { return NSImage() }
        cache.setObject(image, forKey: path as NSString, cost: max(1, Int(image.size.width * image.size.height * 4)))
        return image
    }
    static func subject(_ key: String) -> NSImage {
        let asset = FolderMotif.byID[key] ?? FolderMotif.byID["dog"]
        guard let asset else { return NSImage() }
        let cacheKey = "motif.\(asset.id)" as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        let sheet = asset.atlas ?? asset.id
        let file = base.appendingPathComponent("Stickers/\(sheet).webp")
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return NSImage() }
        let cg: CGImage?
        if asset.rect.count == 4 {
            let full: NSImage
            if let sheet = sheets.object(forKey: sheet as NSString) {
                full = sheet
            } else {
                guard
                    let original = CGImageSourceCreateImageAtIndex(
                        source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                else { return NSImage() }
                full = NSImage(cgImage: original, size: .zero)
                sheets.setObject(full, forKey: sheet as NSString)
            }
            let xy = asset.rect
            cg = full.cgImage(forProposedRect: nil, context: nil, hints: nil)?.cropping(
                to: CGRect(x: xy[0], y: xy[1], width: xy[2], height: xy[3]))
        } else {
            cg = Self.thumbnail(source, pixels: 380)
        }
        guard let cg else { return NSImage() }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: cacheKey, cost: cg.width * cg.height * 4)
        return image
    }
    static func thumbnail(_ input: CGImageSource, pixels: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels, kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary)
    }
    static func rim(_ source: NSImage, identity: String) -> NSImage {
        let key = "edge.\(identity)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let size = 264
        guard let bitmap = source.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let ctx = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return NSImage() }
        let scale = 240 / CGFloat(max(bitmap.width, bitmap.height))
        let w = scale * CGFloat(bitmap.width)
        let h = scale * CGFloat(bitmap.height)
        let rect = CGRect(x: (264 - w) / 2, y: (264 - h) / 2, width: w, height: h)
        ctx.interpolationQuality = .medium
        ctx.draw(bitmap, in: rect)
        for i in 0..<24 {
            let a = CGFloat(i) * .pi / 12
            ctx.draw(bitmap, in: rect.offsetBy(dx: 9 * cos(a), dy: 9 * sin(a)))
        }
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(.init(x: 0, y: 0, width: size, height: size))
        guard let outline = ctx.makeImage() else { return NSImage() }
        let result = NSImage(cgImage: outline, size: .zero)
        cache.setObject(result, forKey: key, cost: size * size * 4)
        return result
    }
}

@MainActor
struct FolderMotif: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let group: String
    let terms: [String]
    let tint: Int
    let atlas: String?
    let rect: [Int]
    static let all: [FolderMotif] = {
        guard let data = try? Data(contentsOf: FolderArtwork.base.appendingPathComponent("motifs.json")) else { return [] }
        return (try? JSONDecoder().decode([FolderMotif].self, from: data)) ?? []
    }()
    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
}

private struct FolderFace: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var path = Path()
        path.move(to: p(0.005, 0.116))
        path.addCurve(to: p(0.075, 0.006), control1: p(0.005, 0.052), control2: p(0.034, 0.006))
        path.addLine(to: p(0.296, 0.006))
        path.addCurve(to: p(0.36, 0.036), control1: p(0.326, 0.006), control2: p(0.338, 0.012))
        path.addLine(to: p(0.433, 0.111))
        path.addQuadCurve(to: p(0.494, 0.14), control: p(0.46, 0.14))
        path.addLine(to: p(0.927, 0.14))
        path.addQuadCurve(to: p(0.995, 0.253), control: p(0.995, 0.14))
        path.addLine(to: p(0.982, 0.852))
        path.addQuadCurve(to: p(0.902, 0.986), control: p(0.98, 0.986))
        path.addLine(to: p(0.094, 0.986))
        path.addQuadCurve(to: p(0.017, 0.852), control: p(0.02, 0.986))
        path.closeSubpath()
        return path
    }
}
struct FolderPalette {
    let main: Color
    let lip: Color
    let ink: Color
    init(_ m: UInt32, _ l: UInt32, _ i: UInt32) {
        main = Color(nsColor: SkyInk.rgb(m))
        lip = Color(nsColor: SkyInk.rgb(l))
        ink = Color(nsColor: SkyInk.rgb(i))
    }
    static let all = [
        Self(0xa59af9, 0xb5aafb, 0x7361df), Self(0x7dbced, 0x94cbf6, 0x3283d4),
        Self(0xffcc78, 0xffcd85, 0xe69940), Self(0x7ed6c0, 0x8cdcc7, 0x2ea689),
        Self(0xf7a2af, 0xfcb2bf, 0xd06181), Self(0xb0bdcf, 0xb7c4d6, 0x73849f),
        Self(0xc5df8e, 0xcde59c, 0x7f9f46), Self(0xffab72, 0xffb997, 0xe77545)
    ]
}

struct ProjectFolderIcon: View {
    let folder: ProjectFolder
    let width: CGFloat
    var raised = false
    var project: LibraryProject?
    var draft: NSImage?
    @State private var cover: CGImage?
    @State private var note: ProjectTrace.Cue?
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var small: Bool { width < 70 }
    private var color: FolderPalette { FolderPalette.all.indices.contains(folder.tint) ? FolderPalette.all[folder.tint] : FolderPalette.all[1] }

    var body: some View {
        let up = raised && !reduced
        let gradient = LinearGradient(colors: [color.main, color.ink], startPoint: .topLeading, endPoint: .bottomTrailing)
        ZStack {
            RoundedRectangle(cornerRadius: 14).fill(gradient).frame(width: 97, height: 50).offset(x: 33, y: -30)
            RoundedRectangle(cornerRadius: 15).fill(gradient).frame(width: 169, height: 98).offset(y: 6)
            if let project {
                ZStack {
                    if let cover { Image(decorative: cover, scale: 1).resizable().scaledToFill() }
                    else { color.ink.opacity(0.7); AppLineIcon(kind: .opening, size: 20).foregroundStyle(.white) }
                }
                .frame(width: 85, height: 76).clipped().padding(4).background(.white, in: RoundedRectangle(cornerRadius: 9))
                .shadow(color: .black.opacity(0.18), radius: 2).rotationEffect(.degrees(up ? -8 : -4)).offset(x: -12,y: up ? -33 : -22)
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(color.main).frame(width: 19, height: 2)
                    Text(verbatim: note?.title ?? project.title).lineLimit(1).font(.appUI(size: 9, weight: .semibold))
                    if let note { Text(verbatim: ProjectTrace.clock(note.time)).font(.system(size: 7, design: .monospaced)) }
                    Spacer()
                }.foregroundStyle(.black.opacity(0.75)).padding(7).frame(width: 77, height: 91)
                    .background(.white, in: RoundedRectangle(cornerRadius: 7)).shadow(color: .black.opacity(0.17), radius: 2)
                    .rotationEffect(.degrees(up ? 18 : 12)).offset(x: 39, y: up ? -21 : -9)
            }
            front.offset(y: 19).shadow(color: .black.opacity(0.16), radius: 3, y: 3)
        }
        .frame(width: 181, height: 144).scaleEffect(width / 181).frame(width: width, height: width * 144 / 181)
        .animation(reduced ? nil : .spring(duration: 0.38, bounce: 0.15), value: up)
        .task(id: project?.id) {
            cover = nil; note = nil
            guard !small, let project, let trace = try? await ProjectTrace.load(project.url) else { return }
            let frame = await trace.frame(at: 0)
            guard !Task.isCancelled else { return }
            cover = frame
            note = trace.markers.first
        }
    }

    private var front: some View {
        let photo = draft ?? folder.photograph.flatMap { FolderArtwork.photo($0) }
        return ZStack {
            if let photo, folder.fillsCover {
                Image(nsImage: photo).resizable().scaledToFill().frame(width: 181, height: 104).clipShape(FolderFace())
            } else {
                FolderFace().fill(LinearGradient(stops: [
                    .init(color: color.lip, location: 0), .init(color: color.main, location: 0.93),
                    .init(color: .white.opacity(0.8), location: 0.98), .init(color: color.main, location: 1)
                ], startPoint: .top, endPoint: .bottom))
                FolderFace().fill(RadialGradient(colors: [.white.opacity(0.73), .clear],
                    center: UnitPoint(x: 0.2, y: -0.3), startRadius: 0, endRadius: 125))
                ZStack {
                    if let photo {
                        Image(nsImage: photo).resizable().scaledToFill().frame(width: 66, height: 66)
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                            .overlay(RoundedRectangle(cornerRadius: 13).stroke(.white, lineWidth: folder.whiteEdge ? 3 : 0))
                    } else {
                        let art = FolderArtwork.subject(folder.sticker)
                        if folder.whiteEdge && !small {
                            Image(nsImage: FolderArtwork.rim(art, identity: folder.sticker)).resizable().frame(width: 80, height: 80)
                        }
                        Image(nsImage: art).resizable().scaledToFit().frame(width: 73, height: 73)
                    }
                }.rotationEffect(.degrees(-6)).shadow(color: .black.opacity(0.18), radius: 1.5, y: 2).offset(y: 6)
                if !small && folder.badge != "off" && FolderArtwork.badges.contains(folder.badge) {
                    Image(nsImage: FolderArtwork.resource("Marks/badge-\(folder.badge).svg"))
                        .resizable().scaledToFit().frame(width: 32, height: 32)
                        .rotationEffect(.degrees(-6)).offset(x: 42, y: folder.badge == "film" ? 19 : -15)
                }
            }
            FolderFace().stroke(.white.opacity(0.8), lineWidth: 1.2)
        }.frame(width: 181, height: 104)
    }
}

import AppKit
import CoreImage
import Foundation
import RecorderCore

/// Shared by the recorded cursor style and the live editor overlay. The
/// origin is the contact point, in downward-positive coordinates.
enum RoundedPointerOutline {
    /// Visible width on the shared 112-point grid, after the fill covers the inner half.
    static let rimWidth: CGFloat = 3.5
    static let navy = CGColor(srgbRed: 11 / 255, green: 20 / 255, blue: 36 / 255, alpha: 1)

    static func path() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -5, y: 3))
        path.addQuadCurve(to: CGPoint(x: 5, y: 3), control: CGPoint(x: 0, y: -4))
        path.addLine(to: CGPoint(x: 29, y: 56))
        path.addQuadCurve(to: CGPoint(x: 22, y: 66), control: CGPoint(x: 35, y: 70))
        path.addLine(to: CGPoint(x: 6, y: 58))
        path.addQuadCurve(to: CGPoint(x: -6, y: 58), control: CGPoint(x: 0, y: 55))
        path.addLine(to: CGPoint(x: -22, y: 66))
        path.addQuadCurve(to: CGPoint(x: -29, y: 56), control: CGPoint(x: -35, y: 70))
        path.closeSubpath()
        return path
    }
}

/// Vector artwork used when a style's system bitmap is too small for the
/// requested raster size. The HI services framework ships the exact cursor
/// artwork as a vector PDF plus a shadow spec — the same source the system
/// itself rasterizes for `NSCursor` — so redrawing it at any size reproduces
/// the native design crisply, while its footprint is mapped onto the system
/// bitmap's measured artwork box so the on-screen size never jumps.
struct CursorVectorSource {
    let pageImage: NSImage
    let pageWidthPoint: CGFloat
    let pageHeightPoint: CGFloat
    /// Normalized (0…1 of the reference raster) artwork alpha boxes.
    let pdfArtworkRect: CGRect
    let bitmapArtworkRect: CGRect
    let shadowColor: NSColor
    let shadowOffsetPoint: CGSize
    let shadowBlurPoint: CGFloat
    /// Largest pixel dimension of the system bitmap's best representation.
    let maxBitmapPixel: CGFloat

    var pageMaxPoint: CGFloat { max(pageWidthPoint, pageHeightPoint) }
}

struct ResolvedCursorAsset: Identifiable, @unchecked Sendable {
    let id: CursorAssetID
    let displayName: String
    let image: NSImage?
    let metrics: CursorAssetMetrics
    /// Present only for styles the system bitmap resolves at 1x/2x where the
    /// same design also ships as vector PDF (pointing hand, open/closed hand,
    /// crosshair).
    let vectorSource: CursorVectorSource?

    var isHidden: Bool { id == .hidden }

    /// 光标栅格渲染的默认超采样高度：覆盖至 8K 画布 × 6× 样式大小（约 1056px）
    /// 的导出与光栅预览，无需在合成器内放大。
    static let sourceRenderPixelHeight: CGFloat = 1_088

    /// Rasterize the cursor at an exact pixel size.
    ///
    /// - When the target fits the system bitmap's best representation the
    ///   bitmap is resampled directly (the exact native artwork, downscaled).
    /// - When the target exceeds it and a vector source exists, the PDF
    ///   artwork is drawn at the target size — crisp at any zoom.
    /// - Otherwise the bitmap is capped at its best representation so the
    ///   caller never receives a blurry upscale. Vector-backed images without
    ///   bitmap representations (SF symbol fallback) draw directly at any size.
    func rasterizedPixelImage(width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, image != nil else { return nil }
        let targetMax = CGFloat(max(width, height))
        if let vectorSource, targetMax > vectorSource.maxBitmapPixel {
            return Self.rasterizedVector(
                vectorSource,
                width: width,
                height: height
            )
        }
        let nativeMax = image.flatMap(Self.maxBitmapPixel)
            ?? CGFloat.greatestFiniteMagnitude
        let capped = targetMax > nativeMax
            ? nativeMax / targetMax
            : 1
        let drawWidth = max(Int((CGFloat(width) * capped).rounded(.up)), 1)
        let drawHeight = max(Int((CGFloat(height) * capped).rounded(.up)), 1)
        return Self.rasterizedBitmap(image!, width: drawWidth, height: drawHeight)
    }

    func renderSource() -> CursorRenderSource? {
        guard image != nil else { return nil }
        let aspect = metrics.intrinsicSize.width
            / max(metrics.intrinsicSize.height, 1)
        // Bound memory when exporting a catalogue with several roles per theme.
        let height: CGFloat = id.rawValue.hasPrefix("dogsc.role.") ? 384 : Self.sourceRenderPixelHeight
        let width = max(1, height * aspect)
        guard let cgImage = rasterizedPixelImage(
            width: Int(width.rounded(.up)),
            height: Int(height)
        ) else { return nil }
        return CursorRenderSource(image: CIImage(cgImage: cgImage), metrics: metrics)
    }

    private static func maxBitmapPixel(of image: NSImage) -> CGFloat? {
        var best: CGFloat?
        for rep in image.representations {
            guard let bitmap = rep as? NSBitmapImageRep else { continue }
            let pixels = CGFloat(max(bitmap.pixelsWide, bitmap.pixelsHigh))
            best = max(best ?? 0, pixels)
        }
        return best
    }

    private static func rasterizedBitmap(
        _ image: NSImage,
        width: Int,
        height: Int
    ) -> CGImage? {
        Self.renderBitmap(width: width, height: height) { _ in
            image.draw(
                in: NSRect(x: 0, y: 0, width: width, height: height),
                from: NSRect(origin: .zero, size: image.size),
                operation: .copy,
                fraction: 1
            )
        }?.cgImage
    }

    fileprivate static func rasterizedVector(
        _ source: CursorVectorSource,
        width: Int,
        height: Int
    ) -> CGImage? {
        let targetWidth = CGFloat(width)
        let targetHeight = CGFloat(height)
        let kx = targetWidth * source.bitmapArtworkRect.width
            / source.pdfArtworkRect.width
        let ky = targetHeight * source.bitmapArtworkRect.height
            / source.pdfArtworkRect.height
        // Artwork boxes are measured in bitmap rows (top-down), while this
        // AppKit context draws bottom-up. Align the top edges in top-down
        // space and convert once; mixing the two shifted the hand cursors'
        // fingertip hotspot by 2–3% of their height at large sizes.
        let topDownMinY = source.bitmapArtworkRect.minY * targetHeight
            - source.pdfArtworkRect.minY * ky
        let drawRect = CGRect(
            x: source.bitmapArtworkRect.minX * targetWidth
                - source.pdfArtworkRect.minX * kx,
            y: targetHeight - topDownMinY - ky,
            width: kx,
            height: ky
        )
        let artWidth = max(Int(ceil(drawRect.width)), 1)
        let artHeight = max(Int(ceil(drawRect.height)), 1)
        guard let artwork = Self.renderBitmap(
            width: artWidth,
            height: artHeight,
            { _ in
                source.pageImage.draw(
                    in: NSRect(
                        x: 0,
                        y: 0,
                        width: drawRect.width,
                        height: drawRect.height
                    ),
                    from: NSRect(origin: .zero, size: source.pageImage.size),
                    operation: .copy,
                    fraction: 1
                )
            }
        )?.cgImage else { return nil }
        let pxPerPoint = kx / max(source.pageMaxPoint, 1)
        return Self.renderBitmap(width: width, height: height) { cg in
            cg.setShadow(
                offset: CGSize(
                    width: source.shadowOffsetPoint.width * pxPerPoint,
                    height: -source.shadowOffsetPoint.height * pxPerPoint
                ),
                blur: source.shadowBlurPoint * pxPerPoint * 2,
                color: source.shadowColor.cgColor
            )
            cg.draw(artwork, in: drawRect)
        }?.cgImage
    }

    fileprivate static func renderBitmap(
        width: Int,
        height: Int,
        _ draw: (CGContext) -> Void
    ) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(width, 1),
            pixelsHigh: max(height, 1),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            NSGraphicsContext.restoreGraphicsState()
            return nil
        }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        draw(context.cgContext)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

struct CursorRenderSource: @unchecked Sendable {
    let image: CIImage
    let metrics: CursorAssetMetrics
}

/// The rendering catalogue also includes retired shapes for saved projects.
enum CursorAssetLibrary {
    static let defaultClickColor = HexColor(rgb24: 0xED_A6_47)

    /// One choice per theme. Recorded roles are resolved at frame time.
    static var availableAssets: [ResolvedCursorAsset] {
        cachedAllAssets.filter { $0.id != .roundedArrowWhite && isSelectableTheme($0.id) }
    }

    static func isSelectableTheme(_ id: CursorAssetID) -> Bool {
        id == .automatic || id.isRoundedArrow || CursorIllustrations.allCases.contains { $0.id == id }
    }

    /// Measure opaque ink once, ignoring transparent padding and the
    /// system shadow. Keep the original image and hotspot for composition.
    private static func visibleBounds(of image: NSImage) -> CGRect? {
        let pixels = 192
        let rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let rep = ResolvedCursorAsset.renderBitmap(width: pixels, height: pixels, { _ in
            image.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
        }), let box = alphaBoundingBox(of: rep, minimumAlpha: 128) else { return nil }
        return box.applying(CGAffineTransform(scaleX: 1 / rect.width, y: 1 / rect.height))
    }

    static let previewBounds: [CursorAssetID: CGRect] = {
        var bounds: [CursorAssetID: CGRect] = [:]
        for asset in cachedAllAssets where asset.id.isIllustrated || asset.id == .automatic {
            bounds[asset.id] = asset.image.flatMap(visibleBounds)
        }
        return bounds
    }()

    static var renderAssets: [ResolvedCursorAsset] {
        cachedAllAssets
    }

    static var renderSourcesByAssetID: [CursorAssetID: CursorRenderSource] {
        cachedRenderSourcesByAssetID
    }

    static var metricsByAssetID: [CursorAssetID: CursorAssetMetrics] {
        cachedMetricsByAssetID
    }

    /// Resolve the globally visible macOS cursor into the stable IDs persisted
    /// with pointer events. `currentSystem` can represent another app's cursor;
    /// compare both the shared cursor object and its immutable image/hotspot.
    @MainActor
    static func recordedSystemAssetID(for cursor: NSCursor?) -> CursorAssetID? {
        guard let cursor,
              cursor.image.size.width > 1,
              cursor.image.size.height > 1 else { return nil }
        for candidate in cachedSystemCursorCandidates {
            if cursor === candidate.cursor || cursor == candidate.cursor {
                return candidate.id
            }
        }
        let hotSpot = cursor.hotSpot
        let size = cursor.image.size
        var cursorData: Data?
        for candidate in cachedSystemCursorCandidates where candidate.hotSpot == hotSpot && candidate.size == size {
            guard let candidateData = candidate.tiffData else { continue }
            if cursorData == nil {
                cursorData = cursor.image.tiffRepresentation
                if cursorData == nil { return nil }
            }
            if candidateData == cursorData {
                return candidate.id
            }
        }
        return nil
    }

    static func resolvedAsset(for id: CursorAssetID) -> ResolvedCursorAsset? {
        let assets = cachedAllAssets
        return assets.first(where: { $0.id == id })
            ?? assets.first(where: { $0.id == .systemArrow })
    }

    /// Playback can evaluate cursor overlays at 120 Hz. Resolve the immutable
    /// system images once instead of querying NSCursor on every frame.
    private static let cachedAllAssets: [ResolvedCursorAsset] = {
        [
            systemAsset(
                id: .automatic,
                displayName: "系统",
                cursor: .arrow,
                fallbackSymbol: "cursorarrow.motionlines",
                clickColor: defaultClickColor
            ),
            systemAsset(
                id: .systemArrow,
                displayName: "系统箭头",
                cursor: .arrow,
                fallbackSymbol: "cursorarrow",
                clickColor: defaultClickColor
            ),
            systemAsset(
                id: .systemPointingHand,
                displayName: "指向手势",
                cursor: .pointingHand,
                fallbackSymbol: "hand.point.up.left.fill",
                clickColor: defaultClickColor,
                vectorDirectory: "pointinghand"
            ),
            systemAsset(
                id: .systemCrosshair,
                displayName: "十字准星",
                cursor: .crosshair,
                fallbackSymbol: "scope",
                clickColor: defaultClickColor,
                vectorDirectory: "cross"
            ),
            systemAsset(
                id: .systemIBeam,
                displayName: "I 型光标",
                cursor: .iBeam,
                fallbackSymbol: "text.cursor",
                clickColor: defaultClickColor
            ),
            systemAsset(
                id: .systemOpenHand,
                displayName: "张开手",
                cursor: .openHand,
                fallbackSymbol: "hand.raised.fill",
                clickColor: defaultClickColor,
                vectorDirectory: "openhand"
            ),
            systemAsset(
                id: .systemClosedHand,
                displayName: "握拳手",
                cursor: .closedHand,
                fallbackSymbol: "hand.raised.fist",
                clickColor: defaultClickColor,
                vectorDirectory: "closedhand"
            ),
            systemAsset(
                id: .systemNotAllowed,
                displayName: "禁止",
                cursor: .operationNotAllowed,
                fallbackSymbol: "nosign",
                clickColor: HexColor(rgb24: 0xFF_64_64)
            ),
            roundedArrowAsset(white: false),
            roundedArrowAsset(white: true),
            touchDotAsset(),
            ResolvedCursorAsset(
                id: .hidden,
                displayName: "始终隐藏",
                image: nil,
                metrics: CursorAssetMetrics(
                    hotspot: CursorAssetPoint(x: 0.5, y: 0.5),
                    intrinsicSize: CursorAssetSize(width: 1, height: 1),
                    clickColor: defaultClickColor
                ),
                vectorSource: nil
            ),
        ] + CursorIllustrations.allCases.map { $0.asset() } + CursorIllustrations.contextualAssets()
    }()

    private static let cachedMetricsByAssetID: [CursorAssetID: CursorAssetMetrics] =
        Dictionary(
            uniqueKeysWithValues: cachedAllAssets
                .filter { !$0.isHidden && $0.id != .automatic }
                .map { ($0.id, $0.metrics) }
        )

    private static let cachedRenderSourcesByAssetID: [CursorAssetID: CursorRenderSource] =
        Dictionary(
            uniqueKeysWithValues: cachedAllAssets.compactMap { asset in
                asset.renderSource().map { (asset.id, $0) }
            }
        )

    @MainActor
    private static let cachedSystemCursorCandidates: [(
        id: CursorAssetID,
        cursor: NSCursor,
        hotSpot: NSPoint,
        size: NSSize,
        tiffData: Data?
    )] = {
        let pairs: [(CursorAssetID, NSCursor)] = [
            (.systemArrow, .arrow),
            (.systemPointingHand, .pointingHand),
            (.systemCrosshair, .crosshair),
            (.systemIBeam, .iBeam),
            (.systemOpenHand, .openHand),
            (.systemClosedHand, .closedHand),
            (.systemNotAllowed, .operationNotAllowed),
        ]
        return pairs.map { id, cursor in
            (id, cursor, cursor.hotSpot, cursor.image.size, cursor.image.tiffRepresentation)
        }
    }()

    private static func roundedArrowAsset(white: Bool) -> ResolvedCursorAsset {
        // Same quadratic outline as the motion study, in top-left coordinates.
        // Padding accommodates the white rim and soft shadow at every scale.
        let size: CGFloat = 112
        let tip = CGPoint(x: 24, y: 16)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: rect.minX, y: rect.maxY)
            context.scaleBy(x: rect.width / size, y: -rect.height / size)
            context.translateBy(x: tip.x, y: tip.y)
            context.rotate(by: -34 * .pi / 180)
            let path = RoundedPointerOutline.path()
            context.saveGState()
            let scale = hypot(context.ctm.a, context.ctm.b)
            context.setShadow(offset: CGSize(width: 0, height: -5 * scale), blur: 12 * scale,
                              color: NSColor.black.withAlphaComponent(0.27).cgColor)
            context.setLineWidth(2 * RoundedPointerOutline.rimWidth)
            context.setLineJoin(.round)
            let navy = RoundedPointerOutline.navy
            let rim = white ? navy : CGColor(gray: 1, alpha: 1)
            context.setFillColor(rim)
            context.setStrokeColor(rim)
            context.addPath(path)
            context.drawPath(using: .fillStroke)
            context.restoreGState()
            context.setFillColor(white ? CGColor(gray: 1, alpha: 1) : navy)
            context.addPath(path)
            context.fillPath()
            return true
        }
        return ResolvedCursorAsset(
            id: white ? .roundedArrowWhite : .roundedArrow,
            displayName: white ? "圆润箭头 · 白" : "圆润箭头", image: image,
            metrics: CursorAssetMetrics(
                hotspot: CursorAssetPoint(x: tip.x / size, y: tip.y / size),
                intrinsicSize: CursorAssetSize(width: size, height: size),
                clickColor: HexColor(rgb24: 0x15_60_CF), scaleReferenceHeight: 94
            ), vectorSource: nil
        )
    }

    private static func touchDotAsset() -> ResolvedCursorAsset {
        // Apple describes the default iPadOS pointer as a 19pt circle whose
        // material adapts for contrast. A recorded video cannot ask iPadOS to
        // redraw that live material, so this vector-like two-tone treatment
        // preserves the same visual weight over both light and dark footage:
        // translucent neutral fill, bright rim and a soft dark separation.
        let size: CGFloat = 24
        let image = NSImage(
            size: NSSize(width: size, height: size),
            flipped: false
        ) { rect in
            let dotRect = rect.insetBy(dx: 2.5, dy: 2.5)
            let path = NSBezierPath(ovalIn: dotRect)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.38)
            shadow.shadowBlurRadius = 2.4
            shadow.shadowOffset = NSSize(width: 0, height: -0.7)
            shadow.set()
            NSColor(calibratedWhite: 0.72, alpha: 0.88).setFill()
            path.fill()
            NSGraphicsContext.current?.saveGraphicsState()
            NSShadow().set()
            NSColor.white.withAlphaComponent(0.72).setStroke()
            path.lineWidth = 1.05
            path.stroke()
            NSGraphicsContext.current?.restoreGraphicsState()
            return true
        }
        image.isTemplate = false
        return ResolvedCursorAsset(
            id: .touchDot,
            displayName: "触控圆点",
            image: image,
            metrics: CursorAssetMetrics(
                hotspot: CursorAssetPoint(x: 0.5, y: 0.5),
                intrinsicSize: CursorAssetSize(width: size, height: size),
                clickColor: defaultClickColor
            ),
            vectorSource: nil
        )
    }

    private static func systemAsset(
        id: CursorAssetID,
        displayName: String,
        cursor: NSCursor,
        fallbackSymbol: String,
        clickColor: HexColor,
        vectorDirectory: String? = nil
    ) -> ResolvedCursorAsset {
        let cursorImage = cursor.image
        let image = cursorImage.tiffRepresentation == nil
            ? NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: displayName)
            : cursorImage
        let width = max(Double(image?.size.width ?? cursorImage.size.width), 1)
        let height = max(Double(image?.size.height ?? cursorImage.size.height), 1)
        // Match the visible height of the corresponding illustrated role.
        // A fist is naturally shorter than the same hand with fingers open.
        let share: Double = switch id {
        case .systemClosedHand: 0.72
        case .systemNotAllowed: 0.85
        default: 0.92
        }
        let vector = image.flatMap { vectorSource(directory: vectorDirectory, bitmap: $0) }
        // The PDF artwork has different insets than AppKit's low-resolution
        // hand. Measure the same representation used in the composed frame.
        let sample = vector.flatMap { ResolvedCursorAsset.rasterizedVector($0, width: 256, height: 256) }
        let measured = sample.map { NSImage(cgImage: $0, size: .zero) } ?? image
        let ink = measured.flatMap(visibleBounds).map { Double($0.height) } ?? share
        let reference = height * max(0.25, ink) / share
        return ResolvedCursorAsset(
            id: id,
            displayName: displayName,
            image: image,
            metrics: CursorAssetMetrics(
                hotspot: CursorAssetPoint(
                    x: min(max(Double(cursor.hotSpot.x) / width, 0), 1),
                    y: min(max(Double(cursor.hotSpot.y) / height, 0), 1)
                ),
                intrinsicSize: CursorAssetSize(width: width, height: height),
                clickColor: clickColor,
                scaleReferenceHeight: reference
            ),
            vectorSource: vector
        )
    }

    /// HIServices 框架内随系统发布的光标矢量资源根目录（含各光标子目录的
    /// cursor.pdf + info.plist：热点与阴影规格）。存在性在进程内做一次探测。
    private static let systemCursorVectorBase: URL? = {
        let path = "/System/Library/Frameworks/ApplicationServices.framework"
            + "/Versions/A/Frameworks/HIServices.framework/Versions/A"
            + "/Resources/cursors"
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }()

    /// Load and measure the vector artwork for a system bitmap-only style.
    /// Measurements (artwork alpha boxes, best bitmap representation) are the
    /// mapping used by `rasterizedPixelImage` to keep proportions and the
    /// hotspot grid identical to the system bitmap at every size.
    private static func vectorSource(
        directory: String?,
        bitmap: NSImage) -> CursorVectorSource? {
        guard let directory,
              let base = systemCursorVectorBase,
              let pdfImage = NSImage(
                contentsOf: base
                    .appendingPathComponent(directory)
                    .appendingPathComponent("cursor.pdf")
              ),
              let bestBitmap = bestBitmapRepresentation(of: bitmap),
              let bitmapBox = alphaBoundingBox(of: bestBitmap),
              let shadowSpec = shadowSpec(
                at: base.appendingPathComponent(directory)
              )
        else { return nil }
        let referencePx = CGFloat(max(bestBitmap.pixelsWide, bestBitmap.pixelsHigh))
        guard referencePx > 0 else { return nil }
        let pageWidth = max(Double(pdfImage.size.width), 1)
        let pageHeight = max(Double(pdfImage.size.height), 1)
        let referenceSize = Int(referencePx.rounded())
        guard let pageRep = ResolvedCursorAsset.renderBitmap(
            width: referenceSize,
            height: referenceSize,
            { _ in
                pdfImage.draw(
                    in: NSRect(
                        x: 0,
                        y: 0,
                        width: referencePx,
                        height: referencePx
                    ),
                    from: NSRect(origin: .zero, size: pdfImage.size),
                    operation: .copy,
                    fraction: 1
                )
            }
        ), let pdfBox = alphaBoundingBox(of: pageRep) else { return nil }
        return CursorVectorSource(
            pageImage: pdfImage,
            pageWidthPoint: CGFloat(pageWidth),
            pageHeightPoint: CGFloat(pageHeight),
            pdfArtworkRect: CGRect(
                x: pdfBox.minX / referencePx,
                y: pdfBox.minY / referencePx,
                width: pdfBox.width / referencePx,
                height: pdfBox.height / referencePx
            ),
            bitmapArtworkRect: CGRect(
                x: bitmapBox.minX / referencePx,
                y: bitmapBox.minY / referencePx,
                width: bitmapBox.width / referencePx,
                height: bitmapBox.height / referencePx
            ),
            shadowColor: shadowSpec.color,
            shadowOffsetPoint: shadowSpec.offset,
            shadowBlurPoint: shadowSpec.blur,
            maxBitmapPixel: CGFloat(max(
                bestBitmap.pixelsWide,
                bestBitmap.pixelsHigh
            ))
        )
    }

    private struct ShadowSpec {
        let color: NSColor
        let offset: CGSize
        let blur: CGFloat
    }

    private static func shadowSpec(at directory: URL) -> ShadowSpec? {
        guard let data = try? Data(
            contentsOf: directory.appendingPathComponent("info.plist")
        ),
        let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
        let channels = plist["shadowcolor"] as? [Double],
        channels.count == 4,
        let offsetX = plist["shadowoffsetx"] as? Double,
        let offsetY = plist["shadowoffsety"] as? Double,
        let blur = plist["blur"] as? Double
        else { return nil }
        return ShadowSpec(
            color: NSColor(
                red: channels[0],
                green: channels[1],
                blue: channels[2],
                alpha: channels[3]
            ),
            offset: CGSize(width: offsetX, height: offsetY),
            blur: CGFloat(blur)
        )
    }

    private static func bestBitmapRepresentation(
        of image: NSImage
    ) -> NSBitmapImageRep? {
        var best: NSBitmapImageRep?
        var bestPixels = 0
        for rep in image.representations {
            guard let bitmap = rep as? NSBitmapImageRep else { continue }
            let pixels = max(bitmap.pixelsWide, bitmap.pixelsHigh)
            if pixels > bestPixels {
                best = bitmap
                bestPixels = pixels
            }
        }
        return best
    }

    /// Low thresholds align vector artwork with the bitmap including its
    /// shadow. Higher thresholds measure the visible shape for sizing.
    private static func alphaBoundingBox(
        of rep: NSBitmapImageRep,
        minimumAlpha: UInt8 = 8
    ) -> CGRect? {
        guard let data = rep.bitmapData, rep.pixelsWide > 0, rep.pixelsHigh > 0
        else { return nil }
        var minX = rep.pixelsWide
        var minY = rep.pixelsHigh
        var maxX = -1
        var maxY = -1
        for y in 0..<rep.pixelsHigh {
            var offset = y * rep.bytesPerRow
            for x in 0..<rep.pixelsWide {
                if data[offset + 3] > minimumAlpha {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
                offset += 4
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(
            x: Double(minX),
            y: Double(minY),
            width: Double(maxX - minX + 1),
            height: Double(maxY - minY + 1)
        )
    }
}

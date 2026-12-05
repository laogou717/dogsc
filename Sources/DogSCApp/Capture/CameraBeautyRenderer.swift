import CoreImage
import CoreGraphics
import ImageIO
import RecorderCore
import Vision

/// The same image operation is used by live preview, the editor and export.
/// Each playback/capture stream owns its tracking state; still images use frame-local detection.
enum CameraBeautyRenderer {
    struct FaceRegion: Equatable {
        var bounds: CGRect
        var protectedRegions: [CGRect] = []
        /// Normalized image-space jawline/cheek contour from Vision (`faceContour`).
        /// Empty when constructed synthetically in tests, which falls back to `bounds`.
        var contourPoints: [CGPoint] = []
        /// Normalized image-space polygons for eyes, brows and lips.
        var protectedPolygons: [[CGPoint]] = []
        /// Head tilt angle in radians (`VNFaceObservation.roll`), used to align
        /// the forehead arch and neck bridge when the speaker tilts their head.
        var roll: Double = 0
        var opacity: Double = 1

        /// Sub-pixel equivalence in the 320px mask raster space (~0.5 px) so
        /// stabilized exponential tails reuse the cached face mask instead of
        /// re-rasterizing CPU bitmaps every frame.
        func isMaskEquivalent(to other: FaceRegion, tolerance: Double = 0.0015) -> Bool {
            func close(_ a: Double, _ b: Double, _ tol: Double = tolerance) -> Bool {
                abs(a - b) <= tol
            }
            func closeRect(_ a: CGRect, _ b: CGRect) -> Bool {
                if a.isNull && b.isNull { return true }
                if a.isNull != b.isNull { return false }
                return close(a.origin.x, b.origin.x)
                    && close(a.origin.y, b.origin.y)
                    && close(a.size.width, b.size.width)
                    && close(a.size.height, b.size.height)
            }
            func closePoints(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
                guard a.count == b.count else { return false }
                for idx in a.indices {
                    if !close(a[idx].x, b[idx].x) || !close(a[idx].y, b[idx].y) { return false }
                }
                return true
            }
            guard closeRect(bounds, other.bounds),
                  close(roll, other.roll, 0.01),
                  close(opacity, other.opacity, 0.01),
                  protectedRegions.count == other.protectedRegions.count,
                  protectedPolygons.count == other.protectedPolygons.count,
                  closePoints(contourPoints, other.contourPoints) else {
                return false
            }
            for idx in protectedRegions.indices {
                if !closeRect(protectedRegions[idx], other.protectedRegions[idx]) { return false }
            }
            for idx in protectedPolygons.indices {
                if !closePoints(protectedPolygons[idx], other.protectedPolygons[idx]) { return false }
            }
            return true
        }
    }

    private final class FaceMasks: @unchecked Sendable {
        final class Entry {
            let image: CIImage?
            init(_ image: CIImage?) { self.image = image }
        }
        let cache = NSCache<CIImage, Entry>()
        let context = CIContext(options: [.cacheIntermediates: false])

        init() { cache.countLimit = 3 }

        func mask(for source: CIImage) -> CIImage? {
            if let entry = cache.object(forKey: source) { return entry.image }
            let extent = source.extent
            let regions = detectFaces(in: analysisImage(source), context: context)
            let mask = faceMask(extent: extent, regions: regions)
            cache.setObject(Entry(mask), forKey: source)
            return mask
        }
    }

    static func analysisImage(_ source: CIImage) -> CIImage {
        let extent = source.extent
        let size = analysisSize(for: extent)
        return source.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
    }

    static func detectFaces(in thumbnail: CIImage, context: CIContext) -> [FaceRegion] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(ciImage: thumbnail, orientation: .up, options: [.ciContext: context])
        do { try handler.perform([request]) } catch { return [] }
        return (request.results ?? []).map { face in
            let box = face.boundingBox
            func imagePoints(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                guard let points = region?.normalizedPoints, !points.isEmpty else { return [] }
                return points.map { point in
                    CGPoint(
                        x: box.minX + point.x * box.width,
                        y: box.minY + point.y * box.height
                    )
                }
            }
            let features = [face.landmarks?.leftEye, face.landmarks?.rightEye,
                            face.landmarks?.leftEyebrow, face.landmarks?.rightEyebrow,
                            face.landmarks?.outerLips]
            let protectedPolygons = features.map(imagePoints)
            let protectedRects: [CGRect] = protectedPolygons.map { points in
                guard !points.isEmpty else { return .null }
                let xs = points.map(\.x), ys = points.map(\.y)
                return CGRect(
                    x: xs.min() ?? 0,
                    y: ys.min() ?? 0,
                    width: (xs.max() ?? 0) - (xs.min() ?? 0),
                    height: (ys.max() ?? 0) - (ys.min() ?? 0)
                ).insetBy(dx: -box.width * 0.025, dy: -box.height * 0.018)
            }
            return FaceRegion(
                bounds: box,
                protectedRegions: protectedRects,
                contourPoints: imagePoints(face.landmarks?.faceContour),
                protectedPolygons: protectedPolygons,
                roll: face.roll?.doubleValue ?? 0
            )
        }
    }

    private static let masks = FaceMasks()

    /// Single-pass GPU kernel fusing:
    /// 1) Wide-gamut sRGB YCbCr skin + dark-feature protection (handles both
    ///    warm room lighting and cool Mac monitor glow without blotchy dropouts),
    /// 2) Edge-preserving frequency-separation skin smoothing (evens pores and
    ///    blemishes while keeping eyelashes, brows, glasses and hair crisp),
    /// 3) Highlight-safe radiant whitening with subtle de-yellowing clarity.
    static var hasGPUKernel: Bool { beautyKernel != nil }

    private static let beautyKernel: CIColorKernel? = {
        let source = """
        vec3 linearToSRGB(vec3 c) {
            vec3 x = max(c, vec3(0.00001));
            return pow(x, vec3(1.0 / 2.2));
        }
        vec3 srgbToLinear(vec3 c) {
            vec3 x = clamp(c, vec3(0.00001), vec3(1.0));
            return pow(x, vec3(2.2));
        }
        kernel vec4 dogscCameraBeauty(
            __sample src,
            __sample blur,
            __sample maskSample,
            float smoothing,
            float whitening
        ) {
            float regionMask = clamp(maskSample.r, 0.0, 1.0);
            if (regionMask <= 0.001) {
                return src;
            }
            vec3 pSrc = linearToSRGB(src.rgb);
            vec3 pBlur = linearToSRGB(blur.rgb);

            // Broad perceptual skin-chroma & dark-feature gate so warm room
            // lighting and cool monitor light both cover evenly while black
            // hair, pupils, eyebrows and dark collars stay protected.
            float cb = 0.5 - 0.168736 * pSrc.r - 0.331264 * pSrc.g + 0.5 * pSrc.b;
            float cr = 0.5 + 0.5 * pSrc.r - 0.418688 * pSrc.g - 0.081312 * pSrc.b;
            float luma = 0.299 * pSrc.r + 0.587 * pSrc.g + 0.114 * pSrc.b;
            float cbMask = smoothstep(0.22, 0.30, cb) * (1.0 - smoothstep(0.54, 0.62, cb));
            float crMask = smoothstep(0.47, 0.525, cr) * (1.0 - smoothstep(0.78, 0.87, cr));
            float darkProtect = smoothstep(0.055, 0.19, luma);
            float skinMask = clamp(regionMask * cbMask * crMask * darkProtect, 0.0, 1.0);
            if (skinMask <= 0.001) {
                return src;
            }

            vec3 pOut = pSrc;
            if (smoothing > 0.0) {
                float delta = length(pSrc - pBlur);
                // Preserve high-contrast facial detail (lashes, brows, glasses,
                // lip boundaries) while evening out low-amplitude skin texture.
                float edge = smoothstep(0.055, 0.165, delta);
                float blend = clamp(smoothing * 0.88, 0.0, 0.88) * (1.0 - edge * 0.92);
                pOut = mix(pSrc, pBlur, blend);
            }
            if (whitening > 0.0) {
                float lumaOut = 0.299 * pOut.r + 0.587 * pOut.g + 0.114 * pOut.b;
                float shadowGuard = smoothstep(0.05, 0.28, lumaOut);
                float lift = whitening * 0.175 * shadowGuard;
                // Highlight-safe lift + subtle cool-rosy clarity (reduces dull
                // yellow webcam cast without clipping forehead/nose highlights).
                vec3 gain = vec3(1.03, 1.005, 1.055);
                pOut = pOut + lift * (vec3(1.0) - pOut) * gain;
            }

            vec3 finalSRGB = mix(pSrc, clamp(pOut, 0.0, 1.0), skinMask);
            return vec4(srgbToLinear(finalSRGB), src.a);
        }
        """
        return CIColorKernel(source: source)
    }()

    static func apply(to source: CIImage, settings: CameraBeautySettings, tracking: CameraBeautyFrame? = nil) -> CIImage {
        if let tracking {
            guard settings.isEnabled, valid(source.extent),
                  let mask = tracking.tracker.faceMask(for: source, frame: tracking) else { return source }
            return apply(to: source, settings: settings, faceMask: mask)
        }
        guard settings.isEnabled, valid(source.extent), let mask = masks.mask(for: source) else { return source }
        return apply(to: source, settings: settings, faceMask: mask)
    }

    /// Explicit regions also let regression tests exercise skin/feature masking
    /// independently of the OS face model's recognition of a test picture.
    static func apply(to source: CIImage, settings: CameraBeautySettings, regions: [FaceRegion]) -> CIImage {
        guard settings.isEnabled, valid(source.extent),
              let mask = faceMask(extent: source.extent, regions: regions) else { return source }
        return apply(to: source, settings: settings, faceMask: mask)
    }

    private static func apply(to source: CIImage, settings: CameraBeautySettings, faceMask: CIImage) -> CIImage {
        let extent = source.extent
        let minEdge = min(extent.width, extent.height)
        let blurred: CIImage
        if settings.smoothing > 0 {
            let blurRadius = max(1.8, minEdge * 0.0085 * (0.45 + 0.55 * settings.smoothing))
            blurred = source
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
                .cropped(to: extent)
        } else {
            blurred = source
        }
        if let kernel = beautyKernel,
           let rendered = kernel.apply(
               extent: extent,
               arguments: [
                   source,
                   blurred,
                   faceMask.clampedToExtent().cropped(to: extent),
                   NSNumber(value: settings.smoothing),
                   NSNumber(value: settings.whitening),
               ]
           ) {
            return rendered.cropped(to: extent)
        }
        // Fallback path if CIColorKernel is unavailable.
        let mask = faceMask.cropped(to: extent)
        var adjusted = settings.smoothing > 0
            ? source.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: blurred,
                kCIInputTimeKey: settings.smoothing * 0.75,
            ])
            : source
        if settings.whitening > 0 {
            let w = settings.whitening
            adjusted = adjusted.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0),
                "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.075 * w),
                "inputPoint2": CIVector(x: 0.5, y: 0.5 + 0.10 * w),
                "inputPoint3": CIVector(x: 0.75, y: 0.75 + 0.055 * w),
                "inputPoint4": CIVector(x: 1, y: 1),
            ])
        }
        return adjusted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: source,
            kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }

    private static func valid(_ extent: CGRect) -> Bool {
        !extent.isNull && !extent.isInfinite && extent.width > 1 && extent.height > 1
    }

    private static func analysisSize(for extent: CGRect) -> CGSize {
        let scale = min(1, 320 / max(extent.width, extent.height))
        return CGSize(width: max(2, (extent.width * scale).rounded()),
                      height: max(2, (extent.height * scale).rounded()))
    }

    static func faceMask(extent: CGRect, regions: [FaceRegion]) -> CIImage? {
        guard !regions.isEmpty else { return nil }
        let size = analysisSize(for: extent)
        let colorSpace = CGColorSpace(name: CGColorSpace.linearGray) ?? CGColorSpaceCreateDeviceGray()
        guard let baseContext = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        baseContext.setFillColor(gray: 0, alpha: 1)
        baseContext.fill(CGRect(origin: .zero, size: size))

        func pixelPoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * size.width, y: point.y * size.height)
        }
        func pixelRect(_ rect: CGRect) -> CGRect {
            CGRect(
                x: rect.minX * size.width,
                y: rect.minY * size.height,
                width: rect.width * size.width,
                height: rect.height * size.height
            )
        }

        var hasContour = false
        var maxFaceDimension: CGFloat = 0
        for region in regions {
            let opacity = min(max(region.opacity, 0), 1)
            let faceRect = pixelRect(region.bounds)
            maxFaceDimension = max(maxFaceDimension, max(faceRect.width, faceRect.height))
            if region.contourPoints.count >= 5 {
                hasContour = true
                let contour = region.contourPoints.map(pixelPoint)
                let center = CGPoint(x: faceRect.midX, y: faceRect.midY)
                // Head-up unit vector rotated by face roll so forehead & neck
                // stay aligned when the speaker tilts their head.
                let sinR = CGFloat(sin(region.roll))
                let cosR = CGFloat(cos(region.roll))
                let up = CGPoint(x: -sinR, y: cosR)
                let right = CGPoint(x: cosR, y: sinR)

                // Soft neck bridge descending below the chin so neck and face
                // brighten/smooth together without a floating-oval cutoff.
                if let chin = contour.min(by: { $0.y < $1.y }) {
                    let neckWidth = faceRect.width * 0.56
                    let neckHeight = faceRect.height * 0.52
                    let neckCenter = CGPoint(
                        x: chin.x - up.x * (neckHeight * 0.42),
                        y: chin.y - up.y * (neckHeight * 0.42)
                    )
                    baseContext.saveGState()
                    baseContext.translateBy(x: neckCenter.x, y: neckCenter.y)
                    baseContext.rotate(by: CGFloat(region.roll))
                    baseContext.setFillColor(gray: opacity * 0.72, alpha: 1)
                    baseContext.fillEllipse(in: CGRect(
                        x: -neckWidth / 2,
                        y: -neckHeight / 2,
                        width: neckWidth,
                        height: neckHeight
                    ))
                    baseContext.restoreGState()
                }

                // Expand jawline/cheek contour slightly outward and arch smoothly
                // over the forehead above the eyebrows (Vision's boundingBox stops
                // at the eyebrows).
                let expandedContour = contour.map { pt -> CGPoint in
                    CGPoint(
                        x: center.x + (pt.x - center.x) * 1.04,
                        y: center.y + (pt.y - center.y) * 1.03
                    )
                }
                let firstTemple = expandedContour[0]
                let lastTemple = expandedContour[expandedContour.count - 1]
                let foreheadSpan = faceRect.height * 0.42
                let crownCenter = CGPoint(
                    x: (firstTemple.x + lastTemple.x) * 0.5 + up.x * foreheadSpan,
                    y: (firstTemple.y + lastTemple.y) * 0.5 + up.y * foreheadSpan
                )
                let halfArchWidth = hypot(lastTemple.x - firstTemple.x, lastTemple.y - firstTemple.y) * 0.38
                let templeSign: CGFloat = (lastTemple.x - firstTemple.x) * right.x + (lastTemple.y - firstTemple.y) * right.y >= 0 ? 1 : -1
                let archNearLast = CGPoint(
                    x: crownCenter.x + right.x * halfArchWidth * templeSign,
                    y: crownCenter.y + right.y * halfArchWidth * templeSign - up.y * foreheadSpan * 0.14
                )
                let archNearFirst = CGPoint(
                    x: crownCenter.x - right.x * halfArchWidth * templeSign,
                    y: crownCenter.y - right.y * halfArchWidth * templeSign - up.y * foreheadSpan * 0.14
                )

                baseContext.setFillColor(gray: opacity, alpha: 1)
                baseContext.beginPath()
                baseContext.move(to: expandedContour[0])
                for pt in expandedContour.dropFirst() {
                    baseContext.addLine(to: pt)
                }
                baseContext.addCurve(to: crownCenter, control1: archNearLast, control2: archNearLast)
                baseContext.addCurve(to: firstTemple, control1: archNearFirst, control2: archNearFirst)
                baseContext.closePath()
                baseContext.fillPath()
            } else {
                baseContext.setFillColor(gray: opacity, alpha: 1)
                baseContext.fillEllipse(in: faceRect.insetBy(dx: faceRect.width * 0.04, dy: 0))
            }
        }
        guard let baseImage = baseContext.makeImage() else { return nil }

        // Wide feathering on real face+forehead+neck contours eliminates any
        // visible oval edge; tighter feather on synthetic fallback bounds keeps
        // small-image geometry crisp.
        let baseBlurRadius: CGFloat = hasContour
            ? max(3.5, maxFaceDimension * 0.075)
            : max(size.width, size.height) * 0.006
        var combined = CIImage(cgImage: baseImage)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: baseBlurRadius])
            .cropped(to: CGRect(origin: .zero, size: size))

        // Render protected facial features (eyes, eyebrows, lips) with a much
        // tighter feather than the outer face boundary so eyes & lips stay sharp
        // without creating dark halos on surrounding cheek skin.
        let hasProtected = regions.contains { region in
            region.protectedPolygons.contains(where: { $0.count >= 3 })
                || region.protectedRegions.contains(where: { !$0.isNull })
        }
        if hasProtected,
           let protectContext = CGContext(
               data: nil,
               width: Int(size.width),
               height: Int(size.height),
               bitsPerComponent: 8,
               bytesPerRow: 0,
               space: colorSpace,
               bitmapInfo: CGImageAlphaInfo.none.rawValue
           ) {
            protectContext.setFillColor(gray: 1, alpha: 1)
            protectContext.fill(CGRect(origin: .zero, size: size))
            protectContext.setFillColor(gray: 0, alpha: 1)
            for region in regions {
                let polygons = region.protectedPolygons.filter { $0.count >= 3 }
                if !polygons.isEmpty {
                    let linePadding = max(1.5, pixelRect(region.bounds).width * 0.028)
                    protectContext.setStrokeColor(gray: 0, alpha: 1)
                    protectContext.setLineWidth(linePadding)
                    protectContext.setLineJoin(.round)
                    for polygon in polygons {
                        let pts = polygon.map(pixelPoint)
                        protectContext.beginPath()
                        protectContext.move(to: pts[0])
                        for pt in pts.dropFirst() { protectContext.addLine(to: pt) }
                        protectContext.closePath()
                        protectContext.drawPath(using: .fillStroke)
                    }
                } else {
                    for feature in region.protectedRegions where !feature.isNull {
                        protectContext.fillEllipse(in: pixelRect(feature))
                    }
                }
            }
            if let protectCG = protectContext.makeImage() {
                let protectBlur = hasContour
                    ? max(1.2, maxFaceDimension * 0.018)
                    : max(size.width, size.height) * 0.006
                let protectMask = CIImage(cgImage: protectCG)
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: protectBlur])
                    .cropped(to: CGRect(origin: .zero, size: size))
                combined = combined.applyingFilter("CIMultiplyCompositing", parameters: [
                    kCIInputBackgroundImageKey: protectMask,
                ]).cropped(to: CGRect(origin: .zero, size: size))
            }
        }

        return combined
            .transformed(by: CGAffineTransform(scaleX: extent.width / size.width, y: extent.height / size.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }
}

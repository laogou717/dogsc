import CoreGraphics
import CoreImage
import Foundation
import SwiftUI

/// One outline for the rendered mask and the editor’s selection and hit target.
struct ContinuousCornerShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let limit = min(rect.width, rect.height) / 2
        if radius >= limit && abs(rect.width - rect.height) < 0.5 {
            return Path(ellipseIn: rect)
        }
        return RoundedRectangle(cornerRadius: min(radius, limit), style: .continuous).path(in: rect)
    }
}

/// GPU analytic continuous-corner (squircle) coverage mask shared by preview and export.
///
/// Evaluated directly inside Core Image's Metal fusion pass with zero CPU path
/// rasterization, zero IOSurface allocations, and zero cache thrashing during
/// animated zoom, opening, camera, or overlay transitions.
enum ContinuousCornerMask {
    private static let kernel: CIColorKernel? = {
        let source = """
        kernel vec4 continuousCornerMask(vec4 rect, float radius) {
            vec2 center = rect.xy + rect.zw * 0.5;
            vec2 halfSize = rect.zw * 0.5;
            vec2 p = abs(destCoord() - center);
            float minHalf = min(halfSize.x, halfSize.y);
            float r = clamp(radius, 0.0, minHalf);
            float d;
            if (r <= 0.001) {
                vec2 q = p - halfSize;
                d = max(q.x, q.y);
            } else if (r >= minHalf - 0.25 && abs(halfSize.x - halfSize.y) < 0.25) {
                d = length(p) - minHalf;
            } else {
                float capsuleBlend = clamp((r / max(minHalf, 1.0) - 0.85) / 0.15, 0.0, 1.0);
                float e = mix(min(r * 1.5, minHalf), r, capsuleBlend);
                vec2 inner = halfSize - vec2(e);
                vec2 q = max(p - inner, vec2(0.0));
                if (q.x > 0.0 && q.y > 0.0) {
                    float u = max(q.x / e, 1e-6);
                    float v = max(q.y / e, 1e-6);
                    // Superellipse n = 3.2 with e = 1.5 * r matches Apple's continuous
                    // corner shoulder and 45-degree diagonal inset with C1 seam continuity.
                    float f = pow(u, 3.2) + pow(v, 3.2) - 1.0;
                    float g = (3.2 / e) * sqrt(max(pow(u, 4.4) + pow(v, 4.4), 1e-10));
                    float dSquircle = f / g;
                    float dCircle = length(q) - e;
                    d = mix(dSquircle, dCircle, capsuleBlend);
                } else {
                    vec2 edge = p - halfSize;
                    d = max(edge.x, edge.y);
                }
            }
            float alpha = clamp(0.5 - d, 0.0, 1.0);
            return vec4(alpha, alpha, alpha, alpha);
        }
        """
        return CIColorKernel(source: source)
    }()

    nonisolated static func resetCache() {}

    nonisolated static func mask(
        rect: CGRect,
        radius: CGFloat
    ) -> CIImage {
        guard rect.width > 0, rect.height > 0 else {
            return CIImage(color: .clear).cropped(to: rect)
        }
        guard radius > 0 else {
            return CIImage(color: .white).cropped(to: rect)
        }
        let clampedRadius = min(radius, min(rect.width, rect.height) / 2)
        if let kernel {
            let extent = rect.insetBy(dx: -1, dy: -1).integral
            if let output = kernel.apply(
                extent: extent,
                arguments: [CIVector(cgRect: rect), Float(clampedRadius)]
            ) {
                return output
            }
        }
        return fallbackMask(rect: rect, radius: clampedRadius)
    }

    private nonisolated static func fallbackMask(
        rect: CGRect,
        radius: CGFloat
    ) -> CIImage {
        CIFilter(
            name: "CIRoundedRectangleGenerator",
            parameters: [
                "inputExtent": CIVector(cgRect: rect),
                "inputRadius": radius,
            ]
        )?.outputImage ?? CIImage(color: .white).cropped(to: rect)
    }
}

import CoreImage
import RecorderCore

/// Work on the isolated screen and its attached pointer, never the wallpaper.
/// Only the CRT changes the silhouette of the complete decorated screen.
enum ScreenOpticsRenderer {
    private static let shutter = CIKernel(source: """
        kernel vec4 screenShutter(sampler screen, vec2 halfSize, vec2 c, vec2 h, vec2 v,
                                  vec2 xx, vec2 yy, vec2 xy, float cap) {
            vec2 pos = destCoord();
            vec2 uv = (pos / halfSize - 1.0) * vec2(1.0,-1.0);
            vec2 flow = c + uv.x * h + uv.y * v + uv.x * uv.x * xx
                        + uv.y * uv.y * yy + uv.x * uv.y * xy;
            vec2 d = flow * vec2(1.0,-1.0) * (0.25 * cap / sqrt(cap*cap + dot(flow,flow)));
            vec4 sum = sample(screen, samplerTransform(screen, pos)) * 1.5;
            for (int i = 1; i <= 4; i++) {
                vec2 offset = float(i) * d;
                sum += (sample(screen, samplerTransform(screen, pos - offset))
                      + sample(screen, samplerTransform(screen, pos + offset))) * (1.5 - 0.2 * float(i));
            }
            return sum / 9.5;
        }
        """)

    static func motion(_ image: CIImage, exposure: ScreenExposure, extent: CGRect) -> CIImage {
        let cap = max(2, min(14, extent.height / 160))
        func vec(_ value: SIMD2<Double>) -> CIVector { CIVector(x: value.x, y: value.y) }
        return shutter?.apply(extent: image.extent.intersection(extent), roiCallback: { _, rect in
            rect.insetBy(dx: -cap - 1, dy: -cap - 1)
        }, arguments: [image, CIVector(x: extent.width / 2, y: extent.height / 2),
                       vec(exposure.center), vec(exposure.horizontal), vec(exposure.vertical),
                       vec(exposure.xx), vec(exposure.yy), vec(exposure.xy), Float(cap)]) ?? image
    }

    // Each look compiles separately so the inexpensive color passes do not pay
    // for spatial resampling. All coordinates and temporal phases are derived
    // from the output frame, including on a seek or out-of-order export.
    private static func kernel(_ body: String, coordinates: String = "destCoord()") -> CIKernel? {
        CIKernel(source: """
            vec3 readColor(sampler src, vec2 p, vec3 base) {
                vec4 val = sample(src, samplerTransform(src, p));
                return mix(base, val.rgb / max(val.a, 0.0001), smoothstep(0.35, 0.98, val.a));
            }
            float noiseAt(vec2 p) {
                vec3 q = fract(vec3(p.xyx) * vec3(0.1031,0.1030,0.0973));
                q += dot(q, q.yzx + 33.33);
                return fract((q.x + q.y) * q.z);
            }
            kernel vec4 screenLook(sampler src, vec2 size, vec2 focus, float power, float time,
                                   float magnification, vec2 origin, vec2 axisX, float scanlines) {
                vec2 pos = \(coordinates);
                vec4 orig = sample(src, samplerTransform(src, pos));
                vec3 base = orig.rgb / max(orig.a, 0.0001);
                vec3 rgb = base;
                float unit = min(size.x, size.y);
                vec2 axisY = vec2(-axisX.y,axisX.x);
                vec2 uv = pos / size;
                vec2 p = uv * 2.0 - 1.0;
                float a = power * smoothstep(0.35, 0.98, orig.a);
                \(body)
                return vec4(max(rgb, vec3(0.0)) * orig.a, orig.a);
            }
            """)
    }

    // Inverse barrel map. The midpoints of the four canvas edges stay fixed.
    // The corners tuck in so even a full-bleed menu bar fits. Use the same
    // address for premultiplied colour, coverage, scanlines and spotlight.
    private static let curvature = 0.0575
    private static let tubeAddress = """
        destCoord() + (destCoord() - 0.5 * size) * (\(curvature) * power *
            (dot(destCoord() * 2.0 / size - 1.0, destCoord() * 2.0 / size - 1.0) - 1.0))
        """
    private static let crt = kernel("""
        float r = dot(p,p);
        float lineY = dot(pos - origin,axisY);
        float lines = cos(lineY * 6.283185 / (max(3.2, unit / 284.0) * magnification));
        float sweep = fract(uv.y - time * 0.18);
        float scan = exp(-90.0 * (sweep - 0.5) * (sweep - 0.5));
        float shade = 1.0 - a * (0.24 * scanlines * (1.0 + lines) + 0.23 * r - 0.055 * scan);
        rgb = base * vec3(1.0 - 0.07*a, 1.0, 1.0 - 0.04*a) * shade;
        """, coordinates: tubeAddress)

    private static let crtMask = CIWarpKernel(source: """
        kernel vec2 tubeMask(vec2 size, float power) {
            return \(tubeAddress);
        }
        """)

    // A zoomed card may extend past the output. Keep the extra samples that
    // the curved corners can see, without changing the canvas coordinate space.
    private static func tubeRegion(_ rect: CGRect, extent: CGRect, amount: Double) -> CGRect {
        let k = 0.5 * curvature * amount
        return rect.insetBy(dx: -ceil(k * extent.width + 1), dy: -ceil(k * extent.height + 1))
    }

    static func samplingBounds(_ extent: CGRect, screen: FrameScreenScene) -> CGRect {
        guard screen.texture == .crt, screen.textureAmount > 0 else { return extent }
        return tubeRegion(extent, extent: extent, amount: screen.textureAmount)
    }

    static func spotlight(_ image: CIImage, extent: CGRect, screen: FrameScreenScene) -> CIImage {
        guard screen.texture == .crt, screen.textureAmount > 0 else { return image }
        let amount = screen.textureAmount
        return crtMask?.apply(extent: extent, roiCallback: { _, rect in
            tubeRegion(rect, extent: extent, amount: amount)
        }, image: image, arguments: [CIVector(x: extent.width, y: extent.height), Float(amount)]) ?? image
    }

    static func focus(_ point: CGPoint, extent: CGRect, screen: FrameScreenScene) -> CGPoint {
        guard screen.texture == .crt, screen.textureAmount > 0 else { return point }
        // Invert the shader's monotonic radial polynomial for the focal plane.
        let x = point.x - extent.midX, y = point.y - extent.midY
        let u = x / extent.midX, v = y / extent.midY
        let k = curvature * screen.textureAmount
        let cubic = k * (u * u + v * v)
        var scale = 1.0
        for _ in 0..<4 {
            let q = cubic * scale * scale
            scale -= ((1 - k + q) * scale - 1) / (1 - k + 3 * q)
        }
        return CGPoint(x: extent.midX + x * scale, y: extent.midY + y * scale)
    }
    // Separate the luminance carrier from the slower, softer chroma.
    // Tracking drift is continuous across rows and frames. Only noise flickers.
    private static let vhs = kernel("""
        float y = dot(pos-origin,axisY)/unit;
        float phase = fract(y * 0.46 + time * 0.19 + 0.5) - 0.5;
        float tracking = exp(-phase*phase*1600.0);
        float drift = sin(time*2.7 + y*5.0) + 0.35*sin(time*4.4 - y*13.0);
        float offset = a * unit * (0.00065*drift + 0.0032*tracking);
        vec2 tape = pos + axisX*offset;
        vec2 lag = axisX * unit * a * (0.0018 + tracking*0.0009);
        vec3 sampleY = readColor(src,tape,base);
        vec3 weights = vec3(0.299,0.587,0.114);
        float luma = dot(sampleY,weights);
        vec3 soft = 0.6*readColor(src,tape-lag,base) + 0.4*readColor(src,tape+lag,base);
        vec3 chroma = mix(sampleY,soft,0.74*a);
        float clock = time*18.0;
        float tick = mod(floor(clock),79.0);
        vec2 grain = floor(uv*vec2(740.0,420.0));
        float snow = mix(noiseAt(grain+tick),noiseAt(grain+mod(tick+1.0,79.0)),
                         smoothstep(0.0,1.0,fract(clock))) - 0.5;
        float bias = 0.022 + 0.012*tracking + snow*(0.015+0.035*tracking);
        rgb = vec3(luma*(1.0-0.17*a)+a*bias) + (chroma-dot(chroma,weights))*(1.0-0.24*a);
        rgb *= vec3(1.0-0.035*a,1.0,1.0+0.028*a);
        """)
    private static let fish = kernel("""
        vec2 delta = pos - focus;
        float radius = length(delta) / (0.72 * unit);
        float bulge = max(0.0, 1.0 - radius * radius);
        rgb = readColor(src, pos - delta * (0.58 * a * bulge * bulge), base);
        """)
    private static let film = kernel("""
        float tick = floor(time * 24.0);
        vec2 grainUV = pos / max(unit / 810.0, 1.0) + vec2(17.0,31.0)*mod(tick, 97.0);
        float grain = noiseAt(floor(grainUV)) - 0.5;
        float luma = dot(base, vec3(0.2126,0.7152,0.0722));
        vec3 stock = mix(vec3(luma), base, 0.84) * vec3(1.02,0.96,0.84);
        stock += vec3(0.018,0.022,0.029) * max(0.0,1.0-luma);
        stock += grain * (0.017 + 0.13*sqrt(max(0.0,luma))) + (noiseAt(vec2(tick, 1.0))-0.5)*0.012;
        rgb = mix(base,stock,a);
        """)
    // Keep the working area clean. RGB emitters gradually resolve outside
    // that area while the pixel grid stays fixed to the display.
    private static let macro = kernel("""
        float pitch = max(6.0,unit/155.0) * magnification;
        vec2 delta = pos - origin;
        vec2 cell = vec2(dot(delta,axisX),dot(delta,axisY)) / pitch;
        vec2 f = fract(cell + 0.5);
        vec2 center = pos + ((0.5 - f.x)*axisX + (0.5 - f.y)*axisY) * pitch;
        vec3 sub = abs(f.x - vec3(0.16667,0.5,0.83333))*6.0;
        float vertical = abs(f.y-0.5)*2.0;
        vec3 emitters = 1.0-smoothstep(vec3(0.57),vec3(1.13),
                                     sqrt(sub*sub + 0.8*pow(vertical,6.0)));
        float amount = a * smoothstep(0.13,0.53,length(pos-focus)/unit);
        vec3 cellColor = mix(base,readColor(src,center,base),0.44);
        rgb = mix(base,cellColor*(0.50+1.12*emitters)*(1.0-0.36*smoothstep(0.75,1.0,vertical)),amount);
        """)
    // A bevel at the edge of the lens. Continuously varying displacement
    // avoids cutting a pair of hard strips through buttons or labels.
    private static let prism = kernel("""
        vec2 delta = (pos-focus)/unit;
        float radius = length(p);
        float edge = smoothstep(0.55,1.32,radius) * smoothstep(0.17,0.44,length(delta));
        vec2 axis = 0.894427*axisX - 0.447214*axisY;
        float side = dot(p,axis);
        float amount = a * edge;
        vec2 normal = (p+0.35*axis*side)/max(radius,0.01);
        vec2 glass = pos - normal*(amount*0.012*unit);
        vec2 dispersion = normal*(amount*0.0032*unit);
        rgb = readColor(src,glass,base);
        rgb.r = readColor(src,glass + dispersion,base).r;
        rgb.b = readColor(src,glass - dispersion,base).b;
        float bevel = 0.5+0.5*cos(7.0*side+1.6);
        vec3 tint = 0.5 + 0.5*cos(5.0*side+vec3(0.0,2.094,4.189));
        rgb = mix(rgb,0.06+0.85*tint,amount*(0.10+0.22*bevel));
        """)

    static func texture(_ style: LensTexture, input: CIImage, extent: CGRect, center: CIVector,
                        amount: Double, time: Double, magnification: Double, screen: FrameScreenScene? = nil) -> CIImage {
        guard style != .none, amount > 0 else { return input }
        let effect: CIKernel?
        let reach: Double
        switch style {
        case .none: return input
        case .crt: (effect, reach) = (crt, 0)
        case .vhs: (effect, reach) = (vhs, 0.009 * min(extent.width, extent.height))
        case .fisheye: (effect, reach) = (fish, 0.13 * min(extent.width, extent.height))
        case .film: (effect, reach) = (film, 0)
        case .macro: (effect, reach) = (macro, 0.03 * min(extent.width, extent.height) + 16)
        case .prism: (effect, reach) = (prism, 0.022 * min(extent.width, extent.height))
        }
        // Anchor display textures to the projected card, not to a travelling
        // mouse. Sample its local horizontal at the centre to include pitch/yaw.
        var origin = CIVector(x: extent.midX, y: extent.midY)
        var axis = CIVector(x: 1, y: 0)
        if let screen, let mapper = screen.projectedQuad.projector(from: screen.projectionRect),
           let mid = mapper.project(.init(x: screen.finalRect.midX, y: screen.finalRect.midY)),
           let right = mapper.project(.init(x: screen.finalRect.midX + 1, y: screen.finalRect.midY)) {
            let length = max(hypot(right.x - mid.x, right.y - mid.y), 0.00001)
            origin = CIVector(x: mid.x, y: extent.height - mid.y)
            axis = CIVector(x: (right.x - mid.x) / length, y: (mid.y - right.y) / length)
        }
        let padding = ceil(reach + 1)
        let output = style == .crt ? extent : input.extent.intersection(extent)
        return effect?.apply(extent: output, roiCallback: { _, rect in
            style == .crt ? tubeRegion(rect, extent: extent, amount: amount) : rect.insetBy(dx: -padding, dy: -padding)
        }, arguments: [input, CIVector(x: extent.width, y: extent.height), center, Float(amount),
                       Float(time), Float(min(3, max(1, magnification))), origin, axis,
                       Float(screen?.scanlineStrength ?? 0.5)]) ?? input
    }
}

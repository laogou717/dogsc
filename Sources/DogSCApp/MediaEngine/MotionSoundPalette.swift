import Foundation
import RecorderCore
import os

/// Short original foley for the motion source clock. Only the requested voices
/// are synthesised. Their PCM is shared by the offline player and the mixer.
enum MotionSoundPalette {
    enum Gesture: String, CaseIterable {
        case glyph, press, slide, push, dock, erase, reveal, bridge

        /// Seconds from sample onset to the visual accent at normal speed.
        var lead: Double {
            switch self {
            case .glyph: 0.004
            case .press: 0.006
            case .slide: 0.120
            case .push: 0.245
            case .dock: 0.060
            case .erase: 0.045
            case .reveal: 0.095
            case .bridge: 0.320
            }
        }
    }

    enum Finish: String, CaseIterable {
        case soft, clear, deep

        var pitch: Double { switch self { case .soft: 0.91; case .clear: 1.12; case .deep: 0.72 } }
        var edge: Double { switch self { case .soft: 0.52; case .clear: 1.0; case .deep: 0.64 } }
        var body: Double { switch self { case .soft: 0.8; case .clear: 0.62; case .deep: 1.18 } }
    }

    private static let voices = Dictionary(uniqueKeysWithValues: Gesture.allCases.flatMap { gesture in
        Finish.allCases.map { (gesture.rawValue + "." + $0.rawValue, (gesture, $0)) }
    })
    private static let cache = OSAllocatedUnfairLock(initialState: [String: [Int16]]())

    static func sample(named name: String) -> [Int16]? {
        guard let (gesture, finish) = voices[name] else { return nil }
        if let pcm = cache.withLock({ $0[name] }) { return pcm }
        let rendered = render(gesture, finish)
        cache.withLock { $0[name] = rendered }
        return rendered
    }

    /// A decaying resonant mode, or a short band of friction noise. Attack,
    /// colour, decay, pitch travel and stereo position are independent.
    private struct Take {
        static let hz = Double(MotionSoundScore.rate)
        var left: [Double]
        var right: [Double]
        var seed: UInt32 = 0x1d0c5c

        init(_ duration: Double) {
            left = Array(repeating: 0, count: Int(duration * Self.hz))
            right = left
        }

        mutating func layer(_ start: Double, _ attack: Double, _ decay: Double,
                            _ from: Double, _ to: Double, _ level: Double,
                            noise: Double = 0, pan: Double = 0, travel: Double = 0) {
            let rate = Self.hz, first = Int(start * rate)
            let end = min(left.count, Int((start + attack + decay * 7) * rate))
            var phase = 0.0, low = 0.0, band = 0.0
            for i in first..<end {
                let t = Double(i - first) / rate
                let a = min(1, t / attack)
                let u = noise > 0 ? min(1, t / (attack + decay)) : 1 - exp(-t / (attack + 0.013))
                let freq = from + (to - from) * u
                let signal: Double
                if noise > 0 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let white = Double(seed) / Double(UInt32.max) * 2 - 1
                    // Topology-preserving state variable bandpass, stable during a sweep.
                    let g = tan(.pi * freq / rate)
                    let v = (band + g * (white - low)) / (1 + g * (g + noise))
                    band = 2 * v - band
                    low += 2 * g * v
                    signal = v * sqrt(noise / g)
                } else {
                    phase += 2 * .pi * freq / rate
                    signal = sin(phase)
                }
                let gain = level * (a * a * (3 - 2 * a)) * exp(-max(0, t - attack) / decay)
                let p = pan + travel * u
                left[i] += signal * gain * (1 - p)
                right[i] += signal * gain * (1 + p)
            }
        }

        /// Trim DC and roll off the very end of the room response. A single
        /// gain preserves the balance between the transient and the tail.
        func master(peak: Double) -> [Int16] {
            var mix = [Double]()
            mix.reserveCapacity(left.count * 2)
            var floorL = 0.0, floorR = 0.0, maximum = 0.0001
            for i in left.indices {
                floorL += 0.011 * (left[i] - floorL)
                floorR += 0.011 * (right[i] - floorR)
                let fade = min(1, Double(left.count - 1 - i) / (0.018 * Self.hz))
                let l = (left[i] - floorL) * fade, r = (right[i] - floorR) * fade
                maximum = max(maximum, abs(l), abs(r))
                mix.append(l)
                mix.append(r)
            }
            let gain = peak * Double(Int16.max) / maximum
            return mix.map { Int16(($0 * gain).rounded()) }
        }
    }

    private static func render(_ gesture: Gesture, _ finish: Finish) -> [Int16] {
        let p = finish.pitch, e = finish.edge, b = finish.body
        let hit = gesture.lead
        switch gesture {
        case .glyph:
            // A padded type strike. The key release is quieter than the contact.
            var s = Take(0.120)
            s.layer(0, hit, 0.011, 2640*p, 910*p, e, noise: 0.87, pan: -0.09)
            s.layer(0.001, 0.003, 0.016, 710*p, 440*p, b)
            s.layer(0.002, 0.002, 0.009, 1350*p, 1230*p, 0.26*e)
            s.layer(0.023, 0.002, 0.007, 1770*p, 870*p, 0.28*e, noise: 0.65, pan: 0.14)
            return s.master(peak: 0.25)
        case .press:
            var s = Take(0.156)
            s.layer(0, hit, 0.016, 510*p, 288*p, b)
            s.layer(0.003, 0.002, 0.009, 3170*p, 2200*p, 0.74*e, noise: 0.63, pan: -0.08)
            s.layer(0.005, 0.001, 0.012, 1240*p, 1080*p, 0.33*e)
            s.layer(0.037, 0.003, 0.012, 885*p, 573*p, 0.26, pan: 0.08)
            s.layer(0.037, 0.002, 0.006, 2160*p, 3050*p, 0.28*e, noise: 1.0)
            return s.master(peak: 0.28)
        case .slide:
            var s = Take(0.390)
            s.layer(0, hit, 0.048, 380*p, 1630*p, b, noise: 0.89, pan: -0.24, travel: 0.46)
            s.layer(0.028, 0.067, 0.038, 4200*p, 1860*p, 0.32*e, noise: 0.81, pan: -0.14, travel: 0.33)
            s.layer(0.064, 0.055, 0.051, 485*p, 247*p, 0.45, noise: 0.55, pan: 0.11)
            return s.master(peak: 0.21)
        case .push:
            var s = Take(0.606)
            s.layer(0, hit, 0.075, 185*p, 590*p, 0.84, noise: 0.72, pan: -0.11)
            s.layer(0.021, 0.228, 0.061, 235*p, 970*p, 0.63*e, noise: 0.85, pan: 0.14)
            s.layer(0.105, 0.14, 0.064, 184*p, 85*p, 0.54*b)
            s.layer(0.174, 0.088, 0.057, 2400*p, 730*p, 0.19*e, noise: 1.0)
            return s.master(peak: 0.225)
        case .dock:
            var s = Take(0.247)
            s.layer(0, 0.053, 0.008, 550*p, 1830*p, 0.48*e, noise: 0.95, pan: -0.13)
            s.layer(hit-0.004, 0.004, 0.028, 344*p, 183*p, b)
            s.layer(hit-0.002, 0.002, 0.014, 980*p, 692*p, 0.38*e)
            s.layer(hit, 0.002, 0.009, 2580*p, 1095*p, 0.56*e, noise: 0.7, pan: 0.12)
            s.layer(hit+0.024, 0.002, 0.016, 423*p, 304*p, 0.15)
            return s.master(peak: 0.28)
        case .erase:
            var s = Take(0.221)
            s.layer(0, hit, 0.017, 850*p, 3550*p, 0.82*e, noise: 0.75, pan: -0.12, travel: 0.21)
            s.layer(hit-0.004, 0.005, 0.025, 1320*p, 211*p, b, noise: 0.51, pan: 0.13, travel: -0.23)
            s.layer(hit, 0.002, 0.013, 774*p, 255*p, 0.46*b)
            s.layer(hit+0.014, 0.002, 0.009, 2420*p, 1020*p, 0.40*e, noise: 1.1)
            return s.master(peak: 0.25)
        case .reveal:
            // A single damped resonant object, no multi-note notification.
            var s = Take(0.515)
            s.layer(0, hit, 0.061, 880*p, 2040*p, 0.52*e, noise: 0.83, pan: 0.16)
            s.layer(hit-0.019, 0.021, 0.052, 385*p, 344*p, 0.80*b)
            s.layer(hit-0.002, 0.006, 0.070, 710*p, 698*p, 0.46*e, pan: -0.12)
            s.layer(hit, 0.005, 0.037, 1709*p, 1716*p, 0.13*e, pan: 0.16)
            s.layer(hit+0.016, 0.031, 0.078, 578*p, 340*p, 0.19, noise: 0.30, pan: -0.15)
            return s.master(peak: 0.19)
        case .bridge:
            var s = Take(0.93)
            s.layer(0, hit, 0.105, 298*p, 1870*p, 0.60*e, noise: 0.66, pan: -0.2, travel: 0.31)
            s.layer(0.036, 0.300, 0.111, 215*p, 817*p, 0.82*b, noise: 0.93, pan: 0.14)
            s.layer(0.232, 0.13, 0.121, 1230*p, 230*p, 0.53, noise: 0.57, pan: 0.27, travel: -0.34)
            s.layer(0.197, 0.12, 0.105, 138*p, 96*p, 0.39*b)
            return s.master(peak: 0.185)
        }
    }
}

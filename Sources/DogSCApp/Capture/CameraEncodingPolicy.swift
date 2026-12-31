import AVFoundation
import VideoToolbox

enum CameraEncodingPolicy {
    static func frameRate(sampleDuration: Double, deviceDuration: @autoclosure () -> Double) -> Int {
        func rate(_ seconds: Double) -> Int? {
            guard seconds.isFinite, (1.0 / 240 ... 1).contains(seconds) else { return nil }
            return Int((1 / seconds).rounded())
        }
        return rate(sampleDuration) ?? rate(deviceDuration()) ?? 30
    }

    static func compression(width: Int, height: Int, fps: Int, codec: AVVideoCodecType,
                            companion: Bool, deviceScreen: Bool) -> [String: Any] {
        guard codec != .proRes422 else { return [:] }
        let pixels = Double(width) * Double(height)
        let budget: Int
        if deviceScreen {
            budget = Int(min(max(pixels * 60 * 0.25, 16_000_000), 100_000_000))
        } else {
            let reference = companion ? 12_000_000.0 : 20_000_000.0
            let spatial = pow(pixels / (1920 * 1080), 0.85)
            let temporal = pow(Double(fps) / 30, 0.7)
            budget = Int(min(max(reference * spatial * temporal, 1_200_000), 100_000_000).rounded())
        }
        var options: [String: Any] = [
            AVVideoAverageBitRateKey: budget,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if companion && !deviceScreen && codec == .h264 {
            options[kVTCompressionPropertyKey_Quality as String] = Float(0.82)
            options[kVTCompressionPropertyKey_DataRateLimits as String] = [budget * 3 / 8, 2]
        }
        return options
    }
}

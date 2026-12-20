import Accelerate
import Foundation

extension AudioAnalyzer {
    /// ITU-R BS.1770-4 / EBU R128 loudness measurement, reported under `loudness` in
    /// the analyze_file result. Unavailable values are `null` (never -inf, never an
    /// invented 0) and come with an explicit reason.
    struct Loudness: Codable, Equatable, Sendable {
        let method: String
        let integratedLufs: Double?
        let integratedUnavailableReason: String?
        let loudnessRangeLu: Double?
        let loudnessRangeUnavailableReason: String?
        let truePeakDbtp: Double
        let truePeakOversampling: Int
        let momentaryMaxLufs: Double?
        let shortTermMaxLufs: Double?
        let blockCount: Int
        let gatedBlockCount: Int
        let complete: Bool

        enum CodingKeys: String, CodingKey {
            case method
            case integratedLufs = "integrated_lufs"
            case integratedUnavailableReason = "integrated_unavailable_reason"
            case loudnessRangeLu = "loudness_range_lu"
            case loudnessRangeUnavailableReason = "loudness_range_unavailable_reason"
            case truePeakDbtp = "true_peak_dbtp"
            case truePeakOversampling = "true_peak_oversampling"
            case momentaryMaxLufs = "momentary_max_lufs"
            case shortTermMaxLufs = "short_term_max_lufs"
            case blockCount = "block_count"
            case gatedBlockCount = "gated_block_count"
            case complete
        }

        /// Explicit `null` for unavailable values so clients can tell "not measurable"
        /// from "field missing".
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(method, forKey: .method)
            try c.encode(integratedLufs, forKey: .integratedLufs)
            try c.encode(integratedUnavailableReason, forKey: .integratedUnavailableReason)
            try c.encode(loudnessRangeLu, forKey: .loudnessRangeLu)
            try c.encode(loudnessRangeUnavailableReason, forKey: .loudnessRangeUnavailableReason)
            try c.encode(truePeakDbtp, forKey: .truePeakDbtp)
            try c.encode(truePeakOversampling, forKey: .truePeakOversampling)
            try c.encode(momentaryMaxLufs, forKey: .momentaryMaxLufs)
            try c.encode(shortTermMaxLufs, forKey: .shortTermMaxLufs)
            try c.encode(blockCount, forKey: .blockCount)
            try c.encode(gatedBlockCount, forKey: .gatedBlockCount)
            try c.encode(complete, forKey: .complete)
        }
    }
}

/// Streaming BS.1770-4 meter (pure Swift + vDSP, no external process).
///
/// - K-weighting: high-shelf pre-filter then RLB high-pass, coefficients computed for the
///   real sample rate (bilinear-transform formulas used by libebur128 / pyloudnorm).
/// - Energy is stored per 100 ms hop; 400 ms momentary blocks (75 % overlap), 3 s short-term
///   windows and the gates are derived from the hop energies at `finish()`.
/// - Channel weights: 1.0 for every channel, except a 6-channel file is read as
///   L R C LFE Ls Rs (SMPTE/ITU order): LFE excluded (0), Ls/Rs weighted 1.41. A 5-channel
///   file is read as L R C Ls Rs (Ls/Rs 1.41). The decoder gives no reliable channel layout
///   here, so other layouts count every channel at 1.0 (mono = one channel, 1.0).
/// - True peak: polyphase windowed-sinc (Kaiser, 16 taps per phase) interpolation, x4 up
///   to 50 kHz, x2 up to 100 kHz, none above. Never below the sample peak.
struct LoudnessMeter {
    static let absoluteGateLufs = -70.0
    static let relativeGateLu = -10.0
    static let rangeRelativeGateLu = -20.0
    static let hopsPerBlock = 4
    static let hopsPerShortTerm = 30
    static let truePeakTapsPerPhase = 16
    static let truePeakKaiserBeta = 5.0

    struct Coefficients {
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    }

    private let shelf: Coefficients
    private let highPass: Coefficients
    private let weights: [Double]
    private let channelCount: Int
    let hopSize: Int
    /// Filter state per channel: [shelf z1, shelf z2, highpass z1, highpass z2].
    private var state: [Double]
    private var hopAccumulator = 0.0
    private var hopFill = 0
    private(set) var hopEnergies: [Double] = []
    /// Set when the measurement is refused or stopped (unsupported sample rate, too long); the
    /// loudness fields are then null with this reason, and nothing more is accumulated.
    private(set) var unavailableReason: String?
    /// 4 hours of 100 ms hops: the meter keeps one Double per hop, so a caller that raises the
    /// analyzer's duration/frame bounds cannot make it allocate without limit.
    static let maxHops = 144_000
    static let supportedSampleRates: ClosedRange<Double> = 8_000...768_000

    // True peak
    let oversampling: Int
    private var kernels: [[Float]] = []
    private var carry: [[Float]]
    private var samplePeak: Float = 0
    private var interpolatedPeak: Float = 0

    init(sampleRate: Double, channelCount: Int) {
        self.channelCount = channelCount
        // The K-filter shelf (f0 1682 Hz) is unstable below ~3.4 kHz and a tiny rate makes one
        // hop per sample; an infinite or huge rate overflows Int. Such rates are refused and the
        // filters are built for 48 kHz only so the arithmetic stays finite.
        let supported = sampleRate.isFinite && Self.supportedSampleRates.contains(sampleRate)
        let rate = supported ? sampleRate : 48_000
        if !supported { self.unavailableReason = "unsupported_sample_rate" }
        self.hopSize = max(1, Int((rate * 0.1).rounded()))
        self.shelf = Self.shelfCoefficients(sampleRate: rate)
        self.highPass = Self.highPassCoefficients(sampleRate: rate)
        self.weights = Self.channelWeights(channelCount: channelCount)
        self.state = [Double](repeating: 0, count: 4 * channelCount)
        self.oversampling = sampleRate <= 50_000 ? 4 : (sampleRate <= 100_000 ? 2 : 1)
        self.carry = [[Float]](
            repeating: [Float](repeating: 0, count: Self.truePeakTapsPerPhase - 1),
            count: channelCount
        )
        if oversampling > 1 {
            kernels = Self.interpolationKernels(
                factor: oversampling,
                taps: Self.truePeakTapsPerPhase,
                beta: Self.truePeakKaiserBeta
            )
        }
    }

    // MARK: Coefficients

    static func shelfCoefficients(sampleRate fs: Double) -> Coefficients {
        let f0 = 1681.974450955533
        let gainDb = 3.999843853973347
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, gainDb / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1.0 + k / q + k * k
        return Coefficients(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2.0 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0
        )
    }

    private static func highPassCoefficients(sampleRate fs: Double) -> Coefficients {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(Double.pi * f0 / fs)
        let a0 = 1.0 + k / q + k * k
        return Coefficients(
            b0: 1.0, b1: -2.0, b2: 1.0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0
        )
    }

    static func channelWeights(channelCount: Int) -> [Double] {
        switch channelCount {
        case 6: return [1.0, 1.0, 1.0, 0.0, 1.41, 1.41]
        case 5: return [1.0, 1.0, 1.0, 1.41, 1.41]
        default: return [Double](repeating: 1.0, count: channelCount)
        }
    }

    /// Kernels for phases 1..<factor (phase 0 is the sample itself), indexed by phase.
    /// Each is a correlation kernel over `taps` consecutive input samples starting
    /// `taps/2 - 1` samples before the interpolation base sample.
    static func interpolationKernels(factor: Int, taps: Int, beta: Double) -> [[Float]] {
        let half = taps / 2
        func besselI0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0, k = 1.0
            while term > 1e-14 * sum {
                term *= (x / (2.0 * k)) * (x / (2.0 * k))
                sum += term
                k += 1
            }
            return sum
        }
        let norm = besselI0(beta)
        var result: [[Float]] = [[]]
        for phase in 1..<factor {
            let fraction = Double(phase) / Double(factor)
            var coefficients: [Double] = []
            for j in (-half + 1)...half {
                let t = Double(j) - fraction
                let sinc = t == 0 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
                let u = t / Double(half)
                let window = besselI0(beta * sqrt(max(0.0, 1.0 - u * u))) / norm
                coefficients.append(sinc * window)
            }
            let sum = coefficients.reduce(0, +)
            result.append(coefficients.map { Float($0 / sum) })
        }
        return result
    }

    // MARK: Streaming

    mutating func process(_ channelData: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard frames > 0, unavailableReason == nil else { return }
        if hopEnergies.count >= Self.maxHops {
            unavailableReason = "too_long_for_loudness"
            return
        }
        let shelf = self.shelf
        let highPass = self.highPass
        for frame in 0..<frames {
            var weighted = 0.0
            for channel in 0..<channelCount {
                let weight = weights[channel]
                if weight == 0 { continue }
                var x = Double(channelData[channel][frame])
                if !x.isFinite { x = 0 }
                let base = 4 * channel
                var y = shelf.b0 * x + state[base]
                state[base] = shelf.b1 * x - shelf.a1 * y + state[base + 1]
                state[base + 1] = shelf.b2 * x - shelf.a2 * y
                x = y
                y = highPass.b0 * x + state[base + 2]
                state[base + 2] = highPass.b1 * x - highPass.a1 * y + state[base + 3]
                state[base + 3] = highPass.b2 * x - highPass.a2 * y
                weighted += weight * y * y
            }
            hopAccumulator += weighted
            hopFill += 1
            if hopFill == hopSize {
                hopEnergies.append(hopAccumulator)
                hopAccumulator = 0
                hopFill = 0
            }
        }
        for channel in 0..<channelCount {
            trackPeaks(channel: channel, samples: channelData[channel], frames: frames)
        }
    }

    private mutating func trackPeaks(channel: Int, samples: UnsafePointer<Float>, frames: Int) {
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(frames))
        if !peak.isFinite {
            // An Inf/NaN sample would hide every finite peak of this block: scan the finite ones.
            peak = 0
            for i in 0..<frames where samples[i].isFinite { peak = max(peak, abs(samples[i])) }
        }
        samplePeak = max(samplePeak, peak)
        guard oversampling > 1 else { return }
        interpolate(channel: channel, input: UnsafeBufferPointer(start: samples, count: frames))
    }

    /// Feeds `input` through the polyphase interpolator. Output i is centred on
    /// stream sample (chunkStart - taps/2 + i): the filter lags by taps/2 samples, so
    /// `finish()` flushes taps/2 zeros to cover the tail.
    private mutating func interpolate(channel: Int, input: UnsafeBufferPointer<Float>) {
        let taps = Self.truePeakTapsPerPhase
        let frames = input.count
        var buffer = carry[channel]
        buffer.reserveCapacity(taps - 1 + frames)
        for value in input { buffer.append(value.isFinite ? value : 0) }
        var output = [Float](repeating: 0, count: frames)
        for phase in 1..<oversampling {
            kernels[phase].withUnsafeBufferPointer { kernel in
                buffer.withUnsafeBufferPointer { source in
                    vDSP_conv(
                        source.baseAddress!, 1, kernel.baseAddress!, 1,
                        &output, 1, vDSP_Length(frames), vDSP_Length(taps)
                    )
                }
            }
            var peak: Float = 0
            vDSP_maxmgv(output, 1, &peak, vDSP_Length(frames))
            if peak.isFinite { interpolatedPeak = max(interpolatedPeak, peak) }
        }
        carry[channel] = Array(buffer.suffix(taps - 1))
    }

    private mutating func flushInterpolator() {
        guard oversampling > 1 else { return }
        let zeros = [Float](repeating: 0, count: Self.truePeakTapsPerPhase / 2)
        for channel in 0..<channelCount {
            zeros.withUnsafeBufferPointer { interpolate(channel: channel, input: $0) }
        }
    }

    // MARK: Results

    private static func lufs(_ meanSquare: Double) -> Double? {
        guard meanSquare > 0, meanSquare.isFinite else { return nil }
        return -0.691 + 10.0 * log10(meanSquare)
    }

    /// Percentile as libebur128: index = round((n - 1) * p) in the sorted loudness list.
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted[Int(Double(sorted.count - 1) * p + 0.5)]
    }

    mutating func finish(truncated: Bool) -> AudioAnalyzer.Loudness {
        if let reason = unavailableReason {
            let peak = samplePeak > 0 ? max(20.0 * log10(Double(samplePeak)), -120.0) : -120.0
            return AudioAnalyzer.Loudness(
                method: "itu_r_bs1770_4",
                integratedLufs: nil,
                integratedUnavailableReason: reason,
                loudnessRangeLu: nil,
                loudnessRangeUnavailableReason: reason,
                truePeakDbtp: peak.isFinite ? (peak * 1000.0).rounded() / 1000.0 : -120.0,
                truePeakOversampling: 1,
                momentaryMaxLufs: nil,
                shortTermMaxLufs: nil,
                blockCount: 0,
                gatedBlockCount: 0,
                complete: false
            )
        }
        flushInterpolator()
        let hops = hopEnergies
        var prefix = [Double](repeating: 0, count: hops.count + 1)
        for (i, e) in hops.enumerated() { prefix[i + 1] = prefix[i] + e }
        func windowEnergies(hopsPerWindow: Int, step: Int) -> [Double] {
            guard hops.count >= hopsPerWindow else { return [] }
            let samplesPerWindow = Double(hopsPerWindow * hopSize)
            var out: [Double] = []
            var end = hopsPerWindow
            while end <= hops.count {
                out.append(max(0, prefix[end] - prefix[end - hopsPerWindow]) / samplesPerWindow)
                end += step
            }
            return out
        }

        let blocks = windowEnergies(hopsPerWindow: Self.hopsPerBlock, step: 1)
        let shortTerm = windowEnergies(hopsPerWindow: Self.hopsPerShortTerm, step: 1)
        let rangeWindows = windowEnergies(hopsPerWindow: Self.hopsPerShortTerm, step: 10)

        // Integrated loudness: absolute gate, then relative gate.
        var integrated: Double?
        var integratedReason: String?
        var gatedCount = 0
        if blocks.isEmpty {
            integratedReason = "too_short_for_400ms_block"
        } else {
            let absGated = blocks.filter { (Self.lufs($0) ?? -.infinity) > Self.absoluteGateLufs }
            if absGated.isEmpty {
                integratedReason = "silent_below_absolute_gate_minus_70_lufs"
            } else {
                let mean = absGated.reduce(0, +) / Double(absGated.count)
                let gated: [Double]
                if let base = Self.lufs(mean) {
                    gated = absGated.filter { (Self.lufs($0) ?? -.infinity) > base + Self.relativeGateLu }
                } else {
                    gated = []
                }
                gatedCount = gated.count
                if !gated.isEmpty {
                    integrated = Self.lufs(gated.reduce(0, +) / Double(gated.count))
                } else {
                    integratedReason = "silent_below_relative_gate"
                }
            }
        }

        // Loudness range (EBU Tech 3342).
        var range: Double?
        var rangeReason: String?
        if rangeWindows.isEmpty {
            rangeReason = "too_short_for_3s_window"
        } else {
            let absGated = rangeWindows.filter { (Self.lufs($0) ?? -.infinity) > Self.absoluteGateLufs }
            if absGated.isEmpty {
                rangeReason = "silent_below_absolute_gate_minus_70_lufs"
            } else {
                let mean = absGated.reduce(0, +) / Double(absGated.count)
                let relativeGate = (Self.lufs(mean) ?? .infinity) + Self.rangeRelativeGateLu
                let levels = absGated.compactMap { Self.lufs($0) }.filter { $0 > relativeGate }.sorted()
                if levels.isEmpty {
                    rangeReason = "silent_below_relative_gate"
                } else {
                    range = Self.percentile(levels, 0.95) - Self.percentile(levels, 0.10)
                }
            }
        }

        let momentaryMax = blocks.compactMap { Self.lufs($0) }.max()
        let shortTermMax = shortTerm.compactMap { Self.lufs($0) }.max()
        let overallPeak = max(samplePeak, interpolatedPeak)
        let truePeak = overallPeak > 0
            ? max(20.0 * log10(Double(overallPeak)), -120.0)
            : -120.0

        func r(_ v: Double?) -> Double? {
            guard let v, v.isFinite else { return nil }
            return (v * 1000.0).rounded() / 1000.0
        }
        return AudioAnalyzer.Loudness(
            method: "itu_r_bs1770_4",
            integratedLufs: r(integrated),
            integratedUnavailableReason: integratedReason,
            loudnessRangeLu: r(range),
            loudnessRangeUnavailableReason: rangeReason,
            truePeakDbtp: r(truePeak) ?? -120.0,
            truePeakOversampling: oversampling,
            momentaryMaxLufs: r(momentaryMax),
            shortTermMaxLufs: r(shortTermMax),
            blockCount: blocks.count,
            gatedBlockCount: gatedCount,
            complete: integrated != nil && !truncated
        )
    }
}

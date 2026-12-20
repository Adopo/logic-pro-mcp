import Foundation
import Testing
@testable import LogicProMCP

@Suite("BS.1770 meter guards (red-team 2026-12-20)")
struct LoudnessMeterGuardTests {
    private func feed(_ meter: inout LoudnessMeter, channels: [[Float]]) {
        var pointers = channels.map { channel -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: channel.count)
            p.initialize(from: channel, count: channel.count)
            return p
        }
        pointers.withUnsafeBufferPointer { buffer in
            meter.process(buffer.baseAddress!, frames: channels[0].count)
        }
        for p in pointers { p.deallocate() }
        pointers.removeAll()
    }

    @Test("A sample rate outside 8-768 kHz yields null loudness with a reason, never a crash")
    func unsupportedSampleRates() {
        for rate in [1.0, 4_000.0, 1_000_000.0, .infinity, .nan] {
            var meter = LoudnessMeter(sampleRate: rate, channelCount: 1)
            feed(&meter, channels: [[Float](repeating: 0.5, count: 4_000)])
            let result = meter.finish(truncated: false)
            #expect(result.integratedLufs == nil)
            #expect(result.integratedUnavailableReason == "unsupported_sample_rate")
            #expect(result.truePeakDbtp.isFinite)
        }
    }

    @Test("An infinite sample does not hide the block's finite peak")
    func infiniteSampleKeepsFinitePeak() {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        var samples = [Float](repeating: 0, count: 4_800)
        samples[10] = .infinity
        samples[20] = 0.5
        feed(&meter, channels: [samples])
        let result = meter.finish(truncated: false)
        #expect(result.truePeakDbtp > -6.5)
        #expect(result.truePeakDbtp.isFinite)
    }
}

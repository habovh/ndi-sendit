import XCTest
@testable import SharedKit

final class JitterBufferTests: XCTestCase {
    private let rate = 48_000.0
    private let target = 0.060

    // MARK: Simulation helpers

    /// Drives a buffer like a real stream: the sender delivers bursts of
    /// `chunk` frames at `rate * (1 + drift)`, the device pulls `block`
    /// frames at the nominal rate.
    private struct Simulation {
        let buffer: JitterBuffer
        let drift: Double
        let chunk = 1024
        let block = 512
        var produced = 0.0       // frames owed to the buffer
        var sourceFrame = 0      // frames written so far
        var outLeft: [Float]
        var outRight: [Float]
        var signal: (Int) -> Float

        init(buffer: JitterBuffer, drift: Double, signal: @escaping (Int) -> Float = { Float($0) }) {
            self.buffer = buffer
            self.drift = drift
            self.signal = signal
            outLeft = [Float](repeating: 0, count: 512)
            outRight = [Float](repeating: 0, count: 512)
        }

        /// Advances one device block; returns whether it played audio.
        mutating func step() -> Bool {
            produced += Double(block) * (1 + drift)
            while produced >= Double(chunk) {
                let frames = (0..<chunk).map { signal(sourceFrame + $0) }
                frames.withUnsafeBufferPointer { p in
                    buffer.write(left: p.baseAddress!, right: p.baseAddress!, frames: chunk)
                }
                sourceFrame += chunk
                produced -= Double(chunk)
            }
            return outLeft.withUnsafeMutableBufferPointer { l in
                outRight.withUnsafeMutableBufferPointer { r in
                    buffer.render(left: l.baseAddress!, right: r.baseAddress!, frames: block)
                }
            }
        }
    }

    private func makeBuffer() -> JitterBuffer {
        JitterBuffer(sampleRate: rate, targetLatency: target, capacity: 1 << 18)
    }

    // MARK: Priming

    func testOutputsSilenceUntilTargetIsBuffered() {
        let buffer = makeBuffer()
        var left = [Float](repeating: 1, count: 256)
        var right = [Float](repeating: 1, count: 256)
        let half = [Float](repeating: 0.5, count: Int(rate * target / 2))
        half.withUnsafeBufferPointer { buffer.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: half.count) }

        XCTAssertFalse(buffer.render(left: &left, right: &right, frames: 256))
        XCTAssertEqual(left.max(), 0)

        half.withUnsafeBufferPointer { buffer.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: half.count) }
        XCTAssertTrue(buffer.render(left: &left, right: &right, frames: 256))
        XCTAssertEqual(left.max(), 0.5)
    }

    // MARK: Nominal rate

    func testRampStaysContinuousAtNominalRate() {
        // A small-step ramp keeps Float32 precision far below the step size.
        let step: Float = 1e-5
        var sim = Simulation(buffer: makeBuffer(), drift: 0) { Float($0) * step }
        var output: [Float] = []
        for _ in 0..<400 {
            if sim.step() { output += sim.outLeft }
        }
        XCTAssertGreaterThan(output.count, 100_000)
        // Every output step is one input step, give or take the controller's
        // small rate correction: no gaps, repeats or jumps.
        var worst: Float = 0
        for i in 1..<output.count {
            worst = max(worst, abs(output[i] - output[i - 1] - step))
        }
        XCTAssertLessThan(worst, step * Float(JitterBuffer.maxCorrection) + 4e-7)
        XCTAssertEqual(sim.buffer.takeStatistics().underruns, 0)
    }

    // MARK: Drift

    private func assertAbsorbs(drift: Double, file: StaticString = #filePath, line: UInt = #line) {
        var sim = Simulation(buffer: makeBuffer(), drift: drift)
        // Prime, then run two simulated minutes.
        while !sim.step() {}
        _ = sim.buffer.takeStatistics()
        let blocks = Int(120 * rate) / sim.block
        var silentBlocks = 0
        for _ in 0..<blocks where !sim.step() {
            silentBlocks += 1
        }
        let stats = sim.buffer.takeStatistics()
        XCTAssertEqual(silentBlocks, 0, "silent blocks", file: file, line: line)
        XCTAssertEqual(stats.underruns, 0, "underruns", file: file, line: line)
        XCTAssertEqual(stats.resyncs, 0, "resyncs", file: file, line: line)
        XCTAssertEqual(stats.fill, target, accuracy: 0.012, "settled fill", file: file, line: line)
        XCTAssertEqual(stats.rate, 1 + drift, accuracy: 0.0003, "playback rate tracks drift", file: file, line: line)
    }

    func testAbsorbsTypicalClockDrift() {
        assertAbsorbs(drift: 0.00005)    // +50 ppm
        assertAbsorbs(drift: -0.00005)
    }

    func testAbsorbsLargeClockDrift() {
        assertAbsorbs(drift: 0.002)      // 0.2%, far beyond real hardware
        assertAbsorbs(drift: -0.002)
    }

    func testSineStaysContinuousWhileCorrecting() {
        let frequency = 440.0
        var sim = Simulation(buffer: makeBuffer(), drift: 0.003) { frame in
            Float(sin(2 * .pi * frequency * Double(frame) / 48_000))
        }
        var output: [Float] = []
        for _ in 0..<2000 {
            if sim.step() { output += sim.outLeft }
        }
        // The largest step a 440 Hz unit sine takes between samples, with
        // headroom for the ±0.5% rate change.
        let maxStep = Float(2 * .pi * frequency / 48_000) * 1.02
        var worst: Float = 0
        for i in 1..<output.count {
            worst = max(worst, abs(output[i] - output[i - 1]))
        }
        XCTAssertLessThanOrEqual(worst, maxStep, "a click (discontinuity) in the output")
    }

    // MARK: Underrun and resync

    func testUnderrunSilencesThenReprimes() {
        let buffer = makeBuffer()
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        let audio = [Float](repeating: 0.25, count: Int(rate * target) + 600)
        audio.withUnsafeBufferPointer { buffer.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: audio.count) }

        var played = 0
        while buffer.render(left: &left, right: &right, frames: 512) { played += 1 }
        XCTAssertGreaterThan(played, 0)
        XCTAssertEqual(left.max(), 0, "underrun block is silent")
        XCTAssertEqual(buffer.takeStatistics().underruns, 1)

        // A little more audio isn't enough: it waits for the full target again.
        let small = [Float](repeating: 0.25, count: 1000)
        small.withUnsafeBufferPointer { buffer.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: small.count) }
        XCTAssertFalse(buffer.render(left: &left, right: &right, frames: 512))
    }

    func testResyncsAfterALargeBacklog() {
        let buffer = makeBuffer()
        var left = [Float](repeating: 0, count: 512)
        var right = [Float](repeating: 0, count: 512)
        let backlog = [Float](repeating: 0.1, count: Int(rate * target * 6))
        backlog.withUnsafeBufferPointer { buffer.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: backlog.count) }

        XCTAssertTrue(buffer.render(left: &left, right: &right, frames: 512))
        XCTAssertEqual(buffer.takeStatistics().resyncs, 1)
        XCTAssertLessThanOrEqual(Double(buffer.fill), rate * target)
    }

    func testChangingTheTargetReprimes() {
        var sim = Simulation(buffer: makeBuffer(), drift: 0)
        while !sim.step() {}
        sim.buffer.targetLatency = 0.150
        XCTAssertFalse(sim.step(), "re-primes for the new, larger target")
        var steps = 0
        while !sim.step() { steps += 1 }
        XCTAssertGreaterThan(steps, 5)
    }

    // MARK: Ring buffer

    func testRingBufferWrapsAndDropsOldestWhenFull() {
        let ring = StereoRingBuffer(capacity: 8)
        var out = [Float](repeating: 0, count: 8)
        var outRight = [Float](repeating: 0, count: 8)
        let first: [Float] = [1, 2, 3, 4, 5, 6]
        first.withUnsafeBufferPointer { ring.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: 6) }
        XCTAssertEqual(ring.read(left: &out, right: &outRight, frames: 4), 4)
        XCTAssertEqual(Array(out[0..<4]), [1, 2, 3, 4])

        // 2 buffered + 8 written into capacity 8: the two oldest are dropped.
        let second: [Float] = [7, 8, 9, 10, 11, 12, 13, 14]
        second.withUnsafeBufferPointer { ring.write(left: $0.baseAddress!, right: $0.baseAddress!, frames: 8) }
        XCTAssertEqual(ring.fill, 8)
        XCTAssertEqual(ring.read(left: &out, right: &outRight, frames: 8), 8)
        XCTAssertEqual(out, second)
    }
}

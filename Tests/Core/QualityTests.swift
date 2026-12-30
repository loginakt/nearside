import XCTest
@testable import NearsideCore

/// Runs the automatic quality against simulated connections, and compares it with a bitrate that never changes.
///
/// The model: the PC sends frames at the chosen bitrate into a connection that carries so many bits per sample.
/// What doesn't fit waits in a queue, which is what the round trip measures. When the queue is full, packets
/// are thrown away. The numbers are only as good as this model. Real connections are tested separately.
final class QualityTests: XCTestCase {
    struct Link {
        var name: String
        var kbps: (Double) -> Double
        var baseMs = 20.0
        /// How much the connection can queue, as time at its current speed.
        var bufferMs = 400.0
        var randomLoss = 0.0
    }

    struct Outcome {
        var averageKbps = 0.0
        /// Share of frames that never arrived.
        var lost = 0.0
        /// Share of time with more than 50 ms of extra lag.
        var laggy = 0.0
        var worstLagMs = 0.0
    }

    private static let nothing = LinkSample(
        receivedKbps: 0, framesReceived: 0, framesLost: 0, packetsReceived: 0, packetsRepaired: 0, queuedMs: 0)

    private func run(_ link: Link, start: Int, automatic: Bool, seconds: Int = 180) -> Outcome {
        var controller = QualityController(start: start, ceiling: 80_000)
        var random = Seeded(8)
        var target = Double(start)
        var pending: (kbps: Double, at: Double)?
        var queue = 0.0, meter = QueueMeter()
        var sample = Self.nothing
        var outcome = Outcome()
        var lost = 0, laggy = 0
        let frames = seconds * 60, step = 1.0 / 60

        for frame in 0..<frames {
            let time = Double(frame) * step
            if let change = pending, time >= change.at { (target, pending) = (change.kbps, nil) }
            let capacity = max(link.kbps(time), 1)
            let full = capacity * link.bufferMs / 1000

            // Kilobits. Pictures vary in size, and are sent in packets of about nine.
            let size = target * step * Double.random(in: 0.7...1.3, using: &random)
            let packets = max(1, Int(size / 9))
            var noise = 0
            for _ in 0..<packets where Double.random(in: 0...1, using: &random) < link.randomLoss { noise += 1 }
            let overflow = min(1, max(0, size - max(0, full - queue)) / size)
            // The PC adds 20% spare packets, so a frame survives if less than that goes missing.
            let survives = overflow + Double(noise) / Double(packets) < 0.17
            queue = max(0, min(queue + size, max(full, queue)) - capacity * step)

            let extra = queue / capacity * 1000
            if survives {
                meter.add(captured: time, arrived: 9000 + time + (link.baseMs / 2 + extra + Double.random(in: 0...4, using: &random)) / 1000)
                sample.framesReceived += 1
                sample.packetsReceived += packets
                sample.packetsRepaired += noise
                outcome.averageKbps += size / Double(seconds)
            } else {
                sample.framesLost += 1
                lost += 1
            }
            sample.receivedKbps += size * (1 - overflow)
            if extra > 50 { laggy += 1 }
            outcome.worstLagMs = max(outcome.worstLagMs, extra)

            if frame % 12 == 11 {
                sample.receivedKbps *= 5
                sample.queuedMs = meter.take(now: time)
                if automatic, let next = controller.update(sample, now: time) {
                    pending = (Double(next), time + link.baseMs / 1000 + 0.05)
                }
                sample = Self.nothing
            }
        }
        outcome.lost = Double(lost) / Double(frames)
        outcome.laggy = Double(laggy) / Double(frames)
        return outcome
    }

    private func report(_ link: Link, _ label: String, _ o: Outcome) {
        print(String(format: "RESULT simulated %@, %@: %.1f Mbps, %.1f%% of frames lost, laggy %.1f%% of the time, worst extra lag %.0f ms",
                     link.name, label, o.averageKbps / 1000, o.lost * 100, o.laggy * 100, o.worstLagMs))
    }

    private var walking: Link {
        var random = Seeded(9), speeds: [Double] = [25_000]
        for _ in 1..<400 {
            speeds.append(min(max(speeds[speeds.count - 1] * exp(Double.random(in: -0.35...0.35, using: &random)), 3_000), 60_000))
        }
        let table = speeds
        return Link(name: "walk on mobile data", kbps: { table[min(Int($0), table.count - 1)] }, baseMs: 45)
    }

    func testAgainstFixedBitrate() {
        let links = [
            Link(name: "drop from 40 to 6 Mbps", kbps: { $0 < 40 || $0 > 120 ? 40_000 : 6_000 }),
            Link(name: "slow hotel Wi-Fi at 5 Mbps", kbps: { _ in 5_000 }, baseMs: 35, bufferMs: 800),
            walking,
        ]
        for link in links {
            let fixed = run(link, start: 20_000, automatic: false), auto = run(link, start: 20_000, automatic: true)
            report(link, "fixed at 20 Mbps", fixed)
            report(link, "automatic", auto)
            XCTAssertLessThan(auto.lost, fixed.lost / 3, link.name)
            XCTAssertLessThan(auto.laggy, fixed.laggy / 2, link.name)
        }
    }

    func testUsesAFastConnection() {
        let link = Link(name: "steady 100 Mbps", kbps: { _ in 100_000 }, baseMs: 4)
        let auto = run(link, start: 20_000, automatic: true)
        report(link, "automatic", auto)
        XCTAssertGreaterThan(auto.averageKbps, 60_000)
        XCTAssertEqual(auto.lost, 0)
    }

    /// Lowering quality can't fix radio noise, so it shouldn't try.
    func testKeepsQualityThroughRadioNoise() {
        let link = Link(name: "steady 60 Mbps with 1% random loss", kbps: { _ in 60_000 }, randomLoss: 0.01)
        let auto = run(link, start: 20_000, automatic: true)
        report(link, "automatic", auto)
        XCTAssertGreaterThan(auto.averageKbps, 30_000)
    }

    func testFindsTheRightLevelFromBothSides() {
        for start in [2_000, 60_000] {
            let link = Link(name: "steady 25 Mbps, starting at \(start / 1000)", kbps: { _ in 25_000 })
            let auto = run(link, start: start, automatic: true)
            report(link, "automatic", auto)
            XCTAssertGreaterThan(auto.averageKbps, 15_000)
            XCTAssertLessThan(auto.lost, 0.03)
        }
    }

    func testStaysWithinLimitsWhateverItIsTold() {
        var random = Seeded(10)
        for _ in 0..<200 {
            var controller = QualityController(start: .random(in: 1...200_000, using: &random), ceiling: 50_000)
            for second in 0..<500 {
                let sample = LinkSample(
                    receivedKbps: .random(in: 0...200_000, using: &random), framesReceived: .random(in: 0...120, using: &random),
                    framesLost: .random(in: 0...120, using: &random), packetsReceived: .random(in: 0...9000, using: &random),
                    packetsRepaired: .random(in: 0...900, using: &random),
                    queuedMs: .random(in: 0...2000, using: &random))
                if let next = controller.update(sample, now: Double(second) / 5) { XCTAssertEqual(next, controller.target) }
                XCTAssertTrue((1_000...50_000).contains(controller.target))
            }
        }
    }
}

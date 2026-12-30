import XCTest
@testable import NearsideCore

final class BehaviourTests: XCTestCase {
    // MARK: Picture sizes

    func testModes() {
        let choices = StreamMode.choices(screenWidth: 1320, screenHeight: 2868, maxFPS: 120)
        XCTAssertEqual(choices.first, StreamMode(width: 2868, height: 1320, fps: 120))
        XCTAssertTrue(choices.allSatisfy { $0.width % 2 == 0 && $0.height % 2 == 0 })
        XCTAssertTrue(StreamMode.choices(screenWidth: 1179, screenHeight: 2556, maxFPS: 60).allSatisfy { $0.fps <= 60 })
        XCTAssertEqual(StreamMode.best(for: 1, from: choices), choices.last)
        XCTAssertEqual(StreamMode.best(for: 1_000_000, from: choices), choices.first)
        // More bitrate never means a picture that needs less.
        var last = 0
        for kbps in stride(from: 500, through: 100_000, by: 500) {
            let cost = StreamMode.best(for: kbps, from: choices).comfortableKbps
            XCTAssertGreaterThanOrEqual(cost, last)
            last = cost
        }
    }

    // MARK: Touch and keys

    func testTrackpad() {
        var pad = Trackpad()
        XCTAssertEqual(pad.update(points: [CGPoint(x: 10, y: 10)], time: 0), [])
        XCTAssertEqual(pad.update(points: [], time: 0.1), [.button(.left, isDown: true), .button(.left, isDown: false)])
        // A drag straight after a tap holds the button, and always lets go.
        XCTAssertEqual(pad.update(points: [CGPoint(x: 10, y: 10)], time: 0.2), [.button(.left, isDown: true)])
        XCTAssertEqual(pad.cancel(), [.button(.left, isDown: false)])
        // Two fingers.
        _ = pad.update(points: [.zero, CGPoint(x: 50, y: 0)], time: 2)
        XCTAssertEqual(pad.update(points: [], time: 2.1), [.button(.right, isDown: true), .button(.right, isDown: false)])
    }

    func testTrackpadNeverLeavesAButtonDown() {
        var random = Seeded(5)
        var pad = Trackpad()
        var time = 0.0, isDown = false
        for _ in 0..<100_000 {
            time += Double.random(in: 0...0.3, using: &random)
            let points = (0..<Int.random(in: 0...3, using: &random)).map { _ in
                CGPoint(x: .random(in: -1e6...1e6, using: &random), y: .random(in: -1e6...1e6, using: &random))
            }
            let cancel = Int.random(in: 0..<20, using: &random) == 0
            for action in cancel ? pad.cancel() : pad.update(points: points, time: time) {
                guard case .button(_, let down) = action else { continue }
                XCTAssertNotEqual(isDown, down)
                isDown = down
            }
            if cancel || points.isEmpty { XCTAssertFalse(isDown) }
        }
    }

    func testKeys() {
        XCTAssertEqual(KeyMap.windowsKey(usb: 0x04), .init(code: 0x41, isExtended: false))
        XCTAssertEqual(KeyMap.windowsKey(usb: 0x52), .init(code: 0x26, isExtended: true))
        XCTAssertNil(KeyMap.windowsKey(usb: 0xFFFF))
        XCTAssertNil(KeyMap.windowsKey(usb: -1))
    }

    // MARK: Lost connections

    func testReconnecting() {
        let policy = ReconnectPolicy()
        XCTAssertEqual((0...6).map(policy.wait(beforeAttempt:)), [0, 0.5, 1, 2, 4, 5, 5])
        XCTAssertFalse(policy.shouldGiveUp(elapsed: 119))
        XCTAssertTrue(policy.shouldGiveUp(elapsed: 120))
    }

    func testSilence() {
        var silence = SilenceDetector()
        XCTAssertFalse(silence.isSilent(totalBytes: 0, now: 100))
        XCTAssertFalse(silence.isSilent(totalBytes: 0, now: 102.9))
        XCTAssertFalse(silence.isSilent(totalBytes: 5, now: 103))
        XCTAssertFalse(silence.isSilent(totalBytes: 5, now: 105.9))
        XCTAssertTrue(silence.isSilent(totalBytes: 5, now: 106))
    }

    // MARK: Even motion

    private typealias Delay = (Int, inout Seeded) -> Double

    /// Unevenness of the gaps between frames, and the lag added, both in milliseconds.
    private func play(fps: Double, seconds: Double = 60, hold: Bool, delay: Delay) -> (unevenness: Double, lag: Double) {
        var random = Seeded(6), clock = PlayoutClock()
        var shown: [Double] = []
        var lag = 0.0, lastArrival = 0.0
        let count = Int(fps * seconds)
        for frame in 0..<count {
            let captured = Double(frame) / fps
            // Frames never overtake each other. The phone's clock is unrelated to the PC's.
            lastArrival = max(lastArrival, captured + 5000 + delay(frame, &random))
            let due = hold ? clock.showTime(captured: captured, arrived: lastArrival) : nil
            let time = max(due ?? lastArrival, lastArrival)
            lag += time - lastArrival
            shown.append(time)
        }
        // Skip the first second, while the clock is still learning.
        var squares = 0.0
        for i in Int(fps) + 1..<count { squares += pow(shown[i] - shown[i - 1] - 1 / fps, 2) }
        return (sqrt(squares / Double(count)) * 1000, lag / Double(count) * 1000)
    }

    func testEvenMotion() {
        let perfect = play(fps: 120, hold: true) { _, _ in 0.02 }
        XCTAssertLessThan(perfect.lag, 0.01)

        // Mostly steady, with a short delay now and then.
        let wifi: Delay = { frame, random in
            0.006 + Double.random(in: 0...0.002, using: &random) + (frame % 12 == 0 ? 0.012 : 0)
        }
        let mobile: Delay = { _, random in 0.03 + pow(Double.random(in: 0...1, using: &random), 2) * 0.014 }
        for (name, delay) in [("Wi-Fi", wifi), ("mobile data", mobile)] {
            let raw = play(fps: 60, hold: false, delay: delay), even = play(fps: 60, hold: true, delay: delay)
            print(String(format: "RESULT simulated motion on %@: unevenness %.2f to %.2f ms, for %.2f ms of added lag",
                         name, raw.unevenness, even.unevenness, even.lag))
            XCTAssertLessThan(even.unevenness * 2, raw.unevenness, name)
            XCTAssertLessThan(even.lag, 14, name)
        }
    }

    func testClockSurvivesJumps() {
        var clock = PlayoutClock(), random = Seeded(7)
        var captured = 0.0, arrived = 100.0
        for i in 0..<100_600 {
            captured += 1 / 60
            arrived += 1 / 60
            if i < 100_000, i % 1000 == 999 { captured = Double.random(in: 0...10_000, using: &random) }
            // Never holds a picture for more than an instant once it has settled.
            if let due = clock.showTime(captured: captured, arrived: arrived), i % 1000 < 999, i % 1000 > 300 {
                XCTAssertLessThan(due - arrived, 0.03)
            }
        }
    }
}

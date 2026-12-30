import XCTest

/// Streams from a real host on the test Mac while its connection is made worse in every way that matters
/// away from home. Needs Tests/Rig/rig.py, so it only runs where RIG is set.
final class StreamTests: RigTestCase {
    private let app = XCUIApplication()

    struct Reading {
        var shown = 0, received = 0.0, target = 0.0, roundTrip = 0, queue = 0.0, worstQueue = 0.0, gap = 0.0
        var lost = 0, frames = 0, soundGaps = 0, startMs = 0, reconnects = 0, recoveryMs = 0
        var mode = ""
    }

    override func setUp() async throws {
        try await super.setUp()
        // Only read when the app was built with extra checking.
        app.launchEnvironment["ASAN_OPTIONS"] = "log_path=/tmp/nearside-check"
        app.launchEnvironment["TSAN_OPTIONS"] = "log_path=/tmp/nearside-check halt_on_error=0"
    }

    // MARK: Tests

    /// One stream, taken through every condition in turn.
    func testConditions() async throws {
        app.launch()
        try await pair()
        try await startStream(showStats: true)

        try await measure("clean", seconds: 30)
        try await measure("1% loss", "net?loss=0.01", seconds: 30)
        try await measure("5% loss", "net?loss=0.05", seconds: 30)
        try await measure("100 ms round trip", "net?delay=100", seconds: 30)
        try await measure("5 Mbps", "net?kbps=5000&delay=30", seconds: 45)
        try await measure("2 Mbps and 1% loss", "net?kbps=2000&delay=60&loss=0.01", seconds: 45)
        try await measure("clean again", seconds: 45)

        for seconds in [1.0, 6.0, 25.0] {
            let before = try reading()
            _ = try await rig("net?loss=1")
            try await Task.sleep(for: .seconds(seconds))
            _ = try await rig("net")
            let recovered = try await waitForPicture(after: before, timeout: 40)
            let after = try reading()
            log("no connection for \(Int(seconds)) s: seen again \(recovered) s after the connection was, reconnected \(after.reconnects - before.reconnects) times, by the app's own clock \(after.reconnects > before.reconnects ? "\(after.recoveryMs) ms from noticing to a picture" : "never gone")")
        }

        let before = try reading()
        _ = try await rig("host?run=0")
        try await Task.sleep(for: .seconds(3))
        _ = try await rig("host?run=1")
        // Restarting the host closes the game, and the app should say so instead of waiting for ever.
        let message = app.staticTexts["ended"]
        try require(message.waitForExistence(timeout: 60), "Nothing happened after the host restarted")
        log("host restarted: \"\(message.label)\" after \(before.frames) frames")
        app.buttons["Close"].tap()
        try require(app.buttons["game-Desktop"].waitForExistence(timeout: 10))
    }

    /// The same sequence every app in CompareTests goes through.
    func testFromOutside() async throws {
        app.launch()
        try await pair()
        try await startStream(showStats: false)
        try await measureFromOutside("Nearside", app)
    }

    /// The picture size and bitrate that VoidLink and Moonlight start with, and nothing automatic.
    func testFromOutsideAt720p() async throws {
        app.launch()
        try require(app.staticTexts["Nearside"].waitForExistence(timeout: 20))
        app.terminate()
        _ = try await rig("settings?width=1280&height=720&fps=60&mbps=10")
        app.launch()
        try await pair()
        try await startStream(showStats: false)
        try await measureFromOutside("Nearside at 720p", app)
    }

    /// Starting and leaving over and over finds leaks, races and crashes.
    func testStartAndLeave() async throws {
        app.launch()
        try await pair()
        try addSecondAddress()
        var times: [Int] = []
        let rounds = Int(ProcessInfo.processInfo.environment["ROUNDS"] ?? "") ?? 25
        let first = try await rig("usage")
        for round in 0..<rounds {
            try await startStream(showStats: true)
            times.append(try reading().startMs)
            if round % 5 == 4 {
                XCUIDevice.shared.press(.home)
                try await Task.sleep(for: .seconds(2))
                let frames = try? reading().frames
                app.activate()
                try await Task.sleep(for: .seconds(3))
                XCTAssertGreaterThan(try reading().frames, frames ?? 0, "No picture after coming back")
            }
            try openMenu()
            app.buttons["Leave, keep game running"].tap()
            try require(app.buttons["game-Desktop"].waitForExistence(timeout: 15))
        }
        let last = try await rig("usage")
        times.sort()
        log("\(rounds) streams started and left: to first picture \(times[times.count / 2]) ms typical, \(times.last!) ms worst; memory and CPU \(first) at first, \(last) at the end")
    }

    /// Leaves one stream running for a long time.
    func testLongStream() async throws {
        app.launch()
        try await pair()
        try await startStream(showStats: true)
        let minutes = Int(ProcessInfo.processInfo.environment["MINUTES"] ?? "") ?? 20
        for minute in 1...minutes {
            try await Task.sleep(for: .seconds(60))
            let now = try reading()
            let usage = try await rig("usage")
            log("minute \(minute): \(now.shown) frames a second, \(now.lost) lost of \(now.frames), sound gaps \(now.soundGaps), memory MB and CPU % \(usage)")
        }
    }

    // MARK: Steps

    private func pair() async throws {
        // iOS asks once before an app may use the local network.
        addUIInterruptionMonitor(withDescription: "network") { alert in
            guard alert.buttons["Allow"].exists else { return false }
            alert.buttons["Allow"].tap()
            return true
        }
        try require(app.staticTexts["Nearside"].waitForExistence(timeout: 20))
        try add("127.0.0.1")
        let pin = app.staticTexts["pin"]
        try require(pin.waitForExistence(timeout: 30), app.debugDescription)
        _ = try await rig("pin?pin=\(pin.label)")
        try require(app.buttons["game-Desktop"].waitForExistence(timeout: 20), app.debugDescription)
        await keepPicture("games")
    }

    private func add(_ address: String) throws {
        app.buttons["Add PC"].firstMatch.tap()
        let field = app.textFields["address"]
        try require(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(address)
        app.buttons["Next"].tap()
    }

    /// The same PC under another name must be recognised by its certificate, without a PIN.
    private func addSecondAddress() throws {
        app.navigationBars.buttons.firstMatch.tap()
        try require(app.staticTexts["Nearside"].waitForExistence(timeout: 10))
        try add("localhost")
        try require(app.buttons["game-Desktop"].waitForExistence(timeout: 20), app.debugDescription)
        log("second address accepted without a PIN: \(!app.staticTexts["pin"].exists)")
    }

    private func startStream(showStats: Bool) async throws {
        app.buttons["game-Desktop"].tap()
        let handle = app.buttons["Stream menu"]
        try require(handle.waitForExistence(timeout: 10))
        // Let the phone finish turning, or taps land in the wrong place.
        try await Task.sleep(for: .seconds(4))
        if showStats, !app.staticTexts["stats"].exists {
            try openMenu()
            await keepPicture("menu")
            app.buttons["Stats"].tap()
        }
        guard showStats else { return try await Task.sleep(for: .seconds(8)) }
        _ = try await waitForPicture(after: Reading(), timeout: 40)
    }

    private func openMenu() throws {
        app.buttons["Stream menu"].tap()
        try require(app.buttons["Leave, keep game running"].waitForExistence(timeout: 5))
    }

    /// Seconds until new frames arrive.
    private func waitForPicture(after before: Reading, timeout: Double) async throws -> String {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if app.staticTexts["ended"].exists { throw Failure(app.staticTexts["ended"].label) }
            if let now = try? reading(), now.frames > before.frames, now.shown > 0, !app.staticTexts["reconnecting"].exists {
                return String(format: "%.1f", Date().timeIntervalSince(start))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        await keepPicture("no picture")
        throw Failure("No picture after \(Int(timeout)) s")
    }

    private func measure(_ name: String, _ change: String = "net", seconds: Int) async throws {
        let before = try reading()
        _ = try await rig(change)
        var readings: [Reading] = []
        for _ in 0..<seconds {
            try await Task.sleep(for: .seconds(1))
            if let now = try? reading() { readings.append(now) }
        }
        let usage = try await rig("usage")
        await keepPicture(name)
        let last = readings[readings.count - 1]
        let settled = readings.suffix(readings.count / 2)
        let frames = last.frames - before.frames, lost = last.lost - before.lost
        log(String(format: "%@: %@, %d frames, %.2f%% lost, target ended at %.1f Mbps, round trip %d ms, app's own delay %.1f ms (worst %.1f), longest gap once settled %.0f ms, sound gaps %d, reconnects %d, memory MB and CPU %% %@",
                   name, last.mode, frames, 100 * Double(lost) / Double(max(frames + lost, 1)), last.target, last.roundTrip,
                   last.queue, readings.map(\.worstQueue).max()!, settled.map(\.gap).max() ?? 0, last.soundGaps - before.soundGaps,
                   last.reconnects - before.reconnects, usage))
        log("\(name), all of it: " + app.staticTexts["stats"].label)
        XCTAssertGreaterThan(frames, 0, name)
    }

    // MARK: Tools

    private func reading() throws -> Reading {
        // Large numbers are shown as 24,105.
        let text = app.staticTexts["stats"].label.replacingOccurrences(of: #"(?<=\d),(?=\d)"#, with: "", options: .regularExpression)
        func numbers(_ pattern: String) throws -> [Double] {
            let match = try XCTUnwrap(try NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), text)
            return (1..<match.numberOfRanges).map { Double((text as NSString).substring(with: match.range(at: $0))) ?? 0 }
        }
        var result = Reading()
        let network = try numbers(#"Using ([\d.]+) of ([\d.]+) Mbps"#)
        (result.received, result.target) = (network[0], network[1])
        result.roundTrip = Int((try? numbers(#"Network (\d+) ms"#))?[0] ?? 0)
        let queue = try numbers(#"Queue ([\d.]+) ms, worst ([\d.]+) ms, longest gap ([\d.]+) ms"#)
        (result.queue, result.worstQueue, result.gap) = (queue[0], queue[1], queue[2])
        let lost = try numbers(#"Lost (\d+) of (\d+) frames, sound gaps (\d+)"#).map { Int($0) }
        (result.lost, result.frames, result.soundGaps) = (lost[0], lost[1] - lost[0], lost[2])
        let times = try numbers(#"Started in (\d+) ms, reconnected (\d+)×, last took (\d+) ms"#).map { Int($0) }
        (result.startMs, result.reconnects, result.recoveryMs) = (times[0], times[1], times[2])
        result.shown = Int(try numbers(#"showing (\d+)"#)[0])
        result.mode = String(text.prefix { $0 != "," })
        return result
    }

}

import XCTest

/// Tools shared by the tests that use Tests/Rig/rig.py. They only run where RIG is set.
@MainActor
class RigTestCase: XCTestCase {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }

    override func setUp() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["RIG"] == nil, "Needs the test rig")
        _ = try await rig("net")
    }

    override func tearDown() async throws {
        if ProcessInfo.processInfo.environment["RIG"] != nil { _ = try await rig("net") }
    }

    func require(_ condition: Bool, _ message: String = "Something expected didn't appear", line: Int = #line) throws {
        if !condition { throw Failure("\(message), line \(line)") }
    }

    func rig(_ request: String) async throws -> String {
        var url = URLRequest(url: URL(string: "http://127.0.0.1:9900/" + request)!)
        url.timeoutInterval = 300
        let (data, response) = try await URLSession.shared.data(for: url)
        let text = String(decoding: data, as: UTF8.self)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("Rig: \(text)") }
        return text
    }

    func log(_ text: String) { print("RESULT \(text)") }

    func keepPicture(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }

    /// Takes whichever app is streaming through every condition, judging it only by the picture it shows.
    func measureFromOutside(_ app: String) async throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        try await Task.sleep(for: .seconds(8))
        keepPicture("\(app) streaming")
        _ = try await rig("picture?name=\(app)")
        for (name, change, seconds) in [
            ("clean", "net", 20), ("1% loss", "net?loss=0.01", 20), ("5% loss", "net?loss=0.05", 20),
            ("100 ms round trip", "net?delay=100", 20), ("5 Mbps", "net?kbps=5000&delay=30", 40),
            ("2.5 Mbps", "net?kbps=2500&delay=30", 40), ("clean again", "net", 20),
        ] {
            _ = try await rig(change)
            log("\(app), \(name): \(try await rig("watch?seconds=\(seconds)"))")
        }
        for (seconds, watch) in [(2, 25), (6, 35), (20, 60)] {
            log("\(app), no connection for \(seconds) s: \(try await rig("outage?seconds=\(seconds)&watch=\(watch)"))")
            _ = try await rig("picture?name=\(app)-after-\(seconds)")
        }
        log("\(app), memory MB and CPU %: \(try await rig("usage"))")
    }
}

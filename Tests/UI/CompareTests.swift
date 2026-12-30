import XCTest

/// Drives other streaming apps on the same rig, so all of them face the same host and the same bad network.
@MainActor
final class CompareTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        guard let id = ProcessInfo.processInfo.environment["OTHER_APP"], !id.isEmpty else { throw XCTSkip("Needs another app installed") }
        app = XCUIApplication(bundleIdentifier: id)
    }

    /// Shows what the app's screens are made of, which is needed to write the steps that drive it.
    func testExplore() async throws {
        app.launch()
        for step in 0..<4 {
            try await Task.sleep(for: .seconds(6))
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = "explore \(step)"
            picture.lifetime = .keepAlways
            add(picture)
            print("SCREEN \(step)\n\(app.debugDescription)")
            if step == 0 { app.tap() }
        }
    }
}

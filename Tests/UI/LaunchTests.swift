import XCTest

final class LaunchTests: XCTestCase {
    @MainActor func testOpens() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Nearside"].waitForExistence(timeout: 20))
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = "start"
        picture.lifetime = .keepAlways
        add(picture)
    }
}

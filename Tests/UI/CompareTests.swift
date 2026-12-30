import XCTest

/// Puts other streaming apps through the same conditions, against the same host.
final class CompareTests: RigTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        try await super.setUp()
        guard let id = ProcessInfo.processInfo.environment["OTHER_APP"], !id.isEmpty else { throw XCTSkip("Needs another app installed") }
        app = XCUIApplication(bundleIdentifier: id)
    }

    func testVoidLink() async throws {
        app.launch()
        let pair = button(containing: "Pair with PIN")
        try await dismissIntroductions(until: pair)
        pair.tap()
        try await enterPIN()
        try await open("Desktop")
        try await measureFromOutside("VoidLink", app)
    }

    func testMoonlight() async throws {
        app.launch()
        try await Task.sleep(for: .seconds(10))
        // The button for a PC has no name of its own, only the text inside it does.
        let host = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'runner' OR label CONTAINS '.local'")).firstMatch
        try await dismissIntroductions(until: host)
        host.tap()
        try await enterPIN()
        try await open("Desktop")
        try await measureFromOutside("Moonlight", app)
    }

    private func button(containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func dismissIntroductions(until target: XCUIElement) async throws {
        for pass in 0..<16 {
            // Both apps usually find the PC by themselves, but not always on these Macs.
            if pass == 5 || pass == 10, !target.exists { try await addByAddress() }
            for name in ["OK", "Got it!", "Allow", "Close"] {
                for element in [app.buttons[name].firstMatch, app.staticTexts[name].firstMatch] where element.exists && element.isHittable {
                    element.tap()
                    try await Task.sleep(for: .seconds(1))
                }
            }
            if target.exists, target.isHittable { return }
            try await Task.sleep(for: .seconds(2))
        }
        print("SCREEN before pairing\n\(app.debugDescription)")
        throw Failure("Couldn't get to the pairing button")
    }

    private func addByAddress() async throws {
        let add = button(containing: "Add Host").exists
            ? button(containing: "Add Host") : app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Add Host'")).firstMatch
        guard add.exists, add.isHittable else { return }
        add.tap()
        let field = app.alerts.textFields.firstMatch
        guard field.waitForExistence(timeout: 5) else { return }
        field.tap()
        field.typeText("127.0.0.1")
        app.alerts.buttons["OK"].tap()
        log("added the PC by its address")
        try await Task.sleep(for: .seconds(5))
    }

    private func enterPIN() async throws {
        for _ in 0..<20 {
            try await Task.sleep(for: .seconds(1))
            let texts = app.staticTexts.allElementsBoundByIndex.map(\.label) + app.textViews.allElementsBoundByIndex.map { "\($0.value ?? "")" }
            for text in texts {
                if let range = text.range(of: #"(?<!\d)\d{4}(?!\d)"#, options: .regularExpression) {
                    await keepPicture("PIN")
                    _ = try await rig("pin?pin=\(text[range])")
                    return
                }
            }
        }
        print("SCREEN without PIN\n\(app.debugDescription)")
        throw Failure("No PIN")
    }

    private func open(_ title: String) async throws {
        let named = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
        for _ in 0..<15 {
            try await Task.sleep(for: .seconds(2))
            for name in ["OK", "Got it!"] where app.buttons[name].exists && app.buttons[name].isHittable { app.buttons[name].tap() }
            if named.exists, named.isHittable {
                await keepPicture("games")
                named.tap()
                try await Task.sleep(for: .seconds(12))
                await keepPicture("after opening")
                print("SCREEN after opening\n\(app.debugDescription)")
                return
            }
            // VoidLink returns to its list of PCs after pairing.
            let list = app.buttons["Applications"].firstMatch
            if list.exists, list.isHittable { list.tap() }
        }
        print("SCREEN without games\n\(app.debugDescription)")
        throw Failure("Couldn't find \(title)")
    }
}

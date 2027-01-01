import XCTest

/// Captures the screens this change is judged on — the library, Connected
/// Services with the Stremio row at its end, and the Stremio screen — so the
/// result can be looked at on a machine with no Xcode. Not a behaviour test.
final class StremioScreenshotTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launch()
    }

    func testCaptureSyncScreens() throws {
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 240), "The app never came up")
        Thread.sleep(forTimeInterval: 6)
        capture("01-library")

        app.settingsToolbarButton.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 120), "Settings never opened")

        let connected = app.buttons["Connected Services"].firstMatch
        XCTAssertTrue(app.scrollUntilExists(connected, maxSwipes: 25), "Connected Services row never appeared")
        connected.tap()
        XCTAssertTrue(app.navigationBars["Connected Services"].waitForExistence(timeout: 60), "Connected Services never opened")
        Thread.sleep(forTimeInterval: 2)
        capture("02-connected-services")

        let stremio = app.buttons["Stremio"].firstMatch
        XCTAssertTrue(app.scrollUntilExists(stremio, maxSwipes: 10), "The Stremio row never appeared")
        stremio.tap()
        XCTAssertTrue(app.navigationBars["Stremio"].waitForExistence(timeout: 60), "The Stremio screen never opened")
        Thread.sleep(forTimeInterval: 2)
        capture("03-stremio")
    }

    private func capture(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()

        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        guard let directory = ProcessInfo.processInfo.environment["SHOT_DIR"], !directory.isEmpty else { return }
        let folder = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
    }
}

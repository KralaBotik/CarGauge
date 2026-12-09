import XCTest

#if DEBUG && !CARGAUGE_BASIC
final class CarPlayDiagnosticsUITests: XCTestCase {
    @MainActor func testJournalFromSettingsAndIncidentMarker() {
        let app = XCUIApplication()
        app.launchArguments = ["-carPlayDiagnosticsEnabled", "NO"]
        app.launch()
        let settings = app.buttons["settings-nav"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let toggle = app.switches["carplay-diagnostics-mode"]
        let journal = app.buttons["carplay-journal"]
        let page = app.scrollViews.firstMatch
        for _ in 0..<4 where !journal.isHittable { page.swipeUp() }
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(journal.isHittable)
        journal.tap()
        let marker = app.buttons["carplay-diagnostics-incident"]
        XCTAssertTrue(marker.waitForExistence(timeout: 6))
        marker.tap()
        let confirmation = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Инцидент отмечен")).firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 6))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "60-CarPlay-Journal"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
#endif

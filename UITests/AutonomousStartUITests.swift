import XCTest

#if DEBUG
final class AutonomousStartUITests: XCTestCase {
    @MainActor func testExperimentIsOffUntilExplicitConsent() {
        let app = XCUIApplication()
        app.launchArguments = ["-carGauge.autonomous-probe-consent", "NO", "-verifiedOBDAdapter", ""]
        app.launch()
        let settings = app.buttons["settings-nav"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let consent = app.switches["autonomy-consent"]
        let page = app.scrollViews.firstMatch
        for _ in 0..<6 where !consent.isHittable { page.swipeUp() }
        XCTAssertEqual(consent.value as? String, "0")
        XCTAssertFalse(app.buttons["autonomy-arm"].exists)
        consent.tap()
        let arm = app.buttons["autonomy-arm"]
        XCTAssertTrue(arm.waitForExistence(timeout: 5))
        XCTAssertFalse(arm.isEnabled)
    }
}
#endif

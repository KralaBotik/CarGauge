import XCTest

#if DEBUG
final class AutonomousStartUITests: XCTestCase {
    @MainActor func testOneShotPermissionDoesNotEnableDailyMonitoring() {
        let app = XCUIApplication()
        app.launchArguments = ["-carGauge.autonomous-probe-consent", "YES", "-verifiedOBDAdapter", ""]
        app.launch()
        let settings = app.buttons["settings-nav"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let consent = app.switches["autonomy-consent"]
        let page = app.scrollViews.firstMatch
        for _ in 0..<6 where !consent.isHittable { page.swipeUp() }
        XCTAssertEqual(consent.value as? String, "0")
        XCTAssertFalse(app.buttons["autonomy-arm"].exists)
        XCTAssertFalse(consent.isEnabled)
    }

    @MainActor func testEnablingStandbyKeepsTheSameLiveRun() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--telemetry-history-fixture"]
        app.launch()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: 25))
        app.buttons["settings-nav"].tap()
        let toggle = app.switches["autonomy-consent"]
        let page = app.scrollViews.firstMatch
        for _ in 0..<7 where !toggle.isHittable { page.swipeUp() }
        XCTAssertTrue(toggle.isHittable && toggle.isEnabled)
        let session = app.staticTexts["autonomy-session"]
        let before = session.label.components(separatedBy: " · ")
        let first = try XCTUnwrap(before.last.flatMap { Int($0) })
        XCTAssertGreaterThan(first, 0)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        let newSample = NSPredicate(format: "label != %@", before.joined(separator: " · "))
        let updated = XCTNSPredicateExpectation(predicate: newSample, object: session)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 15), .completed)
        let after = session.label.components(separatedBy: " · ")
        XCTAssertEqual(before.dropLast(), after.dropLast())
        XCTAssertGreaterThan(try XCTUnwrap(after.last.flatMap { Int($0) }), first)
        app.buttons["instruments-nav"].tap()
        XCTAssertTrue(app.staticTexts["coolant-value"].waitForExistence(timeout: 10))
    }
}
#endif

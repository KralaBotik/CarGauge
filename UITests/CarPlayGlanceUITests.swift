import XCTest

#if DEBUG && !CARGAUGE_BASIC
final class CarPlayGlanceUITests: XCTestCase {
    @MainActor func testCarPlayCardConceptsAndStateRendering() {
        let app = launch("dark")
        let wide = app.descendants(matching: .any)["carplay-card-wide"].firstMatch
        let narrow = app.descendants(matching: .any)["carplay-card-narrow"].firstMatch
        XCTAssertTrue(wide.waitForExistence(timeout: 20))
        XCTAssertTrue(narrow.waitForExistence(timeout: 20))
        XCTAssertGreaterThan(wide.frame.width, narrow.frame.width)
        for card in [wide, narrow] {
            XCTAssertTrue(card.label.contains("92"))
            XCTAssertTrue(card.label.contains("≈"))
            XCTAssertTrue(card.label.contains("л/100 км"))
            XCTAssertFalse(card.label.contains("Замер"))
            XCTAssertFalse(card.label.contains("BLE"))
        }
        capture(app, "50-CarPlay-Temperature-Priority")
        tap("carplay-concept-equal", in: app)
        capture(app, "51-CarPlay-Equal-Columns")
        tap("carplay-concept-banner", in: app)
        capture(app, "52-CarPlay-Temperature-Banner")
        tap("carplay-concept-priority", in: app)

        tap("carplay-state-hot", in: app)
        XCTAssertTrue(wide.label.contains("117"))
        XCTAssertTrue(wide.label.contains("Перегрев"))
        capture(app, "53-CarPlay-Overheat")
        tap("carplay-state-idle", in: app)
        XCTAssertTrue(narrow.label.contains("л/ч"))
        XCTAssertFalse(narrow.label.contains("л/100 км"))
        capture(app, "54-CarPlay-Idle")
        tap("carplay-state-missing", in: app)
        XCTAssertTrue(wide.label.contains("92"))
        XCTAssertTrue(wide.label.contains("—"))
        XCTAssertFalse(wide.label.contains("≈"))
        capture(app, "55-CarPlay-No-Fuel")
        tap("carplay-state-stale", in: app)
        XCTAssertTrue(wide.label.contains("Нет свежих данных"))
        XCTAssertFalse(wide.label.contains("92"))
        capture(app, "56-CarPlay-Lost-Link")
        tap("carplay-state-diagnosis", in: app)
        XCTAssertTrue(wide.label.contains("#42"))
        XCTAssertTrue(wide.label.contains("BLE"))
        XCTAssertTrue(wide.label.contains("OBD"))
        capture(app, "57-CarPlay-Diagnostics")
    }

    @MainActor func testCarPlayCardLightThemeKeepsTemperatureWhenOnlyFuelExpires() {
        let app = launch("light")
        let wide = app.descendants(matching: .any)["carplay-card-wide"].firstMatch
        let narrow = app.descendants(matching: .any)["carplay-card-narrow"].firstMatch
        XCTAssertTrue(wide.waitForExistence(timeout: 20))
        XCTAssertTrue(narrow.waitForExistence(timeout: 20))
        XCTAssertTrue(narrow.label.contains("л/100 км"))
        capture(app, "58-CarPlay-Light")
        tap("carplay-state-fuelExpired", in: app)
        for card in [wide, narrow] {
            XCTAssertTrue(card.label.contains("92"))
            XCTAssertTrue(card.label.contains("—"))
            XCTAssertFalse(card.label.contains("л/100 км"))
        }
        capture(app, "59-CarPlay-Fuel-Expired")
    }

    @MainActor private func launch(_ appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-appearance", appearance, "--glance-preview-fixture", "--carplay-layout-fixture"]
        app.launch()
        return app
    }

    @MainActor private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id]
        let strip = app.scrollViews[id.hasPrefix("carplay-concept-") ? "carplay-concept-strip" : "carplay-state-strip"]
        for _ in 0..<4 where !button.isHittable { strip.swipeLeft() }
        guard button.isHittable else {
            XCTFail("Не удалось открыть \(id)")
            return
        }
        button.tap()
        XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 5), id)
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
#endif

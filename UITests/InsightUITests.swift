import XCTest

#if DEBUG
final class InsightUITests: XCTestCase {
    @MainActor func testLightReports() { inspect("Light") }
    @MainActor func testDarkReports() { inspect("Dark") }

    @MainActor private func inspect(_ theme: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        let args = ["-appearance", theme.lowercased(), "--connected-dashboard-fixture", "--telemetry-history-fixture"]
        func wait(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 45))
        }
        func shot(_ name: String) {
            let item = XCTAttachment(screenshot: app.screenshot())
            item.name = "\(name)-\(theme)"
            item.lifetime = .keepAlways
            add(item)
        }

        app.launchArguments = args
        app.launch()
        app.buttons["totals-nav"].tap()
        wait(app.descendants(matching: .any)["stats-empty"].firstMatch)
        shot("97-Empty")
        app.buttons["passport-nav"].tap()
        wait(app.descendants(matching: .any)["passport-empty"].firstMatch)
        shot("98-Empty")
        app.terminate()

        app.launchArguments = args + ["--insights-fixture"]
        app.launch()
        wait(app.staticTexts["insights-ready"])
        app.buttons["history-nav"].tap()
        wait(app.buttons["recorded-trip"].firstMatch)
        shot("99-History")
        app.buttons["totals-nav"].tap()
        let period = app.descendants(matching: .any)["stats-period"].firstMatch
        wait(period)
        period.tap()
        let dates = app.buttons["Выбрать даты"].firstMatch
        wait(dates)
        dates.tap()
        wait(app.buttons["period-apply"])
        shot("97-Dates")
        app.buttons["period-apply"].tap()
        wait(app.staticTexts["stats-value"])
        shot("97-Stats")
        app.buttons["stats-price"].tap()
        let field = app.textFields["price-rubles"]
        wait(field)
        wait(app.buttons["price-entry"].firstMatch)
        shot("99-Price")
        field.tap()
        field.typeText("65")
        let save = app.buttons["price-save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 25))
        wait(app.staticTexts["stats-value"])
        wait(app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "stats-price", "65")).firstMatch)
        app.swipeUp()
        shot("97-Cost")
        app.swipeUp()
        shot("97-Details")

        app.buttons["passport-nav"].tap()
        let change = app.buttons["passport-change"].firstMatch
        wait(change)
        shot("98-Passport")
        change.tap()
        wait(app.staticTexts["passport-detail"])
        wait(app.buttons["passport-trip"].firstMatch)
        shot("98-Trend")
        app.buttons["passport-trip"].firstMatch.tap()
        wait(app.buttons["trip-cost"].firstMatch)
        shot("99-Trip")
        app.buttons["Закрыть"].firstMatch.tap()
        wait(app.staticTexts["passport-detail"])
        app.swipeUp()
        shot("98-Comparison")
        app.buttons["passport-close"].tap()
        wait(change)
        app.swipeUp()
        shot("98-Metrics")
        app.swipeDown()
        let diagnostics = app.buttons["passport-diagnostics"]
        wait(diagnostics)
        diagnostics.tap()
        wait(app.navigationBars["Диагностика"].firstMatch)
        shot("98-Diagnostics")
        app.buttons["settings-nav"].tap()
        wait(app.buttons["maintenance-nav"])
        shot("99-Settings")
        app.buttons["maintenance-nav"].tap()
        wait(app.staticTexts["maintenance-odometer"])
        shot("99-Service")
    }
}
#endif
